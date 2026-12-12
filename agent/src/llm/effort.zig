//! 推理强度（reasoning_effort）的分配策略与思考护栏——纯函数，无 I/O。
//!
//! 背景（2026-12-06 真模型基准，GLM-5.4，三个沙盒任务）：网关默认每轮
//! 都按最高强度思考，「优化」与「写功能」类任务 91%–97% 的输出 token 是
//! 思考（单任务 4 万多 token ≈ 7 分钟），其中一轮把 16384 的输出上限全
//! 部想完、正文为空。按轮次分配强度后的重复验证（每档 3 次，2026-12-06）：
//! auto 9/9 完成、max 6/9；优化类中位 212 s 对 max 的三次 500 s 超时，写模块
//! 116 s 对 186 s，修测试持平——强度只在「调研空转」型任务上带来 2 倍以上。
//!
//! 为什么这样分是安全的（"编排合理"的保证机制，不是拍脑袋）：
//!   · 只有产物可校验的轮次才降档——工具调用轮的输出会被 schema、
//!     old_string 匹配、语法检查、项目自己的测试逐层拦住；
//!   · 模型即将看到的工具结果里一旦有报错，这一轮就升回 high；
//!   · 首轮规划不可校验，保持 high；plan 模式每一轮都是规划轮；
//!   · 用户显式选档时逐字照办，`max` 发出的请求与改动前逐字节相同。
//!
//! 判定只看"即将发出的请求"（2026-12-06 闭环复查后的结构重做）。此前
//! 强度和护栏的状态散在回合循环里——上一批有没有报错、累计思考量、待发
//! 提醒、提醒次数、有没有写入落盘，五个可变变量，信号靠循环内部的轮次
//! 计数来推。循环有多少条路径（重试的 continue、溢出压缩、Esc、预算重发、
//! worker 失败），每个变量就得在多少条路径上保持一致；复查查出的五处缺陷
//! 全出自这里（重试后规划轮被降档、提醒在请求失败时丢失、升档信号漏掉
//! "工具不存在/被拒"、plan 模式没纳入、提示每回合重复）。
//!
//! 现在：思考量、带过提醒、回合起点都记在消息上（provider.Message），
//! 待发给模型的工具结果、已落地的写入——全部从消息列表本身读出来。重试
//! 多少次、从哪条路径退出，同一个请求的判定都一样。
//!
//! 网关侧的兜底在 llm/openai.zig：模型不认这个参数时 400 → 去参重试一次
//! 并本会话停发。

const std = @import("std");
const provider = @import("provider.zig");
// 写文件工具名的唯一出处（折叠策略、diff 预览共用）。effort 住在 llm/
// 却引用 tools/：只为这一个纯函数；registry 不反向依赖本文件。
const registry = @import("../tools/registry.zig");

pub const Effort = provider.ReasoningEffort;

/// settings.reasoning_effort 的取值：auto = 按轮次分配；其余三档每轮固定。
pub const Setting = enum {
    auto,
    max,
    high,
    low,

    pub fn name(self: Setting) []const u8 {
        return @tagName(self);
    }
};

/// 解析配置/命令行里的档位名（大小写不敏感）；不认识 → null。
pub fn parseSetting(text: []const u8) ?Setting {
    if (text.len == 0 or text.len > 8) return null;
    for (menu_order) |setting| {
        if (std.ascii.eqlIgnoreCase(text, setting.name())) return setting;
    }
    return null;
}

pub fn settingValid(text: []const u8) bool {
    return parseSetting(text) != null;
}

/// 固定档对应的请求参数。两个 null：auto 没有单一取值（按轮定）；max
/// 不发参数——网关默认本来就是 max，且请求字节与改动前逐字节相同，
/// `/effort max` 才是真正的"一键回到现状"（pty S36 在 wire 上锁定）。
pub fn fixedEffort(setting: Setting) ?Effort {
    return switch (setting) {
        .auto, .max => null,
        .high => .high,
        .low => .low,
    };
}

/// 一轮请求的输入信号。
pub const Signals = struct {
    /// 本回合的第一次生成——规划发生在这里，产物（读什么、先做什么）
    /// 没有校验器。
    first_round: bool = false,
    /// 模型即将看到的工具结果里有报错（编辑没匹配上、工具不存在、被拒…）
    /// ——模型需要想清楚哪里错了，这一轮升档。
    last_batch_had_error: bool = false,
    /// plan 模式：每一轮都是规划轮（调研 → 呈批 → 按反馈修改计划），
    /// 产物不可校验，不降档。
    planning: bool = false,
    /// 模型即将看到的工具结果体量很大（只有子代理会置位，见
    /// SUBAGENT_HEAVY_BATCH_BYTES）：这一轮多半是在消化读到的材料。
    heavy_batch: bool = false,
};

/// 本轮请求该用的强度；null = 不发参数。
pub fn effortFor(setting: Setting, signals: Signals) ?Effort {
    return switch (setting) {
        .auto => if (signals.first_round or signals.last_batch_had_error or signals.heavy_batch or signals.planning) .high else .low,
        else => fixedEffort(setting),
    };
}

/// 子代理续轮的升档线（auto 档）：即将看到的工具结果合计不少于这个数，
/// 这一轮按 high 发。主循环的续轮产物是工具调用，有 schema / old_string
/// 匹配 / 测试逐层拦着，low 够用（2026-12-06 基准）；子代理的续轮里还混着
/// 它**最终的那份报告**——一段没人校验的文字，而哪一轮是最终轮事先不知道。
/// 读了一批文件之后的那一轮（两个文件、或一次像样的搜索）按「要出结论」
/// 对待；「Replaced 1 occurrence」、一小段测试输出这类小结果仍是 low。
/// 6 KiB 是经验值，没有真模型基准（用户 2026-12-10 的要求：子代理的思考
/// 深度不能都是 low，需要的时候要提上来）。
pub const SUBAGENT_HEAVY_BATCH_BYTES: usize = 6 * 1024;

/// 辅助调用（压缩摘要、提取、权限裁决这类结构化输出）的强度：**一律
/// low**，不随 `/effort` 的档位——包括 max（主循环的 max = 不发参数、用模型
/// 默认思考，辅助调用不能这样）。
///
/// 2026-12-10 实测（glm-5.3，同一份 15 KB 的会话存档，输出上限 2048）：
///   high            截断——2048 个 token 里 2046 个是推理，正文只有 `{"`
///   默认（不发参数） 截断——2045 个推理 token；在提示里写「别长篇分析」
///                   也压不住（同样 2045）
///   low             7.8 秒出全量 JSON，推理 0
/// 摘要 / 抽取不需要深推理，压缩摘要的输出上限还只有 1024（见
/// turn/history.zig），思考型模型在其它档位下必然截断。`setting` 参数留着
/// 是为了调用点读起来是「按设置求辅助档」，以及日后要按档位放开时只改这里。
pub fn auxEffort(setting: Setting) ?Effort {
    _ = setting;
    return .low;
}

