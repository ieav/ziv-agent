//! M6 Hooks（harness-efficiency-plan §5 P2 简版）：Pre/PostToolUse 外部
//! 钩子——让用户脚本在工具调用前后插一脚（guard / lint / 记账）。
//!
//! 配置（settings.json，用户级与项目级同权限规则）：
//!   "hooks": {
//!     "PreToolUse":  [{"matcher": "Bash",    "command": "./guard.sh"}],
//!     "PostToolUse": [{"matcher": "FileEdit","command": "make lint"}]
//!   }
//!
//! 语义（对齐 CC 已验证的 UX，保持最小面）：
//!   · matcher 精确匹配工具名；空/省略 = 全部工具
//!   · command 经 /bin/sh -c 执行，cwd = 当前目录，10s 超时强杀
//!   · stdin 喂 JSON：{"tool": 名, "input": 原参数}（Post 另带 "output"）
//!   · PreToolUse 退出码：0 = 放行；2 = 阻断（stderr 摘要作为
//!     tool_result 回给模型，模型可改道重试）；其他非零 = 非阻断（记日志）
//!   · PostToolUse 退出码忽略（失败只记日志——钩子不许破坏回合）
//!
//! 接入点（三个工具执行口全走这里）：orchestration.executeToolCall
//! （REPL 回合）、subagent.executeWhitelisted（无头/oneshot）、
//! /run 直达命令。顺序恒定：权限判定 → PreToolUse → 执行 → PostToolUse。
//!
//! 线程模型：active 配置是回合边界换装的全局（与 skills gate 同模式）——
//! REPL 主线程仅在回合之间 setConfig；执行线程（并行工具波次、子代理
//! worker）只读。回合中不存在换装窗口。

const std = @import("std");
const winproc = @import("../util/winproc.zig");
const builtin = @import("builtin");
const wincompat = @import("../util/wincompat.zig");
const json_helpers = @import("../util/json_helpers.zig");
const logger = @import("../util/log.zig");
const util_time = @import("../util/time.zig");

pub const HOOK_TIMEOUT_MS: i64 = 10_000;
/// stdin 载荷上限：FileWrite 的 content 可能极大，喂给钩子的只是参数
/// 快照——超限截尾并标记（钩子需要全量就该自己去读文件）。
const PAYLOAD_CAP: usize = 32 * 1024;
const STDERR_CAP: usize = 4 * 1024;
const STDOUT_CAP: usize = 16 * 1024;

pub const HookOrigin = enum { user_settings, project_settings, local_settings, session };

pub const HookEntry = struct {
    matcher: []const u8 = "",
    command: []const u8 = "",
    /// 这条钩子来自哪一层配置（2026-12-15；三层的钩子是**合并**的）。保存
    /// 用户层时只写 origin_layer == .user_settings 的。
    origin_layer: HookOrigin = .user_settings,
};

pub const HookConfig = struct {
    pre: []const HookEntry = &.{},
    post: []const HookEntry = &.{},
    /// T5.1 生命周期事件（2026-11-19）：Stop（回合收尾；exit 2 = 阻止
    /// 收工，REPL 注入续跑指令）、PreCompact（压缩前，best-effort）、
    /// SessionStart（启动完成后，best-effort）。生命周期事件没有工具名
    /// 可匹配——matcher 恒留空（全跑），配置里写了也忽略。
    stop: []const HookEntry = &.{},
    pre_compact: []const HookEntry = &.{},
    session_start: []const HookEntry = &.{},
};

/// 当前生效配置（回合边界换装；执行线程只读）。
var active: HookConfig = .{};

pub fn setConfig(cfg: HookConfig) void {
    active = cfg;
}

pub fn configLoaded() bool {
    return active.pre.len > 0 or active.post.len > 0 or
        active.stop.len > 0 or active.pre_compact.len > 0 or active.session_start.len > 0;
}

fn entryMatches(entry: HookEntry, tool_name: []const u8) bool {
    return entry.matcher.len == 0 or std.mem.eql(u8, entry.matcher, tool_name);
}

const HookRun = struct {
    code: i32,
    stderr: []u8,
    timed_out: bool,
};

