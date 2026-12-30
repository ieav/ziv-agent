/// Session-scoped task store backing the TaskCreate/TaskList/TaskUpdate tools.
/// Tool execute() has no context parameter, so the store is a process-wide
/// singleton living for the whole REPL session.
const std = @import("std");

pub const TaskStatus = enum {
    pending,
    in_progress,
    completed,

    pub fn label(self: TaskStatus) []const u8 {
        return switch (self) {
            .pending => "○ pending",
            .in_progress => "◐ in_progress",
            .completed => "● completed",
        };
    }
};

pub const Task = struct {
    id: usize,
    subject: []u8,
    description: []u8,
    status: TaskStatus,
    /// P3: 1-5, 5 = highest. Drives list ordering (and mirrors the
    /// subagent dispatch claim order semantics).
    priority: u8 = 3,
};

pub const TaskStore = struct {
    allocator: std.mem.Allocator,
    tasks: std.ArrayList(Task) = .empty,
    next_id: usize = 1,
    /// 每个访问者都持锁（2026-12-30，P67）：此前只有 create / update 上锁，读侧
    /// （find / count / render）裸读——当时安全靠三处约定（子代理禁 Task 工具、
    /// 写工具 fail-closed 串行、分批器隔离读写）。子代理放开 TaskList / TaskGet /
    /// TaskUpdate 之后，多个子代理线程与主线程同时读写，安全性必须收回到这把锁。
    /// 自旋 + yield（与 bg_tasks 同款）：任务几十条、临界区微秒级，Zig 0.17 没有
    /// 不依赖 Io 的 futex 互斥（std.Io.Mutex.unlock 要 Io 实例），全局单例拿不到。
    /// 不用读写锁：这个规模下它只是多一种出错方式。
    mu: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{ .allocator = allocator };
    }

    fn lockMu(self: *Self) void {
        while (self.mu.cmpxchgWeak(0, 1, .acquire, .acquire)) |_| {
            std.Thread.yield() catch {};
        }
    }

    fn unlockMu(self: *Self) void {
        self.mu.store(0, .release);
    }

    pub fn deinit(self: *Self) void {
        self.lockMu();
        defer self.unlockMu();
        for (self.tasks.items) |t| {
            self.allocator.free(t.subject);
            self.allocator.free(t.description);
        }
        self.tasks.deinit(self.allocator);
    }

    pub fn create(self: *Self, subject: []const u8, description: []const u8, priority: u8) !usize {
        self.lockMu();
        defer self.unlockMu();
        const task = Task{
            .id = self.next_id,
            .subject = try self.allocator.dupe(u8, subject),
            .description = try self.allocator.dupe(u8, description),
            .status = .pending,
            .priority = std.math.clamp(priority, 1, 5),
        };
        try self.tasks.append(self.allocator, task);
        self.next_id += 1;
        return task.id;
    }

    /// update 的结果。`regression`：多 agent 下状态只许前进（pending → in_progress →
    /// completed，允许跳级），一个迟到的子代理不能把别人标完的任务拉回去；
    /// 同状态重写是幂等的 ok。
    pub const UpdateResult = enum { ok, unknown_id, bad_status, regression };

    fn statusRank(s: TaskStatus) u8 {
        return switch (s) {
            .pending => 0,
            .in_progress => 1,
            .completed => 2,
        };
    }

    pub fn update(self: *Self, id: usize, status_str: []const u8) UpdateResult {
        const status = std.meta.stringToEnum(TaskStatus, status_str) orelse return .bad_status;
        self.lockMu();
        defer self.unlockMu();
        for (self.tasks.items) |*t| {
            if (t.id == id) {
                if (statusRank(status) < statusRank(t.status)) return .regression;
                t.status = status;
                return .ok;
            }
        }
        return .unknown_id;
    }

    /// 按 id 取一条**拷贝**（锁内复制，字符串归存储所有、进程期内稳定）。此前返回
    /// `*Task` 穿出锁外——并发下另一个线程 append 触发 realloc，指针即悬垂。
    pub fn find(self: *Self, id: usize) ?Task {
        self.lockMu();
        defer self.unlockMu();
        for (self.tasks.items) |*t| {
            if (t.id == id) return t.*;
        }
        return null;
    }

    pub fn count(self: *Self) usize {
        self.lockMu();
        defer self.unlockMu();
        return self.tasks.items.len;
    }

    pub fn completedCount(self: *Self) usize {
        self.lockMu();
        defer self.unlockMu();
        return self.completedCountLocked();
    }

    /// 调用方必须已持锁（render 在锁内用；Mutex 不可重入，不能再调 completedCount）。
    fn completedCountLocked(self: *Self) usize {
        var n: usize = 0;
        for (self.tasks.items) |t| {
            if (t.status == .completed) n += 1;
        }
        return n;
    }

    /// Render the list; caller owns the returned string. P3: active tasks
    /// first (in_progress over pending), higher priority before lower —
    /// priority finally has a consumer, not just a stored byte.
    /// 全程持锁：排序的拷贝与计数读的是同一份快照（并发写不会撕开它）。
    pub fn render(self: *Self, allocator: std.mem.Allocator) ![]u8 {
        self.lockMu();
        defer self.unlockMu();
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        const w = &aw.writer;

        if (self.tasks.items.len == 0) {
            try w.writeAll("No tasks.");
        } else {
            const Order = struct {
                fn rank(t: Task) u8 {
                    return switch (t.status) {
                        .in_progress => 0,
                        .pending => 1,
                        .completed => 2,
                    };
                }
                fn lessThan(_: void, a: Task, b: Task) bool {
                    const ra = rank(a);
                    const rb = rank(b);
                    if (ra != rb) return ra < rb;
                    if (a.priority != b.priority) return a.priority > b.priority;
                    return a.id < b.id;
                }
            };
            const sorted = try allocator.dupe(Task, self.tasks.items);
            defer allocator.free(sorted);
            std.sort.pdq(Task, sorted, {}, Order.lessThan);

            try w.print("Tasks ({d}/{d} completed):\n", .{ self.completedCountLocked(), self.tasks.items.len });
            for (sorted) |t| {
                try w.print("  #{d} {s} — {s}\n", .{ t.id, t.status.label(), t.subject });
                if (t.priority != 3) {
                    try w.print("      [优先级 {d}/5]\n", .{t.priority});
                }
                if (t.description.len > 0) {
                    try w.print("      {s}\n", .{t.description});
                }
            }
        }
        var list = aw.toArrayList();
        return list.toOwnedSlice(allocator);
    }
};

