/// Memory system coordinator — dispatches across working/episodic/semantic tiers.
const std = @import("std");
const time_mod = @import("../util/time.zig");
const fs_ops = @import("../util/fs_ops.zig");
const types = @import("types.zig");
const working = @import("working.zig");
const episodic = @import("episodic.zig");
const extraction = @import("extraction.zig");
const worth = @import("worth.zig");
const database = @import("../storage/database.zig");
const vec_dedup = @import("vec_dedup.zig");

/// 记忆系统的协调者。episodic 这一层有两份库（2026-11-27 续批 #21）：
///   · 项目层 `episodic_mem`——<项目根>/.ziv/memory.db，一直都在；
///   · 用户层 `user_mem`——用户数据目录下的 memory.db，跨项目，可选。
/// 用户层没接入时（单测、没有 HOME、库打不开）`storeOf(.user)` 回落到
/// 项目层：所有读写都还是"只有项目层"的旧行为，调用方不必到处判空。
///
/// 另有工作记忆 `working_mem`（2026-12-11 起只放本会话用户立的规矩，见
/// working.zig）——它不落库，和下面两层库互不相干。
pub const MemorySystem = struct {
    allocator: std.mem.Allocator,
    working_mem: working.WorkingMemory,
    episodic_mem: episodic.EpisodicStore,
    /// 语义去重的向量索引挂点（episodic_mem 持库指针，这里复用）。
    db: *database.Database,
    /// 用户层（跨项目）存储。null = 未接入。
    user_mem: ?episodic.EpisodicStore = null,
    /// 两层库的行变过几次（新增 / 更新 / 删除 / 搬层 / 置顶 / 推翻）。只读
    /// 快照的持有方（tools/memory_search.zig）拿它判断要不要重建。
    changes: u64 = 0,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, db: *database.Database) Self {
        return .{
            .allocator = allocator,
            .working_mem = working.WorkingMemory.init(allocator, 50),
            .episodic_mem = episodic.EpisodicStore.init(allocator, db),
            .db = db,
        };
    }

    /// 接入用户层库。必须在任何读写之前调用一次；`db` 的生命周期要长于本对象
    /// （与 init 的 db 同一契约：deinit 只释放语句缓存，不关库）。
    pub fn attachUserStore(self: *Self, db: *database.Database) void {
        self.user_mem = episodic.EpisodicStore.initTier(self.allocator, db, .user);
    }

    pub fn hasUserStore(self: *const Self) bool {
        return self.user_mem != null;
    }

    pub fn deinit(self: *Self) void {
        self.working_mem.deinit();
        // Finalize the episodic store's cached statements so the Database
        // can close cleanly (an open statement makes sqlite3_close BUSY).
        self.episodic_mem.deinit();
        if (self.user_mem) |*u| u.deinit();
    }

    /// Store a memory entry across tiers (project tier — the historical
    /// behavior; see storeTo for the tiered form).
    /// If the episodic (SQLite) write fails the error is logged AND returned
    /// so callers can skip their success-counting (the old swallow-and-warn
    /// behavior produced inflated "saved N" counts when the table was
    /// missing). 落库的行不再回显进工作记忆（2026-12-11：那一层只放本会话
    /// 用户立的规矩）。
    pub fn store(self: *Self, entry: types.MemoryEntry) !void {
        return self.storeTo(.project, entry);
    }

    /// 写入指定层。目标层不可用时回落（见 storeOf）。
    pub fn storeTo(self: *Self, tier: types.Tier, entry: types.MemoryEntry) !void {
        // Persist to episodic storage
        const st = self.storeOf(tier);
        st.store(entry) catch |err| {
            std.debug.print("Warning: episodic store failed: {}\n", .{err});
            return err;
        };
        // ② 语义索引（best-effort：vec 未就绪时内部 no-op）。索引跟着行走——
        // 用户层的条目索引在用户层的库里。
        vec_dedup.indexMemory(st.db, entry.id, entry.content);
        self.changes += 1;
    }

    /// 用户刚说的这句话里立的规矩 → 工作记忆（2026-12-11）。取句与过滤都不
    /// 调模型（extraction.sessionRuleSentence + worth）。收进了 → true；
    /// 这句里没有规矩、被过滤掉、或已经在里面 → false。读它的两处：派子
    /// 代理时的系统提示、压缩后的保留块。
    pub fn captureSessionRule(self: *Self, text: []const u8, at: i64) bool {
        var buf: [extraction.MAX_SESSION_RULES][]const u8 = undefined;
        const n = extraction.sessionRuleSentences(text, &buf);
        var added = false;
        for (buf[0..n]) |sentence| {
            // 只查形状：这是用户自己的话，"助手口吻"那几类规则（客套开头 /
            // 进度词 / 自我介绍）在用户嘴里是正经规矩（「不好意思，以后回复用
            // 中文」「每完成一项就更新 TODO」）。
            if (!worth.worthUserRule(sentence)) continue;
            if (self.working_mem.addRule(sentence, at) catch continue) added = true;
        }
        if (added) self.working_mem.publish(self.allocator);
        return added;
    }

    /// 某条用户消息被撤走了（Esc 取回 / /undo / /rewind）：从那一刻起收的规矩
    /// 一并作废。返回作废了几条。
    pub fn dropSessionRulesFrom(self: *Self, at: i64) usize {
        if (at <= 0) return 0;
        const n = self.working_mem.dropFrom(at);
        if (n > 0) self.working_mem.publish(self.allocator);
        return n;
    }

    /// 换一段对话（/clear、/resume）：上一段的规矩不再带下去。
    pub fn clearSessionRules(self: *Self) void {
        self.working_mem.clear();
        self.working_mem.publish(self.allocator);
    }

    /// 两层库的行变过几次（见 `changes`）。
    pub fn changesSeq(self: *const Self) u64 {
        return self.changes;
    }

    /// 某一层的存储。用户层没接入时回落到项目层。
    pub fn storeOf(self: *Self, tier: types.Tier) *episodic.EpisodicStore {
        return switch (tier) {
            .project => &self.episodic_mem,
            .user => if (self.user_mem) |*u| u else &self.episodic_mem,
        };
    }

    /// 第 `i` 个已接入的存储（0 = 项目层，1 = 用户层）。越界 → null。
    pub fn nthStore(self: *Self, i: usize) ?*episodic.EpisodicStore {
        return switch (i) {
            0 => &self.episodic_mem,
            1 => if (self.user_mem) |*u| u else null,
            else => null,
        };
    }

    /// 注入 / 检索用的候选池：项目层最近 `project_limit` 条 + 用户层全量，
    /// 合并后仍按更新时间从新到旧。用户层都是跨项目的偏好，不参与自动清理，
    /// 量小，所以不设上限。行与字符串都归 arena。
    pub fn retrieveTiersArena(self: *Self, arena: std.mem.Allocator, project_limit: usize) ![]types.MemoryEntry {
        const proj = try self.episodic_mem.retrieveRecentArena(arena, project_limit);
        const usr = if (self.user_mem) |*um| try um.retrieveAllArena(arena) else &.{};
        if (usr.len == 0) return proj;
        const out = try arena.alloc(types.MemoryEntry, proj.len + usr.len);
        var i: usize = 0;
        var j: usize = 0;
        var k: usize = 0;
        // 两边各自已按 updated_at DESC 排好：一步归并。
        while (i < proj.len and j < usr.len) : (k += 1) {
            if (proj[i].updated_at >= usr[j].updated_at) {
                out[k] = proj[i];
                i += 1;
            } else {
                out[k] = usr[j];
                j += 1;
            }
        }
        while (i < proj.len) : ({
            i += 1;
            k += 1;
        }) out[k] = proj[i];
        while (j < usr.len) : ({
            j += 1;
            k += 1;
        }) out[k] = usr[j];
        return out[0..k];
    }

    /// 按 id 找一条（两层都找）。字符串归 arena；没找到 → null。
    pub fn findArena(self: *Self, arena: std.mem.Allocator, id: [16]u8) ?types.MemoryEntry {
        var i: usize = 0;
        while (self.nthStore(i)) |st| : (i += 1) {
            const rows = st.retrieveAllArena(arena) catch continue;
            for (rows) |r| {
                if (std.mem.eql(u8, &r.id, &id)) return r;
            }
        }
        return null;
    }

    /// 续期一条（注入 / 检索命中）。条目自带的 tier 指回它的库。
    pub fn touchAt(self: *Self, tier: types.Tier, id: [16]u8) void {
        self.storeOf(tier).touch(id);
    }

    /// 在候选池里按 id 续期：注入块报回来的是 id 清单，层要回到池子里查。
    pub fn touchAmong(self: *Self, entries: []const types.MemoryEntry, id: [16]u8) void {
        for (entries) |e| {
            if (std.mem.eql(u8, &e.id, &id)) {
                self.storeOf(e.tier).touch(e.id);
                return;
            }
        }
    }

    /// 删除一条：行 + 向量索引。返回 false = 没有这个 id。
    pub fn forget(self: *Self, tier: types.Tier, id: [16]u8) bool {
        const st = self.storeOf(tier);
        if (!st.deleteById(id)) return false;
        vec_dedup.forgetMemory(st.db, id);
        self.changes += 1;
        return true;
    }

    /// 置顶 / 取消置顶。返回 false = 没有这个 id。
    pub fn setPinned(self: *Self, tier: types.Tier, id: [16]u8, pinned: bool) bool {
        const ok = self.storeOf(tier).setPinned(id, pinned);
        if (ok) self.changes += 1;
        return ok;
    }

    /// 在两层之间搬一条（`/memory user|project <id>`）。返回 false = 没有这条，
    /// 或目标层（用户层）不可用。已在目标层 → true（无事可做）。
    /// 修复批 C2：删源失败（写锁超时等）时回滚——把刚写进目标层的行删掉、
    /// 返回 false。否则两层各留一份（同 id 歧义、注入重复），源层的向量还
    /// 被先删掉了。
    /// `from`（复审 I-4）：两层同 id 的存量下，调用方解析出来的**源层**。
    /// 不带它时 findArena 先查项目层——`/memory project U <id>` 会命中项目层
    /// 那行、判"已在目标层"直接返回 true，实际两行都没动却报了成功。
    pub fn moveTier(self: *Self, arena: std.mem.Allocator, id: [16]u8, to: types.Tier, from: ?types.Tier) bool {
        if (to == .user and self.user_mem == null) return false;
        const found = self.findArena(arena, id) orelse return false;
        var from_tier = found.tier;
        if (from) |f| {
            // 调用方指明了源层：以它为准。源层 == 目标层 = 无事可做。
            if (f == to) return true;
            from_tier = f;
        } else if (found.tier == to) return true;
        // 目标层已有同 id（存量两层同 id）：不再写入（upsert 会覆盖它），只删源行。
        const target_has = blk: {
            const st_t = self.storeOf(to);
            const rows = st_t.retrieveAllArena(arena) catch break :blk false;
            for (rows) |r| {
                if (std.mem.eql(u8, &r.id, &id)) break :blk true;
            }
            break :blk false;
        };
        if (!target_has) self.storeTo(to, found) catch return false;
        const st = self.storeOf(from_tier);
        if (!st.deleteById(id)) {
            if (!target_has) {
                // 回滚：目标层刚写入的那份删掉，保持"搬没搬成"的一致状态。
                const tgt = self.storeOf(to);
                _ = tgt.deleteById(id);
                vec_dedup.forgetMemory(tgt.db, id);
                return false;
            }
            // 目标层原有同 id 的行：源行没删掉（写失败）——如实报告失败，
            // 不动目标层那份（它不是这次写的）。
            return false;
        }
        vec_dedup.forgetMemory(st.db, id);
        self.changes += 1;
        return true;
    }

    /// 工作记忆里有几条本会话的规矩。
    pub fn workingCount(self: *const Self) usize {
        return self.working_mem.count();
    }
};

