/// LLM Provider abstraction — comptime vtable pattern for multi-model support.
/// Each backend (Claude, OpenAI, Ollama) implements this vtable.
const std = @import("std");
const logger = @import("../util/log.zig");
const http_body = @import("../util/http_body.zig");

pub const MessageRole = enum {
    system,
    user,
    assistant,
    tool,
};

pub const ContentBlock = union(enum) {
    text: []const u8,
    tool_use: ToolUseBlock,
    tool_result: ToolResultBlock,
    thinking: []const u8,
    /// 用户附的图（2026-12-16，TODO P63）：`@图` / 粘贴 / FileRead 读到的图片。
    /// 只出现在 user 消息里（tool_result 的兄弟块，或提问的兄弟块）；`data` 是
    /// 预处理后的字节（alloc 持有，freeMessage 释放）。
    image: ImageBlock,
};

/// 图片的媒体类型（预处理后统一是 jpeg；原始小图可能原样保留）。
pub const ImageMediaType = enum {
    png,
    jpeg,
    gif,
    webp,

    pub fn mimeType(self: ImageMediaType) []const u8 {
        return switch (self) {
            .png => "image/png",
            .jpeg => "image/jpeg",
            .gif => "image/gif",
            .webp => "image/webp",
        };
    }

    pub fn fileExt(self: ImageMediaType) []const u8 {
        return switch (self) {
            .png => "png",
            .jpeg => "jpg",
            .gif => "gif",
            .webp => "webp",
        };
    }

    /// 按文件后缀猜；不认识 → null。
    pub fn fromPath(path: []const u8) ?ImageMediaType {
        const lower_tail = blk: {
            const n = @min(path.len, 6);
            var buf: [6]u8 = undefined;
            for (path[path.len - n ..], 0..) |c, i| buf[i] = std.ascii.toLower(c);
            break :blk buf[0..n];
        };
        if (std.mem.endsWith(u8, lower_tail, ".png")) return .png;
        if (std.mem.endsWith(u8, lower_tail, ".jpg") or std.mem.endsWith(u8, lower_tail, ".jpeg")) return .jpeg;
        if (std.mem.endsWith(u8, lower_tail, ".gif")) return .gif;
        if (std.mem.endsWith(u8, lower_tail, ".webp")) return .webp;
        return null;
    }
};

/// 把字节按标准 base64 写进 writer（用完即释放的临时缓冲）。
pub fn writeBase64(writer: anytype, alloc: std.mem.Allocator, data: []const u8) !void {
    const enc = std.base64.standard.Encoder;
    const buf = try alloc.alloc(u8, enc.calcSize(data.len));
    defer alloc.free(buf);
    _ = enc.encode(buf, data);
    try writer.writeAll(buf);
}

pub const ImageBlock = struct {
    media_type: ImageMediaType,
    /// 原始字节（alloc 持有）。
    data: []const u8,
    /// 预处理后的尺寸；0 = 未知（没解码过）。
    width: u32 = 0,
    height: u32 = 0,
    /// 来源说明（文件名 / "clipboard"），只给人看；alloc 持有，可空串。
    source: []const u8 = "",

    /// 粗估 token：Anthropic 按 w×h/750，OpenAI 按瓦片 ≈ 85–1,100+；没有尺寸时
    /// 按一张 1568px 边长图的平面值算。压缩梯子与子代理预算用同一个数。
    pub fn estimateTokens(self: ImageBlock) u32 {
        if (self.width > 0 and self.height > 0) {
            const px: u64 = @as(u64, self.width) * self.height;
            return @intCast(@max(@as(u64, 300), px / 750));
        }
        return 1_500;
    }
};

pub const ToolUseBlock = struct {
    id: []const u8,
    name: []const u8,
    input: std.json.Value,
};

pub const ToolResultBlock = struct {
    tool_use_id: []const u8,
    content: []const u8,
    is_error: bool = false,
};

pub const Message = struct {
    role: MessageRole,
    content: []const ContentBlock,
    timestamp: i64,
    /// 这条助手消息生成时网关上报的思考 token 数（2026-12-06）。只在 ziv
    /// 内部使用：不上 wire、不入会话库（恢复会话后为 0）。思考护栏
    /// （llm/effort.zig 的 tailNote）据此判定——判定因此只是"即将发出的
    /// 请求"的纯函数，不依赖回合循环里的可变状态。
    reasoning_tokens: u32 = 0,
    /// 产生这条消息的那个请求带过思考提醒。护栏的累计计数由此得出
    /// （本回合已提醒几次 = 本回合带提醒产出的消息数），同样不需要循环
    /// 另存计数器。
    nudged: bool = false,
    /// 这条用户消息是一个回合的提示（用户发话，或等价的自动提交）。回合内
    /// 追进来的 user 消息——plan 契约、@引用、排队的补充、后台通知——都不是。
    /// 回合的起点 = 最后一条带标记的消息之后（effort.zig scanTurn）。只靠
    /// 结构分不出来：Esc 打断工具批之后用户再发话，和回合中插一条排队消息，
    /// 形状完全相同。
    is_prompt: bool = false,
};

/// 取消是否已被请求（UI 线程的 Esc/Ctrl-C，或看护狗的协作取消）。各后端
/// 的流式读循环结束后先查它：取消是先置标志、再 shutdown 套接字，所以读
/// 在这之后失败/EOF 时标志必已置位——按用户中断上报，而不是归到传输
/// 错误里（2026-12-06 复查修复：此前生成期 Esc 显示成「[API Error:
/// ServerError … ReadFailed]」，输入也不撤回）。
pub fn cancelRequested(cancel_flag: ?*const std.atomic.Value(bool)) bool {
    const cf = cancel_flag orelse return false;
    return cf.load(.acquire);
}