var g_store: ?TaskStore = null;
var g_store_init = std.atomic.Value(bool).init(false);

/// The process-wide session store (lazily initialized, never deinit'd —
/// task data is session-scoped and freed at process exit). Init is
/// locked: parallel workers used to race the null-check and could get
/// two stores (one leaked, one divergent).
pub fn global() *TaskStore {
    if (!g_store_init.load(.acquire)) {
        while (g_init_mu.cmpxchgWeak(0, 1, .acquire, .acquire)) |_| {
            std.Thread.yield() catch {};
        }
        defer g_init_mu.store(0, .release);
        if (!g_store_init.load(.acquire)) {
            g_store = TaskStore.init(std.heap.smp_allocator);
            g_store_init.store(true, .release);
        }
    }
    return &g_store.?;
}

var g_init_mu = std.atomic.Value(u8).init(0);

/// Reset and free the global store (used by tests).
pub fn resetGlobal() void {
    while (g_init_mu.cmpxchgWeak(0, 1, .acquire, .acquire)) |_| {
        std.Thread.yield() catch {};
    }
    defer g_init_mu.store(0, .release);
    if (g_store) |*s| s.deinit();
    g_store = null;
    g_store_init.store(false, .release);
}

test "TaskStore create/update/render lifecycle" {
    var store = TaskStore.init(std.testing.allocator);
    defer store.deinit();

    const id1 = try store.create("Fix parser bug", "SSE delimiter off by one", 3);
    const id2 = try store.create("Write docs", "", 5);
    try std.testing.expectEqual(@as(usize, 1), id1);
    try std.testing.expectEqual(@as(usize, 2), id2);
    try std.testing.expectEqual(@as(usize, 2), store.count());

    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .ok), store.update(id1, "in_progress"));
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .ok), store.update(id1, "completed"));
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .unknown_id), store.update(99, "pending"));
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .bad_status), store.update(id2, "bogus"));
    // 状态只许前进（2026-12-30）：completed 不能被拉回 in_progress / pending；同级重写幂等。
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .regression), store.update(id1, "in_progress"));
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .regression), store.update(id1, "pending"));
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .ok), store.update(id1, "completed"));

    const rendered = try store.render(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "1/2 completed") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "#1 ● completed — Fix parser bug") != null);
    // P3 priority ordering: pending #2 (priority 5) renders before the
    // completed #1, and the non-default priority is visible.
    const idx2 = std.mem.indexOf(u8, rendered, "#2").?;
    const idx1 = std.mem.indexOf(u8, rendered, "#1").?;
    try std.testing.expect(idx2 < idx1);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "[优先级 5/5]") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "SSE delimiter off by one") != null);

    // 跳级允许：pending → completed 不经 in_progress。
    const id3 = try store.create("skip a level", "", 3);
    try std.testing.expectEqual(@as(TaskStore.UpdateResult, .ok), store.update(id3, "completed"));
    try std.testing.expectEqual(@as(usize, 2), store.completedCount());
}

