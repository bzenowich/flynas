-- drive/fsio.lua: the blocking half of the Drive upload path.
--
-- Every function here touches the disk (open, write, fsync, rename) and
-- takes and returns only strings, numbers, booleans and nil, so that it can
-- run either inline in the nginx worker or in an nginx thread pool through
-- ngx.run_worker_thread (which copies arguments between Lua VMs and allows
-- nothing else). It must not use ngx.*: a worker thread's VM has almost
-- none of it. drive/api.lua picks where each call runs.
--
-- Files are written with write(2) through the FFI, never io.*: DragonFly's
-- stdio splits unbuffered writes into 1 KB write(2) calls, which costs 3x
-- the CPU and forces read-modify-write on HAMMER2 (fileserver-language.md
-- §4.1).
--
-- Hashing: BLAKE3 (C, NEON on the Pi) is updated as each piece is written.
-- The hasher is a plain struct with no pointers, so its bytes are the whole
-- state: between PATCH requests it is kept in a small state file next to
-- the partial upload ("<id>.st": magic, offset, hasher). That avoids reading
-- the file back at the end (a second pass over the array, as slow as the
-- upload itself) and lets any worker, or any thread, continue an upload.
-- The state file, not the data file, is the authority for the offset; see
-- begin() for how a mismatch after a crash is repaired.
local ffi = require("ffi")

