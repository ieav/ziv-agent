//! 入库前的"值不值得长记"过滤（2026-12-11，用户要求：不是什么都存）。
//!
//! 位置：提取出来的事实 → **这里** → 查重 / 入库 / 向量索引。两条提取路径
//! （模型提取、关键词兜底）共用；被拒的既不进库、也不写向量。
//!
//! 只做确定性的文本判断，不调模型。拿真实库的 33 行（人工标注：21 行噪声 /
//! 12 行有用）量过：噪声拒 15 行，有用留 12 行——漏掉的 6 行是 4 条重复 /
//! 近重复说法（查重的活）+ 1 条已不再产出的反思套话 + 1 条截断的进度旁白
//! （scripts/worth_check.zig，换规则后重跑）。
//!
//! 拒的是"这句话本身不是能带走的东西"，不是"这句话不真"：
//!   · 助手在对用户说话（道歉、问要不要帮忙）——语气，不是事实；
//!   · 助手汇报自己的进度（"第 N 批全过，继续…"）——只对当次会话成立；
//!   · 助手介绍 / 表扬自己（"助手名为 Ziv""助手正确地…"）；
//!   · 说了一半（结尾是"修复正式文件："这种引出下文又没有下文的）；
//!   · 几乎全是标点符号，或长到不可能是句子级提取的产物。
//!
//! 宁漏勿错：用户自己说的规矩也会带"继续""完成""要不要"这些词（"每批做完
//! 不要停。继续下一批"「每完成一项就更新 TODO 里的状态」），所以进度类和
//! "要不要我"类都要**同时**有旁白的形状（带比分 / 百分比 / 批次号，或以问号
//! 结尾）才算，单纯出现词不算（2026-12-11 审查修正：第一版有几个词是无条件
//! 的，把这类正经规矩也挡掉了）。
//!
//! 两种入口：
//!   · `judge`          ——模型提取出来的事实（助手的话也可能是来源，所以
//!                        连"助手在对用户说话""自我介绍"一起挡）；
//!   · `judgeUserRule`  ——工作记忆收的**用户原话**（memory.zig
//!                        captureSessionRule）：只查形状。那几类"助手口吻"
//!                        的词在用户嘴里是正经规矩（「不好意思，以后回复用
//!                        中文」「不要每次都问有什么可以帮忙的」）。
const std = @import("std");

pub const Verdict = enum {
    keep,
    too_short,
    too_long,
    low_signal,
    dangling,
    assistant_speech,
    status_report,
    self_description,
};

/// 短于这个字节数的不看（沿用原 collectCandidates 的门槛）。
pub const MIN_BYTES: usize = 8;
/// 超过这个字节数的是"整条消息入库"的存量污染形状（动辄几 KB），不是句子级
/// 事实。按字节不按码点：英文一段 500 字符的反思是正常长度。
pub const MAX_BYTES: usize = 2000;
/// 结尾引出下文时，最后一个小句短于这个码点数 → 判为说了一半。
const DANGLING_CLAUSE_RUNES: usize = 8;

/// 结尾的"引出下文"标点（ASCII 与全宽）。
const lead_in_ascii = ":,-([{\"'`";
const lead_in_wide = [_][]const u8{ "：", "，", "—", "–", "…", "（", "【", "「", "《", "“" };

/// 以这些开头 = 助手在接用户的话（认错 / 客套）。用户陈述自己的偏好不会
/// 这样开头。
const speech_openers = [_][]const u8{ "抱歉", "不好意思", "对不起", "你说得对", "Sorry", "Apologies" };
/// 无条件成立的说法：只会出现在助手对用户说话里。
const speech_markers = [_][]const u8{ "I'm here", "ready whenever" };
/// "要不要我…""需要我…""有什么可以帮…"：以问号结尾才算——用户立的规矩也会
/// 带这几个字（"不要每次都问要不要我继续""不要每次都问有什么可以帮忙的"）。
const offer_markers = [_][]const u8{ "要不要我", "需要我", "我可以帮", "我来帮", "有什么可以帮", "would you like me", "shall i " };

/// 助手交代自己接下来做什么（"我先看看进度""让我先检查一下"）——是旁白，
/// 不是能带走的事实。
const narration_markers = [_][]const u8{ "我先看看", "我来看一下", "我先检查", "让我先", "我接下来", "接下来我会" };

