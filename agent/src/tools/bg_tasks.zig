//! Background task store (P5 M1) — Bash `run_in_background` 的家。
//! 生命周期跟会话：ziv 退出 → cleanup 钩子杀全部任务进程组（S5 的
//! 进程组收割语义推广到后台，零孤儿）。
//!
//! 捕获语义与前台 Bash 对齐：内存环形捕获 ≤256 KiB（超限截断标注）；
//! 任务结束时一次性落盘 `.ziv/tasks/<id>.log`。运行中的 /tasks 预览
//! 取内存尾巴——不做逐块落盘（省掉流式文件写的全部复杂度；代价是
//! kill -9 ziv 时日志丢失，可接受：进程都没了输出本就不完整）。

const std = @import("std");
const winproc = @import("../util/winproc.zig");
const builtin = @import("builtin");
const wincompat = @import("../util/wincompat.zig");
const util_time = @import("../util/time.zig");
const cleanup = @import("../util/cleanup.zig");
const system_dirs = @import("../util/system_dirs.zig");
const zivroot = @import("../util/zivroot.zig");

pub const N: usize = 8;
/// 与前台 Bash OUTPUT_LIMIT 同口径：跑飞的生产者（yes）不能 OOM 我们。
pub const CAPTURE_LIMIT: usize = 256 * 1024;
/// /tasks 预览尾巴。
pub const TAIL_CAP: usize = 4 * 1024;
/// 进程退出后泵线程的 EOF 宽限上限（存活子孙占管道的场景，同 bash.zig）。
/// 两泵都 EOF 时 waiter 立刻走（见 pumps_alive），只有子孙占管道才等满。
const PUMP_GRACE_MS: i64 = 1000;

pub const Task = struct {
    id: u32,
    pid: i32,
    command: []const u8, // store 拥有（alloc）
    started_ms: i64,
    output_path: []const u8, // store 拥有（alloc）
    alloc: std.mem.Allocator,
    io: std.Io,
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    exit_code: i32 = -1, // 原始 wait status；-1 = 运行中（互斥下读写）
    captured: std.ArrayList(u8) = .empty, // 互斥下追加
    truncated: bool = false,
    /// 还在跑的泵线程数（stdout + stderr = 2）。waiter 用它判断"两泵都已
    /// EOF"——此前无早退条件，进程退出后固定再等满 PUMP_GRACE_MS 才落盘。
    pumps_alive: std.atomic.Value(u8) = std.atomic.Value(u8).init(2),
};

var mutex_lock: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var slots: [N]?*Task = @splat(null);
var next_id = std.atomic.Value(u32).init(1);
var cleanup_registered = false;

