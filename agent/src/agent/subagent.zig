/// Headless subagent runner (T6.1/T6.2) — a complete agent loop without
/// the REPL: no UI, no prompt, no memory blocks. Reuses the tool registry,
/// the provider layer and the permission pipeline; safety comes from the
/// whitelist + Default-mode semantics (read-only tools pass, anything that
/// would ASK in interactive mode is auto-DENIED here).
///
/// Concurrency (T6.4): safe to run on pool workers — every input it reads
/// (task text, tool specs, provider, config) is either passed by value or
/// read-only after REPL init; the permission context uses EMPTY rule sets
/// so it never races a settings hot-reload.
const std = @import("std");
const effort_mod = @import("../llm/effort.zig");
const llm = @import("../llm/mod.zig");
const compaction = @import("../llm/compaction.zig");
const registry = @import("../tools/registry.zig");
const runtime_registry = @import("../tools/runtime_registry.zig");
const auth = @import("../tools/auth_mode.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const env_context = @import("../tools/env_context.zig");
const working = @import("../memory/working.zig");
const logger = @import("../util/log.zig");

/// F4a（2026-11-15）：10→16。委派的编码任务（读 N 文件 + grep + 写 + 验
/// 证）在 10 轮内经常做不完——触顶即半途而废（#4 修复保住了报告，任务
/// 本身仍截断）。16 是单子代理成本上限与完成率的折中；取消、进度观测、
/// fail-fast 重试等护栏不变。oneshot（-p）不受此值约束（走
/// settings.agent_loop_limit）。
pub const MAX_TURNS: usize = 16;

/// Tools a subagent may never see: interactive questions and the main
/// session's own state make no sense without the REPL around them.
/// Names are the registry's canonical ones — "AskUserQuestion", NOT the
/// "AskUser" shorthand (exact-match deny let the real tool slip through
/// until 2026-11-10). DirTree/Glob/Grep etc. stay VISIBLE — read-only
/// reconnaissance is exactly what research fan-outs are for.
/// 2026-11-27 增补：ToolRecall 读的是主会话的操作日志——子代理自己的工具
/// 调用不进那份日志，能看到也只会取回别人的输出；SessionNotes 是主会话的
/// 便签（随主会话的请求尾注回显），多个子代理并发写会互相覆盖。
/// 2026-12-10 增补：MemoryForget 动的是用户的长期记忆库，而子代理既不注入
/// 记忆、也看不到主会话里用户说过什么——让它删记忆等于蒙着眼删。
/// 2026-12-30（P67，用户裁定）：Task 工具**不再整体禁用**——多 agent 协作时子代理
/// 要能看到共享任务表、把分到的子任务标完成。TaskList / TaskGet / TaskUpdate 默认
/// 可见（TaskUpdate 是写：只读派发里照旧被权限门拒）；TaskCreate 会让子代理往父代理
/// 的计划里加条目、容易碎片化，放进 opt_in_tools：只有父代理显式写进白名单才可见。
const deny_tools = [_][]const u8{ "AskUserQuestion", "BgTask", "agent", "plan_approve", "ScheduleWakeup", "ToolRecall", "SessionNotes", "MemoryForget" };

/// 默认不可见、父代理在 dispatch 的 `tools` 里显式列出才可见的工具。
const opt_in_tools = [_][]const u8{"TaskCreate"};

fn toolAllowed(name: []const u8) bool {
    for (deny_tools) |d| {
        if (std.mem.eql(u8, name, d)) return false;
    }
    return true;
}

fn isOptIn(name: []const u8) bool {
    for (opt_in_tools) |o| {
        if (std.mem.eql(u8, name, o)) return true;
    }
    return false;
}

/// M4：dispatch 传入的工具白名单之上再收一层（null = 全量可见）。
/// 白名单只能收窄不能放宽——deny_tools 与只读权限语义不变；opt_in_tools 是唯一
/// 的例外方向：它们不在白名单里就不可见（null 也不可见）。
pub fn toolVisible(name: []const u8, allowed: ?[]const []const u8) bool {
    if (!toolAllowed(name)) return false;
    const list = allowed orelse return !isOptIn(name);
    for (list) |a| {
        if (std.mem.eql(u8, name, a)) return true;
    }
    return false;
}

/// One subagent's run configuration. Providers are always single-thread
/// owned (see agent_dispatch.ProviderStorage for why sharing is unsafe:
/// std.http's CA-bundle lock futexes through the constructing io).
pub const SubagentConfig = struct {
    task: []const u8,
    alloc: std.mem.Allocator,
    io: std.Io,
    provider: llm.Provider,
    tools: *runtime_registry.RuntimeRegistry,
    /// Hard turn cap; the caller may lower it further.
    max_turns: usize = MAX_TURNS,
    /// P3 cooperative cancel: checked before every LLM turn and every
    /// tool call — a canceled subagent exits with "(canceled...)" instead
    /// of burning the remaining turns.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// P3 progress: the current turn number (1..max_turns), stored before
    /// each LLM call so a dispatcher can observe live progress.
    progress: ?*std.atomic.Value(u32) = null,
    /// M4 工具清单：本子代理可见的工具名（null = 继承全部再走 deny 过滤）。
    /// 只能收窄——权限语义（只读 + ask 自动拒）不变。
    allowed_tools: ?[]const []const u8 = null,
    /// M4 fork：继承的父会话消息（只读借用——主线程阻塞在 dispatch 里，
    /// 期间不会变更；块永不单独释放，借用安全）。种子顺序：
    /// 子代理 system → 继承消息 → 任务。
    inherited: ?[]const llm.Message = null,
    /// M7 -p：覆盖系统提示（null = 子代理默认 headless 提示）。oneshot
    /// 传 ziv 正式 system prompt，让两种入口共享同一份人设。
    system_prompt: ?[]const u8 = null,
    /// M7 -p：覆盖权限上下文（null = 空规则 + Default 的子代理只读语
    /// 义）。oneshot 传用户 settings 的规则与模式——ask 决策在无头环境
    /// 仍然降级为拒绝（无人在场，不允许悬停等待）。
    perm_ctx: ?*const registry.PermissionContext = null,
    /// 每轮 LLM 输出预算（token）。默认值只是兜底——调用方应传"与主
    /// 会话同源"的预算（settings.max_tokens）：思考型模型的思考 token
    /// 计入输出预算，2048 级硬编码会让思考模型"想完就没字了"（主循环
    /// 同因已默认 16384，见 config.zig max_tokens 注释）。dispatch 与
    /// oneshot 都从各自的 settings 接线。
    response_budget: u32 = 4096,
    /// 推理强度策略（2026-12-06，llm/effort.zig）：与主会话同源。子代理
    /// 的每个任务是一个独立的小回合——首轮 high、续轮 low，读到的工具结果
    /// 合计 ≥ SUBAGENT_HEAVY_BATCH_BYTES 的续轮 high（2026-12-10）；用户
    /// 选了固定档时照用（max 发出的请求字节与改动前相同）。
    effort_setting: effort_mod.Setting = .max,
    /// F4b（2026-11-15）：上下文窗口估算（tokens），驱动应急折叠阈值。
    /// 调用方应传 provider.contextEstimate(model, backend)（用户有
    /// settings.context_window 覆盖时传覆盖值）；0 = 按 32K 保守处理。
    /// 子代理循环没有主循环的压缩基建——10+ 轮大结果累积会把小窗模型
    /// 顶爆（400 = 整任务失败，fail-fast 重试再原样爆一遍）。
    context_ceiling: u32 = 0,
};

pub const SubagentResult = struct {
    /// Final assistant text (allocator-owned by cfg.alloc).
    summary: []u8,
    turns_used: usize,
    tool_calls: usize,
    /// Cumulative LLM usage across all turns (T6.6 metering — the merge
    /// report surfaces these so a fan-out's cost is visible, not felt).
    tokens_in: u32 = 0,
    tokens_out: u32 = 0,
    /// M7 -p：runInner 出错（provider 不可达等）。summary 已是错误文本；
    /// 该标志让 oneshot 能区分「答案」与「失败」，给 CI 正确的退出码。
    err: bool = false,

    pub fn deinit(self: @This(), alloc: std.mem.Allocator) void {
        alloc.free(self.summary);
    }
};

const headless_system_prompt =
    \\You are a focused subagent. Complete the assigned task with the tools
    \\available, then reply with a concise result (what you found / did,
    \\key file paths, and anything the caller must know). You may read the
    \\shared task list (TaskList / TaskGet) but not change it, and you have
    \\no access to user questions — work autonomously and
    \\report at the end. You are READ-ONLY: if a tool call is denied by
    \\permissions, do NOT retry the same kind of operation — switch to a
    \\different allowed approach or report the denial as your result.
;

const headless_system_prompt_write =
    \\You are a focused subagent. Complete the assigned task with the tools
    \\available, then reply with a concise result (what you found / did,
    \\key file paths, and anything the caller must know). You may read and
    \\update the shared task list (TaskList / TaskGet / TaskUpdate — status
    \\only moves forward); you have no access to user questions — work
    \\autonomously and report at the end. You may read and write files, but operations that
    \\would need a confirmation (shell commands and the like) are denied
    \\because nobody can answer: if a tool call is denied by permissions, do
    \\NOT retry the same kind of operation — switch to a different allowed
    \\approach or report the denial as your result. Your file changes are
    \\not snapshotted, so make them small and easy to undo.
;

/// 子代理的输出预算翻倍重发时的上限（与主循环 MAX_OUTPUT_BUDGET 同值）。
pub const ESCALATION_CAP: u32 = 32_768;

/// 思考把输出预算吃光、重发也没拿回可用的回答：不交回残句，明确报错（err）。
/// `turns_used` 至少记 1——这是真跑过的一轮，派发那边据此不当成"没开始就
/// 失败"去从头重跑。
fn noUsableAnswer(alloc: std.mem.Allocator, resp: llm.provider.CompleteResponse, turn: usize, tool_calls: usize, tokens_in: u32, tokens_out: u32, budget: u32) !SubagentResult {
    return .{
        .summary = try alloc.print("no usable answer: reasoning used the whole output budget ({d} tokens of {d}); give the task a smaller scope or raise max_tokens", .{ resp.usage.reasoning_tokens, budget }),
        .turns_used = turn + 1,
        .tool_calls = tool_calls,
        .tokens_in = tokens_in,
        .tokens_out = tokens_out,
        .err = true,
    };
}

/// 子代理系统提示里的"本会话规矩"段（工作记忆的读者之一，2026-12-11）。
/// 最多带 SESSION_RULES_MAX 条，每条压成一行；分配在回合堆（arena）上。
pub const SESSION_RULES_MAX: usize = 20;
const session_rules_head =
    "Rules the user stated in THIS session, quoted from their own messages (oldest first; a later message supersedes an earlier one, and your task text comes first where it says something else). They apply to your task too:\n";

fn renderSessionRules(a: std.mem.Allocator, rs: []const working.Rule) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    try w.writeAll(session_rules_head);
    // 超过上限带**最新的**那些（后面的说法覆盖前面的）；带不下的最早几条
    // 已经被后来的说法盖过，丢了也不算错。
    const start = rs.len -| @min(rs.len, SESSION_RULES_MAX);
    for (rs[start..]) |r| {
        // 多行 / 超长的规矩压成一行：这是提示里的一段，不是原文存档。
        var line = r.text;
        if (std.mem.indexOfScalar(u8, line, '\n')) |nl| line = line[0..nl];
        var end = @min(line.len, 200);
        while (end > 0 and end < line.len and (line[end] & 0xC0) == 0x80) end -= 1;
        const cut = end < line.len or line.len < r.text.len;
        try w.print("- {s}{s}\n", .{ line[0..end], if (cut) " …" else "" });
    }
    var list = aw.toArrayList();
    return list.toOwnedSlice(a);
}

