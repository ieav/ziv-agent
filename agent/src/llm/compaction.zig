/// Message compaction — three strategies for freeing context window:
///   - `phi_condense` (truncation): drop the oldest messages down to the φ
///     target, keeping the system prompt. Pure math + history surgery, no
///     LLM call — lives in turn/history.zig (compactHistoryImpl,
///     maybeCompact, /compact phi).
///   - `summarize` (Claude-style): the LLM summarizes the conversation and
///     the summary replaces the history, so context is condensed instead of
///     dropped. This module provides the summary instruction and transcript
///     renderer; the LLM call and history surgery live in turn/history.zig
///     (/compact).
///   - `hybrid` (P2, design D4): three tiers — the OLD segment is LLM-
///     summarized, the most recent K ROUNDS stay verbatim (round-anchored,
///     never split mid-exchange), and oversized tool_results in the kept
///     window are slimmed to a head + byte-count marker. The summary is no
///     longer all-or-nothing. Bounds math lives here (hybridSplit); the
///     surgery is applyHybridLayout in turn/history.zig.
/// All strategies share the φ threshold math below.
const std = @import("std");
const provider = @import("provider.zig");
const frame = @import("frame.zig");
const math_mod = @import("../math/mod.zig");

pub const CompactionStrategy = enum {
    summarize,
    phi_condense,
    /// Auto-compaction flavor since P2: φ truncation PLUS tier-3 tool-result
    /// slimming over the kept window (no LLM dependency — the emergency path
    /// must work with the gateway down).
    phi_slim,
    hybrid,

    pub fn label(self: CompactionStrategy) []const u8 {
        return switch (self) {
            .summarize => "summarize",
            .phi_condense => "phi",
            .phi_slim => "phi+slim",
            .hybrid => "hybrid",
        };
    }
};

/// Hybrid tier-2: how many trailing ROUNDS stay verbatim (a round is
/// user-anchored: the user message plus every assistant/tool message up to
/// the next user message). Roadmap acceptance: 20-round conversation keeps
/// the last 5 rounds.
pub const HYBRID_KEEP_ROUNDS: usize = 5;

/// 2026-11-09（用户报「/compact 后仍 49%」取证后的硬上界）：保留窗的
/// token 帽——5 个回合若超此体量则从尾部截短；回合数不足（单回合
/// 马拉松：几百次工具调用全在一个 round 里）时以此为兜底切出保留
/// 窗，旧段照样进摘要。原先「rounds < keep → 保留全部」对单回合
/// 马拉松等于压缩罢工。
pub const KEEP_TAIL_TOKEN_CAP: u32 = 12_000;

/// Tier-3: a tool_result larger than this is slimmed IN HISTORY to
/// TOOL_SLIM_HEAD bytes + a byte-count marker. The display layer (/last)
/// keeps full text independently — this saves request tokens only.
/// 2026-11-08 收紧（用户反馈「压完上下文还是很长」）：阈值 4 KiB→1 KiB、
/// 保留头 1024→512。显示层不受影响（/last 环、LastTools 独立持有全文）。
pub const TOOL_SLIM_THRESHOLD: usize = 1 * 1024;
pub const TOOL_SLIM_HEAD: usize = 512;

/// Marker appended to a slimmed tool_result:
/// `[截断，完整输出 N 字节 — ToolRecall 可取回全文]`。2026-11-27 起指向
/// ToolRecall（记忆修复批次 #14）：瘦身有损，但全文仍在操作日志里——此前
/// 标记只说"截断了"，模型唯一的选择是重跑。**缓冲区至少 128 字节**（中文
/// + 10 位数字约 75 B；旧标记 64 B 就够，调用方的缓冲区要跟着放大）。
pub fn toolSlimMarker(buf: []u8, original_bytes: usize) []const u8 {
    return std.mem.print(buf, "\n[截断，完整输出 {d} 字节 — ToolRecall 可取回全文]\n", .{original_bytes}) catch "";
}

