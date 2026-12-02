-- drive/gc.lua: the Drive sweeper (docs/storage-design.md §4.4). Worker 0
-- runs drive/store.lua sweep() every gc_every seconds: expire abandoned
-- upload sessions, purge old trash, thin old versions, trim the change
-- journal, and delete unreferenced, unpinned chunks once they are older
-- than the grace period. The sweep's file and database work runs through
-- drive/io.lua (thread pool or inline).
local cfg = require("drive.config")
local dio = require("drive.io")

local _M = {}

local running = false

local function tick(premature)
    if premature or running then return end
    local f = io.open(cfg.root .. "/drive.db", "r")
    if not f then return end          -- drive root not mounted / not set up
    f:close()
    running = true
    local ok, res, err = pcall(dio.st, "sweep", {
        grace_ms = cfg.grace * 1000, trash_days = cfg.trash_days,
        version_days = cfg.version_days, max_versions = cfg.max_versions })
    running = false
    if not ok or not res then
        ngx.log(ngx.ERR, "drive gc: ", tostring(ok and err or res))
    elseif res.chunks > 0 or res.uploads > 0 or res.trash > 0 or res.versions > 0 then
        ngx.log(ngx.NOTICE, "drive gc: ", res.chunks, " chunks, ", res.uploads, " uploads, ",
            res.trash, " trash items, ", res.versions, " versions")
    end
end

-- Once a day: scripts/drive-fsck --fix --garbage-only, as a child process
-- (ngx.pipe; the worker does not block). It removes what crashes leave and
-- the sweeper cannot see: chunk files whose row never committed, file-less
-- rows, stale tmp files. It never changes refcounts.
local FSCK = "/usr/local/flynas/scripts/drive-fsck"

local function fsck_tick(premature)
    if premature then return end
    local f = io.open(cfg.root .. "/drive.db", "r")
    if not f then return end
    f:close()
    local okp, pipe = pcall(require, "ngx.pipe")
    if not okp then return end
    local proc, err = pipe.spawn({ "/bin/sh", FSCK, "--fix", "--garbage-only" })
    if not proc then ngx.log(ngx.ERR, "drive fsck spawn: ", err); return end
    proc:set_timeouts(nil, 3600000, nil, 3600000)
    local out = proc:stdout_read_all() or ""
    local ok, reason, status = proc:wait()
    local level = (status == 0 or status == 1) and ngx.NOTICE or ngx.ERR
    ngx.log(level, "drive fsck (garbage): exit ", tostring(status or reason), "; ",
        (out:gsub("\n", "; "):sub(1, 1500)))
end

---Start the sweeper timer (call from init_worker in one worker).
function _M.start()
    local every = tonumber(cfg.gc_every) or 60
    if every <= 0 then return end
    local ok, err = ngx.timer.every(every, tick)
    if not ok then ngx.log(ngx.ERR, "drive gc timer: ", err) end
    local fevery = tonumber(cfg.fsck_every) or 86400
    if fevery > 0 then
        ngx.timer.at(600, fsck_tick)                -- first run 10 min after start
        ngx.timer.every(fevery, fsck_tick)
    end
end

return _M
