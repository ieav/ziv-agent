/// MCP session manager (T3.1) + tool bridge (M6).
///
/// A session owns one stdio server process, does the initialize handshake,
/// caches the tool list, and executes tools/call. The bridge part registers
/// every server tool into the RuntimeRegistry under
/// `mcp__<server>__<tool>` with a ctx trampoline back to the session.
const std = @import("std");
const wincompat = @import("../util/wincompat.zig");
const jsonrpc = @import("jsonrpc.zig");
const stdio = @import("stdio.zig");
const mcp_config = @import("config.zig");
const http_mod = @import("http.zig");
const mod = @import("mod.zig");
const message_mod = @import("../llm/message.zig");
const version_mod = @import("../util/version.zig");
const registry = @import("../tools/registry.zig");
const runtime_registry = @import("../tools/runtime_registry.zig");
const cancel_mod = @import("../util/cancel.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const util_time = @import("../util/time.zig");
const logger = @import("../util/log.zig");

pub const ServerConfig = struct {
    name: []const u8,
    /// stdio server: full command line (argv[0] resolved via PATH).
    argv: []const []const u8 = &.{},
    /// HTTP server (Streamable HTTP): exclusive with argv.
    url: ?[]const u8 = null,
    /// stdio 子进程的环境变量覆盖（mcp.json 的 env；2026-12-15）。
    env: []const mcp_config.KV = &.{},
    /// HTTP 请求附带的头（mcp.json 的 headers；2026-12-15）。
    headers: []const std.http.Header = &.{},
    enabled: bool = true,
    /// Handshake watchdog (stdio only). 0 keeps the default (20 s); a
    /// hung server is SIGKILLed and connect() fails instead of freezing
    /// the REPL forever.
    handshake_timeout_ms: u32 = 0,
    /// 单次 tools/call 的上限。0 = 默认（见 default_call_timeout_ms）。
    call_timeout_ms: u32 = 0,
};

const default_handshake_timeout_ms: u32 = 20_000;
/// 单次 tools/call 的默认上限（2026-12-15）。此前只有握手有看门狗——服务器
/// 在一次调用里挂住（Playwright 等页面、慢查询、远端卡死），这一批工具就
/// 永远等不回来：Esc 停在「正在取消工具批次…」，也退不出会话。
pub const default_call_timeout_ms: u32 = 120_000;
/// 自动重连失败之后，隔多久才允许再自动试一次（其间调用快速失败并指路
/// `/mcp connect`——不让每次调用都再卡一个握手上限）。
pub const reconnect_backoff_ms: i64 = 60_000;

/// 一次调用为什么被我们掐断。
const CallCut = enum(u8) { none = 0, timeout = 1, cancelled = 2 };

pub const CallResult = struct {
    /// Concatenated text content items.
    text: []const u8,
    is_error: bool,
};

pub const McpSession = struct {
    allocator: std.mem.Allocator,
    name: []const u8,
    allocator_io: ?std.Io = null,
    transport: ?Transport = null,
    server_name: []const u8 = "",
    server_version: []const u8 = "",
    tool_names: std.ArrayList([]const u8) = .empty,
    tool_defs: std.ArrayList(ToolMeta) = .empty,
    /// Per-tool trampoline contexts (bridge allocates; freed in deinit).
    trampolines: std.ArrayList(*TrampolineCtx) = .empty,
    connected: bool = false,
    /// 重连要用的配置副本（2026-12-15）：stdio 的 argv 数组归本会话所有
    /// （connectMcpServer 的那份在它返回时就被释放），字符串本身借自
    /// mcp.json 的条目（进程级存活）；url 同理。
    cfg_url: ?[]const u8 = null,
    cfg_argv: []const []const u8 = &.{},
    cfg_env: []const mcp_config.KV = &.{},
    cfg_headers: []const std.http.Header = &.{},
    cfg_handshake_timeout_ms: u32 = 0,
    cfg_call_timeout_ms: u32 = 0,
    /// 上一次被我们掐断之后自动重连失败的时刻 + 退避：在此之前不再自动试。
    reconnect_not_before: i64 = 0,
    cfg_name: []const u8 = "",
    /// Serializes callTool invocations: readOnly MCP tools may execute in
    /// parallel batches, but one session's pipe/HTTP conversation is a
    /// strictly sequential protocol — the lock keeps JSON-RPC frames from
    /// interleaving while different servers still run truly in parallel.
    call_mutex: std.Io.Mutex = .init,

    const Self = @This();

    pub const Transport = union(enum) {
        stdio: *stdio.StdioTransport,
        http: *http_mod.HttpTransport,
    };

    pub const ToolMeta = struct {
        description: []const u8,
        schema: []const u8,
        /// Server-declared `annotations.readOnlyHint`. Unverified claim —
        /// the permission gate still asks — but it makes the tool eligible
        /// for parallel execution (serialized per-session by call_mutex).
        read_only: bool = false,
        /// Server-declared `annotations.destructiveHint == true`（2026-12-29，
        /// P65 2.5）。只认**显式** true：MCP 规范写的是"缺省 true"，但 ziv 此前
        /// 对所有 MCP 工具按非破坏性处理，这里不把未标注的一刀切改成破坏性
        /// （否则 auto 模式下每个没写 annotations 的 MCP 工具第一次都被拒）；
        /// 要收紧请配 ask 规则。声明的效果：accept_edits 不放行、auto 两步口径。
        destructive: bool = false,
    };

    pub const TrampolineCtx = struct {
        session: *McpSession,
        tool_name: []const u8, // server-side name, session-owned
    };

    /// Spawn + handshake + tools/list. All retained strings are session-
    /// owned (freed in deinit).
    pub fn connect(self: *Self, io: std.Io, cfg: ServerConfig) !void {
        if (self.connected) return;
        self.rememberConfig(cfg);
        if (cfg.url != null) return self.connectHttp(io, cfg);
        const t = try stdio.StdioTransport.spawn(self.allocator, io, cfg.argv, cfg.env);

        // Handshake watchdog: 100 ms polls; on timeout SIGKILL the child so
        // the blocked pipe read below unblocks (EOF) and connect fails.
        const timeout_ms = if (cfg.handshake_timeout_ms > 0) cfg.handshake_timeout_ms else default_handshake_timeout_ms;
        var handshake_done = std.atomic.Value(bool).init(false);
        const wd_thread = std.Thread.spawn(.{}, handshakeWatchdog, .{ t, &handshake_done, timeout_ms }) catch null;
        defer if (wd_thread) |th| th.join(); // polls are short — join is fast
        // Registration order matters: defers run in reverse order, so `done`
        // is registered AFTER the errdefer close — it stores before close
        // can free the transport. A watchdog firing in between would call
        // killPid() on freed memory otherwise.
        errdefer t.close(io);
        defer handshake_done.store(true, .release);

        const init_params = try self.allocator.print("{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"ziv\",\"version\":\"{s}\"}}}}", .{ mod.protocol_version, version_mod.version });
        defer self.allocator.free(init_params);
        const init_id = try t.sendRequest(io, "initialize", init_params);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const init_reply = (try t.readReply(io, arena.allocator(), init_id)) orelse return error.HandshakeFailed;
        if (init_reply.err != null) return error.HandshakeFailed;
        const a = self.allocator;
        if (init_reply.result) |res| {
            if (res == .object) {
                if (res.object.get("serverInfo")) |si| {
                    if (si == .object) {
                        if (si.object.get("name")) |n| {
                            if (n == .string) {
                                // 重连会再走一遍这里：先放掉上一份。
                                if (self.server_name.len > 0) self.allocator.free(self.server_name);
                                self.server_name = try a.dupe(u8, n.string);
                            }
                        }
                        if (si.object.get("version")) |v| {
                            if (v == .string) {
                                if (self.server_version.len > 0) self.allocator.free(self.server_version);
                                self.server_version = try a.dupe(u8, v.string);
                            }
                        }
                    }
                }
            }
        }

        try t.sendNotification(io, "notifications/initialized", null);
        try self.listToolsStdio(t, io, arena.allocator());

        self.transport = .{ .stdio = t };
        self.connected = true;
    }

    /// 留一份重连用的配置（见字段说明）。重复调用幂等。
    fn rememberConfig(self: *Self, cfg: ServerConfig) void {
        self.cfg_name = cfg.name;
        self.cfg_url = cfg.url;
        self.cfg_handshake_timeout_ms = cfg.handshake_timeout_ms;
        self.cfg_call_timeout_ms = cfg.call_timeout_ms;
        if (cfg.url == null and self.cfg_argv.len == 0 and cfg.argv.len > 0) {
            // argv 深拷（2026-12-20）：字符串本体是 connectMcpServer 里
            // entry.argv(alloc) 的新分配，函数返回即被 freeArgv——浅拷指针
            // 数组 = 悬空，掉线自动重连（savedConfig → connect → spawn）拿
            // 垃圾串起进程。与 2026-12-16 启动崩溃 RCA 同族（那次修的是
            // defer 作用域，这条漏的是重连路径）。url/env/headers 借自
            // mcp.json 条目、进程级存活，维持浅拷。
            const copy = self.allocator.alloc([]const u8, cfg.argv.len) catch return;
            var filled: usize = 0;
            for (cfg.argv) |s| {
                copy[filled] = self.allocator.dupe(u8, s) catch {
                    for (copy[0..filled]) |d| self.allocator.free(d);
                    self.allocator.free(copy);
                    return;
                };
                filled += 1;
            }
            self.cfg_argv = copy;
        }
        // env / headers 的数组拷一份（键值字符串借自 mcp.json 的条目，进程级存活）。
        if (self.cfg_env.len == 0 and cfg.env.len > 0) {
            const copy = self.allocator.alloc(mcp_config.KV, cfg.env.len) catch return;
            @memcpy(copy, cfg.env);
            self.cfg_env = copy;
        }
        if (self.cfg_headers.len == 0 and cfg.headers.len > 0) {
            const copy = self.allocator.alloc(std.http.Header, cfg.headers.len) catch return;
            @memcpy(copy, cfg.headers);
            self.cfg_headers = copy;
        }
    }

    fn savedConfig(self: *Self) ServerConfig {
        return .{
            .name = self.cfg_name,
            .argv = self.cfg_argv,
            .url = self.cfg_url,
            .env = self.cfg_env,
            .headers = self.cfg_headers,
            // 重连按需发生（用户正在等这个工具），用完整的握手预算——启动
            // 自动连接的 3s 短预算是为「不拖慢每次冷启动」。
            .handshake_timeout_ms = 0,
            .call_timeout_ms = self.cfg_call_timeout_ms,
        };
    }

    /// 清掉工具清单（重连前）：connect 会重新采集，不清就是两份。
    fn clearTools(self: *Self) void {
        for (self.tool_names.items) |n| self.allocator.free(n);
        self.tool_names.clearRetainingCapacity();
        for (self.tool_defs.items) |d| {
            self.allocator.free(d.description);
            self.allocator.free(d.schema);
        }
        self.tool_defs.clearRetainingCapacity();
    }

    /// 掉线之后（调用超时 / 被取消 / 服务器死了）在下一次调用前自动重连。
    /// 失败：进入退避并提示用户，返回 false——调用方快速失败并指路
    /// `/mcp connect`。工具线程上执行（调用方持有 call_mutex）；重连只恢复
    /// 连接与工具清单，运行时注册表里的桥接沿用旧的——服务器的工具列表变
    /// 了要 `/mcp connect` 重新桥接（变了会提示）。
    fn tryReconnect(self: *Self, io: std.Io) bool {
        const now = util_time.nowMillis();
        if (now < self.reconnect_not_before) return false;
        if (self.cfg_url == null and self.cfg_argv.len == 0) return false;
        // 旧清单留一份名字用于比对；条目本体随重连清掉。
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var before: std.ArrayList([]const u8) = .empty;
        for (self.tool_names.items) |n| before.append(a, a.dupe(u8, n) catch return false) catch return false;
        self.clearTools();
        self.transport = null; // 掉线的那条已经 disconnect 过
        self.connect(io, self.savedConfig()) catch |err| {
            self.reconnect_not_before = util_time.nowMillis() + reconnect_backoff_ms;
            hooks_mod.pushNotice("MCP", "服务器 {s} 掉线后自动重连失败（{s}），已暂停——/mcp connect {s} 可恢复", .{ self.name, @errorName(err), self.name });
            logger.warning("mcp: {s} reconnect failed: {}", .{ self.name, err });
            return false;
        };
        var changed = self.tool_names.items.len != before.items.len;
        if (!changed) {
            for (self.tool_names.items, before.items) |x, y| {
                if (!std.mem.eql(u8, x, y)) changed = true;
            }
        }
        if (changed) {
            hooks_mod.pushNotice("MCP", "服务器 {s} 已自动重连，但工具清单变了——/mcp connect {s} 可重新桥接新工具", .{ self.name, self.name });
        } else {
            hooks_mod.pushNotice("MCP", "服务器 {s} 掉线后已自动重连", .{self.name});
        }
        self.reconnect_not_before = 0;
        logger.info("mcp: {s} reconnected ({d} tools)", .{ self.name, self.tool_names.items.len });
        return true;
    }

    /// Streamable HTTP connect: initialize + tools/list over POSTs.
    fn connectHttp(self: *Self, io: std.Io, cfg: ServerConfig) !void {
        _ = io;
        const t = try http_mod.HttpTransport.spawn(self.allocator, self.allocator_io orelse return error.NoIo, cfg.url.?, cfg.headers);
        // Every early return below must release the transport and its
        // pooled connections — spawn only cleans up its own allocation
        // failures, so a dead URL leaked one HttpTransport per retry.
        errdefer t.deinit();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();

        const init_params = try arena.allocator().print("{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"ziv\",\"version\":\"{s}\"}}}}", .{ mod.protocol_version, version_mod.version });
        const init_reply = (try t.roundTrip(arena.allocator(), "initialize", init_params)) orelse return error.HandshakeFailed;
        if (init_reply.err != null) return error.HandshakeFailed;
        const a = self.allocator;
        if (init_reply.result) |res| {
            if (res == .object) {
                if (res.object.get("serverInfo")) |si| {
                    if (si == .object) {
                        if (si.object.get("name")) |n| {
                            if (n == .string) {
                                // 重连会再走一遍这里：先放掉上一份。
                                if (self.server_name.len > 0) self.allocator.free(self.server_name);
                                self.server_name = try a.dupe(u8, n.string);
                            }
                        }
                        if (si.object.get("version")) |v| {
                            if (v == .string) {
                                if (self.server_version.len > 0) self.allocator.free(self.server_version);
                                self.server_version = try a.dupe(u8, v.string);
                            }
                        }
                    }
                }
            }
        }
        // The spec requires the initialized notification before any
        // request; playwright rejects tools/list without it. 通知**不带 id**
        // （2026-12-15 修正：此前走 roundTrip 发出去的是带 id 的请求）。
        try t.notify("notifications/initialized");

        try self.listToolsHttp(t, arena.allocator());
        self.transport = .{ .http = t };
        self.connected = true;
    }

    /// tools/list over stdio, following cursor pagination (a server MAY
    /// split the tool list; ignoring nextCursor silently hides every tool
    /// beyond the first page).
    fn listToolsStdio(self: *Self, t: *stdio.StdioTransport, io: std.Io, arena: std.mem.Allocator) !void {
        var cursor: ?[]const u8 = null;
        var pages: usize = 0;
        while (pages < 16) : (pages += 1) {
            const params: ?[]const u8 = if (cursor) |c| try encodeCursorParam(arena, c) else null;
            const list_id = try t.sendRequest(io, "tools/list", params);
            const list_reply = (try t.readReply(io, arena, list_id)) orelse return error.ToolsListFailed;
            cursor = try self.captureToolsPage(list_reply);
            if (cursor == null) return;
        }
        return error.ToolsListFailed; // unbounded pagination — refuse, don't loop
    }

    /// tools/list over Streamable HTTP, same pagination contract.
    fn listToolsHttp(self: *Self, t: *http_mod.HttpTransport, arena: std.mem.Allocator) !void {
        var cursor: ?[]const u8 = null;
        var pages: usize = 0;
        while (pages < 16) : (pages += 1) {
            const params: ?[]const u8 = if (cursor) |c| try encodeCursorParam(arena, c) else null;
            const list_reply = (try t.roundTrip(arena, "tools/list", params)) orelse return error.ToolsListFailed;
            cursor = try self.captureToolsPage(list_reply);
            if (cursor == null) return;
        }
        return error.ToolsListFailed; // unbounded pagination — refuse, don't loop
    }

    /// Validate one tools/list reply, capture its tools, return the next
    /// page cursor (null = last page). Malformed replies are errors, never
    /// tagged-union panics — the server controls this JSON.
    fn captureToolsPage(self: *Self, reply: jsonrpc.Incoming) !?[]const u8 {
        if (reply.err != null) return error.ToolsListFailed;
        const result_v = reply.result orelse return error.ToolsListFailed;
        if (result_v != .object) return error.ToolsListFailed;
        const tools = result_v.object.get("tools") orelse return error.ToolsListFailed;
        if (tools != .array) return error.ToolsListFailed;
        try self.captureTools(self.allocator, tools);
        return nextCursor(result_v);
    }

    /// Shared tools/list metadata capture (dupe out of the arena).
    fn captureTools(self: *Self, a: std.mem.Allocator, tools: std.json.Value) !void {
        for (tools.array.items) |tool| {
            if (tool != .object) continue;
            const name_v = tool.object.get("name") orelse continue;
            if (name_v != .string) continue;
            try self.tool_names.append(a, try a.dupe(u8, name_v.string));
            const desc = if (tool.object.get("description")) |d|
                (if (d == .string) try a.dupe(u8, d.string) else try a.dupe(u8, ""))
            else
                try a.dupe(u8, "");
            const schema = blk: {
                const sc = tool.object.get("inputSchema") orelse break :blk try a.dupe(u8, "{\"type\":\"object\"}");
                var buf: std.ArrayList(u8) = .empty;
                var aw = std.Io.Writer.Allocating.fromArrayList(a, &buf);
                try std.json.Stringify.value(sc, .{}, &aw.writer);
                buf = aw.toArrayList();
                break :blk try buf.toOwnedSlice(a);
            };
            try self.tool_defs.append(a, .{
                .description = desc,
                .schema = schema,
                .read_only = toolIsReadOnly(tool),
                .destructive = toolIsDestructive(tool),
            });
        }
    }

    /// MCP annotations: `annotations.readOnlyHint == true` marks a tool as
    /// side-effect-free per the server's claim.
    fn toolIsReadOnly(tool: std.json.Value) bool {
        const ann = tool.object.get("annotations") orelse return false;
        if (ann != .object) return false;
        const hint = ann.object.get("readOnlyHint") orelse return false;
        return hint == .bool and hint.bool;
    }

    /// `annotations.destructiveHint == true`（显式才算；见 ToolMeta.destructive）。
    fn toolIsDestructive(tool: std.json.Value) bool {
        const ann = tool.object.get("annotations") orelse return false;
        if (ann != .object) return false;
        const hint = ann.object.get("destructiveHint") orelse return false;
        return hint == .bool and hint.bool;
    }

    fn callTimeoutMs(self: *const Self) u32 {
        return if (self.cfg_call_timeout_ms > 0) self.cfg_call_timeout_ms else default_call_timeout_ms;
    }

    /// tools/call 的看门狗线程（stdio）：完成即返回；到期或用户取消了这一批
    /// 工具（Esc）就杀掉服务器进程组——阻塞中的管道读拿到 EOF 才能回来。
    fn callWatchdog(t: *stdio.StdioTransport, done: *std.atomic.Value(bool), timeout_ms: u32, cut: *std.atomic.Value(u8)) void {
        var elapsed: u32 = 0;
        while (elapsed < timeout_ms) : (elapsed += 100) {
            wincompat.sleepMs(100);
            if (done.load(.acquire)) return;
            if (cancel_mod.toolBatchCancelled()) {
                cut.store(@backingInt(CallCut.cancelled), .release);
                t.killPid();
                return;
            }
        }
        cut.store(@backingInt(CallCut.timeout), .release);
        t.killPid();
    }

    /// Execute one tool call. Returned text is arena-owned. Serialized per
    /// session (call_mutex): safe to invoke from parallel tool batches.
    ///
    /// 2026-12-15：掉线后（上一次调用超时 / 被取消 / 服务器死了）先自动重连；
    /// 重连失败处于退避期内 → error.ServerUnavailable（调用方指路
    /// /mcp connect）。stdio 的调用带看门狗（超时、Esc）。
    pub fn callTool(self: *Self, io: std.Io, arena: std.mem.Allocator, tool: []const u8, args_json: ?[]const u8) !CallResult {
        self.call_mutex.lockUncancelable(io);
        defer self.call_mutex.unlock(io);
        if (!self.connected and !self.tryReconnect(io)) return error.ServerUnavailable;
        const params = if (args_json) |args|
            try arena.print("{{\"name\":\"{s}\",\"arguments\":{s}}}", .{ tool, args })
        else
            try arena.print("{{\"name\":\"{s}\"}}", .{tool});
        const reply = switch (self.transport orelse return error.NotConnected) {
            .http => |t| (try t.roundTrip(arena, "tools/call", params)) orelse {
                // HTTP 没有常驻进程可杀；roundTrip 自带首字节 / 空闲看门狗。
                // 这次失败不计入退避——下一次调用照常再试。
                return error.CallFailed;
            },
            .stdio => |t| blk: {
                var done = std.atomic.Value(bool).init(false);
                var cut = std.atomic.Value(u8).init(0);
                const wd = std.Thread.spawn(.{}, callWatchdog, .{ t, &done, self.callTimeoutMs(), &cut }) catch null;
                var joined = false;
                defer if (wd) |th| {
                    done.store(true, .release);
                    if (!joined) th.join();
                };
                const call_id = t.sendRequest(io, "tools/call", params) catch |err| {
                    done.store(true, .release);
                    if (wd) |th| th.join();
                    joined = true;
                    self.disconnect(io);
                    return err;
                };
                const maybe_reply = t.readReply(io, arena, call_id) catch |err| {
                    done.store(true, .release);
                    if (wd) |th| th.join();
                    joined = true;
                    self.disconnect(io);
                    return err;
                };
                done.store(true, .release);
                if (wd) |th| th.join();
                joined = true;
                if (cut.load(.acquire) != @backingInt(CallCut.none)) {
                    // 是我们掐的：收尸、记状态、提示。下一次调用自动重连。
                    self.disconnect(io);
                    const why: []const u8 = if (cut.load(.acquire) == @backingInt(CallCut.timeout)) "超时" else "被用户取消";
                    hooks_mod.pushNotice("MCP", "服务器 {s} 的一次调用{s}，服务器进程已终止；下一次调用会自动重连", .{ self.name, why });
                    logger.warning("mcp: {s} call cut ({s})", .{ self.name, why });
                    return if (cut.load(.acquire) == @backingInt(CallCut.timeout)) error.CallTimedOut else error.CallCancelled;
                }
                break :blk maybe_reply orelse {
                    self.disconnect(io); // EOF mid-call: server died
                    hooks_mod.pushNotice("MCP", "服务器 {s} 在调用中途断开；下一次调用会自动重连", .{self.name});
                    return error.CallFailed;
                };
            },
        };
        if (reply.err) |e| {
            return .{ .text = try arena.print("MCP error {d}: {s}", .{ e.code, e.message }), .is_error = true };
        }
        const res = reply.result orelse return error.CallFailed;
        if (res != .object) return error.CallFailed;
        const is_err = if (res.object.get("isError")) |v| (v == .bool and v.bool) else false;
        var text: std.ArrayList(u8) = .empty;
        if (res.object.get("content")) |content| {
            if (content == .array) {
                for (content.array.items) |item| {
                    if (item != .object) continue;
                    const ty = item.object.get("type") orelse continue;
                    if (ty != .string or !std.mem.eql(u8, ty.string, "text")) continue;
                    const txt = item.object.get("text") orelse continue;
                    if (txt == .string) try text.appendSlice(arena, txt.string);
                }
            }
        }
        return .{ .text = try text.toOwnedSlice(arena), .is_error = is_err };
    }

    pub fn disconnect(self: *Self, io: std.Io) void {
        switch (self.transport orelse {
            self.connected = false;
            return;
        }) {
            .stdio => |t| t.close(io),
            .http => |t| t.deinit(),
        }
        self.transport = null;
        self.connected = false;
    }

    pub fn deinit(self: *Self) void {
        // cfg_argv 是深拷（2026-12-20）：字符串与指针数组都归本会话。
        if (self.cfg_argv.len > 0) {
            for (self.cfg_argv) |s| self.allocator.free(s);
            self.allocator.free(self.cfg_argv);
        }
        if (self.cfg_env.len > 0) self.allocator.free(self.cfg_env);
        if (self.cfg_headers.len > 0) self.allocator.free(self.cfg_headers);
        for (self.tool_names.items) |n| self.allocator.free(n);
        self.tool_names.deinit(self.allocator);
        for (self.tool_defs.items) |d| {
            self.allocator.free(d.description);
            self.allocator.free(d.schema);
        }
        self.tool_defs.deinit(self.allocator);
        for (self.trampolines.items) |tc| {
            self.allocator.free(tc.tool_name);
            self.allocator.destroy(tc);
        }
        self.trampolines.deinit(self.allocator);
        if (self.server_name.len > 0) self.allocator.free(self.server_name);
        if (self.server_version.len > 0) self.allocator.free(self.server_version);
    }
};

fn handshakeWatchdog(t: *stdio.StdioTransport, done: *std.atomic.Value(bool), timeout_ms: u32) void {
    var elapsed: u32 = 0;
    while (elapsed < timeout_ms) : (elapsed += 100) {
        wincompat.sleepMs(100);
        if (done.load(.acquire)) return;
    }
    // Timeout: kill the server; the parked read gets EOF and connect()
    // returns an error instead of freezing the caller forever.
    t.killPid();
}

/// `{"cursor":"<escaped>"}` params for a paginated tools/list request.
fn encodeCursorParam(arena: std.mem.Allocator, cursor: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var aw = std.Io.Writer.Allocating.fromArrayList(arena, &buf);
    try aw.writer.writeAll("{\"cursor\":");
    try message_mod.writeJsonString(&aw.writer, cursor);
    try aw.writer.writeAll("}");
    buf = aw.toArrayList();
    return buf.toOwnedSlice(arena);
}

/// nextCursor of a tools/list result — null when absent/empty/非字符串.
fn nextCursor(result_v: std.json.Value) ?[]const u8 {
    const nc = result_v.object.get("nextCursor") orelse return null;
    if (nc != .string or nc.string.len == 0) return null;
    return nc.string;
}

/// Bridge (M6): register every session tool into the runtime registry as
/// `mcp__<server>__<tool>`. The trampoline gets the session as ctx.
pub fn bridgeSessionTools(
    session: *McpSession,
    reg: *runtime_registry.RuntimeRegistry,
    /// 信任服务器自宣 readOnlyHint(settings.mcp_trust_readonly_hint,
    /// 默认 false——hint 不可审计,default 模式维持 ask 门;true 时
    /// RO-hint 工具按只读放行,plan 模式可用)。
    trust_readonly_hint: bool,
) !void {
    const prefix = try reg.allocator.print("mcp__{s}__", .{session.name});
    defer reg.allocator.free(prefix);
    for (session.tool_names.items, session.tool_defs.items) |tool_name, meta| {
        const full = try reg.allocator.print("{s}{s}", .{ prefix, tool_name });
        defer reg.allocator.free(full);

        const tc = try session.allocator.create(McpSession.TrampolineCtx);
        errdefer session.allocator.destroy(tc);
        tc.* = .{ .session = session, .tool_name = try session.allocator.dupe(u8, tool_name) };
        try session.trampolines.append(session.allocator, tc);

        // 🔴2（2026-11-19）→ 开关化（2026-11-22）：readOnlyHint 是服务
        // 器自宣（Unverified claim），默认不采信——default 模式维持 ask
        // 门；settings.mcp_trust_readonly_hint=true 才按只读放行（重连
        // 生效）。并发标志仍取 hint：并行安全与授权宽窄是两回事。
        // destructiveHint（2026-12-29，P65 2.5）：服务器显式声明的破坏性工具进
        // 管道的破坏性口径——此前 is_destructive 恒 false，accept_edits 直接放行。
        const trusted_ro = trust_readonly_hint and meta.read_only;
        try reg.registerDynamicOpts(full, meta.description, meta.schema, trampoline, tc, .{
            .concurrency_safe = meta.read_only,
            .read_only = trusted_ro,
            // 两个 hint 矛盾（既说只读又说破坏性）：采信了只读就不算破坏性——
            // 否则 auto 模式下一个"只读"工具会先进两步口径被拒一次。
            .is_destructive = meta.destructive and !trusted_ro,
        });
    }
}

pub fn unbridgeSessionTools(session: *McpSession, reg: *runtime_registry.RuntimeRegistry) void {
    const prefix = reg.allocator.print("mcp__{s}__", .{session.name}) catch return;
    defer reg.allocator.free(prefix);
    _ = reg.removeByPrefix(prefix);
}

fn trampoline(
    ctx: ?*anyopaque,
    allocator: std.mem.Allocator,
    input: std.json.Value,
    io: std.Io,
) anyerror!registry.ToolResult {
    const tc: *McpSession.TrampolineCtx = @ptrCast(@alignCast(ctx orelse return error.NoSession));

    // Serialize the input back to raw JSON for tools/call arguments.
    var buf: std.ArrayList(u8) = .empty;
    var aw = std.Io.Writer.Allocating.fromArrayList(allocator, &buf);
    try std.json.Stringify.value(input, .{}, &aw.writer);
    buf = aw.toArrayList();
    const args = try buf.toOwnedSlice(allocator);
    defer allocator.free(args);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const res = tc.session.callTool(io, arena.allocator(), tc.tool_name, args) catch |err| {
        // 掉线 / 被掐断的几种各有各的下一步（见 callTool）。
        const out = switch (err) {
            error.ServerUnavailable => try allocator.print("MCP server '{s}' is paused: an earlier call timed out or was cancelled and reconnecting failed — run /mcp connect {s} to restore it", .{ tc.session.name, tc.session.name }),
            error.CallTimedOut => try allocator.print("MCP call to '{s}' timed out and the server was stopped; the next call reconnects automatically", .{tc.session.name}),
            error.CallCancelled => try allocator.print("MCP call to '{s}' was cancelled (Esc); the next call reconnects automatically", .{tc.session.name}),
            else => try allocator.print("MCP call failed ({s}) on server '{s}'", .{ @errorName(err), tc.session.name }),
        };
        return registry.ToolResult{ .output = out, .is_error = true };
    };
    // The result text is arena-owned; the registry contract expects
    // allocator-owned output.
    return registry.ToolResult{
        .output = try allocator.dupe(u8, res.text),
        .is_error = res.is_error,
    };
}

test "captureTools parses annotations.readOnlyHint" {
    const alloc = std.testing.allocator;
    var sess = McpSession{
        .allocator = alloc,
        .name = "t",
    };
    defer sess.deinit();

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const tools = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(),
        \\[{"name":"ro_tool","description":"d","inputSchema":{"type":"object"},"annotations":{"readOnlyHint":true,"destructiveHint":false}},
        \\ {"name":"rw_tool","description":"d","annotations":{"readOnlyHint":false,"destructiveHint":true}},
        \\ {"name":"plain_tool","description":"d"}]
    , .{});

    try sess.captureTools(alloc, tools);

    try std.testing.expectEqual(@as(usize, 3), sess.tool_defs.items.len);
    try std.testing.expect(sess.tool_defs.items[0].read_only);
    try std.testing.expect(!sess.tool_defs.items[1].read_only);
    try std.testing.expect(!sess.tool_defs.items[2].read_only);
    try std.testing.expectEqualStrings("ro_tool", sess.tool_names.items[0]);
    // destructiveHint 只认显式 true（2026-12-29，P65 2.5）：未标注的 plain_tool
    // 不是破坏性——与规范的"缺省 true"不同，见 ToolMeta.destructive。
    try std.testing.expect(!sess.tool_defs.items[0].destructive);
    try std.testing.expect(sess.tool_defs.items[1].destructive);
    try std.testing.expect(!sess.tool_defs.items[2].destructive);
}

