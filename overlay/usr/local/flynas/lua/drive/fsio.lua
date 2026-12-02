-- drive/fsio.lua: the blocking file half of Drive (docs/drive.md,
-- docs/storage-design.md §4.1): chunk files, tus partial chunks, thumbnails.
--
-- Every function here touches the disk and takes and returns only strings,
-- numbers, booleans, nil and plain tables, so that it can run inline in the
-- nginx worker or in an nginx thread pool through ngx.run_worker_thread
-- (which copies arguments between Lua VMs). It must not use ngx.*.
--
-- Files are written with write(2) through the FFI, never io.*: DragonFly's
-- stdio splits unbuffered writes into 1 KB write(2) calls (fileserver-
-- language.md §4.1).
--
-- Chunk store: chunks/ab/cd/<64 hex>, immutable. A chunk is written to tmp/,
-- fsynced, renamed into place and its directory fsynced, before drive.db
-- records it. A chunk that is already there is not written again: the caller
-- has pinned the hash (an upload_chunks row) first, so the GC cannot remove
-- it in between (store.lua, sweep).
--
-- tus uploads are chunked as they stream (FastCDC, drive/chunker.lua): the
-- current chunk's bytes go to tmp/<id>.part with its BLAKE3 updated as they
-- are written; at each cut the part file becomes a chunk file and a line
-- "<hex> <len>" is appended to tmp/<id>.lst. The state file tmp/<id>.st holds
-- the byte offset, the offset where the current chunk began, the chunk's
-- hasher and the chunker state (plain structs, so their bytes are the whole
-- state). See tus_begin() for crash repair.
local ffi = require("ffi")
local chunker = require("drive.chunker")   -- declares fastcdc_state
-- fsync or not (config.lua `sync`; off on HAMMER2, whose fsync is not durable)
local SYNC = require("drive.config").fsync

ffi.cdef[[
typedef struct { uint32_t cv[8]; uint64_t chunk_counter; uint8_t buf[64];
  uint8_t buf_len; uint8_t blocks_compressed; uint8_t flags; } blake3_chunk_state;
typedef struct { uint32_t key[8]; blake3_chunk_state chunk; uint8_t cv_stack_len;
  uint8_t cv_stack[55 * 32]; } blake3_hasher;
void blake3_hasher_init(blake3_hasher *self);
void blake3_hasher_update(blake3_hasher *self, const void *input, size_t input_len);
void blake3_hasher_finalize(const blake3_hasher *self, uint8_t *out, size_t out_len);
typedef struct { char magic[8]; int64_t offset; int64_t chunk_start;
  blake3_hasher h; fastcdc_state cdc; } drive_tus_state;
int open(const char *path, int flags, ...);
int close(int fd);
long read(int fd, void *buf, size_t n);
long write(int fd, const void *buf, size_t n);
int64_t lseek(int fd, int64_t off, int whence);
int ftruncate(int fd, int64_t len);
int fsync(int fd);
int access(const char *path, int mode);
int mkdir(const char *path, unsigned short mode);
char *strerror(int errnum);
]]

local C = ffi.C
local b3 = ffi.load("blake3")

-- DragonFly <fcntl.h> / <sys/errno.h>
local O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC, O_EXCL, O_APPEND, O_CLOEXEC =
    0, 1, 0x200, 0x400, 0x800, 0x8, 0x20000
local SEEK_SET, SEEK_END = 0, 2
local EINTR, ENOENT, EEXIST = 4, 2, 17

local MAGIC = "DRT1v154"   -- tus chunking state, BLAKE3 1.5.4 layout; bump if it changes
local H = ffi.new("blake3_hasher") --[[@as blake3_hasher]] -- scratch; no call here yields
local TS = ffi.new("drive_tus_state") --[[@as drive_tus_state]]
local TSZ = ffi.sizeof("drive_tus_state") --[[@as integer]]
local OUT = ffi.new("uint8_t[32]")
local RBUF_SZ = 4194304
local rbuf                              -- read buffer, allocated on first use

local _M = {}

local function errstr(what)
    local e = ffi.errno()
    return what .. ": " .. ffi.string(C.strerror(e)), e
end

local function hexdigest(h)
    b3.blake3_hasher_finalize(h, OUT, 32)
    local t = {}
    for i = 0, 31 do t[i + 1] = string.format("%02x", OUT[i]) end
    return table.concat(t)
