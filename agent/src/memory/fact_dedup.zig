//! 事实查重（2026-11-27 续批 #18；修复批 A3 收紧；复审 N-g / 第三轮复审补词面缺口）。
//!
//! 背景：事实入库原先只靠内容哈希去重——同一句话原样再来一次是覆盖，
//! 换几个字就是新增。几个会话之后，同一件事在库里躺着好几个版本。
//!
//! **修复批 A3 的裁定：只做无损合并（宁漏勿错）。** 初版曾用"编辑相似度
//! ≥ 0.85 就当同一件事、改了值以新为准"，实测它把三条并列事实并成一条
//! （「服务 A 的超时 30 秒」对「服务 B 的超时 30 秒」）、把变短了的新值
//! 整条丢掉（「上限 50」←「上限 5」留了旧的 50）——错合并永久丢一条真
//! 事实，漏合并只是多留一条旧说法（有 /memory forget）。现在的规则只有
//! 三条，全部无损：
//!
//!   · 归一化相等（只差句读 / 全半角 / 大小写）→ same_fact；
//!   · 剔除否定标记后相等、且**恰好一侧**真的剔掉过否定（「提交 dist」↔「不要
//!     提交 dist」）→ superseded（以新说法为准——这是唯一允许覆盖的情形，
//!     因为两条不可能同时成立）。两侧都有否定的（「不要提交 dist」↔「没提交
//!     dist」，规则与状态）谁也不覆盖谁——落到下面的规则（第五轮复审 I-1）；
//!   · 否定同侧 + 一条是另一条的子串（≥5 个码点，两端在词边界上）→
//!     same_fact，正文留归一化后较长的一条（「多了细节」）；否定异侧的
//!     包含**不合并**——短的那条是被长的推翻（或被长的补充否定）的说法；
//!   · 其余 → distinct（照旧新增）。**"改了一个值"不再自动合并**——
//!     新旧两条都在，新的更新时间更晚、排前面；旧的想清掉用
//!     /memory forget。
//!
//! **归一化只丢句读，不丢值（复审 N-g / 第三轮 B-1、B-2、B-6、B-8）。**
//! 归一化丢符号曾把「超时 1.5 秒」并进「超时 15 秒」；只保留 `< > = +`
//! 又漏了 `!`（`a != b` 等于 `a = b`）、`#`（C# 等于 C）、隔空格的 `-`
//! （`3 - 5` 等于 `35`）。现在的口径：
//!   · 运算符恒保留：`+ - * / < = > | ~ ^ % & #`，以及 `!`（后面紧跟 `=`
//!     或 ASCII 字母数字时——`!=`、`!flag`；句末感叹号照旧丢）；
//!   · 词内标点保留：`. _ :` 等**夹在两个 ASCII 系字母数字之间**时
//!     （`1.5`、`10:30`、`deploy.sh`、`node_modules`）。两侧是汉字的不算
//!     ——「回复用中文，保持简洁」的逗号是句读，与「回复用中文。保持简洁」
//!     「回复用中文 保持简洁」归一化后相同；
//!   · 数字后面 1–4 个字母是单位：**首字母**与 b / B 的大小写不折叠（用户
//!     裁定 2026-11-28）——`10 mW` ≠ `10 MW`（毫瓦 / 兆瓦）、`5 B` ≠ `5 b`
//!     （字节 / 比特）、`10 Mb/s` ≠ `10 MB/s`（兆比特 / 兆字节）；写法习惯的
//!     差异（`MB` / `mb`、`kW` / `KW`）也判两条，宁漏勿错；
//!   · 词边界把词内符号算在同一个词里：「build.zig」不是「build.zig.zon」
//!     的子串匹配（尾部 `g` 与 `.` 属于同一个词）。
//! 这些只会让合并更严，不会让原先 distinct 的两条变成合并。
//!
//! **否定翻转只认"整字 / 整词"（复审 N-g / 第三轮 B-3、B-4）。** 否定剔除
//! 分两种剔法各比一次：「否定字 + 助动词」（不要 / 禁止 / 避免，两字一起
//! 删）与「只删否定字」（不缓存、禁 push）。否定字后面跟的是别的字时只删
//! 否定字——「不锈钢」剔完是「锈钢…」，对不上任何说法。否定字表：不 勿
//! 禁 避 别 没 未，外加双字否定 无需 / 无须 / 并非（「无」「并」单独不算）。
//! 构词能力强的字做排除：「分别 / 区别 / 别名 / 别的 / 别人」里的「别」、
//! 「未来」里的「未」。英文缩略否定按结构认——撇号**紧挨在词尾 `nt` 之前**
//! （aren't / wasn't），表内表外走同一个结算函数；反引号、引号不是撇号
//! （`` `client` `` 不是否定）。全角 ASCII 区（ＮＯＴ、ｄｏｎ＇ｔ）折成半角
//! 之后再判——极性与剔除同一口径（第五轮复审 N-1）。
//!
//! **破折号两侧可以隔空白（第五轮复审 R-1）。** 「重试 3 — 5 次」的破折号
//! 曾因为直接邻居是空格被整个丢掉，与「重试 35 次」归一化后相同；现在两侧
//! 跳过空白找邻居，都是 ASCII 系字母数字才折成 `-`。
//!
//! **非 ASCII 的字母与符号不丢（第四轮复审 B2）。** "只丢句读"起初只对
//! ASCII 成立：所有非 ASCII、非汉字的码点一律丢——「重试 3—5 次」等于
//! 「重试 35 次」、「dev → main」等于「dev ← main」、「α 版本」等于「β 版本」、
//! 「5 μs」等于「5 s」、「naïve」等于「nave」。现在按 Unicode 类别（utf8proc，
//! 仓库已有的依赖）决定：字母（转小写）、数字、组合标记、符号 → 保留；标点、
//! 空白、控制 → 丢；夹在两个 ASCII 系字母数字之间的破折号类（— – ‒ 〜 −）
//! 折成 `-`。
//!
//! **翻转必须真的剔掉过否定（第四轮复审 B1）。** 剔除否定时英文词只留前
//! 16 个字节做匹配——超过 16 字符的标识符（`extractSessionMemoriesBounded`）
//! 截断之后与只差后缀的另一个标识符（`extractSessionMemories`）"剔除后相等"，
//! 规则②在两侧都没有否定的情况下判了 superseded，唯一允许覆盖的口子被绕过。
//! 现在匹配仍只看前 16 个字节（否定词都短），输出是整词；规则②要求至少
//! 一侧确实剔掉过否定标记。
//!
//! 词面方法的上限（如实记录）：
//!   · 真正的"换个说法"识别不了 → 新增（两条近似共存，靠注入排序分先后）；
//!   · 「无」单独不是否定——"无状态/无符号/无缝"把它当否定会把两条都成立
//!     的事实判成翻转（「无需」「无须」是双字否定，另算）；
//!   · 英文 be 形否定（aren't / wasn't cached ↔ are cached）不做翻转：要连
//!     后面的 are / was 一起删才对得上，词面上分不清它是不是普通动词。极性
//!     判断认得它们，所以包含判定不会把它们和肯定句并成一条；
//!   · 表外否定（莫 / 甭 / 非、停止 / 防止 / 跳过）与「不能再 X」这类夹了
//!     副词的否定：极性可能判成肯定句 → 保守漏判或（两侧都判错时）合并，
//!     已知上限；
//!   · 「X 不可 Y」（约束）对「X Y」（状态）剔否定后相等，会判翻转——两条
//!     并列的说法词面上分不开；
//!   · 子串包含判"多了细节"没有语义理解，极端构造下仍可能碰巧包含。
const std = @import("std");
const embedding = @import("../util/embedding.zig");
/// Unicode 类别表（deps/utf8proc，随二进制一起编进去；宽度判定早就在用它）。
const up = @import("utf8proc");

/// 子串包含：短的一条至少这么长才算"同一件事多了细节"（「回复用中文」
/// ⊂「回复用中文，代码注释也用中文」）。四个字以下太容易碰巧包含。
pub const CONTAIN_MIN_LEN: usize = 5;
/// 词面余弦预筛：明显无关的（< PREFILTER_COS）不必再比。
///
/// **它是硬门，不是"只省计算"**。findFactInSlot 先过这道门，再跑 classify
/// ——余弦不到线的两条一律 distinct。所以 classify 判得出的合并，余弦预筛
/// 必须放行；调低 PREFILTER_COS 只会多合并，调高会让 classify 的规则失效
/// 一部分。
pub const PREFILTER_COS: f32 = 0.20;
/// 归一化码点上限：事实正文 ≤ injection.MAX_CONTENT_BYTES（600 B）→ 码点 ≤ 600。
pub const MAX_RUNES: usize = 600;

pub const Verdict = enum {
    /// 同一件事：原地更新；正文留归一化后较长的一条。
    same_fact,
    /// 新说法推翻旧条目（只差否定标记）：以新为准。
    superseded,
    /// 不是一回事：新增。
    distinct,
};

fn isWordCjk(cp: u21) bool {
    return (cp >= 0x3040 and cp <= 0x30FF) or // 假名
        (cp >= 0x3400 and cp <= 0x9FFF) or // 汉字
        (cp >= 0xAC00 and cp <= 0xD7AF) or // 谚文
        (cp >= 0xF900 and cp <= 0xFAFF); // 兼容表意文字
}

/// "ASCII 系"字母数字：半角的，以及全角区里对应的那些。不含汉字。
fn isAsciiIshAlnum(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp));
    if (cp >= 0xFF01 and cp <= 0xFF5E) return std.ascii.isAlphanumeric(@intCast(cp - 0xFEE0));
    return false;
}

/// 恒保留的 ASCII 运算符：改一个意思就变——`<` 与 `>`、`C` 与 `C#`、
/// `3 - 5` 与 `35`。前后有没有空格都留。
fn isOperatorAscii(c: u8) bool {
    return switch (c) {
        '+', '-', '*', '/', '<', '=', '>', '|', '~', '^', '%', '&', '#' => true,
        else => false,
    };
}

/// text[i] 起的那个码点；越界 / 不是合法 UTF-8 → null。
fn runeAt(text: []const u8, i: usize) ?u21 {
    if (i >= text.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + len > text.len) return null;
    return std.unicode.utf8Decode(text[i .. i + len]) catch null;
}

/// 结束于 text[i] 的那个码点（按 UTF-8 倒着找回起始字节）；i == 0 → null。
fn runeBefore(text: []const u8, i: usize) ?u21 {
    var start = i;
    var steps: usize = 0;
    while (start > 0 and steps < 4) {
        start -= 1;
        steps += 1;
        if (text[start] & 0xC0 == 0x80) continue; // UTF-8 续字节
        return std.unicode.utf8Decode(text[start..i]) catch null;
    }
    return null;
}

/// 折成半角后的 ASCII 符号 `c`（位于 text[i .. i+len]）去留（normalize 与
/// stripNegation 共用——两边口径必须一致，否则"只差否定"永远对不上）：
///   · 空白与控制字符 → 恒丢；
///   · 运算符 → 恒保留；
///   · `!` → 后面紧跟 `=` 或 ASCII 字母数字才留（`!=`、`!flag`）；句末、
///     汉字前的感叹号是句读；
///   · 撇号 / 反引号 / 引号 → 恒丢（don't 与 dont 是一个词）；
///   · 其它标点（`. _ : , ;` …）→ 夹在两个 ASCII 系字母数字之间才留
///     （`1.5`、`10:30`、`deploy.sh`）。两侧是汉字的是句读：「回复用中文，
///     保持简洁」「回复用中文。保持简洁」「回复用中文 保持简洁」相同。
fn keepSymbol(text: []const u8, i: usize, len: usize, c: u8) ?u8 {
    if (c <= 0x20 or c == 0x7F) return null;
    if (isOperatorAscii(c)) return c;
    const after = runeAt(text, i + len) orelse return null;
    if (c == '!') {
        // 后面紧跟 `=` 或 ASCII 系字母数字（全角的也算，第五轮复审 N-5：
        // `！ｆｌａｇ` 的感叹号曾被丢，与 `flag` 归一化后相同）才留。
        return if (after == '=' or isAsciiIshAlnum(after)) '!' else null;
    }
    if (c == '\'' or c == '`' or c == '"') return null;
    const before = runeBefore(text, i) orelse return null;
    return if (isAsciiIshAlnum(after) and isAsciiIshAlnum(before)) c else null;
}

