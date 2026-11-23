local json = require("util.json")
local db = require("util.db")
local exec = require("util.exec")

local DB_PATH = "/usr/local/flynas/flynas.db"

local _M = {}

-- Run a read-only shell command, return stdout or nil
local function capture(cmd)
    local pipe = io.popen(cmd .. " 2>/dev/null", "r")
    if not pipe then
        return nil
    end
    local output = pipe:read("*a")
    pipe:close()
    if output == "" then
        return nil
    end
    return output
end

local HELPER = "/usr/local/flynas/bin/flynas-helper"

-- Stable path of a disk: /dev/serno/<serial> when the disk reports a
-- serial, else /dev/<name>.  Volumes record their disks by it, so
-- membership survives the disks being renumbered.
local function disk_id(name)
    local out = capture(HELPER .. " diskid " .. name)
    local path = out and out:match("^(/dev/%S+)")
    return path or ("/dev/" .. name)
end

local function valid_volname(s)
    return s and #s >= 1 and #s <= 16 and s:match("^[a-z_][a-z0-9_%-]*$")
end

local function valid_disk(s)
    return s and #s <= 16 and s:match("^[a-z]+%d+$")
end

-- GET /api/disks
-- Like the dashboard disk list, but adds volume membership and
-- whether the disk backs a system filesystem.

