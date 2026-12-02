-- drive/v1.lua: the native Drive API, /drive/v1/... (docs/drive-api.md is
-- the contract; section numbers below refer to it).
--
-- Metadata calls are POST + JSON and run one drive/store.lua function each
-- (one SQLite transaction). Content calls stream chunk files through
-- drive/fsio.lua. Both go through drive/io.lua (thread pool or inline).
-- Errors are {"error": {"tag", "message", ...}} with the status of §12.
local ffi = require("ffi")
local cjson = require("cjson").new()
local cfg = require("drive.config")
local dio = require("drive.io")
local dauth = require("drive.auth")
local chunker = require("drive.chunker")
local fsio = require("drive.fsio")

cjson.encode_number_precision(14)   -- the most stock lua-cjson takes: exact to 1e14 (ms times, sizes < 90 TB)
cjson.decode_max_depth(64)

-- Empty tables must encode as [] (every empty table in a response is a
-- list: entries, need, thumbnails...). Stock lua-cjson 2.1 (h2dev) has no
-- array_mt / encode_empty_table_as_object, so they are swapped for a
-- marker string that cannot occur in names (control characters are
-- invalid there) and replaced after encoding.
local EMPTY = "\1[]\1"
local EMPTY_JSON = '"\\u0001%[%]\\u0001"'   -- a gsub pattern
-- Entries come from drive/store.lua (possibly a thread VM, where cjson.null
-- cannot be made), so the root's parent_id arrives as nil; send null.
local NODE_TAGS = { file = true, folder = true, deleted = true }
local function mark_empty(t)
    if NODE_TAGS[t.tag] and t.parent_id == nil and t.id then t.parent_id = cjson.null end
    for k, v in pairs(t) do
        if type(v) == "table" then
            if next(v) == nil then t[k] = EMPTY else mark_empty(v) end
        end
    end
end
local function encode(obj)
    mark_empty(obj)
    return (cjson.encode(obj):gsub(EMPTY_JSON, "[]"))
end

