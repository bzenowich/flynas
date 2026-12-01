local json = require("util.json")
local db = require("util.db")
local exec = require("util.exec")
local qmp = require("util.qmp")
local vmnet = require("util.vmnet")
local vmhost = require("util.vmhost")

local DB_PATH = "/usr/local/flynas/flynas.db"
local RUN_DIR = "/var/run/flynas"
local STOP_WAIT = 60            -- seconds a Stop waits for the guest to power off

local _M = {}

---Open the FlyNAS database, or answer 500 and end the request.
---@return util.db.conn
local function open_db()
    local conn = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
    end
    ---@cast conn util.db.conn -- json.response() ends the request (ngx.exit)
    return conn
end

-- Each VM gets a dedicated tap; offset past low manually-created taps.
local function vm_tap(vm) return "tap" .. (1000 + vm.id) end

local function image_path(vm)
    if vm.volume and vm.volume ~= "" then
        return "/data/" .. vm.volume .. "/vms/" .. vm.name .. ".img"
    end
    return "/usr/local/flynas/vms/" .. vm.name .. ".img"
end

-- Live status straight from QMP (the socket only exists while the VM
-- runs). Don't gate on the pidfile — QEMU writes it 0600 root, which
-- www can't read.
local function live_status(vm)
    local st = qmp.status(vm.name)
    if not st then
        -- Busy monitor (e.g. a Stop waiting on the guest) is not stopped.
        if qmp.alive(vm.name) then return vm.status == "suspended" and "suspended" or "running" end
        return "stopped"
    end
    if st == "paused" then return "suspended" end
    if st == "running" then return "running" end
    return st
end

local function valid_name(s)
    return s and s:match("^[a-z_][a-z0-9_%-]*$") and #s <= 32
end

-- GET /api/vms
function _M.list()
    local conn = open_db()
    local vms = conn:query("SELECT * FROM vms ORDER BY name, id") or {}
    for _, vm in ipairs(vms) do
        vm.status = live_status(vm)
    end
    conn:close()
    -- host: { available, arch, accel, emulated } — the UI labels VMs
    -- "emulated (slow)" on arm64 (TCG) and says so when QEMU is missing.
    json.response({ vms = vms, host = vmhost.info() })
end

