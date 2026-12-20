/// OpenAI backend — implements ProviderVTable for GPT-4 / GPT-4o / GPT-3.5 models.
/// Uses the Chat Completions API (https://api.openai.com/v1/chat/completions).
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
const tokens_mod = @import("../util/tokens.zig");

pub const OpenAIConfig = struct {
    api_key: []const u8,
    model: []const u8 = "gpt-4o",
    base_url: []const u8 = "https://api.openai.com/v1",
    organization: ?[]const u8 = null,
};

/// 网关拒绝过 reasoning_effort（400 且错误体点名该参数）→ 本进程不再
/// 发该参数。进程级原子：主循环与子代理线程共用同一个网关，一次拒绝
/// 对全体成立。/effort 菜单据此提示"当前模型不支持"。
var effort_rejected = std.atomic.Value(bool).init(false);

/// 本次会话的网关是否已拒绝 reasoning_effort。
pub fn effortRejected() bool {
    return effort_rejected.load(.acquire);
}

/// 测试隔离用：清掉会话级停用标志。
pub fn resetEffortRejected() void {
    effort_rejected.store(false, .release);
}

/// 失败是不是"网关不认 reasoning_effort"。只在本轮带了该参数、状态映射
/// 为 InvalidRequest、且网关的错误详情**点名这个参数**时成立；成立即置位
/// 会话级停用标志，调用方去掉该参数重发一次。
///
/// 必须匹配参数名而不是笼统的 "reasoning"（2026-12-06 复查）：InvalidRequest
/// 涵盖 400/404/422——模型名写错时的 404 正文 "The model 'glm-reasoning'
/// does not exist" 也含 reasoning，笼统匹配会把它当成"网关不支持该参数"，
/// 整个会话静默停用。网关拒绝未知/非法参数时都会回显参数名。
fn effortRejection(opts: provider.CompleteOptions, err: anyerror) bool {
    if (opts.reasoning_effort == null or err != error.InvalidRequest) return false;
    if (effort_rejected.load(.acquire)) return false;
    const detail = provider.lastErrorDetail();
    if (!provider.containsIgnoreCase(detail, "reasoning_effort")) return false;
    effort_rejected.store(true, .release);
    logger.notice("openai: gateway rejected reasoning_effort ({s}) — {s}; retrying without it, disabled for this session", .{ opts.reasoning_effort.?.name(), detail });
    return true;
}