// ── 请求级判定 ───────────────────────────────────────────────────────────

/// 一次请求的输入视图：即将发送的历史（不含请求尾注）+ 权限模式。
pub const RequestView = struct {
    msgs: []const provider.Message,
    plan_mode: bool = false,
    /// 这次请求来自子代理（agent 工具派发的小回合）：续轮按
    /// SUBAGENT_HEAVY_BATCH_BYTES 升档。主循环不置位，判定与此前逐字节相同。
    subagent: bool = false,
};

/// 消息列表里的回合结构（scanTurn 的结果）。
pub const TurnScan = struct {
    /// 本回合起点：最后一条提示消息（is_prompt）之后。
    turn_start: usize = 0,
    /// 本回合最后一条助手消息；null = 还没有助手轮（规划轮）。
    last_assistant: ?usize = null,
    /// 本回合第一条助手消息。首轮规划想得多是正常的，护栏对它不触发。
    first_assistant: ?usize = null,
    /// 模型即将看到的工具结果（最后一条助手消息之后）里有没有报错。
    pending_error: bool = false,
    /// 模型即将看到的工具结果的字节合计（与 pending_error 同一个范围）。
    pending_bytes: usize = 0,
};

fn hasToolResults(m: provider.Message) bool {
    if (m.role != .user) return false;
    for (m.content) |b| {
        if (b == .tool_result) return true;
    }
    return false;
}

fn hasErrorResult(m: provider.Message) bool {
    for (m.content) |b| {
        if (b == .tool_result and b.tool_result.is_error) return true;
    }
    return false;
}

fn hasWriteCall(m: provider.Message) bool {
    for (m.content) |b| {
        if (b == .tool_use and registry.isFileModifyingToolName(b.tool_use.name)) return true;
    }
    return false;
}

/// 从消息列表读出回合结构。从尾部倒着扫：
///   · 越过最后一条助手消息之前的工具结果，记下有没有报错——那就是模型
///     这次即将看到的东西（工具不存在、权限被拒的 is_error 结果也在其中）；
///   · 遇到带标记的提示消息，回合起点就在它之后；
///   · 一条标记都没有（压缩把提示切掉了、恢复的旧会话、测试拼的历史）时
///     回退到结构规则：最新的、前一条不是 user 的非工具结果消息之后——
///     提示前面是上一回合的回答 / system / 开头，回合内追帧前面紧挨着
///     工具结果或别的追帧。这个回退认不出一种形状：工具批被 Esc 打断后
///     用户再发话（只发生在没有标记的历史里，即恢复会话后的第一个回合）。
pub fn scanTurn(msgs: []const provider.Message) TurnScan {
    var s = TurnScan{};
    var fallback_start: ?usize = null;
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const m = msgs[i];
        switch (m.role) {
            .assistant => {
                if (s.last_assistant == null) s.last_assistant = i;
                s.first_assistant = i;
            },
            .user => {
                if (m.is_prompt) return finishScan(s, i + 1);
                if (s.last_assistant == null) {
                    if (hasErrorResult(m)) s.pending_error = true;
                    for (m.content) |b| {
                        if (b == .tool_result) s.pending_bytes += b.tool_result.content.len;
                    }
                }
                // 结构回退的候选：最新的、前一条不是 user 的非工具结果消息。
                // 回合内追帧（排队补充、后台通知）前面紧挨着工具结果或别的
                // 追帧；提示前面是上一回合的回答、system 或什么都没有。
                if (fallback_start == null and !hasToolResults(m) and (i == 0 or msgs[i - 1].role != .user)) {
                    fallback_start = i + 1;
                }
            },
            .system => return finishScan(s, fallback_start orelse i + 1),
            .tool => {}, // 内部历史不用 tool 角色（工具结果是 user 消息里的块）
        }
    }
    return finishScan(s, fallback_start orelse 0);
}

/// 定下回合起点，并把起点之前的助手消息排除出去：回退路径上倒扫会先
/// 越过上一回合的回答（"上一回合的回答 → 新提示"没有任何标记可依）。
fn finishScan(s0: TurnScan, turn_start: usize) TurnScan {
    var s = s0;
    s.turn_start = turn_start;
    if (s.last_assistant) |la| {
        if (la < turn_start) {
            s.last_assistant = null;
            s.first_assistant = null;
        }
    }
    return s;
}

/// 本轮请求该用的强度——只看即将发出的请求。重试、Esc、预算重发、压缩
/// 都影响不了它：同一个请求，判定必然相同。
pub fn effortForRequest(setting: Setting, view: RequestView) ?Effort {
    const s = scanTurn(view.msgs);
    return effortFor(setting, .{
        .first_round = s.last_assistant == null,
        .last_batch_had_error = s.pending_error,
        .planning = view.plan_mode,
        .heavy_batch = view.subagent and s.pending_bytes >= SUBAGENT_HEAVY_BATCH_BYTES,
    });
}

// ── 思考护栏 ─────────────────────────────────────────────────────────────
// 强度档位只改变"平均想多少"，管不住尾部：2026-12-06 验证实测，ziv 自己
// 发 low 的那一轮仍有 16,132 token 的调研式思考，T2（优化）因此跑满 500 s
// 超时——而同样的请求在 low 档重放只想 1,051。档位挡不住的，用一条明确的
// 提醒挡：单轮/累计思考超阈值 → 下一次请求的尾注里写明该收手了。只在
// auto 档生效（用户显式选 max/high = 要深想，不打扰），首轮不提醒（规划轮
// 想得多是正常的）。提醒是"下一个请求"的一次性尾注：它跟着那个请求走，
// 请求失败重发时原样再带上——没有"装填/清空"的状态可以失配。

/// 单轮思考超过这个数 → 下一次请求提醒。
pub const NUDGE_ROUND_TOKENS: u32 = 4_000;
/// 回合累计思考每超过这个数一步 → 再提醒一次。
pub const NUDGE_TURN_STEP: u64 = 20_000;

