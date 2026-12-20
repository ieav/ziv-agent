/// Anthropic Claude backend — implements ProviderVTable for Claude models.
/// Uses the Messages API (https://api.anthropic.com/v1/messages).
/// Compatible with Zig 0.16 HTTP Client API.
const std = @import("std");
const builtin = @import("builtin");
const llm_watchdog = @import("../util/llm_watchdog.zig");
const logger = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const provider = @import("provider.zig");
const http_body = @import("../util/http_body.zig");
const message = @import("message.zig");
const streaming_mod = @import("streaming.zig");

pub const ClaudeConfig = struct {
    api_key: []const u8,
    model: []const u8 = "claude-sonnet-4-6",
    base_url: []const u8 = "https://api.anthropic.com",
    api_version: []const u8 = "2023-06-01",
};

pub const ClaudeProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: ClaudeConfig,
    http_client: std.http.Client,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: ClaudeConfig) Self {
        return .{
            .allocator = allocator,
            .io = io,
            .config = config,
            .http_client = .{ .allocator = allocator, .io = io },
        };
    }

    pub fn deinit(self: *Self) void {
        self.http_client.deinit();
    }

    pub fn toProvider(self: *Self) provider.Provider {
        return .{
            .ptr = self,
            .vtable = &.{
                .complete_fn = complete,
                .stream_fn = stream,
                .count_tokens_fn = countTokens,
                .supports_tool_use_fn = supportsToolUse,
                .supports_streaming_fn = supportsStreaming,
                .deinit_fn = deinitVTable,
            },
        };
    }

    // ── VTable implementations ──

    fn complete(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions) anyerror!provider.CompleteResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, false);
        defer self.allocator.free(body);

        const response_body = try self.sendRequest("/v1/messages", body, opts.cancel_flag);
        defer self.allocator.free(response_body);

        // 200 但正文不是补全：错误标签（InvalidRequest）自己说不出原因，
        // 这里把正文的长度 / 开头字节记进错误详情与 [ERR] 行。
        return self.parseResponse(response_body) catch |err| {
            if (err == error.InvalidRequest) provider.noteUnparseableBody("Claude API", response_body);
            return err;
        };
    }

    fn stream(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!void {
        return streamImpl(ptr, messages, opts, ctx, cb, true);
    }

    /// Keep-alive race retry — see openai.zig streamImpl (same rationale:
    /// pooled idle conn server-closed, request bytes never consumed, one
    /// invisible retry on a fresh connection; depth ≤ 1).
    fn streamImpl(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions, ctx: ?*anyopaque, cb: *const provider.StreamCallback, retry_ok: bool) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, true);
        defer self.allocator.free(body);
        // Transport-failure forensics — see the twin comment in openai.zig.
        const stream_t0 = time_mod.nowMillis();

        var sse_parser = streaming_mod.SSEParser.init(self.allocator);
        defer sse_parser.deinit();

        const uri_str = try self.allocator.print("{s}/v1/messages", .{self.config.base_url});
        defer self.allocator.free(uri_str);
        const uri = try std.Uri.parse(uri_str);

        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "x-api-key", .value = self.config.api_key },
            .{ .name = "anthropic-version", .value = self.config.api_version },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // Armed with the cancel flag (2026-12-06): an Esc that lands before
        // the fd is published below is killed by the watchdog's cooperative
        // cancel instead of being lost.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armForBody(&req, &kill_reason, body.len, opts.cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        // P2 cancellation plumbing: publish the connection fd for the UI
        // loop; Esc/Ctrl-C shutdown(2)s it, failing the BLOCKING reads
        // below (the pump thread never polls — see CompleteOptions docs).
        // Clear before return so a pooled-fd shutdown can never hit a
        // reused connection.
        if (opts.cancel_fd) |pfd| {
            if (req.connection) |conn| {
                // i64 holds either a posix fd or a 64-bit windows SOCKET
                // handle — ws2_32.shutdown on the other end kills the
                // BLOCKING read (the windows Esc-cancel path, previously
                // degraded to watchdog-only).
                pfd.store(if (builtin.os.tag == .windows) @intCast(@intFromPtr(conn.stream_reader.stream.socket.handle)) else @intCast(conn.stream_reader.stream.socket.handle), .release);
            }
        }
        defer if (opts.cancel_fd) |pfd| pfd.store(-1, .release);
        // Ticks for the status row while headers are pending: the UI loop
        // generates its own; nothing to do here.
        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            // Cause-ordered: a watchdog kill on the cancel flag is a user
            // interrupt, not a gateway failure.
            if (wd.cancelledKilled()) return error.EscCancelled;
            // A TTFT kill (gateway never sent even the headers) surfaces
            // here as a transport error — map it so the caller retries.
            if (wd.ttftKilled()) return error.FirstByteTimeout;
            if (retry_ok and !wd.idleKilled() and (e == error.HttpConnectionClosing or e == error.ConnectionResetByPeer)) {
                logger.info("claude: pooled conn dead ({s}, no headers) — retrying once on a fresh connection", .{@errorName(e)});
                return streamImpl(ptr, messages, opts, ctx, cb, false);
            }
            provider.setErrorDetailIfEmpty("claude: request failed: {s}", .{@errorName(e)});
            return e;
        };
        // Headers arrived — the gateway is alive. Lift the watchdog's TTFT
        // sub-deadline NOW: it used to stay armed for the whole request
        // (claude.zig never called firstByte), so any request still alive
        // at 30s got its socket killed mid-stream and retried — the
        // "every message waits ~100s" pathology. Body silence stays
        // covered by the in-loop TTFT counter below.
        wd.firstByte();

        if (response.head.status.class() != .success) {
            return provider.failRequest(self.allocator, "Claude stream", &response);
        }

        // Stream: read chunks and parse SSE events incrementally. The
        // watchdog's TTFT sub-deadline covers never-any-headers (killed at
        // receiveHead → FirstByteTimeout); body silence is bounded by the
        // 180s idle watchdog — bumped per chunk below, so a stream that
        // keeps sending never hits it, however long the turn runs.
        var first_byte_seen = false;
        var received_bytes: u64 = 0;
        // 按协商到的编码解压（TODO P51 续）：客户端默认声明接受 gzip，会给
        // 流式响应加压缩的网关此前交出的是压缩字节——SSE 一条都解析不出来。
        var stream_decoder = http_body.Decoder.init(self.allocator, response.head.content_encoding) catch |e| {
            provider.setErrorDetailIfEmpty("claude stream: response content-encoding not decodable ({s})", .{@errorName(e)});
            return e;
        };
        defer stream_decoder.deinit();
        const resp_reader = stream_decoder.reader(&response);
        var chunk_buf: [4096]u8 = undefined;
        var read_err: ?anyerror = null;
        var agg = streaming_mod.ClaudeStreamState.init(self.allocator);
        defer agg.deinit();
        // HTTP 200 + 零 SSE 载荷 = 网关丢弃（2026-12-20；openai 侧 2026-12-06
        // 起就有）：干净 EOF 不再当成功收尾报空 .done，改报 NetworkTimeout
        // 进调用方的自动重试梯子。本方 idle watchdog 杀的不算（ziv 归因）。
        var saw_stream_data = false;

        while (true) {
            // P2: the pump thread BLOCKS in peekGreedy — correct reader
            // semantics (a body delivered in the same TCP segment as the
            // headers lives in the connection buffer, which only a real
            // read consumes). Cancellation is the UI loop's shutdown(2)
            // on the published fd; the watchdog's TTFT sub-deadline
            // (headers) and 180s idle deadline (bumped per chunk here)
            // bound the block.
            first_byte_seen = true; // reached only when data exists
            wd.firstByte(); // data exists: lift TTFT, push the idle deadline
            // Incremental read: take whatever is buffered right now (at least
            // one byte) instead of waiting for the 4 KiB buffer to fill —
            // readSliceShort buffered the whole SSE response before parsing,
            // killing real-time streaming.
            const avail = resp_reader.peekGreedy(1) catch |err| {
                // A mid-stream read failure is NOT EOF: surface it so the
                // caller sees a truncated response instead of a silent
                // "completed" one.
                read_err = err;
                break;
            };
            if (avail.len == 0) break;
            const n = @min(avail.len, chunk_buf.len);
            @memcpy(chunk_buf[0..n], avail[0..n]);
            resp_reader.toss(n);
            received_bytes += n;

            _ = try sse_parser.feed(chunk_buf[0..n]);
            const events = sse_parser.drain();
            defer {
                for (events) |evt| {
                    if (evt.event) |s| self.allocator.free(s);
                    if (evt.data) |s| self.allocator.free(s);
                    if (evt.id) |s| self.allocator.free(s);
                }
                self.allocator.free(events);
            }

            for (events) |evt| {
                if (evt.data) |data| {
                    saw_stream_data = true;
                    const finished = try agg.feed(data, ctx, cb);
                    if (finished) {
                        agg.settleParseFailures();
                        try cb(ctx, .{ .done = .{
                            .usage = agg.usageValue(),
                            .stop_reason = agg.stopReasonValue(),
                            .truncated_calls = agg.truncated,
                            .malformed_calls = agg.malformed,
                        } });
                        return;
                    }
                }
            }
        }
        // User cancel first (cause-ordered, see openai.zig 2026-12-06): the
        // flag is set before the socket shutdown, so a read that ends right
        // after it is an interrupt however it ended.
        if (provider.cancelRequested(opts.cancel_flag)) return error.EscCancelled;
        if (read_err) |e| {
            if (wd.ttftKilled()) return error.FirstByteTimeout;
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            // A kill by OUR idle watchdog (stream went silent) is
            // attributed to ziv, not the gateway — see openai.zig's
            // 2026-11-05 note.
            if (wd.idleKilled()) {
                provider.setErrorDetailIfEmpty("claude stream: killed by ziv idle watchdog — stream went silent past the deadline (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @backingInt(response.head.status), received_bytes, elapsed, self.config.model });
            } else {
                provider.setErrorDetailIfEmpty("claude stream: transport error: {s} (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @errorName(e), @backingInt(response.head.status), received_bytes, elapsed, self.config.model });
            }
            logger.err("{s}", .{provider.lastErrorDetail()});
            try cb(ctx, .{ .error_occurred = switch (e) {
                error.ConnectionResetByPeer, error.BrokenPipe => provider.ProviderError.NetworkTimeout,
                else => provider.ProviderError.ServerError,
            } });
            return;
        }
        if (!saw_stream_data and !wd.idleKilled()) {
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            provider.setErrorDetailIfEmpty("claude stream: HTTP 200 with no stream data — gateway dropped the request ({d:.1}s, received {d} bytes, model {s})", .{ elapsed, received_bytes, self.config.model });
            logger.err("{s}", .{provider.lastErrorDetail()});
            try cb(ctx, .{ .error_occurred = provider.ProviderError.NetworkTimeout });
            return;
        }
        agg.settleParseFailures();
        try cb(ctx, .{ .done = .{
            .usage = agg.usageValue(),
            .stop_reason = agg.stopReasonValue(),
            .truncated_calls = agg.truncated,
            .malformed_calls = agg.malformed,
        } });
    }

    fn countTokens(ptr: *anyopaque, text: []const u8) anyerror!u32 {
        _ = ptr;
        // Rough estimate: ~3.5 chars per token for Claude
        return @intCast(@divTrunc(text.len * 10, 35));
    }

    fn supportsToolUse(ptr: *anyopaque) bool {
        _ = ptr;
        return true;
    }

    fn supportsStreaming(ptr: *anyopaque) bool {
        _ = ptr;
        return true;
    }

    fn deinitVTable(ptr: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        self.deinit();
    }

    // ── Internal helpers ──

    fn buildRequestBody(
        self: *Self,
        messages: []const provider.Message,
        opts: provider.CompleteOptions,
        do_stream: bool,
    ) ![]u8 {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        var aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &buf);
        const writer = &aw.writer;

        try writer.writeAll("{\"model\":");
        try message.writeJsonString(writer, self.config.model);

        try writer.print(",\"max_tokens\":{d}", .{opts.max_tokens});
        try writer.print(",\"temperature\":{d:.2}", .{opts.temperature});

        // Separate system prompt from messages
        var system_parts: std.ArrayList(u8) = .empty;
        defer system_parts.deinit(self.allocator);
        var non_system_count: usize = 0;

        // Count non-system messages first
        for (messages) |msg| {
            if (msg.role == .system) {
                for (msg.content) |block| {
                    if (block == .text) {
                        if (system_parts.items.len > 0) try system_parts.append(self.allocator, '\n');
                        try system_parts.appendSlice(self.allocator, block.text);
                    }
                }
            } else {
                non_system_count += 1;
            }
        }

        // System prompt as top-level field (Claude format)
        if (system_parts.items.len > 0) {
            try writer.writeAll(",\"system\":");
            try message.writeJsonString(writer, system_parts.items);
        }

        // Messages array (exclude system messages)
        try writer.writeAll(",\"messages\":[");
        var msg_idx: usize = 0;
        for (messages) |msg| {
            if (msg.role == .system) continue;
            // Skip empty messages — serializing them as "content":""
            // diverges from the OpenAI/Ollama wire path (which drops them),
            // and some endpoints reject empty content outright.
            if (msg.content.len == 0) continue;
            if (msg_idx > 0) try writer.writeAll(",");
            try writer.writeAll("{\"role\":");
            const role_str: []const u8 = switch (msg.role) {
                .user => "user",
                .assistant => "assistant",
                .tool => "user", // Claude uses "user" role for tool results
                .system => unreachable,
            };
            try message.writeJsonString(writer, role_str);
            try writer.writeAll(",\"content\":");

            if (msg.content.len == 1 and msg.content[0] == .text) {
                try message.writeJsonString(writer, msg.content[0].text);
            } else if (msg.content.len > 0) {
                try writer.writeAll("[");
                for (msg.content, 0..) |block, j| {
                    if (j > 0) try writer.writeAll(",");
                    switch (block) {
                        .text => |t| {
                            try writer.writeAll("{\"type\":\"text\",\"text\":");
                            try message.writeJsonString(writer, t);
                            try writer.writeAll("}");
                        },
                        .tool_use => |tu| {
                            try writer.writeAll("{\"type\":\"tool_use\",\"id\":");
                            try message.writeJsonString(writer, tu.id);
                            try writer.writeAll(",\"name\":");
                            try message.writeJsonString(writer, tu.name);
                            try writer.writeAll(",\"input\":");
                            try std.json.Stringify.value(tu.input, .{}, writer);
                            try writer.writeAll("}");
                        },
                        .tool_result => |tr| {
                            try writer.writeAll("{\"type\":\"tool_result\",\"tool_use_id\":");
                            try message.writeJsonString(writer, tr.tool_use_id);
                            try writer.writeAll(",\"content\":");
                            try message.writeJsonString(writer, tr.content);
                            if (tr.is_error) {
                                try writer.writeAll(",\"is_error\":true");
                            }
                            try writer.writeAll("}");
                        },
                        .image => |img| {
                            try writer.writeAll("{\"type\":\"image\",\"source\":{\"type\":\"base64\",\"media_type\":");
                            try message.writeJsonString(writer, img.media_type.mimeType());
                            try writer.writeAll(",\"data\":\"");
                            try provider.writeBase64(writer, self.allocator, img.data);
                            try writer.writeAll("\"}}");
                        },
                        .thinking => |t| {
                            // Claude supports thinking blocks natively
                            try writer.writeAll("{\"type\":\"thinking\",\"thinking\":");
                            try message.writeJsonString(writer, t);
                            try writer.writeAll("}");
                        },
                    }
                }
                try writer.writeAll("]");
            } else {
                try writer.writeAll("\"\"");
            }
            try writer.writeAll("}");
            msg_idx += 1;
        }
        try writer.writeAll("]");

        // Tool declarations (Claude format: bare objects with input_schema).
        if (opts.tools) |tools| {
            try writer.writeAll(",\"tools\":[");
            for (tools, 0..) |tool, i| {
                if (i > 0) try writer.writeAll(",");
                try writer.writeAll("{\"name\":");
                try message.writeJsonString(writer, tool.name);
                try writer.writeAll(",\"description\":");
                try message.writeJsonString(writer, tool.description);
                try writer.writeAll(",\"input_schema\":");
                try writer.writeAll(tool.input_schema);
                try writer.writeAll("}");
            }
            try writer.writeAll("]");
        }

        if (do_stream) {
            try writer.writeAll(",\"stream\":true");
        }

        if (opts.stop_sequences) |seqs| {
            try writer.writeAll(",\"stop_sequences\":[");
            for (seqs, 0..) |s, i| {
                if (i > 0) try writer.writeAll(",");
                try message.writeJsonString(writer, s);
            }
            try writer.writeAll("]");
        }

        try writer.writeAll("}");

        buf = aw.toArrayList();
        return buf.toOwnedSlice(self.allocator);
    }

    fn sendRequest(self: *Self, path: []const u8, body: []const u8, cancel_flag: ?*const std.atomic.Value(bool)) ![]u8 {
        return sendRequestImpl(self, path, body, cancel_flag, true);
    }

    /// Keep-alive race retry — see openai.zig sendRequestImpl.
    fn sendRequestImpl(self: *Self, path: []const u8, body: []const u8, cancel_flag: ?*const std.atomic.Value(bool), retry_ok: bool) ![]u8 {
        const url = try self.allocator.print("{s}{s}", .{ self.config.base_url, path });
        defer self.allocator.free(url);

        const uri = try std.Uri.parse(url);

        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "x-api-key", .value = self.config.api_key },
            .{ .name = "anthropic-version", .value = self.config.api_version },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // cancel_flag rides along (subagent dispatches) — see openai.zig.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armForBody(&req, &kill_reason, body.len, cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            if (retry_ok and !wd.ttftKilled() and !wd.idleKilled() and (e == error.HttpConnectionClosing or e == error.ConnectionResetByPeer)) {
                logger.info("claude: pooled conn dead ({s}, no headers) — retrying once on a fresh connection", .{@errorName(e)});
                return sendRequestImpl(self, path, body, cancel_flag, false);
            }
            provider.setErrorDetailIfEmpty("claude: request failed: {s}", .{@errorName(e)});
            return e;
        };
        // Headers arrived — alive; lift the TTFT sub-deadline (a long
        // non-stream completion must not be killed at 30s mid-body-read).
        wd.firstByte();

        if (response.head.status.class() != .success) {
            return provider.failRequest(self.allocator, "Claude API", &response);
        }

        // 整份读成明文（网关协商到 gzip 时解压——见 provider.readBodyPlain）。
        return provider.readBodyPlain(self.allocator, &response, .limited(1024 * 1024)) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            return e;
        };
    }

    fn parseResponse(self: *Self, body: []const u8) !provider.CompleteResponse {
        // Parse into a response-owned arena so free() can release the DOM.
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}) catch
            return provider.ProviderError.InvalidRequest;
        if (parsed != .object) return provider.ProviderError.InvalidRequest;

        // Check for Anthropic error format
        if (parsed.object.get("error")) |err_val| {
            if (err_val == .object) {
                if (err_val.object.get("type")) |err_type| {
                    if (err_type == .string) {
                        if (std.mem.eql(u8, err_type.string, "authentication_error"))
                            return provider.ProviderError.AuthFailed;
                        if (std.mem.eql(u8, err_type.string, "rate_limit_error"))
                            return provider.ProviderError.RateLimit;
                    }
                }
            }
            return provider.ProviderError.InvalidRequest;
        }

        const content_arr = parsed.object.get("content") orelse return provider.ProviderError.InvalidRequest;
        if (content_arr != .array) return provider.ProviderError.InvalidRequest;

        var content_blocks: std.ArrayList(provider.ContentBlock) = .empty;
        for (content_arr.array.items) |block| {
            if (block != .object) continue;
            const block_type = block.object.get("type") orelse continue;
            if (block_type != .string) continue;
            if (std.mem.eql(u8, block_type.string, "text")) {
                const text = block.object.get("text") orelse continue;
                if (text == .string and text.string.len > 0) {
                    try content_blocks.append(self.allocator, .{ .text = text.string });
                }
            } else if (std.mem.eql(u8, block_type.string, "tool_use")) {
                const id = block.object.get("id") orelse continue;
                if (id != .string) continue;
                const name = block.object.get("name") orelse continue;
                if (name != .string) continue;
                const input = block.object.get("input") orelse continue;

                try content_blocks.append(self.allocator, .{
                    .tool_use = .{
                        .id = id.string,
                        .name = name.string,
                        .input = input,
                    },
                });
            } else if (std.mem.eql(u8, block_type.string, "thinking")) {
                const thinking = block.object.get("thinking") orelse continue;
                if (thinking == .string and thinking.string.len > 0) {
                    try content_blocks.append(self.allocator, .{ .thinking = thinking.string });
                }
            }
        }

        const stop_reason: provider.CompleteResponse.StopReason = blk: {
            if (parsed.object.get("stop_reason")) |sr| {
                if (sr == .string) {
                    if (std.mem.eql(u8, sr.string, "end_turn")) break :blk .end_turn;
                    if (std.mem.eql(u8, sr.string, "max_tokens")) break :blk .max_tokens;
                    if (std.mem.eql(u8, sr.string, "stop_sequence")) break :blk .stop_sequence;
                    if (std.mem.eql(u8, sr.string, "tool_use")) break :blk .tool_use;
                }
            }
            break :blk .end_turn;
        };

        const usage_obj = parsed.object.get("usage");
        const usage: provider.Usage = if (usage_obj) |u| blk: {
            if (u != .object) break :blk .{ .input_tokens = 0, .output_tokens = 0 };
            const it = u.object.get("input_tokens");
            const ot = u.object.get("output_tokens");
            if (it == null or it.? != .integer or ot == null or ot.? != .integer)
                break :blk .{ .input_tokens = 0, .output_tokens = 0 };
            break :blk .{
                .input_tokens = provider.clampTokens(it.?.integer),
                .output_tokens = provider.clampTokens(ot.?.integer),
            };
        } else .{ .input_tokens = 0, .output_tokens = 0 };

        return .{
            .content = try content_blocks.toOwnedSlice(self.allocator),
            .usage = usage,
            .stop_reason = stop_reason,
            .dom_arena = arena,
        };
    }
};