-- flcrypt members ({ devices = {...}, label }) from the helper's
-- cryptstatus: the config (rc.conf.d/flcrypt) may be root-only
local function flcrypt_members()
    local st = exec.crypt_status()
    if not st or not st.devices or st.devices == "" then return nil end
    local t = {}
    for d in st.devices:gmatch("%S+") do t[#t + 1] = d end
    return { devices = t, label = (st.label ~= "" and st.label) or "flcrypt" }
end

function _M.disks()
    local list = capture("/sbin/sysctl -n kern.disks")
    if not list then
        json.response({ error = "kern.disks unavailable" }, 500)
        return
    end

    -- Map device -> volume name from the DB
    local membership = {}
    local conn = db.open(DB_PATH)
    if conn then
        local rows = conn:query(
            "SELECT vd.device, v.name FROM volume_disks vd " ..
            "JOIN volumes v ON v.id = vd.volume_id"
        )
        conn:close()
        for _, r in ipairs(rows or {}) do
            membership[r.device] = r.name
        end
    end

    local mounts = capture("/sbin/mount") or ""
    local crypt = flcrypt_members()

    local disks = {}
    for name in list:gmatch("%S+") do
        -- mapper/*: dm devices (flcrypt members), not disks to offer
        if not (name:match("^cd%d") or name:match("^vn%d") or name:match("^md%d") or
                name:match("^mapper/")) then
            local disk = { name = name, device = "/dev/" .. name }
            disk.id = disk_id(name)

            local geom = capture(HELPER .. " diskinfo " .. name)
            if geom then
                local cyl, hd, sec = geom:match("(%d+)%s+cyl%s+(%d+)%s+hd%s+(%d+)%s+sec")
                if cyl then
                    disk.size_bytes = tonumber(cyl) * tonumber(hd) * tonumber(sec) * 512
                end
            end

            local smart = capture(HELPER .. " smart " .. name)
            if smart then
                disk.serial = smart:match("Serial Number:%s+(%S+)")
                local health = smart:match("overall%-health self%-assessment test result:%s+(%S+)")
                disk.smart_health = health or "unknown"
            else
                disk.smart_health = "unavailable"
            end

            -- Volumes made before serno paths recorded /dev/<name>
            disk.volume = membership[disk.id] or membership[disk.device]
            -- An flcrypt member (or a disk with one on a slice) is taken
            -- even while locked, when nothing on it is mounted
            if not disk.volume and crypt then
                for _, p in ipairs(crypt.devices) do
                    if p == disk.device or p == disk.id or
                       p:match("^" .. disk.device:gsub("%p", "%%%0") .. "s%d+$") or
                       p:match("^" .. disk.id:gsub("%p", "%%%0") .. "%.s%d+$") then
                        disk.volume = crypt.label .. " (encrypted)"
                        break
                    end
                end
            end
            -- Mounted but not one of ours -> system disk (e.g. root).
            -- Match /dev/<name> not followed by a digit (vbd1 vs vbd10),
            -- and the serno path not followed by more of a serial.
            if not disk.volume and
               (mounts:match("/dev/" .. name .. "%f[%D]") or
                (disk.id ~= disk.device and
                 mounts:match(disk.id:gsub("%p", "%%%0") .. "%f[^%w_%-]"))) then
                disk.system = true
            end

            disks[#disks + 1] = disk
        end
    end

    json.response({ disks = disks })
end

local function volume_with_usage(conn, vol)
    local disks = conn:query(
        "SELECT device FROM volume_disks WHERE volume_id = ?", vol.id
    )
    vol.disks = {}
    for _, d in ipairs(disks or {}) do
        vol.disks[#vol.disks + 1] = d.device
    end

    -- Live usage from df; absent when not mounted
    vol.mounted = false
    local out = capture("/bin/df -k " .. vol.mountpoint)
    if out then
        for line in out:gmatch("[^\n]+") do
            local total, used, avail, pct, mount =
                line:match("%s(%d+)%s+(%d+)%s+(%d+)%s+(%d+)%%%s+(%S+)")
            if total and mount == vol.mountpoint then
                vol.mounted = true
                vol.total_kb = tonumber(total)
                vol.used_kb = tonumber(used)
                vol.available_kb = tonumber(avail)
                vol.used_pct = tonumber(pct)
            end
        end
    end
    return vol
end

-- RAID6 state from the helper's volstatus: members (slot order) with
-- the device in each slot, the kernel's state for it and its checksum
-- counters, plus the resilver progress.  A slot the mount left out has
-- no device ("(missing)"); it is matched with the fstab member that is
-- not in any slot, when that is unambiguous, so the UI can name the
-- disk and offer the re-add once it is attached again.
local function parse_volstatus(out)
    local slots, members, attached, fstab = {}, {}, {}, {}
    for idx, path in out:gmatch("\nvolume(%d+)%s+(%S+)") do
        slots[tonumber(idx)] = path
    end
    for path, a in out:gmatch("\nmember (%S+) (%d)") do
        attached[path] = a == "1"
        fstab[#fstab + 1] = path
    end
    local inslot = {}
    for _, p in pairs(slots) do inslot[p] = true end
    local unplaced = {}
    for _, p in ipairs(fstab) do
        if not inslot[p] then unplaced[#unplaced + 1] = p end
    end
    local nmissing = 0
    for _, p in pairs(slots) do
        if p == "(missing)" then nmissing = nmissing + 1 end
    end
    for idx, state, ce, he, un in out:gmatch(
            "disk%[(%d+)%]:%s+(%u+)%s+cksum_err (%d+)%s+healed (%d+)%s+unrepairable (%d+)") do
        local i = tonumber(idx)
        local path = slots[i]
        local m = { index = i, state = state, cksum_err = tonumber(ce),
                    healed = tonumber(he), unrepairable = tonumber(un) }
        if path == "(missing)" then
            m.slot = "missing"
            if nmissing == 1 and #unplaced == 1 then
                m.device = unplaced[1]
            end
        else
            m.slot = path
            m.device = path
        end
        m.attached = m.device ~= nil and attached[m.device] == true
        -- a failed member can be re-added once its disk is attached
        m.readd = state == "FAILED" and m.attached
        members[#members + 1] = m
    end
    if #members == 0 then return nil end
    local running = tonumber(out:match("running:%s+(%d+)")) or 0
    return members, {
        running = running ~= 0,
        disk = tonumber(out:match("disk_idx:%s+(%-?%d+)")),
        progress = tonumber(out:match("progress:%s+(%d+)")) or 0,
    }
end

local function volume_raid(vol)
    if not vol.mounted or (vol.raid ~= "raid6" and #vol.disks < 4) then
        return
    end
    local out = exec.vol_status(vol.name)
    if out then
        vol.members, vol.resilver = parse_volstatus("\n" .. out)
    end
end

-- GET /api/volumes
function _M.list()
    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local vols = conn:query(
        "SELECT id, name, mountpoint, root_device, scrub_enabled, created_at, raid, encrypted FROM volumes"
    ) or {}
    for _, v in ipairs(vols) do
        volume_with_usage(conn, v)
        volume_raid(v)
    end
    conn:close()

    json.response({ volumes = vols })
end

-- GET /api/volumes/:id
function _M.get(vol_id)
    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local vol = conn:query_one(
        "SELECT id, name, mountpoint, root_device, scrub_enabled, created_at, raid, encrypted " ..
        "FROM volumes WHERE id = ?", vol_id
    )
    if not vol then
        conn:close()
        json.response({ error = "volume not found" }, 404)
        return
    end

    volume_with_usage(conn, vol)
    conn:close()
    volume_raid(vol)

    json.response(vol)
end

-- POST /api/volumes  { name, disks: ["vbd1", ...], encrypt?, passphrase? }
-- encrypt: an flcrypt RAID6 volume (4+ disks, admins only); the reply
-- carries recovery_key, shown once.
-- DragonFly 6.4 has no hammer2 volume-add/del: the disk set is
-- fixed at creation, so all member disks are passed up front.
function _M.create(body)
    if not body or not body.name or type(body.disks) ~= "table" or #body.disks == 0 then
        json.response({ error = "name and disks[] required" }, 400)
        return
    end
    if not valid_volname(body.name) then
        json.response({ error = "invalid volume name" }, 400)
        return
    end
    for _, d in ipairs(body.disks) do
        if not valid_disk(d) then
            json.response({ error = "invalid disk name" }, 400)
            return
        end
    end
    -- One disk, or RAID6 over four or more.  Two or three disks would be
    -- a plain multi-disk volume, lost with any one of them.
    local ndisks = #body.disks
    if ndisks == 2 or ndisks == 3 then
        json.response({ error = "RAID6 needs at least 4 disks (or use a single disk)" }, 400)
        return
    end
    if ndisks > 8 then
        json.response({ error = "at most 8 disks" }, 400)
        return
    end
    local raid = ndisks >= 4 and "raid6" or "single"
    local pass = body.passphrase
    body.passphrase = nil
    if body.encrypt then
        local user = ngx.ctx.user
        if not user or user.is_admin ~= 1 then
            json.response({ error = "admin only" }, 403)
            return
        end
        if ndisks < 4 then
            json.response({ error = "an encrypted volume is RAID6: it needs at least 4 disks" }, 400)
            return
        end
        -- 1 s of PBKDF2 per guess: 16+ characters (four or more random
        -- words) is out of reach of offline guessing
        if type(pass) ~= "string" or #pass < 16 or #pass > 1024 or pass:find("[%z\r\n]") then
            json.response({ error = "the passphrase must be one line of 16 to 1024 characters" }, 400)
            return
        end
    end

    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local existing = conn:query_one("SELECT id FROM volumes WHERE name = ?", body.name)
    if existing then
        conn:close()
        json.response({ error = "volume name already exists" }, 409)
        return
    end

    -- Helper re-checks that the disks are unused and formats them
    local disklist = table.concat(body.disks, ",")
    local ok, exec_err, recovery, cipher
    if body.encrypt then
        local code, out = exec.crypt_create(body.name, disklist, pass)
        pass = nil
        out = out or ""
        recovery = out:match("\nrecovery (%S+)") or out:match("^recovery (%S+)")
        cipher = out:match("cipher (%S+)")
        if code == 0 and recovery then
            ok = true
        else
            exec_err = out:gsub("flynas%-helper: ", ""):match("[^\n]+")
        end
    else
        ok, exec_err = exec.vol_create(body.name, disklist)
    end
    if not ok then
        conn:close()
        ngx.log(ngx.ERR, "volcreate failed: ", exec_err)
        json.response({ error = "volume creation failed: " .. (exec_err or "?") }, 500)
        return
    end

    local mountpoint = "/data/" .. body.name
    local ids = {}
    for i, d in ipairs(body.disks) do
        ids[i] = disk_id(d)
    end
    local rows, db_err = conn:query(
        "INSERT INTO volumes (name, mountpoint, root_device, raid, encrypted) VALUES (?, ?, ?, ?, ?) " ..
        "RETURNING id, name, mountpoint, root_device, scrub_enabled, created_at, raid, encrypted",
        body.name, mountpoint, ids[1], raid, body.encrypt and 1 or 0
    )
    if not rows then
        conn:close()
        ngx.log(ngx.ERR, "volume insert failed: ", db_err)
        json.response({ error = "volume created but DB insert failed" }, 500)
        return
    end

    local vol = rows[1]
    for _, id in ipairs(ids) do
        conn:query(
            "INSERT INTO volume_disks (volume_id, device) VALUES (?, ?)",
            vol.id, id
        )
    end
    volume_with_usage(conn, vol)
    conn:close()

    if recovery then
        -- shown once: the helper does not keep it and neither do we
        vol.recovery_key = recovery
        vol.cipher = cipher
        ngx.header["Cache-Control"] = "no-store"
    end
    json.response(vol, 201)
end

-- DELETE /api/volumes/:id
-- Unmounts and forgets the volume; disks are not wiped.
function _M.delete(vol_id)
    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local vol = conn:query_one("SELECT name FROM volumes WHERE id = ?", vol_id)
    if not vol then
        conn:close()
        json.response({ error = "volume not found" }, 404)
        return
    end

    local ok, exec_err = exec.vol_destroy(vol.name)
    if not ok then
        conn:close()
        ngx.log(ngx.ERR, "voldestroy failed: ", exec_err)
        json.response({ error = "volume removal failed: " .. (exec_err or "?") }, 500)
        return
    end

    conn:query("DELETE FROM volume_disks WHERE volume_id = ?", vol_id)
    conn:query("DELETE FROM snapshots WHERE volume_id = ?", vol_id)
    local _, db_err = conn:query("DELETE FROM volumes WHERE id = ?", vol_id)
    conn:close()

    if db_err then
        ngx.log(ngx.ERR, "volume delete failed: ", db_err)
        json.response({ error = "failed to delete volume" }, 500)
        return
    end

    json.response({ status = "ok" })
end

-- POST /api/volumes/:id/scrub
-- Runs hammer2 bulkfree synchronously; fast on small volumes but
-- will hold a worker on large ones (background job is a TODO).
function _M.scrub(vol_id)
    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local vol = conn:query_one("SELECT name FROM volumes WHERE id = ?", vol_id)
    conn:close()
    if not vol then
        json.response({ error = "volume not found" }, 404)
        return
    end

    local ok, exec_err = exec.vol_scrub(vol.name)
    if not ok then
        ngx.log(ngx.ERR, "scrub failed: ", exec_err)
        json.response({ error = "scrub failed: " .. (exec_err or "?") }, 500)
        return
    end

    json.response({ status = "ok" })
end

-- POST /api/volumes/:id/readd  { slot, device }
-- Resilver a FAILED member back into its RAID6 array: slot is the
-- member's device (it missed a degraded mount) or "missing" (the mount
-- left the slot out); device must be one of the volume's own disks
-- (the helper checks fstab, the kernel that the slot is failed).
-- Returns once the resilver finished or, on a big array, started.
function _M.readd(vol_id, body)
    if type(body) ~= "table" or type(body.device) ~= "string" or
       type(body.slot) ~= "string" then
        json.response({ error = "slot and device required" }, 400)
        return
    end
    local dev, slot = body.device, body.slot
    local devpat = "^/dev/[%w%._/%-]+$"
    if not dev:match(devpat) or dev:find("%.%.") or #dev > 128 or
       (slot ~= "missing" and slot ~= dev) then
        json.response({ error = "invalid slot or device" }, 400)
        return
    end
    local conn = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end
    local vol = conn:query_one("SELECT name FROM volumes WHERE id = ?", vol_id)
    conn:close()
    if not vol then
        json.response({ error = "volume not found" }, 404)
        return
    end
    local ok, exec_err = exec.vol_readd(vol.name, slot, dev)
    if not ok then
        ngx.log(ngx.ERR, "volreadd failed: ", exec_err)
        local msg = exec_err or "?"
        msg = msg:gsub("^flynas%-helper: ", "")
        json.response({ error = "re-add failed: " .. msg:match("^[^\n]*") }, 409)
        return
    end
    json.response({ status = "ok" })
end

-- PUT /api/volumes/:id/scrub/schedule  { enabled }
function _M.scrub_schedule(vol_id, body)
    if not body or body.enabled == nil then
        json.response({ error = "enabled required" }, 400)
        return
    end

    local conn, err = db.open(DB_PATH)
    if not conn then
        json.response({ error = "internal error" }, 500)
        return
    end

    local vol = conn:query_one("SELECT id FROM volumes WHERE id = ?", vol_id)
    if not vol then
        conn:close()
        json.response({ error = "volume not found" }, 404)
        return
    end

    conn:query("UPDATE volumes SET scrub_enabled = ? WHERE id = ?",
        body.enabled and 1 or 0, vol_id)
    conn:close()

    json.response({ status = "ok" })
end

-- Encrypted array (flcrypt, docs/encryption.md §8.3).
local function crypt_view(st)
    return {
        state = st.state or "unavailable",   -- unconfigured|locked|partial|unlocked
        members = tonumber(st.members) or 0,
        open = tonumber(st.open) or 0,
        need = tonumber(st.need) or 0,
        mounted = st.mounted == "1",
        label = st.label ~= "" and st.label or nil,
        mountpoint = st.mountpoint ~= "" and st.mountpoint or nil,
        keyfile = st.keyfile == "1",
    }
end

-- GET /api/storage/encryption
function _M.encryption()
    local st = exec.crypt_status()
    if not st then
        json.response({ error = "status unavailable" }, 500)
        return
    end
    json.response(crypt_view(st))
end

-- POST /api/storage/unlock  { passphrase }
-- Admins only.  Each attempt costs about a second of PBKDF2 per member
-- (in parallel); on top, at most 5 failures per 5 minutes per user.
local UNLOCK_MAX_FAILS, UNLOCK_WINDOW = 5, 300

function _M.unlock(body)
    local user = ngx.ctx.user
    if not user or user.is_admin ~= 1 then
        json.response({ error = "admin only" }, 403)
        return
    end
    local pass = body and body.passphrase
    if type(pass) ~= "string" or #pass == 0 or #pass > 1024 or pass:find("[%z\r\n]") then
        json.response({ error = "passphrase required (one line, at most 1024 bytes)" }, 400)
        return
    end
    local dict = ngx.shared.rate_limit
    local fkey = "unlock_fail:" .. user.id
    if dict and (dict:get(fkey) or 0) >= UNLOCK_MAX_FAILS then
        json.response({ error = "too many failed attempts; wait a few minutes" }, 429)
        return
    end
    local code, out = exec.crypt_unlock(user.username, pass)
    pass = nil
    body.passphrase = nil
    if code == 2 and dict then
        dict:incr(fkey, 1, 0, UNLOCK_WINDOW)
    elseif code == 0 and dict then
        dict:delete(fkey)
    end
    local st = crypt_view(exec.crypt_status() or {})
    if code == 0 then
        json.response({ status = "ok", encryption = st, message = out })
    elseif code == 2 then
        json.response({ error = "wrong passphrase", encryption = st }, 403)
    elseif code == 3 then
        json.response({ error = "too few members opened: " .. (out or ""), encryption = st }, 409)
    else
        json.response({ error = "unlock failed: " .. (out or "unknown"), encryption = st }, 500)
    end
end

return _M