/// 无条件成立的进度旁白。
const status_markers = [_][]const u8{"现在收尾"};
/// 要同时带旁白的形状（比分 / 百分比 / 批次号 / "N 项"）才算的进度词——
/// 「每完成一项就更新 TODO 里的状态」是规矩，「第 22 批全过。更新 TODO，继续
/// 第 23 批」才是旁白。
const status_cued = [_][]const u8{ "。继续", "更新 TODO", "更新TODO", "继续第", "进行第", "全部修完" };
/// 英文进度旁白（要带比分 / 批次号才算）。
const status_cued_en = [_][]const u8{ "updated the todo", "moving on to batch", "continuing with batch", "next up: batch" };
/// 「6 项全部修完」「37 个警告」：数字 + 量词。
const measure_words = [_][]const u8{ "项", "个", "批", "条", "轮", "次", "行", "处", "张", "篇", "份", "组" };

/// 自我介绍 / 自我表扬（"编程代理"单独出现不够：「本项目做的是终端编程代理」
/// 是一条正经的项目事实）。
const self_description = [_][]const u8{ "助手名为", "助手正确", "AI 编程代理", "AI编程代理", "我是一个 AI", "我是一名 AI", "我是一个AI", "我是一名AI" };

/// 开头的一句客套 / 接话：模型提取时偶尔会把它一起抄进事实
/// （"你说得对，构建统一用 zig build"）。判定和入库前先去掉。
const openers = [_][]const u8{
    "你说得对，",
    "你说得对,",
    "你说得对。",
    "你说得对：",
    "抱歉，",
    "不好意思，",
    "对不起，",
    "好的，",
    "好的。",
    "明白了，",
    "明白了。",
    "明白，",
    "收到，",
    "是的，",
    "没问题，",
    "OK，",
    "Ok, ",
    "Okay, ",
    "Sure, ",
    "Sorry, ",
    "You're right, ",
    "You are right, ",
    "Got it, ",
    "Understood, ",
};

/// 去掉开头的一句客套 / 接话（最多三层），返回 `text` 里的切片。
pub fn stripOpener(text_in: []const u8) []const u8 {
    var text = std.mem.trim(u8, text_in, " \t\r\n");
    var rounds: usize = 0;
    outer: while (rounds < 3) : (rounds += 1) {
        for (openers) |o| {
            if (std.mem.startsWith(u8, text, o)) {
                text = std.mem.trim(u8, text[o.len..], " \t\r\n");
                continue :outer;
            }
        }
        return text;
    }
    return text;
}

fn containsAny(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        if (std.mem.indexOf(u8, text, m) != null) return true;
    }
    return false;
}

/// 同上，纯 ASCII 的标记不分大小写（"Would you like me" / "Sorry about"）。
fn containsAnyCi(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        var ascii_only = true;
        for (m) |c| {
            if (c >= 0x80) ascii_only = false;
        }
        if (ascii_only) {
            if (indexOfCi(text, m) != null) return true;
        } else if (std.mem.indexOf(u8, text, m) != null) return true;
    }
    return false;
}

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

fn startsWithAny(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        if (std.mem.startsWith(u8, text, m)) return true;
    }
    return false;
}

/// 同上，纯 ASCII 的开头不分大小写。
fn startsWithAnyCi(text: []const u8, markers: []const []const u8) bool {
    for (markers) |m| {
        var ascii_only = true;
        for (m) |c| {
            if (c >= 0x80) ascii_only = false;
        }
        if (ascii_only) {
            if (std.ascii.eqlIgnoreCase(text[0..@min(m.len, text.len)], m)) return true;
        } else if (std.mem.startsWith(u8, text, m)) return true;
    }
    return false;
}

fn runeCount(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        i += @min(seq, text.len - i);
        n += 1;
    }
    return n;
}

const SignalCount = struct { signal: usize, runes: usize };

