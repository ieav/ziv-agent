//! MCP 服务器的接入：spawn + 握手 + 把工具桥接进运行时注册表（2026-12-29，
//! P65 Phase A3 从 repl.zig 搬出，纯移动）。repl.zig 的启动自动连接与
//! commands/dispatch 的 `/mcp connect` 共用。
const std = @import("std");
const config = @import("config.zig");
const session = @import("session.zig");
const runtime_registry = @import("../tools/runtime_registry.zig");
const logger = @import("../util/log.zig");

const allocator = std.heap.smp_allocator;

pub fn findMcpSession(sessions: []*session.McpSession, name: []const u8) ?*session.McpSession {
    for (sessions) |sess| {
        if (std.mem.eql(u8, sess.name, name)) return sess;
    }
    return null;
}

/// Spawn + handshake + bridge one server's tools into the runtime registry.
pub fn connectMcpServer(
    entry: *config.ServerEntry,
    sessions: *std.ArrayList(*session.McpSession),
    reg: *runtime_registry.RuntimeRegistry,
    alloc: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    /// 0 = 默认 20s（手动 /mcp connect，人在主动等）。启动自动连接传
    /// 短预算：挂起的 server 拖住的是每一次冷启动（实测 20.7s 才出
    /// 提示符），3s 是「等一个正常 server 起来」的合理上限。
    handshake_timeout_ms: u32,
    /// 信任服务器自宣 readOnlyHint（settings.mcp_trust_readonly_hint）。
    trust_readonly_hint: bool,
) !void {
    if (findMcpSession(sessions.items, entry.name)) |existing| {
        if (existing.connected) {
            try std.Io.Writer.print(w, "  {s} already connected ({d} tools)\n\n", .{ entry.name, existing.tool_names.items.len });
            return;
        }
        // Stale "down" session from a failed attempt: reap it so we never
        // hold two entries for one server.
        session.unbridgeSessionTools(existing, reg);
        existing.disconnect(io);
        existing.deinit();
        alloc.free(existing.name);
        alloc.destroy(existing);
        for (sessions.items, 0..) |sess, i| {
            if (sess == existing) {
                _ = sessions.orderedRemove(i);
                break;
            }
        }
    }
    const sess = try alloc.create(session.McpSession);
    errdefer alloc.destroy(sess);
    sess.* = .{ .allocator = alloc, .name = try alloc.dupe(u8, entry.name), .allocator_io = io };
    errdefer alloc.free(sess.name);
    var cfg = session.ServerConfig{ .name = entry.name };
    if (handshake_timeout_ms > 0) cfg.handshake_timeout_ms = handshake_timeout_ms;
    // argv 的所有权归本函数：释放放在**函数作用域**（2026-12-16 启动崩溃 RCA）。
    // 此前 `defer freeArgv` 写在下面的 else 块里——defer 的作用域是所在的块，
    // if/else 一结束它就执行了：argv 提前释放、cfg.argv 悬空，session 记配置时
    // 拷贝的是已释放内存（Debug 构建 @memcpy "arguments alias" panic，Release
    // 静默拷垃圾）。凡是配了 stdio 类型 MCP 服务器的 ziv 从 P61 起都起不来。
    var argv_owned: ?[][]const u8 = null;
    defer if (argv_owned) |v| config.freeArgv(alloc, v);
    if (entry.url) |u| {
        cfg.url = u;
        cfg.headers = blk: {
            // mcp.json 的 headers（鉴权 Token 等，2026-12-15）：字符串借自配置条目。
            const hs = alloc.alloc(std.http.Header, entry.headers.len) catch break :blk &.{};
            for (hs, entry.headers) |*dst, kv| dst.* = .{ .name = kv.name, .value = kv.value };
            break :blk hs;
        };
    } else {
        const argv = entry.argv(alloc) catch {
            try std.Io.Writer.writeAll(w, "  Failed to parse command\n\n");
            sess.deinit();
            alloc.free(sess.name);
            alloc.destroy(sess);
            return;
        };
        cfg.argv = argv;
        cfg.env = entry.env;
        argv_owned = argv;
    }
    cfg.call_timeout_ms = entry.timeout_ms;
    defer if (cfg.headers.len > 0) alloc.free(cfg.headers);
    sess.connect(io, cfg) catch |err| {
        try std.Io.Writer.print(w, "  Connect failed: {s}\n  ({s}: {s})\n\n", .{ @errorName(err), if (entry.url != null) "url" else "command", if (entry.url) |u| u else entry.command });
        sess.deinit();
        alloc.free(sess.name);
        alloc.destroy(sess);
        try std.Io.File.Writer.flush(file_writer);
        return;
    };
    sessions.append(allocator, sess) catch {
        // Append failed: the child is already spawned — close it before
        // the errdefers free the session.
        sess.disconnect(io);
        return error.OutOfMemory;
    };
    session.bridgeSessionTools(sess, reg, trust_readonly_hint) catch {};
    logger.info("mcp: {s} connected ({d} tools bridged)", .{ entry.name, sess.tool_names.items.len });
    try std.Io.Writer.print(w, "  {s} connected: {d} tools available as mcp__{s}__*\n\n", .{ entry.name, sess.tool_names.items.len, entry.name });
    try std.Io.File.Writer.flush(file_writer);
}
