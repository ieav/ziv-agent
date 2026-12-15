/// Tool-phase machinery (P1 extraction from repl.zig — pure move):
/// PreparedCall/LastTools, full-body output display, finishToolCall,
/// colorized code-diff preview. Executed by the turn loop ToolJob.
const std = @import("std");
const registry = @import("../tools/registry.zig");
const op_log = @import("../checkpoint/op_log.zig");
const llm = @import("../llm/mod.zig");
const lineinput = @import("../util/lineinput.zig");
const logger = @import("../util/log.zig");
const util_time = @import("../util/time.zig");
const diff_util = @import("../util/diff.zig");
const ts = @import("../util/treesitter.zig");
const highlight = @import("../util/highlight.zig");
const orchestration_mod = @import("../tools/orchestration.zig");
const allocator = std.heap.smp_allocator;

const DIFF_MAX_LINES: usize = 1000;
const DIFF_MAX_COLS: usize = 110;
const DIFF_MAX_DIFFABLE_LINES: usize = 800;

pub fn isFileModifyingTool(tool_name: []const u8) bool {
    // F3: one source of truth in the registry (the fold policy shares it).
    return registry.isFileModifyingToolName(tool_name);
}

/// Execute a single tool call and record result.
/// A tool_use that passed the permission gate in phase 1 and is queued for
/// execution (possibly in parallel) in phase 2.
pub const PreparedCall = struct {
    call: orchestration_mod.ToolCall,
    snap_id: ?[16]u8,
    /// File bytes captured BEFORE a write-style tool runs — the diff
    /// preview is rendered after execution, when it's too late to read.
    old_content: ?[]u8 = null,
    /// Prior content exists but can't be shown (oversized / unreadable) —
    /// skip the preview rather than mislabel the overwrite as a new file.
    old_unavailable: bool = false,
    /// 改文件的调用备份时用的路径（借用 input DOM；给「报错后文件有没有
    /// 真的变过」的比对用）。
    snap_path: ?[]const u8 = null,
    /// 这次调用报错之后文件与快照里一模一样（什么都没改）：不记成回滚点。
    /// 调用方在 finishToolCall 之前置位（它拿得到 file_history 与 io）。
    file_unchanged: bool = false,
};

/// Ring of recent tool outputs backing /last (③, 2026-11-06): the
/// transcript shows a one-line preview by design; this answers "它刚才
/// 到底输出了什么" without re-running anything. 8 slots × 8 KiB.
pub const LastTools = struct {
    pub const N: usize = 8;
    pub const CAP: usize = 8 * 1024;
    var buf: [N * CAP]u8 = undefined;
    var lens: [N]usize = @splat(0);
    var names: [N][32]u8 = undefined;
    var name_lens: [N]usize = @splat(0);
    var head: usize = 0; // next write slot; newest lives at (head+N-1)%N
    var count: usize = 0;
    /// 该槽的输出在转录里被 key 档藏起来过、且还没被 Ctrl+O 的回溯展开
    /// 补打过（2026-12-09 一期）。新写入覆盖时清零；展开后清零。
    var hidden: [N]bool = @splat(false);

    pub fn push(name: []const u8, output: []const u8) void {
        const i = head;
        hidden[i] = false;
        lens[i] = @min(output.len, CAP);
        @memcpy(buf[i * CAP .. i * CAP + lens[i]], output[0..lens[i]]);
        const nl = @min(name.len, names[i].len);
        @memcpy(names[i][0..nl], name[0..nl]);
        name_lens[i] = nl;
        head = (head + 1) % N;
        count = @min(count + 1, N);
    }

    /// n=1 → newest. Null when nothing recorded / out of range.
    pub fn get(n: usize) ?struct { name: []const u8, output: []const u8 } {
        if (n == 0 or n > count) return null;
        const i = (head + N - n) % N;
        return .{ .name = names[i][0..name_lens[i]], .output = buf[i * CAP .. i * CAP + lens[i]] };
    }

    /// key 档把一个工具体藏成「N 行已隐藏」之后调用（紧随 push）——给
    /// Ctrl+O 离开 key 档时的回溯展开记账。没 push 过就是 no-op（单测
    /// 直接调 printToolBody 的情形）。
    pub fn markHidden() void {
        if (count == 0) return;
        hidden[(head + N - 1) % N] = true;
    }

    pub const HiddenRef = struct { n: usize, name: []const u8, output: []const u8 };

    /// 尚未展开的被藏输出，新→旧，最多填满 buf。`n` 是 /last 的序号。
    pub fn hiddenRefs(buf_out: []HiddenRef) []HiddenRef {
        var k: usize = 0;
        var n: usize = 1;
        while (n <= count and k < buf_out.len) : (n += 1) {
            const i = (head + N - n) % N;
            if (!hidden[i]) continue;
            buf_out[k] = .{
                .n = n,
                .name = names[i][0..name_lens[i]],
                .output = buf[i * CAP .. i * CAP + lens[i]],
            };
            k += 1;
        }
        return buf_out[0..k];
    }

    pub fn clearHidden() void {
        @memset(&hidden, false);
    }

    /// 只清掉交出去展开过的那几条（2026-12-10 审查 F1）：一次最多补打
    /// EXPAND_HIDDEN_MAX 条，被藏的更多时其余几条仍留着标记，下次离开
    /// key 档还能轮到——clearHidden 会把它们一起抹掉。
    pub fn clearHiddenRefs(refs: []const HiddenRef) void {
        for (refs) |r| {
            if (r.n == 0 or r.n > count) continue;
            hidden[(head + N - r.n) % N] = false;
        }
    }
};

