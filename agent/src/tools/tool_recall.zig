/// ToolRecall — the model reads back the FULL output of an earlier tool call
/// in this session（2026-11-27 记忆修复批次 #14）。
///
/// 短期记忆的根因是"压缩是原地改写、原文没有取回通道"：工具输出进历史时
/// 截到 16 KiB，压缩后 >1 KiB 的瘦到 512 B、更早的折成 256 B 的头；被折掉
/// 之后模型只能重跑命令。而操作日志（checkpoint/op_log.zig）本来就整份保留
/// 每次工具输出到会话结束——/history 只列工具名、/last 只留最近 8 条各 8 KiB
/// 且模型读不到。这个工具就是那条缺的通道：按编号取回、按字节分页。
///
/// 数据源是 REPL 的操作日志（会话级内存）：重启后不可用，子代理不共享
/// （subagent.zig 的 deny 清单里）——标记文案写的是"重新调用工具"的地方照旧。
/// 只读、可并发：日志只在回合之间由主线程追加（finishToolCall），工具批次
/// 进行中没有写入方。
const std = @import("std");
const registry = @import("registry.zig");
const op_log = @import("../checkpoint/op_log.zig");
const time_mod = @import("../util/time.zig");

pub const DESCRIPTION = "Recall the FULL output of an earlier tool call in this session. History keeps only a truncated copy (16 KiB on entry, about 512 B after compaction), but the full text stays available here until the session ends. Call with list=true (or no arguments) to list recent tool calls, then read one by id (stable across turns — preferred) or by n (POSITIONAL: 1 = most recent; numbers shift as new calls arrive, so an n from an older list may point elsewhere). Page long outputs with offset/limit. Use it instead of re-running a command or re-reading a file when you only need to see an earlier output again.";
pub const SCHEMA =
    \\{"type":"object","properties":{"list":{"type":"boolean","description":"true: list the most recent tool calls, newest first (id/n/offset/limit ignored)"},"id":{"type":"string","description":"Stable handle of the call to read (the id column of the list) — preferred over n; does not shift as new calls arrive"},"n":{"type":"integer","description":"Which call to read, newest first: 1 = most recent. POSITIONAL: numbers shift as new calls arrive"},"offset":{"type":"integer","description":"Byte offset into the stored output (default 0)"},"limit":{"type":"integer","description":"Max bytes to return per call (default 12000, max 15000, min 256)"}}}
;

/// 单次返回的字节上限。加头行和续读标记后必须落在 HISTORY_OUTPUT_CAP（16 KiB）
/// 之下——否则这次取回本身又会被截一道。
const DEFAULT_LIMIT: usize = 12_000;
const MAX_LIMIT: usize = 15_000;
/// 下限（修复批 B9）：limit ≤ 0 此前被夹成 1，多字节正文上回退成空页、
/// 续读 offset 与当前相等，照提示做会原地打转。
const MIN_LIMIT: usize = 256;
const LIST_ROWS: usize = 20;

