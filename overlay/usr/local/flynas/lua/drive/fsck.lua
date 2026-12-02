-- drive/fsck.lua: consistency check of the Drive store (drive.db + chunks/),
-- run by bin/drive-fsck outside nginx (plain LuaJIT, as www). Safe on a
-- live system: the checks read one database snapshot, and every repair is
-- recomputed inside a short write transaction.
--
-- Findings come in two classes:
--   errors   inconsistencies that matter: a refcount that is wrong, a
--            referenced chunk or manifest that is missing, a broken tree.
--            Crashes must never produce these (refcounts change in the
--            commit transaction; the sweeper unlinks before it commits).
--   garbage  what a crash or an abandoned upload may legitimately leave:
--            chunk files without a row (stored, the row never committed),
--            unreferenced rows without a file, stale tmp files, rows of
--            sessions that are gone. Harmless; --fix removes it.
-- "Clean" means no errors. Exit status (bin/drive-fsck): 0 clean, 1
-- problems found and all repaired, 2 problems left.
local db = require("util.db")
local cfg = require("drive.config")
local fsio = require("drive.fsio")
local store = require("drive.store")

local _M = {}

local HEX64 = "^" .. ("[0-9a-f]"):rep(64) .. "$"

local function now_ms() return math.floor(os.time() * 1000) end

