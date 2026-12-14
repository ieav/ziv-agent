/// Bash tool — shell command execution.
/// Hard timeout (default 30s, clampable to 300s, 0 = unlimited), optional
/// working_directory, per-stream output caps, and whole-process-GROUP kill
/// on timeout. std.process.run kills only the direct child (/bin/sh), so a
/// compound command's grandchildren (`printf x; sleep 60`) survived as
/// orphans after the timeout — the child now runs in its own process group
/// (setpgid via SpawnOptions.pgid) and the watchdog kills the entire group.
const std = @import("std");
const winproc = @import("../util/winproc.zig");
const builtin = @import("builtin");
const wincompat = @import("../util/wincompat.zig");
const registry = @import("registry.zig");
const util_time = @import("../util/time.zig");
const cancel = @import("../util/cancel.zig");
const cleanup = @import("../util/cleanup.zig");
const logger = @import("../util/log.zig");
const bg_tasks = @import("bg_tasks.zig");

/// Hard ceiling for one command; explicit timeouts clamp to this.
const MAX_TIMEOUT_S: i64 = 300;
/// Applied when the caller does not specify a timeout.
const DEFAULT_TIMEOUT_S: i64 = 30;
/// 两段式终止宽限（2026-12-08）：超时先发 SIGTERM 让进程组清理锁文件并
/// flush stdout，宽限期满仍未退出再升级 SIGKILL；Esc 取消给短宽限兼顾响应。
const SIGTERM_GRACE_MS: i64 = 1500;
const CANCEL_GRACE_MS: i64 = 500;
/// Grace for the pipe readers after the shell is reaped: an in-group
/// descendant holding the write-end gets group-killed; if EOF STILL
/// hasn't arrived by the end of this window the readers are forced off
/// the pipe (2026-11-06: /tmp/ziv_check_mpmc_queue held the write-end
/// forever and the tool call never returned).
const PIPE_EOF_GRACE_MS: i64 = 1000;

/// 前台裸 sleep 护栏（B1，2026-11-13）：glm 曾用 ` sleep 240;` 在前台
/// 空等 4 分钟——整轮阻塞、零产出。等待/轮询该走 run_in_background +
/// 短间隔检查；失败退避该用一次短 sleep 重试。只拦「整条命令就是
/// sleep N」的裸形态（strip 空白与结尾分号后）；复合命令（&& 链中
/// 停顿）、`sleep $VAR`、GNU 后缀（240s/5m）等变体不拦——默认 30s
/// 超时对它们兜底。
const FOREGROUND_SLEEP_CAP_S: i64 = 20;

/// 整条命令就是一个裸 sleep 时返回其秒数，否则 null。仅纯数字形态。
fn bareSleepSeconds(command: []const u8) ?i64 {
    var s = std.mem.trim(u8, command, " \t\r\n;");
    if (!std.mem.startsWith(u8, s, "sleep")) return null;
    s = std.mem.trim(u8, s["sleep".len..], " \t");
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, s, 10) catch null;
}

/// Live tool groups (spawn → reap window), so ziv's EXIT can group-kill
/// them: a session death mid-Bash used to orphan the whole tree (the
/// mpmc_serial ×4 incident burned ~4 cores for 1h14m after the owning
/// ziv died — the groups stayed running, reparented to launchd).
/// Lock-free fixed slots; the races are benign (worst case a sweep
/// re-kills an ESRCH pid). A descendant that setsid's out of BOTH the
/// group and the ppid tree stays unreachable — documented limit.
const ActiveGroups = struct {
    const N = 16;
    var slots: [N]std.atomic.Value(i32) = @splat(std.atomic.Value(i32).init(0));

    fn put(pid: i32) void {
        for (&slots) |*s| {
            if (s.cmpxchgStrong(0, pid, .acq_rel, .monotonic) == null) return;
        }
    }

    fn take(pid: i32) void {
        for (&slots) |*s| {
            if (s.load(.acquire) == pid) {
                s.store(0, .release);
                return;
            }
        }
    }

    fn killAll() void {
        for (&slots) |*s| {
            const pid = s.load(.acquire);
            if (pid > 0) {
                wincompat.killGroup(pid);
                wincompat.killOne(pid);
            }
        }
    }
};

var cleanup_registered = false;

