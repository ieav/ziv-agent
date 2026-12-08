/// Grep tool — search file contents for patterns using ripgrep or built-in search.
///
/// 上下文行（2026-12-08 效率批 D）：`context` 参数让每条命中带上前后各 N
/// 行。此前结果只有 `path:line: text` 一行——模型 grep 到位置后必须再
/// FileRead 一轮才看得到代码（基准里定位阶段 2–4 轮都是这个形状）。默认
/// 0 = 原行为；总上下文有字节预算，超出的命中退回单行，不撑爆上下文。
const std = @import("std");
const registry = @import("registry.zig");
const ripgrep = @import("../util/ripgrep.zig");
const code_index = @import("../knowledge/code_index.zig");

/// context 参数的上限（每侧行数）。
const max_context: usize = 50;
/// 所有命中加起来最多这么多字节的上下文块；之后的命中只列单行。
const context_budget: usize = 20 * 1024;
/// 为取上下文而读入的文件上限（与 FileRead 的 1 MiB 同口径）。
const context_read_cap: usize = 1024 * 1024;

/// 一条命中：路径、行号（1 起）、命中行文本。切片全部借用（索引结果的
/// 归调用方释放；rg 结果归 freeResult）——render 只读。
const Hit = struct { path: []const u8, line: usize, text: []const u8 };

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, io: std.Io) anyerror!registry.ToolResult {
    const pattern = registry.getStringField(input, "pattern") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: pattern") catch "", .is_error = true };
    const path = registry.getStringField(input, "path") orelse ".";
    const max_results: u32 = @intCast(registry.getIntField(input, "maxResults") orelse 100);
    const context: usize = @intCast(@min(registry.getIntField(input, "context") orelse 0, max_context));

    // P6 dual-path: a PLAIN LITERAL pattern can be served by the code
    // index (FTS is keyword, not regex) — no rg spawn at all. Any stale hit
    // (file changed since it was indexed) forces the real scan below.
    if (code_index.isLiteralPattern(pattern)) {
        const r = code_index.queryLiteral(alloc, io, pattern, path, max_results);
        var served = r.stats.served_from_index;
        defer {
            for (r.matches) |*m| code_index.freeMatch(alloc, m.*);
            if (r.matches.len > 0) alloc.free(r.matches);
        }
        if (served) {
            // 命中切片归 r.matches 所有——在 defer 释放之前就地渲染。
            const hits = try alloc.alloc(Hit, r.matches.len);
            defer alloc.free(hits);
            for (r.matches, 0..) |m, i| hits[i] = .{ .path = m.path, .line = m.lineno, .text = m.body };
            return render(alloc, io, hits, context, false, "\x1b[2m[…索引命中 — .ziv/index.db]\x1b[0m\n");
        }
        _ = &served;
    }

    const search_result = ripgrep.search(alloc, pattern, path, io) catch |err| switch (err) {
        error.NoSearchBackend => return registry.ToolResult{
            .output = alloc.dupe(u8, "Error: neither rg nor grep is available on PATH") catch "",
            .is_error = true,
        },
        error.SearchTimedOut => return registry.ToolResult{
            .output = try alloc.print("Error: search timed out after 30s: {s}", .{pattern}),
            .is_error = true,
        },
        else => return registry.ToolResult{
            .output = try alloc.print("Error: search failed: {}", .{err}),
            .is_error = true,
        },
    };

    defer ripgrep.freeResult(alloc, search_result);
    const n = @min(search_result.matches.len, max_results);
    const hits = try alloc.alloc(Hit, n);
    defer alloc.free(hits);
    for (search_result.matches[0..n], 0..) |m, i| hits[i] = .{ .path = m.file_path, .line = m.line_number, .text = m.line_content };
    return render(alloc, io, hits, context, search_result.truncated, null);
}

