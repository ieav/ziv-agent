/// Memory extraction — extracts memorable facts from conversations.
/// Uses φ condensation to keep only the most valuable knowledge.
const std = @import("std");
const math = @import("../math/mod.zig");
const types = @import("types.zig");

pub const ExtractedFact = struct {
    content: []const u8,
    fact_type: FactType,
    importance: f64, // 0-1
    /// 模型判定被这条新事实推翻的旧记忆行（库里那条的正文，逐字）。只有
    /// LLM 提取路径会填；关键词兜底与测试构造的事实留空。
    supersedes: []const []const u8 = &.{},
    /// 这条候选取自**用户自己的话**（关键词兜底只扫用户发言和会话笔记；
    /// 笔记是模型写的，不算）。入库前的过滤对用户原话只查形状——"助手口吻"
    /// 那几类词在用户嘴里是正经规矩（「不要每次都问我，让我先自己做」）。
    from_user: bool = false,
};

pub const FactType = enum {
    user_preference,
    technical_fact,
    project_context,
    error_solution,
    pattern_observed,
    /// 这次会话里走弯路的教训（2026-12-11，独立的反思引擎并入提取）：哪里
    /// 白花了时间、怎么绕出来的、下次怎么做。只有 LLM 提取会产出；关键词
    /// 兜底认不出"教训"，不产这一类。
    lesson_learned,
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

/// 构成 ASCII 词内字符的字节：触发词紧贴着它们就不算整词命中。
fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isAsciiWord(word: []const u8) bool {
    for (word) |c| if (!std.ascii.isAlphabetic(c)) return false;
    return true;
}

/// 触发词后面允许的屈折后缀（errors / fixed / fixes / fixing / functions /
/// structs）：2026-12-11 审查发现改成整词匹配后，这些变形反而不命中了
/// （HEAD 的子串匹配是命中的），没有模型的兜底路径少收了一类技术事实。
/// `fixture` / `prefix` 仍然不算——它们的后缀不在表里。
const inflections = [_][]const u8{ "s", "es", "ed", "ing", "er", "ers", "ies" };

/// `at` 是触发词之后的位置：后面是不是"一个允许的后缀 + 词边界"。
fn inflectionEnd(text: []const u8, at: usize) bool {
    for (inflections) |sfx| {
        if (!std.ascii.eqlIgnoreCase(text[at..@min(at + sfx.len, text.len)], sfx)) continue;
        const end = at + sfx.len;
        if (end == text.len or !isWordByte(text[end])) return true;
    }
    return false;
}

/// 触发词在 text 里的位置。纯 ASCII 字母的触发词（prefer / always / fix /
/// zig …）按**整词**匹配、大小写不敏感——前后不能紧贴 ASCII 字母、数字、
/// 下划线（2026-12-10 止噪批；此前是大小写敏感的子串：`prefix` / `fixture`
/// 命中 fix、`zigzag` 命中 zig，而句首的 `Never` / `Zig` 反而不命中）。带
/// 空格的短语（`const `）与非 ASCII 的触发词照旧子串匹配。
fn findTrigger(text: []const u8, word: []const u8) ?usize {
    if (!isAsciiWord(word)) return std.mem.indexOf(u8, text, word);
    if (word.len > text.len) return null;
    var i: usize = 0;
    while (i + word.len <= text.len) : (i += 1) {
        if (!std.ascii.eqlIgnoreCase(text[i .. i + word.len], word)) continue;
        const before_ok = i == 0 or !isWordByte(text[i - 1]);
        const after = i + word.len;
        const after_ok = after == text.len or !isWordByte(text[after]) or inflectionEnd(text, after);
        if (before_ok and after_ok) return i;
    }
    return null;
}

/// 任意触发词在 text 里最早出现的位置。
fn firstMatch(text: []const u8, words: []const []const u8) ?usize {
    var best: ?usize = null;
    for (words) |word| {
        if (findTrigger(text, word)) |i| {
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

// ─── 工作记忆：用户这句话里"立规矩"的句子（2026-12-11）──────────────────
//
// 工作记忆只放用户在**这个会话里**当场立下的规矩 / 纠正，话音落下就收
// （memory.zig captureSessionRule），不等退出提取。这里负责从一条用户消息
// 里认出哪些句子是规矩——不调模型，只看句子里有没有"命令"的形状。
//
// 口径（拿 ~/temp/chat 的 150 条真实输入量过第一版：收 5 条、对 3 条）：
//   · 描述不是规矩：「这个测试总是失败」的"总是"、「方便以后直接调用」的
//     "以后"（在小句中间，是目的不是命令）、「以后可能还会用」（不确定）；
//   · 顺序指令不是规矩：「先不要写代码，只分析一下」「暂时别动」——除非句中
//     带长期标记词（以后 / 一律 / 统一 / 每次 / 记住…）；
//   · 「别 + 动词」只在句首或小句开头认（「别动测试文件」），且后面不是
//     「别人 / 别急 / 别管 / 别扭 / 别名 / 别的」；
//   · 一条消息可以立好几条：按句扫，一句一条（至多 MAX_SESSION_RULES 条）。

/// 一条消息最多收几条规矩。
pub const MAX_SESSION_RULES: usize = 4;

/// 命令类触发词（子串命中即算；ASCII 的不分大小写）。
const session_rule_triggers = [_][]const u8{
    "别再",   "必须",   "一律",   "统一",   "尽量",
    "禁止",   "不许",  "请勿",   "从今以后", "从现在起",
    "不用每", "不用再", "不用总", // 「不用每批都停下了」
};

/// 只在句首才算的英文祈使句（"don't think" / "do not know" 是在说想法）。
const sentence_initial_triggers = [_][]const u8{ "don't ", "do not ", "dont " };

/// 「不要」后面是这些字：不是在立规矩（不要紧 / 不要慌 / 不要急 / 不要客气 /
/// 不要担心 / 不要介意 / 不要谢）。每个词 3 字节一个汉字。
const buyao_not_rule = "紧慌急客担介谢";

/// 「别」后面这些字不是在立规矩（别人 / 别急 / 别管 / 别扭 / 别名 / 别的 /
/// 别说 / 别提）。
const bie_not_rule = "人急管扭名的说提是";

/// 「别」**前面**是这些字时，它属于别的词（分别 / 识别 / 区别 / 特别 / 差别 /
/// 告别 / 性别 / 级别 / 判别 / 辨别 / 送别 / 种别）——"别 + 动词"的省略说法
/// （「测试文件别碰」）只在它不紧跟这些字时才算（第二轮审查：「两个服务分别
/// 运行在不同端口」被收成了规矩）。
const bie_prev_not_rule = "分区识特差告性级判辨送种";

/// 「不准」后面是这些字：是在说不准确 / 不准时，不是在禁止。
const zhun_not_rule = "确时";

/// 「别 + 这些动词」不管在句子的哪个位置都是在禁止（「测试文件别碰」「那个
/// 文件别动」）：宾语在前、"别"在小句末尾，是最常见的省略说法。
const bie_strong_verbs = [_][]const u8{ "动", "碰", "改", "删", "提交", "运行", "执行", "关掉", "关闭", "重启", "覆盖", "装", "卸" };

/// 「以后」后面是这些：是在说可能性 / 推迟，不是在下命令。
const yihou_not_rule = [_][]const u8{ "可能", "也许", "大概", "或许", "再说", "再看", "再议", "估计", "应该", "会不会", "也", "会" };

/// 句中**任何位置**出现这些：临时性的顺序指令（先不要… / 暂时别…），不算
/// 规矩……（第二轮审查：「你先别急，暂时不要动代码」句首不是这些词，被收了。）
const temporary_markers = [_][]const u8{
    "先不",   "先别",   "暂时",   "暂且",  "这次先", "这回先", "这轮先",
    "本轮先", "现在先", "目前先", "这一步先", "这步先", "今天先",
};
/// ……除非句子里带这些长期标记词。
const durable_markers = [_][]const u8{ "以后", "一律", "统一", "始终", "永远", "记住", "记得", "每次", "always", "never" };

fn startsWithAny(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        if (std.mem.startsWith(u8, text, m)) return true;
    }
    return false;
}

fn containsAny(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        if (std.mem.indexOf(u8, text, m) != null) return true;
    }
    return false;
}

/// 小句开头：句首，或紧跟着一个分句标点 / 空白。全角标点是 3 字节，要按
/// 字符比，不能拿一个字节去等于 '，'（第一版就是这么错的：`p == '。'` 永远
/// 不成立，「修好了，别动测试文件」里的"别"从来认不出来）。
fn atClauseStart(text: []const u8, at: usize) bool {
    if (at == 0) return true;
    const before = text[0..at];
    if (std.mem.endsWith(u8, before, "，") or std.mem.endsWith(u8, before, "、") or
        std.mem.endsWith(u8, before, "；") or std.mem.endsWith(u8, before, "：") or
        std.mem.endsWith(u8, before, "。") or std.mem.endsWith(u8, before, "！") or
        std.mem.endsWith(u8, before, "？") or std.mem.endsWith(u8, before, "—")) return true;
    const p = before[before.len - 1];
    return p == '\n' or p == '\r' or p == ' ' or p == '\t' or p == ',' or p == ';' or p == ':' or
        p == '.' or p == '!' or p == '?';
}

/// `at` 后面是不是 `words` 里的某一个。
fn followedBy(text: []const u8, at: usize, words: []const []const u8) bool {
    const rest = text[@min(at, text.len)..];
    for (words) |w| {
        if (std.mem.startsWith(u8, rest, w)) return true;
    }
    return false;
}

/// 大小写不敏感的子串位置（ASCII 触发词用：don't / prefer / never …）。
fn indexOfCi(text: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0 or text.len < needle.len) return null;
    var i: usize = 0;
    while (i + needle.len <= text.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(text[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return i;
    }
    return null;
}

/// "以后"在这里是命令（「以后注释一律写中文」）而不是目的 / 推迟
/// （「方便以后直接调用」「以后可能还会用」）：要在小句开头，且后面不是
/// 不确定的词。
fn yihouIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "以后")) |at| {
        if (atClauseStart(text, at) and !followedBy(text, at + "以后".len, &yihou_not_rule)) return true;
        i = at + "以后".len;
    }
    return false;
}

