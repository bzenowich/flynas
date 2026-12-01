-- drive/api.lua: the Drive data path, /drive/api/... (docs/drive.md).
--
--   OPTIONS /drive/api/tus             tus discovery (no auth)
--   POST    /drive/api/tus             tus creation: Upload-Length, Upload-Metadata
--                                      (filename, parent) -> 201 Location
--   HEAD    /drive/api/tus/<id>        Upload-Offset / Upload-Length
--   PATCH   /drive/api/tus/<id>        append at Upload-Offset; the last PATCH
--                                      also fsyncs, stores and records the file
--   DELETE  /drive/api/tus/<id>        tus termination
--   GET     /drive/api/files[?parent=N]   list (JSON)
--   GET     /drive/api/files/<id>         one file's metadata (JSON)
--   GET     /drive/api/files/<id>/content download: internal redirect to
--                                      /_drive_blob/, served by nginx (Range)
--   DELETE  /drive/api/files/<id>
--
-- Everything but OPTIONS needs the FlyNAS session cookie (auth.lua).
-- Blocking file and drive.db work goes through call(), which runs it in the
-- nginx thread pool "drive" (io = thread) or inline in the worker
-- (io = inline); see drive/config.lua and drive/fsio.lua.
local cjson = require("cjson")
local auth = require("auth")
local cfg = require("drive.config")

local POOL = "drive"
local MODS = { ["drive.fsio"] = require("drive.fsio"), ["drive.store"] = require("drive.store") }
local use_thread = cfg.io == "thread" and ngx.run_worker_thread ~= nil
local locks = ngx.shared.drive_locks

local _M = {}

local function pack(...) return { n = select("#", ...), ... } end

-- call(module, function, args...): run a drive.fsio / drive.store function
-- off the worker (thread pool) or inline. Thread failures come back as
-- nil, err like the functions' own errors.
local function call(mod, fn, ...)
    if use_thread then
        local r = pack(ngx.run_worker_thread(POOL, mod, fn, ...))
        if r[1] then return unpack(r, 2, r.n) end
        local err = tostring(r[2])
        if err:find("not found", 1, true) then
            ngx.log(ngx.ERR, "drive: no thread pool '", POOL, "' (", err, "); file I/O runs in the worker")
            use_thread = false
        else
            return nil, "worker thread: " .. err
        end
    end
    return MODS[mod][fn](...)
end
local function fs(fn, ...) return call("drive.fsio", fn, ...) end
local function st(fn, ...) return call("drive.store", fn, cfg.db, ...) end

local function tus_headers()
    ngx.header["Tus-Resumable"] = "1.0.0"
    ngx.header["Cache-Control"] = "no-store"
end

---Send a JSON error and end the request. ngx.exit() does not return in a
---request phase; `any` lets `return fail(...)` stand in for any result.
---@param status integer
---@param msg string
---@return any
local function fail(status, msg)
    tus_headers()
    ngx.status = status
    ngx.header["Content-Type"] = "application/json"
    if ngx.req.get_method() ~= "HEAD" then ngx.say(cjson.encode({ error = msg })) end
    return ngx.exit(status)
end

local function json_out(obj, status)
    ngx.status = status or 200
    ngx.header["Content-Type"] = "application/json"
    ngx.say(cjson.encode(obj))
    return ngx.exit(ngx.status)
end

local function new_id()
    local f = assert(io.open("/dev/urandom", "rb"))
    local b = f:read(16)
    f:close()
    return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

local function paths(id)
    local part = cfg.tmp .. "/" .. id .. ".part"
    return part, cfg.tmp .. "/" .. id .. ".st"
end

-- Upload-Metadata: "key b64,key b64"
local function parse_metadata(h)
    local md = {}
    if not h then return md end
    for item in h:gmatch("[^,]+") do
        local k, v = item:match("^%s*(%S+)%s*(%S*)%s*$")
        if k then md[k] = v ~= "" and ngx.decode_base64(v) or "" end
    end
    return md
end

local function valid_name(n)
    return n and #n > 0 and #n <= 255 and not n:find("[/%z]") and n ~= "." and n ~= ".."
end

local function lock(id)
    if not locks then return true end
    return locks:add(id, ngx.worker.pid(), 3600)
end
local function unlock(id)
    if locks then locks:delete(id) end
end

local function root_ok()
    local f = io.open(cfg.root .. "/.", "r")
    if f then f:close(); return true end
    return false
end

-- Store the completed upload: fsync + rename (fsio.finalize), then the row.
local function complete(up, fd, part, stp, state)
    -- A client-computed blake3 (Upload-Metadata) is checked against the
    -- server's hash: trust-but-verify now; a later version may skip server
    -- hashing for trusted clients, but never dedups on a claimed hash alone.
    local hex, blob, got = fs("finalize", fd, part, stp, cfg.blobs, state, up.blake3)
    if not hex then
        if blob == "checksum mismatch" then
            st("delete_upload", up.id)
            ngx.log(ngx.WARN, "drive upload ", up.id, ": client blake3 ", up.blake3, " != ", got)
        end
        return nil, blob
    end
    local fid, err = st("commit_file", up.id, up.parent_id, up.name, up.length, hex, up.user_id)
    if not fid then return nil, err end
    ngx.header["Drive-File-Id"] = tostring(fid)
    ngx.header["Drive-Blake3"] = hex
    return fid
