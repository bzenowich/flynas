-- drive/io.lua: where Drive's blocking work runs. call(module, fn, ...) runs
-- a drive.fsio / drive.store function in the nginx thread pool "drive"
-- (io = thread) or inline in the worker (io = inline, or no pool); see
-- drive/config.lua. Arguments and results must be plain values and tables
-- (ngx.run_worker_thread copies them between Lua VMs). Thread failures come
-- back as nil, err like the functions' own errors.
local cfg = require("drive.config")

local POOL = "drive"
local MODS = { ["drive.fsio"] = require("drive.fsio"), ["drive.store"] = require("drive.store") }
local use_thread = cfg.io == "thread" and ngx.run_worker_thread ~= nil

local _M = {}

local function pack(...) return { n = select("#", ...), ... } end

---@param mod string
---@param fn string
---@return any ...
function _M.call(mod, fn, ...)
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

---drive.fsio function
---@return any ...
function _M.fs(fn, ...) return _M.call("drive.fsio", fn, ...) end

---drive.store function (the database path is added)
---@return any ...
function _M.st(fn, ...) return _M.call("drive.store", fn, cfg.db, ...) end

---True when calls run in the thread pool (so overlapping them helps).
function _M.threaded() return use_thread end

return _M
