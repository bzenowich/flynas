-- Boot-time VM reconciliation and autostart.
--
-- Runs in nginx worker 0 from init_worker (monitor_worker.lua) as an
-- ngx.timer, so it never holds up nginx: the master is serving before
-- the first pass runs.  Each pass:
--
--   1. sets every VM the DB calls running/suspended whose QEMU is gone
--      (QMP socket refuses) back to stopped;
--   2. starts each VM with autostart = 1 that is not running, once its
--      storage is there, through api/vms.lua start_vm (the API's own
--      start path) after bringing the NAT network up through
--      vmnet.ensure_bridge (the VMs-page toggle's path), so the guest
--      gets the same tap, reserved IP and port-forwards as a UI start.
--
-- A VM whose image is on a volume that is not mounted yet (a USB disk
-- slow to attach, an encrypted volume waiting for its unlock) is retried
-- with backoff (5 s doubling to 60 s) for as long as nginx runs, logged
-- when it starts waiting and every 10 minutes after.
--
-- Autostart happens once per host boot.  /var/run/flynas/autostart.state
-- holds kern.boottime and a "done <id>" line per VM handled, so an nginx
-- reload or a worker respawn mid-pass resumes the pass but never restarts
-- a VM the admin has stopped since.  The stale-status fix (step 1) runs on
-- every worker-0 start; it only ever corrects the DB to what QMP says.
local db = require("util.db")
local vmnet = require("util.vmnet")
local vmhost = require("util.vmhost")

local DB_PATH = "/usr/local/flynas/flynas.db"
local STATE = "/var/run/flynas/autostart.state"
local FIRST_DELAY = 1           -- s after worker start
local MAX_DELAY = 60            -- backoff cap, s
local LOG_EVERY = 600           -- re-log a VM still waiting every N s
local MAX_START_FAILS = 5       -- start errors (not storage waits) before giving up

local _M = {}

local delay = 5
local waiting_since = {}        -- vm id -> ngx.now() of first wait
local last_logged = {}          -- vm id -> ngx.now() of last wait log
local fails = {}                -- vm id -> start failures
local net_ready = false         -- ensure_bridge done in this worker

-- error.log only shows ngx.ERR and worse, so everything also goes to
-- syslog (/var/log/messages, tag flynas-vm); waits and failures are
-- logged to error.log too.
local function log(level, ...)
    local parts = {}
    for i = 1, select("#", ...) do parts[i] = tostring((select(i, ...))) end
    local msg = "vm autostart: " .. table.concat(parts)
    if level <= ngx.WARN then ngx.log(ngx.ERR, msg) end
    local p = io.popen("/usr/bin/logger -t flynas-vm -- '" ..
        msg:gsub("'", "'\\''") .. "' 2>/dev/null")
    if p then p:close() end
end

local function capture(cmd)
    local p = io.popen(cmd)
    if not p then return "" end
    local out = p:read("*a") or ""
    p:close()
    return out
end

local function boot_id()
    return capture("/sbin/sysctl -n kern.boottime 2>/dev/null"):match("sec = (%d+)") or "?"
end

local function read_state()
    local f = io.open(STATE, "r")
    if not f then return nil, {} end
    local boot = f:read("*l")
    local done = {}
    for line in f:lines() do
        local id = line:match("^done (%d+)$")
        if id then done[tonumber(id)] = true end
    end
    f:close()
    return boot, done
end

local function new_state(boot)
    local f, err = io.open(STATE, "w")
    if not f then
        log(ngx.ERR, "cannot write ", STATE, ": ", err)
        return
    end
    f:write(boot, "\n")
    f:close()
end

local function mark_done(id)
    local f = io.open(STATE, "a")
    if f then
        f:write("done ", id, "\n")
        f:close()
    end
end

local function mounted(mp)
    return capture("/sbin/mount 2>/dev/null"):find(" on " .. mp .. " (", 1, true) ~= nil
end

-- The image exists (www may not be allowed to open it: a helper-made
-- image is root's, but "Permission denied" still says it is there).
local function image_present(path)
    local f, err = io.open(path, "rb")
    if f then f:close() return true end
    return err ~= nil and err:find("Permission denied", 1, true) ~= nil
end

-- nil when the VM's disk can be opened now, else why not.
local function storage_wait_reason(vms, vm)
    if vm.volume and vm.volume ~= "" then
        local mp = "/data/" .. vm.volume
        if not mounted(mp) then
            return "volume " .. mp .. " not mounted"
        end
    end
    local img = vms.image_path(vm)
    if not image_present(img) then
        return "image " .. img .. " missing"
    end
    return nil
end

local function log_wait(vm, why)
    local now = ngx.now()
    if not waiting_since[vm.id] then
        waiting_since[vm.id] = now
        last_logged[vm.id] = now
        log(ngx.WARN, vm.name, " waiting: ", why)
    elseif now - last_logged[vm.id] >= LOG_EVERY then
        last_logged[vm.id] = now
        log(ngx.WARN, vm.name, " still waiting after ",
            math.floor(now - waiting_since[vm.id]), " s: ", why)
    end
end

-- Correct DB rows that say running/suspended for a VM with no QEMU.
local function reconcile_status(conn, vms)
    local rows = conn:query("SELECT * FROM vms WHERE status != 'stopped'") or {}
    for _, vm in ipairs(rows) do
        if vms.live_status(vm) == "stopped" then
            conn:query("UPDATE vms SET status = 'stopped' WHERE id = ?", vm.id)
            log(ngx.NOTICE, vm.name,
                " was '", vm.status, "' in the DB but is not running; now stopped")
        end
    end
end

-- Bring the NAT network up once.  Returns true when done (or not
-- wanted), nil + reason to retry later.
local function ensure_net(conn)
    if net_ready then return true end
    local up = vmnet.uplink()
    if not up then return nil, "no default route yet" end
    local ok, err = vmnet.ensure_bridge(conn, up)
    if not ok then return nil, "NAT network: " .. (err or "?") end
    net_ready = true
    log(ngx.NOTICE, "NAT network up on ", up)
    return true
end

-- One pass. Returns true when something is left to retry.
local function pass()
    local vms = require("api.vms")
    local conn = db.open(DB_PATH)
    if not conn then
        log(ngx.ERR, "cannot open db")
        return true
    end

    reconcile_status(conn, vms)

    local boot = boot_id()
    local sboot, done = read_state()
    if sboot ~= boot then
        new_state(boot)
        done = {}
    end

    local wanted = vmnet.wanted(conn)       -- '1', '0' or nil
    local todo = {}
    for _, vm in ipairs(conn:query(
            "SELECT * FROM vms WHERE autostart = 1 ORDER BY id") or {}) do
        if not done[vm.id] then todo[#todo + 1] = vm end
    end

    -- The VMs-page NAT toggle comes back on its own, VMs or not.
    local pending = false
    if wanted == "1" then
        local ok, why = ensure_net(conn)
        if not ok then
            log(ngx.WARN, "NAT network waiting: ", why)
            pending = true
        end
    end

    if #todo > 0 and not vmhost.info().available then
        log(ngx.ERR, "QEMU not installed; not starting ",
            #todo, " VM(s)")
        conn:close()
        return false
    end

    for _, vm in ipairs(todo) do
        local st = vms.live_status(vm)
        if st ~= "stopped" then
            mark_done(vm.id)                -- already up (started by hand)
        elseif vm.app_template and (vm.provisioned or 0) == 0 then
            -- First Start provisions the app; that stays the admin's click.
            log(ngx.NOTICE, vm.name,
                " not provisioned yet (never started); skipped")
            mark_done(vm.id)
        else
            local why = storage_wait_reason(vms, vm)
            if not why and vm.ip_address and wanted ~= "0" then
                local ok, nwhy = ensure_net(conn)
                if not ok then why = nwhy end
            elseif not why and vm.ip_address then
                log(ngx.WARN, vm.name,
                    ": NAT network is switched off; starting without it")
            end
            if why then
                log_wait(vm, why)
                pending = true
            else
                local ok, err = vms.start_vm(conn, vm)
                if ok then
                    local waited = waiting_since[vm.id]
                    log(ngx.WARN, "started ", vm.name,
                        waited and (" after waiting " ..
                            math.floor(ngx.now() - waited) .. " s") or "")
                    mark_done(vm.id)
                else
                    fails[vm.id] = (fails[vm.id] or 0) + 1
                    if fails[vm.id] >= MAX_START_FAILS then
                        log(ngx.ERR, vm.name, " failed ",
                            fails[vm.id], " times, giving up: ", err)
                        mark_done(vm.id)
                    else
                        log(ngx.ERR, vm.name,
                            " start failed (will retry): ", err)
                        pending = true
                    end
                end
            end
        end
    end
    conn:close()
    return pending
end

local function run(premature)
    if premature then return end            -- worker exiting (reload/stop)
    local ok, again = pcall(pass)
    if not ok then
        log(ngx.ERR, "error: ", tostring(again))
        again = true
    end
    if again then
        local d = delay
        delay = math.min(delay * 2, MAX_DELAY)
        local tok, terr = ngx.timer.at(d, run)
        if not tok then
            log(ngx.ERR, "cannot re-arm timer: ", terr)
        end
    end
end

-- Called from init_worker in worker 0.
function _M.schedule()
    local ok, err = ngx.timer.at(FIRST_DELAY, run)
    if not ok then
        log(ngx.ERR, "cannot start timer: ", err)
    end
end

return _M
