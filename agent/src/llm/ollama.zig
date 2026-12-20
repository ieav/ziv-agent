/// Ollama backend -- implements ProviderVTable for local Ollama models.
/// Uses Ollama's /api/chat endpoint (https://github.com/ollama/ollama).
/// Compatible with Zig 0.16 HTTP Client API.
const std = @import("std");
const llm_watchdog = @import("../util/llm_watchdog.zig");
const logger = @import("../util/log.zig");
const time_mod = @import("../util/time.zig");
const provider = @import("provider.zig");
const http_body = @import("../util/http_body.zig");
const message = @import("message.zig");

pub const OllamaConfig = struct {
    model: []const u8 = "llama3.2",
    base_url: []const u8 = "http://localhost:11434",
    keep_alive: []const u8 = "5m",
    /// 请求里带 `options.num_ctx`（2026-12-15）：Ollama 服务端按自己的默认值
    /// 开上下文（新版 4096、老版 2048），ziv 却按 8192 估——对话过了服务端的
    /// 上限，开头被悄悄截掉，ziv 这边还没到压缩线。带上它两端才一致。
    /// 0 = 不发（由 provider.effectiveContextWindow 算出有效窗口的调用方填）。
    num_ctx: u32 = 0,
};

/// Ollama 的工具调用没有 id，这里给它们编**进程内唯一**的 `ot_N`。
/// 此前每次响应从 0 重编：第二轮工具起 `tool_result` 的 tool_use_id 与第一轮
/// 重名，按 id 反查名字全张冠李戴（见 buildRequestBody 的 id_names）。
var tool_seq: std.atomic.Value(usize) = std.atomic.Value(usize).init(0);

/// 模型支不支持原生工具调用（Ollama 的 /api/show capabilities 里有没有 "tools"）。
pub const ToolsCapability = enum { unknown, yes, no };

/// 从 /api/show 的回复里读 capabilities。读不出（形状不对）→ null（调用方按"支持"处理，
/// 维持原行为）。
fn parseToolsCapability(show_body: []const u8) ?bool {
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), show_body, .{}) catch return null;
    if (parsed != .object) return null;
    const caps = parsed.object.get("capabilities") orelse return null;
    if (caps != .array) return null;
    for (caps.array.items) |c| {
        if (c == .string and std.mem.eql(u8, c.string, "tools")) return true;
    }
    return false;
}