/// Round-anchored three-tier split for the hybrid strategy.
/// Returns `summarize_to`: messages [1, summarize_to) form the LLM-summarized
/// old segment, [summarize_to, len) is the verbatim tail holding exactly
/// `keep_rounds` user-anchored rounds (or the whole conversation when there
/// are fewer — then 1 is returned: nothing to summarize).
/// A round anchor is a user message whose first block is TEXT: tool results
/// ride on user-role messages (Anthropic convention), and they belong to the
/// round that called the tool — the boundary therefore never separates a
/// tool_result from its tool_use across tiers.
///
/// 2026-12-10（长链路保真批）：回合锚只认真正的提示。用户角色的文本消息里
/// 还有 harness 代注入帧（计划契约 / @引用 / 后台通知）、回合中排队的补充、
/// 上一版摘要——它们此前都算一"回合"，plan 模式下说好保留 5 回合实际只剩约
/// 2.5 个。历史里带提示标记（is_prompt）时只认标记。/resume 恢复的那一段
/// 没有标记（存档不存这个字段）：第一个标记之前的消息退回结构规则，但同样
/// 排除 harness 帧与摘要消息——否则恢复的会话要重新攒满 5 个提示才压得动，
/// 攒不满就一直落 φ 截断。
pub fn hybridSplit(messages: []const provider.Message, keep_rounds: usize) usize {
    if (messages.len <= 1) return 1;
    const first_mark: usize = blk: {
        for (messages, 0..) |m, i| {
            if (m.is_prompt) break :blk i;
        }
        break :blk messages.len;
    };
    // Index of the message that starts the keep_rounds-th-from-last round.
    var rounds_seen: usize = 0;
    var acc: u32 = 0;
    var capped_start: ?usize = null; // token 帽先到时的锚点（i+1 起保留）
    var i = messages.len;
    while (i > 1) {
        i -= 1;
        const m = messages[i];
        acc += messageTokens(m);
        if (acc > KEEP_TAIL_TOKEN_CAP and capped_start == null) {
            capped_start = @min(i + 1, messages.len - 1);
        }
        if (isRoundAnchor(m, i < first_mark)) {
            rounds_seen += 1;
            if (rounds_seen == keep_rounds) {
                // A bare user message at index 0 would mean index 0 is not the
                // system prompt — still summarize from 1, never drop the head.
                const round_start = @max(i, 1);
                // 回合锚与 token 帽取更小保留窗者（帽先到 = 肥回合截短）。
                if (capped_start) |cs| return @max(round_start, backOffToolResults(messages, cs));
                return round_start;
            }
        }
    }
    // 回合数不足（单回合马拉松：几百次工具调用全在一个 round）——原先
    // 这里返回 1 = 压缩罢工。现在 token 帽兜底切窗，旧段照样进摘要；
    // 从未超帽的小历史整体保留（确实无需压缩）。
    if (capped_start) |cs| return backOffToolResults(messages, cs);
    return 1;
}

/// token 帽的切点不许落在纯 tool_result 消息上（2026-12-15）。帽在一条
/// `assistant(tool_use)` 上被冲破时 `i + 1` 正是它的结果消息，最后一条
/// 单独超帽时切点就是它自己——切出来保留窗以孤儿 tool_result 开头，前面
/// 接的是摘要的 user 消息，下一次请求 400（OpenAI：tool 消息前面没有
/// tool_calls；Claude：没有对应 tool_use 的 tool_result），而且 `/undo`
/// 够不到、直到 `/clear` 为止。往前退过结果消息和它的 `assistant(tool_use)`，
/// 保留窗以那条 assistant 开头——摘要（user）→ assistant(tool_use) →
/// user(tool_result)，两种线格式都合法，最新的大结果也保住了。
fn backOffToolResults(messages: []const provider.Message, start: usize) usize {
    var s = start;
    while (s > 1 and isPureToolResult(messages[s])) s -= 1;
    return s;
}

