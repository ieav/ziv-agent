/// Streamable HTTP transport for MCP (M5): one POST per JSON-RPC request,
/// response is either a JSON body or an SSE stream (first data event).
/// Session id from the Mcp-Session-Id response header is echoed back.
const std = @import("std");
const jsonrpc = @import("jsonrpc.zig");
const message = @import("../llm/message.zig");
const http_body = @import("../util/http_body.zig");
const llm_watchdog = @import("../util/llm_watchdog.zig");

pub const HttpTransport = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    url: []const u8,
    http_client: std.http.Client,
    session_id: ?[]const u8 = null, // owned
    /// 请求附带的额外头（鉴权 Token 等，mcp.json 的 headers；2026-12-15）。
    extra_headers: []const std.http.Header = &.{},
    next_id: i64 = 1,

    const Self = @This();

    pub fn spawn(allocator: std.mem.Allocator, io: std.Io, url: []const u8, headers: []const std.http.Header) !*Self {
        const self = try allocator.create(Self);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .url = try allocator.dupe(u8, url),
            .http_client = .{ .allocator = allocator, .io = io },
        };
        if (headers.len > 0) {
            const copy = try allocator.alloc(std.http.Header, headers.len);
            for (copy, headers) |*dst, src| {
                dst.* = .{ .name = try allocator.dupe(u8, src.name), .value = try allocator.dupe(u8, src.value) };
            }
            self.extra_headers = copy;
        }
        return self;
    }

    pub fn deinit(self: *Self) void {
        self.http_client.deinit();
        if (self.session_id) |s| self.allocator.free(s);
        for (self.extra_headers) |h| {
            self.allocator.free(@constCast(h.name));
            self.allocator.free(@constCast(h.value));
        }
        if (self.extra_headers.len > 0) self.allocator.free(self.extra_headers);
        self.allocator.free(self.url);
        self.allocator.destroy(self);
    }

    pub fn nextId(self: *Self) i64 {
        const id = self.next_id;
        self.next_id += 1;
        return id;
    }

    /// 一次 POST 读回的正文：`text` 是解压后的明文（arena 持有），`sse` =
    /// 服务端用 text/event-stream 回的。
    const PostBody = struct { text: []u8, sse: bool };

    /// 发一个请求并读回响应（JSON 或 SSE）。
    ///
    /// 2026-12-15：带上 WebFetch 同款的看门狗（20s 首字节 / 30s 空闲）——
    /// 此前这一段完全没有超时，服务端连上后不发字节就永远等下去。
    fn post(self: *Self, arena: std.mem.Allocator, body: []const u8) !?PostBody {
        const uri = try std.Uri.parse(self.url);
        var extra = std.ArrayList(std.http.Header).empty;
        defer extra.deinit(self.allocator);
        try extra.append(self.allocator, .{ .name = "content-type", .value = "application/json" });
        try extra.append(self.allocator, .{ .name = "accept", .value = "application/json, text/event-stream" });
        if (self.session_id) |sid| {
            try extra.append(self.allocator, .{ .name = "mcp-session-id", .value = sid });
        }
        for (self.extra_headers) |h| {
            try extra.append(self.allocator, .{ .name = h.name, .value = h.value });
        }

        var req = self.http_client.request(.POST, uri, .{ .extra_headers = extra.items }) catch return null;
        defer req.deinit();
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armWeb(&req, &kill_reason);
        defer wd.finish();
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = try req.sendBodyUnflushed(&.{});
        try bw.writer.writeAll(body);
        try bw.end();
        try req.connection.?.flush();

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch return null;
        wd.firstByte();
        if (response.head.status.class() != .success) return null;

        // Capture the session id once (pre-body, same reason).
        if (self.session_id == null) {
            var hit = response.head.iterateHeaders();
            while (hit.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                    self.session_id = self.allocator.dupe(u8, h.value) catch null;
                    break;
                }
            }
        }

        // Capture content_type BEFORE reading the body, and COPY it: the
        // head bytes are reused as the body streams (a borrowed slice turns
        // into body garbage — found via ct=eference… in a debug run).
        var ct_buf: [96]u8 = undefined;
        const ct_len = blk: {
            var hit = response.head.iterateHeaders();
            while (hit.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                    break :blk @min(h.value.len, ct_buf.len);
                }
            }
            break :blk 0;
        };
        // second pass to copy (iterator borrows head; re-iterate then dupe)
        if (ct_len > 0) {
            var hit = response.head.iterateHeaders();
            while (hit.next()) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "content-type")) {
                    @memcpy(ct_buf[0..ct_len], h.value[0..ct_len]);
                    break;
                }
            }
        }
        const content_type = ct_buf[0..ct_len];

        // Read the body (either JSON or SSE).
        // 按协商到的编码解压（TODO P51：客户端默认声明接受 gzip，远程服务器
        // 照办时 `response.reader()` 交出压缩字节，JSON-RPC 解析不了）。
        // 窗口走 arena，随它一起释放。
        var decoder = http_body.Decoder.init(arena, response.head.content_encoding) catch return null;
        defer decoder.deinit();
        const reader = decoder.reader(&response);
        const raw = readCapped(arena, reader) catch |err| {
            // Surface an oversized body as its own error — swallowing it
            // made the caller report a generic CallFailed for a tool that
            // actually succeeded with a huge result.
            if (err == error.ResponseTooLarge) return err;
            return null;
        };
        return .{ .text = raw, .sse = std.mem.indexOf(u8, content_type, "text/event-stream") != null };
    }

    /// Send one request and read its response. Strings/Values live in
    /// `arena`. Returns null on transport-level failure.
    pub fn roundTrip(self: *Self, arena: std.mem.Allocator, method: []const u8, params_json: ?[]const u8) !?jsonrpc.Incoming {
        const id = self.nextId();
        const body = try jsonrpc.encodeRequest(self.allocator, id, method, params_json);
        defer self.allocator.free(body);
        const got = (try self.post(arena, body)) orelse return null;
        if (!got.sse) return jsonrpc.parseIncoming(arena, got.text);
        // SSE（2026-12-15 修正）：流里可能先来服务端的通知（进度、日志）再来
        // 结果——此前只取**第一条** `{` 开头的 data 行、不看 id，把通知当成了
        // 回复（CallFailed）。现在逐事件找 id 等于本次请求的那一条。一个事件
        // 的多行 data 按 spec 用换行拼接。
        var data: std.ArrayList(u8) = .empty;
        var found: ?jsonrpc.Incoming = null;
        var lines = std.mem.splitScalar(u8, got.text, '\n');
        while (lines.next()) |line| {
            const t = std.mem.trim(u8, line, "\r");
            if (t.len == 0) { // 事件边界
                found = self.pickReply(arena, data.items, id, found);
                data.clearRetainingCapacity();
                continue;
            }
            if (std.mem.startsWith(u8, t, "data:")) {
                const payload = std.mem.trim(u8, t[5..], " ");
                if (data.items.len > 0) data.append(arena, '\n') catch {};
                data.appendSlice(arena, payload) catch {};
            }
        }
        found = self.pickReply(arena, data.items, id, found);
        return found;
    }

    fn pickReply(self: *Self, arena: std.mem.Allocator, payload: []const u8, want_id: i64, found: ?jsonrpc.Incoming) ?jsonrpc.Incoming {
        _ = self;
        if (found != null or payload.len == 0) return found;
        if (std.mem.eql(u8, payload, "[DONE]")) return found;
        const msg = jsonrpc.parseIncoming(arena, payload) orelse return found;
        if (msg.id) |mid| {
            if (mid == want_id) return msg;
        }
        return found; // 通知 / 别的请求的回复：跳过
    }

    /// 发一条通知（不带 id，按规范服务端回 202 / 空正文，这里不读回）。
    /// 此前 `notifications/initialized` 走的是 roundTrip——带了请求 id，严格的
    /// 服务端回 400 且被静默吞掉，随后的 tools/list 失败。
    pub fn notify(self: *Self, method: []const u8) !void {
        const body = try jsonrpc.encodeNotification(self.allocator, method, null);
        defer self.allocator.free(body);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        _ = try self.post(arena.allocator(), body);
    }

    fn readCapped(arena: std.mem.Allocator, reader: *std.Io.Reader) ![]u8 {
        var list: std.ArrayList(u8) = .empty;
        var chunk: [8192]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try list.appendSlice(arena, chunk[0..n]);
            // A hard cap beats an unbounded read, but stopping silently
            // mid-JSON turns into a parse failure (generic CallFailed) —
            // report the actual reason instead.
            if (list.items.len > 1024 * 1024) return error.ResponseTooLarge;
        }
        return list.toOwnedSlice(arena);
    }
};

