/// Stream-phase machinery (P1 extraction from repl.zig — pure move):
/// StreamAgg event aggregation, the line-buffered live transcript, the
/// tool-call preview, StreamJob pump + streamComplete UI loop.
const std = @import("std");
const termio = @import("../util/termio.zig");
const wincompat = @import("../util/wincompat.zig");
const llm = @import("../llm/mod.zig");
const lineinput = @import("../util/lineinput.zig");
const util_time = @import("../util/time.zig");
const turn_clock = @import("../util/turn_clock.zig");
const task_mod = @import("../task/mod.zig");
const logger = @import("../util/log.zig");
const task_store = @import("../tools/task_store.zig");
const mpsc_queue = @import("../task/mpsc_queue.zig");
const llm_watchdog = @import("../util/llm_watchdog.zig");
const menu = @import("../util/menu.zig");
const json_tree = @import("../util/json_tree.zig");
const tokens_mod = @import("../util/tokens.zig");
const format_mod = @import("../util/format.zig");
const tools = @import("tools.zig");
const allocator = std.heap.smp_allocator;

const dupeJsonValue = json_tree.dupeJsonValue;
const freeJsonValue = json_tree.freeJsonValue;

const StreamAgg = struct {
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    /// Table-aware transcript writer (the turn loop's RegionWriter). When
    /// set, whole lines flow through its emitLine — pipe tables buffer and
    /// render aligned (renderTableBlock) instead of dumping raw markdown.
    /// Null keeps the legacy raw regionPrintLine path (non-turn callers).
    tw: ?*std.Io.Writer = null,
    file_writer: *std.Io.File.Writer,
    text: std.ArrayList(u8) = .empty,
    tools: std.ArrayList(llm.provider.ToolUseBlock) = .empty,
    usage: llm.provider.Usage = .{ .input_tokens = 0, .output_tokens = 0 },
    stop_reason: llm.provider.CompleteResponse.StopReason = .end_turn,
    saw_error: ?llm.provider.ProviderError = null,
    /// `.done` 已到：这次生成完整收尾了（思考护栏据此区分"被中止"和
    /// "恰好在中止的同一瞬间跑完"）。
    done_seen: bool = false,
    /// 本轮至今的思考量（估算 token，按 thinking 增量累加）——思考护栏的
    /// 流式截断看它。
    reasoning_est: u64 = 0,
    /// One-shot dim "(thinking…)" marker: reasoning streams (GLM
    /// reasoning_content / Claude thinking) used to render as dead silence
    /// for seconds, reading like a hang.
    thinking_shown: bool = false,
    /// Line-buffered display: complete lines flush above the live region
    /// (flushLine); a partial tail waits for its newline or turn end.
    /// Seeded with the one-space response margin. line_cols is the
    /// buffered content's display width — reaching the terminal width is
    /// a SOFT-WRAP flush point (single-line responses must stream, not
    /// sit invisible in the buffer until the turn ends).
    line_buf: std.ArrayList(u8) = .empty,
    line_cols: usize = 0,
    tick_n: usize = 0,
    /// Response left margin: every displayed response line opens with one
    /// space (user preference); the flag survives across delta chunks so a
    /// line broken between chunks still gets its margin.
    at_line_start: bool = true,
    /// Esc-interrupt: when set, streamCb polls stdin (throttled) so Esc
    /// cancels generation and recalls the input for editing.
    /// Live-region timing: request start (elapsed "等待响应 Ns") and the
    /// last stream event (silence gates when the region appears).
    req_t0: i64 = 0,
    last_event_ms: i64 = 0,
    /// First non-tick stream event (0 = none yet) → CompleteResponse.ttft_ms.
    first_event_ms: i64 = 0,
    /// 参数被输出上限截断、因此没发出的工具调用个数（各后端在 `.done`
    /// 里上报，见 provider.parseToolArguments）。
    truncated_calls: u32 = 0,
    /// 参数是完整但非严格 JSON、因此没发出的工具调用个数（2026-12-20，
    /// 见 provider.parseToolArgumentsEx）——不进预算恢复梯子，只提示。
    malformed_calls: u32 = 0,

    fn deinit(self: *StreamAgg) void {
        self.line_buf.deinit(self.alloc);
        self.text.deinit(self.alloc);
        // Tool strings are session-lifetime (freed with history); just drop the list.
        self.tools.deinit(self.alloc);
    }

    /// 思考护栏截断后、重发之前：被中止那次的半截输出不能和重发的拼在
    /// 一起——文本、工具调用、usage、结束原因全部清零。已经显示出来的
    /// 思考行留在转写里（它确实发生过）。
    fn resetForRetry(self: *StreamAgg) void {
        for (self.tools.items) |*tu| {
            self.alloc.free(tu.id);
            self.alloc.free(tu.name);
            freeJsonValue(self.alloc, tu.input);
        }
        self.tools.clearRetainingCapacity();
        self.text.clearRetainingCapacity();
        self.line_buf.clearRetainingCapacity();
        self.line_buf.append(self.alloc, ' ') catch {};
        self.line_cols = 0;
        self.at_line_start = true;
        self.usage = .{ .input_tokens = 0, .output_tokens = 0 };
        self.stop_reason = .end_turn;
        self.done_seen = false;
        self.saw_error = null;
        self.first_event_ms = 0;
        self.truncated_calls = 0;
        self.malformed_calls = 0;
    }

    /// Flush one buffered output line above the live region. The buffer is
    /// seeded with the one-space response margin, so items ARE the line.
    fn flushLine(self: *StreamAgg) void {
        if (self.tw) |tw| {
            // Route whole lines through the RegionWriter so pipe tables
            // hit isTableRow → renderTableBlock (the 2026-11-06 fix: live
            // deltas used to regionPrintLine on the RAW writer, so the
            // table machinery existed but model text never reached it).
            // A soft-wrapped partial gets a synthetic newline — display-
            // identical to the terminal's own wrap, and it releases the
            // RegionWriter's line buffer.
            if (self.line_buf.items.len > 0 and self.line_buf.items[self.line_buf.items.len - 1] != '\n') {
                self.line_buf.append(self.alloc, '\n') catch {};
            }
            tw.writeAll(self.line_buf.items) catch {};
        } else {
            lineinput.regionPrintLine(self.w, self.line_buf.items);
        }
        self.line_buf.clearRetainingCapacity();
        self.line_buf.append(self.alloc, ' ') catch {}; // margin seed
        self.line_cols = 0;
        std.Io.File.Writer.flush(self.file_writer) catch {};
    }
};

