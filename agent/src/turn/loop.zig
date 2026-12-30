//! 回合循环（2026-12-30 P65 Phase C3 从 repl.run() 搬出，纯移动：逻辑一字未改）。
//! 一次 runTurn = 用户一条消息触发的完整回合：每轮先跑压力梯子，再请求模型、
//! 处置失败（分流在 error_recovery.classifyFailure）、处理思考预算、执行工具批次
//! （权限门 → 快照 → 并行/串行 → finishToolCall）、轮间命令与回合中排队的消息注入，
//! 直到模型不再调工具、回合上限、Esc 或致命错误。会话级状态经 TurnCtx 的指针
//! 读写；回合级计数是本函数的局部变量，随 TurnSummary 交回给调用方做收尾显示。
const std = @import("std");
const llm = @import("../llm/mod.zig");
const effort_mod = @import("../llm/effort.zig");
const openai_mod = @import("../llm/openai.zig");
const stream_mod = @import("stream.zig");
const turn_history = @import("history.zig");
const turn_pressure = @import("pressure.zig");
const turn_tools = @import("tools.zig");
const turn_ask = @import("ask.zig");
const turn_overlay = @import("overlay.zig");
const turn_wait = @import("wait.zig");
const tk = @import("takeback.zig");
const error_recovery = @import("error_recovery.zig");
const decision_trace = @import("../runtime/decision_trace.zig");
const memory_ops = @import("../session/memory_ops.zig");
const memory_mod = @import("../memory/mod.zig");
const session_store = @import("../session/session_store.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher;
const hooks_mod = @import("../hooks/hooks.zig");
const orchestration_mod = @import("../tools/orchestration.zig");
const registry = @import("../tools/registry.zig");
const runtime_registry = @import("../tools/runtime_registry.zig");
const denial_tracker = @import("../tools/denial_tracker.zig");
const op_log = @import("../checkpoint/op_log.zig");
const file_history = @import("../checkpoint/file_history.zig");
const task_mod = @import("../task/mod.zig");
const task_store = @import("../tools/task_store.zig");
const agent_dispatch = @import("../tools/agent_dispatch.zig");
const image_prep = @import("../util/image_prep.zig");
const attachment = @import("../task/attachment.zig");
const turn_clock = @import("../util/turn_clock.zig");
const format_mod = @import("../util/format.zig");
const cancel_mod = @import("../util/cancel.zig");
const llm_watchdog = @import("../util/llm_watchdog.zig");
const termio = @import("../util/termio.zig");
const lineinput = @import("../util/lineinput.zig");
const util_time = @import("../util/time.zig");
const logger = @import("../util/log.zig");

const allocator = std.heap.smp_allocator;

/// Agent loop cap lives in settings.agent_loop_limit (default 50, clamp 1..200).
pub const MAX_CONTEXT_TOKENS: u32 = 128_000;
/// Code-change diff preview: cap one edit's block read so a big rewrite can't
/// flood memory (see renderCodeDiff in turn/tools.zig).
const DIFF_READ_CAP: usize = 1024 * 1024;

/// 轮间 / 即时命令的执行口：ReplCtx 属于 commands 层，turn 不认识它——调用方
/// （repl）把 ctx 当不透明指针 + 一个 trampoline 传进来。
pub const MidturnCmds = *const fn (ctx: *anyopaque, w: *std.Io.Writer, gap: bool) void;

/// 会话级状态（全部由 repl.run 持有，这里只借）。
pub const TurnCtx = struct {
    io: std.Io,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    ow: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    history: *std.ArrayList(llm.Message),
    switcher: *ModelSwitcher,
    current_mode: *registry.PermissionMode,
    log: *op_log.OperationLog,
    fhist: *file_history.FileHistoryState,
    sess_store: ?*session_store.SessionStore,
    mem_sys: ?*memory_mod.MemorySystem,
    evbus: *task_mod.EventBus,
    reg: *runtime_registry.RuntimeRegistry,
    cron: ?*task_mod.CronScheduler,
    /// 本回合的用户输入（op_log 记 LLMResponse 用）与 Esc 撤回的预填来源。
    input: []const u8,
    last_sent: ?[]const u8,
    overlay_text: ?[]const u8,
    token_calib: *f64,
    facts_block: *?[]u8,
    live_trace: *?decision_trace.DecisionTrace,
    effort_notice_shown: *bool,
    denial_state: *denial_tracker.DenialTracker,
    total_input_tokens: *u64,
    total_output_tokens: *u64,
    total_cached_tokens: *u64,
    ttft_sum_ms: *u64,
    ttft_samples: *u32,
    ttft_last_ms: *i64,
    total_reasoning_tokens: *u64,
    window_tools: *u32,
    window_errors: *u32,
    live_llm_calls: *std.atomic.Value(u32),
    live_llm_429s: *std.atomic.Value(u32),
    live_llm_neterrs: *std.atomic.Value(u32),
    live_est_tokens: *std.atomic.Value(u32),
    midturn_ctx: *anyopaque,
    midturn_cmds: MidturnCmds,
};

/// 回合级计数，交给调用方做收尾显示（冻结行 / ziv.log / trace）。
pub const TurnSummary = struct {
    iterations: usize,
    max_iters: usize,
    t0: i64,
    in_tokens: u64,
    out_tokens: u64,
    reasoning_tokens: u64,
    llm_calls: u32,
    llm_ms: i64,
    tool_calls: u32,
    tool_ms: i64,
};

pub fn runTurn(c: TurnCtx) !TurnSummary {
    var token_calib = c.token_calib.*;
    defer c.token_calib.* = token_calib;
    // est_ctx：梯子每轮第一件事就重估；初值只为第一次读之前有定义。
    var est_ctx: u32 = turn_history.estimateHistoryTokens(c.history.items);

    // Agent loop
    var agent_iterations: usize = 0;
    // TTFT auto-retries left this turn: a gateway that accepted the
    // request but sent no first byte gets killed at the TTFT deadline
    // (provider-side) and transparently retried — "发了消息模型一直
    // 没响应" self-heals instead of idling on the 180s watchdog.
    var ttft_retries: u8 = 0;
    // P4 auto-fix ladder budget: transient-error backoff retries this
    // turn (429 / network class; TTFT has its own counter above).
    var auto_fix_retries: u8 = 0;
    // P2.5 提炼优先梯子预算：每回合最多 2 次 LLM 深压，防压缩→膨胀
    // →再压缩循环烧钱；预算尽或 LLM 不可用 → φ 截断兜底。
    var deep_compacts: u8 = 0;
    // T4.1 摘要熔断：回合开始衰减 cooldown（连败 3 次熔断后按
    // 1→2→4→8 回合退避，期间梯子直落 φ，退尽后半开重试一次）。
    turn_history.summaryBreakerTurnTick();
    var result_blocks = std.ArrayList(llm.ContentBlock).empty;
    defer result_blocks.deinit(allocator);
    // One emergency compaction per turn on ContextOverflow — a second
    // overflow after compacting falls through to the manual hint.
    var overflow_compacted = false;
    // ① Turn summary: tokens accumulate across the turn's generations
    // and surface ONCE — in the status row the region FREEZES at turn
    // end — instead of a stat line after every generation.
    const turn_t0 = util_time.nowMillis();
    var turn_in: u64 = 0;
    var turn_out: u64 = 0;
    // ① Turn timing — same clock (util_time.nowMillis) and same
    // boundaries everywhere downstream: LLM = per generation
    // (llm_t0 → accepted response), tools = per batch (batch_t0 →
    // all results collected), turn = turn_t0 → teardown. Surfaced in
    // the frozen turn-end status row + ziv.log + .ziv/traces/*.jsonl.
    var turn_llm_ms: i64 = 0;
    var turn_llm_calls: u32 = 0;
    var turn_tool_ms: i64 = 0;
    var turn_tool_calls: u32 = 0;
    // 推理强度（2026-12-06，llm/effort.zig）：每回合读一次设置（提示符间
    // 可被 /effort 或外部改 settings.json 更新）。本轮用什么强度、要不要
    // 带思考提醒，都在每次请求前现算（effortForRequest / tailNote 只看
    // 即将发出的历史）——回合循环里不再保存任何策略状态。
    const effort_setting = effort_mod.parseSetting(c.switcher.settings.reasoning_effort) orelse .max;
    // 回合累计思考 token：只用于显示（冻结行）和预算重发时提醒里的数字。
    var turn_reasoning_tokens: u64 = 0;

    // The live region (status row + prompt-identical input row) now
    // spans the WHOLE turn: begun once here, ended once after the
    // loop. Generations and tool rounds only swap the STATUS text —
    // the input row never disappears mid-turn (the old per-phase
    // begin/end flickered the bottom two rows on every iteration).
    // Transcript prints inside the loop go through `c.ow` (region-aware);
    // only the region lifecycle calls below keep `c.w`.
    turn_clock.turnStart(turn_t0);
    lineinput.regionBegin(c.w, "⏳ 本轮 0.0s · 累计 0.0s · Esc 中断 · Enter 排队");
    // 压后回执（每回合一次）：压缩确实发生过之后打一行"已压缩至 X% —
    // 继续本回合"。压前的预警是提示符百分比标红（CONTEXT_WARN_PCT）——
    // 旧的 ≥80% 转录提示行（v0.7.7）已不在。
    var ctx_warned = false;

    // Per-turn read (hot-reloadable): settings.json agent_loop_limit,
    // clamped at parse. The hard 50 cut mid-investigation on a
    // debugging marathon (53 tools / 29 min) motivated the knob +
    // the 「继续」 prefill below.
    const max_agent_iters: usize = @max(1, c.switcher.settings.agent_loop_limit);

    while (agent_iterations < max_agent_iters) : (agent_iterations += 1) {
        // 上下文压力梯子（turn/pressure.zig，2026-12-30 Phase B4 搬出；每轮迭代重估）：
        // ≤75% 不动 → LLM 深压 → 收窄再压 → φ 截断兜底 → 仍 >92% 断点。
        {
            const out = try turn_pressure.runPressureLadder(.{
                .history = c.history,
                .switcher = c.switcher,
                .log = c.log,
                .alloc = allocator,
                .ow = c.ow,
                .w = c.w,
                .file_writer = c.file_writer,
                .total_input_tokens = c.total_input_tokens,
                .total_output_tokens = c.total_output_tokens,
                .facts_block = c.facts_block,
                .token_calib = token_calib,
                .deep_compacts = &deep_compacts,
                .ctx_warned = &ctx_warned,
                .live_trace = if (c.live_trace.*) |*t| t else null,
            });
            est_ctx = out.est_ctx;
            if (out.abort_turn) break;
        }

        // Get provider
        const prov = c.switcher.getProvider() catch |err| {
            lineinput.regionEnd(c.w);
            if (err == error.MissingApiKey) {
                try std.Io.Writer.print(c.ow, "  [No API key for {s} — use /config to set it]\n\n", .{c.switcher.backendLabel()});
            } else {
                try std.Io.Writer.print(c.ow, "  [Provider error: {}]\n\n", .{err});
            }
            try std.Io.File.Writer.flush(c.file_writer);
            break;
        };

        // Call LLM with full history
        if (c.live_trace.*) |*t| {
            var ctx_buf: [96]u8 = undefined;
            const out_desc = std.mem.print(&ctx_buf, "history={d} ctx~{d}t", .{ c.history.items.len, est_ctx }) catch "history";
            decision_trace.addTraceStep(t, .context_assembly, if (est_ctx < MAX_CONTEXT_TOKENS) 0.9 else 0.5, "messages + memory block", out_desc, "compaction-checked assembly", 0, allocator) catch {};
        }
        // Pre-call log demoted to debug: the user-facing summary line after
        // the call carries model/history/tokens — printing both cluttered
        // the REPL with a duplicate [INF] line per turn.
        logger.debug("LLM call: model={s} history_len={d} max_tokens={d}", .{
            c.switcher.modelName(), c.history.items.len, c.switcher.settings.max_tokens,
        });
        // Stream the response: text deltas print live as they arrive.
        const llm_t0 = util_time.nowMillis();
        var had_thinking = false;
        // 强度与思考提醒都只看"即将发出的请求"（llm/effort.zig）：
        //   · 强度：规划轮 / plan 模式 / 待发给模型的工具结果里有报错 → high，
        //     其余续轮 low；固定档逐字照办（null = 不发参数）。
        //   · 提醒：上一轮想过头（且不是写文件的那一轮），或累计每满一步。
        //     它是这一次请求的一次性尾注——请求失败重发时，同一个请求
        //     重新得到同一条提醒，不存在"装填后丢失"。
        const view = effort_mod.RequestView{ .msgs = c.history.items, .plan_mode = c.current_mode.* == .plan };
        const round_effort = effort_mod.effortForRequest(effort_setting, view);
        const note = effort_mod.tailNote(effort_setting, view);
        // 这次请求实际带出去的提醒（预算重发时会换成另一条）：产生回应
        // 时记到助手消息上，护栏的累计计数由此得出。
        var sent_note: ?effort_mod.TailNote = note;
        if (note) |n| {
            var ntb: [16]u8 = undefined;
            std.Io.Writer.print(c.ow, "\x1b[2m  [思考护栏 · 上一轮 {s} tok —— 本次请求已带提醒：少想多做]\x1b[0m\n", .{format_mod.writeCompactTokens(&ntb, n.round_tokens)}) catch {};
        }
        // 思考护栏 · 流式截断：auto 档的普通续轮，本轮思考超过预算就
        // 中止、原样重发并带提醒（一次）。预算与文案同样是请求的函数。
        var guard_cut = false;
        var cut_buf: [effort_mod.NUDGE_MAX_BYTES]u8 = undefined;
        const cut = effort_mod.roundBudget(effort_setting, view);
        const guard: ?stream_mod.Guard = if (cut) |cut_c|
            .{ .budget_tokens = cut_c.budget_tokens, .note = effort_mod.writeCutNote(&cut_buf, cut_c) }
        else
            null;
        // F1: ephemeral code-context tail — request-only, freed with the
        // iteration（拼装见 turn_overlay.buildIterTail：代码上下文/相关记忆 + 会话
        // 笔记 + 思考提醒）。
        const iter_tail: ?[]u8 = try turn_overlay.buildIterTail(allocator, c.overlay_text, note);
        defer if (iter_tail) |t| allocator.free(t);
        const tail_for_request: ?[]const u8 = iter_tail orelse c.overlay_text;
        const ctx_overlay: ?[]llm.Message = try turn_overlay.codeContextOverlay(allocator, c.history.items, tail_for_request, turn_t0);
        defer if (ctx_overlay) |ov| turn_overlay.freeCodeContextOverlay(allocator, ov);
        const req_msgs: []const llm.Message = ctx_overlay orelse c.history.items;
        const first_resp = stream_mod.streamComplete(prov, c.cron, req_msgs, .{
            .max_tokens = c.switcher.settings.max_tokens,
            .temperature = 0.7,
            .reasoning_effort = round_effort,
            // Declare the tools so the model can actually call them.
            .tools = c.reg.toolSpecs(),
            // Interactive stream: the UI loop's cancel flag (P2) —
            // Esc/Ctrl-C fails the pump's idle wait cross-thread.
            .cancel_flag = null, // set by streamComplete's StreamJob
        }, c.r, c.w, c.ow, c.file_writer, allocator, &had_thinking, guard, &guard_cut) catch |err| {
            // Every failed attempt enters the live trace — TTFT
            // timeouts, gateway errors, the backoff retries between
            // them (2026-11-07: a session lost 17.7 s to a dead gateway
            // and /trace showed three empty steps). Esc is user intent,
            // not a failure: left out so /diagnose's weak-step scan
            // does not blame the model for a cancel.
            if (err != error.EscCancelled) {
                if (c.live_trace.*) |*t| {
                    var eb: [64]u8 = undefined;
                    const why = std.mem.print(&eb, "error: {s}", .{@errorName(err)}) catch "error";
                    decision_trace.addTraceStep(t, .llm_generation, 0.0, "history + system prompt", "error", why, @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
                }
            }
            // The region stays up through streamComplete's error
            // returns — turn-ENDING paths drop it before printing,
            // turn-CONTINUING paths print above it.
            if (err == error.FirstByteTimeout) {
                // 监控的网络规则（2026-12-11 审查补）：无首字节响应就是一次超时——
                // 每次都计（含将重试的那两次），它走自己的梯子、到不了下面 fatal 的计数。
                _ = c.live_llm_neterrs.fetchAdd(1, .monotonic);
            }
            // 处置分流在 turn/error_recovery.classifyFailure（2026-12-30 Phase B5 搬出，
            // 判定顺序与此前内联代码逐项一致）；这里只剩 UI：等待 / 撤回 / 红标签。
            const action = error_recovery.classifyFailure(err, llm.provider.lastErrorDetail(), .{
                .ttft_retries = ttft_retries,
                .auto_fix_retries = auto_fix_retries,
                .auto_fix = c.switcher.settings.auto_fix,
                .overflow_compacted = overflow_compacted,
                .images_rejected = tk.images_rejected,
                .has_images = tk.historyHasImages(c.history),
            });
            // 日志轨迹：Esc（用户意图）与首字节超时的前两次重试之外，每次失败都记一行
            // ——包括随后被自动恢复的 429 / 溢出压缩 / 去图重发。搬出前这一行就在那
            // 三道判定之前；Phase B 曾把它收进 fatal 分支，自动恢复的失败在 ziv.log 里
            // 不留痕（2026-12-30 闭环审查发现，pty S38 / S88 / S90 锁定）。
            if (action != .esc_takeback and action != .retry_ttft) logger.err("LLM call failed: {}", .{err});
            switch (action) {
                .esc_takeback => {
                    // Esc: abort this exchange and pull the input back into
                    // the editor — restore AND rewind in one step (CC
                    // v2.1.73 parity): the unanswered user message also
                    // leaves the conversation, so resubmitting never
                    // duplicates it.
                    try tk.takebackOnInterrupt(c.ow, c.w, c.file_writer, c.evbus, c.last_sent, false);
                    break;
                },
                .retry_ttft => |backoff_s| {
                    // Gateway accepted the request but produced nothing
                    // within the (body-scaled) TTFT budget. Nothing was
                    // shown or stored yet, so a retry is invisible-safe:
                    // re-run this generation from the same c.history.
                    // 2026-11-07: back off between TTFT retries (1s/2s)
                    // — an instant retry hammers a gateway that is
                    // already struggling, and each re-send re-bills the
                    // full input. 2026-12-09: 裸 sleepMs 换可中断等待
                    // ——Esc 也能撤回（与自动重试梯子同路径）。
                    ttft_retries += 1;
                    std.Io.Writer.print(c.ow, "\x1b[2m  [网关 {d}s 无响应 — 退避 {d}s 后自动重试 {d}/2…]\x1b[0m\n", .{ @divTrunc(llm_watchdog.currentTtftMs(), 1000), backoff_s, ttft_retries }) catch {};
                    try std.Io.File.Writer.flush(c.file_writer);
                    var tb_: [64]u8 = undefined;
                    const ttft_label = std.mem.print(&tb_, "网关无响应，退避后重试 {d}/2", .{ttft_retries}) catch "网关无响应，退避重试";
                    if (turn_wait.waitInterruptible(@as(u32, backoff_s) * 1000, ttft_label, c.r, c.w, c.file_writer)) {
                        try tk.takebackOnInterrupt(c.ow, c.w, c.file_writer, c.evbus, c.last_sent, true);
                        break;
                    }
                    continue;
                },
                .compact_overflow => {
                    // Context overflow: compact once and retry instead of
                    // stranding the session — every retry would otherwise send
                    // the same oversized history and fail identically.
                    overflow_compacted = true;
                    // PreCompact 钩子（2026-12-12，P49 E19）：这是四条压缩路径里
                    // 不经 compactHistoryKeep 的两条之一——此前只有摘要式压缩
                    // 触发它，这里的 φ 截断 + 瘦身和 /compact phi 都不触发。
                    hooks_mod.preCompactHook(allocator, c.io);
                    turn_history.applyFactsUpdate(c.history, c.facts_block, allocator, turn_history.compactHistoryImpl(c.history, allocator, c.facts_block.*));
                    // P2: a history of FEW messages with FAT tool results
                    // has nothing for φ to cut — the retry would send the
                    // same oversized payload and fail identically. Tier-3
                    // slimming is the only lever that bites there.
                    const ov_slim = turn_history.slimToolResults(c.history.items, allocator);
                    c.log.bumpEpoch();
                    if (ov_slim.slimmed > 0) {
                        std.Io.Writer.print(c.ow, "  [Context overflow — history auto-compacted, {d} tool outputs slimmed, retrying]\n", .{ov_slim.slimmed}) catch {};
                    } else {
                        std.Io.Writer.print(c.ow, "  [Context overflow — history auto-compacted, retrying]\n", .{}) catch {};
                    }
                    try std.Io.File.Writer.flush(c.file_writer);
                    continue;
                },
                .retry_backoff => |rb| {
                    // P4 auto-fix ladder (unified): transient errors back off
                    // and retry on their own before anything user-facing.
                    auto_fix_retries += 1;
                    if (err == error.RateLimit) {
                        _ = c.live_llm_429s.fetchAdd(1, .monotonic);
                    } else {
                        _ = c.live_llm_neterrs.fetchAdd(1, .monotonic); // 监控的网络规则（超时 / 连接被拒 / 被重置）
                    }
                    std.Io.Writer.print(c.ow, "\x1b[2m  [{s} — 退避 {d}s 后自动重试 {d}/{d}…]\x1b[0m\n", .{ rb.plan.reason, rb.plan.ms / 1000, auto_fix_retries, rb.max_retries }) catch {};
                    try std.Io.File.Writer.flush(c.file_writer);
                    var wb: [96]u8 = undefined;
                    const wait_label = std.mem.print(&wb, "{s} · 重试 {d}/{d}", .{ rb.plan.reason, auto_fix_retries, rb.max_retries }) catch rb.plan.reason;
                    if (turn_wait.waitInterruptible(rb.plan.ms, wait_label, c.r, c.w, c.file_writer)) {
                        // Esc during the wait: same restore+rewind path as a
                        // generation-phase cancel.
                        try tk.takebackOnInterrupt(c.ow, c.w, c.file_writer, c.evbus, c.last_sent, true);
                        break;
                    }
                    continue;
                },
                .strip_images => {
                    // 带图的请求被网关 400（2026-12-16，TODO P63）：模型 / 网关不收图——去掉历史里
                    // 的图（留一行说明），记住"这个会话不收图"，同一回合重发一次。
                    tk.images_rejected = true;
                    const stripped = tk.stripImagesFromHistory(allocator, c.history);
                    std.Io.Writer.print(c.ow, "  \x1b[2m[网关拒绝了带图的请求（400）——已去掉 {d} 张图按纯文字重发；本会话不再附图，换多模态模型后新会话生效]\x1b[0m\n", .{stripped}) catch {};
                    try std.Io.File.Writer.flush(c.file_writer);
                    continue;
                },
                .fatal => {
                    lineinput.regionEnd(c.w);
                    if (err == error.FirstByteTimeout) {
                        // 2026-11-07: three dead first-bytes = sustained outage,
                        // not a blip — fall into the shared error path below
                        // (one red label; the next move — retry, /model, Esc
                        // takeback — belongs to the user, CC-parity 2026-11-13).
                        try std.Io.Writer.print(c.ow, "\x1b[2m  [网关连续 3 次无首字节响应]\x1b[0m\n", .{});
                        try std.Io.File.Writer.flush(c.file_writer);
                    }
                    if (err == error.RateLimit) {
                        _ = c.live_llm_429s.fetchAdd(1, .monotonic); // monitor: real-429 evidence
                    } else if (err == error.NetworkTimeout or err == error.ConnectionRefused or err == error.ConnectionResetByPeer) {
                        _ = c.live_llm_neterrs.fetchAdd(1, .monotonic);
                    }
                    // CC-parity error surface (2026-11-13, user call): retries
                    // ran (auto ladder above); what remains is ONE red label +
                    // the gateway's reason + the log pointer. The interactive
                    // recovery menu and the「继续」prefill are GONE — Claude
                    // Code ends the turn with a plain error label, keeps the
                    // message in the conversation, and leaves the next move to
                    // the user (Esc retract / ↑ rewind-on-recall, both armed
                    // via rewind_pending below).
                    lineinput.rewind_pending = true;
                    // 2026-11-20：带上当前模型名——/model 切到无效名（plan/
                    // --help 类事故）后请求全 404，用户感知"模型不响应"却
                    // 无从归因；名字就在错误行里，一眼挂钩。
                    try std.Io.Writer.print(c.ow, "  \x1b[31m[API Error: {s} — 当前模型: {s} ({s})]\x1b[0m\n", .{ @errorName(err), c.switcher.modelName(), c.switcher.backendLabel() });
                    if (err == error.ContextOverflow) {
                        try std.Io.Writer.print(c.ow, "  [Still too long after compaction — try /compact phi or /clear]\n", .{});
                    }
                    // The gateway's own reason, surfaced through the provider's
                    // structured error-detail channel (no more "see the [ERR]
                    // log line above" — the reason belongs IN the interface).
                    if (llm.provider.lastErrorDetail().len > 0) {
                        var db: [520]u8 = undefined;
                        const dline = std.mem.print(&db, "  \x1b[2m[网关返回: {s}]\x1b[0m\n", .{llm.provider.lastErrorDetail()}) catch "";
                        try std.Io.Writer.writeAll(c.ow, dline);
                    }
                    // Point at the persistent trail — the TUI mutes stderr, so
                    // without this hint a session's diagnostics are invisible.
                    if (logger.logFilePath().len > 0) {
                        var lb: [300]u8 = undefined;
                        const lline = std.mem.print(&lb, "  \x1b[2m[详细日志: {s}，上一会话在同目录 ziv.log.prev]\x1b[0m\n", .{logger.logFilePath()}) catch "";
                        try std.Io.Writer.writeAll(c.ow, lline);
                    }
                    try std.Io.Writer.writeAll(c.ow, "\n");
                    try std.Io.File.Writer.flush(c.file_writer);
                    break;
                },
            }
        };

        if (guard_cut) {
            // 被中止的那次没有 usage 上报（流被掐断）：按预算计入，实际
            // 只多不少。重发产出的回应标成"带提醒产出"（护栏的累计计数
            // 由此得出），这一次计入两次 LLM 调用。
            if (cut) |cut_c| {
                sent_note = .{ .kind = cut_c.kind, .round_tokens = cut_c.budget_tokens, .turn_tokens = turn_reasoning_tokens + cut_c.budget_tokens };
                turn_reasoning_tokens += cut_c.budget_tokens;
                c.total_reasoning_tokens.* += cut_c.budget_tokens;
                turn_out += cut_c.budget_tokens;
                c.total_output_tokens.* += cut_c.budget_tokens;
            }
        }
        // 网关不认 reasoning_effort：openai 后端已去参重试成功——整个会话
        // 提示一次（/effort 菜单里同样会标注"当前模型不支持"）。标志是
        // 会话级的：按回合存的话，之后每个回合的首轮都会再打一遍"已自动
        // 去掉该参数重发"，而那个回合根本没有重发。
        if (round_effort != null and !c.effort_notice_shown.* and openai_mod.effortRejected()) {
            c.effort_notice_shown.* = true;
            std.Io.Writer.print(c.ow, "\x1b[2m  [当前网关不支持 reasoning_effort —— 已自动去掉该参数重发，本会话按模型默认强度]\x1b[0m\n", .{}) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
        }
        // 工具调用参数是完整但非严格 JSON（2026-12-20）：与截断不同，
        // 这不是预算问题——升档/加倍重发只会复现同样的坏 JSON。已
        // 整份作废不执行；如实提示，重发由用户决定。
        if (first_resp.malformed_calls > 0) {
            std.Io.Writer.print(c.ow, "\x1b[33m  [{d} 个工具调用的参数不是合法 JSON（非截断——输出未到上限），未执行；重发通常复现同样结果]\x1b[0m\n", .{first_resp.malformed_calls}) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
        }

        // Reasoning-budget escalation: a thinking model can spend the
        // ENTIRE output cap on reasoning_content — zero visible text,
        // out == max_tokens. Resending at the same cap reproduces the
        // failure (the old "[…如非预期可重发]" advice was a trap), so
        // escalate the budget level by level instead.
        //
        // 2026-12-11（分诊 2026-12-09/10 的五次「三分钟只回一个词」）：
        //   · 判定从「0 个内容块」放宽到 reasoningAteBudget——正文只剩
        //     几个 token 同样是预算被思考吃光（那五次都是 16,382 思考 +
        //     2 个 token 的「状态」「IS」），此前被当成正常回答收下；
        //   · 重试分两步。auto 档先**降 low、预算不变**重发一次：上一批
        //     实测思考型模型在 low 下提取类任务思考为 0，加预算只是让
        //     失控的思考多跑一倍时间（16K 要三分多钟）。固定档不动档位
        //     （用户显式选的），照旧一级级加预算；降档重试也不加预算。
        var response = first_resp;
        var eff_cap = c.switcher.settings.max_tokens;
        var ate = llm.provider.reasoningAteBudget(response, eff_cap);
        const recovery_effort: ?llm.provider.ReasoningEffort = if (effort_setting == .auto) .low else null;
        var budget_retries: u32 = 0; // 这一轮因为预算被吃光多发的请求（收尾行的 LLM 次数要算上）
        var recovered_at_low = false; // 最终回答来自"关掉思考"的那次重发
        var retry_failed = false; // 重发本身没成（传输错误）——手里还是重试前的那份
        if (ate and (recovery_effort != null or eff_cap < stream_mod.MAX_OUTPUT_BUDGET)) {
            var esc_after_retry = false;
            var first_try = true;
            while (true) {
                const prev_cap = eff_cap;
                const same_cap = first_try and recovery_effort != null;
                if (!same_cap) {
                    if (eff_cap >= stream_mod.MAX_OUTPUT_BUDGET) break;
                    eff_cap = @min(eff_cap * 2, stream_mod.MAX_OUTPUT_BUDGET);
                }
                first_try = false;
                const retry_effort = recovery_effort orelse round_effort;
                logger.info("budget escalation: out={d} (reasoning {d}) == cap {d} with no usable output, retrying at max_tokens={d} effort={s}", .{
                    response.usage.output_tokens, response.usage.reasoning_tokens, prev_cap, eff_cap, if (retry_effort) |e| e.name() else "default",
                });
                // 预算被思考吃光 = 想得过头的极端形态：auto 档重发时带上
                // 提醒（同一份消息，只多一条尾注）。被丢弃的那次尝试不在
                // 历史里——它的思考量、含它在内的回合累计由这里传进去。
                var retry_tail: ?[]u8 = null;
                defer if (retry_tail) |t| allocator.free(t);
                var retry_overlay: ?[]llm.Message = null;
                defer if (retry_overlay) |ov| turn_overlay.freeCodeContextOverlay(allocator, ov);
                var retry_msgs: []const llm.Message = req_msgs;
                // 重发失败时手里还是重试前那一份——它是上一个 sent_note 那次
                // 请求产出的，标注要跟着还原（2026-12-11 审查）。
                const sent_before_retry = sent_note;
                if (effort_mod.escalationNote(effort_setting, view, response.usage.reasoning_tokens, turn_reasoning_tokens + response.usage.reasoning_tokens)) |esc| {
                    sent_note = esc;
                    retry_tail = try turn_overlay.buildIterTail(allocator, c.overlay_text, esc);
                    retry_overlay = try turn_overlay.codeContextOverlay(allocator, c.history.items, retry_tail orelse c.overlay_text, turn_t0);
                    retry_msgs = retry_overlay orelse c.history.items;
                }
                if (same_cap) {
                    if (response.truncated_calls > 0) {
                        // 工具调用的参数被上限截断（2026-12-15）：不是"没有正文"，
                        // 是调用没发完——如实说。
                        std.Io.Writer.print(c.ow, "\x1b[2m  [{d} 个工具调用的参数被输出上限截断（输出 {d} tok 用满了上限 {d}），未执行 — 降为 low 以同一预算重试…]\x1b[0m\n", .{
                            response.truncated_calls, response.usage.output_tokens, prev_cap,
                        }) catch {};
                    } else if (response.usage.reasoning_tokens > 0) {
                        // 网关不报思考量时别写"思考 0 tok"（2026-12-11 审查）。
                        std.Io.Writer.print(c.ow, "\x1b[2m  [思考耗尽输出预算（思考 {d} tok，上限 {d}，正文只剩几个 token）— 降为 low 以同一预算重试…]\x1b[0m\n", .{
                            response.usage.reasoning_tokens, prev_cap,
                        }) catch {};
                    } else {
                        std.Io.Writer.print(c.ow, "\x1b[2m  [思考耗尽输出预算（输出 {d} tok 用满了上限 {d}，没有可用正文）— 降为 low 以同一预算重试…]\x1b[0m\n", .{
                            response.usage.output_tokens, prev_cap,
                        }) catch {};
                    }
                } else if (response.truncated_calls > 0) {
                    std.Io.Writer.print(c.ow, "\x1b[2m  [{d} 个工具调用的参数被输出上限截断（输出 {d} tok = 上限 {d}），未执行 — 以 {d} tokens 预算重试…]\x1b[0m\n", .{
                        response.truncated_calls, response.usage.output_tokens, prev_cap, eff_cap,
                    }) catch {};
                } else {
                    std.Io.Writer.print(c.ow, "\x1b[2m  [思考耗尽输出预算（输出 {d} tok = 上限 {d}，没有可用正文）— 以 {d} tokens 预算重试…]\x1b[0m\n", .{
                        response.usage.output_tokens, prev_cap, eff_cap,
                    }) catch {};
                }
                try std.Io.File.Writer.flush(c.file_writer);
                c.evbus.emit(.budget_burned); // 会话信号：这次请求的输出预算被思考吃光、正在重发
                // 被丢弃的那次是真花了钱的：先记账再重发——重发被打断（Esc）
                // 时这笔账此前会漏掉（2026-12-11 审查）。
                c.total_input_tokens.* += response.usage.input_tokens;
                c.total_output_tokens.* += response.usage.output_tokens;
                c.total_cached_tokens.* += response.usage.cached_tokens;
                turn_reasoning_tokens += response.usage.reasoning_tokens;
                c.total_reasoning_tokens.* += response.usage.reasoning_tokens;
                turn_in += response.usage.input_tokens;
                turn_out += response.usage.output_tokens;
                budget_retries += 1;
                const next = stream_mod.streamComplete(prov, c.cron, retry_msgs, .{
                    .max_tokens = eff_cap,
                    .temperature = 0.7,
                    .reasoning_effort = retry_effort,
                    .tools = c.reg.toolSpecs(),
                    .cancel_flag = null,
                }, c.r, c.w, c.ow, c.file_writer, allocator, &had_thinking, null, null) catch |err2| {
                    if (err2 == error.EscCancelled) {
                        esc_after_retry = true; // the Esc recall below owns the messaging
                    } else {
                        retry_failed = true;
                        // 手里还是重试前那一份，它的用量上面已经记过账了：清零，
                        // 否则下面的通用记账会再记一遍（第二轮审查发现）。
                        response.usage = std.mem.zeroes(llm.provider.Usage);
                        response.ttft_ms = -1;
                        sent_note = sent_before_retry;
                        // 监控的网络 / 限速规则：预算重发里的这类失败也要计数
                        // （此前只有主路径的两处计）。
                        if (err2 == error.RateLimit) {
                            _ = c.live_llm_429s.fetchAdd(1, .monotonic);
                        } else if (err2 == error.NetworkTimeout or err2 == error.ConnectionRefused or err2 == error.ConnectionResetByPeer) {
                            _ = c.live_llm_neterrs.fetchAdd(1, .monotonic);
                        }
                        logger.info("budget escalation retry failed: {s}", .{@errorName(err2)});
                        std.Io.Writer.print(c.ow, "  \x1b[2m[预算重试失败：{s} — 下面保留的是重试前那一次的输出，不可用]\x1b[0m\n", .{@errorName(err2)}) catch {};
                    }
                    break;
                };
                response = next;
                ate = llm.provider.reasoningAteBudget(response, eff_cap);
                if (!ate) {
                    recovered_at_low = retry_effort == .low;
                    break; // recovered, or the retry failed in a way more budget won't fix
                }
            }
            if (esc_after_retry) {
                // Same restore+rewind path as the main Esc branch above.
                try tk.takebackOnInterrupt(c.ow, c.w, c.file_writer, c.evbus, c.last_sent, false);
                break;
            }
            if (ate and !retry_failed) {
                // 重试都没拿回可用的回答：照旧把这次的结果交给下面（空的
                // 走"输出预算耗尽"提示；只剩几个 token 的照实说它是什么）。
                if (response.truncated_calls > 0) {
                    std.Io.Writer.print(c.ow, "  \x1b[2m[重试后工具调用的参数仍被输出上限截断（上限 {d}）— 未执行；请调大 max_tokens，或把这一步拆小后重发]\x1b[0m\n", .{eff_cap}) catch {};
                } else {
                    std.Io.Writer.print(c.ow, "  \x1b[2m[重试后模型仍把输出预算花在思考上（本轮思考 {d} tok）—{s}换模型，或 /clear 后继续]\x1b[0m\n", .{
                        response.usage.reasoning_tokens,
                        if (effort_setting == .auto) " 可以" else " 可 /effort auto（会自动降档重试）、",
                    }) catch {};
                }
                try std.Io.File.Writer.flush(c.file_writer);
            }
            if (!ate and recovered_at_low) {
                // 2026-12-11 真模型实测：需要推理的问题在 low（关闭思考）下会答错
                // （「9.11 和 9.9 哪个大」答成 9.11 大）——用户得知道这份回答是
                // 怎么来的。
                std.Io.Writer.print(c.ow, "  \x1b[2m[这次的回答是关闭思考（low）后重试得到的——需要推理的问题可能答错；可以 /effort high 重问，或调大 max_tokens]\x1b[0m\n", .{}) catch {};
                try std.Io.File.Writer.flush(c.file_writer);
            }
        } else if (ate) {
            // 固定档 + 预算已是上限：梯子走不了，但不能一声不吭地把残句当回答。
            if (response.truncated_calls > 0) {
                std.Io.Writer.print(c.ow, "  \x1b[2m[工具调用的参数被输出上限截断（上限 {d}），未执行——请调大 max_tokens，或把这一步拆小后重发]\x1b[0m\n", .{eff_cap}) catch {};
            } else {
                std.Io.Writer.print(c.ow, "  \x1b[2m[思考用光了输出预算（本轮思考 {d} tok，上限 {d}），正文只剩几个 token——这次回答不可用；/effort auto 会自动降档重试，也可以调大 max_tokens]\x1b[0m\n", .{ response.usage.reasoning_tokens, eff_cap }) catch {};
            }
            try std.Io.File.Writer.flush(c.file_writer);
        }

        logger.info("LLM response: stop={s} tokens_in={d} tokens_out={d} blocks={d}", .{
            @tagName(response.stop_reason),
            response.usage.input_tokens,
            response.usage.output_tokens,
            response.content.len,
        });

        // Track token usage — session totals plus the ① turn summary
        // (surfaced once, in the frozen turn-end status row).
        c.total_input_tokens.* += response.usage.input_tokens;
        c.total_output_tokens.* += response.usage.output_tokens;
        c.total_cached_tokens.* += response.usage.cached_tokens; // M3.1：前缀缓存命中
        turn_reasoning_tokens += response.usage.reasoning_tokens;
        c.total_reasoning_tokens.* += response.usage.reasoning_tokens;
        turn_in += response.usage.input_tokens;
        turn_out += response.usage.output_tokens;
        if (response.ttft_ms >= 0) { // streaming path only; -1 = unknown
            c.ttft_sum_ms.* += @intCast(response.ttft_ms);
            c.ttft_samples.* += 1;
            c.ttft_last_ms.* = response.ttft_ms;
        }
        // F2（2026-11-15）：用本响应实测 input_tokens 校准会话系数——
        // 估算对象 est_ctx 就是本次请求的字符估算（同一段历史，压缩分
        // 支未在请求与响应之间动过手）。梯子从下一次压力检查起读校准
        // 刻度。网关不报 usage 时 updateTokenCalibration 自行跳过。
        // 闭环修复 ③（审计）：分母补上尾注块——实测含 code context 尾
        // 注而 est_ctx 只估历史，不补会系统性高估 calib（尾注数百
        // token，短会话里偏差可观）。
        // 复审 N-9：会话笔记改为每迭代现取后不在 c.overlay_text 里了，
        // 分母要用本轮请求实际发出去的尾注（tail_for_request）。
        const overlay_tokens: u32 = if (tail_for_request) |tt| turn_history.estimateTextTokens(tt) else 0;
        turn_history.updateTokenCalibration(&token_calib, response.usage.input_tokens, est_ctx +| overlay_tokens);
        // Timing 口径: one window per generation, llm_t0 → accepted
        // response. The rare budget-escalation retry keeps the same
        // llm_t0, folding the discarded attempt into this window — a
        // bounded overcount, simpler than threading a second t0
        // through the escalation loop.
        turn_llm_calls += 1 + @as(u32, @intFromBool(guard_cut)) + budget_retries; // 截断 / 预算重发都是真的请求
        turn_clock.roundDone(turn_llm_calls); // StreamJob ticker mirror
        turn_llm_ms += util_time.nowMillis() - llm_t0;

        // Live decision trace: generation step — output carries the
        // token account and TTFT so /trace can answer "where did the
        // time go" without a separate /stats run.
        if (c.live_trace.*) |*t| {
            if (guard_cut) {
                // 被截断的那次尝试没有 usage（流被掐断），单列一步——/trace
                // 里能看到这一轮多花了一次请求，以及是护栏截的。
                var cut_tb2: [96]u8 = undefined;
                const cut_desc = std.mem.print(&cut_tb2, "reasoning past the {d}-token budget — aborted, resent with a note", .{cut.?.budget_tokens}) catch "thinking guard";
                decision_trace.addTraceStep(t, .llm_generation, 0.5, "history + system prompt", cut_desc, "thinking guard", @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
            }
            const gen_conf: f64 = if (response.usage.output_tokens > 0) 0.9 else 0.4;
            const shape: []const u8 = if (response.content.len > 0) "content blocks" else "empty response";
            var ttft_buf: [24]u8 = undefined;
            const ttft_s: []const u8 = if (response.ttft_ms >= 0)
                std.mem.print(&ttft_buf, "{d}ms", .{response.ttft_ms}) catch "?"
            else
                "n/a";
            var desc_buf: [160]u8 = undefined;
            const out_desc: []const u8 = std.mem.print(&desc_buf, "{s} · in {d} / out {d} / cached {d} · ttft {s}", .{
                shape, response.usage.input_tokens, response.usage.output_tokens, response.usage.cached_tokens, ttft_s,
            }) catch shape;
            decision_trace.addTraceStep(t, .llm_generation, gen_conf, "history + system prompt", out_desc, @tagName(response.stop_reason), @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
        }

        // Text/thinking deltas were already printed live by streamComplete;
        // tool calls too ([calling tool: X] on the stream event) — a
        // second announce here was pure duplication.
        for (response.content) |block| {
            switch (block) {
                .tool_use => {},
                .tool_result => |tr| {
                    const label = if (tr.is_error) "error" else "result";
                    try std.Io.Writer.print(c.ow, "  [tool {s}: ", .{label});
                    var at_ls = false;
                    try memory_ops.writeMarginLines(c.ow, tr.content, "  ", &at_ls);
                    try std.Io.Writer.writeAll(c.ow, "]\n");
                },
                else => {},
            }
        }
        _ = c.live_llm_calls.fetchAdd(1, .monotonic); // P3: health-check api-rate signal
        // ① The per-generation stat line is gone: in/out surfaces once,
        // in the turn-end status row the region freezes below.
        try std.Io.File.Writer.flush(c.file_writer);

        // Append assistant response to c.history. The streaming aggregator
        // already produced REPL-owned blocks (strings duped onto the
        // session allocator; no DOM arena involved), so no deep copy
        // or arena release is needed here.
        const stop_reason = response.stop_reason;
        // Skip fully-empty responses: they pollute history, and the
        // Claude wire format would carry them as an empty-content
        // message some endpoints reject (OpenAI/Ollama skip them).
        if (response.content.len > 0) {
            try c.history.append(allocator, .{
                .role = .assistant,
                .content = response.content,
                .timestamp = util_time.nowMillis(),
                // 思考护栏的依据记在消息上（llm/effort.zig）：这一轮想了
                // 多少、产生它的请求带没带提醒。判定因此只是下一个请求
                // 的纯函数，回合循环里不用另存状态。
                .reasoning_tokens = response.usage.reasoning_tokens,
                .nudged = sent_note != null,
            });
        } else {
            // Empty with zero fanfare is the most confusing variant:
            // name the actual flavor instead of a blanket "resend".
            // ① budget exhausted (thinking burned the cap — escalation
            //    already tried up to stream_mod.MAX_OUTPUT_BUDGET);
            // ② reasoning-only output (no cap hit, still no text);
            // ③ plain empty (rare).
            if (stream_mod.outputBudgetExhausted(stop_reason, response.usage.output_tokens, eff_cap)) {
                std.Io.Writer.print(c.ow, "  \x1b[2m[输出预算耗尽：模型生成 {d} tokens（达上限 {d}）但正文为空 — 思考型模型建议 /config 将「最大 tokens」调大（当前 {d}）后重发]\x1b[0m\n", .{
                    response.usage.output_tokens, eff_cap, c.switcher.settings.max_tokens,
                }) catch {};
            } else if (had_thinking) {
                std.Io.Writer.print(c.ow, "  \x1b[2m[模型只输出了思考过程（reasoning），未产出正文 — 重发通常可得到正文]\x1b[0m\n", .{}) catch {};
            } else {
                std.Io.Writer.print(c.ow, "  \x1b[2m[模型返回空响应（0 内容块，stop={s}）— 如非预期可重发]\x1b[0m\n", .{@tagName(stop_reason)}) catch {};
            }
            try std.Io.File.Writer.flush(c.file_writer);
            // Ownership never moved to history — release the (empty)
            // block slice ourselves; zero-length free is a no-op-safe.
            allocator.free(@constCast(response.content));
        }

        // Record in operation log
        _ = c.log.record("LLMResponse", c.input, "response", null, false, 0, "") catch {};
        if (c.live_trace.*) |*t| {
            decision_trace.addTraceStep(t, .response_postprocess, 0.95, "stream aggregation", "blocks appended to history", "REPL-owned copy", 0, allocator) catch {};
        }

        // Check if tool calling is needed
        if (stop_reason != .tool_use) break;

        // Execute tool calls — reuse result_blocks, clear from previous iteration
        result_blocks.clearRetainingCapacity();

        var has_tool_use = false;
        // Esc-cancel / worker-failure markers, hoisted to iteration
        // scope: the turn-break after the tool-result history append
        // (below) reads them from outside the `prepared` block.
        // batch_aborted = end the turn after this batch (Esc OR worker
        // failure); worker_failed = additionally skip finishToolCall
        // (no results exist — manual failure results were appended).
        // A user Esc does NOT skip finishToolCall: the cancelled batch
        // still yields one result per tool_use id, and those results
        // are exactly what the model must see on the next turn.
        var batch_aborted = false;
        var user_cancelled = false;
        var worker_failed = false;
        // Phase 1 (serial): permission gate + pre-execution backup for
        // every tool_use; approved calls are collected for phase 2.
        var prepared = std.ArrayList(turn_tools.PreparedCall).empty;
        var total_calls: u32 = 0;
        defer {
            for (prepared.items) |pc| {
                if (pc.old_content) |oc| allocator.free(oc);
            }
            prepared.deinit(allocator);
        }

        // 本批次改文件的调用共用的快照 id（见下面 trackEdit 处的说明）。
        var batch_snap_id: ?[16]u8 = null;
        // Iterate the owned copy in history — the response was freed above.
        const last_assistant = c.history.items[c.history.items.len - 1].content;
        for (last_assistant) |block| {
            if (block == .tool_use) {
                has_tool_use = true;
                total_calls += 1;
                const tc = block.tool_use;

                // Find tool definition
                const tool_def = c.reg.findByName(tc.name) orelse {
                    std.Io.Writer.print(c.ow, "  [Unknown tool: {s}]\n", .{tc.name}) catch {};
                    // History blocks own every string: the id must be
                    // duped (it borrows the assistant message's copy —
                    // freeing both was a double free) and literals too.
                    try result_blocks.append(allocator, .{ .tool_result = .{
                        .tool_use_id = try allocator.dupe(u8, tc.id),
                        .content = try allocator.dupe(u8, "Tool not found"),
                        .is_error = true,
                    } });
                    continue;
                };

                // Permission check (shared gate; auto mode may delegate
                // the ambiguous ask case to the LLM classifier).先过门、
                // 再备份（2026-12-15）：此前备份在门之前——被拒的编辑照样
                // 写盘占一个快照槽，还带着一个回滚点。
                const approved = try turn_ask.permissionGate(tool_def, tc.input, c.current_mode.*, c.switcher, allocator, c.r, c.w, c.ow, c.file_writer, c.denial_state);
                if (!approved) {
                    // 原因带给模型（此前一律 "denied by permission gate"）。
                    try result_blocks.append(allocator, .{ .tool_result = .{
                        .tool_use_id = try allocator.dupe(u8, tc.id),
                        .content = try allocator.dupe(u8, turn_ask.last_denial_reason orelse "denied by permission gate"),
                        .is_error = true,
                    } });
                    continue;
                }

                // Backup file before modification (for rollback support).
                // 一个批次一个快照：批次里所有改文件的调用共用 batch_snap_id，
                // 快照里存的是**批次开始前**各文件的样子（批次内同一文件的
                // 第二次编辑看到的还是旧原件——两次编辑之间没有执行机会）。
                // 回滚点因此按批次列（rollback.zig listRollbackPoints），
                // 与快照的内容一致。
                var snap_id: ?[16]u8 = null;
                var snap_path: ?[]const u8 = null;
                if (turn_tools.isFileModifyingTool(tc.name)) {
                    if (registry.getStringField(tc.input, "path")) |fp| {
                        // The /config toggle used to be a placebo —
                        // snapshots were taken unconditionally.
                        if (c.switcher.settings.checkpointing_enabled) {
                            if (batch_snap_id == null) batch_snap_id = tk.newSnapshotId();
                            c.fhist.trackEdit(fp, batch_snap_id.?, c.io) catch {};
                            snap_id = batch_snap_id;
                            snap_path = fp;
                        }
                    }
                }

                // Capture pre-write bytes for the diff preview.
                // renderCodeDiff runs post-execution (finishToolCall),
                // when the old content is already gone.
                var old_content: ?[]u8 = null;
                var old_unavailable = false;
                if (turn_tools.isFileModifyingTool(tc.name) and
                    registry.getStringField(tc.input, "old_string") == null and
                    registry.getStringField(tc.input, "content") != null)
                {
                    if (registry.getStringField(tc.input, "path")) |fp| {
                        if (std.Io.Dir.cwd().statFile(c.io, fp, .{})) |st| {
                            if (st.size > DIFF_READ_CAP) {
                                old_unavailable = true;
                            } else if (std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), c.io, fp, allocator, std.Io.Limit.limited(DIFF_READ_CAP))) |oc| {
                                old_content = oc;
                            } else |read_err| {
                                // FileNotFound → genuinely new file (all-green);
                                // anything else → skip the preview rather than
                                // mislabel the overwrite as a new file.
                                if (read_err != error.FileNotFound) old_unavailable = true;
                            }
                        } else |stat_err| {
                            if (stat_err != error.FileNotFound) old_unavailable = true;
                        }
                    }
                }
                errdefer if (old_content) |oc| allocator.free(oc);

                try prepared.append(allocator, .{
                    .call = .{ .tool_name = tc.name, .input = tc.input, .tool_use_id = tc.id },
                    .snap_id = snap_id,
                    .snap_path = snap_path,
                    .old_content = old_content,
                    .old_unavailable = old_unavailable,
                });
            }
        }

        // Live decision trace: selection step (permission outcomes).
        if (c.live_trace.*) |*t| {
            if (total_calls > 0) {
                const conf: f64 = if (total_calls == 0) 0.9 else @as(f64, @floatFromInt(prepared.items.len)) / @as(f64, @floatFromInt(total_calls));
                var sel_buf: [96]u8 = undefined;
                const out_desc = std.mem.print(&sel_buf, "approved={d} rejected={d}", .{ prepared.items.len, total_calls - prepared.items.len }) catch "selection";
                decision_trace.addTraceStep(t, .tool_selection, conf, "tool_use blocks", out_desc, "permission gate", 0, allocator) catch {};
            }
        }

        // Phase 2: execute approved calls. partitionToolCalls groups
        // concurrency-safe tools into batches that run in parallel on
        // the e-bounded thread pool; unsafe tools run serially. Results
        // come back in the original call order.
        if (prepared.items.len > 0) {
            const call_view = try allocator.alloc(orchestration_mod.ToolCall, prepared.items.len);
            defer allocator.free(call_view);
            for (prepared.items, 0..) |p, i| call_view[i] = p.call;

            const batches = try orchestration_mod.partitionToolCalls(call_view, c.reg.definitions(), allocator);
            defer {
                for (batches) |b| allocator.free(b.calls);
                allocator.free(batches);
            }
            // P4: tool batches run on a WORKER thread; the UI loop
            // stays alive underneath — full editing during a long
            // Bash run, and the status row carries a LIVE clock (the
            // old static status could not tick because the main
            // thread WAS the executor). Esc has no effect here (tools
            // are not cancellable); it is consumed by the editor
            // pump, never leaked into the next prompt.
            const batch_t0 = util_time.nowMillis();
            const ToolJob = struct {
                done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
                err: ?anyerror = null,
                results: ?[]orchestration_mod.BatchResult = null,
                fn run(
                    self: *@This(),
                    bts: []const orchestration_mod.ToolCallBatch,
                    al: std.mem.Allocator,
                    i_o: std.Io,
                    defs: []const registry.ToolDefinition,
                ) void {
                    executeBatches(self, bts, al, i_o, defs);
                }
                fn executeBatches(
                    self: *@This(),
                    bts: []const orchestration_mod.ToolCallBatch,
                    al: std.mem.Allocator,
                    i_o: std.Io,
                    defs: []const registry.ToolDefinition,
                ) void {
                    const res = orchestration_mod.executeBatches(bts, al, i_o, defs) catch |e| {
                        self.err = e;
                        self.done.store(true, .release);
                        return;
                    };
                    self.results = res;
                    self.done.store(true, .release);
                }
                /// Status text with the LIVE turn clock (UI loop side).
                fn statusText(t0: i64, llm_rounds: u32, n_calls: usize, first_tool: []const u8, buf: []u8) []const u8 {
                    var eb: [24]u8 = undefined;
                    const elapsed = util_time.writeElapsed(&eb, util_time.nowMillis() - t0, .precise);
                    // Task progress (②: the task system existed but the
                    // TUI never surfaced it — "长任务进行到哪" answered
                    // at a glance). Empty store → segment omitted.
                    const ts = task_store.global();
                    var task_seg: [40]u8 = undefined;
                    const tseg: []const u8 = if (ts.count() > 0)
                        std.mem.print(&task_seg, " · 任务 {d}/{d}", .{ ts.completedCount(), ts.count() }) catch ""
                    else
                        "";
                    return if (n_calls == 1)
                        std.mem.print(buf, "⚙ 工具 {s}{s} · LLM {d}轮 · 回合 {s}", .{ first_tool, tseg, llm_rounds, elapsed }) catch "⚙ 执行工具"
                    else
                        std.mem.print(buf, "⚙ 执行 {d} 个工具（{s}…）{s} · LLM {d}轮 · 回合 {s}", .{ n_calls, first_tool, tseg, llm_rounds, elapsed }) catch "⚙ 执行工具";
                }
            };
            var tool_job = ToolJob{};
            var tool_results: []orchestration_mod.BatchResult = undefined;
            // batch_aborted/user_cancelled live at iteration scope (see
            // their declaration above); set by the UI loop (Esc) or the
            // worker-failure path below. Tool results are still appended
            // to history so every tool_use id keeps a tool_result.
            // Interactive tools (AskUserQuestion, plan_approve — 复审
            // 🔴1) read stdin COOKED on the calling thread — running
            // them inside the worker would race the UI loop for fd 0
            // (pollInput/editorLiveKey 与工具体里的 streamDelimiter
            // 两个读者抢同一个 Reader)。Any batch containing one runs
            // synchronously (the pre-P4 shape; the y/N permission gate
            // already behaves this way). 凭 ToolDefinition.is_interactive
            // 判定——名字硬编码漏过 plan_approve 正是 🔴1 的事故形态。
            var has_interactive = false;
            for (prepared.items) |p| {
                if (c.reg.findByName(p.call.tool_name)) |pdef| {
                    if (pdef.is_interactive) has_interactive = true;
                }
            }
            // Fresh cancel slot per batch — a stale `true` from a
            // previous Esc would silently no-op every tool in this one.
            cancel_mod.toolBatchReset();
            // 工具附图的开关（FileRead 读图片）：按当前模型每批次前设置。
            image_prep.setModelAcceptsImages(!tk.images_rejected and c.switcher.imageSupport() != .no);
            const th = if (has_interactive) null else std.Thread.spawn(.{}, ToolJob.run, .{ &tool_job, batches, allocator, c.io, c.reg.definitions() }) catch null;
            {
                if (th) |t| {
                    t.detach();
                    // UI loop while the tools run: editor + live clock.
                    // 25 ms poll quantum (was 100): the loop is also the
                    // join point — a 1–20 ms FileRead/Grep batch used to
                    // cost a flat ~100 ms of wall time (traces: 101–106
                    // ms per batch, 5–7 batches per turn). Status-line
                    // throttle (500 ms) and cron drain keep their own
                    // clocks; 40 wakeups/s while a tool runs is nothing.
                    var last_status: i64 = 0;
                    var status_frame: usize = 0;
                    while (!tool_job.done.load(.acquire)) {
                        // 即时命令（2026-12-10 二期）：只读且只碰内存/文件的
                        // 命令不等轮间——工具在工作线程上跑，这里直接执行。
                        // 每圈都查：命令可能是上一段生成期间排进来的（那边
                        // 不执行），不必等新按键。取消中的批次不再接命令。
                        if (!user_cancelled) c.midturn_cmds(c.midturn_ctx, c.w, false);
                        const n = termio.pollInput(25);
                        if (n == 1) {
                            if (lineinput.editorLiveKey(c.r, c.w) and !user_cancelled) {
                                // Esc/Ctrl-C during tools: cancel the
                                // batch. An in-flight Bash is group-
                                // killed by its watchdog (this is the
                                // only escape from `timeout: 0`); not-
                                // yet-started calls short-circuit to
                                // "cancelled (not run)". The batch still
                                // yields one result per tool_use id.
                                user_cancelled = true;
                                batch_aborted = true;
                                cancel_mod.toolBatchCancel();
                                lineinput.regionStatus(c.w, "⏳ 正在取消工具批次…");
                                std.Io.File.Writer.flush(c.file_writer) catch {};
                            }
                        } else if (n == 0 and !user_cancelled) {
                            // Quiet slice: drain due cron tasks (health
                            // check / memory decay) so a long batch no
                            // longer starves them for the whole turn.
                            c.live_est_tokens.store(@intCast(@min(turn_history.estimateHistoryTokens(c.history.items), std.math.maxInt(u32))), .monotonic); // 见提示符循环顶的同类注释
                            if (c.cron) |cp| cp.drainDue();
                            // 这里**不**重建记忆快照（第二轮审查发现）：工具线程上可能正有
                            // MemorySearch 在读它，重建 = 释放它正在读的内存。回合中清理
                            // 任务删掉的行，快照要等下一个提示符才跟上（只读、影响很窄）。
                            const now = util_time.nowMillis();
                            if (now - last_status >= 500) {
                                last_status = now;
                                status_frame += 1;
                                // 2026-12-09：状态行首字符是 spinner 帧
                                // ——长 Bash/watch 里文字与计时不变，
                                // 转动的帧是"活着"的直接证据。
                                const spin = format_mod.spinnerFrame(status_frame);
                                // 子代理 dispatch 进行中 → 状态行换实时
                                // 进度（agent 2/5：#1 ✓ · #2 t4 · …），
                                // 其余工具维持泛化状态行。
                                var asb: [128]u8 = undefined;
                                if (agent_dispatch.liveSummary(&asb)) |live| {
                                    var lsb: [144]u8 = undefined;
                                    const with_spin = std.mem.print(&lsb, "{s} {s}", .{ spin, live }) catch live;
                                    lineinput.regionStatus(c.w, with_spin);
                                } else {
                                    var sb: [104]u8 = undefined;
                                    var fb: [112]u8 = undefined;
                                    const plain = ToolJob.statusText(turn_t0, turn_llm_calls, prepared.items.len, prepared.items[0].call.tool_name, &sb);
                                    const with_spin = std.mem.print(&fb, "{s} {s}", .{ spin, plain }) catch plain;
                                    lineinput.regionStatus(c.w, with_spin);
                                }
                                std.Io.File.Writer.flush(c.file_writer) catch {};
                            }
                        }
                    }
                    // The slot must not leak a `true` into later batches
                    // (subagent tool runs its own inner batches).
                    cancel_mod.toolBatchReset();
                    if (tool_job.results) |res| {
                        tool_results = res;
                    } else {
                        // The worker failed (alloc etc.). Returning here
                        // would strand every tool_use id without a
                        // tool_result — invalid history for strict APIs
                        // on the next request. Record failure results
                        // and end the turn gracefully instead.
                        // tool_results stays undefined — every use below
                        // is guarded by !worker_failed.
                        if (tool_job.err) |e| logger.err("tool batch worker failed: {}", .{e});
                        batch_aborted = true;
                        worker_failed = true;
                        for (prepared.items) |p| {
                            try result_blocks.append(allocator, .{ .tool_result = .{
                                .tool_use_id = try allocator.dupe(u8, p.call.tool_use_id),
                                .content = try allocator.dupe(u8, "tool batch failed (internal error); not executed"),
                                .is_error = true,
                            } });
                        }
                        std.Io.Writer.print(c.ow, "  [工具批次内部错误 — 本回合结束，结果已按失败记录]\n", .{}) catch {};
                        try std.Io.File.Writer.flush(c.file_writer);
                    }
                } else {
                    // No thread: synchronous fallback (pre-P4 shape).
                    tool_results = try orchestration_mod.executeBatches(batches, allocator, c.io, c.reg.definitions());
                }
            }

            // Worker failure is the ONLY path that skips finishToolCall
            // (results don't exist). A user cancel runs it normally —
            // the cancelled/partial results must land in c.history.
            if (!worker_failed) {
                const results = tool_results;
                defer allocator.free(results);

                var batch_errors: u32 = 0;
                // Fixed for the whole turn: the prompt every op in this
                // batch belongs to — /rewind shows it beside each point.
                const turn_label = turn_history.turnLabelAt(c.history.items, c.history.items.len);
                for (prepared.items, 0..) |p_in, i| {
                    c.window_tools.* += 1;
                    var p = p_in;
                    // 报错的改文件调用：文件与快照一模一样就什么都还没改，
                    // 不记成回滚点（见 finishToolCall 的说明）。
                    if (results[i].result.is_error and p.snap_id != null) {
                        if (p.snap_path) |fp| {
                            p.file_unchanged = !c.fhist.snapshotChangedSince(p.snap_id.?, fp, c.io);
                        }
                    }
                    // history_len 传「工具结果入史之后」的长度：结果消息是紧跟着
                    // 追加的那一条（见 finishToolCall 的参数说明）。
                    const errored = try turn_tools.finishToolCall(p, results[i].result, allocator, c.log, &result_blocks, c.w, c.ow, c.file_writer, c.history.items.len + 1, util_time.nowMillis() - batch_t0, turn_label);
                    if (errored) {
                        batch_errors += 1;
                        // expected_stop (timeout kill / user cancel / declined
                        // question) is deliberate control flow — feeding it to an
                        // error-rate signal (at the time: the reflection window; now
                        // /diagnose and the exit archive's session signals) diagnosed a
                        // timeout-driven debugging marathon as "unstable
                        // environment" and stored that as a cross-session
                        // "insight" (2026-11-06).
                        if (!results[i].result.expected_stop) {
                            c.window_errors.* += 1;
                            c.evbus.emit(.{ .error_detected = .{ .errors = 1 } }); // P3 event record
                        }
                    }
                }

                // Timing 口径: one window per batch, dispatch
                // (batch_t0) → all results collected; tools counted
                // per call — a parallel batch folds each tool's time
                // into the batch window (wall time, not exclusive).
                turn_tool_ms += util_time.nowMillis() - batch_t0;
                turn_tool_calls += @intCast(prepared.items.len);
                // 下一轮升不升档不在这里记：强度判定直接读模型即将看到的
                // 工具结果里的 is_error（effort.effortForRequest）——工具
                // 不存在、被拒、执行出错一视同仁，也不受"本批没有可执行
                // 调用"之类的分支影响。
                // Live decision trace: execution step for this batch.
                if (c.live_trace.*) |*t| {
                    const conf = 1.0 - @as(f64, @floatFromInt(batch_errors)) / @as(f64, @floatFromInt(prepared.items.len));
                    var step_buf: [96]u8 = undefined;
                    const out_desc = std.mem.print(&step_buf, "tools={d} errors={d}", .{ prepared.items.len, batch_errors }) catch "batch";
                    decision_trace.addTraceStep(t, .tool_execution, conf, "approved batch", out_desc, "permission gate + thread pool", @intCast(util_time.nowMillis() - batch_t0), allocator) catch {};
                }
            }
        }

        if (!has_tool_use) break; // Safety: no tool_use blocks despite stop_reason

        // Append tool results as user message to history
        const result_slice = try result_blocks.toOwnedSlice(allocator);
        if (result_slice.len > 0) {
            try c.history.append(allocator, .{
                .role = .user,
                .content = result_slice,
                .timestamp = util_time.nowMillis(),
            });
        }
        // P3b（2026-12-08）：长回合中途增量落盘——SessionStore.flush 只追加
        // self.persisted..history.len，避免数小时多步回合异常中断时整轮丢失
        // （主线程执行，遵守 SQLite THREADSAFE=2）。
        if (c.sess_store) |st| st.flush(c.history.items);

        // Esc-cancelled or internally-failed batch: the turn stops
        // HERE, with valid history — the tool results (cancelled /
        // partial / failure) are already appended, so the model sees
        // exactly what happened when the conversation resumes.
        if (batch_aborted) {
            lineinput.regionEnd(c.w);
            if (user_cancelled) {
                std.Io.Writer.print(c.ow, "\n  [Esc — 工具批次已取消，回合结束。取消/部分结果已记录，可直接继续对话]\n\n", .{}) catch {};
            }
            try std.Io.File.Writer.flush(c.file_writer);
            break;
        }

        // 轮间命令（2026-12-09 一期）：回合中排队的只读/设置类命令在
        // 这个安全点执行（工具批次已收尾、下一次请求还没发）——排在
        // 消息注入之前，这样 /mode plan、/model X 对下一轮请求就生效。
        c.midturn_cmds(c.midturn_ctx, c.w, true);
        // P4 mid-turn injection: messages the user typed + Enter'd
        // while the model was generating enter the conversation HERE —
        // the next iteration's request includes them, so supplements
        // land one tool-round later without interrupting anything.
        // T1.2 工具轮间续投：回合进行中完成的 bg 任务通知在同一位置
        // 并入（比等下一次用户发话更即时；同为 user 消息形态）。
        if (attachment.drainAndRender(allocator, c.ow)) |reminder| {
            try tk.appendUserText(c.history, allocator, reminder, util_time.nowMillis());
        }
        while (lineinput.queuedTake()) |qm| {
            const q = try allocator.dupe(u8, qm); // slot shifts on next take
            const q_at = util_time.nowMillis();
            try tk.appendUserText(c.history, allocator, q, q_at);
            // 回合中追进来的用户话也是用户说的话：立的规矩当场收（同一个
            // 回合里之后派出的子代理就带得上）。时间戳与消息一致。
            if (c.mem_sys) |ms| _ = ms.captureSessionRule(q, q_at);
            c.evbus.emit(.{ .user_query_start = {} });
            // Committed-style echo — ONLY when the queue-time echo
            // didn't already show it (null-c.w drain queues skip that).
            if (!lineinput.last_take_echoed) lineinput.regionEchoCommitted(c.w, q);
            std.Io.File.Writer.flush(c.file_writer) catch {};
        }

        try std.Io.File.Writer.flush(c.file_writer);
    }

    return .{
        .iterations = agent_iterations,
        .max_iters = max_agent_iters,
        .t0 = turn_t0,
        .in_tokens = turn_in,
        .out_tokens = turn_out,
        .reasoning_tokens = turn_reasoning_tokens,
        .llm_calls = turn_llm_calls,
        .llm_ms = turn_llm_ms,
        .tool_calls = turn_tool_calls,
        .tool_ms = turn_tool_ms,
    };
}
