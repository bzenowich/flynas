-- VM NAT-network sync helpers: regenerate dnsmasq reservations and pf
-- port-forward rules from the DB, then poke the helper to reload. Safe
-- to call when the bridge is down (dnsmasq SIGHUP no-ops; pf anchor
-- load is skipped when there's no uplink).
local exec = require("util.exec")

local RUN_DIR = "/var/run/flynas"

local _M = {}

-- Default-route interface, or nil
function _M.uplink()
    local p = io.popen("/sbin/route -n get default 2>/dev/null")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    return out:match("interface:%s*(%S+)")
end

-- Deterministic per-VM address on the bridge subnet.
function _M.vm_ip(id)
    return "10.77.0." .. (100 + id)
end

-- Deterministic per-VM MAC, in QEMU's assigned 52:54:00 prefix.
--
-- Derived from the row id for the same reason vm_ip is, and for one more:
-- this used to be three math.random() bytes with no math.randomseed, so every
-- nginx worker produced the SAME sequence and every VM got the SAME MAC. With
-- one app VM that is invisible; the second one lands a duplicate reservation
-- in the dnsmasq hostsfile and the two guests fight over a lease. An id-derived
-- MAC cannot collide, and it survives a worker restart.
function _M.vm_mac(id)
    return string.format("52:54:00:%02x:%02x:%02x",
        math.floor(id / 65536) % 256, math.floor(id / 256) % 256, id % 256)
end

-- Host ports for an app VM's port-forwards. The app's main port is
-- 20000 + id; the k-th of its template's extra_ports (k = 1, 2, ...) is
-- 20000 + 1000*k + id. Ids below 1000 keep every VM's ports apart; for an
-- id of 1000 or more this returns nil and the extra forward is skipped.
function _M.app_host_port(id)
    return 20000 + id
end

function _M.extra_host_port(id, k)
    if id >= 1000 then return nil end
    local p = 20000 + 1000 * k + id
    if p > 65535 then return nil end
    return p
end

-- A template's extra_ports column ("8082,9000") as a list of numbers.
function _M.extra_ports(tpl)
    local out = {}
    for p in tostring(tpl.extra_ports or ""):gmatch("%d+") do
        local n = tonumber(p)
        if n >= 1 and n <= 65535 then out[#out + 1] = n end
    end
    return out
end

-- Rewrite dnsmasq's reservation file from current VMs, then SIGHUP.
function _M.sync_dhcp(conn)
    local vms = conn:query(
        "SELECT name, mac_address, ip_address FROM vms " ..
        "WHERE mac_address IS NOT NULL AND ip_address IS NOT NULL") or {}
    local f, err = io.open(RUN_DIR .. "/dhcp-hosts", "w")
    if not f then
        -- Guests then get no address at all (reservations only).
        ngx.log(ngx.ERR, "vmnet: cannot write dhcp-hosts: ", err)
        return
    end
    for _, v in ipairs(vms) do
        f:write(v.mac_address .. "," .. v.ip_address .. "," .. v.name .. "\n")
    end
    f:close()
    exec.dhcp_reload()
end

-- Rewrite the port-forward spec from current rows, then load the anchor.
function _M.sync_forwards(conn)
    local rows = conn:query(
        "SELECT f.proto, f.host_port, f.guest_port, v.ip_address " ..
        "FROM port_forwards f JOIN vms v ON v.id = f.vm_id " ..
        "WHERE v.ip_address IS NOT NULL") or {}
    local f = io.open(RUN_DIR .. "/fwd-spec", "w")
    if not f then return end
    for _, r in ipairs(rows) do
        f:write(r.proto .. "," .. r.host_port .. "," ..
            r.ip_address .. "," .. r.guest_port .. "\n")
    end
    f:close()
    local up = _M.uplink()
    if up then
        exec.pf_fwd(up)
    end
end

-- Is the flynas0 NAT bridge up?
function _M.bridge_up()
    local p = io.popen("/sbin/ifconfig flynas0 2>/dev/null")
    local out = p and p:read("*a") or ""
    if p then p:close() end
    return out:find("flags=", 1, true) ~= nil
end

-- Bring the NAT network up on UPLINK (bridge, pf NAT, dnsmasq) and
-- re-apply the DHCP reservations and port-forwards from the DB. The one
-- path for the VMs-page toggle and the boot-time VM autostart, so a
-- guest started either way lands on the same tap/IP/forwards.
function _M.ensure_bridge(conn, uplink)
    local ok, err = exec.vmbridge_up(uplink)
    if not ok then return nil, err end
    _M.sync_dhcp(conn)
    _M.sync_forwards(conn)
    return true
end

-- The VMs-page "NAT network" toggle, remembered in config.vmnet ('1' /
-- '0') so the boot-time autostart can bring it back. nil = never set.
function _M.wanted(conn)
    local row = conn:query_one("SELECT value FROM config WHERE key = 'vmnet'")
    return row and row.value or nil
end

function _M.set_wanted(conn, on)
    conn:query("INSERT OR REPLACE INTO config (key, value) VALUES ('vmnet', ?)",
        on and "1" or "0")
end

return _M