/// Full tool output into the transcript, 2-space indented, one line per
/// print (line-atomic above the live region via RegionWriter; markdown-
/// table rows still align). Bounded: past 50 lines or LastTools.CAP
/// bytes a dim tail marker points at /last — the ring keeps its full
/// 8 KiB regardless of what the transcript showed. The byte cut backs
/// off to a UTF-8 boundary so a mid-汉字 slice can't mojibake.
/// P3c Ctrl+O 工具输出显示档（2026-12-09 两态升三态，用户诉求"关=只看
/// 关键链路"）：full=今日行为（≤50 行 + 8 KiB，超出截断标记）；brief=
/// 前 3 行 + 折叠标记（原两态的"简要"）；key=关键链路——工具体 0 行
/// （仅 ≤3 行的状态类小输出放行），只留工具头/耗时行。三态也管
/// printToolCallPreview（key 档长参数收成单行摘要）与 diff 预览（key
/// 档不展开）。只影响后续输出——已打印内容终端无法回溯**折叠**；反方向
/// 可以：离开 key 档时 repl 把 key 档期间藏起来的最近几条按新档补打
/// （LastTools.markHidden / hiddenRefs 记账）。持久化在
/// settings 的 tool_output_display（config.zig），Ctrl+O 切档即写盘。
/// Atomic、relaxed 即可：UI 线程写、工具线程池读，只需无撕裂，无需
/// 顺序保证（2026-11-07 审查 B 项加固）。
pub const DisplayLevel = enum(u8) { full = 0, brief = 1, key = 2 };

pub var tool_display = std.atomic.Value(u8).init(@backingInt(DisplayLevel.key));

pub fn displayLevel() DisplayLevel {
    return @fromBackingInt(@intCast(tool_display.load(.monotonic)));
}

/// settings 字符串 → 档位（config.zig 解析与 repl 应用共用一份口径；
/// 非法值回落 key，与字段默认一致）。
pub fn displayLevelFromSetting(s: []const u8) DisplayLevel {
    if (std.mem.eql(u8, s, "full")) return .full;
    if (std.mem.eql(u8, s, "brief")) return .brief;
    return .key;
}

pub fn displayLevelName(l: DisplayLevel) []const u8 {
    return switch (l) {
        .full => "full",
        .brief => "brief",
        .key => "key",
    };
}

/// FileRead's output is source code — its language decides highlighting.
/// Every other tool's body stays plain (dim); null lang = same.
pub fn langForToolInput(tool_name: []const u8, input: ?std.json.Value) ?ts.Lang {
    // ALL of FileRead's aliases — the model may call Read/cat and the
    // first version matched only "FileRead" (alias calls lost highlighting).
    if (!std.mem.eql(u8, tool_name, "FileRead") and
        !std.mem.eql(u8, tool_name, "Read") and
        !std.mem.eql(u8, tool_name, "cat")) return null;
    const inp = input orelse return null;
    const path = registry.getStringField(inp, "path") orelse return null;
    return ts.langForPath(path);
}