pub const OllamaProvider = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    config: OllamaConfig,
    http_client: std.http.Client,
    /// 本模型的能力（首个请求前问一次 /api/show，之后缓存）。没工具能力的模型
    /// （codegeex4、gemma2…）带上 tools 会被服务端 400 拒掉——此前这类模型在 ziv 里
    /// 完全用不了。测试可直接预置。
    tools_capability: ToolsCapability = .unknown,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: OllamaConfig) Self {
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
                .count_tokens_fn = null,
                .supports_tool_use_fn = supportsToolUse,
                .supports_streaming_fn = supportsStreaming,
                .deinit_fn = deinitVTable,
            },
        };
    }

    // -- VTable implementations --

    fn complete(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions) anyerror!provider.CompleteResponse {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, false);
        defer self.allocator.free(body);

        const response_body = try self.sendRequest("/api/chat", body, opts.cancel_flag);
        defer self.allocator.free(response_body);

        return self.parseChatResponse(response_body);
    }

    fn stream(ptr: *anyopaque, messages: []const provider.Message, opts: provider.CompleteOptions, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!void {
        const self: *Self = @ptrCast(@alignCast(ptr));
        const body = try self.buildRequestBody(messages, opts, true);
        defer self.allocator.free(body);
        // Transport-failure forensics — see the twin comment in openai.zig.
        const stream_t0 = time_mod.nowMillis();

        const uri_str = try self.allocator.print("{s}/api/chat", .{self.config.base_url});
        defer self.allocator.free(uri_str);
        const uri = try std.Uri.parse(uri_str);

        // Ollama is local -- no auth headers needed
        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // Armed with the cancel flag (2026-12-06): this backend publishes
        // no cancel fd, so the watchdog's cooperative cancel is the ONLY
        // way an Esc reaches a blocked stream read here.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armOllama(&req, &kill_reason, body.len, opts.cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            provider.setErrorDetailIfEmpty("ollama: request failed: {s}", .{@errorName(e)});
            return e;
        };
        // Headers arrived — alive; lift the TTFT sub-deadline so a local
        // model that takes >30s to first token is not killed mid-startup.
        wd.firstByte();

        if (response.head.status.class() != .success) {
            return provider.failRequest(self.allocator, "Ollama stream", &response);
        }

        // Ollama streaming: each line is a JSON object (line-delimited, not SSE)
        // Read chunks and parse line by line incrementally
        var received_bytes: u64 = 0;
        // 按协商到的编码解压（TODO P51 续）：客户端默认声明接受 gzip，会给
        // 流式响应加压缩的网关此前交出的是压缩字节——SSE 一条都解析不出来。
        var stream_decoder = http_body.Decoder.init(self.allocator, response.head.content_encoding) catch |e| {
            provider.setErrorDetailIfEmpty("ollama stream: response content-encoding not decodable ({s})", .{@errorName(e)});
            return e;
        };
        defer stream_decoder.deinit();
        const resp_reader = stream_decoder.reader(&response);
        var chunk_buf: [4096]u8 = undefined;

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.allocator);
        var total_usage: ?provider.Usage = null;
        var total_stop: ?provider.CompleteResponse.StopReason = null;
        var total_truncated: u32 = 0;
        var read_err: ?anyerror = null;
        // HTTP 200 + 零 NDJSON 行 = 网关丢弃（2026-12-20；openai/claude 同判）：
        // 干净 EOF 不当成功收尾，报 NetworkTimeout 进自动重试梯子。
        var saw_stream_data = false;

        while (true) {
            // Bumped per chunk: pushes the watchdog's idle deadline forward
            // so a long live stream is never killed on total age (see
            // llm_watchdog's 2026-11-05 note).
            wd.firstByte();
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

            for (chunk_buf[0..n]) |byte| {
                if (byte == '\n') {
                    if (line_buf.items.len > 0) {
                        saw_stream_data = true;
                        const res = try self.handleStreamLine(line_buf.items, ctx, cb);
                        if (res.usage) |u| total_usage = u;
                        if (res.stop_reason) |sr| total_stop = sr;
                        if (res.truncated > 0) {
                            total_truncated += res.truncated;
                            total_stop = .max_tokens;
                        }
                        if (res.finished) {
                            try cb(ctx, .{ .done = .{ .usage = total_usage, .stop_reason = total_stop, .truncated_calls = total_truncated } });
                            return;
                        }
                        line_buf.shrinkRetainingCapacity(0);
                    }
                } else {
                    try line_buf.append(self.allocator, byte);
                }
            }
        }

        // User cancel first (cause-ordered, see openai.zig 2026-12-06): the
        // watchdog kills the socket when the flag is set, so a read that
        // ends right after it is an interrupt however it ended.
        if (provider.cancelRequested(opts.cancel_flag)) return error.EscCancelled;
        // Handle remaining partial line
        if (line_buf.items.len > 0) {
            saw_stream_data = true;
            const res = try self.handleStreamLine(line_buf.items, ctx, cb);
            if (res.usage) |u| total_usage = u;
            if (res.stop_reason) |sr| total_stop = sr;
            if (res.truncated > 0) {
                total_truncated += res.truncated;
                total_stop = .max_tokens;
            }
        }

        if (read_err) |e| {
            const elapsed = @as(f64, @floatFromInt(time_mod.nowMillis() - stream_t0)) / 1000.0;
            // A kill by OUR idle watchdog (stream went silent) is
            // attributed to ziv, not the gateway — see openai.zig's
            // 2026-11-05 note.
            if (wd.idleKilled()) {
                provider.setErrorDetailIfEmpty("ollama stream: killed by ziv idle watchdog — stream went silent past the deadline (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @backingInt(response.head.status), received_bytes, elapsed, self.config.model });
            } else {
                provider.setErrorDetailIfEmpty("ollama stream: transport error: {s} (HTTP {d}, received {d} bytes over {d:.1}s, model {s})", .{ @errorName(e), @backingInt(response.head.status), received_bytes, elapsed, self.config.model });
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
            provider.setErrorDetailIfEmpty("ollama stream: HTTP 200 with no stream data — gateway dropped the request ({d:.1}s, received {d} bytes, model {s})", .{ elapsed, received_bytes, self.config.model });
            logger.err("{s}", .{provider.lastErrorDetail()});
            try cb(ctx, .{ .error_occurred = provider.ProviderError.NetworkTimeout });
            return;
        }
        try cb(ctx, .{ .done = .{ .usage = total_usage, .stop_reason = total_stop, .truncated_calls = total_truncated } });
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

    // -- Internal helpers --

    /// 模型支不支持原生工具调用。首次调用问一次 /api/show（本地毫秒级），之后缓存；
    /// 问不到（旧版服务端 / 网络错）按支持处理——与此前行为一致，最坏也就是 400。
    fn modelSupportsTools(self: *Self) bool {
        switch (self.tools_capability) {
            .yes => return true,
            .no => return false,
            .unknown => {},
        }
        var buf: [512]u8 = undefined;
        const body = std.mem.print(&buf, "{{\"model\":\"{s}\"}}", .{self.config.model}) catch return true;
        const show = self.sendRequest("/api/show", body, null) catch return true;
        defer self.allocator.free(show);
        if (parseToolsCapability(show)) |cap| {
            self.tools_capability = if (cap) .yes else .no;
            logger.info("ollama: model {s} native tools: {s}", .{ self.config.model, if (cap) "yes" else "no (tools omitted from requests)" });
        }
        return switch (self.tools_capability) {
            .no => false,
            else => true,
        };
    }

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

        // Ollama wire format: assistant tool_use blocks ride on the message
        // as "tool_calls"; tool results are separate {"role":"tool"} messages
        // that name the tool via "tool_name" (Ollama has no call-id
        // round-trip), so remember id→name pairs seen earlier.
        var id_names = std.ArrayList(IdName).empty;
        defer id_names.deinit(self.allocator);

        var msg_first = true;
        for (messages) |msg| {
            // 1. Tool results first, each as its own message.
            for (msg.content) |block| {
                if (block != .tool_result) continue;
                if (!msg_first) try writer.writeAll(",");
                msg_first = false;
                try writer.writeAll("{\"role\":\"tool\",\"tool_name\":");
                try message.writeJsonString(writer, lookupToolName(id_names.items, block.tool_result.tool_use_id));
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
                    // F5（2026-11-15）：同 openai.zig——历史 thinking 不回传。
                    .thinking => {},
                    .tool_use => |tu| {
                        has_tool_use = true;
                        try id_names.append(self.allocator, .{ .id = tu.id, .name = tu.name });
                    },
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
            try writer.writeAll(",\"content\":");
            try message.writeJsonString(writer, content_buf.items);
            if (has_tool_use) {
                try writer.writeAll(",\"tool_calls\":[");
                var tc_first = true;
                for (msg.content) |block| {
                    if (block != .tool_use) continue;
                    if (!tc_first) try writer.writeAll(",");
                    tc_first = false;
                    try writer.writeAll("{\"function\":{\"name\":");
                    try message.writeJsonString(writer, block.tool_use.name);
                    // Ollama takes arguments as a JSON object, not a string.
                    try writer.writeAll(",\"arguments\":");
                    try std.json.Stringify.value(block.tool_use.input, .{}, writer);
                    try writer.writeAll("}}");
                }
                try writer.writeAll("]");
            }
            // 图片（Ollama 的视觉模型）：消息级 images 数组，标准 base64。
            if (n_images > 0) {
                try writer.writeAll(",\"images\":[");
                var img_first = true;
                for (msg.content) |block| {
                    if (block != .image) continue;
                    if (!img_first) try writer.writeAll(",");
                    img_first = false;
                    try writer.writeAll("\"");
                    try provider.writeBase64(writer, self.allocator, block.image.data);
                    try writer.writeAll("\"");
                }
                try writer.writeAll("]");
            }
            try writer.writeAll("}");
        }
        try writer.writeAll("]");

        // Tool declarations (OpenAI-style function objects, Ollama ≥ 0.3).
        // 模型没有工具能力就不带（2026-12-16）：带了服务端 400，整个后端用不了。
        if (opts.tools) |tools| {
            if (self.modelSupportsTools()) {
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
        }

        try writer.writeAll(",\"options\":{\"num_predict\":");
        try writer.print("{d}", .{opts.max_tokens});
        if (self.config.num_ctx > 0) {
            try writer.writeAll(",\"num_ctx\":");
            try writer.print("{d}", .{self.config.num_ctx});
        }
        try writer.writeAll(",\"temperature\":");
        try writer.print("{d:.2}", .{opts.temperature});
        try writer.writeAll("}");

        // stream 必须显式写（2026-12-15 真服务器实测）：Ollama /api/chat 的 stream
        // **默认 true**——非流式 complete() 此前省略这个字段，拿到的是 NDJSON 分片，
        // 整份当 JSON 解析失败 → InvalidRequest。子代理 / -p / 记忆提取 / 分类器走的
        // 都是非流式路径，Ollama 后端下从未通过。
        try writer.writeAll(if (do_stream) ",\"stream\":true" else ",\"stream\":false");

        try writer.writeAll("}");

        buf = aw.toArrayList();
        return buf.toOwnedSlice(self.allocator);
    }

    fn sendRequest(self: *Self, path: []const u8, body: []const u8, cancel_flag: ?*const std.atomic.Value(bool)) ![]u8 {
        const url = try self.allocator.print("{s}{s}", .{ self.config.base_url, path });
        defer self.allocator.free(url);
        const uri = try std.Uri.parse(url);

        // Ollama is local -- no auth headers needed
        const extra_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = "application/json" },
        };

        var req = try self.http_client.request(.POST, uri, .{
            .extra_headers = &extra_headers,
        });
        defer req.deinit();
        // Stall watchdog: the gateway sometimes never answers — without
        // this the caller blocks in recvmsg forever (see llm_watchdog).
        // cancel_flag rides along (subagent dispatches) — see openai.zig.
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.armOllama(&req, &kill_reason, body.len, cancel_flag);
        defer wd.finish();

        try req.sendBodyComplete(@constCast(body));

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            provider.setErrorDetailIfEmpty("ollama: request failed: {s}", .{@errorName(e)});
            return e;
        };
        // Headers arrived — alive; lift the TTFT sub-deadline (same as the
        // stream path).
        wd.firstByte();

        if (response.head.status.class() != .success) {
            return provider.failRequest(self.allocator, "Ollama API", &response);
        }

        // 按协商编码解压（2026-12-15，与 openai / claude 同一处修）：前面挂了会
        // 压缩的代理时，非流式的 JSON 此前是压缩字节——解析静默失败。
        return provider.readBodyPlain(self.allocator, &response, .limited(1024 * 1024)) catch |e| {
            if (wd.cancelledKilled()) return error.EscCancelled;
            return e;
        };
    }

    fn parseChatResponse(self: *Self, body: []const u8) !provider.CompleteResponse {
        // Response-owned arena: free() releases the DOM (the old leaky parse
        // on the session allocator leaked the whole tree per complete()).
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), body, .{}) catch
            return provider.ProviderError.InvalidRequest;
        if (parsed != .object) return provider.ProviderError.InvalidRequest;

        var content_blocks: std.ArrayList(provider.ContentBlock) = .empty;
        errdefer content_blocks.deinit(self.allocator);
        var tool_count: usize = 0;
        // 参数被截断的调用不进响应；有被截断的，这一份里的调用全部不发
        // （与 openai.zig parseResponse 同一规则）。
        var truncated_calls: u32 = 0;

        if (parsed.object.get("message")) |msg| {
            if (msg == .object) {
                if (msg.object.get("content")) |content| {
                    if (content == .string and content.string.len > 0) {
                        try content_blocks.append(self.allocator, .{ .text = content.string });
                    }
                }

                if (msg.object.get("tool_calls")) |tool_calls| {
                    if (tool_calls == .array) {
                        for (tool_calls.array.items) |tc| {
                            const tu = parseToolCall(arena.allocator(), tc, &truncated_calls) orelse continue;
                            tool_count += 1;
                            try content_blocks.append(self.allocator, .{ .tool_use = tu });
                        }
                        if (truncated_calls > 0) {
                            var k: usize = 0;
                            while (k < content_blocks.items.len) {
                                if (content_blocks.items[k] == .tool_use) {
                                    _ = content_blocks.orderedRemove(k);
                                    continue;
                                }
                                k += 1;
                            }
                        }
                    }
                }
            }
        }

        var stop_reason: provider.CompleteResponse.StopReason =
            if (tool_count > 0) .tool_use else .end_turn;
        // done_reason（复审 N-f）：非流式回复此前一律报 end_turn——本地模型的
        // 输出被 num_predict 截断时调用方不知道。提取窗靠 stop_reason 打截断
        // 标记，这里不报，截断的窗就只能靠"没有 JSON"兜住。与流式路径
        // （handleStreamLine）走同一个映射；带工具调用时仍报 tool_use。
        if (truncated_calls > 0) {
            stop_reason = .max_tokens; // 调用没发出去：按预算耗尽，让调用方的恢复梯子接管
        } else if (tool_count == 0) {
            if (stopReasonFromDoneReason(parsed.object.get("done_reason"))) |sr| stop_reason = sr;
        }

        const usage: provider.Usage = blk: {
            var input_tokens: u32 = 0;
            var output_tokens: u32 = 0;
            if (parsed.object.get("prompt_eval_count")) |pe| {
                if (pe == .integer) input_tokens = @intCast(@max(pe.integer, 0));
            }
            if (parsed.object.get("eval_count")) |ec| {
                if (ec == .integer) output_tokens = @intCast(@max(ec.integer, 0));
            }
            break :blk .{ .input_tokens = input_tokens, .output_tokens = output_tokens };
        };

        return .{
            .content = try content_blocks.toOwnedSlice(self.allocator),
            .usage = usage,
            .stop_reason = stop_reason,
            .dom_arena = arena,
            .truncated_calls = truncated_calls,
        };
    }

    /// ollama 的 done_reason → stop_reason（非流式 parseChatResponse 与流式
    /// handleStreamLine 共用这一份映射）。"length" = 输出被 num_predict 截断；
    /// 其它（stop / tool_call / load…）→ end_turn；字段缺失或不是字符串 → null
    /// （调用方保持默认；老版本 ollama 的非流式回复不带这个字段）。
    fn stopReasonFromDoneReason(v: ?std.json.Value) ?provider.CompleteResponse.StopReason {
        const dr = v orelse return null;
        if (dr != .string) return null;
        return if (std.mem.eql(u8, dr.string, "length")) .max_tokens else .end_turn;
    }

    const OllamaLineResult = struct {
        finished: bool = false,
        usage: ?provider.Usage = null,
        /// done_reason from the final line ("stop"/"length"), mapped for
        /// the REPL — a `length` cap must surface as max_tokens, not the
        /// consumer's end_turn default.
        stop_reason: ?provider.CompleteResponse.StopReason = null,
        /// 本行里参数被截断、因此没发出的工具调用个数（见 parseToolCall）。
        truncated: u32 = 0,
    };

    /// Process one line-delimited stream JSON object. Emits events through
    /// cb (the REPL callback consumes them synchronously); all referenced
    /// strings live in a per-line arena that dies on return.
    /// Parse one newline-delimited stream line and emit its events.
    /// Every emitted string — deltas AND tool_call id/name/input — points
    /// into the line arena below, so all payloads are callback-scoped only
    /// (unlike OpenAI/Claude, whose tool_call strings outlive the callback
    /// in a state arena; consumers must dupe synchronously either way — see
    /// the provider.StreamEvent ownership contract).
    fn handleStreamLine(self: *Self, line: []const u8, ctx: ?*anyopaque, cb: *const provider.StreamCallback) anyerror!OllamaLineResult {
        var line_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer line_arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, line_arena.allocator(), line, .{}) catch return .{};
        if (parsed != .object) return .{};

        // In-band error line (model load failure etc.): without this the
        // line is dropped and the truncated stream completes "normally".
        if (parsed.object.get("error") != null) {
            provider.noteInBandError("ollama", parsed);
            try cb(ctx, .{ .error_occurred = provider.ProviderError.ServerError });
            return .{ .finished = true };
        }

        var tools_here: usize = 0; // 本行发出了几个工具调用（done 行也带 tool_calls，见下）

        const msg = parsed.object.get("message") orelse return .{};
        if (msg != .object) return .{};
        if (msg.object.get("content")) |content| {
            if (content == .string and content.string.len > 0) {
                try cb(ctx, .{ .content_delta = content.string });
            }
        }
        if (msg.object.get("thinking")) |content| {
            if (content == .string and content.string.len > 0) {
                try cb(ctx, .{ .thinking_delta = content.string });
            }
        }
        // Ollama delivers tool_calls complete on a single line.
        if (msg.object.get("tool_calls")) |tool_calls| {
            if (tool_calls == .array) {
                // 两遍：先数有没有被截断的，有就一个都不发（与其它后端同一规则）。
                var truncated: u32 = 0;
                for (tool_calls.array.items) |tc| {
                    _ = parseToolCallInto(line_arena.allocator(), tc, &truncated, false);
                }
                if (truncated > 0) return .{ .truncated = truncated };
                for (tool_calls.array.items) |tc| {
                    const tu = parseToolCall(line_arena.allocator(), tc, &truncated) orelse continue;
                    try cb(ctx, .{ .tool_call = tu });
                    tools_here += 1;
                }
            }
        }
        // done 放在最后判（2026-12-15 真服务器实测，Ollama 0.40）：完整的 tool_calls
        // 是在**最后一行**和 done:true 一起到的（done_reason 还是 "stop"）。此前先判
        // done 就 return，这一行的 tool_calls 从来没被读过——模型明明发了调用，ziv
        // 报「只输出了思考过程、工具 0 个」。带了调用的 done 行按 tool_use 收尾。
        if (parsed.object.get("done")) |done| {
            if (done == .bool and done.bool) {
                var usage: ?provider.Usage = null;
                if (parsed.object.get("prompt_eval_count")) |pe| {
                    if (parsed.object.get("eval_count")) |ec| {
                        if (pe == .integer and ec == .integer) {
                            usage = .{
                                .input_tokens = @intCast(@max(pe.integer, 0)),
                                .output_tokens = @intCast(@max(ec.integer, 0)),
                            };
                        }
                    }
                }
                const sr: ?provider.CompleteResponse.StopReason = if (tools_here > 0) .tool_use else stopReasonFromDoneReason(parsed.object.get("done_reason"));
                return .{ .finished = true, .usage = usage, .stop_reason = sr };
            }
        }
        return .{};
    }

    const IdName = struct {
        id: []const u8,
        name: []const u8,
    };

    fn lookupToolName(pairs: []const IdName, id: []const u8) []const u8 {
        for (pairs) |p| {
            if (std.mem.eql(u8, p.id, id)) return p.name;
        }
        return "";
    }

    /// Parse one OpenAI-style tool_call entry into a ToolUseBlock. The id is
    /// synthesized from the process-wide counter (Ollama carries no call ids).
    /// `truncated`：参数非空却解析不出 JSON 时 +1 并返回 null（被输出上限
    /// 截断的调用不发出——见 provider.parseToolArguments）。
    fn parseToolCall(a: std.mem.Allocator, tc: std.json.Value, truncated: *u32) ?provider.ToolUseBlock {
        return parseToolCallInto(a, tc, truncated, true);
    }

    /// `with_id = false`：只校验 / 数截断，不消耗 id（流式路径先数一遍再发）。
    fn parseToolCallInto(a: std.mem.Allocator, tc: std.json.Value, truncated: *u32, with_id: bool) ?provider.ToolUseBlock {
        if (tc != .object) return null;
        const func = tc.object.get("function") orelse return null;
        if (func != .object) return null;
        const name = func.object.get("name") orelse return null;
        if (name != .string or name.string.len == 0) return null;
        const input: std.json.Value = blk: {
            const args = func.object.get("arguments") orelse break :blk std.json.Value{ .object = .empty };
            switch (args) {
                .string => |s| switch (provider.parseToolArguments(a, s)) {
                    .ok => |v| break :blk v,
                    .truncated => {
                        truncated.* += 1;
                        return null;
                    },
                    // parseToolArguments（非证据版）不产 malformed；防御分支。
                    .malformed => {
                        truncated.* += 1;
                        return null;
                    },
                },
                .object => break :blk args,
                else => break :blk std.json.Value{ .object = .empty },
            }
        };
        const seq = if (with_id) tool_seq.fetchAdd(1, .monotonic) else 0;
        const id = a.print("ot_{d}", .{seq}) catch return null;
        return .{ .id = id, .name = name.string, .input = input };
    }

    pub fn isRunning(self: *Self) bool {
        const url = self.allocator.print("{s}/api/tags", .{self.config.base_url}) catch return false;
        defer self.allocator.free(url);
        const uri = std.Uri.parse(url) catch return false;

        const extra_headers = [_]std.http.Header{};

        var req = self.http_client.request(.GET, uri, .{
            .extra_headers = &extra_headers,
        }) catch return false;
        defer req.deinit();
        var kill_reason = std.atomic.Value(u8).init(@backingInt(llm_watchdog.KillReason.none));
        const wd = llm_watchdog.arm(&req, &kill_reason); // GET probe: no body, no scale
        defer wd.finish();

        req.sendBodyComplete(@constCast("")) catch return false;

        var redirect_buf: [4096]u8 = undefined;
        var response = req.receiveHead(&redirect_buf) catch return false;
        wd.firstByte(); // headers arrived — lift the TTFT sub-deadline

        return response.head.status.class() == .success;
    }

    pub fn listModels(self: *Self) ![]const []const u8 {
        const body = try self.sendRequest("/api/tags", "");
        defer self.allocator.free(body);

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, self.allocator, body, .{}) catch return error.InvalidRequest;
        const models_array = parsed.object.get("models") orelse return error.InvalidRequest;

        var names: std.ArrayList([]const u8) = .empty;
        for (models_array.array.items) |m| {
            if (m.object.get("name")) |name| {
                if (name == .string) {
                    try names.append(self.allocator, name.string);
                }
            }
        }
        return names.toOwnedSlice(self.allocator);
    }
};