fn isSymbolRune(r: u21) bool {
    // 标点 / 符号 / 表情：不算信号。拉丁扩展、西里尔、阿拉伯、希腊、泰、
    // 越南文这些字母都在下面的区间之外，算信号（第一版只认 ASCII 字母、
    // 汉字、假名、谚文，其它文字的事实全被当成"几乎全是符号"挡掉）。
    return (r >= 0x2000 and r <= 0x206F) or // general punctuation
        (r >= 0x2190 and r <= 0x2BFF) or // arrows, math, misc symbols, dingbats
        (r >= 0x2E00 and r <= 0x2E7F) or // supplemental punctuation
        (r >= 0x3000 and r <= 0x303F) or // CJK punctuation
        (r >= 0xFE00 and r <= 0xFE0F) or // variation selectors
        (r >= 0xFE10 and r <= 0xFE1F) or // vertical forms
        (r >= 0xFF00 and r <= 0xFF65) or // fullwidth punctuation
        (r >= 0x1F000 and r <= 0x1FAFF) or // emoji / pictographs
        (r >= 0x2600 and r <= 0x27BF) or // misc symbols + dingbats
        (r >= 0x00A0 and r <= 0x00BF) or // Latin-1 punctuation/symbols
        (r >= 0x02B0 and r <= 0x036F); // modifiers
}

fn countSignal(content: []const u8) SignalCount {
    var c = SignalCount{ .signal = 0, .runes = 0 };
    var i: usize = 0;
    while (i < content.len) {
        const seq = std.unicode.utf8ByteSequenceLength(content[i]) catch 1;
        if (i + seq > content.len) break;
        const r = std.unicode.utf8Decode(content[i .. i + seq]) catch 0xFFFD;
        c.runes += 1;
        if (r < 0x80) {
            if (std.ascii.isAlphanumeric(@intCast(r))) c.signal += 1;
        } else if (!isSymbolRune(r) and r != 0xFFFD) c.signal += 1; // letters of any script
        // everything else (ASCII/CJK punctuation, symbols, emoji) is noise
        i += seq;
    }
    return c;
}

/// T2.3 噪声门：几乎全是标点 / 符号的内容没有信号，却会在排序里像真内容
/// 一样得分（<75% 是字母 / 数字 / 汉字）。原先在 session/memory_ops.zig，
/// 2026-12-11 挪到这里与其它规则放一起（memory_ops 以 `isLowSignal` 之名
/// 继续引用）。
pub fn isLowSignal(content: []const u8) bool {
    const c = countSignal(content);
    if (c.runes == 0) return true;
    return c.signal * 4 < c.runes * 3;
}

/// 入库门用的宽口径（<50%）："压缩梯子 75% 起压，92% 紧急"这种数字 / 百分号
/// 多的事实是正常事实，75% 那条线会把它挡掉。
fn isSymbolsOnly(content: []const u8) bool {
    const c = countSignal(content);
    if (c.runes == 0) return true;
    return c.signal * 2 < c.runes;
}

fn endsWithLeadIn(text: []const u8) bool {
    if (text.len == 0) return false;
    const last = text[text.len - 1];
    if (last < 0x80) return std.mem.indexOfScalar(u8, lead_in_ascii, last) != null;
    for (lead_in_wide) |w| {
        if (std.mem.endsWith(u8, text, w)) return true;
    }
    return false;
}

/// 结尾那个引出标点的宽度（字节）。
fn leadInWidth(t: []const u8) usize {
    const last = t[t.len - 1];
    if (last < 0x80) return 1;
    return std.unicode.utf8ByteSequenceLength(last) catch 3;
}

/// 结尾的收引号 / 收括号（按**字符**比——第二轮审查：原先按字节比，把这些
/// 全角字符的 UTF-8 字节也当成了收尾字符，会把「统一」「这」的最后一个字节
/// 切掉）。
const trailing_closers = [_][]const u8{ "”", "’", "」", "』", "）", ")", "]", "】", "\"", "'" };

