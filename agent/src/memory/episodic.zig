/// Episodic memory — SQLite-backed store for past interaction experiences.
/// All queries use prepared statements with bound parameters; user data never
/// becomes part of the SQL text.
const std = @import("std");
const time_mod = @import("../util/time.zig");
const fs_ops = @import("../util/fs_ops.zig");
const types = @import("types.zig");
const database = @import("../storage/database.zig");

pub const EpisodicStore = struct {
    allocator: std.mem.Allocator,
    db: *database.Database,
    /// 这份库属于哪一层（续批 #21）：读出的条目带上它，续期/删除据此回到
    /// 正确的库。项目层是默认值——单测与旧调用点不受影响。
    tier: types.Tier = .project,
    // Prepared-once statements: store/retrieveRecent/touch all run on the
    // per-prompt or per-store paths; re-preparing the SQL text each call
    // was pure parse overhead. deleteByIds builds its IN(...) list
    // dynamically and stays ad-hoc (rare decay-cron path).
    //
    // store 是 upsert 而不是 INSERT OR REPLACE（续批 #18/#20）：同一 id 再
    // 写入时其余列照旧整体覆盖，唯独 `scope` 保留原值——置顶的记忆被再次
    /// 提取出来不会掉出置顶。REPLACE 是"先删后插"，会把 scope 打回 private。
    stmt_store: database.CachedStatement = .{ .sql =
        \\INSERT INTO memories (id, type, scope, name, description, content, access_count, created_at, updated_at)
        \\VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
        \\ON CONFLICT(id) DO UPDATE SET
        \\  type = excluded.type, name = excluded.name, description = excluded.description,
        \\  content = excluded.content, access_count = excluded.access_count,
        \\  created_at = excluded.created_at, updated_at = excluded.updated_at
    },
    stmt_retrieve: database.CachedStatement = .{ .sql =
        "SELECT id, type, name, description, content, access_count, created_at, updated_at, scope " ++
            "FROM memories ORDER BY updated_at DESC LIMIT ?1"
    },
    stmt_touch: database.CachedStatement = .{ .sql =
        "UPDATE memories SET access_count = access_count + 1, updated_at = ?1 WHERE id = ?2"
    },
    /// 全库，最近更新在前（2026-11-27 按问题检索用：不能被固定 LIMIT 挡在外面）。
    stmt_all: database.CachedStatement = .{ .sql =
        "SELECT id, type, name, description, content, access_count, created_at, updated_at, scope " ++
            "FROM memories ORDER BY updated_at DESC"
    },
    /// 清理任务的候选：全库里 `updated_at` 早于 ?1 的条目，旧的在前。`user` 类
    /// （用户偏好、角色、知识）不进候选——它们不随项目状态过期，只能手删
    /// （2026-11-27 记忆修复批次 #7）。原实现复用 retrieveRecent(200)：只看
    /// 最近更新的 200 条，排在后面的既不会被清理、也不会被续期。
    /// 置顶的条目同样不进候选（续批 #20）。
    stmt_stale: database.CachedStatement = .{ .sql =
        "SELECT id, access_count, updated_at FROM memories WHERE updated_at < ?1 AND type <> 'user' " ++
            "AND scope <> 'pinned' ORDER BY updated_at ASC"
    },
    /// 原地更新正文（事实查重命中，续批 #18）：id、scope（置顶）、访问次数、
    /// 创建时间都不动，只换内容与更新时间。
    stmt_update: database.CachedStatement = .{ .sql =
        \\UPDATE memories SET type = ?1, name = ?2, description = ?3, content = ?4, updated_at = ?5 WHERE id = ?6
    },
    /// 原地更新并改"学到的日期"：只有说法被**翻转**时用（「提交前跑测试」→
    /// 「提交前不要跑测试」——行的内容换了意思，日期必须是新说法的时间，
    /// 否则块尾的"日期晚的为准"会让模型选回旧规矩）。
    stmt_update_relearned: database.CachedStatement = .{ .sql =
        \\UPDATE memories SET type = ?1, name = ?2, description = ?3, content = ?4, updated_at = ?5, created_at = ?7 WHERE id = ?6
    },
    /// 置顶 / 取消置顶：复用现有 scope 列的取值（'private' ↔ 'pinned'），
    /// schema 不动。
    stmt_pin: database.CachedStatement = .{ .sql = "UPDATE memories SET scope = ?1 WHERE id = ?2" },
    stmt_delete_one: database.CachedStatement = .{ .sql = "DELETE FROM memories WHERE id = ?1" },
    stmt_count: database.CachedStatement = .{ .sql = "SELECT COUNT(*) FROM memories" },

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, db: *database.Database) Self {
        return .{ .allocator = allocator, .db = db };
    }

    /// 指定层的存储（用户层库与项目层库同一套表结构）。
    pub fn initTier(allocator: std.mem.Allocator, db: *database.Database, tier: types.Tier) Self {
        return .{ .allocator = allocator, .db = db, .tier = tier };
    }

    /// Finalize the cached statements. Must run before the Database closes.
    pub fn deinit(self: *Self) void {
        self.stmt_store.deinit();
        self.stmt_retrieve.deinit();
        self.stmt_touch.deinit();
        self.stmt_all.deinit();
        self.stmt_stale.deinit();
        self.stmt_update.deinit();
        self.stmt_update_relearned.deinit();
        self.stmt_pin.deinit();
        self.stmt_delete_one.deinit();
        self.stmt_count.deinit();
    }

    pub fn store(self: *Self, entry: types.MemoryEntry) !void {
        var stmt = try self.stmt_store.acquire(self.allocator, self.db);
        try stmt.bindBlob(1, &entry.id);
        try stmt.bindText(2, @tagName(entry.mem_type));
        try stmt.bindText(3, if (entry.pinned) "pinned" else "private");
        try stmt.bindText(4, entry.name);
        try stmt.bindText(5, entry.description);
        try stmt.bindText(6, entry.content);
        try stmt.bindInt64(7, entry.access_count);
        try stmt.bindInt64(8, entry.created_at);
        try stmt.bindInt64(9, entry.updated_at);
        if (try stmt.step()) return error.UnexpectedRow;
    }

    /// 原地更新（续批 #18）：查重命中时用新说法换掉旧正文。`entry.id` 必须
    /// 是已有条目——不存在的 id 什么也不做。
    pub fn updateContent(self: *Self, entry: types.MemoryEntry) !void {
        var stmt = try self.stmt_update.acquire(self.allocator, self.db);
        try stmt.bindText(1, @tagName(entry.mem_type));
        try stmt.bindText(2, entry.name);
        try stmt.bindText(3, entry.description);
        try stmt.bindText(4, entry.content);
        try stmt.bindInt64(5, entry.updated_at);
        try stmt.bindBlob(6, &entry.id);
        if (try stmt.step()) return error.UnexpectedRow;
    }

    /// 同 updateContent，另把 `entry.created_at` 写进行里（说法被翻转时用）。
    pub fn updateContentRelearned(self: *Self, entry: types.MemoryEntry) !void {
        var stmt = try self.stmt_update_relearned.acquire(self.allocator, self.db);
        try stmt.bindText(1, @tagName(entry.mem_type));
        try stmt.bindText(2, entry.name);
        try stmt.bindText(3, entry.description);
        try stmt.bindText(4, entry.content);
        try stmt.bindInt64(5, entry.updated_at);
        try stmt.bindBlob(6, &entry.id);
        try stmt.bindInt64(7, entry.created_at);
        if (try stmt.step()) return error.UnexpectedRow;
    }

    /// 置顶 / 取消置顶。返回 false = 没有这个 id。
    pub fn setPinned(self: *Self, memory_id: [16]u8, pinned: bool) bool {
        var stmt = self.stmt_pin.acquire(self.allocator, self.db) catch return false;
        stmt.bindText(1, if (pinned) "pinned" else "private") catch return false;
        stmt.bindBlob(2, &memory_id) catch return false;
        _ = stmt.step() catch return false;
        return self.db.changes() > 0;
    }

    /// 删除一条。返回 false = 没有这个 id。
    pub fn deleteById(self: *Self, memory_id: [16]u8) bool {
        var stmt = self.stmt_delete_one.acquire(self.allocator, self.db) catch return false;
        stmt.bindBlob(1, &memory_id) catch return false;
        _ = stmt.step() catch return false;
        return self.db.changes() > 0;
    }

    /// 行数。读到第一行就返回的 SELECT 必须在这里 reset：停在半途的语句
    /// 会让整个连接的读事务一直开着，快照定格——看不到别的连接（另一个
    /// ziv 窗口）的提交，再写入还会被 WAL 判成旧快照（2026-11-27 #20）。
    pub fn count(self: *Self) usize {
        var stmt = self.stmt_count.acquire(self.allocator, self.db) catch return 0;
        defer stmt.reset();
        if (stmt.step() catch false) return @intCast(@max(0, stmt.columnInt64(0)));
        return 0;
    }

    /// P3 MEMORY_DECAY sweep: delete memories by id (the caller ranks the
    /// candidates — see the REPL's φ-condensation cron task). One
    /// `DELETE ... IN (...)` statement per chunk; returns the number deleted.
    /// 分批（2026-11-27）：清理候选从"最近 200 条"扩到全库后，一次清理可能带
    /// 上千个 id；`IN (?,?,…)` 的绑定参数有上限（SQLITE_MAX_VARIABLE_NUMBER，
    /// 旧版 sqlite 是 999），超了整条语句准备失败。
    pub fn deleteByIds(self: *Self, ids: []const [16]u8) usize {
        if (ids.len == 0) return 0;
        const chunk: usize = 500;
        var deleted: usize = 0;
        var start: usize = 0;
        while (start < ids.len) : (start += chunk) {
            deleted += self.deleteByIdsChunk(ids[start..@min(start + chunk, ids.len)]);
        }
        return deleted;
    }

    fn deleteByIdsChunk(self: *Self, ids: []const [16]u8) usize {
        if (ids.len == 0) return 0;
        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(self.allocator);
        sql.appendSlice(self.allocator, "DELETE FROM memories WHERE id IN (") catch return 0;
        for (ids, 0..) |_, i| {
            if (i > 0) sql.append(self.allocator, ',') catch return 0;
            sql.append(self.allocator, '?') catch return 0;
        }
        sql.append(self.allocator, ')') catch return 0;
        var stmt = database.Statement.prepare(self.allocator, self.db, sql.items) catch return 0;
        defer stmt.finalize();
        for (ids, 0..) |*id, i| {
            stmt.bindBlob(@intCast(i + 1), id) catch return 0;
        }
        _ = stmt.step() catch return 0;
        const n = self.db.changes();
        return if (n > 0) @intCast(n) else 0;
    }

    /// Most recently updated memories first. Caller owns the returned slice
    /// and each entry's strings; release with freeEntries(). For the hot
    /// per-prompt path prefer retrieveRecentArena (no per-row frees).
    pub fn retrieveRecent(self: *Self, limit: usize) ![]types.MemoryEntry {
        var stmt = try self.stmt_retrieve.acquire(self.allocator, self.db);
        try stmt.bindInt64(1, @intCast(limit));

        var list: std.ArrayList(types.MemoryEntry) = .empty;
        errdefer {
            for (list.items) |e| self.freeEntry(e);
            list.deinit(self.allocator);
        }
        while (try stmt.step()) {
            try list.append(self.allocator, try self.rowToEntry(&stmt));
        }
        return list.toOwnedSlice(self.allocator);
    }

    /// Same rows as retrieveRecent, allocated from a caller-owned arena:
    /// the per-prompt 1000-row injection path drops ~3000 individual
    /// alloc/free pairs for one arena reset. Do NOT call freeEntries on
    /// the result — deinit/reset the arena instead.
    pub fn retrieveRecentArena(self: *Self, arena: std.mem.Allocator, limit: usize) ![]types.MemoryEntry {
        var stmt = try self.stmt_retrieve.acquire(self.allocator, self.db);
        try stmt.bindInt64(1, @intCast(limit));

        var list: std.ArrayList(types.MemoryEntry) = .empty;
        while (try stmt.step()) {
            try list.append(arena, try self.rowToEntryAlloc(arena, &stmt));
        }
        return list.toOwnedSlice(arena);
    }

    /// Row → entry with strings duped onto `alloc` (arena or otherwise).
    fn rowToEntryAlloc(self: *const Self, alloc: std.mem.Allocator, stmt: *database.Statement) !types.MemoryEntry {
        const id_blob = stmt.columnBlob(0);
        var id: [16]u8 = @splat(0);
        if (id_blob.len == 16) @memcpy(&id, id_blob);
        const mem_type = std.meta.stringToEnum(types.MemoryType, stmt.columnText(1)) orelse .reference;
        return .{
            .id = id,
            .mem_type = mem_type,
            .name = try alloc.dupe(u8, stmt.columnText(2)),
            .description = try alloc.dupe(u8, stmt.columnText(3)),
            .content = try alloc.dupe(u8, stmt.columnText(4)),
            .access_count = @intCast(@max(0, stmt.columnInt64(5))),
            .created_at = stmt.columnInt64(6),
            .updated_at = stmt.columnInt64(7),
            .tier = self.tier,
            .pinned = std.mem.eql(u8, stmt.columnText(8), "pinned"),
        };
    }

    fn rowToEntry(self: *Self, stmt: *database.Statement) !types.MemoryEntry {
        return self.rowToEntryAlloc(self.allocator, stmt);
    }

    /// Bump access_count and updated_at for one memory. Best effort: errors
    /// are swallowed, matching the previous behavior.
    ///
    /// 2026-11-27 起有生产调用方了：记忆被注入或被按问题检索命中时调用
    /// （"注入即续期"）。`updated_at` 一起刷新是有意的——清理任务以"30 天
    /// 没更新"为候选口径，续期让被用到的记忆留在口径之外；库小到预算装得
    /// 下时，每条记忆每次会话都被注入，也就永远不进清理候选。
    pub fn touch(self: *Self, memory_id: [16]u8) void {
        var stmt = self.stmt_touch.acquire(self.allocator, self.db) catch return;
        stmt.bindInt64(1, time_mod.nowMillis()) catch return;
        stmt.bindBlob(2, &memory_id) catch return;
        _ = stmt.step() catch {};
    }

    /// Whole store, most recently updated first. Rows are allocated from the
    /// caller-owned arena — reset the arena, do NOT call freeEntries().
    pub fn retrieveAllArena(self: *Self, arena: std.mem.Allocator) ![]types.MemoryEntry {
        var stmt = try self.stmt_all.acquire(self.allocator, self.db);
        var list: std.ArrayList(types.MemoryEntry) = .empty;
        while (try stmt.step()) {
            try list.append(arena, try self.rowToEntryAlloc(arena, &stmt));
        }
        return list.toOwnedSlice(arena);
    }

    pub const StaleRow = struct {
        id: [16]u8,
        access_count: u32,
        updated_at: i64,
    };

    /// Entries not updated since `before_ms` (oldest first), `user` type and
    /// pinned rows excluded. Arena-owned, same contract as retrieveAllArena.
    pub fn retrieveStaleArena(self: *Self, arena: std.mem.Allocator, before_ms: i64) ![]StaleRow {
        var stmt = try self.stmt_stale.acquire(self.allocator, self.db);
        try stmt.bindInt64(1, before_ms);
        var list: std.ArrayList(StaleRow) = .empty;
        while (try stmt.step()) {
            var id: [16]u8 = @splat(0);
            const id_blob = stmt.columnBlob(0);
            if (id_blob.len == 16) @memcpy(&id, id_blob);
            try list.append(arena, .{
                .id = id,
                .access_count = @intCast(@max(0, stmt.columnInt64(1))),
                .updated_at = stmt.columnInt64(2),
            });
        }
        return list.toOwnedSlice(arena);
    }

    fn freeEntry(self: *Self, entry: types.MemoryEntry) void {
        self.allocator.free(entry.name);
        self.allocator.free(entry.description);
        self.allocator.free(entry.content);
    }

    pub fn freeEntries(self: *Self, entries: []types.MemoryEntry) void {
        for (entries) |e| self.freeEntry(e);
        self.allocator.free(entries);
    }
};