/// PreToolUse：null = 放行；返回 = 阻断消息（caller 持有，alloc 分配）。
/// 匹配的钩子依序全跑；任一 exit 2 即阻断（首个阻断者的 stderr 生效）。
pub fn preToolUse(alloc: std.mem.Allocator, io: std.Io, tool_name: []const u8, input: ?std.json.Value) ?[]u8 {
    if (active.pre.len == 0) return null;
    for (active.pre) |entry| {
        if (!entryMatches(entry, tool_name)) continue;
        const payload = buildPayload(alloc, tool_name, input, null);
        defer alloc.free(payload);
        const run = runHook(alloc, io, entry.command, payload, HOOK_TIMEOUT_MS);
        defer alloc.free(run.stderr);
        if (run.timed_out) {
            logger.warning("hook PreToolUse[{s}] timed out (>{d}ms) — non-blocking", .{ entry.command, HOOK_TIMEOUT_MS });
            // 语义不变（放行），但必须在界面上留痕（2026-12-14，TODO P60 B2）：
            // 一个写坏的防护钩子此前只有 ziv.log 里的一行——用户以为拦着，其实
            // 每次都放行。
            hookNotice("PreToolUse[{s}] 超时（>{d}ms），已放行——这个钩子没有起到防护作用", .{ entry.command, HOOK_TIMEOUT_MS });
            continue;
        }
        if (run.code == 2) {
            const msg = alloc.print("blocked by PreToolUse hook ({s}): {s}", .{ entry.command, run.stderr }) catch
                return null; // OOM：放行比误阻断安全
            return msg;
        }
        if (run.code != 0) {
            logger.warning("hook PreToolUse[{s}] exit {d} (non-blocking): {s}", .{ entry.command, run.code, run.stderr });
            if (run.code < 0) {
                // 退出码 -1 = 没能启动，或者被信号打死。
                hookNotice("PreToolUse[{s}] 没能启动或被信号终止（{s}），已放行", .{ entry.command, singleLine(run.stderr) });
            } else {
                hookNotice("PreToolUse[{s}] 退出码 {d}（只有 2 才拦截），已放行——这个钩子多半写坏了", .{ entry.command, run.code });
            }
        }
    }
    return null;
}

/// 主线程打印的提示队列（2026-12-14，TODO P60 B2 起用于钩子异常；2026-12-15
/// 起带标签、通用化——MCP 的超时 / 重连结果也走这里）。产生方可能在工具
/// 线程上（子代理 / 并行批次 / MCP 调用），那里没有可以安全写的终端——先攒
/// 在这里，主线程在提示符循环顶取走打印（repl 调 takeNotices）。同标签 +
/// 同文本只留一份；满了丢新的。
pub const NOTICE_MAX: usize = 8;
pub const NOTICE_BYTES: usize = 320;
pub const Notice = struct {
    /// 方括号里的一行小标题（静态字面量），如「钩子异常」「MCP」。
    tag: []const u8,
    text: []u8, // alloc 持有
};

var notice_locked = std.atomic.Value(bool).init(false);
var notices: [NOTICE_MAX][NOTICE_BYTES]u8 = undefined;
var notice_tags: [NOTICE_MAX][]const u8 = undefined;
var notice_lens: [NOTICE_MAX]usize = @splat(0);
var notice_count: usize = 0;

fn singleLine(text: []const u8) []const u8 {
    const cut = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    return text[0..@min(cut, 160)];
}

