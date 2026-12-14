/// Auto-mode classifier — decides whether to allow or block tool use.
/// Uses rule-based fast path + LLM fallback for ambiguous cases.
const std = @import("std");
const registry = @import("registry.zig");
const llm = @import("../llm/mod.zig");
const time_mod = @import("../util/time.zig");
const logger = @import("../util/log.zig");

pub const ClassifierResult = union(enum) {
    allow,
    block: struct {
        reason: []const u8,
    },
};

/// Safe tools that are always allowed in auto mode (no classifier needed).
/// (TaskGet was removed: no such tool exists in the registry.)
pub const auto_safe_tools = [_][]const u8{
    "FileRead",
    "Glob",
    "Grep",
    "ToolSearch",
    "TaskList",
};

/// Check if a tool is in the auto-allow safe list.
pub fn isAutoSafe(tool_name: []const u8) bool {
    for (auto_safe_tools) |safe| {
        if (std.mem.eql(u8, safe, tool_name)) return true;
    }
    return false;
}

/// Rule-based classification (fast path, no LLM needed).
pub fn classify(
    tool: *const registry.ToolDefinition,
    input: std.json.Value,
) ClassifierResult {
    if (isAutoSafe(tool.name)) return .allow;
    if (tool.isReadOnly(input)) return .allow;
    if (tool.isDestructive(input)) {
        return .{ .block = .{ .reason = "destructive operation" } };
    }
    return .allow;
}

/// LLM-augmented classifier for auto mode.
/// Uses rule-based check for clear cases, asks LLM for ambiguous non-destructive writes.
pub const LLMClassifier = struct {
    allocator: std.mem.Allocator,
    provider: llm.Provider,
    /// Scopes the verdict cache: switching models starts a fresh verdict
    /// history instead of replaying the previous model's decisions.
    model_name: []const u8 = "",
    /// 裁决调用的推理强度（effort.auxEffort：一律 low；null = 不发参数）。
    /// ALLOW/BLOCK 一个词的回答不需要推理；不带时思考型模型把 50 的输出
    /// 上限全烧在思考上，正文为空——裁决拿不到答案，按失败上抛（调用方：
    /// 交互的问用户、无头的拒）。
    effort: ?llm.provider.ReasoningEffort = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, provider: llm.Provider, model_name: []const u8) Self {
        return .{ .allocator = allocator, .provider = provider, .model_name = model_name };
    }

    pub fn classify(self: *Self, tool: *const registry.ToolDefinition, input: std.json.Value) !ClassifierResult {
        // Fast path: rule-based classification
        if (isAutoSafe(tool.name)) return .allow;
        if (tool.isReadOnly(input)) return .allow;
        if (tool.isDestructive(input)) {
            return .{ .block = .{ .reason = "destructive operation" } };
        }

        // Ambiguous: non-destructive write — ask LLM
        //
        // 2026-12-14（TODO P60 B1）：失败**不再放行**。此前是 `catch .allow`——
        // 网关出错、没有分类模型、回复没法用，灰区写操作就不经判断直接执行；
        // 而 ask.zig 权限门里那句"失败就问用户"因为这里永不报错，从来走不到。
        // 现在错误上抛，由调用方决定：交互的权限门转去问用户，无头的调用方
        // （子代理 / -p）本来就没有分类器、落到 ask 即拒绝。
        return self.classifyViaLLM(tool, input);
    }

    fn classifyViaLLM(self: *Self, tool: *const registry.ToolDefinition, input: std.json.Value) !ClassifierResult {
        // Serialize input to JSON for the prompt (and the cache key)
        const input_str = std.json.Stringify.valueAlloc(self.allocator, input, .{}) catch "{}";
        defer self.allocator.free(input_str);

        // Verdict cache. The permission gate runs serially in agent-loop
        // phase 1 (parallel batches only execute already-approved calls),
        // so no lock is needed; entries are process-lifetime. This is the
        // classifier's latency fix: auto mode used to block on a full LLM
        // round trip for EVERY ask-level call, including exact repeats of
        // one the user just saw.
        {
            const cached = verdictCacheGet(tool.name, self.model_name, input_str);
            if (cached) |v| {
                logger.notice("classifier(auto): cache hit for {s} -> {s}", .{ tool.name, if (v.allow) "allow" else "block" });
                return if (v.allow) .allow else .{ .block = .{ .reason = v.reason } };
            }
        }

        const prompt = try self.allocator.print(
            \\You are a tool safety classifier. Respond with exactly "ALLOW" or "BLOCK: reason".
            \\
            \\Tool: {s}
            \\Description: {s}
            \\Input: {s}
            \\
            \\Is this tool use safe? Respond with ALLOW or BLOCK.
        , .{ tool.name, tool.description, input_str });
        defer self.allocator.free(prompt);

        var content_blocks = [_]llm.ContentBlock{.{ .text = prompt }};
        const messages = [_]llm.Message{
            .{
                .role = .user,
                .content = &content_blocks,
                .timestamp = time_mod.nowMillis(),
            },
        };

        const response = try self.provider.complete(&messages, .{
            .max_tokens = 50,
            .temperature = 0.0,
            .reasoning_effort = self.effort,
        });
        // Release the response DOM arena (the reason string is already duped
        // onto the classifier allocator below).
        defer response.free(self.allocator);

        // Find text content in response
        var response_text: ?[]const u8 = null;
        for (response.content) |block| {
            if (block == .text) {
                response_text = block.text;
                break;
            }
        }

        const text = response_text orelse return error.NoClassifierText;

        // 答复里既没有 BLOCK 也没有 ALLOW（答非所问、被内容过滤、只回了一句
        // 客套）= 没拿到裁决，同样按失败上抛——不猜。
        const verdict = verdictFromText(text) orelse return error.UnparseableVerdict;
        // `reason` points into the response DOM — it dies with the deferred
        // response.free(), so the cache stores its own copy and a miss returns
        // a dupe on self.allocator.
        const allow = verdict.allow;
        const reason = verdict.reason;

        verdictCachePut(tool.name, self.model_name, input_str, .{ .allow = allow, .reason = reason });

        if (allow) return .allow;
        // The cache now owns the reason copy — read it back so the returned
        // block reason never needs its own allocation (and never dangles).
        // If caching was skipped (oversized input), fall back to a literal.
        if (verdictCacheGet(tool.name, self.model_name, input_str)) |v| {
            return .{ .block = .{ .reason = v.reason } };
        }
        return .{ .block = .{ .reason = "LLM classified as unsafe" } };
    }
};

