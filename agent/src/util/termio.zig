//! Terminal I/O primitives (M1 of the Windows port, 2026-11-12).
//!
//! The seam every terminal-touching call goes through. POSIX behavior
//! is the moved-verbatim status quo (termios/poll/ioctl); the Windows
//! side maps onto the console API:
//!
//!   raw mode      SetConsoleMode: drop LINE_INPUT|ECHO_INPUT|
//!                 PROCESSED_INPUT → the app reads a UTF-8 BYTE stream
//!                 (console CP must be 65001 first — ReadFile on a
//!                 console returns input-CP bytes), Enter arrives as \r,
//!                 Ctrl-C as byte 0x03 — the same contract as posix raw
//!                 with ISIG/ICRNL off. Kitty protocol / bracketed paste
//!                 / CSI parsing are pure byte-stream logic and work
//!                 unchanged on Windows Terminal.
//!   input poll    WaitForSingleObject on the console input handle —
//!                 it IS waitable, unlike posix fds (Spike-S1 risk
//!                 resolved: the byte-stream emulation holds, verified
//!                 against MS docs; live verification is T7.1).
//!   size          GetConsoleScreenBufferInfo.
//!   VT output     ENABLE_VIRTUAL_TERMINAL_PROCESSING at init (Windows
//!                 Terminal has it on by default; legacy conhost needs
//!                 the explicit bit).
const std = @import("std");
const builtin = @import("builtin");
const logger = @import("log.zig");

const windows = builtin.os.tag == .windows;

