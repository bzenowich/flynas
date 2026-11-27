local db = require("util.db")

local DB_PATH = "/usr/local/flynas/flynas.db"
local SCHEMA_PATH = "/usr/local/flynas/lua/schema.sql"

-- Open the database
local conn, err = db.open(DB_PATH)
if not conn then
    ngx.log(ngx.ERR, "failed to open database: ", err)
    return
end

-- Read and execute schema if tables don't exist
local row = conn:query_one("SELECT name FROM sqlite_master WHERE type='table' AND name='config'")
if not row then
    local f = io.open(SCHEMA_PATH, "r")
    if not f then
        ngx.log(ngx.ERR, "failed to open schema file: ", SCHEMA_PATH)
        return
    end
    local sql = f:read("*a")
    f:close()

    local ok, schema_err = conn:exec(sql)
    if not ok then
        ngx.log(ngx.ERR, "failed to apply schema: ", schema_err)
        return
    end
    ngx.log(ngx.NOTICE, "database schema initialized")
end

-- Migrations: add columns if missing
local function has_column(tbl, col)
    local rows = conn:query("PRAGMA table_info(" .. tbl .. ")")
    if not rows then return false end
    for _, r in ipairs(rows) do
        if r.name == col then return true end
    end
    return false
end

local function migrate_column(tbl, col, typedef)
    if not has_column(tbl, col) then
        local ok, merr = conn:exec(
            "ALTER TABLE " .. tbl .. " ADD COLUMN " .. col .. " " .. typedef
        )
        if ok then
            ngx.log(ngx.NOTICE, "migration: added " .. tbl .. "." .. col)
        else
            ngx.log(ngx.ERR, "migration failed for " .. tbl .. "." .. col .. ": ", merr)
        end
    end
end

-- Users table migrations
migrate_column("users", "email", "TEXT")
migrate_column("users", "email_verified", "INTEGER DEFAULT 0")
migrate_column("users", "totp_secret", "TEXT")
migrate_column("users", "totp_enabled", "INTEGER DEFAULT 0")
migrate_column("users", "is_admin", "INTEGER DEFAULT 0")

-- Sessions table migration
migrate_column("sessions", "state", "TEXT DEFAULT 'active'")

-- VMs: which HAMMER2 volume holds the disk image (NULL = system dir)
migrate_column("vms", "volume", "TEXT")
-- Volumes: 'raid6' (4+ disks) or 'single' (one disk); NULL = older volume
migrate_column("volumes", "raid", "TEXT")
-- Volumes: 1 = the flcrypt (encrypted) array
migrate_column("volumes", "encrypted", "INTEGER DEFAULT 0")
-- VMs: which app template this VM was installed from (NULL = manual)
migrate_column("vms", "app_template", "TEXT")
-- VMs: whether the app VM's cloud-init seed has been built (first Start).
-- 0 ⇒ next Start renders the recipe → seed → provisions the guest. §2.11 #6.
migrate_column("vms", "provisioned", "INTEGER DEFAULT 0")
-- VMs: start when the host boots (vm_autostart.lua). App VMs default on;
-- the ones installed before the column existed get it turned on once here.
do
    local had = has_column("vms", "autostart")
    migrate_column("vms", "autostart", "INTEGER DEFAULT 0")
    if not had and has_column("vms", "autostart") then
        conn:exec("UPDATE vms SET autostart = 1 WHERE app_template IS NOT NULL")
    end
end

-- App templates: description + default monitor definition
migrate_column("app_templates", "description", "TEXT")
migrate_column("app_templates", "monitor_type", "TEXT DEFAULT 'http'")
migrate_column("app_templates", "monitor_port", "INTEGER")
migrate_column("app_templates", "monitor_path", "TEXT DEFAULT '/'")
migrate_column("app_templates", "monitor_expected", "INTEGER DEFAULT 200")
-- §2.10 #3: per-app OIDC callback path. NULL ⇒ the app doesn't do SSO and
-- install mints no client. Set per app as its guest provisioning is built
-- (the exact callback path is app-specific). Seeded below for the apps we
-- have provisioning recipes for; the rest stay NULL until verified.
migrate_column("app_templates", "oidc_redirect_path", "TEXT")