fn ensureCleanupRegistered() void {
    if (cleanup_registered) return;
    cleanup_registered = true;
    cleanup.register("bash-tool-groups", ActiveGroups.killAll) catch {};
}
/// Output capture ceiling per stream. finishToolCall truncates tool results
/// to 48 KiB for history anyway — 256 KiB headroom is plenty for display
/// while a runaway producer (`yes`, `cat /dev/zero`) cannot OOM us.
const OUTPUT_LIMIT: usize = 256 * 1024;

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, io: std.Io) anyerror!registry.ToolResult {
    const command = getStringField(input, "command") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Error: 'command' field is required") catch "", .is_error = true };

    // Batch already cancelled (Esc) — don't even spawn. Ownership rule:
    // output transfers to history which FREES it — must be allocated,
    // never a literal (freeContentBlocks would free static memory).
    if (cancel.toolBatchCancelled()) {
        return registry.ToolResult{ .output = try alloc.dupe(u8, "cancelled by user (not run)"), .is_error = true, .expected_stop = true };
    }

    // timeout in seconds; 0 = unlimited, negative treated as 0.
    const timeout_s: i64 = @min(@max(getIntField(input, "timeout") orelse DEFAULT_TIMEOUT_S, 0), MAX_TIMEOUT_S);
    // P5 M1：后台任务——spawn 后立返任务号，不阻塞回合（见 bg_tasks）。
    const run_bg = getBoolField(input, "run_in_background") orelse false;
    // 前台裸长 sleep 拒绝（B1）：后台 sleep 是定时器语义，无害，不拦。
    // expected_stop 同 timeout 杀：设计内控制流，不得灌入错误率信号
    // （否则重试被拒的马拉松会被误诊「环境不稳定」，2026-11-06
    // 教训）；模型侧 is_error 语义不变，照样能看到引导文案。
    if (!run_bg) {
        if (bareSleepSeconds(command)) |secs| {
            if (secs > FOREGROUND_SLEEP_CAP_S) {
                const msg = try alloc.print("Foreground sleep of {d}s rejected: don't idle-wait a whole turn. To wait for a long process, pass run_in_background:true and check its output with short sleeps (<=10s); to back off after a failure, retry after one short sleep instead.", .{secs});
                return registry.ToolResult{ .output = msg, .is_error = true, .expected_stop = true };
            }
        }
    }

    // POSIX: /bin/sh -c. Windows: PowerShell (decision ① 2026-11-12).
    // argv-mode spawn passes the command VERBATIM as one argument — no
    // re-quoting layer between ziv and the shell (same model as posix).
    const shell_argv: []const []const u8 = if (builtin.os.tag == .windows)
        &.{ "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", command }
    else
        &.{ "/bin/sh", "-c", command };
    var spawn_opts: std.process.SpawnOptions = .{
        .argv = shell_argv,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    };
    // Own process group (posix): the watchdog can kill(-pgid) the whole
    // tree. Windows: winproc tracks the child in a Job Object (below).
    if (builtin.os.tag != .windows) spawn_opts.pgid = 0;
    // 目录护栏（2026-12-08 效率批 B）：非 null = 命令将在一个**不是项目目录**
    // 的现存目录里执行，结果首行标注实际执行目录。基准实测（val-auto-2 t1）：
    // 模型自己填了 working_directory "/home"——macOS 上该目录存在但是空的，
    // 测试输出 `Ran 0 tests … OK`（假通过），模型随后两次全盘 find（178 s vs
    // 24 s）。目录不存在有报错，存在但不对却是静默的；标注让模型一眼看出。
    var foreign_cwd: ?[]const u8 = null; // 借用 input 里的 dir_path
    if (getStringField(input, "working_directory")) |cwd| {
        // "cwd" / "." / "./" 都表示当前目录。2026-12-06 基准实测：模型按
        // schema 里 "default: current" 的措辞写了字面量 "cwd"，ziv 照字面
        // chdir 到一个叫 cwd 的目录，spawn 失败只报 error.FileNotFound——
        // 模型无从知道错在哪，白花 2–3 轮重试。
        const dir_path = std.mem.trim(u8, cwd, " \t");
        if (dir_path.len > 0 and
            !std.mem.eql(u8, dir_path, ".") and !std.mem.eql(u8, dir_path, "./") and
            !std.mem.eql(u8, dir_path, "cwd"))
        {
            // 先开一次：目录不存在时给出能自纠的报错，而不是 spawn 的裸错误码。
            var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch {
                // 报错里带上项目目录（2026-12-08）：模型此前只知道「不存在」，
                // 不知道自己其实在哪儿，下一轮往往再猜一个。
                var proj_buf: [std.fs.max_path_bytes]u8 = undefined;
                const msg = try alloc.print(
                    "working_directory '{s}' does not exist (the project directory is {s}; relative paths resolve against it). Omit working_directory to run in the project directory, or pass a real path",
                    .{ dir_path, projectDir(io, &proj_buf) },
                );
                return registry.ToolResult{ .output = msg, .is_error = true };
            };
            // 同一个目录的别名（绝对路径、符号链接）不算外来：比 inode。
            foreign_cwd = blk: {
                // statFile(".") 而不是 Dir.stat()：cwd 句柄是 AT_FDCWD，fstat 它是
                // EBADF（debug 下 std 直接 panic）。
                const opened = dir.statFile(io, ".", .{}) catch break :blk dir_path;
                const project = std.Io.Dir.cwd().statFile(io, ".", .{}) catch break :blk dir_path;
                break :blk if (std.meta.eql(opened.inode, project.inode)) null else dir_path;
            };
            dir.close(io);
            spawn_opts.cwd = .{ .path = dir_path };
        }
    }

    const child = std.process.spawn(io, spawn_opts) catch |err| {
        const msg = alloc.print("Failed to execute: {}", .{err}) catch return error.OutOfMemory;
        return registry.ToolResult{ .output = msg, .is_error = true };
    };
    // Windows tree governance: own Job Object per child (posix uses pgid).
    winproc.track(child.id);
    const pid: i32 = blk: {
        const raw = child.id orelse {
            // Spawn returned but no pid (already reaped) — nothing to run.
            if (child.stdout) |f| f.close(io);
            if (child.stderr) |f| f.close(io);
            return registry.ToolResult{ .output = alloc.dupe(u8, "Failed to execute: no child pid") catch "", .is_error = true };
        };
        // posix: pid_t; windows: HANDLE-as-int (killGroup seam handles it).
        break :blk if (builtin.os.tag == .windows) @intCast(@intFromPtr(raw)) else raw;
    };

    // 后台分支：交接管道给 bg_tasks（此后本函数不再触碰 child）。
    if (run_bg) {
        const id = bg_tasks.start(alloc, io, pid, child.stdout.?, child.stderr.?, command) catch |err| {
            wincompat.killGroup(pid); // 交接失败：回杀整组，不留孤儿
            if (child.stdout) |f| f.close(io);
            if (child.stderr) |f| f.close(io);
            const msg = switch (err) {
                error.TooManyBackgroundTasks => "Too many background tasks (8 running) — wait or stop one via /bg",
                else => "Failed to start background task",
            };
            return registry.ToolResult{ .output = try alloc.dupe(u8, msg), .is_error = true };
        };
        var where_buf: [std.fs.max_path_bytes + 64]u8 = undefined;
        const where: []const u8 = if (foreign_cwd) |fc|
            std.mem.print(&where_buf, "（在 {s} 执行——不是项目目录）", .{fc}) catch ""
        else
            "";
        // 日志路径按项目根锚定后的真实位置说（子目录会话不在 cwd 下）。
        var task_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        return registry.ToolResult{
            .output = try alloc.print("[后台任务 #{d} 已启动] {s}{s}\n输出: {s}/{d}.log · /bg 查看/停止", .{ id, command, where, @import("../util/zivroot.zig").sub(&task_dir_buf, "tasks"), id }),
        };
    }

    // Register the group so a ziv exit mid-command can kill it (see
    // ActiveGroups); deregistered right after the reap below.
    ensureCleanupRegistered();
    ActiveGroups.put(pid);

    // Drain both pipes on their own threads so a full pipe can never block
    // the child; the main thread blocks in waitpid until exit or group kill.
    var out_reader = PipeReader{ .alloc = alloc, .io = io, .file = child.stdout.? };
    var err_reader = PipeReader{ .alloc = alloc, .io = io, .file = child.stderr.? };
    const out_thread = std.Thread.spawn(.{}, PipeReader.run, .{&out_reader}) catch null;
    if (out_thread == null) out_reader.run();
    const err_thread = std.Thread.spawn(.{}, PipeReader.run, .{&err_reader}) catch null;
    if (err_thread == null) err_reader.run();

    var timed_out = std.atomic.Value(bool).init(false);
    var user_cancelled = std.atomic.Value(bool).init(false);
    var watch = Watchdog{
        .pid = pid,
        .deadline_ms = if (timeout_s == 0) 0 else util_time.nowMillis() + timeout_s * 1000, // 0 = no deadline
        .timed_out = &timed_out,
        .user_cancelled = &user_cancelled,
        .done = std.atomic.Value(bool).init(false),
    };
    const watch_thread = std.Thread.spawn(.{}, Watchdog.run, .{&watch}) catch null;

    var status: c_int = 0;
    if (builtin.os.tag == .windows) {
        const h: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @intCast(pid)));
        _ = wincompat.win32.waitFor(h, 0xFFFFFFFF);
        var ec: std.os.windows.DWORD = 0;
        if (@intFromEnum(wincompat.win32.exitCode(h, &ec)) != 0) status = @intCast(ec);
    } else {
        _ = std.c.waitpid(pid, &status, 0);
    }
    if (builtin.os.tag == .windows) winproc.untrack(child.id);
    ActiveGroups.take(pid);
    watch.done.store(true, .release);
    if (watch_thread) |t| t.join();

    // Shell reaped. Readers normally hit EOF at once; a descendant that
    // outlived the shell while holding the pipe WRITE-end (a backgrounded
    // child, still in-group) blocks the joins forever — kill the surviving
    // group (the holder dies → EOF), grace-wait, then force the readers
    // off the pipe and flag the truncation in the result.
    var pipe_forced = false;
    if (!readersDone(&out_reader, &err_reader)) {
        wincompat.killGroup(pid); // ESRCH when nothing survives — fine
        const t0 = util_time.nowMillis();
        while (!readersDone(&out_reader, &err_reader) and util_time.nowMillis() - t0 < PIPE_EOF_GRACE_MS) sleepMs(25);
        if (!readersDone(&out_reader, &err_reader)) {
            out_reader.stop.store(true, .release);
            err_reader.stop.store(true, .release);
            pipe_forced = true;
        }
    }

    if (out_thread) |t| t.join();
    if (err_thread) |t| t.join();
    out_reader.file.close(io);
    err_reader.file.close(io);

    defer out_reader.buf.deinit(alloc);
    defer err_reader.buf.deinit(alloc);

    // Own one combined buffer FIRST (RCA 链 D，2026-11-15)：三个"异常收
    // 尾"分支（超时/超帽）都不再从零内容开始——已捕获的部分输出一律保
    // 留，异常说明以标记追加。
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    if (foreign_cwd) |fc| {
        var proj_buf: [std.fs.max_path_bytes]u8 = undefined;
        out.print(alloc, "[ziv] 本命令在 {s} 执行——不是项目目录（{s}）；相对路径按前者解析。本意是项目目录就省略 working_directory。\n", .{ fc, projectDir(io, &proj_buf) }) catch {};
    }
    out.appendSlice(alloc, out_reader.buf.items) catch {};
    if (err_reader.buf.items.len > 0) {
        if (out.items.len > 0) out.append(alloc, '\n') catch {};
        out.appendSlice(alloc, err_reader.buf.items) catch {};
    }

    if (timed_out.load(.acquire)) {
        var preview_buf: [84]u8 = undefined;
        logger.warning("Bash timed out after {d}s (killed): {s}", .{ timeout_s, commandPreview(command, &preview_buf) });
        // D 第二层（实测）：原先 cat 大文件 = 读端到帽停读 → 写端堵满管
        // 道 → 30s 超时被杀 → 本分支把已捕获的 256 KiB 全部丢弃（零内容
        // + 纯等待）。读端已改转排水（PipeReader），有限写手毫秒级自然
        // 退出走超帽标记；仍超时的是无限写手（yes 类）——保留其已捕获
        // 部分。空输出场景维持原报错文案（既有测试/断言依赖）。
        if (out.items.len > 0) {
            const tm = try alloc.print("\n[ziv] 命令 {d}s 超时被杀——上方为已捕获输出（stdout {d} B，可能不完整）", .{ timeout_s, out_reader.buf.items.len });
            defer alloc.free(tm);
            out.appendSlice(alloc, tm) catch {};
        } else {
            out.clearRetainingCapacity();
            const tm2 = try alloc.print("Command timed out after {d}s and was killed: {s}", .{ timeout_s, command });
            defer alloc.free(tm2);
            out.appendSlice(alloc, tm2) catch {};
        }
        return registry.ToolResult{
            .output = try out.toOwnedSlice(alloc),
            .is_error = true,
            .expected_stop = true, // deliberate control flow, not instability
        };
    }
    if (user_cancelled.load(.acquire)) {
        return registry.ToolResult{
            .output = try alloc.print("Command cancelled by user (Esc) and was killed: {s}", .{command}),
            .is_error = true,
            .expected_stop = true,
        };
    }

    // D：超捕获帽保留部分内容 + 教学标记（窄化 / 落盘 + FileRead 分
    // 页）。is_error 维持退出码语义——输出超帽本身不是命令失败。
    const over_capture = out_reader.truncated or err_reader.truncated;
    if (over_capture) {
        const cm = try alloc.print("\n[ziv] 输出超过 {d} KiB 捕获帽被截断（上方为已捕获部分）。收窄输出（`| head -c 20000` / `| tail` / `| grep`），或落盘后分页：重定向到 /tmp/out.log 再用 FileRead 的 offset/limit 读", .{OUTPUT_LIMIT / 1024});
        defer alloc.free(cm);
        out.appendSlice(alloc, cm) catch {};
    }
    if (pipe_forced) {
        out.appendSlice(alloc, "\n[ziv] 输出管道被存活子进程占住，已强制断开（输出可能不完整）") catch {};
    }

    // POSIX wait status: bits 0-6 = signal (0 = exited), 8-15 = exit code.
    const exit_code: u8 = @intCast((status >> 8) & 0xff);
    const signaled = (status & 0x7f) != 0;
    return registry.ToolResult{
        .output = try out.toOwnedSlice(alloc),
        .is_error = signaled or exit_code != 0,
    };
}