test "EpisodicStore parameterized round-trip with injection payload" {
    var tmp: [256]u8 = undefined;
    const path = std.mem.print(&tmp, "/tmp/ziv_episodic_param_{d}.db", .{time_mod.nowMillis()}) catch return;
    defer _ = fs_ops.deleteFile(path);

    var db = try database.Database.init(std.testing.allocator, path);
    defer db.deinit();
    try db.runMigrations();

    var store = EpisodicStore.init(std.testing.allocator, &db);
    defer store.deinit();

    const payload = "'; DROP TABLE memories;--";
    var id: [16]u8 = undefined;
    for (&id, 0..) |*byte, i| byte.* = @intCast(i + 200);
    try store.store(.{
        .id = id,
        .mem_type = .project,
        .name = payload,
        .description = payload,
        .content = payload,
        .access_count = 0,
        .created_at = time_mod.nowMillis(),
        .updated_at = time_mod.nowMillis(),
    });

    const entries = try store.retrieveRecent(10);
    defer store.freeEntries(entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings(payload, entries[0].name);
    try std.testing.expectEqualStrings(payload, entries[0].content);
    try std.testing.expectEqual(types.MemoryType.project, entries[0].mem_type);
    try std.testing.expectEqual(id, entries[0].id);

    // The injection payload must not have dropped the table.
    try std.testing.expect(try db.checkIntegrity());

    // touch() must affect exactly the stored row.
    store.touch(id);
    const after = try store.retrieveRecent(10);
    defer store.freeEntries(after);
    try std.testing.expectEqual(@as(u32, 1), after[0].access_count);
}

test "stale query covers the whole store, skips user rows; deleteByIds chunks (2026-11-27)" {
    const alloc = std.testing.allocator;
    var tmp: [256]u8 = undefined;
    const path = std.mem.print(&tmp, "/tmp/ziv_episodic_stale_{d}.db", .{time_mod.nowMillis()}) catch return;
    defer _ = fs_ops.deleteFile(path);
    var db = try database.Database.init(alloc, path);
    defer db.deinit();
    try db.runMigrations();
    var store = EpisodicStore.init(alloc, &db);
    defer store.deinit();

    const now = time_mod.nowMillis();
    const month: i64 = 30 * 24 * 3600 * 1000;
    const n_stale: usize = 505; // 超过单条 IN(...) 的分批上限（500）
    var i: usize = 0;
    while (i < n_stale) : (i += 1) {
        var id: [16]u8 = @splat(0);
        std.mem.writeInt(u16, id[0..2], @intCast(i + 1), .big);
        try store.store(.{
            .id = id,
            .mem_type = .project,
            .name = "old project fact",
            .description = "",
            .content = "a project fact that went stale two months ago",
            .access_count = 0,
            .created_at = now - 2 * month,
            .updated_at = now - 2 * month + @as(i64, @intCast(i)), // 各不相同，越往后越新
        });
    }
    // 一条新鲜的 project、一条同样过期但属于 user 类（用户偏好）的记忆。
    var fresh_id: [16]u8 = @splat(0);
    fresh_id[15] = 250;
    try store.store(.{ .id = fresh_id, .mem_type = .project, .name = "fresh", .description = "", .content = "fresh project fact", .access_count = 0, .created_at = now, .updated_at = now });
    var user_id: [16]u8 = @splat(0);
    user_id[15] = 251;
    try store.store(.{ .id = user_id, .mem_type = .user, .name = "pref", .description = "", .content = "a durable user preference", .access_count = 3, .created_at = now - 2 * month, .updated_at = now - 2 * month });

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const stale = try store.retrieveStaleArena(arena.allocator(), now - month);
    // 全库的过期条目都在候选里（旧实现只看最近 200 条）；user 类不进候选。
    try std.testing.expectEqual(n_stale, stale.len);
    var ascending = true;
    var k: usize = 1;
    while (k < stale.len) : (k += 1) {
        if (stale[k].updated_at < stale[k - 1].updated_at) ascending = false;
    }
    try std.testing.expect(ascending); // 最旧的排前面，先被清

    // 全库读取（按问题检索用）看到全部条目，最近更新在前。
    const all = try store.retrieveAllArena(arena.allocator());
    try std.testing.expectEqual(n_stale + 2, all.len);
    try std.testing.expectEqual(fresh_id, all[0].id);

    // 一次清掉 505 条：跨过 500 的分批边界，返回值是真实删除数。
    const ids = try arena.allocator().alloc([16]u8, stale.len);
    for (stale, 0..) |row, j| ids[j] = row.id;
    try std.testing.expectEqual(n_stale, store.deleteByIds(ids));

    const left = try store.retrieveRecent(10);
    defer store.freeEntries(left);
    try std.testing.expectEqual(@as(usize, 2), left.len); // 新鲜的 project + 过期但受保护的 user 偏好
    try std.testing.expect(try db.checkIntegrity());
}

test "pin survives re-store; in-place update keeps id/access; stale skips pinned; delete/count (2026-11-27 #18/#20)" {
    const alloc = std.testing.allocator;
    var tmp: [256]u8 = undefined;
    const path = std.mem.print(&tmp, "/tmp/ziv_episodic_pin_{d}.db", .{time_mod.nowMillis()}) catch return;
    defer _ = fs_ops.deleteFile(path);
    var db = try database.Database.init(alloc, path);
    defer db.deinit();
    try db.runMigrations();
    var store = EpisodicStore.init(alloc, &db);
    defer store.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const now = time_mod.nowMillis();
    const month: i64 = 30 * 24 * 3600 * 1000;
    const id: [16]u8 = @splat(7);
    try store.store(.{ .id = id, .mem_type = .project, .name = "提交前先跑", .description = "project_context", .content = "提交前先跑单元测试", .access_count = 0, .created_at = now - 2 * month, .updated_at = now - 2 * month });
    // 置顶：读出来的条目带 pinned、带层；没有的 id 返回 false。
    try std.testing.expect(store.setPinned(id, true));
    try std.testing.expect(!store.setPinned(@splat(99), true));
    {
        const all = try store.retrieveAllArena(a);
        try std.testing.expect(all[0].pinned);
        try std.testing.expectEqual(types.Tier.project, all[0].tier);
    }

    // 同一 id 再写（老行为是 REPLACE，会把 scope 打回 private）：置顶必须保留，
    // 其余列照旧覆盖（创建时间被新值替换、更新时间变新）。
    try store.store(.{ .id = id, .mem_type = .project, .name = "提交前先跑", .description = "project_context", .content = "提交前先跑单元测试", .access_count = 0, .created_at = now, .updated_at = now });
    // 原地更新：只换正文；id、置顶、访问次数、创建时间都不动。
    store.touch(id);
    store.touch(id);
    try store.updateContent(.{ .id = id, .mem_type = .project, .name = "提交前先跑", .description = "project_context", .content = "提交前先跑完整测试套件", .access_count = 0, .created_at = 0, .updated_at = now + 1, .pinned = false });

    const all = try store.retrieveAllArena(a);
    try std.testing.expectEqual(@as(usize, 1), store.count()); // 没有多出一条
    try std.testing.expectEqual(id, all[0].id);
    try std.testing.expectEqualStrings("提交前先跑完整测试套件", all[0].content);
    try std.testing.expect(all[0].pinned);
    try std.testing.expectEqual(@as(u32, 2), all[0].access_count);
    try std.testing.expectEqual(now, all[0].created_at);
    try std.testing.expectEqual(now + 1, all[0].updated_at);

    // 置顶的不进清理候选；取消置顶后进候选。
    {
        const stale = try store.retrieveStaleArena(a, now);
        try std.testing.expectEqual(@as(usize, 0), stale.len);
    }
    try store.updateContent(.{ .id = id, .mem_type = .project, .name = "n", .description = "", .content = "提交前先跑完整测试套件", .access_count = 0, .created_at = now, .updated_at = now - 2 * month });
    try std.testing.expect(store.setPinned(id, false));
    {
        const stale = try store.retrieveStaleArena(a, now);
        try std.testing.expectEqual(@as(usize, 1), stale.len);
    }

    // 单条删除。
    try std.testing.expect(store.deleteById(id));
    try std.testing.expect(!store.deleteById(id));
    try std.testing.expectEqual(@as(usize, 0), store.count());
    try std.testing.expect(try db.checkIntegrity());
}