/// Run one subagent to completion. Errors are folded into the summary so
/// the caller always gets printable text.
pub fn run(cfg: SubagentConfig) SubagentResult {
    var err_buf: ?[]u8 = null;
    const res = runInner(cfg) catch |e| blk: {
        err_buf = cfg.alloc.print("subagent failed: {s}", .{@errorName(e)}) catch null;
        break :blk SubagentResult{ .summary = err_buf.?, .turns_used = 0, .tool_calls = 0, .err = true };
    };
    if (err_buf != null) return res; // summary already the error text
    return res;
}

fn runInner(cfg: SubagentConfig) !SubagentResult {
    // F4b：应急折叠的窗口口径（0 → 32K 保守默认）。
    const ctx_ceiling: usize = if (cfg.context_ceiling > 0) cfg.context_ceiling else 32_768;
    const alloc = cfg.alloc;

    // Whitelisted tool specs (T6.2; M4 再叠 dispatch 传入的白名单).
    var specs: std.ArrayList(llm.ToolSpec) = .empty;
    defer specs.deinit(alloc);
    for (cfg.tools.definitions()) |*def| {
        if (!toolVisible(def.name, cfg.allowed_tools)) continue;
        // Registry fields are static strings — a plain borrow is safe.
        try specs.append(alloc, .{
            .name = def.name,
            .description = def.description,
            .input_schema = def.input_schema,
        });
    }

    // Per-turn heap: everything that must outlive one loop iteration
    // (assistant tool_use blocks, tool_result texts) lives here and is
    // freed together at the end — tool_use.input slices stay valid because
    // response DOMs are never freed inside the loop either.
    var block_arena = std.heap.ArenaAllocator.init(alloc);
    defer block_arena.deinit();
    const ba = block_arena.allocator();
    var history: std.ArrayList(llm.Message) = .empty;
    defer history.deinit(alloc); // blocks live in the arena, freed above
    // system (+ fork 继承) + task
    {
        // 环境块（2026-12-08 效率批 A，tools/env_context.zig）：子代理同样
        // 从「我在哪、项目长什么样、怎么跑测试」开始——此前它和主会话一样
        // 拿不到环境信息，第一轮先探查。arena 分配，随回合堆一起释放。
        const env_text: ?[]u8 = env_context.build(ba, cfg.io).text;
        // 本会话用户立的规矩（工作记忆，2026-12-11）：子代理此前只拿到任务
        // 文本，用户在第 5 轮说的纠正、第 80 轮派出去的子代理不知道。读的
        // 是主线程发布的清单快照；没有规矩就不占这个块。
        const rules_text: ?[]u8 = if (working.rulesSnapshot(alloc)) |rs| blk: {
            defer working.freeRules(alloc, rs);
            break :blk renderSessionRules(ba, rs) catch null;
        } else null;
        const sb = try ba.alloc(llm.ContentBlock, 1 + @as(usize, @intFromBool(env_text != null)) + @as(usize, @intFromBool(rules_text != null)));
        // 能改文件的子代理（用户批准的派发 / 会话本身是 accept_edits / bypass）
        // 不该还被告知"你是只读的"（审查发现）。
        const may_write = if (cfg.perm_ctx) |pc| pc.mode == .accept_edits or pc.mode == .bypass else false;
        sb[0] = .{ .text = cfg.system_prompt orelse (if (may_write) headless_system_prompt_write else headless_system_prompt) };
        var si: usize = 1;
        if (rules_text) |rt| {
            sb[si] = .{ .text = rt };
            si += 1;
        }
        if (env_text) |et| sb[si] = .{ .text = et };
        try history.append(alloc, .{ .role = .system, .content = sb, .timestamp = 0 });
        if (cfg.inherited) |inh| {
            // 借用块：只追加、永不单独释放（arena 只管新块）——安全。
            for (inh) |m| try history.append(alloc, .{ .role = m.role, .content = m.content, .timestamp = m.timestamp, .reasoning_tokens = m.reasoning_tokens, .nudged = m.nudged, .is_prompt = m.is_prompt });
        }
        const ub = try ba.alloc(llm.ContentBlock, 1);
        ub[0] = .{ .text = cfg.task };
        // 任务消息就是子代理那个"回合"的提示（is_prompt）：fork 继承的父
        // 历史里也有带标记的提示，不标的话回合起点会落到父会话上去，
        // 子代理的首请求就被当成续轮降档（effort.zig scanTurn）。
        try history.append(alloc, .{ .role = .user, .content = ub, .timestamp = 0, .is_prompt = true });
    }
    // F4b 修复（闭环审计 2026-11-15）：种子段（system + fork 借用 + 任务）
    // 与父会话共享 content 切片——「只追加、永不单独释放」契约。应急折叠
    // 只允许作用于本子代理自产的消息（own_start 起）；字节量统计仍含借用
    // 段（它们同样占窗口），但折叠绝不触碰。
    const own_start = history.items.len;

    // 这一趟里模型每一轮的响应（含它的 JSON DOM）。历史里的 tool_use 块引用
    // 着 DOM 里的字符串，所以循环中间不能释放；但 run 结束时必须释放
    // （2026-12-12，P49 A2）：此前注释写着"子代理结束时回收"，实际上没有任何
    // 一处回收——每轮响应的 DOM 一直活到进程结束（全局分配器没有泄漏检测，
    // 所以一直是静默的；10 个子代理 × 20 轮 × 每轮读一个 50 KiB 文件 ≈ 每次
    // 派发 20 MB 量级）。
    var doms: std.ArrayList(llm.provider.CompleteResponse) = .empty;
    defer {
        for (doms.items) |*r| r.free(alloc);
        doms.deinit(alloc);
    }
    // 工具结果的正文与折叠标记：cfg.alloc 所有，同样在 run 结束统一释放。
    var owned: std.ArrayList([]const u8) = .empty;
    defer {
        for (owned.items) |c| alloc.free(@constCast(c));
        owned.deinit(alloc);
    }

    var turn: usize = 0;
    var tool_calls: usize = 0;
    var tokens_in: u32 = 0;
    var tokens_out: u32 = 0;
    // fix #4（2026-11-15 大批量准确度）：跨轮跟踪最近一次非空 assistant
    // 文本。触顶 MAX_TURNS 的退出路径原先只回 "(turn limit reached)"——
    // 全部工作成果（改了什么、走到哪一步）随 arena 一起蒸发，主 agent
    // 无从核对，轻则重做重则覆盖冲突。现在它成为兜底摘要。
    var last_text: ?[]u8 = null;
    defer if (last_text) |lt| alloc.free(lt);
    while (turn < cfg.max_turns) : (turn += 1) {
        if (cfg.cancel) |c| {
            if (c.load(.acquire)) {
                return .{ .summary = try alloc.dupe(u8, "(canceled by user)"), .turns_used = turn + 1, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
            }
        }
        if (cfg.progress) |p| p.store(@intCast(turn + 1), .release);
        // F4b：超阈值应急折叠（≈70% 窗口，bytes≈tokens×3 与
        // compaction.messageTokens 同口径）。保最近 3 条结果原文，更早的
        // 大结果换标记——只动 content 不动 id/name/role，配对完整性天然
        // 保持。轻量、无 LLM、可重复触发（标记行低于 min_bytes 不再命中）。
        // 阈值按全量字节（借用段也占窗），折叠只落 own_start 起的自产段。
        if (historyBytes(history.items) > ctx_ceiling * 3 * 7 / 10) {
            _ = foldStaleResults(history.items[own_start..], ba, alloc, &owned, 3, FOLD_MIN_BYTES);
        }
        // In-flight cancellation: the cancel flag rides into the request
        // (watchdog-killed socket → error.EscCancelled) so an Esc'd
        // dispatch stops a BLOCKED complete within one 250ms tick instead
        // of waiting out the idle watchdog. Folded into the same
        // "(canceled by user)" result as the turn-boundary check.
        // 与主循环同一个判定：只看即将发出的历史（effort.zig）。subagent =
        // 续轮在读到一大批结果后升 high（SUBAGENT_HEAVY_BATCH_BYTES）——
        // 子代理的续轮里混着它最终的那份报告。
        const round_effort = effort_mod.effortForRequest(cfg.effort_setting, .{ .msgs = history.items, .subagent = true });
        // 留一行日志（2026-12-12）：从外面（/trace、回合收尾行）看不出子代理的某
        // 一轮用的是哪一档——续轮升 high 这件事此前只能靠读代码相信。首轮在 auto
        // 下本来就是 high，一并记下，按 history 条数区分。
        if (cfg.effort_setting == .auto) {
            if (round_effort == .high) {
                logger.info("subagent: round sent at high (history {d} messages — first round, or a heavy batch of tool results precedes it)", .{history.items.len});
            } else if (round_effort == .low) {
                logger.info("subagent: round sent at low (history {d} messages)", .{history.items.len});
            }
        }
        var resp = cfg.provider.complete(history.items, .{
            .max_tokens = cfg.response_budget,
            .tools = specs.items,
            .cancel_flag = cfg.cancel,
            .reasoning_effort = round_effort,
        }) catch |e| {
            if (e == error.EscCancelled) {
                // 只有 cancel 标志真置位才是用户取消;标志未置的错误按
                // 普通失败上抛——伪装成 "(canceled by user)" 正常结果会让
                // merge 输出既无失败标注也无中断标注(#9)。
                const user_canceled = if (cfg.cancel) |cf| cf.load(.acquire) else false;
                if (user_canceled) {
                    return .{ .summary = try alloc.dupe(u8, "(canceled by user)"), .turns_used = turn + 1, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
                }
            }
            return e;
        };
        // 预算被思考吃光（2026-12-11，与主循环同一个分诊）：思考占了整个
        // 输出上限、正文只剩几个 token、没有工具调用。
        //   · auto 档且这一轮还不是 low：降 low、同一预算重发一次（实测思考型
        //     模型在 low 下思考为 0）；
        //   · 这已经是 low（续轮本来就是 low）、或者固定档：把预算翻一倍重发
        //     一次（上限 ESCALATION_CAP）——2026-12-11 审查发现这两种形状此前
        //     不重发，直接把只剩几个 token 的正文（"状态"）当成回答交回去，
        //     `ziv -p` 还照样打印并退出码 0；
        //   · 重发之后还是被吃光：不交回残句，明确报"没有可用回答"（err）。
        doms.append(alloc, resp) catch {};
        if (llm.provider.reasoningAteBudget(resp, cfg.response_budget)) {
            tokens_in += resp.usage.input_tokens;
            tokens_out += resp.usage.output_tokens;
            const low_first = cfg.effort_setting == .auto and round_effort != .low;
            var budget = cfg.response_budget;
            if (!low_first) {
                // 预算已经到顶（max_tokens 可设到 128000，高于上限）：没有可加的，
                // 重发也是白跑——直接报"没有可用回答"。（第二轮审查：原先翻倍后
                // 被 ESCALATION_CAP 夹得比原预算还小。）
                if (budget >= ESCALATION_CAP) return try noUsableAnswer(alloc, resp, turn, tool_calls, tokens_in, tokens_out, budget);
                budget = @min(@max(budget, 1) * 2, ESCALATION_CAP);
            }
            const again = cfg.provider.complete(history.items, .{
                .max_tokens = budget,
                .tools = specs.items,
                .cancel_flag = cfg.cancel,
                .reasoning_effort = if (cfg.effort_setting == .auto) .low else round_effort,
            }) catch |e| return e;
            doms.append(alloc, again) catch {};
            resp = again;
            if (llm.provider.reasoningAteBudget(resp, budget)) {
                // 重发的那一次也是真花了钱的。
                tokens_in += resp.usage.input_tokens;
                tokens_out += resp.usage.output_tokens;
                return try noUsableAnswer(alloc, resp, turn, tool_calls, tokens_in, tokens_out, budget);
            }
        }
        tokens_in += resp.usage.input_tokens;
        tokens_out += resp.usage.output_tokens;
        // 响应（连同它的 DOM）循环中间不释放：tool_use.input 的切片活在
        // 里面、要在历史里撑过后面的轮次。全部记在 doms 里，run 结束统一释放。
        // Copy out the final text (caller-owned, survives the run).
        var final_text: ?[]u8 = null;
        var tool_uses: std.ArrayList(llm.provider.ToolUseBlock) = .empty;
        defer tool_uses.deinit(alloc);
        for (resp.content) |b| switch (b) {
            .text => |t| {
                if (t.len == 0) continue;
                if (final_text == null) final_text = try alloc.dupe(u8, t);
                // Latest non-empty text across ALL turns (fix #4's raw
                // material for the turn-limit fallback summary).
                if (last_text) |lt| alloc.free(lt);
                last_text = try alloc.dupe(u8, t);
            },
            .tool_use => |tu| try tool_uses.append(alloc, tu), // DOM-backed: valid while the loop lives
            else => {},
        };

        if (tool_uses.items.len == 0) {
            const summary = final_text orelse try alloc.dupe(u8, "(no output)");
            return .{ .summary = summary, .turns_used = turn + 1, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
        }

        // Append the assistant turn (tool_use blocks), then results.
        const asst_blocks = try ba.alloc(llm.ContentBlock, tool_uses.items.len);
        for (tool_uses.items, 0..) |tu, i| asst_blocks[i] = .{ .tool_use = tu };
        try history.append(alloc, .{ .role = .assistant, .content = asst_blocks, .timestamp = 0 });

        for (tool_uses.items) |tu| {
            if (cfg.cancel) |c| {
                if (c.load(.acquire)) {
                    return .{ .summary = try alloc.dupe(u8, "(canceled by user)"), .turns_used = turn + 1, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
                }
            }
            tool_calls += 1;
            // OOM 兜底不再用字面量：下面的 owned 清单会在 run 结束时释放它。
            const tr = executeWhitelistedFull(cfg, tu) catch |e| blk: {
                break :blk registry.ToolResult{ .output = alloc.print("tool error: {s}", .{@errorName(e)}) catch |oom| return oom };
            };
            const out = @constCast(tr.output);
            // fix #5（2026-11-15）：与主循环同一顶帽+截断标记。子代理的
            // 工具结果原先全文进历史——FileRead 一个大文件就让下一轮
            // complete() 超窗 400，整个任务失败，fail-fast 重试再原样爆
            // 一遍。帽子的 ptr 比较同时是「是否新分配」的判断：同一指
            // 针即原样借用（含 OOM 兜底字面量），新指针则旧串在此释放。
            const capped: []const u8 = try registry.capToolOutputForHistory(alloc, out, null);
            if (capped.ptr != out.ptr) alloc.free(out); // 截断时旧串立刻释放
            owned.append(alloc, capped) catch {}; // 留下的这份（截断后的 / 原样）：run 结束释放
            // Execute results become the next user turn (single block per
            // call keeps the OpenAI tool-message mapping trivial).
            // 附带的图（FileRead 读图片）：tool_result 的兄弟块；字节登记进 owned
            // 随 run 结束一起释放（历史块本身在 arena 上）。
            const rb = try ba.alloc(llm.ContentBlock, 1 + tr.images.len);
            rb[0] = .{ .tool_result = .{ .tool_use_id = ba.dupe(u8, tu.id) catch tu.id, .content = capped } };
            for (tr.images, 0..) |img, ii| {
                owned.append(alloc, img.data) catch {};
                if (img.source.len > 0) owned.append(alloc, img.source) catch {};
                rb[1 + ii] = .{ .image = img };
            }
            if (tr.images.len > 0) alloc.free(@constCast(tr.images));
            try history.append(alloc, .{ .role = .user, .content = rb, .timestamp = 0 });
        }
    }
    // 触顶退出（fix #4）：带上最后的 assistant 文本与工具量——报告的是
    // 「进行到这里」，不再是凭空蒸发。write 型 dispatch 的文件改动已落
    // 盘，这份兜底摘要是主 agent 核对产出的唯一线索。
    if (last_text) |lt| {
        const summary = try alloc.print("(turn limit reached: {d} turns, {d} tool calls — last output below, work may be incomplete)\n{s}", .{ cfg.max_turns, tool_calls, lt });
        return .{ .summary = summary, .turns_used = cfg.max_turns, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
    }
    return .{ .summary = try alloc.dupe(u8, "(turn limit reached: no assistant text produced — work incomplete, nothing to report)"), .turns_used = cfg.max_turns, .tool_calls = tool_calls, .tokens_in = tokens_in, .tokens_out = tokens_out };
}

/// F4b（2026-11-15）：子代理历史字节量粗估——text/thinking/result 按
/// 字节，tool_use 按参数 DOM 字节（复用 compaction.jsonValueSize，同
/// 字节≈token/3 口径）。纯函数，可单测。
fn historyBytes(messages: []const llm.Message) usize {
    var n: usize = 0;
    for (messages) |m| {
        for (m.content) |b| switch (b) {
            .text => |t| n += t.len,
            .thinking => |t| n += t.len,
            .tool_result => |tr| n += tr.content.len,
            .tool_use => |tu| n += compaction.jsonValueSize(tu.input),
            // 字节≈token/3 的口径：图片按估算 token 折成字节。
            .image => |img| n += @as(usize, img.estimateTokens()) * 3,
        };
    }
    return n;
}

/// 折叠后保留的头部字节数（与主循环 B1 的 FOLD_DIGEST_HEAD 同值）。
const FOLD_HEAD: usize = 256;

/// 折叠标记的收尾（isFolded 匹配完整标记格式，不再靠子串嗅探——
/// 修复批 C7：子代理读了 ziv 自己的源码，内容里出现 "[已折叠" 四个字
/// 就被当成已折叠、永不压缩）。
const FOLD_MARK_END = "需要全文请重新调用相应工具]";

/// 已折叠过的结果（幂等：头 + 标记可能仍 ≥ min_bytes，不能再折第二次）。
fn isFolded(content: []const u8) bool {
    if (std.mem.indexOf(u8, content, "[已折叠") == null) return false;
    return std.mem.indexOf(u8, content, FOLD_MARK_END) != null;
}

/// 折叠下限（C7）：头部 + 标记本身约 300+ B——比这还短的结果"折叠"后
/// 反而变长。调用方的 min_bytes 低于此值时抬到这里。
const FOLD_MIN_BYTES: usize = 384;

/// F4b：超窗应急折叠——保留最近 `keep_results` 条工具结果原文，序数更
/// 早且 ≥min_bytes 的替换为**头部 + 标记**。新块数组与标记文本分配在回合堆
/// `ba` 上（随 arena 回收）；被替换的 content 为 `alloc`（cfg.alloc）所有
/// （executeWhitelisted 的全部产出路径均如此，字面量兜底短于 min_bytes
/// 永不命中）——此处释放，并从 `owned` 清单里划掉：调用方 run 结束时按清单
/// 统一释放，不划掉就是双重释放（`owned` 为 null = 调用方不跟踪，只释放）。
/// 返回折叠条数。消息数不变、id/name/role 不动——OpenAI wire 的 use/result
/// 配对天然保持。
///
/// 2026-11-27 记忆修复批次 #13：原先整条换成一行标记——子代理读了 10 个
/// 文件、上下文一过 70% 就只剩最近 3 个文件的内容，前面的连文件名都不剩。
/// 现在与主循环同款：前 FOLD_HEAD 字节 + 原始体量，模型保有"读过什么、
/// 多大"的锚点。子代理没有 ToolRecall，取回只能重新调用工具。
fn foldStaleResults(messages: []llm.Message, ba: std.mem.Allocator, alloc: std.mem.Allocator, owned: ?*std.ArrayList([]const u8), keep_results: usize, min_bytes: usize) usize {
    var total: usize = 0;
    for (messages) |m| for (m.content) |b| switch (b) {
        .tool_result => total += 1,
        else => {},
    };
    if (total <= keep_results) return 0;
    const fold_below = total - keep_results; // result 序数 0..fold_below-1 折叠

    var folded: usize = 0;
    var seen: usize = 0;
    for (messages) |*m| {
        // 本消息是否含要折的块（决定是否重建）。
        var res_n: usize = 0;
        var has_fold = false;
        for (m.content) |b| switch (b) {
            .tool_result => |tr| {
                if (seen + res_n < fold_below and tr.content.len >= min_bytes and !isFolded(tr.content)) has_fold = true;
                res_n += 1;
            },
            else => {},
        };
        const base = seen;
        seen += res_n;
        if (!has_fold) continue;

        const old = m.content;
        // 新块数组与标记文本放回合堆（ba）：随 arena 回收，不用单独释放
        // （2026-12-12：此前用的是 cfg.alloc 且从不释放，每折一次漏一块）。
        const nb = ba.alloc(llm.ContentBlock, old.len) catch continue;
        var bi: usize = 0;
        var rord = base;
        for (old) |b| {
            if (b == .tool_result) {
                const is_stale = rord < fold_below and b.tool_result.content.len >= min_bytes and !isFolded(b.tool_result.content);
                rord += 1;
                if (is_stale) {
                    // 头部回退防 mid-rune 切断毒请求。
                    const body = b.tool_result.content;
                    var head = @min(body.len, FOLD_HEAD);
                    while (head > 0 and head < body.len and (body[head] & 0xC0) == 0x80) head -= 1;
                    const marker = ba.print("{s}\n[已折叠：原 {d} B，保留前 {d} B — 需要全文请重新调用相应工具]", .{ body[0..head], body.len, head }) catch {
                        nb[bi] = b;
                        bi += 1;
                        continue;
                    };
                    nb[bi] = .{ .tool_result = .{
                        .tool_use_id = b.tool_result.tool_use_id,
                        .content = marker,
                        .is_error = b.tool_result.is_error,
                    } };
                    bi += 1;
                    folded += 1;
                    // 旧正文是 cfg.alloc 所有：调用方拿 `owned` 记着它、run 结束
                    // 会统一释放——这里释放之前先从清单里划掉，免得双重释放。
                    if (owned) |o| {
                        for (o.items, 0..) |c, k| {
                            if (c.ptr == body.ptr) {
                                _ = o.swapRemove(k);
                                break;
                            }
                        }
                    }
                    alloc.free(@constCast(body));
                    continue;
                }
            }
            nb[bi] = b;
            bi += 1;
        }
        // 旧块数组：种子段是 arena 的；自产段的旧数组同样在 ba 上，随 arena 回收。
        m.content = nb[0..bi];
    }
    return folded;
}

test "foldStaleResults never touches the borrowed seed region (F4b closure fix)" {
    // 复刻 runInner 的种子结构：fork 借用消息与父会话共享 content 切片
    // （「只追加、永不单独释放」契约）。越界折叠会改写/释放父会话还在
    // 引用的字符串（UAF/双重释放）。锁定的契约：折叠只作用于
    // history.items[own_start..]——借用区字节原样、不出现折叠标记。
    var parent = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer parent.deinit();
    const pa = parent.allocator();
    var own = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer own.deinit();
    const oa = own.allocator();

    var history: std.ArrayList(llm.Message) = .empty;
    defer history.deinit(std.testing.allocator);
    {
        const sb = try oa.alloc(llm.ContentBlock, 1);
        sb[0] = .{ .text = "SYSTEM" };
        try history.append(std.testing.allocator, .{ .role = .system, .content = sb, .timestamp = 0 });
        // 借用区：父会话拥有的 2 KiB 结果——超 min_bytes 的诱饵，若被
        // 折叠必现标记（断言即挂）。
        const bait = try pa.alloc(u8, 2048);
        @memset(bait, 'B');
        const borrowed_blocks = try pa.alloc(llm.ContentBlock, 1);
        borrowed_blocks[0] = .{ .tool_result = .{ .tool_use_id = "parent", .content = bait } };
        try history.append(std.testing.allocator, .{ .role = .user, .content = borrowed_blocks, .timestamp = 0 });
    }
    const own_start = history.items.len;
    // 自产区：5 条 2 KiB 结果（前 2 条应折，保最近 3 条）。
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const payload = try oa.alloc(u8, 2048);
        @memset(payload, 'o');
        const rb = try oa.alloc(llm.ContentBlock, 1);
        rb[0] = .{ .tool_result = .{ .tool_use_id = "own", .content = payload } };
        try history.append(std.testing.allocator, .{ .role = .user, .content = rb, .timestamp = 0 });
    }

    const folded = foldStaleResults(history.items[own_start..], oa, oa, null, 3, FOLD_MIN_BYTES);
    try std.testing.expectEqual(@as(usize, 2), folded);
    // 借用区：content 仍指向父会话的 bait，字节未动，无折叠标记。
    const borrowed = history.items[1].content[0].tool_result;
    try std.testing.expectEqual(@as(usize, 2048), borrowed.content.len);
    try std.testing.expect(std.mem.indexOf(u8, borrowed.content, "已折叠") == null);
    for (borrowed.content) |c| try std.testing.expectEqual(@as(u8, 'B'), c);
    // 自产区：前 2 条是标记，后 3 条原文。
    var markers: usize = 0;
    var kept: usize = 0;
    for (history.items[own_start..]) |m| for (m.content) |b| {
        if (b == .tool_result) {
            if (std.mem.indexOf(u8, b.tool_result.content, "已折叠") != null) markers += 1 else kept += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 2), markers);
    try std.testing.expectEqual(@as(usize, 3), kept);
}

test "historyBytes + foldStaleResults: stale results fold, pairing intact (F4b)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var history: std.ArrayList(llm.Message) = .empty;
    defer history.deinit(std.testing.allocator);
    {
        const sb = try a.alloc(llm.ContentBlock, 1);
        sb[0] = .{ .text = "SYSTEM" };
        try history.append(std.testing.allocator, .{ .role = .system, .content = sb, .timestamp = 0 });
        const ub = try a.alloc(llm.ContentBlock, 1);
        ub[0] = .{ .text = "task" };
        try history.append(std.testing.allocator, .{ .role = .user, .content = ub, .timestamp = 0 });
    }
    // 6 条结果：前 3 条各 2 KiB（应折），后 3 条短小（保留原文）。
    // 内容用 cfg.alloc 语义（std.testing.allocator 之外的独立 arena 也
    // 行——fold 只释放被替换者，这里用同一 arena 则释放合法）。
    var i: usize = 0;
    while (i < 6) : (i += 1) {
        const payload = try a.alloc(u8, if (i < 3) 2048 else 32);
        @memset(payload, 'r');
        const rb = try a.alloc(llm.ContentBlock, 1);
        rb[0] = .{ .tool_result = .{ .tool_use_id = "t", .content = payload } };
        try history.append(std.testing.allocator, .{ .role = .user, .content = rb, .timestamp = 0 });
    }
    try std.testing.expect(historyBytes(history.items) > 3 * 2048);

    const folded = foldStaleResults(history.items, a, a, null, 3, FOLD_MIN_BYTES);
    try std.testing.expectEqual(@as(usize, 3), folded);
    try std.testing.expectEqual(@as(usize, 8), history.items.len); // 消息数不变
    var markers: usize = 0;
    var kept: usize = 0;
    for (history.items[2..]) |m| for (m.content) |b| {
        if (b == .tool_result) {
            if (std.mem.indexOf(u8, b.tool_result.content, "已折叠") != null) markers += 1 else kept += 1;
        }
    };
    try std.testing.expectEqual(@as(usize, 3), markers);
    try std.testing.expectEqual(@as(usize, 3), kept);
    // 幂等：标记行低于 min_bytes，再次触发不再折。
    try std.testing.expectEqual(@as(usize, 0), foldStaleResults(history.items, a, a, null, 3, 256));
    // 结果数 ≤ keep 时零操作。
    var small: [2]llm.Message = undefined;
    small[0] = history.items[0];
    small[1] = history.items[1];
    try std.testing.expectEqual(@as(usize, 0), foldStaleResults(&small, a, a, null, 3, 256));
}

test "foldStaleResults keeps a head of each folded output and stays idempotent (2026-11-27)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var history: std.ArrayList(llm.Message) = .empty;
    defer history.deinit(std.testing.allocator);
    // 5 条 2 KiB 结果，各带可辨认的开头；保最近 3 条，前 2 条折。
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        const payload = try a.alloc(u8, 2048);
        @memset(payload, 'o');
        var pb: [32]u8 = undefined;
        const tag = try std.mem.print(&pb, "payload-{d}: ", .{i});
        @memcpy(payload[0..tag.len], tag);
        const rb = try a.alloc(llm.ContentBlock, 1);
        rb[0] = .{ .tool_result = .{ .tool_use_id = "t", .content = payload } };
        try history.append(std.testing.allocator, .{ .role = .user, .content = rb, .timestamp = 0 });
    }
    try std.testing.expectEqual(@as(usize, 2), foldStaleResults(history.items, a, a, null, 3, 256));
    // 折叠的两条：保留头部（标签可辨）+ 标记；不再是整条换成一行标记。
    for (history.items[0..2], 0..) |m, k| {
        const c = m.content[0].tool_result.content;
        var tb: [32]u8 = undefined;
        const tag = try std.mem.print(&tb, "payload-{d}: ", .{k});
        try std.testing.expect(std.mem.startsWith(u8, c, tag));
        try std.testing.expect(std.mem.indexOf(u8, c, "[已折叠：原 2048 B，保留前 256 B") != null);
        try std.testing.expect(c.len < 2048);
    }
    // 未折的三条原文不变。
    for (history.items[2..]) |m| {
        try std.testing.expectEqual(@as(usize, 2048), m.content[0].tool_result.content.len);
        try std.testing.expect(std.mem.indexOf(u8, m.content[0].tool_result.content, "已折叠") == null);
    }
    // 幂等：头 + 标记（约 330 B）≥ min_bytes，但已折叠过的不再折。
    try std.testing.expectEqual(@as(usize, 0), foldStaleResults(history.items, a, a, null, 3, 256));
}

/// Deny-list + the CENTRAL permission pipeline (T6.2), then execute.
/// 同上，但把 ToolResult 整份交出（含附带的图）——run() 把图作为 tool_result
/// 的兄弟块入史（2026-12-16，TODO P63）。
fn executeWhitelistedFull(cfg: SubagentConfig, tu: llm.provider.ToolUseBlock) !registry.ToolResult {
    const alloc = cfg.alloc;
    // 以下几种"没执行"的结果一律 is_error=true（2026-12-29，P65 #9 顺带）：
    // REPL 批次里的拒绝本来就是错误结果，子代理路径此前一律不标——模型（Claude
    // 线格式的 is_error、effort 的"工具结果有报错→升档"）看到的是一次成功。
    if (!toolAllowed(tu.name)) {
        return registry.ToolResult{ .output = try alloc.dupe(u8, "tool not available to subagents"), .is_error = true };
    }
    // 执行时复核派发的 `tools` 白名单（2026-12-15）：此前白名单只过滤了发给
    // 模型的工具声明——模型（或 fork 继承来的上下文）照样能报出一个名单外的
    // 工具名，这里不看名单就执行了。
    if (!toolVisible(tu.name, cfg.allowed_tools)) {
        return registry.ToolResult{ .output = try alloc.dupe(u8, "tool is not in this subagent's allowed tools (dispatch `tools` whitelist)"), .is_error = true };
    }
    const def = cfg.tools.findByName(tu.name) orelse {
        return registry.ToolResult{ .output = try alloc.dupe(u8, "unknown tool"), .is_error = true };
    };

    // The gate must be the CENTRAL pipeline (auth.checkToolPermission):
    // the registry's per-tool checkPermissions hook is registered by no
    // tool and defaults to .allow, so gating on it (v0.6.0) was a no-op —
    // Bash and every write tool ran unchecked. Default mode with EMPTY
    // rules gives exactly the headless semantics: read-only passes,
    // writes and protected paths fall through to ask — and ask is denied
    // here, because a headless worker must never block on a user.
    // M7 -p：perm_ctx 覆盖时走调用方上下文（oneshot 传用户 settings 的
    // 规则与模式）；ask 的降级语义不变——无人在场即拒绝。
    const fallback_ctx = registry.PermissionContext{
        .mode = .default,
        .allow_rules = &.{},
        .deny_rules = &.{},
        .ask_rules = &.{},
        .provider = cfg.provider,
        .allocator = alloc,
        .model_name = "",
    };
    const perm_ctx = cfg.perm_ctx orelse &fallback_ctx;
    const input = jsonFromToolUse(alloc, tu) catch return error.OutOfMemory;
    var decision = auth.checkToolPermission(def, input, perm_ctx);
    // auto 下的灰区（ask）在无头环境没有用户可问：有分类模型就问它（`ziv -p`
    // 的 auto 档），失败即拒（2026-12-14，TODO P60 B1）。交互会话里派出的子代理
    // 不会带着 auto 走到这里——dispatch 已按"用户是否批准"降成 default /
    // accept_edits。
    if (decision == .ask and perm_ctx.mode == .auto) decision = auth.classifyHeadless(def, input, perm_ctx);
    switch (decision) {
        .allow => {},
        .ask => |a| {
            // 只读派发（write:false，带权限上下文）与 `-p` 的区别要回给模型：
            // 前者是「子代理是只读的」，后者是「没有人可以答」。
            const why = if (perm_ctx.read_only or cfg.perm_ctx == null) "subagents are read-only" else "non-interactive";
            return registry.ToolResult{ .output = try alloc.print("permission denied ({s}): {s}", .{ why, a.message }), .is_error = true };
        },
        .deny => |d| return registry.ToolResult{ .output = try alloc.print("permission denied: {s}", .{d.message}), .is_error = true },
    }
    // M6 Hooks：与 REPL 同一条纪律（权限 → Pre → 执行 → Post）——钩子对
    // 子代理/oneshot 的工具调用同样生效（全局配置，回合边界换装）。
    if (hooks_mod.preToolUse(alloc, cfg.io, tu.name, input)) |block_msg| {
        // 阻断是失败结果（2026-12-29，P65 #9）：此前没标 is_error，子代理模型把
        // 钩子的拒绝理由当成一次成功的工具输出继续往下走。REPL 批次
        //（orchestration.zig）一直是 is_error=true，这里对齐。
        return registry.ToolResult{ .output = block_msg, .is_error = true };
    }
    const tr = try def.execute(alloc, input, cfg.io);
    hooks_mod.postToolUse(alloc, cfg.io, tu.name, input, tr.output);
    // 直接交出工具产出的所有权（约定：ToolResult.output 由调用方的分配器
    // 分配、归调用方释放——主循环也是这样把它放进历史再释放的）。此前先 dupe
    // 一份、原件从不释放：子代理读一个 2 MB 的文件就净漏 2 MB（审查发现）。
    return tr;
}

fn jsonFromToolUse(alloc: std.mem.Allocator, tu: llm.provider.ToolUseBlock) !std.json.Value {
    // The registry consumes std.json.Value objects; tool_use.input IS one.
    _ = alloc;
    return tu.input;
}

/// Cut `s` at a display/token budget, backing off to a UTF-8 boundary.
pub fn utf8TokenCut(s: []const u8, budget_tokens: u32) []const u8 {
    if (tokens_estimate(s) <= budget_tokens) return s;
    // estimateTokens ≈ ascii/4 + wide/2 — walk bytes, tracking the budget.
    var used: u32 = 0;
    var i: usize = 0;
    while (i < s.len) {
        const seq = std.unicode.utf8ByteSequenceLength(s[i]) catch return s[0..i];
        if (i + seq > s.len) return s[0..i];
        used += if (seq == 1) 1 else 2;
        if (used > budget_tokens) return s[0..i];
        i += seq;
    }
    return s;
}

fn tokens_estimate(s_: []const u8) u32 {
    var ascii: u32 = 0;
    var wide: u32 = 0;
    for (s_) |c| {
        if (c < 0x80) ascii += 1 else wide += 1;
    }
    return ascii / 4 + wide / 2;
}

test "utf8TokenCut respects budget and rune boundaries" {
    const short = "hello world";
    try std.testing.expectEqualStrings(short, utf8TokenCut(short, 500));
    var cjk_buf: [1200]u8 = undefined;
    var cw: usize = 0;
    while (cw + 6 <= cjk_buf.len) : (cw += 6) @memcpy(cjk_buf[cw..][0..6], "中文内容"[0..6]);
    const cjk = cjk_buf[0..cw];
    const cut = utf8TokenCut(cjk, 50);
    try std.testing.expect(cut.len < cjk.len);
    try std.testing.expect((cut.len % 3) == 0); // no mid-rune cut
}

test "session rules block: one line per rule, capped, multiline flattened (2026-12-11)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try a.dupe(working.Rule, &.{
        .{ .text = "以后注释一律写中文。", .at = 10 },
        .{ .text = "别动测试文件，\n只改实现。", .at = 20 },
    });
    const text = try renderSessionRules(a, rs);
    try std.testing.expect(std.mem.startsWith(u8, text, session_rules_head));
    try std.testing.expect(std.mem.indexOf(u8, text, "- 以后注释一律写中文。\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- 别动测试文件， …\n") != null); // 第二行不带，截断处有标记
    try std.testing.expect(std.mem.indexOf(u8, text, "只改实现") == null);

    // 超过上限只带前 SESSION_RULES_MAX 条。
    const many = try a.alloc(working.Rule, SESSION_RULES_MAX + 5);
    for (many, 0..) |*r, i| r.* = .{ .text = try a.print("规矩第 {d} 条", .{i}), .at = @intCast(i) };
    const big = try renderSessionRules(a, many);
    var lines: usize = 0;
    for (big) |c| {
        if (c == '-') lines += 1;
    }
    try std.testing.expectEqual(SESSION_RULES_MAX, lines);
}