/// Provider-agnostic tool declaration sent in request bodies. `input_schema`
/// is raw JSON Schema text (not a JSON string) — backends embed it verbatim
/// in their wire format.
pub const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
};

/// 推理强度（2026-12-06 实测批次）：思考型模型的"想多深"。GLM-5.x 不可
/// 关闭思考、只能调强度（low/high/max，网关默认 max）；其它网关不认时
/// 由各后端的 400 回退兜住。谁来定哪一轮用哪一档见 llm/effort.zig。
pub const ReasoningEffort = enum {
    low,
    high,
    max,

    pub fn name(self: ReasoningEffort) []const u8 {
        return @tagName(self);
    }
};

pub const CompleteOptions = struct {
    max_tokens: u32 = 4096,
    temperature: f64 = 0.7,
    stop_sequences: ?[]const []const u8 = null,
    /// 本轮请求的推理强度；null = 不发该参数（网关默认——即改动前的
    /// 请求字节，逐字节相同）。按轮次分配的策略不在这里，见 effort.zig。
    reasoning_effort: ?ReasoningEffort = null,
    /// Tool declarations the model may call. null = plain chat (no tools).
    tools: ?[]const ToolSpec = null,
    /// Cancellation plumbing. Two cooperative mechanisms:
    /// · `cancel_fd` (REPL streams): the provider publishes the
    ///   connection's socket fd once connected; the UI, on Esc/Ctrl-C,
    ///   shutdown(2)s the fd — the pump thread's BLOCKING read fails
    ///   immediately, the stream unwinds, and the killed-connection error
    ///   maps to error.EscCancelled. Background callers leave it null.
    /// · `cancel_flag` (headless callers too — subagent dispatches since
    ///   2026-11-10): the per-request stall watchdog polls this flag on
    ///   its 250ms tick and kills the socket when set; the transport
    ///   error maps to error.EscCancelled. The flag must outlive the
    ///   request (caller-frame or dispatch-scoped atomic).
    /// Both null = uncancellable (the historical default).
    cancel_flag: ?*const std.atomic.Value(bool) = null,
    cancel_fd: ?*std.atomic.Value(i64) = null,
};

pub const CompleteResponse = struct {
    content: []const ContentBlock,
    usage: Usage,
    stop_reason: StopReason,
    /// Owns the JSON DOM that backs the string slices in `content`.
    /// Providers that parse with this arena must keep it alive as long as
    /// any content slice is readable; call free() to release everything.
    dom_arena: ?*std.heap.ArenaAllocator = null,
    /// Time to first token in ms — set by the streaming aggregation
    /// (turn/stream.zig) from the first non-tick stream event; non-stream
    /// `complete()` callers leave the default (-1 = unknown).
    ttft_ms: i64 = -1,
    /// 这份响应里**参数被输出上限截断**、因此没有发出的工具调用个数
    /// （2026-12-15，见 parseToolArguments）。> 0 时按「预算吃光」处理
    /// （reasoningAteBudget），不拿残缺的调用去执行。
    truncated_calls: u32 = 0,
    /// 这份响应里**参数不是严格 JSON 且无截断证据**、因此没有发出的工具
    /// 调用个数（2026-12-20，见 parseToolArgumentsEx）。与 truncated_calls
    /// 一样不执行、整份作废，但**不进**预算恢复梯子——重发只会复现同样的
    /// 坏 JSON；回复方打一行提示即可。
    malformed_calls: u32 = 0,

    /// Free the content slice and the backing DOM arena.
    /// Note: any slices copied out of `content` dangle after this call.
    pub fn free(self: @This(), allocator: std.mem.Allocator) void {
        if (self.content.len > 0) allocator.free(@constCast(self.content));
        if (self.dom_arena) |a| {
            a.deinit();
            allocator.destroy(a);
        }
    }

    pub const StopReason = enum {
        end_turn,
        max_tokens,
        stop_sequence,
        tool_use,
    };
};

/// 输出预算是不是到头了：网关报了 max_tokens，或者输出 token 数不小于上限
/// （有的网关在长度上限处报 end_turn——out == cap 就是证据）。原先在
/// turn/stream.zig（那边保留同名转出口），2026-12-11 挪到这里：REPL 主循环、
/// 子代理、`-p` 三条路径都要用它判"思考吃光预算"，判定只能有一份。
pub fn outputBudgetExhausted(stop: CompleteResponse.StopReason, out: u32, cap: u32) bool {
    if (stop == .max_tokens) return true;
    return cap > 0 and out >= cap;
}

/// "正文只剩一点"的门槛：网关报了思考量时看 token，没报时看字节。
pub const SLIVER_TOKENS: u32 = 32;
pub const SLIVER_BYTES: usize = 12;