end

local function write_all(fd, p, n)
    local done = 0
    while done < n do
        local w = C.write(fd, p + done, n - done)
        if w < 0 then
            if ffi.errno() ~= EINTR then return nil, errstr("write") end
        else
            done = done + tonumber(w)
        end
    end
    return true
end

local function mkdir1(dir)
    if C.mkdir(dir, 488) ~= 0 and ffi.errno() ~= EEXIST then  -- 0750
        return nil, errstr("mkdir " .. dir)
    end
    return true
end

local function fsync_path(path)
    if not SYNC then return true end
    local fd = C.open(path, O_RDONLY + O_CLOEXEC)
    if fd < 0 then return nil, errstr("open " .. path) end
    local rc = C.fsync(fd)
    C.close(fd)
    if rc ~= 0 then return nil, errstr("fsync " .. path) end
    return true
end

local function rand_hex()
    local f = io.open("/dev/urandom", "rb")
    local b = f and f:read(8) or tostring(os.time())
    if f then f:close() end
    return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

---Path of a chunk file under the chunk root.
---@param root string
---@param hex string
---@return string
function _M.chunk_path(root, hex)
    return root .. "/" .. hex:sub(1, 2) .. "/" .. hex:sub(3, 4) .. "/" .. hex
end
local chunk_path = _M.chunk_path

-- Move an fsynced file into the chunk store under its hash (or drop it if
-- the chunk is already there), then fsync the directory.
local function store_file(file, root, hex)
    local d1 = root .. "/" .. hex:sub(1, 2)
    local d2 = d1 .. "/" .. hex:sub(3, 4)
    local dst = d2 .. "/" .. hex
    if C.access(dst, 0) == 0 then
        os.remove(file)
        return true
    end
    local ok, err = mkdir1(root)
    if ok then ok, err = mkdir1(d1) end
    if ok then ok, err = mkdir1(d2) end
    if not ok then return nil, err end
    local rok, rerr = os.rename(file, dst)
    if not rok then return nil, rerr end
    return fsync_path(d2)
end

local function write_new(path, p, n, sync)
    local fd = C.open(path, O_WRONLY + O_CREAT + O_TRUNC + O_CLOEXEC, ffi.new("int", 416))
    if fd < 0 then return nil, errstr("create " .. path) end
    local ok, err = write_all(fd, p, n)
    if ok and sync and SYNC and C.fsync(fd) ~= 0 then ok, err = nil, errstr("fsync " .. path) end
    C.close(fd)
    if not ok then os.remove(path) end
    return ok, err
end