fn openTestDb(alloc: std.mem.Allocator, tag: []const u8) !struct { db: database.Database, path: []u8 } {
    const path = try alloc.print("/tmp/ziv_memsys_{s}_{d}.db", .{ tag, time_mod.nowMillis() });
    errdefer alloc.free(path);
    var db = try database.Database.init(alloc, path);
    errdefer db.deinit();
    try db.runMigrations();
    return .{ .db = db, .path = path };
}

test "MemorySystem store: a stored row is not echoed into working memory; session rules are captured from what the user says (2026-12-11)" {
    // Note: requires a temp database
    var tmp: [256]u8 = undefined;
    const path = std.mem.print(&tmp, "/tmp/zage_mem_test_{d}.db", .{time_mod.nowMillis()}) catch return;
    defer _ = fs_ops.deleteFile(path);

    var db = try database.Database.init(std.testing.allocator, path);
    defer db.deinit();
    try db.runMigrations();

    working.clearPublished();
    defer working.clearPublished();

    var mem = MemorySystem.init(std.testing.allocator, &db);
    defer mem.deinit();
    try std.testing.expectEqual(@as(u64, 0), mem.changesSeq());

    try mem.store(.{
        .id = std.mem.zeroes([16]u8),
        .mem_type = .feedback,
        .name = "test_feedback",
        .description = "A test feedback memory",
        .content = "Always use e-based sigmoid for resource limits",
        .access_count = 0,
        .created_at = time_mod.nowMillis(),
        .updated_at = time_mod.nowMillis(),
    });
    // 落库的行不进工作记忆（它有自己的读者：记忆块 / MemorySearch）。
    try std.testing.expectEqual(@as(usize, 0), mem.workingCount());
    try std.testing.expectEqual(@as(u64, 1), mem.changesSeq());

    // 用户发话时立的规矩：即时收进工作记忆并发布，库不受影响。
    try std.testing.expect(!mem.captureSessionRule("继续", 5));
    try std.testing.expect(!mem.captureSessionRule("这个函数你看看对不对，返回前缀。", 6));
    try std.testing.expect(mem.captureSessionRule("先把登录修了。以后注释一律写中文。然后看注册。", 7));
    try std.testing.expect(!mem.captureSessionRule("先把登录修了。以后注释一律写中文。然后看注册。", 8)); // 同一句不重复
    try std.testing.expect(mem.captureSessionRule("别动测试文件，只改实现。", 9));
    try std.testing.expectEqual(@as(usize, 2), mem.workingCount());
    try std.testing.expectEqual(@as(u64, 1), mem.changesSeq());
    {
        const snap = working.rulesSnapshot(std.testing.allocator).?;
        defer working.freeRules(std.testing.allocator, snap);
        try std.testing.expectEqual(@as(usize, 2), snap.len);
        try std.testing.expectEqualStrings("以后注释一律写中文。", snap[0].text);
        try std.testing.expectEqualStrings("别动测试文件，只改实现。", snap[1].text);
        try std.testing.expectEqual(@as(i64, 9), snap[1].at);
    }

    // 换对话：规矩清掉，发布出去的也清掉。
    mem.clearSessionRules();
    try std.testing.expectEqual(@as(usize, 0), mem.workingCount());
    try std.testing.expect(working.rulesSnapshot(std.testing.allocator) == null);
}