/// 思考把输出预算吃光，没有可用的产出：到了输出上限，既没有工具调用，正文
/// 也为空或只剩几个 token（2026-12-11）。此前只认「0 个内容块」——真实会话
/// （glm-5.3，2026-12-09 到 12-10）里五次都是思考 16,382 + 正文 2 个 token
/// （「状态」「IS」被截断的两个词）：照样白烧三分钟，却因为"有正文"被当成
/// 正常回答收下。正常的"长回答被上限截断"正文是长的，不算。
pub fn reasoningAteBudget(resp: CompleteResponse, cap: u32) bool {
    if (!outputBudgetExhausted(resp.stop_reason, resp.usage.output_tokens, cap)) return false;
    // 工具调用的参数被上限截断：模型显然没做完（正文再长也不是收尾），
    // 一律按预算耗尽重发——此前这种调用被当成 `{}` 参数执行，报一串
    // 「缺 content 字段」，下一轮升档重来、每次都撞同一个上限。
    if (resp.truncated_calls > 0) return true;
    if (resp.content.len == 0) return true;
    var text_bytes: usize = 0;
    for (resp.content) |b| {
        switch (b) {
            .tool_use => return false, // 调用已经发出去了，不是白烧
            .text => |t| text_bytes += t.len,
            else => {},
        }
    }
    if (resp.usage.output_tokens <= resp.usage.reasoning_tokens + SLIVER_TOKENS) return true;
    return text_bytes <= SLIVER_BYTES;
}

test "reasoningAteBudget: empty, sliver-text and unreported-reasoning shapes; a real cut answer is not" {
    const mk = struct {
        fn f(text: []const u8, out: u32, reasoning: u32, stop: CompleteResponse.StopReason) CompleteResponse {
            const blocks: []const ContentBlock = if (text.len == 0) &.{} else &.{.{ .text = text }};
            return .{ .content = blocks, .usage = .{ .input_tokens = 0, .output_tokens = out, .reasoning_tokens = reasoning }, .stop_reason = stop };
        }
    }.f;
    // 真实形状：思考 16,382 + 正文「状态」。
    try std.testing.expect(reasoningAteBudget(mk("状态", 16384, 16382, .max_tokens), 16384));
    // 0 个内容块（旧判定）；网关不报思考量、正文只有几个字节也算。
    try std.testing.expect(reasoningAteBudget(mk("", 64, 0, .max_tokens), 64));
    try std.testing.expect(reasoningAteBudget(mk("IS", 16384, 0, .max_tokens), 16384));
    // 真被截断的长回答：正文是长的，不算（照旧收下）。
    try std.testing.expect(!reasoningAteBudget(mk("很长的一段正文，只是被上限截断了后面还有内容没写完而已", 16384, 3000, .max_tokens), 16384));
    // 同样长的正文 + 一个被截断的工具调用：模型没做完，算（2026-12-15）。
    var cut_call = mk("很长的一段正文，正文之后还有一个被上限截断的工具调用没发出去", 16384, 3000, .max_tokens);
    cut_call.truncated_calls = 1;
    try std.testing.expect(reasoningAteBudget(cut_call, 16384));
    // 没到上限（网关把长度上限报成 end_turn、输出却没顶到 cap 的情形不在判定内）。
    try std.testing.expect(!reasoningAteBudget(mk("状态", 900, 898, .end_turn), 16384));
    // outputBudgetExhausted 的两种证据。
    try std.testing.expect(outputBudgetExhausted(.max_tokens, 10, 16384));
    try std.testing.expect(outputBudgetExhausted(.end_turn, 16384, 16384));
    try std.testing.expect(!outputBudgetExhausted(.end_turn, 900, 16384));
}

pub const Usage = struct {
    input_tokens: u32,
    output_tokens: u32,
    /// 网关前缀缓存命中（OpenAI 兼容 `prompt_tokens_details.cached_tokens`；
    /// 0 = 未命中/网关不报）。M3.1 观测：/stats 显示命中率，前缀稳定性
    /// 调优的效果由此可判。
    cached_tokens: u32 = 0,
    /// 思考 token（OpenAI 兼容 `completion_tokens_details.reasoning_tokens`，
    /// 含在 output_tokens 里；0 = 网关不报/本轮没思考）。2026-12-06 实测：
    /// 优化/写功能类任务 91%–97% 的输出 token 是思考——不把这个数显示
    /// 出来，"时间去哪了"就无从判断。
    reasoning_tokens: u32 = 0,
};

/// usage 整数统一钳制（2026-12-20 审查批）：字段来自远端 JSON，负数或
/// 溢出值在 `@intCast` 到 u32 下是 panic（Debug/ReleaseSafe）或 UB
/// （ReleaseFast）——代理/网关中间件算错的负值实测存在，主链路每次响应
/// 都过这里。cachedOf / reasoningTokensOf / Ollama 侧早已各自钳制，这把
/// 最常用的 prompt/completion 两个字段补齐并统一成一个口。
pub fn clampTokens(v: i64) u32 {
    if (v <= 0) return 0;
    if (v > std.math.maxInt(u32)) return std.math.maxInt(u32);
    return @intCast(v);
}

/// A streaming event delivered through StreamCallback.
///
/// Ownership contract (binding for ALL backends): every payload slice —
/// delta text, and a tool_call's id/name/input DOM — is only guaranteed
/// valid for the duration of the callback invocation. Backends back them
/// with per-chunk or stream-scoped arenas that may be released as soon as
/// the callback returns (Ollama frees tool_call strings with the line;
/// OpenAI/Claude keep them until the stream state deinits — never rely on
/// that longer lifetime). Consumers must dupe synchronously anything they
/// keep.
/// Payload of the terminal `.done` stream event. `usage` stays optional
/// (some gateways never send token counts). `stop_reason` is the wire's
/// own verdict: the streaming path used to drop finish_reason entirely,
/// so a `length`-capped truncation — a reasoning model burning the whole
/// output budget on thinking — was misreported as `end_turn` and the
/// REPL's advice ("resend") reproduced the failure identically.
pub const DoneInfo = struct {
    usage: ?Usage = null,
    stop_reason: ?CompleteResponse.StopReason = null,
    /// 见 CompleteResponse.truncated_calls。
    truncated_calls: u32 = 0,
    /// 见 CompleteResponse.malformed_calls。
    malformed_calls: u32 = 0,
};

