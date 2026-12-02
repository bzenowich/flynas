-- drive/api.lua: the tus upload endpoint, /drive/api/tus (docs/drive.md §1,
-- docs/drive-api.md §6.3). The native API is drive/v1.lua.
--
--   OPTIONS /drive/api/tus             tus discovery (no auth)
--   POST    /drive/api/tus             tus creation: Upload-Length, Upload-Metadata
--                                      (filename; optional parent = "n:<id>",
--                                      blake3 = the client's whole-file hash)
--                                      -> 201 Location
--   HEAD    /drive/api/tus/<id>        Upload-Offset / Upload-Length
--   PATCH   /drive/api/tus/<id>        append at Upload-Offset
--   DELETE  /drive/api/tus/<id>        tus termination
--
-- Uploads are chunked as they stream (FastCDC, drive/fsio.lua tus_*): each
-- finished chunk is pinned, moved into the chunk store and recorded, so the
-- last PATCH only stores the final partial chunk and commits the file
-- (drive/store.lua tus_commit) with the same rules as /drive/v1 uploads; a
-- name that exists gets " (1)" and so on. The response to the last PATCH
-- carries Drive-File-Id ("n:<id>") and Drive-Content-Hash (the manifest
-- hash, drive-api.md §9.3); Drive-Blake3 echoes a client-claimed whole-file
-- BLAKE3 after verifying it (460 on mismatch).
--
-- Everything but OPTIONS needs the FlyNAS session cookie (auth.lua).
local cjson = require("cjson")
local auth = require("auth")
local dauth = require("drive.auth")
local cfg = require("drive.config")
local dio = require("drive.io")

local fs, st = dio.fs, dio.st
local locks = ngx.shared.drive_locks
local TTL = (cfg.upload_ttl or 86400) * 1000

local _M = {}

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

local function new_id()
    local f = assert(io.open("/dev/urandom", "rb"))
    local b = f:read(16)
    f:close()
    return (b:gsub(".", function(c) return string.format("%02x", c:byte()) end))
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

local function lock(id)
    if not locks then return true end
    return locks:add(id, ngx.worker.pid(), 3600)
end
local function unlock(id)
    if locks then locks:delete(id) end
end

local function bump(ns_id)
    if locks then locks:incr("seq:" .. ns_id, 1, 0) end
end

local function root_ok()
    local f = io.open(cfg.root .. "/.", "r")
    if f then f:close(); return true end
    return false
end

local function errmsg(err)
    if type(err) == "table" then return tostring(err.tag) .. ": " .. tostring(err.message) end
    return tostring(err)
end

-- Every chunk is stored: check a claimed BLAKE3, commit the file.
local function complete(up, ns)
    local list, err = fs("tus_list", cfg.tmp, up.id)
    if not list then return nil, err end
    local total = 0
    for _, ch in ipairs(list) do total = total + ch[2] end
    if total ~= up.tus_length then
        return nil, "chunk list covers " .. total .. " of " .. up.tus_length .. " bytes"
    end
    if up.tus_blake3 then
        -- trust but verify: the client's whole-file hash, against the stored
        -- chunks read back (only when a client claims one)
        local got, herr = fs("hash_chunks", cfg.chunks, list)
        if not got then return nil, herr end
        if got ~= up.tus_blake3 then
            ngx.log(ngx.WARN, "drive upload ", up.id, ": client blake3 ", up.tus_blake3, " != ", got)
            st("tus_delete", up.id)
            fs("tus_abort", cfg.tmp, up.id)
            return nil, "checksum mismatch"
        end
        ngx.header["Drive-Blake3"] = got
    end
    local e
    e, err = st("tus_commit", ns, up.id, list)
    if not e then return nil, errmsg(err) end
    fs("tus_abort", cfg.tmp, up.id)
    bump(ns.id)
    ngx.header["Drive-File-Id"] = e.id
    ngx.header["Drive-Content-Hash"] = e.content_hash
    return e
end

local function tus_options()
    tus_headers()
    ngx.header["Tus-Version"] = "1.0.0"
    ngx.header["Tus-Extension"] = "creation,termination"
    ngx.header["Tus-Max-Size"] = tostring(cfg.max_size)
    return ngx.exit(204)
end

local function tus_create(user, ns)
    local len = tonumber(ngx.var.http_upload_length or "")
    if not len or len < 0 or len ~= math.floor(len) then
        return fail(400, "Upload-Length required (Upload-Defer-Length is not supported)")
    end
    if len > cfg.max_size then return fail(413, "upload too large") end
    local md = parse_metadata(ngx.var.http_upload_metadata)
    local name = md.filename or md.name
    if not name then return fail(400, "Upload-Metadata filename missing") end
    local parent
    if md.parent and md.parent ~= "" then
        parent = tonumber(md.parent:match("^n:(%d+)$") or md.parent:match("^(%d+)$") or "")
        if not parent then return fail(400, "Upload-Metadata parent must be n:<id>") end
    end
    local cb3 = md.blake3 and md.blake3:lower() or nil
    if cb3 and not cb3:match("^" .. ("%x"):rep(64) .. "$") then
        return fail(400, "Upload-Metadata blake3 must be 64 hex digits")
    end
    if not root_ok() then return fail(503, "drive root " .. cfg.root .. " is not available") end

    local id = new_id()
    local ok, err = st("tus_create", ns, user.id, id, parent, name, len, cb3, TTL)
    if not ok then
        if type(err) == "table" then return fail(err.status, err.message) end
        ngx.log(ngx.ERR, "drive tus create: ", errmsg(err))
        return fail(500, "could not create upload")
    end
    ok, err = fs("tus_create", cfg.tmp, id)
    if not ok then
        st("tus_delete", id)
        fs("tus_abort", cfg.tmp, id)
        ngx.log(ngx.ERR, "drive create: ", err)
        return fail(500, "could not create upload")
    end
    if len == 0 then
        local e
        e, err = complete({ id = id, tus_length = 0, tus_blake3 = cb3 }, ns)
        if not e then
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
    local up, err = st("tus_get", id)
    if up == nil then
        ngx.log(ngx.ERR, "drive upload lookup: ", errmsg(err))
        return fail(500, "internal error")
    end
    if not up or up.user_id ~= user.id then return fail(404, "no such upload") end
    return up
end

local function tus_head(id, user)
    local up = get_own_upload(id, user)
    if not lock(id) then return fail(423, "upload busy") end
    -- tus_begin() also repairs a data/state mismatch left by a crash
    local fd, off = fs("tus_begin", cfg.tmp, id)
    if fd then fs("tus_close", fd) end
    unlock(id)
    if not fd then
        ngx.log(ngx.ERR, "drive head: ", off)
        return fail(500, "upload state unreadable")
    end
    tus_headers()
    ngx.header["Upload-Offset"] = tostring(off)
    ngx.header["Upload-Length"] = tostring(up.tus_length)
    return ngx.exit(200)
end

-- A chunk ended in the part file: pin it, store it, record it. Returns the
-- new part file's fd (reopen) or true.
local function store_chunk(fd, ns, id, hex, clen, reopen)
    local ok, err = st("tus_pin", id, hex, clen, TTL)
    if not ok then fs("tus_close", fd); return nil, errmsg(err) end
    local nfd
    nfd, err = fs("tus_store", fd, cfg.tmp, id, cfg.chunks, hex, clen, reopen)
    if not nfd then return nil, err end
    ok, err = st("chunk_stored", ns.id, id, hex, clen, TTL)
    if not ok then
        if reopen then fs("tus_close", nfd) end
        return nil, errmsg(err)
    end
    return nfd
end

local function tus_patch(id, user, ns)
    local up = get_own_upload(id, user)
    if ngx.var.http_content_type ~= "application/offset+octet-stream" then
        return fail(415, "Content-Type must be application/offset+octet-stream")
    end
    local want = tonumber(ngx.var.http_upload_offset or "")
    if not want then return fail(400, "Upload-Offset required") end
    local clen = tonumber(ngx.var.http_content_length or "")
    if not clen then return fail(411, "Content-Length required") end
    if not lock(id) then return fail(409, "upload busy (another PATCH is running)") end

    local fd, off, state = fs("tus_begin", cfg.tmp, id)
    if not fd then
        unlock(id)
        ngx.log(ngx.ERR, "drive patch begin: ", off)
        return fail(500, "upload state unreadable")
    end
    if off ~= want then
        fs("tus_close", fd)
        unlock(id)
        ngx.header["Upload-Offset"] = tostring(off)
        return fail(409, "Upload-Offset mismatch")
    end
    if off + clen > up.tus_length then
        fs("tus_close", fd)
        unlock(id)
        return fail(413, "body runs past Upload-Length")
    end

    local sock, serr = ngx.req.socket()
    if not sock then
        fs("tus_close", fd)
        unlock(id)
        return fail(400, "no request body: " .. tostring(serr))
    end
    sock:settimeout(cfg.recv_timeout)

    -- Stream: receive a piece, then chunk + hash + write it (in the thread
    -- pool or inline). A broken connection keeps what arrived, as tus asks.
    local left, piece, ioerr, broken = clen, cfg.piece, nil, false
    while left > 0 and not ioerr do
        local data, rerr, partial = sock:receive(left < piece and left or piece)
        if not data then
            data, broken = partial, true
            ngx.log(ngx.INFO, "drive patch ", id, ": body read ended at ", off, ": ", rerr)
        end
        local from, n = 0, data and #data or 0
        while from < n do
            local ns2, m, hex, chl = fs("tus_write", fd, state, data, from)
            if not ns2 then ioerr = m; fd = nil; break end
            state, from, off = ns2, from + m, off + m
            if hex then
                local nfd, err = store_chunk(fd, ns, id, hex, chl, true)
                if not nfd then ioerr = err; fd = nil; break end
                fd = nfd
            end
        end
        left = left - from
        if broken then break end
    end

    if ioerr then
        -- the state file keeps the previous PATCH's end; tus_begin() repairs
        if fd then fs("tus_close", fd) end
        unlock(id)
        ngx.log(ngx.ERR, "drive write: ", ioerr)
        if tostring(ioerr):find("No space", 1, true) then return fail(507, "disk full") end
        return fail(500, "write failed")
    end

    if off == up.tus_length then
        local hex, chl = fs("tus_final", fd, state)
        local err
        if hex then
            local ok
            ok, err = store_chunk(fd, ns, id, hex, chl, false)
            if not ok then
                unlock(id)
                ngx.log(ngx.ERR, "drive store: ", err)
                return fail(500, "could not store file")
            end
        elseif hex == nil then
            fs("tus_close", fd)
            unlock(id)
            ngx.log(ngx.ERR, "drive final: ", chl)
            return fail(500, "could not store file")
        else
            fs("tus_close", fd)
        end
        local e
        e, err = complete(up, ns)
        unlock(id)
        if not e then
            if err == "checksum mismatch" then return fail(460, err) end
            ngx.log(ngx.ERR, "drive finalize: ", err)
            return fail(500, "could not store file")
        end
    else
        local ok, err = fs("tus_save", fd, cfg.tmp, id, state)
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
    st("tus_delete", id)
    fs("tus_abort", cfg.tmp, id)
    unlock(id)
    tus_headers()
    return ngx.exit(204)
end

function _M.handle()
    local method = ngx.req.get_method()
    local path = ngx.var.uri:match("^/drive/api/(.*)$") or ""

    if path == "tus" and method == "OPTIONS" then return tus_options() end

    local user = auth.require_session()
    if not user then return end

    if path:sub(1, 3) == "tus" and ngx.var.http_tus_resumable ~= "1.0.0" then
        ngx.header["Tus-Version"] = "1.0.0"
        return fail(412, "Tus-Resumable: 1.0.0 required")
    end
    local ns, err = dauth.ns_of(user.id)
    if not ns then
        ngx.log(ngx.ERR, "drive ns: ", errmsg(err))
        return fail(503, "drive unavailable")
    end

    if path == "tus" then
        if method == "POST" then return tus_create(user, ns) end
    else
        local id = path:match("^tus/(%x+)$")
        if id and #id == 32 then
            if method == "HEAD" then return tus_head(id, user) end
            if method == "PATCH" then return tus_patch(id, user, ns) end
            if method == "DELETE" then return tus_delete(id, user) end
        end
    end
    return fail(404, "not found")
end

return _M