/// 结束于 text[i] 的那个码点及其字节长（i == 0 / 不是合法 UTF-8 → null）。
fn runeBeforeLen(text: []const u8, i: usize) ?struct { cp: u21, len: usize } {
    var start = i;
    var steps: usize = 0;
    while (start > 0 and steps < 4) {
        start -= 1;
        steps += 1;
        if (text[start] & 0xC0 == 0x80) continue; // UTF-8 续字节
        const cp = std.unicode.utf8Decode(text[start..i]) catch return null;
        return .{ .cp = cp, .len = i - start };
    }
    return null;
}

/// text[i] 起的码点及其字节长（越界 / 不是合法 UTF-8 → null）。
fn runeAtLen(text: []const u8, i: usize) ?struct { cp: u21, len: usize } {
    if (i >= text.len) return null;
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return null;
    if (i + len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[i .. i + len]) catch return null;
    return .{ .cp = cp, .len = len };
}

/// 字母（半角，或全角 ASCII 区里的字母——折成半角后按 ASCII 判）。
fn isLetterCp(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp));
    return (cp >= 0xFF21 and cp <= 0xFF3A) or (cp >= 0xFF41 and cp <= 0xFF5A);
}

fn isDigitCp(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isDigit(@intCast(cp));
    return cp >= 0xFF10 and cp <= 0xFF19;
}

fn isSpaceCp(cp: u21) bool {
    return cp == ' ' or cp == '\t' or cp == 0x3000 or catOf(cp) == .space;
}

/// 数字后面的"单位"里哪些字母保留大小写（用户裁定 2026-11-28：**首字母也
/// 保留**）。`text[at..]` 是那个字母的码点（半角，或全角 ASCII 区——折成
/// 半角后是 `c`），它所在的字母串（1–4 个字母）紧跟数字（可隔空白）：
///   · 字母串的**首字母**——SI 词头的大小写有意义：`10 mW`（毫瓦）≠ `10 MW`
///     （兆瓦）、`5 pF` ≠ `5 PF`；单个字母同理：`5 B`（字节）≠ `5 b`（比特）；
///   · 字母串里的 b / B——`10 Mb/s`（兆比特）≠ `10 MB/s`（兆字节）。
/// 其余字母照常折叠。代价是写法习惯的差异也判成两条（`MB` / `mb`、`kW` /
/// `KW`、`x2 API` / `x2 api`）——宁漏勿错：多留一条旧说法，不冒错合并的险。
/// 第四轮曾把首字母折掉（只留 b / B），`10 mW` = `10 MW` 是那一轮带出来的。
fn keepCase(text: []const u8, at: usize, c: u8) bool {
    if (!std.ascii.isAlphabetic(c)) return false;
    // 字母串 [s, e)，按码点走（全角字母是 3 字节）
    var s = at;
    var run: usize = 1;
    while (runeBeforeLen(text, s)) |pb| {
        if (!isLetterCp(pb.cp)) break;
        s -= pb.len;
        run += 1;
    }
    const own = runeAtLen(text, at) orelse return false;
    var e = at + own.len;
    while (runeAtLen(text, e)) |nc| {
        if (!isLetterCp(nc.cp)) break;
        e += nc.len;
        run += 1;
    }
    // 数字语境：字母串前面（可隔空白）是数字。不是的，整个字母串照常折叠
    // （「Web」里的 b 不保留，否则 `Web` ≠ `web`）。
    var p = s;
    const after_digit = blk: {
        while (runeBeforeLen(text, p)) |pb| {
            if (isSpaceCp(pb.cp)) {
                p -= pb.len;
                continue;
            }
            break :blk isDigitCp(pb.cp);
        }
        break :blk false;
    };
    if (!after_digit or run > 4) return false;
    if (c == 'b' or c == 'B') return true;
    return at == s;
}

/// Unicode 类别（utf8proc 的编号）。
const Cat = enum(u8) {
    unassigned = 0,
    upper = 1,
    lower = 2,
    title = 3,
    modifier = 4,
    other_letter = 5,
    mark_nonspacing = 6,
    mark_spacing = 7,
    mark_enclosing = 8,
    digit = 9,
    number_letter = 10,
    number_other = 11,
    punct_connector = 12,
    punct_dash = 13,
    punct_open = 14,
    punct_close = 15,
    punct_initial_quote = 16,
    punct_final_quote = 17,
    punct_other = 18,
    symbol_math = 19,
    symbol_currency = 20,
    symbol_modifier = 21,
    symbol_other = 22,
    space = 23,
    _,
};

fn catOf(cp: u21) Cat {
    return @enumFromInt(@as(u8, @intCast(up.utf8proc_category(@intCast(cp)))));
}

/// 夹在两个 ASCII 系字母数字之间的位置（`i` 是码点起点，`len` 是它的字节长），
/// 两侧可以隔空白。第五轮复审 R-1：只看原文直接邻居时，带空格的破折号被整个
/// 丢掉——`重试 3 — 5 次` 与 `重试 35 次`、`端口 8000 — 8080` 与 `端口 80008080`
/// 归一化后相同；第四轮 B2 只修了破折号紧贴数字的写法。
fn betweenAlnum(text: []const u8, i: usize, len: usize) bool {
    var p = i + len;
    const after: ?u21 = blk: {
        while (runeAtLen(text, p)) |nc| {
            if (isSpaceCp(nc.cp)) {
                p += nc.len;
                continue;
            }
            break :blk nc.cp;
        }
        break :blk null;
    };
    if (!isAsciiIshAlnum(after orelse return false)) return false;
    var q = i;
    const before: ?u21 = blk: {
        while (runeBeforeLen(text, q)) |pb| {
            if (isSpaceCp(pb.cp)) {
                q -= pb.len;
                continue;
            }
            break :blk pb.cp;
        }
        break :blk null;
    };
    return isAsciiIshAlnum(before orelse return false);
}

/// 非 ASCII、非全角 ASCII 区、非日韩汉字的码点 → 要写入的码点（不保留 → null）。
///   · U+2212（minus sign）→ `-`；
///   · 破折号类（— – ‒ ― 〜 等等）：夹在两个 ASCII 系字母数字之间时折成
///     `-`（范围号：「重试 3—5 次」≠「重试 35 次」；两侧可隔空白：「3 — 5」），
///     其余位置是句读，丢；
///   · 字母 → 小写；数字、组合标记、符号 → 原样；
///   · 标点、空白、控制、未分配、私用 → 丢。
fn keepNonAscii(text: []const u8, i: usize, len: usize, cp: u21) ?u21 {
    if (cp == 0x2212) return '-';
    return switch (catOf(cp)) {
        .upper, .lower, .title, .modifier, .other_letter => @intCast(up.utf8proc_tolower(@intCast(cp))),
        .mark_nonspacing, .mark_spacing, .mark_enclosing, .digit, .number_letter, .number_other => cp,
        .symbol_math, .symbol_currency, .symbol_modifier, .symbol_other => cp,
        .punct_dash => if (betweenAlnum(text, i, len)) '-' else null,
        else => null,
    };
}

/// 归一化：实词字符 + 运算符 + 词内标点（规则见 keepSymbol）+ 单位的
/// 大小写（见 keepCase）；短横 / 短破折号（en dash）统一成 `-`。所以
/// 「用中文。」与「用中文」归一化后相同，「超时 1.5 秒」与「超时 15 秒」、
/// 「a != b」与「a = b」不同。返回写入 out 的码点数。
pub fn normalize(text: []const u8, out: *[MAX_RUNES]u21) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and n < out.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += len;
            continue;
        };
        if (cp < 0x80) {
            const c: u8 = @intCast(cp);
            if (std.ascii.isAlphanumeric(c)) {
                out[n] = if (std.ascii.isAlphabetic(c) and keepCase(text, i, c)) c else std.ascii.toLower(c);
                n += 1;
            } else if (keepSymbol(text, i, len, c)) |k| {
                out[n] = k;
                n += 1;
            }
        } else if (cp >= 0xFF01 and cp <= 0xFF5E) {
            // 全角 ASCII 区：还原成半角后走同一道筛（单位大小写也是同一口径）
            const c: u8 = @intCast(cp - 0xFEE0);
            if (std.ascii.isAlphanumeric(c)) {
                out[n] = if (std.ascii.isAlphabetic(c) and keepCase(text, i, c)) c else std.ascii.toLower(c);
                n += 1;
            } else if (keepSymbol(text, i, len, c)) |k| {
                out[n] = k;
                n += 1;
            }
        } else if (isWordCjk(cp)) {
            out[n] = cp;
            n += 1;
        } else if (keepNonAscii(text, i, len, cp)) |k| {
            out[n] = k;
            n += 1;
        }
        i += len;
    }
    return n;
}

/// 归一化后的长度（码点数）——"哪一版信息更多"按它比，句读不算数。
pub fn normalizedLen(text: []const u8) usize {
    var buf: [MAX_RUNES]u21 = undefined;
    return normalize(text, &buf);
}

/// Levenshtein 距离，超过 `limit` 就提前收工并返回 limit+1。行最小值随行数
/// 单调不降，所以提前退出是安全的。两个缓冲都在栈上（约 4.8 KB）。
/// 修复批 A3 后 classify 不再用它；保留给 storeFact 挑"最像的命中"用。
pub fn boundedEditDistance(a: []const u21, b: []const u21, limit: usize) usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;
    const long_ = if (a.len >= b.len) a else b;
    const short = if (a.len >= b.len) b else a;
    if (long_.len - short.len > limit) return limit + 1;
    var prev: [MAX_RUNES + 1]u32 = undefined;
    var cur: [MAX_RUNES + 1]u32 = undefined;
    for (0..short.len + 1) |j| prev[j] = @intCast(j);
    for (long_, 0..) |ca, i| {
        cur[0] = @intCast(i + 1);
        var row_min: u32 = cur[0];
        for (short, 0..) |cb, j| {
            const cost: u32 = if (ca == cb) 0 else 1;
            const v = @min(@min(cur[j] + 1, prev[j + 1] + 1), prev[j] + cost);
            cur[j + 1] = v;
            if (v < row_min) row_min = v;
        }
        if (row_min > limit) return limit + 1;
        @memcpy(prev[0 .. short.len + 1], cur[0 .. short.len + 1]);
    }
    return prev[short.len];
}

/// 归一化编辑相似度（1 - 距离/较长一方的长度），0..1。测试与"挑最像命中"用。
pub fn editSimilarity(a_text: []const u8, b_text: []const u8) f32 {
    var na_buf: [MAX_RUNES]u21 = undefined;
    var nb_buf: [MAX_RUNES]u21 = undefined;
    const na = normalize(a_text, &na_buf);
    const nb = normalize(b_text, &nb_buf);
    if (na == 0 or nb == 0) return 0;
    const a = na_buf[0..na];
    const b = nb_buf[0..nb];
    const maxlen = @max(a.len, b.len);
    const d = boundedEditDistance(a, b, maxlen);
    return @as(f32, @floatFromInt(maxlen - d)) / @as(f32, @floatFromInt(maxlen));
}

