/// ToolSearch tool — search available tools by keyword.
///
/// 2026-12-16：两处修——① 搜索范围从内置静态表改成**运行时注册表**（含 `agent`
/// 与 `mcp__<server>__<tool>` 动态工具；此前 MCP 工具根本搜不到）；② 匹配不区分
/// 大小写（此前 `"bash"` 无结果）。带上下文的版本由 REPL 注册时接上（与 AskUserQuestion
/// 同一机制）；没有上下文时退回静态表。
const std = @import("std");
const registry = @import("registry.zig");
const runtime_registry = @import("runtime_registry.zig");

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const query = registry.getStringField(input, "query") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: query") catch "", .is_error = true };
    return search(alloc, query, registry.default_tools);
}

/// ctx = *RuntimeRegistry（REPL 启动时接上；工具列表跟着 MCP 连接 / 断开变）。
pub fn executeCtx(ctx_opaque: ?*anyopaque, alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const query = registry.getStringField(input, "query") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: query") catch "", .is_error = true };
    const reg: *runtime_registry.RuntimeRegistry = @ptrCast(@alignCast(ctx_opaque orelse return search(alloc, query, registry.default_tools)));
    return search(alloc, query, reg.definitions());
}

fn containsFold(alloc: std.mem.Allocator, haystack: []const u8, needle_lower: []const u8) bool {
    const h = std.ascii.allocLowerString(alloc, haystack) catch return false;
    defer alloc.free(h);
    return std.mem.indexOf(u8, h, needle_lower) != null;
}

fn search(alloc: std.mem.Allocator, query: []const u8, tools_list: []const registry.ToolDefinition) !registry.ToolResult {
    const q = std.ascii.allocLowerString(alloc, query) catch return error.OutOfMemory;
    defer alloc.free(q);

    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(alloc);

    try output.appendSlice(alloc, "Matching tools:\n");

    var found: usize = 0;
    for (tools_list) |tool| {
        const match = containsFold(alloc, tool.name, q) or
            containsFold(alloc, tool.description, q) or
            (tool.search_hint != null and containsFold(alloc, tool.search_hint.?, q));

        if (match) {
            try output.appendSlice(alloc, "  ");
            try output.appendSlice(alloc, tool.name);
            try output.appendSlice(alloc, ": ");
            try output.appendSlice(alloc, tool.description);
            try output.append(alloc, '\n');
            found += 1;
        }
    }

    if (found == 0) {
        try output.appendSlice(alloc, "  No tools found matching query.\n");
    }

    return registry.ToolResult{ .output = try output.toOwnedSlice(alloc) };
}

fn toolSearchIsConcurrencySafe(_: std.json.Value) bool {
    return true;
}

test "ToolSearch: case-insensitive; the ctx version sees runtime (MCP-style) tools (2026-12-16)" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    // 静态表：小写 "bash" 命中 Bash（此前大小写敏感，无结果）。
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(alloc);
    try input.put(alloc, "query", .{ .string = "bash" });
    const r = try execute(alloc, .{ .object = input }, io);
    defer alloc.free(r.output);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "  Bash: ") != null);
    // 运行时注册表里注册一个 MCP 形态的动态工具：ctx 版本搜得到，静态版本搜不到。
    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();
    _ = try reg.registerDynamic("mcp__websearch__search", "web search", "{\"type\":\"object\"}", struct {
        fn f(_: ?*anyopaque, _: std.mem.Allocator, _: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
            return .{ .output = "" };
            // （不会被调用：只借它注册一个 MCP 形态的名字）
        }
    }.f, null, true, false);
    const rc = try executeCtx(@ptrCast(&reg), alloc, .{ .object = input }, io);
    defer alloc.free(rc.output);
    var q2: std.json.ObjectMap = .empty;
    defer q2.deinit(alloc);
    try q2.put(alloc, "query", .{ .string = "websearch" });
    const rc2 = try executeCtx(@ptrCast(&reg), alloc, .{ .object = q2 }, io);
    defer alloc.free(rc2.output);
    try std.testing.expect(std.mem.indexOf(u8, rc2.output, "mcp__websearch__search") != null);
    const rs = try execute(alloc, .{ .object = q2 }, io);
    defer alloc.free(rs.output);
    try std.testing.expect(std.mem.indexOf(u8, rs.output, "mcp__websearch__search") == null);
}