pub fn pushNotice(tag: []const u8, comptime fmt: []const u8, args: anytype) void {
    // 放不下就截断，不整条丢（钩子命令常常很长；`std.mem.print` 放不下是
    // 返回 NoSpaceLeft，不是截断——审查发现）。
    var buf: [NOTICE_BYTES]u8 = undefined;
    var fw = std.Io.Writer.fixed(&buf);
    fw.print(fmt, args) catch {};
    const text = buf[0..fw.end];
    while (notice_locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    defer notice_locked.store(false, .release);
    for (notices[0..notice_count], notice_tags[0..notice_count], notice_lens[0..notice_count]) |n, tag0, len| {
        if (tag0.ptr == tag.ptr and std.mem.eql(u8, n[0..len], text)) return; // 同一条不重复刷屏
    }
    if (notice_count == NOTICE_MAX) return;
    const i = notice_count;
    @memcpy(notices[i][0..text.len], text);
    notice_tags[i] = tag;
    notice_lens[i] = text.len;
    notice_count += 1;
}

/// 钩子异常（PreToolUse 超时 / 起不来 / 非 2 的非零退出——都是放行）。
fn hookNotice(comptime fmt: []const u8, args: anytype) void {
    pushNotice("钩子异常", fmt, args);
}

/// 主线程取走全部待显示的提示（alloc 拥有每一行的 text；用完调 freeNotices）。
/// 没有就返回 null。
pub fn takeNotices(alloc: std.mem.Allocator) ?[]Notice {
    while (notice_locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    defer notice_locked.store(false, .release);
    if (notice_count == 0) return null;
    const out = alloc.alloc(Notice, notice_count) catch return null;
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |n| alloc.free(n.text);
        alloc.free(out);
    }
    while (filled < notice_count) : (filled += 1) {
        out[filled] = .{ .tag = notice_tags[filled], .text = alloc.dupe(u8, notices[filled][0..notice_lens[filled]]) catch return null };
    }
    notice_count = 0;
    return out;
}

pub fn freeNotices(alloc: std.mem.Allocator, list: []Notice) void {
    for (list) |n| alloc.free(n.text);
    alloc.free(list);
}

/// 测试用：清空。
pub fn clearNoticesForTest() void {
    while (notice_locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    defer notice_locked.store(false, .release);
    notice_count = 0;
}

/// PostToolUse：全部 best-effort，任何失败只记日志。
pub fn postToolUse(alloc: std.mem.Allocator, io: std.Io, tool_name: []const u8, input: ?std.json.Value, output: []const u8) void {
    if (active.post.len == 0) return;
    for (active.post) |entry| {
        if (!entryMatches(entry, tool_name)) continue;
        const payload = buildPayload(alloc, tool_name, input, output);
        defer alloc.free(payload);
        const run = runHook(alloc, io, entry.command, payload, HOOK_TIMEOUT_MS);
        defer alloc.free(run.stderr);
        if (run.timed_out) {
            logger.warning("hook PostToolUse[{s}] timed out (>{d}ms)", .{ entry.command, HOOK_TIMEOUT_MS });
        } else if (run.code != 0) {
            logger.warning("hook PostToolUse[{s}] exit {d}: {s}", .{ entry.command, run.code, run.stderr });
        }
    }
}

/// 钩子载荷：{"tool":名,"input":<原参数 JSON>}（Post 另带 "output"）。
/// input 超 PAYLOAD_CAP 时整体换成截断标记——宁可少喂也不喂半截 JSON
/// （钩子解析必炸）。序列化失败 → "null"（钩子仍跑，只是看不到参数）。
fn buildPayload(alloc: std.mem.Allocator, tool_name: []const u8, input: ?std.json.Value, output: ?[]const u8) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;

    var in_buf: std.ArrayList(u8) = .empty;
    defer in_buf.deinit(alloc);
    var in_json: []const u8 = "null";
    if (input) |v| {
        if (json_helpers.serialize(alloc, v)) |s| {
            defer alloc.free(s);
            if (s.len > PAYLOAD_CAP) {
                in_buf.print(alloc, "{{\"_payload_truncated\":true,\"bytes\":{d}}}", .{s.len}) catch {};
            } else {
                in_buf.appendSlice(alloc, s) catch {};
            }
            in_json = in_buf.items;
        } else |_| {}
    }

    std.Io.Writer.print(w, "{{\"tool\":\"{s}\",\"input\":{s}", .{ tool_name, in_json }) catch return "{}";
    if (output) |out| {
        const out_cut = if (out.len > PAYLOAD_CAP) out[0..PAYLOAD_CAP] else out;
        std.Io.Writer.writeAll(w, ",\"output\":\"") catch return "{}";
        appendEscaped(w, out_cut);
        std.Io.Writer.writeAll(w, "\"") catch return "{}";
    }
    std.Io.Writer.writeAll(w, "}") catch return "{}";
    return alloc.dupe(u8, aw.written()) catch "{}";
}

/// JSON 字符串转义（output 是原始文本，不转义会产生非法 JSON）。
fn appendEscaped(w: *std.Io.Writer, s: []const u8) void {
    for (s) |c| {
        switch (c) {
            '"' => std.Io.Writer.writeAll(w, "\\\"") catch return,
            '\\' => std.Io.Writer.writeAll(w, "\\\\") catch return,
            '\n' => std.Io.Writer.writeAll(w, "\\n") catch return,
            '\r' => std.Io.Writer.writeAll(w, "\\r") catch return,
            '\t' => std.Io.Writer.writeAll(w, "\\t") catch return,
            else => {
                if (c < 0x20) {
                    var eb: [8]u8 = undefined;
                    const e = std.mem.print(&eb, "\\u{x:0>4}", .{c}) catch continue;
                    std.Io.Writer.writeAll(w, e) catch return;
                } else {
                    std.Io.Writer.writeByte(w, c) catch return;
                }
            },
        }
    }
}

/// 同步跑一个钩子：写 stdin → 双管道排水 → WNOHANG 轮询到退出或超时
/// （超时 SIGKILL，bash 工具同款纪律，只是钩子不需要进程组——命令
/// 预期短小，孤儿子进程风险由钩子作者自负）。
fn runHook(alloc: std.mem.Allocator, io: std.Io, command: []const u8, payload: []const u8, timeout_ms: i64) HookRun {
    const child = std.process.spawn(io, .{
        .argv = if (builtin.os.tag == .windows)
            &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command }
        else
            &.{ "/bin/sh", "-c", command },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch return .{ .code = -1, .stderr = alloc.dupe(u8, "hook spawn failed") catch "", .timed_out = false };
    winproc.track(child.id);
    const pid: i32 = blk: {
        const raw = child.id orelse {
            if (child.stdout) |f| f.close(io);
            if (child.stderr) |f| f.close(io);
            return .{ .code = -1, .stderr = alloc.dupe(u8, "hook spawn: no pid") catch "", .timed_out = false };
        };
        // posix: pid_t; windows: process HANDLE — store either as i64-ish
        // for killOne/waitpid bookkeeping (L2 wires Job Objects properly).
        break :blk if (builtin.os.tag == .windows) @intCast(@intFromPtr(raw)) else raw;
    };

    // stdin：载荷可能超过管道缓冲（input 与 output 各 ≤32 KiB，output 还要
    // 过 JSON 转义、控制字符可膨胀 ×6；macOS 管道默认 16 KiB）——原先的
    // 阻塞写发生在超时循环**之前**，钩子不读 stdin 时工具线程挂死、10s
    // 强杀永远轮不到（2026-12-20）。改：写放独立线程与轮询并行；超时杀
    // 进程令读端关闭、写线程以 EPIPE 解除。无线程可用退化同步写（旧行为）。
    var stdin_write: StdinWrite = undefined;
    var stdin_t: ?std.Thread = null;
    if (child.stdin) |f| {
        stdin_write = .{ .file = f, .payload = payload, .io = io };
        stdin_t = std.Thread.spawn(.{}, StdinWrite.run, .{&stdin_write}) catch null;
        if (stdin_t == null) stdin_write.run();
    }

    var out_drain = PipeDrain{ .alloc = alloc, .io = io, .file = child.stdout.?, .cap = STDOUT_CAP };
    var err_drain = PipeDrain{ .alloc = alloc, .io = io, .file = child.stderr.?, .cap = STDERR_CAP };
    const out_t = std.Thread.spawn(.{}, PipeDrain.run, .{&out_drain}) catch null;
    if (out_t == null) out_drain.run();
    const err_t = std.Thread.spawn(.{}, PipeDrain.run, .{&err_drain}) catch null;
    if (err_t == null) err_drain.run();

    // WNOHANG 轮询：每 25ms 看一眼，超时 SIGKILL 后阻塞收割。
    const deadline = util_time.nowMillis() + timeout_ms;
    var status: c_int = 0;
    var timed_out = false;
    if (builtin.os.tag == .windows) {
        // One shot: wait up to the deadline, kill+reap on timeout.
        const handle: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @intCast(pid)));
        const wait_ms: u32 = @intCast(@max(deadline - util_time.nowMillis(), 0));
        const wr = wincompat.win32.waitFor(handle, wait_ms);
        if (wr != 0) { // WAIT_TIMEOUT == 0x102; anything else treat as timeout path
            timed_out = true;
            wincompat.killOne(pid);
            _ = wincompat.win32.waitFor(handle, 5000);
        }
        var exit_code: std.os.windows.DWORD = 0;
        if (@backingInt(wincompat.win32.exitCode(handle, &exit_code)) != 0) status = @intCast(exit_code);
    } else while (true) {
        const r = std.c.waitpid(pid, &status, std.posix.W.NOHANG);
        if (r == pid) break;
        if (util_time.nowMillis() > deadline) {
            timed_out = true;
            wincompat.killOne(pid);
            _ = std.c.waitpid(pid, &status, 0);
            break;
        }
        sleepMs(25);
    }
    // 收割后管道正常 EOF；残留持写端的孤儿子进程 → 有界宽限再强停
    // 排水线程（bash 工具同款收尾）。stdin 写线程同理解除（超时路径上
    // 进程已杀、读端已关，EPIPE/EOF 让它退出）。
    if (stdin_t) |t| t.join();
    const t0 = util_time.nowMillis();
    while (!(out_drain.done.load(.acquire) and err_drain.done.load(.acquire)) and util_time.nowMillis() - t0 < 500) sleepMs(25);
    out_drain.stop.store(true, .release);
    err_drain.stop.store(true, .release);
    if (out_t) |t| t.join();
    if (err_t) |t| t.join();

    const ustatus: u32 = @bitCast(status);
    const code: i32 = if (builtin.os.tag == .windows)
        status // set directly from GetExitCodeProcess above
    else if (std.posix.W.IFEXITED(ustatus)) @intCast(std.posix.W.EXITSTATUS(ustatus)) else -1;
    // 管道读端由父进程持有——排水线程退出后必须 close（bash.zig 同款；
    // 漏关 = 每次钩子调用泄 2 个 fd，长会话最终 EMFILE）。
    out_drain.file.close(io);
    err_drain.file.close(io);
    return .{ .code = code, .stderr = err_drain.buf.toOwnedSlice(alloc) catch "", .timed_out = timed_out };
}

