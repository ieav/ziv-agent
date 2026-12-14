/// SQLite database wrapper via C interop.
/// Manages connections, migrations, and prepared statements.
const std = @import("std");
const wincompat = @import("../util/wincompat.zig");
const time_mod = @import("../util/time.zig");
const fs_ops = @import("../util/fs_ops.zig");

const c = @import("sqlite_c.zig");

pub const Database = struct {
    allocator: std.mem.Allocator,
    db: ?*c.sqlite3,
    path: []const u8,
    /// sqlite-vec 注册结果（false = 向量特性降级关闭）。
    vec_ready: bool = false,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !Self {
        var db: ?*c.sqlite3 = null;
        const path_c = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_c);
        // Owned copy taken BEFORE open: dupe-after-open leaked the handle
        // when the copy failed (open/close asymmetry on the error path).
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);

        const rc = c.sqlite3_open(path_c.ptr, &db);
        if (rc != c.SQLITE_OK) {
            if (db) |d| _ = c.sqlite3_close(d);
            return error.DatabaseOpenFailed;
        }

        // sqlite-vec（2026-11-10 ②）：静态注册向量扩展——失败不致命
        // （旧库/异常环境降级为无向量检索，vec_dedup 自查可用性）。
        const vec_ok = c.sqlite3_vec_init(db, null, null) == c.SQLITE_OK;
        // Enable WAL mode for better concurrent reads
        _ = c.sqlite3_exec(db, "PRAGMA journal_mode=WAL;", null, null, null);
        _ = c.sqlite3_exec(db, "PRAGMA foreign_keys=ON;", null, null, null);
        // Concurrent windows: two ziv processes in one working directory
        // write this same DB. WAL serializes writers safely, but with the
        // default busy_timeout=0 the loser got an immediate "database is
        // locked" — measured: a concurrent writer dropped 100% of its rows.
        // 2 s of patient retry makes simultaneous exits/clears coexist.
        _ = c.sqlite3_exec(db, "PRAGMA busy_timeout=2000;", null, null, null);

        return .{
            .allocator = allocator,
            .db = db,
            .path = owned_path,
            .vec_ready = vec_ok,
        };
    }

    pub fn deinit(self: *Self) void {
        if (self.db) |db| {
            _ = c.sqlite3_close(db);
        }
        self.allocator.free(self.path);
    }

    /// Get the last inserted row ID.
    pub fn lastInsertRowId(self: *Self) i64 {
        const db = self.db orelse return 0;
        return c.sqlite3_last_insert_rowid(db);
    }

    /// Rows changed by the most recent INSERT/UPDATE/DELETE on this connection.
    pub fn changes(self: *Self) c_int {
        const db = self.db orelse return 0;
        return c.sqlite3_changes(db);
    }

    /// Execute a raw SQL statement (no return data).
    pub fn exec(self: *Self, sql: []const u8) !void {
        const db = self.db orelse return error.DatabaseNotOpen;
        const sql_c = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_c);

        var err_msg: ?[*:0]u8 = null;
        const rc = c.sqlite3_exec(db, sql_c.ptr, null, null, &err_msg);
        if (rc != c.SQLITE_OK) {
            if (err_msg) |msg| {
                std.debug.print("SQLite error: {s}\n", .{msg});
                c.sqlite3_free(@ptrCast(msg));
            }
            return error.DatabaseExecFailed;
        }
    }

    /// Check database integrity.
    /// 完整性检查的三态（2026-12-11）：`unknown` = 这次没查成（库忙、语句没
    /// 走到第一行），不等于损坏——健康检查据此保留上一次的结论，不把"忙"报成
    /// "库坏了"（存储完整性是 critical 级规则）。
    pub const Integrity = enum { ok, corrupt, unknown };

    pub fn integrityStatus(self: *Self) !Integrity {
        const db = self.db orelse return error.DatabaseNotOpen;
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(db, "PRAGMA integrity_check;", -1, &stmt, null);
        if (rc != c.SQLITE_OK) return .unknown;
        defer _ = c.sqlite3_finalize(stmt);

        const step_rc = c.sqlite3_step(stmt);
        if (step_rc == c.SQLITE_ROW) {
            const text = c.sqlite3_column_text(stmt, 0) orelse return .unknown;
            return if (std.mem.eql(u8, std.mem.sliceTo(text, 0), "ok")) .ok else .corrupt;
        }
        return .unknown;
    }

    pub fn checkIntegrity(self: *Self) !bool {
        return (try self.integrityStatus()) == .ok;
    }

    /// Run all pending migrations.
    pub fn runMigrations(self: *Self) !void {
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS conversations (
            \\    id BLOB(16) PRIMARY KEY,
            \\    started_at INTEGER NOT NULL,
            \\    ended_at INTEGER,
            \\    model TEXT NOT NULL,
            \\    provider TEXT NOT NULL,
            \\    summary TEXT
            \\);
        );
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS messages (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    conversation_id BLOB(16) NOT NULL REFERENCES conversations(id),
            \\    role TEXT NOT NULL CHECK(role IN ('system','user','assistant','tool')),
            \\    content TEXT NOT NULL,
            \\    tool_calls TEXT,
            \\    timestamp INTEGER NOT NULL,
            \\    token_count INTEGER
            \\);
        );
        try self.exec("CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conversation_id, timestamp);");
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS embeddings (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    entity_type TEXT NOT NULL,
            \\    entity_id TEXT NOT NULL,
            \\    embedding BLOB NOT NULL,
            \\    model TEXT NOT NULL,
            \\    dimensions INTEGER NOT NULL,
            \\    created_at INTEGER NOT NULL
            \\);
        );
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS memories (
            \\    id BLOB(16) PRIMARY KEY,
            \\    type TEXT NOT NULL CHECK(type IN ('user','feedback','project','reference')),
            \\    scope TEXT NOT NULL DEFAULT 'private',
            \\    name TEXT NOT NULL,
            \\    description TEXT NOT NULL,
            \\    content TEXT NOT NULL,
            \\    access_count INTEGER DEFAULT 0,
            \\    embedding_id INTEGER REFERENCES embeddings(id),
            \\    created_at INTEGER NOT NULL,
            \\    updated_at INTEGER NOT NULL
            \\);
        );
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS knowledge_nodes (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    entity TEXT NOT NULL,
            \\    entity_type TEXT NOT NULL,
            \\    properties TEXT,
            \\    source TEXT,
            \\    embedding_id INTEGER REFERENCES embeddings(id),
            \\    created_at INTEGER NOT NULL,
            \\    updated_at INTEGER NOT NULL
            \\);
        );
        try self.exec(
            \\CREATE TABLE IF NOT EXISTS knowledge_edges (
            \\    id INTEGER PRIMARY KEY AUTOINCREMENT,
            \\    from_id INTEGER NOT NULL REFERENCES knowledge_nodes(id),
            \\    to_id INTEGER NOT NULL REFERENCES knowledge_nodes(id),
            \\    relation TEXT NOT NULL,
            \\    weight REAL DEFAULT 1.0,
            \\    properties TEXT
            \\);
        );
        try self.exec("CREATE INDEX IF NOT EXISTS idx_nodes_entity ON knowledge_nodes(entity);");
        try self.exec("CREATE INDEX IF NOT EXISTS idx_edges_from ON knowledge_edges(from_id);");
        try self.exec("CREATE INDEX IF NOT EXISTS idx_edges_to ON knowledge_edges(to_id);");

        // Concurrent windows, part 2: enforce graph uniqueness at the SCHEMA
        // level. SELECT-then-INSERT dedup cannot close a cross-process race
        // (both windows miss, both insert). The block runs in ONE immediate
        // transaction — a mixed-version window (old binary still open) could
        // write a dup-referencing edge between the remap and the delete,
        // FK-failing the whole migration and silently disabling memory for
        // the session. busy_timeout makes concurrent writers queue instead
        // of interleaving.
        try self.exec("BEGIN IMMEDIATE;");
        errdefer self.exec("ROLLBACK;") catch {};
        // Re-point edges hanging on duplicate nodes at the kept node FIRST —
        // deleting them outright lost relations a losing race-window had
        // learned. Remap both endpoints; triple dedup below absorbs the
        // duplicates this creates (and self-loops from dup↔dup edges are
        // legit knowledge).
        try self.exec(
            \\UPDATE knowledge_edges
            \\   SET from_id = (SELECT m.keep_id FROM (SELECT entity, MIN(id) AS keep_id FROM knowledge_nodes GROUP BY entity) m
            \\                   WHERE m.entity = (SELECT entity FROM knowledge_nodes n WHERE n.id = knowledge_edges.from_id))
            \\ WHERE from_id NOT IN (SELECT MIN(id) FROM knowledge_nodes GROUP BY entity);
        );
        try self.exec(
            \\UPDATE knowledge_edges
            \\   SET to_id = (SELECT m.keep_id FROM (SELECT entity, MIN(id) AS keep_id FROM knowledge_nodes GROUP BY entity) m
            \\                 WHERE m.entity = (SELECT entity FROM knowledge_nodes n WHERE n.id = knowledge_edges.to_id))
            \\ WHERE to_id NOT IN (SELECT MIN(id) FROM knowledge_nodes GROUP BY entity);
        );
        // No edge references a duplicate anymore — drop them FK-safely.
        try self.exec("DELETE FROM knowledge_nodes WHERE id NOT IN (SELECT MIN(id) FROM knowledge_nodes GROUP BY entity);");
        try self.exec("DELETE FROM knowledge_edges WHERE from_id NOT IN (SELECT id FROM knowledge_nodes) OR to_id NOT IN (SELECT id FROM knowledge_nodes);");
        try self.exec("DELETE FROM knowledge_edges WHERE id NOT IN (SELECT MIN(id) FROM knowledge_edges GROUP BY from_id, to_id, relation);");
        try self.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_knodes_entity ON knowledge_nodes(entity);");
        try self.exec("CREATE UNIQUE INDEX IF NOT EXISTS idx_kedges_triple ON knowledge_edges(from_id, to_id, relation);");
        try self.exec("COMMIT;");
    }

    /// Get the underlying sqlite3 pointer for advanced operations.
    pub fn getRawDb(self: *Self) ?*c.sqlite3 {
        return self.db;
    }

    /// Escape and quote a string for safe SQL interpolation.
    /// Wraps the string in single quotes and doubles any embedded single quotes.
    /// Caller owns the returned memory.
    pub fn quoteString(allocator: std.mem.Allocator, s: []const u8) ![]const u8 {
        var quote_count: usize = 0;
        for (s) |ch| {
            if (ch == '\'') quote_count += 1;
        }
        const result = try allocator.alloc(u8, s.len + quote_count + 2);
        result[0] = '\'';
        var j: usize = 1;
        for (s) |ch| {
            if (ch == '\'') {
                result[j] = '\'';
                result[j + 1] = '\'';
                j += 2;
            } else {
                result[j] = ch;
                j += 1;
            }
        }
        result[j] = '\'';
        return result[0 .. j + 1];
    }
};

