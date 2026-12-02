-- drive/config.lua: Drive settings from /usr/local/flynas/conf/drive.conf
-- (optional; "key = value" lines, # comments). Read once per worker, so a
-- change takes effect on `service flynas reload`.
--   root  = /data/r6pi/drive   drive root: drive.db, tmp/, chunks/, thumbs/ (must exist,
--                              owned by www)
--   io    = thread | inline    where blocking file I/O runs: the nginx
--                              thread pool "drive" (needs nginx --with-threads
--                              and `thread_pool drive` in nginx.conf) or the
--                              worker itself
--   piece = 1048576            bytes read from the socket per write(2)
--   max_size = 68719476736     largest upload accepted (Tus-Max-Size)
--   grace = 3600               seconds an unreferenced chunk is kept before GC
--   trash_days = 30            trashed items are purged this long after deletion
--   gc_every = 60              seconds between GC sweeps (worker 0)
--   version_days = 30          old versions younger than this are always kept
--   max_versions = 100         older ones are thinned to this many per file
--   fsck_every = 86400         seconds between automatic drive-fsck --fix --garbage-only
--                              runs (worker 0; 0 = never)
--   sync  = auto | on | off    fsync chunk files and their directories, and
--                              SQLite synchronous=FULL (on), or neither
--                              (off: synchronous=NORMAL). auto = off when
--                              root is on HAMMER2, else on. HAMMER2's fsync
--                              does not reach the volume header: after a
--                              power cut it mounts the last filesystem sync,
--                              which is coherent and keeps write order, so
--                              fsyncs there cost half the upload rate and
--                              buy no durability (docs/drive.md §8).
local CONF = "/usr/local/flynas/conf/drive.conf"

local cfg = {
    root = "/var/db/flynas-drive",
    io = "thread",
    piece = 1048576,
    max_size = 68719476736,
    recv_timeout = 60000,
    grace = 3600,
    trash_days = 30,
    gc_every = 60,
    version_days = 30,
    max_versions = 100,
    fsck_every = 86400,
    upload_ttl = 86400,
    sync = "auto",
}

local f = io.open(CONF, "r")
if f then
    for line in f:lines() do
        local k, v = line:match("^%s*([%w_]+)%s*=%s*(.-)%s*$")
        if k and not line:match("^%s*#") then
            cfg[k] = tonumber(v) or v
        end
    end
    f:close()
end
cfg.root = tostring(cfg.root):gsub("/+$", "")

---The filesystem type `path` lives on, from `mount -p` (the longest
---mount-point prefix; null mounts are followed to their source).
---@param path string
---@param depth? integer
---@return string? fstype
local function fstype(path, depth)
    local p = io.popen("/sbin/mount -p 2>/dev/null")
    if not p then return nil end
    local best, bdev, btype = "", nil, nil
    for line in p:lines() do
        local dev, mp, ty = line:match("^(%S+)%s+(%S+)%s+(%S+)")
        if mp and (path == mp or path:sub(1, #mp + 1) == mp .. "/" or mp == "/") and #mp >= #best then
            best, bdev, btype = mp, dev, ty
        end
    end
    p:close()
    if btype == "null" and bdev and (depth or 0) < 4 then
        local rest = path:sub(#best + 1)
        return fstype(bdev .. rest, (depth or 0) + 1)
    end
    return btype
end

if cfg.sync == "auto" then
    cfg.fstype = fstype(cfg.root)
    cfg.fsync = cfg.fstype ~= "hammer2"
else
    cfg.fsync = cfg.sync ~= "off"
end
cfg.db = cfg.root .. "/drive.db"
cfg.tmp = cfg.root .. "/tmp"
cfg.chunks = cfg.root .. "/chunks"
cfg.thumbs = cfg.root .. "/thumbs"

return cfg