/// 提醒叫模型去做什么，取决于回合走到了哪一步。
pub const NoteKind = enum {
    /// 本回合还没有改动落盘：别再调研，先落地一个最小改动并验证。
    land,
    /// 已有写入成功落盘：改动在，要的是验证和收尾。
    verify,
    /// plan 模式：只读调研，出路是 plan_approve 呈批——绝不能叫它去写。
    plan,
    /// 本回合还没有任何助手消息（第一次请求就把输出预算想光了）：这是在
    /// 回答一个问题 / 做规划，没有"落地改动"或"呈批计划"可催——只要求它
    /// 直接作答（2026-12-11 审查：此前规划轮也套"现在就落地一个最小改动"，
    /// 纯提问的回合被催着去改代码）。
    answer,
};

pub const TailNote = struct { kind: NoteKind, round_tokens: u32, turn_tokens: u64 };

/// 提醒正文的首句。
pub const NUDGE_HEAD = "[ziv] 本回合的思考量已经很大";
/// 还没有任何改动落地时的尾句。
pub const NUDGE_TAIL = "，远超这类任务的需要。不要再调研库的实现细节：现在就落地一个满足验收条件的最小改动（现有测试必须通过；有 benchmark / 构建命令就跑它验证），再根据验证结果决定是否继续。";
/// 本回合已有写入成功落盘时的尾句。
pub const NUDGE_TAIL_LANDED = "，远超这类任务的需要。改动已经落地，不要再扩大调研面：现在就跑验收（现有测试 / benchmark / 构建命令），按结果决定是修还是收尾。";
/// plan 模式的尾句。plan 模式下每回合注入的契约是"只读调研、靠
/// plan_approve 出环"——提醒若在这里叫模型"落地改动"，就是 ziv 自己
/// 给出的两条指令互相打架（2026-12-06 复查在 wire 上实测到）。
pub const NUDGE_TAIL_PLAN = "，远超这类任务的需要。调研已经够了：不要再读更多实现细节——现在就通过 plan_approve 呈批计划（写清步骤和验收条件），等用户批准后再动手。";
/// 本回合还没有助手消息时的尾句（输出预算被思考吃光后的重发）。
pub const NUDGE_TAIL_ANSWER = "，把输出预算都用光了。这次直接给出回答或下一步动作，不要再展开长篇推理。";

/// 提醒正文连头带尾的最大字节数（调用方的栈缓冲取这个大小）。
pub const NUDGE_MAX_BYTES: usize = 512;

pub fn noteTail(kind: NoteKind) []const u8 {
    return switch (kind) {
        .land => NUDGE_TAIL,
        .verify => NUDGE_TAIL_LANDED,
        .plan => NUDGE_TAIL_PLAN,
        .answer => NUDGE_TAIL_ANSWER,
    };
}

/// 把提醒正文写进 buf，返回写出的切片。buf 装不下（不该发生）→ 只给首句，
/// 绝不因此让请求失败。
pub fn writeNote(buf: []u8, note: TailNote) []const u8 {
    return std.mem.print(buf, "{s}（上一轮 {d} tokens，本回合累计 {d}）{s}", .{
        NUDGE_HEAD, note.round_tokens, note.turn_tokens, noteTail(note.kind),
    }) catch NUDGE_HEAD;
}

/// 本回合里有没有写入成功落盘（只认成功的——没匹配上的编辑不算"已落地"）。
fn anyLandedWrite(turn: []const provider.Message) bool {
    for (turn, 0..) |m, i| {
        if (m.role != .assistant) continue;
        for (m.content) |b| {
            if (b != .tool_use or !registry.isFileModifyingToolName(b.tool_use.name)) continue;
            // 它的结果在后面的消息里，直到下一条助手消息为止。
            var j = i + 1;
            while (j < turn.len) : (j += 1) {
                if (turn[j].role == .assistant) break;
                if (turn[j].role != .user) continue;
                for (turn[j].content) |rb| {
                    if (rb == .tool_result and std.mem.eql(u8, rb.tool_result.tool_use_id, b.tool_use.id)) {
                        if (!rb.tool_result.is_error) return true;
                    }
                }
            }
        }
    }
    return false;
}

fn noteKindFor(turn: []const provider.Message, plan_mode: bool) NoteKind {
    if (plan_mode) return .plan;
    return if (anyLandedWrite(turn)) .verify else .land;
}

fn sumReasoning(turn: []const provider.Message) u64 {
    var n: u64 = 0;
    for (turn) |m| {
        if (m.role == .assistant) n += m.reasoning_tokens;
    }
    return n;
}

/// 本回合已经带过提醒的请求数 = 带提醒产出的助手消息数。
fn countNudged(turn: []const provider.Message) u64 {
    var n: u64 = 0;
    for (turn) |m| {
        if (m.role == .assistant and m.nudged) n += 1;
    }
    return n;
}

/// 这一次请求的尾注要不要带思考提醒；带的话是哪一种。
///
///   · 规划轮、本回合的第一条助手消息之后：不提醒（规划轮想得多是正常的）；
///   · 单轮阈值：上一轮思考 ≥ 4,000 且那一轮没有发出写文件调用（写代码
///     的那一轮，思考就是产出——T3 验证里写模块那轮 6,693，旧条件会在它
///     刚落地完时叫它"先落地改动"）；
///   · 累计阈值：本回合累计每满 20,000 提醒一次。
pub fn tailNote(setting: Setting, view: RequestView) ?TailNote {
    if (setting != .auto) return null;
    const s = scanTurn(view.msgs);
    const ai = s.last_assistant orelse return null;
    if (ai == s.first_assistant.?) return null;
    const turn = view.msgs[s.turn_start..];
    const last = view.msgs[ai];
    const round_hit = !hasWriteCall(last) and last.reasoning_tokens >= NUDGE_ROUND_TOKENS;
    const cum = sumReasoning(turn);
    const step_hit = cum / NUDGE_TURN_STEP > countNudged(turn);
    if (!round_hit and !step_hit) return null;
    return .{ .kind = noteKindFor(turn, view.plan_mode), .round_tokens = last.reasoning_tokens, .turn_tokens = cum };
}