// ─── Win32 console declarations (absent from 0.17's minimal std) ───
const w = if (windows) struct {
    pub const HANDLE = *anyopaque;
    pub const DWORD = std.os.windows.DWORD;
    pub const BOOL = std.os.windows.BOOL;

    pub extern "kernel32" fn GetStdHandle(nStdHandle: DWORD) callconv(.winapi) ?HANDLE;
    pub extern "kernel32" fn GetConsoleMode(hConsoleHandle: HANDLE, lpMode: *DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn SetConsoleMode(hConsoleHandle: HANDLE, dwMode: DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn SetConsoleCP(wCodePageID: DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn SetConsoleOutputCP(wCodePageID: DWORD) callconv(.winapi) BOOL;
    pub extern "kernel32" fn GetConsoleCP() callconv(.winapi) DWORD;
    pub extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) DWORD;
    pub extern "kernel32" fn WaitForSingleObject(hHandle: HANDLE, dwMilliseconds: DWORD) callconv(.winapi) DWORD;
    pub extern "kernel32" fn GetConsoleScreenBufferInfo(hConsoleHandle: HANDLE, lpInfo: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) BOOL;

    pub const STD_INPUT_HANDLE: DWORD = @bitCast(@as(i32, -10));
    pub const STD_OUTPUT_HANDLE: DWORD = @bitCast(@as(i32, -11));
    pub const ENABLE_PROCESSED_INPUT: DWORD = 0x0001;
    pub const ENABLE_LINE_INPUT: DWORD = 0x0002;
    pub const ENABLE_ECHO_INPUT: DWORD = 0x0004;
    pub const ENABLE_WINDOW_INPUT: DWORD = 0x0008;
    pub const ENABLE_MOUSE_INPUT: DWORD = 0x0010;
    pub const ENABLE_EXTENDED_FLAGS: DWORD = 0x0080;
    pub const ENABLE_VIRTUAL_TERMINAL_INPUT: DWORD = 0x0200;
    pub const ENABLE_PROCESSED_OUTPUT: DWORD = 0x0001;
    pub const ENABLE_VIRTUAL_TERMINAL_PROCESSING: DWORD = 0x0004;

    pub const COORD = extern struct { X: i16, Y: i16 };
    pub const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
    pub const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
        dwSize: COORD,
        dwCursorPosition: COORD,
        wAttributes: u16,
        srWindow: SMALL_RECT,
        dwMaximumWindowSize: COORD,
    };
} else struct {};

var vt_initialized = false;
/// VT processing actually enabled on the output console (windows).
/// False = the TUI's escape-sequence layer (DECSTBM 滚动区、绝对定位、
/// SGR) would print as raw bytes — main() gates the interactive REPL on
/// this. Posix: always true.
var vt_ok = !windows;
/// Original console codepages, restored at exit — leaving a cmd window
/// switched to 65001 changes how every later program prints (mojibake in
/// the shell the user returns to).
const Cp = if (windows) w.DWORD else u0;
var orig_in_cp: Cp = 0;
var orig_out_cp: Cp = 0;

/// Whether the output terminal accepts VT sequences. Meaningful only on
/// windows AFTER init(); posix terminals are VT by default.
pub fn vtEnabled() bool {
    return vt_ok;
}

/// One-shot at startup: enable VT processing + UTF-8 codepage on
/// windows; no-op on posix (terminals are VT by default there).
/// MUST run before the first byte of output (main() calls it first —
/// the startup banner used to print before this, i.e. under the ORIGINAL
/// console CP: on a default cmd.exe (GBK) the UTF-8 banner decoded as
/// garbage — the "Windows 打开有乱码" report class, 2026-11-13).
pub fn init() void {
    if (!windows or vt_initialized) return;
    vt_initialized = true;
    const out = w.GetStdHandle(w.STD_OUTPUT_HANDLE) orelse return;
    var mode: w.DWORD = 0;
    if (@backingInt(w.GetConsoleMode(out, &mode)) != 0) {
        mode |= w.ENABLE_VIRTUAL_TERMINAL_PROCESSING;
        vt_ok = @backingInt(w.SetConsoleMode(out, mode)) != 0;
        if (!vt_ok) {
            logger.warning("termio: VT processing not enabled (legacy conhost?)", .{});
        }
    }
    // Console CP 65001: ReadFile on the input console returns UTF-8 —
    // the byte-stream contract the whole editor layer assumes — and
    // WriteFile UTF-8 bytes render correctly.
    orig_in_cp = w.GetConsoleCP();
    orig_out_cp = w.GetConsoleOutputCP();
    _ = w.SetConsoleCP(65001);
    _ = w.SetConsoleOutputCP(65001);
    // Exit politeness: hand the shell back its original codepages. LIFO
    // cleanup registry (util/cleanup.zig) runs on every REPL exit path.
    const cleanup = @import("cleanup.zig");
    cleanup.register("termio-restore-cp", restoreConsoleCp) catch {};
}

fn restoreConsoleCp() void {
    if (!windows or !vt_initialized) return;
    if (orig_in_cp != 0 and orig_in_cp != 65001) _ = w.SetConsoleCP(orig_in_cp);
    if (orig_out_cp != 0 and orig_out_cp != 65001) _ = w.SetConsoleOutputCP(orig_out_cp);
}

/// Saved terminal mode — ONE SLOT PER GUARD (nested session + confirm
/// guards each own theirs; a module-global slot would let a nested
/// restore clobber the session's original mode — the exact bug class
/// menu.zig's per-instance `orig` field prevents on posix).
pub const Mode = if (windows) w.DWORD else std.c.termios;

/// Enter raw mode; `saved` receives the previous mode for a later
/// restore(). False when stdin is not a console/TTY (pipe) — same
/// contract as the old tcgetattr probe.
pub fn rawEnter(saved: *Mode, no_sig: bool) bool {
    if (windows) {
        const in = w.GetStdHandle(w.STD_INPUT_HANDLE) orelse return false;
        var mode: w.DWORD = 0;
        if (@backingInt(w.GetConsoleMode(in, &mode)) == 0) return false; // pipe
        saved.* = mode;
        // Clear line discipline + echo; PROCESSED_INPUT off = Ctrl-C
        // arrives as byte 0x03 (no_sig is effectively always true on
        // windows — the double-Ctrl-C exit consumes the byte, same as
        // posix ISIG off).
        var raw_mode = mode & ~(@as(w.DWORD, w.ENABLE_LINE_INPUT) | w.ENABLE_ECHO_INPUT | w.ENABLE_PROCESSED_INPUT);
        // Window-input reports resize as INPUT_RECORD events that surface
        // as garbage bytes in ReadFile — keep it off; termWidth re-queries
        // live. Mouse likewise (ziv never enables mouse reporting).
        raw_mode &= ~w.ENABLE_WINDOW_INPUT;
        raw_mode &= ~w.ENABLE_MOUSE_INPUT;
        // VT INPUT: arrow keys / Ctrl-combos must arrive as CSI byte
        // sequences (\x1b[A …) for the editor's parser — without this bit
        // legacy input translation may deliver nothing useful on ReadFile.
        // Windows Terminal's conpty usually implies it; setting it
        // explicitly is the stable contract. Older conhosts may reject the
        // bit: fall back to the mode without it rather than failing raw.
        raw_mode |= w.ENABLE_VIRTUAL_TERMINAL_INPUT;
        if (@backingInt(w.SetConsoleMode(in, raw_mode)) == 0) {
            raw_mode &= ~w.ENABLE_VIRTUAL_TERMINAL_INPUT;
            return @backingInt(w.SetConsoleMode(in, raw_mode)) != 0;
        }
        return true;
    } else {
        if (std.c.tcgetattr(0, saved) != 0) return false;
        var raw = saved.*;
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        if (no_sig) raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.iflag.IXON = false;
        raw.iflag.ICRNL = false;
        raw.cc[@backingInt(std.c.V.MIN)] = 1;
        raw.cc[@backingInt(std.c.V.TIME)] = 0;
        return std.c.tcsetattr(0, .NOW, &raw) == 0;
    }
}

pub fn rawRestore(saved: *const Mode) void {
    if (windows) {
        const in = w.GetStdHandle(w.STD_INPUT_HANDLE) orelse return;
        _ = w.SetConsoleMode(in, saved.*);
    } else {
        _ = std.c.tcsetattr(0, .NOW, @constCast(saved));
    }
}

/// Session keyboard-protocol push/pop (2026-11-12). Pushed once for the
/// whole session (bracketed paste ?2004 + kitty disambiguate >1u + xterm
/// modifyOtherKeys level 1); popped on every normal exit. modifyOtherKeys
/// L1 is what makes Shift+Enter/Ctrl+Enter arrive as CSI 13;2u/13;5u on
/// xterm-family terminals (VS Code, Windows Terminal, VTE) — level 1
/// only re-encodes MODIFIED well-known keys, never plain letters.
/// POSIX: written to fd 1 directly (callers reach here before any writer
/// exists). Windows: console API ignores VT input negotiation on the
/// input side — a no-op there (the editor still parses whatever the
/// terminal sends).
pub fn writeProtocol(push: bool) void {
    if (builtin.os.tag == .windows) return;
    const seq = if (push)
        "\x1b[?2004h\x1b[>1u\x1b[>4;1m"
    else
        "\x1b[<u\x1b[>4m\x1b[?2004l";
    _ = std.c.write(1, seq.ptr, seq.len); // libc write: no writer exists at push time
}

/// Toggle ONLY bracketed paste (CookedGuard): a y/N or answer read must
/// see a pasted answer verbatim, not wrapped in 200~/201~ markers.
pub fn writeBracketedPaste(on: bool) void {
    if (builtin.os.tag == .windows) return;
    _ = std.c.write(1, if (on) "\x1b[?2004h" else "\x1b[?2004l", 8);
}

/// 丢弃 tty 输入队列里未读的字节 —— 只在会话退出链上调用（弹协议
/// 之后）。2026-11-13 实发：会话协议（kitty/modifyOtherKeys）激活期
/// 间按下的组合键以 `ESC[9;5u`（Ctrl+Tab）等 CSI-u 编码进队列；ziv
/// 退出不排空的话，zsh 继承这些字节又解析不了 CSI-u，可打印尾巴
/// `9;5u` 被当字面文本插进提示符（实测 `~/temp/chat % 9;5u9;5u`）。
/// 实现走 TCSAFLUSH 而非 tcflush：TCSA 枚举三值 Darwin/Linux 数值
/// 一致（NOW=0/DRAIN=1/FLUSH=2，std.posix.TCSA 直接可用），而
/// tcflush 的 TCIFLUSH 两平台值不同（darwin 1 / linux 0）且 std.c
/// 未声明、还得自写 extern。原模式回放 = 只借 TCSAFLUSH 的「丢弃
/// 未读输入」副作用，模式零变化。
pub fn discardPendingInput() void {
    if (builtin.os.tag == .windows) return; // ConPTY 输入是事件队列，泄漏形态不同，不在此修复面
    var m: Mode = undefined;
    if (std.c.tcgetattr(0, &m) != 0) return;
    _ = std.c.tcsetattr(0, .FLUSH, &m);
}

/// fcntl 的 F_GETFL / F_SETFL：0.17 的 std.posix 没导出 fcntl，直接走 libc
/// （变参extern，实参传 c_int）。两常量 Darwin 与 Linux 数值相同。
extern "c" fn fcntl(fd: c_int, cmd: c_int, ...) c_int;
const F_GETFL: c_int = 3;
const F_SETFL: c_int = 4;
/// Darwin 0x0004；Linux 0o4000。
const O_NONBLOCK_BITS: c_int = if (builtin.os.tag == .linux) 0o4000 else 0x4;

/// 把键盘协议弹掉，但**绝不阻塞**（2026-12-10）。给信号兜底处理器用：
/// 那里此前刻意不写任何转义序列——pty 缓冲满时 write 会卡死在处理器里、
/// 永远走不到 re-raise（2026-11-07 套件卡死的根因）。代价是被信号杀掉的
/// ziv 把 kitty 协议永远留在终端里：之后 shell 里每个 Ctrl 键都是 CSI-u
/// 编码，zsh 解析不了就插一串 `9;5u`。这里临时给 fd 1 加 O_NONBLOCK 再写，
/// 缓冲满（EAGAIN）就放弃，写完立刻恢复原标志——O_NONBLOCK 留在共享的
/// 打开文件描述上会连累继承它的父进程。
pub fn popProtocolsNonBlocking() void {
    if (builtin.os.tag == .windows) return;
    const seq = "\x1b[<u\x1b[>4m\x1b[?2004l";
    const fl = fcntl(1, F_GETFL, @as(c_int, 0));
    if (fl < 0) return;
    if (fcntl(1, F_SETFL, fl | O_NONBLOCK_BITS) != 0) return;
    _ = std.c.write(1, seq.ptr, seq.len);
    _ = fcntl(1, F_SETFL, fl);
}

/// 归还终端之前的「输入沉降」（2026-12-10）：弹协议的序列发出去，到终端
/// 真正切换按键编码之间有延迟（终端仿真器忙、tmux / ssh 这类中间层转发
/// 都会放大它）。这期间按下的 Ctrl 键**仍按 CSI-u 编码**到达，落在一次性的
/// TCSAFLUSH 之后，于是漏给 shell（`9;5u7;5u` 即此）。所以弹完协议再等一小段，
/// 期间持续丢弃到达的输入。只在退出 / 挂起链上调用。
/// 调用期间终端应保持 raw（ISIG 关），到达的只是被丢弃的字节，不产生信号。
///
/// 2026-12-17：固定时长改为「等安静」——此前固定 80 ms，终端处理 pop 的延迟
/// 一旦更长，80 ms 之后到达的 CSI-u 仍会漏；现在每 10 ms 看一眼 fd，有数据就
/// 丢弃并把静默计时归零，连续 `quiet_ms` 无数据才算沉降完，总时长封顶
/// `max(quiet_ms, 4×quiet_ms)`（终端迟迟不切编码时不至于把退出卡住）。
/// `quiet_ms` 为 0 退化为原来的固定时长。
/// 「退出链上等安静仍不够」的情况见 `keepDrainingUntilExit`。
pub fn settleInput(quiet_ms: u32) void {
    if (builtin.os.tag == .windows) return;
    // 总时长 = 至少 quiet_ms，至多 max(quiet_ms, 4×quiet_ms)：80 → 320 ms。
    const max_ms = @max(quiet_ms, quiet_ms * 4);
    var waited: u32 = 0;
    var quiet: u32 = 0;
    while (waited < max_ms) : (waited += 10) {
        const ready = pollInput(10);
        discardPendingInput();
        if (ready > 0) quiet = 0 else quiet += 10;
        if (quiet_ms > 0 and quiet >= quiet_ms and waited >= quiet_ms) break;
    }
}

/// 退出链专用（2026-12-17）：`settleInput` 等到安静就返回，但终端处理 pop 的
/// 延迟可以比「安静窗口」更长——延迟期间到达的 CSI-u 按键落在沉降之后、
/// 进程退出之前，留在 cooked 队列里给 shell（Herdr 实测退出后提示符上稳定
/// 出现 `9;5u9;5u`）。进程没退 shell 就不读（它在 waitpid），所以这段窗口
/// 内 ziv 仍持有 fd 0、仍能 TCSAFLUSH。这里起一个 detached 线程，从现在起
/// 每 10 ms 清一次输入队列，直到进程退出——不增加退出耗时（主线程照常回收
/// 资源），窗口被完整覆盖。cooked 下回放当前模式只清队列、模式零变化
/// （macOS pty 实测）。只在退出链上调用一次；挂起链不用（挂起后 shell 立刻
/// 接管，线程会和 shell 抢读）。
var drain_thread_spawned: bool = false;

pub fn keepDrainingUntilExit() void {
    if (builtin.os.tag == .windows) return;
    if (drain_thread_spawned) return;
    drain_thread_spawned = true;
    const th = std.Thread.spawn(.{}, struct {
        fn run() void {
            while (true) {
                _ = pollInput(10);
                discardPendingInput();
            }
        }
    }.run, .{}) catch {
        drain_thread_spawned = false; // 没起来：下次调用可再试
        return;
    };
    th.detach(); // 进程退出即消亡，不 join
}

/// One cooked-with-echo confirmation read (menu.CookedGuard primitive).
pub fn cookedEnter(saved: *Mode) bool {
    if (windows) {
        const in = w.GetStdHandle(w.STD_INPUT_HANDLE) orelse return false;
        var mode: w.DWORD = 0;
        if (@backingInt(w.GetConsoleMode(in, &mode)) == 0) return false;
        saved.* = mode;
        const cooked = mode | w.ENABLE_LINE_INPUT | w.ENABLE_ECHO_INPUT;
        return @backingInt(w.SetConsoleMode(in, cooked)) != 0;
    } else {
        if (std.c.tcgetattr(0, saved) != 0) return false;
        var cooked = saved.*;
        cooked.lflag.ICANON = true;
        cooked.lflag.ECHO = true;
        cooked.iflag.ICRNL = true;
        return std.c.tcsetattr(0, .NOW, &cooked) == 0;
    }
}

/// stdin readiness: >0 ready, 0 timeout, -1 error/not-console.
pub fn pollInput(timeout_ms: i32) i32 {
    if (!windows) return pollInputPosix(timeout_ms);
    const in = w.GetStdHandle(w.STD_INPUT_HANDLE) orelse return -1;
    const rc = w.WaitForSingleObject(in, @intCast(timeout_ms));
    return switch (rc) {
        0 => 1, // WAIT_OBJECT_0
        0x102 => 0, // WAIT_TIMEOUT
        else => -1,
    };
}

pub fn termWidth() u16 {
    if (!windows) return sizePosix(.width);
    const out = w.GetStdHandle(w.STD_OUTPUT_HANDLE) orelse return 80;
    var info: w.CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (@backingInt(w.GetConsoleScreenBufferInfo(out, &info)) == 0) return 80;
    const cols = info.srWindow.Right - info.srWindow.Left + 1;
    return if (cols > 0) @intCast(cols) else 80;
}

pub fn termHeight() u16 {
    if (!windows) return sizePosix(.height);
    const out = w.GetStdHandle(w.STD_OUTPUT_HANDLE) orelse return 24;
    var info: w.CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (@backingInt(w.GetConsoleScreenBufferInfo(out, &info)) == 0) return 24;
    const rows = info.srWindow.Bottom - info.srWindow.Top + 1;
    return if (rows > 0) @intCast(rows) else 24;
}

pub fn stdinIsTty() bool {
    if (!windows) {
        var t: std.c.termios = undefined;
        return std.c.tcgetattr(0, &t) == 0;
    }
    const in = w.GetStdHandle(w.STD_INPUT_HANDLE) orelse return false;
    var mode: w.DWORD = 0;
    return @backingInt(w.GetConsoleMode(in, &mode)) != 0;
}

pub fn stdoutIsTty() bool {
    if (!windows) return std.c.isatty(1) == 1;
    const out = w.GetStdHandle(w.STD_OUTPUT_HANDLE) orelse return false;
    var mode: w.DWORD = 0;
    return @backingInt(w.GetConsoleMode(out, &mode)) != 0;
}

// ─── posix leftovers (poll + size still shared) ───

fn pollInputPosix(timeout_ms: i32) i32 {
    var pfd = [1]std.c.pollfd{.{ .fd = 0, .events = std.c.POLL.IN, .revents = 0 }};
    return std.c.poll(&pfd, 1, timeout_ms);
}

const Dim = enum { width, height };

fn sizePosix(dim: Dim) u16 {
    var ws: std.c.winsize = undefined;
    if (std.c.ioctl(0, std.c.T.IOCGWINSZ, &ws) == 0) {
        return switch (dim) {
            .width => if (ws.col > 0) ws.col else 80,
            .height => if (ws.row > 0) ws.row else 24,
        };
    }
    return switch (dim) {
        .width => 80,
        .height => 24,
    };
}