test "Ollama provider creation" {
    const config = OllamaConfig{
        .model = "llama3.2",
    };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const prov = p.toProvider();
    try std.testing.expect(prov.supportsStreaming());
    try std.testing.expect(prov.supportsToolUse());
}

test "Ollama buildRequestBody sends tools and wire-format tool messages" {
    const config = OllamaConfig{ .model = "llama3.2" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    p.tools_capability = .yes; // 不去问 /api/show（测试环境里可能有真的 Ollama）

    var input_obj: std.json.ObjectMap = .empty;
    defer input_obj.deinit(std.testing.allocator);
    try input_obj.put(std.testing.allocator, "command", .{ .string = "ls" });

    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "run ls" }}, .timestamp = 0 },
        .{
            .role = .assistant,
            .content = &.{.{ .tool_use = .{ .id = "ot_0", .name = "Bash", .input = .{ .object = input_obj } } }},
            .timestamp = 0,
        },
        .{
            .role = .user,
            .content = &.{.{ .tool_result = .{ .tool_use_id = "ot_0", .content = "file_a" } }},
            .timestamp = 0,
        },
    };
    const tools = [_]provider.ToolSpec{
        .{ .name = "Bash", .description = "Run a command", .input_schema = "{\"type\":\"object\"}" },
    };
    const body = try p.buildRequestBody(&msgs, .{ .tools = &tools }, false);
    defer std.testing.allocator.free(body);

    // tools array
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\":[{\"type\":\"function\",\"function\":{\"name\":\"Bash\"") != null);
    // tool_use on the assistant message as an object-arguments tool_call
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tool_calls\":[{\"function\":{\"name\":\"Bash\",\"arguments\":{\"command\":\"ls\"}}}]") != null);
    // tool result as its own role:"tool" message carrying tool_name
    try std.testing.expect(std.mem.indexOf(u8, body, "{\"role\":\"tool\",\"tool_name\":\"Bash\",\"content\":\"file_a\"}") != null);
}