-- Seed the app catalog (idempotent on the unique name). Each entry's
-- monitor_* fields become the auto-created monitor when installed.
local APP_CATALOG = {
    { "Seafile",     "Self-hosted file sync & share",        2, 2048, 40, 80,   "/api2/ping/" },
    { "CryptPad",    "Encrypted collaborative docs",         2, 2048, 20, 3000, "/" },
    { "Forgejo",     "Lightweight Git forge",                2, 2048, 30, 3000, "/" },
    { "VaultWarden", "Bitwarden-compatible password vault",  1, 1024, 10, 80,   "/alive" },
    { "Readeck",     "Read-it-later / bookmarks",            1, 1024, 10, 8000, "/" },
    { "Jellyfin",    "Media server",                         2, 4096, 30, 8096, "/web/" },
    { "RoundCube",   "Webmail (with smtp2go relay)",         1, 1024, 10, 80,   "/" },
    { "DokuWiki",    "Flat-file wiki",                       1, 1024, 10, 80,   "/" },
    { "Wekan",       "Kanban boards",                        2, 2048, 20, 80,   "/" },
}
for _, a in ipairs(APP_CATALOG) do
    conn:query(
        "INSERT OR IGNORE INTO app_templates " ..
        "(name, description, default_cpus, default_ram_mb, default_disk_gb, " ..
        "monitor_type, monitor_port, monitor_path, monitor_expected) " ..
        "VALUES (?, ?, ?, ?, ?, 'http', ?, ?, 200)",
        a[1], a[2], a[3], a[4], a[5], a[6], a[7])
end

-- OIDC callback paths for the apps whose SSO provisioning is mapped out.
-- Idempotent UPDATE (not part of the seed INSERT so it also patches rows
-- that pre-date this column). The path is appended to the guest's base URL
-- to form the registered redirect_uri at install time.
local OIDC_REDIRECTS = {
    -- Seahub's route ends in a slash; without it Django 301s the callback
    -- and the registered redirect_uri no longer matches OAUTH_REDIRECT_URL.
    Seafile     = "/oauth/callback/",             -- Seafile OAuth client
    Forgejo     = "/user/oauth2/flynas/callback", -- Forgejo OAuth2 source named "flynas"
    -- VaultWarden builds this path itself from $DOMAIN; it is not configurable.
    VaultWarden = "/identity/connect/oidc-signin",
}
for name, path in pairs(OIDC_REDIRECTS) do
    conn:query(
        "UPDATE app_templates SET oidc_redirect_path = ? " ..
        "WHERE name = ?", path, name)
end

-- Guest ports an app needs reachable from the LAN besides monitor_port,
-- comma-separated, in order. install forwards the k-th one from host port
-- vmnet.extra_host_port(vm.id, k) = 20000 + 1000*k + vm.id, and the recipe
-- sees that port as {{HOST_PORT_<guest port>}}. NULL = none.
migrate_column("app_templates", "extra_ports", "TEXT")
local EXTRA_PORTS = {
    -- Go fileserver: browsers upload and download straight from it, not
    -- through Seahub's nginx (the recipe points FILE_SERVER_ROOT at it).
    Seafile = "8082",
}
for name, ports in pairs(EXTRA_PORTS) do
    conn:query("UPDATE app_templates SET extra_ports = ? WHERE name = ?",
        ports, name)
end

-- §2.11 step 4: per-app cloud-init recipe (the guest user-data template,
-- {{KEY}} placeholders filled at first Start). Recipes live as files in
-- lua/recipes/<file>.yaml so each app's is reviewable on its own and the
-- catalog stays lean; loaded here into app_templates.cloud_init. UPDATE
-- (not set-if-null) so a redeploy propagates recipe fixes. Apps without a
-- recipe file keep cloud_init NULL and can't be provisioned yet.
migrate_column("app_templates", "cloud_init", "TEXT")
local RECIPE_DIR = "/usr/local/flynas/lua/recipes"
local RECIPES = {
    Forgejo     = "forgejo",
    Seafile     = "seafile",
    VaultWarden = "vaultwarden",
}
for name, file in pairs(RECIPES) do
    local fh = io.open(RECIPE_DIR .. "/" .. file .. ".yaml", "r")
    if fh then
        local body = fh:read("*a")
        fh:close()
        if body and #body > 0 then
            conn:query("UPDATE app_templates SET cloud_init = ? WHERE name = ?",
                body, name)
        end
    end
end