pub const OpenAIProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: OpenAIConfig,
    http_client: std.http.Client,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: OpenAIConfig) Self {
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

    fn complete(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions) anyerror!provider.CompleteResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, false);
        defer self.allocator.free(body);

        const response_body = blk: {
            break :blk self.sendRequest("/chat/completions", body, opts.cancel_flag) catch |err| {
                if (!effortRejection(opts, err)) return err;
                // 网关不认 reasoning_effort：同一份消息去掉该参数重发一次
                // （此后本会话的请求体不再带它，见 effort_rejected）。
                // 先清掉上一次的错误详情：重发若以"不覆盖已有详情"的方式
                // 失败（无响应头 / 首字节超时），界面显示的不能是上一次的 400 正文。
                provider.clearErrorDetail();
                var stripped = opts;
                stripped.reasoning_effort = null;
                const retry_body = try self.buildRequestBody(messages, stripped, false);
                defer self.allocator.free(retry_body);
                break :blk try self.sendRequest("/chat/completions", retry_body, opts.cancel_flag);
            };
        };
        defer self.allocator.free(response_body);

        // 200 但正文不是补全：错误标签（InvalidRequest）自己说不出原因，
        // 这里把正文的长度 / 开头字节记进错误详情与 [ERR] 行。
        return self.parseResponse(response_body, opts.max_tokens) catch |err| {
            if (err == error.InvalidRequest) provider.noteUnparseableBody("OpenAI API", response_body);
            return err;
        };
    }

    fn stream(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!void {
        return streamImpl(ptr, messages, opts, ctx, cb, true);
    }

    /// Keep-alive race retry (2026-11-06): the pooled idle connection may
    /// already be server-closed — the first read then fails within ~1s
    /// with HttpConnectionClosing/ConnectionResetByPeer and THIS
    /// request's bytes were never consumed. One invisible retry on a
    /// fresh connection (body fully re-sendable); a second failure falls
    /// through to the normal error path. Recursion depth ≤ 1.
    fn streamImpl(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions, ctx: ?*anyopaque, cb: *const provider.StreamCallback, retry_ok: bool) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, true);
        defer self.allocator.free(body);
        // Transport-failure forensics: how long did the request live, and
        // (mid-stream) how much arrived before the socket died. Without
        // these the [网关返回] line is just an error enum name.
        const stream_t0 = time_mod.nowMillis();

        var sse_parser = streaming_mod.SSEParser.init(self.allocator);
        defer sse_parser.deinit();

        const uri_str = try self.allocator.print("{s}/chat/completions", .{self.config.base_url});
        defer self.allocator.free(uri_str);
        const uri = try std.Uri.parse(uri_str);

        const auth_header = try self.allocator.print("Bearer {s}", .{self.config.api_key});
        defer self.allocator.free(auth_header);

        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "authorization", .value = auth_header },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // Armed WITH the cancel flag (2026-12-06): an Esc that lands before
        // the fd is published below (connect / TLS / send) used to be lost;
        // the watchdog's cooperative cancel now kills it within a tick.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armForBody(&req, &kill_reason, body.len, opts.cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        // P2 cancellation plumbing: publish the connection fd for the UI
        // loop; Esc/Ctrl-C shutdown(2)s it, failing the BLOCKING reads
        // below (the pump thread never polls — see CompleteOptions docs).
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
        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            // Cause-ordered: a watchdog kill on the cancel flag is a user
            // interrupt, not a gateway failure.
            if (wd.cancelledKilled()) return error.EscCancelled;
            // A TTFT kill (gateway never sent even the headers) surfaces
            // here as a transport error — map it so the caller retries.
            if (wd.ttftKilled()) return error.FirstByteTimeout;
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            if (retry_ok and elapsed < 1.5 and !wd.idleKilled() and (e == error.HttpConnectionClosing or e == error.ConnectionResetByPeer)) {
                logger.info("openai: pooled conn dead ({s} at {d:.1}s, no headers) — retrying once on a fresh connection", .{ @errorName(e), elapsed });
                return streamImpl(ptr, messages, opts, ctx, cb, false);
            }
            provider.setErrorDetailIfEmpty("openai: request failed: {s} (no headers, {d:.1}s, model {s})", .{ @errorName(e), elapsed, self.config.model });
            logger.err("openai: request failed: {s} after {d:.1}s (model {s})", .{ @errorName(e), elapsed, self.config.model });
            return e;
        };
        // Headers arrived — the gateway is alive. Lift the TTFT sub-deadline
        // at header time (the body-byte lift further down stays as a second
        // belt): a slow-but-healthy stream must not be killed at 30s.
        wd.firstByte();

        if (response.head.status.class() != .success) {
            const err = provider.failRequest(self.allocator, "OpenAI stream", &response);
            if (effortRejection(opts, err)) {
                // 不认 reasoning_effort：去参重发一次（depth ≤ 1——重发体里
                // 已没有该参数，effortRejection 不会再成立）。先清上一次的
                // 错误详情（同 complete()）。
                provider.clearErrorDetail();
                var stripped = opts;
                stripped.reasoning_effort = null;
                return streamImpl(ptr, messages, stripped, ctx, cb, true);
            }
            return err;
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
            provider.setErrorDetailIfEmpty("openai stream: response content-encoding not decodable ({s})", .{@errorName(e)});
            return e;
        };
        defer stream_decoder.deinit();
        const resp_reader = stream_decoder.reader(&response);
        var chunk_buf: [4096]u8 = undefined;
        var agg = OpenAIStreamState.init(self.allocator);
        defer agg.deinit();

        var read_err: ?anyerror = null;
        // Did any SSE payload arrive at all? An HTTP 200 whose body ends
        // before the first data event is the gateway accepting and then
        // dropping the request — never a valid completion (see below).
        var saw_stream_data = false;
        while (true) {
            // Interruptible idle wait: rather than blocking in peekGreedy,
            // poll the socket (and stdin past the silence threshold) when
            // nothing is buffered. Esc/Ctrl-C during a gateway stall then
            // surfaces as EscCancelled — the same cancel/recall path an
            // in-stream Esc takes — instead of a dead terminal until the
            // 180s watchdog. Interactive streams only (opts.esc_interrupt).
            first_byte_seen = true; // buffered or just-read data exists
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
                    if (std.mem.eql(u8, data, "[DONE]")) {
                        saw_stream_data = true;
                        try agg.finalize(ctx, cb);
                        try cb(ctx, .{ .done = .{ .usage = agg.usage, .stop_reason = agg.stop_reason, .truncated_calls = agg.truncated, .malformed_calls = agg.malformed } });
                        return;
                    }
                    saw_stream_data = true;
                    try agg.feed(data, ctx, cb);
                }
            }
        }
        // Cause-ordered failure reporting (2026-12-06 复查修复) — order matters:
        //   1. user cancel: the UI sets the flag BEFORE shutting the socket
        //      down, so a read that ends right after it is an interrupt no
        //      matter how it ended (ReadFailed or a clean EOF — platform
        //      dependent). EscCancelled takes the turn loop's recall path.
        //      Before this an Esc here surfaced as "[API Error: ServerError …
        //      ReadFailed]" (since 2026-11-04), and the no-data branch below
        //      then RETRIED the request the user had just cancelled.
        //   2. gateway drop (HTTP 200, then not one SSE payload before EOF /
        //      transport error; 2026-12-06 基准：三次长跑里两次在第 6–8 个
        //      请求撞上) → transient error, the caller's 1s/2s ladder.
        //      A kill by OUR idle watchdog is NOT a gateway drop: it falls
        //      through to the read_err block (ziv attribution, as before).
        if (provider.cancelRequested(opts.cancel_flag)) return error.EscCancelled;
        if (!saw_stream_data and !wd.idleKilled()) {
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            provider.setErrorDetailIfEmpty("openai stream: HTTP 200 with no stream data — gateway dropped the request ({d:.1}s, received {d} bytes, model {s})", .{ elapsed, received_bytes, self.config.model });
            logger.err("{s}", .{provider.lastErrorDetail()});
            try cb(ctx, .{ .error_occurred = provider.ProviderError.NetworkTimeout });
            return;
        }
        try agg.finalize(ctx, cb);
        if (read_err) |e| {
            if (wd.ttftKilled()) return error.FirstByteTimeout;
            // The tag (ServerError/NetworkTimeout) says nothing about WHY;
            // without this the [网关返回] line was absent (or, before the
            // per-request clear, showed the previous request's reason).
            // Forensics: bytes received / elapsed / HTTP status tell a
            // mid-stream gateway drop (got 200 then RST) apart from a
            // request that never really started. A kill by OUR idle
            // watchdog (stream went silent) is attributed to ziv, not the
            // gateway — the 2026-11-05 "网关断流" reports were exactly
            // this kill mislabelled.
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            const detail = if (wd.idleKilled())
                self.allocator.print("openai stream: killed by ziv idle watchdog — stream went silent past the deadline (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @backingInt(response.head.status), received_bytes, elapsed, self.config.model }) catch null
            else
                self.allocator.print("openai stream: transport error: {s} (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @errorName(e), @backingInt(response.head.status), received_bytes, elapsed, self.config.model }) catch null;
            if (detail) |d| {
                provider.setErrorDetailIfEmpty("{s}", .{d});
                self.allocator.free(d);
            } else {
                provider.setErrorDetailIfEmpty("openai stream: transport error: {s}", .{@errorName(e)});
            }
            logger.err("{s}", .{provider.lastErrorDetail()});
            try cb(ctx, .{ .error_occurred = mapStreamError(e) });
            return;
        }
        try cb(ctx, .{ .done = .{ .usage = agg.usage, .stop_reason = agg.stop_reason, .truncated_calls = agg.truncated, .malformed_calls = agg.malformed } });
    }

    fn mapStreamError(err: anyerror) provider.ProviderError {
        return switch (err) {
            error.ConnectionResetByPeer, error.BrokenPipe => provider.ProviderError.NetworkTimeout,
            else => provider.ProviderError.ServerError,
        };
    }

    fn countTokens(ptr: *anyopaque, text: []const u8) anyerror!u32 {
        _ = ptr;
        return tokens_mod.estimateTokens(text);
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
        try writer.writeAll(",\"messages\":[");

        // Wire format: tool_result blocks become standalone {"role":"tool"}
        // messages; tool_use blocks become a "tool_calls" array on the
        // assistant message — OpenAI never accepts either as a content item.
        var msg_first = true;
        for (messages) |msg| {
            // 1. Tool results first, each as its own message.
            for (msg.content) |block| {
                if (block != .tool_result) continue;
                if (!msg_first) try writer.writeAll(",");
                msg_first = false;
                try writer.writeAll("{\"role\":\"tool\",\"tool_call_id\":");
                try message.writeJsonString(writer, block.tool_result.tool_use_id);
                try writer.writeAll(",\"content\":");
                try message.writeJsonString(writer, block.tool_result.content);
                try writer.writeAll("}");
            }

            // 2. Remaining blocks: text/thinking → content, tool_use → tool_calls.
            var content_buf: std.ArrayList(u8) = .empty;
            defer content_buf.deinit(self.allocator);
            var has_tool_use = false;
            var n_images: usize = 0;
            for (msg.content) |block| {
                switch (block) {
                    .text => |t| {
                        // Separator between blocks: without it the system
                        // prompt, memory block and skill manifest concatenate
                        // into "...ToolSearch.Relevant memories...".
                        if (content_buf.items.len > 0) try content_buf.append(self.allocator, '\n');
                        try content_buf.appendSlice(self.allocator, t);
                    },
                    // F5（2026-11-15）：历史 thinking 不再回传。以正文身份
                    // 重发过往推理：token 白付（长马拉松可累积数十 K），还
                    // 轻微污染模型对"自己说过什么"的认知。OpenAI 兼容网关
                    // 不要求回显 reasoning——省下的是纯浪费。
                    .thinking => {},
                    .tool_use => has_tool_use = true,
                    .tool_result => {},
                    .image => n_images += 1,
                }
            }
            if (content_buf.items.len == 0 and !has_tool_use and n_images == 0) continue;

            if (!msg_first) try writer.writeAll(",");
            msg_first = false;
            try writer.writeAll("{\"role\":");
            const role_str: []const u8 = switch (msg.role) {
                .system => "system",
                .user => "user",
                .assistant => "assistant",
                .tool => "user",
            };
            try message.writeJsonString(writer, role_str);
            if (n_images > 0 and msg.role == .user) {
                // 带图的 user 消息：content 必须是数组（text + image_url）。
                // 只有图没有文字：text 块给一行占位（部分网关不接受空字符串的 text 块）。
                try writer.writeAll(",\"content\":[{\"type\":\"text\",\"text\":");
                try message.writeJsonString(writer, if (content_buf.items.len > 0) content_buf.items else "[image]");
                try writer.writeAll("}");
                for (msg.content) |block| {
                    if (block != .image) continue;
                    try writer.writeAll(",{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:");
                    try writer.writeAll(block.image.media_type.mimeType()); // data URL 里是裸文本，不带引号
                    try writer.writeAll(";base64,");
                    try provider.writeBase64(writer, self.allocator, block.image.data);
                    try writer.writeAll("\"}}");
                }
                try writer.writeAll("]");
            } else if (content_buf.items.len > 0) {
                try writer.writeAll(",\"content\":");
                try message.writeJsonString(writer, content_buf.items);
            } else {
                try writer.writeAll(",\"content\":null");
            }
            if (has_tool_use) {
                try writer.writeAll(",\"tool_calls\":[");
                var tc_first = true;
                for (msg.content) |block| {
                    if (block != .tool_use) continue;
                    if (!tc_first) try writer.writeAll(",");
                    tc_first = false;
                    try writer.writeAll("{\"id\":");
                    try message.writeJsonString(writer, block.tool_use.id);
                    try writer.writeAll(",\"type\":\"function\",\"function\":{\"name\":");
                    try message.writeJsonString(writer, block.tool_use.name);
                    // arguments is a JSON *string* on the wire.
                    var args_buf: std.ArrayList(u8) = .empty;
                    defer args_buf.deinit(self.allocator);
                    var args_aw = std.Io.Writer.Allocating.fromArrayList(self.allocator, &args_buf);
                    try std.json.Stringify.value(block.tool_use.input, .{}, &args_aw.writer);
                    args_buf = args_aw.toArrayList();
                    try writer.writeAll(",\"arguments\":");
                    try message.writeJsonString(writer, args_buf.items);
                    try writer.writeAll("}}");
                }
                try writer.writeAll("]");
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        // Tool declarations: the model cannot call tools it never sees.
        if (opts.tools) |tools| {
            try writer.writeAll(",\"tools\":[");
            for (tools, 0..) |tool, i| {
                if (i > 0) try writer.writeAll(",");
                try writer.writeAll("{\"type\":\"function\",\"function\":{\"name\":");
                try message.writeJsonString(writer, tool.name);
                try writer.writeAll(",\"description\":");
                try message.writeJsonString(writer, tool.description);
                try writer.writeAll(",\"parameters\":");
                try writer.writeAll(tool.input_schema);
                try writer.writeAll("}}");
            }
            try writer.writeAll("]");
        }

        try writer.print(",\"max_tokens\":{d}", .{opts.max_tokens});
        try writer.print(",\"temperature\":{d:.2}", .{opts.temperature});

        // 推理强度（2026-12-06）：未设置不发——请求字节与改动前逐字节相同；
        // 网关拒绝过（400）也不再发。取值 low/high/max 由 llm/effort.zig
        // 按轮次决定（GLM-5.x 只认这三档，其余档位网关 400）。
        if (opts.reasoning_effort) |eff| {
            if (!effort_rejected.load(.acquire)) {
                try writer.print(",\"reasoning_effort\":\"{s}\"", .{eff.name()});
            }
        }

        if (do_stream) {
            // include_usage makes the final chunk carry real token counts.
            try writer.writeAll(",\"stream\":true,\"stream_options\":{\"include_usage\":true}");
        }

        if (opts.stop_sequences) |seqs| {
            try writer.writeAll(",\"stop\":[");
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

    /// Keep-alive race retry — see streamImpl (same rationale: pooled
    /// idle conn server-closed; request bytes never consumed).
    fn sendRequestImpl(self: *Self, path: []const u8, body: []const u8, cancel_flag: ?*const std.atomic.Value(bool), retry_ok: bool) ![]u8 {
        const url = try self.allocator.print("{s}{s}", .{ self.config.base_url, path });
        defer self.allocator.free(url);

        const uri = try std.Uri.parse(url);
        const auth_header = try self.allocator.print("Bearer {s}", .{self.config.api_key});
        defer self.allocator.free(auth_header);

        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
            .{ .name = "authorization", .value = auth_header },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // cancel_flag rides along (subagent dispatches): a set flag kills
        // the socket on the next watchdog tick — the blocked read below
        // fails and maps to error.EscCancelled.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armForBody(&req, &kill_reason, body.len, cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            // A TTFT kill (gateway never sent even the headers) surfaces
            // here as a transport error — map it so the caller retries.
            if (wd.ttftKilled()) return error.FirstByteTimeout;
            if (wd.cancelledKilled()) return error.EscCancelled;
            if (retry_ok and !wd.ttftKilled() and !wd.idleKilled() and (e == error.HttpConnectionClosing or e == error.ConnectionResetByPeer)) {
                logger.info("openai: pooled conn dead ({s}, no headers) — retrying once on a fresh connection", .{@errorName(e)});
                return sendRequestImpl(self, path, body, cancel_flag, false);
            }
            provider.setErrorDetailIfEmpty("openai: request failed: {s}", .{@errorName(e)});
            return e;
        };
        // Headers arrived — alive; lift the TTFT sub-deadline (a long
        // non-stream completion must not be killed at 30s mid-body-read).
        wd.firstByte();

        if (response.head.status.class() != .success) {
            return provider.failRequest(self.allocator, "OpenAI API", &response);
        }

        // 整份读成明文（网关协商到 gzip 时解压——见 provider.readBodyPlain；
        // 此前 `response.reader()` 交出压缩字节，正文解析不了）。
        return provider.readBodyPlain(self.allocator, &response, .limited(1024 * 1024)) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            return e;
        };
    }

    fn parseResponse(self: *Self, body: []const u8, cap: u32) !provider.CompleteResponse {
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

        const choices = parsed.object.get("choices") orelse return provider.ProviderError.InvalidRequest;
        if (choices != .array or choices.array.items.len == 0) return provider.ProviderError.InvalidRequest;

        const choice = choices.array.items[0];
        if (choice != .object) return provider.ProviderError.InvalidRequest;
        const message_obj = choice.object.get("message") orelse return provider.ProviderError.InvalidRequest;
        if (message_obj != .object) return provider.ProviderError.InvalidRequest;
        const finish_reason = choice.object.get("finish_reason");

        var content_blocks: std.ArrayList(provider.ContentBlock) = .empty;
        // Tool-only responses carry content: null or omit it entirely.
        if (message_obj.object.get("content")) |content| {
            if (content == .string and content.string.len > 0) {
                try content_blocks.append(self.allocator, .{ .text = content.string });
            }
        }

        // 参数被截断的调用不进响应；有被截断的，这一份里的调用全部不发
        // （流式路径的 finalize 同一规则）。malformed（2026-12-20）：解析
        // 失败但**没有截断证据**——不执行、整份同样作废，但不冒充截断。
        var truncated_calls: u32 = 0;
        var malformed_calls: u32 = 0;
        // 截断证据：finish_reason=length，或输出 token 顶到上限（cap>0 时；
        // 有的网关在长度上限处报 end_turn）。二者皆无时的解析失败是模型
        // 发了完整但非严格 JSON（尾逗号、未转义控制字符），重发救不了。
        const truncation_evident = blk: {
            if (finish_reason) |fr| {
                if (fr == .string and std.mem.eql(u8, fr.string, "length")) break :blk true;
            }
            if (cap > 0) {
                if (parsed.object.get("usage")) |u| {
                    if (u == .object) {
                        if (u.object.get("completion_tokens")) |ct| {
                            if (ct == .integer and provider.clampTokens(ct.integer) >= cap) break :blk true;
                        }
                    }
                }
            }
            break :blk false;
        };
        if (message_obj.object.get("tool_calls")) |tool_calls| {
            if (tool_calls == .array) {
                for (tool_calls.array.items, 0..) |tc, tc_i| {
                    if (tc != .object) continue;
                    const func = tc.object.get("function") orelse continue;
                    if (func != .object) continue;
                    const name = func.object.get("name") orelse continue;
                    if (name != .string or name.string.len == 0) continue;
                    // Some gateways omit the id — synthesize a stable one so
                    // the tool result round-trip stays keyed.
                    const id: []const u8 = blk: {
                        const idv = tc.object.get("id") orelse
                            break :blk try arena.allocator().print("call_{d}", .{tc_i});
                        if (idv != .string or idv.string.len == 0)
                            break :blk try arena.allocator().print("call_{d}", .{tc_i});
                        break :blk idv.string;
                    };
                    const input: std.json.Value = blk: {
                        const args = func.object.get("arguments") orelse
                            break :blk std.json.Value{ .object = .empty };
                        switch (args) {
                            .string => |s| switch (provider.parseToolArgumentsEx(arena.allocator(), s, truncation_evident)) {
                                .ok => |v| break :blk v,
                                .truncated => {
                                    truncated_calls += 1;
                                    continue;
                                },
                                .malformed => {
                                    malformed_calls += 1;
                                    continue;
                                },
                            },
                            .object => break :blk args,
                            else => break :blk std.json.Value{ .object = .empty },
                        }
                    };

                    try content_blocks.append(self.allocator, .{
                        .tool_use = .{
                            .id = id,
                            .name = name.string,
                            .input = input,
                        },
                    });
                }
            }
        }

        const stop_reason: provider.CompleteResponse.StopReason = blk: {
            if (truncated_calls > 0) break :blk .max_tokens;
            if (finish_reason) |fr| {
                if (fr == .string) {
                    if (std.mem.eql(u8, fr.string, "stop")) break :blk .end_turn;
                    if (std.mem.eql(u8, fr.string, "length")) break :blk .max_tokens;
                    if (std.mem.eql(u8, fr.string, "tool_calls")) break :blk .tool_use;
                }
            }
            break :blk .end_turn;
        };
        if (truncated_calls > 0 or malformed_calls > 0) {
            // 一个都不执行：把这一份里完整的调用也摘掉。
            var k: usize = 0;
            while (k < content_blocks.items.len) {
                if (content_blocks.items[k] == .tool_use) {
                    _ = content_blocks.orderedRemove(k);
                    continue;
                }
                k += 1;
            }
        }

        const usage_obj = parsed.object.get("usage");
        const usage: provider.Usage = if (usage_obj) |u| blk: {
            // Malformed/absent usage fields must not take the whole parse
            // down — some gateways emit "usage":null on error paths.
            if (u != .object) break :blk .{ .input_tokens = 0, .output_tokens = 0 };
            const pt = u.object.get("prompt_tokens");
            const ct = u.object.get("completion_tokens");
            if (pt == null or pt.? != .integer or ct == null or ct.? != .integer)
                break :blk .{ .input_tokens = 0, .output_tokens = 0 };
            break :blk .{
                .input_tokens = provider.clampTokens(pt.?.integer),
                .output_tokens = provider.clampTokens(ct.?.integer),
                .cached_tokens = cachedOf(u),
                .reasoning_tokens = reasoningTokensOf(u),
            };
        } else .{ .input_tokens = 0, .output_tokens = 0 };

        return .{
            .content = try content_blocks.toOwnedSlice(self.allocator),
            .usage = usage,
            .stop_reason = stop_reason,
            .dom_arena = arena,
            .truncated_calls = truncated_calls,
            .malformed_calls = malformed_calls,
        };
    }

    /// prompt_tokens_details.cached_tokens（M3.1 观测）。缺失/畸形一律 0。
    fn cachedOf(u: std.json.Value) u32 {
        const d = u.object.get("prompt_tokens_details") orelse return 0;
        if (d != .object) return 0;
        const c = d.object.get("cached_tokens") orelse return 0;
        if (c != .integer or c.integer < 0) return 0;
        return @intCast(c.integer);
    }

    /// completion_tokens_details.reasoning_tokens（2026-12-06）：本轮思考
    /// 掉的输出 token，含在 completion_tokens 里。缺失/畸形一律 0。
    fn reasoningTokensOf(u: std.json.Value) u32 {
        const d = u.object.get("completion_tokens_details") orelse return 0;
        if (d != .object) return 0;
        const c = d.object.get("reasoning_tokens") orelse return 0;
        if (c != .integer or c.integer < 0) return 0;
        return @intCast(c.integer);
    }

    /// Accumulates streamed tool_calls fragments (the name arrives in the
    /// first chunk; the arguments JSON string arrives split across many
    /// chunks keyed by the "index" field) and emits one `.tool_call` event
    /// per completed call, in index order, at finish_reason/"[DONE]".
    const OpenAIStreamState = struct {
        allocator: std.mem.Allocator,
        /// Owns id/name strings and input DOMs referenced by emitted
        /// tool_call events. Delta strings point into the per-chunk DOM
        /// (freed when feed returns). Callback-scoped validity either way —
        /// see the provider.StreamEvent ownership contract.
        arena: std.heap.ArenaAllocator,
        calls: std.ArrayList(?*ToolCallAcc) = .empty,
        usage: ?provider.Usage = null,
        /// Wire finish_reason, mapped. `"length"` used to be dropped on the
        /// floor here — a reasoning model that spent the whole output budget
        /// thinking then looked like a clean `end_turn` to the REPL.
        stop_reason: ?provider.CompleteResponse.StopReason = null,
        finalized: bool = false,
        /// 参数被截断、因此没发出的调用个数（见 finalize）。
        truncated: u32 = 0,
        /// 解析失败但无截断证据的调用个数（2026-12-20，见
        /// provider.parseToolArgumentsEx）。
        malformed: u32 = 0,

        const ToolCallAcc = struct {
            id: std.ArrayList(u8) = .empty,
            name: std.ArrayList(u8) = .empty,
            arguments: std.ArrayList(u8) = .empty,
        };

        fn init(allocator: std.mem.Allocator) OpenAIStreamState {
            return .{
                .allocator = allocator,
                .arena = std.heap.ArenaAllocator.init(allocator),
                .calls = .empty,
            };
        }

        fn deinit(self: *OpenAIStreamState) void {
            for (self.calls.items) |maybe| {
                if (maybe) |acc| {
                    acc.id.deinit(self.allocator);
                    acc.name.deinit(self.allocator);
                    acc.arguments.deinit(self.allocator);
                    self.allocator.destroy(acc);
                }
            }
            self.calls.deinit(self.allocator);
            self.arena.deinit();
        }

        fn accFor(self: *OpenAIStreamState, idx: usize) !*ToolCallAcc {
            while (self.calls.items.len <= idx) try self.calls.append(self.allocator, null);
            if (self.calls.items[idx]) |acc| return acc;
            const acc = try self.allocator.create(ToolCallAcc);
            acc.* = .{};
            self.calls.items[idx] = acc;
            return acc;
        }

        /// Process one SSE data payload (a chat.completion.chunk object).
        /// Emits content/thinking deltas live; buffers tool_call fragments.
        fn feed(self: *OpenAIStreamState, data: []const u8, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!void {
            // Per-payload arena replaces the old smp_allocator leaky parse:
            // the DOM dies with the chunk; emitted strings are arena-duped.
            var line_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer line_arena.deinit();
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), data, .{}) catch return;
            if (parsed != .object) return;

            // In-band error payload (HTTP 200, then {"error":{...}} mid-
            // stream): without this the chunk is dropped, the stream ends
            // at EOF, and the truncated response completes "successfully".
            if (parsed.object.get("error") != null) {
                provider.noteInBandError("openai", parsed);
                try cb(ctx, .{ .error_occurred = provider.ProviderError.ServerError });
                return;
            }

            // The final chunk (stream_options.include_usage) carries
            // top-level usage with empty/absent choices — capture it.
            if (parsed.object.get("usage")) |u| {
                if (u == .object) {
                    const pt = u.object.get("prompt_tokens");
                    const ct = u.object.get("completion_tokens");
                    if (pt != null and pt.? == .integer and ct != null and ct.? == .integer) {
                        self.usage = .{
                            .input_tokens = provider.clampTokens(pt.?.integer),
                            .output_tokens = provider.clampTokens(ct.?.integer),
                            .cached_tokens = cachedOf(u),
                            .reasoning_tokens = reasoningTokensOf(u),
                        };
                    }
                }
            }

            const choices = parsed.object.get("choices") orelse return;
            if (choices != .array or choices.array.items.len == 0) return;
            const choice = choices.array.items[0];
            if (choice != .object) return;

            if (choice.object.get("delta")) |delta| {
                if (delta == .object) {
                    if (delta.object.get("content")) |c| {
                        if (c == .string and c.string.len > 0) {
                            try cb(ctx, .{ .content_delta = c.string });
                        }
                    }
                    // GLM-style reasoning models stream reasoning separately.
                    if (delta.object.get("reasoning_content")) |c| {
                        if (c == .string and c.string.len > 0) {
                            try cb(ctx, .{ .thinking_delta = c.string });
                        }
                    }
                    if (delta.object.get("tool_calls")) |tcs| {
                        if (tcs == .array) {
                            for (tcs.array.items) |tc| {
                                try self.feedToolCall(tc);
                            }
                        }
                    }
                }
            }

            if (choice.object.get("finish_reason")) |fr| {
                if (fr == .string) {
                    if (std.mem.eql(u8, fr.string, "tool_calls")) {
                        self.stop_reason = .tool_use;
                        try self.finalize(ctx, cb);
                    } else if (std.mem.eql(u8, fr.string, "length")) {
                        self.stop_reason = .max_tokens;
                    } else if (std.mem.eql(u8, fr.string, "stop")) {
                        self.stop_reason = .end_turn;
                    }
                }
            }
        }

        fn feedToolCall(self: *OpenAIStreamState, tc: std.json.Value) !void {
            if (tc != .object) return;
            const idx: usize = blk: {
                const iv = tc.object.get("index") orelse break :blk 0;
                if (iv == .integer and iv.integer >= 0) break :blk @intCast(iv.integer);
                break :blk 0;
            };
            const acc = try self.accFor(idx);
            // The id only arrives on the first fragment per index; overwrite
            // rather than concatenate.
            if (tc.object.get("id")) |idv| {
                if (idv == .string and idv.string.len > 0) {
                    acc.id.clearRetainingCapacity();
                    try acc.id.appendSlice(self.allocator, idv.string);
                }
            }
            if (tc.object.get("function")) |f| {
                if (f == .object) {
                    if (f.object.get("name")) |nv| {
                        if (nv == .string and nv.string.len > 0) {
                            // 规范只首个分片带 name（可切分，续片按追加）；
                            // 但有兼容网关每个 delta 都重发**完整** name——
                            // 追加会拼成 "FileReadFileRead" 查不到工具。累计
                            // 内容是新值的前缀 = 新值是含它全量的重发 → 覆写
                            //（2026-12-20；真续片不可能以已累计内容开头）。
                            if (acc.name.items.len > 0 and std.mem.startsWith(u8, nv.string, acc.name.items)) {
                                acc.name.clearRetainingCapacity();
                            }
                            try acc.name.appendSlice(self.allocator, nv.string);
                        }
                    }
                    if (f.object.get("arguments")) |av| {
                        if (av == .string and av.string.len > 0) try acc.arguments.appendSlice(self.allocator, av.string);
                    }
                }
            }
        }

        /// Emit one .tool_call event per accumulated call (index order).
        /// Idempotent: finish_reason and "[DONE]" can both fire it.
        ///
        /// 参数解析不出的调用**不发**（2026-12-15，见 provider.parseToolArguments）：
        /// 它是被输出上限截断的。只要有一个被截断，这一份响应里的调用一个都
        /// 不发——执行一半再让模型重来，不如整体按预算耗尽重发；stop_reason
        /// 改记 max_tokens，REPL / 子代理的预算恢复梯子据此接管。
        fn finalize(self: *OpenAIStreamState, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!void {
            if (self.finalized) return;
            self.finalized = true;
            const a = self.arena.allocator();
            for (self.calls.items) |maybe| {
                const acc = maybe orelse continue;
                if (acc.name.items.len == 0) continue;
                // 截断证据 = finish_reason 已映射成 max_tokens（usage 块在
                // 更晚的终块才到，finalize 时拿不到，不用作证据）。
                switch (provider.parseToolArgumentsEx(a, acc.arguments.items, self.stop_reason == .max_tokens)) {
                    .ok => {},
                    .truncated => self.truncated += 1,
                    .malformed => self.malformed += 1,
                }
            }
            if (self.truncated > 0) {
                self.stop_reason = .max_tokens;
                return;
            }
            if (self.malformed > 0) {
                // 同样整份不发（与 truncated 一致），但不冒充预算耗尽：
                // stop_reason 保持网关原判，REPL 不进恢复梯子、只提示。
                return;
            }
            for (self.calls.items, 0..) |maybe, i| {
                const acc = maybe orelse continue;
                if (acc.name.items.len == 0) continue;
                const id = if (acc.id.items.len > 0)
                    try a.dupe(u8, acc.id.items)
                else
                    try a.print("call_{d}", .{i});
                const input = provider.parseToolArguments(a, acc.arguments.items).ok;
                try cb(ctx, .{ .tool_call = .{
                    .id = id,
                    .name = try a.dupe(u8, acc.name.items),
                    .input = input,
                } });
            }
        }
    };
};

test "OpenAI provider creation" {
    const config = OpenAIConfig{
        .api_key = "test-key",
        .model = "gpt-4o",
    };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const prov = p.toProvider();
    try std.testing.expect(prov.supportsStreaming());
    try std.testing.expect(prov.supportsToolUse());
}

test "OpenAI buildRequestBody sends tool declarations" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "Hello" }}, .timestamp = 0 },
    };
    const tools = [_]provider.ToolSpec{
        .{ .name = "FileRead", .description = "Read a file", .input_schema = "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}" },
    };
    const body = try p.buildRequestBody(&msgs, .{ .tools = &tools }, false);
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"FileRead\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"parameters\":{\"type\":\"object\"") != null);
}

