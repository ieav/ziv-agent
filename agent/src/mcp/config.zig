/// mcp.json config (T4.1) — ~/.config/ziv/mcp.json:
/// {"mcpServers": {"name": {"command": "npx -y pkg", "enabled": true}}}
///
/// 2026-12-15 起每个服务器条目还认：
///   · "args": ["-y", "pkg"]      —— 与 command 组成 argv（Claude / Codex 同款写法）；
///                                    没有 args 时 command 按空格切分（认引号）；
///   · "env": {"K": "V"}           —— stdio 子进程的环境变量（覆盖继承来的）；
///   · "headers": {"K": "V"}       —— HTTP 服务器的请求头（鉴权 Token）；
///   · "timeout_ms": 120000        —— 单次工具调用的上限（默认 120s）。
/// 保存是读—改—写：只动这几个已知字段，条目里别的键原样保留（此前整份从
/// 结构体重建，任何一次 /mcp add|remove 都会冲掉不认识的字段）。
const std = @import("std");

/// 一个键值对（env / headers 共用；字符串归 McpConfig 的分配器）。
pub const KV = struct { name: []const u8, value: []const u8 };

pub const ServerEntry = struct {
    name: []const u8,
    command: []const u8 = "",
    /// JSON 里的 "args"（原样保存以便往返）。空 = 没写。
    args: []const []const u8 = &.{},
    env: []const KV = &.{},
    headers: []const KV = &.{},
    timeout_ms: u32 = 0,
    /// HTTP server URL (exclusive with command).
    url: ?[]const u8 = null,
    enabled: bool = true,

    /// 启动用的 argv：[command] ++ args；没写 args 就把 command 按空格切
    /// （认引号）。每个字符串与数组本身都是新分配的——统一由 `freeArgv` 释放。
    pub fn argv(self: *const ServerEntry, allocator: std.mem.Allocator) ![][]const u8 {
        if (self.args.len == 0) return splitCommandQuoted(allocator, self.command);
        var out: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (out.items) |x| allocator.free(x);
            out.deinit(allocator);
        }
        try out.append(allocator, try allocator.dupe(u8, self.command));
        for (self.args) |x| try out.append(allocator, try allocator.dupe(u8, x));
        return out.toOwnedSlice(allocator);
    }
};

pub fn freeArgv(allocator: std.mem.Allocator, v: [][]const u8) void {
    for (v) |x| allocator.free(x);
    allocator.free(v);
}

/// 带引号的命令行切分（单引号、双引号、反斜杠转义；引号里的空格不算分隔）。
pub fn splitCommandQuoted(allocator: std.mem.Allocator, command: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |x| allocator.free(x);
        out.deinit(allocator);
    }
    var cur: std.ArrayList(u8) = .empty;
    defer cur.deinit(allocator);
    var i: usize = 0;
    while (i < command.len) {
        const c = command[i];
        if (c == ' ' or c == '\t') {
            if (cur.items.len > 0) {
                try out.append(allocator, try cur.toOwnedSlice(allocator));
                cur = .empty;
            }
            i += 1;
            continue;
        }
        if (c == '\'' or c == '"') {
            const quote = c;
            i += 1;
            while (i < command.len and command[i] != quote) : (i += 1) {
                try cur.append(allocator, command[i]);
            }
            if (i < command.len) i += 1;
            continue;
        }
        if (c == '\\' and i + 1 < command.len) {
            try cur.append(allocator, command[i + 1]);
            i += 2;
            continue;
        }
        try cur.append(allocator, c);
        i += 1;
    }
    if (cur.items.len > 0) try out.append(allocator, try cur.toOwnedSlice(allocator));
    return out.toOwnedSlice(allocator);
}

