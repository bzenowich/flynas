local _M = {}

local HELPER = "/usr/local/flynas/bin/flynas-helper"

-- This LuaJIT's pipe:close() returns true regardless of the child's
-- exit status, so the status is captured in-band via a trailing
-- EXIT:<code> marker instead.
local function run_shell(cmd)
    cmd = cmd .. ' 2>&1; printf "\\nEXIT:%d" "$?"'

    local pipe = io.popen(cmd, "r")
    if not pipe then
        return nil, "popen failed"
    end
    local output = pipe:read("*a")
    pipe:close()

    local code = tonumber(output:match("\nEXIT:(%d+)%s*$"))
    output = output:gsub("\n?EXIT:%d+%s*$", ""):gsub("%s+$", "")
    if code == 0 then
        return true
    end
    return nil, output ~= "" and output or ("exit code " .. (code or "unknown"))
end

local function run(args)
    local cmd = HELPER
    for _, arg in ipairs(args) do
        cmd = cmd .. " " .. arg
    end
    return run_shell(cmd)
end

-- Run the helper with INPUT on its stdin.  The secret goes through a
-- pipe, never onto a command line (where ps would show it); the output
-- is collected in a private temp file.  Returns exit code, output.
local function run_stdin_code(args, input)
    local out = os.tmpname()
    local cmd = HELPER
    for _, arg in ipairs(args) do
        cmd = cmd .. " " .. arg
    end
    cmd = cmd .. " > " .. out .. ' 2>&1; printf "\\nEXIT:%d" "$?" >> ' .. out
    local pipe = io.popen(cmd, "w")
    if not pipe then
        os.remove(out)
        return nil, "popen failed"
    end
    pipe:write(input)
    pipe:close()
    local f = io.open(out, "r")
    local output = f and f:read("*a") or ""
    if f then f:close() end
    os.remove(out)
    local code = tonumber(output:match("\nEXIT:(%d+)%s*$"))
    output = output:gsub("\n?EXIT:%d+%s*$", ""):gsub("%s+$", "")
    return code, output
end

local function run_with_stdin(args, input)
    local code, output = run_stdin_code(args, input)
    if code == 0 then
        return true
    end
    return nil, output ~= "" and output or ("exit code " .. (code or "unknown"))
end

-- Encrypted array (flcrypt).  Status: table of the key=value lines.
function _M.crypt_status()
    local pipe = io.popen(HELPER .. " cryptstatus 2>/dev/null", "r")
    if not pipe then return nil end
    local out = pipe:read("*a")
    pipe:close()
    local st = {}
    for k, v in out:gmatch("([%w_]+)=([^\n]*)") do
        st[k] = v
    end
    return st
end

-- Returns the exit code (0 unlocked, 2 wrong passphrase, 3 too few
-- members) and the script's output.
function _M.crypt_unlock(username, passphrase)
    return run_stdin_code({ "cryptunlock", username }, passphrase .. "\n")
end

-- Create the encrypted RAID6 volume; the passphrase goes on stdin.
-- Returns exit code and output ("mountpoint", "cipher", "recovery" lines).
function _M.crypt_create(label, disklist, passphrase)
    return run_stdin_code({ "cryptcreate", label, disklist }, passphrase .. "\n")
end

function _M.user_add(username, shell)
    return run({ "useradd", username, shell or "/bin/sh" })
end

function _M.user_del(username)
    return run({ "userdel", username })
end

function _M.user_mod(username, opts)
    if opts.shell then
        local ok, err = run({ "usermod", username, "shell", opts.shell })
        if not ok then return nil, err end
    end
    if opts.groups then
        local ok, err = run({ "usermod", username, "groups", opts.groups })
        if not ok then return nil, err end
    end
    return true
end

function _M.set_password(username, password)
    return run_with_stdin({ "passwd", username }, password)
end

function _M.group_add(name)
    return run({ "groupadd", name })
end

function _M.group_del(name)
    return run({ "groupdel", name })
end

function _M.group_mod(old_name, new_name)
    return run({ "groupmod", old_name, new_name })
end

function _M.group_members(name, usernames)
    return run({ "groupmembers", name, usernames })
end

function _M.vol_create(label, disks)
    return run({ "volcreate", label, disks })
end

function _M.vol_destroy(label)
    return run({ "voldestroy", label })
end

-- RAID6 volume: raw volstatus output (volume-list, raid status and
-- "member <path> <attached>" lines), or nil
function _M.vol_status(label)
    local pipe = io.popen(HELPER .. " volstatus " .. label .. " 2>/dev/null", "r")
    if not pipe then return nil end
    local out = pipe:read("*a")
    pipe:close()
    return out ~= "" and out or nil
end

-- Resilver a failed member back in; slot is the device or "missing".
-- Both are checked by the caller (/dev path or "missing").
function _M.vol_readd(label, slot, dev)
    return run({ "volreadd", label, slot, dev })
end

function _M.vol_scrub(label)
    return run({ "scrub", label })
end

function _M.snap_create(label, snapname)
    return run({ "snapcreate", label, snapname })
end

function _M.snap_delete(label, snapname)
    return run({ "snapdelete", label, snapname })
end

function _M.backup_sync()
    return run({ "backupsync" })
end

function _M.net_dhcp(iface)
    return run({ "netconfig", iface, "dhcp" })
end

function _M.net_static(iface, ip, netmask, gateway)
    return run({ "netconfig", iface, "static", ip, netmask, gateway })
end

function _M.set_timezone(zone)
    return run({ "timezone", zone })
end

-- server = nil disables NTP
function _M.set_ntp(server)
    return run({ "ntp", server or "off" })
end

-- VMs (QEMU/NVMM). Paths are validated server-side and contain no
-- spaces, so the unquoted run() join is safe.
function _M.vm_create(name, gb, volume, base)
    return run({ "vmcreate", name, tostring(gb), volume or "-", base or "-" })
end

function _M.vm_start(name, cpus, ram_mb, image, tap, mac, iso)
    return run({ "vmstart", name, tostring(cpus), tostring(ram_mb),
        image, tap, mac or "-", iso or "-" })
end

-- Build the NoCloud cidata seed for a VM. user_data is the full
-- cloud-config document (may carry the once-only OIDC secret) and is
-- piped over stdin; vmstart auto-attaches the resulting ISO. §2.11 step 3.
function _M.vm_seed(name, hostname, user_data)
    return run_with_stdin({ "vmseed", name, hostname or name }, user_data)
end

function _M.vm_stop(name, tap)
    return run({ "vmstop", name, tap })
end

function _M.vm_delete(name, volume)
    return run({ "vmdelete", name, volume or "-" })
end

function _M.vmbridge_up(uplink)
    return run({ "netbridge", "up", uplink })
end

function _M.vmbridge_down()
    return run({ "netbridge", "down" })
end

-- Drop leases whose MAC is no longer reserved, then restart dnsmasq. Heavier
-- than dhcp_reload (it bounces the daemon), so it is only for the case a
-- SIGHUP cannot fix: a reservation whose MAC changed under a live lease.
function _M.dhcp_prune()
    return run({ "dhcpprune" })
end

function _M.dhcp_reload()
    return run({ "dhcpreload" })
end

function _M.pf_fwd(uplink)
    return run({ "pffwd", uplink })
end

function _M.write_ssh_keys(username, keys_text)
    return run_with_stdin({ "sshkeys", username, "write" }, keys_text)
end

function _M.remove_ssh_keys(username)
    return run({ "sshkeys", username, "remove" })
end

return _M