/// Claude-Code-style one-line tool call display: `⏺ Bash(ls -la)`. Picks
/// the most informative argument field for the tool; falls back to the raw
/// JSON. Returned slice is caller-owned (arena/temporary use); empty when
/// nothing useful to show.
fn toolArgSummary(alloc: std.mem.Allocator, tool: []const u8, input: std.json.Value) []const u8 {
    _ = tool;
    var pick: []const u8 = "";
    if (toolArgPick(input)) |p| {
        pick = p;
    } else {
        var aw: std.Io.Writer.Allocating = .init(alloc);
        std.json.Stringify.value(input, .{}, &aw.writer) catch return "";
        pick = aw.written();
        if (pick.len <= 2) return ""; // "{}"
    }
    const s = summarize(alloc, pick) catch return "";
    return alloc.print("({s})", .{s}) catch "";
}

/// The "interesting" string arg for a call preview (command/path/pattern/
/// query/topic/url/name), or null when none exists (the JSON-fallback
/// case handled by toolArgSummary).
fn toolArgPick(input: std.json.Value) ?[]const u8 {
    const interesting = [_][]const u8{ "command", "path", "pattern", "query", "topic", "url", "name" };
    for (interesting) |field| {
        if (input == .object) {
            if (input.object.get(field)) |v| {
                if (v == .string and v.string.len > 0) return v.string;
            }
        }
    }
    return null;
}

/// Full-visibility call preview (2026-11-06): a short single-line arg
/// stays inline `⏺ Bash(cmd)` — UNTRUNCATED; a long or multi-line arg
/// prints the WHOLE value as an indented body under the header. The old
/// 80-col one-line cut reduced long commands to "(cd ~/… && grep …)" —
/// the user could never see what was about to run. JSON-fallback
/// previews (no interesting field) keep the summarized one-line shape.
pub fn printToolCallPreview(w: *std.Io.Writer, alloc: std.mem.Allocator, name: []const u8, input: std.json.Value) void {
    // key 档（2026-12-09 三态）：调用头永远是单行——长参数不再展开成
    // 头+多行 body（那正是"过程刷屏"的一半来源），收成首行截 96 字节。
    // full/brief 档保持原行为（长参数全文可见）。
    if (tools.displayLevel() == .key) {
        var pb: [256]u8 = undefined; // 96 字节截断 + 名字 + 转义码，128 会挤爆走 fallback
        const pick = toolArgPick(input) orelse "";
        var line = pick;
        if (std.mem.indexOfScalar(u8, line, '\n')) |nl| line = line[0..nl]; // first line only
        var capped = line;
        if (capped.len > 96) {
            capped = capped[0..96];
            while (capped.len > 0 and (line[capped.len] & 0xC0) == 0x80) capped = capped[0 .. capped.len - 1];
        }
        const suffix: []const u8 = if (capped.len < line.len) "…" else "";
        const one = std.mem.print(&pb, "  \x1b[36m⏺ {s}\x1b[0m\x1b[2m({s}{s})\x1b[0m\n", .{ name, capped, suffix }) catch
            std.mem.print(&pb, "  \x1b[36m⏺ {s}\x1b[0m\n", .{name}) catch return;
        lineinput.regionPrintLine(w, one);
        return;
    }
    if (toolArgPick(input)) |pick| {
        if (pick.len <= 96 and std.mem.indexOfScalar(u8, pick, '\n') == null) {
            var tb: [192]u8 = undefined;
            const line_opt: ?[]const u8 = std.mem.print(&tb, "  \x1b[36m⏺ {s}\x1b[0m\x1b[2m({s})\x1b[0m\n", .{ name, pick }) catch null;
            if (line_opt) |line| {
                lineinput.regionPrintLine(w, line);
                return;
            }
            // Buffer overflow (huge name?) → header+body path below.
        }
        var hb: [96]u8 = undefined;
        const head = std.mem.print(&hb, "  \x1b[36m⏺ {s}\x1b[0m\n", .{name}) catch "";
        lineinput.regionPrintLine(w, head);
        var rest = pick;
        var shown: usize = 0;
        while (rest.len > 0 and shown < 50) : (shown += 1) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
            var tb: [4096]u8 = undefined;
            const line = std.mem.print(&tb, "  {s}\n", .{std.mem.trimEnd(u8, rest[0..nl], " \t\r")}) catch
                std.mem.print(&tb, "  …(单行超 4KiB)\n", .{}) catch "";
            lineinput.regionPrintLine(w, line);
            rest = if (nl < rest.len) rest[nl + 1 ..] else "";
        }
        const total = std.mem.count(u8, pick, "\n") + @intFromBool(pick.len > 0 and pick[pick.len - 1] != '\n');
        if (shown < total) {
            var mb: [96]u8 = undefined;
            const marker: ?[]const u8 = std.mem.print(&mb, "  \x1b[2m…参数过长已截断（{d}/{d} 行）\x1b[0m\n", .{ shown, total }) catch null;
            if (marker) |line| {
                lineinput.regionPrintLine(w, line);
            }
        }
        return;
    }
    var tb: [256]u8 = undefined;
    const line = std.mem.print(&tb, "  ⏺ \x1b[1m{s}\x1b[0m{s}\n", .{ name, toolArgSummary(alloc, name, input) }) catch "";
    lineinput.regionPrintLine(w, line);
}