test "MemorySystem tiers: user store joins reads, absence falls back, move/forget/pin route by tier (2026-11-27 #21)" {
    const alloc = std.testing.allocator;
    var p = try openTestDb(alloc, "proj");
    defer {
        p.db.deinit();
        _ = fs_ops.deleteFile(p.path);
        alloc.free(p.path);
    }
    var u = try openTestDb(alloc, "user");
    defer {
        u.db.deinit();
        _ = fs_ops.deleteFile(u.path);
        alloc.free(u.path);
    }

    const now = time_mod.nowMillis();
    const proj_id: [16]u8 = @splat(1);
    const user_id: [16]u8 = @splat(2);
    const proj_row = types.MemoryEntry{ .id = proj_id, .mem_type = .project, .name = "proj", .description = "project_context", .content = "项目使用 Zig 0.17 构建", .access_count = 0, .created_at = now - 5000, .updated_at = now - 5000 };
    const user_row = types.MemoryEntry{ .id = user_id, .mem_type = .user, .name = "pref", .description = "user_preference", .content = "回复使用中文", .access_count = 0, .created_at = now, .updated_at = now };

    // ① 没接入用户层：写 .user 回落到项目层（旧行为）。
    {
        var mem = MemorySystem.init(alloc, &p.db);
        defer mem.deinit();
        try std.testing.expect(!mem.hasUserStore());
        try mem.storeTo(.user, user_row);
        try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const all = try mem.retrieveTiersArena(arena.allocator(), 1000);
        try std.testing.expectEqual(@as(usize, 1), all.len);
        try std.testing.expectEqual(types.Tier.project, all[0].tier); // 读回来的层是它实际所在的库
        try std.testing.expect(!mem.moveTier(arena.allocator(), user_id, .user, null)); // 没有用户层可搬
        try std.testing.expect(mem.forget(.user, user_id)); // 但回落口径下删得到
        try std.testing.expectEqual(@as(usize, 0), mem.episodic_mem.count());
    }

    // ② 接入用户层：各写各的库，读的时候合并（新的在前）。
    var mem = MemorySystem.init(alloc, &p.db);
    defer mem.deinit();
    mem.attachUserStore(&u.db);
    try std.testing.expect(mem.hasUserStore());
    try mem.storeTo(.project, proj_row);
    try mem.storeTo(.user, user_row);
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try mem.retrieveTiersArena(a, 1000);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    try std.testing.expectEqual(user_id, all[0].id); // 更新的排前面
    try std.testing.expectEqual(types.Tier.user, all[0].tier);
    try std.testing.expectEqual(types.Tier.project, all[1].tier);

    // 续期按层回到正确的库。
    mem.touchAt(all[0].tier, all[0].id);
    {
        const rows = try mem.user_mem.?.retrieveAllArena(a);
        try std.testing.expectEqual(@as(u32, 1), rows[0].access_count);
    }
    mem.touchAt(all[1].tier, all[1].id);
    {
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(u32, 1), rows[0].access_count);
        const rows_u = try mem.user_mem.?.retrieveAllArena(a);
        try std.testing.expectEqual(@as(u32, 1), rows_u[0].access_count); // 没有串库
    }

    // 按 id 找：两层都找得到，带层。
    try std.testing.expectEqual(types.Tier.project, mem.findArena(a, proj_id).?.tier);
    try std.testing.expectEqual(types.Tier.user, mem.findArena(a, user_id).?.tier);
    try std.testing.expect(mem.findArena(a, @splat(9)) == null);

    // 置顶落在条目所在的库。
    try std.testing.expect(mem.setPinned(.project, proj_id, true));
    try std.testing.expect(mem.setPinned(.project, user_id, true) == false); // 用户层的那条不在项目库里

    // 搬到用户层：原库删掉、目标库有、置顶与访问次数跟着走。
    try std.testing.expect(mem.moveTier(a, proj_id, .user, null));
    try std.testing.expectEqual(@as(usize, 0), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 2), mem.user_mem.?.count());
    try std.testing.expectEqual(types.Tier.user, mem.findArena(a, proj_id).?.tier);
    try std.testing.expect(mem.findArena(a, proj_id).?.pinned);
    try std.testing.expect(mem.findArena(a, proj_id).?.access_count == 1);
    // 再搬回去；已在目标层的调用是无害的 true。
    try std.testing.expect(mem.moveTier(a, proj_id, .project, null));
    try std.testing.expectEqual(types.Tier.project, mem.findArena(a, proj_id).?.tier);
    try std.testing.expect(mem.moveTier(a, proj_id, .project, null));
    try std.testing.expect(mem.moveTier(a, @splat(9), .user, null) == false);

    // 删除按层路由；删不存在的 → false。（proj 那条已经搬回项目层：用户层只剩 user 这一条。）
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expect(mem.forget(.user, user_id));
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count());
    try std.testing.expect(!mem.forget(.user, user_id));
    try std.testing.expect(!mem.forget(.project, user_id));
    try std.testing.expect(try p.db.checkIntegrity());
    try std.testing.expect(try u.db.checkIntegrity());
}