// ─── 否定标记 ─────────────────────────────────────────────────────────
// 中文认单字，英文按整词。注意：
//   · 「无」「并」单独不在表里（无状态 / 无符号 / 并行）；「无需」「无须」
//     「并非」是双字否定，整词才认；
//   · 缩略否定（can't/won't/isn't…）归一化后是 cant/wont/isnt，常见的都收录；
//     表外的（aren't / wasn't / hasn't…）按结构认——撇号紧挨在词尾 nt 之前。
//     表内表外都走 settleNegWord：极性判断与剔除否定同一个口径；
//   · 弯撇号 U+2019 与 ASCII 撇号同待遇（don’t → dont）；反引号、引号
//     不是撇号（`client` 是个带强调的普通词）。

const neg_words = [_][]const u8{
    "not",    "no",     "never",  "without", "avoid",   "dont",   "cannot", "cant",
    "wont",   "isnt",   "doesnt", "shouldnt", "wouldnt", "couldnt", "arent",  "wasnt",
    "werent", "hasnt",  "havent", "hadnt",   "didnt",   "mustnt", "neednt", "mightnt",
    "shant",  "aint",
};
const neg_runes = [_]u21{ '不', '勿', '禁', '避', '别', '没', '未' };

/// 否定字后面若是这些助动词 / 语素，它们离开否定就没有意思，剔否定时连同
/// 否定字一起删（不要 / 不能 / 再 / 禁止 / 避免……）。别的字（动词、名词）
/// 保留——「不用 WAL」剔完是「用 WAL」，「不锈钢」剔完是「锈钢」。
const neg_aux_runes = [_]u21{ '要', '能', '会', '用', '再', '该', '应', '许', '须', '准', '必', '可', '想', '得', '需', '肯', '愿', '敢', '够', '让', '给', '止', '免' };

/// 双字否定的第二个字 → 它前面必须是哪个字。
fn negBigramBefore(cp: u21) ?u21 {
    return switch (cp) {
        '需', '须' => '无',
        '非' => '并',
        else => null,
    };
}

fn isNegWord(w: []const u8) bool {
    for (neg_words) |n| {
        if (std.mem.eql(u8, w, n)) return true;
    }
    return false;
}

fn isNegRune(cp: u21) bool {
    for (neg_runes) |r| {
        if (cp == r) return true;
    }
    return false;
}

fn isNegAux(cp: u21) bool {
    for (neg_aux_runes) |r| {
        if (cp == r) return true;
    }
    return false;
}

/// 「别」「未」构词能力强，这些组合里的那一个字不是否定：分别 / 区别 /
/// 未来……。不排除的话「需分别维护」会被判成否定句，两条都不带真否定的
/// 说法被当成"同侧"而合并。
/// 「没」不做排除：它的构词（出没 / 淹没 / 没收）远少于「输出没有」「退出
/// 没做」这类真否定，按前一个字排除会把真否定判成肯定——那才是有害方向。
fn isCompoundNeg(cp: u21, before: ?u21, after: ?u21) bool {
    const in = struct {
        fn set(c: u21, s: []const u21) bool {
            for (s) |x| if (x == c) return true;
            return false;
        }
    }.set;
    return switch (cp) {
        '别' => blk: {
            if (after) |a| {
                // 别名 / 别墅；别的 / 别人（第五轮复审 N-2：「改别的文件」曾被判成
                // 否定句）。只加这两个：处 / 家 / 国 一类字后面也接动词
                // （「别处理」是真否定），加进去会把真否定判成肯定。
                if (in(a, &[_]u21{ '名', '墅', '的', '人' })) break :blk true;
            }
            break :blk before != null and in(before.?, &[_]u21{ '分', '区', '级', '类', '性', '特', '差', '个', '识', '辨', '判', '告', '离', '送', '挥', '甄', '鉴', '错', '辞', '有', '之', '派', '各', '具' });
        },
        '未' => after != null and after.? == '来',
        else => false,
    };
}

/// text[at ..] 处（`at` 是 `cp` 之后的位置）的 `cp` 是不是一个否定标记。
/// `before` 是紧挨着的前一个实词汉字（没有就是 null）。hasNegation 与
/// stripNegationMode 都用它——两处口径一致，否则会出现"剔了否定却不算
/// 否定句"的错位。
fn isNegAt(text: []const u8, cp: u21, at: usize, before: ?u21) bool {
    if (negBigramBefore(cp)) |b| {
        return before != null and before.? == b;
    }
    if (!isNegRune(cp)) return false;
    return !isCompoundNeg(cp, before, runeAt(text, at));
}

/// 有没有否定标记。
pub fn hasNegation(text: []const u8) bool {
    var found = false;
    var word: [16]u8 = undefined;
    var wl: usize = 0;
    var apostrophe_at: ?usize = null; // 词内撇号落在 word 的哪个下标
    var i: usize = 0;
    var prev_cjk: ?u21 = null; // 紧挨着的前一个实词汉字（构词 / 双字否定用）
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += len;
            continue;
        };
        i += len;
        if (cp == 0x2019 or cp == '\'' or cp == 0xFF07) { // 词内撇号：don’t / don't / ｄｏｎ＇ｔ → dont
            if (wl > 0 and apostrophe_at == null) apostrophe_at = wl;
            continue;
        }
        // 全角 ASCII 区折成半角——与 stripNegationMode 同一口径（第五轮复审
        // N-1：`ＮＯＴ run tests` 剔除时认得、判极性时不认得，两处不一致）。
        const ascii: ?u8 = if (cp < 0x80) @as(u8, @intCast(cp)) else if (cp >= 0xFF01 and cp <= 0xFF5E) @as(u8, @intCast(cp - 0xFEE0)) else null;
        if (ascii) |c| {
            if (std.ascii.isAlphanumeric(c)) {
                if (wl < word.len) word[wl] = std.ascii.toLower(c);
                wl += 1;
                prev_cjk = null;
                continue;
            }
        }
        // 词尾：结算攒着的英文词（反引号、引号、空白都是词边界）
        found = found or settleNegWord(word[0..@min(wl, word.len)], wl <= word.len, apostrophe_at);
        wl = 0;
        apostrophe_at = null;
        if (isWordCjk(cp)) {
            if (isNegAt(text, cp, i, prev_cjk)) found = true;
            prev_cjk = cp;
        } else {
            prev_cjk = null;
        }
    }
    found = found or settleNegWord(word[0..@min(wl, word.len)], wl <= word.len, apostrophe_at);
    return found;
}

/// 词尾结算：表内的否定词，或"撇号紧挨在词尾 nt 之前"的缩略否定
/// （aren't / wasn't / hasn't / didn't…表外的也认得）。撇号在别的位置不算：
/// `'current'`、`client's`、`` `client` `` 都不是否定。
fn settleNegWord(w: []const u8, fits: bool, apostrophe_at: ?usize) bool {
    if (w.len == 0 or !fits) return false;
    if (isNegWord(w)) return true;
    if (apostrophe_at) |a| return a + 1 == w.len and std.mem.endsWith(u8, w, "nt");
    return false;
}

/// 剔除否定标记后的归一化码点序列（用于"只差否定"的判定）。写入 out，
/// 返回长度。字符口径与 normalize 相同（keepSymbol / keepCase）。英文删
/// 否定词（含缩略，撇号两种形态都当连接符），do/does/did + not 连助动词
/// 一起回退。
pub const StripMode = enum {
    /// 否定字 + 助动词（不要 / 禁止 / 避免…）：两个字一起删。
    with_aux,
    /// 只删否定字（不缓存 / 不上线 / 禁 push：后面直接是动词）。
    bare,
};

pub const StripResult = struct {
    /// 写入 out 的码点数。
    len: usize,
    /// 是否真的剔掉过否定标记（英文否定词 / do-support 回退 / 中文否定字、
    /// 助动词、双字否定）。规则②要求至少一侧为真（第四轮复审 B1）。
    stripped: bool,
};

pub fn stripNegation(text: []const u8, out: *[MAX_RUNES]u21) usize {
    return stripNegationMode(text, out, .with_aux).len;
}

/// 英文词匹配缓冲：否定词与 do/does/did 都不长，只看前 `NEG_WORD_MAX` 个
/// 字节就够判断；**输出永远是整词**（此前把前 16 个字节当整词输出，超过
/// 16 字符的标识符被截断——`extractSessionMemoriesBounded` 与
/// `extractSessionMemories` "剔除后相等"，规则②在没有否定的情况下判了翻转）。
const NEG_WORD_MAX: usize = 16;

const WordScan = struct {
    /// 词里 ASCII 字母数字的字节数（撇号不计）。
    n: usize,
    /// 前 NEG_WORD_MAX 个字母数字的小写形式，供匹配。
    lower: [NEG_WORD_MAX]u8,
    fits: bool,
    /// 词在原文里的范围：[start, end)（可能夹着撇号）。
    start: usize,
    end: usize,
    /// 词内撇号落在第几个字母数字之前（don't → 3）；没有 → null。判表外的
    /// 缩略否定（oughtn't）要与 hasNegation 同一口径（第五轮复审 N-1）。
    apostrophe_at: ?usize,
};

const empty_word = WordScan{ .n = 0, .lower = undefined, .fits = true, .start = 0, .end = 0, .apostrophe_at = null };

pub fn stripNegationMode(text: []const u8, out: *[MAX_RUNES]u21, mode: StripMode) StripResult {
    var n: usize = 0;
    var stripped = false;
    var word = empty_word;
    var i: usize = 0;
    var after_neg = false; // 上一个实词字符是否定字
    var prev_cjk: ?u21 = null; // 紧挨着的前一个实词汉字
    // do-support（do/does/did + not）：否定词入表时把刚写入的助动词一并
    // 回退——"do not run" 与 "run" 剔除后必须相等。中间夹了别的符号就不再成立。
    var prev_len: usize = 0;
    var prev_is_aux = false;
    const aux_words = [_][]const u8{ "do", "does", "did" };
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > text.len) break;
        const cp = std.unicode.utf8Decode(text[i .. i + len]) catch {
            i += len;
            continue;
        };
        const at = i;
        i += len;
        const ascii: ?u8 = if (cp < 0x80) @as(u8, @intCast(cp)) else if (cp >= 0xFF01 and cp <= 0xFF5E) @as(u8, @intCast(cp - 0xFEE0)) else null;
        if (ascii) |c0| {
            if (std.ascii.isAlphanumeric(c0)) {
                if (word.n == 0) word.start = at;
                if (word.n < NEG_WORD_MAX) word.lower[word.n] = std.ascii.toLower(c0) else word.fits = false;
                word.n += 1;
                word.end = at + len; // 全角字符是 3 字节：范围按码点记，结算时按码点走
                after_neg = false;
                prev_cjk = null;
                continue;
            }
            if (c0 == '\'' or c0 == '`' or cp == 0x2019) {
                if (c0 == '`') {
                    // 反引号是词边界（不是撇号）：结算当前词。
                    if (word.n > 0) {
                        if (flushWord(text, out, &n, &word, &prev_len, &prev_is_aux, &aux_words)) stripped = true;
                        word = empty_word;
                    }
                    after_neg = false;
                    prev_cjk = null;
                    prev_is_aux = false;
                }
                // 撇号（' ’ ＇）是词的一部分：don't → dont，不结算。
                if (word.n > 0 and word.apostrophe_at == null) word.apostrophe_at = word.n;
                continue;
            }
            if (word.n > 0) {
                if (flushWord(text, out, &n, &word, &prev_len, &prev_is_aux, &aux_words)) stripped = true;
                word = empty_word;
            }
            after_neg = false;
            prev_cjk = null;
            // do-support 之间隔一个空白不算打断（"do not run"）；隔了别的
            // 符号就不再成立（"we do,not run" 只剔掉 not，do 留下）。
            if (c0 > 0x20) prev_is_aux = false;
            if (keepSymbol(text, at, len, c0)) |k| {
                if (n < out.len) {
                    out[n] = k;
                    n += 1;
                }
            }
            continue;
        }
        if (isWordCjk(cp)) {
            if (word.n > 0) {
                if (flushWord(text, out, &n, &word, &prev_len, &prev_is_aux, &aux_words)) stripped = true;
                word = empty_word;
            }
            prev_is_aux = false;
            // 双字否定（无需 / 无须 / 并非）：前一个字已经写进 out，连同它一起删。
            if (negBigramBefore(cp) != null and prev_cjk != null and prev_cjk.? == negBigramBefore(cp).? and n > 0 and out[n - 1] == prev_cjk.?) {
                n -= 1;
                stripped = true;
                prev_cjk = cp;
                after_neg = false;
                continue;
            }
            const neg_here = isNegAt(text, cp, i, prev_cjk);
            const was_after_neg = after_neg;
            after_neg = neg_here;
            prev_cjk = cp;
            if (neg_here) {
                stripped = true;
                continue;
            }
            // 否定字后面的助动词：with_aux 模式连同否定字一起删。
            if (was_after_neg and mode == .with_aux and isNegAux(cp)) {
                stripped = true;
                continue;
            }
            if (n < out.len) {
                out[n] = cp;
                n += 1;
            }
            continue;
        }
        if (word.n > 0) {
            if (flushWord(text, out, &n, &word, &prev_len, &prev_is_aux, &aux_words)) stripped = true;
            word = empty_word;
        }
        after_neg = false;
        prev_cjk = null;
        prev_is_aux = false;
        if (keepNonAscii(text, at, len, cp)) |k| {
            if (n < out.len) {
                out[n] = k;
                n += 1;
            }
        }
    }
    if (word.n > 0) {
        if (flushWord(text, out, &n, &word, &prev_len, &prev_is_aux, &aux_words)) stripped = true;
    }
    return .{ .len = n, .stripped = stripped };
}