/// 进程的当前（项目）目录，取不到给占位——只进报错/标注文案。
fn projectDir(io: std.Io, buf: *[std.fs.max_path_bytes]u8) []const u8 {
    return if (std.process.currentPath(io, buf)) |n| buf[0..n] else |_| "(unknown)";
}

/// Drains one pipe into a growable buffer until EOF, the capture cap, or
/// a force-stop. Reads are POLL-GATED (200ms cadence) so the main thread
/// can break a reader off a pipe whose write-end is held forever by an
/// escaped descendant — a blocking read here was unbreakable.
const PipeReader = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    buf: std.ArrayList(u8) = .empty,
    truncated: bool = false,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *PipeReader) void {
        defer self.done.store(true, .release);
        var rbuf: [8192]u8 = undefined;
        var fr = self.file.reader(self.io, &rbuf);
        const r = &fr.interface;
        const fd: i32 = if (builtin.os.tag == .windows) @intCast(@intFromPtr(self.file.handle)) else self.file.handle;
        while (!self.stop.load(.acquire)) {
            // Readiness first: EOF arrives as POLLHUP instantly, a quiet
            // pipe costs at most one 200ms poll per loop, and a stop is
            // honored within the same cadence.
                        const n = wincompat.pollFd(fd, 200);
            if (n != 1) continue;
            const chunk = r.peekGreedy(1) catch break; // EOF / error
            if (chunk.len == 0) break;
            if (self.buf.items.len >= OUTPUT_LIMIT) {
                // RCA 链 D 第二层（2026-11-15 实测）：到帽**转排水**而非停
                // 读——原先 break 后写端堵在满管道上直到 30s 超时被杀，
                // 而超时分支又把已捕获的 256 KiB 全部丢弃：cat 大文件 =
                // 等满 30s + 零内容。现在继续消费并丢弃，有限写手自然退
                // 出（over_capture 标记路径），无限写手（yes 类）仍由超时
                // 看门狗兜底。
                self.truncated = true;
                r.toss(chunk.len);
                continue;
            }
            const n2 = @min(chunk.len, OUTPUT_LIMIT - self.buf.items.len);
            self.buf.appendSlice(self.alloc, chunk[0..n2]) catch {
                self.truncated = true;
                r.toss(chunk.len);
                continue;
            };
            r.toss(n2);
        }
    }
};