test "moveTier with an explicit source tier resolves same-id rows across stores (复审 I-4)" {
    const alloc = std.testing.allocator;
    var p = try openTestDb(alloc, "mvsrc_p");
    defer {
        p.db.deinit();
        _ = fs_ops.deleteFile(p.path);
        alloc.free(p.path);
    }
    var u = try openTestDb(alloc, "mvsrc_u");
    defer {
        u.db.deinit();
        _ = fs_ops.deleteFile(u.path);
        alloc.free(u.path);
    }
    var mem = MemorySystem.init(alloc, &p.db);
    defer mem.deinit();
    mem.attachUserStore(&u.db);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const now = time_mod.nowMillis();
    const id: [16]u8 = @splat(0x42);
    // 存量形状：两层各有一行同 id 的偏好，内容不同。
    try mem.storeTo(.project, .{ .id = id, .mem_type = .user, .name = "p", .description = "user_preference", .content = "项目层里的那一条", .access_count = 0, .created_at = now, .updated_at = now });
    try mem.storeTo(.user, .{ .id = id, .mem_type = .user, .name = "u", .description = "user_preference", .content = "用户层里的那一条", .access_count = 0, .created_at = now, .updated_at = now });

    // `/memory project U <id>`：源层是用户层、目标层已有同 id。修复前 findArena
    // 先命中项目层那行、判"已在目标层"返回 true——两行都没动却报了成功。
    try std.testing.expect(mem.moveTier(a, id, .project, .user));
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count()); // 源行删掉
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    {
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqualStrings("项目层里的那一条", rows[0].content); // 目标层原有行没被覆盖
    }
    // 源层 == 目标层：无事可做。
    try std.testing.expect(mem.moveTier(a, id, .project, .project));
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    // 项目 → 用户（目标层此时没有同 id）：写入并删源；再搬回来。
    try std.testing.expect(mem.moveTier(a, id, .user, .project));
    try std.testing.expectEqual(@as(usize, 0), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expect(mem.moveTier(a, id, .project, .user));
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count());
    // 指明的源层里没有这行（此刻行在项目层）：从用户层搬到项目层搬不成——
    // 返回 false，且**不碰**目标层原有的那一行（它是存量，不是这次写的）。
    try std.testing.expect(!mem.moveTier(a, id, .project, .user));
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count());
    try std.testing.expect(try p.db.checkIntegrity());
    try std.testing.expect(try u.db.checkIntegrity());
}

