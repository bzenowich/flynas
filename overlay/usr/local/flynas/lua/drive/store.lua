-- drive/store.lua: Drive metadata in its own SQLite file (drive.db under
-- the drive root, so the metadata lives and moves with the blobs).
--
-- Like drive/fsio.lua, every function takes and returns only plain values
-- and tables and never touches ngx.*, so drive/api.lua can run it in the
-- nginx thread pool: with drive.db on the array, a commit (WAL fsync) can
-- wait as long as any data write.
local db = require("util.db")

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS files (
    id        INTEGER PRIMARY KEY,
    parent_id INTEGER,              -- NULL = top level (no folder API yet)
    name      TEXT NOT NULL,
    size      INTEGER NOT NULL,
    blake3    TEXT NOT NULL,        -- hex; also the blob's name on disk
    mtime     INTEGER NOT NULL,     -- unix seconds
    owner_id  INTEGER NOT NULL      -- flynas.db users.id
);
CREATE INDEX IF NOT EXISTS files_parent ON files(parent_id, name);
CREATE INDEX IF NOT EXISTS files_blake3 ON files(blake3);
CREATE TABLE IF NOT EXISTS uploads (
    id        TEXT PRIMARY KEY,     -- tus upload id (32 hex)
    user_id   INTEGER NOT NULL,
    parent_id INTEGER,
    name      TEXT NOT NULL,
    length    INTEGER NOT NULL,
    created   INTEGER NOT NULL,
    blake3    TEXT                  -- client-claimed hash (Upload-Metadata), or NULL
);
]]

local _M = {}
local ready = {}   -- per Lua VM: schema created for this path

local function open(path)
    local conn, err = db.open(path)
    if not conn then return nil, err end
    if not ready[path] then
        local ok, serr = conn:exec(SCHEMA)
        if not ok then conn:close(); return nil, serr end
        ready[path] = true
    end
    return conn
end

local function run(path, f, ...)
    local conn, err = open(path)
    if not conn then return nil, err end
    local r1, r2 = f(conn, ...)
    conn:close()
    return r1, r2
end

function _M.create_upload(path, id, user_id, parent_id, name, length, blake3)
    return run(path, function(c)
        local _, err = c:query("INSERT INTO uploads (id, user_id, parent_id, name, length, created, blake3) " ..
            "VALUES (?, ?, ?, ?, ?, strftime('%s', 'now'), ?)", id, user_id, parent_id, name, length, blake3)
        if err then return nil, err end
        return true
    end)
end

function _M.get_upload(path, id)
    return run(path, function(c)
        local row, err = c:query_one("SELECT * FROM uploads WHERE id = ?", id)
        if err then return nil, err end
        return row or false
    end)
end

function _M.delete_upload(path, id)
    return run(path, function(c)
        local _, err = c:query("DELETE FROM uploads WHERE id = ?", id)
        if err then return nil, err end
        return true
    end)
end

-- commit_file: the upload's blob is in place; add the file row and drop the
-- upload row in one transaction. Returns the new file id.
function _M.commit_file(path, upload_id, parent_id, name, size, hex, owner_id)
    return run(path, function(c)
        local ok, err = c:exec("BEGIN IMMEDIATE")
        if not ok then return nil, err end
        local row
        row, err = c:query_one("INSERT INTO files (parent_id, name, size, blake3, mtime, owner_id) " ..
            "VALUES (?, ?, ?, ?, strftime('%s', 'now'), ?) RETURNING id",
            parent_id, name, size, hex, owner_id)
        if not err then
            _, err = c:query("DELETE FROM uploads WHERE id = ?", upload_id)
        end
        if err then c:exec("ROLLBACK"); return nil, err end
        ok, err = c:exec("COMMIT")
        if not ok then c:exec("ROLLBACK"); return nil, err end
        return row.id
    end)
end

function _M.get_file(path, id)
    return run(path, function(c)
        local row, err = c:query_one("SELECT * FROM files WHERE id = ?", id)
        if err then return nil, err end
        return row or false
    end)
end

-- list_files(path, parent_id, owner_id): owner_id nil = everybody's (admin).
function _M.list_files(path, parent_id, owner_id)
    return run(path, function(c)
        local rows, err
        if owner_id then
            rows, err = c:query("SELECT * FROM files WHERE parent_id IS ? AND owner_id = ? " ..
                "ORDER BY name", parent_id, owner_id)
        else
            rows, err = c:query("SELECT * FROM files WHERE parent_id IS ? ORDER BY name", parent_id)
        end
        if err then return nil, err end
        return rows
    end)
end

-- delete_file: returns the blob hex when no other row shares the content
-- (the caller unlinks the blob), false when it is still referenced.
function _M.delete_file(path, id)
    return run(path, function(c)
        local ok, err = c:exec("BEGIN IMMEDIATE")
        if not ok then return nil, err end
        local row
        row, err = c:query_one("DELETE FROM files WHERE id = ? RETURNING blake3", id)
        local left
        if not err and row then
            left, err = c:query_one("SELECT COUNT(*) AS n FROM files WHERE blake3 = ?", row.blake3)
        end
        if err then c:exec("ROLLBACK"); return nil, err end
        c:exec("COMMIT")
        if not row then return false end
        return left.n == 0 and row.blake3 or false
    end)
end

return _M