/// 说了一半：结尾引出下文，且最后一个小句（上一个句号之后）只有几个字。
/// 「修复：语料分段随机重启，覆盖全部状态：」不算——引出号前面已经是完整
/// 的一句，带得走。
fn isDangling(text: []const u8) bool {
    // 结尾的收引号 / 括号不算：「回复一律用"收到"」不是说了一半。
    var t = std.mem.trim(u8, text, " \t\r\n");
    outer: while (t.len > 0) {
        for (trailing_closers) |closer| {
            if (t.len > closer.len and std.mem.endsWith(u8, t, closer)) {
                t = std.mem.trimEnd(u8, t[0 .. t.len - closer.len], " \t\r\n");
                continue :outer;
            }
        }
        break;
    }
    if (!endsWithLeadIn(t)) return false;
    const body = t[0 .. t.len - leadInWidth(t)];
    var last: usize = 0;
    var i: usize = 0;
    while (i < body.len) {
        const seq = std.unicode.utf8ByteSequenceLength(body[i]) catch 1;
        if (i + seq > body.len) break; // 末尾半个多字节字符（无效 UTF-8）：不越界
        if (seq == 1) {
            const c = body[i];
            // 英文句号只在后面接空白 / 到结尾时算句界——「入口在 src/main.zig：」
            // 的最后一个小句是"入口在 src/main.zig"，不是"zig"。
            if ((c == '.' or c == '!' or c == '?') and (i + 1 == body.len or body[i + 1] == ' ' or body[i + 1] == '\n')) last = i + 1;
        } else if (seq == 3 and (std.mem.eql(u8, body[i .. i + 3], "。") or std.mem.eql(u8, body[i .. i + 3], "！") or std.mem.eql(u8, body[i .. i + 3], "？"))) {
            last = i + 3;
        }
        i += seq;
    }
    const clause = std.mem.trim(u8, body[last..], " \t\r\n");
    return runeCount(clause) <= DANGLING_CLAUSE_RUNES;
}

/// 「12/12 全绿。」：比分后面跟着的"全绿"是汇报结果；「改动 TUI 行为后必须
/// 全绿」是规矩——"全绿"前面（跳过空格）得是数字才算（「30 个全绿」这种带
/// 量词的写法由 cued 那一表的「全绿 + N 个」兜）。
fn scoreThenAllGreen(text: []const u8) bool {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "全绿")) |at| {
        var j = at;
        while (j > 0 and text[j - 1] == ' ') j -= 1;
        if (j > 0 and isDigit(text[j - 1])) return true;
        i = at + "全绿".len;
    }
    return false;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// 旁白的形状：`N/M` 比分、`N%`、"第 N"批次号、`N <量词>`（"6 项""37 个"）。
fn hasProgressCue(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '%' and i > 0 and isDigit(text[i - 1])) return true;
        if (text[i] == '/' and i > 0 and i + 1 < text.len and isDigit(text[i - 1]) and isDigit(text[i + 1])) return true;
        if (std.mem.startsWith(u8, text[i..], "第")) {
            var j = i + 3;
            while (j < text.len and text[j] == ' ') j += 1;
            if (j < text.len and isDigit(text[j])) return true;
        }
        if (isDigit(text[i])) {
            var j = i;
            while (j < text.len and isDigit(text[j])) j += 1;
            while (j < text.len and text[j] == ' ') j += 1;
            for (measure_words) |m| {
                if (std.mem.startsWith(u8, text[j..], m)) return true;
            }
            // 英文：`batch 23` / `step 2` / `round 4`。
            for ([_][]const u8{ "batch ", "step ", "round " }) |w| {
                if (w.len <= i and std.ascii.eqlIgnoreCase(text[i - w.len .. i], w)) return true;
            }
            i = j - 1;
        }
    }
    return false;
}

/// 只查形状（用户原话走这里：太短 / 太长 / 几乎全是符号 / 说了一半）。
pub fn judgeShape(content: []const u8) Verdict {
    if (content.len < MIN_BYTES) return .too_short;
    if (content.len > MAX_BYTES) return .too_long;
    if (isDangling(content)) return .dangling;
    if (isSymbolsOnly(content)) return .low_signal;
    return .keep;
}

/// 工作记忆收的规矩是**用户自己说的**：只查形状，且不查"说了一半"——
/// 用户的话常被换行切断（「别动测试，⏎只改实现」），按句取出来末尾带个
/// 逗号是正常的，不是残句。
pub fn judgeUserRule(content: []const u8) Verdict {
    if (content.len < MIN_BYTES) return .too_short;
    if (content.len > MAX_BYTES) return .too_long;
    if (isSymbolsOnly(content)) return .low_signal;
    return .keep;
}

pub fn worthUserRule(content: []const u8) bool {
    return judgeUserRule(content) == .keep;
}