/// 输出预算被思考吃光后的重发所带的提醒。被丢弃的那次尝试不在历史里，
/// 它的思考量和含它在内的回合累计由调用方传入（discarded_tokens 是那
/// 一次的；turn_tokens 已经把它算进去）。
pub fn escalationNote(setting: Setting, view: RequestView, discarded_tokens: u32, turn_tokens: u64) ?TailNote {
    if (setting != .auto) return null;
    const s = scanTurn(view.msgs);
    const turn = view.msgs[s.turn_start..];
    // 本回合还没有助手消息 = 规划轮（提问 / 计划）把预算想光了：没有改动可
    // 落地、也没有调研够了的计划可呈批——只要求直接作答。
    const kind: NoteKind = if (s.last_assistant == null) .answer else noteKindFor(turn, view.plan_mode);
    return .{ .kind = kind, .round_tokens = discarded_tokens, .turn_tokens = turn_tokens };
}

// ── 流式截断 ─────────────────────────────────────────────────────────────
// 档位和事后提醒都管不住单轮烧掉一万多 token 的尾部：v-auto T2 连着三轮
// 16,132 / 10,496 / 12,657（全是 Bash 调研轮），而提醒只能在下一轮生效。
// 截断在思考进行中就中止这一轮、原样重发并带提醒，省下的是本轮剩余的时间。
//
// 预算（2026-12-06 基准数据）：auto/low 的续轮里思考 ≥ 3,000 的轮次——调研式
// 空转从 5,726 起到 16,132；产出型的重思考（写文件的那一轮）最高 6,693
// （T3 新写折扣码模块）。预算原取 10,000；每档 3 次的重复验证（2026-12-06）
// 里 3 次截断各先白烧 65–80 秒才到阈值，而 auto 的 9 跑里跑完的重思考轮最高
// 5,884（写入轮最高 4,918）——2026-12-08 效率批 F 降到 8,000：仍高于
// 实测到的所有写入轮，每次
// 截断少烧 15–20 秒。余量偏薄（约 2,000 token），误截的代价是带提醒重发
// 一次（已验证被截的 3 跑全部通过）；随基准数据再校准。

/// 普通续轮本轮思考的预算（估算 token）。
pub const ROUND_BUDGET_TOKENS: u32 = 8_000;

pub const CutNote = struct { kind: NoteKind, budget_tokens: u32 };

/// 本轮思考的预算；null = 不截断——auto 之外的档位、规划轮、plan 模式、
/// 带报错的升档轮，这些轮次本来就该想。
pub fn roundBudget(setting: Setting, view: RequestView) ?CutNote {
    if (setting != .auto or view.plan_mode) return null;
    const s = scanTurn(view.msgs);
    if (s.last_assistant == null or s.pending_error) return null;
    const turn = view.msgs[s.turn_start..];
    return .{ .kind = noteKindFor(turn, false), .budget_tokens = ROUND_BUDGET_TOKENS };
}

/// 截断后重发所带的提醒正文。buf 装不下 → 只留首句，不让请求失败。
pub fn writeCutNote(buf: []u8, cut: CutNote) []const u8 {
    return std.mem.print(buf, "[ziv] 本轮思考已超过 {d} tokens，已中止{s}", .{ cut.budget_tokens, noteTail(cut.kind) }) catch "[ziv] 本轮思考已过多，已中止";
}

/// 菜单里每档的一行说明（/effort 与 /config 共用）。
pub fn settingHint(setting: Setting) []const u8 {
    return switch (setting) {
        .auto => "首轮规划 high，工具轮 low，工具有报错时下一轮升回 high；子代理读到 ≥ 6 KiB 结果后的续轮也升 high。实测（每档 3 次）：优化类 3/3 完成、约快 2.4 倍（max 只完成 1/3）；写模块 3/3、约快 1.4 倍；修测试持平",
        .max => "每轮都最深推理（网关默认 = 原行为）。适合要反复权衡的大改动；慢：优化类任务 3 次里 3 次跑满 5 分钟超时。记忆提取 / 压缩摘要等辅助调用不受档位影响，恒为 low",
        .high => "每轮都较深推理。比 max 快，适合改动面大、要反复权衡的任务",
        .low => "每轮都最浅。只适合机械的小改动，疑难问题容易漏",
    };
}

/// 菜单里的档位标签。
pub fn settingLabel(setting: Setting) []const u8 {
    return switch (setting) {
        .auto => "auto — 自动分配（推荐）",
        .max => "max — 最深",
        .high => "high — 较深",
        .low => "low — 最快",
    };
}

/// 菜单的档位顺序（下标即菜单项）。
pub const menu_order = [_]Setting{ .auto, .max, .high, .low };

/// 档位在 menu_order 里的下标（菜单打开时光标落在当前档）。
pub fn menuIndex(setting: Setting) usize {
    for (menu_order, 0..) |candidate, i| {
        if (candidate == setting) return i;
    }
    return 0;
}

// ── 测试 ─────────────────────────────────────────────────────────────────
// 消息列表用 arena 拼（std.testing.allocator 兜底，arena 不 deinit 即报泄漏）。

test "effort: parseSetting is case-insensitive and rejects junk" {
    try std.testing.expectEqual(Setting.auto, parseSetting("auto").?);
    try std.testing.expectEqual(Setting.max, parseSetting("MAX").?);
    try std.testing.expectEqual(Setting.high, parseSetting("High").?);
    try std.testing.expectEqual(Setting.low, parseSetting("low").?);
    try std.testing.expect(parseSetting("") == null);
    try std.testing.expect(parseSetting("medium") == null);
    try std.testing.expect(parseSetting("automatic") == null);
    try std.testing.expect(settingValid("auto") and !settingValid("ultra"));
}

test "effort: auto plans high, continues low, escalates after a failed batch, never demotes plan mode" {
    // 首轮规划：high（不可校验的产物不降档）。
    try std.testing.expectEqual(Effort.high, effortFor(.auto, .{ .first_round = true }).?);
    // 工具续轮：low。
    try std.testing.expectEqual(Effort.low, effortFor(.auto, .{}).?);
    // 上一批工具有报错：升回 high。
    try std.testing.expectEqual(Effort.high, effortFor(.auto, .{ .last_batch_had_error = true }).?);
    // plan 模式每一轮都是规划轮。
    try std.testing.expectEqual(Effort.high, effortFor(.auto, .{ .planning = true }).?);
    // 多个信号同时成立也是 high（不是 low）。
    try std.testing.expectEqual(Effort.high, effortFor(.auto, .{ .first_round = true, .last_batch_had_error = true, .planning = true }).?);
}

