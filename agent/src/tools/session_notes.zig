/// SessionNotes tool — the model's own running notes for this session
/// （2026-11-27 记忆修复批次 #15；存储在 notes_store.zig，回显与提取的接线
/// 在 repl / memory_ops）。
///
/// 只碰进程内存 → is_read_only：default 免询问、plan 模式放行（同
/// ScheduleWakeup 的口径——写的是模型自己的便签，不是用户的文件）。
const std = @import("std");
const registry = @import("registry.zig");
const notes = @import("notes_store.zig");

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    // 没写 action：带文本就是追加，否则就是读。
    const action = registry.getStringField(input, "action") orelse
        if (registry.getStringField(input, "text") != null) "append" else "read";
    const text_v = if (input == .object) input.object.get("text") else null;
    // 修复批 C7：写了 text 但不是字符串（数组/对象/数字）要报错——此前静默
    // 当成"没写"，append 变成了空文本错误、read 变成了读。
    if (text_v != null and text_v.? != .string) {
        return .{ .output = try alloc.dupe(u8, "SessionNotes: 'text' must be a string."), .is_error = true };
    }
    const text = if (text_v) |t| t.string else "";

    if (std.mem.eql(u8, action, "read")) {
        const snap = notes.snapshot(alloc) orelse return .{ .output = try alloc.dupe(u8, "(session notes are empty)") };
        defer alloc.free(snap);
        // 格式化结果直接作为输出返回（修复批 C1：此前 ok(allocPrint) 再 dupe
        // 一份，REPL 的进程级分配器下前者永不释放）。
        return .{ .output = try std.fmt.allocPrint(alloc, "Session notes ({d} bytes):\n{s}", .{ snap.len, snap }) };
    }
    if (std.mem.eql(u8, action, "clear")) {
        notes.clear();
        return .{ .output = try alloc.dupe(u8, "Session notes cleared.") };
    }
    const is_set = std.mem.eql(u8, action, "set");
    if (is_set or std.mem.eql(u8, action, "append")) {
        if (std.mem.trim(u8, text, " \t\r\n").len == 0) {
            return .{ .output = try alloc.dupe(u8, "SessionNotes: 'text' is required for append/set."), .is_error = true };
        }
        const result = if (is_set) notes.set(text) else notes.append(text);
        if (!result.ok) {
            // 修复批 C7：区分"这一条太长"与"便签满了"——同一句报文里数字
            // 自相矛盾（存 1 字节也报 full 0/4096）。
            const msg: []const u8 = if (text.len > notes.NOTES_CAP)
                try std.fmt.allocPrint(alloc, "SessionNotes: this text alone is {d} bytes — over the {d}-byte notes cap. Shorten it or keep only the essentials.", .{ text.len, notes.NOTES_CAP })
            else
                try std.fmt.allocPrint(alloc, "SessionNotes: the notes are full ({d}/{d} bytes). Use action 'set' to replace them with a condensed version.", .{ result.len, notes.NOTES_CAP });
            return .{ .output = msg, .is_error = true };
        }
        return .{ .output = try std.fmt.allocPrint(alloc, "Session notes {s} ({d} bytes kept). They are shown back to you on every turn and survive context compaction.", .{ if (is_set) @as([]const u8, "replaced") else "updated", result.len }) };
    }
    return .{ .output = try alloc.dupe(u8, "SessionNotes: unknown action — use append | set | read | clear."), .is_error = true };
}

test "SessionNotes: append default, read, set, clear, and rejects" {
    const alloc = std.testing.allocator;
    notes.resetForTest();
    defer notes.clear();
    // 参数 DOM 与工具输出都放在这一个 arena 里：整份在测试结束时回收
    // （输出要活到断言之后，arena 不能建在 call 里面）。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const call = struct {
        fn run(al: std.mem.Allocator, json: []const u8) !registry.ToolResult {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
            return execute(al, parsed, undefined);
        }
    }.run;

    // 没写 action：带文本 = 追加。
    var r = try call(a, "{\"text\":\"决定：用 WAL 模式\"}");
    try std.testing.expect(!r.is_error);
    // 没写 action、没带文本 = 读。
    r = try call(a, "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "决定：用 WAL 模式") != null);
    // 覆盖、清空。
    r = try call(a, "{\"action\":\"set\",\"text\":\"唯一一条\"}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "replaced") != null);
    r = try call(a, "{\"action\":\"read\"}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "唯一一条") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "WAL") == null);
    // 空文本与未知动作是错误。
    r = try call(a, "{\"action\":\"append\",\"text\":\"   \"}");
    try std.testing.expect(r.is_error);
    r = try call(a, "{\"action\":\"nope\"}");
    try std.testing.expect(r.is_error);
    // text 类型不对：报错，不再静默当成"没写"（C7）。
    r = try call(a, "{\"text\":[1,2,3]}");
    try std.testing.expect(r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "must be a string") != null);
    // 单条超限：报"这条太长"，不是"便签满了 0/4096"（C7）。
    const huge = a.alloc(u8, notes.NOTES_CAP + 1) catch return error.TestUnexpectedResult;
    @memset(huge, 'n');
    const json = std.fmt.allocPrint(a, "{{\"action\":\"set\",\"text\":\"{s}\"}}", .{huge}) catch return error.TestUnexpectedResult;
    r = try call(a, json);
    try std.testing.expect(r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "alone is") != null);
    r = try call(a, "{\"action\":\"clear\"}");
    try std.testing.expect(!r.is_error);
    r = try call(a, "{}");
    try std.testing.expectEqualStrings("(session notes are empty)", r.output);
}

test "SessionNotes does not leak the formatted output (2026-11-27 C1)" {
    const alloc = std.testing.allocator;
    notes.resetForTest();
    defer notes.clear();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // 工具直接用 testing.allocator（REPL 传的是进程级分配器，不是 arena）。
    const p1 = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"text\":\"决定：用 WAL 模式\"}", .{});
    const r1 = try execute(alloc, p1, undefined);
    defer alloc.free(@constCast(r1.output));
    const p2 = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"action\":\"read\"}", .{});
    const r2 = try execute(alloc, p2, undefined);
    defer alloc.free(@constCast(r2.output));
    try std.testing.expect(std.mem.indexOf(u8, r2.output, "WAL") != null);
}