/// 自旋锁（std.Thread.Mutex 在 0.17 已移除，同 provider.zig 惯例）：
/// 临界区都是 memcpy/拷贝级，纳秒到微秒。
fn mutex() void {
    while (mutex_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
}

fn unlock() void {
    mutex_lock.store(false, .release);
}

const PumpCtx = struct {
    task: *Task,
    src: std.Io.File,
};

const WaiterCtx = struct {
    task: *Task,
    pumps: [2]std.Thread,
};

/// 注册后台任务并接管子进程的两根管道（调用方此后不得再碰它们）。
/// 返回任务 id；槽满（8 个全在跑）返回 error.TooManyBackgroundTasks。
pub fn start(
    alloc: std.mem.Allocator,
    io: std.Io,
    pid: i32,
    stdout_f: std.Io.File,
    stderr_f: std.Io.File,
    command: []const u8,
) !u32 {
    ensureCleanup();
    const id = next_id.fetchAdd(1, .monotonic);
    // 项目根锚定（2026-12-12，P49 D17）：此前是 cwd 相对的字面量
    // ".ziv/tasks/<id>.log"——子目录会话把日志落在 sub/.ziv/tasks/，并因此在
    // 子目录里造出一个新的 .ziv；此后就近锚定，与项目根的记忆 / 会话 / 索引
    // 静默分家。现在和别的存储一样走 zivroot。
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try alloc.print("{s}/{d}.log", .{ zivroot.sub(&dir_buf, "tasks"), id });
    errdefer alloc.free(path);

    const t = try alloc.create(Task);
    errdefer alloc.destroy(t);
    t.* = .{
        .id = id,
        .pid = pid,
        .command = try alloc.dupe(u8, command),
        .output_path = path,
        .started_ms = util_time.nowMillis(),
        .alloc = alloc,
        .io = io,
    };
    errdefer alloc.free(t.command);

    {
        mutex();
        defer unlock();
        var slot: ?usize = null;
        for (&slots, 0..) |*s, i| {
            if (s.* == null and slot == null) slot = i;
        }
        if (slot == null) { // 空槽没有 → 复用一个已完成的
            for (&slots, 0..) |*s, i| {
                if (s.* != null and s.*.?.done.load(.acquire)) {
                    freeTask(s.*.?);
                    s.* = null;
                    slot = i;
                    break;
                }
            }
        }
        const idx = slot orelse {
            freeTask(t);
            return error.TooManyBackgroundTasks;
        };
        slots[idx] = t;
    }

    // 泌两根管道 + 一个收割者。失败路径：回滚槽位并报错（调用方杀组）。
    const p0 = std.Thread.spawn(.{}, pump, .{PumpCtx{ .task = t, .src = stdout_f }}) catch {
        mutex();
        defer unlock();
        freeInSlot(t);
        return error.PumpSpawnFailed;
    };
    const p1 = std.Thread.spawn(.{}, pump, .{PumpCtx{ .task = t, .src = stderr_f }}) catch {
        p0.join();
        mutex();
        defer unlock();
        freeInSlot(t);
        return error.PumpSpawnFailed;
    };
    const w = std.Thread.spawn(.{}, waiter, .{WaiterCtx{ .task = t, .pumps = .{ p0, p1 } }}) catch {
        // 极罕见：直接杀组让泵自然 EOF，任务标失败。
        wincompat.killGroup(pid);
        p0.join();
        p1.join();
        mutex();
        defer unlock();
        freeInSlot(t);
        return error.WaiterSpawnFailed;
    };
    _ = w.detach();
    return id;
}

/// poll 门控读管道 → 互斥下追加捕获（同前台 PipeReader 的节奏）。
fn pump(ctx: PumpCtx) void {
    const t = ctx.task;
    // 退出顺序（defer 逆序执行）：先关管道再减计数——waiter 看到 0 时
    // 两泵都已释放 fd，随后的 join 只是收线程，不会再有读侧活动。
    defer _ = t.pumps_alive.fetchSub(1, .release);
    defer ctx.src.close(t.io);
    var rbuf: [8192]u8 = undefined;
    var fr = ctx.src.reader(t.io, &rbuf);
    const r = &fr.interface;
    const fd: i32 = if (builtin.os.tag == .windows) @intCast(@intFromPtr(ctx.src.handle)) else ctx.src.handle;
    while (true) {
        const n = wincompat.pollFd(fd, 200);
        if (n != 1) {
            if (t.done.load(.acquire)) return;
            continue;
        }
        const chunk = r.peekGreedy(1) catch return; // EOF / error
        if (chunk.len == 0) return;
        mutex();
        if (t.captured.items.len >= CAPTURE_LIMIT) {
            // 到帽转排水（2026-12-15，与前台 bash.zig PipeReader 同一做法）：
            // 此前这里直接 return，defer 关掉管道读端——任务下一次写就吃
            // SIGPIPE，`npm run build` 这种长日志在 256 KiB 处被拦腰打死、
            // 还被报成 killed。现在继续消费并丢弃，只标记截断。
            t.truncated = true;
            unlock();
            r.toss(chunk.len);
            continue;
        }
        t.captured.appendSlice(t.alloc, chunk) catch {
            t.truncated = true;
            unlock();
            return;
        };
        unlock();
        r.toss(chunk.len);
    }
}

/// 收割 + 落盘 + 收尾。done 在文件写完后才置位——/tasks 对运行中的
/// 任务给内存预览，对完成任务给文件全文，两者不混淆。
fn waiter(ctx: WaiterCtx) void {
    const t = ctx.task;
    var status: c_int = 0;
    if (builtin.os.tag == .windows) {
        const h: std.os.windows.HANDLE = @ptrFromInt(@as(usize, @intCast(t.pid)));
        _ = wincompat.win32.waitFor(h, 0xFFFFFFFF);
        var ec: std.os.windows.DWORD = 0;
        if (@backingInt(wincompat.win32.exitCode(h, &ec)) != 0) status = @intCast(ec);
        winproc.untrack(t.pid);
    } else {
        _ = std.c.waitpid(t.pid, &status, 0);
    }
    // 泵收尾宽限：两泵都 EOF 就立刻走（常见情况：进程退出即 EOF）；
    // 只有子孙占管道、泵还在 poll 时才等到上限 PUMP_GRACE_MS（200ms
    // 轮询内退出）。此前无早退条件，每个后台任务完成后固定多等 1 s
    // 才落盘、才标 done（2026-12-01 效率检查）。
    const t0 = util_time.nowMillis();
    while (t.pumps_alive.load(.acquire) > 0 and util_time.nowMillis() - t0 < PUMP_GRACE_MS) sleepMs(25);
    ctx.pumps[0].join();
    ctx.pumps[1].join();
    // 一次性落盘（截断标注附加在尾部）。
    {
        mutex();
        const captured = t.captured.items;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(t.alloc);
        if (captured.len > 0) body.appendSlice(t.alloc, captured) catch {};
        if (t.truncated) body.appendSlice(t.alloc, "\n[ziv] 输出超过 256 KiB 捕获上限，已截断\n") catch {};
        if (body.items.len > 0) {
            var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            system_dirs.ensureDir(zivroot.sub(&dir_buf, "tasks"), t.io) catch {};
            std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = t.output_path, .data = body.items }) catch {};
        }
        t.exit_code = status;
        unlock();
    }
    // T1.3 完成通知（2026-11-19）：入 attachment 收件箱，下一次用户查询
    // 随行注入——模型不再轮询 BgTask status。push 内部 dupe（waiter 线程
    // → main 线程所有权移交），满箱丢弃属尽力而为语义。
    {
        const attachment = @import("../task/attachment.zig");
        const code: i32 = if (t.exit_code & 0x7f != 0) t.exit_code & 0x7f else (t.exit_code >> 8) & 0xff;
        const how: []const u8 = if (t.exit_code & 0x7f != 0) "signal" else "exit";
        _ = attachment.pushNote(std.heap.smp_allocator, .bg_done, "background task #{d} finished ({s} code {d}): {s} — full output: {s}", .{ t.id, how, code, t.command, t.output_path });
    }
    // 最后一步才置位：done == 本线程不再触碰 *t（forget() 据此释放）。
    t.done.store(true, .release);
}