/// bash.zig PipeDrain 的精简版：poll 就绪 + peek/toss，容量封顶即停。
/// 钩子的 stdin 载荷写（2026-12-20）：独立线程跑，避免大载荷 × 不读
/// stdin 的钩子把工具线程卡在超时循环之前。EPIPE 吞掉——`exit 2` 不读
/// stdin 的钩子是合法形态，写完即关。
const StdinWrite = struct {
    file: std.Io.File,
    payload: []const u8,
    io: std.Io,

    fn run(self: *@This()) void {
        var wb: [8192]u8 = undefined;
        var fw = self.file.writer(self.io, &wb);
        std.Io.Writer.writeAll(&fw.interface, self.payload) catch {};
        std.Io.File.Writer.flush(&fw) catch {};
        self.file.close(self.io);
    }
};

const PipeDrain = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    cap: usize,
    buf: std.ArrayList(u8) = .empty,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *PipeDrain) void {
        defer self.done.store(true, .release);
        var rbuf: [4096]u8 = undefined;
        var fr = self.file.reader(self.io, &rbuf);
        const r = &fr.interface;
        const fd: i32 = if (builtin.os.tag == .windows) @intCast(@intFromPtr(self.file.handle)) else self.file.handle;
        while (!self.stop.load(.acquire)) {
            const n = wincompat.pollFd(fd, 100);
            if (n != 1) continue;
            const chunk = r.peekGreedy(1) catch break;
            if (chunk.len == 0) break;
            if (self.buf.items.len >= self.cap) break;
            const n2 = @min(chunk.len, self.cap - self.buf.items.len);
            self.buf.appendSlice(self.alloc, chunk[0..n2]) catch break;
            r.toss(n2);
        }
    }
};