pub fn execute(opaque_ctx: ?*anyopaque, alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const log: *op_log.OperationLog = @ptrCast(@alignCast(opaque_ctx orelse return error.NoContext));
    const total = log.recallableCount();
    // getBool/getStringField 不带 union 标签守卫（registry 既有口径）：非对象
    // 入参按"没写"处理。
    const want_list = input == .object and (registry.getBool(input, "list") orelse false);
    const id_field = if (input == .object) registry.getStringField(input, "id") else null;
    const n_field = registry.getIntField(input, "n");
    if (want_list or (id_field == null and n_field == null)) return listCalls(alloc, log, total);

    // id 是稳定句柄（修复批 B9：n 从最新往前数，其它工具一入库编号就整体
    // 后移，跨回合按 n 续读可能静默读到别的输出）。
    const rec = if (id_field) |id|
        log.recallableByHandle(id) orelse
            return fail(try std.fmt.allocPrint(alloc, "ToolRecall: no tool call with id \"{s}\" in this session — call list=true to see the current ids.", .{id}))
    else
        log.recallableAt(@intCast(@max(n_field.?, 1))) orelse
            return fail(try std.fmt.allocPrint(alloc, "ToolRecall: no tool call #{d} — this session has {d} recallable call(s).", .{ @max(n_field.?, 1), total }));

    const body = rec.output;
    var start: usize = @intCast(@max(registry.getIntField(input, "offset") orelse 0, 0));
    var limit: usize = @intCast(@max(registry.getIntField(input, "limit") orelse @as(i64, @intCast(DEFAULT_LIMIT)), @as(i64, @intCast(MIN_LIMIT))));
    limit = @min(limit, MAX_LIMIT);
    if (start > body.len) start = body.len;
    var end = @min(start + limit, body.len);
    // 两个切口都回退到 UTF-8 边界——mid-rune 切断会毒化后续请求（B9：
    // 起点此前不回退，模型自估 offset 读中文输出时页首带孤立续字节）。
    while (end > start and end < body.len and (body[end] & 0xC0) == 0x80) end -= 1;
    while (start > 0 and start < body.len and (body[start] & 0xC0) == 0x80) start -= 1;

    const remaining = body.len - end;
    const body_text: []const u8 = if (body.len == 0)
        "(that call produced no output)"
    else if (start == body.len)
        "(offset is past the end of this output — it has {d} bytes total)"
    else
        body[start..end];
    const more: []const u8 = if (remaining > 0)
        try std.fmt.allocPrint(alloc, "\n[… more: {d} bytes — pass offset={d}]\n", .{ remaining, end })
    else
        "";
    defer if (more.len > 0) alloc.free(more);
    // 头行带句柄：模型下一页直接用它，不依赖会漂移的编号。句柄取自日志
    // 自己的 op_id（每条记录唯一）——不是 provider 的 tool_use_id（复审
    // I-1：Ollama 每个回合都从 ot_0 重新编号，拿它当稳定句柄会静默取错）。
    var hbuf: [op_log.OperationLog.RECALL_ID_HEX]u8 = undefined;
    return .{ .output = try std.fmt.allocPrint(alloc, "[ToolRecall id={s} · {s} · bytes {d}–{d} of {d}]\n{s}{s}", .{
        op_log.OperationLog.recallHandle(rec, &hbuf), rec.tool_name, start, end, body.len, body_text, more,
    }) };
}

fn listCalls(alloc: std.mem.Allocator, log: *op_log.OperationLog, total: usize) !registry.ToolResult {
    if (total == 0) return .{ .output = try alloc.dupe(u8, "No tool calls recorded in this session yet.") };
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.print("Tool calls in this session, newest first (read one with id=<handle> — the n column is POSITIONAL and shifts as new calls arrive):\n", .{});
    var n: usize = 1;
    while (n <= @min(total, LIST_ROWS)) : (n += 1) {
        const rec = log.recallableAt(n).?;
        const dt = time_mod.localDateTime(rec.timestamp);
        var hbuf: [op_log.OperationLog.RECALL_ID_HEX]u8 = undefined;
        try aw.writer.print(" {d}. {s} · {d} B · {d:0>2}:{d:0>2} · id {s}\n", .{ n, rec.tool_name, rec.output.len, dt.hour, dt.minute, op_log.OperationLog.recallHandle(rec, &hbuf) });
    }
    if (total > LIST_ROWS) try aw.writer.print(" … {d} more\n", .{total - LIST_ROWS});
    var list = aw.toArrayList();
    return .{ .output = try list.toOwnedSlice(alloc) };
}

fn fail(text: []const u8) !registry.ToolResult {
    return .{ .output = text, .is_error = true };
}