fn readersDone(a: *PipeReader, b: *PipeReader) bool {
    return a.done.load(.acquire) and b.done.load(.acquire);
}

/// Polls until the child exits, the deadline passes, or the user cancels
/// the tool batch — whichever comes first — then, on the latter two, kills
/// the child's whole process group (the group id equals the child pid —
/// setpgid(0,0) at spawn). The blocked waitpid in the main thread returns
/// as soon as the leader dies. The watchdog runs even for unlimited
/// commands (deadline 0): a user cancel must be able to unbind a
/// `timeout: 0` hang, which was previously uncancellable forever.
const Watchdog = struct {
    pid: i32,
    deadline_ms: i64, // 0 = no deadline (unlimited)
    timed_out: *std.atomic.Value(bool),
    user_cancelled: *std.atomic.Value(bool),
    done: std.atomic.Value(bool),

    fn run(self: *Watchdog) void {
        while (true) {
            if (self.done.load(.acquire)) return;
            if (cancel.toolBatchCancelled()) {
                self.user_cancelled.store(true, .release);
                self.terminateGracefully(CANCEL_GRACE_MS, false);
                return;
            }
            if (self.deadline_ms != 0 and util_time.nowMillis() >= self.deadline_ms) {
                self.timed_out.store(true, .release);
                self.terminateGracefully(SIGTERM_GRACE_MS, true);
                return;
            }
            sleepMs(25);
        }
    }

    /// 两段式终止（2026-12-08）：先发 SIGTERM 给进程组，在宽限期内轮询
    /// `self.done`（主线程 waitpid 返回即置 true）；若进程优雅退出则无需
    /// SIGKILL，超宽限仍存活（或超时宽限期间收到 Esc 取消）再升级 SIGKILL。
    fn terminateGracefully(self: *Watchdog, grace_ms: i64, escalate_on_cancel: bool) void {
        wincompat.termGroup(self.pid);
        wincompat.termOne(self.pid);
        const grace_end = util_time.nowMillis() + grace_ms;
        while (util_time.nowMillis() < grace_end) {
            if (self.done.load(.acquire)) return;
            if (escalate_on_cancel and cancel.toolBatchCancelled()) break;
            sleepMs(25);
        }
        if (!self.done.load(.acquire)) {
            self.killGroup();
        }
    }

    /// Kill the group, then the leader directly in case setpgid lost a
    /// race we cannot observe. Both errors (ESRCH) are harmless.
    fn killGroup(self: *Watchdog) void {
        wincompat.killGroup(self.pid);
        wincompat.killOne(self.pid);
    }
};