test "OpenAI buildRequestBody flattens tool_use and tool_result to wire format" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    var input_obj: std.json.ObjectMap = .empty;
    defer input_obj.deinit(std.testing.allocator);
    try input_obj.put(std.testing.allocator, "command", .{ .string = "ls" });

    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "run ls" }}, .timestamp = 0 },
        .{
            .role = .assistant,
            .content = &.{
                .{ .text = "I will run that." },
                .{ .tool_use = .{ .id = "call_1", .name = "Bash", .input = .{ .object = input_obj } } },
            },
            .timestamp = 0,
        },
        .{
            .role = .user,
            .content = &.{.{ .tool_result = .{ .tool_use_id = "call_1", .content = "file_a\nfile_b" } }},
            .timestamp = 0,
        },
    };
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);

    // tool_use must appear as assistant tool_calls, not content items
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"Bash\",\"arguments\":\"{\\\"command\\\":\\\"ls\\\"}\"}}") != null);
    // tool_result must be its own {"role":"tool"} message
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_call_id\":\"call_1\",\"content\":\"file_a\\nfile_b\"}") != null);
}

/// Test callback that dupes everything so strings outlive provider arenas.
const TestSink = struct {
    alloc: std.mem.Allocator,
    deltas: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(provider.ToolUseBlock) = .empty,
    done_usage: ?provider.Usage = null,
    done_stop: ?provider.CompleteResponse.StopReason = null,

    fn cb(ctx_opaque: ?*anyopaque, event: provider.StreamEvent) anyerror!void {
        const self: *TestSink = @ptrCast(@alignCast(ctx_opaque.?));
        switch (event) {
            .content_delta => |d| try self.deltas.appendSlice(self.alloc, d),
            .tool_call => |tu| try self.calls.append(self.alloc, .{
                .id = try self.alloc.dupe(u8, tu.id),
                .name = try self.alloc.dupe(u8, tu.name),
                .input = tu.input,
            }),
            .done => |u| {
                if (u.usage) |usage| self.done_usage = usage;
                if (u.stop_reason) |sr| self.done_stop = sr;
            },
            else => {},
        }
    }

    fn deinit(self: *TestSink) void {
        self.deltas.deinit(self.alloc);
        for (self.calls.items) |*tu| {
            self.alloc.free(tu.id);
            self.alloc.free(tu.name);
        }
        self.calls.deinit(self.alloc);
    }
};