fn isPureToolResult(m: provider.Message) bool {
    if (m.role != .user or m.content.len == 0) return false;
    for (m.content) |b| {
        // image 兄弟块（FileRead 读图，2026-12-16）是结果的附属：算作结果消息的一部分，
        // 否则切点停在它前面、修复又不摘它——P61 #4 那类孤儿 tool_result 在带图的消息上回来。
        if (b != .tool_result and b != .image) return false;
    }
    return m.content[0] == .tool_result;
}

/// 上一版摘要消息的开头（turn/history.zig replaceHistoryWithSummary）。
pub const SUMMARY_PREFIX = "Here is a summary of the conversation so far:";

/// 这条 user 消息是不是回合锚（见 hybridSplit）。`unmarked`：这条消息在
/// 第一个提示标记之前（没有标记的历史段）。
fn isRoundAnchor(m: provider.Message, unmarked: bool) bool {
    if (m.role != .user or m.content.len == 0 or m.content[0] != .text) return false;
    if (m.is_prompt) return true;
    if (!unmarked) return false;
    if (frame.isHarnessFrame(m)) return false;
    return !isSummaryText(m.content[0].text);
}

/// 这段文本是不是上一版摘要的开头。摘要是 user 角色的消息
/// （turn/history.zig replaceHistoryWithSummary）——凡是"用户说过的话"的地方
/// 都要把它排除掉（回合锚、压缩保留块的用户原话段、提取转录）。
pub fn isSummaryText(text: []const u8) bool {
    return std.mem.startsWith(u8, text, SUMMARY_PREFIX);
}

fn messageTokens(m: provider.Message) u32 {
    var acc2: u32 = 0;
    for (m.content) |b| switch (b) {
        // 字节/3 ≈ token 粗估（对 CJK 偏保守，帽子控制足够）。
        .text => |t| acc2 += 64 + @as(u32, @intCast(t.len / 3)),
        .tool_result => |tr| acc2 += 64 + @as(u32, @intCast(tr.content.len / 3)),
        .tool_use => |tu| acc2 += 64 + @as(u32, @intCast(jsonValueSize(tu.input) / 3)),
        else => acc2 += 16,
    };
    return acc2;
}

/// JSON Value 的字节量粗估（object/array 深度遍历，字符串按原文）。
pub fn jsonValueSize(v: std.json.Value) usize {
    return switch (v) {
        .string => |s| s.len + 2,
        .object => |o| blk: {
            var n: usize = 8;
            var it = o.iterator();
            while (it.next()) |e| n += e.key_ptr.len + jsonValueSize(e.value_ptr.*) + 4;
            break :blk n;
        },
        .array => |a| blk: {
            var n: usize = 4;
            for (a.items) |it| n += jsonValueSize(it) + 2;
            break :blk n;
        },
        else => 8,
    };
}

pub const CompactionResult = union(enum) {
    compacted: struct {
        messages_removed: usize,
        tokens_saved: u32,
    },
    no_change,
};

/// Check if compaction is needed based on phi threshold (61.8%).
pub fn needsCompaction(current_tokens: u32, max_tokens: u32) bool {
    const threshold = math_mod.condensationTarget(@as(usize, max_tokens));
    return current_tokens > @as(u32, @intCast(threshold));
}

/// Calculate how many messages to keep using phi condensation target.
pub fn condensationTarget(message_count: usize) usize {
    return math_mod.condensationTarget(message_count);
}

