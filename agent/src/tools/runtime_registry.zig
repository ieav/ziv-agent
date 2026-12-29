/// Runtime-extensible tool registry (M1).
///
/// The comptime ToolRegistry generic stays for the built-in tools (tests
/// still use it); this runtime view is what the REPL owns. MCP tools are
/// registered here at session start (or when a server connects) with
/// namespaced names — `mcp__<server>__<tool>` — and everything downstream
/// (tool declarations, permission gate, parallel orchestration, /tools)
/// reads from the same list.
const std = @import("std");
const registry = @import("registry.zig");
const llm = @import("../llm/mod.zig");

const Entry = struct {
    def: registry.ToolDefinition,
    /// True when name/description/input_schema are heap copies the
    /// registry owns (dynamic tools); built-ins point at comptime literals.
    owned: bool,
};

pub const RuntimeRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(Entry) = .empty,
    defs_cache: ?[]registry.ToolDefinition = null,
    /// Wire specs maintained in sync with entries (always duped so every
    /// spec is freed uniformly).
    specs: std.ArrayList(llm.ToolSpec) = .empty,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        var self = Self{ .allocator = allocator };
        for (registry.default_tools) |tool| {
            self.entries.append(allocator, .{ .def = tool, .owned = false }) catch {};
            const spec = llm.ToolSpec{
                .name = tool.name,
                .description = tool.description,
                .input_schema = tool.input_schema,
            };
            self.appendSpec(spec) catch {};
        }
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.defs_cache) |c| self.allocator.free(c);
        for (self.entries.items) |e| {
            if (e.owned) {
                self.allocator.free(e.def.name);
                self.allocator.free(e.def.description);
                self.allocator.free(e.def.input_schema);
            }
        }
        self.entries.deinit(self.allocator);
        for (self.specs.items) |s| {
            self.allocator.free(s.name);
            self.allocator.free(s.description);
            self.allocator.free(s.input_schema);
        }
        self.specs.deinit(self.allocator);
    }

    fn appendSpec(self: *Self, spec: llm.ToolSpec) !void {
        try self.specs.append(self.allocator, .{
            .name = try self.allocator.dupe(u8, spec.name),
            .description = try self.allocator.dupe(u8, spec.description),
            .input_schema = try self.allocator.dupe(u8, spec.input_schema),
        });
    }

    /// Register a dynamic tool. All strings are copied; `execute_ctx_fn` +
    /// `execute_ctx` are the trampoline the MCP bridge uses (ctx = server
    /// session). `concurrency_safe` opts the tool into parallel batches —
    /// the MCP bridge passes it for server-declared readOnlyHint tools,
    /// which are serialized per-session by McpSession's call mutex (so the
    /// claim being wrong cannot corrupt the wire, only overserialize).
    /// Rejects name collisions with anything already registered.
    /// 非破坏性（is_destructive=false）的便捷形态；要声明破坏性用
    /// registerDynamicOpts（2026-12-29，P65 2.5）。
    pub fn registerDynamic(
        self: *Self,
        name: []const u8,
        description: []const u8,
        input_schema: []const u8,
        execute_ctx_fn: *const fn (?*anyopaque, std.mem.Allocator, std.json.Value, std.Io) anyerror!registry.ToolResult,
        execute_ctx: ?*anyopaque,
        concurrency_safe: bool,
        read_only: bool,
    ) !void {
        try self.registerDynamicOpts(name, description, input_schema, execute_ctx_fn, execute_ctx, .{
            .concurrency_safe = concurrency_safe,
            .read_only = read_only,
        });
    }

    pub const DynamicOpts = struct {
        concurrency_safe: bool,
        /// 复审 🟡7（2026-11-19）：动态工具的只读声明与并发安全解耦——
        /// ScheduleWakeup 只碰内存/时间（read_only=true → default 免询、
        /// plan 放行）但不可并发（会话级 auto_submit 槽位）。MCP 的
        /// readOnlyHint 是服务器自宣、不可审计——read_only 恒传 false
        /// （🔴2：default 模式维持 ask 门，见 mcp/session.zig 调用点）；
        /// agent 工具两者皆否。
        read_only: bool,
        /// 破坏性声明（2026-12-29，P65 2.5）：MCP 桥接传服务器的
        /// `annotations.destructiveHint == true`（显式声明才认，未标注按非破坏
        /// 性——与 MCP 规范的"缺省 true"不同，见 mcp/session.zig）。破坏性在
        /// 管道里的效果：accept_edits 不再放行、auto 走两步口径、plan 照旧拒。
        /// agent / ScheduleWakeup / ToolRecall 都是非破坏性。
        is_destructive: bool = false,
    };

    pub fn registerDynamicOpts(
        self: *Self,
        name: []const u8,
        description: []const u8,
        input_schema: []const u8,
        execute_ctx_fn: *const fn (?*anyopaque, std.mem.Allocator, std.json.Value, std.Io) anyerror!registry.ToolResult,
        execute_ctx: ?*anyopaque,
        opts: DynamicOpts,
    ) !void {
        if (self.findByName(name) != null) return error.ToolNameTaken;
        if (self.defs_cache) |c| self.allocator.free(c);
        self.defs_cache = null;
        try self.entries.append(self.allocator, .{
            .def = .{
                .name = try self.allocator.dupe(u8, name),
                .description = try self.allocator.dupe(u8, description),
                .input_schema = try self.allocator.dupe(u8, input_schema),
                .execute_fn = unreachable_fn,
                .execute_ctx_fn = execute_ctx_fn,
                .execute_ctx = execute_ctx,
                .is_read_only = opts.read_only,
                // MCP 工具不可审计：default 模式下 ask 门来自 is_read_only=false
                //（旧注释写"destructive unknown"，实际此前恒为 false）；
                // 现在只有服务器显式声明 destructiveHint 才标破坏性。
                .is_destructive = opts.is_destructive,
                .is_concurrency_safe_fn = if (opts.concurrency_safe) dynamicConcurrencySafe else null,
            },
            .owned = true,
        });
        try self.appendSpec(.{ .name = name, .description = description, .input_schema = input_schema });
    }

    /// Concurrency predicate for opt-in dynamic tools (MCP readOnlyHint).
    fn dynamicConcurrencySafe(_: std.json.Value) bool {
        return true;
    }

    /// Remove every dynamic tool whose name starts with `prefix`
    /// (e.g. "mcp__playwright__"). Returns how many were removed.
    pub fn removeByPrefix(self: *Self, prefix: []const u8) usize {
        if (self.defs_cache) |c| self.allocator.free(c);
        self.defs_cache = null;
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.entries.items.len) {
            const e = self.entries.items[i];
            if (e.owned and std.mem.startsWith(u8, e.def.name, prefix)) {
                self.allocator.free(e.def.name);
                self.allocator.free(e.def.description);
                self.allocator.free(e.def.input_schema);
                _ = self.entries.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) self.rebuildSpecs() catch {};
        return removed;
    }

    fn rebuildSpecs(self: *Self) !void {
        for (self.specs.items) |s| {
            self.allocator.free(s.name);
            self.allocator.free(s.description);
            self.allocator.free(s.input_schema);
        }
        self.specs.clearRetainingCapacity();
        for (self.entries.items) |e| {
            try self.appendSpec(.{
                .name = e.def.name,
                .description = e.def.description,
                .input_schema = e.def.input_schema,
            });
        }
    }

    /// Find a tool by name or alias.
    pub fn findByName(self: *Self, name: []const u8) ?*const registry.ToolDefinition {
        for (self.entries.items) |*e| {
            if (e.def.matchesName(name)) return &e.def;
        }
        return null;
    }

    /// Wire-format tool declarations for CompleteOptions.tools.
    pub fn toolSpecs(self: *const Self) []const llm.ToolSpec {
        return self.specs.items;
    }

    /// Compact view for orchestration/partition calls (they want
    /// []const ToolDefinition, not our Entry pairs). Cached; rebuilt on
    /// any mutation.
    pub fn definitions(self: *Self) []const registry.ToolDefinition {
        if (self.defs_cache) |c| return c;
        const out = self.allocator.alloc(registry.ToolDefinition, self.entries.items.len) catch return &.{};
        for (self.entries.items, 0..) |e, i| out[i] = e.def;
        self.defs_cache = out;
        return out;
    }

    pub fn count(self: *const Self) usize {
        return self.entries.items.len;
    }

    /// Placeholder execute_fn for dynamic entries — never called because
    /// ToolDefinition.execute() dispatches to execute_ctx_fn when set.
    fn unreachable_fn(_: std.mem.Allocator, _: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
        return error.DynamicToolHasNoStaticExecutor;
    }
};