test "OpenAI stream state accumulates chunked tool arguments" {
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();

    try state.feed(
        \\{"choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_abc","type":"function","function":{"name":"FileRead","arguments":""}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"pa"}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"th\":\"/tmp/a\"}"}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink), TestSink.cb);

    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    const tc = sink.calls.items[0];
    try std.testing.expectEqualStrings("call_abc", tc.id);
    try std.testing.expectEqualStrings("FileRead", tc.name);
    const path = registry_like_path(tc.input);
    try std.testing.expectEqualStrings("/tmp/a", path);
}

test "OpenAI stream state synthesizes missing id and captures usage" {
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();

    // Gateway fragments with no id at all.
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"function":{"name":"Grep","arguments":"{\"pattern\":\"x\"}"}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    // Final usage chunk (stream_options.include_usage) has empty choices.
    try state.feed(
        \\{"choices":[],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}
    , @ptrCast(&sink), TestSink.cb);
    try state.finalize(@ptrCast(&sink), TestSink.cb);

    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    const tc = sink.calls.items[0];
    try std.testing.expectEqualStrings("call_1", tc.id);
    try std.testing.expectEqualStrings("Grep", tc.name);
    try std.testing.expect(state.usage != null);
    try std.testing.expectEqual(@as(u32, 11), state.usage.?.input_tokens);
    try std.testing.expectEqual(@as(u32, 7), state.usage.?.output_tokens);
}