ffi.cdef[[
unsigned long crc32(unsigned long crc, const unsigned char *buf, unsigned int len);
]]
-- libz.so.3 is base; the unversioned dev link can be missing (the Pi
-- image's /usr/lib/libz.so points at a build-host path).
local zok, zlib = pcall(ffi.load, "z")
if not zok then zlib = ffi.load("libz.so.3") end

local fs, st = dio.fs, dio.st
local locks = ngx.shared.drive_locks
local TTL = (cfg.upload_ttl or 86400) * 1000
local NULL = cjson.null
local HEX64 = "^" .. ("[0-9a-f]"):rep(64) .. "$"
local CSP = "sandbox; default-src 'none'; img-src 'self' data:; media-src 'self'; style-src 'unsafe-inline'"
local MAX_JSON, MAX_START, MAX_PUT = 1048576, 8388608, chunker.MAX

-- per-file error tags -> status (§12)
local STATUS = { bad_request = 400, invalid_name = 400, bad_manifest = 400, chunk_not_in_upload = 400,
    cycle = 400, missing_chunks = 400, not_found = 404, conflict = 409, rev_mismatch = 409,
    not_a_folder = 409, is_a_folder = 409, quota_exceeded = 507, too_large = 413 }

local _M = {}

-- responses -------------------------------------------------------------------

---@return any
local function json_out(obj, status)
    ngx.status = status or 200
    local ctx = ngx.ctx
    if ctx.drive_bump and ngx.status < 300 and locks then
        -- a metadata write committed: wake long-polls on this drive
        locks:incr("seq:" .. ctx.drive_bump, 1, 0)
    end
    ngx.header["Content-Type"] = "application/json"
    ngx.header["Cache-Control"] = "no-store"
    local s = next(obj) == nil and "{}" or encode(obj)
    ngx.header["Content-Length"] = #s
    ngx.print(s)
    return ngx.exit(ngx.status)
end

---Send an API error and end the request.
---@return any
local function fail(status, tag, message, extra)
    local e = { tag = tag, message = message }
    if extra then for k, v in pairs(extra) do e[k] = v end end
    if status == 429 or status == 503 then ngx.header["Retry-After"] = "5" end
    return json_out({ error = e }, status)
end

---The err of a store/fsio call: an API error table or an internal string.
---@return any
local function fail_err(err, what)
    if type(err) == "table" and err.tag then
        local extra = {}
        for k, v in pairs(err) do
            if k ~= "status" and k ~= "tag" and k ~= "message" then extra[k] = v end
        end
        return fail(err.status or STATUS[err.tag] or 400, err.tag, err.message, extra)
    end
    ngx.log(ngx.ERR, "drive ", what or "", ": ", tostring(err))
    local es = tostring(err)
    if es:find("database is locked", 1, true) or es:find("database is busy", 1, true) then
        return fail(503, "unavailable", "the drive is busy; retry")
    end
    if es:find("No space left", 1, true) then
        return fail(507, "quota_exceeded", "the disk is full")
    end
    return fail(500, "internal", "internal error")
end

local function bump(user)
    if locks then locks:incr("seq:" .. user.ns.id, 1, 0) end
end

-- requests --------------------------------------------------------------------

local function strip_nulls(t)
    if type(t) ~= "table" then return t end
    for k, v in pairs(t) do
        if v == NULL then t[k] = nil else strip_nulls(v) end
    end
    return t
end

local function read_body(max)
    local len = tonumber(ngx.var.http_content_length or "")
    if len and len > max then return nil, "too_large" end
    ngx.req.read_body()
    local body = ngx.req.get_body_data()
    if not body then
        local f = ngx.req.get_body_file()
        if f then
            local h = io.open(f, "rb")
            body = h and h:read("*a") or nil
            if h then h:close() end
        end
    end
    body = body or ""
    if #body > max then return nil, "too_large" end
    return body
end

---The JSON request body as a table (or end the request with an error).
---@return table
local function json_body(max)
    local body, err = read_body(max or MAX_JSON)
    if not body then return fail(413, "too_large", "request body too large") end
    if body == "" then return {} end
    local ok, obj = pcall(cjson.decode, body)
    if not ok or type(obj) ~= "table" then return fail(400, "bad_request", "body is not a JSON object") end
    return strip_nulls(obj)
end

local TYPES = { path = "string", id = "string", from_path = "string", from_id = "string",
    to_path = "string", recursive = "boolean", parents = "boolean", autorename = "boolean",
    limit = "number", cursor = "string", if_rev = "string", rev = "string", query = "string",
    kind = "string", name = "string", entries = "table", indexes = "table", files = "table",
    scopes = "table", expires = "number" }

local function check_types(args)
    for k, v in pairs(args) do
        local t = TYPES[k]
        if t and type(v) ~= t then
            return fail(400, "bad_request", k .. " must be a " .. t)
        end
    end
    return args
end

local function clamp_limit(v, def, max)
    if v == nil then return def end
    v = math.floor(v)
    if v < 1 then return 1 end
    return v > max and max or v
end

local function encode_cursor(t)
    return (ngx.encode_base64(encode(t)):gsub("+", "-"):gsub("/", "_"):gsub("=", ""))
end

local function decode_cursor(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("-", "+"):gsub("_", "/")
    s = s .. ("="):rep((4 - #s % 4) % 4)
    local raw = ngx.decode_base64(s)
    if not raw then return nil end
    local ok, t = pcall(cjson.decode, raw)
    if not ok or type(t) ~= "table" or type(t.s) ~= "number" or type(t.q) ~= "number" then return nil end
    t.r = t.r == true
    if t.a ~= nil and (type(t.a) ~= "table" or #t.a ~= 2) then return nil end
    return t
end

-- The first value of a query argument (repeated ones come as a table).
local function qarg(q, k)
    local v = q[k]
    if type(v) == "table" then v = v[1] end
    if v == true then v = "" end
    return v
end

local function target_args(q)
    return { id = qarg(q, "id"), path = qarg(q, "path"), rev = qarg(q, "rev") }
end

local function run(fn, ...)
    local r, err = st(fn, ...)
    if r == nil then return fail_err(err, fn) end
    return r
end

-- §2 session and tokens ---------------------------------------------------------

local function session(user)
    return json_out({ user = { id = user.id, username = user.username, is_admin = user.is_admin == 1 },
        csrf = user.cookie and dauth.csrf(user.cookie) or nil })
end

local function token_create(user)
    local a = check_types(json_body())
    if type(a.name) ~= "string" or #a.name < 1 or #a.name > 100 then
        return fail(400, "bad_request", "name: 1-100 characters")
    end
    local valid = {}
    for _, s in ipairs(dauth.SCOPES) do valid[s] = true end
    local scopes = a.scopes or { "files.read", "files.write" }
    if #scopes == 0 then return fail(400, "bad_request", "scopes must not be empty") end
    for _, s in ipairs(scopes) do
        if not valid[s] then return fail(400, "bad_request", "unknown scope: " .. tostring(s)) end
    end
    if a.expires and a.expires <= ngx.now() * 1000 then
        return fail(400, "bad_request", "expires is in the past")
    end
    local f = assert(io.open("/dev/urandom", "rb"))
    local raw = f:read(32)
    f:close()
    local tok = "fdt_" .. ngx.encode_base64(raw):gsub("+", "-"):gsub("/", "_"):gsub("=", "")
    local r = run("token_create", user.id, a.name, scopes, a.expires, fsio.blake3_hex(tok))
    r.token = tok
    if r.expires == nil then r.expires = cjson.null end
    if r.last_used == nil then r.last_used = cjson.null end
    return json_out(r)
end

local function token_list(user)
    json_body()
    local ts = run("token_list", user.id)
    for _, t in ipairs(ts) do
        if t.expires == nil then t.expires = cjson.null end
        if t.last_used == nil then t.last_used = cjson.null end
    end
    return json_out({ tokens = ts })
end

local function token_revoke(user)
    local a = check_types(json_body())
    return json_out(run("token_revoke", user.id, a.id))
end

-- §4 metadata ---------------------------------------------------------------------

local function list_out(r)
    local cur = encode_cursor(r.cursor)
    return json_out({ entries = r.entries, cursor = cur, has_more = r.has_more })
end

local function files_list(user)
    local a = check_types(json_body())
    return list_out(run("list", user.ns, a, clamp_limit(a.limit, 500, 2000)))
end

local function files_list_continue(user)
    local a = check_types(json_body())
    local cur = decode_cursor(a.cursor)
    if not cur then return fail(400, "bad_request", "invalid cursor") end
    return list_out(run("list_continue", user.ns, cur, clamp_limit(a.limit, 500, 2000)))
end

local function latest_cursor(user)
    local a = check_types(json_body())
    return json_out({ cursor = encode_cursor(run("latest_cursor", user.ns, a)) })
end

local function simple(fn, with_user)
    return function(user)
        local a = check_types(json_body())
        local r
        if with_user then r = run(fn, user.ns, user.id, a) else r = run(fn, user.ns, a) end
        return json_out(r)
    end
end

local BATCH = { move = "move", copy = "copy", delete = "delete" }

local function batch(op)
    return function(user)
        local a = check_types(json_body())
        if type(a.entries) ~= "table" then return fail(400, "bad_request", "entries must be an array") end
        if #a.entries > 1000 then return fail(413, "too_many_entries", "at most 1000 entries") end
        local out = {}
        for i, item in ipairs(a.entries) do
            local r, err
            if type(item) ~= "table" then
                err = { tag = "bad_request", message = "entry is not an object" }
            elseif op == "copy" then
                r, err = st("copy", user.ns, user.id, item)
            else
                r, err = st(BATCH[op], user.ns, item)
            end
            if r then
                out[i] = { tag = "ok", entry = r }
            else
                if type(err) ~= "table" then
                    ngx.log(ngx.ERR, "drive batch ", op, ": ", tostring(err))
                    err = { tag = "internal", message = "internal error" }
                end
                out[i] = { tag = "error", error = { tag = err.tag, message = err.message } }
            end
        end
        return json_out({ entries = out })
    end
end

-- §10 trash, versions, search, usage ------------------------------------------------

local function list_trash(user)
    local a = check_types(json_body())
    local after
    if a.cursor then
        local ok, t = pcall(cjson.decode, ngx.decode_base64((a.cursor:gsub("-", "+"):gsub("_", "/")
            .. ("="):rep((4 - #a.cursor % 4) % 4))) or "")
        if not ok or type(t) ~= "table" or #t ~= 2 then return fail(400, "bad_request", "invalid cursor") end
        after = t
    end
    local r = run("list_trash", user.ns, clamp_limit(a.limit, 500, 2000), after)
    return json_out({ entries = r.entries, has_more = r.has_more,
        cursor = r.after and encode_cursor(r.after) or nil })
end

local function list_revisions(user)
    local a = check_types(json_body())
    local r = run("list_revisions", user.ns, a, clamp_limit(a.limit, 100, 1000))
    local ids = {}
    for _, e in ipairs(r.entries) do ids[#ids + 1] = e.author_id end
    local names = dauth.usernames(ids)
    for _, e in ipairs(r.entries) do
        e.author = names[e.author_id]
        e.author_id = nil
    end
    return json_out(r)
end

local function search(user)
    local a = check_types(json_body())
    if type(a.query) ~= "string" or #a.query == 0 or #a.query > 100 then
        return fail(400, "bad_request", "query: 1-100 characters")
    end
    if a.kind ~= nil and a.kind ~= "file" and a.kind ~= "folder" then
        return fail(400, "bad_request", "kind must be file or folder")
    end
    return json_out(run("search", user.ns, a, clamp_limit(a.limit, 100, 1000)))
end

local function space_usage(user)
    json_body()
    local u = run("usage", user.ns)
    return json_out({ used = u.used, quota = u.quota or cjson.null, current = u.current, versions = u.versions,
        trash = u.trash })
end

-- §6 upload -------------------------------------------------------------------------

local function upload_start(user)
    local a = check_types(json_body(MAX_START))
    if type(a.files) ~= "table" or #a.files == 0 then
        return fail(400, "bad_request", "files must be a non-empty array")
    end
    if #a.files > 1000 then return fail(413, "too_many_files", "at most 1000 files per upload") end
    return json_out(run("upload_start", user.ns, user.id, a.files, "api", TTL, false))
end

local function upload_status(user, id)
    return json_out(run("upload_status", user.ns, id))
end

local function upload_cancel(user, id)
    json_body()
    return json_out(run("upload_cancel", user.ns, id))
end

local function upload_finish(user, id)
    local a = check_types(json_body())
    local r = run("finish", user.ns, user.id, id, a.indexes)
    bump(user)
    return json_out(r)
end

local function chunk_put(user, id, hash)
    local len = tonumber(ngx.var.http_content_length or "")
    if not len then return fail(400, "bad_request", "Content-Length required") end
    if len > MAX_PUT then return fail(413, "too_large", "chunks are at most 4194304 bytes") end
    local info = run("chunk_check", user.ns, id, hash)
    if info.have then return ngx.exit(204) end
    local body = read_body(MAX_PUT)
    if not body then return fail(413, "too_large", "chunks are at most 4194304 bytes") end
    if #body ~= info.len then
        return fail(422, "length_mismatch", "the body is " .. #body .. " bytes, the manifest says " .. info.len)
    end
    local ok, err = fs("put_chunk", cfg.tmp, cfg.chunks, hash, body)
    if not ok then
        if err == "hash_mismatch" then return fail(422, "hash_mismatch", "the body's BLAKE3 is not " .. hash) end
        return fail_err(err, "put_chunk")
    end
    run("chunk_stored", user.ns.id, id, hash, #body, TTL)
    return ngx.exit(204)
end

-- §6.2 single-request upload
local function content_put(user)
    local q = ngx.req.get_uri_args()
    local data = read_body(MAX_PUT)
    if not data then return fail(413, "too_large", "use upload/start for files over 4194304 bytes") end
    local list = fs("chunk_buffer", data)
    local claimed = ngx.var.http_drive_content_hash
    local spec = { path = qarg(q, "path"), size = #data, mtime = tonumber(qarg(q, "mtime") or ""),
        chunks = list, mode = qarg(q, "mode"), if_rev = qarg(q, "if_rev"),
        autorename = qarg(q, "autorename") == "1" }
    if claimed then
        local h = fsio.blake3_hex(chunker.pack_manifest(list))
        if claimed ~= h then return fail(422, "hash_mismatch", "Drive-Content-Hash does not match the body") end
    end
    local r = run("upload_start", user.ns, user.id, { spec }, "put", TTL, true)
    local f = r.files[1]
    if f.status ~= "ok" then
        st("upload_cancel", user.ns, r.upload_id)
        return fail(STATUS[f.error.tag] or 400, f.error.tag, f.error.message)
    end
    local off, need = 0, {}
    for _, h in ipairs(r.need) do need[h] = true end
    for _, ch in ipairs(list) do
        if need[ch[1]] then
            need[ch[1]] = nil
            local ok, err = fs("put_chunk", cfg.tmp, cfg.chunks, ch[1], data:sub(off + 1, off + ch[2]))
            if ok then ok, err = st("chunk_stored", user.ns.id, r.upload_id, ch[1], ch[2], TTL) end
            if not ok then
                st("upload_cancel", user.ns, r.upload_id)
                return fail_err(err, "content_put")
            end
        end
        off = off + ch[2]
    end
    local fin = run("finish", user.ns, user.id, r.upload_id, nil)
    bump(user)
    local res = fin.files[1]
    if res.tag ~= "ok" then return fail(STATUS[res.error.tag] or 400, res.error.tag, res.error.message) end
    return json_out(res.entry)
end

-- §7 download -----------------------------------------------------------------------

local function content_headers()
    ngx.header["X-Content-Type-Options"] = "nosniff"
    ngx.header["Content-Security-Policy"] = CSP
end

-- Send byte range [a, b] (inclusive) of a chunk list. With the thread pool
-- the next chunk is read while the current one is sent.
local function send_range(chunks, a, b)
    local pieces, pos = {}, 0
    for _, ch in ipairs(chunks) do
        local cs, ce = pos, pos + ch[2] - 1
        if ce >= a and cs <= b then
            local off = math.max(a, cs) - cs
            pieces[#pieces + 1] = { ch[1], off, math.min(b, ce) - cs - off + 1 }
        end
        pos = pos + ch[2]
        if pos > b then break end
    end
    local function read(p) return fs("read_chunk", cfg.chunks, p[1], p[2], p[3]) end
    local ahead = dio.threaded()
    local pending
    for i, p in ipairs(pieces) do
        local data, err
        if pending then
            local ok
            ok, data, err = ngx.thread.wait(pending)
            if not ok then data, err = nil, data end
            pending = nil
        else
            data, err = read(p)
        end
        if ahead and pieces[i + 1] then pending = ngx.thread.spawn(read, pieces[i + 1]) end
        if not data then
            ngx.log(ngx.ERR, "drive read ", p[1], ": ", tostring(err))
            if pending then ngx.thread.kill(pending) end
            return ngx.exit(ngx.ERROR)
        end
        ngx.print(data)
        local ok = ngx.flush(true)
        if not ok then
            if pending then ngx.thread.kill(pending) end
            return ngx.exit(ngx.OK)
        end
    end
    return ngx.exit(ngx.OK)
end

local function parse_range(h, size)
    if not h then return nil end
    local spec = h:match("^%s*bytes%s*=%s*(.-)%s*$")
    if not spec or spec:find(",", 1, true) then return nil end
    local s, e = spec:match("^(%d*)%-(%d*)$")
    if not s or (s == "" and e == "") then return nil end
    local a, b
    if s == "" then
        local n = tonumber(e)
        if n == 0 then return false end
        a, b = math.max(0, size - n), size - 1
    else
        a = tonumber(s)
        b = e == "" and size - 1 or math.min(tonumber(e) --[[@as number]], size - 1)
        if a > b or a >= size then return false end
    end
    if size == 0 then return false end
    return a, b
end

local function disposition(name, attach)
    return (attach and "attachment" or "inline") .. "; filename*=UTF-8''" .. ngx.escape_uri(name)
end

local function content_get(user)
    local q = ngx.req.get_uri_args()
    local info = run("content_info", user.ns, target_args(q))
    local etag = '"' .. info.content_hash .. '"'
    content_headers()
    ngx.header["Accept-Ranges"] = "bytes"
    ngx.header["ETag"] = etag
    ngx.header["Last-Modified"] = ngx.http_time(math.floor(info.server_modified / 1000))
    ngx.header["Drive-Content-Hash"] = info.content_hash
    ngx.header["Drive-Rev"] = info.rev
    ngx.header["Cache-Control"] = qarg(q, "rev") and "private, max-age=31536000, immutable" or "private, no-cache"
    if ngx.var.http_if_none_match == etag then return ngx.exit(304) end
    ngx.header["Content-Type"] = info.mime
    ngx.header["Content-Disposition"] = disposition(info.name, qarg(q, "dl") == "1")
    local size = info.size
    local a, b = 0, size - 1
    local ir = ngx.var.http_if_range
    if not ir or ir == etag then
        local ra, rb = parse_range(ngx.var.http_range, size)
        if ra == false then
            ngx.header["Content-Range"] = "bytes */" .. size
            ngx.header["Content-Type"] = nil
            return ngx.exit(416)
        end
        if ra then
            a, b = ra, rb
            ngx.status = 206
            ngx.header["Content-Range"] = "bytes " .. a .. "-" .. b .. "/" .. size
        end
    end
    ngx.header["Content-Length"] = b - a + 1
    if ngx.req.get_method() == "HEAD" or size == 0 then return ngx.exit(ngx.status) end
    return send_range(info.chunks, a, b)
end

local function get_manifest(user)
    local a = check_types(json_body())
    return json_out(run("get_manifest", user.ns, a))
end

local function chunk_get(user, hash)
    local size = run("chunk_size", user.ns, hash)
    local etag = '"' .. hash .. '"'
    content_headers()
    ngx.header["Cache-Control"] = "private, max-age=31536000, immutable"
    ngx.header["ETag"] = etag
    if ngx.var.http_if_none_match == etag then return ngx.exit(304) end
    local data, err = fs("read_chunk", cfg.chunks, hash, 0, size)
    if not data then return fail_err(err, "chunk read") end
    ngx.header["Content-Type"] = "application/octet-stream"
    ngx.header["Content-Length"] = #data
    if ngx.req.get_method() ~= "HEAD" then ngx.print(data) end
    return ngx.exit(200)
end

-- §7.3 zip -----------------------------------------------------------------------

local function u16(n) return string.char(n % 256, math.floor(n / 256) % 256) end
local function u32(n)
    return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256,
        math.floor(n / 16777216) % 256)
end
local function u64(n) return u32(n % 4294967296) .. u32(math.floor(n / 4294967296)) end

local function dos_time(ms)
    local t = os.date("!*t", math.floor((ms or 0) / 1000))
    if t.year < 1980 then return 0, 33 end
    return t.hour * 2048 + t.min * 32 + math.floor(t.sec / 2),
        (t.year - 1980) * 512 + t.month * 32 + t.day
end

local function download_zip(user)
    local q = ngx.req.get_uri_args(1100)
    local ids = q.id
    if type(ids) == "string" then ids = { ids } end
    if type(ids) ~= "table" or #ids == 0 then return fail(400, "bad_request", "id required") end
    if #ids > 1000 then return fail(413, "too_large", "at most 1000 ids") end
    local z = run("zip_list", user.ns, ids, 100000)
    local zname = (z.name and (z.name .. ".zip")) or qarg(q, "name") or "download.zip"
    content_headers()
    ngx.header["Content-Type"] = "application/zip"
    ngx.header["Cache-Control"] = "private, no-cache"
    ngx.header["Content-Disposition"] = disposition(zname, true)
    if ngx.req.get_method() == "HEAD" then return ngx.exit(200) end
    local off, central = 0, {}
    local function out(s)
        ngx.print(s)
        off = off + #s
    end
    for _, it in ipairs(z.items) do
        local tm, dt = dos_time(it.mtime)
        local z64 = it.size >= 0xFFFFFFFF
        local flags = it.dir and 0x0800 or 0x0808
        local extra = z64 and (u16(1) .. u16(16) .. u64(0) .. u64(0)) or ""
        local hoff = off
        out(u32(0x04034b50) .. u16(z64 and 45 or 20) .. u16(flags) .. u16(0) .. u16(tm) .. u16(dt) ..
            u32(0) .. (z64 and (u32(0xFFFFFFFF) .. u32(0xFFFFFFFF)) or (u32(0) .. u32(0))) ..
            u16(#it.path) .. u16(#extra) .. it.path .. extra)
        local crc = 0
        if not it.dir then
            local pos = 0
            for _, ch in ipairs(it.chunks) do
                local data, err = fs("read_chunk", cfg.chunks, ch[1], 0, ch[2])
                if not data then
                    ngx.log(ngx.ERR, "drive zip read ", ch[1], ": ", tostring(err))
                    return ngx.exit(ngx.ERROR)
                end
                crc = tonumber(zlib.crc32(crc, data, #data)) --[[@as integer]]
                out(data)
                pos = pos + #data
                if not ngx.flush(true) then return ngx.exit(ngx.OK) end
            end
            out(u32(0x08074b50) .. u32(crc) .. (z64 and (u64(it.size) .. u64(it.size))
                or (u32(it.size) .. u32(it.size))))
        end
        central[#central + 1] = { it = it, crc = crc, off = hoff, tm = tm, dt = dt, flags = flags }
    end
    local cd_start = off
    for _, ce in ipairs(central) do
        local it = ce.it
        local big_size, big_off = it.size >= 0xFFFFFFFF, ce.off >= 0xFFFFFFFF
        local extra = ""
        if big_size or big_off then
            extra = (big_size and (u64(it.size) .. u64(it.size)) or "") .. (big_off and u64(ce.off) or "")
            extra = u16(1) .. u16(#extra) .. extra
        end
        local attr = it.dir and (0x10 + 16877 * 65536) or (33188 * 65536)   -- 040755 / 0100644
        out(u32(0x02014b50) .. u16(0x0300 + 45) .. u16((big_size or big_off) and 45 or 20) .. u16(ce.flags) ..
            u16(0) .. u16(ce.tm) .. u16(ce.dt) .. u32(ce.crc) ..
            (big_size and (u32(0xFFFFFFFF) .. u32(0xFFFFFFFF)) or (u32(it.size) .. u32(it.size))) ..
            u16(#it.path) .. u16(#extra) .. u16(0) .. u16(0) .. u16(0) .. u32(attr) ..
            u32(big_off and 0xFFFFFFFF or ce.off) .. it.path .. extra)
    end
    local cd_size, n = off - cd_start, #central
    if n >= 0xFFFF or cd_start >= 0xFFFFFFFF or cd_size >= 0xFFFFFFFF then
        local z64eocd = off
        out(u32(0x06064b50) .. u64(44) .. u16(45) .. u16(45) .. u32(0) .. u32(0) .. u64(n) .. u64(n) ..
            u64(cd_size) .. u64(cd_start))
        out(u32(0x07064b50) .. u32(0) .. u64(z64eocd) .. u32(1))
    end
    out(u32(0x06054b50) .. u16(0) .. u16(0) .. u16(math.min(n, 0xFFFF)) .. u16(math.min(n, 0xFFFF)) ..
        u32(math.min(cd_size, 0xFFFFFFFF)) .. u32(math.min(cd_start, 0xFFFFFFFF)) .. u16(0))
    return ngx.exit(ngx.OK)
end

-- §8 thumbnails -------------------------------------------------------------------

local THUMB_MAX = { [256] = 65536, [2048] = 1048576 }
local THUMB_TYPES = { ["image/webp"] = true, ["image/jpeg"] = true, ["image/png"] = true }

local function thumb_args(q)
    local size = tonumber(qarg(q, "size") or "")
    if not THUMB_MAX[size] then return fail(400, "bad_request", "size must be 256 or 2048") end
    if not qarg(q, "id") then return fail(400, "bad_request", "id required") end
    return { id = qarg(q, "id"), rev = qarg(q, "rev"), size = size }
end

local function thumb_put(user)
    local q = ngx.req.get_uri_args()
    local a = thumb_args(q)
    local ctype = (ngx.var.http_content_type or ""):match("^%s*([^;%s]+)")
    if not THUMB_TYPES[ctype] then
        return fail(415, "unsupported_media_type", "thumbnails are image/webp, image/jpeg or image/png")
    end
    local body = read_body(THUMB_MAX[a.size])
    if not body then return fail(413, "too_large", "thumbnail too large for size " .. a.size) end
    if #body == 0 then return fail(400, "bad_request", "empty body") end
    run("thumb_put", user.ns, a, ctype, body)
    bump(user)
    return ngx.exit(204)
end

local function thumb_get(user)
    local q = ngx.req.get_uri_args()
    local a = thumb_args(q)
    local t = run("thumb_get", user.ns, a)
    local etag = '"' .. t.content_hash .. "-" .. a.size .. '"'
    content_headers()
    ngx.header["ETag"] = etag
    ngx.header["Cache-Control"] = a.rev and "private, max-age=31536000, immutable" or "private, no-cache"
    if ngx.var.http_if_none_match == etag then return ngx.exit(304) end
    ngx.header["Content-Type"] = t.mime
    ngx.header["Content-Length"] = #t.bytes
    if ngx.req.get_method() ~= "HEAD" then ngx.print(t.bytes) end
    return ngx.exit(200)
end

-- §5 longpoll ----------------------------------------------------------------------

local function longpoll(user)
    local q = ngx.req.get_uri_args()
    local cur = decode_cursor(qarg(q, "cursor"))
    if not cur then return fail(400, "bad_request", "invalid cursor") end
    local timeout = tonumber(qarg(q, "timeout") or "") or 60
    timeout = math.max(30, math.min(300, timeout))
    local key = "seq:" .. user.ns.id
    local seen = locks and locks:get(key) or 0
    if run("has_changes", user.ns, cur) then return json_out({ changes = true }) end
    local deadline = ngx.now() + timeout
    while ngx.now() < deadline do
        ngx.sleep(1)
        local v = locks and locks:get(key) or 0
        if v ~= seen then
            seen = v
            if run("has_changes", user.ns, cur) then return json_out({ changes = true }) end
        end
    end
    return json_out({ changes = false })
end

-- routing ------------------------------------------------------------------------

local R, W, T = "files.read", "files.write", "tokens"

local ROUTES = {
    ["session"] = { GET = { session } },
    ["tokens/create"] = { POST = { token_create, T } },
    ["tokens/list"] = { POST = { token_list, T } },
    ["tokens/revoke"] = { POST = { token_revoke, T } },
    ["files/get_metadata"] = { POST = { simple("get_metadata"), R } },
    ["files/list"] = { POST = { files_list, R } },
    ["files/list/continue"] = { POST = { files_list_continue, R } },
    ["files/list/get_latest_cursor"] = { POST = { latest_cursor, R } },
    ["files/create_folder"] = { POST = { simple("create_folder"), W, true } },
    ["files/move"] = { POST = { simple("move"), W, true } },
    ["files/copy"] = { POST = { simple("copy", true), W, true } },
    ["files/delete"] = { POST = { simple("delete"), W, true } },
    ["files/move_batch"] = { POST = { batch("move"), W, true } },
    ["files/copy_batch"] = { POST = { batch("copy"), W, true } },
    ["files/delete_batch"] = { POST = { batch("delete"), W, true } },
    ["files/list_trash"] = { POST = { list_trash, R } },
    ["files/restore"] = { POST = { simple("restore"), W, true } },
    ["files/purge"] = { POST = { simple("purge"), W, true } },
    ["files/empty_trash"] = { POST = { simple("empty_trash"), W, true } },
    ["files/list_revisions"] = { POST = { list_revisions, R } },
    ["files/restore_revision"] = { POST = { simple("restore_revision", true), W, true } },
    ["files/get_manifest"] = { POST = { get_manifest, R } },
    ["files/search"] = { POST = { search, R } },
    ["users/get_space_usage"] = { POST = { space_usage, R } },
    ["upload/start"] = { POST = { upload_start, W } },
    ["files/content"] = { GET = { content_get, R }, HEAD = { content_get, R }, PUT = { content_put, W } },
    ["files/download_zip"] = { GET = { download_zip, R }, HEAD = { download_zip, R } },
    ["files/thumbnail"] = { GET = { thumb_get, R }, HEAD = { thumb_get, R }, PUT = { thumb_put, W } },
    ["changes/longpoll"] = { GET = { longpoll, R } },
}

local function route(path)
    local r = ROUTES[path]
    if r then return r end
    local id, rest = path:match("^upload/(u_%x+)(.*)$")
    if id then
        if rest == "" then return { GET = { upload_status, W } }, id end
        if rest == "/finish" then return { POST = { upload_finish, W } }, id end
        if rest == "/cancel" then return { POST = { upload_cancel, W } }, id end
        local h = rest:match("^/chunk/(.+)$")
        if h then
            if not h:match(HEX64) then return { PUT = { function() return fail(400, "bad_request", "bad hash") end, W } } end
            return { PUT = { chunk_put, W } }, id, h
        end
    end
    local h = path:match("^chunks/(.+)$")
    if h then
        if not h:match(HEX64) then return { GET = { function() return fail(404, "not_found", "no such chunk") end, R } } end
        return { GET = { chunk_get, R }, HEAD = { chunk_get, R } }, h
    end
    return nil
end

function _M.handle()
    local path = ngx.var.uri:match("^/drive/v1/(.-)/*$") or ""
    local r, p1, p2 = route(path)
    if not r then return fail(404, "not_found", "no such endpoint") end
    local method = ngx.req.get_method()
    local h = r[method]
    if not h then
        local allow = {}
        for m in pairs(r) do allow[#allow + 1] = m end
        ngx.header["Allow"] = table.concat(allow, ", ")
        return fail(405, "method_not_allowed", method .. " not allowed here")
    end
    local user, status, tag, msg = dauth.authenticate()
    if not user then return fail(status, tag, msg) end
    if h[2] and not user.scopes[h[2]] then
        return fail(403, "scope", "this token lacks the " .. h[2] .. " scope")
    end
    if h[3] then ngx.ctx.drive_bump = user.ns.id end   -- json_out() bumps on success
    return h[1](user, p1, p2)
end

return _M