test "effort: explicit settings win over the signals" {
    // 用户选了固定档：信号不起作用。max 不发参数（请求字节与改动前一致）。
    try std.testing.expect(effortFor(.max, .{ .first_round = true }) == null);
    try std.testing.expect(effortFor(.max, .{ .last_batch_had_error = true }) == null);
    try std.testing.expectEqual(Effort.low, effortFor(.low, .{ .first_round = true, .last_batch_had_error = true }).?);
    try std.testing.expectEqual(Effort.high, effortFor(.high, .{}).?);
    try std.testing.expect(fixedEffort(.auto) == null);
    try std.testing.expect(fixedEffort(.max) == null);
}

test "effort: aux calls are always low, whatever the setting" {
    // 2026-12-10 实测：high / 默认档下提取被推理截断（2046/2048 是推理），
    // 只有 low 出全量——辅助调用不再跟主循环的档位走。
    try std.testing.expectEqual(Effort.low, auxEffort(.auto).?);
    try std.testing.expectEqual(Effort.low, auxEffort(.max).?);
    try std.testing.expectEqual(Effort.low, auxEffort(.high).?);
    try std.testing.expectEqual(Effort.low, auxEffort(.low).?);
}

// ── 测试用的消息拼装 ─────────────────────────────────────────────────────

const TCall = struct { id: []const u8, name: []const u8 = "Bash" };
const TRes = struct { id: []const u8, err: bool = false };

fn tUser(a: std.mem.Allocator, text: []const u8, is_prompt: bool) provider.Message {
    const blocks = a.alloc(provider.ContentBlock, 1) catch unreachable;
    blocks[0] = .{ .text = text };
    return .{ .role = .user, .content = blocks, .timestamp = 0, .is_prompt = is_prompt };
}

fn tAssistant(a: std.mem.Allocator, reasoning: u32, nudged: bool, calls: []const TCall) provider.Message {
    const blocks = a.alloc(provider.ContentBlock, calls.len) catch unreachable;
    for (calls, 0..) |c, i| blocks[i] = .{ .tool_use = .{ .id = c.id, .name = c.name, .input = .null } };
    return .{ .role = .assistant, .content = blocks, .timestamp = 0, .reasoning_tokens = reasoning, .nudged = nudged };
}

fn tResults(a: std.mem.Allocator, results: []const TRes) provider.Message {
    const blocks = a.alloc(provider.ContentBlock, results.len) catch unreachable;
    for (results, 0..) |r, i| blocks[i] = .{ .tool_result = .{ .tool_use_id = r.id, .content = "x", .is_error = r.err } };
    return .{ .role = .user, .content = blocks, .timestamp = 0 };
}

/// 一个续轮 = 一条助手消息 + 它的工具结果。
const TRound = struct { id: []const u8, name: []const u8 = "Bash", err: bool = false, reasoning: u32 = 100, nudged: bool = false };

fn tHistory(a: std.mem.Allocator, prompt: []const u8, rounds: []const TRound) []provider.Message {
    var list = std.ArrayList(provider.Message).empty;
    list.append(a, tUser(a, prompt, true)) catch unreachable;
    for (rounds) |r| {
        list.append(a, tAssistant(a, r.reasoning, r.nudged, &.{.{ .id = r.id, .name = r.name }})) catch unreachable;
        list.append(a, tResults(a, &.{.{ .id = r.id, .err = r.err }})) catch unreachable;
    }
    return list.items;
}

test "effort: request-derived effort — planning, continuation, errors, retries, plan mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 规划轮：提示之后没有助手消息。
    const fresh = tHistory(a, "fix it", &.{});
    try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = fresh }).?);
    // 同一个请求判定两次（模拟失败重试）：结果相同——不存在"重试后变 low"。
    try std.testing.expectEqual(effortForRequest(.auto, .{ .msgs = fresh }), effortForRequest(.auto, .{ .msgs = fresh }));

    // 续轮：工具结果都正常 → low。
    const ok = tHistory(a, "fix it", &.{.{ .id = "c1" }});
    try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = ok }).?);

    // 工具报错 → 下一轮 high（编辑没匹配上）。
    const failed = tHistory(a, "fix it", &.{.{ .id = "c1", .err = true }});
    try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = failed }).?);

    // 工具不存在：结果是 is_error，同样升档（旧实现只数执行过的调用）。
    const unknown = tHistory(a, "fix it", &.{.{ .id = "c1", .name = "NoSuchTool", .err = true }});
    try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = unknown }).?);

    // 报错只在"模型即将看到的那一批"里才算：更早那轮的报错不影响现在。
    const recovered = tHistory(a, "fix it", &.{ .{ .id = "c1", .err = true }, .{ .id = "c2" } });
    try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = recovered }).?);

    // plan 模式：续轮也是 high。
    const read_only = tHistory(a, "plan it", &.{.{ .id = "c1", .name = "FileRead" }});
    try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = read_only, .plan_mode = true }).?);

    // 固定档不受任何信号影响。
    try std.testing.expect(effortForRequest(.max, .{ .msgs = fresh, .plan_mode = true }) == null);
    try std.testing.expectEqual(Effort.low, effortForRequest(.low, .{ .msgs = failed, .plan_mode = true }).?);
}

/// 一条带自定义正文长度的工具结果消息（配 tAssistant 的调用 id）。
fn tResultsSized(a: std.mem.Allocator, id: []const u8, content: []const u8) provider.Message {
    const blocks = a.alloc(provider.ContentBlock, 1) catch unreachable;
    blocks[0] = .{ .tool_result = .{ .tool_use_id = id, .content = content } };
    return .{ .role = .user, .content = blocks, .timestamp = 0 };
}