/// System instruction for the summarize strategy (/compact). The summary
/// REPLACES the conversation, so it must carry everything needed to
/// continue the work without the original messages.
pub const SUMMARY_INSTRUCTION =
    \\You are a precise conversation summarizer. Summarize the conversation below so that work can continue with the summary alone, in place of the full history. Respond in the conversation's dominant language. Use exactly these numbered sections:
    \\
    \\1. Primary Request and Intent:
    \\2. Key Technical Concepts:
    \\3. Files and Code Sections:
    \\4. Errors and fixes:
    \\5. Problem Solving:
    \\6. Pending Tasks:
    \\7. Current Work:
    \\8. Optional Next Step:
    \\
    \\Be specific and information-dense: exact file paths, commands, APIs, decisions and their reasons, and concrete results. Prefer facts over prose. Do not preface the summary with any commentary.
    \\
    \\Length budget: at most ~600 words total. Compress aggressively — the summary REPLACES the history, and a bloated summary defeats its own purpose. Cut anything the next step does not strictly need.
;

/// Render conversation messages as a role-labeled transcript for the
/// summarizer. Thinking blocks are omitted (internal reasoning); tool_use
/// and tool_result blocks render inline so tool activity survives compaction.
/// Caller owns the returned slice.
pub fn renderTranscript(alloc: std.mem.Allocator, messages: []const provider.Message) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const pw = &aw.writer;
    for (messages) |msg| {
        const label = switch (msg.role) {
            .system => "system",
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
        };
        for (msg.content) |block| {
            switch (block) {
                .text => |t| try pw.print("[{s}] {s}\n", .{ label, t }),
                .thinking => {},
                .tool_use => |tu| {
                    const input_json = std.json.Stringify.valueAlloc(alloc, tu.input, .{}) catch "{}";
                    defer alloc.free(input_json);
                    try pw.print("[{s}] calls tool {s} {s}\n", .{ label, tu.name, input_json });
                },
                .tool_result => |tr| {
                    const tag: []const u8 = if (tr.is_error) "tool error" else "tool result";
                    try pw.print("[{s}] {s}\n", .{ tag, tr.content });
                },
                // 摘要请求不带图：转录里留一行说明，让模型知道这里有过图。
                .image => |img| try pw.print("[{s}] [image{s}{s}]\n", .{ label, if (img.source.len > 0) ": " else "", img.source }),
            }
        }
    }
    var list = aw.toArrayList();
    return list.toOwnedSlice(alloc);
}

test "needsCompaction" {
    // Below phi threshold (61.8%)
    try std.testing.expect(!needsCompaction(500, 1000));
    // Above phi threshold
    try std.testing.expect(needsCompaction(700, 1000));
}

test "condensationTarget" {
    try std.testing.expectEqual(@as(usize, 61), condensationTarget(100));
    try std.testing.expectEqual(@as(usize, 618), condensationTarget(1000));
}

test "hybridSplit locks the three-tier boundaries" {
    const alloc = std.testing.allocator;
    // 20 rounds, 3 messages each: [sys] then per round (user-text, assistant,
    // user-tool_result). sys occupies index 0; round r's user msg sits at
    // 1 + 3r. Keeping the last 5 rounds must split exactly on round 16's
    // user message: 1 + 3*15 = 46.
    const text_blocks = try alloc.alloc(provider.ContentBlock, 1);
    defer alloc.free(text_blocks);
    text_blocks[0] = .{ .text = "x" };
    const tr_blocks = try alloc.alloc(provider.ContentBlock, 1);
    defer {
        alloc.free(@constCast(tr_blocks[0].tool_result.tool_use_id));
        alloc.free(@constCast(tr_blocks[0].tool_result.content));
        alloc.free(tr_blocks);
    }
    tr_blocks[0] = .{ .tool_result = .{
        .tool_use_id = @constCast(try alloc.dupe(u8, "t0")),
        .content = @constCast(try alloc.dupe(u8, "r")),
    } };
    var msgs: [61]provider.Message = undefined;
    msgs[0] = .{ .role = .system, .content = text_blocks, .timestamp = 0 };
    for (1..61) |i| {
        msgs[i] = .{
            .role = if (i % 3 == 1) .user else if (i % 3 == 2) .assistant else .user,
            .content = if (i % 3 == 0) tr_blocks else text_blocks,
            .timestamp = 0,
        };
    }
    try std.testing.expectEqual(@as(usize, 46), hybridSplit(&msgs, 5));

    // ≤ keep_rounds rounds 且不超 token 帽：保留全部（确实小）。
    try std.testing.expectEqual(@as(usize, 1), hybridSplit(msgs[0..1], 5));
    try std.testing.expectEqual(@as(usize, 1), hybridSplit(msgs[0..13], 5)); // 4 rounds
    // Round anchor must NOT be a tool-result user message: cutting before
    // round 20's text user message leaves round 19's tool message as the
    // last user-role message — the split still lands on a TEXT user message.
    try std.testing.expectEqual(@as(usize, 43), hybridSplit(msgs[0..58], 5));
}