/// 渲染：context == 0 → 每条一行 `path:line: text`；否则在字节预算内每条
/// 一个带行号的代码块（命中行标 `>`），读不到文件的命中退回单行。
fn render(alloc: std.mem.Allocator, io: std.Io, hits: []const Hit, context: usize, truncated: bool, tail: ?[]const u8) !registry.ToolResult {
    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(alloc);

    // 最近一个文件的正文与行首偏移表（命中按文件成簇，整表只建一次）。
    var file_contents: ?[]u8 = null;
    var file_path: ?[]const u8 = null;
    var line_starts: std.ArrayList(usize) = .empty;
    defer {
        if (file_contents) |c| alloc.free(c);
        line_starts.deinit(alloc);
    }

    var budget: usize = context_budget;
    var shown_with_context: usize = 0;
    for (hits) |h| {
        var rendered_block = false;
        if (context > 0 and budget > 0) {
            if (file_path == null or !std.mem.eql(u8, file_path.?, h.path)) {
                if (file_contents) |c| alloc.free(c);
                file_contents = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, h.path, alloc, .limited(context_read_cap)) catch null;
                file_path = h.path;
                line_starts.clearRetainingCapacity();
                if (file_contents) |c| {
                    var off: usize = 0;
                    var it = std.mem.splitSequence(u8, c, "\n");
                    while (it.next()) |seg| {
                        try line_starts.append(alloc, off);
                        off += seg.len + 1;
                        if (off >= c.len) break;
                    }
                }
            }
            if (file_contents) |c| {
                if (h.line >= 1 and h.line <= line_starts.items.len) {
                    const first = h.line - @min(context, h.line - 1); // 1 起，不下探到 0
                    const last = @min(h.line + context, line_starts.items.len);
                    var block: std.ArrayList(u8) = .empty;
                    defer block.deinit(alloc);
                    var ok = true;
                    ok = ok and print(alloc, &block, "{s}:{d}:\n", .{ h.path, h.line });
                    var ln = first;
                    while (ok and ln <= last) : (ln += 1) {
                        const start = line_starts.items[ln - 1];
                        const end = if (ln < line_starts.items.len) line_starts.items[ln] - 1 else c.len; // 不含换行
                        const body = std.mem.trimEnd(u8, c[start..end], "\r");
                        ok = ok and print(alloc, &block, "{s}{d:6}  {s}\n", .{ if (ln == h.line) ">" else " ", ln, body });
                    }
                    if (ok) {
                        if (block.items.len > budget) {
                            // 这一条放不下就停：后面的命中全部单行，不再逐个试。
                            budget = 0;
                        } else {
                            budget -= block.items.len + 1;
                            try output.appendSlice(alloc, block.items);
                            try output.append(alloc, '\n'); // 块间空行
                            shown_with_context += 1;
                            rendered_block = true;
                        }
                    }
                }
            }
        }
        if (!rendered_block) {
            try output.print(alloc, "{s}:{d}: {s}\n", .{ h.path, h.line, h.text });
        }
    }

    if (hits.len == 0) {
        try output.appendSlice(alloc, "No matches found.\n");
    } else if (context > 0 and shown_with_context < hits.len and shown_with_context > 0) {
        try output.print(alloc, "… ({d} of {d} matches shown without context — narrow the pattern/path or lower maxResults to give every match its context)\n", .{ hits.len - shown_with_context, hits.len });
    }
    if (truncated) {
        try output.appendSlice(alloc, "… (search output truncated — narrow the pattern or path)\n");
    }
    if (tail) |t| try output.appendSlice(alloc, t);
    return registry.ToolResult{ .output = try output.toOwnedSlice(alloc) };
}

fn print(alloc: std.mem.Allocator, out: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) bool {
    out.print(alloc, fmt, args) catch return false;
    return true;
}

fn grepIsConcurrencySafe(_: std.json.Value) bool {
    return true;
}

test "grep context: hit lines carry numbered neighbours; default stays one line per hit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const ts: u32 = @truncate(@as(u64, @bitCast(@import("../util/time.zig").nowMillis())));
    const dir = try alloc.print("/tmp/ziv_grep_ctx_{d}", .{ts});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const path = try std.mem.concat(alloc, u8, &.{ dir, "/sample.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "alpha\nbeta\ngamma TARGET one\ndelta\nepsilon TARGET two\nzeta\neta\n" });

    // 正则走真实扫描（新文件不在索引里）；无搜索后端的机器跳过。
    const args = struct {
        fn call(a: std.mem.Allocator, p: []const u8, ctx: ?i64) !std.json.Value {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(a, "pattern", .{ .string = "TARGET.*one|TARGET two" });
            try obj.put(a, "path", .{ .string = p });
            if (ctx) |c| try obj.put(a, "context", .{ .integer = c });
            return .{ .object = obj };
        }
    }.call;

    const plain = try execute(alloc, try args(alloc, path, null), io);
    if (std.mem.indexOf(u8, plain.output, "NoSearchBackend") != null or std.mem.indexOf(u8, plain.output, "search failed") != null) return error.SkipZigTest;
    // 默认：一条一行，没有代码块。
    try std.testing.expect(std.mem.indexOf(u8, plain.output, ":3: gamma TARGET one\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.output, ":5: epsilon TARGET two\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.output, "  beta") == null);

    // context=2：第 3 行的块是 1–5 行（顶到文件头），第 5 行的块是 3–7 行；
    // 块与块之间空一行。
    const rich = try execute(alloc, try args(alloc, path, 2), io);
    const block3 = try std.mem.concat(alloc, u8, &.{
        path,                            ":3:\n",
        "      1  alpha\n",              "      2  beta\n",
        ">     3  gamma TARGET one\n",   "      4  delta\n",
        "      5  epsilon TARGET two\n", "\n",
    });
    try std.testing.expect(std.mem.indexOf(u8, rich.output, block3) != null);
    const block5 = try std.mem.concat(alloc, u8, &.{
        path,                            ":5:\n",
        "      3  gamma TARGET one\n",   "      4  delta\n",
        ">     5  epsilon TARGET two\n", "      6  zeta\n",
        "      7  eta\n",                "\n",
    });
    try std.testing.expect(std.mem.indexOf(u8, rich.output, block5) != null);
    try std.testing.expect(std.mem.indexOf(u8, rich.output, "     0  ") == null); // 不下探到第 0 行
    try std.testing.expect(std.mem.indexOf(u8, rich.output, "     8  ") == null); // 文件尾之后不虚增行
}