/// "(summary)" — first line, display-width-capped (CJK-aware, per CHAR not
/// per byte), control bytes stripped, never cut mid-UTF-8.
fn summarize(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var end = @min(s.len, std.mem.indexOfScalar(u8, s, '\n') orelse s.len);
    if (end > 80) end = 80;
    // Back off to a char boundary (byte cuts used to split CJK chars and
    // print mojibake).
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;

    var out = std.ArrayList(u8).empty;
    var w: usize = 0;
    var i: usize = 0;
    while (i < end) {
        const c = s[i];
        if (c < 0x20) {
            i += 1;
            continue;
        }
        const cw: usize = if (c >= 0xE0) 2 else 1;
        if (w + cw > 48) break;
        var j = i + 1;
        while (j < end and (s[j] & 0xC0) == 0x80) j += 1;
        try out.appendSlice(alloc, s[i..j]);
        w += cw;
        i = j;
    }
    if (i < s.len or w >= 48) try out.appendSlice(alloc, "…");
    return out.toOwnedSlice(alloc);
}

fn streamCb(ctx_opaque: ?*anyopaque, event: llm.provider.StreamEvent) anyerror!void {
    // P2: PURE event processing — stdin belongs to the UI loop, which
    // drains this callback from its mini-loop in streamComplete.
    const self: *StreamAgg = @ptrCast(@alignCast(ctx_opaque.?));
    if (event != .tick) {
        const now_ms = util_time.nowMillis();
        self.last_event_ms = now_ms;
        // First non-tick event = time to first token (tool_call/thinking
        // deltas count — anything the gateway sent after accepting).
        if (self.first_event_ms == 0) self.first_event_ms = now_ms;
    }
    switch (event) {
        .content_delta => |d| {
            // History keeps the raw text; the display is LINE-BUFFERED:
            // whole lines print above the live region (regionPrintLine),
            // a trailing partial line waits for its newline or turn end.
            // Line-atomicity is what lets the input region stay visible
            // while text flows — no mid-line text ever crosses it.
            try self.text.appendSlice(self.alloc, d);
            self.tick_n = 0; // data flows — silence-flush cadence restarts
            for (d) |ch| {
                // Continuation bytes belong to the char already counted —
                // they can never be a flush point (a flush mid-char split
                // UTF-8 and printed mojibake at the wrap boundary).
                if (ch >= 0x80 and ch < 0xC0) {
                    try self.line_buf.append(self.alloc, ch);
                    continue;
                }
                // A new char begins: flush FIRST if the buffered content
                // already reached the terminal width — the soft-wrap
                // point the terminal would take anyway, so single-line
                // responses stream visibly below… above the region.
                // 2026-12-17：右侧留 1 列缝——flushLine 的 margin seed 是 1 个
                // 空格但不计入 line_cols，此前 1 + (W-1) 正好铺满 W 列、正文
                // 右边抵死终端边缘；现在 W-1 列就折，右边多出 1 列空。
                if (self.line_cols + 2 >= lineinput.currentTermWidth()) {
                    self.flushLine();
                }
                try self.line_buf.append(self.alloc, ch);
                if (ch == '\n') {
                    self.flushLine();
                    continue;
                }
                // Display width (UTF-8 lead bytes count — mirrors
                // lineinput.charWidth).
                if (ch >= 0xE0) {
                    self.line_cols += 2;
                } else if (ch >= 0x20) {
                    self.line_cols += 1;
                }
            }
        },
        .thinking_delta => |d| {
            self.reasoning_est += tokens_mod.estimateTokens(d);
            if (!self.thinking_shown) {
                self.thinking_shown = true;
                lineinput.regionPrintLine(self.w, "\x1b[2m(thinking…)\x1b[0m\n");
                std.Io.File.Writer.flush(self.file_writer) catch {};
            }
        },
        .tool_call => |tu| {
            // Per-event arena: the summary strings are print-and-done.
            var sum_arena = std.heap.ArenaAllocator.init(self.alloc);
            defer sum_arena.deinit();
            printToolCallPreview(self.w, sum_arena.allocator(), tu.name, tu.input);
            std.Io.File.Writer.flush(self.file_writer) catch {};
            try self.tools.append(self.alloc, .{
                .id = try self.alloc.dupe(u8, tu.id),
                .name = try self.alloc.dupe(u8, tu.name),
                .input = try dupeJsonValue(self.alloc, tu.input),
            });
            self.stop_reason = .tool_use;
        },
        .done => |u| {
            self.done_seen = true;
            if (u.usage) |uu| self.usage = uu;
            // Adopt the wire's stop verdict (max_tokens would previously
            // vanish here — finish_reason was dropped on the stream path
            // and every capped truncation read as end_turn). A .tool_use
            // from the tool_call events outranks anything the final chunk
            // says.
            if (u.stop_reason) |sr| {
                if (self.stop_reason != .tool_use) self.stop_reason = sr;
            }
            // 有工具调用的参数被上限截断：这一份里**已经发出**的完整调用
            // 也一并作废（执行一半再让模型重来，不如整体按预算耗尽重发）。
            // 它们的预览行留在转写里；下面的重发会重新生成。malformed
            //（2026-12-20，完整但非严格 JSON）同样整份作废，但不冒充截断：
            // stop_reason 保持网关原判，REPL 不进恢复梯子、只打一行提示。
            if (u.truncated_calls > 0 or u.malformed_calls > 0) {
                self.truncated_calls = u.truncated_calls;
                self.malformed_calls = u.malformed_calls;
                for (self.tools.items) |*tu| {
                    self.alloc.free(tu.id);
                    self.alloc.free(tu.name);
                    freeJsonValue(self.alloc, tu.input);
                }
                self.tools.clearRetainingCapacity();
                if (u.truncated_calls > 0) self.stop_reason = .max_tokens;
            }
        },
        .error_occurred => |e| self.saw_error = e,
        .tick => {
            // ~100ms of socket silence. After 1.5s of CONTINUOUS silence
            // (15 ticks — content arrival resets the count) flush any
            // buffered partial line so a trickling single-line response
            // still becomes visible; newline and soft-wrap stay the clean
            // flush points during normal flow, keeping text from
            // shattering into fragments. Then refresh the status row.
            self.tick_n += 1;
            if (self.tick_n % 15 == 0 and self.line_cols > 0) {
                self.flushLine();
            }
            const now = util_time.nowMillis();
            // P1: BOTH clocks — this round (req_t0) and the whole turn
            // (turn_clock). The old status showed only the round clock,
            // which reset to 0.0s on every generation and hid what the
            // previous rounds cost.
            const round_ms = now - self.req_t0;
            const elapsed = turn_clock.elapsedMs(now);
            const turn_ms = if (elapsed > 0) elapsed else round_ms;
            const queued = lineinput.queuedCount();
            const ts = task_store.global();
            var task_seg: [40]u8 = undefined;
            const tseg: []const u8 = if (ts.count() > 0)
                std.mem.print(&task_seg, " · 任务 {d}/{d}", .{ ts.completedCount(), ts.count() }) catch ""
            else
                "";
            // 双钟走统一时长口径（util/time.writeElapsed）：不足 1 分钟
            // "12.3s"，之上 "3min 05s"——此前是裸秒数，长回合一行
            // "累计 185.4s"。首字符是 spinner 帧（2026-12-09）：计时数字
            // 在走但文字不变，视觉上仍像卡死——转起来一眼分明。
            var sb: [192]u8 = undefined;
            var round_tb: [24]u8 = undefined;
            var turn_tb: [24]u8 = undefined;
            const spin = format_mod.spinnerFrame(self.tick_n);
            const round_txt = util_time.writeElapsed(&round_tb, round_ms, .precise);
            const turn_txt = util_time.writeElapsed(&turn_tb, turn_ms, .precise);
            const st = if (queued > 0)
                std.mem.print(&sb, "{s} 第{d}轮 {s} · 累计 {s}{s} · Esc 中断 · Enter 排队 · 已排队 {d} 条", .{
                    spin,
                    turn_clock.roundsDone() + 1,
                    round_txt,
                    turn_txt,
                    tseg,
                    queued,
                }) catch "⏳ 等待响应 · Esc 中断 · Enter 排队"
            else
                std.mem.print(&sb, "{s} 第{d}轮 {s} · 累计 {s}{s} · Esc 中断 · Enter 排队", .{
                    spin,
                    turn_clock.roundsDone() + 1,
                    round_txt,
                    turn_txt,
                    tseg,
                }) catch "⏳ 等待响应 · Esc 中断 · Enter 排队";
            lineinput.regionStatus(self.w, st);
            std.Io.File.Writer.flush(self.file_writer) catch {};
        },
    }
}