test "hybridSplit: fat single-round marathon no longer refuses to compact (2026-11-09)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    // 单回合马拉松：sys + user + N 条大 result（每条 ~6KB → token 超 12K 帽）。
    // 旧行为：rounds(1) < 5 → 返回 1 = 压缩罢工。新行为：token 帽兜底
    // 切窗，返回 >1 的锚点（旧段可进摘要）。
    const text_blocks = try alloc.alloc(provider.ContentBlock, 1);
    text_blocks[0] = .{ .text = "marathon" };
    const fat = try alloc.alloc(u8, 6 * 1024);
    @memset(fat, 'x');
    var msgs: std.ArrayList(provider.Message) = .empty;
    try msgs.append(alloc, .{ .role = .system, .content = text_blocks, .timestamp = 0 });
    try msgs.append(alloc, .{ .role = .user, .content = text_blocks, .timestamp = 0, .is_prompt = true });
    // 真实形状：每次工具调用是 assistant(tool_use) + user(tool_result) 一对
    // （2026-12-15 之前这里是 12 条连着的 tool_result，中间没有 assistant）。
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        const ub = try alloc.alloc(provider.ContentBlock, 1);
        ub[0] = .{ .tool_use = .{ .id = "t", .name = "FileRead", .input = .null } };
        try msgs.append(alloc, .{ .role = .assistant, .content = ub, .timestamp = 0 });
        const tb = try alloc.alloc(provider.ContentBlock, 1);
        tb[0] = .{ .tool_result = .{ .tool_use_id = "t", .content = fat } };
        try msgs.append(alloc, .{ .role = .user, .content = tb, .timestamp = 0 });
    }
    const split = hybridSplit(msgs.items, 5);
    try std.testing.expect(split > 1); // 不再罢工
    try std.testing.expect(split < msgs.items.len); // 保留窗非空
    // 保留窗体量有界：帽 12K tokens，12 条 6KB（每条 ~2.1K tokens）全量必超帽
    // ——保留窗只装得下尾部几对。
    var tail_tok: u32 = 0;
    for (msgs.items[split..]) |m| tail_tok += messageTokens(m);
    try std.testing.expect(tail_tok <= KEEP_TAIL_TOKEN_CAP + 200);
}

