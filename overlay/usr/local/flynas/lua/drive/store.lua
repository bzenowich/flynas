-- drive/store.lua: Drive metadata in drive.db (SQLite, under the drive root
-- so the metadata lives and moves with the chunks). docs/storage-design.md
-- §4, docs/drive-api.md.
--
-- Like drive/fsio.lua, every exported function takes and returns only plain
-- values and tables and never touches ngx.*, so drive/api.lua can run it in
-- the nginx thread pool: with drive.db on the array, a commit (WAL fsync)
-- can wait as long as any data write. Each export takes the database path
-- first and returns `result` or `nil, err`, where err is a string (internal
-- error) or a table {status=, tag=, message=, ...} (an API error).
--
-- Model:
--   ns          one per user (a drive); root_id is its root folder
--   nodes       the tree; deleted_at set = in the trash (the whole subtree,
--               with trash_id = the trashed top node)
--   versions    every content state of a file; nodes.cur_version
--   manifests   distinct contents; refs = number of versions using it
--   chunks      refs = number of manifests using it; a chunk at refs 0 is
--               deleted by sweep() once last_unref is older than the grace
--               period and no upload session pins it (upload_chunks)
--   held        (ns, chunk): the drive has proven it holds the chunk
--               (uploaded it, or it is in one of its files): such chunks
--               may be skipped by later uploads (§4.3)
--   journal     change feed: one row per node change
-- Reference counts change in the same transaction as the versions that
-- cause them; bin/drive-fsck recomputes them.
local ffi = require("ffi")
local db = require("util.db")
local cfg = require("drive.config")
local fsio = require("drive.fsio")
local chunker = require("drive.chunker")
local mime = require("drive.mime")

ffi.cdef[[
typedef struct { int64_t tv_sec; long tv_usec; } drive_timeval;
int gettimeofday(drive_timeval *tp, void *tz);
]]
local TV = ffi.new("drive_timeval") --[[@as drive_timeval]]