test "effort: a subagent's continuation after a heavy batch is high — the main loop's stays low (2026-12-10)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var list = std.ArrayList(provider.Message).empty;
    list.append(a, tUser(a, "audit the parser", true)) catch unreachable;
    list.append(a, tAssistant(a, 100, false, &.{.{ .id = "c1" }})) catch unreachable;
    const heavy = a.alloc(u8, SUBAGENT_HEAVY_BATCH_BYTES) catch unreachable;
    @memset(heavy, 'x');
    list.append(a, tResultsSized(a, "c1", heavy)) catch unreachable;
    const h = list.items;

    // 字节数记在"即将看到的那一批"上。
    try std.testing.expectEqual(SUBAGENT_HEAVY_BATCH_BYTES, scanTurn(h).pending_bytes);
    // 同一个请求：主循环照旧 low（判定与改动前逐字节相同），子代理 high。
    try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = h }).?);
    try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = h, .subagent = true }).?);
    // 用户显式选档：信号不起作用。
    try std.testing.expectEqual(Effort.low, effortForRequest(.low, .{ .msgs = h, .subagent = true }).?);
    try std.testing.expect(effortForRequest(.max, .{ .msgs = h, .subagent = true }) == null);

    // 差一个字节不到线：仍是 low。
    {
        var under = std.ArrayList(provider.Message).empty;
        under.append(a, tUser(a, "audit the parser", true)) catch unreachable;
        under.append(a, tAssistant(a, 100, false, &.{.{ .id = "c1" }})) catch unreachable;
        const almost = a.alloc(u8, SUBAGENT_HEAVY_BATCH_BYTES - 1) catch unreachable;
        @memset(almost, 'x');
        under.append(a, tResultsSized(a, "c1", almost)) catch unreachable;
        try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = under.items, .subagent = true }).?);
    }
    // 小结果（「Replaced 1 occurrence」这类）：子代理也是 low；多批相加过线才升。
    {
        const small = "Replaced 1 occurrence(s) at line 19 in a/b.zig";
        var two = std.ArrayList(provider.Message).empty;
        two.append(a, tUser(a, "audit the parser", true)) catch unreachable;
        two.append(a, tAssistant(a, 100, false, &.{.{ .id = "c1" }})) catch unreachable;
        two.append(a, tResultsSized(a, "c1", small)) catch unreachable;
        try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = two.items, .subagent = true }).?);
        two.append(a, tAssistant(a, 100, false, &.{ .{ .id = "c2" }, .{ .id = "c3" } })) catch unreachable;
        two.append(a, tResultsSized(a, "c2", heavy)) catch unreachable;
        two.append(a, tResultsSized(a, "c3", small)) catch unreachable;
        try std.testing.expectEqual(SUBAGENT_HEAVY_BATCH_BYTES + small.len, scanTurn(two.items).pending_bytes);
        try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = two.items, .subagent = true }).?);
    }
}

test "effort: the turn starts at the marked prompt — mid-turn frames don't reset it, a new prompt does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 回合中插进来的排队补充 / 后台通知是 user 消息：不能把续轮误判成规划轮。
    {
        const base = tHistory(a, "fix it", &.{.{ .id = "c1" }});
        const msgs = a.dupe(provider.Message, base) catch unreachable;
        var list = std.ArrayList(provider.Message).fromOwnedSlice(msgs);
        list.append(a, tUser(a, "also update the docs", false)) catch unreachable;
        const h = list.items;
        const s = scanTurn(h);
        try std.testing.expectEqual(@as(usize, 1), s.turn_start);
        try std.testing.expectEqual(@as(?usize, 1), s.last_assistant);
        try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = h }).?);
    }
    // Esc 打断工具批之后用户再发话：历史以工具结果结尾，新提示是规划轮。
    {
        const base = tHistory(a, "first task", &.{.{ .id = "c1" }});
        var list = std.ArrayList(provider.Message).empty;
        list.appendSlice(a, base) catch unreachable;
        list.append(a, tUser(a, "second task", true)) catch unreachable;
        const s = scanTurn(list.items);
        try std.testing.expectEqual(@as(usize, 4), s.turn_start);
        try std.testing.expect(s.last_assistant == null);
        try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = list.items }).?);
    }
    // 提示之前可以有随行的后台通知帧：标记在提示上，不在它前面的帧上。
    {
        var list = std.ArrayList(provider.Message).empty;
        list.append(a, tUser(a, "bg task finished", false)) catch unreachable;
        list.append(a, tUser(a, "real prompt", true)) catch unreachable;
        const s = scanTurn(list.items);
        try std.testing.expectEqual(@as(usize, 2), s.turn_start);
        try std.testing.expect(s.last_assistant == null);
    }
    // 上一个回合的助手消息在标记之前：不算本回合的。
    {
        var list = std.ArrayList(provider.Message).empty;
        list.append(a, tUser(a, "old", true)) catch unreachable;
        list.append(a, tAssistant(a, 900, false, &.{})) catch unreachable;
        list.append(a, tUser(a, "new", true)) catch unreachable;
        const s = scanTurn(list.items);
        try std.testing.expectEqual(@as(usize, 3), s.turn_start);
        try std.testing.expect(s.last_assistant == null);
    }
    // 没有任何标记（恢复的旧会话、测试拼的历史）：回退到结构规则。
    {
        var list = std.ArrayList(provider.Message).empty;
        list.append(a, tUser(a, "earlier", false)) catch unreachable;
        list.append(a, tAssistant(a, 100, false, &.{})) catch unreachable;
        list.append(a, tUser(a, "current request", false)) catch unreachable;
        const s = scanTurn(list.items);
        try std.testing.expectEqual(@as(usize, 3), s.turn_start);
        try std.testing.expect(s.last_assistant == null);
        try std.testing.expectEqual(Effort.high, effortForRequest(.auto, .{ .msgs = list.items }).?);
    }
    {
        var list = std.ArrayList(provider.Message).empty;
        list.append(a, .{ .role = .system, .content = &.{}, .timestamp = 0 }) catch unreachable;
        list.append(a, tUser(a, "q", false)) catch unreachable;
        list.append(a, tAssistant(a, 100, false, &.{.{ .id = "c1" }})) catch unreachable;
        list.append(a, tResults(a, &.{.{ .id = "c1" }})) catch unreachable;
        const s = scanTurn(list.items);
        try std.testing.expectEqual(@as(usize, 2), s.turn_start);
        try std.testing.expectEqual(@as(?usize, 2), s.last_assistant);
        try std.testing.expectEqual(Effort.low, effortForRequest(.auto, .{ .msgs = list.items }).?);
    }
}