-- GET /api/vms/:id
function _M.get(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    conn:close()
    if not vm then
        json.response({ error = "vm not found" }, 404)
        return
    end
    vm.status = live_status(vm)
    json.response(vm)
end

-- POST /api/vms  { name, cpus, ram_mb, disk_gb, volume?, iso_path?, autostart? }
function _M.create(body)
    if not vmhost.require_qemu() then return end
    if not body or not valid_name(body.name) then
        json.response({ error = "valid name required (^[a-z_][a-z0-9_-]*$)" }, 400)
        return
    end
    local cpus = math.floor(tonumber(body.cpus) or 1)
    local ram = math.floor(tonumber(body.ram_mb) or 1024)
    local disk = math.floor(tonumber(body.disk_gb) or 20)
    if cpus < 1 or cpus > 256 then
        json.response({ error = "cpus out of range (1-256)" }, 400); return
    end
    if ram < 64 or ram > 1048576 then
        json.response({ error = "ram_mb out of range (64-1048576)" }, 400); return
    end
    if disk < 1 or disk > 4096 then
        json.response({ error = "disk_gb out of range (1-4096)" }, 400); return
    end
    local volume = body.volume
    if volume == "" then volume = nil end

    local conn = open_db()
    if conn:query_one("SELECT id FROM vms WHERE name = ?", body.name) then
        conn:close()
        json.response({ error = "a VM with that name already exists" }, 409)
        return
    end

    local ok, err = exec.vm_create(body.name, disk, volume or "-")
    if not ok then
        conn:close()
        ngx.log(ngx.ERR, "vmcreate failed: ", err)
        json.response({ error = "disk create failed: " .. (err or "?") }, 500)
        return
    end

    local rows, db_err = conn:query(
        "INSERT INTO vms (name, cpus, ram_mb, disk_gb, volume, iso_path, " ..
        "autostart, status) VALUES (?, ?, ?, ?, ?, ?, ?, 'stopped') RETURNING *",
        body.name, cpus, ram, disk, volume, body.iso_path,
        (body.autostart == true or body.autostart == 1) and 1 or 0)
    if not rows then
        conn:close()
        ngx.log(ngx.ERR, "vm insert failed: ", db_err)
        json.response({ error = "VM disk created but DB insert failed" }, 500)
        return
    end
    local vm = rows[1]
    -- Reserve a bridge IP and MAC so DHCP hands the guest a known address.
    -- Both derive from the row id, which only exists after the insert.
    local ip = vmnet.vm_ip(vm.id)
    local mac = vmnet.vm_mac(vm.id)
    conn:query("UPDATE vms SET ip_address = ?, mac_address = ? WHERE id = ?",
        ip, mac, vm.id)
    vm.ip_address = ip
    vm.mac_address = mac
    vmnet.sync_dhcp(conn)
    conn:close()
    vm.status = "stopped"
    json.response(vm, 201)
end

-- DELETE /api/vms/:id
function _M.delete(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    if not vm then
        conn:close()
        json.response({ error = "vm not found" }, 404)
        return
    end
    if live_status(vm) ~= "stopped" then
        conn:close()
        json.response({ error = "stop the VM before deleting it" }, 409)
        return
    end
    local ok, err = exec.vm_delete(vm.name, vm.volume or "-")
    if not ok then
        conn:close()
        ngx.log(ngx.ERR, "vmdelete failed: ", err)
        json.response({ error = "delete failed: " .. (err or "?") }, 500)
        return
    end
    -- Delete the VM row first: vms.monitor_id is a FK to monitors(id),
    -- so the monitor can't be removed while the row still references it.
    conn:query("DELETE FROM vms WHERE id = ?", id)
    if vm.monitor_id then
        conn:query("DELETE FROM monitors WHERE id = ?", vm.monitor_id)
    end
    -- port_forwards rows cascade via FK; refresh DHCP + pf anchor.
    vmnet.sync_dhcp(conn)
    vmnet.sync_forwards(conn)
    conn:close()
    json.response({ status = "ok" })
end

-- Start VM row VM (already checked stopped): the first-Start app seed,
-- then the helper's vmstart (tap, bridge membership, QEMU). The one start
-- path for the API and the boot-time autostart (vm_autostart.lua).
-- Returns true, or nil + error.
function _M.start_vm(conn, vm)
    -- First Start of an app VM: render the app's cloud-init recipe from the
    -- OIDC stash → build the NoCloud seed (vmstart auto-attaches it) → mark
    -- provisioned + consume the once-only secret. Fail loudly rather than boot
    -- an app that can't provision. §2.11 #6.
    if vm.app_template and (vm.provisioned or 0) == 0 then
        local tpl = conn:query_one(
            "SELECT * FROM app_templates WHERE name = ?", vm.app_template)
        if tpl and tpl.cloud_init then
            local apps = require("api.apps")
            local user_data, rerr = apps.render_user_data(conn, vm, tpl)
            if not user_data then
                ngx.log(ngx.ERR, "app seed render failed: ", rerr)
                return nil, "seed render failed: " .. (rerr or "?")
            end
            local sok, serr = exec.vm_seed(vm.name, vm.name, user_data)
            if not sok then
                ngx.log(ngx.ERR, "app seed build failed: ", serr)
                return nil, "seed build failed: " .. (serr or "?")
            end
            conn:query("UPDATE vms SET provisioned = 1 WHERE id = ?", vm.id)
            -- Secret is now baked into the seed; consume the stash copy.
            conn:query("UPDATE app_provisioning SET delivered = 1, " ..
                "oidc_secret = NULL WHERE vm_id = ?", vm.id)
        end
    end

    local ok, err = exec.vm_start(vm.name, vm.cpus, vm.ram_mb,
        image_path(vm), vm_tap(vm), vm.mac_address, vm.iso_path or "-")
    if not ok then
        ngx.log(ngx.ERR, "vmstart failed: ", err)
        return nil, "start failed: " .. (err or "?")
    end
    conn:query("UPDATE vms SET status = 'running' WHERE id = ?", vm.id)
    return true
end

_M.image_path = image_path
_M.live_status = live_status

-- POST /api/vms/:id/start
function _M.start(id)
    if not vmhost.require_qemu() then return end
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    if not vm then
        conn:close()
        json.response({ error = "vm not found" }, 404)
        return
    end
    if live_status(vm) ~= "stopped" then
        conn:close()
        json.response({ error = "vm already running" }, 409)
        return
    end
    local ok, err = _M.start_vm(conn, vm)
    conn:close()
    if not ok then
        json.response({ error = err }, 500)
        return
    end
    json.response({ status = "running" })
end

-- PUT /api/vms/:id  { autostart }  — start the VM when the host boots
function _M.update(id, body)
    if not body or body.autostart == nil then
        json.response({ error = "autostart required" }, 400)
        return
    end
    local conn = open_db()
    local vm = conn:query_one("SELECT id FROM vms WHERE id = ?", id)
    if not vm then
        conn:close()
        json.response({ error = "vm not found" }, 404)
        return
    end
    local on = (body.autostart == true or body.autostart == 1) and 1 or 0
    conn:query("UPDATE vms SET autostart = ? WHERE id = ?", on, id)
    local row = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    conn:close()
    row.status = live_status(row)
    json.response(row)
end

-- POST /api/vms/:id/stop  (ACPI powerdown, wait for poweroff, then the helper
-- force-stops whatever is left and cleans up)
function _M.stop(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    if not vm then
        conn:close()
        json.response({ error = "vm not found" }, 404)
        return
    end
    -- ACPI powerdown, then wait for the guest to power off (QEMU exits and
    -- its QMP socket stops answering) before the helper force-stops and
    -- cleans up. Without the wait the helper's SIGTERM landed at once and
    -- every Stop was a power cut: a Forgejo guest stopped 20 s after first
    -- use lost its just-written JWT key to ext4 delayed allocation and
    -- crash-looped on every later boot. A paused guest can't see the
    -- button, so it is force-stopped as before.
    -- The monitor serves one client at a time and the VMs page polls it,
    -- so a busy moment is retried rather than taken as "no guest".
    local pressed = false ---@type boolean?
    for _ = 1, 3 do
        local st = qmp.status(vm.name)
        if st == "running" then pressed = qmp.powerdown(vm.name) and true end
        if pressed or st or not qmp.alive(vm.name) then break end
    end
    if pressed then
        for _ = 1, STOP_WAIT do
            ngx.sleep(1)
            if not qmp.alive(vm.name) then break end
        end
    end
    local ok, err = exec.vm_stop(vm.name, vm_tap(vm))
    if not ok then
        conn:close()
        ngx.log(ngx.ERR, "vmstop failed: ", err)
        json.response({ error = "stop failed: " .. (err or "?") }, 500)
        return
    end
    conn:query("UPDATE vms SET status = 'stopped' WHERE id = ?", id)
    conn:close()
    json.response({ status = "stopped" })
end

-- POST /api/vms/:id/suspend
function _M.suspend(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    conn:close()
    if not vm then
        json.response({ error = "vm not found" }, 404)
        return
    end
    local ok, err = qmp.suspend(vm.name)
    if not ok then
        json.response({ error = "suspend failed: " .. (err or "?") }, 500)
        return
    end
    local c2 = open_db()
    c2:query("UPDATE vms SET status = 'suspended' WHERE id = ?", id)
    c2:close()
    json.response({ status = "suspended" })
end

-- POST /api/vms/:id/resume
function _M.resume(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT * FROM vms WHERE id = ?", id)
    conn:close()
    if not vm then
        json.response({ error = "vm not found" }, 404)
        return
    end
    local ok, err = qmp.resume(vm.name)
    if not ok then
        json.response({ error = "resume failed: " .. (err or "?") }, 500)
        return
    end
    local c2 = open_db()
    c2:query("UPDATE vms SET status = 'running' WHERE id = ?", id)
    c2:close()
    json.response({ status = "running" })
end

-- GET /api/vms/:id/console  — WebSocket <-> QEMU serial unix socket.
-- Two cosocket threads pump bytes each way; idle timeouts just loop so
-- the console stays open. Ends when either side closes.
function _M.console(id)
    local conn = open_db()
    local vm = conn:query_one("SELECT name FROM vms WHERE id = ?", id)
    conn:close()
    if not vm then
        json.response({ error = "vm not found" }, 404)
        return
    end

    local server = require("resty.websocket.server")
    local wb, err = server:new{ timeout = 5000, max_payload_len = 65535 }
    if not wb then
        ngx.log(ngx.ERR, "ws handshake failed: ", err)
        ngx.exit(444)
        return
    end

    local sock = ngx.socket.tcp()
    sock:settimeout(1000)
    local ok, cerr = sock:connect("unix:" .. RUN_DIR .. "/vm-" .. vm.name .. ".serial")
    if not ok then
        wb:send_text("\r\n[console unavailable: " .. (cerr or "?") .. " — is the VM running?]\r\n")
        wb:send_close()
        return
    end

    local function ws_to_serial()
        while true do
            local data, typ, rerr = wb:recv_frame()
            if data then
                if typ == "close" then break end
                if typ == "ping" then wb:send_pong()
                elseif typ == "text" or typ == "binary" then sock:send(data) end
            elseif rerr ~= "timeout" then
                break   -- client gone
            end
        end
    end

    local function serial_to_ws()
        while true do
            local data, rerr = sock:receiveany(4096)
            if data then
                local bytes = wb:send_binary(data)
                if not bytes then break end
            elseif rerr ~= "timeout" then
                break   -- serial closed (VM stopped)
            end
        end
    end

    local c1 = ngx.thread.spawn(ws_to_serial)
    local c2 = ngx.thread.spawn(serial_to_ws)
    ngx.thread.wait(c1, c2)
    ngx.thread.kill(c1)
    ngx.thread.kill(c2)
    sock:close()
    wb:send_close()
end

-- ---- Port forwards --------------------------------------------

-- GET /api/vms/:id/forwards
function _M.list_forwards(vm_id)
    local conn = open_db()
    local rows = conn:query(
        "SELECT id, proto, host_port, guest_port FROM port_forwards " ..
        "WHERE vm_id = ? ORDER BY host_port", vm_id) or {}
    conn:close()
    json.response({ forwards = rows })
end

-- POST /api/vms/:id/forwards  { host_port, guest_port, proto? }
function _M.add_forward(vm_id, body)
    local hp = math.floor(tonumber(body and body.host_port) or 0)
    local gp = math.floor(tonumber(body and body.guest_port) or 0)
    local proto = (body and body.proto) or "tcp"
    if hp < 1 or hp > 65535 or gp < 1 or gp > 65535 then
        json.response({ error = "host_port and guest_port must be 1-65535" }, 400)
        return
    end
    if proto ~= "tcp" and proto ~= "udp" then
        json.response({ error = "proto must be tcp or udp" }, 400)
        return
    end
    local conn = open_db()
    local vm = conn:query_one("SELECT id FROM vms WHERE id = ?", vm_id)
    if not vm then
        conn:close()
        json.response({ error = "vm not found" }, 404)
        return
    end
    local rows = conn:query(
        "INSERT INTO port_forwards (vm_id, proto, host_port, guest_port) " ..
        "VALUES (?, ?, ?, ?) RETURNING id, proto, host_port, guest_port",
        vm_id, proto, hp, gp)
    vmnet.sync_forwards(conn)
    conn:close()
    json.response(rows and rows[1] or {}, 201)
end

-- DELETE /api/forwards/:id
function _M.delete_forward(fid)
    local conn = open_db()
    local row = conn:query_one("SELECT id FROM port_forwards WHERE id = ?", fid)
    if not row then
        conn:close()
        json.response({ error = "forward not found" }, 404)
        return
    end
    conn:query("DELETE FROM port_forwards WHERE id = ?", fid)
    vmnet.sync_forwards(conn)
    conn:close()
    json.response({ status = "ok" })
end

return _M
