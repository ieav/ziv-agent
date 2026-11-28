/// Memory extraction — extracts memorable facts from conversations.
/// Uses φ condensation to keep only the most valuable knowledge.
const std = @import("std");
const math = @import("../math/mod.zig");
const types = @import("types.zig");

pub const ExtractedFact = struct {
    content: []const u8,
    fact_type: FactType,
    importance: f64, // 0-1
};

pub const FactType = enum {
    user_preference,
    technical_fact,
    project_context,
    error_solution,
    pattern_observed,
};

/// 单条关键词事实的长度上限（字节）。
pub const MAX_FACT_BYTES: usize = 320;

/// 触发词分组：按此顺序匹配，命中即止（偏好 > 错误解法 > 技术事实）。
const KeywordGroup = struct {
    fact_type: FactType,
    importance: f64,
    words: []const []const u8,
};

const keyword_groups = [_]KeywordGroup{
    .{ .fact_type = .user_preference, .importance = 0.9, .words = &.{ "prefer", "always", "never", "不要", "总是", "喜欢" } },
    .{ .fact_type = .error_solution, .importance = 0.8, .words = &.{ "error", "fix", "解决", "修复" } },
    .{ .fact_type = .technical_fact, .importance = 0.7, .words = &.{ "function", "struct", "const ", "zig" } },
};

/// 任意触发词在 text 里最早出现的位置。
fn firstMatch(text: []const u8, words: []const []const u8) ?usize {
    var best: ?usize = null;
    for (words) |word| {
        if (std.mem.indexOf(u8, text, word)) |i| {
            if (best == null or i < best.?) best = i;
        }
    }
    return best;
}