/// "记得"是叮嘱（「记得跑测试」）而不是在回忆 / 提问（「你还记得吗」「我记得
/// 这个测试之前是过的」）：前面是 还 / 不 / 我 / 他 / 她 / 它 的不算。
fn jideIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "记得")) |at| {
        const prev_is_still = at >= 3 and containsRune(text[at - 3 .. at], "还不我他她它");
        if (!prev_is_still and !followedBy(text, at + "记得".len, &.{ "吗", "不", "是", "有", "没", "当时", "上次", "那" })) return true;
        i = at + "记得".len;
    }
    return false;
}

/// 一个汉字（3 字节）在不在 `runes` 里（每个字 3 字节）。
fn containsRune(rune: []const u8, runes: []const u8) bool {
    var j: usize = 0;
    while (j + 3 <= runes.len) : (j += 3) {
        if (std.mem.eql(u8, runes[j .. j + 3], rune)) return true;
    }
    return false;
}

/// "不准"是在禁止，不是"不准确 / 不准时"。
fn zhunIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "不准")) |at| {
        const rest = text[at + "不准".len ..];
        var not_rule = false;
        if (rest.len >= 3) {
            var j: usize = 0;
            while (j < zhun_not_rule.len) : (j += 3) {
                if (std.mem.eql(u8, rest[0..3], zhun_not_rule[j .. j + 3])) not_rule = true;
            }
        }
        if (!not_rule) return true;
        i = at + "不准".len;
    }
    return false;
}