test "Claude provider creation" {
    const config = ClaudeConfig{
        .api_key = "test-key",
        .model = "claude-sonnet-4-6",
    };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const prov = p.toProvider();
    try std.testing.expect(prov.supportsStreaming());
    try std.testing.expect(prov.supportsToolUse());
}

test "Claude build request body" {
    const config = ClaudeConfig{
        .api_key = "test-key",
    };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{
            .role = .user,
            .content = &.{.{ .text = "Hello" }},
            .timestamp = 0,
        },
    };
    const body = try p.buildRequestBody(&msgs, .{ .max_tokens = 100, .temperature = 0.5 }, false);
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"model\":\"claude-sonnet-4-6\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"max_tokens\":100") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.50") != null);
}

test "Claude system prompt extraction" {
    const config = ClaudeConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{
            .role = .system,
            .content = &.{.{ .text = "You are helpful." }},
            .timestamp = 0,
        },
        .{
            .role = .user,
            .content = &.{.{ .text = "Hi" }},
            .timestamp = 0,
        },
    };
    const body = try p.buildRequestBody(&msgs, .{ .max_tokens = 50, .temperature = 0.7 }, false);
    defer std.testing.allocator.free(body);

    // System prompt should be top-level, not in messages array
    try std.testing.expect(std.mem.indexOf(u8, body, "\"system\":\"You are helpful.\"") != null);
}