---All chunk files: hash -> {size, mtime (s)}; junk (non-hash names) as a list.
local function scan_files(dir)
    local files, junk = {}, {}
    local p = io.popen("find '" .. dir .. "' -type f -exec stat -f '%z %m %N' {} + 2>/dev/null")
    if not p then error("cannot run find on " .. dir) end
    for line in p:lines() do
        local size, mtime, path = line:match("^(%d+) (%d+) (.+)$")
        if path then
            local name = path:match("([^/]+)$")
            local a, b = path:match("/(%x%x)/(%x%x)/[^/]+$")
            if name:match(HEX64) and a == name:sub(1, 2) and b == name:sub(3, 4) then
                files[name] = { size = tonumber(size), mtime = tonumber(mtime) }
            else
                junk[#junk + 1] = { path = path, mtime = tonumber(mtime) }
            end
        end
    end
    p:close()
    return files, junk
end

---Expected chunk refcounts: chunk -> number of manifests listing it.
local function expected_chunk_refs(c)
    local exp, mans = {}, 0
    for _, m in ipairs(c:query("SELECT hash, chunks FROM manifests WHERE refs > 0")) do
        mans = mans + 1
        local seen = {}
        for _, ch in ipairs(store.unpack_manifest(m.chunks)) do
            local h = ch[1]
            if not seen[h] then
                seen[h] = true
                exp[h] = (exp[h] or 0) + 1
            end
        end
    end
    return exp, mans
end

local function q(c, sql, ...)
    local r, err = c:query(sql, ...)
    if not r then error(sql .. ": " .. tostring(err), 0) end
    return r
end

---run(opts) -> report. opts: {fix, garbage_only (with fix: never touch
---refcounts, only remove garbage; what the daily automatic run uses),
---verify, grace_s (orphan file age, default cfg.grace), root (default
---cfg.root), log (function(line))}.
function _M.run(opts)
    opts = opts or {}
    local root = opts.root or cfg.root
    local chunks_dir, tmp_dir = root .. "/chunks", root .. "/tmp"
    local grace_s = opts.grace_s or cfg.grace
    local log = opts.log or print
    local rep = { errors = 0, garbage = 0, fixed = 0, stats = {} }
    local function err(fmt, ...) rep.errors = rep.errors + 1; log("ERROR " .. fmt:format(...)) end
    local function junk(fmt, ...) rep.garbage = rep.garbage + 1; log("garbage " .. fmt:format(...)) end

    local c, oerr = db.open(root .. "/drive.db")
    if not c then error("open drive.db: " .. tostring(oerr), 0) end

    -- 1. the files, before the snapshot: a file that appears after the
    -- listing is simply not looked at; one that vanishes was swept, and its
    -- row is gone in any later snapshot.
    local files, junkfiles = scan_files(chunks_dir)
    local nfiles = 0
    for _ in pairs(files) do nfiles = nfiles + 1 end
    rep.stats.files = nfiles

    -- 2. one read snapshot for every check
    assert(c:exec("BEGIN"))
    local ok, perr = pcall(function()
        local qc = q(c, "PRAGMA quick_check")
        if qc[1] and qc[1].quick_check ~= "ok" then err("sqlite quick_check: %s", tostring(qc[1].quick_check)) end

        -- manifests vs versions
        for _, r in ipairs(q(c, [[SELECT m.hash, m.refs, (SELECT count(*) FROM versions v WHERE v.manifest = m.hash) AS n
                FROM manifests m WHERE m.refs != (SELECT count(*) FROM versions v WHERE v.manifest = m.hash)]])) do
            err("manifest %s refs %d, used by %d versions", r.hash, r.refs, r.n)
        end
        for _, r in ipairs(q(c, [[SELECT v.id, v.manifest FROM versions v
                LEFT JOIN manifests m ON m.hash = v.manifest WHERE m.hash IS NULL]])) do
            err("version %d: manifest %s missing (data loss)", r.id, r.manifest)
        end

        -- chunks vs manifests vs files
        local exp, nman = expected_chunk_refs(c)
        rep.stats.manifests = nman
        local rows, nrows = {}, 0
        for _, r in ipairs(q(c, "SELECT hash, size, refs, last_unref FROM chunks")) do
            rows[r.hash] = r
            nrows = nrows + 1
        end
        rep.stats.chunk_rows = nrows
        local pinned = {}
        for _, r in ipairs(q(c, "SELECT hash, have FROM upload_chunks")) do
            pinned[r.hash] = (pinned[r.hash] or 0) + r.have
        end
        for h, n in pairs(exp) do
            local r = rows[h]
            if not r then
                err("chunk %s: listed by %d manifest(s), no row%s", h, n, files[h] and " (file present)" or " (data loss)")
            elseif not files[h] then
                err("chunk %s: referenced, file missing (data loss)", h)
            end
        end
        local bytes = 0
        for h, r in pairs(rows) do
            local e = exp[h] or 0
            if r.refs ~= e then err("chunk %s refs %d, expected %d", h, r.refs, e) end
            if e == 0 and r.refs == 0 and r.last_unref == nil then err("chunk %s unreferenced without last_unref", h) end
            local f = files[h]
            if f then
                bytes = bytes + f.size
                if f.size ~= r.size then
                    err("chunk %s: file is %d bytes, row says %d", h, f.size, r.size)
                elseif opts.verify then
                    local data = fsio.read_chunk(chunks_dir, h, 0, f.size)
                    if not data or fsio.blake3_hex(data, #data) ~= h then err("chunk %s: content does not match its hash", h) end
                end
            elseif e == 0 then
                if (pinned[h] or 0) > 0 then
                    err("chunk %s: an upload counts it as received, file missing", h)
                else
                    junk("chunk row %s: unreferenced, no file", h)
                end
            end
        end
        rep.stats.bytes = bytes
        local t = os.time()
        for h, f in pairs(files) do
            if not rows[h] then
                if t - f.mtime >= grace_s then
                    junk("chunk file %s: no row", h)
                else
                    rep.stats.recent_orphans = (rep.stats.recent_orphans or 0) + 1
                end
            end
        end
        for _, j in ipairs(junkfiles) do
            if t - j.mtime >= grace_s then junk("stray file %s", j.path) end
        end

        -- the tree
        for _, r in ipairs(q(c, [[SELECT n.id FROM nodes n LEFT JOIN versions v ON v.id = n.cur_version
                WHERE n.kind = 1 AND (v.id IS NULL OR v.node_id != n.id)]])) do
            err("file node %d: current version missing or foreign", r.id)
        end
        for _, r in ipairs(q(c, "SELECT id FROM nodes WHERE kind = 0 AND cur_version IS NOT NULL")) do
            err("folder node %d has a version", r.id)
        end
        for _, r in ipairs(q(c, [[SELECT v.id FROM versions v LEFT JOIN nodes n ON n.id = v.node_id
                WHERE n.id IS NULL]])) do
            err("version %d: node missing", r.id)
        end
        for _, r in ipairs(q(c, [[SELECT n.id FROM nodes n LEFT JOIN nodes p ON p.id = n.parent_id
                WHERE n.parent_id IS NOT NULL AND (p.id IS NULL OR p.kind != 0 OR p.ns_id != n.ns_id
                  OR (n.deleted_at IS NULL AND p.deleted_at IS NOT NULL))]])) do
            err("node %d: parent missing, not a folder, foreign, or trashed under a live child", r.id)
        end
        for _, r in ipairs(q(c, [[SELECT n.id FROM nodes n LEFT JOIN ns ON ns.root_id = n.id
                WHERE n.parent_id IS NULL AND ns.id IS NULL]])) do
            err("node %d: no parent and not a drive root", r.id)
        end
        for _, r in ipairs(q(c, [[SELECT n.id FROM nodes n LEFT JOIN nodes t ON t.id = n.trash_id
                WHERE n.deleted_at IS NOT NULL AND t.id IS NULL]])) do
            err("trashed node %d: its trash item is missing", r.id)
        end
        for _, r in ipairs(q(c, [[SELECT count(*) AS n FROM nodes n WHERE n.parent_id IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM names WHERE rowid = n.id)]])) do
            if r.n > 0 then err("%d node(s) missing from the search index", r.n) end
        end
        for _, r in ipairs(q(c, [[SELECT count(*) AS n FROM names WHERE rowid NOT IN (SELECT id FROM nodes)]])) do
            if r.n > 0 then junk("%d search index row(s) without a node", r.n) end
        end
        local live = q(c, "SELECT count(*) AS n FROM nodes WHERE deleted_at IS NULL")[1].n
        rep.stats.nodes = live

        -- sessions
        for _, r in ipairs(q(c, [[SELECT count(*) AS n FROM upload_chunks u
                WHERE NOT EXISTS (SELECT 1 FROM uploads s WHERE s.id = u.upload_id)]])) do
            if r.n > 0 then junk("%d upload_chunks row(s) of gone sessions", r.n) end
        end
        for _, r in ipairs(q(c, [[SELECT count(*) AS n FROM upload_files u
                WHERE NOT EXISTS (SELECT 1 FROM uploads s WHERE s.id = u.upload_id)]])) do
            if r.n > 0 then junk("%d upload_files row(s) of gone sessions", r.n) end
        end
        for _, r in ipairs(q(c, [[SELECT count(*) AS n FROM held h
                WHERE NOT EXISTS (SELECT 1 FROM chunks c WHERE c.hash = h.chunk)]])) do
            if r.n > 0 then junk("%d held row(s) of gone chunks", r.n) end
        end
        local tus = {}
        for _, r in ipairs(q(c, "SELECT id FROM uploads WHERE kind = 'tus'")) do tus[r.id] = true end
        rep.tmp_stale = {}
        local p = io.popen("find '" .. tmp_dir .. "' -type f -exec stat -f '%m %N' {} + 2>/dev/null")
        if p then
            for line in p:lines() do
                local mtime, path = line:match("^(%d+) (.+)$")
                local id = path and path:match("([^/]+)%.%a+$")
                if path and not (id and tus[id]) and t - tonumber(mtime) >= grace_s then
                    junk("stale tmp file %s", path)
                    rep.tmp_stale[#rep.tmp_stale + 1] = path
                end
            end
            p:close()
        end
    end)
    c:exec("ROLLBACK")
    if not ok then c:close(); error(perr, 0) end

    if opts.fix and (rep.errors > 0 or rep.garbage > 0) then
        rep.fixed = _M.repair(c, root, grace_s, rep, log, opts.garbage_only)
    end
    c:close()
    return rep
end

---Repairs, recomputed inside one write transaction. garbage_only: leave
---refcounts and rows of referenced chunks alone.
function _M.repair(c, root, grace_s, rep, log, garbage_only)
    local chunks_dir = root .. "/chunks"
    local fixed = 0
    local function did(n, what)
        if n and n > 0 then fixed = fixed + n; log(("fixed %d %s"):format(n, what)) end
    end
    local files = scan_files(chunks_dir)
    assert(c:exec("BEGIN IMMEDIATE"))
    local ok, perr = pcall(function()
        local t = now_ms()
        local function chunk_rows()
            local rows = {}
            for _, r in ipairs(q(c, "SELECT hash, refs, last_unref FROM chunks")) do rows[r.hash] = r end
            return rows
        end
        local exp, rows = expected_chunk_refs(c), chunk_rows()
        local n
        if not garbage_only then
            -- manifest refs = versions using them; unused manifests go
            did(#q(c, [[UPDATE manifests SET refs = (SELECT count(*) FROM versions v WHERE v.manifest = manifests.hash)
                WHERE refs != (SELECT count(*) FROM versions v WHERE v.manifest = manifests.hash) RETURNING hash]]),
                "manifest refcount(s)")
            did(#q(c, "DELETE FROM manifests WHERE refs = 0 RETURNING hash"), "unused manifest(s) removed")
            exp = expected_chunk_refs(c)
            -- rows for referenced chunks whose file exists and verifies
            n = 0
            for h in pairs(exp) do
                local f = files[h]
                if not rows[h] and f then
                    local data = fsio.read_chunk(chunks_dir, h, 0, f.size)
                    if data and fsio.blake3_hex(data, #data) == h then
                        q(c, "INSERT INTO chunks (hash, size, refs, created) VALUES (?, ?, 0, ?)", h, f.size, t)
                        rows[h] = { hash = h, refs = 0 }
                        n = n + 1
                    end
                end
            end
            did(n, "chunk row(s) recreated from their files")
            n = 0
            for h, r in pairs(rows) do
                local e = exp[h] or 0
                if r.refs ~= e or (e == 0 and r.last_unref == nil) then
                    q(c, "UPDATE chunks SET refs = ?, last_unref = CASE WHEN ? = 0 THEN coalesce(last_unref, ?) " ..
                        "ELSE NULL END WHERE hash = ?", e, e, t, h)
                    n = n + 1
                end
            end
            did(n, "chunk refcount(s)")
            -- names is an FTS virtual table: no RETURNING, so count first
            local miss = [[FROM nodes n WHERE n.parent_id IS NOT NULL
                AND NOT EXISTS (SELECT 1 FROM names WHERE rowid = n.id)]]
            n = q(c, "SELECT count(*) AS n " .. miss)[1].n
            if n > 0 then q(c, "INSERT INTO names (rowid, name) SELECT n.id, n.name " .. miss) end
            did(n, "search index row(s) added")
            rows = chunk_rows()
            -- uploads that count a chunk as received whose file is gone: the
            -- client is asked for it again
            n = 0
            for h in pairs(rows) do
                if not files[h] then
                    n = n + #q(c, "UPDATE upload_chunks SET have = 0 WHERE hash = ? AND have = 1 RETURNING hash", h)
                end
            end
            did(n, "upload chunk(s) marked as not received (file gone)")
        end
        -- unreferenced (by the row's own count too), unpinned rows without a file
        n = 0
        for h, r in pairs(rows) do
            if (exp[h] or 0) == 0 and r.refs == 0 and not files[h] and
                not q(c, "SELECT 1 AS x FROM upload_chunks WHERE hash = ? AND have = 1", h)[1] then
                q(c, "DELETE FROM chunks WHERE hash = ?", h)
                q(c, "DELETE FROM upload_chunks WHERE hash = ?", h)
                n = n + 1
            end
        end
        did(n, "file-less unreferenced chunk row(s) removed")
        did(#q(c, [[DELETE FROM upload_chunks WHERE upload_id NOT IN (SELECT id FROM uploads) RETURNING hash]]),
            "upload_chunks row(s) of gone sessions")
        did(#q(c, [[DELETE FROM upload_files WHERE upload_id NOT IN (SELECT id FROM uploads) RETURNING idx]]),
            "upload_files row(s) of gone sessions")
        did(#q(c, [[DELETE FROM held WHERE chunk NOT IN (SELECT hash FROM chunks) RETURNING chunk]]),
            "held row(s) of gone chunks")
        n = q(c, "SELECT count(*) AS n FROM names WHERE rowid NOT IN (SELECT id FROM nodes)")[1].n
        if n > 0 then q(c, "DELETE FROM names WHERE rowid NOT IN (SELECT id FROM nodes)") end
        did(n, "search index row(s) removed")
        -- orphan chunk files: no row even now, and old enough that no upload
        -- is between storing the file and committing its row
        n = 0
        local now_s = os.time()
        for h, f in pairs(files) do
            if not rows[h] and now_s - f.mtime >= grace_s and fsio.unlink_chunk(chunks_dir, h) then n = n + 1 end
        end
        did(n, "orphan chunk file(s) removed")
    end)
    if not ok then
        c:exec("ROLLBACK")
        error(perr, 0)
    end
    assert(c:exec("COMMIT"))
    local n = 0
    for _, p in ipairs(rep.tmp_stale or {}) do
        if os.remove(p) then n = n + 1 end
    end
    did(n, "stale tmp file(s) removed")
    return fixed
end

return _M