/// Prepared statement wrapper. SQL parameters are bound by index (?1, ?2, ...)
/// so user-controlled data never touches the SQL text itself.
pub const Statement = struct {
    allocator: std.mem.Allocator,
    stmt: *c.sqlite3_stmt,
    db: *Database,

    const Self = @This();

    pub fn prepare(allocator: std.mem.Allocator, db: *Database, sql: []const u8) !Self {
        const raw = db.db orelse return error.DatabaseNotOpen;
        var stmt: ?*c.sqlite3_stmt = null;
        const rc = c.sqlite3_prepare_v2(raw, sql.ptr, @intCast(sql.len), &stmt, null);
        if (rc != c.SQLITE_OK) return error.StatementPrepareFailed;
        return .{ .allocator = allocator, .stmt = stmt.?, .db = db };
    }

    pub fn bindText(self: Self, idx: c_int, text: []const u8) !void {
        if (c.sqlite3_bind_text(self.stmt, idx, text.ptr, @intCast(text.len), c.SQLITE_STATIC) != c.SQLITE_OK)
            return error.BindFailed;
    }

    pub fn bindInt64(self: Self, idx: c_int, value: i64) !void {
        if (c.sqlite3_bind_int64(self.stmt, idx, value) != c.SQLITE_OK)
            return error.BindFailed;
    }

    pub fn bindFloat(self: Self, idx: c_int, value: f64) !void {
        if (c.sqlite3_bind_double(self.stmt, idx, value) != c.SQLITE_OK)
            return error.BindFailed;
    }

    pub fn bindBlob(self: Self, idx: c_int, bytes: []const u8) !void {
        if (c.sqlite3_bind_blob(self.stmt, idx, bytes.ptr, @intCast(bytes.len), c.SQLITE_STATIC) != c.SQLITE_OK)
            return error.BindFailed;
    }

    /// Returns true when a row is available, false when iteration is done.
    pub fn step(self: Self) !bool {
        const rc = c.sqlite3_step(self.stmt);
        if (rc == c.SQLITE_ROW) return true;
        if (rc == c.SQLITE_DONE) return false;
        return error.StatementStepFailed;
    }

    /// Returned slice points into SQLite's internal buffer; copy it before
    /// the next step()/finalize() call.
    pub fn columnText(self: Self, idx: c_int) []const u8 {
        const ptr = c.sqlite3_column_text(self.stmt, idx) orelse return &.{};
        const len: usize = @intCast(c.sqlite3_column_bytes(self.stmt, idx));
        return ptr[0..len];
    }

    /// Same lifetime caveat as columnText.
    pub fn columnBlob(self: Self, idx: c_int) []const u8 {
        const ptr = c.sqlite3_column_blob(self.stmt, idx) orelse return &.{};
        const len: usize = @intCast(c.sqlite3_column_bytes(self.stmt, idx));
        const bytes: [*]const u8 = @ptrCast(ptr);
        return bytes[0..len];
    }

    pub fn columnInt64(self: Self, idx: c_int) i64 {
        return c.sqlite3_column_int64(self.stmt, idx);
    }

    pub fn finalize(self: Self) void {
        _ = c.sqlite3_finalize(self.stmt);
    }

    /// Rewind for a fresh bind/step cycle on a cached statement. Bindings
    /// are cleared too: a parameter left unbound on reuse would silently
    /// carry the PREVIOUS call's value.
    pub fn reset(self: Self) void {
        _ = c.sqlite3_reset(self.stmt);
        _ = c.sqlite3_clear_bindings(self.stmt);
    }
};

