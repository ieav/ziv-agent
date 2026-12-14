/// Ripgrep CLI wrapper — content search via rg, falling back to grep.
/// The backend choice is resolved ONCE per process (PATH scan, absolute
/// path cached in static buffers): the old flow spawned rg and fell back to
/// grep on failure for every single search — two process launches whenever
/// rg was absent, and a fresh PATH resolution even when present. Searches
/// now also run with a hard timeout and a 1 MiB capture cap, and parsing
/// stops at max_matches instead of materializing every hit.
const std = @import("std");
const find_executable = @import("find_executable.zig");

pub const GrepMatch = struct {
    file_path: []const u8,
    line_number: u32,
    line_content: []const u8,
};

pub const GrepResult = struct {
    matches: []GrepMatch,
    total_matches: usize,
    files_with_matches: usize,
    /// True when parsing stopped early at max_matches (the search child may
    /// have produced more hits than kept).
    truncated: bool = false,
    /// 搜索后端自己失败了（rg / grep 退出码 ≥ 2：正则语法错、路径不存在、
    /// 被当成选项的参数…）。2026-12-15 之前这类失败被吞成「0 条命中」，
    /// 调用方答 No matches found——一个写错的正则看起来像没有结果。
    /// `error_detail` 是 stderr 的首行（调用方经 freeResult 释放）。
    failed: bool = false,
    error_detail: ?[]u8 = null,
};

/// Hard wall-clock bound for one search invocation.
const search_timeout_s: i64 = 30;
/// Child stdout capture ceiling — bounds memory before parsing caps it.
const capture_limit: usize = 1024 * 1024;
/// Parsing stops here even if the capture is not yet exhausted.
pub const max_matches: usize = 500;

/// Which backend a search will use, resolved once. Static buffers — no
/// allocation, no teardown.
const Backend = enum { rg, grep, none };

var backend_once = std.Io.Mutex.init;
var resolved_backend: ?Backend = null;
var rg_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
var rg_path_len: usize = 0;
var grep_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
var grep_path_len: usize = 0;

/// Resolve the backend once (process lifetime). Needs an allocator only
/// transiently for findExecutable; paths land in static buffers.
fn resolveBackend(allocator: std.mem.Allocator, io: std.Io) Backend {
    backend_once.lockUncancelable(io);
    defer backend_once.unlock(io);
    if (resolved_backend) |b| return b;

    var b: Backend = .none;
    if (find_executable.findExecutable(allocator, "rg") catch null) |p| {
        defer allocator.free(p);
        if (p.len <= rg_path_buf.len) {
            @memcpy(rg_path_buf[0..p.len], p);
            rg_path_len = p.len;
            b = .rg;
        }
    }
    if (b == .none) {
        if (find_executable.findExecutable(allocator, "grep") catch null) |p| {
            defer allocator.free(p);
            if (p.len <= grep_path_buf.len) {
                @memcpy(grep_path_buf[0..p.len], p);
                grep_path_len = p.len;
                b = .grep;
            }
        }
    }
    resolved_backend = b;
    return b;
}

/// Free a GrepResult and every string it owns.
pub fn freeResult(allocator: std.mem.Allocator, result: GrepResult) void {
    for (result.matches) |m| {
        allocator.free(m.file_path);
        allocator.free(m.line_content);
    }
    allocator.free(result.matches);
    if (result.error_detail) |d| allocator.free(d);
}

/// stderr 的首行（最多 200 字节，不切断多字节字符）：给调用方拼报错用。
fn stderrHead(stderr: []const u8) []const u8 {
    const nl = std.mem.indexOfAny(u8, stderr, "\n\r") orelse stderr.len;
    const line = std.mem.trim(u8, stderr[0..nl], " \t");
    if (line.len <= 200) return line;
    var cut: usize = 200;
    while (cut > 0 and (line[cut] & 0xC0) == 0x80) cut -= 1;
    return line[0..cut];
}

/// Search for a pattern in files using ripgrep (rg), falling back to grep
/// when rg is not on PATH. Caller owns all returned data.
pub fn search(
    allocator: std.mem.Allocator,
    pattern: []const u8,
    path: []const u8,
    io: std.Io,
) !GrepResult {
    return switch (resolveBackend(allocator, io)) {
        // -H / --with-filename：搜索目标是单个文件时 rg 与 grep 默认都不打印
        // 文件名（"3:text"），解析器要的是 "path:line:text"——此前整行被丢，
        // 模型拿到 "No matches found."（2026-12-08 效率批 D 的测试撞出来的
        // 原有 bug：对单个文件的 Grep 从来搜不到东西）。
        // `-e <pattern>`、路径前加 `--`（2026-12-15）：此前模式和路径都当位置
        // 参数传，以 `-` 开头的搜索词（`--flag`、`-x`）被 rg / grep 解析成选项，
        // 退出码 2 → 被吞成「0 条命中」。
        .rg => searchWith(rg_path_buf[0..rg_path_len], &.{
            "--no-heading",
            "--line-number",
            "--with-filename",
            "--color=never",
            // Per-file match cap: bounds pathological single files so the
            // child's own output stays sane alongside the capture limit.
            "-m",
            "1000",
            "-e",
            pattern,
            "--",
            path,
        }, allocator, io),
        .grep => searchWith(grep_path_buf[0..grep_path_len], &.{
            "-rnH",
            "--color=never",
            "-E",
            "-m",
            "1000",
            "-e",
            pattern,
            "--",
            path,
        }, allocator, io),
        .none => error.NoSearchBackend,
    };
}