test "hybridSplit: the token cap never orphans a tool_result (2026-12-15)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = [_]provider.ContentBlock{.{ .text = "x" }};
    const small_res = [_]provider.ContentBlock{.{ .tool_result = .{ .tool_use_id = "t", .content = "ok" } }};

    const pair = struct {
        fn call(alloc: std.mem.Allocator, input: std.json.Value) provider.Message {
            const b = alloc.alloc(provider.ContentBlock, 1) catch unreachable;
            b[0] = .{ .tool_use = .{ .id = "t", .name = "FileRead", .input = input } };
            return .{ .role = .assistant, .content = b, .timestamp = 0 };
        }
        fn result(alloc: std.mem.Allocator, body: []const u8) provider.Message {
            const b = alloc.alloc(provider.ContentBlock, 1) catch unreachable;
            b[0] = .{ .tool_result = .{ .tool_use_id = "t", .content = body } };
            return .{ .role = .user, .content = b, .timestamp = 0 };
        }
    };

    // 形状一：6 个普通回合 + 最后一轮一次 46 KiB 的 FileRead（读上限）。
    // 帽在倒数第三条（薄 assistant）上被冲破 → 旧切点 i+1 是倒数第二条
    // tool_result：保留窗以孤儿开头。
    {
        var msgs: std.ArrayList(provider.Message) = .empty;
        try msgs.append(a, .{ .role = .system, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0 });
        var r: usize = 0;
        while (r < 7) : (r += 1) {
            try msgs.append(a, .{ .role = .user, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0, .is_prompt = true });
            const big = if (r == 6) blk: {
                const buf = a.alloc(u8, 46 * 1024) catch unreachable;
                @memset(buf, 'x');
                break :blk buf;
            } else "ok";
            try msgs.append(a, pair.call(a, .null));
            try msgs.append(a, pair.result(a, big));
        }
        const split = hybridSplit(msgs.items, 5);
        try std.testing.expect(split > 1 and split < msgs.items.len);
        // 保留窗不以孤儿 tool_result 开头；以 assistant 开头的话必须带 tool_use
        // （摘要 user → assistant(tool_use) → user(tool_result) 是合法线格式）。
        try std.testing.expect(!isPureToolResult(msgs.items[split]));
        if (msgs.items[split].role == .assistant) {
            var has_use = false;
            for (msgs.items[split].content) |b| {
                if (b == .tool_use) has_use = true;
            }
            try std.testing.expect(has_use);
        }
        // 最新那条大结果在保留窗里（不是靠丢掉它换来的合法）。
        try std.testing.expect(msgs.items[split + 1].content[0].tool_result.content.len == 46 * 1024);
    }

    // 形状二：10 个回合，每次 FileWrite 的参数 ~9 KiB（帽在 assistant 上冲破，
    // 旧切点是它后面的结果消息）。
    {
        var msgs: std.ArrayList(provider.Message) = .empty;
        try msgs.append(a, .{ .role = .system, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0 });
        const body = blk: {
            const buf = a.alloc(u8, 9 * 1024) catch unreachable;
            @memset(buf, 'y');
            break :blk buf;
        };
        var r: usize = 0;
        while (r < 10) : (r += 1) {
            try msgs.append(a, .{ .role = .user, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0, .is_prompt = true });
            var input: std.json.ObjectMap = .empty;
            input.put(a, "path", .{ .string = "f.txt" }) catch unreachable;
            input.put(a, "content", .{ .string = body }) catch unreachable;
            try msgs.append(a, pair.call(a, .{ .object = input }));
            try msgs.append(a, pair.result(a, "ok"));
        }
        const split = hybridSplit(msgs.items, 5);
        try std.testing.expect(split > 1 and split < msgs.items.len);
        try std.testing.expect(!isPureToolResult(msgs.items[split]));
        if (msgs.items[split].role == .assistant) {
            var has_use = false;
            for (msgs.items[split].content) |b| {
                if (b == .tool_use) has_use = true;
            }
            try std.testing.expect(has_use);
        }
    }

    // 退化形状（保留原测试之外的一个边界）：只有 system + 提问 + 一条超帽的
    // 结果、没有 assistant——退到底也不越过 index 1。
    {
        var msgs: std.ArrayList(provider.Message) = .empty;
        try msgs.append(a, .{ .role = .system, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0 });
        try msgs.append(a, .{ .role = .user, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0, .is_prompt = true });
        const big = blk: {
            const buf = a.alloc(u8, 46 * 1024) catch unreachable;
            @memset(buf, 'x');
            break :blk buf;
        };
        try msgs.append(a, pair.result(a, big));
        _ = small_res;
        try std.testing.expectEqual(@as(usize, 1), hybridSplit(msgs.items, 5));
    }
}