test "OpenAI stream state maps finish_reason to stop_reason" {
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();

    // "length" — the reasoning-burn truncation that used to vanish.
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"reasoning_content":"deep thought"},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.max_tokens, state.stop_reason.?);

    var state2 = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state2.deinit();
    try state2.feed(
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, state2.stop_reason.?);
}

test "OpenAI stream state emits content deltas live" {
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();

    try state.feed(
        \\{"choices":[{"index":0,"delta":{"content":"Hel"},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"content":"lo"},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}
    , @ptrCast(&sink), TestSink.cb);

    try std.testing.expectEqualStrings("Hello", sink.deltas.items);
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
}

/// Minimal accessor for tests: input.path as a string (arena-backed, valid
/// until the owning state is deinited).
fn registry_like_path(input: std.json.Value) []const u8 {
    if (input != .object) return "";
    const p = input.object.get("path") orelse return "";
    return if (p == .string) p.string else "";
}

test "OpenAI parseResponse extracts content and usage" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const body =
        \\{"id":"chatcmpl-123","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"Hi there!"},"finish_reason":"stop"}],"usage":{"prompt_tokens":8,"completion_tokens":3,"total_tokens":11}}
    ;
    const resp = try p.parseResponse(body, 0);
    defer resp.free(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), resp.content.len);
    try std.testing.expectEqualStrings("Hi there!", resp.content[0].text);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, resp.stop_reason);
    try std.testing.expectEqual(@as(u32, 8), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), resp.usage.output_tokens);
}

