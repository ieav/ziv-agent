/// Filesystem operations — cross-platform file/dir operations.
/// Each function spins up a private Io instance for the Zig 0.17 std.Io API;
/// these are one-shot utilities, not hot-path helpers.
const std = @import("std");

/// Check if a file exists at the given path.
pub fn fileExists(path: []const u8) bool {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    std.Io.Dir.cwd().access(io_state.io(), path, .{}) catch return false;
    return true;
}

/// Check if a directory exists at the given path.
pub fn dirExists(path: []const u8) bool {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    var dir = std.Io.Dir.cwd().openDir(io_state.io(), path, .{}) catch return false;
    dir.close(io_state.io());
    return true;
}

/// Ensure a directory exists, creating it and parents if necessary.
pub fn ensureDir(path: []const u8) !void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    std.Io.Dir.cwd().createDirPath(io_state.io(), path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
}

/// Read a file's contents. Returns owned slice.
pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max_size: usize) ![]u8 {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    return std.Io.Dir.readFileAlloc(
        std.Io.Dir.cwd(),
        io_state.io(),
        path,
        allocator,
        std.Io.Limit.limited(max_size),
    );
}

/// Write data to a file, creating it if necessary.
pub fn writeFile(path: []const u8, data: []const u8) !void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io_state.io(), .{
        .sub_path = path,
        .data = data,
    });
}

/// Copy a file from src to dst.
pub fn copyFile(src: []const u8, dst: []const u8) !void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(cwd, src, cwd, dst, io_state.io(), .{});
}

/// Delete a file. Returns true if file was deleted, false if it didn't exist.
pub fn deleteFile(path: []const u8) bool {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    if (std.fs.path.isAbsolute(path)) {
        std.Io.Dir.deleteFileAbsolute(io_state.io(), path) catch return false;
    } else {
        std.Io.Dir.cwd().deleteFile(io_state.io(), path) catch return false;
    }
    return true;
}

/// Get file size in bytes. Returns 0 if file doesn't exist.
pub fn fileSize(path: []const u8) !u64 {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    const st = try std.Io.Dir.cwd().statFile(io_state.io(), path, .{});
    return st.size;
}

/// Rename/move a file.
pub fn rename(old_path: []const u8, new_path: []const u8) !void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    const cwd = std.Io.Dir.cwd();
    try cwd.rename(cwd, old_path, cwd, new_path, io_state.io());
}

/// List files in a directory. Caller owns returned slice and each element.
pub fn listDir(allocator: std.mem.Allocator, path: []const u8) ![][]u8 {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    var dir = try std.Io.Dir.cwd().openDir(io_state.io(), path, .{ .iterate = true });
    defer dir.close(io_state.io());

    var result = std.ArrayList([]u8).empty;
    defer result.deinit(allocator);

    var iter = dir.iterate();
    while (try iter.next(io_state.io())) |entry| {
        if (entry.kind == .file) {
            const name = try allocator.dupe(u8, entry.name);
            try result.append(allocator, name);
        }
    }
    return result.toOwnedSlice(allocator);
}

test "fileExists" {
    try std.testing.expect(!fileExists("/nonexistent/file.txt"));
}

test "ensureDir" {
    const tmp = "/tmp/ziv_fs_test";
    try ensureDir(tmp);
    try std.testing.expect(dirExists(tmp));
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    std.Io.Dir.cwd().deleteTree(io_state.io(), tmp) catch {};
}

/// 原子落盘(F2,2026-11-20;2026-11-22 提公用):同目录 tmp + rename。
/// truncate+整写期间并发读者会读到半截(加载侧 `parse catch return`
/// 静默丢整层);rename 后读者要么全旧要么全新。tmp 显式 0600(rename
/// 后即最终权限,带密钥的文件不落默认 0644)。与同文件其它一次性工具
/// 不同,本函数接受调用方 io——调用点均在持 io 的路径上,省线程起停。
/// 写败/rename 败原样上抛,残留 .tmp 尽力清理。
pub const EntryKind = @TypeOf(@as(std.Io.Dir.Entry, undefined).kind);

/// 目录项的真实类型：`iterate()` 对符号链接报 `.sym_link`，这里跟到目标再判
/// （2026-12-16：技能目录 / CLAUDE.md 是软链时此前被静默跳过）。stat 失败 → 入参的 kind。
pub fn entryKindFollowing(io: std.Io, dir_path: []const u8, name: []const u8, reported: EntryKind, buf: []u8) EntryKind {
    if (reported != .sym_link) return reported;
    const full = std.mem.print(buf, "{s}/{s}", .{ dir_path, name }) catch return reported;
    const st = std.Io.Dir.cwd().statFile(io, full, .{}) catch return reported;
    return st.kind;
}