// ── P2: stream pump job ──────────────────────────────────────────────
// The provider's socket pump runs on a WORKER thread; every event is
// deep-copied into the lock-free bounded queue (task/mpsc_queue) that
// the UI loop (main thread, the only terminal writer) drains. Stdin
// belongs to the UI loop exclusively: keystrokes edit the persistent
// editor while the network runs in parallel; Esc sets the cancel flag
// and the pump fails with error.EscCancelled — the same recall path as
// before, now cross-thread.
const StreamJob = struct {
    const Q = mpsc_queue.BoundedMPSC(llm.provider.StreamEvent, 1024);
    queue: Q,
    /// Set (release) by the pump thread when prov.stream returns; err is
    /// written BEFORE it, so an acquire read of done makes err visible.
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,
    /// 泵线程那次请求的失败原因（2026-12-10）。错误详情是**线程局部**的
    /// （llm/provider.zig），而请求在泵线程上发出、错误在调用 pumpOnce 的
    /// 线程上处理——原因得随结果带过线程边界：泵线程在 done 之前拷进来，
    /// 调用线程等泵落地后认领进自己的详情槽（adoptErrDetail）。没有这一步，
    /// 主线程读到的是空串：账户并发判定、「[网关返回: …]」行全部失效。
    err_detail: [512]u8 = undefined,
    err_detail_len: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    /// 这次取消是思考护栏的截断（UI 循环先置它、再 requestCancel）——不是
    /// 用户按的 Esc。streamComplete 据此把 provider 报出的 EscCancelled 改走
    /// "带提醒重发"。
    guard_cut: bool = false,
    /// The pump publishes its connection's fd here once connected
    /// (-1 = none). The UI loop, on cancel, shutdown(2)s it — the pump's
    /// blocking read fails and the stream unwinds.
    cancel_fd: std.atomic.Value(i64) = std.atomic.Value(i64).init(-1),
    alloc: std.mem.Allocator,

    /// UI-loop side of cancellation: set the flag and kill the socket.
    /// The pump's transport error then surfaces (EscCancelled is mapped
    /// from the killed connection by the provider's error path).
    fn requestCancel(self: *StreamJob) void {
        self.cancel.store(true, .release);
        const fd = self.cancel_fd.load(.acquire);
        if (fd >= 0) wincompat.shutdownFd(fd);
    }

    fn isDone(self: *StreamJob) bool {
        return self.done.load(.acquire) and self.queue.isEmpty();
    }

    /// 调用线程侧：把泵线程带来的失败原因认领进本线程的详情槽。泵线程没记
    /// 原因（ConnectionRefused / 首字节超时这类在任何 setErrorDetail 之前
    /// 就 return 的传输失败）时**清掉**本线程的槽——provider 入口的
    /// clearErrorDetail 跑在泵线程上、够不到 UI 线程的槽，此前上一次请求
    /// 的网关原因（如 429 正文）会被钉在这次失败上（2026-12-20）。同步
    /// 降级（没有线程可用）不走这里，请求本就在本线程，槽里是自己的。
    fn adoptErrDetail(self: *StreamJob) void {
        const n = self.err_detail_len.load(.acquire);
        if (n == 0) {
            llm.provider.clearErrorDetail();
            return;
        }
        llm.provider.setErrorDetail("{s}", .{self.err_detail[0..n]});
    }

    /// Deep-copy an event's payloads into job-owned storage (provider
    /// slices are only valid for the callback's duration).
    fn dupeEvent(self: *StreamJob, ev: llm.provider.StreamEvent) !llm.provider.StreamEvent {
        return switch (ev) {
            .content_delta => |d| .{ .content_delta = try self.alloc.dupe(u8, d) },
            .thinking_delta => |d| .{ .thinking_delta = try self.alloc.dupe(u8, d) },
            .tool_call => |tc| .{ .tool_call = .{
                .id = try self.alloc.dupe(u8, tc.id),
                .name = try self.alloc.dupe(u8, tc.name),
                .input = try dupeJsonValue(self.alloc, tc.input),
            } },
            .done => |u| .{ .done = u },
            .error_occurred => |e| .{ .error_occurred = e },
            .tick => .tick,
        };
    }

    /// Release a consumed event's job-owned payloads.
    fn release(self: *StreamJob, ev: llm.provider.StreamEvent) void {
        switch (ev) {
            .content_delta => |d| self.alloc.free(@constCast(d)),
            .thinking_delta => |d| self.alloc.free(@constCast(d)),
            .tool_call => |tc| {
                self.alloc.free(tc.id);
                self.alloc.free(tc.name);
                freeJsonValue(self.alloc, tc.input);
            },
            else => {},
        }
    }

    /// Provider callback (pump thread). A full queue backs off 1ms at a
    /// time — the SSE socket's TCP backpressure equivalent.
    fn callback(ctx_opaque: ?*anyopaque, event: llm.provider.StreamEvent) anyerror!void {
        const self: *StreamJob = @ptrCast(@alignCast(ctx_opaque.?));
        const ev = try self.dupeEvent(event);
        errdefer self.release(ev);
        while (!self.queue.push(ev)) {
            if (self.cancel.load(.acquire)) return error.EscCancelled;
            util_time.sleepMs(1);
        }
    }

    /// Thread entry: run the pump; record the outcome.
    fn pump(self: *StreamJob, prov: llm.provider.Provider, history: []const llm.Message, opts: llm.provider.CompleteOptions) void {
        prov.stream(history, opts, @ptrCast(self), callback) catch |e| {
            self.err = e;
        };
        // 本线程的详情槽里是这次请求的原因——拷进 job 带回调用线程。**不看
        // 是否抛错**：带内错误（HTTP 200，流里第一条数据是错误载荷）走
        // error_occurred 事件、provider 正常返回，原因同样只写在本线程
        // （2026-12-10 审查修正，pty S65）。
        const detail = llm.provider.lastErrorDetail();
        if (detail.len > 0) {
            const n = @min(detail.len, self.err_detail.len);
            @memcpy(self.err_detail[0..n], detail[0..n]);
            self.err_detail_len.store(@intCast(n), .release);
        }
        self.done.store(true, .release);
    }
};