test "Claude parseResponse extracts text content" {
    const config = ClaudeConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const response_json =
        \\{"id":"msg_123","type":"message","role":"assistant","content":[{"type":"text","text":"Hello from Claude!"}],"model":"claude-sonnet-4-6","stop_reason":"end_turn","usage":{"input_tokens":10,"output_tokens":5}}
    ;
    const resp = try p.parseResponse(response_json);
    defer resp.free(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), resp.content.len);
    try std.testing.expectEqualStrings("Hello from Claude!", resp.content[0].text);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, resp.stop_reason);
    try std.testing.expectEqual(@as(u32, 10), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 5), resp.usage.output_tokens);
}

test "Claude parseResponse handles tool_use" {
    const config = ClaudeConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const response_json =
        \\{"id":"msg_456","type":"message","role":"assistant","content":[{"type":"tool_use","id":"tu_1","name":"Bash","input":{"command":"ls"}}],"model":"claude-sonnet-4-6","stop_reason":"tool_use","usage":{"input_tokens":20,"output_tokens":15}}
    ;
    const resp = try p.parseResponse(response_json);
    defer resp.free(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), resp.content.len);
    try std.testing.expect(resp.content[0] == .tool_use);
    try std.testing.expectEqualStrings("Bash", resp.content[0].tool_use.name);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.tool_use, resp.stop_reason);
}