/// 单行截断预览（≤80 字节，UTF-8 安全），供超时告警日志使用。
fn commandPreview(cmd: []const u8, buf: *[84]u8) []const u8 {
    var end = @min(cmd.len, 80);
    while (end > 0 and end < cmd.len and (cmd[end] & 0xC0) == 0x80) end -= 1;
    var n: usize = 0;
    for (cmd[0..end]) |ch| {
        buf[n] = if (ch == '\n' or ch == '\r' or ch == '\t') ' ' else ch;
        n += 1;
    }
    if (end < cmd.len) {
        @memcpy(buf[n .. n + 3], "...");
        n += 3;
    }
    return buf[0..n];
}

fn sleepMs(ms: u32) void {
    wincompat.sleepMs(ms);
}

fn getStringField(input: std.json.Value, key: []const u8) ?[]const u8 {
    if (input != .object) return null;
    const obj = input.object.get(key) orelse return null;
    if (obj != .string) return null;
    return obj.string;
}

fn getIntField(input: std.json.Value, key: []const u8) ?i64 {
    if (input != .object) return null;
    const obj = input.object.get(key) orelse return null;
    if (obj != .integer) return null;
    return obj.integer;
}

fn getBoolField(input: std.json.Value, key: []const u8) ?bool {
    if (input != .object) return null;
    const obj = input.object.get(key) orelse return null;
    if (obj != .bool) return null;
    return obj.bool;
}