pub fn printToolBody(w: *std.Io.Writer, raw: []const u8, lang: ?ts.Lang) void {
    const max_lines: usize = 50;
    const total = std.mem.count(u8, raw, "\n") + @intFromBool(raw.len > 0 and raw[raw.len - 1] != '\n');
    if (displayLevel() == .key) {
        // Key mode (2026-12-09): body suppressed — the ⏺ header + elapsed
        // row above IS the key link. Status-class outputs (≤3 lines: edit
        // confirmations, one-line query results) still pass through; hiding
        // those hides signal and saves nothing. Larger bodies get one dim
        // marker so the suppression itself is visible.
        if (total <= 3) {
            var it = std.mem.splitScalar(u8, raw, '\n');
            std.Io.Writer.writeAll(w, "\x1b[2m") catch {};
            var n: usize = 0;
            while (it.next()) |ln| {
                if (n >= 3) break;
                var tb: [4096]u8 = undefined;
                const line = std.mem.print(&tb, "  {s}\n", .{std.mem.trimEnd(u8, ln, " \t\r")}) catch "  …(单行超 4KiB)\n";
                std.Io.Writer.writeAll(w, line) catch {};
                n += 1;
            }
            std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
            return;
        }
        std.Io.Writer.print(w, "  \x1b[2m… {d} 行已隐藏（Ctrl+O 切档即展开最近几条 · /last 查全文）\x1b[0m\n", .{total}) catch {};
        LastTools.markHidden();
        return;
    }
    if (displayLevel() == .brief) {
        // Brief mode: first 3 lines + fold marker (long single lines fold
        // by bytes instead).
        var it = std.mem.splitScalar(u8, raw[0..@min(raw.len, LastTools.CAP)], '\n');
        var n: usize = 0;
        std.Io.Writer.writeAll(w, "\x1b[2m") catch {};
        while (it.next()) |ln| {
            if (n >= 3) break;
            var tb: [4096]u8 = undefined;
            const line = std.mem.print(&tb, "  {s}\n", .{std.mem.trimEnd(u8, ln, " \t\r")}) catch "  …(单行超 4KiB)\n";
            std.Io.Writer.writeAll(w, line) catch {};
            n += 1;
        }
        if (total > 3) {
            std.Io.Writer.print(w, "  \x1b[2m… +{d} 行（Ctrl+O 展开 · /last 查全文）\x1b[0m\n", .{total - 3}) catch {};
        }
        std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
        return;
    }
    var cut = @min(raw.len, LastTools.CAP);
    while (cut > 0 and cut < raw.len and (raw[cut] & 0xC0) == 0x80) cut -= 1;
    var rest: []const u8 = raw[0..cut];
    var shown: usize = 0;
    // P3c 配色：工具体是参照物不是主信息——暗灰呈现，视线自然落在
    // 白色助手文本与青色工具调用头上。例外：FileRead 的源码在 TTY
    // 上按 token 语法高亮（One Dark）——代码可读性优先于"暗参照物"，
    // 高亮行不叠 dim（truecolor 会被 dim 压暗）；非 TTY/NO_COLOR 走
    // 原暗灰路径，管道字节不变。
    const hl = lang != null and highlight.enabled();
    if (!hl) std.Io.Writer.writeAll(w, "\x1b[2m") catch {};
    while (rest.len > 0 and shown < max_lines) : (shown += 1) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const line_txt = std.mem.trimEnd(u8, rest[0..nl], " \t\r");
        if (hl) {
            const colored = highlight.line(allocator, line_txt, lang) catch line_txt;
            defer if (colored.ptr != line_txt.ptr) allocator.free(colored);
            std.Io.Writer.print(w, "  {s}\n", .{colored}) catch {};
        } else {
            std.Io.Writer.print(w, "  {s}\n", .{line_txt}) catch {};
        }
        rest = if (nl < rest.len) rest[nl + 1 ..] else "";
    }
    if (!hl) std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
    // Byte-cap truncation (one huge line) shows no line-count difference —
    // `cut < raw.len` catches it (review ② 2026-11-06: an 8 KiB slice of a
    // 10 KiB single line printed unmarked).
    if (shown < total or cut < raw.len) {
        std.Io.Writer.print(w, "  \x1b[2m…已截断（显示 {d}/{d} 行）· /last 查全文\x1b[0m\n", .{ shown, total }) catch {};
    }
}