local EMPTY_HASH = "af1349b9f5f9a1a6a0404dea36dcc9499bcb25c9adc112b7cc9a93cae41f3262"
local SCHEMA_VERSION = 1

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS ns (
    id INTEGER PRIMARY KEY, owner_id INTEGER UNIQUE, root_id INTEGER,
    quota INTEGER, created INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS nodes (
    id INTEGER PRIMARY KEY, ns_id INTEGER NOT NULL, parent_id INTEGER,
    name TEXT NOT NULL, kind INTEGER NOT NULL,          -- 0 folder, 1 file
    cur_version INTEGER, created INTEGER NOT NULL, mtime INTEGER,
    server_modified INTEGER NOT NULL,
    deleted_at INTEGER, trash_id INTEGER, orig_path TEXT);
CREATE UNIQUE INDEX IF NOT EXISTS nodes_name ON nodes(parent_id, name) WHERE deleted_at IS NULL;
CREATE INDEX IF NOT EXISTS nodes_parent ON nodes(parent_id);
CREATE INDEX IF NOT EXISTS nodes_trash ON nodes(trash_id) WHERE trash_id IS NOT NULL;
CREATE TABLE IF NOT EXISTS versions (
    id INTEGER PRIMARY KEY, node_id INTEGER NOT NULL, manifest TEXT NOT NULL,
    size INTEGER NOT NULL, mtime INTEGER, created INTEGER NOT NULL,
    author_id INTEGER, retain_until INTEGER, hold INTEGER NOT NULL DEFAULT 0);
CREATE INDEX IF NOT EXISTS versions_node ON versions(node_id, id);
CREATE INDEX IF NOT EXISTS versions_manifest ON versions(manifest);
CREATE TABLE IF NOT EXISTS manifests (
    hash TEXT PRIMARY KEY, size INTEGER NOT NULL, nchunks INTEGER NOT NULL,
    chunks BLOB NOT NULL, refs INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS chunks (
    hash TEXT PRIMARY KEY, size INTEGER NOT NULL, refs INTEGER NOT NULL DEFAULT 0,
    created INTEGER NOT NULL, last_unref INTEGER);
CREATE INDEX IF NOT EXISTS chunks_unref ON chunks(last_unref) WHERE refs = 0;
CREATE TABLE IF NOT EXISTS held (
    ns_id INTEGER NOT NULL, chunk TEXT NOT NULL, PRIMARY KEY (ns_id, chunk)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS held_chunk ON held(chunk);
CREATE TABLE IF NOT EXISTS journal (
    seq INTEGER PRIMARY KEY AUTOINCREMENT, ns_id INTEGER NOT NULL,
    node_id INTEGER NOT NULL, old_parent INTEGER, at INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS journal_ns ON journal(ns_id, seq);
CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value);
CREATE TABLE IF NOT EXISTS uploads (
    id TEXT PRIMARY KEY, user_id INTEGER NOT NULL, ns_id INTEGER NOT NULL,
    kind TEXT NOT NULL,                       -- api | put | tus
    expires INTEGER NOT NULL, created INTEGER NOT NULL,
    tus_name TEXT, tus_parent INTEGER, tus_length INTEGER, tus_blake3 TEXT);
CREATE TABLE IF NOT EXISTS upload_files (
    upload_id TEXT NOT NULL, idx INTEGER NOT NULL, path TEXT NOT NULL,
    size INTEGER NOT NULL, mtime INTEGER, manifest TEXT NOT NULL,
    chunks BLOB NOT NULL, mode TEXT NOT NULL, if_rev INTEGER,
    autorename INTEGER NOT NULL, status TEXT NOT NULL,   -- pending | done | error
    err_tag TEXT, err_msg TEXT, node_id INTEGER,
    PRIMARY KEY (upload_id, idx));
CREATE TABLE IF NOT EXISTS upload_chunks (
    upload_id TEXT NOT NULL, hash TEXT NOT NULL, len INTEGER NOT NULL,
    have INTEGER NOT NULL, PRIMARY KEY (upload_id, hash)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS upload_chunks_hash ON upload_chunks(hash);
CREATE TABLE IF NOT EXISTS thumbs (
    ns_id INTEGER NOT NULL, content_hash TEXT NOT NULL, size INTEGER NOT NULL,
    mime TEXT NOT NULL, bytes BLOB NOT NULL, created INTEGER NOT NULL,
    PRIMARY KEY (ns_id, content_hash, size));
CREATE TABLE IF NOT EXISTS tokens (
    id INTEGER PRIMARY KEY, user_id INTEGER NOT NULL, name TEXT NOT NULL,
    hash TEXT NOT NULL UNIQUE, scopes TEXT NOT NULL, created INTEGER NOT NULL,
    expires INTEGER, last_used INTEGER);
CREATE VIRTUAL TABLE IF NOT EXISTS names USING fts5(name, tokenize = 'unicode61 remove_diacritics 2');
]]

local _M = { EMPTY_HASH = EMPTY_HASH }

-- connections ---------------------------------------------------------------

-- One connection per database per Lua VM (the worker, or each thread-pool
-- VM), kept open: opening and closing a WAL database costs a checkpoint
-- each time. No exported function yields, so a transaction never spans
-- two requests.
local conns = {}

local function conn(path)
    local c = conns[path]
    if c then return c end
    local err
    c, err = db.open(path)
    if not c then return nil, err end
    -- The phase-0 prototype's tables (whole-file blobs): start fresh.
    local old = c:query_one("SELECT 1 AS x FROM sqlite_master WHERE name = 'files' AND type = 'table'")
    if old then
        c:exec("DROP TABLE IF EXISTS files; DROP TABLE IF EXISTS uploads;")
    end
    -- Commits are acknowledged to clients as durable (upload finish, moves):
    -- FULL syncs the WAL at every commit. Where fsync buys nothing (config
    -- `sync`, HAMMER2) NORMAL: WAL order is kept, checkpoints still sync.
    c:exec(cfg.fsync and "PRAGMA synchronous = FULL" or "PRAGMA synchronous = NORMAL")
    local ok, serr = c:exec(SCHEMA)
    if not ok then c:close(); return nil, serr end
    c:exec("PRAGMA user_version = " .. SCHEMA_VERSION)
    conns[path] = c
    return c
end

---Close this VM's connections (fsck, tests).
function _M.close_all()
    for p, c in pairs(conns) do c:close(); conns[p] = nil end
    return true
end

-- helpers -------------------------------------------------------------------

local function now()
    ffi.C.gettimeofday(TV, nil)
    return tonumber(TV.tv_sec) * 1000 + math.floor(tonumber(TV.tv_usec) / 1000)
end

---Raise an API error; caught by wrap().
local function throw(status, tag, message, extra)
    local e = extra or {}
    e.status, e.tag, e.message = status, tag, message
    error(e, 0)
end

local function Q(c, sql, ...)
    local rows, err = c:query(sql, ...)
    if not rows then error("sql: " .. tostring(err) .. " [" .. sql:sub(1, 80) .. "]", 0) end
    return rows
end

local function Q1(c, sql, ...)
    return Q(c, sql, ...)[1]
end

local function nid(id) return id and ("n:" .. id) or nil end

local function parse_id(s, prefix)
    if type(s) ~= "string" then throw(400, "bad_request", "id must be a string") end
    local n = s:match("^" .. prefix .. ":(%d+)$")
    if not n or #n > 15 then throw(400, "bad_request", "malformed id: " .. s) end
    return tonumber(n)
end

-- Run fn(c, ...) with a connection; write=true wraps it in BEGIN IMMEDIATE
-- ... COMMIT (ROLLBACK when fn raises or returns nil).
local function wrap(fn, write)
    return function(path, ...)
        local c, err = conn(path)
        if not c then return nil, err end
        if write then
            local ok, berr = c:exec("BEGIN IMMEDIATE")
            if not ok then return nil, "begin: " .. tostring(berr) end
        end
        local ok, r1, r2 = pcall(fn, c, ...)
        if not ok then
            if write then c:exec("ROLLBACK") end
            return nil, r1
        end
        if write then
            if r1 == nil then
                c:exec("ROLLBACK")
            else
                local cok, cerr = c:exec("COMMIT")
                if not cok then c:exec("ROLLBACK"); return nil, "commit: " .. tostring(cerr) end
            end
        end
        return r1, r2
    end
end

-- Run fn inside a savepoint: an API error it raises undoes only its own
-- changes and comes back as the second result.
local function savepoint(c, fn, ...)
    Q(c, "SAVEPOINT item")
    local ok, r = pcall(fn, ...)
    if ok then
        Q(c, "RELEASE item")
        return r
    end
    Q(c, "ROLLBACK TO item")
    Q(c, "RELEASE item")
    if type(r) == "table" and r.tag then return nil, r end
    error(r, 0)
end

local function rand_hex(n)
    local f = assert(io.open("/dev/urandom", "rb"))
    local b = f:read(n)
    f:close()
    return (b:gsub(".", function(ch) return string.format("%02x", ch:byte()) end))
end

-- names and paths -------------------------------------------------------------

local function utf8_ok(s)
    local i, n = 1, #s
    while i <= n do
        local b = s:byte(i)
        local k, lo, hi = 0, 0x80, 0xBF
        if b < 0x80 then k = 0
        elseif b >= 0xC2 and b <= 0xDF then k = 1
        elseif b >= 0xE0 and b <= 0xEF then
            k = 2
            if b == 0xE0 then lo = 0xA0 elseif b == 0xED then hi = 0x9F end
        elseif b >= 0xF0 and b <= 0xF4 then
            k = 3
            if b == 0xF0 then lo = 0x90 elseif b == 0xF4 then hi = 0x8F end
        else
            return false
        end
        for j = 1, k do
            local cb = s:byte(i + j)
            if not cb then return false end
            if j == 1 then
                if cb < lo or cb > hi then return false end
            elseif cb < 0x80 or cb > 0xBF then
                return false
            end
        end
        i = i + k + 1
    end
    return true
end

local function valid_name(n)
    return type(n) == "string" and #n >= 1 and #n <= 255 and n ~= "." and n ~= ".."
        and not n:find("[%z\1-\31/\127]") and not n:find("^ ") and not n:find(" $")
        and utf8_ok(n)
end
_M.valid_name = valid_name

local function check_name(n)
    if not valid_name(n) then
        throw(400, "invalid_name", "invalid name: " .. (type(n) == "string" and n or type(n)))
    end
end

---Split an absolute path into its components ({} for "/").
local function split_path(p)
    if type(p) ~= "string" or p:sub(1, 1) ~= "/" then
        throw(400, "bad_request", "path must be a string starting with /")
    end
    if p == "/" then return {} end
    local comps = {}
    for comp in (p:sub(2) .. "/"):gmatch("([^/]*)/") do
        if comp == "" then throw(400, "bad_request", "empty path component (double or trailing slash)") end
        check_name(comp)
        comps[#comps + 1] = comp
    end
    if #comps > 64 then throw(400, "invalid_name", "path deeper than 64 components") end
    return comps
end
_M.split_path = function(p)
    local ok, r = pcall(split_path, p)
    if ok then return r end
    return nil, r
end

local function join_path(base, name)
    return (base == "/" and "" or base) .. "/" .. name
end

-- nodes ---------------------------------------------------------------------

local NSEL = [[SELECT n.id, n.ns_id, n.parent_id, n.name, n.kind, n.cur_version,
    n.server_modified, n.deleted_at, n.trash_id, n.orig_path,
    v.manifest, v.size, v.mtime AS vmtime, v.created AS vcreated
    FROM nodes n LEFT JOIN versions v ON v.id = n.cur_version ]]

local function node_by_id(c, ns, id, any)
    local n = Q1(c, NSEL .. "WHERE n.id = ? AND n.ns_id = ?" ..
        (any and "" or " AND n.deleted_at IS NULL"), id, ns.id)
    if not n then throw(404, "not_found", "no such file or folder") end
    return n
end

local function child(c, parent, name)
    return Q1(c, NSEL .. "WHERE n.parent_id = ? AND n.name = ? AND n.deleted_at IS NULL", parent, name)
end

local function node_path(c, id)
    local rows = Q(c, [[WITH RECURSIVE a(id, parent_id, name, d) AS (
        SELECT id, parent_id, name, 0 FROM nodes WHERE id = ?
        UNION ALL SELECT n.id, n.parent_id, n.name, a.d + 1 FROM nodes n JOIN a ON n.id = a.parent_id
        WHERE a.d < 70)
        SELECT name, parent_id FROM a ORDER BY d DESC]], id)
    local t = {}
    for i, r in ipairs(rows) do
        if i > 1 or r.parent_id ~= nil then t[#t + 1] = r.name end
    end
    return "/" .. table.concat(t, "/")
end

local function resolve(c, ns, comps)
    local cur = node_by_id(c, ns, ns.root_id)
    for i, comp in ipairs(comps) do
        if cur.kind ~= 0 then throw(404, "not_found", "no such path (a component is a file)") end
        cur = child(c, cur.id, comp)
        if not cur then throw(404, "not_found", "no such path: /" .. table.concat(comps, "/", 1, i)) end
    end
    return cur
end

---The node named by args.path / args.id (or from_path / from_id with prefix
---"from_"), and its path.
local function target(c, ns, args, prefix, any)
    prefix = prefix or ""
    local p, id = args[prefix .. "path"], args[prefix .. "id"]
    if (p == nil) == (id == nil) then
        throw(400, "bad_request", "give exactly one of " .. prefix .. "path and " .. prefix .. "id")
    end
    if p ~= nil then
        local comps = split_path(p)
        return resolve(c, ns, comps), (#comps == 0 and "/" or "/" .. table.concat(comps, "/"))
    end
    local n = node_by_id(c, ns, parse_id(id, "n"), any)
    return n, node_path(c, n.id)
end

local function thumb_sizes(c, ns_id, hash)
    local t = {}
    for _, r in ipairs(Q(c, "SELECT size FROM thumbs WHERE ns_id = ? AND content_hash = ? ORDER BY size",
        ns_id, hash)) do
        t[#t + 1] = r.size
    end
    return t
end

local function entry(c, n, path)
    if n.kind == 0 then
        return { tag = "folder", id = nid(n.id), parent_id = nid(n.parent_id), name = n.name,
            path = path, server_modified = n.server_modified }
    end
    return { tag = "file", id = nid(n.id), parent_id = nid(n.parent_id), name = n.name, path = path,
        size = n.size, content_hash = n.manifest, rev = "r:" .. tostring(n.cur_version),
        mtime = n.vmtime, server_modified = n.vcreated, mime = mime.of(n.name),
        thumbnails = thumb_sizes(c, n.ns_id, n.manifest) }
end

local function deleted_entry(n, path, at)
    return { tag = "deleted", id = nid(n.id), parent_id = nid(n.parent_id), name = n.name,
        path = path, deleted_at = at or n.deleted_at }
end

local function journal(c, ns, node, old_parent, t)
    Q(c, "INSERT INTO journal (ns_id, node_id, old_parent, at) VALUES (?, ?, ?, ?)",
        ns.id, node, old_parent, t)
end

local function journal_subtree(c, ns, top, t)
    Q(c, [[WITH RECURSIVE s(id, parent_id) AS (
        SELECT id, parent_id FROM nodes WHERE parent_id = ? AND deleted_at IS NULL
        UNION ALL SELECT n.id, n.parent_id FROM nodes n JOIN s ON n.parent_id = s.id
        WHERE n.deleted_at IS NULL)
        INSERT INTO journal (ns_id, node_id, old_parent, at) SELECT ?, id, parent_id, ? FROM s]],
        top, ns.id, t)
end

local function new_node(c, ns, parent, name, kind, t, mtime)
    local r = Q1(c, "INSERT INTO nodes (ns_id, parent_id, name, kind, created, mtime, server_modified) " ..
        "VALUES (?, ?, ?, ?, ?, ?, ?) RETURNING id", ns.id, parent, name, kind, t, mtime, t)
    Q(c, "INSERT INTO names (rowid, name) VALUES (?, ?)", r.id, name)
    journal(c, ns, r.id, parent, t)
    return r.id
end

local function rename_fts(c, id, name)
    Q(c, "DELETE FROM names WHERE rowid = ?", id)
    Q(c, "INSERT INTO names (rowid, name) VALUES (?, ?)", id, name)
end

local function split_ext(name)
    local base, ext = name:match("^(.+)(%.[^.]*)$")
    if not base then return name, "" end
    return base, ext
end

local function free_name(c, parent, name)
    if not child(c, parent, name) then return name end
    local base, ext = split_ext(name)
    for k = 1, 10000 do
        local suffix = " (" .. k .. ")" .. ext
        local cand = base:sub(1, 255 - #suffix) .. suffix
        if not child(c, parent, cand) then return cand end
    end
    throw(409, "conflict", "no free name for " .. name)
end

local function conflicted_name(name)
    local base, ext = split_ext(name)
    local suffix = " (conflicted copy " .. os.date("!%Y-%m-%d") .. ")" .. ext
    return base:sub(1, 255 - #suffix) .. suffix
end

---mkdir -p of comps[1..n] under the root; returns the last folder's id.
---dry: don't create; returns nil at the first missing folder.
local function mkdirs(c, ns, comps, n, t, dry)
    local cur = ns.root_id
    for i = 1, n do
        local ch = child(c, cur, comps[i])
        if ch then
            if ch.kind ~= 0 then
                throw(409, "not_a_folder", "/" .. table.concat(comps, "/", 1, i) .. " is a file")
            end
            cur = ch.id
        else
            if dry then return nil end
            cur = new_node(c, ns, cur, comps[i], 0, t)
        end
    end
    return cur
end

local function is_ancestor(c, anc, id)
    local rows = Q(c, [[WITH RECURSIVE a(id, parent_id) AS (
        SELECT id, parent_id FROM nodes WHERE id = ?
        UNION ALL SELECT n.id, n.parent_id FROM nodes n JOIN a ON n.id = a.parent_id)
        SELECT 1 AS x FROM a WHERE id = ? LIMIT 1]], id, anc)
    return #rows > 0
end

-- content: manifests, chunks, versions --------------------------------------

local function unpack_manifest(blob)
    local list = {}
    for i = 1, #blob, 36 do
        local hex = blob:sub(i, i + 31):gsub(".", function(ch) return string.format("%02x", ch:byte()) end)
        local a, b, cc, d = blob:byte(i + 32, i + 35)
        list[#list + 1] = { hex, a + b * 256 + cc * 65536 + d * 16777216 }
    end
    return list
end
_M.unpack_manifest = unpack_manifest

local function distinct(list)
    local seen, out = {}, {}
    for _, ch in ipairs(list) do
        if not seen[ch[1]] then seen[ch[1]] = true; out[#out + 1] = ch end
    end
    return out
end

-- man = {hash, size, blob}
local function add_version(c, ns, node, man, author, mtime, t)
    local m = Q1(c, "UPDATE manifests SET refs = refs + 1 WHERE hash = ? RETURNING refs", man.hash)
    local list = unpack_manifest(man.blob)
    if not m then
        Q(c, "INSERT INTO manifests (hash, size, nchunks, chunks, refs) VALUES (?, ?, ?, ?, 1)",
            man.hash, man.size, #list, db.blob(man.blob))
        for _, ch in ipairs(distinct(list)) do
            local r = Q(c, "UPDATE chunks SET refs = refs + 1, last_unref = NULL WHERE hash = ? RETURNING refs",
                ch[1])
            if #r == 0 then error("commit: chunk " .. ch[1] .. " has no row", 0) end
        end
    end
    for _, ch in ipairs(distinct(list)) do
        Q(c, "INSERT OR IGNORE INTO held (ns_id, chunk) VALUES (?, ?)", ns.id, ch[1])
    end
    local v = Q1(c, "INSERT INTO versions (node_id, manifest, size, mtime, created, author_id) " ..
        "VALUES (?, ?, ?, ?, ?, ?) RETURNING id", node, man.hash, man.size, mtime, t, author)
    Q(c, "UPDATE nodes SET cur_version = ?, mtime = ?, server_modified = ? WHERE id = ?",
        v.id, mtime, t, node)
    journal(c, ns, node, nil, t)        -- content changed: the change feed reports the node
    return v.id
end

local function release_version(c, ns_id, v, t)
    Q(c, "DELETE FROM versions WHERE id = ?", v.id)
    local m = Q1(c, "UPDATE manifests SET refs = refs - 1 WHERE hash = ? RETURNING refs, chunks", v.manifest)
    if m and m.refs <= 0 then
        Q(c, "DELETE FROM manifests WHERE hash = ?", v.manifest)
        for _, ch in ipairs(distinct(unpack_manifest(m.chunks))) do
            Q(c, "UPDATE chunks SET refs = refs - 1, last_unref = CASE WHEN refs <= 1 THEN ? " ..
                "ELSE last_unref END WHERE hash = ?", t, ch[1])
        end
    end
    local other = Q1(c, "SELECT 1 AS x FROM versions v JOIN nodes n ON n.id = v.node_id " ..
        "WHERE v.manifest = ? AND n.ns_id = ? LIMIT 1", v.manifest, ns_id)
    if not other then
        Q(c, "DELETE FROM thumbs WHERE ns_id = ? AND content_hash = ?", ns_id, v.manifest)
    end
end

-- Permanently delete nodes (and their versions): ids is a list.
local function purge_nodes(c, ns_id, ids, t)
    for _, id in ipairs(ids) do
        for _, v in ipairs(Q(c, "SELECT id, manifest FROM versions WHERE node_id = ?", id)) do
            release_version(c, ns_id, v, t)
        end
        Q(c, "DELETE FROM nodes WHERE id = ?", id)
        Q(c, "DELETE FROM names WHERE rowid = ?", id)
    end
end

local function usage(c, ns)
    local u = { current = 0, versions = 0, trash = 0 }
    local key = { [0] = "current", "versions", "trash" }
    for _, r in ipairs(Q(c, [[WITH v AS (
            SELECT v.manifest, v.size, CASE WHEN n.deleted_at IS NOT NULL THEN 2
                WHEN n.cur_version = v.id THEN 0 ELSE 1 END AS cat
            FROM versions v JOIN nodes n ON n.id = v.node_id WHERE n.ns_id = ?),
        m AS (SELECT manifest, MAX(size) AS size, MIN(cat) AS cat FROM v GROUP BY manifest)
        SELECT cat, SUM(size) AS s FROM m GROUP BY cat]], ns.id)) do
        u[key[r.cat]] = r.s
    end
    u.used = u.current + u.versions + u.trash
    local q = Q1(c, "SELECT quota FROM ns WHERE id = ?", ns.id)
    u.quota = q and q.quota or nil
    return u
end

local function check_quota(c, ns, extra)
    local q = Q1(c, "SELECT quota FROM ns WHERE id = ?", ns.id)
    if not (q and q.quota) then return end
    local u = usage(c, ns)
    if u.used + extra > q.quota then
        throw(507, "quota_exceeded", "quota exceeded", { used = u.used, quota = q.quota })
    end
end

-- Where a file upload lands. spec = {comps, mode, if_rev, autorename};
-- returns parent id (nil when dry and missing), name, existing node row
-- to add a version to (or nil: create).
local function place(c, ns, spec, t, dry)
    local comps = spec.comps
    local parent = mkdirs(c, ns, comps, #comps - 1, t, dry)
    local name = comps[#comps]
    if not parent then return nil, name, nil end
    local ex = child(c, parent, name)
    if not ex then
        if spec.mode == "update" and spec.if_rev and not spec.autorename then
            throw(409, "rev_mismatch", "the file no longer exists")
        end
        return parent, name, nil
    end
    if spec.mode == "overwrite" and ex.kind == 1 then return parent, name, ex end
    if spec.mode == "update" and ex.kind == 1 and spec.if_rev == ex.cur_version then
        return parent, name, ex
    end
    if spec.mode == "update" and ex.kind == 1 then
        if not spec.autorename then
            throw(409, "rev_mismatch", "the file has changed", { rev = "r:" .. ex.cur_version })
        end
        return parent, free_name(c, parent, conflicted_name(name)), nil
    end
    if not spec.autorename then throw(409, "conflict", "name exists: " .. name) end
    return parent, free_name(c, parent, name), nil
end

-- Commit one file: spec = {comps, mode, if_rev, autorename, size, mtime,
-- manifest, blob}. Returns the node row and its path.
local function commit_file(c, ns, user_id, spec, t)
    local parent, name, ex = place(c, ns, spec, t, false)
    local node
    if ex then
        node = ex.id
        if ex.manifest == spec.manifest then   -- same content: no new version
            return node_by_id(c, ns, node)
        end
    else
        node = new_node(c, ns, parent, name, 1, t, spec.mtime)
    end
    add_version(c, ns, node, { hash = spec.manifest, size = spec.size, blob = spec.blob },
        user_id, spec.mtime or t, t)
    return node_by_id(c, ns, node)
end

local function manifest_of(list)
    local blob = chunker.pack_manifest(list)
    return fsio.blake3_hex(blob), blob
end

-- namespaces ----------------------------------------------------------------

---ensure_ns(path, user_id) -> {id, root_id}: the user's drive, made on
---first use.
_M.ensure_ns = wrap(function(c, user_id)
    local r = Q1(c, "SELECT id, root_id FROM ns WHERE owner_id = ?", user_id)
    if r then return { id = r.id, root_id = r.root_id } end
    local t = now()
    local ns = Q1(c, "INSERT INTO ns (owner_id, created) VALUES (?, ?) RETURNING id", user_id, t)
    local root = Q1(c, "INSERT INTO nodes (ns_id, parent_id, name, kind, created, server_modified) " ..
        "VALUES (?, NULL, '', 0, ?, ?) RETURNING id", ns.id, t, t)
    Q(c, "UPDATE ns SET root_id = ? WHERE id = ?", root.id, ns.id)
    return { id = ns.id, root_id = root.id }
end, true)

_M.set_quota = wrap(function(c, user_id, quota)
    Q(c, "UPDATE ns SET quota = ? WHERE owner_id = ?", quota, user_id)
    return true
end, true)

-- metadata --------------------------------------------------------------------

_M.get_metadata = wrap(function(c, ns, args)
    local n, p = target(c, ns, args)
    return entry(c, n, p)
end)

local function max_seq(c, ns)
    local r = Q1(c, "SELECT MAX(seq) AS s FROM journal WHERE ns_id = ?", ns.id)
    return r and r.s or 0
end

local function list_page(c, ns, scope, base, recursive, after, limit)
    local rows
    if recursive then
        rows = Q(c, [[WITH RECURSIVE t(id, d, path) AS (
            SELECT id, 0, ? FROM nodes WHERE id = ?
            UNION ALL SELECT n.id, t.d + 1, t.path || '/' || n.name FROM nodes n JOIN t ON n.parent_id = t.id
            WHERE n.deleted_at IS NULL)
            SELECT t.d, t.path AS fpath, n.id, n.ns_id, n.parent_id, n.name, n.kind, n.cur_version,
                n.server_modified, v.manifest, v.size, v.mtime AS vmtime, v.created AS vcreated
            FROM t JOIN nodes n ON n.id = t.id LEFT JOIN versions v ON v.id = n.cur_version
            WHERE t.d > 0 AND (t.d, n.id) > (?, ?) ORDER BY t.d, n.id LIMIT ?]],
            base == "/" and "" or base, scope, after and after[1] or 0, after and after[2] or 0, limit + 1)
    else
        rows = Q(c, NSEL .. "WHERE n.parent_id = ? AND n.deleted_at IS NULL AND (n.kind, n.name) > (?, ?) " ..
            "ORDER BY n.kind, n.name LIMIT ?", scope, after and after[1] or -1, after and after[2] or "",
            limit + 1)
    end
    local entries, last = {}, nil
    for i = 1, math.min(#rows, limit) do
        local r = rows[i]
        entries[i] = entry(c, r, r.fpath or join_path(base, r.name))
        last = recursive and { r.d, r.id } or { r.kind, r.name }
    end
    return entries, #rows > limit, last
end

---list(path, ns, args) -> {entries, cursor = {s, r, q, b, a}, has_more}
_M.list = wrap(function(c, ns, args, limit)
    local n, p = target(c, ns, args)
    if n.kind ~= 0 then throw(409, "not_a_folder", "not a folder") end
    local q = max_seq(c, ns)
    local entries, more, last = list_page(c, ns, n.id, p, args.recursive == true, nil, limit)
    return { entries = entries, has_more = more,
        cursor = { s = n.id, r = args.recursive == true, q = q, a = more and last or nil } }
end)

_M.latest_cursor = wrap(function(c, ns, args)
    local n = target(c, ns, args)
    if n.kind ~= 0 then throw(409, "not_a_folder", "not a folder") end
    return { s = n.id, r = args.recursive == true, q = max_seq(c, ns) }
end)

-- Is node n (a live row) inside scope?
local function in_scope(c, n, scope, recursive)
    if n.deleted_at then return false end
    if n.id == scope then return false end
    if not recursive then return n.parent_id == scope end
    return is_ancestor(c, scope, n.parent_id) and not Q1(c, [[WITH RECURSIVE a(id, parent_id, del) AS (
        SELECT id, parent_id, deleted_at FROM nodes WHERE id = ?
        UNION ALL SELECT n.id, n.parent_id, n.deleted_at FROM nodes n JOIN a ON n.id = a.parent_id
        WHERE a.id <> ?)
        SELECT 1 AS x FROM a WHERE del IS NOT NULL LIMIT 1]], n.parent_id, scope)
end

local function folder_in_scope(c, id, scope, recursive)
    if id == nil then return false end
    if id == scope then return true end
    if not recursive then return false end
    local n = Q1(c, "SELECT id, parent_id, deleted_at FROM nodes WHERE id = ?", id)
    return n ~= nil and in_scope(c, n, scope, true)
end

---Changes since cursor cur = {s, r, q}.
local function changes(c, ns, cur, limit)
    local scope = Q1(c, "SELECT id FROM nodes WHERE id = ? AND ns_id = ? AND deleted_at IS NULL", cur.s, ns.id)
    if not scope then throw(409, "cursor_reset", "the cursor's folder is gone") end
    local floor = Q1(c, "SELECT value FROM meta WHERE key = 'journal_floor'")
    if floor and tonumber(floor.value) > cur.q then
        throw(409, "cursor_reset", "the change journal no longer reaches back to this cursor")
    end
    local FETCH = 5000
    local rows = Q(c, "SELECT seq, node_id, old_parent FROM journal WHERE ns_id = ? AND seq > ? " ..
        "ORDER BY seq LIMIT ?", ns.id, cur.q, FETCH)
    local last, olds, order = {}, {}, {}
    for _, r in ipairs(rows) do
        last[r.node_id] = r.seq
        local o = olds[r.node_id] or {}
        o[#o + 1] = r.old_parent
        olds[r.node_id] = o
    end
    for id, seq in pairs(last) do order[#order + 1] = { id, seq } end
    table.sort(order, function(x, y) return x[2] < y[2] end)
    local entries, q = {}, cur.q
    for _, o in ipairs(order) do
        if #entries >= limit then
            return entries, true, q
        end
        local id = o[1]
        local n = Q1(c, NSEL .. "WHERE n.id = ?", id)
        if n and in_scope(c, n, cur.s, cur.r) then
            entries[#entries + 1] = entry(c, n, node_path(c, id))
        else
            for _, op in ipairs(olds[id]) do
                if folder_in_scope(c, op, cur.s, cur.r) then
                    if n then
                        entries[#entries + 1] = deleted_entry(n, n.orig_path or node_path(c, id),
                            n.deleted_at or now())
                    else
                        entries[#entries + 1] = { tag = "deleted", id = nid(id), deleted_at = now() }
                    end
                    break
                end
            end
        end
        q = o[2]
    end
    if #rows > 0 then q = rows[#rows].seq end
    return entries, #rows == FETCH, q
end

---list_continue(path, ns, cur, limit): cur is a decoded cursor.
_M.list_continue = wrap(function(c, ns, cur, limit)
    if cur.a then
        local n = Q1(c, NSEL .. "WHERE n.id = ? AND n.ns_id = ? AND n.deleted_at IS NULL", cur.s, ns.id)
        if not n then throw(409, "cursor_reset", "the listed folder is gone") end
        local entries, more, last = list_page(c, ns, n.id, node_path(c, n.id), cur.r, cur.a, limit)
        return { entries = entries, has_more = more,
            cursor = { s = cur.s, r = cur.r, q = cur.q, a = more and last or nil } }
    end
    local entries, more, q = changes(c, ns, cur, limit)
    return { entries = entries, has_more = more, cursor = { s = cur.s, r = cur.r, q = q } }
end)

---has_changes(path, ns, cur) -> bool (longpoll)
_M.has_changes = wrap(function(c, ns, cur)
    if cur.q >= max_seq(c, ns) then return false end
    local entries = changes(c, ns, cur, 1)
    return #entries > 0
end)

_M.create_folder = wrap(function(c, ns, args)
    local comps = split_path(args.path)
    if #comps == 0 then
        if args.parents then return entry(c, node_by_id(c, ns, ns.root_id), "/") end
        throw(409, "conflict", "the root exists")
    end
    local t = now()
    local parent
    if args.parents then
        parent = mkdirs(c, ns, comps, #comps - 1, t)
    else
        local pn = resolve(c, ns, { unpack(comps, 1, #comps - 1) })
        if pn.kind ~= 0 then throw(409, "not_a_folder", "the parent is a file") end
        parent = pn.id
    end
    local name = comps[#comps]
    local ex = child(c, parent, name)
    if ex then
        if args.parents and ex.kind == 0 then
            return entry(c, ex, "/" .. table.concat(comps, "/"))
        end
        if not args.autorename then throw(409, "conflict", "name exists: " .. name) end
        name = free_name(c, parent, name)
    end
    local id = new_node(c, ns, parent, name, 0, t)
    comps[#comps] = name
    return entry(c, node_by_id(c, ns, id), "/" .. table.concat(comps, "/"))
end, true)

-- Destination of a move/copy: parent id and a free name.
local function dest(c, ns, to_path, autorename, self_id)
    local comps = split_path(to_path)
    if #comps == 0 then throw(409, "conflict", "the destination is the root") end
    local pn = resolve(c, ns, { unpack(comps, 1, #comps - 1) })
    if pn.kind ~= 0 then throw(409, "not_a_folder", "the destination's parent is a file") end
    local name = comps[#comps]
    local ex = child(c, pn.id, name)
    if ex and ex.id ~= self_id then
        if not autorename then throw(409, "conflict", "name exists: " .. name) end
        name = free_name(c, pn.id, name)
    end
    comps[#comps] = name
    return pn.id, name, "/" .. table.concat(comps, "/")
end

_M.move = wrap(function(c, ns, args)
    local n = target(c, ns, args, "from_")
    if n.id == ns.root_id then throw(400, "bad_request", "cannot move the root") end
    if args.if_rev ~= nil and n.kind == 1 and parse_id(args.if_rev, "r") ~= n.cur_version then
        throw(409, "rev_mismatch", "the file has changed", { rev = "r:" .. n.cur_version })
    end
    local comps = split_path(args.to_path)
    if #comps == 0 then throw(409, "conflict", "the destination is the root") end
    local pn = resolve(c, ns, { unpack(comps, 1, #comps - 1) })
    if pn.kind ~= 0 then throw(409, "not_a_folder", "the destination's parent is a file") end
    if n.kind == 0 and is_ancestor(c, n.id, pn.id) then
        throw(400, "cycle", "cannot move a folder into itself")
    end
    if pn.id == n.parent_id and comps[#comps] == n.name then
        return entry(c, n, "/" .. table.concat(comps, "/"))
    end
    local parent, name, p = dest(c, ns, args.to_path, args.autorename, n.id)
    local t = now()
    Q(c, "UPDATE nodes SET parent_id = ?, name = ?, server_modified = CASE WHEN kind = 0 THEN ? " ..
        "ELSE server_modified END WHERE id = ?", parent, name, t, n.id)
    if name ~= n.name then rename_fts(c, n.id, name) end
    journal(c, ns, n.id, n.parent_id, t)
    if n.kind == 0 and parent ~= n.parent_id then journal_subtree(c, ns, n.id, t) end
    return entry(c, node_by_id(c, ns, n.id), p)
end, true)

local function copy_node(c, ns, n, parent, name, t, user_id)
    local id = new_node(c, ns, parent, name, n.kind, t, n.vmtime)
    if n.kind == 1 then
        local v = Q1(c, "SELECT manifest, size, mtime FROM versions WHERE id = ?", n.cur_version)
        local m = Q1(c, "SELECT chunks FROM manifests WHERE hash = ?", v.manifest)
        add_version(c, ns, id, { hash = v.manifest, size = v.size, blob = m.chunks }, user_id, v.mtime, t)
    else
        for _, ch in ipairs(Q(c, NSEL .. "WHERE n.parent_id = ? AND n.deleted_at IS NULL", n.id)) do
            copy_node(c, ns, ch, id, ch.name, t, user_id)
        end
    end
    return id
end

_M.copy = wrap(function(c, ns, user_id, args)
    local n = target(c, ns, args, "from_")
    if n.id == ns.root_id then throw(400, "bad_request", "cannot copy the root") end
    local comps = split_path(args.to_path)
    if #comps == 0 then throw(409, "conflict", "the destination is the root") end
    local pn = resolve(c, ns, { unpack(comps, 1, #comps - 1) })
    if pn.kind ~= 0 then throw(409, "not_a_folder", "the destination's parent is a file") end
    if n.kind == 0 and is_ancestor(c, n.id, pn.id) then
        throw(400, "cycle", "cannot copy a folder into itself")
    end
    local parent, name, p = dest(c, ns, args.to_path, args.autorename)
    local id = copy_node(c, ns, n, parent, name, now(), user_id)
    return entry(c, node_by_id(c, ns, id), p)
end, true)

_M.delete = wrap(function(c, ns, args)
    local n, p = target(c, ns, args)
    if n.id == ns.root_id then throw(400, "bad_request", "cannot delete the root") end
    if args.if_rev ~= nil and n.kind == 1 and parse_id(args.if_rev, "r") ~= n.cur_version then
        throw(409, "rev_mismatch", "the file has changed", { rev = "r:" .. n.cur_version })
    end
    local t = now()
    Q(c, [[WITH RECURSIVE s(id) AS (SELECT ?
        UNION ALL SELECT n.id FROM nodes n JOIN s ON n.parent_id = s.id WHERE n.deleted_at IS NULL)
        UPDATE nodes SET deleted_at = ?, trash_id = ? WHERE id IN (SELECT id FROM s)]], n.id, t, n.id)
    Q(c, "UPDATE nodes SET orig_path = ? WHERE id = ?", p, n.id)
    journal(c, ns, n.id, n.parent_id, t)
    return deleted_entry(n, p, t)
end, true)

-- trash -----------------------------------------------------------------------

_M.list_trash = wrap(function(c, ns, limit, after)
    local rows = Q(c, NSEL .. "WHERE n.ns_id = ? AND n.trash_id = n.id AND (n.deleted_at, n.id) < (?, ?) " ..
        "ORDER BY n.deleted_at DESC, n.id DESC LIMIT ?", ns.id,
        after and after[1] or 9e15, after and after[2] or 9e15, limit + 1)
    local entries, last = {}, nil
    for i = 1, math.min(#rows, limit) do
        local r = rows[i]
        local e = entry(c, r, r.orig_path)
        e.deleted_at, e.original_path = r.deleted_at, r.orig_path
        entries[i] = e
        last = { r.deleted_at, r.id }
    end
    return { entries = entries, has_more = #rows > limit, after = #rows > limit and last or nil }
end)

_M.restore = wrap(function(c, ns, args)
    local id = parse_id(args.id, "n")
    local n = Q1(c, NSEL .. "WHERE n.id = ? AND n.ns_id = ? AND n.trash_id = n.id", id, ns.id)
    if not n then throw(404, "not_found", "no such item in the trash") end
    local comps = split_path(args.to_path or n.orig_path)
    if #comps == 0 then throw(400, "bad_request", "cannot restore onto the root") end
    local t = now()
    local parent = mkdirs(c, ns, comps, #comps - 1, t)
    local name = free_name(c, parent, comps[#comps])
    comps[#comps] = name
    Q(c, "UPDATE nodes SET deleted_at = NULL, trash_id = NULL WHERE trash_id = ? AND id <> ?", id, id)
    Q(c, "UPDATE nodes SET deleted_at = NULL, trash_id = NULL, orig_path = NULL, parent_id = ?, name = ? " ..
        "WHERE id = ?", parent, name, id)
    if name ~= n.name then rename_fts(c, id, name) end
    journal(c, ns, id, n.parent_id, t)
    if n.kind == 0 then journal_subtree(c, ns, id, t) end
    return entry(c, node_by_id(c, ns, id), "/" .. table.concat(comps, "/"))
end, true)

local function purge_trash_item(c, ns_id, id, t)
    local ids = {}
    for _, r in ipairs(Q(c, "SELECT id FROM nodes WHERE trash_id = ?", id)) do ids[#ids + 1] = r.id end
    purge_nodes(c, ns_id, ids, t)
end

_M.purge = wrap(function(c, ns, args)
    local id = parse_id(args.id, "n")
    local n = Q1(c, "SELECT id FROM nodes WHERE id = ? AND ns_id = ? AND trash_id = id", id, ns.id)
    if not n then throw(404, "not_found", "no such item in the trash") end
    purge_trash_item(c, ns.id, id, now())
    return {}
end, true)

_M.empty_trash = wrap(function(c, ns)
    local t, k = now(), 0
    for _, r in ipairs(Q(c, "SELECT id FROM nodes WHERE ns_id = ? AND trash_id = id", ns.id)) do
        purge_trash_item(c, ns.id, r.id, t)
        k = k + 1
    end
    return { purged = k }
end, true)

-- versions ------------------------------------------------------------------

_M.list_revisions = wrap(function(c, ns, args, limit)
    local n = target(c, ns, args, nil, true)
    if n.kind ~= 1 then throw(409, "is_a_folder", "folders have no revisions") end
    local out = {}
    for _, v in ipairs(Q(c, "SELECT id, size, manifest, mtime, created, author_id FROM versions " ..
        "WHERE node_id = ? ORDER BY id DESC LIMIT ?", n.id, limit)) do
        out[#out + 1] = { rev = "r:" .. v.id, size = v.size, content_hash = v.manifest, mtime = v.mtime,
            server_modified = v.created, author_id = v.author_id }
    end
    return { is_deleted = n.deleted_at ~= nil, entries = out }
end)

_M.restore_revision = wrap(function(c, ns, user_id, args)
    local n, p = target(c, ns, args)
    if n.kind ~= 1 then throw(409, "is_a_folder", "folders have no revisions") end
    local v = Q1(c, "SELECT v.*, m.chunks FROM versions v JOIN manifests m ON m.hash = v.manifest " ..
        "WHERE v.id = ? AND v.node_id = ?", parse_id(args.rev, "r"), n.id)
    if not v then throw(404, "not_found", "no such revision") end
    if v.id ~= n.cur_version then
        check_quota(c, ns, 0)
        add_version(c, ns, n.id, { hash = v.manifest, size = v.size, blob = v.chunks }, user_id, v.mtime, now())
    end
    return entry(c, node_by_id(c, ns, n.id), p)
end, true)

-- A version of a file for download: {name, size, content_hash, rev, mtime,
-- server_modified, chunks = {{hex, len}...}}. Without rev: the current one
-- of a live file; with rev: any version of the file (trashed too, by id).
local function version_of(c, ns, args)
    local n = target(c, ns, args, nil, args.rev ~= nil)
    if n.kind ~= 1 then throw(409, "is_a_folder", "this is a folder") end
    local vid = args.rev ~= nil and parse_id(args.rev, "r") or n.cur_version
    local v = Q1(c, "SELECT v.id, v.size, v.manifest, v.mtime, v.created, m.chunks FROM versions v " ..
        "JOIN manifests m ON m.hash = v.manifest WHERE v.id = ? AND v.node_id = ?", vid, n.id)
    if not v then throw(404, "not_found", "no such revision") end
    return { id = nid(n.id), name = n.name, size = v.size, content_hash = v.manifest, rev = "r:" .. v.id,
        mtime = v.mtime, server_modified = v.created, chunks = unpack_manifest(v.chunks),
        mime = mime.of(n.name) }
end

_M.content_info = wrap(version_of)

_M.get_manifest = wrap(function(c, ns, args)
    local v = version_of(c, ns, args)
    return { size = v.size, content_hash = v.content_hash, rev = v.rev, chunks = v.chunks }
end)

---chunk_size(path, ns, hash): the size of a chunk the drive may read, or a
---404 (held covers every chunk of the drive's files, all versions and the
---trash, and the chunks it uploaded itself).
_M.chunk_size = wrap(function(c, ns, hash)
    local r = Q1(c, "SELECT c.size FROM held h JOIN chunks c ON c.hash = h.chunk " ..
        "WHERE h.ns_id = ? AND h.chunk = ?", ns.id, hash)
    if not r then throw(404, "not_found", "no such chunk") end
    return r.size
end)

---zip_list(path, ns, ids, max) -> {name, items = {{path, dir, size, mtime,
---chunks}...}}: what a zip of these node ids holds. One folder: its
---contents at the top level (name = the folder's); otherwise the items
---themselves.
_M.zip_list = wrap(function(c, ns, ids, max)
    local items, zname = {}, nil
    local function add_file(n, p)
        local m = Q1(c, "SELECT chunks FROM manifests WHERE hash = ?", n.manifest)
        items[#items + 1] = { path = p, dir = false, size = n.size, mtime = n.vmtime,
            chunks = unpack_manifest(m.chunks) }
        if #items > max then throw(413, "too_large", "more than " .. max .. " files") end
    end
    local function walk(folder, prefix)
        local kids = Q(c, NSEL .. "WHERE n.parent_id = ? AND n.deleted_at IS NULL ORDER BY n.kind, n.name", folder)
        for _, k in ipairs(kids) do
            local p = prefix .. k.name
            if k.kind == 1 then
                add_file(k, p)
            else
                items[#items + 1] = { path = p .. "/", dir = true, size = 0, mtime = k.server_modified }
                walk(k.id, p .. "/")
            end
        end
    end
    local nodes = {}
    for i, s in ipairs(ids) do nodes[i] = node_by_id(c, ns, parse_id(s, "n")) end
    if #nodes == 1 and nodes[1].kind == 0 then
        zname = nodes[1].id == ns.root_id and "drive" or nodes[1].name
        walk(nodes[1].id, "")
    else
        for _, n in ipairs(nodes) do
            if n.kind == 1 then
                add_file(n, n.name)
            else
                items[#items + 1] = { path = n.name .. "/", dir = true, size = 0, mtime = n.server_modified }
                walk(n.id, n.name .. "/")
            end
        end
    end
    return { name = zname, items = items }
end)

-- search, usage ---------------------------------------------------------------

_M.search = wrap(function(c, ns, args, limit)
    local words = {}
    for w in args.query:gmatch("%S+") do
        words[#words + 1] = '"' .. w:gsub('"', '""') .. '"*'
    end
    if #words == 0 then throw(400, "bad_request", "empty query") end
    local base = "/"
    local scope
    if args.path and args.path ~= "/" then
        local n
        n, base = target(c, ns, { path = args.path })
        scope = n.id
    end
    local kind = args.kind == "file" and 1 or args.kind == "folder" and 0 or nil
    local rows = Q(c, NSEL .. "JOIN names ON names.rowid = n.id WHERE names MATCH ? AND n.ns_id = ? " ..
        "AND n.deleted_at IS NULL AND n.id <> ? " .. (kind and ("AND n.kind = " .. kind .. " ") or "") ..
        "ORDER BY names.rank LIMIT 5000", table.concat(words, " "), ns.id, ns.root_id)
    local out = {}
    for _, r in ipairs(rows) do
        if not scope or is_ancestor(c, scope, r.parent_id) then
            if #out == limit then return { entries = out, has_more = true } end
            local p = node_path(c, r.id)
            if base == "/" or p:sub(1, #base + 1) == base .. "/" then
                out[#out + 1] = entry(c, r, p)
            end
        end
    end
    return { entries = out, has_more = false }
end)

_M.usage = wrap(usage)

-- thumbnails ------------------------------------------------------------------

local function thumb_target(c, ns, args)
    local n = node_by_id(c, ns, parse_id(args.id, "n"), args.rev ~= nil)
    if n.kind ~= 1 then throw(409, "is_a_folder", "this is a folder") end
    if args.rev == nil then return n.manifest end
    local v = Q1(c, "SELECT manifest FROM versions WHERE id = ? AND node_id = ?", parse_id(args.rev, "r"), n.id)
    if not v then throw(404, "not_found", "no such revision") end
    return v.manifest
end

_M.thumb_put = wrap(function(c, ns, args, ctype, bytes)
    local h = thumb_target(c, ns, args)
    local t = now()
    local new = not Q1(c, "SELECT 1 AS x FROM thumbs WHERE ns_id = ? AND content_hash = ? AND size = ?",
        ns.id, h, args.size)
    Q(c, "INSERT OR REPLACE INTO thumbs (ns_id, content_hash, size, mime, bytes, created) " ..
        "VALUES (?, ?, ?, ?, ?, ?)", ns.id, h, args.size, ctype, db.blob(bytes), t)
    if new then   -- entries' `thumbnails` changed: report the live files with this content
        Q(c, "INSERT INTO journal (ns_id, node_id, old_parent, at) SELECT ?, n.id, NULL, ? " ..
            "FROM nodes n JOIN versions v ON v.id = n.cur_version " ..
            "WHERE n.ns_id = ? AND v.manifest = ? AND n.deleted_at IS NULL", ns.id, t, ns.id, h)
    end
    return true
end, true)

_M.thumb_get = wrap(function(c, ns, args)
    local h = thumb_target(c, ns, args)
    local r = Q1(c, "SELECT mime, bytes FROM thumbs WHERE ns_id = ? AND content_hash = ? AND size = ?",
        ns.id, h, args.size)
    if not r then throw(404, "not_found", "no thumbnail") end
    return { mime = r.mime, bytes = r.bytes, content_hash = h }
end)

-- negotiated upload -------------------------------------------------------------

local function upload_row(c, ns, id, t)
    local u = Q1(c, "SELECT * FROM uploads WHERE id = ?", id)
    if not u or u.ns_id ~= ns.id or u.expires < t then
        throw(404, "upload_not_found", "no such upload session")
    end
    return u
end

-- Check one file of upload/start; returns the parsed spec (or raises).
local function check_file(f, i)
    if type(f) ~= "table" then throw(400, "bad_request", "files[" .. i .. "] is not an object") end
    local size = f.size
    if type(size) ~= "number" or size < 0 or size ~= math.floor(size) then
        throw(400, "bad_request", "files[" .. i .. "].size must be a non-negative integer")
    end
    if type(f.chunks) ~= "table" then throw(400, "bad_request", "files[" .. i .. "].chunks must be an array") end
    local list, sum = {}, 0
    for k, ch in ipairs(f.chunks) do
        if type(ch) ~= "table" or type(ch[1]) ~= "string" or type(ch[2]) ~= "number" then
            throw(400, "bad_manifest", "files[" .. i .. "].chunks[" .. (k - 1) .. "] must be [hash, length]")
        end
        if not ch[1]:match("^" .. ("[0-9a-f]"):rep(64) .. "$") then
            throw(400, "bad_request", "chunk hashes are 64 lowercase hex digits")
        end
        local len = ch[2]
        if len < 1 or len > chunker.MAX or len ~= math.floor(len) then
            throw(400, "bad_manifest", "chunk length out of range (1.." .. chunker.MAX .. ")")
        end
        sum = sum + len
        list[k] = { ch[1], len }
    end
    if sum ~= size then throw(400, "bad_manifest", "files[" .. i .. "]: chunk lengths do not add up to size") end
    local hash, blob = manifest_of(list)
    if f.content_hash ~= nil and f.content_hash ~= hash then
        throw(400, "bad_manifest", "files[" .. i .. "]: content_hash does not match the chunk list")
    end
    local mode = f.mode or "add"
    if mode ~= "add" and mode ~= "overwrite" and mode ~= "update" then
        throw(400, "bad_request", "mode must be add, overwrite or update")
    end
    local mtime = f.mtime
    if mtime ~= nil and (type(mtime) ~= "number" or mtime ~= math.floor(mtime)) then
        throw(400, "bad_request", "mtime must be an integer (ms)")
    end
    if type(f.path) ~= "string" then throw(400, "bad_request", "files[" .. i .. "].path must be a string") end
    return { path = f.path, size = size, mtime = mtime, list = list, manifest = hash, blob = blob,
        mode = mode, if_rev_s = f.if_rev, autorename = f.autorename == true }
end

-- The parts of a spec that can fail per file (path, place()).
local function precheck(c, ns, s, t)
    s.comps = split_path(s.path)
    if #s.comps == 0 then throw(409, "conflict", "cannot upload onto the root") end
    s.if_rev = s.if_rev_s ~= nil and parse_id(s.if_rev_s, "r") or nil
    place(c, ns, s, t, true)
end

local function err_of(e)
    if type(e) == "table" and e.tag then return e end
    error(e, 0)
end

local function chunk_present(c, ns, hash)
    return Q1(c, "SELECT 1 AS x FROM held h JOIN chunks c ON c.hash = h.chunk " ..
        "WHERE h.ns_id = ? AND h.chunk = ?", ns.id, hash) ~= nil
        and fsio.chunk_exists(cfg.chunks, hash)
end

---upload_start(path, ns, user_id, files, kind, ttl_ms, trust_none)
---trust_none: every chunk is needed (the single-request upload, which has
---the bytes anyway).
_M.upload_start = wrap(function(c, ns, user_id, files, kind, ttl, trust_none)
    local t = now()
    local specs, total = {}, 0
    for i, f in ipairs(files) do
        specs[i] = check_file(f, i - 1)
        total = total + #specs[i].list
    end
    if total > 100000 then throw(413, "too_many_chunks", "more than 100,000 chunks") end
    local id = "u_" .. rand_hex(16)
    local res, accepted, bytes = {}, {}, 0
    for i, s in ipairs(specs) do
        local ok, e = pcall(precheck, c, ns, s, t)
        if ok then
            res[i] = { index = i - 1, status = "ok" }
            accepted[#accepted + 1] = i
            bytes = bytes + s.size
        else
            e = err_of(e)
            res[i] = { index = i - 1, status = "error", error = { tag = e.tag, message = e.message } }
            s.err = e
        end
    end
    check_quota(c, ns, bytes)
    Q(c, "INSERT INTO uploads (id, user_id, ns_id, kind, expires, created) VALUES (?, ?, ?, ?, ?, ?)",
        id, user_id, ns.id, kind, t + ttl, t)
    local seen, need = {}, {}
    for _, i in ipairs(accepted) do
        for _, ch in ipairs(specs[i].list) do
            local h, len = ch[1], ch[2]
            if seen[h] then
                if seen[h] ~= len then throw(400, "bad_manifest", "chunk " .. h .. " listed with two lengths") end
            else
                seen[h] = len
                local have = not trust_none and chunk_present(c, ns, h)
                Q(c, "INSERT INTO upload_chunks (upload_id, hash, len, have) VALUES (?, ?, ?, ?)",
                    id, h, len, have and 1 or 0)
                if not have then need[#need + 1] = h end
            end
        end
    end
    for i, s in ipairs(specs) do
        Q(c, "INSERT INTO upload_files (upload_id, idx, path, size, mtime, manifest, chunks, mode, if_rev, " ..
            "autorename, status, err_tag, err_msg) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            id, i - 1, s.path, s.size, s.mtime, s.manifest, db.blob(s.blob), s.mode, s.if_rev,
            s.autorename and 1 or 0, s.err and "error" or "pending",
            s.err and s.err.tag or nil, s.err and s.err.message or nil)
    end
    return { upload_id = id, expires = t + ttl, files = res, need = need }
end, true)

---chunk_check(path, ns, upload_id, hash) -> {len, have}
_M.chunk_check = wrap(function(c, ns, id, hash)
    local t = now()
    upload_row(c, ns, id, t)
    local r = Q1(c, "SELECT len, have FROM upload_chunks WHERE upload_id = ? AND hash = ?", id, hash)
    if not r then throw(400, "chunk_not_in_upload", "this chunk is not part of the upload") end
    return { len = r.len, have = r.have == 1 }
end)

---chunk_stored(path, ns_id, upload_id, hash, len, ttl, root?): the chunk
---file is in place; record (and pin) it. A negotiated upload pinned the
---chunk at upload/start. A tus upload pins it here, after storing; with
---`root` the file must still be there inside this transaction: the
---sweeper unlinks under the write lock, so once pinned here it stays (a
---file found already stored may have been swept in between).
_M.chunk_stored = wrap(function(c, ns_id, id, hash, len, ttl, root)
    local t = now()
    Q(c, "INSERT INTO chunks (hash, size, refs, created, last_unref) VALUES (?, ?, 0, ?, ?) " ..
        "ON CONFLICT(hash) DO NOTHING", hash, len, t, t)
    Q(c, "INSERT OR IGNORE INTO upload_chunks (upload_id, hash, len, have) VALUES (?, ?, ?, 1)", id, hash, len)
    Q(c, "UPDATE upload_chunks SET have = 1 WHERE upload_id = ? AND hash = ?", id, hash)
    if root and not fsio.chunk_exists(root, hash) then
        throw(409, "chunk_gone", "chunk " .. hash .. " was swept while being stored; resend")
    end
    Q(c, "INSERT OR IGNORE INTO held (ns_id, chunk) VALUES (?, ?)", ns_id, hash)
    Q(c, "UPDATE uploads SET expires = ? WHERE id = ?", t + ttl, id)
    return true
end, true)

local function end_upload(c, id)
    Q(c, "DELETE FROM upload_chunks WHERE upload_id = ?", id)
    Q(c, "DELETE FROM upload_files WHERE upload_id = ?", id)
    Q(c, "DELETE FROM uploads WHERE id = ?", id)
end

local function finish_one(c, ns, user_id, f, t)
    local list = unpack_manifest(f.chunks)
    local missing = {}
    for _, ch in ipairs(distinct(list)) do
        local r = Q1(c, "SELECT have FROM upload_chunks WHERE upload_id = ? AND hash = ?", f.upload_id, ch[1])
        if not r or r.have ~= 1 then missing[#missing + 1] = ch[1] end
    end
    if #missing > 0 then
        throw(400, "missing_chunks", #missing .. " chunks not uploaded yet", { missing = missing })
    end
    local spec = { comps = split_path(f.path), mode = f.mode, if_rev = f.if_rev,
        autorename = f.autorename == 1, size = f.size, mtime = f.mtime, manifest = f.manifest, blob = f.chunks }
    check_quota(c, ns, f.size)
    local n = commit_file(c, ns, user_id, spec, t)
    return n
end

---finish(path, ns, user_id, upload_id, indexes|nil) -> {files = {...}}
_M.finish = wrap(function(c, ns, user_id, id, indexes)
    local t = now()
    upload_row(c, ns, id, t)
    local files = Q(c, "SELECT * FROM upload_files WHERE upload_id = ? ORDER BY idx", id)
    local want
    if indexes then
        want = {}
        for _, k in ipairs(indexes) do want[k] = true end
    end
    local out = {}
    for _, f in ipairs(files) do
        if not want or want[f.idx] then
            if f.status == "error" then
                out[#out + 1] = { index = f.idx, tag = "error", error = { tag = f.err_tag, message = f.err_msg } }
            elseif f.status == "done" then
                local ok, n = pcall(node_by_id, c, ns, f.node_id)
                out[#out + 1] = { index = f.idx, tag = "ok",
                    entry = ok and entry(c, n, node_path(c, n.id)) or nil }
            else
                local n, e = savepoint(c, finish_one, c, ns, user_id, f, t)
                if n then
                    Q(c, "UPDATE upload_files SET status = 'done', node_id = ? WHERE upload_id = ? AND idx = ?",
                        n.id, id, f.idx)
                    f.status = "done"
                    out[#out + 1] = { index = f.idx, tag = "ok", entry = entry(c, n, node_path(c, n.id)) }
                else
                    ---@cast e table
                    if e.tag ~= "missing_chunks" then
                        Q(c, "UPDATE upload_files SET status = 'error', err_tag = ?, err_msg = ? " ..
                            "WHERE upload_id = ? AND idx = ?", e.tag, e.message, id, f.idx)
                        f.status = "error"
                    end
                    out[#out + 1] = { index = f.idx, tag = "error",
                        error = { tag = e.tag, message = e.message, missing = e.missing } }
                end
            end
        end
    end
    local pending = false
    for _, f in ipairs(files) do
        if f.status == "pending" then pending = true end
    end
    if not pending then end_upload(c, id) end
    return { files = out }
end, true)

_M.upload_status = wrap(function(c, ns, id)
    local u = upload_row(c, ns, id, now())
    local files, need = {}, {}
    for _, f in ipairs(Q(c, "SELECT idx, path, size, status FROM upload_files WHERE upload_id = ? ORDER BY idx", id)) do
        files[#files + 1] = { index = f.idx, path = f.path, size = f.size, status = f.status }
    end
    for _, r in ipairs(Q(c, "SELECT hash FROM upload_chunks WHERE upload_id = ? AND have = 0", id)) do
        need[#need + 1] = r.hash
    end
    return { upload_id = id, expires = u.expires, files = files, need = need }
end)

_M.upload_cancel = wrap(function(c, ns, id)
    upload_row(c, ns, id, now())
    end_upload(c, id)
    return {}
end, true)

-- tus -------------------------------------------------------------------------

---tus_create(path, ns, user_id, id, parent_id|nil, name, length, blake3, ttl)
_M.tus_create = wrap(function(c, ns, user_id, id, parent, name, length, blake3, ttl)
    check_name(name)
    if parent then
        local p = node_by_id(c, ns, parent)
        if p.kind ~= 0 then throw(409, "not_a_folder", "parent is a file") end
    end
    local t = now()
    Q(c, "INSERT INTO uploads (id, user_id, ns_id, kind, expires, created, tus_name, tus_parent, tus_length, " ..
        "tus_blake3) VALUES (?, ?, ?, 'tus', ?, ?, ?, ?, ?, ?)", id, user_id, ns.id, t + ttl, t, name,
        parent, length, blake3)
    return true
end, true)

---tus_get(path, id) -> upload row | false
_M.tus_get = wrap(function(c, id)
    local u = Q1(c, "SELECT * FROM uploads WHERE id = ? AND kind = 'tus'", id)
    return u or false
end)

---tus_commit(path, ns, id, list) -> entry: the upload is complete; list is
---{{hex, len}, ...} (every chunk stored and recorded).
_M.tus_commit = wrap(function(c, ns, id, list)
    local u = Q1(c, "SELECT * FROM uploads WHERE id = ? AND kind = 'tus'", id)
    if not u then throw(404, "upload_not_found", "no such upload") end
    local t = now()
    local hash, blob = manifest_of(list)
    -- Every listed chunk was stored and recorded before it was listed (a
    -- crash may still have lost the row where the commit was not synced).
    for _, ch in ipairs(distinct(list)) do
        Q(c, "INSERT INTO chunks (hash, size, refs, created, last_unref) VALUES (?, ?, 0, ?, ?) " ..
            "ON CONFLICT(hash) DO NOTHING", ch[1], ch[2], t, t)
    end
    local parent = u.tus_parent or ns.root_id
    local pn = Q1(c, "SELECT id FROM nodes WHERE id = ? AND deleted_at IS NULL", parent)
    if not pn then parent = ns.root_id end
    local comps = {}
    if parent ~= ns.root_id then
        for comp in node_path(c, parent):gmatch("[^/]+") do comps[#comps + 1] = comp end
    end
    comps[#comps + 1] = u.tus_name
    local n = commit_file(c, ns, u.user_id, { comps = comps, mode = "add", autorename = true,
        size = u.tus_length, mtime = t, manifest = hash, blob = blob }, t)
    end_upload(c, id)
    return entry(c, n, node_path(c, n.id))
end, true)

_M.tus_delete = wrap(function(c, id)
    end_upload(c, id)
    return true
end, true)

-- tokens ----------------------------------------------------------------------

local function token_out(r)
    local scopes = {}
    for s in r.scopes:gmatch("%S+") do scopes[#scopes + 1] = s end
    return { id = "t:" .. r.id, name = r.name, scopes = scopes, created = r.created, expires = r.expires,
        last_used = r.last_used }
end

_M.token_create = wrap(function(c, user_id, name, scopes, expires, hash)
    local r = Q1(c, "INSERT INTO tokens (user_id, name, hash, scopes, created, expires) VALUES (?, ?, ?, ?, ?, ?) " ..
        "RETURNING *", user_id, name, hash, table.concat(scopes, " "), now(), expires)
    return token_out(r)
end, true)

_M.token_list = wrap(function(c, user_id)
    local out = {}
    for _, r in ipairs(Q(c, "SELECT * FROM tokens WHERE user_id = ? ORDER BY id", user_id)) do
        out[#out + 1] = token_out(r)
    end
    return out
end)

_M.token_revoke = wrap(function(c, user_id, id)
    local r = Q(c, "DELETE FROM tokens WHERE id = ? AND user_id = ? RETURNING id", parse_id(id, "t"), user_id)
    if #r == 0 then throw(404, "not_found", "no such token") end
    return {}
end, true)

---token_auth(path, hash) -> {user_id, scopes = {...}} | false
_M.token_auth = wrap(function(c, hash)
    local t = now()
    local r = Q1(c, "SELECT * FROM tokens WHERE hash = ?", hash)
    if not r or (r.expires and r.expires < t) then return false end
    if not r.last_used or r.last_used < t - 60000 then
        Q(c, "UPDATE tokens SET last_used = ? WHERE id = ?", t, r.id)
    end
    local out = token_out(r)
    out.user_id = r.user_id
    return out
end)

-- garbage collection ------------------------------------------------------------

local function sweep_uploads(c, t)
    local tus, rows = {}, Q(c, "SELECT id, kind FROM uploads WHERE expires < ? LIMIT 1000", t)
    for _, u in ipairs(rows) do
        end_upload(c, u.id)
        if u.kind == "tus" then tus[#tus + 1] = u.id end
    end
    return { n = #rows, tus = tus }
end

local function sweep_trash(c, t, days)
    local k = 0
    for _, r in ipairs(Q(c, "SELECT id, ns_id FROM nodes WHERE trash_id = id AND deleted_at < ? LIMIT 200",
        t - days * 86400000)) do
        purge_trash_item(c, r.ns_id, r.id, t)
        k = k + 1
    end
    return k
end

local function sweep_versions(c, t, days, maxv)
    local k = 0
    -- files with more than maxv versions, some older than `days`
    for _, f in ipairs(Q(c, [[SELECT v.node_id, n.ns_id, n.cur_version, COUNT(*) AS nv FROM versions v
        JOIN nodes n ON n.id = v.node_id GROUP BY v.node_id HAVING nv > ? LIMIT 100]], maxv)) do
        local extra = f.nv - maxv
        for _, v in ipairs(Q(c, "SELECT id, manifest FROM versions WHERE node_id = ? AND id <> ? AND created < ? " ..
            "AND hold = 0 AND (retain_until IS NULL OR retain_until < ?) ORDER BY id LIMIT ?",
            f.node_id, f.cur_version, t - days * 86400000, t, extra)) do
            release_version(c, f.ns_id, v, t)
            k = k + 1
        end
    end
    return k
end

local function sweep_journal(c, t)
    local cut = t - 30 * 86400000
    local r = Q1(c, "SELECT MAX(seq) AS s FROM journal WHERE at < ?", cut)
    if r and r.s then
        Q(c, "DELETE FROM journal WHERE seq <= ?", r.s)
        Q(c, "INSERT OR REPLACE INTO meta (key, value) VALUES ('journal_floor', ?)", r.s)
    end
end

-- Delete unreferenced, unpinned chunks past the grace period. The file is
-- unlinked before the transaction commits: a crash in between leaves rows
-- whose file is gone, which upload_start (chunk_present) and fsck handle;
-- never a referenced chunk without its file.
local function sweep_chunks(c, t, grace)
    local rows = Q(c, "SELECT hash FROM chunks WHERE refs = 0 AND last_unref < ? AND " ..
        "NOT EXISTS (SELECT 1 FROM upload_chunks u WHERE u.hash = chunks.hash) LIMIT 500", t - grace)
    for _, r in ipairs(rows) do
        Q(c, "DELETE FROM chunks WHERE hash = ?", r.hash)
        Q(c, "DELETE FROM held WHERE chunk = ?", r.hash)
        local ok, err = fsio.unlink_chunk(cfg.chunks, r.hash)
        if not ok then error("unlink " .. r.hash .. ": " .. tostring(err), 0) end
    end
    return #rows
end

local function step(c, fn, ...)
    local ok, err = c:exec("BEGIN IMMEDIATE")
    if not ok then error("begin: " .. tostring(err), 0) end
    local pok, r = pcall(fn, c, ...)
    if not pok then c:exec("ROLLBACK"); error(r, 0) end
    local cok, cerr = c:exec("COMMIT")
    if not cok then c:exec("ROLLBACK"); error("commit: " .. tostring(cerr), 0) end
    return r
end

---sweep(path, opts) -> stats. opts: {grace_ms, trash_days, version_days,
---max_versions, now (optional, tests)}.
function _M.sweep(path, opts)
    local c, err = conn(path)
    if not c then return nil, err end
    local ok, res = pcall(function()
        local t = opts.now or now()
        local st = {}
        local up = step(c, sweep_uploads, t)
        for _, id in ipairs(up.tus) do fsio.tus_abort(cfg.tmp, id) end
        st.uploads = up.n
        st.trash = step(c, sweep_trash, t, opts.trash_days)
        st.versions = step(c, sweep_versions, t, opts.version_days, opts.max_versions)
        step(c, sweep_journal, t)
        st.chunks = 0
        repeat
            local k = step(c, sweep_chunks, t, opts.grace_ms)
            st.chunks = st.chunks + k
        until k < 500
        return st
    end)
    if not ok then return nil, res end
    return res
end

return _M