/// 停止一个运行中的任务（杀整个进程组，waiter 随后收割落状态）。
pub fn stop(id: u32) bool {
    mutex();
    defer unlock();
    for (&slots) |*s| {
        const t = s.* orelse continue;
        if (t.id == id) {
            if (t.done.load(.acquire)) return false;
            wincompat.killGroup(t.pid);
            return true;
        }
    }
    return false;
}

/// 从面板移除一个**已完成**的任务并释放它（waiter 已落盘收尾，没有线程
/// 再碰它）。运行中/未知返回 false——运行中的先 stop()，等 waiter 标 done。
pub fn forget(id: u32) bool {
    mutex();
    defer unlock();
    for (&slots) |*s| {
        const t = s.* orelse continue;
        if (t.id == id) {
            if (!t.done.load(.acquire)) return false;
            s.* = null;
            freeTask(t);
            return true;
        }
    }
    return false;
}

pub const Snapshot = struct {
    id: u32,
    running: bool,
    exit_code: i32, // 原始 status；运行中为 -1
    signaled: bool,
    command: []const u8, // caller frees
    elapsed_ms: i64,
};

/// /tasks 列表快照（caller 释放每个 command 与切片本身）。
pub fn snapshot(alloc: std.mem.Allocator) ![]Snapshot {
    mutex();
    defer unlock();
    var list: std.ArrayList(Snapshot) = .empty;
    errdefer list.deinit(alloc);
    for (&slots) |*s| {
        const t = s.* orelse continue;
        try list.append(alloc, .{
            .id = t.id,
            .running = !t.done.load(.acquire),
            .exit_code = t.exit_code,
            .signaled = (t.exit_code & 0x7f) != 0,
            .command = try alloc.dupe(u8, t.command),
            .elapsed_ms = util_time.nowMillis() - t.started_ms,
        });
    }
    return list.toOwnedSlice(alloc);
}