end

local function tus_options()
    tus_headers()
    ngx.header["Tus-Version"] = "1.0.0"
    ngx.header["Tus-Extension"] = "creation,termination"
    ngx.header["Tus-Max-Size"] = tostring(cfg.max_size)
    return ngx.exit(204)
end

local function tus_create(user)
    local len = tonumber(ngx.var.http_upload_length or "")
    if not len or len < 0 or len ~= math.floor(len) then
        return fail(400, "Upload-Length required (Upload-Defer-Length is not supported)")
    end
    if len > cfg.max_size then return fail(413, "upload too large") end
    local md = parse_metadata(ngx.var.http_upload_metadata)
    local name = md.filename or md.name
    if not valid_name(name) then return fail(400, "Upload-Metadata filename missing or invalid") end
    local parent = md.parent and tonumber(md.parent) or nil
    -- Optional client-side pre-processing: the client's BLAKE3 of the whole
    -- file (64 hex). Verified at finalize (see complete()).
    local cb3 = md.blake3 and md.blake3:lower() or nil
    if cb3 and not cb3:match("^" .. ("%x"):rep(64) .. "$") then
        return fail(400, "Upload-Metadata blake3 must be 64 hex digits")
    end
    if not root_ok() then return fail(503, "drive root " .. cfg.root .. " is not available") end

    local id = new_id()
    local part, stp = paths(id)
    local ok, err = fs("create", cfg.tmp, part, stp)
    if ok then ok, err = st("create_upload", id, user.id, parent, name, len, cb3) end
    if not ok then
        fs("abort", part, stp)
        ngx.log(ngx.ERR, "drive create: ", err)
        return fail(500, "could not create upload")
    end
    if len == 0 then
        local fid
        fid, err = complete({ id = id, parent_id = parent, name = name, length = 0, user_id = user.id,
            blake3 = cb3 },
            -1, part, stp, fs("empty_state"))
        if not fid then
            if err == "checksum mismatch" then return fail(460, err) end
            ngx.log(ngx.ERR, "drive finalize: ", err)
            return fail(500, "could not store file")
        end
    end
    tus_headers()
    ngx.header["Location"] = "/drive/api/tus/" .. id
    ngx.header["Upload-Offset"] = "0"
    return ngx.exit(201)
end

---The caller's upload row, or end the request (fail() calls ngx.exit).
---@return table up
local function get_own_upload(id, user)
    local up, err = st("get_upload", id)
    if up == nil then
        ngx.log(ngx.ERR, "drive upload lookup: ", err)
        return fail(500, "internal error")
    end
    if not up or (up.user_id ~= user.id) then return fail(404, "no such upload") end
    return up
end

local function tus_head(id, user)
    local up = get_own_upload(id, user)
    if not lock(id) then return fail(423, "upload busy") end
    local part, stp = paths(id)
    -- begin() also repairs a data/state mismatch left by a crash
    local fd, off = fs("begin", part, stp)
    if fd then fs("close", fd) end
    unlock(id)
    if not fd then
        ngx.log(ngx.ERR, "drive head: ", off)
        return fail(500, "upload state unreadable")
    end
    tus_headers()
    ngx.header["Upload-Offset"] = tostring(off)
    ngx.header["Upload-Length"] = tostring(up.length)
    return ngx.exit(200)
end