/// 工具调用参数串的解析结果（三个后端共用，2026-12-15）。
pub const ParsedArgs = union(enum) {
    ok: std.json.Value,
    /// 非空但解析不出 JSON：输出到上限时参数被拦腰截断的形状。
    truncated,
    /// 解析不出、且**没有**截断证据（finish_reason 不是 length、输出也没
    /// 顶到上限）——是模型/代理发了完整但非严格 JSON 的参数（尾逗号、未
    /// 转义控制字符，本地小模型经兼容代理常见）。同样不执行，但不进预算
    /// 恢复梯子：升档加倍重发只会一遍遍复现同样的坏 JSON（2026-12-20）。
    malformed,
};

/// 模型给的参数串 → 参数对象。空串 = 无参工具的合法形态，按 `{}`；非空却
/// 解析不了**不再**悄悄当成 `{}`（此前三个后端都这么写）——思考型模型先把
/// 预算花在推理上，再发一个大 FileWrite，JSON 截在半路：ziv 拿 `{}` 去执行，
/// 工具报「缺 content 字段」，下一轮升到 high 再写一遍、又撞同一个上限。
/// 调用方见 `.truncated` 就不发出这个调用，整份响应按预算耗尽处理。
pub fn parseToolArguments(a: std.mem.Allocator, args: []const u8) ParsedArgs {
    if (args.len == 0) return .{ .ok = .{ .object = .empty } };
    return .{ .ok = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch return .{ .truncated = {} } };
}

/// parseToolArguments 的判别版（2026-12-20）：解析失败时区分真截断与坏
/// JSON。判别依据（std.json 实测）：**被拦腰截断的串必然在输入尽头失败**
/// （`UnexpectedEndOfInput`——对象/数组/字符串切在半路都是它）；**完整但
/// 非法的串在中间就报 `SyntaxError`**（尾逗号、裸控制字符、坏转义）。
/// 截断证据（finish_reason=length / 输出顶到上限）作兜底：上限处的硬切
/// 可能切出别的错误形态，有证据时一律按截断（走预算恢复梯子）；没证据
/// 的 SyntaxError 是模型/代理发了完整但非严格 JSON——重发救不了，标
/// `.malformed` 让回复方只提示。Ollama 的参数原生是对象、不经这里。
pub fn parseToolArgumentsEx(a: std.mem.Allocator, args: []const u8, truncation_evident: bool) ParsedArgs {
    if (args.len == 0) return .{ .ok = .{ .object = .empty } };
    return .{ .ok = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch |e| {
        if (e == error.UnexpectedEndOfInput or truncation_evident) return .{ .truncated = {} };
        return .{ .malformed = {} };
    } };
}

test "parseToolArguments: empty is {}, unparsable non-empty is truncated, good JSON passes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(parseToolArguments(a, "") == .ok);
    try std.testing.expect(parseToolArguments(a, "{\"path\":\"a\"}") == .ok);
    try std.testing.expect(parseToolArguments(a, "{\"path\":\"a\"") == .truncated);
    try std.testing.expect(parseToolArguments(a, "{\"path\":") == .truncated);
    // 判别版（2026-12-20）：切在半路 = UnexpectedEndOfInput → truncated；
    // 完整但非严格（尾逗号/裸控制字符/坏转义）= SyntaxError → malformed；
    // 有截断证据时 SyntaxError 也按 truncated 兜底。
    try std.testing.expect(parseToolArgumentsEx(a, "{\"path\":\"a\"", false) == .truncated);
    try std.testing.expect(parseToolArgumentsEx(a, "[1,2", false) == .truncated);
    try std.testing.expect(parseToolArgumentsEx(a, "{\"path\":\"a\",}", false) == .malformed);
    try std.testing.expect(parseToolArgumentsEx(a, "{\"path\" \"a\"}", false) == .malformed);
    try std.testing.expect(parseToolArgumentsEx(a, "{\"path\":\"a\",}", true) == .truncated);
    try std.testing.expect(parseToolArgumentsEx(a, "{\"path\":\"a\"}", false) == .ok);
}

pub const StreamEvent = union(enum) {
    content_delta: []const u8,
    thinking_delta: []const u8,
    tool_call: ToolUseBlock,
    done: DoneInfo,
    error_occurred: ProviderError,
    /// ~100ms passed with no socket data. The REPL renders the elapsed-
    /// time status row from it — a stalled gateway must be VISIBLE
    /// ("等待响应 12.4s…"), not a dead screen.
    tick,
};

pub const ProviderError = error{
    NetworkTimeout,
    RateLimit,
    AuthFailed,
    ContextOverflow,
    InvalidRequest,
    /// 网关过载 / 重启中的瞬时失败（408 / 502 / 503 / 504，2026-12-15）：
    /// 请求本身没问题，等一会儿再发通常就好——进自动重试梯子（见
    /// turn/error_recovery.GATEWAY_WAITS_MS）。500 不算：Ollama 的 500 多是
    /// 模型本身的问题（找不到模型、显存不够），重试无用。
    GatewayOverloaded,
    ServerError,
    Unknown,
};

// ── HTTP error-response handling (shared by all backends) ──