/// Auto-escalation ceiling for the reasoning-burn retry: doublings from
/// the default cover deep-thinking turns without letting a runaway retry
/// burn unbounded tokens.
pub const MAX_OUTPUT_BUDGET: u32 = 32_768;

/// 转出口（2026-12-11 起定义在 llm/provider.zig：REPL 主循环、子代理、`-p`
/// 三条路径共用同一份判定）。
pub const outputBudgetExhausted = llm.provider.outputBudgetExhausted;

test "outputBudgetExhausted detects the cap signature" {
    const SR = llm.provider.CompleteResponse.StopReason;
    // Wire-honest cap.
    try std.testing.expect(outputBudgetExhausted(SR.max_tokens, 4096, 4096));
    // Gateway lies about end_turn but out landed on the cap.
    try std.testing.expect(outputBudgetExhausted(SR.end_turn, 4096, 4096));
    // Healthy empty response (no spend) must NOT read as capped.
    try std.testing.expect(!outputBudgetExhausted(SR.end_turn, 0, 4096));
    // Normal completion below the cap.
    try std.testing.expect(!outputBudgetExhausted(SR.end_turn, 3800, 4096));
    // Zero/absent cap never triggers the out>=cap branch.
    try std.testing.expect(!outputBudgetExhausted(SR.end_turn, 5000, 0));
}