test "printToolBody: verbatim body, cap marker, empty" {
    // 档位是进程级原子——测试必须显式设档，不能依赖默认值（另一测试
    // 可能已把它切走）。
    tool_display.store(@backingInt(DisplayLevel.full), .monotonic);
    defer tool_display.store(@backingInt(DisplayLevel.key), .monotonic);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    printToolBody(&aw.writer, "one\ntwo\n", null);
    try std.testing.expectEqualStrings("\x1b[2m  one\n  two\n\x1b[0m", aw.written());
    // 55 lines: 50 shown + cap marker naming the true total.
    var buf: [300]u8 = undefined;
    var f = std.Io.Writer.fixed(&buf);
    var i: usize = 0;
    while (i < 55) : (i += 1) std.Io.Writer.print(&f, "l{d}\n", .{i}) catch unreachable;
    aw.clearRetainingCapacity();
    printToolBody(&aw.writer, f.buffered(), null);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "  l49\n") != null); // 50th line shown
    try std.testing.expect(std.mem.indexOf(u8, out, "  l50\n") == null); // 51st not
    try std.testing.expect(std.mem.indexOf(u8, out, "显示 50/55 行") != null);
    // Empty output: no body, no marker.
    aw.clearRetainingCapacity();
    printToolBody(&aw.writer, "", null);
    // Empty: just the style wrap pair, no rows.
    try std.testing.expectEqualStrings("\x1b[2m\x1b[0m", aw.written());
}

test "printToolBody: brief 3-line fold; key hides body but passes status-class output" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    var buf: [120]u8 = undefined;
    var f = std.Io.Writer.fixed(&buf);
    var i: usize = 0;
    while (i < 6) : (i += 1) std.Io.Writer.print(&f, "l{d}\n", .{i}) catch unreachable;

    tool_display.store(@backingInt(DisplayLevel.brief), .monotonic);
    printToolBody(&aw.writer, f.buffered(), null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "  l0\n") != null); // 3 lines shown
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "  l3\n") == null); // 4th not
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "+3 行") != null); // 6 - 3 fold marker

    // key: 6 行的输出只剩隐藏标记。
    tool_display.store(@backingInt(DisplayLevel.key), .monotonic);
    aw.clearRetainingCapacity();
    printToolBody(&aw.writer, f.buffered(), null);
    const hidden = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, hidden, "  l0\n") == null);
    try std.testing.expect(std.mem.indexOf(u8, hidden, "6 行已隐藏") != null);

    // key: ≤3 行的状态类输出照常显示（"OK"、单行结果——藏它们只是藏信号）。
    aw.clearRetainingCapacity();
    printToolBody(&aw.writer, "Edited src/a.zig\n", null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "Edited src/a.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "已隐藏") == null);
}

test "LastTools: ring order and wrap" {
    LastTools.head = 0;
    LastTools.count = 0;
    LastTools.clearHidden();
    LastTools.push("bash", "out-1");
    LastTools.push("read", "out-2");
    try std.testing.expectEqualStrings("out-2", LastTools.get(1).?.output);
    try std.testing.expectEqualStrings("out-1", LastTools.get(2).?.output);
    try std.testing.expect(LastTools.get(3) == null);
    for (0..10) |_| LastTools.push("t", "x");
    try std.testing.expectEqual(@as(usize, LastTools.N), LastTools.count);
    try std.testing.expectEqualStrings("x", LastTools.get(1).?.output);
    try std.testing.expect(LastTools.get(LastTools.N + 1) == null);
}