fn sleepMs(ms: u32) void {
    wincompat.sleepMs(ms);
}

// ──── tests ────

fn testIo() std.Io.Threaded {
    return std.Io.Threaded.init(std.testing.allocator, .{});
}

test "entryMatches: empty matcher hits all, exact otherwise" {
    try std.testing.expect(entryMatches(.{ .matcher = "", .command = "x" }, "Anything"));
    try std.testing.expect(entryMatches(.{ .matcher = "Bash", .command = "x" }, "Bash"));
    try std.testing.expect(!entryMatches(.{ .matcher = "Bash", .command = "x" }, "FileRead"));
}

test "preToolUse: exit 2 blocks with stderr, exit 0 passes, matcher filters" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    const entries = [_]HookEntry{.{ .matcher = "Bash", .command = "echo BLOCK-REASON-X >&2; exit 2" }};
    setConfig(.{ .pre = &entries });
    defer setConfig(.{});

    const blocked = preToolUse(alloc, io_state.io(), "Bash", .null);
    try std.testing.expect(blocked != null);
    defer alloc.free(blocked.?);
    try std.testing.expect(std.mem.indexOf(u8, blocked.?, "BLOCK-REASON-X") != null);
    try std.testing.expect(std.mem.indexOf(u8, blocked.?, "blocked by PreToolUse hook") != null);

    // 非 Bash 工具：不匹配 → 放行。
    try std.testing.expect(preToolUse(alloc, io_state.io(), "FileRead", .null) == null);
}