/// 思考护栏的流式截断（llm/effort.zig roundBudget）：本轮思考一到预算就
/// 中止这次生成、原样重发一次，请求末尾多一条提醒。只做一次——重发的那次
/// 再想过头也放它跑完（下一轮的事后提醒接着管）。
pub const Guard = struct {
    /// 本轮思考的预算（估算 token）。
    budget_tokens: u32,
    /// 重发时附在请求末尾的提醒正文（调用方的栈缓冲，本次调用期间有效）。
    note: []const u8,
};

pub fn streamComplete(
    prov: llm.Provider,
    cron: ?*task_mod.CronScheduler,
    history: []const llm.Message,
    opts: llm.provider.CompleteOptions,
    r: ?*std.Io.Reader,
    w: *std.Io.Writer,
    /// Transcript writer for model text: the turn loop's RegionWriter
    /// (table-aware). Null for non-TUI callers.
    tw: ?*std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    alloc: std.mem.Allocator,
    had_thinking: *bool,
    /// 思考护栏的流式截断（见 Guard）；null = 不截断。
    guard: ?Guard,
    /// 本次调用里截断是否真的发生（调用方据此把回应标成"带提醒产出"）。
    guard_cut: ?*bool,
) !llm.provider.CompleteResponse {
    var agg = StreamAgg{
        .alloc = alloc,
        .w = w,
        .tw = tw,
        .file_writer = file_writer,
        .req_t0 = util_time.nowMillis(),
        .last_event_ms = util_time.nowMillis(),
    };
    defer agg.deinit();
    agg.line_buf.append(alloc, ' ') catch {}; // response margin seed

    // The live region is owned by the AGENT LOOP (begun once per turn,
    // ended once after it) — streamComplete only prints INTO it. This
    // defer flushes any trailing partial response line above the region
    // on every exit path (flushLine is regionPrintLine-based); the region
    // itself stays up for the caller to end or keep.
    defer {
        if (agg.line_buf.items.len > 1) {
            agg.line_buf.append(alloc, '\n') catch {};
            agg.flushLine();
        }
    }

    // Keep the terminal RAW for the whole generation: readLine restores
    // cooked mode when it returns, and under cooked input discipline the
    // Esc probe is crippled — ESC parks in the line buffer until some
    // later \r flushes the line (ICRNL rewriting it to \n on the way in,
    // which then leaked into the editor as a newline), and 0x7f is eaten
    // as ERASE, deleting the queued Esc entirely. Raw makes Esc visible
    // within one 50 ms probe.
    var esc_guard = menu.RawGuard{};
    if (r != null) {
        esc_guard.enterNoSig();
        if (esc_guard.active) {
            // Drain bytes that queued during the cooked tool-execution
            // window between two generations: an Esc pressed THERE must
            // not cancel this generation's very first stream event. The
            // pump keeps ordinary typed-ahead bytes (they edit the
            // persistent editor) and drops the stale Esc (true return).
            while (lineinput.editorLiveKey(r.?, null)) {}
        }
    }
    defer if (r != null) esc_guard.restore();

    // P2: the pump runs on a worker thread; THIS thread is the UI loop —
    // it drains the event queue, keeps the editor interactive (full
    // editing while the network runs), ticks the status row, and cancels
    // via the flag on Esc/Ctrl-C.
    //
    // 最多两次：第二次只可能是思考护栏的截断重发（guard_msgs = history +
    // 一条提醒）。每次一个全新的 job——取消标志必须是干净的。
    const cut_budget: ?u32 = if (guard) |g| g.budget_tokens else null;
    var guard_msgs: ?[]llm.Message = null;
    defer if (guard_msgs) |gm| {
        // 最后一条（提醒）是这里造的：正文、块数组都要放；前面是 history
        // 的浅拷贝。
        alloc.free(@constCast(gm[gm.len - 1].content[0].text));
        alloc.free(@constCast(gm[gm.len - 1].content));
        alloc.free(gm);
    };
    var attempt: usize = 0;
    while (true) : (attempt += 1) {
        var job = StreamJob{ .alloc = allocator, .queue = .init() };
        var job_opts = opts;
        if (r != null) {
            job_opts.cancel_flag = &job.cancel;
            job_opts.cancel_fd = &job.cancel_fd;
        }
        const msgs: []const llm.Message = guard_msgs orelse history;
        const cb_err = pumpOnce(&job, prov, cron, msgs, job_opts, &agg, r, w, if (attempt == 0) cut_budget else null);
        // The duped tool strings never reached history on any failure
        // below — free them here.
        const free_tools = struct {
            fn f(a: std.mem.Allocator, ag: *StreamAgg) void {
                for (ag.tools.items) |*tu| {
                    a.free(tu.id);
                    a.free(tu.name);
                    freeJsonValue(a, tu.input);
                }
                ag.tools.clearRetainingCapacity();
            }
        }.f;
        if (cb_err) |err| {
            free_tools(alloc, &agg);
            return err;
        }
        // 思考护栏：本轮思考超过预算而被中止 → 原样重发一次，末尾多一条
        // 提醒。响应恰好在中止的同一瞬间完整到达（done 已处理）就不重发。
        if (job.guard_cut and !agg.done_seen and attempt == 0 and cut_budget != null) {
            const g = guard.?;
            var tb: [24]u8 = undefined;
            std.Io.Writer.print(agg.tw orelse w, "  \x1b[2m[思考护栏 · 本轮思考已超过 {s} tok —— 中止，带提醒重发]\x1b[0m\n", .{format_mod.writeCompactTokens(&tb, g.budget_tokens)}) catch {};
            std.Io.File.Writer.flush(file_writer) catch {};
            logger.notice("thinking guard: round cut at ~{d} reasoning tokens — resending once with a note", .{g.budget_tokens});
            if (guard_cut) |p| p.* = true;
            // 提醒作为一条单独的 user 消息附在请求末尾（请求专用，不进历史）。
            const nb = try alloc.alloc(llm.ContentBlock, 1);
            nb[0] = .{ .text = try alloc.dupe(u8, g.note) };
            const arr = try alloc.alloc(llm.Message, msgs.len + 1);
            @memcpy(arr[0..msgs.len], msgs);
            arr[msgs.len] = .{ .role = .user, .content = nb, .timestamp = 0 };
            guard_msgs = arr;
            agg.resetForRetry();
            continue;
        }
        if (job.err) |err| {
            // Hard transport failure / Esc cancel / TTFT kill before any
            // event.
            free_tools(alloc, &agg);
            return err;
        }
        if (agg.saw_error) |e| {
            free_tools(alloc, &agg);
            return e;
        }
        break;
    }

    var blocks: std.ArrayList(llm.ContentBlock) = .empty;
    errdefer blocks.deinit(alloc);
    // Reasoning-stream marker out for the caller: a thinking-only response
    // (reasoning deltas, zero content) gets a distinct diagnosis.
    had_thinking.* = had_thinking.* or agg.thinking_shown;
    if (agg.text.items.len > 0) {
        const t = try alloc.dupe(u8, agg.text.items);
        try blocks.append(alloc, .{ .text = t });
    }
    for (agg.tools.items) |tu| {
        try blocks.append(alloc, .{ .tool_use = tu });
    }

    // Success: flush the trailing partial line (region-aware — the region
    // stays up; the agent loop keeps printing above it or ends it). No
    // teardown here: the old regionEnd+"\n" was per-generation; the region
    // is now turn-scoped.
    if (agg.line_buf.items.len > 1) {
        agg.line_buf.append(alloc, '\n') catch {};
        agg.flushLine();
    }
    return .{
        .content = try blocks.toOwnedSlice(alloc),
        .usage = agg.usage,
        .stop_reason = agg.stop_reason,
        .truncated_calls = agg.truncated_calls,
        .malformed_calls = agg.malformed_calls,
        // Time to first token: first non-tick stream event minus request
        // start; -1 when the gateway never sent one (error/empty).
        .ttft_ms = if (agg.first_event_ms != 0) agg.first_event_ms - agg.req_t0 else -1,
    };
}