test "hybridSplit: only real prompts are round anchors (2026-12-10)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = [_]provider.ContentBlock{.{ .text = "x" }};
    // 七个真实回合；其中 plan 模式式的回合里，提示后面跟着 harness 帧
    // （计划契约、@引用、后台通知）与排队的补充——都不是回合起点。
    var msgs: std.ArrayList(provider.Message) = .empty;
    try msgs.append(a, .{ .role = .system, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0 });
    var r: usize = 0;
    while (r < 7) : (r += 1) {
        try msgs.append(a, .{ .role = .user, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0, .is_prompt = true });
        if (r == 5) {
            // 上一版摘要 + 计划契约帧 + @引用帧 + 排队补充：旧实现各算一回合。
            const filler = [_][]const u8{
                SUMMARY_PREFIX ++ "\n\n1. Primary Request: …",
                "<system-reminder>\nPlan mode contract … present the plan via plan_approve instead.\n</system-reminder>",
                "<system-reminder>\n@src/app.ts\nimport x from './config.json'\n</system-reminder>",
                "also update the docs please",
            };
            for (filler) |f| {
                const b = try a.alloc(provider.ContentBlock, 1);
                b[0] = .{ .text = f };
                try msgs.append(a, .{ .role = .user, .content = b, .timestamp = 0 });
            }
        }
        try msgs.append(a, .{ .role = .assistant, .content = a.dupe(provider.ContentBlock, &text) catch unreachable, .timestamp = 0 });
    }
    // 保留最近 3 个回合：锚在倒数第 3 个提示上。旧实现把第 5 回合里的四条
    // user 文本各算一回合——锚点落进那个回合内部（保留窗缩水）。
    var prompt_idx: [7]usize = undefined;
    var n: usize = 0;
    for (msgs.items, 0..) |m, i| {
        if (m.is_prompt) {
            prompt_idx[n] = i;
            n += 1;
        }
    }
    const want = prompt_idx[7 - 3];
    try std.testing.expectEqual(want, hybridSplit(msgs.items, 3));
    // 没有标记的历史（/resume 恢复的旧会话）：退回结构规则，harness 帧与摘要
    // 仍不算回合——四条 filler 里只有排队的补充「also update the docs」算一个
    // 锚（没有标记时它与提示分不开），锚点因此比有标记时早一个位置。
    const unmarked = try a.dupe(provider.Message, msgs.items);
    for (unmarked) |*m| m.is_prompt = false;
    try std.testing.expectEqual(prompt_idx[7 - 2], hybridSplit(unmarked, 3));
    // 恢复的旧会话（无标记）后面接着新会话（有标记）：前 4 个回合没标记、
    // 后 3 个有——保留最近 3 个时锚在倒数第 3 个提示上（= 恢复段的最后一回合）。
    const resumed = try a.dupe(provider.Message, msgs.items);
    for (resumed[0..prompt_idx[7 - 3]]) |*m| {
        if (m.role == .user and m.content.len > 0 and m.content[0] == .text and !frame.isHarnessFrame(m.*)) m.is_prompt = false;
    }
    // 第 5 回合里的 filler 本来就没有标记；它的提示被清掉了 → 按结构规则算一个锚。
    try std.testing.expectEqual(prompt_idx[7 - 3], hybridSplit(resumed, 3));
}

test "toolSlimMarker carries the original byte count" {
    var buf: [160]u8 = undefined;
    const m = toolSlimMarker(&buf, 16384);
    try std.testing.expect(std.mem.indexOf(u8, m, "16384") != null);
    try std.testing.expect(std.mem.indexOf(u8, m, "截断") != null);
    // 2026-11-27 起标记指向 ToolRecall；含中文，超过 64 B——调用方的缓冲区
    // 必须 >=128 B（旧尺寸会静默丢标记）。
    try std.testing.expect(std.mem.indexOf(u8, m, "ToolRecall") != null);
    try std.testing.expect(m.len > 64);
    var small: [64]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), toolSlimMarker(&small, 16384).len);
}