/// Phase 2 tail: print the outcome, truncate oversized output, record in the
/// operation log, append the tool_result block. Returns true on tool error.
pub fn finishToolCall(
    p: PreparedCall,
    result: registry.ToolResult,
    alloc: std.mem.Allocator,
    log: *op_log.OperationLog,
    result_blocks: *std.ArrayList(llm.ContentBlock),
    w: *std.Io.Writer,
    ow: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    /// 对话长度按**工具结果入史之后**算（调用方传 len + 1）：/rewind 截到这个
    /// 长度时，这一批的 [assistant(tool_use), user(tool_result)] 留在历史里、
    /// 与「文件停在这一批之后」一致。此前传入史之前的长度，截断后
    /// repairToolPairing 把这一批的 tool_use 也修掉——文件改了、对话却退回
    /// 改之前（2026-12-15）。
    history_len: usize,
    elapsed_ms: i64,
    turn_label: []const u8,
) !bool {
    // Wall time from batch dispatch — for a parallel batch this includes
    // queue wait and overlaps siblings; per-tool exclusive time would
    // need per-future t0 plumbing the pool doesn't expose.
    logger.info("Tool execute: {s} ({d}ms)", .{ p.call.tool_name, elapsed_ms });

    // Tool phase: the region is already up (turn-scoped) — just swap the
    // STATUS text; the input row never flickers between phases anymore.
    lineinput.regionStatus(w, "⚙ 执行工具 · Esc 中断");

    // Colorized code-change preview (TUI-only, shown only on success).
    // Tool output itself stays compact — it feeds LLM history; the diff
    // never does. Render failures must not break tool flow. `ow` keeps
    // every diff line above the live region. key 档不展开——头行的
    // [FileEdit · 耗时] 就是该次编辑的关键链路（2026-12-09 三态）。
    if (!result.is_error and isFileModifyingTool(p.call.tool_name) and !p.old_unavailable and displayLevel() != .key) {
        var diff_arena = std.heap.ArenaAllocator.init(allocator);
        defer diff_arena.deinit();
        renderCodeDiff(ow, diff_arena.allocator(), p.call.input, p.old_content) catch {};
    }

    // Truncate large outputs for history — must dupe before freeing.
    // 2026-11-15 fix #1: the cap moved to registry.capToolOutputForHistory
    // (4096 → 16 KiB) and now carries a truncation marker — the old silent
    // cut left the model editing files it had only partially seen.
    const raw = result.output;
    const content_for_history: []const u8 = try registry.capToolOutputForHistory(alloc, raw, "ToolRecall");
    const truncated = content_for_history.ptr != raw.ptr;

    // Full-body display (2026-11-06, user call — supersedes the ③ 80-col
    // one-liner): the preview made every interesting output a /last
    // round-trip. Bounded at 50 lines / 8 KiB so a runaway grep still
    // can't flood the screen; past the cap a dim marker points at /last.
    // Wall time carried live; tool name colored by outcome.
    LastTools.push(p.call.tool_name, raw);
    const name_col = if (result.is_error) "\x1b[31m" else "\x1b[36m";
    // 统一时长口径：< 1 s 报毫秒（读文件 101ms），之上报秒。
    var eb: [24]u8 = undefined;
    std.Io.Writer.print(ow, "  [{s}{s}\x1b[0m · {s}]\n", .{
        name_col,
        p.call.tool_name,
        util_time.writeElapsed(&eb, elapsed_ms, .precise),
    }) catch {};
    // 错误结果是关键链路本身——key 档也不能把报错藏成"N 行已隐藏"
    //（失败原因看不到，人只能 /last 再挖一次）。错误强制抬到 brief。
    // finishToolCall 只在主线程回合收尾跑，改-恢复原子无竞态窗口。
    const finish_level = displayLevel();
    if (result.is_error and finish_level == .key) tool_display.store(@backingInt(DisplayLevel.brief), .monotonic);
    defer if (result.is_error and finish_level == .key) tool_display.store(@backingInt(DisplayLevel.key), .monotonic);
    printToolBody(ow, raw, langForToolInput(p.call.tool_name, p.call.input));

    // History copy: the UTF-8-boundary back-off and the truncation marker
    // both live in capToolOutputForHistory now (a mid-char cut used to
    // poison every later request with "Invalid UTF-8 middle byte").

    try result_blocks.append(alloc, .{
        .tool_result = .{
            // Duped: p.call.tool_use_id borrows the assistant message's id —
            // history must own its own copy or clearHistory double-frees.
            .tool_use_id = try alloc.dupe(u8, p.call.tool_use_id),
            .content = content_for_history,
            .is_error = result.is_error,
        },
    });
    // 工具附带的图（FileRead 读图片）：紧跟 tool_result 作为同一条 user 消息的
    // 兄弟块——Claude 要求 tool_result 在 user 消息最前、图跟在后面；OpenAI 兼容
    // 格式里 tool 消息后接的 user 内容数组也合法（Claude Code 用的同一绕法）。
    // 所有权随块移交 history；切片本身按值复制过，这里释放。
    for (result.images) |img| try result_blocks.append(alloc, .{ .image = img });
    if (result.images.len > 0) alloc.free(@constCast(result.images));
    // 全文进操作日志并标记可取回（ToolRecall，2026-11-27 记忆修复批次 #14）：
    // 历史里只有上面那份截到 16 KiB 的副本，压缩后更只剩头部；原文在日志里
    // 一直留到会话结束。必须在下面的 free 之前记录（record 会整份复制）。
    // 报错的编辑与快照比对过、什么都没改 → 不是回滚点。要修的丢失场景：
    // 对不存在的文件 FileEdit 失败被记成「新建文件」，之后用户在 ziv 之外
    // 建了这个文件，/rewind 到更早的点会把它删掉。
    _ = log.recordTool(p.call.tool_name, result.output, p.snap_id, p.snap_id != null and !p.file_unchanged, history_len, turn_label, p.call.tool_use_id) catch {};
    if (truncated) {
        // History owns the capped copy; the original (error or not) is spent.
        alloc.free(result.output);
    }
    // If not truncated, content_for_history == result.output; ownership moved into history
    try std.Io.File.Writer.flush(file_writer);
    return result.is_error;
}