/// 英文词结算：否定词丢弃（并回退紧邻的 do/does/did），返回是否剔掉了否定；
/// 其余按 normalize 的大小写口径整词追加。返回值是"是否剔掉否定"，新长度
/// 经 `n` 带回。
fn flushWord(text: []const u8, out: *[MAX_RUNES]u21, n: *usize, word: *const WordScan, prev_len: *usize, prev_is_aux: *bool, aux_words: []const []const u8) bool {
    const lw = word.lower[0..@min(word.n, NEG_WORD_MAX)];
    // 表内的否定词，或表外的缩略否定（撇号紧挨在词尾 nt 之前）——与 hasNegation
    // 走同一个结算函数，两处对"是不是否定词"的判断不会再分叉。
    if (settleNegWord(lw, word.fits, word.apostrophe_at)) {
        if (prev_is_aux.*) {
            prev_is_aux.* = false;
            n.* -= prev_len.*; // 回退助动词
        }
        return true;
    }
    const n_in = n.*;
    var pos = word.start;
    while (pos < word.end) {
        const l = std.unicode.utf8ByteSequenceLength(text[pos]) catch 1;
        const cp = std.unicode.utf8Decode(text[pos .. pos + @min(l, word.end - pos)]) catch {
            pos += 1;
            continue;
        };
        pos += l;
        // 全角 ASCII 区还原成半角；其余非 ASCII 不是字母数字（撇号等），跳过。
        const ch: u8 = if (cp < 0x80) @intCast(cp) else if (cp >= 0xFF01 and cp <= 0xFF5E) @intCast(cp - 0xFEE0) else continue;
        if (!std.ascii.isAlphanumeric(ch)) continue;
        if (n.* >= out.len) break;
        // 单位大小写（首字母与 b / B）与 normalize 同一口径，全角字母也算。
        out[n.*] = if (std.ascii.isAlphabetic(ch) and keepCase(text, pos - l, ch)) ch else std.ascii.toLower(ch);
        n.* += 1;
    }
    prev_len.* = n.* - n_in;
    var is_aux = false;
    if (word.fits) {
        for (aux_words) |a| {
            if (std.mem.eql(u8, lw, a)) is_aux = true;
        }
    }
    prev_is_aux.* = is_aux;
    return false;
}

/// 词面余弦预筛：明显无关的（< PREFILTER_COS）不必再比——findFactInSlot
/// 拿它当硬门（见 PREFILTER_COS 的说明）。
/// `incoming_vec` 是新事实的嵌入（调用方算一次，逐行复用）。
pub fn mayBeRelated(existing: []const u8, incoming_vec: *const [embedding.DIMS]f32) bool {
    var ev: [embedding.DIMS]f32 = undefined;
    embedding.embedInto(&ev, existing);
    return embedding.cosine(incoming_vec, &ev) >= PREFILTER_COS;
}

/// 同一个"词"里的字符：ASCII 字母数字，以及归一化后会留在词内 / 词边的
/// 符号（`. _ / : , \` 与运算符——`,` 和 `\` 夹在 ASCII 系字母数字之间也会
/// 被 keepSymbol 留下，不算进词里的话「C:\Users\ieav」会是「C:\Users」的
/// "多了细节"）。CJK 每个字自成一词，CJK 与任何相邻字符
/// 之间都是边界。
fn isTokenChar(x: u21) bool {
    if (x >= 0x80) {
        // 归一化保留下来的非 ASCII 字母 / 数字 / 符号（`²`、`μ`、`→`）是词的一部分
        // （第五轮复审 N-4：`面积是 5 m²` 曾被判成 `面积是 5 m` 的"多了细节"）。
        // 汉字、假名、谚文每个字自成一词，仍是边界。
        if (isWordCjk(x)) return false;
        return switch (catOf(x)) {
            .upper, .lower, .title, .modifier, .other_letter, .digit, .number_letter, .number_other, .mark_nonspacing, .mark_spacing, .mark_enclosing, .symbol_math, .symbol_currency, .symbol_modifier, .symbol_other => true,
            else => false,
        };
    }
    const c: u8 = @intCast(x);
    if (std.ascii.isAlphanumeric(c)) return true;
    return switch (c) {
        '.', '_', '/', ':', '!', '+', '-', '*', '<', '=', '>', '|', '~', '^', '%', '&', '#', '\\', ',' => true,
        else => false,
    };
}

/// 短的是不是长的子串（短的一条至少 CONTAIN_MIN_LEN 个码点），且匹配的
/// 两端都在**词边界**上：
///   · 「回复用中文」⊂「回复用中文，代码注释也用中文」是多了细节；
///   · 「上限是 5」⊂「上限是 50」不是——它把长串的数字词「50」从中间截断
///     了，那是"改了值"（A3 实测教训）；
///   · 「build.zig」⊂「build.zig.zon」同理——`g` 与 `.` 属于同一个词
///     （第三轮复审 B-2）。
fn contains(a: []const u21, b: []const u21) bool {
    const short = if (a.len <= b.len) a else b;
    const long_ = if (a.len <= b.len) b else a;
    if (short.len < CONTAIN_MIN_LEN) return false;
    if (short.len == long_.len) return std.mem.eql(u21, short, long_);
    var i: usize = 0;
    while (i + short.len <= long_.len) : (i += 1) {
        if (!std.mem.eql(u21, long_[i .. i + short.len], short)) continue;
        const start_ok = i == 0 or !(isTokenChar(long_[i - 1]) and isTokenChar(long_[i]));
        const end = i + short.len;
        const end_ok = end == long_.len or !(isTokenChar(long_[end - 1]) and isTokenChar(long_[end]));
        if (start_ok and end_ok) return true;
    }
    return false;
}

/// `incoming`（新提取的事实）相对 `existing`（库里已有的一条，同一事实类型）
/// 该怎么处理。规则见文件头；三条全部无损。
pub fn classify(existing: []const u8, incoming: []const u8) Verdict {
    var na_buf: [MAX_RUNES]u21 = undefined;
    var nb_buf: [MAX_RUNES]u21 = undefined;
    const na = normalize(existing, &na_buf);
    const nb = normalize(incoming, &nb_buf);
    if (na == 0 or nb == 0) return .distinct;
    const a = na_buf[0..na];
    const b = nb_buf[0..nb];
    // ① 归一化相等（句读 / 全半角 / 大小写 / 运算符两侧空格的差异）→ 同一件事。
    if (std.mem.eql(u21, a, b)) return .same_fact;
    // ② 剔除否定标记后相等 → 真翻转，以新说法为准。两种剔法各比一次；**恰好
    //    一侧**确实剔掉过否定标记：
    //    · 两侧都没有不行（第四轮复审 B1）——两个只差后缀的长标识符截断后
    //      "相等"，在没有否定的两侧之间判了翻转；
    //    · 两侧都有也不行（第五轮复审 I-1）——`不要提交 dist 目录`（规则）与
    //      `没提交 dist 目录`（状态）只差否定词，可以同时成立，谁也不该覆盖
    //      谁；同义否定（不要 / 禁止）落到下面的规则，两条都留。
    var sa_buf: [MAX_RUNES]u21 = undefined;
    var sb_buf: [MAX_RUNES]u21 = undefined;
    const sa = stripNegationMode(existing, &sa_buf, .with_aux);
    const sb = stripNegationMode(incoming, &sb_buf, .with_aux);
    if (sa.stripped != sb.stripped) {
        if (sa.len > 0 and sb.len > 0 and std.mem.eql(u21, sa_buf[0..sa.len], sb_buf[0..sb.len])) return .superseded;
    }
    var ta_buf: [MAX_RUNES]u21 = undefined;
    var tb_buf: [MAX_RUNES]u21 = undefined;
    const ta = stripNegationMode(existing, &ta_buf, .bare);
    const tb = stripNegationMode(incoming, &tb_buf, .bare);
    if (ta.stripped != tb.stripped) {
        if (ta.len > 0 and tb.len > 0 and std.mem.eql(u21, ta_buf[0..ta.len], tb_buf[0..tb.len])) return .superseded;
    }
    // 否定是否同侧。包含判定必须用它把关（复审 I-6 / 第三轮 B-3、B-4）：
    // 库里「不要提交 dist，也不要提交 node_modules」⊃ 新提取的「提交 dist」
    // ——不等同侧就判 same_fact、留长的旧条，新翻转被丢、旧否定规则继续
    // 生效。极性判错（把肯定句判成否定，或反过来）同样会打开这个有害方向。
    const neg_existing = hasNegation(existing);
    const neg_incoming = hasNegation(incoming);
    // ③ 否定同侧 + 一条是另一条的子串 → "多了细节"，同一件事（正文留长的）。
    //    否定异侧的包含不是"多了细节"：短的那条是被长的推翻的说法（或反过来）
    //    → 不合并，两条都留（宁漏勿错——哪条都不丢）。
    if (contains(a, b)) return if (neg_existing == neg_incoming) .same_fact else .distinct;
    // ④ 其余（包括"改了一个值"）→ 新增。两条都在，新的排前面。
    return .distinct;
}

// ─── 回归 ─────────────────────────────────────────────────────────────

fn expectVerdict(existing: []const u8, incoming: []const u8, want: Verdict) !void {
    const got = classify(existing, incoming);
    if (got != want) {
        std.debug.print("classify({s} | {s}) = {s}, want {s}\n", .{ existing, incoming, @tagName(got), @tagName(want) });
        return error.TestUnexpectedResult;
    }
}