/// 在飞后台任务数——给工具批次的并发上限当**压力输入**（2026-12-30，P66）。
/// `effectiveConcurrency(load, hw)` 的语义是"系统压力越大留越多余量"，此前
/// 调用方喂的是批量里排队的调用数：活越多 worker 越少（8 核 16 个并行调用只给
/// 3 个），和设计意图正好反了。ziv 自己的后台任务是唯一真实的压力源。
/// 不分配；互斥下数一遍 done 未置位的槽位（forget 会释放槽位，裸读指针不安全）。
pub fn runningCount() usize {
    mutex();
    defer unlock();
    var n: usize = 0;
    for (&slots) |*s| {
        const t = s.* orelse continue;
        if (!t.done.load(.acquire)) n += 1;
    }
    return n;
}

/// 输出预览：运行中取内存尾巴；已结束读落盘文件（caller 释放），取末尾
/// TAIL_CAP*2。预览是给人和模型看的，不是转储——但落盘文件本身有 256 KiB
/// 量级，读取上限必须盖住它：此前这里也用 TAIL_CAP*2（8 KiB）去读，超过
/// 即 `StreamTooLong` → 返回 null，下方的截尾成了死代码，`BgTask output`
/// 对一切超过 8 KiB 的日志都答「No such background task」（2026-12-15）。
/// 返回 null 只表示「没有这个任务」；任务在但没有输出返回空串。
pub fn previewOf(alloc: std.mem.Allocator, io: std.Io, id: u32) ?[]u8 {
    mutex();
    var path_copy: ?[]u8 = null;
    var tail_copy: ?[]u8 = null;
    var done = false;
    for (&slots) |*s| {
        const t = s.* orelse continue;
        if (t.id != id) continue;
        done = t.done.load(.acquire);
        if (done) {
            path_copy = alloc.dupe(u8, t.output_path) catch null;
        } else {
            const tail = t.captured.items;
            const from = if (tail.len > TAIL_CAP) tail.len - TAIL_CAP else 0;
            tail_copy = alloc.dupe(u8, tail[from..]) catch null;
        }
        break;
    }
    unlock();
    if (!done) return tail_copy;
    const p = path_copy orelse return null;
    defer alloc.free(p);
    // 读不出来：`p` 由上面的 defer 释放——这里不能再释放一次（审查发现的
    // 双重释放：任务已完成但日志文件不在时，/tasks 的预览读文件失败即崩）。
    // 落盘日志的最大体积 = 捕获上限 + 截断标注；上限盖住它，读到的永远是
    // 整份文件，下面的截尾才拿得到真正的末尾。
    const full = std.Io.Dir.cwd().readFileAlloc(io, p, alloc, .limited(CAPTURE_LIMIT + 4096)) catch |err| {
        // 任务跑完但一个字节都没输出 → 没有落盘文件（waiter 只在 body 非空时
        // 写）。这不是「任务不存在」。
        if (err == error.FileNotFound) return alloc.dupe(u8, "") catch null;
        return null;
    };
    const from = if (full.len > TAIL_CAP * 2) full.len - TAIL_CAP * 2 else 0;
    if (from == 0) return full;
    const out = alloc.dupe(u8, full[from..]) catch {
        alloc.free(full);
        return null;
    };
    alloc.free(full);
    return out;
}

/// ziv 退出钩子：杀全部仍在跑的任务进程组。
fn killAll() void {
    mutex();
    defer unlock();
    for (&slots) |*s| {
        const t = s.* orelse continue;
        if (!t.done.load(.acquire)) wincompat.killGroup(t.pid);
    }
}

fn ensureCleanup() void {
    if (cleanup_registered) return;
    cleanup_registered = true;
    cleanup.register("bg-tasks", killAll) catch {};
}

/// 互斥已持有。从槽中摘除并释放（waiter 完成后由下一次 start 复用）。
fn freeInSlot(t: *Task) void {
    for (&slots) |*s| {
        if (s.* == t) {
            s.* = null;
            break;
        }
    }
    freeTask(t);
}

fn freeTask(t: *Task) void {
    const a = t.alloc;
    a.free(t.command);
    a.free(@constCast(t.output_path));
    t.captured.deinit(a);
    a.destroy(t);
}

fn sleepMs(ms: u64) void {
    wincompat.sleepMs(@intCast(@as(u128, (ms * std.time.ns_per_ms)) / std.time.ns_per_ms));
}