ffi.cdef[[
typedef struct { uint32_t cv[8]; uint64_t chunk_counter; uint8_t buf[64];
  uint8_t buf_len; uint8_t blocks_compressed; uint8_t flags; } blake3_chunk_state;
typedef struct { uint32_t key[8]; blake3_chunk_state chunk; uint8_t cv_stack_len;
  uint8_t cv_stack[55 * 32]; } blake3_hasher;
void blake3_hasher_init(blake3_hasher *self);
void blake3_hasher_update(blake3_hasher *self, const void *input, size_t input_len);
void blake3_hasher_finalize(const blake3_hasher *self, uint8_t *out, size_t out_len);
typedef struct { char magic[8]; int64_t offset; blake3_hasher h; } drive_upload_state;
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
local O_RDONLY, O_WRONLY, O_CREAT, O_TRUNC, O_EXCL, O_CLOEXEC =
    0, 1, 0x200, 0x400, 0x800, 0x20000
local SEEK_SET, SEEK_END = 0, 2
local EINTR, ENOENT, EEXIST = 4, 2, 17

local MAGIC = "DRB3v154"   -- BLAKE3 1.5.4 hasher layout; bump if it changes
local HSZ = ffi.sizeof("blake3_hasher") --[[@as integer]]
local H = ffi.new("blake3_hasher") --[[@as blake3_hasher]] -- scratch; no call here yields
local ST = ffi.new("drive_upload_state") --[[@as drive_upload_state]]
local OUT = ffi.new("uint8_t[32]")
local RBUF_SZ = 1048576
local rbuf                              -- read buffer for the recovery path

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

local function fresh_state()
    b3.blake3_hasher_init(H)
    return ffi.string(H, HSZ)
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

-- Write the state file atomically (tmp + rename). Not fsynced: after a
-- crash begin() reconciles it with whatever reached the disk.
local function save_state(stpath, offset, state)
    ffi.copy(ST.magic, MAGIC, 8)
    ST.offset = offset
    ffi.copy(ST.h, state, HSZ)
    local tmp = stpath .. ".tmp"
    local fd = C.open(tmp, O_WRONLY + O_CREAT + O_TRUNC + O_CLOEXEC, ffi.new("int", 384))
    if fd < 0 then return nil, errstr("open " .. tmp) end
    local ok, err = write_all(fd, ffi.cast("const uint8_t *", ST), ffi.sizeof(ST))
    C.close(fd)
    if not ok then return nil, err end
    local rok, rerr = os.rename(tmp, stpath)
    if not rok then return nil, rerr end
    return true
end

local function load_state(stpath)
    local fd = C.open(stpath, O_RDONLY + O_CLOEXEC)
    if fd < 0 then return nil, errstr("open " .. stpath) end
    local n = C.read(fd, ST, ffi.sizeof(ST))
    C.close(fd)
    if n ~= ffi.sizeof(ST) or ffi.string(ST.magic, 8) ~= MAGIC then
        return nil, "bad state file " .. stpath
    end
    return tonumber(ST.offset), ffi.string(ST.h, HSZ)
end

local function mkdir_p1(dir)
    if C.mkdir(dir, 488) ~= 0 and ffi.errno() ~= EEXIST then  -- 0750
        return nil, errstr("mkdir " .. dir)
    end
    return true
end

-- create(tmpdir, part, st): a new, empty upload. Makes tmpdir if needed.
function _M.create(tmpdir, part, stpath)
    local ok, err = mkdir_p1(tmpdir)
    if not ok then return nil, err end
    local fd = C.open(part, O_WRONLY + O_CREAT + O_EXCL + O_CLOEXEC, ffi.new("int", 416))
    if fd < 0 then return nil, errstr("create " .. part) end
    C.close(fd)
    return save_state(stpath, 0, fresh_state())
end

-- begin(part, st) -> fd, offset, state | nil, err
-- Opens the partial file for appending at the offset the state file holds.
-- After a crash the two can disagree, because neither is fsynced per PATCH:
--  * data longer than the offset: the tail was never hashed; cut it off.
--  * data shorter (state reached the disk, data did not): rehash the data
--    that is there from byte 0 and continue from its end. Rare, and the
--    only time an upload is read back.
function _M.begin(part, stpath)
    local offset, state = load_state(stpath)
    if not offset then return nil, state end
    local fd = C.open(part, O_WRONLY + O_CLOEXEC)
    if fd < 0 then return nil, errstr("open " .. part) end
    local size = tonumber(C.lseek(fd, 0, SEEK_END))
    if size > offset then
        if C.ftruncate(fd, offset) ~= 0 then
            local err = errstr("ftruncate")
            C.close(fd)
            return nil, err
        end
    elseif size < offset then
        local rfd = C.open(part, O_RDONLY + O_CLOEXEC)
        if rfd < 0 then C.close(fd); return nil, errstr("reopen " .. part) end
        rbuf = rbuf or ffi.new("uint8_t[?]", RBUF_SZ)
        b3.blake3_hasher_init(H)
        local got = 0
        while got < size do
            local n = C.read(rfd, rbuf, RBUF_SZ)
            if n <= 0 then break end
            b3.blake3_hasher_update(H, rbuf, n)
            got = got + tonumber(n)
        end
        C.close(rfd)
        offset, state = got, ffi.string(H, HSZ)
        save_state(stpath, offset, state)
    end
    if C.lseek(fd, offset, SEEK_SET) < 0 then
        local err = errstr("lseek")
        C.close(fd)
        return nil, err
    end
    return fd, offset, state
end

-- write(fd, state, data) -> new state | nil, err
function _M.write(fd, state, data)
    ffi.copy(H, state, HSZ)
    local n = #data
    b3.blake3_hasher_update(H, data, n)
    local ok, err = write_all(fd, ffi.cast("const uint8_t *", data), n)
    if not ok then return nil, err end
    return ffi.string(H, HSZ)
end

-- finish(fd, st, offset, state): end of a PATCH that did not complete the
-- upload. Records the new offset and closes the file.
function _M.finish(fd, stpath, offset, state)
    C.close(fd)
    return save_state(stpath, offset, state)
end

-- close(fd): give up on a PATCH without recording anything.
function _M.close(fd)
    C.close(fd)
    return true
end

-- finalize(fd, part, st, blobroot, state, expect) -> blake3 hex, blob path | nil, err
-- expect: the client's claimed BLAKE3 (Upload-Metadata blake3) or nil. On a
-- mismatch the upload is discarded before it reaches the store and the
-- error is "checksum mismatch".
-- The upload is complete: fsync, then rename into the content-addressed
-- store blobroot/ab/abcdef... (BLAKE3 hex). If that blob already exists the
-- content is a duplicate and the new copy is dropped. Then fsync the
-- directory so the rename itself is durable before the DB row is written.
function _M.finalize(fd, part, stpath, blobroot, state, expect)
    if fd >= 0 then
        if C.fsync(fd) ~= 0 then
            local err = errstr("fsync")
            C.close(fd)
            return nil, err
        end
        C.close(fd)
    end
    ffi.copy(H, state, HSZ)
    local hex = hexdigest(H)
    if expect and expect ~= hex then
        _M.abort(part, stpath)
        return nil, "checksum mismatch", hex
    end
    local dir = blobroot .. "/" .. hex:sub(1, 2)
    local ok, err = mkdir_p1(blobroot)
    if ok then ok, err = mkdir_p1(dir) end
    if not ok then return nil, err end
    local blob = dir .. "/" .. hex
    if C.access(blob, 0) == 0 then
        os.remove(part)                 -- same content already stored
    else
        local rok, rerr = os.rename(part, blob)
        if not rok then return nil, rerr end
        local dfd = C.open(dir, O_RDONLY + O_CLOEXEC)
        if dfd >= 0 then C.fsync(dfd); C.close(dfd) end
    end
    os.remove(stpath)
    return hex, blob
end

-- abort(part, st): termination (tus DELETE), or a failed create.
function _M.abort(part, stpath)
    os.remove(part)
    os.remove(stpath)
    os.remove(stpath .. ".tmp")
    return true
end

-- unlink(path): drop a blob nobody references any more.
function _M.unlink(path)
    local ok, err, code = os.remove(path)
    if not ok and code ~= ENOENT then return nil, err end
    return true
end

-- empty_state(): the hasher of zero bytes (Upload-Length: 0).
function _M.empty_state()
    return fresh_state()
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

return _M