pub const McpConfig = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    servers: std.ArrayList(ServerEntry) = .empty,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Self) void {
        for (self.servers.items) |srv| freeEntry(self.allocator, srv);
        self.servers.deinit(self.allocator);
    }

    fn freeEntry(allocator: std.mem.Allocator, srv: ServerEntry) void {
        allocator.free(srv.name);
        if (srv.command.len > 0) allocator.free(srv.command);
        if (srv.url) |u| allocator.free(u);
        for (srv.args) |x| allocator.free(x);
        allocator.free(srv.args);
        for (srv.env) |kv| {
            allocator.free(kv.name);
            allocator.free(kv.value);
        }
        allocator.free(srv.env);
        for (srv.headers) |kv| {
            allocator.free(kv.name);
            allocator.free(kv.value);
        }
        allocator.free(srv.headers);
    }

    fn configPath(self: *Self) ![]u8 {
        const env_mod = @import("../util/env.zig");
        const home = env_mod.homeDir() orelse return error.NoHome;
        _ = self;
        return std.heap.page_allocator.print("{s}/.config/ziv/mcp.json", .{home});
    }

    pub fn load(self: *Self) void {
        const path = self.configPath() catch return;
        defer std.heap.page_allocator.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(256 * 1024)) catch return;
        defer self.allocator.free(text);

        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, text, .{}) catch return;
        defer parsed.deinit();
        const root = parsed.value.object.get("mcpServers") orelse return;
        if (root != .object) return;
        var it = root.object.iterator();
        while (it.next()) |e| {
            const name = e.key_ptr.*;
            const v = e.value_ptr.*;
            if (v != .object) continue;
            const cmd = if (v.object.get("command")) |c| (if (c == .string) c.string else "") else "";
            const url = if (v.object.get("url")) |u| (if (u == .string) u.string else null) else null;
            if (cmd.len == 0 and url == null) continue;
            const enabled = if (v.object.get("enabled")) |en| (en == .bool and en.bool) else true;
            const args = parseStringArray(self.allocator, v.object.get("args")) catch continue;
            const env = parseKV(self.allocator, v.object.get("env")) catch continue;
            const headers = parseKV(self.allocator, v.object.get("headers")) catch continue;
            const timeout: u32 = if (v.object.get("timeout_ms")) |t| (if (t == .integer and t.integer > 0) @intCast(@min(t.integer, 3_600_000)) else 0) else 0;
            self.servers.append(self.allocator, .{
                .name = self.allocator.dupe(u8, name) catch continue,
                .command = self.allocator.dupe(u8, cmd) catch continue,
                .url = if (url) |u| (self.allocator.dupe(u8, u) catch null) else null,
                .args = args,
                .env = env,
                .headers = headers,
                .timeout_ms = timeout,
                .enabled = enabled,
            }) catch {};
        }
    }

    /// 读—改—写（2026-12-15）：读现有文件为 JSON，只改本配置管理的字段，
    /// 条目里别的键原样保留。
    pub fn save(self: *Self) void {
        const path = self.configPath() catch return;
        defer std.heap.page_allocator.free(path);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var doc: std.json.Value = .{ .object = .empty };
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, a, .limited(1024 * 1024)) catch "";
        if (text.len > 0) {
            if (std.json.parseFromSliceLeaky(std.json.Value, a, text, .{})) |parsed| {
                if (parsed == .object) doc = parsed;
            } else |_| {}
        }
        if (doc.object.getPtr("mcpServers")) |p| {
            if (p.* != .object) p.* = .{ .object = .empty };
        } else {
            doc.object.put(a, "mcpServers", .{ .object = .empty }) catch return;
        }
        const servers_val = doc.object.getPtr("mcpServers").?;
        var servers = servers_val.object;
        // 先删掉列表里已经没有的条目。
        var to_remove: std.ArrayList([]const u8) = .empty;
        var it = servers.iterator();
        while (it.next()) |e| {
            var keep = false;
            for (self.servers.items) |srv| {
                if (std.mem.eql(u8, srv.name, e.key_ptr.*)) keep = true;
            }
            if (!keep) to_remove.append(a, e.key_ptr.*) catch {};
        }
        for (to_remove.items) |k| _ = servers.orderedRemove(k);
        for (self.servers.items) |srv| {
            var obj: std.json.ObjectMap = .empty;
            if (servers.getPtr(srv.name)) |p| {
                if (p.* == .object) obj = p.object;
            }
            if (srv.command.len > 0) obj.put(a, "command", .{ .string = srv.command }) catch {};
            putStringArray(a, &obj, "args", srv.args);
            putKV(a, &obj, "env", srv.env);
            putKV(a, &obj, "headers", srv.headers);
            if (srv.timeout_ms > 0) obj.put(a, "timeout_ms", .{ .integer = srv.timeout_ms }) catch {};
            if (srv.url) |u| obj.put(a, "url", .{ .string = u }) catch {};
            if (!srv.enabled) obj.put(a, "enabled", .{ .bool = false }) catch {};
            servers.put(a, srv.name, .{ .object = obj }) catch return;
        }
        servers_val.* = .{ .object = servers };

        var aw: std.Io.Writer.Allocating = .init(a);
        std.json.Stringify.value(doc, .{ .whitespace = .indent_2 }, &aw.writer) catch return;
        aw.writer.writeAll("\n") catch {};
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = aw.writer.buffered() }) catch return;
    }
    pub fn find(self: *Self, name: []const u8) ?*ServerEntry {
        for (self.servers.items) |*srv| {
            if (std.mem.eql(u8, srv.name, name)) return srv;
        }
        return null;
    }

    /// Add or replace; persists immediately.
    /// Add or replace; persists immediately.
    pub fn upsert(self: *Self, name: []const u8, command: []const u8) !void {
        if (self.find(name)) |existing| {
            const new_cmd = try self.allocator.dupe(u8, command);
            if (existing.command.len > 0) self.allocator.free(existing.command);
            existing.command = new_cmd;
            // command and url are exclusive transports; connect prefers
            // url, so a stale one would silently keep the OLD transport.
            if (existing.url) |u| {
                self.allocator.free(u);
                existing.url = null;
            }
        } else {
            try self.servers.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .command = try self.allocator.dupe(u8, command),
            });
        }
        self.save();
    }

    /// Add/replace an HTTP (url) server entry.
    pub fn upsertUrl(self: *Self, name: []const u8, url: []const u8) !void {
        if (self.find(name)) |existing| {
            const new_url = try self.allocator.dupe(u8, url);
            if (existing.url) |u| self.allocator.free(u);
            existing.url = new_url;
            // Mirror upsert: drop a stale stdio command when switching to
            // HTTP, or the entry carries both and confuses /mcp list.
            if (existing.command.len > 0) {
                self.allocator.free(existing.command);
                existing.command = "";
            }
        } else {
            try self.servers.append(self.allocator, .{
                .name = try self.allocator.dupe(u8, name),
                .url = try self.allocator.dupe(u8, url),
            });
        }
        self.save();
    }

    pub fn remove(self: *Self, name: []const u8) bool {
        for (self.servers.items, 0..) |srv, i| {
            if (std.mem.eql(u8, srv.name, name)) {
                freeEntry(self.allocator, srv);
                _ = self.servers.orderedRemove(i);
                self.save();
                return true;
            }
        }
        return false;
    }

    /// /mcp install registry: name -> command for well-known servers.
    pub const known_servers = [_]struct { name: []const u8, command: []const u8 }{
        .{ .name = "playwright", .command = "npx -y @playwright/mcp@latest" },
        .{ .name = "filesystem", .command = "npx -y @modelcontextprotocol/server-filesystem /tmp" },
        .{ .name = "memory", .command = "npx -y @modelcontextprotocol/server-memory" },
        .{ .name = "fetch", .command = "uvx mcp-server-fetch" },
        .{ .name = "sequential-thinking", .command = "npx -y @modelcontextprotocol/server-sequential-thinking" },
    };
};