test "task tools end-to-end via execute()" {
    const task_create = @import("task_create.zig");
    const task_list = @import("task_list.zig");
    const task_update = @import("task_update.zig");
    const json_helpers = @import("../util/json_helpers.zig");
    resetGlobal();
    defer resetGlobal();

    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // Create two tasks.
    {
        const p = try json_helpers.parse(std.testing.allocator, "{\"subject\":\"M6 wiring\",\"description\":\"task tools real\"}");
        defer p.deinit();
        const r = try task_create.execute(std.testing.allocator, p.value, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Task #1") != null);
    }
    {
        const p = try json_helpers.parse(std.testing.allocator, "{\"subject\":\"M7 parallel\"}");
        defer p.deinit();
        const r = try task_create.execute(std.testing.allocator, p.value, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "Task #2") != null);
    }

    // Update #1 to completed with a bad-then-good status.
    {
        const bad = try json_helpers.parse(std.testing.allocator, "{\"taskId\":\"1\",\"status\":\"nope\"}");
        defer bad.deinit();
        const r = try task_update.execute(std.testing.allocator, bad.value, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(r.is_error);
    }
    {
        const good = try json_helpers.parse(std.testing.allocator, "{\"taskId\":\"1\",\"status\":\"completed\"}");
        defer good.deinit();
        const r = try task_update.execute(std.testing.allocator, good.value, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "#1 → ● completed") != null);
    }

    // List shows 1/2 completed.
    {
        const r = try task_list.execute(std.testing.allocator, .null, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "1/2 completed") != null);
    }
}