/// 一次泵：起 worker 线程跑 provider 的流式读取，本线程当 UI 循环把事件排干。
/// 返回 streamCb 的错误（null = 没有）；provider 的错误经 job.err 上报。
/// `guard_budget` 非空时，估算的思考量一到预算就请求取消——先置
/// job.guard_cut 再 requestCancel，provider 那边看到的只是一次取消。
fn pumpOnce(
    job: *StreamJob,
    prov: llm.Provider,
    cron: ?*task_mod.CronScheduler,
    msgs: []const llm.Message,
    opts: llm.provider.CompleteOptions,
    agg: *StreamAgg,
    r: ?*std.Io.Reader,
    w: *std.Io.Writer,
    guard_budget: ?u32,
) ?anyerror {
    var cb_err: ?anyerror = null;
    const th = std.Thread.spawn(.{}, StreamJob.pump, .{ job, prov, msgs, opts }) catch null;
    if (th) |t| {
        t.detach(); // joined logically below by waiting for done
        ui: while (true) {
            // 1) Drain events into the aggregator (pure processing —
            //    streamCb no longer touches stdin).
            while (job.queue.pop()) |ev| {
                streamCb(@ptrCast(agg), ev) catch |err| {
                    cb_err = err;
                    job.cancel.store(true, .release);
                    break :ui;
                };
                job.release(ev);
            }
            if (job.isDone()) break :ui;
            // 思考护栏（流式截断）：思考进行中就中止本轮。
            if (guard_budget) |budget| {
                if (agg.reasoning_est >= budget) {
                    job.guard_cut = true;
                    job.requestCancel();
                }
            }
            // 2) Stdin: 100ms slice. Bytes edit the persistent editor
            //    (editorLiveKey drains everything available); a quiet
            //    slice ticks the status row.
            if (r) |rr| {
                const n = termio.pollInput(100);
                if (n == 1) {
                    if (lineinput.editorLiveKey(rr, w)) {
                        job.requestCancel();
                    }
                } else if (n == 0) {
                    // Quiet slice: cron tasks (same starvation fix as
                    // the tool-phase loop) + the status tick.
                    if (cron) |cp| cp.drainDue();
                    streamCb(@ptrCast(agg), .tick) catch {};
                }
            } else {
                // No reader (non-interactive): wait for the pump.
                util_time.sleepMs(50);
            }
        }
        // Wait for the pump to land (cancellation needs it to notice
        // the flag and exit; the queue may still receive its last
        // events — drain them without processing on the error path).
        while (!job.isDone()) {
            while (job.queue.pop()) |ev| {
                if (cb_err == null) {
                    streamCb(@ptrCast(agg), ev) catch |err| {
                        cb_err = err;
                        job.requestCancel();
                    };
                }
                job.release(ev);
            }
            util_time.sleepMs(10);
        }
        job.adoptErrDetail();
    } else {
        // No thread available: degrade to the synchronous pump (no
        // live editing, no cut — same shape as before P2).
        prov.stream(msgs, opts, @ptrCast(agg), streamCb) catch |err| {
            job.err = err;
        };
    }
    return cb_err;
}