/// `pos` 所在的句子：两端扩到最近的句界（换行 / 。！？； / 英文 . ! ? 后接
/// 空白）；超长时以触发词为锚向两侧裁到 MAX_FACT_BYTES（UTF-8 边界回退）。
fn sentenceAround(text: []const u8, pos: usize) []const u8 {
    var start = pos;
    while (start > 0 and !boundaryBefore(text, start)) start -= 1;
    var end = pos;
    while (end < text.len) {
        if (boundaryAfter(text, end)) {
            end = pastTerminator(text, end);
            break;
        }
        end += 1;
    }
    if (end - start > MAX_FACT_BYTES) {
        start = @max(start, pos -| (MAX_FACT_BYTES / 3));
        end = @min(end, start + MAX_FACT_BYTES);
        while (start > 0 and (text[start] & 0xC0) == 0x80) start -= 1;
        while (end > start and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
    }
    return std.mem.trim(u8, text[start..end], " \t\r\n-*>#\"'`|");
}

/// 位置 i 是否是一个句子的开头（前一个字节结束了上一句）。
fn boundaryBefore(text: []const u8, i: usize) bool {
    const before = text[0..i];
    const last = before[before.len - 1];
    if (last == '\n') return true;
    if (before.len >= 3 and (std.mem.endsWith(u8, before, "。") or std.mem.endsWith(u8, before, "！") or
        std.mem.endsWith(u8, before, "？") or std.mem.endsWith(u8, before, "；"))) return true;
    return before.len >= 2 and last == ' ' and
        (before[before.len - 2] == '.' or before[before.len - 2] == '!' or before[before.len - 2] == '?');
}

/// 位置 i 是否是句子的收尾字节（含该字节）。
fn boundaryAfter(text: []const u8, i: usize) bool {
    const c = text[i];
    if (c == '\n') return true;
    if (c == '.' or c == '!' or c == '?') {
        return i + 1 == text.len or text[i + 1] == ' ' or text[i + 1] == '\n';
    }
    const rest = text[i..];
    return std.mem.startsWith(u8, rest, "。") or std.mem.startsWith(u8, rest, "！") or
        std.mem.startsWith(u8, rest, "？") or std.mem.startsWith(u8, rest, "；");
}

/// 句尾标点归入本句：英文标点 1 字节、中文标点 3 字节；换行不含。
fn pastTerminator(text: []const u8, i: usize) usize {
    if (text[i] == '\n') return i;
    if (text[i] == '.' or text[i] == '!' or text[i] == '?') return i + 1;
    return @min(i + 3, text.len);
}

pub const ExtractionEngine = struct {
    allocator: std.mem.Allocator,
    extracted_facts: std.ArrayList(ExtractedFact),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .extracted_facts = std.ArrayList(ExtractedFact).empty,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.extracted_facts.items) |f| {
            self.allocator.free(f.content);
        }
        self.extracted_facts.deinit(self.allocator);
    }

    /// Extract facts from a conversation turn.
    /// In full implementation, this calls LLM. Here we use heuristic extraction.
    ///
    /// 2026-11-27（记忆修复批次 #2）：一条消息最多出一条事实，内容是**触发词
    /// 所在的句子**（≤ MAX_FACT_BYTES）。原实现把整条消息原样入库——一条几 KB
    /// 的助手回复只要含 "const "/"error"/"fix" 就整条成为一条"技术事实"，
    /// 每次退出都在发生，是记忆库最大的污染源。三类触发的优先级不变
    /// （偏好 > 错误解法 > 技术事实）：原先三类内容相同、被去重成一条，
    /// 所以每条消息出的事实条数也不变。
    pub fn extractFromMessage(self: *Self, role: []const u8, content: []const u8) ![]const ExtractedFact {
        // Only extract from user and assistant messages
        if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant")) {
            return &.{};
        }
        if (content.len < 8) return &.{};

        for (keyword_groups) |group| {
            const pos = firstMatch(content, group.words) orelse continue;
            const sentence = sentenceAround(content, pos);
            if (sentence.len < 8) return &.{};
            const facts = try self.allocator.alloc(ExtractedFact, 1);
            errdefer self.allocator.free(facts);
            facts[0] = .{
                .content = try self.allocator.dupe(u8, sentence),
                .fact_type = group.fact_type,
                .importance = group.importance,
            };
            return facts;
        }
        return &.{};
    }

    /// Condense extracted facts using φ ratio.
    /// Keeps only the top 61.8% most important facts.
    pub fn condense(self: *Self) usize {
        const target = math.condensationTarget(self.extracted_facts.items.len);
        if (target >= self.extracted_facts.items.len) return 0;

        // Sort by importance (descending) - simple bubble sort for small arrays
        const items = self.extracted_facts.items;
        for (0..items.len) |i| {
            for (i + 1..items.len) |j| {
                if (items[j].importance > items[i].importance) {
                    const tmp = items[i];
                    items[i] = items[j];
                    items[j] = tmp;
                }
            }
        }

        // Remove low-importance facts
        const to_remove = self.extracted_facts.items.len - target;
        var i: usize = self.extracted_facts.items.len - 1;
        var count: usize = 0;
        while (count < to_remove and i > 0) : ({
            i -= 1;
            count += 1;
        }) {
            self.allocator.free(self.extracted_facts.items[i].content);
            _ = self.extracted_facts.pop();
        }
        return to_remove;
    }

    pub fn factCount(self: *const Self) usize {
        return self.extracted_facts.items.len;
    }
};

test "ExtractionEngine detects preferences" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    const facts = try engine.extractFromMessage("user", "我 prefer 使用 Zig 而不是 Rust");
    defer {
        // extractFromMessage hands over ownership of each fact's content.
        for (facts) |f| std.testing.allocator.free(f.content);
        std.testing.allocator.free(facts);
    }

    try std.testing.expect(facts.len >= 1);
    try std.testing.expect(facts[0].fact_type == .user_preference);
}

/// 释放 extractFromMessage 的返回值（调用方拥有 facts 切片与每条 content）。
fn freeFacts(facts: []const ExtractedFact) void {
    for (facts) |f| std.testing.allocator.free(f.content);
    if (facts.len > 0) std.testing.allocator.free(@constCast(facts));
}