/// A statement prepared on first use and rebound every use after — the
/// memory pipeline runs the same SELECT/INSERT texts every prompt, and
/// re-preparing the SQL each call was pure parse overhead. deinit() must
/// run before the Database closes. NOT thread-safe: keep one cache per
/// store and use it from that store's owning thread.
pub const CachedStatement = struct {
    sql: []const u8,
    inner: ?Statement = null,

    const Self = @This();

    /// Prepared-once, reset-per-use. The returned Statement is a borrowed
    /// handle owned by this cache — do NOT finalize it.
    pub fn acquire(self: *Self, allocator: std.mem.Allocator, db: *Database) !Statement {
        if (self.inner == null) self.inner = try Statement.prepare(allocator, db, self.sql);
        self.inner.?.reset();
        return self.inner.?;
    }

    pub fn deinit(self: *Self) void {
        if (self.inner) |s| s.finalize();
        self.inner = null;
    }
};

test "Database init and migration" {
    var tmp_dir_name: [256]u8 = undefined;
    const path = std.mem.print(&tmp_dir_name, "/tmp/zage_test_{d}.db", .{time_mod.nowMillis()}) catch return;
    defer _ = fs_ops.deleteFile(path);

    var db = try Database.init(std.testing.allocator, path);
    defer db.deinit();

    try db.runMigrations();
    try std.testing.expect(try db.checkIntegrity());
}