---BLAKE3-256 of n bytes at p (a string or a pointer), as lowercase hex.
---@param p string|ffi.cdata*
---@param n? integer default #p
---@return string
function _M.blake3_hex(p, n)
    b3.blake3_hasher_init(H)
    b3.blake3_hasher_update(H, p, n or #(p --[[@as string]]))
    return hexdigest(H)
end

---put_chunk(tmpdir, root, hex, data): verify data's BLAKE3 against hex and
---store it. Returns true, or nil, "hash_mismatch", or nil, err.
---@return true|nil ok
---@return string? err
function _M.put_chunk(tmpdir, root, hex, data)
    if _M.blake3_hex(data) ~= hex then return nil, "hash_mismatch" end
    if C.access(chunk_path(root, hex), 0) == 0 then return true end
    local ok, err = mkdir1(tmpdir)
    if not ok then return nil, err end
    local tmp = tmpdir .. "/c-" .. hex:sub(1, 16) .. "-" .. rand_hex()
    ok, err = write_new(tmp, ffi.cast("const uint8_t *", data), #data, true)
    if not ok then return nil, err end
    ok, err = store_file(tmp, root, hex)
    if not ok then os.remove(tmp); return nil, err end
    return true
end

---Is the chunk file there?
function _M.chunk_exists(root, hex)
    return C.access(chunk_path(root, hex), 0) == 0
end

---read_chunk(root, hex, off, len) -> bytes | nil, err
function _M.read_chunk(root, hex, off, len)
    local path = chunk_path(root, hex)
    local fd = C.open(path, O_RDONLY + O_CLOEXEC)
    if fd < 0 then return nil, errstr("open " .. path) end
    if off > 0 and C.lseek(fd, off, SEEK_SET) < 0 then
        local err = errstr("lseek")
        C.close(fd)
        return nil, err
    end
    rbuf = rbuf or ffi.new("uint8_t[?]", RBUF_SZ)
    local got = 0
    while got < len do
        local n = C.read(fd, rbuf + got, len - got)
        if n < 0 then
            if ffi.errno() ~= EINTR then
                local err = errstr("read " .. path)
                C.close(fd)
                return nil, err
            end
        elseif n == 0 then
            break
        else
            got = got + tonumber(n)
        end
    end
    C.close(fd)
    if got < len then return nil, "short chunk " .. path end
    return ffi.string(rbuf, len)
end

---Remove a chunk file (GC). A missing file is not an error.
function _M.unlink_chunk(root, hex)
    local ok, err, code = os.remove(chunk_path(root, hex))
    if not ok and code ~= ENOENT then return nil, err end
    return true
end

---chunk_buffer(data) -> {{hex, len}, ...}: FastCDC + BLAKE3 over a whole
---buffer (the single-request upload).
function _M.chunk_buffer(data)
    local c = chunker.new()
    local p = ffi.cast("const uint8_t *", data)
    local list, off = {}, 0
    local ends = c:update(data)
    local last = c:finish()
    if last > 0 then ends[#ends + 1] = #data end
    for _, e in ipairs(ends) do
        list[#list + 1] = { _M.blake3_hex(p + off, e - off), e - off }
        off = e
    end
    return list
end

---Whole-file BLAKE3 over chunk files in order (a client-claimed blake3).
function _M.hash_chunks(root, list)
    local h = ffi.new("blake3_hasher") --[[@as blake3_hasher]]
    b3.blake3_hasher_init(h)
    for _, c in ipairs(list) do
        local data, err = _M.read_chunk(root, c[1], 0, c[2])
        if not data then return nil, err end
        b3.blake3_hasher_update(h, data, #data)
    end
    return hexdigest(h)
end

-- small files (thumbnails) ----------------------------------------------

---write_file(dir, path, data): atomic replace (tmp + rename), makes dir.
function _M.write_file(dir, path, data)
    local ok, err = mkdir1(dir:match("^(.*)/[^/]+$") or dir)
    if ok then ok, err = mkdir1(dir) end
    if not ok then return nil, err end
    local tmp = path .. ".tmp" .. rand_hex()
    ok, err = write_new(tmp, ffi.cast("const uint8_t *", data), #data, false)
    if not ok then return nil, err end
    local rok, rerr = os.rename(tmp, path)
    if not rok then os.remove(tmp); return nil, rerr end
    return true
end

function _M.read_file(path)
    local f, err = io.open(path, "rb")
    if not f then return nil, err end
    local d = f:read("*a")
    f:close()
    return d
end

function _M.remove(path)
    os.remove(path)
    return true
end

-- tus ---------------------------------------------------------------------

local function tus_paths(tmpdir, id)
    local b = tmpdir .. "/" .. id
    return b .. ".part", b .. ".st", b .. ".lst"
end

local function fresh_state(offset)
    ffi.fill(TS, TSZ)
    ffi.copy(TS.magic, MAGIC, 8)
    TS.offset = offset
    TS.chunk_start = offset
    b3.blake3_hasher_init(TS.h)
    chunker.init_state(TS.cdc)
    return ffi.string(TS, TSZ)
end

local function save_state(stpath, state)
    local tmp = stpath .. ".tmp"
    local ok, err = write_new(tmp, ffi.cast("const uint8_t *", state), #state, false)
    if not ok then return nil, err end
    local rok, rerr = os.rename(tmp, stpath)
    if not rok then return nil, rerr end
    return true
end

local function load_state(stpath)
    local f = io.open(stpath, "rb")
    local s = f and f:read("*a")
    if f then f:close() end
    if not s or #s ~= TSZ or s:sub(1, 8) ~= MAGIC then return nil, "bad state file " .. stpath end
    ffi.copy(TS, s, TSZ)
    return s, tonumber(TS.offset), tonumber(TS.chunk_start)
end

-- The completed chunks: whole "<64 hex> <len>" lines only (a torn last
-- line after a crash is ignored).
local function read_lst(lst)
    local list, total = {}, 0
    local f = io.open(lst, "rb")
    if not f then return list, 0 end
    for line in f:lines() do
        local hex, len = line:match("^(%x+) (%d+)$")
        if not hex or #hex ~= 64 then break end
        list[#list + 1] = { hex, tonumber(len) }
        total = total + tonumber(len)
    end
    f:close()
    return list, total
end

---tus_create(tmpdir, id): an empty upload.
function _M.tus_create(tmpdir, id)
    local ok, err = mkdir1(tmpdir)
    if not ok then return nil, err end
    local part, stp, lst = tus_paths(tmpdir, id)
    for _, p in ipairs({ part, lst }) do
        local fd = C.open(p, O_WRONLY + O_CREAT + O_EXCL + O_CLOEXEC, ffi.new("int", 416))
        if fd < 0 then return nil, errstr("create " .. p) end
        C.close(fd)
    end
    return save_state(stp, fresh_state(0))
end

---tus_begin(tmpdir, id) -> fd, offset, state | nil, err
---Opens the current chunk's part file for appending. Nothing is fsynced per
---PATCH, so after a crash the state file, the part file and the chunk list
---can disagree. Consistent means: the listed chunks end where the current
---chunk starts, and the part file holds at least offset - chunk_start
---bytes (extra bytes were never hashed and are cut off). Anything else
---restarts the upload at the end of the last listed chunk (each listed
---chunk is durable: its line is written after the chunk is stored); the
---client resends from that offset, which tus allows. A missing or torn
---state file (a power cut after its unsynced rename can leave it empty)
---is one more such case.
function _M.tus_begin(tmpdir, id)
    local part, stp, lst = tus_paths(tmpdir, id)
    local _, total = read_lst(lst)
    local state, offset, cstart = load_state(stp)
    if not state then
        -- forces the restart below: offset - cstart > any part file size
        state, offset, cstart = "", math.huge, total
    end
    local fd = C.open(part, O_WRONLY + O_CREAT + O_CLOEXEC, ffi.new("int", 416))
    if fd < 0 then return nil, errstr("open " .. part) end
    local size = tonumber(C.lseek(fd, 0, SEEK_END))
    local want = offset - cstart
    if total ~= cstart or size < want then
        offset, want = total, 0
        state = fresh_state(total)
        local ok, err = save_state(stp, state)
        if not ok then C.close(fd); return nil, err end
    end
    if size ~= want and C.ftruncate(fd, want) ~= 0 then
        local err = errstr("ftruncate")
        C.close(fd)
        return nil, err
    end
    if C.lseek(fd, want, SEEK_SET) < 0 then
        local err = errstr("lseek")
        C.close(fd)
        return nil, err
    end
    return fd, offset, state
end

---tus_write(fd, state, data, from) -> state, consumed, hex, len | nil, err
---Writes data from byte `from` (0-based) up to the next chunk cut or the
---end. At a cut the part file is fsynced and hex, len are the chunk's
---BLAKE3 and length; the caller calls tus_store().
function _M.tus_write(fd, state, data, from)
    ffi.copy(TS, state, TSZ)
    local p = ffi.cast("const uint8_t *", data) + from
    local n = #data - from
    local cut = chunker.next_cut(TS.cdc, p, n)
    local m = cut or n
    b3.blake3_hasher_update(TS.h, p, m)
    local ok, err = write_all(fd, p, m)
    if not ok then return nil, err end
    TS.offset = TS.offset + m
    local hex, clen
    if cut then
        if SYNC and C.fsync(fd) ~= 0 then return nil, errstr("fsync") end
        hex = hexdigest(TS.h)
        clen = tonumber(TS.offset - TS.chunk_start)
        b3.blake3_hasher_init(TS.h)
        TS.chunk_start = TS.offset
    end
    return ffi.string(TS, TSZ), m, hex, clen
end

---tus_piece(fd, state, data, ctx) -> fd, state, nchunks | nil, err, fd?
---One received piece in one call (one thread-pool hop, one copy of the
---piece): write it, and for every chunk that ends inside it store the
---part file, record and pin the chunk (store.chunk_stored, in this same
---thread) and list it, then go on in a fresh part file. ctx: {tmpdir, id,
---root, db, ns_id, ttl}. On an error the part file is closed (fd nil);
---tus_begin() repairs from the chunk list on the next PATCH.
---@param fd integer
---@param state string
---@param data string
---@param ctx {tmpdir: string, id: string, root: string, db: string, ns_id: integer, ttl: integer}
function _M.tus_piece(fd, state, data, ctx)
    local store = require("drive.store")   -- lazily: store requires fsio
    local from, n, nchunks = 0, #data, 0
    while from < n do
        local ns, m, hex, clen = _M.tus_write(fd, state, data, from)
        if not ns then C.close(fd); return nil, m end
        state, from = ns, from + m
        if hex then
            local nfd, err = _M.tus_store(fd, ctx.tmpdir, ctx.id, ctx.root, hex, true)
            if not nfd then return nil, err end
            local ok
            ok, err = store.chunk_stored(ctx.db, ctx.ns_id, ctx.id, hex, clen, ctx.ttl, ctx.root)
            if ok then ok, err = _M.tus_append(ctx.tmpdir, ctx.id, hex, clen) end
            if not ok then
                C.close(nfd --[[@as integer]])
                return nil, type(err) == "table" and (err.message or err.tag) or err
            end
            fd = nfd --[[@as integer]]
            nchunks = nchunks + 1
        end
    end
    return fd, state, nchunks
end

---tus_final(fd, state) -> hex, len | false: the last, partial chunk at the
---end of the upload (fsynced), or false when the upload ended on a cut.
function _M.tus_final(fd, state)
    ffi.copy(TS, state, TSZ)
    local len = tonumber(TS.offset - TS.chunk_start)
    if len == 0 then return false end
    if SYNC and C.fsync(fd) ~= 0 then return nil, errstr("fsync") end
    return hexdigest(TS.h), len
end

---tus_store(fd, tmpdir, id, root, hex, reopen) -> new fd | true | nil, err
---The part file holds the finished chunk `hex` (already fsynced): move it
---into the store and (reopen) start an empty part file. The caller records
---it (store.chunk_stored) and then lists it (tus_append).
function _M.tus_store(fd, tmpdir, id, root, hex, reopen)
    C.close(fd)
    local part = tus_paths(tmpdir, id)
    local ok, err = store_file(part, root, hex)
    if not ok then return nil, err end
    if not reopen then return true end
    local nfd = C.open(part, O_WRONLY + O_CREAT + O_TRUNC + O_CLOEXEC, ffi.new("int", 416))
    if nfd < 0 then return nil, errstr("create " .. part) end
    return nfd
end

---tus_append(tmpdir, id, hex, len): append a stored, recorded chunk to the
---upload's chunk list (what tus_begin() trusts after a crash).
function _M.tus_append(tmpdir, id, hex, len)
    local _, _, lst = tus_paths(tmpdir, id)
    local line = hex .. " " .. len .. "\n"
    local lfd = C.open(lst, O_WRONLY + O_CREAT + O_APPEND + O_CLOEXEC, ffi.new("int", 416))
    if lfd < 0 then return nil, errstr("open " .. lst) end
    local ok, err = write_all(lfd, ffi.cast("const uint8_t *", line), #line)
    C.close(lfd)
    if not ok then return nil, err end
    return true
end

---tus_save(fd, tmpdir, id, state): end of a PATCH; record the state.
function _M.tus_save(fd, tmpdir, id, state)
    if fd and fd >= 0 then C.close(fd) end
    local _, stp = tus_paths(tmpdir, id)
    return save_state(stp, state)
end

---tus_close(fd): give up on a PATCH without recording anything.
function _M.tus_close(fd)
    if fd and fd >= 0 then C.close(fd) end
    return true
end

---tus_list(tmpdir, id) -> {{hex, len}, ...} the stored chunks, in order.
function _M.tus_list(tmpdir, id)
    local _, _, lst = tus_paths(tmpdir, id)
    return (read_lst(lst))
end

---tus_abort(tmpdir, id): remove an upload's files.
function _M.tus_abort(tmpdir, id)
    local part, stp, lst = tus_paths(tmpdir, id)
    os.remove(part)
    os.remove(stp)
    os.remove(stp .. ".tmp")
    os.remove(lst)
    return true
end

return _M