test "OpenAI buildRequestBody includes stop sequences" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{
            .role = .user,
            .content = &.{.{ .text = "Hello" }},
            .timestamp = 0,
        },
    };
    const stops = [_][]const u8{ "stop1", "stop2" };
    const body = try p.buildRequestBody(&msgs, .{ .max_tokens = 100, .temperature = 0.5, .stop_sequences = &stops }, false);
    defer std.testing.allocator.free(body);

    try std.testing.expect(std.mem.indexOf(u8, body, "\"stop\":[\"stop1\",\"stop2\"]") != null);
}

test "OpenAI buildRequestBody sends reasoning_effort only when set, and stops after a rejection" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "Hello" }}, .timestamp = 0 },
    };
    resetEffortRejected();
    defer resetEffortRejected();

    // 未设置：请求体与改动前逐字节一致（没有 reasoning_effort 字段）。
    const plain = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "reasoning_effort") == null);

    // 设置了：low / high / max 原样上送。
    const low = try p.buildRequestBody(&msgs, .{ .reasoning_effort = .low }, false);
    defer std.testing.allocator.free(low);
    try std.testing.expect(std.mem.indexOf(u8, low, ",\"reasoning_effort\":\"low\"") != null);
    const max = try p.buildRequestBody(&msgs, .{ .reasoning_effort = .max }, false);
    defer std.testing.allocator.free(max);
    try std.testing.expect(std.mem.indexOf(u8, max, ",\"max_tokens\":4096,\"temperature\":0.70,\"reasoning_effort\":\"max\"") != null);

    // 网关拒绝（400 且错误体点名 reasoning_effort）→ 置位，此后即使带了也不发。
    provider.setErrorDetail("OpenAI stream: status=400 {{\"error\":{{\"message\":\"reasoning_effort must be one of low/high/max\"}}}}", .{});
    try std.testing.expect(!effortRejection(.{}, error.InvalidRequest)); // 本轮没带参数：不算
    try std.testing.expect(!effortRejection(.{ .reasoning_effort = .low }, error.RateLimit)); // 不是 400：不算
    provider.setErrorDetail("OpenAI stream: status=400 {{\"error\":{{\"message\":\"bad messages\"}}}}", .{});
    try std.testing.expect(!effortRejection(.{ .reasoning_effort = .low }, error.InvalidRequest)); // 400 但与 reasoning 无关
    // 2026-12-06 复查：模型名写错的 404 正文里也有 "reasoning"——它不是
    // "网关不支持该参数"，不能据此把参数停用一个会话。
    provider.setErrorDetail("OpenAI stream: status=404 {{\"error\":{{\"message\":\"The model 'glm-reasoning' does not exist\"}}}}", .{});
    try std.testing.expect(!effortRejection(.{ .reasoning_effort = .low }, error.InvalidRequest));
    provider.setErrorDetail("OpenAI stream: status=400 {{\"error\":{{\"message\":\"Invalid reasoning_effort\"}}}}", .{});
    try std.testing.expect(effortRejection(.{ .reasoning_effort = .low }, error.InvalidRequest));
    try std.testing.expect(effortRejected());
    provider.clearErrorDetail();
    const after = try p.buildRequestBody(&msgs, .{ .reasoning_effort = .low }, false);
    defer std.testing.allocator.free(after);
    try std.testing.expect(std.mem.indexOf(u8, after, "reasoning_effort") == null);
}