pub fn judge(content_in: []const u8) Verdict {
    const content = stripOpener(content_in);
    if (content.len < MIN_BYTES) return .too_short;
    if (content.len > MAX_BYTES) return .too_long;
    // symbols-only 放最后：带比分 / 空格的进度旁白也会落在它上面，先给更准的标签。
    if (isDangling(content)) return .dangling;
    const t = std.mem.trim(u8, content, " \t\r\n");
    if (startsWithAnyCi(t, &speech_openers) or containsAnyCi(t, &speech_markers)) return .assistant_speech;
    if (containsAnyCi(t, &offer_markers) and (std.mem.endsWith(u8, t, "？") or t[t.len - 1] == '?')) return .assistant_speech;
    if (containsAnyCi(t, &narration_markers)) return .assistant_speech;
    if (containsAny(t, &status_markers)) return .status_report;
    if ((containsAny(t, &status_cued) or containsAnyCi(t, &status_cued_en)) and hasProgressCue(t)) return .status_report;
    if (scoreThenAllGreen(t)) return .status_report;
    if (containsAny(t, &self_description)) return .self_description;
    if (isSymbolsOnly(content)) return .low_signal;
    return .keep;
}

pub fn worthStoring(content: []const u8) bool {
    return judge(content) == .keep;
}

/// 日志 / 提示行用的短标签。
pub fn label(v: Verdict) []const u8 {
    return switch (v) {
        .keep => "keep",
        .too_short => "too short",
        .too_long => "whole-message dump",
        .low_signal => "mostly symbols",
        .dangling => "cut off mid-sentence",
        .assistant_speech => "assistant talking to the user",
        .status_report => "progress report",
        .self_description => "self-description",
    };
}

// ──── Tests ────

fn expectVerdict(content: []const u8, want: Verdict) !void {
    const got = judge(content);
    if (got != want) {
        std.debug.print("judge({s}) = {s}, want {s}\n", .{ content, @tagName(got), @tagName(want) });
        return error.TestUnexpectedResult;
    }
}

test "worth: durable statements pass" {
    const keep = [_][]const u8{
        "按照一定进度慢慢写，不要一次写太多，容易把上下文占满。",
        "回复使用中文，即使打招呼时混用了英文（hello）。",
        "hash_table 的 put 遇到墓碑槽不能停，同 key 可能还在探测链后方。",
        "问题：测试集落在未见状态上。修复：语料分段随机重启，覆盖全部状态：",
        "sqlite 以 THREADSAFE=0 编译，库只能在主线程用。",
        "下次先问清要不要继续，不要凭历史记忆自作主张接着写。",
        "The cache is never invalidated here, so restart the process after a config change.",
        "用户说测试全部通过之后再提交。",
        "压缩梯子 75% 起压，92% 紧急，压后目标 45%。",
        // 用户立的规矩里也有这些词——不算旁白。
        "每批做完不要停。继续下一批，直到全部做完。",
        "出错时说一句抱歉就行，不要长篇道歉。",
        "不要每次都问要不要我继续，直接做。",
        "以后改配置之前需要我确认。",
        "用户希望被叫做老张，是后端工程师。",
    };
    for (keep) |c| try expectVerdict(c, .keep);
}

test "worth: the assistant's own talk is not a fact" {
    try expectVerdict("Hello again! 😄 I'm here and ready whenever you have a task", .assistant_speech);
    try expectVerdict("你好！要不要我先看看 PROGRESS.md，确认进度然后继续写？还是有其他任务？", .assistant_speech);
    try expectVerdict("通讯一切正常 ✅ 要不要我先看看当前状态？", .assistant_speech);
    try expectVerdict("你说得对，抱歉。你只是打了个招呼，我却接着写项目了。", .assistant_speech);
    try expectVerdict("助手名为 Ziv，是在用户终端工作的 AI 编程代理，可直接读写文件。", .self_description);
    try expectVerdict("面对单独的 hello 打招呼，助手正确地用中文问候并询问任务。", .self_description);
}