test "Ollama parseChatResponse tool_calls are arena-owned with unique ids" {
    const config = OllamaConfig{ .model = "llama3.2" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    const body =
        \\{"model":"llama3.2","message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"FileRead","arguments":{"path":"/tmp/a"}}},{"function":{"name":"Grep","arguments":{"pattern":"x"}}}]},"done":true,"prompt_eval_count":5,"eval_count":3}
    ;
    const resp = try p.parseChatResponse(body);
    defer resp.free(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), resp.content.len);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.tool_use, resp.stop_reason);
    // id 是进程内递增的 ot_N：同一份响应里互不相同、都带前缀（不再从 0 重编）。
    try std.testing.expectEqualStrings("FileRead", resp.content[0].tool_use.name);
    try std.testing.expect(std.mem.startsWith(u8, resp.content[0].tool_use.id, "ot_"));
    try std.testing.expect(std.mem.startsWith(u8, resp.content[1].tool_use.id, "ot_"));
    try std.testing.expect(!std.mem.eql(u8, resp.content[0].tool_use.id, resp.content[1].tool_use.id));
    try std.testing.expect(resp.dom_arena != null);
    try std.testing.expectEqual(@as(u32, 5), resp.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 3), resp.usage.output_tokens);
}

test "Ollama parseChatResponse reports a length-capped reply as max_tokens (复审 N-f)" {
    const config = OllamaConfig{ .model = "llama3.2" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();

    // 输出被 num_predict 截断：done_reason = "length"。
    const cut =
        \\{"model":"llama3.2","message":{"role":"assistant","content":"{\"facts\":[{\"type\":\"project_context\",\"content\":\"decided to"},"done":true,"done_reason":"length","prompt_eval_count":5,"eval_count":64}
    ;
    const resp = try p.parseChatResponse(cut);
    defer resp.free(std.testing.allocator);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.max_tokens, resp.stop_reason);

    // 正常收尾：end_turn。
    const done =
        \\{"model":"llama3.2","message":{"role":"assistant","content":"ok"},"done":true,"done_reason":"stop","prompt_eval_count":5,"eval_count":1}
    ;
    const resp2 = try p.parseChatResponse(done);
    defer resp2.free(std.testing.allocator);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, resp2.stop_reason);

    // 没有 done_reason（老版本 ollama）：照旧 end_turn。
    const bare =
        \\{"model":"llama3.2","message":{"role":"assistant","content":"ok"},"done":true}
    ;
    const resp3 = try p.parseChatResponse(bare);
    defer resp3.free(std.testing.allocator);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.end_turn, resp3.stop_reason);

    // 映射本身：length → max_tokens；stop / tool_call / load → end_turn；缺失、
    // 非字符串 → null。流式路径（handleStreamLine）用的也是它。
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, .max_tokens), OllamaProvider.stopReasonFromDoneReason(.{ .string = "length" }));
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, .end_turn), OllamaProvider.stopReasonFromDoneReason(.{ .string = "stop" }));
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, .end_turn), OllamaProvider.stopReasonFromDoneReason(.{ .string = "tool_call" }));
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, null), OllamaProvider.stopReasonFromDoneReason(.{ .integer = 7 }));
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, null), OllamaProvider.stopReasonFromDoneReason(null));

    // 带工具调用：即使 done_reason 是 length，也报 tool_use。
    const tools =
        \\{"model":"llama3.2","message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"FileRead","arguments":{"path":"/tmp/a"}}}]},"done":true,"done_reason":"length"}
    ;
    const resp4 = try p.parseChatResponse(tools);
    defer resp4.free(std.testing.allocator);
    try std.testing.expectEqual(provider.CompleteResponse.StopReason.tool_use, resp4.stop_reason);
}