/// Best-effort read of an HTTP error response body (≤4 KiB). The gateway's
/// rejection reason ("messages with role 'tool' must follow a 'tool_calls'
/// message", "maximum context length is …") lives here — a bare status code
/// is undiagnosable. Returns "" when the body cannot be read. Caller frees.
pub fn readErrorBody(alloc: std.mem.Allocator, response: anytype) []const u8 {
    return readBodyPlain(alloc, response, .limited(4096)) catch "";
}

/// 把一份（非流式）响应体整份读成**明文**，调用方释放。
///
/// Zig 的 HTTP 客户端默认声明 `accept-encoding: gzip, deflate`，网关照办时
/// `Response.reader()` 交出的是**压缩字节**（文档原话 "If compressed body
/// has been negotiated this will return compressed bytes"）。2026-11-13 起
/// 大模型网关对 JSON 响应启用了 gzip：非流式 `complete()` 读到 `1f 8b` 开头
/// 的正文，JSON 解析失败、上报成一个不带任何详情的 InvalidRequest——
/// 记忆提取 / 提炼压缩 / 子代理 / 权限分类器全部静默失效近一个月
/// （2026-12-10 RCA，`~/temp/chat/.ziv/logs/ziv.log`）。流式（SSE）响应不
/// 压缩，所以聊天主链路一直正常，掩盖了它。
pub fn readBodyPlain(alloc: std.mem.Allocator, response: anytype, limit: std.Io.Limit) ![]u8 {
    return http_body.readPlain(alloc, response, limit) catch |e| {
        // 读不出 / 解不开（传输中断、压缩体损坏）：这条路径没有状态码可报。
        if (e == error.OutOfMemory) return e;
        setErrorDetailIfEmpty("response body could not be read or decoded ({s}): {s}", .{ @tagName(response.head.content_encoding), @errorName(e) });
        return e;
    };
}

/// HTTP 200 但正文不是一份补全（JSON 解析不了 / 没有 choices）：没有网关
/// 状态码可报，错误标签本身说不出原因——把长度、开头几个字节和一段可打印
/// 摘要记进错误详情与 [ERR] 行。开头是 gzip 魔数时点明「压缩的正文没被
/// 解开」。`tag` 是后端名（"OpenAI API" / "Claude API"）。
pub fn noteUnparseableBody(tag: []const u8, body: []const u8) void {
    var hex_buf: [12]u8 = undefined;
    var hex_len: usize = 0;
    for (body[0..@min(4, body.len)], 0..) |b, i| {
        // 只取真正写出的那几个字节：缓冲是 undefined，多切一格就是脏数据。
        const s = std.mem.print(hex_buf[i * 3 ..], "{x:0>2} ", .{b}) catch break;
        hex_len = i * 3 + s.len;
    }
    const hex = hex_buf[0..hex_len];
    var excerpt_buf: [120]u8 = undefined;
    const n = @min(body.len, excerpt_buf.len);
    for (body[0..n], 0..) |b, i| excerpt_buf[i] = if (b >= 0x20 and b < 0x7f) b else '.';
    const gzipped = body.len >= 2 and body[0] == 0x1f and body[1] == 0x8b;
    setErrorDetail("{s}: HTTP 200 but the body is not a completion ({d} bytes, starts {s}{s}): {s}", .{
        tag,               body.len,
        hex,
        if (gzipped) "— gzip-compressed body read as plain " else "",
        excerpt_buf[0..n],
    });
    logger.err("{s}", .{lastErrorDetail()});
}

/// Read the gateway's error body, log it on one [ERR] line, and map the
/// status to a ProviderError. Every backend funnels its non-2xx responses
/// through here so a 400 always carries its actual reason into the log
/// instead of a bare `status=400`.
/// Human-readable reason for the most recent provider failure (gateway
/// status + body excerpt). The error union carries only a TAG; this
/// side-channel carries the WHY so the TUI can show the gateway's own
/// message instead of leaning on a raw stderr log line.
///
/// **线程局部**（2026-12-10，TODO P52）：一块缓冲只属于「发出那次请求的
/// 线程」。规则与依据：
///   · 同一线程上的请求是串行的——入口 `clearErrorDetail`，失败时写，
///     调用方紧跟着读。全部读点（repl 的错误行、`effortRejection`、各后端
///     的 `[ERR]` 行、`pendingWorker` 的退避日志）都是「读本线程刚失败的
///     那次请求的原因」。
///   · 线程之间**不共享**：主线程的流式请求与后台线程的提取 / 子代理可以
///     同时在飞。此前这里是进程级全局 + 自旋锁——锁只保证不读到半截，
///     挡不住串台：后台线程的「HTTP 200 但正文不是补全」会顶掉主线程
///     这次请求的原因（或反过来被主线程入口的 clear 抹掉）。
///   · 需要跨线程传原因时，把它**写进数据**随结果走（提取结果经 .reply、
///     提取失败写进 .retry 并由 worker 自己记日志），不走这里。
threadlocal var detail_buf: [512]u8 = undefined;
threadlocal var detail_len: usize = 0;

pub fn setErrorDetail(comptime fmt: []const u8, args: anytype) void {
    const s = std.mem.print(&detail_buf, fmt, args) catch detail_buf[0..0];
    detail_len = s.len;
}

pub fn lastErrorDetail() []const u8 {
    return detail_buf[0..detail_len];
}

/// Reset the side channel at request start. Without this, an error that
/// never passes through failRequest (connection refused, socket timeout,
/// TTFT kill, mid-stream transport failure) would leave the PREVIOUS
/// request's gateway reason in place — and the REPL would pin that stale
/// reason on this request's failure. Both Provider entry points call it,
/// so every backend and every caller is covered.
pub fn clearErrorDetail() void {
    detail_len = 0;
}