// ── tests ──────────────────────────────────────────────────────────────

test "Streamable HTTP: the reply is the SSE event whose id matches; notifications are skipped (2026-12-15)" {
    // 纯解析层的锚点：pickReply 不碰网络。
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var t = HttpTransport{
        .allocator = a,
        .io = undefined,
        .url = "http://x/",
        .http_client = .{ .allocator = a, .io = undefined },
    };
    const notification = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{\"progress\":1}}";
    const other = "{\"jsonrpc\":\"2.0\",\"id\":41,\"result\":{\"content\":[]}}";
    const mine = "{\"jsonrpc\":\"2.0\",\"id\":42,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]}}";
    var found: ?jsonrpc.Incoming = null;
    // 流里先来通知、再来别的请求的回复、最后才是本次的（此前取第一条 `{` 开头的
    // data 行就把通知当回复了）。
    found = t.pickReply(arena.allocator(), notification, 42, found);
    found = t.pickReply(arena.allocator(), other, 42, found);
    found = t.pickReply(arena.allocator(), "[DONE]", 42, found);
    found = t.pickReply(arena.allocator(), mine, 42, found);
    const reply = found orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(i64, 42), reply.id.?);
    try std.testing.expectEqualStrings("hi", reply.result.?.object.get("content").?.array.items[0].object.get("text").?.string);
    // 已经找到了就不再被后面的事件替换。
    found = t.pickReply(arena.allocator(), other, 42, found);
    try std.testing.expectEqual(@as(i64, 42), found.?.id.?);
    // 没有匹配的 id → null（调用方按 CallFailed 处理，而不是拿通知冒充）。
    try std.testing.expect(t.pickReply(arena.allocator(), notification, 42, null) == null);
}