test "captureToolsPage validates reply shape and follows cursor" {
    const alloc = std.testing.allocator;
    var sess = McpSession{ .allocator = alloc, .name = "t" };
    defer sess.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();

    // Well-formed page with a nextCursor.
    const page1 = jsonrpc.parseIncoming(arena.allocator(),
        \\{"jsonrpc":"2.0","id":9,"result":{"tools":[{"name":"a","description":"d"}],"nextCursor":"p2"}}
    ) orelse return error.TestUnexpectedResult;
    const cur = try sess.captureToolsPage(page1);
    try std.testing.expectEqualStrings("p2", cur.?);
    try std.testing.expectEqual(@as(usize, 1), sess.tool_names.items.len);

    // Final page: no cursor.
    const page2 = jsonrpc.parseIncoming(arena.allocator(),
        \\{"jsonrpc":"2.0","id":10,"result":{"tools":[{"name":"b","description":"d"}]}}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expect((try sess.captureToolsPage(page2)) == null);
    try std.testing.expectEqual(@as(usize, 2), sess.tool_names.items.len);

    // result:null used to unwrap into a tagged-union panic.
    const null_result = jsonrpc.parseIncoming(arena.allocator(),
        \\{"jsonrpc":"2.0","id":11,"result":null}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ToolsListFailed, sess.captureToolsPage(null_result));

    // result present but tools not an array.
    const bad_tools = jsonrpc.parseIncoming(arena.allocator(),
        \\{"jsonrpc":"2.0","id":12,"result":{"tools":"nope"}}
    ) orelse return error.TestUnexpectedResult;
    try std.testing.expectError(error.ToolsListFailed, sess.captureToolsPage(bad_tools));
}

test "encodeCursorParam JSON-escapes the cursor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try encodeCursorParam(arena.allocator(), "a\"b");
    try std.testing.expectEqualStrings("{\"cursor\":\"a\\\"b\"}", p);
}