test "empty store: snapshot empty, stop unknown false" {
    const a = std.testing.allocator;
    const snap = try snapshot(a);
    defer a.free(snap);
    try std.testing.expectEqual(@as(usize, 0), snap.len);
    try std.testing.expect(!stop(99999));
    try std.testing.expectEqual(@as(usize, 0), runningCount());
}

test "runningCount tracks in-flight background tasks (pressure input for tool concurrency, 2026-12-30)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // posix sh spawn below
    const a = std.testing.allocator;
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();
    // 与下一个测试同一套 scratch cwd：日志落 scratch/.ziv/tasks/，不进真实仓库。
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_len = std.process.currentPath(io, &cwd_buf) catch return error.TestUnexpectedResult;
    const saved = try a.dupe(u8, cwd_buf[0..saved_len]);
    defer a.free(saved);
    const scratch = std.mem.print(&cwd_buf, "/tmp/ziv_bgtest_{d}", .{util_time.nowMillis()}) catch return error.TestUnexpectedResult;
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return error.TestUnexpectedResult;
    std.process.setCurrentPath(io, scratch) catch return error.TestUnexpectedResult;
    zivroot.init(io);
    var restored = false;
    defer if (!restored) {
        std.process.setCurrentPath(io, saved) catch {};
    };

    const child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 1" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const pid: i32 = child.id orelse return error.TestUnexpectedResult;
    const id = try start(a, io, pid, child.stdout.?, child.stderr.?, "sleep 1");
    // 任务至少活 1 s：此刻必在飞。
    try std.testing.expectEqual(@as(usize, 1), runningCount());
    try std.testing.expect(stop(id));
    var spins: usize = 0;
    while (spins < 80 and runningCount() != 0) : (spins += 1) sleepMs(25);
    try std.testing.expectEqual(@as(usize, 0), runningCount());
    try std.testing.expect(forget(id));

    std.process.setCurrentPath(io, saved) catch {};
    restored = true;
    zivroot.init(io);
    std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
}

test "a finished background task completes without the 1s pump grace" {
    // `echo hi` exits at once and both pipes EOF; the waiter used to sleep
    // the full PUMP_GRACE_MS anyway, so "done" (log flushed) landed ~1 s
    // late. Now it lands within a few 25 ms polls.
    if (builtin.os.tag == .windows) return error.SkipZigTest; // posix sh spawn below
    const a = std.testing.allocator;
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // Run in a scratch cwd: the task log lands in <scratch>/.ziv/tasks/. 锚点要
    // 重新解析一次——日志路径走 zivroot（项目根锚定），而同一个测试进程里先前
    // 的测试可能已经把根解析到了真实仓库：不重解析的话这份测试日志会落进
    // 真实项目的 .ziv/tasks/，且不随 scratch 一起清理（审查发现）。
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_len = std.process.currentPath(io, &cwd_buf) catch return error.TestUnexpectedResult;
    const saved = try a.dupe(u8, cwd_buf[0..saved_len]);
    defer a.free(saved);
    const scratch = std.mem.print(&cwd_buf, "/tmp/ziv_bgtest_{d}", .{util_time.nowMillis()}) catch return error.TestUnexpectedResult;
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return error.TestUnexpectedResult;
    std.process.setCurrentPath(io, scratch) catch return error.TestUnexpectedResult;
    zivroot.init(io);
    var restored = false;
    defer if (!restored) {
        std.process.setCurrentPath(io, saved) catch {};
    };

    const child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "echo hi" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const pid: i32 = child.id orelse return error.TestUnexpectedResult;

    const t_start = util_time.nowMillis();
    const id = try start(a, io, pid, child.stdout.?, child.stderr.?, "echo hi");

    var snap = try snapshot(a);
    var spins: usize = 0;
    while (spins < 80) : (spins += 1) {
        for (snap) |s| a.free(s.command);
        a.free(snap);
        snap = try snapshot(a);
        var done = false;
        for (snap) |s| if (s.id == id and !s.running) {
            done = true;
        };
        if (done) break;
        sleepMs(25);
    }
    const elapsed = util_time.nowMillis() - t_start;
    var saw_done = false;
    for (snap) |s| {
        if (s.id == id and !s.running) {
            saw_done = true;
            try std.testing.expectEqual(@as(i32, 0), s.exit_code);
        }
        a.free(s.command);
    }
    a.free(snap);
    try std.testing.expect(saw_done);
    try std.testing.expect(elapsed < 400); // old shape: ~1000 (flat grace)
    // Hand the slot back (done == waiter is finished with *t) so the
    // testing allocator sees no leak and the store is empty again.
    try std.testing.expect(forget(id));

    // Back to the real cwd, then drop the scratch tree (the store keeps the
    // completed slot; its log file lives in scratch — remove the dir last).
    std.process.setCurrentPath(io, saved) catch {};
    restored = true;
    zivroot.init(io); // 锚点跟着 cwd 回来，不给后面的测试留一个已删除的根
    std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
}