test "toolAllowed whitelist (T6.2)" {
    try std.testing.expect(toolAllowed("TaskCreate")); // 2026-12-30 P67：不再硬禁，改 opt-in
    try std.testing.expect(toolAllowed("TaskGet"));
    try std.testing.expect(toolAllowed("TaskUpdate"));
    try std.testing.expect(!toolAllowed("BgTask"));
    // Registry CANONICAL name — the "AskUser" shorthand never matched
    // (exact eql) and let the real tool slip through (fixed 2026-11-10).
    try std.testing.expect(!toolAllowed("AskUserQuestion"));
    try std.testing.expect(toolAllowed("Grep"));
    try std.testing.expect(toolAllowed("FileRead"));
    try std.testing.expect(toolAllowed("Bash"));
    try std.testing.expect(!toolAllowed("agent")); // no recursive fan-out
}

test "toolVisible: dispatch whitelist narrows, never widens (M4)" {
    // null = 继承全量（仍走 deny 过滤）。
    try std.testing.expect(toolVisible("Grep", null));
    // P67（2026-12-30）：读 / 改共享任务表默认可见；TaskCreate 只在父代理显式列出时可见。
    try std.testing.expect(toolVisible("TaskList", null));
    try std.testing.expect(toolVisible("TaskGet", null));
    try std.testing.expect(toolVisible("TaskUpdate", null));
    try std.testing.expect(!toolVisible("TaskCreate", null));
    try std.testing.expect(toolVisible("TaskCreate", &[_][]const u8{ "TaskCreate", "TaskList" }));
    try std.testing.expect(!toolVisible("AskUserQuestion", null));
    // 白名单命中才可见。
    const only = [_][]const u8{ "FileRead", "Grep" };
    try std.testing.expect(toolVisible("Grep", &only));
    try std.testing.expect(toolVisible("FileRead", &only));
    try std.testing.expect(!toolVisible("Bash", &only));
    // deny 永远优先——白名单列了也看不见。
    const bad = [_][]const u8{ "AskUserQuestion", "agent" };
    try std.testing.expect(!toolVisible("AskUserQuestion", &bad));
    try std.testing.expect(!toolVisible("agent", &bad));
}

