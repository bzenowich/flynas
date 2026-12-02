local ffi = require("ffi")

ffi.cdef[[
    typedef struct sqlite3 sqlite3;
    typedef struct sqlite3_stmt sqlite3_stmt;

    int sqlite3_open(const char *filename, sqlite3 **ppDb);
    int sqlite3_close(sqlite3 *db);
    int sqlite3_exec(sqlite3 *db, const char *sql,
        int (*callback)(void*,int,char**,char**),
        void *arg, char **errmsg);
    void sqlite3_free(void *ptr);
    const char *sqlite3_errmsg(sqlite3 *db);

    int sqlite3_prepare_v2(sqlite3 *db, const char *sql, int nByte,
        sqlite3_stmt **ppStmt, const char **pzTail);
    int sqlite3_step(sqlite3_stmt *stmt);
    int sqlite3_finalize(sqlite3_stmt *stmt);
    int sqlite3_reset(sqlite3_stmt *stmt);

    int sqlite3_column_count(sqlite3_stmt *stmt);
    const char *sqlite3_column_name(sqlite3_stmt *stmt, int N);
    int sqlite3_column_type(sqlite3_stmt *stmt, int N);
    int sqlite3_column_int(sqlite3_stmt *stmt, int N);
    int64_t sqlite3_column_int64(sqlite3_stmt *stmt, int N);
    double sqlite3_column_double(sqlite3_stmt *stmt, int N);
    const char *sqlite3_column_text(sqlite3_stmt *stmt, int N);
    const void *sqlite3_column_blob(sqlite3_stmt *stmt, int N);
    int sqlite3_column_bytes(sqlite3_stmt *stmt, int N);
    int sqlite3_bind_blob(sqlite3_stmt *stmt, int idx,
        const void *value, int n, void(*)(void*));

    int sqlite3_bind_text(sqlite3_stmt *stmt, int idx,
        const char *value, int n, void(*)(void*));
    int sqlite3_bind_int(sqlite3_stmt *stmt, int idx, int value);
    int sqlite3_bind_int64(sqlite3_stmt *stmt, int idx, int64_t value);
    int sqlite3_bind_double(sqlite3_stmt *stmt, int idx, double value);
    int sqlite3_bind_null(sqlite3_stmt *stmt, int idx);
    int sqlite3_get_autocommit(sqlite3 *db);
]]

local SQLITE_OK = 0
local SQLITE_ROW = 100
local SQLITE_DONE = 101
local SQLITE_INTEGER = 1
local SQLITE_FLOAT = 2
local SQLITE_TEXT = 3
local SQLITE_BLOB = 4
local SQLITE_NULL = 5
local SQLITE_TRANSIENT = ffi.cast("void(*)(void*)", -1)

local lib = ffi.load("sqlite3")

---A SQLite connection (one per database per worker when shareable).
---@class util.db.conn
---@field _db ffi.cdata* sqlite3*
---@field _h ffi.cdata* sqlite3*[1], shared with the finalizer
---@field _shared boolean?
local _M = {}
local mt = { __index = _M }

local function open_conn(path)
    local handle = ffi.new("sqlite3*[1]")
    local rc = lib.sqlite3_open(path, handle)
    if rc ~= SQLITE_OK then
        local msg = "failed to open database: " .. path
        if handle[0] ~= nil then
            msg = ffi.string(lib.sqlite3_errmsg(handle[0]))
            lib.sqlite3_close(handle[0])
        end
        return nil, msg
    end

    local self = setmetatable({ _db = handle[0], _h = handle }, mt)

    -- Wait for a writer (nginx workers, the monitor timers) instead of
    -- failing at once with SQLITE_BUSY; a failed session lookup used to
    -- read as "no session" and log the user out.
    self:exec("PRAGMA busy_timeout = 5000")
    -- Set WAL mode and enable foreign keys
    self:exec("PRAGMA journal_mode = WAL")
    self:exec("PRAGMA foreign_keys = ON")

    ffi.gc(handle, function(h)
        if h[0] ~= nil then
            lib.sqlite3_close(h[0])
            h[0] = nil
        end
    end)

    return self
end