test "toolArgSummary picks the informative field and caps length" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cmd = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"command\":\"ls -la /tmp\"}", .{});
    try std.testing.expectEqualStrings("(ls -la /tmp)", toolArgSummary(a, "Bash", cmd));

    const path = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"path\":\"/etc/hosts\"}", .{});
    try std.testing.expectEqualStrings("(/etc/hosts)", toolArgSummary(a, "FileRead", path));

    // Empty object: nothing to show.
    const empty = try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{});
    try std.testing.expectEqualStrings("", toolArgSummary(a, "ToolSearch", empty));

    // Long command gets the ellipsis cap.
    const longv = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"command\":\"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\"}", .{});
    const out = toolArgSummary(a, "Bash", longv);
    try std.testing.expect(std.mem.endsWith(u8, out, "…)"));
}

test "printToolCallPreview: short inline untruncated, long becomes header+full body" {
    // 显式设档（key 是新默认；长参数展开行为属于 full/brief 档）。
    tools.tool_display.store(@backingInt(tools.DisplayLevel.full), .monotonic);
    defer tools.tool_display.store(@backingInt(tools.DisplayLevel.key), .monotonic);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    // Short: single inline line, the full command visible.
    var o1: std.json.ObjectMap = .empty;
    defer o1.deinit(std.testing.allocator);
    try o1.put(std.testing.allocator, "command", .{ .string = "ls -la" });
    printToolCallPreview(&aw.writer, std.testing.allocator, "Bash", .{ .object = o1 });
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "⏺") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "(ls -la)") != null);

    // Long (>96): header line, then the FULL command indented — the old
    // 80-col cut showed "(cd ~/… && grep …)" and nothing more.
    const long_cmd = "cd ~/temp/chat/algorithms/build/04-ds && grep -rn \"^- \\[ \\]\" README.md TODO.md NOTES.md docs/ 2>/dev/null | head -20";
    var o2: std.json.ObjectMap = .empty;
    defer o2.deinit(std.testing.allocator);
    try o2.put(std.testing.allocator, "command", .{ .string = long_cmd });
    aw.clearRetainingCapacity();
    printToolCallPreview(&aw.writer, std.testing.allocator, "Bash", .{ .object = o2 });
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "| head -20") != null); // tail visible
    try std.testing.expect(std.mem.indexOf(u8, out, "\n  cd ~/temp/chat") != null); // indented body

    // key 档：长命令也只出单行（首行截 96 + …），无 body 展开。
    tools.tool_display.store(@backingInt(tools.DisplayLevel.key), .monotonic);
    aw.clearRetainingCapacity();
    printToolCallPreview(&aw.writer, std.testing.allocator, "Bash", .{ .object = o2 });
    const key_out = aw.written();
    // 单行形态 = "⏺ Bash" 头 + "(首行截 96…)" 参数段（两段之间隔着
    // reset/dim 转义码，与 inline 分支同款——断言分段找，别连写）。
    try std.testing.expect(std.mem.indexOf(u8, key_out, "⏺ Bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, key_out, "(cd ~/temp/chat") != null);
    try std.testing.expect(std.mem.indexOf(u8, key_out, "…)") != null); // capped with ellipsis
    try std.testing.expect(std.mem.indexOf(u8, key_out, "\n  cd ~/temp/chat") == null); // no body
}

test "StreamAgg TTFT: ticks never count, the first real event does" {
    // first_event_ms drives CompleteResponse.ttft_ms (= first event −
    // req_t0). A tick is the UI loop's clock, not gateway output — it must
    // leave the marker at 0 so a stalled gateway reports ttft n/a, not 0ms.
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const devnull = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer devnull.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(devnull, io, &wbuf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    var agg = StreamAgg{
        .alloc = alloc,
        .w = &aw.writer,
        .file_writer = &fw,
        .req_t0 = util_time.nowMillis(),
        .last_event_ms = util_time.nowMillis(),
    };
    defer agg.deinit();

    try streamCb(@ptrCast(&agg), .tick);
    try streamCb(@ptrCast(&agg), .tick);
    try std.testing.expectEqual(@as(i64, 0), agg.first_event_ms); // ticks ignored

    util_time.sleepMs(15);
    try streamCb(@ptrCast(&agg), .{ .content_delta = "hi" }); // no newline: nothing flushes
    try std.testing.expect(agg.first_event_ms != 0);
    try std.testing.expect(agg.first_event_ms >= agg.req_t0 + 15);
    const first = agg.first_event_ms;
    util_time.sleepMs(5);
    try streamCb(@ptrCast(&agg), .{ .content_delta = "!" });
    try std.testing.expectEqual(first, agg.first_event_ms); // first only
}