/// "不要"是在禁止，不是"不要紧 / 不要慌 / 不要客气"，也不是"要不要"
/// （「你看要不要改这里」是在商量，不是在禁止）。
fn buyaoIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "不要")) |at| {
        if (at >= 3 and std.mem.eql(u8, text[at - 3 .. at], "要")) {
            i = at + "不要".len;
            continue;
        }
        const rest = text[at + "不要".len ..];
        var not_rule = false;
        if (rest.len >= 3) {
            var j: usize = 0;
            while (j < buyao_not_rule.len) : (j += 3) {
                if (std.mem.eql(u8, rest[0..3], buyao_not_rule[j .. j + 3])) not_rule = true;
            }
        }
        if (!not_rule) return true;
        i = at + "不要".len;
    }
    return false;
}

/// 句首 / 小句开头的「别 + 动词」（「别动测试文件」「修好了，别动测试」），或
/// 任何位置的「别碰 / 别动 / 别改…」；后面是 bie_not_rule 里的字不算。
fn bieIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "别")) |at| {
        const rest = text[at + "别".len ..];
        var not_rule = false;
        if (rest.len >= 3) {
            var j: usize = 0;
            while (j < bie_not_rule.len) : (j += 3) {
                if (std.mem.eql(u8, rest[0..3], bie_not_rule[j .. j + 3])) not_rule = true;
            }
        }
        const compound = at >= 3 and std.mem.indexOf(u8, bie_prev_not_rule, text[at - 3 .. at]) != null;
        if (!not_rule and !compound and (atClauseStart(text, at) or followedBy(text, at + "别".len, &bie_strong_verbs))) return true;
        i = at + "别".len;
    }
    return false;
}