test "Claude parseResponse detects auth error" {
    const config = ClaudeConfig{ .api_key = "bad-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const error_json =
        \\{"error":{"type":"authentication_error","message":"invalid x-api-key"}}
    ;
    const result = p.parseResponse(error_json);
    try std.testing.expectError(provider.ProviderError.AuthFailed, result);
}

test "Claude buildRequestBody streaming flag" {
    const config = ClaudeConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{
            .role = .user,
            .content = &.{.{ .text = "Hi" }},
            .timestamp = 0,
        },
    };
    const body_stream = try p.buildRequestBody(&msgs, .{ .max_tokens = 50, .temperature = 0.7 }, true);
    defer std.testing.allocator.free(body_stream);
    try std.testing.expect(std.mem.indexOf(u8, body_stream, "\"stream\":true") != null);

    const body_nostream = try p.buildRequestBody(&msgs, .{ .max_tokens = 50, .temperature = 0.7 }, false);
    defer std.testing.allocator.free(body_nostream);
    try std.testing.expect(std.mem.indexOf(u8, body_nostream, "\"stream\"") == null);
}

test "Claude buildRequestBody sends tool declarations" {
    const config = ClaudeConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "Hi" }}, .timestamp = 0 },
    };
    const tools = [_]provider.ToolSpec{
        .{ .name = "FileRead", .description = "Read a file", .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}}}" },
    };
    const body = try p.buildRequestBody(&msgs, .{ .tools = &tools }, false);
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"name\":\"FileRead\",\"description\":\"Read a file\",\"input_schema\":{\"type\":\"object\"") != null);
}

test "Claude wire: an image block is a base64 source (2026-12-16)" {
    const config = ClaudeConfig{ .api_key = "test-key", .model = "claude-sonnet-4-6" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = ClaudeProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{ .{ .text = "what is this?" }, .{ .image = .{ .media_type = .jpeg, .data = "abc", .source = "shot.jpg" } } }, .timestamp = 0 },
    };
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{});
    const content = parsed.object.get("messages").?.array.items[0].object.get("content").?.array;
    try std.testing.expectEqualStrings("what is this?", content.items[0].object.get("text").?.string);
    const img = content.items[1];
    try std.testing.expectEqualStrings("image", img.object.get("type").?.string);
    const src = img.object.get("source").?;
    try std.testing.expectEqualStrings("base64", src.object.get("type").?.string);
    try std.testing.expectEqualStrings("image/jpeg", src.object.get("media_type").?.string);
    try std.testing.expectEqualStrings("YWJj", src.object.get("data").?.string);
}