// ──── Code-change diff preview ────

/// Render a colorized preview of what a file-modifying tool actually
/// changed: removed lines in red, added in green, dim overflow note —
/// visually distinct from every other TUI line so edits scan fast.
/// edit-style tools (old_string/new_string) diff those strings directly;
/// write-style tools (content) diff the captured pre-write bytes.
/// `alloc` is a per-call scratch arena — nothing here outlives the print.
/// `w` is the region-aware transcript writer: every line lands above the
/// live region during a turn (see lineinput.RegionWriter).
pub fn renderCodeDiff(
    w: *std.Io.Writer,
    alloc: std.mem.Allocator,
    input: std.json.Value,
    old_content: ?[]const u8,
) !void {
    const red = "\x1b[31m";
    const green = "\x1b[32m";
    const dim = "\x1b[2m";
    const reset = "\x1b[0m";

    var old_text: ?[]const u8 = null; // null → brand-new content
    var new_text: []const u8 = "";
    var replace_all = false;
    if (registry.getStringField(input, "old_string")) |old_s| {
        old_text = old_s;
        new_text = registry.getStringField(input, "new_string") orelse "";
        replace_all = registry.getBool(input, "replaceAll") orelse false;
    } else if (registry.getStringField(input, "content")) |content| {
        new_text = content;
        if (old_content) |oc| old_text = oc;
    } else return; // nothing diffable on this input

    var lines: std.ArrayList(diff_util.DiffLine) = .empty;
    if (old_text) |ot| {
        // computeDiff hides lines common to both sides — an old_string
        // that carries surrounding context would otherwise echo it twice.
        const old_rows = std.mem.count(u8, ot, "\n") + 1;
        const new_rows = std.mem.count(u8, new_text, "\n") + 1;
        if (old_rows > DIFF_MAX_DIFFABLE_LINES or new_rows > DIFF_MAX_DIFFABLE_LINES) {
            try std.Io.Writer.print(w, "  " ++ dim ++ "（{d} 行 → {d} 行，改动过大不展开 diff）" ++ reset ++ "\n", .{ old_rows, new_rows });
            return;
        }
        const d = try diff_util.computeDiff(alloc, ot, new_text);
        for (d) |dl| {
            if (dl.kind != .equal) try lines.append(alloc, dl);
        }
    } else {
        for (try diffSplitLines(alloc, new_text)) |l| {
            try lines.append(alloc, .{ .kind = .added, .content = l });
        }
    }

    // Token highlighting for supported languages on a TTY: the +/- prefix
    // keeps its diff color, the CONTENT gets One Dark token colors (the
    // old wall of solid green on new files was unreadable). Non-TTY keeps
    // the byte-identical legacy rendering — pipes and tests see no change.
    const hl_lang: ?ts.Lang = if (registry.getStringField(input, "path")) |p| ts.langForPath(p) else null;
    const hl = hl_lang != null and highlight.enabled();
    var i: usize = 0;
    while (i < lines.items.len and i < DIFF_MAX_LINES) : (i += 1) {
        const trunc = try diffTruncLine(alloc, lines.items[i].content, DIFF_MAX_COLS);
        if (hl) {
            const colored = try highlight.line(alloc, trunc, hl_lang);
            switch (lines.items[i].kind) {
                .removed => try std.Io.Writer.print(w, "  " ++ red ++ "- " ++ reset ++ "{s}\n", .{colored}),
                .added => try std.Io.Writer.print(w, "  " ++ green ++ "+ " ++ reset ++ "{s}\n", .{colored}),
                .equal => {},
            }
        } else {
            switch (lines.items[i].kind) {
                .removed => try std.Io.Writer.print(w, "  " ++ red ++ "- {s}" ++ reset ++ "\n", .{trunc}),
                .added => try std.Io.Writer.print(w, "  " ++ green ++ "+ {s}" ++ reset ++ "\n", .{trunc}),
                .equal => {},
            }
        }
    }
    if (i < lines.items.len) {
        try std.Io.Writer.print(w, "  " ++ dim ++ "…（还有 {d} 行未显示）" ++ reset ++ "\n", .{lines.items.len - i});
    } else if (old_text == null and lines.items.len > 0) {
        try std.Io.Writer.print(w, "  " ++ dim ++ "（新文件 · {d} 行）" ++ reset ++ "\n", .{lines.items.len});
    }
    if (replace_all) {
        try std.Io.Writer.print(w, "  " ++ dim ++ "（replaceAll：所有匹配处同样替换）" ++ reset ++ "\n", .{});
    }
}