// ── Tests ──

fn testExec(_: ?*anyopaque, allocator: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    _ = input;
    return .{ .output = allocator.dupe(u8, "dyn-ok") catch "" };
}

test "RuntimeRegistry: built-ins present, specs in sync" {
    var reg = RuntimeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try std.testing.expectEqual(registry.default_tools.len, reg.count());
    try std.testing.expect(reg.findByName("Bash") != null);
    try std.testing.expect(reg.findByName("Shell") != null); // alias
    try std.testing.expectEqual(reg.count(), reg.toolSpecs().len);
    // /tools output must stay byte-identical to the comptime view: same
    // names in the same order.
    for (registry.default_tools, 0..) |tool, i| {
        try std.testing.expectEqualStrings(tool.name, reg.definitions()[i].name);
        try std.testing.expectEqualStrings(tool.name, reg.toolSpecs()[i].name);
    }
}

test "RuntimeRegistry: dynamic register, lookup, prefix removal" {
    var reg = RuntimeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.registerDynamic("mcp__srv__echo", "Echo", "{\"type\":\"object\"}", testExec, null, false, false);
    try reg.registerDynamic("mcp__srv__ro", "ReadOnly", "{}", testExec, null, true, true);
    try std.testing.expect(reg.findByName("mcp__srv__echo") != null);
    try std.testing.expect(reg.findByName("mcp__srv__ro").?.isConcurrencySafe(.null));
    try std.testing.expectEqual(registry.default_tools.len + 2, reg.toolSpecs().len);

    // Duplicate names are rejected.
    try std.testing.expectError(error.ToolNameTaken, reg.registerDynamic("mcp__srv__echo", "x", "{}", testExec, null, false, false));

    // execute() dispatches through the ctx trampoline.
    const def = reg.findByName("mcp__srv__echo").?;
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const res = try def.execute(std.testing.allocator, .null, io_state.io());
    defer std.testing.allocator.free(res.output); // 3df5d90 起 output 恒堆分配
    try std.testing.expectEqualStrings("dyn-ok", res.output);

    // Concurrency opt-in is reflected in the definition.
    try std.testing.expect(!reg.findByName("mcp__srv__echo").?.isConcurrencySafe(.null));

    // Prefix removal drops only the dynamic tools.
    const removed = reg.removeByPrefix("mcp__srv__");
    try std.testing.expectEqual(@as(usize, 2), removed);
    try std.testing.expect(reg.findByName("mcp__srv__echo") == null);
    try std.testing.expectEqual(registry.default_tools.len, reg.count());
    try std.testing.expectEqual(registry.default_tools.len, reg.toolSpecs().len);
}

