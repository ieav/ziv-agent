/// Input sanitization — clean and validate user/tool inputs.
const std = @import("std");

/// Sanitize a file path — reject path traversal attempts.
/// Returns error if path contains ".." traversal or null bytes.
pub fn sanitizeFilePath(path: []const u8) !void {
    if (path.len == 0) return error.EmptyPath;
    for (path) |ch| {
        if (ch == 0) return error.NullByte;
    }
    // Check for ".." traversal
    var it = std.mem.splitSequence(u8, path, "/");
    while (it.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return error.PathTraversal;
    }
}

/// Check if a path is a protected system path that should never be modified.
pub fn isProtectedPath(path: []const u8) bool {
    const protected = [_][]const u8{
        "/etc/",
        "/usr/",
        "/bin/",
        "/sbin/",
        "/System/",
        "\\Windows\\",
        "\\Program Files\\",
    };
    for (protected) |prefix| {
        if (std.mem.startsWith(u8, path, prefix)) return true;
    }
    return false;
}

/// 受保护路径的**根本身**（`/etc`、`/usr`，不带尾斜杠）：`rm -rf /etc` 与
/// `rm -rf /etc/x` 一样该问（2026-12-29，P65 #3）。isProtectedPath 是
/// startsWith 带尾斜杠的前缀表，裸根名永远命不中。
pub fn isProtectedRoot(path: []const u8) bool {
    const roots = [_][]const u8{ "/etc", "/usr", "/bin", "/sbin", "/System" };
    for (roots) |r| {
        if (std.mem.eql(u8, path, r)) return true;
    }
    return false;
}

/// Check if a path is within a project's .git directory.
pub fn isGitPath(path: []const u8) bool {
    // 2026-12-14：不带前导斜杠的相对路径（`.git/hooks/pre-commit`）也算——
    // 原先只认 `/.git/`，相对写法漏在外面。
    return std.mem.indexOf(u8, path, "/.git/") != null or
        std.mem.startsWith(u8, path, ".git/") or std.mem.eql(u8, path, ".git") or
        std.mem.indexOf(u8, path, "\\.git\\") != null or
        std.mem.endsWith(u8, path, "/.git") or
        std.mem.endsWith(u8, path, "\\.git");
}

/// Check if a path is within .claude directory.
pub fn isClaudePath(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "/.claude/") != null or
        std.mem.startsWith(u8, path, ".claude/") or
        std.mem.indexOf(u8, path, "\\.claude\\") != null;
}

/// ziv 自己的配置文件（`.ziv/settings.json` / `settings.local.json`）。写它等于
/// 改权限模式、加 allow 规则、挂钩子——下一个提示符热重载就生效，所以它必须和
/// `.git/`、`.claude/` 一样属于"要问用户"的受保护路径（2026-12-14 审查：批准
/// "让子代理改文件"之后，它能静默写出一条通往任意命令的路）。
pub fn isZivSettingsPath(path: []const u8) bool {
    return std.mem.indexOf(u8, path, "/.ziv/settings") != null or
        std.mem.startsWith(u8, path, ".ziv/settings") or
        std.mem.indexOf(u8, path, "\\.ziv\\settings") != null;
}

/// Sanitize a shell command — detect obvious injection patterns.
/// This is NOT comprehensive security, just a first-pass filter.
pub fn detectInjectionPattern(command: []const u8) ?[]const u8 {
    // Check for common injection patterns
    const dangerous = [_]struct { pattern: []const u8, reason: []const u8 }{
        .{ .pattern = "rm -rf /", .reason = "recursive root delete" },
        .{ .pattern = ":(){:|:&};:", .reason = "fork bomb" },
        .{ .pattern = "dd if=/dev/zero", .reason = "disk overwrite" },
        .{ .pattern = "mkfs.", .reason = "filesystem format" },
        .{ .pattern = "> /dev/sd", .reason = "direct device write" },
    };
    for (dangerous) |d| {
        if (std.mem.indexOf(u8, command, d.pattern) != null) return d.reason;
    }
    return null;
}

test "sanitizeFilePath" {
    try sanitizeFilePath("/home/user/file.txt");
    try std.testing.expectError(error.PathTraversal, sanitizeFilePath("../../../etc/passwd"));
    try std.testing.expectError(error.EmptyPath, sanitizeFilePath(""));
}

test "isProtectedPath" {
    try std.testing.expect(isProtectedPath("/etc/passwd"));
    try std.testing.expect(!isProtectedPath("/home/user/project/file.zig"));
}

test "detectInjectionPattern" {
    try std.testing.expect(detectInjectionPattern("rm -rf /") != null);
    try std.testing.expect(detectInjectionPattern("echo hello") == null);
}