fn searchWith(
    exe: []const u8,
    extra_argv: []const []const u8,
    allocator: std.mem.Allocator,
    io: std.Io,
) !GrepResult {
    var argv = try allocator.alloc([]const u8, 1 + extra_argv.len);
    defer allocator.free(argv);
    argv[0] = exe;
    @memcpy(argv[1..], extra_argv);

    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromSeconds(search_timeout_s),
            .clock = .awake,
        } },
        .stdout_limit = std.Io.Limit.limited(capture_limit),
        .stderr_limit = std.Io.Limit.limited(16 * 1024),
    }) catch |err| switch (err) {
        error.Timeout => return error.SearchTimedOut,
        else => return err,
    };
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    // exit 1 = "no matches" (not an error); exit 2+（或被信号打死）= 后端自己
    // 失败——带上 stderr 首行如实上报，不冒充「0 条命中」。
    if (result.term != .exited or result.term.exited > 1) {
        const head = stderrHead(result.stderr);
        const detail: ?[]u8 = if (head.len > 0) try allocator.dupe(u8, head) else try allocator.print("search backend exited abnormally (pattern may be invalid or the path missing)", .{});
        return .{ .matches = &.{}, .total_matches = 0, .files_with_matches = 0, .failed = true, .error_detail = detail };
    }

    return parseGrepOutput(allocator, result.stdout);
}

fn parseGrepOutput(allocator: std.mem.Allocator, output: []const u8) !GrepResult {
    var matches = std.ArrayList(GrepMatch).empty;
    defer matches.deinit(allocator);

    var files_seen = std.ArrayList([]const u8).empty;
    defer files_seen.deinit(allocator);

    var truncated = false;
    var lines = std.mem.splitSequence(u8, output, "\n");
    while (lines.next()) |line| {
        if (line.len == 0) continue;

        // Parse format: "path:line_num:content"
        const colon1 = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const colon2 = std.mem.indexOfScalarPos(u8, line, colon1 + 1, ':') orelse continue;

        const file_path = try allocator.dupe(u8, line[0..colon1]);
        errdefer allocator.free(file_path);
        const line_num_str = line[colon1 + 1 .. colon2];
        const line_num = std.fmt.parseInt(u32, line_num_str, 10) catch {
            allocator.free(file_path);
            continue;
        };
        const content = try allocator.dupe(u8, line[colon2 + 1 ..]);
        errdefer allocator.free(content);

        try matches.append(allocator, .{
            .file_path = file_path,
            .line_number = line_num,
            .line_content = content,
        });

        // Track unique files
        var seen = false;
        for (files_seen.items) |f| {
            if (std.mem.eql(u8, f, file_path)) {
                seen = true;
                break;
            }
        }
        if (!seen) try files_seen.append(allocator, file_path);

        if (matches.items.len >= max_matches) {
            truncated = true;
            break;
        }
    }

    return .{
        .matches = try matches.toOwnedSlice(allocator),
        .total_matches = matches.items.len,
        .files_with_matches = files_seen.items.len,
        .truncated = truncated,
    };
}

test "parseGrepOutput caps at max_matches and marks truncated" {
    const alloc = std.testing.allocator;
    // max_matches + 5 lines of input.
    var input: std.ArrayList(u8) = .empty;
    defer input.deinit(alloc);
    var i: usize = 0;
    while (i < max_matches + 5) : (i += 1) {
        try input.print(alloc, "src/f{d}.zig:{d}:hit\n", .{ i, i + 1 });
    }
    const result = try parseGrepOutput(alloc, input.items);
    defer freeResult(alloc, result);
    try std.testing.expectEqual(max_matches, result.matches.len);
    try std.testing.expect(result.truncated);
}

test "parseGrepOutput exit-1-style empty output" {
    const alloc = std.testing.allocator;
    const result = try parseGrepOutput(alloc, "");
    defer freeResult(alloc, result);
    try std.testing.expectEqual(@as(usize, 0), result.matches.len);
    try std.testing.expect(!result.truncated);
}

test "search: a '-' leading pattern is a pattern, a broken regex reports failure (2026-12-15)" {
    // 需要 PATH 上有 rg 或 grep（仓库自己的测试环境两者都有）；都没有就跳过。
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_rg_{d}", .{@import("time.zig").nowMillis()});
    const Dir = std.Io.Dir;
    try Dir.cwd().createDirPath(io, dir);
    defer Dir.cwd().deleteTree(io, dir) catch {};
    var fbuf: [160]u8 = undefined;
    const file = try std.mem.print(&fbuf, "{s}/a.txt", .{dir});
    try Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "uses --verbose-flag here\nplain line\n" });

    // `-` 开头的搜索词：以前当位置参数传，被 rg / grep 解析成选项 → 退出码 2
    // → 被吞成 0 条命中。
    const r1 = try search(alloc, "--verbose-flag", dir, io);
    defer freeResult(alloc, r1);
    try std.testing.expect(!r1.failed);
    try std.testing.expectEqual(@as(usize, 1), r1.matches.len);

    // 正则语法错：如实报失败并带 stderr 首行，不冒充「没有命中」。
    const r2 = try search(alloc, "(unclosed", dir, io);
    defer freeResult(alloc, r2);
    try std.testing.expect(r2.failed);
    try std.testing.expect(r2.error_detail != null and r2.error_detail.?.len > 0);
    try std.testing.expectEqual(@as(usize, 0), r2.matches.len);

    // 路径不存在同样是失败，不是 0 条命中。
    const r3 = try search(alloc, "plain", "/definitely/not/a/dir", io);
    defer freeResult(alloc, r3);
    try std.testing.expect(r3.failed);
}