test "OpenAI usage carries reasoning_tokens on both the parse and the stream path" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    // 非流式：GLM-5.4 的 usage 形状（思考 318 token 含在 456 个输出里）。
    const body =
        \\{"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":15193,"completion_tokens":456,"prompt_tokens_details":{"cached_tokens":14656},"completion_tokens_details":{"reasoning_tokens":318}}}
    ;
    const resp = try p.parseResponse(body, 0);
    defer resp.free(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 318), resp.usage.reasoning_tokens);
    try std.testing.expectEqual(@as(u32, 14656), resp.usage.cached_tokens);

    // 网关不报 reasoning_tokens（或畸形）→ 0，不影响其余字段。
    const bare = try p.parseResponse(
        \\{"choices":[{"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":8,"completion_tokens":3,"completion_tokens_details":{"reasoning_tokens":"many"}}}
    , 0);
    defer bare.free(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), bare.usage.reasoning_tokens);
    try std.testing.expectEqual(@as(u32, 3), bare.usage.output_tokens);

    // 流式：最后一个 usage 块。
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();
    try state.feed(
        \\{"choices":[],"usage":{"prompt_tokens":11,"completion_tokens":7,"completion_tokens_details":{"reasoning_tokens":5}}}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(@as(u32, 5), state.usage.?.reasoning_tokens);
}