/// Write a detail only when none is set for this request. Mid-stream
/// transport failures use this: if an in-band error payload already
/// recorded the gateway's own message, that reason wins over a generic
/// "transport error: X".
pub fn setErrorDetailIfEmpty(comptime fmt: []const u8, args: anytype) void {
    if (detail_len == 0) setErrorDetail(fmt, args);
}

/// Record the reason carried by an in-band error payload — HTTP 200, then
/// {"error":{"message":"…"}} in a data chunk (OpenAI/Ollama) or an SSE
/// "error" event (Claude). The mapped tag (ServerError) says nothing; the
/// gateway's own message is the diagnosable reason. Newlines are flattened
/// and capped like failRequest so the [网关返回: …] line stays one line.
pub fn noteInBandError(backend: []const u8, parsed: std.json.Value) void {
    const e = parsed.object.get("error") orelse return;
    var msg: []const u8 = "";
    if (e == .object) {
        if (e.object.get("message")) |m| {
            if (m == .string) msg = m.string;
        }
    } else if (e == .string) msg = e.string;
    var flat: [300]u8 = undefined;
    var n: usize = 0;
    for (msg) |c| {
        if (n >= flat.len) break;
        flat[n] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        n += 1;
    }
    if (n == 0) {
        setErrorDetail("{s}: in-band error (no message field)", .{backend});
    } else {
        setErrorDetail("{s}: in-band error: {s}", .{ backend, flat[0..n] });
    }
}

test "error-detail side channel lifecycle" {
    clearErrorDetail();
    try std.testing.expectEqual(@as(usize, 0), lastErrorDetail().len);
    setErrorDetail("openai: status=429 rate limited", .{});
    // IfEmpty must NOT clobber an existing reason.
    setErrorDetailIfEmpty("openai stream: transport error: X", .{});
    try std.testing.expectEqualStrings("openai: status=429 rate limited", lastErrorDetail());
    // Clear + IfEmpty writes the fallback when nothing better exists.
    clearErrorDetail();
    setErrorDetailIfEmpty("openai stream: transport error: {s}", .{"ConnectionResetByPeer"});
    try std.testing.expectEqualStrings("openai stream: transport error: ConnectionResetByPeer", lastErrorDetail());
    clearErrorDetail();
}

test "noteInBandError extracts the gateway's message" {
    clearErrorDetail();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const parsed_op = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"error":{"message":"model `foo` not found"}}
    , .{});
    noteInBandError("ollama", parsed_op);
    try std.testing.expectEqualStrings("ollama: in-band error: model `foo` not found", lastErrorDetail());
    // Claude shape: {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
    const parsed_cl = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
    , .{});
    noteInBandError("claude", parsed_cl);
    try std.testing.expectEqualStrings("claude: in-band error: Overloaded", lastErrorDetail());
    // No message field → placeholder, not silence.
    const parsed_bare = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"error":true}
    , .{});
    noteInBandError("openai", parsed_bare);
    try std.testing.expectEqualStrings("openai: in-band error (no message field)", lastErrorDetail());
    // Multi-line message collapses to one line.
    const parsed_ml = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"error":{"message":"line1\nline2"}}
    , .{});
    noteInBandError("openai", parsed_ml);
    try std.testing.expectEqualStrings("openai: in-band error: line1 line2", lastErrorDetail());
    clearErrorDetail();
}

test "error detail is thread-local: another thread's failure never shows up here" {
    // 2026-12-10：此前是进程级全局——后台线程（提取 / 子代理）的失败原因会
    // 顶掉主线程这次请求的原因，或被主线程入口的 clear 抹掉。
    clearErrorDetail();
    setErrorDetail("main thread: status=429 rate limited", .{});
    const Worker = struct {
        fn run() void {
            if (!std.mem.eql(u8, lastErrorDetail(), "")) @panic("worker saw the main thread's detail");
            setErrorDetail("worker: HTTP 200 but the body is not a completion", .{});
            clearErrorDetail(); // 另一个线程的入口 clear 不该影响主线程
            setErrorDetail("worker: second failure", .{});
        }
    };
    const th = try std.Thread.spawn(.{}, Worker.run, .{});
    th.join();
    try std.testing.expectEqualStrings("main thread: status=429 rate limited", lastErrorDetail());
    clearErrorDetail();
}

pub fn failRequest(alloc: std.mem.Allocator, tag: []const u8, response: anytype) ProviderError {
    const status: u16 = @backingInt(response.head.status);
    const body = readErrorBody(alloc, response);
    defer if (body.len > 0) alloc.free(@constCast(body));

    if (body.len == 0) {
        logger.err("{s} error: status={d} (no error body)", .{ tag, status });
        setErrorDetail("{s}: status={d} (no error body)", .{ tag, status });
    } else {
        // Collapse newlines and cap at 300 chars so the [ERR] log stays a
        // single greppable line.
        var flat: [300]u8 = undefined;
        var n: usize = 0;
        for (body) |c| {
            if (n >= flat.len) break;
            flat[n] = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
            n += 1;
        }
        logger.err("{s} error: status={d} body={s}", .{ tag, status, flat[0..n] });
        setErrorDetail("{s}: status={d} {s}", .{ tag, status, flat[0..n] });
    }

    return errorForStatus(status, body);
}

/// HTTP 状态码 → 错误（纯函数，三个后端共用）。`body` 只用来认 400 的
/// 「上下文超限」——补救办法与普通 400 不同。
pub fn errorForStatus(status: u16, body: []const u8) ProviderError {
    if (status == 400 and isContextOverflowBody(body)) return error.ContextOverflow;
    return switch (status) {
        401, 403 => error.AuthFailed,
        408, 502, 503, 504 => error.GatewayOverloaded,
        429 => error.RateLimit,
        400, 404, 422 => error.InvalidRequest,
        else => error.ServerError,
    };
}