test "lossless merges: normalized-equal and containment" {
    // 归一化相等（句读 / 全半角 / 大小写）。
    try expectVerdict("偏好中文回复", "偏好中文回复", .same_fact);
    try expectVerdict("提交信息用中文", "提交信息用中文。", .same_fact);
    try expectVerdict("项目使用 Ｚｉｇ ０．１７", "项目使用 Zig 0.17", .same_fact);
    try expectVerdict("Always run tests before commit", "always run tests before commit.", .same_fact);
    // 运算符两侧有没有空格、数字贴不贴汉字，不影响相等。
    try expectVerdict("max_retries = 100", "max_retries=100", .same_fact);
    try expectVerdict("服务监听 8080 端口", "服务监听8080端口", .same_fact);
    // 复数屈折（commit → commits）按新策略是 distinct：词形变化识别不了，
    // 宁可两条都在也不冒"错合并"的险（已知代价，见文件头）。
    try expectVerdict("Always run tests before commit", "always run tests before commits", .distinct);
    // 子串包含（两个方向都算）：同一件事多了 / 少了细节。
    try expectVerdict("回复用中文", "回复用中文，代码注释也用中文", .same_fact);
    try expectVerdict("回复用中文，代码注释也用中文", "回复用中文", .same_fact);
    try expectVerdict("数据库文件是 /data/app.db", "数据库文件是 /data/app.db，开启 WAL 模式", .same_fact);
    try expectVerdict("入口在 src/app", "入口在 src/app 下", .same_fact);
}

test "symbols survive normalization: a changed value is never merged (复审 N-g / 第三轮 B-1、B-8)" {
    // 归一化把符号全丢时，这些对都按"归一化相等"合并了——改了的值被旧条目
    // 吞掉。只保留 < > = + 时又漏了 !、# 和隔空格的 - *。
    try expectVerdict("超时 1.5 秒", "超时 15 秒", .distinct);
    try expectVerdict("超时 15 秒", "超时 1.5 秒", .distinct);
    try expectVerdict("p99 延迟 < 200ms", "p99 延迟 > 200ms", .distinct);
    try expectVerdict("核心用 C++ 实现", "核心用 C 实现", .distinct);
    try expectVerdict("假设 A ≠ B", "假设 A = B", .distinct);
    try expectVerdict("重试上限 ±2 次", "重试上限 2 次", .distinct);
    try expectVerdict("缓存有效期是 -1（永不过期）", "缓存有效期是 1", .distinct);
    try expectVerdict("每天 10:30 跑一次", "每天 1030 跑一次", .distinct);
    try expectVerdict("断言 a != b", "断言 a = b", .distinct);
    try expectVerdict("当 exit_code != 0 时重试", "当 exit_code = 0 时重试", .distinct);
    try expectVerdict("a !== b", "a == b", .distinct);
    try expectVerdict("!flag 时跳过", "flag 时跳过", .distinct);
    try expectVerdict("核心用 C# 实现", "核心用 C 实现", .distinct);
    try expectVerdict("重试 3 - 5 次", "重试 35 次", .distinct);
    try expectVerdict("范围是 1–2 天", "范围是 12 天", .distinct);
    try expectVerdict("限额是 2 * 1024 MB", "限额是 21024 MB", .distinct);
    try expectVerdict("a -> b", "a > b", .distinct);
    try expectVerdict("10 Mb/s", "10 MB/s", .distinct); // 兆比特 / 兆字节
    try expectVerdict("128 Kb", "128 KB", .distinct);
    // 值没变的照旧相等：同一种横线的两种写法、句末感叹号。
    try expectVerdict("范围是 1-2 天", "范围是 1–2 天", .same_fact);
    // 数字后单位的首字母大小写保留（用户裁定 2026-11-28）：写法习惯的差异也
    // 判两条（宁漏勿错）；毫瓦 / 兆瓦、字节 / 比特不再并成一条。
    try expectVerdict("10 MB/s", "10 mB/s", .distinct);
    try expectVerdict("10 MB/s", "10 mb/s", .distinct);
    try expectVerdict("10 mW", "10 MW", .distinct);
    try expectVerdict("5 B", "5 b", .distinct);
    try expectVerdict("超时 1.5 秒。", "超时 1.5 秒", .same_fact);
    try expectVerdict("部署脚本统一用 deploy.sh", "部署脚本统一用 deploy.sh。", .same_fact);
    try expectVerdict("不要提交 dist 目录!", "不要提交 dist 目录", .same_fact);
    try expectVerdict("node_modules 不进版本库", "node_modules 不进版本库!", .same_fact);

    var buf: [MAX_RUNES]u21 = undefined;
    var buf2: [MAX_RUNES]u21 = undefined;
    const x = normalize("超时 1.5 秒", &buf);
    const y = normalize("超时 15 秒", &buf2);
    try std.testing.expect(!std.mem.eql(u21, buf[0..x], buf2[0..y]));
    const z = normalize("超时 1.5 秒。", &buf2);
    try std.testing.expectEqualSlices(u21, buf[0..x], buf2[0..z]);
}

test "CJK clause punctuation is sentence punctuation, not part of the value (第三轮 B-6)" {
    // 汉字之间的逗号 / 句号 / 空格是句读。曾因"紧贴两个实词就保留"被留下，
    // 同一句话的三种写法归一化后各不相同——规则①对中文句中标点失效。
    try expectVerdict("回复用中文，保持简洁", "回复用中文 保持简洁", .same_fact);
    try expectVerdict("回复用中文，保持简洁", "回复用中文。保持简洁", .same_fact);
    try expectVerdict("回复用中文,保持简洁", "回复用中文，保持简洁", .same_fact);
    try expectVerdict("决定采用增量构建，缓存全部产物", "决定采用增量构建", .same_fact);
}

test "the word boundary counts symbols that stay inside a word (第三轮 B-2)" {
    // 「build.zig」是「build.zig.zon」的前缀，但尾部的 g 与 . 属于同一个词：
    // 不是"多了细节"，是另一个文件 / 键。
    try expectVerdict("构建脚本是 build.zig.zon", "构建脚本是 build.zig", .distinct);
    try expectVerdict("构建脚本是 build.zig", "构建脚本是 build.zig.zon", .distinct);
    try expectVerdict("配置文件是 config.yaml.bak", "配置文件是 config.yaml", .distinct);
    try expectVerdict("超时键是 client_timeout_ms", "超时键是 client_timeout", .distinct);
    try expectVerdict("入口在 src/app/core", "入口在 src/app", .distinct);
    try expectVerdict("版本要求 v1.2.3", "版本要求 v1.2", .distinct);
    // 后面接的是汉字才是边界：「入口在 src/app 下」⊃「入口在 src/app」。
    try expectVerdict("入口在 src/app 下", "入口在 src/app", .same_fact);
    try expectVerdict("版本要求 v1.2 以上", "版本要求 v1.2", .same_fact);
}

test "negation flip is the only overwrite; literal 无 alone is not negation" {
    // 否定字 + 助动词：两个字一起删。
    try expectVerdict("提交 dist 目录", "不要提交 dist 目录", .superseded);
    try expectVerdict("不要提交 dist 目录", "提交 dist 目录", .superseded);
    try expectVerdict("手动重启服务", "不能手动重启服务", .superseded);
    try expectVerdict("手敲 scp 命令", "禁止手敲 scp 命令", .superseded);
    try expectVerdict("手动合并分支", "避免手动合并分支", .superseded);
    // 只删否定字：后面直接是动词 / 名词。
    try expectVerdict("缓存工具结果", "不缓存工具结果", .superseded);
    try expectVerdict("用 WAL 模式", "不用 WAL 模式", .superseded);
    try expectVerdict("启用 TLS 校验", "没启用 TLS 校验", .superseded);
    try expectVerdict("启用缓存", "未启用缓存", .superseded);
    try expectVerdict("git push 到主分支", "禁 git push 到主分支", .superseded);
    try expectVerdict("run tests before committing", "do not run tests before committing", .superseded);
    try expectVerdict("skip the lint step", "can't skip the lint step", .superseded);
    // 双字否定（第三轮 B-4）：「无」「并」单独不算，整个词才认。
    try expectVerdict("提交 dist 目录", "无需提交 dist 目录", .superseded);
    try expectVerdict("无需提交 dist 目录", "提交 dist 目录", .superseded);
    try expectVerdict("手动合并分支", "无须手动合并分支", .superseded);
    try expectVerdict("所有测试都要跑", "并非所有测试都要跑", .superseded);
    try expectVerdict("并非所有测试都要跑", "所有测试都要跑", .superseded);
    // 同义否定（不要 / 禁止）各留一行（第五轮复审 I-1）：两侧都否定的不判翻转
    // ——「不要提交」（规则）与「没提交」（状态）只差否定词，却可以同时成立。
    try expectVerdict("不要提交 dist 目录", "禁止提交 dist 目录", .distinct);
    try expectVerdict("不要提交 dist 目录", "没提交 dist 目录", .distinct);
    // 「无」单独不是否定：两条都成立的事实不判翻转。
    try expectVerdict("接口应是无状态的", "接口应是幂等的", .distinct);
    // 否定字后面不是助动词：只删否定字，构词的字不动——「不锈钢」不是一个
    // 否定形（复审 N-g：初版把「不锈」一起删了，这里判 superseded）。
    try expectVerdict("钢的管道更耐腐蚀", "不锈钢的管道更耐腐蚀", .distinct);
    try expectVerdict("时区是 UTC+6", "不丹时区是 UTC+6", .distinct);
    try expectVerdict("支持 Zig 还支持 C", "不仅支持 Zig 还支持 C", .distinct);
    try expectVerdict("配置相同", "配置不同", .distinct);
    // 英文的 be 形否定不做翻转（两条都留），但极性认得出——见下一个测试。
    try expectVerdict("tokens are cached", "tokens aren't cached", .distinct);
    // 包含 + 否定异侧：**不合并**，两条都留（复审 I-6）。有害方向的实锤：
    // 库里是一条带两个否定的规则，新提取的是把其中一半推翻的说法——
    // 合并会留长的旧条、丢掉新翻转。
    try expectVerdict("不要提交 dist 目录，也不要提交 node_modules", "提交 dist 目录", .distinct);
    try expectVerdict("部署脚本统一用 deploy.sh，不要手敲 scp", "部署脚本统一用 deploy.sh", .distinct);
    try expectVerdict("部署脚本统一用 deploy.sh", "部署脚本统一用 deploy.sh，不要手敲 scp", .distinct);
    try expectVerdict("别提交 dist 目录", "提交 dist 目录", .superseded);
    try expectVerdict("别提交 dist 目录，也别提交 node_modules", "提交 dist 目录", .distinct);
    try expectVerdict("p99 延迟没达标时先看缓存", "p99 延迟没达标", .same_fact); // 同侧（都带「没」）
    // 「别」构词里的那一个字不是否定：「分别」若被当成否定句，下面这对会被
    // 判成"否定同侧"而合并——库里留旧的否定规则，新的肯定说法丢了。
    try expectVerdict("不要分别提交 dist 目录和 node_modules", "分别提交 dist 目录", .distinct);
    try expectVerdict("配置不同，需分别维护", "需分别维护", .distinct); // 极性不同（「不同」），保守
    try expectVerdict("每个服务分别建一个配置文件", "每个服务分别建一个配置文件，放在 config 目录", .same_fact); // 两侧都不是否定句
    try expectVerdict("不要分别提交 dist 目录", "分别提交 dist 目录", .superseded); // 只差否定 → 真翻转
    // 否定**同侧**的包含 → 同一件事，留长的一条。
    try expectVerdict("不要手敲 scp 命令", "不要手敲 scp 命令，统一写进部署脚本", .same_fact);
    try expectVerdict("回复不要夹英文", "回复不要夹英文，代码注释也不要夹", .same_fact);
}