-- Per-worker shared connections for the system database.
--
-- Opening flynas.db per request used to cost 8 ms p50 (50+ ms p90) on the
-- Pi's SD card and closing it another 3 ms: when the last connection to a
-- WAL database closes, SQLite checkpoints and deletes -wal and -shm, and
-- the next open creates them again, each a synchronous UFS metadata
-- update. Measured 2026-11-27: open+query+close 11.6 ms p50 / 79 ms p90
-- with no other connection open, 1.5 ms with one held open, and the query
-- alone on a kept connection 0.09 ms. /api/session opened twice, which
-- was most of its 27 ms.
--
-- So db.open() hands every request and timer of a worker the same
-- connection for paths under /usr/local/flynas/ (the system DB on the root
-- fs), and close() keeps it. Not data-volume databases (Drive's drive.db):
-- an fd held for the worker's lifetime would make the volume's umount
-- fail. Not in init_by_lua (the master): a connection inherited across
-- fork() is unsafe in SQLite, so the master's open/close stays real.
--
-- Sharing is safe because query() and exec() never yield: each statement
-- is prepared, stepped and finalized inside one FFI call sequence, so
-- coroutines of the same worker can't interleave inside one, and no read
-- snapshot outlives a statement. Explicit transactions must not span a
-- yield (cosocket, ngx.sleep, helper pipe); close() rolls back one left
-- open so it can't leak into the next request.
local SHARED_PREFIX = "/usr/local/flynas/"
local shared = {}

local function shareable(path)
    if path:sub(1, #SHARED_PREFIX) ~= SHARED_PREFIX then
        return false
    end
    if type(ngx) ~= "table" or type(ngx.get_phase) ~= "function" then
        return false   -- standalone luajit, or a thread-pool VM
    end
    local ok, phase = pcall(ngx.get_phase)
    return ok and phase ~= nil and phase ~= "init"
end

---Open (or reuse this worker's shared) connection to the database at `path`.
---@param path string
---@return util.db.conn? conn
---@return string? err
function _M.open(path)
    if not shareable(path) then
        return open_conn(path)
    end
    local c = shared[path]
    if c and c._h[0] ~= nil then
        return c
    end
    local err
    c, err = open_conn(path)
    if not c then
        return nil, err
    end
    c._shared = true
    shared[path] = c
    return c
end

-- close() and the finalizer share handle[0]: closing must clear it, or
-- the finalizer closes the same pointer again later. By then malloc has
-- usually handed that address to a newer connection, which gets closed
-- under its owner (SQLITE_MISUSE, then a NULL read in worker 0 every few
-- hours: the monitor timer opens and closes a connection every 10 s).
function _M:close()
    if self._shared then
        if self._h[0] ~= nil and lib.sqlite3_get_autocommit(self._h[0]) == 0 then
            self:exec("ROLLBACK")
        end
        return
    end
    local h = self._h
    if h[0] ~= nil then
        lib.sqlite3_close(h[0])
        h[0] = nil
    end
    self._db = nil
end

function _M:exec(sql)
    local errmsg = ffi.new("char*[1]")
    local rc = lib.sqlite3_exec(self._db, sql, nil, nil, errmsg)
    if rc ~= SQLITE_OK then
        local msg = ffi.string(errmsg[0])
        lib.sqlite3_free(errmsg[0])
        return nil, msg
    end
    return true
end

-- Bind by explicit count, not ipairs: a nil in the middle of the
-- params (e.g. an optional column) must bind NULL, not truncate every
-- later parameter (ipairs/# stop at the first nil hole).
local function bind_params(stmt, params, n)
    for i = 1, n do
        local v = params[i]
        local t = type(v)
        if t == "string" then
            lib.sqlite3_bind_text(stmt, i, v, #v, SQLITE_TRANSIENT)
        elseif t == "table" and v.blob then
            -- db.blob(s): bind as a BLOB (binary-safe; text stops at NUL on read)
            lib.sqlite3_bind_blob(stmt, i, v.blob, #v.blob, SQLITE_TRANSIENT)
        elseif t == "number" then
            if v == math.floor(v) and v >= -2147483648 and v <= 2147483647 then
                lib.sqlite3_bind_int(stmt, i, v)
            elseif v == math.floor(v) and v >= -9007199254740992 and v <= 9007199254740992 then
                -- file sizes (Drive) pass 2^31; bound as a double they would
                -- come back REAL from expressions like SUM()
                lib.sqlite3_bind_int64(stmt, i, v)
            else
                lib.sqlite3_bind_double(stmt, i, v)
            end
        else
            lib.sqlite3_bind_null(stmt, i)
        end
    end
end

---Wrap a string so query() binds it as a BLOB (read back as a Lua string).
---@param s string
---@return {blob: string}
function _M.blob(s)
    return { blob = s }
end

---Run `sql` with `...` bound to its `?` parameters.
---@param sql string
---@param ... any
---@return table[]? rows one table per row, keyed by column name
---@return string? err
function _M:query(sql, ...)
    local stmt = ffi.new("sqlite3_stmt*[1]")
    local rc = lib.sqlite3_prepare_v2(self._db, sql, #sql, stmt, nil)
    if rc ~= SQLITE_OK then
        return nil, ffi.string(lib.sqlite3_errmsg(self._db))
    end

    -- select('#') gives the true arg count including nil holes, which
    -- {...} length (#) would truncate at the first nil.
    local n = select("#", ...)
    if n > 0 then
        bind_params(stmt[0], { ... }, n)
    end

    local rows = {}
    local ncol = lib.sqlite3_column_count(stmt[0])

    while true do
        rc = lib.sqlite3_step(stmt[0])
        if rc == SQLITE_DONE then
            break
        elseif rc ~= SQLITE_ROW then
            local msg = ffi.string(lib.sqlite3_errmsg(self._db))
            lib.sqlite3_finalize(stmt[0])
            return nil, msg
        end

        local row = {}
        for col = 0, ncol - 1 do
            local name = ffi.string(lib.sqlite3_column_name(stmt[0], col))
            local ctype = lib.sqlite3_column_type(stmt[0], col)
            if ctype == SQLITE_INTEGER then
                -- int64, not int: a column_int read truncates values past
                -- 2^31 (file sizes); exact as a Lua number up to 2^53
                row[name] = tonumber(lib.sqlite3_column_int64(stmt[0], col))
            elseif ctype == SQLITE_FLOAT then
                row[name] = lib.sqlite3_column_double(stmt[0], col)
            elseif ctype == SQLITE_TEXT then
                row[name] = ffi.string(lib.sqlite3_column_text(stmt[0], col))
            elseif ctype == SQLITE_BLOB then
                local nb = lib.sqlite3_column_bytes(stmt[0], col)
                row[name] = nb > 0 and ffi.string(lib.sqlite3_column_blob(stmt[0], col), nb) or ""
            else
                row[name] = nil
            end
        end
        rows[#rows + 1] = row
    end

    lib.sqlite3_finalize(stmt[0])
    return rows
end

---Like query(), but return only the first row (nil when there is none).
---@param sql string
---@param ... any
---@return table? row
---@return string? err
function _M:query_one(sql, ...)
    local rows, err = self:query(sql, ...)
    if not rows then
        return nil, err
    end
    return rows[1]
end

return _M