/// `at` 前面（跳过空白）是不是 "please"（不分大小写）。
fn precededByPlease(text: []const u8, at: usize) bool {
    var j = at;
    while (j > 0 and text[j - 1] == ' ') j -= 1;
    if (j < 6) return false;
    return std.ascii.eqlIgnoreCase(text[j - 6 .. j], "please");
}

/// 英文的小句开头：句首，或（跳过空白后）紧跟在 . ! ? ; , 换行之后——空格本身
/// 不算（"it never worked" 的 never 前面只是空格）。
fn atEnglishClauseStart(text: []const u8, at: usize) bool {
    var j = at;
    while (j > 0 and text[j - 1] == ' ') j -= 1;
    if (j == 0) return true;
    return std.mem.indexOfScalar(u8, ".!?;,", text[j - 1]) != null or text[j - 1] == '\n';
}

/// 英文 `never` 是在立规矩（"Never commit to main" / "Please never…" /
/// "I never use tabs"——第一人称的习惯也是规矩），不是在描述（"it never
/// worked before"）。
fn neverIsRule(text: []const u8) bool {
    var i: usize = 0;
    while (indexOfCi(text[i..], "never")) |rel| {
        const at = i + rel;
        const before_ok = atEnglishClauseStart(text, at) or precededByPlease(text, at) or
            (at >= 2 and text[at - 1] == ' ' and (text[at - 2] == 'I' or text[at - 2] == 'i'));
        const after = at + "never".len;
        if (before_ok and (after == text.len or !isWordByte(text[after]))) return true;
        i = at + "never".len;
    }
    return false;
}

/// 这一句是不是在立规矩。
fn sentenceIsRule(sentence: []const u8) bool {
    const s = std.mem.trim(u8, sentence, " \t\r\n-*>#\"'`");
    if (s.len < 8) return false;
    // 临时性的顺序指令（「先不要写代码，只分析一下原因」「你先别急，暂时不要
    // 动代码」）不算规矩——用户过两句就会放开，收进去就成了子代理的紧箍咒；
    // 句中带长期标记词的除外。
    if (containsAny(s, &temporary_markers) and !containsAny(s, &durable_markers)) return false;
    for (session_rule_triggers) |t| {
        if (std.mem.indexOf(u8, s, t) != null) return true;
    }
    // 英文祈使句：句首，或跟着 "please"（"Please don't touch the tests"）。
    for (sentence_initial_triggers) |t| {
        if (indexOfCi(s, t)) |at| {
            if (at == 0 or precededByPlease(s, at)) return true;
        }
    }
    for ([_][]const u8{ "prefer", "remember to" }) |t| {
        if (indexOfCi(s, t) != null) return true;
    }
    if (neverIsRule(s)) return true;
    return buyaoIsRule(s) or bieIsRule(s) or yihouIsRule(s) or jideIsRule(s) or zhunIsRule(s);
}

/// 从 `from` 起的下一个小句 / 句子（句界与关键词兜底同一套：换行、。！？；、
/// 英文 . ! ? 后接空白）。没有 → null。
fn nextSentence(text: []const u8, from: usize) ?[]const u8 {
    var s = from;
    while (s < text.len and (text[s] == ' ' or text[s] == '\t' or text[s] == '\r' or text[s] == '\n')) s += 1;
    if (s >= text.len) return null;
    var e = s;
    while (e < text.len) {
        if (boundaryAfter(text, e)) {
            e = pastTerminator(text, e);
            break;
        }
        e += 1;
    }
    return text[s..e];
}