test "Ollama two rounds of tool calls: tool results carry their own tool's name (2026-12-15)" {
    const config = OllamaConfig{ .model = "llama3.2", .num_ctx = 16000 };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    p.tools_capability = .yes;

    // 两轮响应：第一轮 FileRead + Grep，第二轮 FileEdit。旧的每响应从 0 重编
    // 的 id 在这里会是 ot_0, ot_1, ot_0——第三条结果按 id 反查命中的是 FileRead。
    const round1 =
        \\{"message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"FileRead","arguments":{"path":"/a"}}},{"function":{"name":"Grep","arguments":{"pattern":"x"}}}]},"done":true}
    ;
    const round2 =
        \\{"message":{"role":"assistant","content":"","tool_calls":[{"function":{"name":"FileEdit","arguments":{"path":"/b"}}}]},"done":true}
    ;
    const r1 = try p.parseChatResponse(round1);
    defer r1.free(std.testing.allocator);
    const r2 = try p.parseChatResponse(round2);
    defer r2.free(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), r1.content.len);
    try std.testing.expectEqual(@as(usize, 1), r2.content.len);

    // 拼成历史：assistant(tool_use) / user(tool_result) 交替，结果正文写明自己是谁的。
    var input_obj: std.json.ObjectMap = .empty;
    defer input_obj.deinit(std.testing.allocator);
    try input_obj.put(std.testing.allocator, "path", .{ .string = "/a" });
    var res1: [3]u8 = undefined;
    var res2: [3]u8 = undefined;
    var res3: [3]u8 = undefined;
    var tr1: provider.ContentBlock = .{ .tool_result = .{ .tool_use_id = r1.content[0].tool_use.id, .content = try std.mem.print(&res1, "R{d}", .{1}) } };
    var tr2: provider.ContentBlock = .{ .tool_result = .{ .tool_use_id = r1.content[1].tool_use.id, .content = try std.mem.print(&res2, "R{d}", .{2}) } };
    var tr3: provider.ContentBlock = .{ .tool_result = .{ .tool_use_id = r2.content[0].tool_use.id, .content = try std.mem.print(&res3, "R{d}", .{3}) } };
    _ = &tr1;
    _ = &tr2;
    _ = &tr3;
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "go" }}, .timestamp = 0 },
        .{ .role = .assistant, .content = r1.content, .timestamp = 0 },
        .{ .role = .user, .content = &.{ tr1, tr2 }, .timestamp = 0 },
        .{ .role = .assistant, .content = r2.content, .timestamp = 0 },
        .{ .role = .user, .content = &.{tr3}, .timestamp = 0 },
    };
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);
    const e1 =
        \\{"role":"tool","tool_name":"FileRead","content":"R1"}
    ;
    const e2 =
        \\{"role":"tool","tool_name":"Grep","content":"R2"}
    ;
    const e3 =
        \\{"role":"tool","tool_name":"FileEdit","content":"R3"}
    ;
    const expect = [_][]const u8{ e1, e2, e3 };
    var at: usize = 0;
    for (expect) |e| {
        const k = std.mem.indexOfPos(u8, body, at, e) orelse {
            std.debug.print("missing/wrong tool result message: {s}\nbody: {s}\n", .{ e, body });
            return error.TestUnexpectedResult;
        };
        at = k + e.len;
    }
    // num_ctx 跟着配置走：两端窗口一致。
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_ctx\":16000") != null);
}