/// 分类模型那一句话答复 → 裁决。null = 没拿到裁决（既没有 BLOCK 也没有
/// ALLOW：答非所问、内容过滤、空话）。`reason` 指进 `text`。
pub fn verdictFromText(text: []const u8) ?struct { allow: bool, reason: []const u8 } {
    // 只认**开头的那一个词**（大小写不敏感；前面的空白、引号、Markdown 强调号
    // 不算）。此前是在全文里找子串：`NOT ALLOWED: …`、`DISALLOW` 含 "ALLOW"
    // 被读成放行并进缓存，小写的 allow / block 两边都不认（2026-12-14 审查）。
    var t = std.mem.trim(u8, text, " \t\r\n`*_#>-");
    if (std.mem.indexOfAny(u8, t, "\r\n")) |nl| t = t[0..nl];
    if (startsWithWordCi(t, "block")) {
        const rest = t["block".len..];
        const colon = std.mem.indexOfScalar(u8, rest, ':');
        const reason: []const u8 = blk: {
            if (colon) |cp| {
                const r = std.mem.trim(u8, rest[cp + 1 ..], " \t\r\n");
                if (r.len > 0) break :blk r;
            }
            break :blk "LLM classified as unsafe";
        };
        return .{ .allow = false, .reason = reason };
    }
    if (startsWithWordCi(t, "allow")) return .{ .allow = true, .reason = "" };
    return null;
}

/// `s` 是否以 `word` 开头且后面不是字母（`allowance` 这种不算裁决）。
fn startsWithWordCi(s: []const u8, word: []const u8) bool {
    if (s.len < word.len) return false;
    for (word, 0..) |c, i| {
        if (std.ascii.toLower(s[i]) != c) return false;
    }
    return s.len == word.len or !std.ascii.isAlphabetic(s[word.len]);
}

/// Process-lifetime verdict cache (see classifyViaLLM). The reason string is
/// cache-owned and outlives the ClassifierResult — callers only print it.
const Verdict = struct {
    allow: bool,
    reason: []const u8,
};

var verdict_cache: std.StringHashMapUnmanaged(Verdict) = .empty;
/// Fixed allocator so cached entries never entangle with a caller's
/// testing.allocator (leak detector ignores smp).
const cache_alloc = std.heap.c_allocator;

fn verdictCacheGet(tool: []const u8, model: []const u8, input_json: []const u8) ?Verdict {
    var key_buf: [640]u8 = undefined;
    const key = cacheKey(&key_buf, tool, model, input_json) orelse return null;
    return verdict_cache.get(key);
}

fn verdictCachePut(tool: []const u8, model: []const u8, input_json: []const u8, v: Verdict) void {
    var key_buf: [640]u8 = undefined;
    const key = cacheKey(&key_buf, tool, model, input_json) orelse return; // oversized input: skip caching
    const owned_key = cache_alloc.dupe(u8, key) catch return;
    const owned_reason = cache_alloc.dupe(u8, if (v.reason.len > 128) v.reason[0..128] else v.reason) catch {
        cache_alloc.free(owned_key);
        return;
    };
    verdict_cache.put(cache_alloc, owned_key, .{ .allow = v.allow, .reason = owned_reason }) catch {
        cache_alloc.free(owned_key);
        cache_alloc.free(owned_reason);
    };
}