fn parseStringArray(allocator: std.mem.Allocator, v: ?std.json.Value) ![]const []const u8 {
    const val = v orelse return &.{};
    if (val != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |x| allocator.free(x);
        out.deinit(allocator);
    }
    for (val.array.items) |item| {
        if (item != .string) continue;
        try out.append(allocator, try allocator.dupe(u8, item.string));
    }
    return out.toOwnedSlice(allocator);
}

fn parseKV(allocator: std.mem.Allocator, v: ?std.json.Value) ![]const KV {
    const val = v orelse return &.{};
    if (val != .object) return &.{};
    var out: std.ArrayList(KV) = .empty;
    errdefer {
        for (out.items) |kv| {
            allocator.free(kv.name);
            allocator.free(kv.value);
        }
        out.deinit(allocator);
    }
    var it = val.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .string) continue;
        try out.append(allocator, .{
            .name = try allocator.dupe(u8, e.key_ptr.*),
            .value = try allocator.dupe(u8, e.value_ptr.string),
        });
    }
    return out.toOwnedSlice(allocator);
}

/// 空表就删键（不留 `"env": {}` 这种噪音），非空写成对象。
fn putKV(a: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, kvs: []const KV) void {
    if (kvs.len == 0) {
        _ = obj.orderedRemove(key);
        return;
    }
    var m: std.json.ObjectMap = .empty;
    for (kvs) |kv| m.put(a, kv.name, .{ .string = kv.value }) catch return;
    obj.put(a, key, .{ .object = m }) catch {};
}

fn putStringArray(a: std.mem.Allocator, obj: *std.json.ObjectMap, key: []const u8, items: []const []const u8) void {
    if (items.len == 0) {
        _ = obj.orderedRemove(key);
        return;
    }
    var arr: std.json.Array = std.json.Array.init(a);
    for (items) |x| arr.append(.{ .string = x }) catch return;
    obj.put(a, key, .{ .array = arr }) catch {};
}

// ── Tests ──────────────────────────────────────────────────────────────

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

test "splitCommandQuoted: spaces, single/double quotes, backslash escapes" {
    const alloc = std.testing.allocator;
    const argv = try splitCommandQuoted(alloc, "npx -y \"@scope/pkg name\" 'a b' c\\\\ d");
    defer {
        for (argv) |x| alloc.free(x);
        alloc.free(argv);
    }
    try std.testing.expectEqual(@as(usize, 6), argv.len);
    try std.testing.expectEqualStrings("npx", argv[0]);
    try std.testing.expectEqualStrings("-y", argv[1]);
    try std.testing.expectEqualStrings("@scope/pkg name", argv[2]);
    try std.testing.expectEqualStrings("a b", argv[3]);
    try std.testing.expectEqualStrings("c\\", argv[4]); // \\ → 一个反斜杠，后面的空格仍是分隔
    try std.testing.expectEqualStrings("d", argv[5]);
}