test "Ollama num_ctx: omitted by default, sent when configured" {
    const config = OllamaConfig{ .model = "llama3.2" };
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), config);
    defer p.deinit();
    const msgs = [_]provider.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 }};
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "num_ctx") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"num_predict\":") != null);
    // 非流式请求显式 stream:false（Ollama 默认 true；省略它拿到的是 NDJSON 分片）。
    try std.testing.expect(std.mem.indexOf(u8, body, "\"stream\":false") != null);
    const sbody = try p.buildRequestBody(&msgs, .{}, true);
    defer std.testing.allocator.free(sbody);
    try std.testing.expect(std.mem.indexOf(u8, sbody, "\"stream\":true") != null);
}

test "Ollama stream: tool_calls riding on the done line are emitted and the round ends as tool_use (2026-12-15)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), .{ .model = "m" });
    defer p.deinit();
    const Collect = struct {
        var tools: usize = 0;
        var content: usize = 0;
        fn cb(_: ?*anyopaque, ev: provider.StreamEvent) anyerror!void {
            switch (ev) {
                .tool_call => tools += 1,
                .content_delta => content += 1,
                else => {},
            }
        }
    };
    // Ollama 0.40 的真实形状：思考分片若干，最后一行 = 完整 tool_calls + done:true
    // （done_reason 是 "stop"）。此前先判 done 就 return，这一行的调用从来没被读过。
    const think =
        \\{"model":"m","message":{"role":"assistant","content":"","thinking":"call it"},"done":false}
    ;
    const done =
        \\{"model":"m","message":{"role":"assistant","content":"","tool_calls":[{"function":{"index":0,"name":"Bash","arguments":{"command":"echo step-one-ok"}}},{"function":{"index":1,"name":"FileRead","arguments":{"path":"notes.txt"}}}]},"done":true,"done_reason":"stop","prompt_eval_count":4799,"eval_count":299}
    ;
    const r1 = try p.handleStreamLine(think, null, Collect.cb);
    try std.testing.expect(!r1.finished);
    const r2 = try p.handleStreamLine(done, null, Collect.cb);
    try std.testing.expect(r2.finished);
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, .tool_use), r2.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), Collect.tools);
    try std.testing.expectEqual(@as(u32, 4799), r2.usage.?.input_tokens);
    try std.testing.expectEqual(@as(u32, 299), r2.usage.?.output_tokens);
    // 不带调用的 done 行：照旧按 done_reason。
    const plain =
        \\{"model":"m","message":{"role":"assistant","content":"ok"},"done":true,"done_reason":"stop"}
    ;
    const r3 = try p.handleStreamLine(plain, null, Collect.cb);
    try std.testing.expectEqual(@as(?provider.CompleteResponse.StopReason, .end_turn), r3.stop_reason);
    try std.testing.expectEqual(@as(usize, 2), Collect.tools);
}