-- One-time repair: mac_address used to come from three unseeded math.random
-- bytes, so every nginx worker produced the same sequence and every VM got the
-- SAME MAC. With a single app VM that is invisible; the second one puts a
-- duplicate reservation in the dnsmasq hostsfile and the two guests fight over
-- a lease, which defeats the whole point of reserving addresses. Rewrite any
-- duplicated or missing MAC to the id-derived value util/vmnet now assigns.
-- Rows already unique are left alone, so a running guest's NIC does not change
-- underneath it.
conn:exec([[
    UPDATE vms
       SET mac_address = printf('52:54:00:%02x:%02x:%02x',
               (id / 65536) % 256, (id / 256) % 256, id % 256)
     WHERE mac_address IS NULL
        OR mac_address IN (
               SELECT mac_address FROM vms
                WHERE mac_address IS NOT NULL
                GROUP BY mac_address HAVING COUNT(*) > 1)
]])

-- ...and push the corrected reservations out, or the hostsfile keeps the
-- duplicates until someone happens to create or delete a VM. Only when the
-- UPDATE above actually touched a row: sync_dhcp shells out to the setuid
-- helper, which is not something to do on every master start for nothing.
-- A guest that is already running keeps its old NIC until it is restarted.
do
    local changed = conn:query_one("SELECT changes() AS n")
    if changed and tonumber(changed.n) and tonumber(changed.n) > 0 then
        ngx.log(ngx.WARN, "repaired ", changed.n,
            " duplicate/missing VM MAC(s); resyncing DHCP reservations. ",
            "Restart any running app VM to pick up its new MAC.")
        require("util.vmnet").sync_dhcp(conn)
        -- ...and drop the leases those old MACs are still holding. Without
        -- this the repair strands exactly the VMs it just fixed: the address
        -- stays checked out to the MAC we replaced for the rest of its 12h
        -- lease, so the guest reboots onto its new MAC, finds its reserved
        -- address taken and gets nothing. SIGHUP will not do it — dnsmasq
        -- re-reads reservations on HUP but never the lease file — so this
        -- bounces the daemon, which is why it is not on the normal sync path.
        require("util.exec").dhcp_prune()
    end
end

-- New tables (idempotent via IF NOT EXISTS)
conn:exec([[
    CREATE TABLE IF NOT EXISTS ssh_keys (
        id INTEGER PRIMARY KEY,
        user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
        label TEXT NOT NULL,
        public_key TEXT NOT NULL,
        created_at TEXT DEFAULT (datetime('now'))
    )
]])

-- §2.10 #3: per-VM SSO provisioning stash. install mints the oidc_client and
-- records the once-only plaintext secret + rendered redirect/issuer here; the
-- (deferred) guest provisioning step reads it, writes the app's OIDC config
-- inside the guest, then sets delivered=1 and NULLs oidc_secret. The secret
-- lives in the DB only between mint and delivery — never re-derivable from the
-- client's argon2 hash. CASCADE so deleting the VM clears the stash.
conn:exec([[
    CREATE TABLE IF NOT EXISTS app_provisioning (
        vm_id INTEGER PRIMARY KEY REFERENCES vms(id) ON DELETE CASCADE,
        oidc_client_id INTEGER REFERENCES oidc_clients(id) ON DELETE SET NULL,
        oidc_secret TEXT,
        redirect_uri TEXT,
        issuer TEXT,
        delivered INTEGER DEFAULT 0,
        created_at TEXT DEFAULT (datetime('now'))
    )
]])

conn:exec([[
    CREATE TABLE IF NOT EXISTS port_forwards (
        id INTEGER PRIMARY KEY,
        vm_id INTEGER REFERENCES vms(id) ON DELETE CASCADE,
        proto TEXT NOT NULL DEFAULT 'tcp',
        host_port INTEGER NOT NULL,
        guest_port INTEGER NOT NULL,
        created_at TEXT DEFAULT (datetime('now'))
    )
]])

conn:exec([[
    CREATE TABLE IF NOT EXISTS email_codes (
        id INTEGER PRIMARY KEY,
        user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
        code TEXT NOT NULL,
        purpose TEXT NOT NULL CHECK (purpose IN ('login', 'verify_email')),
        created_at TEXT DEFAULT (datetime('now')),
        expires_at TEXT NOT NULL,
        used INTEGER DEFAULT 0
    )
]])

