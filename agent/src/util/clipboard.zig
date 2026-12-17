//! 系统剪贴板里的图（2026-12-16，TODO P63）：Ctrl+V 粘贴截图。
//!
//! 终端的粘贴事件只传文本，图要自己读剪贴板。
//!   macOS   `osascript -l JavaScript`（系统自带，不用装 pngpaste）：JXA 经 AppKit
//!           把剪贴板的 PNG 直接**写成临时文件**再读（2026-12-16 改）。此前走
//!           `the clipboard as «class PNGf»` 让 AppleScript 吐十六进制文本——一张
//!           385 KB 的图 osascript 自己 2.2 s、再解 77 万字符 hex 又 3 s；JXA
//!           写文件 0.05 s。剪贴板只有 JPEG/TIFF 时经 NSImage 转 PNG。
//!   Linux   Wayland `wl-paste --type image/png` / X11 `xclip -t image/png -o`：输出
//!           直接是字节；类型清单看有没有图。两个工具都要用户自己装。
//!   Windows PowerShell `Get-Clipboard -Format Image` 存成临时 PNG 再读。
//! Linux / Windows 的分支没有真机验过（2026-12-16 只有 macOS 实跑）。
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
    /// 这个平台没接 / 没有图形会话（Linux 既无 WAYLAND_DISPLAY 也无 DISPLAY）。
    UnsupportedPlatform,
    /// 剪贴板里没有图（只有文字）。
    NoImage,
    /// 系统工具跑不起来 / 超时 / 输出不认识。
    ReadFailed,
    /// Linux 没装 xclip / wl-clipboard。
    ToolMissing,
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

/// Linux 上用哪个工具读剪贴板：Wayland（有 WAYLAND_DISPLAY）→ wl-paste；
/// 否则有 DISPLAY → xclip；都没有 → null（没有图形会话）。
pub const LinuxTool = enum { wl_paste, xclip };

/// 列剪贴板里有哪些 MIME 类型（Linux）；macOS / Windows 不走这条。
fn listTypesArgv(tool: LinuxTool) []const []const u8 {
    return switch (tool) {
        .wl_paste => &.{ "wl-paste", "--list-types" },
        .xclip => &.{ "xclip", "-selection", "clipboard", "-t", "TARGETS", "-o" },
    };
}

/// 读剪贴板里的 PNG（Linux）：输出直接是字节，不用解 hex。
fn readArgv(tool: LinuxTool) []const []const u8 {
    return switch (tool) {
        .wl_paste => &.{ "wl-paste", "--type", "image/png" },
        .xclip => &.{ "xclip", "-selection", "clipboard", "-t", "image/png", "-o" },
    };
}

/// 类型清单里有没有图片类型（`image/png` 等）。
pub fn typesListHasImage(list: []const u8) bool {
    return std.mem.indexOf(u8, list, "image/png") != null or
        std.mem.indexOf(u8, list, "image/jpeg") != null or
        std.mem.indexOf(u8, list, "image/") != null;
}

const ps_has_image = "if (Get-Clipboard -Format Image) { 'yes' } else { 'no' }";

/// 临时文件名去重：pid + 进程内序号（Zig 0.17 没有 std.crypto.random）。
var tmp_seq: std.atomic.Value(u32) = .init(0);
fn tmpUniq() u32 {
    const pid32: u32 = @truncate(@as(u64, @bitCast(wincompat.pid())));
    return pid32 ^ tmp_seq.fetchAdd(1, .monotonic) *% 7919;
}

/// 剪贴板里有没有图。
pub fn hasImage(alloc: std.mem.Allocator, io: std.Io) bool {
    switch (builtin.os.tag) {
        .macos => {
            const info = capture(alloc, io, &.{ "osascript", "-e", "clipboard info" }) catch return false;
            defer alloc.free(info);
            return std.mem.indexOf(u8, info, "PNGf") != null or std.mem.indexOf(u8, info, "JPEG") != null;
        },
        .linux => {
            const tool = linuxToolEnv() orelse return false;
            const list = capture(alloc, io, listTypesArgv(tool)) catch return false;
            defer alloc.free(list);
            return typesListHasImage(list);
        },
        .windows => {
            const out = capture(alloc, io, &.{ "powershell", "-NoProfile", "-Command", ps_has_image }) catch return false;
            defer alloc.free(out);
            return std.mem.indexOf(u8, out, "yes") != null;
        },
        else => return false,
    }
}

fn linuxToolEnv() ?LinuxTool {
    const env_mod = @import("env.zig");
    if (env_mod.get("WAYLAND_DISPLAY") != null) return .wl_paste;
    if (env_mod.get("DISPLAY") != null) return .xclip;
    return null;
}