test "a tool call truncated by max_tokens is not emitted as an empty-args call (2026-12-15)" {
    // 思考型模型想掉大半预算后发一个大 FileWrite，JSON 截在半路。此前参数
    // 解析失败被悄悄换成 `{}` 照常发出：ziv 拿 `{}` 去执行 → 「缺 content 字段」
    // → 下一轮升档重写 → 再撞同一个上限。
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"role":"assistant","content":"写好了："},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_cut","type":"function","function":{"name":"FileWrite","arguments":"{\"path\":\"a.txt\",\"content\":\"xxxx"}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    // finish_reason 报的是 tool_calls（有的网关截断时也这么报）——以参数解
    // 析结果为准。
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"xxxx"}}]},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
    try std.testing.expectEqual(@as(u32, 1), state.truncated);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.max_tokens, state.stop_reason.?);
    try std.testing.expectEqualStrings("写好了：", sink.deltas.items); // 正文照常发出

    // 非流式：一份里一个完整调用 + 一个被截断的 → 一个都不进响应。
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    const resp = try p.parseResponse(
        \\{"choices":[{"message":{"role":"assistant","content":"partial text","tool_calls":[{"id":"a","function":{"name":"Grep","arguments":"{\"pattern\":\"x\"}"}},{"id":"b","function":{"name":"FileWrite","arguments":"{\"path\":\"a.txt\",\"con"}}]},"finish_reason":"length"}]}
    , 0);
    defer resp.free(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), resp.truncated_calls);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.max_tokens, resp.stop_reason);
    try std.testing.expectEqual(@as(usize, 1), resp.content.len);
    try std.testing.expect(resp.content[0] == .text);

    // 无参工具的合法空串仍按 `{}` 发出（不是截断）。
    var sink2: TestSink = .{ .alloc = std.testing.allocator };
    defer sink2.deinit();
    var state2 = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state2.deinit();
    try state2.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_ok","type":"function","function":{"name":"TaskList","arguments":""}}]},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink2), TestSink.cb);
    try std.testing.expectEqual(@as(usize, 1), sink2.calls.items.len);
    try std.testing.expectEqual(@as(u32, 0), state2.truncated);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.tool_use, state2.stop_reason.?);
}

test "a malformed-but-complete tool call is malformed, not truncated (2026-12-20)" {
    // 尾逗号 = 完整但非严格 JSON（SyntaxError，不是 UnexpectedEndOfInput），
    // finish_reason 也不是 length——升档加倍重发救不了它，只提示。
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_m","type":"function","function":{"name":"Grep","arguments":"{\"pattern\":\"x\",}"}}]},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(@as(usize, 0), sink.calls.items.len);
    try std.testing.expectEqual(@as(u32, 0), state.truncated);
    try std.testing.expectEqual(@as(u32, 1), state.malformed);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.tool_use, state.stop_reason.?); // 不冒充 max_tokens

    // 非流式同判。
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    const resp = try p.parseResponse(
        \\{"choices":[{"message":{"role":"assistant","content":"partial","tool_calls":[{"id":"a","function":{"name":"Grep","arguments":"{\"pattern\":\"x\",}"}}]},"finish_reason":"stop"}]}
    , 0);
    defer resp.free(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), resp.truncated_calls);
    try std.testing.expectEqual(@as(u32, 1), resp.malformed_calls);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, resp.stop_reason);

    // 有截断证据（finish_reason=length）时 SyntaxError 也按截断兜底。
    const resp2 = try p.parseResponse(
        \\{"choices":[{"message":{"role":"assistant","tool_calls":[{"id":"a","function":{"name":"Grep","arguments":"{\"pattern\":\"x\",}"}}]},"finish_reason":"length"}]}
    , 0);
    defer resp2.free(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 1), resp2.truncated_calls);
    try std.testing.expectEqual(@as(u32, 0), resp2.malformed_calls);
}

test "a gateway that resends the full tool name every delta does not double it (2026-12-20)" {
    // 规范形态：name 只来一次、分片续拼。
    var sink: TestSink = .{ .alloc = std.testing.allocator };
    defer sink.deinit();
    var state = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state.deinit();
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"File","arguments":""}}]},"finish_reason":null}]}
    , @ptrCast(&sink), TestSink.cb);
    try state.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"Read","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink), TestSink.cb);
    try std.testing.expectEqual(@as(usize, 1), sink.calls.items.len);
    try std.testing.expectEqualStrings("FileRead", sink.calls.items[0].name);

    // 重发形态：每个 delta 都带完整 name——不得拼成 FileReadFileRead。
    var sink2: TestSink = .{ .alloc = std.testing.allocator };
    defer sink2.deinit();
    var state2 = OpenAIProvider.OpenAIStreamState.init(std.testing.allocator);
    defer state2.deinit();
    try state2.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c2","type":"function","function":{"name":"FileRead","arguments":"{\"pa"}}]},"finish_reason":null}]}
    , @ptrCast(&sink2), TestSink.cb);
    try state2.feed(
        \\{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"name":"FileRead","arguments":"th\":\"a\"}"}}]},"finish_reason":"tool_calls"}]}
    , @ptrCast(&sink2), TestSink.cb);
    try std.testing.expectEqual(@as(usize, 1), sink2.calls.items.len);
    try std.testing.expectEqualStrings("FileRead", sink2.calls.items[0].name);
    try std.testing.expect(sink2.calls.items[0].input == .object);
    try std.testing.expectEqualStrings("a", sink2.calls.items[0].input.object.get("path").?.string);
}

test "OpenAI wire: a user message with an image becomes a content array of text + image_url (2026-12-16)" {
    const config = OpenAIConfig{ .api_key = "test-key" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OpenAIProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{ .{ .text = "what is this?" }, .{ .image = .{ .media_type = .png, .data = "abc", .width = 64, .height = 64, .source = "red.png" } } }, .timestamp = 0 },
        // 不带图的普通消息维持字符串 content（逐字节不变）。
        .{ .role = .assistant, .content = &.{.{ .text = "ok" }}, .timestamp = 0 },
    };
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{});
    const content = parsed.object.get("messages").?.array.items[0].object.get("content").?.array;
    try std.testing.expectEqualStrings("what is this?", content.items[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("image_url", content.items[1].object.get("type").?.string);
    try std.testing.expectEqualStrings("data:image/png;base64,YWJj", content.items[1].object.get("image_url").?.object.get("url").?.string);
    // 不带图的 assistant 消息维持字符串 content（逐字节不变）。
    try std.testing.expectEqualStrings("ok", parsed.object.get("messages").?.array.items[1].object.get("content").?.string);
    // 估算：64×64 → 下限 300 token。
    try std.testing.expectEqual(@as(u32, 300), (provider.ImageBlock{ .media_type = .png, .data = "", .width = 64, .height = 64 }).estimateTokens());
    try std.testing.expectEqual(@as(u32, 1_500), (provider.ImageBlock{ .media_type = .png, .data = "" }).estimateTokens());
}