/// 一条用户消息里"立规矩"的句子（工作记忆的入口，2026-12-11），按出现顺序
/// 写进 `out`（最多 out.len 条，相同的只留一条），返回条数。返回的是 `text`
/// 里的切片，不分配。
pub fn sessionRuleSentences(text: []const u8, out: [][]const u8) usize {
    var n: usize = 0;
    var pos: usize = 0;
    while (nextSentence(text, pos)) |sen| {
        pos = (@intFromPtr(sen.ptr) - @intFromPtr(text.ptr)) + sen.len;
        if (pos > text.len) break;
        if (!sentenceIsRule(sen)) continue;
        const rule = std.mem.trim(u8, sen, " \t\r\n");
        var dup = false;
        for (out[0..n]) |r| {
            if (std.mem.eql(u8, r, rule)) dup = true;
        }
        if (dup) continue;
        if (n == out.len) break;
        out[n] = rule;
        n += 1;
    }
    return n;
}

/// 第一条规矩（没有 → null）。
pub fn sessionRuleSentence(text: []const u8) ?[]const u8 {
    var buf: [1][]const u8 = undefined;
    if (sessionRuleSentences(text, &buf) == 0) return null;
    return buf[0];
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
                .from_user = std.mem.eql(u8, role, "user"),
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
    const msg = try std.testing.allocator.print("开头一句。{s}这里有一个 error 需要注意{s}。结尾一句。", .{ long_tail, long_tail });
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

test "ASCII triggers match whole words, case-insensitively (2026-12-10)" {
    var engine = ExtractionEngine.init(std.testing.allocator);
    defer engine.deinit();

    // 词内不算：prefix / fixture / zigzag 不命中 fix、zig。
    try std.testing.expectEqual(@as(usize, 0), (try engine.extractFromMessage("user", "the prefix and fixture of the zigzag parser look fine")).len);
    // 整词命中，大小写不敏感：句首的 Never / Fix / Zig。中文紧贴也算整词。
    const cases = [_][2][]const u8{
        .{ "Never touch the migration folder, it is generated.", "Never touch the migration folder, it is generated." },
        .{ "Fix the builder before you go on please.", "Fix the builder before you go on please." },
        .{ "We build with Zig here, keep it that way ok.", "We build with Zig here, keep it that way ok." },
        .{ "这里出现error了，需要看一下怎么回事才好。", "这里出现error了，需要看一下怎么回事才好。" },
    };
    for (cases) |c| {
        const facts = try engine.extractFromMessage("user", c[0]);
        defer freeFacts(facts);
        try std.testing.expectEqual(@as(usize, 1), facts.len);
        try std.testing.expectEqualStrings(c[1], facts[0].content);
    }
    // 屈折变形照旧命中（整词匹配的第一版把它们漏掉了）。
    const infl = try engine.extractFromMessage("user", "the errors were fixed in the functions and structs");
    defer freeFacts(infl);
    try std.testing.expectEqual(@as(usize, 1), infl.len);
    const pref = try engine.extractFromMessage("user", "I always preferred smaller functions here");
    defer freeFacts(pref);
    try std.testing.expectEqual(@as(usize, 1), pref.len);
    try std.testing.expectEqual(FactType.user_preference, pref[0].fact_type);
    // `const ` 带空格，仍是子串匹配。
    const cf = try engine.extractFromMessage("user", "const value stays the same across calls here");
    defer freeFacts(cf);
    try std.testing.expectEqual(@as(usize, 1), cf.len);
    try std.testing.expectEqual(FactType.technical_fact, cf[0].fact_type);
}

test "session rules: directive sentences are picked, descriptions / deferrals / sequencing instructions are not (2026-12-11)" {
    const Case = struct { text: []const u8, want: []const []const u8 };
    const cases = [_]Case{
        // 立规矩（含真实输入里的几句）。
        .{ .text = "按照一定进度慢慢写吧。不要一次写太多。容易上下文占满。", .want = &.{"不要一次写太多。"} },
        .{ .text = "修复。   不要 把 B 树的删除简化成更保守的实现， 继续完善数据结构。", .want = &.{"不要 把 B 树的删除简化成更保守的实现， 继续完善数据结构。"} },
        .{ .text = "别等我。你自己按计划来行不行。", .want = &.{"别等我。"} },
        .{ .text = "接着写吧。写完一批继续下一批。别停。直到数据结构写完", .want = &.{"别停。"} },
        .{ .text = "按顺序一直往下 写吧，不用每批都停下了。直到 数据结构的任务都执行完。", .want = &.{"按顺序一直往下 写吧，不用每批都停下了。"} },
        .{ .text = "先把登录修了。以后注释一律写中文，别夹英文。然后再看看注册。", .want = &.{"以后注释一律写中文，别夹英文。"} },
        .{ .text = "修好了，别动测试文件", .want = &.{"修好了，别动测试文件"} },
        .{ .text = "Always run the tests before you commit anything here.", .want = &.{} },
        .{ .text = "Don't touch the test files. Ask me before deleting anything.", .want = &.{"Don't touch the test files."} },
        .{ .text = "禁止修改迁移文件。", .want = &.{"禁止修改迁移文件。"} },
        .{ .text = "记得跑测试。", .want = &.{"记得跑测试。"} },
        // 一条消息立两条：都收，按顺序。
        .{ .text = "以后注释用中文。测试文件别碰。然后继续。", .want = &.{ "以后注释用中文。", "测试文件别碰。" } },
        // 不是规矩。
        .{ .text = "新建个目录把刚才查询到的 数据结构都写出来。方便以后直接调用。最好再写个工具类。", .want = &.{} },
        .{ .text = "留着吧。以后可能还会用。", .want = &.{} },
        .{ .text = "先不要写代码，只分析一下原因，看完告诉我。", .want = &.{} },
        .{ .text = "你先别急，暂时不要动代码。", .want = &.{} },
        .{ .text = "你看要不要改这里？", .want = &.{} },
        .{ .text = "两个服务分别运行在不同端口。", .want = &.{} },
        .{ .text = "我记得这个测试之前是过的。", .want = &.{} },
        .{ .text = "时间显示不准确，修一下。", .want = &.{} },
        .{ .text = "it never worked before, so I replaced it", .want = &.{} },
        .{ .text = "Please don't touch the tests.", .want = &.{"Please don't touch the tests."} },
        .{ .text = "I never use tabs in this project.", .want = &.{"I never use tabs in this project."} },
        .{ .text = "以后新建的配置文件一律用 YAML，不要用 INI。", .want = &.{"以后新建的配置文件一律用 YAML，不要用 INI。"} },
        .{ .text = "测试文件别动，别改。", .want = &.{"测试文件别动，别改。"} },
        .{ .text = "暂时别动那个文件，等我看完再说。", .want = &.{} },
        .{ .text = "这个接口总是超时。你看一下。", .want = &.{} },
        .{ .text = "The build always fails on macOS, can you look?", .want = &.{} },
        .{ .text = "I don't think this is right, look again please.", .want = &.{} },
        .{ .text = "你还记得上次是怎么部署的吗？", .want = &.{} },
        .{ .text = "不要紧，继续吧。", .want = &.{} },
        .{ .text = "别人那边的问题不用管，先把我们的做完。", .want = &.{} },
        .{ .text = "别的先不管，先把编译错误修了。", .want = &.{} },
        .{ .text = "别人别急，我来处理。", .want = &.{} },
        .{ .text = "继续", .want = &.{} },
        .{ .text = "这个函数返回前缀和数组，你看看对不对。", .want = &.{} },
    };
    var bad: usize = 0;
    for (cases) |c| {
        var got: [4][]const u8 = undefined;
        const n = sessionRuleSentences(c.text, &got);
        if (n != c.want.len) {
            bad += 1;
            std.debug.print("count: want {d} got {d} | {s}\n", .{ c.want.len, n, c.text });
            for (got[0..n]) |g| std.debug.print("    got: {s}\n", .{g});
        } else {
            for (c.want, 0..) |w, i| {
                if (!std.mem.eql(u8, w, got[i])) {
                    bad += 1;
                    std.debug.print("text: {s}\n  want: {s}\n  got:  {s}\n", .{ c.text, w, got[i] });
                }
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
    // 单条入口 = 第一条 / 没有。
    try std.testing.expect(sessionRuleSentence("继续") == null);
    try std.testing.expectEqualStrings("不要一次写太多。", sessionRuleSentence("按照一定进度慢慢写吧。不要一次写太多。容易上下文占满。").?);
    // 上限：一条消息里规矩再多也只收 MAX_SESSION_RULES 条，且不越界。
    var many: [8][]const u8 = undefined;
    const n = sessionRuleSentences("不要动 a。不要动 b。不要动 c。不要动 d。不要动 e。不要动 f。", many[0..8]);
    try std.testing.expectEqual(@as(usize, 6), n); // 六句六条：调用方给的位置够就都收
    var four: [MAX_SESSION_RULES][]const u8 = undefined;
    try std.testing.expectEqual(MAX_SESSION_RULES, sessionRuleSentences("不要动 a。不要动 b。不要动 c。不要动 d。不要动 e。", &four));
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