/// JXA：剪贴板的 PNG 字节原样写到 argv[0]；没有 PNG 类型（只有 JPEG/TIFF）就经
/// NSImage → bitmap rep 转 PNG。成功 'yes'，剪贴板没有图 'no'。
const jxa_write_png =
    \\ObjC.import('AppKit');
    \\function run(argv) {
    \\  const pb = $.NSPasteboard.generalPasteboard;
    \\  var d = pb.dataForType($.NSPasteboardTypePNG);
    \\  if (d.isNil()) {
    \\    const img = $.NSImage.alloc.initWithPasteboard(pb);
    \\    if (img.isNil()) return 'no';
    \\    const rep = $.NSBitmapImageRep.imageRepWithData(img.TIFFRepresentation);
    \\    if (rep.isNil()) return 'no';
    \\    d = rep.representationUsingTypeProperties($.NSBitmapImageFileTypePNG, $());
    \\    if (d.isNil()) return 'no';
    \\  }
    \\  return d.writeToFileAtomically(argv[0], true) ? 'yes' : 'no';
    \\}
;

/// `«data PNGf89504e47…»` → 字节。类名固定 4 个字符（PNGf / JPEG…——"f" 本身是
/// 十六进制字符，不能按"到第一个 hex 为止"切）；到 `»` 为止是 hex。不认识 → null。
/// 读取已改走 JXA 写文件，这里只留给旧路径的单测。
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

/// 读剪贴板里的图（统一成 PNG）。
pub fn readImage(alloc: std.mem.Allocator, io: std.Io) ClipboardError!ClipboardImage {
    switch (builtin.os.tag) {
        .macos => {
            // JXA 把剪贴板的图写成临时 PNG（见文件头）；'no' = 剪贴板里没有图。
            const tmp = alloc.print("{s}/ziv-clip-{d}.png", .{ @import("env.zig").get("TMPDIR") orelse "/tmp", tmpUniq() }) catch return error.OutOfMemory;
            defer alloc.free(tmp);
            const out = capture(alloc, io, &.{ "osascript", "-l", "JavaScript", "-e", jxa_write_png, tmp }) catch return error.ReadFailed;
            defer alloc.free(out);
            if (std.mem.indexOf(u8, out, "yes") == null) return error.NoImage;
            const data = std.Io.Dir.cwd().readFileAlloc(io, tmp, alloc, .limited(CAP)) catch return error.ReadFailed;
            std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
            return .{ .media_type = .png, .data = data };
        },
        .linux => {
            // 没有图形会话 / 没装工具：分开说，用户知道该装什么。
            const tool = linuxToolEnv() orelse return error.UnsupportedPlatform;
            const list = capture(alloc, io, listTypesArgv(tool)) catch return error.ToolMissing;
            defer alloc.free(list);
            if (!typesListHasImage(list)) return error.NoImage;
            const data = capture(alloc, io, readArgv(tool)) catch return error.ReadFailed;
            return .{ .media_type = .png, .data = data };
        },
        .windows => {
            // PowerShell 把剪贴板里的图存成临时 PNG 再读（Get-Clipboard 不能直接吐字节）。
            const tmp = alloc.print("{s}\\ziv-clip-{d}.png", .{ @import("env.zig").get("TEMP") orelse "C:\\Windows\\Temp", tmpUniq() }) catch return error.OutOfMemory;
            defer alloc.free(tmp);
            const script = alloc.print("$i = Get-Clipboard -Format Image; if ($i -eq $null) {{ 'no' }} else {{ $i.Save('{s}'); 'yes' }}", .{tmp}) catch return error.OutOfMemory;
            defer alloc.free(script);
            const out = capture(alloc, io, &.{ "powershell", "-NoProfile", "-Command", script }) catch return error.ReadFailed;
            defer alloc.free(out);
            if (std.mem.indexOf(u8, out, "yes") == null) return error.NoImage;
            const data = std.Io.Dir.cwd().readFileAlloc(io, tmp, alloc, .limited(CAP)) catch return error.ReadFailed;
            std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
            return .{ .media_type = .png, .data = data };
        },
        else => return error.UnsupportedPlatform,
    }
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

test "linux clipboard: type-list parsing and tool argv tables (2026-12-16)" {
    try std.testing.expect(typesListHasImage("image/png\ntext/plain"));
    try std.testing.expect(typesListHasImage("image/jpeg"));
    try std.testing.expect(!typesListHasImage("text/plain\nSTRING"));
    try std.testing.expectEqualStrings("wl-paste", listTypesArgv(.wl_paste)[0]);
    try std.testing.expectEqualStrings("--list-types", listTypesArgv(.wl_paste)[1]);
    try std.testing.expectEqualStrings("xclip", readArgv(.xclip)[0]);
    try std.testing.expectEqualStrings("-t", readArgv(.xclip)[3]);
    try std.testing.expectEqualStrings("image/png", readArgv(.xclip)[4]);
}