test "ToolRecall: list, read by n, page with offset, reject unknown n" {
    const alloc = std.testing.allocator;
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    // 三次调用 + 一条不可取回的普通记录（LLMResponse）。
    _ = try log.record("LLMResponse", "q", "response", null, false, 0, "");
    const big = try alloc.alloc(u8, 50_000);
    defer alloc.free(big);
    @memset(big, 'a');
    @memcpy(big[0..5], "START");
    @memcpy(big[49_995..50_000], "END!!");
    _ = try log.recordTool("Bash", big, null, false, 3, "turn one", "call_1");
    _ = try log.recordTool("Grep", "hit: 1 match", null, false, 4, "turn one", "call_2");
    // 含多字节字符且超过单页上限（"中a中" = 7 B × 2000 = 14000 B）：12000 B
    // 的默认切口落在"中"的后两个字节上，要回退两步才到 UTF-8 边界。
    const unit = "中a中";
    const cjk_body = try alloc.alloc(u8, unit.len * 2000);
    defer alloc.free(cjk_body);
    for (0..2000) |k| @memcpy(cjk_body[k * unit.len ..][0..unit.len], unit);
    _ = try log.recordTool("FileRead", cjk_body, null, false, 5, "turn two", "call_3");
    try std.testing.expectEqual(@as(usize, 3), log.recallableCount());

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const call = struct {
        fn run(a: std.mem.Allocator, ar: std.mem.Allocator, l: *op_log.OperationLog, json: []const u8) !registry.ToolResult {
            _ = a;
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, json, .{});
            // 工具输出也用 arena：整份在测试结束时一次回收。
            return execute(@ptrCast(l), ar, parsed, undefined);
        }
    }.run;
    const a = arena.allocator();

    // 从列表输出里取第 n 行的句柄（"· id <12 hex>"）。
    const handleOf = struct {
        fn f(out: []const u8, row: []const u8) ?[]const u8 {
            const at = std.mem.indexOf(u8, out, row) orelse return null;
            const id_at = std.mem.indexOfPos(u8, out, at, " · id ") orelse return null;
            const b0 = id_at + " · id ".len;
            var b1 = b0;
            while (b1 < out.len and out[b1] != '\n') b1 += 1;
            return out[b0..b1];
        }
    }.f;

    // 无参 = 列表：最新在前，普通记录不出现；每行带句柄（日志自己的 op_id）。
    var r = try call(alloc, a, &log, "{}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "newest first") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, " 1. FileRead · 14000 B") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, " 2. Grep · 12 B") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, " 3. Bash · 50000 B") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "LLMResponse") == null);
    const h_grep = handleOf(r.output, " 2. Grep").?;
    const h_bash = handleOf(r.output, " 3. Bash").?;
    try std.testing.expectEqual(op_log.OperationLog.RECALL_ID_HEX, h_bash.len);
    try std.testing.expect(!std.mem.eql(u8, h_bash, h_grep));

    // 按句柄取：跨回合不漂移；句柄优先于 n。
    r = try call(alloc, a, &log, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{h_bash}));
    try std.testing.expect(std.mem.startsWith(u8, r.output, "[ToolRecall id="));
    try std.testing.expect(std.mem.indexOf(u8, r.output, " · Bash · bytes 0–12000 of 50000]\nSTART") != null);
    r = try call(alloc, a, &log, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"n\":2}}", .{h_bash}));
    try std.testing.expect(std.mem.indexOf(u8, r.output, " · Bash ·") != null);
    r = try call(alloc, a, &log, "{\"id\":\"call_nope\"}");
    try std.testing.expect(r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "no tool call with id") != null);

    // 第 2 近：短输出整份返回；头行里的句柄与列表一致。
    r = try call(alloc, a, &log, "{\"n\":2}");
    const head = try std.fmt.allocPrint(a, "[ToolRecall id={s} · Grep · bytes 0–12 of 12]", .{h_grep});
    try std.testing.expect(std.mem.startsWith(u8, r.output, head));
    try std.testing.expect(std.mem.indexOf(u8, r.output, "hit: 1 match") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "more") == null);

    // 大输出：首页 + 续读标记，取到末页看到结尾；全程不超历史帽。
    r = try call(alloc, a, &log, "{\"n\":3}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, " · Bash · bytes 0–12000 of 50000]\nSTART") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "pass offset=12000]") != null);
    try std.testing.expect(r.output.len <= registry.HISTORY_OUTPUT_CAP);
    r = try call(alloc, a, &log, "{\"n\":3,\"offset\":12000,\"limit\":15000}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, " · Bash · bytes 12000–27000 of 50000]") != null);
    r = try call(alloc, a, &log, "{\"n\":3,\"offset\":40000}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "bytes 40000–50000 of 50000") != null);
    try std.testing.expect(std.mem.endsWith(u8, r.output, "END!!"));
    // offset 越过末尾：有解释，不是空页（B9）。
    r = try call(alloc, a, &log, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"offset\":999}}", .{h_grep}));
    try std.testing.expect(std.mem.indexOf(u8, r.output, "past the end") != null);
    // limit ≤ 0 不再被夹成 1（B9）：下限 256。
    r = try call(alloc, a, &log, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"limit\":0}}", .{h_grep}));
    try std.testing.expect(std.mem.indexOf(u8, r.output, "hit: 1 match") != null);

    // 多字节：12000 字节的切口回退到 UTF-8 边界，返回的那一页是合法 UTF-8。
    r = try call(alloc, a, &log, "{\"n\":1}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "bytes 0–11998 of 14000") != null);
    const page_start = (std.mem.indexOf(u8, r.output, "]\n") orelse return error.TestUnexpectedResult) + 2;
    const page_end = std.mem.indexOfPos(u8, r.output, page_start, "\n[… more") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 11998), page_end - page_start);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r.output[page_start..page_end]));

    // 越界编号是错误；空输出有说明。
    r = try call(alloc, a, &log, "{\"n\":9}");
    try std.testing.expect(r.is_error);
    _ = try log.recordTool("Bash", "", null, false, 0, "", "");
    r = try call(alloc, a, &log, "{\"n\":1}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "(that call produced no output)") != null);
    r = try call(alloc, a, &log, "{\"list\":true,\"n\":1}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, " 1. Bash · 0 B") != null);

    // ToolRecall 自己不进可取回清单（pty S28 实测：否则 n=1 永远指向上一次取回的结果）。
    _ = try log.recordTool("ToolRecall", "[ToolRecall call_1 · Bash · bytes 0–10 of 10]\n…", null, false, 0, "", "call_x");
    try std.testing.expectEqual(@as(usize, 4), log.recallableCount());
    r = try call(alloc, a, &log, "{\"list\":true}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "ToolRecall ·") == null);
    // n=1 仍是那次空输出的 Bash，而不是刚才的取回。
    r = try call(alloc, a, &log, "{\"n\":1}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "(that call produced no output)") != null);
}

test "ToolRecall does not leak the formatted output (2026-11-27 C1)" {
    // REPL 传给工具的是进程级 smp_allocator（不是 arena）——初版
    // ok(alloc, allocPrint(...)) 先格式化一份再 dupe 一份，前者永不释放，
    // 每翻一页漏 ~15 KB。std.testing.allocator 的泄漏检测器看得见。
    const alloc = std.testing.allocator;
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const big = try alloc.alloc(u8, 3000);
    defer alloc.free(big);
    @memset(big, 'x');
    _ = try log.recordTool("Bash", big, null, false, 0, "", "call_leak");
    // 带续读标记的分页路径（more 标记是一份独立分配）也要走一遍。
    const big2 = try alloc.alloc(u8, 20_000);
    defer alloc.free(big2);
    @memset(big2, 'y');
    _ = try log.recordTool("Bash", big2, null, false, 0, "", "call_leak2");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // 工具直接用 testing.allocator（REPL 传的是进程级分配器，不是 arena）。
    const p1 = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"n\":2}", .{});
    const r1 = try execute(@ptrCast(&log), alloc, p1, undefined);
    defer alloc.free(@constCast(r1.output));
    const r2 = try execute(@ptrCast(&log), alloc, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"list\":true}", .{}), undefined);
    defer alloc.free(@constCast(r2.output));
    // 超过单页上限：返回体带 "[… more" 续读标记（一份独立的 allocPrint）。
    const r3 = try execute(@ptrCast(&log), alloc, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"n\":1}", .{}), undefined);
    defer alloc.free(@constCast(r3.output));
    try std.testing.expect(std.mem.indexOf(u8, r3.output, "[… more") != null);
    // 两条错误返回（越界编号 / 无效句柄）也各走一次。
    const r4 = try execute(@ptrCast(&log), alloc, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"n\":99}", .{}), undefined);
    defer alloc.free(@constCast(r4.output));
    const r5 = try execute(@ptrCast(&log), alloc, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"id\":\"nope\"}", .{}), undefined);
    defer alloc.free(@constCast(r5.output));
    try std.testing.expect(r4.is_error and r5.is_error);
}