// ── tests ──────────────────────────────────────────────────────────────

/// 不依赖 python 的假 MCP 服务器（sh）：按行读 JSON-RPC，按方法回固定结果。
/// 环境变量 HANG_FLAG 指向的文件存在时，tools/call 挂住不回（测超时 / 取消）。
const mock_server_sh =
    \\#!/bin/sh
    \\while IFS= read -r line; do
    \\  id=`printf '%s' "$line" | sed -n 's/.*"id":\([0-9][0-9]*\).*/\1/p'`
    \\  case "$line" in
    \\    *notifications/*) : ;;
    \\    *'"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","serverInfo":{"name":"mock-sh","version":"1"},"capabilities":{}}}\n' "$id" ;;
    \\    *'"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"d","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
    \\    *'"tools/call"'*)
    \\      if [ -f "$HANG_FLAG" ]; then sleep 600; else printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"pong"}]}}\n' "$id"; fi ;;
    \\  esac
    \\done
;

test "MCP call watchdog: a hung tools/call is cut, Esc cancels it, the next call reconnects (2026-12-15)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fs_ops = @import("../util/fs_ops.zig");
    const util_time2 = @import("../util/time.zig");
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_mcpwd_{d}", .{util_time2.nowMillis()});
    try fs_ops.ensureDir(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var sbuf: [160]u8 = undefined;
    const script = try std.mem.print(&sbuf, "{s}/server.sh", .{dir});
    var hbuf: [160]u8 = undefined;
    const hang_flag = try std.mem.print(&hbuf, "{s}/hang", .{dir});
    try fs_ops.writeFile(script, mock_server_sh);
    hooks_mod.clearNoticesForTest();
    defer hooks_mod.clearNoticesForTest();

    var sess = McpSession{ .allocator = alloc, .name = "mock", .allocator_io = io };
    defer sess.deinit();
    try sess.connect(io, .{
        .name = "mock",
        .argv = &.{ "/bin/sh", script },
        // mcp.json 的 env：HANG_FLAG 就是经它传给子进程的（顺带验 env 透传）。
        .env = &.{.{ .name = "HANG_FLAG", .value = hang_flag }},
        .call_timeout_ms = 400,
    });
    try std.testing.expect(sess.connected);
    try std.testing.expectEqual(@as(usize, 1), sess.tool_names.items.len);
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r = try sess.callTool(io, arena.allocator(), "echo", null);
        try std.testing.expectEqualStrings("pong", r.text);
    }

    // ① 挂住的调用：看门狗到 400ms 杀掉服务器，调用带着明确的错误回来
    //    （此前没有超时——这一批工具永远等不回来）。
    try fs_ops.writeFile(hang_flag, "1");
    var t0 = util_time2.nowMillis();
    try std.testing.expectError(error.CallTimedOut, sess.callTool(io, scratchArena(io), "echo", null));
    var elapsed = util_time2.nowMillis() - t0;
    try std.testing.expect(elapsed < 8000);
    try std.testing.expect(!sess.connected);

    // ② 掉线之后，下一次调用自动重连并成功。
    std.Io.Dir.cwd().deleteFile(io, hang_flag) catch {};
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r = try sess.callTool(io, arena.allocator(), "echo", null);
        try std.testing.expectEqualStrings("pong", r.text);
    }
    try std.testing.expect(sess.connected);

    // ③ Esc：用户取消了这一批工具，在飞的调用立刻被掐断。
    try fs_ops.writeFile(hang_flag, "1");
    cancel_mod.toolBatchReset();
    defer cancel_mod.toolBatchReset();
    const Canceller = struct {
        fn run() void {
            wincompat.sleepMs(300);
            cancel_mod.toolBatchCancel();
        }
    };
    const th = try std.Thread.spawn(.{}, Canceller.run, .{});
    t0 = util_time2.nowMillis();
    try std.testing.expectError(error.CallCancelled, sess.callTool(io, scratchArena(io), "echo", null));
    elapsed = util_time2.nowMillis() - t0;
    th.join();
    cancel_mod.toolBatchReset();
    try std.testing.expect(elapsed < 3000); // 不是等满 400ms 的调用上限，更不是 120s
    try std.testing.expect(!sess.connected);

    // ④ 重连失败：服务器起不来（脚本删了）→ 这一次调用报 ServerUnavailable，
    //    进入退避；紧接着再调一次**快速**失败（不再等握手），直到退避期满。
    std.Io.Dir.cwd().deleteFile(io, script) catch {};
    try std.testing.expectError(error.ServerUnavailable, sess.callTool(io, scratchArena(io), "echo", null));
    try std.testing.expect(sess.reconnect_not_before > util_time2.nowMillis());
    t0 = util_time2.nowMillis();
    try std.testing.expectError(error.ServerUnavailable, sess.callTool(io, scratchArena(io), "echo", null));
    elapsed = util_time2.nowMillis() - t0;
    try std.testing.expect(elapsed < 200);

    // 提示队列里有带 MCP 标签的行（主线程在提示符处打印）。
    if (hooks_mod.takeNotices(alloc)) |lines| {
        defer hooks_mod.freeNotices(alloc, lines);
        var mcp_notes: usize = 0;
        for (lines) |n| {
            if (std.mem.eql(u8, n.tag, "MCP")) mcp_notes += 1;
        }
        try std.testing.expect(mcp_notes >= 3); // 超时、重连成功、取消、重连失败
    } else {
        return error.TestUnexpectedResult;
    }
}

// 真服务器（ZIV_MCP_REAL_FS=1 才跑，要联网）：npx 形态的 MCP 服务器——
// 上面的假服务器是 sh 写的，这里换 @modelcontextprotocol/server-filesystem，
// 验的是 ① npx → node 两层进程下握手 / tools/list / tools/call 真的通；
// ② 杀掉进程组之后下一次调用自动重连（npx 的慢启动：握手超时给 60s）。
test "MCP real server via npx: call, kill, next call reconnects (ZIV_MCP_REAL_FS=1)" {
    if (@import("../util/env.zig").get("ZIV_MCP_REAL_FS") == null) return error.SkipZigTest;
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const fs_ops = @import("../util/fs_ops.zig");
    const util_time2 = @import("../util/time.zig");
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_mcpfs_{d}", .{util_time2.nowMillis()});
    try fs_ops.ensureDir(dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var pbuf: [160]u8 = undefined;
    try fs_ops.writeFile(try std.mem.print(&pbuf, "{s}/hello.txt", .{dir}), "real-mcp");
    var cbuf: [256]u8 = undefined;
    const cmd = try std.mem.print(&cbuf, "npx -y @modelcontextprotocol/server-filesystem {s}", .{dir});

    var sess = McpSession{ .allocator = alloc, .name = "fs", .allocator_io = io };
    defer sess.deinit();
    defer sess.disconnect(io); // deinit 不收 transport（进程退出路径由调用方先 disconnect）
    var t0 = util_time2.nowMillis();
    try sess.connect(io, .{ .name = "fs", .argv = &.{ "/bin/sh", "-c", cmd }, .handshake_timeout_ms = 60_000, .call_timeout_ms = 30_000 });
    var elapsed = util_time2.nowMillis() - t0;
    try std.testing.expect(sess.connected);
    try std.testing.expect(sess.tool_names.items.len >= 3);
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r = try sess.callTool(io, arena.allocator(), "read_file", "{\"path\":\"hello.txt\"}");
        try std.testing.expect(std.mem.indexOf(u8, r.text, "real-mcp") != null);
    }
    // 杀掉整个进程组（看门狗的做法）：npx 和它拉起的 node 一起没。
    // 看门狗掐断后的状态：掉线、等下一次调用重连。disconnect 杀整个进程组
    // （npx 和它拉起的 node 一起没）并收掉旧 transport——与超时路径同一条收尾。
    sess.disconnect(io);
    try std.testing.expect(!sess.connected);
    t0 = util_time2.nowMillis();
    {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const r = try sess.callTool(io, arena.allocator(), "read_file", "{\"path\":\"hello.txt\"}");
        try std.testing.expect(std.mem.indexOf(u8, r.text, "real-mcp") != null);
    }
    elapsed = util_time2.nowMillis() - t0;
    try std.testing.expect(sess.connected);
    std.debug.print("MCP real npx server: call ok, reconnected in {d} ms\n", .{elapsed});
}

/// 上面测试里「只关心错误、不读结果」的调用用的一次性 arena（进程级分配器，
/// 调用结束即弃——测试不审计这块）。
var scratch_arena_state: ?std.heap.ArenaAllocator = null;
fn scratchArena(io: std.Io) std.mem.Allocator {
    _ = io;
    if (scratch_arena_state == null) scratch_arena_state = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    return scratch_arena_state.?.allocator();
}