test "worth: progress reports and cut-off sentences are dropped" {
    try expectVerdict("第 22 批（堆家族 4 个）全过。更新 TODO，继续第 23 批。", .status_report);
    try expectVerdict("12/12 全绿。批次 19（持久化板块收尾）：memtable、fractal_tree 全部完成。", .status_report);
    try expectVerdict("pty 套件有 66 个场景，改动 TUI 行为后必须全绿。", .keep); // "全绿"前面不是比分：是规矩
    try expectVerdict("第 4 个通过（97.7% 准确率）。继续写 NSP、因果LM。", .status_report);
    try expectVerdict("FM-Index 全过（banana 定位 0/15 正确）。继续 wavelet tree。", .status_report);
    try expectVerdict("6 项全部修完。现在收尾：全量重编回归，确认没有引入新问题。", .status_report);
    try expectVerdict("确认根因：回代必须按主元列降序。修复正式文件：", .dangling);
    // 客套开头不算事实的一部分：去掉之后再判。
    try expectVerdict("你说得对，构建统一用 zig build，不再用 make。", .keep);
    try expectVerdict("你说得对，抱歉。你只是打了个招呼，我却接着写项目了。", .assistant_speech);
    try expectVerdict("明白了，以后提交前只跑受影响模块的测试。", .keep);
}

test "worth: durable rules that merely contain status / self-description words pass (2026-12-11 审查修正)" {
    const keep = [_][]const u8{
        "每完成一项就更新 TODO.md 里的状态，不要攒到最后。",
        "编译警告要全部修完才能提交。",
        "修完编译错误后继续第二轮测试前要先清缓存。",
        "用户是一名 AI 算法工程师，偏好中文回复。",
        "这个项目是一个 AI 对话数据的测试集。",
        "本项目做的是终端编程代理。",
        "不要每次都问有什么可以帮忙的，直接动手。",
        "入口在 src/main.zig：",
        "回复一律用\"收到\"",
        "Функция parse_orders обрабатывает 30 тысяч строк за две секунды.",
        "كل اختبار يجب أن يمر قبل الدمج ويجب تشغيل الاختبارات المتأثرة فقط.",
    };
    for (keep) |c| try expectVerdict(c, .keep);
    // 旁白仍然挡得住。
    try expectVerdict("6 项全部修完。现在收尾：全量重编回归，确认没有引入新问题。", .status_report);
    try expectVerdict("第 22 批（堆家族 4 个）全过。更新 TODO，继续第 23 批。", .status_report);
    try expectVerdict("你好！有什么可以帮你的吗？需要我先看看当前状态吗？", .assistant_speech);
    try expectVerdict("要不要我先看看当前状态。", .assistant_speech); // 不带问号：靠"我先看看"这类旁白词
    try expectVerdict("我先看看进度，然后继续。", .assistant_speech);
    try expectVerdict("Would you like me to continue with the next batch?", .assistant_speech);
    // 真模型实测漏过的一条：把进度旁白包装成了"技术事实"。
    try expectVerdict("用户工作采用分批修改流程，正进行第 4 批改动。", .status_report);
    try expectVerdict("Updated the TODO, continuing with batch 23.", .status_report);
    // 收尾字符按字符比：这几个字的最后一个字节恰好是某个全角收括号的字节。
    try expectVerdict("新建的配置文件统一用 YAML，不要用 INI：", .keep);
    try expectVerdict("出错时先看日志再下结论，不要凭感觉改这", .keep);
    // 用户原话只查形状：带"助手口吻"的词也收。
    try std.testing.expectEqual(Verdict.keep, judgeUserRule("不好意思，以后回复用中文。"));
    try std.testing.expectEqual(Verdict.keep, judgeUserRule("别再自称是一个 AI 助手。"));
    try std.testing.expectEqual(Verdict.keep, judgeUserRule("以后注释一律写中文，")); // 行尾的逗号（话被换行切断）不算说了一半
}

test "worth: stripOpener removes a conversational opener, nothing else" {
    try std.testing.expectEqualStrings("构建统一用 zig build。", stripOpener("你说得对，构建统一用 zig build。"));
    try std.testing.expectEqualStrings("只跑受影响模块的测试。", stripOpener("好的，明白了，只跑受影响模块的测试。"));
    try std.testing.expectEqualStrings("抱歉次数太多不好。", stripOpener("抱歉次数太多不好。")); // 不是开头的客套
    try std.testing.expectEqualStrings("", stripOpener("好的，"));
}

test "worth: shape gates" {
    try expectVerdict("太短", .too_short);
    try expectVerdict("。。。！！！？？", .low_signal);
    var long: [2400]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = "abcdef"[i % 6];
    try expectVerdict(&long, .too_long);
    try std.testing.expect(!worthStoring(&long));
    try std.testing.expect(worthStoring("提交前先跑一遍测试。"));
    try std.testing.expectEqualStrings("keep", label(.keep));
}