test "ToolRecall handles are log-owned: identical provider ids still resolve to their own call (复审 I-1)" {
    // Ollama 后端每个回合都把工具调用编号成 ot_0、ot_1…（单次响应内的下标），
    // 所以跨回合 provider 的 tool_use_id 会重复。句柄取自日志自己的 op_id：
    // 两次 provider id 相同的调用必须各有各的句柄、各取各的输出。
    const alloc = std.testing.allocator;
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    _ = try log.recordTool("Bash", "FIRST-TURN-OUTPUT", null, false, 0, "turn one", "ot_0");
    _ = try log.recordTool("Grep", "SECOND-TURN-OUTPUT", null, false, 0, "turn two", "ot_0");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const call = struct {
        fn run(l: *op_log.OperationLog, ar: std.mem.Allocator, json: []const u8) !registry.ToolResult {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ar, json, .{});
            return execute(@ptrCast(l), ar, parsed, undefined);
        }
    }.run;
    const r = try call(&log, a, "{\"list\":true}");
    const id_tag = " · id ";
    const first_id = std.mem.indexOf(u8, r.output, id_tag).? + id_tag.len;
    const second_id = std.mem.indexOfPos(u8, r.output, first_id, id_tag).? + id_tag.len;
    const h_second = r.output[first_id .. first_id + op_log.OperationLog.RECALL_ID_HEX];
    const h_first = r.output[second_id .. second_id + op_log.OperationLog.RECALL_ID_HEX];
    try std.testing.expect(!std.mem.eql(u8, h_first, h_second));
    // 两次调用的 provider id 相同——按句柄取必须各归各。
    const r1 = try call(&log, a, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{h_first}));
    try std.testing.expect(std.mem.indexOf(u8, r1.output, "FIRST-TURN-OUTPUT") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.output, "SECOND-TURN-OUTPUT") == null);
    const r2 = try call(&log, a, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\"}}", .{h_second}));
    try std.testing.expect(std.mem.indexOf(u8, r2.output, "SECOND-TURN-OUTPUT") != null);
    // provider 的 id 不是句柄：按它取报错，而不是静默取到其中一次。
    const r3 = try call(&log, a, "{\"id\":\"ot_0\"}");
    try std.testing.expect(r3.is_error);
    // 长度不对的句柄直接拒绝。
    const r4 = try call(&log, a, "{\"id\":\"abc\"}");
    try std.testing.expect(r4.is_error);
}