test "effort: guard note — over-thinking round, write rounds exempt, first round exempt, one-shot by construction" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 想过头的续轮（T2 验证实测 16,132）→ 下一个请求带"先落地"。
    {
        const h = tHistory(a, "opt", &.{ .{ .id = "c1" }, .{ .id = "c2", .reasoning = 16_132 } });
        const n = tailNote(.auto, .{ .msgs = h }).?;
        try std.testing.expectEqual(NoteKind.land, n.kind);
        try std.testing.expectEqual(@as(u32, 16_132), n.round_tokens);
        try std.testing.expectEqual(@as(u64, 16_232), n.turn_tokens);
    }
    // 写文件的那一轮思考就是产出：不提醒（T3 验证里写模块那轮 6,693）。
    {
        const h = tHistory(a, "build", &.{.{ .id = "w1", .name = "FileWrite", .reasoning = 6_693 }});
        try std.testing.expect(tailNote(.auto, .{ .msgs = h }) == null);
    }
    // 正常量 → 不提醒；规划轮 → 不提醒。
    {
        const h = tHistory(a, "x", &.{.{ .id = "c1", .reasoning = 480 }});
        try std.testing.expect(tailNote(.auto, .{ .msgs = h }) == null);
        try std.testing.expect(tailNote(.auto, .{ .msgs = tHistory(a, "x", &.{}) }) == null);
    }
    // 首轮规划想得多也不提醒：本回合第一条助手消息不触发单轮阈值。
    {
        const h = tHistory(a, "x", &.{.{ .id = "c1", .reasoning = 25_000 }});
        try std.testing.expect(tailNote(.auto, .{ .msgs = h }) == null);
    }
    // 一次性是结构保证的：想过头的那条消息不再是"最后一条助手消息"时，
    // 同样的历史就不再出提醒——没有可以失配的"已发/未发"状态。
    {
        const heavy_last = tHistory(a, "x", &.{ .{ .id = "c1" }, .{ .id = "c2", .reasoning = 5_000 } });
        try std.testing.expect(tailNote(.auto, .{ .msgs = heavy_last }) != null);
        const moved_on = tHistory(a, "x", &.{ .{ .id = "c1" }, .{ .id = "c2", .reasoning = 5_000, .nudged = true }, .{ .id = "c3", .reasoning = 300 } });
        try std.testing.expect(tailNote(.auto, .{ .msgs = moved_on }) == null);
    }
    // 固定档：不打扰。
    {
        const h = tHistory(a, "x", &.{.{ .id = "c1", .reasoning = 16_132 }});
        try std.testing.expect(tailNote(.max, .{ .msgs = h }) == null);
        try std.testing.expect(tailNote(.low, .{ .msgs = h }) == null);
    }
}

test "effort: guard note wording follows the turn — verify after a landed write, plan in plan mode" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 写入成功之后想过头 → "验证收尾"。
    {
        const h = tHistory(a, "build", &.{ .{ .id = "w1", .name = "FileWrite", .reasoning = 500 }, .{ .id = "c2", .reasoning = 5_000 } });
        const n = tailNote(.auto, .{ .msgs = h }).?;
        try std.testing.expectEqual(NoteKind.verify, n.kind);
        try std.testing.expectEqual(@as(u64, 5_500), n.turn_tokens);
    }
    // 写入失败（没匹配上）不算落地 → 仍是"先落地"。
    {
        const h = tHistory(a, "build", &.{ .{ .id = "w1", .name = "FileEdit", .err = true, .reasoning = 500 }, .{ .id = "c2", .reasoning = 5_000 } });
        try std.testing.expectEqual(NoteKind.land, tailNote(.auto, .{ .msgs = h }).?.kind);
    }
    // plan 模式：提醒叫它呈批计划，不是落地改动。
    {
        const h = tHistory(a, "plan", &.{ .{ .id = "c1", .name = "FileRead", .reasoning = 300 }, .{ .id = "c2", .name = "FileRead", .reasoning = 5_000 } });
        const n = tailNote(.auto, .{ .msgs = h, .plan_mode = true }).?;
        try std.testing.expectEqual(NoteKind.plan, n.kind);
    }
    // 上一个回合落地的写入不算本回合的。
    {
        var list = std.ArrayList(provider.Message).empty;
        list.appendSlice(a, tHistory(a, "old", &.{.{ .id = "w1", .name = "FileWrite", .reasoning = 500 }})) catch unreachable;
        list.appendSlice(a, tHistory(a, "new", &.{ .{ .id = "c1", .reasoning = 300 }, .{ .id = "c2", .reasoning = 5_000 } })) catch unreachable;
        try std.testing.expectEqual(NoteKind.land, tailNote(.auto, .{ .msgs = list.items }).?.kind);
    }
}

test "effort: cumulative note fires once per 20K step, counted from nudged messages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 五个 3,900 的续轮（都低于单轮阈值）累计 19,500 → 不提醒。
    const below = tHistory(a, "x", &.{ .{ .id = "c1", .reasoning = 3_900 }, .{ .id = "c2", .reasoning = 3_900 }, .{ .id = "c3", .reasoning = 3_900 }, .{ .id = "c4", .reasoning = 3_900 }, .{ .id = "c5", .reasoning = 3_900 } });
    try std.testing.expect(tailNote(.auto, .{ .msgs = below }) == null);
    // 六个：23,400 / 20,000 = 1 > 0 → 提醒。
    const at_step = tHistory(a, "x", &.{ .{ .id = "c1", .reasoning = 3_900 }, .{ .id = "c2", .reasoning = 3_900 }, .{ .id = "c3", .reasoning = 3_900 }, .{ .id = "c4", .reasoning = 3_900 }, .{ .id = "c5", .reasoning = 3_900 }, .{ .id = "c6", .reasoning = 3_900 } });
    const n = tailNote(.auto, .{ .msgs = at_step }).?;
    try std.testing.expectEqual(@as(u64, 23_400), n.turn_tokens);
    // 上一个请求带了提醒（c6 那条是带提醒产出的）：再接一轮，27,300 / 20,000 = 1 > 1 不成立 → 不重复。
    const after = tHistory(a, "x", &.{ .{ .id = "c1", .reasoning = 3_900 }, .{ .id = "c2", .reasoning = 3_900 }, .{ .id = "c3", .reasoning = 3_900 }, .{ .id = "c4", .reasoning = 3_900 }, .{ .id = "c5", .reasoning = 3_900 }, .{ .id = "c6", .reasoning = 3_900, .nudged = true }, .{ .id = "c7", .reasoning = 3_900 } });
    try std.testing.expect(tailNote(.auto, .{ .msgs = after }) == null);
    // 累计过 40K（11 轮 42,900）：42,900 / 20,000 = 2 > 1 → 再提醒一次。
    const second_step = tHistory(a, "x", &.{
        .{ .id = "c01", .reasoning = 3_900 }, .{ .id = "c02", .reasoning = 3_900 }, .{ .id = "c03", .reasoning = 3_900 },
        .{ .id = "c04", .reasoning = 3_900 }, .{ .id = "c05", .reasoning = 3_900 }, .{ .id = "c06", .reasoning = 3_900, .nudged = true },
        .{ .id = "c07", .reasoning = 3_900 }, .{ .id = "c08", .reasoning = 3_900 }, .{ .id = "c09", .reasoning = 3_900 },
        .{ .id = "c10", .reasoning = 3_900 }, .{ .id = "c11", .reasoning = 3_900 },
    });
    const n2 = tailNote(.auto, .{ .msgs = second_step }).?;
    try std.testing.expectEqual(@as(u64, 42_900), n2.turn_tokens);
}