test "two connections used from two threads at once stay intact (2026-12-14)" {
    // ziv 的真实形状：工具线程在写代码索引的库，主线程同时在跑定时任务读写
    // 记忆的库——两个连接、两个库文件、两个线程。sqlite 按 THREADSAFE=2 编译
    // （此前是 0：任何两个线程同时调 sqlite 都可能损坏全局状态）。
    const alloc = std.testing.allocator;
    const stamp = time_mod.nowMillis();
    var pb1: [256]u8 = undefined;
    var pb2: [256]u8 = undefined;
    const p1 = try std.mem.print(&pb1, "/tmp/zage_mt_{d}_{d}_a.db", .{ wincompat.pid(), stamp });
    const p2 = try std.mem.print(&pb2, "/tmp/zage_mt_{d}_{d}_b.db", .{ wincompat.pid(), stamp });
    defer _ = fs_ops.deleteFile(p1);
    defer _ = fs_ops.deleteFile(p2);
    var db1 = try Database.init(alloc, p1);
    defer db1.deinit();
    var db2 = try Database.init(alloc, p2);
    defer db2.deinit();
    for ([_]*Database{ &db1, &db2 }) |db| try db.exec("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)");

    const W = struct {
        fn run(db: *Database, tag: u8) void {
            var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena.deinit();
            for (0..600) |i| {
                const q = arena.allocator().print("INSERT INTO t (v) VALUES ('{c}{d}')", .{ tag, i }) catch return;
                db.exec(q) catch return;
                _ = arena.reset(.retain_capacity);
            }
        }
    };
    const t = try std.Thread.spawn(.{}, W.run, .{ &db2, @as(u8, 'b') });
    W.run(&db1, 'a');
    t.join();

    for ([_]*Database{ &db1, &db2 }) |db| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        var st = try Statement.prepare(arena.allocator(), db, "SELECT COUNT(*) FROM t");
        defer st.finalize();
        try std.testing.expect(try st.step());
        try std.testing.expectEqual(@as(i64, 600), st.columnInt64(0));
        try std.testing.expect(try db.checkIntegrity());
    }
}