test "a background task with 300 KiB of output finishes cleanly and its log tail is readable (2026-12-15)" {
    // 两个老毛病一起验：① 泵到 256 KiB 就 return 并关掉管道读端，任务下一次
    // 写吃 SIGPIPE 被打死（报成 killed）；② previewOf 用 8 KiB 的上限去读落盘
    // 日志，超过即 null → 「No such background task」。
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_len = std.process.currentPath(io, &cwd_buf) catch return error.TestUnexpectedResult;
    const saved = try a.dupe(u8, cwd_buf[0..saved_len]);
    defer a.free(saved);
    const scratch = std.mem.print(&cwd_buf, "/tmp/ziv_bgbig_{d}", .{util_time.nowMillis()}) catch return error.TestUnexpectedResult;
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return error.TestUnexpectedResult;
    std.process.setCurrentPath(io, scratch) catch return error.TestUnexpectedResult;
    zivroot.init(io);
    var restored = false;
    defer if (!restored) {
        std.process.setCurrentPath(io, saved) catch {};
    };

    const big_cmd = "head -c 300000 /dev/zero | tr '\\0' x; echo BG-TAIL-MARK";
    const child = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", big_cmd },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const pid: i32 = child.id orelse return error.TestUnexpectedResult;
    const id = try start(a, io, pid, child.stdout.?, child.stderr.?, big_cmd);

    // 零输出的任务：跑完没有落盘文件——预览是空串，不是「任务不存在」。
    const quiet = std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "true" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch return error.TestUnexpectedResult;
    const qpid: i32 = quiet.id orelse return error.TestUnexpectedResult;
    const qid = try start(a, io, qpid, quiet.stdout.?, quiet.stderr.?, "true");

    var snap = try snapshot(a);
    var spins: usize = 0;
    var both_done = false;
    while (spins < 160 and !both_done) : (spins += 1) {
        for (snap) |s| a.free(s.command);
        a.free(snap);
        snap = try snapshot(a);
        var n: usize = 0;
        for (snap) |s| {
            if ((s.id == id or s.id == qid) and !s.running) n += 1;
        }
        both_done = n == 2;
        if (!both_done) sleepMs(25);
    }
    try std.testing.expect(both_done);
    for (snap) |s| {
        defer a.free(s.command);
        if (s.id != id and s.id != qid) continue;
        // 没被 SIGPIPE 打死：正常退出、退出码 0。
        try std.testing.expect(!s.signaled);
        try std.testing.expectEqual(@as(u32, 0), @as(u32, @intCast((s.exit_code >> 8) & 0xff)));
    }
    a.free(snap);

    const tail = previewOf(a, io, id) orelse return error.TestUnexpectedResult;
    defer a.free(tail);
    try std.testing.expectEqual(TAIL_CAP * 2, tail.len); // 真正的末尾 8 KiB
    // 300 KiB 超过 256 KiB 捕获帽：内存里留的是前 256 KiB（任务自己的收尾行
    // 在帽之后，不在日志里）；任务活得过 256 KiB 把最后一句写完并正常退出
    // 的证据是上面那个「未被信号打死、退出码 0」。
    try std.testing.expect(std.mem.endsWith(u8, tail, "已截断\n"));
    const quiet_tail = previewOf(a, io, qid) orelse return error.TestUnexpectedResult;
    defer a.free(quiet_tail);
    try std.testing.expectEqual(@as(usize, 0), quiet_tail.len);
    try std.testing.expect(previewOf(a, io, 999_999) == null);

    try std.testing.expect(forget(id));
    try std.testing.expect(forget(qid));
    std.process.setCurrentPath(io, saved) catch {};
    restored = true;
    zivroot.init(io);
    std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
}