local function tus_patch(id, user)
    local up = get_own_upload(id, user)
    if ngx.var.http_content_type ~= "application/offset+octet-stream" then
        return fail(415, "Content-Type must be application/offset+octet-stream")
    end
    local want = tonumber(ngx.var.http_upload_offset or "")
    if not want then return fail(400, "Upload-Offset required") end
    local clen = tonumber(ngx.var.http_content_length or "")
    if not clen then return fail(411, "Content-Length required") end
    if not lock(id) then return fail(409, "upload busy (another PATCH is running)") end

    local part, stp = paths(id)
    local fd, off, state = fs("begin", part, stp)
    if not fd then
        unlock(id)
        ngx.log(ngx.ERR, "drive patch begin: ", off)
        return fail(500, "upload state unreadable")
    end
    if off ~= want then
        fs("close", fd)
        unlock(id)
        ngx.header["Upload-Offset"] = tostring(off)
        return fail(409, "Upload-Offset mismatch")
    end
    if off + clen > up.length then
        fs("close", fd)
        unlock(id)
        return fail(413, "body runs past Upload-Length")
    end

    local sock, serr = ngx.req.socket()
    if not sock then
        fs("close", fd)
        unlock(id)
        return fail(400, "no request body: " .. tostring(serr))
    end
    sock:settimeout(cfg.recv_timeout)

    -- Stream: receive a piece, then hash + write it (in the thread pool or
    -- inline). A broken connection keeps what arrived, as tus asks.
    local left, piece, ioerr, broken = clen, cfg.piece, nil, false
    while left > 0 do
        local data, rerr, partial = sock:receive(left < piece and left or piece)
        if not data then
            data, broken = partial, true
            ngx.log(ngx.INFO, "drive patch ", id, ": body read ended at ", off, ": ", rerr)
        end
        if data and #data > 0 then
            local ns, werr = fs("write", fd, state, data)
            if not ns then ioerr = werr; break end
            state = ns
            off = off + #data
            left = left - #data
        end
        if broken then break end
    end

    if ioerr then
        fs("close", fd)          -- the state file still has the old offset
        unlock(id)
        ngx.log(ngx.ERR, "drive write: ", ioerr)
        return fail(500, "write failed")
    end

    if off == up.length then
        local fid, err = complete(up, fd, part, stp, state)
        unlock(id)
        if not fid then
            if err == "checksum mismatch" then return fail(460, err) end
            ngx.log(ngx.ERR, "drive finalize: ", err)
            return fail(500, "could not store file")
        end
    else
        local ok, err = fs("finish", fd, stp, off, state)
        unlock(id)
        if not ok then
            ngx.log(ngx.ERR, "drive finish: ", err)
            return fail(500, "could not save upload state")
        end
    end
    if broken then return ngx.exit(400) end   -- the client is gone anyway
    tus_headers()
    ngx.header["Upload-Offset"] = tostring(off)
    return ngx.exit(204)
end

local function tus_delete(id, user)
    get_own_upload(id, user)
    if not lock(id) then return fail(423, "upload busy") end
    local part, stp = paths(id)
    fs("abort", part, stp)
    st("delete_upload", id)
    unlock(id)
    tus_headers()
    return ngx.exit(204)
end

local function visible(row, user)
    return row and (row.owner_id == user.id or user.is_admin == 1)
end

local function file_get(id, user, content)
    local row, err = st("get_file", id)
    if row == nil then
        ngx.log(ngx.ERR, "drive file lookup: ", err)
        return json_out({ error = "internal error" }, 500)
    end
    if not visible(row, user) then return json_out({ error = "not found" }, 404) end
    if not content then return json_out(row) end
    local blob = cfg.blobs .. "/" .. row.blake3:sub(1, 2) .. "/" .. row.blake3
    -- nginx serves the blob itself (static module: Range, sendfile on plain
    -- http, aio threads where configured); the name rides in an argument
    -- for the Content-Disposition header of the internal location.
    return ngx.exec("/_drive_blob" .. blob, { dl = row.name, h = row.blake3 })
end

local function file_list(user)
    local args = ngx.req.get_uri_args()
    local parent = args.parent and tonumber(args.parent) or nil
    local rows, err = st("list_files", parent, user.is_admin ~= 1 and user.id or nil)
    if not rows then
        ngx.log(ngx.ERR, "drive list: ", err)
        return json_out({ error = "internal error" }, 500)
    end
    return json_out({ files = setmetatable(rows, cjson.array_mt) })
end

local function file_delete(id, user)
    local row = st("get_file", id)
    if not visible(row, user) then return json_out({ error = "not found" }, 404) end
    local orphan, err = st("delete_file", id)
    if orphan == nil then
        ngx.log(ngx.ERR, "drive delete: ", err)
        return json_out({ error = "internal error" }, 500)
    end
    if orphan then fs("unlink", cfg.blobs .. "/" .. orphan:sub(1, 2) .. "/" .. orphan) end
    return ngx.exit(204)
end

function _M.handle()
    local method = ngx.req.get_method()
    local path = ngx.var.uri:match("^/drive/api/(.*)$") or ""

    if path == "tus" and method == "OPTIONS" then return tus_options() end

    local user = auth.require_session()
    if not user then return end

    if path:sub(1, 3) == "tus" and method ~= "OPTIONS"
        and ngx.var.http_tus_resumable ~= "1.0.0" then
        ngx.header["Tus-Version"] = "1.0.0"
        return fail(412, "Tus-Resumable: 1.0.0 required")
    end

    if path == "tus" then
        if method == "POST" then return tus_create(user) end
    else
        local id = path:match("^tus/(%x+)$")
        if id and #id == 32 then
            if method == "HEAD" then return tus_head(id, user) end
            if method == "PATCH" then return tus_patch(id, user) end
            if method == "DELETE" then return tus_delete(id, user) end
        end
    end

    if path == "files" and method == "GET" then return file_list(user) end
    local fid, rest = path:match("^files/(%d+)(.*)$")
    if fid then
        fid = tonumber(fid)
        if rest == "" and method == "GET" then return file_get(fid, user, false) end
        if rest == "/content" and (method == "GET" or method == "HEAD") then
            return file_get(fid, user, true)
        end
        if rest == "" and method == "DELETE" then return file_delete(fid, user) end
    end
    return json_out({ error = "not found" }, 404)
end

return _M
