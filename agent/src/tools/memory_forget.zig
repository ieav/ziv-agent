/// MemoryForget 工具 + 待删队列（2026-12-10 记忆读取批）。
///
/// 模型此前没有任何读写长期记忆的手段：发现记忆块里有一行是错的，也只能在
/// 回复里说一声，改不了库。这个工具让模型按**正文开头**指认要删的那一行。
/// 工具在工具线程上执行、库只能在主线程写（SQLite 以 THREADSAFE=2 编译），
/// 所以这里只把请求排进一个有界的进程级队列；主线程在提示符循环顶取走并
/// 删除、打印结果（session/memory_ops.zig applyForgetRequests）。置顶的行
/// 不删——那是用户亲手钉住的。
const std = @import("std");
const registry = @import("registry.zig");

/// 最多同时挂起几条；一条开头最长多少字节。
pub const MAX_PENDING: usize = 8;
pub const MAX_PREFIX_BYTES: usize = 160;
/// 开头至少这么长：太短会同时匹配好几行。
pub const MIN_PREFIX_BYTES: usize = 8;

/// 自旋锁（std.Thread.Mutex 在 0.17 已移除，同 bg_tasks.zig / provider.zig 的
/// 惯例）：临界区是 memcpy 级。
var locked = std.atomic.Value(bool).init(false);

fn lock() void {
    while (locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
}

fn unlock() void {
    locked.store(false, .release);
}
var slots: [MAX_PENDING][MAX_PREFIX_BYTES]u8 = undefined;
var lens: [MAX_PENDING]usize = @splat(0);
var count: usize = 0;

fn resetForTest() void {
    lock();
    defer unlock();
    lens = @splat(0);
    count = 0;
}

/// 排进一条待删请求（任意线程）。满了 / 太长 / 太短 → false。
pub fn request(prefix: []const u8) bool {
    if (prefix.len < MIN_PREFIX_BYTES or prefix.len > MAX_PREFIX_BYTES) return false;
    lock();
    defer unlock();
    if (count >= MAX_PENDING) return false;
    // 同一条开头重复请求只留一份。
    for (slots[0..count], lens[0..count]) |*s, l| {
        if (std.mem.eql(u8, s[0..l], prefix)) return true;
    }
    @memcpy(slots[count][0..prefix.len], prefix);
    lens[count] = prefix.len;
    count += 1;
    return true;
}

/// 主线程取走全部请求（调用方释放返回的列表与每一条）。
pub fn take(alloc: std.mem.Allocator) ![][]u8 {
    lock();
    defer unlock();
    const n = count;
    const out = try alloc.alloc([]u8, n);
    var made: usize = 0;
    errdefer {
        // 只释放已经拷出来的——原先按整段释放，内存不足时会去 free 没初始化的槽
        // （2026-12-11 审查）。
        for (out[0..made]) |o| alloc.free(o);
        alloc.free(out);
    }
    for (0..n) |i| {
        out[i] = try alloc.dupe(u8, slots[i][0..lens[i]]);
        made += 1;
    }
    lens = @splat(0);
    count = 0;
    return out;
}

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const text = registry.getStringField(input, "text") orelse "";
    const prefix = std.mem.trim(u8, text, " \t\r\n");
    if (prefix.len < MIN_PREFIX_BYTES) {
        return .{ .output = try alloc.dupe(u8, "MemoryForget: 'text' must be the beginning of the memory line, at least 8 bytes, copied exactly as shown."), .is_error = true };
    }
    if (!request(prefix)) {
        return .{ .output = try alloc.dupe(u8, "MemoryForget: too many removals are already waiting, or the text is over 160 bytes. Try again after this turn ends or shorten it."), .is_error = true };
    }
    return .{ .output = try alloc.dupe(u8, "Queued. The matching memory line is removed when this turn ends and the user sees a line for it (pinned lines are never removed; the copy already in this session's prompt stays until /clear or the next session).") };
}

test "MemoryForget: queue is bounded, dedupes, rejects short/long, and take drains" {
    const alloc = std.testing.allocator;
    resetForTest();
    defer resetForTest();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const call = struct {
        fn run(al: std.mem.Allocator, json: []const u8) !registry.ToolResult {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
            return execute(al, parsed, undefined);
        }
    }.run;

    var r = try call(a, "{\"text\":\"短的\"}");
    try std.testing.expect(r.is_error);
    r = try call(a, "{\"text\":\"提交前先跑单元测试，全过再提交\"}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Queued") != null);
    // 同一条再排一次：不重复。
    try std.testing.expect(request("提交前先跑单元测试，全过再提交"));
    try std.testing.expect(request("提交前先跑单元测试，全过再提交"[0..18]));
    try std.testing.expect(!request("ab"));
    var too_long: [MAX_PREFIX_BYTES + 1]u8 = undefined;
    @memset(&too_long, 'x');
    try std.testing.expect(!request(&too_long));
    // 满了之后再多的一条排不进。
    var nth: [64]u8 = undefined;
    for (2..MAX_PENDING + 2) |k| {
        const text = try std.mem.print(&nth, "第 {d} 条凑数的待删请求，每一条都得不一样才行", .{k});
        // 队列里已有两条：k = 2..7 填满剩下 6 个槽，k = 8、9 排不进。
        try std.testing.expectEqual(k <= MAX_PENDING - 1, request(text));
    }

    const batch = try take(alloc);
    defer {
        for (batch) |b| alloc.free(b);
        alloc.free(batch);
    }
    try std.testing.expectEqual(@as(usize, MAX_PENDING), batch.len);
    try std.testing.expectEqualStrings("提交前先跑单元测试，全过再提交", batch[0]);
    try std.testing.expectEqual(@as(usize, 18), batch[1].len); // 6 个汉字 = 18 B
    try std.testing.expectEqualStrings("第 7 条凑数的待删请求，每一条都得不一样才行", batch[MAX_PENDING - 1]);
    const again = try take(alloc);
    defer alloc.free(again);
    try std.testing.expectEqual(@as(usize, 0), again.len);
}