test "preToolUse: exit 0 and non-2 failures are non-blocking" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    const entries = [_]HookEntry{.{ .matcher = "", .command = "exit 0" }};
    setConfig(.{ .pre = &entries });
    defer setConfig(.{});
    try std.testing.expect(preToolUse(alloc, io_state.io(), "Bash", null) == null);

    const noisy = [_]HookEntry{.{ .matcher = "", .command = "echo noise >&2; exit 1" }};
    setConfig(.{ .pre = &noisy });
    try std.testing.expect(preToolUse(alloc, io_state.io(), "Bash", null) == null);
}

test "a misbehaving PreToolUse hook still passes the tool AND leaves a visible notice (2026-12-14)" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    clearNoticesForTest();
    defer clearNoticesForTest();
    // 非 2 的非零退出：放行（语义不变），但界面上要留痕。
    const noisy = [_]HookEntry{.{ .matcher = "", .command = "echo noise >&2; exit 1" }};
    setConfig(.{ .pre = &noisy });
    defer setConfig(.{});
    try std.testing.expect(preToolUse(alloc, io_state.io(), "Bash", null) == null);
    try std.testing.expect(preToolUse(alloc, io_state.io(), "FileRead", null) == null);
    const lines = takeNotices(alloc) orelse return error.TestUnexpectedResult;
    defer freeNotices(alloc, lines);
    try std.testing.expectEqual(@as(usize, 1), lines.len); // 同一条只留一份，不刷屏
    try std.testing.expectEqualStrings("钩子异常", lines[0].tag);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "退出码 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].text, "已放行") != null);
    // 其它来源（MCP）的提示各带各的标签，互不去重。
    pushNotice("MCP", "server {s} reconnected", .{"fs"});
    const more = takeNotices(alloc) orelse return error.TestUnexpectedResult;
    defer freeNotices(alloc, more);
    try std.testing.expectEqual(@as(usize, 1), more.len);
    try std.testing.expectEqualStrings("MCP", more[0].tag);
    try std.testing.expect(takeNotices(alloc) == null); // 取过就空
    // 正常退出与 exit 2 都不算异常：没有提示。
    clearNoticesForTest();
    const ok = [_]HookEntry{.{ .matcher = "", .command = "exit 0" }};
    setConfig(.{ .pre = &ok });
    _ = preToolUse(alloc, io_state.io(), "Bash", null);
    const block = [_]HookEntry{.{ .matcher = "", .command = "exit 2" }};
    setConfig(.{ .pre = &block });
    const msg = preToolUse(alloc, io_state.io(), "Bash", null);
    if (msg) |m| alloc.free(m);
    try std.testing.expect(takeNotices(alloc) == null);
}

test "runHook: timeout kills and reports" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    const run = runHook(alloc, io_state.io(), "sleep 5", "{}", 120);
    defer alloc.free(run.stderr);
    try std.testing.expect(run.timed_out);
    // 挂起的钩子不阻断回合（preToolUse 视为非阻断失败）。
    const entries = [_]HookEntry{.{ .matcher = "", .command = "sleep 5" }};
    setConfig(.{ .pre = &entries });
    defer setConfig(.{});
    const blocked = preToolUse(alloc, io_state.io(), "Bash", null);
    try std.testing.expect(blocked == null);
}