test "bash executes with output capture" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "printf BASH_OK" });
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(!result.is_error);
    try std.testing.expectEqualStrings("BASH_OK", result.output);
}

test "bash timeout kills a hung command" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    // 复合形态：裸 `sleep 30` 会被前台 sleep 护栏在 spawn 前拒绝，
    // 到不了 watchdog——挂起段必须藏在复合命令里。
    try obj.put(std.testing.allocator, "command", .{ .string = "sleep 30; echo done" });
    try obj.put(std.testing.allocator, "timeout", .{ .integer = 1 });
    const t0 = util_time.nowMillis();
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    const elapsed = util_time.nowMillis() - t0;
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "timed out") != null);
    // Killed at ~1s, not 30s (allow generous scheduling slack).
    try std.testing.expect(elapsed < 10_000);
}

test "bareSleepSeconds matcher: bare form only" {
    // 2026-11-13 实发形态：前导空格 + 结尾分号。
    try std.testing.expectEqual(@as(?i64, 240), bareSleepSeconds(" sleep 240;"));
    try std.testing.expectEqual(@as(?i64, 5), bareSleepSeconds("sleep 5"));
    // 变体不拦：复合、变量、GNU 后缀、非 sleep 命令、内嵌字样。
    try std.testing.expectEqual(@as(?i64, null), bareSleepSeconds("sleep 240 && echo x"));
    try std.testing.expectEqual(@as(?i64, null), bareSleepSeconds("sleep $x"));
    try std.testing.expectEqual(@as(?i64, null), bareSleepSeconds("sleep 5m"));
    try std.testing.expectEqual(@as(?i64, null), bareSleepSeconds("sleepless night"));
    try std.testing.expectEqual(@as(?i64, null), bareSleepSeconds("echo sleep 240"));
}

test "bare foreground sleep over cap is rejected before spawn" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = " sleep 240;" });
    const t0 = util_time.nowMillis();
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "rejected") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "run_in_background") != null);
    // 未 spawn——立即返回，等不到任何超时。
    try std.testing.expect(util_time.nowMillis() - t0 < 5_000);
}

test "bash timeout kills the whole process group (compound command)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    // sh forks a grandchild for the second segment — the old single-pid
    // kill left it alive as an orphan.
    try obj.put(std.testing.allocator, "command", .{ .string = "printf G; sleep 15" });
    try obj.put(std.testing.allocator, "timeout", .{ .integer = 1 });
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(result.is_error);

    // Give the group kill a moment, then verify no orphan survives. The
    // anchor ^ makes the probe shell's own cmdline (which merely contains
    // the string) not match; an orphan's cmdline starts with "sleep 15".
    sleepMs(300);
    const probe = std.process.run(std.testing.allocator, io_state.io(), .{
        .argv = &.{ "/bin/sh", "-c", "pgrep -f '^sleep 15$' || true" },
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } },
    }) catch return error.ProbeFailed;
    defer std.testing.allocator.free(probe.stdout);
    defer std.testing.allocator.free(probe.stderr);
    try std.testing.expectEqual(@as(usize, 0), probe.stdout.len); // no orphans
}