test "RuntimeRegistry: registerDynamicOpts carries a destructive declaration (2026-12-29)" {
    // P65 2.5：此前 MCP 工具的 is_destructive 恒为 false——服务器显式声明的
    // destructiveHint 被忽略，accept_edits 放行、auto 不走两步口径。
    var reg = RuntimeRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.registerDynamicOpts("mcp__fs__delete", "Delete", "{}", testExec, null, .{ .concurrency_safe = false, .read_only = false, .is_destructive = true });
    try reg.registerDynamic("mcp__fs__echo", "Echo", "{}", testExec, null, false, false);
    try std.testing.expect(reg.findByName("mcp__fs__delete").?.isDestructive(.null));
    try std.testing.expect(!reg.findByName("mcp__fs__echo").?.isDestructive(.null));
    // 破坏性声明进管道：accept_edits 不再自动放行它（回落 ask）。
    const auth = @import("auth_mode.zig");
    const ctx = registry.PermissionContext{ .mode = .accept_edits, .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{} };
    try std.testing.expect(auth.checkToolPermission(reg.findByName("mcp__fs__delete").?, .null, &ctx) == .ask);
    try std.testing.expect(auth.checkToolPermission(reg.findByName("mcp__fs__echo").?, .null, &ctx) == .allow);
}