/// Split text into lines for diff display. splitSequence yields one
/// artifact empty element for a trailing "\n" — drop it (it would render
/// a dangling "+ "/"- " row after every normal file edit).
pub fn diffSplitLines(alloc: std.mem.Allocator, text: []const u8) ![][]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitSequence(u8, text, "\n");
    while (it.next()) |line| try lines.append(alloc, line);
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) {
        _ = lines.pop();
    }
    return lines.toOwnedSlice(alloc);
}

/// Truncate one diff line to `max_cols` DISPLAY columns (CJK counts 2),
/// never cutting mid-UTF-8; tabs expand to 4 spaces so code indent stays
/// readable; other control bytes are stripped. Append "…" when cut.
pub fn diffTruncLine(alloc: std.mem.Allocator, s: []const u8, max_cols: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var col: usize = 0;
    var i: usize = 0;
    var cut = false;
    while (i < s.len) {
        const c = s[i];
        var piece: []const u8 = undefined;
        var cw: usize = undefined;
        if (c == '\t') {
            piece = "    ";
            cw = 4;
            i += 1;
        } else if (c < 0x20) {
            i += 1;
            continue;
        } else {
            var j = i + 1;
            while (j < s.len and (s[j] & 0xC0) == 0x80) j += 1;
            piece = s[i..j];
            cw = if (c >= 0xE0) 2 else 1;
            i = j;
        }
        if (col + cw > max_cols - 1) { // keep one column for the ellipsis
            cut = true;
            break;
        }
        try out.appendSlice(alloc, piece);
        col += cw;
    }
    if (cut) try out.appendSlice(alloc, "…");
    return out.toOwnedSlice(alloc);
}

// ──── Conversation management helpers ────

test "diffSplitLines drops only the artifact trailing empty" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const two = try diffSplitLines(a, "a\nb\n");
    try std.testing.expectEqual(@as(usize, 2), two.len);
    try std.testing.expectEqualStrings("b", two[1]);

    const no_nl = try diffSplitLines(a, "x");
    try std.testing.expectEqual(@as(usize, 1), no_nl.len);

    // "a\n\n" has a REAL blank line — only the split artifact goes.
    const blank = try diffSplitLines(a, "a\n\n");
    try std.testing.expectEqual(@as(usize, 2), blank.len);
    try std.testing.expectEqualStrings("", blank[1]);

    const empty = try diffSplitLines(a, "");
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

test "diffTruncLine caps display width CJK-aware, expands tabs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const short = try diffTruncLine(a, "const x = 1;", DIFF_MAX_COLS);
    try std.testing.expectEqualStrings("const x = 1;", short);

    // CJK chars are 2 columns: cap 6 → 2 chars + ellipsis.
    const cjk = try diffTruncLine(a, "中文注释内容", 6);
    try std.testing.expectEqualStrings("中文…", cjk);

    // Never cuts mid-UTF-8: "中" needs 2 cols but only 1 is left.
    const boundary = try diffTruncLine(a, "ab中", 3);
    try std.testing.expectEqualStrings("ab…", boundary);

    const tab = try diffTruncLine(a, "\tfoo", DIFF_MAX_COLS);
    try std.testing.expectEqualStrings("    foo", tab);
}