test "TaskStore is safe under concurrent readers and writers (multi-agent, 2026-12-30)" {
    // 子代理放开 TaskList / TaskGet / TaskUpdate 之后，多个线程同时 create / update /
    // render / count。此前读侧裸读：另一个线程 append 触发 realloc 时迭代器即悬垂。
    // 这里 4 个线程 × 60 轮混合作读，结束后计数、id 唯一性、completed 数都要对得上。
    const a = std.testing.allocator;
    var store = TaskStore.init(a);
    defer store.deinit();
    const seed = [_]usize{
        try store.create("seed 0", "", 3),
        try store.create("seed 1", "", 3),
        try store.create("seed 2", "", 3),
    };

    const Worker = struct {
        fn run(s: *TaskStore, ids: []const usize) void {
            for (0..60) |round| {
                switch (round % 4) {
                    0 => {
                        _ = s.create("concurrent", "", 2) catch unreachable;
                    },
                    1 => {
                        const id = ids[round % ids.len];
                        _ = s.update(id, if (round % 8 == 1) "in_progress" else "completed");
                        _ = s.update(id, "pending"); // regression：必须被拒，不改状态
                    },
                    2 => {
                        const r = s.render(a) catch unreachable;
                        a.free(r);
                    },
                    else => {
                        _ = s.count();
                        _ = s.completedCount();
                        _ = s.find(ids[round % ids.len]);
                    },
                }
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Worker.run, .{ &store, &seed });
    for (threads) |t| t.join();

    try std.testing.expectEqual(@as(usize, 3 + 4 * 15), store.count());
    // 三个种子任务最后停在 completed（regression 全部被拒），并发新建的停在 pending。
    try std.testing.expectEqual(@as(usize, 3), store.completedCount());
    for (store.tasks.items, 0..) |t, i| try std.testing.expectEqual(i + 1, t.id); // id 连续唯一
}

/// 任务 id 的宽容解析（2026-12-30，P68）：TaskUpdate 的字段叫 `taskId`、schema 写字符串
/// （v0.3.0 照搬 Claude Code 的 TaskUpdate）；TaskGet 叫 `id`、写整数（fa3820b 照 BgTask）。
/// 两次独立加的工具各照各的惯例，而 TaskList 显示的是 "#3"——模型自然传 3，此前传整数给
/// TaskUpdate 直接 "Missing required field"，白费一轮（多 agent 下子代理标完成常撞上）。
/// 两边都接受两个键名、两种类型；≤ 0 或非数字视为无效（返回 null，由调用方报缺字段）。
pub fn parseTaskId(input: std.json.Value) ?usize {
    if (input != .object) return null;
    inline for (.{ "taskId", "id" }) |key| {
        if (input.object.get(key)) |v| {
            switch (v) {
                .integer => |n| if (n > 0) return @intCast(n),
                .float => |f| if (f > 0 and @floor(f) == f) return @intFromFloat(f),
                .string => |s| {
                    if (std.fmt.parseInt(usize, std.mem.trim(u8, s, " \t\""), 10)) |n| {
                        if (n > 0) return n;
                    } else |_| {}
                },
                else => {},
            }
        }
    }
    return null;
}

test "parseTaskId accepts taskId/id as integer or numeric string, rejects junk" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator(); // parseFromSliceLeaky 不释放，整池交给 arena
    const cases = [_]struct { json: []const u8, want: usize }{
        .{ .json = "{\"taskId\": 3}", .want = 3 },   .{ .json = "{\"taskId\": \"3\"}", .want = 3 },
        .{ .json = "{\"id\": 3}", .want = 3 },       .{ .json = "{\"id\": \"3\"}", .want = 3 },
        .{ .json = "{\"taskId\": 7.0}", .want = 7 },
    };
    for (cases) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c.json, .{});
        try std.testing.expectEqual(@as(?usize, c.want), parseTaskId(v));
    }
    for ([_][]const u8{ "{}", "{\"taskId\": 0}", "{\"taskId\": -1}", "{\"id\": \"x\"}", "{\"taskId\": null}", "[]" }) |c| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, c, .{});
        try std.testing.expectEqual(@as(?usize, null), parseTaskId(v));
    }
    // taskId 优先于 id。
    const both = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"taskId\": 5, \"id\": 9}", .{});
    try std.testing.expectEqual(@as(?usize, 5), parseTaskId(both));
}