test "ToolRecall pages back to a UTF-8 boundary at the START offset too (B9)" {
    // 正文 = "中a中" × 3000：中=0..2(e4 b8 ad)、a=3(61)、中=4..6，每 7 字节
    // 一轮。offset=5 落在第二个"中"的中间 → 页首回退到字节 4（最近的前导
    // 字节）。从字节 4 起的正文是"中"+"a"+"中"+"中"+"a"…——所以页首应是
    // 中 a 中 中 a（e4 b8 ad 61 e4 b8 ad e4 b8 ad 61）。修复前起点不回退，
    // 页首带两个孤立续字节（三个后端都会把它洗成 U+FFFD，页首乱码）。
    const alloc = std.testing.allocator;
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const unit = "中a中";
    const body = try alloc.alloc(u8, unit.len * 3000);
    defer alloc.free(body);
    for (0..3000) |k| @memcpy(body[k * unit.len ..][0..unit.len], unit);
    _ = try log.recordTool("FileRead", body, null, false, 0, "", "call_u8");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // 句柄从列表里读（provider 的 tool_use_id 不是句柄，见上一条测试）。
    const listed = try execute(@ptrCast(&log), a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"list\":true}", .{}), undefined);
    const id_at = std.mem.indexOf(u8, listed.output, " · id ").? + " · id ".len;
    const handle = listed.output[id_at .. id_at + op_log.OperationLog.RECALL_ID_HEX];
    const call = struct {
        fn run(l: *op_log.OperationLog, ar: std.mem.Allocator, json: []const u8) !registry.ToolResult {
            return execute(@ptrCast(l), ar, try std.json.parseFromSliceLeaky(std.json.Value, ar, json, .{}), undefined);
        }
    }.run;

    const r = try call(&log, a, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"offset\":5,\"limit\":600}}", .{handle}));
    const ps = (std.mem.indexOf(u8, r.output, "]\n") orelse return error.TestUnexpectedResult) + 2;
    const pe = std.mem.indexOfPos(u8, r.output, ps, "\n[… more") orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, r.output, "bytes 4–") != null);
    // 与原正文从字节 4 起逐字节一致——没有孤立续字节、没有错位。
    try std.testing.expectEqualSlices(u8, body[4 .. 4 + 32], r.output[ps .. ps + 32]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(r.output[ps..pe]));

    // 对照：offset=7 本来就在字符边界上，页首就是"中a中"。
    const r2 = try call(&log, a, try std.fmt.allocPrint(a, "{{\"id\":\"{s}\",\"offset\":7,\"limit\":600}}", .{handle}));
    try std.testing.expect(std.mem.indexOf(u8, r2.output, "bytes 7–") != null);
    const ps2 = (std.mem.indexOf(u8, r2.output, "]\n") orelse return error.TestUnexpectedResult) + 2;
    try std.testing.expectEqualSlices(u8, body[7 .. 7 + 21], r2.output[ps2 .. ps2 + 21]);
    // 反向验证：字节 5、6 是续字节——若起点不回退，页首就是它们。
    try std.testing.expect((body[5] & 0xC0) == 0x80 and (body[6] & 0xC0) == 0x80);
}