test "runMigrations dedupes graph: remaps edges, keeps relations, enforces unique" {
    const alloc = std.testing.allocator;
    var path_buf: [128]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/ziv_mig_{d}.db", .{ time_mod.tmpRoot(), wincompat.pid() });
    defer _ = @import("../util/fs_ops.zig").deleteFile(path);

    var db = try Database.init(alloc, path);
    defer db.deinit();
    // Create the schema once, then rebuild a messy state by hand: duplicate
    // entities and every edge shape, FK-tolerant in that endpoints exist.
    try db.runMigrations();
    // DROP indexes BEFORE clearing rows — sqlite refuses nothing here, but
    // re-inserting dup entities requires the unique index gone first.
    try db.exec("DROP INDEX IF EXISTS idx_knodes_entity;");
    try db.exec("DROP INDEX IF EXISTS idx_kedges_triple;");
    try db.exec("DELETE FROM knowledge_edges;");
    try db.exec("DELETE FROM knowledge_nodes;");
    try db.exec("INSERT INTO knowledge_nodes (id, entity, entity_type, created_at, updated_at) VALUES (1,'X','concept',0,0),(2,'X','concept',0,0),(3,'Y','concept',0,0),(4,'X','concept',0,0);");
    // dup→kept, kept→dup, dup→dup, dup self-loop, and a duplicate triple.
    try db.exec("INSERT INTO knowledge_edges (from_id,to_id,relation,weight) VALUES (2,3,'co',1),(3,2,'co',1),(2,4,'co',1),(2,2,'self',1),(1,3,'co',1),(1,3,'co',1);");

    try db.runMigrations();

    var stmt = try Statement.prepare(alloc, &db, "SELECT COUNT(*), COUNT(DISTINCT entity) FROM knowledge_nodes;");
    defer stmt.finalize();
    _ = try stmt.step();
    try std.testing.expectEqual(@as(i64, 2), stmt.columnInt64(0));
    try std.testing.expectEqual(@as(i64, 2), stmt.columnInt64(1));

    // X–Y relations survive the merge (remapped, not dropped), triples unique.
    var e = try Statement.prepare(alloc, &db, "SELECT COUNT(*) FROM knowledge_edges;");
    defer e.finalize();
    _ = try e.step();
    const edges = e.columnInt64(0);
    try std.testing.expect(edges >= 2); // X↔Y co + X self kept
    try std.testing.expect(edges <= 4); // dedup absorbed the rest
}