test "subagent permission gate runs the CENTRAL pipeline (T6.2 wiring fix)" {
    // v0.6.0 regression this pins: gating on registry checkPermissions —
    // a hook no tool registers, defaulting to .allow — let write tools and
    // Bash through unchecked. The subagent ctx is Default mode + EMPTY
    // rules through auth.checkToolPermission: writes must land on ask
    // (= denied for a headless worker), reads on allow.
    const ctx = registry.PermissionContext{
        .mode = .default,
        .allow_rules = &.{},
        .deny_rules = &.{},
        .ask_rules = &.{},
        .provider = null,
        .allocator = null,
        .model_name = "",
    };
    const d_write = auth.checkToolPermission(&registry.file_write_tool, .null, &ctx);
    try std.testing.expect(d_write == .ask); // → "subagents are read-only"
    const d_read = auth.checkToolPermission(&registry.file_read_tool, .null, &ctx);
    try std.testing.expect(d_read == .allow);
    // Bash with no parsable command is NOT read-only (bashIsReadOnly
    // returns false on null input) → ask → denied for a subagent.
    const d_bash = auth.checkToolPermission(&registry.bash_tool, .null, &ctx);
    try std.testing.expect(d_bash != .allow);
}

test "subagent: hook-blocked and denied tool calls come back as error results (2026-12-29)" {
    // P65 #9：此前钩子阻断 / 权限拒绝 / 名单外 / 未知工具都返回 is_error=false
    // 的"成功"结果——Claude 线格式的 is_error 与 effort 的"结果有报错→升档"
    // 都看不到。REPL 批次（orchestration.zig / repl.zig 的权限门）一直是
    // is_error=true。
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();
    var storage: @import("../tools/agent_dispatch.zig").ProviderStorage = .{
        .openai = @import("../llm/openai.zig").OpenAIProvider.init(alloc, io, .{
            .api_key = "test-key",
            .model = "mock-model",
            .base_url = "http://127.0.0.1:9/v1", // 这条路径不发请求
        }),
    };
    const cfg = SubagentConfig{
        .task = "t",
        .alloc = alloc,
        .io = io,
        .provider = storage.provider(),
        .tools = &reg,
        .allowed_tools = &.{ "Bash", "FileWrite" },
    };
    // ① PreToolUse exit 2 阻断一条本会放行的只读命令（echo）：结果必须是 error。
    hooks_mod.setConfig(.{ .pre = &.{.{ .matcher = "Bash", .command = "exit 2" }} });
    defer hooks_mod.setConfig(.{});
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "echo hi" });
        const r = try executeWhitelistedFull(cfg, .{ .id = "1", .name = "Bash", .input = .{ .object = obj } });
        defer alloc.free(r.output);
        try std.testing.expect(r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "blocked by PreToolUse") != null);
    }
    // ② 权限拒绝（写类，子代理无人可问）：error。
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "rm -rf ./build" });
        const r = try executeWhitelistedFull(cfg, .{ .id = "2", .name = "Bash", .input = .{ .object = obj } });
        defer alloc.free(r.output);
        try std.testing.expect(r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "permission denied") != null);
    }
    // ③ 名单外 / 未知工具：error。
    {
        const r = try executeWhitelistedFull(cfg, .{ .id = "3", .name = "WebSearch", .input = .null });
        defer alloc.free(r.output);
        try std.testing.expect(r.is_error);
    }
    {
        const r = try executeWhitelistedFull(cfg, .{ .id = "4", .name = "NoSuchTool", .input = .null });
        defer alloc.free(r.output);
        try std.testing.expect(r.is_error);
    }
    // ④ 对照：钩子放行（exit 0）时只读命令照常成功，is_error=false。
    hooks_mod.setConfig(.{ .pre = &.{.{ .matcher = "Bash", .command = "exit 0" }} });
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "echo hi" });
        const r = try executeWhitelistedFull(cfg, .{ .id = "5", .name = "Bash", .input = .{ .object = obj } });
        defer alloc.free(r.output);
        try std.testing.expect(!r.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.output, "hi") != null);
    }
}