test "renderTranscript labels roles and includes tool activity" {
    const alloc = std.testing.allocator;

    var input_obj: std.json.ObjectMap = .empty;
    defer input_obj.deinit(alloc);
    try input_obj.put(alloc, "path", .{ .string = "/tmp/a" });

    const blocks1 = try alloc.alloc(provider.ContentBlock, 1);
    blocks1[0] = .{ .text = try alloc.dupe(u8, "read /tmp/a") };
    const blocks2 = try alloc.alloc(provider.ContentBlock, 1);
    blocks2[0] = .{ .tool_use = .{
        .id = try alloc.dupe(u8, "t1"),
        .name = try alloc.dupe(u8, "FileRead"),
        .input = .{ .object = input_obj },
    } };
    const blocks3 = try alloc.alloc(provider.ContentBlock, 2);
    blocks3[0] = .{ .thinking = try alloc.dupe(u8, "hidden reasoning") };
    blocks3[1] = .{ .tool_result = .{
        .tool_use_id = try alloc.dupe(u8, "t1"),
        .content = try alloc.dupe(u8, "file contents here"),
    } };
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = blocks1, .timestamp = 1 },
        .{ .role = .assistant, .content = blocks2, .timestamp = 2 },
        .{ .role = .user, .content = blocks3, .timestamp = 3 },
    };

    const out = try renderTranscript(alloc, &msgs);
    defer alloc.free(out);

    try std.testing.expect(std.mem.indexOf(u8, out, "[user] read /tmp/a\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[assistant] calls tool FileRead {\"path\":\"/tmp/a\"}\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[tool result] file contents here\n") != null);
    // Thinking blocks must not leak into the transcript.
    try std.testing.expect(std.mem.indexOf(u8, out, "hidden reasoning") == null);

    alloc.free(blocks1[0].text);
    alloc.free(blocks1);
    alloc.free(blocks2[0].tool_use.id);
    alloc.free(blocks2[0].tool_use.name);
    alloc.free(blocks2);
    alloc.free(blocks3[0].thinking);
    alloc.free(blocks3[1].tool_result.tool_use_id);
    alloc.free(blocks3[1].tool_result.content);
    alloc.free(blocks3);
}

test "backOffToolResults: a [tool_result, image] message counts as the result message (2026-12-16 审查)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var in: std.json.ObjectMap = .empty;
    try in.put(a, "path", .{ .string = "x.png" });
    const msgs = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "q" }}, .timestamp = 0 },
        .{ .role = .assistant, .content = &.{.{ .tool_use = .{ .id = "c1", .name = "FileRead", .input = .{ .object = in } } }}, .timestamp = 0 },
        // FileRead 读图：tool_result 后面跟一个 image 兄弟块。
        .{ .role = .user, .content = &.{ .{ .tool_result = .{ .tool_use_id = "c1", .content = "[image attached]" } }, .{ .image = .{ .media_type = .jpeg, .data = "jpg" } } }, .timestamp = 0 },
        .{ .role = .user, .content = &.{.{ .text = "later" }}, .timestamp = 0 },
    };
    try std.testing.expect(isPureToolResult(msgs[2]));
    // 切点落在这条消息上：往前退过它和它的 assistant(tool_use)。
    try std.testing.expectEqual(@as(usize, 1), backOffToolResults(&msgs, 2));
    // 只有图、没有 tool_result 的消息不是结果消息。
    const img_only = [_]provider.Message{
        .{ .role = .user, .content = &.{.{ .text = "q" }}, .timestamp = 0 },
        .{ .role = .user, .content = &.{.{ .image = .{ .media_type = .jpeg, .data = "jpg" } }}, .timestamp = 0 },
    };
    try std.testing.expect(!isPureToolResult(img_only[1]));
}