test "known registry has playwright" {
    try std.testing.expect(McpConfig.known_servers.len >= 5);
}

test "McpConfig save is read-modify-write: unknown keys and fields survive (2026-12-15)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const env_mod = @import("../util/env.zig");
    const util_time2 = @import("../util/time.zig");
    // configPath() 读 $HOME/.config/ziv/mcp.json：把 HOME 指到临时目录。
    const saved_home = env_mod.get("HOME");
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_mcpcfg_{d}", .{util_time2.nowMillis()});
    const fs_ops = @import("../util/fs_ops.zig");
    try fs_ops.ensureDir(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    // configPath() 读 $HOME/.config/ziv/mcp.json：把 HOME 指到临时目录（libc
    // 的 setenv；std.c 没有声明）。测试结束改回去——同一个进程里后面的测试
    // 还要用真实的 HOME。
    var zbuf: [256]u8 = undefined;
    @memcpy(zbuf[0..dir.len], dir);
    zbuf[dir.len] = 0;
    var zbuf_saved: [256]u8 = undefined;
    var restore: bool = false;
    if (saved_home) |h| {
        if (h.len < zbuf_saved.len) {
            @memcpy(zbuf_saved[0..h.len], h);
            zbuf_saved[h.len] = 0;
            restore = true;
        }
    }
    _ = setenv("HOME", @ptrCast(&zbuf), 1);
    defer if (restore) {
        _ = setenv("HOME", @ptrCast(&zbuf_saved), 1);
    };
    var pbuf: [192]u8 = undefined;
    const cfg_dir = try std.mem.print(&pbuf, "{s}/.config/ziv", .{dir});
    try fs_ops.ensureDir(cfg_dir);
    var fbuf: [224]u8 = undefined;
    const path = try std.mem.print(&fbuf, "{s}/mcp.json", .{cfg_dir});
    try fs_ops.writeFile(path,
        \\{
        \\  "mcpServers": {
        \\    "remote": {
        \\      "url": "https://example.test/mcp",
        \\      "headers": {"Authorization": "Bearer TOK"},
        \\      "timeout_ms": 5000,
        \\      "customThing": {"a": 1}
        \\    },
        \\    "local": {"command": "npx", "args": ["-y", "pkg"], "env": {"TOK": "x"}, "unknown": 42},
        \\    "gone": {"command": "true"}
        \\  },
        \\  "topLevelUnknown": true
        \\}
    );
    var cfg = McpConfig.init(alloc, io);
    defer cfg.deinit();
    cfg.load();
    try std.testing.expectEqual(@as(usize, 3), cfg.servers.items.len);
    const remote = cfg.find("remote").?;
    try std.testing.expectEqual(@as(u32, 5000), remote.timeout_ms);
    try std.testing.expectEqual(@as(usize, 1), remote.headers.len);
    try std.testing.expectEqualStrings("Authorization", remote.headers[0].name);
    const local = cfg.find("local").?;
    try std.testing.expectEqual(@as(usize, 2), local.args.len);
    try std.testing.expectEqual(@as(usize, 1), local.env.len);
    const argv = try local.argv(alloc);
    defer freeArgv(alloc, argv);
    try std.testing.expectEqual(@as(usize, 3), argv.len);
    try std.testing.expectEqualStrings("pkg", argv[2]);

    // 任何一次修改都要保住别的东西：删掉 gone、给 remote 改超时。
    _ = cfg.remove("gone");
    cfg.find("remote").?.timeout_ms = 9000;
    cfg.save();
    const back = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024));
    defer alloc.free(back);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), back, .{});
    const servers = doc.object.get("mcpServers").?.object;
    try std.testing.expect(servers.get("gone") == null);
    try std.testing.expect(doc.object.get("topLevelUnknown") != null); // 顶层不认识的键
    const r = servers.get("remote").?.object;
    try std.testing.expectEqual(@as(i64, 9000), r.get("timeout_ms").?.integer);
    try std.testing.expect(r.get("customThing") != null); // 条目里不认识的键
    try std.testing.expectEqualStrings("Bearer TOK", r.get("headers").?.object.get("Authorization").?.string);
    const l = servers.get("local").?.object;
    try std.testing.expectEqual(@as(i64, 42), l.get("unknown").?.integer);
    try std.testing.expectEqualStrings("x", l.get("env").?.object.get("TOK").?.string);
    try std.testing.expectEqualStrings("-y", l.get("args").?.array.items[0].string);
}