test "renderCodeDiff colors edits and hides unchanged context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();

    // old_string carries surrounding context ("a"/"c") that appears on
    // both sides — it must not be echoed as a -/+ pair.
    const input = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"path\":\"f.zig\",\"old_string\":\"a\\nb\\nc\",\"new_string\":\"a\\nX\\nc\"}", .{});
    try renderCodeDiff(&aw.writer, a, input, null);

    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[31m- b\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[32m+ X\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "- a") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "- c") == null);

    // Write-style with no prior content → all green + new-file footer.
    aw.writer.end = 0;
    const wr = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"path\":\"new.zig\",\"content\":\"line1\\nline2\"}", .{});
    try renderCodeDiff(&aw.writer, a, wr, null);
    const out2 = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out2, "\x1b[32m+ line1\x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "新文件 · 2 行") != null);

    // Oversized input: summary line only, no per-line diff.
    aw.writer.end = 0;
    var big_old: std.ArrayList(u8) = .empty;
    var big_new: std.ArrayList(u8) = .empty;
    for (0..DIFF_MAX_DIFFABLE_LINES + 1) |_| {
        try big_old.appendSlice(a, "old line\n");
        try big_new.appendSlice(a, "new line\n");
    }
    var big_obj: std.json.ObjectMap = .empty;
    try big_obj.put(a, "old_string", .{ .string = big_old.items });
    try big_obj.put(a, "new_string", .{ .string = big_new.items });
    try renderCodeDiff(&aw.writer, a, .{ .object = big_obj }, null);
    const out3 = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out3, "改动过大不展开 diff") != null);
    try std.testing.expect(std.mem.indexOf(u8, out3, "\x1b[31m- old line") == null);
}

test "LastTools hidden bookkeeping: mark → newest-first refs → clear; overwritten slot drops its mark" {
    LastTools.head = 0;
    LastTools.count = 0;
    LastTools.clearHidden();
    // 没内容时记账是 no-op。
    LastTools.markHidden();
    LastTools.push("bash", "out-1");
    LastTools.push("read", "out-2");
    LastTools.markHidden(); // read 被藏
    LastTools.push("grep", "out-3");
    LastTools.markHidden(); // grep 被藏
    var refs: [3]LastTools.HiddenRef = undefined;
    const got = LastTools.hiddenRefs(&refs);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings("grep", got[0].name); // 新→旧
    try std.testing.expectEqual(@as(usize, 1), got[0].n);
    try std.testing.expectEqualStrings("read", got[1].name);
    try std.testing.expectEqual(@as(usize, 2), got[1].n);
    try std.testing.expectEqualStrings("out-2", got[1].output);
    // 上限：只要 1 条时给最新的那条。
    var one: [1]LastTools.HiddenRef = undefined;
    try std.testing.expectEqual(@as(usize, 1), LastTools.hiddenRefs(&one).len);
    // 展开后清零。
    LastTools.clearHiddenRefs(got);
    try std.testing.expectEqual(@as(usize, 0), LastTools.hiddenRefs(&refs).len);
    // 上限之外的被藏条目不被连带清掉：再藏 4 条，一次只展开 3 条，剩 1 条留到下次。
    for (0..4) |_| {
        LastTools.push("y", "z");
        LastTools.markHidden();
    }
    var three: [3]LastTools.HiddenRef = undefined;
    const part = LastTools.hiddenRefs(&three);
    try std.testing.expectEqual(@as(usize, 3), part.len);
    LastTools.clearHiddenRefs(part);
    var rest: [3]LastTools.HiddenRef = undefined;
    try std.testing.expectEqual(@as(usize, 1), LastTools.hiddenRefs(&rest).len);
    try std.testing.expectEqual(@as(usize, 4), rest[0].n); // 最老的那条
    LastTools.clearHidden();
    // 绕环覆盖：被藏的槽被新输出顶掉后不再出现（8 槽全被重写）。
    LastTools.markHidden();
    for (0..LastTools.N) |_| LastTools.push("x", "y");
    try std.testing.expectEqual(@as(usize, 0), LastTools.hiddenRefs(&refs).len);
}