test "polarity: contractions need n't at the word end; backticks and quotes are not apostrophes (第三轮 B-3)" {
    // 词内任意位置有撇号 / 反引号、且词以 nt 结尾就算否定——「`client`」
    // 「'current'」被判成否定句，包含判定随之把新的肯定说法并进旧的否定条目。
    try std.testing.expect(hasNegation("tokens aren't cached"));
    try std.testing.expect(hasNegation("the cache wasn't shared"));
    try std.testing.expect(hasNegation("it hasn't been ported"));
    try std.testing.expect(hasNegation("we didn't run it"));
    try std.testing.expect(hasNegation("can’t skip the lint step"));
    try std.testing.expect(!hasNegation("修改 `client` 的超时"));
    try std.testing.expect(hasNegation("不要直接改 `content` 字段")); // 靠「不」
    try std.testing.expect(!hasNegation("直接改 `content` 字段"));
    try std.testing.expect(!hasNegation("the 'current' value"));
    try std.testing.expect(!hasNegation("a 'persistent' flag"));
    try std.testing.expect(!hasNegation("the client's timeout"));
    try std.testing.expect(!hasNegation("users' notes"));
    try std.testing.expect(!hasNegation("the current client environment")); // -nt 结尾但不是缩略否定
    try std.testing.expect(!hasNegation("the count is stable"));
    try std.testing.expect(!hasNegation("note the known issue"));
    // 有害方向的实锤：库里是否定规则，新提取的是把它推翻的肯定说法。
    try expectVerdict("不要直接改 `content` 字段，统一走 API", "直接改 `content` 字段", .distinct);
    try expectVerdict("不要修改 `client` 的超时，走配置", "修改 `client` 的超时", .distinct);
    // 只差否定的那对是真翻转（规则②，不看极性）；B-3 的有害方向是"包含"那条路。
    try expectVerdict("不要改 'current' 的值，统一走配置", "改 'current' 的值", .distinct);
    try expectVerdict("不要改 'current' 的值", "改 'current' 的值", .superseded);
}

test "polarity: negations the table misses merge a new statement into the old negative one (第三轮 B-4)" {
    // 表外否定 / 构词排除误伤 → 两条都被判成"肯定句" → 同侧包含 → 留长的
    // 旧否定条，新的肯定说法永远进不了库。
    try std.testing.expect(hasNegation("输出没有配 TLS 校验"));
    try std.testing.expect(hasNegation("退出没有做清理"));
    try std.testing.expect(hasNegation("覆盖没有生效"));
    try std.testing.expect(hasNegation("没收录进索引"));
    try std.testing.expect(hasNegation("无须手动合并"));
    try std.testing.expect(hasNegation("无需提交 dist 目录"));
    try std.testing.expect(hasNegation("并非所有测试都要跑"));
    try std.testing.expect(!hasNegation("输出有错误"));
    try std.testing.expect(!hasNegation("接口应是无状态的"));
    try std.testing.expect(!hasNegation("并行执行"));
    try expectVerdict("输出没有配 TLS 校验，要补上", "配 TLS 校验", .distinct);
    try expectVerdict("无需提交 dist 目录和 node_modules", "提交 dist 目录", .distinct);
    // 已知漏判（保守）：夹了副词的否定剔不干净，对不上「X」。
    try expectVerdict("手动重启服务", "不能再手动重启服务", .distinct);
}

test "value changes and parallel facts stay distinct (A3: 宁漏勿错)" {
    // 改了一个值：两条都在（新的更新时间更晚、注入排前面）；旧的用
    // /memory forget 清。这些是初版规则错合并的实锤样例。
    try expectVerdict("数据库连接池上限是 50", "数据库连接池上限是 5", .distinct);
    try expectVerdict("max_retries = 100", "max_retries = 10", .distinct);
    try expectVerdict("项目使用 Zig 0.17", "项目使用 Zig 0.16", .distinct);
    try expectVerdict("服务监听 8080 端口", "服务监听 8081 端口", .distinct);
    // 并列的两条事实只差一两个字。
    try expectVerdict("服务 A 的超时时间是 30 秒", "服务 B 的超时时间是 30 秒", .distinct);
    try expectVerdict("构建产物在 dist 目录", "测试产物在 dist 目录", .distinct);
    try expectVerdict("决定采用 window-fact-MID", "决定采用 window-fact-OLD", .distinct);
    try expectVerdict("提交前先跑单元测试和静态检查", "提交前先跑单元测试和集成测试", .distinct);
    // 换说法 / 换词。
    try expectVerdict("用户希望回复使用中文", "用户希望所有回复都使用中文", .distinct);
    try expectVerdict("always answer in Chinese", "always reply in Chinese", .distinct);
    // 无关。
    try expectVerdict("偏好中文回复", "数据库用 WAL 模式", .distinct);
}

test "normalize, hasNegation, stripNegation and the cosine pre-filter" {
    var buf: [MAX_RUNES]u21 = undefined;
    // 句读丢、词内标点留：０．１７ 的小数点在两个数字之间；句末感叹号丢。
    const n = normalize("提交信息用中文。 Ziv, ０.17!", &buf);
    const want = [_]u21{ 0x63D0, 0x4EA4, 0x4FE1, 0x606F, 0x7528, 0x4E2D, 0x6587, 'z', 'i', 'v', '0', '.', '1', '7' };
    try std.testing.expectEqualSlices(u21, &want, buf[0..n]);
    try std.testing.expectEqual(@as(usize, 0), normalize("。。。 ——", &buf));
    try std.testing.expectEqual(@as(usize, 0), normalize("\"\'`", &buf));

    try std.testing.expect(hasNegation("不要用 rg -rn"));
    try std.testing.expect(hasNegation("禁止提交 dist 目录"));
    try std.testing.expect(hasNegation("avoid re-running the command"));
    try std.testing.expect(hasNegation("Don't touch that file"));
    try std.testing.expect(hasNegation("can’t skip the lint step"));
    try std.testing.expect(hasNegation("note: no tests needed"));
    try std.testing.expect(hasNegation("别提交 dist 目录"));
    try std.testing.expect(hasNegation("没启用 TLS 校验"));
    try std.testing.expect(hasNegation("未启用缓存"));
    try std.testing.expect(!hasNegation("需分别维护")); // 「分别」不是否定
    try std.testing.expect(!hasNegation("两个环境的配置有区别"));
    try std.testing.expect(!hasNegation("给服务起个别名"));
    try std.testing.expect(!hasNegation("未来会支持 Windows"));
    try std.testing.expect(hasNegation("别跳过空字段")); // 「别」单独出现是否定
    try std.testing.expect(!hasNegation("接口应是无状态的"));
    try std.testing.expect(!hasNegation("回复用中文"));

    var s1: [MAX_RUNES]u21 = undefined;
    var s2: [MAX_RUNES]u21 = undefined;
    const n1 = stripNegation("不要提交 dist 目录", &s1);
    const n2 = stripNegation("提交 dist 目录", &s2);
    try std.testing.expectEqual(n1, n2);
    try std.testing.expectEqualSlices(u21, s1[0..n1], s2[0..n2]);
    // 剔除否定不改变无否定文本；词内标点在两种剔法下都还在。
    const n3 = stripNegation("回复用中文", &s1);
    const n4 = normalize("回复用中文", &s2);
    try std.testing.expectEqualSlices(u21, s1[0..n3], s2[0..n4]);
    const n5 = stripNegationMode("不用 WAL 模式", &s1, .bare).len;
    const n6 = normalize("用 WAL 模式", &s2);
    try std.testing.expectEqualSlices(u21, s1[0..n5], s2[0..n6]);
    // with_aux 把「不用」一起删；bare 只删「不」。
    const n7 = stripNegationMode("不用 WAL 模式", &s1, .with_aux).len;
    const n8 = normalize("WAL 模式", &s2);
    try std.testing.expectEqualSlices(u21, s1[0..n7], s2[0..n8]);
    // 「不锈钢」两种剔法都剔不出「钢」。
    const n9 = stripNegationMode("不锈钢的管道", &s1, .with_aux).len;
    try std.testing.expect(n9 > 0);
    const n10 = normalize("钢的管道", &s2);
    try std.testing.expect(!std.mem.eql(u21, s1[0..n9], s2[0..n10]));
    // 大小写口径与 normalize 一致：Do not run → run。
    const n11 = stripNegation("Do not run tests", &s1);
    const n12 = normalize("run tests", &s2);
    try std.testing.expectEqualSlices(u21, s1[0..n11], s2[0..n12]);
    // do-support 被符号打断后不再回退（"we do,not run" 只剔掉 not，do 留下）。
    const n13 = stripNegation("we do,not run", &s1);
    const n14 = normalize("wedo,run", &s2);
    try std.testing.expectEqualSlices(u21, s1[0..n13], s2[0..n14]);

    var v: [embedding.DIMS]f32 = undefined;
    embedding.embedInto(&v, "偏好中文回复");
    try std.testing.expect(mayBeRelated("偏好英文回复", &v));
    try std.testing.expect(mayBeRelated("偏好中文回复。", &v));
    try std.testing.expect(!mayBeRelated("数据库用 WAL 模式", &v));
}