test "a paused single-row SELECT must not pin the read snapshot (2026-11-27 #20)" {
    const alloc = std.testing.allocator;
    var p = try openTestDb(alloc, "visible");
    defer {
        p.db.deinit();
        _ = fs_ops.deleteFile(p.path);
        alloc.free(p.path);
    }
    var mem = MemorySystem.init(alloc, &p.db);
    defer mem.deinit();
    // 图谱与情景记忆共用同一个连接——启动时的图谱扫描就走它。
    var kg = @import("../knowledge/graph.zig").KnowledgeGraph.init(alloc, &p.db);
    defer kg.deinit();
    // 第二个连接：同项目另一个 ziv 窗口（或 pty 套件的预置脚本）的替身。
    var other = try database.Database.init(alloc, p.path);
    defer other.deinit();

    const now = time_mod.nowMillis();
    try mem.storeTo(.project, .{ .id = @splat(1), .mem_type = .project, .name = "a", .description = "", .content = "written by this connection", .access_count = 0, .created_at = now, .updated_at = now });
    // 把本连接所有"读到第一行就返回"的路径都走一遍。任何一条 SELECT 停在
    // 半途不 reset，这个连接的读事务就一直开着：之后定格在这一刻的快照，
    // 看不到别的连接的提交，再想写还会被 WAL 判成旧快照（BUSY_SNAPSHOT）。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(@as(usize, 1), (try mem.retrieveTiersArena(a, 1000)).len);
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    try std.testing.expect(mem.findArena(a, @splat(1)) != null);
    try std.testing.expectEqual(@as(usize, 0), try kg.nodeCount());
    try std.testing.expect(kg.findNodeId("nothing yet") == null);
    _ = try kg.addNode("Zig", .technology, "test");
    try std.testing.expect(kg.findNodeId("Zig") != null);
    try std.testing.expectEqual(@as(usize, 1), try kg.nodeCount());

    // 另一个连接写入并提交。
    try other.exec("INSERT OR REPLACE INTO memories (id, type, scope, name, description, content, access_count, created_at, updated_at) " ++
        "VALUES (x'02020202020202020202020202020202', 'project', 'private', 'b', 'project_context', 'written by another connection', 0, 1, 1)");
    // 本连接每一条读路径都必须看到它。
    try std.testing.expectEqual(@as(usize, 2), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 2), (try mem.retrieveTiersArena(a, 1000)).len);
    try std.testing.expect(mem.findArena(a, @splat(2)) != null);
    try std.testing.expectEqual(@as(usize, 2), (try mem.episodic_mem.retrieveStaleArena(a, now + 1)).len);
    // 别的连接写过之后，本连接仍然写得进去（不再是旧快照）。
    try mem.storeTo(.project, .{ .id = @splat(3), .mem_type = .project, .name = "c", .description = "", .content = "written after the other connection committed", .access_count = 0, .created_at = now, .updated_at = now });
    _ = try kg.addNode("SQLite", .technology, "test");
    // 再读一轮之后仍然看得到后续提交（不是只修好一次）。
    try other.exec("DELETE FROM memories WHERE id = x'02020202020202020202020202020202'");
    try std.testing.expectEqual(@as(usize, 2), (try mem.retrieveTiersArena(a, 1000)).len);
    try std.testing.expectEqual(@as(usize, 2), mem.episodic_mem.count());
}