test "effort: escalation note names the discarded attempt and the full turn total" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = tHistory(a, "x", &.{.{ .id = "c1", .reasoning = 300 }});
    const n = escalationNote(.auto, .{ .msgs = h }, 16_384, 16_684).?;
    try std.testing.expectEqual(NoteKind.land, n.kind);
    try std.testing.expectEqual(@as(u32, 16_384), n.round_tokens);
    try std.testing.expectEqual(@as(u64, 16_684), n.turn_tokens);
    try std.testing.expect(escalationNote(.max, .{ .msgs = h }, 16_384, 16_684) == null);
    // 规划轮（还没有助手消息）把预算想光了：不催"落地改动"，也不催"呈批计划"。
    const first = tHistory(a, "x", &.{});
    const nf = escalationNote(.auto, .{ .msgs = first }, 94, 94).?;
    try std.testing.expectEqual(NoteKind.answer, nf.kind);
    const nf_plan = escalationNote(.auto, .{ .msgs = first, .plan_mode = true }, 94, 94).?;
    try std.testing.expectEqual(NoteKind.answer, nf_plan.kind);
}

test "effort: note text names the tokens and the right action for each kind" {
    const note = TailNote{ .kind = .land, .round_tokens = 6_693, .turn_tokens = 20_500 };
    var buf: [NUDGE_MAX_BYTES]u8 = undefined;
    const land = writeNote(&buf, note);
    try std.testing.expect(std.mem.startsWith(u8, land, NUDGE_HEAD));
    try std.testing.expect(std.mem.indexOf(u8, land, "上一轮 6693 tokens，本回合累计 20500") != null);
    try std.testing.expect(std.mem.endsWith(u8, land, NUDGE_TAIL));
    try std.testing.expect(std.mem.indexOf(u8, land, "改动已经落地") == null);
    const verify = writeNote(&buf, .{ .kind = .verify, .round_tokens = 6_693, .turn_tokens = 20_500 });
    try std.testing.expect(std.mem.endsWith(u8, verify, NUDGE_TAIL_LANDED));
    try std.testing.expect(std.mem.indexOf(u8, verify, "现在就落地一个") == null);
    const plan = writeNote(&buf, .{ .kind = .plan, .round_tokens = 6_693, .turn_tokens = 20_500 });
    try std.testing.expect(std.mem.endsWith(u8, plan, NUDGE_TAIL_PLAN));
    try std.testing.expect(std.mem.indexOf(u8, plan, "plan_approve") != null);
    try std.testing.expect(std.mem.indexOf(u8, plan, "落地") == null);
    // 三种文案都必须完整落在 NUDGE_MAX_BYTES 里（repl 用同样大小的栈缓冲）。
    try std.testing.expect(land.len <= NUDGE_MAX_BYTES and verify.len <= NUDGE_MAX_BYTES and plan.len <= NUDGE_MAX_BYTES);
    // 缓冲太小：只给首句，不报错。
    var tiny: [16]u8 = undefined;
    try std.testing.expectEqualStrings(NUDGE_HEAD, writeNote(&tiny, note));
}

test "effort: streaming cut budget — plain continuation rounds only, wording follows the turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // 规划轮：不截断（规划本来就该想）。
    try std.testing.expect(roundBudget(.auto, .{ .msgs = tHistory(a, "x", &.{}) }) == null);
    // 普通续轮：预算 8,000，提醒叫它去落地。
    {
        const b = roundBudget(.auto, .{ .msgs = tHistory(a, "x", &.{.{ .id = "c1" }}) }).?;
        try std.testing.expectEqual(NoteKind.land, b.kind);
        try std.testing.expectEqual(ROUND_BUDGET_TOKENS, b.budget_tokens);
    }
    // 已有写入落盘：提醒叫它验证。
    {
        const h = tHistory(a, "build", &.{ .{ .id = "w1", .name = "FileWrite" }, .{ .id = "c2" } });
        try std.testing.expectEqual(NoteKind.verify, roundBudget(.auto, .{ .msgs = h }).?.kind);
    }
    // 带报错的升档轮、plan 模式、固定档：不截断。
    try std.testing.expect(roundBudget(.auto, .{ .msgs = tHistory(a, "x", &.{.{ .id = "c1", .err = true }}) }) == null);
    try std.testing.expect(roundBudget(.auto, .{ .msgs = tHistory(a, "x", &.{.{ .id = "c1" }}), .plan_mode = true }) == null);
    try std.testing.expect(roundBudget(.max, .{ .msgs = tHistory(a, "x", &.{.{ .id = "c1" }}) }) == null);
    try std.testing.expect(roundBudget(.low, .{ .msgs = tHistory(a, "x", &.{.{ .id = "c1" }}) }) == null);
    // 预算在实测到的"产出型重思考"之上（写入轮最高 6,693）。
    try std.testing.expect(ROUND_BUDGET_TOKENS > 6_693);

    var buf: [NUDGE_MAX_BYTES]u8 = undefined;
    const land = writeCutNote(&buf, .{ .kind = .land, .budget_tokens = ROUND_BUDGET_TOKENS });
    try std.testing.expect(std.mem.startsWith(u8, land, "[ziv] 本轮思考已超过 8000 tokens，已中止"));
    try std.testing.expect(std.mem.endsWith(u8, land, NUDGE_TAIL));
    const plan = writeCutNote(&buf, .{ .kind = .plan, .budget_tokens = ROUND_BUDGET_TOKENS });
    try std.testing.expect(std.mem.endsWith(u8, plan, NUDGE_TAIL_PLAN));
    try std.testing.expect(land.len <= NUDGE_MAX_BYTES and plan.len <= NUDGE_MAX_BYTES);
    var tiny: [16]u8 = undefined;
    try std.testing.expect(std.mem.startsWith(u8, writeCutNote(&tiny, .{ .kind = .land, .budget_tokens = 1 }), "[ziv]"));
}

test "effort: every setting has a menu slot, label and hint" {
    for (menu_order) |setting| {
        try std.testing.expectEqual(setting, menu_order[menuIndex(setting)]);
        try std.testing.expect(settingLabel(setting).len > 0);
        try std.testing.expect(settingHint(setting).len > 0);
    }
    try std.testing.expectEqual(@as(usize, 4), menu_order.len);
}
