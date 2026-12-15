//! 系统剪贴板里的图（2026-12-16，TODO P63）：Ctrl+V 粘贴截图。
//!
//! 终端的粘贴事件只传文本，图要自己读剪贴板。macOS 走 `osascript`（系统自带，
//! 不用装 pngpaste）：`clipboard info` 看有没有 «class PNGf»，`the clipboard as
//! «class PNGf»` 拿到的是 `«data PNGf<hex>»` 文本，hex 解开就是 PNG 字节。
//! Linux（wl-paste / xclip）与 Windows（PowerShell Get-Clipboard）同构，按需再加。
const std = @import("std");
const builtin = @import("builtin");
const wincompat = @import("wincompat.zig");
const llm = @import("../llm/mod.zig");
const logger = @import("log.zig");

pub const ClipboardImage = struct {
    media_type: llm.provider.ImageMediaType,
    /// 原始字节（alloc 持有）。
    data: []u8,
};

pub const ClipboardError = error{
    /// 这个平台还没接（Linux / Windows 待做）。
    UnsupportedPlatform,
    /// 剪贴板里没有图（只有文字）。
    NoImage,
    /// 系统工具跑不起来 / 超时 / 输出不认识。
    ReadFailed,
    OutOfMemory,
};

fn closeFd(fd: std.posix.fd_t, io: std.Io) void {
    (@as(std.Io.File, .{ .handle = fd, .flags = .{ .nonblocking = false } })).close(io);
}

const CAP: usize = 64 * 1024 * 1024; // 剪贴板图的上限（PNG 文本 hex 后 ×2 再限）

/// 跑一个命令、收齐 stdout（stderr 丢弃），带 5s 看门狗。返回 alloc 持有的字节。
fn capture(alloc: std.mem.Allocator, io: std.Io, argv: []const []const u8) ![]u8 {
    const pipe = wincompat.pipeBlocking() catch return error.ReadFailed;
    const out_pipe = pipe;
    var child = std.process.spawn(io, .{
        .exe = .detect,
        .argv = argv,
        .stdin = .ignore,
        .stdout = .{ .file = .{ .handle = out_pipe[1], .flags = .{ .nonblocking = false } } },
        .stderr = .ignore,
        .pgid = 0,
    }) catch |e| {
        closeFd(out_pipe[0], io);
        closeFd(out_pipe[1], io);
        logger.warning("clipboard: spawn {s} failed: {}", .{ argv[0], e });
        return error.ReadFailed;
    };
    // 看门狗：osascript 偶尔会挂（无会话 / 权限弹窗）；5s 杀进程组。
    const Watch = struct {
        fn run(pid: @TypeOf(child.id), done: *std.atomic.Value(bool)) void {
            var waited: u32 = 0;
            while (waited < 5000) : (waited += 100) {
                wincompat.sleepMs(100);
                if (done.load(.acquire)) return;
            }
            if (pid) |p| wincompat.killGroup(p);
        }
    };
    var done = std.atomic.Value(bool).init(false);
    const th = std.Thread.spawn(.{}, Watch.run, .{ child.id, &done }) catch null;
    const stdout_file: std.Io.File = .{ .handle = out_pipe[0], .flags = .{ .nonblocking = false } };
    closeFd(out_pipe[1], io); // 父进程不留写端：子进程退出即 EOF
    var buf: [64 * 1024]u8 = undefined;
    var fr = stdout_file.reader(io, &buf);
    const out = fr.interface.allocRemaining(alloc, .limited(CAP)) catch |e| {
        if (child.id) |p| wincompat.killGroup(p);
        done.store(true, .release);
        if (th) |t| t.join();
        stdout_file.close(io);
        _ = child.kill(io);
        return if (e == error.StreamTooLong) error.ReadFailed else error.OutOfMemory;
    };
    done.store(true, .release);
    if (th) |t| t.join();
    stdout_file.close(io);
    _ = child.kill(io); // 收尸（子进程此时多半已退出）
    return out;
}

/// 剪贴板里有没有图。
pub fn hasImage(alloc: std.mem.Allocator, io: std.Io) bool {
    if (builtin.os.tag != .macos) return false;
    const info = capture(alloc, io, &.{ "osascript", "-e", "clipboard info" }) catch return false;
    defer alloc.free(info);
    return std.mem.indexOf(u8, info, "PNGf") != null or std.mem.indexOf(u8, info, "JPEG") != null;
}

/// `«data PNGf89504e47…»` → 字节。类名固定 4 个字符（PNGf / JPEG…——"f" 本身是
/// 十六进制字符，不能按"到第一个 hex 为止"切）；到 `»` 为止是 hex。不认识 → null。
pub fn parseAppleScriptData(text: []const u8, alloc: std.mem.Allocator) ?[]u8 {
    const marker = std.mem.indexOf(u8, text, "«data ") orelse return null;
    const rest_all = text[marker + "«data ".len ..];
    if (rest_all.len < 4 + 16) return null;
    const rest = rest_all[4..];
    var end: usize = 0;
    while (end < rest.len and isHex(rest[end])) : (end += 1) {}
    const hex = rest[0..end];
    if (hex.len < 16 or hex.len % 2 != 0) return null;
    const out = alloc.alloc(u8, hex.len / 2) catch return null;
    var k: usize = 0;
    while (k < out.len) : (k += 1) {
        out[k] = (hexVal(hex[k * 2]) << 4) | hexVal(hex[k * 2 + 1]);
    }
    return out;
}

fn isHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
}
fn hexVal(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

/// 读剪贴板里的图（macOS：PNG）。
pub fn readImage(alloc: std.mem.Allocator, io: std.Io) ClipboardError!ClipboardImage {
    if (builtin.os.tag != .macos) return error.UnsupportedPlatform;
    if (!hasImage(alloc, io)) return error.NoImage;
    const text = capture(alloc, io, &.{ "osascript", "-e", "the clipboard as «class PNGf»" }) catch return error.ReadFailed;
    defer alloc.free(text);
    const data = parseAppleScriptData(text, alloc) orelse return error.ReadFailed;
    return .{ .media_type = .png, .data = data };
}

test "parseAppleScriptData decodes «data PNGf…» hex (2026-12-16)" {
    const alloc = std.testing.allocator;
    const text = "\xc2\xabdata PNGf89504E470D0A1A0A00000000\xc2\xbb\n";
    const bytes = parseAppleScriptData(text, alloc) orelse return error.NoParse;
    defer alloc.free(bytes);
    try std.testing.expectEqualSlices(u8, &.{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0 }, bytes);
    try std.testing.expect(parseAppleScriptData("«data PNGf12»", alloc) == null); // 奇数长度 / 太短
    try std.testing.expect(parseAppleScriptData("plain text", alloc) == null);
}