test "bash working_directory is honored" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "basename $(pwd)" });
    try obj.put(std.testing.allocator, "working_directory", .{ .string = "/tmp" });
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(!result.is_error);
    // /tmp 不是项目目录：结果首行是目录护栏的标注（2026-12-08），正文在后。
    try std.testing.expect(std.mem.startsWith(u8, result.output, "[ziv] 本命令在 /tmp 执行"));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, result.output, " \n"), "tmp"));
}

test "bash foreign working_directory is announced; the project dir under another name is not" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator(); // 断言用的拼接串
    var proj_buf: [std.fs.max_path_bytes]u8 = undefined;
    const proj = proj_buf[0..try std.process.currentPath(io, &proj_buf)];

    // 子目录：是别的目录 → 首行标注实际执行目录与项目目录。
    for ([_][]const u8{ "src", "./src" }) |dir| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        try obj.put(std.testing.allocator, "command", .{ .string = "basename \"$(pwd)\"" });
        try obj.put(std.testing.allocator, "working_directory", .{ .string = dir });
        const r = try execute(std.testing.allocator, .{ .object = obj }, io);
        defer std.testing.allocator.free(r.output);
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.startsWith(u8, r.output, "[ziv] 本命令在 "));
        const want = try std.mem.concat(a, u8, &[_][]const u8{ "不是项目目录（", proj, "）" });
        try std.testing.expect(std.mem.indexOf(u8, r.output, want) != null);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, r.output, " \n"), "src"));
    }
    // 项目目录的绝对路径：同一个目录（inode 相同）→ 不标。
    var same: std.json.ObjectMap = .empty;
    defer same.deinit(std.testing.allocator);
    try same.put(std.testing.allocator, "command", .{ .string = "true" });
    try same.put(std.testing.allocator, "working_directory", .{ .string = proj });
    const r2 = try execute(std.testing.allocator, .{ .object = same }, io);
    defer std.testing.allocator.free(r2.output);
    try std.testing.expect(!r2.is_error);
    try std.testing.expectEqualStrings("", r2.output);
    // 不存在的目录：报错点明项目目录。
    var bad_obj: std.json.ObjectMap = .empty;
    defer bad_obj.deinit(std.testing.allocator);
    try bad_obj.put(std.testing.allocator, "command", .{ .string = "true" });
    try bad_obj.put(std.testing.allocator, "working_directory", .{ .string = "no-such-dir-xyz" });
    const bad = try execute(std.testing.allocator, .{ .object = bad_obj }, io);
    defer std.testing.allocator.free(bad.output);
    try std.testing.expect(bad.is_error);
    const want_err = try std.mem.concat(a, u8, &[_][]const u8{ "the project directory is ", proj, ";" });
    try std.testing.expect(std.mem.indexOf(u8, bad.output, want_err) != null);
}

test "bash working_directory: 'cwd' and '.' mean the current directory, a missing dir reports itself" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    // 字面量 "cwd"（2026-12-06 基准里模型的真实写法）不再 chdir 到同名目录。
    for ([_][]const u8{ "cwd", ".", "./", "" }) |alias| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        try obj.put(std.testing.allocator, "command", .{ .string = "basename \"$(pwd)\"" });
        try obj.put(std.testing.allocator, "working_directory", .{ .string = alias });
        const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
        defer std.testing.allocator.free(result.output);
        try std.testing.expect(!result.is_error);
        try std.testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, result.output, " \n"), "agent")); // 仓库的 agent/ 目录
    }
    // 不存在的目录：报错里点名路径与出路，不再是裸 error.FileNotFound。
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "true" });
    try obj.put(std.testing.allocator, "working_directory", .{ .string = "no-such-dir-xyz" });
    const bad = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(bad.output);
    try std.testing.expect(bad.is_error);
    try std.testing.expect(std.mem.indexOf(u8, bad.output, "working_directory 'no-such-dir-xyz' does not exist") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.output, "Omit working_directory") != null);
}

/// Helper: fire the batch-cancel flag after `delay_ms` (detached thread).
fn cancelAfter(delay_ms: u32) void {
    const t = std.Thread.spawn(.{}, struct {
        fn run(d: u32) void {
            sleepMs(d);
            cancel.toolBatchCancel();
        }
    }.run, .{delay_ms}) catch return;
    t.detach();
}