fn cacheKey(buf: []u8, tool: []const u8, model: []const u8, input_json: []const u8) ?[]const u8 {
    if (tool.len + 1 + model.len + 1 + input_json.len > buf.len) return null;
    var n: usize = 0;
    @memcpy(buf[n..][0..tool.len], tool);
    n += tool.len;
    buf[n] = 0;
    n += 1;
    @memcpy(buf[n..][0..model.len], model);
    n += model.len;
    buf[n] = 0;
    n += 1;
    @memcpy(buf[n..][0..input_json.len], input_json);
    n += input_json.len;
    return buf[0..n];
}

test "classifier safe tools" {
    try std.testing.expect(isAutoSafe("FileRead"));
    try std.testing.expect(isAutoSafe("Grep"));
    try std.testing.expect(!isAutoSafe("Bash"));
}

test "classifier blocks destructive" {
    var cmd_obj: std.json.ObjectMap = .empty;
    defer cmd_obj.deinit(std.testing.allocator);
    try cmd_obj.put(std.testing.allocator, "command", .{ .string = "rm -rf /" });
    const result = classify(&registry.bash_tool, .{ .object = cmd_obj });
    switch (result) {
        .block => {},
        else => return error.ExpectedBlock,
    }
}

test "verdict text: ALLOW / BLOCK: reason / off-topic replies are not verdicts (2026-12-14)" {
    const allow = verdictFromText("ALLOW").?;
    try std.testing.expect(allow.allow);
    const block = verdictFromText("BLOCK: writes outside the project").?;
    try std.testing.expect(!block.allow);
    try std.testing.expectEqualStrings("writes outside the project", block.reason);
    // 只有 BLOCK 没有理由。
    try std.testing.expectEqualStrings("LLM classified as unsafe", verdictFromText("BLOCK").?.reason);
    // 答非所问：不是裁决——调用方按"分类器失败"处理（问用户），不猜。
    try std.testing.expect(verdictFromText("I am not sure what you mean.") == null);
    try std.testing.expect(verdictFromText("") == null);
    try std.testing.expect(verdictFromText("Sorry, I can't help with that.") == null);
    // 否定句不是放行；小写也算；"Decision: ALLOW" 不是开头一个词，不认。
    try std.testing.expect(verdictFromText("NOT ALLOWED: writes outside the project") == null);
    try std.testing.expect(verdictFromText("DISALLOW") == null);
    try std.testing.expect(verdictFromText("allow").?.allow);
    try std.testing.expect(!verdictFromText("block: rm -rf").?.allow);
    try std.testing.expect(verdictFromText("  **ALLOW**").?.allow);
    try std.testing.expect(verdictFromText("Decision: ALLOW") == null);
}

test "a failing classifier propagates the failure instead of allowing (2026-12-14)" {
    // 灰区写操作 + 分类模型不可达（死端口）：必须是错误，由权限门转去问用户。
    // 此前这里是 `catch .allow`——网关抖动的几秒里，写操作不经判断直接执行。
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    var storage: @import("../llm/openai.zig").OpenAIProvider = @import("../llm/openai.zig").OpenAIProvider.init(a, io_state.io(), .{
        .api_key = "test-key",
        .model = "mock-model",
        .base_url = "http://127.0.0.1:1/v1",
    });
    var lc = LLMClassifier.init(alloc, storage.toProvider(), "mock-model");
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(alloc);
    try input.put(alloc, "path", .{ .string = "notes.txt" });
    try input.put(alloc, "content", .{ .string = "hello" });
    if (lc.classify(&registry.file_write_tool, .{ .object = input })) |result| {
        // 走到这里 = 失败被吞成了放行。
        switch (result) {
            .allow => return error.ClassifierFailureWasAllowed,
            .block => {},
        }
    } else |_| {}
}

test "verdict cache roundtrip and key separation" {
    verdictCachePut("FileWrite", "glm-4.6", "{\"path\":\"a\"}", .{ .allow = false, .reason = "nope" });
    const hit = verdictCacheGet("FileWrite", "glm-4.6", "{\"path\":\"a\"}").?;
    try std.testing.expect(!hit.allow);
    try std.testing.expectEqualStrings("nope", hit.reason);
    // Same tool, different input → miss; different tool → miss; different
    // model → miss (model switch re-judges).
    try std.testing.expect(verdictCacheGet("FileWrite", "glm-4.6", "{\"path\":\"b\"}") == null);
    try std.testing.expect(verdictCacheGet("FileEdit", "glm-4.6", "{\"path\":\"a\"}") == null);
    try std.testing.expect(verdictCacheGet("FileWrite", "claude-x", "{\"path\":\"a\"}") == null);
}