test "keyword extraction stores the trigger sentence, not the whole message (2026-11-27)" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    // 中文：句界是换行；偏好句在中间，前后两句都不该进库。
    const zh = "先看了三个模块的代码，又跑了一遍测试。\n用户总是偏好使用中文回复，代码注释保持中文。\n另外今天天气不错，顺便提一句。";
    const facts = try engine.extractFromMessage("assistant", zh);
    defer freeFacts(facts);
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try std.testing.expectEqualStrings("用户总是偏好使用中文回复，代码注释保持中文。", facts[0].content);
    try std.testing.expectEqual(FactType.user_preference, facts[0].fact_type);

    // 英文：句界是 ". "；一句话同时命中偏好（always）与错误解法（fix）时，
    // 偏好优先——与改造前「三类内容相同、去重成一条」的条数一致。
    const en = "We looked at the parser first. The fix was to always lock before writing. Nothing else changed.";
    const facts2 = try engine.extractFromMessage("assistant", en);
    defer freeFacts(facts2);
    try std.testing.expectEqual(@as(usize, 1), facts2.len);
    try std.testing.expectEqualStrings("The fix was to always lock before writing.", facts2[0].content);
    try std.testing.expectEqual(FactType.user_preference, facts2[0].fact_type);
}

test "keyword extraction cuts an over-long sentence at a UTF-8 boundary" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    // 15 字 × 3 B = 45 B，重复 40 次 = 1800 B，中间没有句界。
    const unit = "这里需要再补一句很长的说明文字";
    const reps: usize = 40;
    const long_tail = try std.testing.allocator.alloc(u8, unit.len * reps);
    defer std.testing.allocator.free(long_tail);
    for (0..reps) |k| @memcpy(long_tail[k * unit.len ..][0..unit.len], unit);
    const msg = try std.fmt.allocPrint(std.testing.allocator, "开头一句。{s}这里有一个 error 需要注意{s}。结尾一句。", .{ long_tail, long_tail });
    defer std.testing.allocator.free(msg);
    const facts = try engine.extractFromMessage("user", msg);
    defer freeFacts(facts);
    try std.testing.expectEqual(@as(usize, 1), facts.len);
    try std.testing.expect(facts[0].content.len <= MAX_FACT_BYTES);
    // 触发词在句内，裁剪后仍在事实里；切口落在 UTF-8 边界上。
    try std.testing.expect(std.mem.indexOf(u8, facts[0].content, "error") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(facts[0].content));
    // 结尾句不再被带上（原实现会把整条 3.7 KB 的消息入库）。
    try std.testing.expect(std.mem.indexOf(u8, facts[0].content, "结尾一句") == null);
}

test "keyword extraction ignores non-speech roles and trigger-free text" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    try std.testing.expectEqual(@as(usize, 0), (try engine.extractFromMessage("system", "never do this thing")).len);
    try std.testing.expectEqual(@as(usize, 0), (try engine.extractFromMessage("tool", "the fix is documented here")).len);
    try std.testing.expectEqual(@as(usize, 0), (try engine.extractFromMessage("user", "no trigger words in this line at all")).len);
}

test "ExtractionEngine condense with φ ratio" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    // Add 10 facts
    for (0..10) |i| {
        const content = try std.testing.allocator.print("fact {d}", .{i});
        defer std.testing.allocator.free(content);
        try engine.extracted_facts.append(std.testing.allocator, .{
            .content = try std.testing.allocator.dupe(u8, content),
            .fact_type = .technical_fact,
            .importance = @as(f64, @floatFromInt(i)) / 10.0,
        });
    }

    try std.testing.expectEqual(@as(usize, 10), engine.factCount());
    const removed = engine.condense();
    // 10 × 0.618 ≈ 6.18, round = 6, so remove ~4
    try std.testing.expect(removed > 0);
    try std.testing.expect(engine.factCount() == math.condensationTarget(10));
}