test "bash cancel kills an unlimited hung command" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    defer cancel.toolBatchReset(); // never leak a `true` into other tests
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    // timeout 0 = unlimited — previously uncancellable FOREVER; the only
    // escape is the batch-cancel watchdog path this test locks. 复合形态：
    // 裸 `sleep 30` 会被前台 sleep 护栏在 spawn 前拒绝，到不了 watchdog。
    try obj.put(std.testing.allocator, "command", .{ .string = "sleep 30; echo x" });
    try obj.put(std.testing.allocator, "timeout", .{ .integer = 0 });
    cancelAfter(300);
    const t0 = util_time.nowMillis();
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    const elapsed = util_time.nowMillis() - t0;
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "cancelled by user") != null);
    // Killed at ~300ms, not 30s (generous scheduling slack).
    try std.testing.expect(elapsed < 10_000);
}

test "bash pre-cancelled batch never spawns" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    defer cancel.toolBatchReset();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    // If the command ran at all, its stdout would contain X.
    try obj.put(std.testing.allocator, "command", .{ .string = "printf X_CANCEL_PROBE" });
    cancel.toolBatchCancel();
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output); // allocated: the ownership rule for history
    try std.testing.expect(result.is_error);
    try std.testing.expectEqualStrings("cancelled by user (not run)", result.output);
}

test "bash does not wait for an in-group pipe holder outliving the shell" {
    // Regression (2026-11-06): sh exits immediately, a backgrounded
    // in-group child holds the pipe write-end for 30s. The old join
    // blocked on its EOF the full 30s — with a never-exiting holder
    // (ziv_check_mpmc_queue) it blocked FOREVER. Now: group-kill → EOF
    // within the grace window.
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "sleep 30 & exit 0" });
    const t0 = util_time.nowMillis();
    const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
    defer std.testing.allocator.free(result.output);
    const elapsed = util_time.nowMillis() - t0;
    // Killed inside the ~1s grace, not the holder's 30s lifetime
    // (10s slack for slow machines).
    try std.testing.expect(elapsed < 10_000);
    // And the holder itself is dead — no orphan left burning CPU.
    sleepMs(200);
    const probe = std.process.run(std.testing.allocator, io_state.io(), .{
        .argv = &.{ "/bin/sh", "-c", "pgrep -f '^sleep 30$' || true" },
        .timeout = .{ .duration = .{ .raw = std.Io.Duration.fromSeconds(5), .clock = .awake } },
    }) catch return error.ProbeFailed;
    defer std.testing.allocator.free(probe.stdout);
    defer std.testing.allocator.free(probe.stderr);
    try std.testing.expectEqual(@as(usize, 0), probe.stdout.len);
}

test "ActiveGroups killAll on a bogus pid is a harmless no-op" {
    ActiveGroups.put(999_999);
    ActiveGroups.killAll(); // ESRCH swallowed
    ActiveGroups.take(999_999);
}

test "bash timeout sends SIGTERM first and escalates to SIGKILL when ignored" {
    if (builtin.os.tag == .windows) return;
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();

    // 1) Process traps SIGTERM, prints cleanup marker and exits: output is preserved.
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        try obj.put(std.testing.allocator, "command", .{ .string = "trap 'echo CAUGHT_SIGTERM; exit 0' TERM; sleep 10 & wait" });
        try obj.put(std.testing.allocator, "timeout", .{ .integer = 1 });
        const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
        defer std.testing.allocator.free(result.output);
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "CAUGHT_SIGTERM") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "超时被杀") != null);
    }

    // 2) Process ignores SIGTERM: watchdog escalates to SIGKILL after SIGTERM_GRACE_MS.
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        try obj.put(std.testing.allocator, "command", .{ .string = "trap '' TERM; sleep 30" });
        try obj.put(std.testing.allocator, "timeout", .{ .integer = 1 });
        const t0 = util_time.nowMillis();
        const result = try execute(std.testing.allocator, .{ .object = obj }, io_state.io());
        defer std.testing.allocator.free(result.output);
        const elapsed = util_time.nowMillis() - t0;
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "timed out") != null);
        try std.testing.expect(elapsed >= 2_000 and elapsed < 10_000);
    }
}

test "commandPreview collapses whitespace and caps UTF-8 safely" {
    var buf: [84]u8 = undefined;
    try std.testing.expectEqualStrings("a b c", commandPreview("a\nb\tc", &buf));
    const long_cmd = "echo 012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789";
    const prev = commandPreview(long_cmd, &buf);
    try std.testing.expectEqual(@as(usize, 83), prev.len);
    try std.testing.expect(std.mem.endsWith(u8, prev, "..."));
}