test "errorForStatus: 408/502/503/504 are transient gateway errors, 500 is not (2026-12-15)" {
    try std.testing.expectEqual(@as(ProviderError, error.GatewayOverloaded), errorForStatus(502, ""));
    try std.testing.expectEqual(@as(ProviderError, error.GatewayOverloaded), errorForStatus(503, ""));
    try std.testing.expectEqual(@as(ProviderError, error.GatewayOverloaded), errorForStatus(504, ""));
    try std.testing.expectEqual(@as(ProviderError, error.GatewayOverloaded), errorForStatus(408, ""));
    try std.testing.expectEqual(@as(ProviderError, error.ServerError), errorForStatus(500, ""));
    try std.testing.expectEqual(@as(ProviderError, error.ServerError), errorForStatus(501, ""));
    try std.testing.expectEqual(@as(ProviderError, error.RateLimit), errorForStatus(429, ""));
    try std.testing.expectEqual(@as(ProviderError, error.AuthFailed), errorForStatus(401, ""));
    try std.testing.expectEqual(@as(ProviderError, error.InvalidRequest), errorForStatus(404, ""));
    try std.testing.expectEqual(@as(ProviderError, error.ContextOverflow), errorForStatus(400, "This model's maximum context length is 8192 tokens"));
    try std.testing.expectEqual(@as(ProviderError, error.InvalidRequest), errorForStatus(400, "bad request"));
}

/// Heuristic: does a 400 body say the input no longer fits the model's
/// context? Remedy differs from a generic InvalidRequest (compact vs fix
/// the request), and gateways word it in at least three languages.
/// Rough context-window estimate for the active model (T1.2): no backend
/// reports windows reliably through the chat API, so known families map to
/// their typical sizes and everything else conserves at 32K. Feeds the
/// memory-budget scaler; being off by 2x only shifts the budget one notch.
pub fn contextEstimate(model: []const u8, backend: anytype) u32 {
    if (backend == .ollama) return 8192; // local models: assume the small end
    // (effectiveContextWindow below lets settings.context_window override it)
    var buf: [128]u8 = undefined;
    if (model.len > buf.len) return 32_768; // absurd name: default, no assert panic
    const name = std.ascii.lowerString(&buf, model);
    if (std.mem.indexOf(u8, name, "claude") != null) return 200_000;
    if (std.mem.indexOf(u8, name, "gpt-4") != null or
        std.mem.indexOf(u8, name, "gpt-5") != null or
        std.mem.indexOf(u8, name, "glm-4") != null or
        std.mem.indexOf(u8, name, "glm-5") != null or
        std.mem.indexOf(u8, name, "deepseek") != null or
        std.mem.indexOf(u8, name, "qwen") != null or
        std.mem.indexOf(u8, name, "kimi") != null or
        std.mem.indexOf(u8, name, "moonshot") != null) return 131_072;
    return 32_768;
}

/// 模型支不支持图片输入（2026-12-16，TODO P63）。三态：`.yes` 名单里明确支持；
/// `.no` 名单里明确不支持；`.unknown` 判不出——调用方按"试一次"处理，网关 400
/// 再去掉图重发（见 repl 的图片回退）。
pub const ImageSupport = enum { yes, no, unknown };

pub fn imageSupport(model: []const u8, backend: anytype) ImageSupport {
    if (backend == .claude) return .yes;
    var buf: [160]u8 = undefined;
    if (model.len > buf.len) return .unknown;
    const name = std.ascii.lowerString(&buf, model);
    // 明确支持的（云端多模态 + 本地视觉模型家族）。
    const yes_marks = [_][]const u8{
        "glm-4.5v", "glm-4.6v",  "glm-4.1v", "glm-5.4",  "gpt-4o",  "gpt-4.1",  "gpt-4.5",   "gpt-5",     "o3",     "o4",
        "gemini",   "-vl",       "vl:",      "vision",   "pixtral", "llava",    "minicpm-v", "moondream", "gemma3", "qwen2.5-vl",
        "qwen3-vl", "qwen2.5vl", "qwen3vl",  "internvl", "cogvlm",  "florence",
    };
    for (yes_marks) |m| if (std.mem.indexOf(u8, name, m) != null) return .yes;
    // 明确不支持的（本地常见纯文本家族）。
    const no_marks = [_][]const u8{
        "qwen3-coder", "qwen2.5-coder", "codegeex", "gemma2",  "deepseek-coder", "deepseek-r1",
        "llama3.2",    "llama3.1",      "llama3",   "mistral", "phi-3",          "phi-4",
        "qwen2.5",     "qwen3",         "nemotron", "smollm",
    };
    for (no_marks) |m| if (std.mem.indexOf(u8, name, m) != null) return .no;
    return .unknown;
}