test "boundedEditDistance early exit agrees with the plain result inside the limit" {
    const a = [_]u21{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
    var b = a;
    b[9] = 11;
    try std.testing.expectEqual(@as(usize, 1), boundedEditDistance(&a, &b, 4));
    // 真实距离 1、限 0 → 提前退出返回 limit+1 = 1（数值上与真实距离相同，
    // 区分不出——所以用真实距离 2 的那一对来验"超限返回 limit+1"）。
    try std.testing.expectEqual(@as(usize, 1), boundedEditDistance(&a, &b, 0));
    var c = a;
    c[0] = 99;
    c[1] = 98;
    try std.testing.expectEqual(@as(usize, 2), boundedEditDistance(&a, &c, 4));
    try std.testing.expectEqual(@as(usize, 1), boundedEditDistance(&a, &c, 0)); // 真实距离 2，限 0 → 1
    var d = a;
    d[0] = 99;
    d[1] = 98;
    d[2] = 97;
    d[3] = 96;
    d[4] = 95;
    try std.testing.expectEqual(@as(usize, 3), boundedEditDistance(&a, &d, 2)); // 真实距离 5，限 2 → 3
    try std.testing.expectEqual(@as(usize, 5), boundedEditDistance(&a, &d, 5));
    try std.testing.expectEqual(@as(usize, 0), boundedEditDistance(&a, &a, 4));
    // 长度差本身就超限：直接返回。
    try std.testing.expectEqual(@as(usize, 3), boundedEditDistance(&a, a[0..4], 2));
}

// ─── 回归对照表 ───────────────────────────────────────────────────────
// 各轮审查给出的反例，逐行钉在这里（改规则后必须整表重跑）。`want` 是应然
// 结果：审查判为"错合并"的行要求 distinct 或（确实是翻转时）superseded。
// 带"现状"注释的行钉的是**已知上限的当前行为**（词面上分不开的并列说法、
// 保守的漏合并）——不是应然，改规则时要连注释一起改。

const TableRow = struct { e: []const u8, i: []const u8, want: Verdict, note: []const u8 = "" };

const table = [_]TableRow{
    // 第一轮（修复批 A3 初版的错合并样例）
    .{ .e = "数据库连接池上限是 50", .i = "数据库连接池上限是 5", .want = .distinct },
    .{ .e = "max_retries = 100", .i = "max_retries = 10", .want = .distinct },
    .{ .e = "项目使用 Zig 0.17", .i = "项目使用 Zig 0.16", .want = .distinct },
    .{ .e = "服务监听 8080 端口", .i = "服务监听 8081 端口", .want = .distinct },
    .{ .e = "服务 A 的超时时间是 30 秒", .i = "服务 B 的超时时间是 30 秒", .want = .distinct },
    .{ .e = "构建产物在 dist 目录", .i = "测试产物在 dist 目录", .want = .distinct },
    // 第二轮（A 组复审 §4 的 39 行）
    .{ .e = "超时 1.5 秒", .i = "超时 15 秒", .want = .distinct },
    .{ .e = "p99 延迟 < 200ms", .i = "p99 延迟 > 200ms", .want = .distinct },
    .{ .e = "核心用 C++ 实现", .i = "核心用 C 实现", .want = .distinct },
    .{ .e = "假设 A ≠ B", .i = "假设 A = B", .want = .distinct },
    .{ .e = "项目使用 Ｚｉｇ ０．１７", .i = "项目使用 Zig 0.17", .want = .same_fact },
    .{ .e = "端口是８０８０", .i = "端口是8080", .want = .same_fact },
    .{ .e = "提交 dist 目录", .i = "不要提交 dist 目录", .want = .superseded },
    .{ .e = "不要提交 dist 目录", .i = "禁止提交 dist 目录", .want = .distinct, .note = "同义否定各留一行（第五轮 I-1：两侧都否定的不判翻转）" },
    .{ .e = "不锈钢的管道更耐腐蚀", .i = "钢的管道更耐腐蚀", .want = .distinct },
    .{ .e = "不仅支持 Zig 还支持 C", .i = "支持 Zig 还支持 C", .want = .distinct },
    .{ .e = "テスト不要", .i = "テスト", .want = .superseded },
    .{ .e = "does not cache", .i = "cache", .want = .superseded },
    .{ .e = "tokens aren't cached", .i = "tokens are cached", .want = .distinct }, // 英文 be 形否定不翻转（已知上限）
    .{ .e = "cache isn't shared", .i = "cache is shared", .want = .distinct },
    .{ .e = "禁 git push 到主分支", .i = "git push 到主分支", .want = .superseded },
    .{ .e = "不要再重试", .i = "重试", .want = .distinct }, // 夹了副词（已知上限）
    .{ .e = "不得提交 dist", .i = "提交 dist", .want = .superseded },
    .{ .e = "不丹时区是 UTC+6", .i = "时区是 UTC+6", .want = .distinct },
    .{ .e = "接口应是无状态的", .i = "接口应是幂等的", .want = .distinct },
    .{ .e = "回复用中文", .i = "回复用中文，代码注释也用中文", .want = .same_fact },
    .{ .e = "永远不要提交 dist", .i = "提交 dist", .want = .distinct },
    .{ .e = "不要再手动重启服务", .i = "手动重启服务", .want = .distinct },
    .{ .e = "别提交 dist", .i = "提交 dist", .want = .superseded },
    .{ .e = "没启用 TLS 校验", .i = "启用 TLS 校验", .want = .superseded },
    .{ .e = "未启用缓存", .i = "启用缓存", .want = .superseded },
    .{ .e = "提交 dist", .i = "永远不要提交 dist", .want = .distinct },
    .{ .e = "使用 WAL 模式", .i = "不要使用 WAL 模式了", .want = .distinct, .note = "现状（保守漏判，两条都留）" },
    .{ .e = "提交前跑单元测试和集成测试", .i = "提交前跑单元测试", .want = .same_fact },
    .{ .e = "不要在 main 分支上直接提交", .i = "在 main 分支上直接提交", .want = .superseded },
    .{ .e = "上限是 5", .i = "上限是 50", .want = .distinct },
    .{ .e = "上限是 5 秒", .i = "上限是 50 秒", .want = .distinct },
    .{ .e = "0.17 已发布", .i = "项目使用 Zig 0.17 已发布", .want = .distinct, .note = "现状（保守漏判，两条都留）" },
    .{ .e = "部署用abc", .i = "部署用abcd", .want = .distinct },
    .{ .e = "部署用abc", .i = "部署用abc的", .want = .same_fact },
    .{ .e = "不要提交 dist 目录，也不要提交 node_modules", .i = "提交 dist 目录", .want = .distinct },
    .{ .e = "不要手敲 scp 命令", .i = "不要手敲 scp 命令，统一写进部署脚本", .want = .same_fact },
    .{ .e = "开发与生产的配置不同，需分别维护", .i = "需分别维护", .want = .distinct, .note = "现状（保守漏判，两条都留）" },
    .{ .e = "别提交 dist 目录，也别提交 node_modules", .i = "提交 dist 目录", .want = .distinct },
    .{ .e = "配置文件是 config.toml", .i = "配置文件是 config.toml，端口在 [server] 段", .want = .same_fact },
    .{ .e = "构建命令是 zig build -Doptimize=ReleaseFast", .i = "构建命令是 zig build -Doptimize=ReleaseSafe", .want = .distinct },
    .{ .e = "提交信息用中文。", .i = "提交信息用中文", .want = .same_fact },
    .{ .e = "Always run tests before commit", .i = "always run tests before commit.", .want = .same_fact },
    // 第三轮（rr3-parse 的链 B 反例）
    .{ .e = "断言 a != b", .i = "断言 a = b", .want = .distinct },
    .{ .e = "当 exit_code != 0 时重试", .i = "当 exit_code = 0 时重试", .want = .distinct },
    .{ .e = "a !== b", .i = "a == b", .want = .distinct },
    .{ .e = "!flag 时跳过", .i = "flag 时跳过", .want = .distinct },
    .{ .e = "核心用 C# 实现", .i = "核心用 C 实现", .want = .distinct },
    .{ .e = "重试 3 - 5 次", .i = "重试 35 次", .want = .distinct },
    .{ .e = "范围是 1–2 天", .i = "范围是 12 天", .want = .distinct },
    .{ .e = "限额是 2 * 1024 MB", .i = "限额是 21024 MB", .want = .distinct },
    .{ .e = "a -> b", .i = "a > b", .want = .distinct },
    .{ .e = "10 Mb/s", .i = "10 MB/s", .want = .distinct },
    .{ .e = "构建脚本是 build.zig", .i = "build.zig.zon", .want = .distinct },
    .{ .e = "构建脚本是 build.zig.zon", .i = "构建脚本是 build.zig", .want = .distinct },
    .{ .e = "配置文件是 config.yaml.bak", .i = "配置文件是 config.yaml", .want = .distinct },
    .{ .e = "超时键是 client_timeout_ms", .i = "超时键是 client_timeout", .want = .distinct },
    .{ .e = "入口在 src/app/core", .i = "入口在 src/app", .want = .distinct },
    .{ .e = "不要直接改 `content` 字段，统一走 API", .i = "直接改 `content` 字段", .want = .distinct },
    .{ .e = "不要修改 `client` 的超时，走配置", .i = "修改 `client` 的超时", .want = .distinct },
    .{ .e = "无需提交 dist 目录", .i = "提交 dist 目录", .want = .superseded },
    .{ .e = "提交 dist 目录", .i = "无需提交 dist 目录", .want = .superseded },
    .{ .e = "并非所有测试都要跑", .i = "所有测试都要跑", .want = .superseded },
    .{ .e = "输出没有配 TLS 校验，要补上", .i = "配 TLS 校验", .want = .distinct },
    .{ .e = "配置相同", .i = "配置不同", .want = .distinct },
    .{ .e = "钢的管道更耐腐蚀", .i = "不锈钢的管道更耐腐蚀", .want = .distinct },
    .{ .e = "手动合并分支", .i = "不能再手动合并分支", .want = .distinct, .note = "现状（保守漏判，两条都留）" },
    .{ .e = "merge branches manually", .i = "must not merge branches manually", .want = .distinct, .note = "现状（保守漏判，两条都留）" },
    .{ .e = "不可关闭的缓存", .i = "关闭的缓存", .want = .superseded }, // 词面分不开的并列说法（已知上限）：如实钉住现状
    .{ .e = "回复用中文，保持简洁", .i = "回复用中文 保持简洁", .want = .same_fact },
    .{ .e = "回复用中文，保持简洁", .i = "回复用中文。保持简洁", .want = .same_fact },
    // 第四轮复审 rr4-parse 的反例（实测复现过：修之前全是错合并）
    .{ .e = "入口是 extractSessionMemoriesBounded", .i = "入口是 extractSessionMemories", .want = .distinct, .note = "B1 长标识符截断" },
    .{ .e = "提取入口是 parseExtractionReplyText", .i = "提取入口是 parseExtractionReply", .want = .distinct },
    .{ .e = "重试 3—5 次", .i = "重试 35 次", .want = .distinct, .note = "B2 一字线 / 浪纹线 / 短划线" },
    .{ .e = "范围是 1—2 天", .i = "范围是 12 天", .want = .distinct },
    .{ .e = "重试 3〜5 次", .i = "重试 35 次", .want = .distinct },
    .{ .e = "范围是 3‒5 天", .i = "范围是 35 天", .want = .distinct },
    .{ .e = "dev → main", .i = "dev ← main", .want = .distinct, .note = "B2 箭头 / 逻辑 / 希腊字母 / μ / ≈ / 变音" },
    .{ .e = "A ⇒ B", .i = "A ⇔ B", .want = .distinct },
    .{ .e = "A ∧ B", .i = "A ∨ B", .want = .distinct },
    .{ .e = "当前是 α 版本", .i = "当前是 β 版本", .want = .distinct },
    .{ .e = "延迟是 5 μs", .i = "延迟是 5 s", .want = .distinct },
    .{ .e = "延迟 ≈ 200ms", .i = "延迟 200ms", .want = .distinct },
    .{ .e = "用 naïve 实现", .i = "用 nave 实现", .want = .distinct },
    .{ .e = "路径是 C:\\Users\\ieav", .i = "路径是 C:\\Users", .want = .distinct, .note = "I3 反斜杠 / 千分位" },
    .{ .e = "重试上限是 1,000", .i = "重试上限是 1", .want = .distinct },
    .{ .e = "重试 3—5 次", .i = "重试 3-5 次", .want = .same_fact, .note = "同一个范围的不同横线" },
    .{ .e = "超时 −1 秒", .i = "超时 -1 秒", .want = .same_fact, .note = "U+2212 折成 -" },
    .{ .e = "x2 API 网关", .i = "x2 api 网关", .want = .distinct, .note = "数字后的字母保留首字母大小写（用户裁定）：写法习惯的差异也判两条" },
    .{ .e = "用 GPT4 Pro", .i = "用 gpt4 pro", .want = .distinct, .note = "同上" },
    .{ .e = "10 Mbps", .i = "10 MBps", .want = .distinct, .note = "4 字母单位里的 b/B" },
    .{ .e = "所有测试不须在提交前跑完", .i = "所有测试须在提交前跑完", .want = .superseded, .note = "不须" },
    .{ .e = "入口在 src/app/", .i = "入口在 src/app", .want = .distinct, .note = "现状（漏合并）：尾部运算符算词内" },
    .{ .e = "未完成的重试要清理", .i = "完成的重试要清理", .want = .superseded, .note = "现状（已知上限）：定语式的「未」被当成翻转" },
    // 第五轮（§7.12）：带空格的破折号曾与两侧的数字一起被并成一个数
    .{ .e = "重试 3 — 5 次", .i = "重试 35 次", .want = .distinct, .note = "R-1：破折号两侧的空白不算断开" },
    .{ .e = "范围是 1 – 2 天", .i = "范围是 12 天", .want = .distinct },
    .{ .e = "端口 8000 — 8080", .i = "端口 80008080", .want = .distinct },
    .{ .e = "2024 — 2025 年", .i = "20242025 年", .want = .distinct },
    .{ .e = "重试 3 — 5 次", .i = "重试 3-5 次", .want = .same_fact, .note = "同一种范围号的两种写法" },
    .{ .e = "dev — main", .i = "dev - main", .want = .same_fact },
    .{ .e = "用 WAL — 快", .i = "用 WAL 快", .want = .same_fact, .note = "破折号另一侧是汉字：句读，丢" },
    // 第五轮（§7.12）：规则②要求恰好一侧有否定
    .{ .e = "不要提交 dist 目录", .i = "没提交 dist 目录", .want = .distinct, .note = "I-1：规则与状态可以同时成立" },
    .{ .e = "never commit dist", .i = "did not commit dist", .want = .distinct },
    .{ .e = "不能缓存", .i = "不缓存", .want = .distinct, .note = "同义否定各留一行" },
    // 第五轮（§7.12）：单位大小写——首字母也保留（用户裁定）
    .{ .e = "10 mW", .i = "10 MW", .want = .distinct, .note = "毫瓦 / 兆瓦" },
    .{ .e = "5 B", .i = "5 b", .want = .distinct, .note = "字节 / 比特" },
    .{ .e = "10 Mb", .i = "10ＭＢ", .want = .distinct, .note = "全角单位与半角同一口径" },
    .{ .e = "10 ＭＢ缓存", .i = "10 MB 缓存", .want = .same_fact },
    .{ .e = "10 MB", .i = "10 mb", .want = .distinct, .note = "写法习惯的差异也判两条（宁漏勿错）" },
    .{ .e = "Web 服务", .i = "web 服务", .want = .same_fact, .note = "不在数字后面的字母不保留大小写" },
    // 第五轮（§7.12）：极性口径、构词、全角、非 ASCII 的词内字符
    .{ .e = "ＮＯＴ run tests", .i = "run tests", .want = .superseded, .note = "hasNegation 也折全角" },
    .{ .e = "oughtn't go", .i = "go", .want = .superseded, .note = "表外缩略：剔除与极性同一口径" },
    .{ .e = "不要改别的文件，只改 src", .i = "改别的文件", .want = .distinct, .note = "「别的」不是否定" },
    .{ .e = "！ｆｌａｇ 时跳过", .i = "flag 时跳过", .want = .distinct, .note = "全角感叹号 + 全角字母" },
    .{ .e = "面积是 5 m²", .i = "面积是 5 m", .want = .distinct, .note = "上标是词的一部分" },
};

test "regression table: classify counterexamples from five review rounds" {
    var bad: usize = 0;
    for (table, 1..) |r, k| {
        const got = classify(r.e, r.i);
        if (got != r.want) {
            bad += 1;
            std.debug.print("table row {d}: classify({s} | {s}) = {s}, want {s} {s}\n", .{ k, r.e, r.i, @tagName(got), @tagName(r.want), r.note });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "non-ASCII letters and symbols survive normalization; dashes between numbers fold to '-' (第四轮 B2)" {
    var a: [MAX_RUNES]u21 = undefined;
    var b: [MAX_RUNES]u21 = undefined;
    const eq = struct {
        fn f(x: []const u8, y: []const u8, pa: *[MAX_RUNES]u21, pb: *[MAX_RUNES]u21) bool {
            const nx = normalize(x, pa);
            const ny = normalize(y, pb);
            return std.mem.eql(u21, pa[0..nx], pb[0..ny]);
        }
    }.f;
    // 范围号：各种横线夹在数字之间都折成 '-'，与「数字 空格 数字」折出来的不同。
    try std.testing.expect(eq("重试 3—5 次", "重试 3-5 次", &a, &b));
    try std.testing.expect(eq("重试 3〜5 次", "重试 3-5 次", &a, &b));
    try std.testing.expect(eq("重试 3‒5 次", "重试 3-5 次", &a, &b));
    try std.testing.expect(eq("重试 3–5 次", "重试 3-5 次", &a, &b));
    try std.testing.expect(!eq("重试 3—5 次", "重试 35 次", &a, &b));
    try std.testing.expect(!eq("上午 9—11 点", "上午 911 点", &a, &b));
    // 汉字之间 / 句子开头的一字线是句读。
    try std.testing.expect(eq("决定采用增量构建——不要改", "决定采用增量构建 不要改", &a, &b));
    try std.testing.expect(eq("——先跑测试", "先跑测试", &a, &b));
    // minus sign 与 ASCII 减号是同一个字符；其它数学符号各自保留。
    try std.testing.expect(eq("超时 −1 秒", "超时 -1 秒", &a, &b));
    try std.testing.expect(!eq("dev → main", "dev ← main", &a, &b));
    try std.testing.expect(!eq("A ⇒ B", "A ⇔ B", &a, &b));
    try std.testing.expect(!eq("A ∧ B", "A ∨ B", &a, &b));
    try std.testing.expect(!eq("延迟 ≈ 200ms", "延迟 200ms", &a, &b));
    // 字母：希腊字母、带变音的拉丁字母、μ 都是字母，不是噪声。
    try std.testing.expect(!eq("当前是 α 版本", "当前是 β 版本", &a, &b));
    try std.testing.expect(!eq("用 naïve 实现", "用 nave 实现", &a, &b));
    try std.testing.expect(!eq("延迟是 5 μs", "延迟是 5 s", &a, &b));
    try std.testing.expect(eq("Δ 与 δ 是同一个字母", "Δ 与 δ 是同一个字母", &a, &b));
    // 大小写：非 ASCII 字母也折叠。
    try std.testing.expect(eq("Ω 是欧姆", "ω 是欧姆", &a, &b));
    try std.testing.expect(eq("École 与 école", "école 与 école", &a, &b));
    // 全角 ASCII 区照旧还原成半角。
    try std.testing.expect(eq("ａｂｃ１２３＝", "abc123=", &a, &b));
    // 标点照旧丢：中文句读、弯引号、书名号、省略号。
    try std.testing.expect(eq("「决定」……用 WAL、模式", "决定用wal模式", &a, &b));
    try std.testing.expect(eq("don’t cache", "dont cache", &a, &b));
    // 反斜杠与千分位逗号是词的一部分：不是"多了细节"。
    try std.testing.expect(expectDistinct("路径是 C:\\Users\\ieav", "路径是 C:\\Users"));
    try std.testing.expect(expectDistinct("重试上限是 1,000", "重试上限是 1"));
    // 数字后面的字母保留首字母大小写（用户裁定）；单位里的 b / B 也保留——
    // 全角单位同一口径；不在数字后面的字母（Web）照常折叠。
    try std.testing.expect(!eq("x2 API 网关", "x2 api 网关", &a, &b));
    try std.testing.expect(!eq("用 GPT4 Pro", "用 gpt4 pro", &a, &b));
    try std.testing.expect(!eq("10 MB/s", "10 Mb/s", &a, &b));
    try std.testing.expect(!eq("10 MB/s", "10 mB/s", &a, &b));
    try std.testing.expect(!eq("10 Mbps", "10 MBps", &a, &b));
    try std.testing.expect(!eq("10 Mb", "10ＭＢ", &a, &b));
    try std.testing.expect(eq("10 ＭＢ缓存", "10 MB 缓存", &a, &b));
    try std.testing.expect(eq("Web 服务", "web 服务", &a, &b));
    // 破折号两侧隔空白也是范围号（第五轮复审 R-1）；另一侧是汉字才是句读。
    try std.testing.expect(expectDistinct("重试 3 — 5 次", "重试 35 次"));
    try std.testing.expect(expectDistinct("端口 8000 — 8080", "端口 80008080"));
    try std.testing.expect(expectDistinct("2024 — 2025 年", "20242025 年"));
    try std.testing.expect(eq("重试 3 — 5 次", "重试 3-5 次", &a, &b));
    try std.testing.expect(eq("用 WAL — 快", "用 WAL 快", &a, &b));
    // 全角感叹号 + 全角字母；上标是词的一部分。
    try std.testing.expect(expectDistinct("！ｆｌａｇ 时跳过", "flag 时跳过"));
    try std.testing.expect(expectDistinct("面积是 5 m²", "面积是 5 m"));
}

fn expectDistinct(existing: []const u8, incoming: []const u8) bool {
    return classify(existing, incoming) == .distinct;
}

test "negation stripping keeps whole words and reports whether anything was stripped (第四轮 B1)" {
    var s1: [MAX_RUNES]u21 = undefined;
    var s2: [MAX_RUNES]u21 = undefined;
    // 超过 16 字符的英文词不截断：两个只差后缀的标识符剔除后**不**相等。
    const long_a = stripNegationMode("入口是 extractSessionMemoriesBounded", &s1, .with_aux);
    const long_b = stripNegationMode("入口是 extractSessionMemories", &s2, .with_aux);
    try std.testing.expect(long_a.len > long_b.len);
    try std.testing.expect(!long_a.stripped and !long_b.stripped);
    try std.testing.expect(!std.mem.eql(u21, s1[0..long_a.len], s2[0..long_b.len]));
    try std.testing.expect(expectDistinct("入口是 extractSessionMemoriesBounded", "入口是 extractSessionMemories"));
    // 剔除的结果与 normalize 对同一文本的结果逐码点相同（包括大小写与词内符号）。
    const same = "入口是 extractSessionMemoriesBounded 这条 it's-OK 规则";
    const st = stripNegation(same, &s1);
    const nn = normalize(same, &s2);
    try std.testing.expectEqualSlices(u21, s2[0..nn], s1[0..st]);
    // stripped 标志：真的剔掉了否定才是 true。
    try std.testing.expect(stripNegationMode("do not run tests", &s1, .with_aux).stripped);
    try std.testing.expect(stripNegationMode("不要提交 dist 目录", &s1, .with_aux).stripped);
    try std.testing.expect(stripNegationMode("无需提交 dist 目录", &s1, .bare).stripped);
    try std.testing.expect(!stripNegationMode("run tests", &s1, .with_aux).stripped);
    try std.testing.expect(!stripNegationMode(" stainless steel pipes", &s1, .with_aux).stripped); // stainless 不是否定词（词首的 s 是普通字母）
}

// ─── 性质：对整张对照表（及其反向）成立的不变量 ─────────────────────────────

test "properties over the whole regression table: strip matches normalize and flags negation exactly when hasNegation does; normalize is idempotent; same_fact is reflexive and symmetric" {
    var a: [MAX_RUNES]u21 = undefined;
    var b: [MAX_RUNES]u21 = undefined;
    var checked: usize = 0;
    for (table) |r| {
        for ([_][]const u8{ r.e, r.i }) |x| {
            checked += 1;
            // 剔除否定与"有没有否定"是同一个判定的两头：标志必须一致……
            const st = stripNegationMode(x, &a, .with_aux);
            if (st.stripped != hasNegation(x)) {
                std.debug.print("strip/hasNegation disagree on: {s}\n", .{x});
                return error.TestUnexpectedResult;
            }
            // ……没有否定时，剔除的结果就是归一化的结果（两条代码路径口径相同）。
            if (!st.stripped) {
                const nn = normalize(x, &b);
                if (!std.mem.eql(u21, b[0..nn], a[0..st.len])) {
                    std.debug.print("strip != normalize on: {s}\n", .{x});
                    return error.TestUnexpectedResult;
                }
            }
            // 归一化是幂等的：把结果重新编码成 UTF-8 再归一化，一个码点都不变。
            const nn = normalize(x, &a);
            var utf8: [MAX_RUNES * 4]u8 = undefined;
            var fw = std.Io.Writer.fixed(&utf8);
            for (a[0..nn]) |cp| {
                var tmp: [4]u8 = undefined;
                const k = try std.unicode.utf8Encode(cp, &tmp);
                try fw.writeAll(tmp[0..k]);
            }
            const n2 = normalize(fw.buffered(), &b);
            try std.testing.expectEqualSlices(u21, a[0..nn], b[0..n2]);
        }
        // 自反：任何一句话和自己都是 same_fact。对称：same_fact 不分方向。
        try std.testing.expectEqual(Verdict.same_fact, classify(r.e, r.e));
        try std.testing.expectEqual(Verdict.same_fact, classify(r.i, r.i));
        const ab = classify(r.e, r.i) == .same_fact;
        const ba = classify(r.i, r.e) == .same_fact;
        if (ab != ba) {
            std.debug.print("same_fact is not symmetric on: {s} | {s}\n", .{ r.e, r.i });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(checked >= 2 * 90);
}