-- OIDC provider tables (idempotent). SQLite remains the user directory;
-- these project it to apps via OpenID Connect. See plan §2.10.
conn:exec([[
    CREATE TABLE IF NOT EXISTS oidc_clients (
        id INTEGER PRIMARY KEY,
        vm_id INTEGER REFERENCES vms(id) ON DELETE CASCADE,
        name TEXT NOT NULL,
        client_id TEXT UNIQUE NOT NULL,
        client_secret_hash TEXT NOT NULL,
        redirect_uris TEXT NOT NULL,
        created_at TEXT DEFAULT (datetime('now'))
    )
]])

conn:exec([[
    CREATE TABLE IF NOT EXISTS app_grants (
        user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
        client_id INTEGER REFERENCES oidc_clients(id) ON DELETE CASCADE,
        role TEXT DEFAULT 'user',
        PRIMARY KEY (user_id, client_id)
    )
]])

conn:exec([[
    CREATE TABLE IF NOT EXISTS oidc_codes (
        code TEXT PRIMARY KEY,
        client_id TEXT NOT NULL,
        user_id INTEGER REFERENCES users(id) ON DELETE CASCADE,
        redirect_uri TEXT NOT NULL,
        nonce TEXT,
        scope TEXT,
        code_challenge TEXT,
        code_challenge_method TEXT,
        expires_at INTEGER NOT NULL
    )
]])

-- Migrate existing pubkey data to ssh_keys table
local users_with_keys = conn:query(
    "SELECT id, username, pubkey FROM users WHERE pubkey IS NOT NULL AND pubkey != ''"
)
if users_with_keys then
    for _, u in ipairs(users_with_keys) do
        local existing = conn:query_one(
            "SELECT id FROM ssh_keys WHERE user_id = ? AND public_key = ?",
            u.id, u.pubkey
        )
        if not existing then
            conn:query(
                "INSERT INTO ssh_keys (user_id, label, public_key) VALUES (?, ?, ?)",
                u.id, "migrated", u.pubkey
            )
            ngx.log(ngx.NOTICE, "migrated pubkey for user: ", u.username)
        end
    end
end

-- Volumes made before volumes were named by serial: their fstab lines
-- name /dev/<disk> (wrong after the disks are renumbered) and lack
-- noauto (one missing disk stops the boot in single-user mode).  The
-- helper rewrites them (volmigrate); the DB follows, member by member.
-- Only when some /data hammer2 line could need it, so a normal start
-- does not shell out.
do
    local need = false
    local f = io.open("/etc/fstab", "r")
    if f then
        for line in f:lines() do
            local spec, mp, typ, opts = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+(%S+)")
            if spec and typ == "hammer2" and mp:match("^/data/") then
                if not ("," .. opts .. ","):find(",noauto,", 1, true) then
                    need = true
                end
                -- a member not by serial (a disk without one stays so,
                -- and costs a helper run per start)
                for m in (spec:match("^(.*)@") or ""):gmatch("[^:]+") do
                    if m:sub(1, 11) ~= "/dev/serno/" then need = true end
                end
            end
        end
        f:close()
    end
    if need then
        local pipe = io.popen("/usr/local/flynas/bin/flynas-helper volmigrate 2>&1")
        local out = pipe and pipe:read("*a") or ""
        if pipe then pipe:close() end
        for mp, old, new in out:gmatch("migrated (%S+) (%S+) (%S+)") do
            local vol = conn:query_one("SELECT id FROM volumes WHERE mountpoint = ?", mp)
            local olds, news = {}, {}
            for d in old:gmatch("[^:]+") do olds[#olds + 1] = d end
            for d in new:gmatch("[^:]+") do news[#news + 1] = d end
            if vol and #olds == #news then
                for i = 1, #olds do
                    if olds[i] ~= news[i] then
                        conn:query("UPDATE volume_disks SET device = ? WHERE volume_id = ? AND device = ?",
                            news[i], vol.id, olds[i])
                    end
                end
                conn:query("UPDATE volumes SET root_device = ? WHERE id = ?", news[1], vol.id)
            end
            ngx.log(ngx.WARN, "volume fstab migrated: ", mp, " ", old, " -> ", new)
        end
        if out ~= "" and not out:find("^migrated") then
            ngx.log(ngx.ERR, "volmigrate: ", out)
        end
    end
end

conn:close()

-- Store connection for use by workers
ngx.shared_db_path = DB_PATH