test "parseToolsCapability reads /api/show capabilities (2026-12-16)" {
    try std.testing.expectEqual(@as(?bool, true), parseToolsCapability("{\"capabilities\":[\"completion\",\"tools\",\"thinking\"]}"));
    try std.testing.expectEqual(@as(?bool, false), parseToolsCapability("{\"capabilities\":[\"completion\"]}"));
    // 读不出形状：null（调用方按支持处理，维持原行为）。
    try std.testing.expectEqual(@as(?bool, null), parseToolsCapability("{\"model_info\":{}}"));
    try std.testing.expectEqual(@as(?bool, null), parseToolsCapability("not json"));
    try std.testing.expectEqual(@as(?bool, null), parseToolsCapability("{\"capabilities\":\"tools\"}"));
}

test "Ollama: a model without native tools gets no tools array in the request (2026-12-16)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const tools = [_]provider.ToolSpec{
        .{ .name = "Bash", .description = "Run a command", .input_schema = "{\"type\":\"object\"}" },
    };
    const msgs = [_]provider.Message{.{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 }};
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), .{ .model = "codegeex4" });
    defer p.deinit();
    p.tools_capability = .no;
    const body = try p.buildRequestBody(&msgs, .{ .tools = &tools }, false);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"tools\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"messages\"") != null);
    // 支持工具的模型照常带。
    var q = OllamaProvider.init(std.testing.allocator, io_state.io(), .{ .model = "qwen3-coder" });
    defer q.deinit();
    q.tools_capability = .yes;
    const body2 = try q.buildRequestBody(&msgs, .{ .tools = &tools }, false);
    defer std.testing.allocator.free(body2);
    try std.testing.expect(std.mem.indexOf(u8, body2, "\"tools\":[{\"type\":\"function\"") != null);
}

test "Ollama wire: images ride on the user message as base64 images[] (2026-12-16)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var p = OllamaProvider.init(std.testing.allocator, io_state.io(), .{ .model = "llava" });
    defer p.deinit();
    p.tools_capability = .yes;
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{ .{ .text = "what is this?" }, .{ .image = .{ .media_type = .png, .data = "abc", .source = "" } } }, .timestamp = 0 },
        // 只有图、没有文字的消息也要发出去。
        .{ .role = .user, .content = &.{.{ .image = .{ .media_type = .png, .data = "def" } }}, .timestamp = 0 },
    };
    const body = try p.buildRequestBody(&msgs, .{}, false);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"what is this?\",\"images\":[\"YWJj\"]") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":\"\",\"images\":[\"ZGVm\"]") != null);
}