test "imageSupport: known vision / text-only families, unknown for the rest (2026-12-16)" {
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("glm-5.4", .openai));
    // glm-5.3 实测不收图（网关回 1210 "content.type 取值范围 ['text']"）：不能按 glm-5 一刀切。
    try std.testing.expectEqual(ImageSupport.unknown, imageSupport("glm-5.3", .openai));
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("glm-4.6v", .openai));
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("gpt-4o", .openai));
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("qwen2.5vl:7b", .ollama));
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("llava:7b", .ollama));
    try std.testing.expectEqual(ImageSupport.yes, imageSupport("claude-sonnet-4-6", .claude));
    try std.testing.expectEqual(ImageSupport.no, imageSupport("freehuntx/qwen3-coder:14b", .ollama));
    try std.testing.expectEqual(ImageSupport.no, imageSupport("qwen2.5-coder:7b", .ollama));
    try std.testing.expectEqual(ImageSupport.no, imageSupport("codegeex4:latest", .ollama));
    try std.testing.expectEqual(ImageSupport.no, imageSupport("mannix/gemma2-9b:q6_k", .ollama));
    try std.testing.expectEqual(ImageSupport.unknown, imageSupport("some-custom-model", .openai));
}

/// 有效上下文窗口（2026-12-15）：settings.context_window > 0 时优先于静态表
/// ——用户显式配置的窗口永远最准。repl.effectiveContextCeiling 是同一口径的
/// 早期实现（显示 / 压缩梯子），Ollama 请求的 `num_ctx` 也从这里取：两端的
/// 窗口一致，服务端才不会在 ziv 的压缩线之前悄悄截掉开头。
pub fn effectiveContextWindow(model: []const u8, backend: anytype, settings_window: u32) u32 {
    if (settings_window > 0) return settings_window;
    return contextEstimate(model, backend);
}

/// Model capability tier (T2.1): gates the memory flywheel's auxiliary
/// LLM calls — weak/local models produce noise insights that poison the
/// next session's injected memories (defect ⑧).
pub const CapabilityTier = enum {
    full, // strong tool-use model: LLM extraction allowed
    flash, // fast/cheap tier: heuristics only, no LLM insights
    local, // ollama & friends: heuristics only, lean budgets
};

pub fn capabilityTier(model: []const u8, backend: anytype) CapabilityTier {
    if (backend == .ollama) return .local;
    var buf: [128]u8 = undefined;
    if (model.len > buf.len) return .full; // absurd name: default, no assert panic
    const name = std.ascii.lowerString(&buf, model);
    const flash_markers = [_][]const u8{ "flash", "mini", "haiku", "lite", "small", "turbo" };
    for (flash_markers) |m| {
        if (std.mem.indexOf(u8, name, m) != null) return .flash;
    }
    return .full;
}

fn isContextOverflowBody(body: []const u8) bool {
    const markers = [_][]const u8{
        "context length",  "context window", "maximum context", "too long",
        "too many tokens", "token limit",    "input length",
        "最大",
    };
    for (markers) |m| {
        if (containsIgnoreCase(body, m)) return true;
    }
    return false;
}

/// ASCII case-insensitive substring search (std has no such helper in 0.17).
/// Non-ASCII bytes compare verbatim, so UTF-8 needles work byte-wise.
pub fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(haystack[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return true;
    }
    return false;
}

test "isContextOverflowBody recognizes gateway overflow wording" {
    try std.testing.expect(isContextOverflowBody("This model's maximum context length is 8192 tokens"));
    try std.testing.expect(isContextOverflowBody("{\"error\":{\"message\":\"prompt is too long: 200000 tokens > 128000 maximum\"}}"));
    try std.testing.expect(isContextOverflowBody("{\"error\":{\"message\":\"输入长度超出模型最大限制\"}}"));
    // A structural rejection must not be misread as overflow.
    try std.testing.expect(!isContextOverflowBody("{\"error\":{\"message\":\"Invalid parameter: messages with role 'tool'\"}}"));
}

pub const ProviderVTable = struct {
    complete_fn: *const fn (*anyopaque, []const Message, CompleteOptions) anyerror!CompleteResponse,
    stream_fn: *const fn (*anyopaque, []const Message, CompleteOptions, ?*anyopaque, *const StreamCallback) anyerror!void,
    count_tokens_fn: ?*const fn (*anyopaque, []const u8) anyerror!u32,
    supports_tool_use_fn: *const fn (*anyopaque) bool,
    supports_streaming_fn: *const fn (*anyopaque) bool,
    deinit_fn: *const fn (*anyopaque) void,
};

pub const StreamCallback = fn (?*anyopaque, StreamEvent) anyerror!void;

pub const Provider = struct {
    ptr: *anyopaque,
    vtable: *const ProviderVTable,

    pub fn complete(self: Provider, messages: []const Message, opts: CompleteOptions) anyerror!CompleteResponse {
        // Fresh error-detail per request: an error that sets no detail of
        // its own must surface "no reason" — never the previous request's.
        clearErrorDetail();
        return self.vtable.complete_fn(self.ptr, messages, opts);
    }

    pub fn stream(self: Provider, messages: []const Message, opts: CompleteOptions, ctx: ?*anyopaque, cb: *const StreamCallback) anyerror!void {
        clearErrorDetail();
        return self.vtable.stream_fn(self.ptr, messages, opts, ctx, cb);
    }

    pub fn countTokens(self: Provider, text: []const u8) anyerror!u32 {
        if (self.vtable.count_tokens_fn) |fn_ptr| {
            return fn_ptr(self.ptr, text);
        }
        // Char-class-aware estimate (CJK-aware) — see util/tokens.zig.
        return @import("../util/tokens.zig").estimateTokens(text);
    }

    pub fn supportsToolUse(self: Provider) bool {
        return self.vtable.supports_tool_use_fn(self.ptr);
    }

    pub fn supportsStreaming(self: Provider) bool {
        return self.vtable.supports_streaming_fn(self.ptr);
    }

    pub fn deinit(self: Provider) void {
        self.vtable.deinit_fn(self.ptr);
    }
};
