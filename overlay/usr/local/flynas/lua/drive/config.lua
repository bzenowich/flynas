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
    upload_ttl = 86400,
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
cfg.db = cfg.root .. "/drive.db"
cfg.tmp = cfg.root .. "/tmp"
cfg.chunks = cfg.root .. "/chunks"
cfg.thumbs = cfg.root .. "/thumbs"

return cfg