test "why single-row reads must reset: a paused SELECT makes this connection's later writes fail (WAL snapshot)" {
    const alloc = std.testing.allocator;
    var p = try openTestDb(alloc, "paused");
    defer {
        p.db.deinit();
        _ = fs_ops.deleteFile(p.path);
        alloc.free(p.path);
    }
    var other = try database.Database.init(alloc, p.path);
    defer other.deinit();
    const insert = "INSERT INTO memories (id, type, scope, name, description, content, access_count, created_at, updated_at) " ++
        "VALUES (x'03030303030303030303030303030303', 'project', 'private', 'c', '', 'written by this connection', 0, 1, 1)";

    // 一条 SELECT 停在第一行、不 reset（= 出问题的写法）。
    var paused = try database.Statement.prepare(alloc, &p.db, "SELECT COUNT(*) FROM memories");
    defer paused.finalize();
    try std.testing.expect(try paused.step());

    // 另一个连接提交之后，本连接再写：读事务还停在旧快照上，WAL 判不过
    // （SQLITE_BUSY_SNAPSHOT，不等 busy_timeout）——这就是"挂起的读事务"的
    // 第二层后果：退出时的记忆提取静默失败。
    try other.exec("INSERT INTO memories (id, type, scope, name, description, content, access_count, created_at, updated_at) " ++
        "VALUES (x'04040404040404040404040404040404', 'project', 'private', 'b', '', 'written by another connection', 0, 1, 1)");
    try std.testing.expectError(error.DatabaseExecFailed, p.db.exec(insert));

    // 放掉那条 SELECT（reset 即结束读事务）→ 写得进去。
    paused.reset();
    try p.db.exec(insert);
    try std.testing.expect(try p.db.checkIntegrity());
}