test "runHook: hook receives valid JSON payload on stdin" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    // 带转义敏感内容的 output（引号/换行）——载荷必须仍是合法 JSON。
    const payload = buildPayload(alloc, "Bash", .null, "line1 \"quoted\"\nline2\t—");
    defer alloc.free(payload);
    const run = runHook(alloc, io_state.io(), "cat >&2", payload, HOOK_TIMEOUT_MS);
    defer alloc.free(run.stderr);
    try std.testing.expect(run.code == 0);
    // 钩子侧能直接被 jq/python 解析：用 ziv 自己的解析器回验。
    const parsed = json_helpers.parse(alloc, run.stderr) catch return error.PayloadNotJson;
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    try std.testing.expectEqualStrings("Bash", parsed.value.object.get("tool").?.string);
    const out = parsed.value.object.get("output").?.string;
    try std.testing.expect(std.mem.indexOf(u8, out, "\"quoted\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\n") != null);
}

test "postToolUse: smoke (no crash, config off = no-op)" {
    var io_state = testIo();
    defer io_state.deinit();
    const alloc = std.testing.allocator;
    postToolUse(alloc, io_state.io(), "FileRead", .null, "x"); // 无配置 → no-op
    const entries = [_]HookEntry{.{ .matcher = "FileRead", .command = "true" }};
    setConfig(.{ .post = &entries });
    defer setConfig(.{});
    postToolUse(alloc, io_state.io(), "FileRead", .null, "x");
}

// ── T5.1/T5.2 生命周期事件（2026-11-19）──────────────────────────────

/// Stop：回合收尾时触发。exit 2 = 阻止收工——返回 true，REPL 把续跑
/// 指令塞进 auto_submit（下一轮立即自动发送；连续续跑上限 2 防配置
/// 错误死循环，用户真实输入重置计数）。其余退出码 best-effort 记日志。
pub fn stopHook(alloc: std.mem.Allocator, io: std.Io) bool {
    if (active.stop.len == 0) return false;
    for (active.stop) |entry| {
        const payload = buildPayload(alloc, "Stop", null, null);
        defer alloc.free(payload);
        const run = runHook(alloc, io, entry.command, payload, HOOK_TIMEOUT_MS);
        defer alloc.free(run.stderr);
        if (run.timed_out) {
            logger.warning("hook Stop[{s}] timed out (>{d}ms)", .{ entry.command, HOOK_TIMEOUT_MS });
            continue;
        }
        if (run.code == 2) return true;
        if (run.code != 0) {
            logger.warning("hook Stop[{s}] exit {d}: {s}", .{ entry.command, run.code, run.stderr });
        }
    }
    return false;
}

/// PreCompact：任何一条压缩路径动手之前触发——摘要式（compactHistoryKeep：
/// 自动梯子的三档 + /compact 手动）、φ 截断（compactHistoryPhi：/compact phi）、
/// 自动梯子的 φ+slim 兜底（maybeCompact）、上下文溢出应急（repl）。没什么可压
/// 不触发。best-effort——钩子失败 / 超时不影响压缩。
pub fn preCompactHook(alloc: std.mem.Allocator, io: std.Io) void {
    if (active.pre_compact.len == 0) return;
    for (active.pre_compact) |entry| {
        const payload = buildPayload(alloc, "PreCompact", null, null);
        defer alloc.free(payload);
        const run = runHook(alloc, io, entry.command, payload, HOOK_TIMEOUT_MS);
        defer alloc.free(run.stderr);
        if (run.timed_out) {
            logger.warning("hook PreCompact[{s}] timed out (>{d}ms)", .{ entry.command, HOOK_TIMEOUT_MS });
        } else if (run.code != 0) {
            logger.warning("hook PreCompact[{s}] exit {d}: {s}", .{ entry.command, run.code, run.stderr });
        }
    }
}

/// SessionStart：启动完成后触发（banner/存储就绪、主循环之前）。
pub fn sessionStartHook(alloc: std.mem.Allocator, io: std.Io) void {
    if (active.session_start.len == 0) return;
    for (active.session_start) |entry| {
        const payload = buildPayload(alloc, "SessionStart", null, null);
        defer alloc.free(payload);
        const run = runHook(alloc, io, entry.command, payload, HOOK_TIMEOUT_MS);
        defer alloc.free(run.stderr);
        if (run.timed_out) {
            logger.warning("hook SessionStart[{s}] timed out (>{d}ms)", .{ entry.command, HOOK_TIMEOUT_MS });
        } else if (run.code != 0) {
            logger.warning("hook SessionStart[{s}] exit {d}: {s}", .{ entry.command, run.code, run.stderr });
        }
    }
}
