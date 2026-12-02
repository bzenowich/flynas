-- drive/auth.lua: who is calling /drive/v1 (docs/drive-api.md §2).
--
--   Authorization: Bearer fdt_...   a personal access token (drive.db
--                                   tokens, stored as its BLAKE3), with scopes
--   Cookie: flynas_session=...      the FlyNAS session; all scopes, and every
--                                   non-GET/HEAD request must carry
--                                   X-CSRF-Token (csrf(cookie))
local db = require("util.db")
local dio = require("drive.io")
local fsio = require("drive.fsio")

local DB_PATH = "/usr/local/flynas/flynas.db"
local ALL = { ["files.read"] = true, ["files.write"] = true, tokens = true }

local _M = { SCOPES = { "files.read", "files.write", "tokens" } }

local nscache = {}   -- user id -> {id, root_id}; a drive never changes once made

---The CSRF token for a session cookie: derived, so nothing is stored.
---@param cookie string
---@return string
function _M.csrf(cookie)
    return fsio.blake3_hex("flynas drive csrf\0" .. cookie):sub(1, 43)
end

local function user_by_id(id)
    local conn, err = db.open(DB_PATH)
    if not conn then return nil, err end
    local u, qerr = conn:query_one("SELECT id, username, is_admin FROM users WHERE id = ?", id)
    conn:close()
    if qerr then return nil, qerr end
    return u or false
end

---Usernames for a list of user ids (version authors).
---@param ids integer[]
---@return table<integer, string>
function _M.usernames(ids)
    local out = {}
    local conn = db.open(DB_PATH)
    if not conn then return out end
    for _, id in ipairs(ids) do
        if not out[id] then
            local u = conn:query_one("SELECT username FROM users WHERE id = ?", id)
            out[id] = u and u.username or nil
        end
    end
    conn:close()
    return out
end

---@class drive.User
---@field id integer
---@field username string
---@field is_admin integer
---@field scopes table<string, boolean>
---@field cookie string? set for session auth
---@field ns {id: integer, root_id: integer}

---Authenticate the request. Returns the user, or nil, status, tag, message.
---@return drive.User? user
---@return integer? status
---@return string? tag
---@return string? message
function _M.authenticate()
    local authz = ngx.var.http_authorization
    local user, scopes, cookie
    if authz then
        local tok = authz:match("^[Bb]earer%s+(fdt_[%w_%-]+)%s*$")
        if not tok then return nil, 401, "unauthorized", "malformed Authorization header" end
        local t, err = dio.st("token_auth", fsio.blake3_hex(tok))
        if t == nil then
            ngx.log(ngx.ERR, "drive token lookup: ", tostring(err))
            return nil, 500, "internal", "token lookup failed"
        end
        if not t then return nil, 401, "unauthorized", "unknown or expired token" end
        user, err = user_by_id(t.user_id)
        if user == nil then
            ngx.log(ngx.ERR, "drive user lookup: ", tostring(err))
            return nil, 500, "internal", "user lookup failed"
        end
        if not user then return nil, 401, "unauthorized", "the token's user is gone" end
        scopes = {}
        for _, s in ipairs(t.scopes) do scopes[s] = true end
    else
        cookie = ngx.var.cookie_flynas_session
        if not cookie then return nil, 401, "unauthorized", "not logged in" end
        local conn, err = db.open(DB_PATH)
        if not conn then
            ngx.log(ngx.ERR, "drive auth db: ", err)
            return nil, 500, "internal", "session lookup failed"
        end
        local qerr
        user, qerr = conn:query_one(
            "SELECT u.id, u.username, u.is_admin FROM users u JOIN sessions s ON s.user_id = u.id " ..
            "WHERE s.token = ? AND s.state = 'active' AND s.expires_at > datetime('now')", cookie)
        conn:close()
        if qerr then
            ngx.log(ngx.ERR, "drive session lookup: ", qerr)
            return nil, 500, "internal", "session lookup failed"
        end
        if not user then return nil, 401, "unauthorized", "not logged in" end
        scopes = ALL
        local m = ngx.req.get_method()
        if m ~= "GET" and m ~= "HEAD" and ngx.var.http_x_csrf_token ~= _M.csrf(cookie) then
            return nil, 403, "csrf", "missing or wrong X-CSRF-Token"
        end
    end
    local ns = nscache[user.id]
    if not ns then
        local err
        ns, err = dio.st("ensure_ns", user.id)
        if not ns then
            ngx.log(ngx.ERR, "drive ensure_ns: ", tostring(err))
            return nil, 500, "internal", "drive unavailable"
        end
        nscache[user.id] = ns
    end
    return { id = user.id, username = user.username, is_admin = user.is_admin, scopes = scopes,
        cookie = cookie, ns = ns }
end

---The drive of a user (tus path, which authenticates through auth.lua).
---@param user_id integer
---@return {id: integer, root_id: integer}?
---@return string? err
function _M.ns_of(user_id)
    local ns = nscache[user_id]
    if ns then return ns end
    local err
    ns, err = dio.st("ensure_ns", user_id)
    if ns then nscache[user_id] = ns end
    return ns, err
end

return _M