/// 源码 / 配置文件的原子写（2026-12-16，FileWrite / FileEdit 改走这里）：
/// tmp + rename，**保留原文件的权限**（此前两个工具直接 writeFile：写到一半被杀或
/// 满盘会留下空 / 残文件；而 writeFileAtomic 把权限写死 0o600，源码文件套它会
/// 丢可执行位、变 0600）。新文件用默认权限。路径是软链时写到链接指向的目标——
/// rename 会把软链本身换成普通文件。
pub fn writeFileAtomicPreserving(io: std.Io, path: []const u8, data: []const u8, alloc: std.mem.Allocator) !void {
    const target = try resolveSymlink(io, path, alloc);
    defer if (target.ptr != path.ptr) alloc.free(target);
    var mode: std.Io.File.Permissions = .default_file;
    if (std.Io.Dir.cwd().statFile(io, target, .{})) |st| {
        mode = st.permissions;
    } else |_| {}
    const tmp = try alloc.print("{s}.ziv-{d}.tmp", .{ target, @import("wincompat.zig").pid() });
    defer alloc.free(tmp);
    std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{
        .sub_path = tmp,
        .data = data,
        .flags = .{ .permissions = mode },
    }) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return err;
    };
    const cwd = std.Io.Dir.cwd();
    cwd.rename(tmp, cwd, target, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return err;
    };
}

/// 路径是软链 → 它指向的目标（相对路径按所在目录解析）；不是 / 读不出 → 原路径。
fn resolveSymlink(io: std.Io, path: []const u8, alloc: std.mem.Allocator) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().readLink(io, path, &buf) catch return path;
    const link = buf[0..n];
    if (std.fs.path.isAbsolute(link)) return alloc.dupe(u8, link);
    const dir = std.fs.path.dirname(path) orelse ".";
    return alloc.print("{s}/{s}", .{ dir, link });
}

pub fn writeFileAtomic(io: std.Io, path: []const u8, data: []const u8, alloc: std.mem.Allocator) !void {
    // tmp 名带 pid（2026-12-20）：同目录并发的原子写（多窗口的 .reply /
    // pending 落盘）不再互相 rename 走对方写到一半的文件——带 pid 的
    // writeFileAtomicPreserving 早已如此，这条主路径补齐。
    const tmp = try alloc.print("{s}.ziv-{d}.tmp", .{ path, @import("wincompat.zig").pid() });
    defer alloc.free(tmp);
    std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{
        .sub_path = tmp,
        .data = data,
        .flags = .{
            .permissions = if (@import("builtin").os.tag == .windows)
                .default_file
            else
                @enumFromInt(0o600),
        },
    }) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return err;
    };
    const cwd = std.Io.Dir.cwd();
    cwd.rename(tmp, cwd, path, io) catch |err| {
        std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
        return err;
    };
}

test "writeFileAtomicPreserving: keeps the mode, writes via the symlink target, leaves no tmp (2026-12-16)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // 权限位 / 软链语义不同
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const dir = try alloc.print("{s}/ziv_atomic_{d}", .{ @import("time.zig").tmpRoot(), @import("wincompat.zig").pid() });
    defer alloc.free(dir);
    std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = try alloc.print("{s}/script.sh", .{dir});
    defer alloc.free(path);

    // 0755 的脚本：改写后权限不变（直接 writeFileAtomic 会把它变成 0600）。
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "old", .flags = .{ .permissions = @enumFromInt(0o755) } });
    try writeFileAtomicPreserving(io, path, "new", alloc);
    const st = try std.Io.Dir.cwd().statFile(io, path, .{});
    const got_mode: u32 = @intCast(@as(std.posix.mode_t, @intFromEnum(st.permissions)));
    try std.testing.expectEqual(@as(u32, 0o755), got_mode & 0o777); // stat 带文件类型位（S_IFREG）
    const body = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64));
    defer alloc.free(body);
    try std.testing.expectEqualStrings("new", body);
    // 目录里没有残留的 tmp。
    var d = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var names: usize = 0;
    while (try it.next(io)) |e| {
        names += 1;
        try std.testing.expect(std.mem.indexOf(u8, e.name, ".ziv-") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), names);

    // 软链：写到链接指向的目标，链接本身还是链接。
    const real = try alloc.print("{s}/real.txt", .{dir});
    defer alloc.free(real);
    const link = try alloc.print("{s}/link.txt", .{dir});
    defer alloc.free(link);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "r0" });
    try std.Io.Dir.cwd().symLink(io, "real.txt", link, .{});
    try writeFileAtomicPreserving(io, link, "via link", alloc);
    const rb = try std.Io.Dir.cwd().readFileAlloc(io, real, alloc, .limited(64));
    defer alloc.free(rb);
    try std.testing.expectEqualStrings("via link", rb);
    var lbuf: [256]u8 = undefined;
    try std.testing.expect(std.Io.Dir.cwd().readLink(io, link, &lbuf) catch 0 > 0);
}
