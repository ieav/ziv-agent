/// Enhanced REPL for Ziv — reads user input, dispatches commands and queries.
/// Supports multi-model switching, tool execution, permission modes, operation history,
/// conversation management (compact/clear/context/undo/rewind), and interactive config.
/// Adapted for Zig 0.16 I/O API.
const std = @import("std");
const termio = @import("util/termio.zig");
const tools_mod = @import("tools/mod.zig");
const orchestration_mod = @import("tools/orchestration.zig");
const auth = @import("tools/auth_mode.zig");
const classifier_mod = @import("tools/classifier.zig");
const menu = @import("util/menu.zig");
const zivroot = @import("util/zivroot.zig");

fn env_flag_off(name: []const u8) bool {
    const v = @import("util/env.zig").get(name) orelse return false;
    return std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false");
}
const lineinput = @import("util/lineinput.zig");
const stream_mod = @import("turn/stream.zig");
const turn_ask = @import("turn/ask.zig");
const turn_tools = @import("turn/tools.zig");
const turn_history = @import("turn/history.zig");
const turn_pressure = @import("turn/pressure.zig"); // Phase B4：上下文压力梯子
const tk = @import("turn/takeback.zig"); // Phase C1：撤回 / 粘图一族
const turn_wait = @import("turn/wait.zig"); // Phase C2：可中断等待
const turn_overlay = @import("turn/overlay.zig"); // Phase C2：请求尾注 / 临时叠加层
const turn_loop = @import("turn/loop.zig"); // Phase C3：回合循环
pub const rules_mod = @import("rules/ziv_md.zig");
const memory_ops = @import("session/memory_ops.zig");
const config_menu = @import("commands/config_menu.zig");
const history_cmds = @import("commands/history_cmds.zig");
const dispatch_mod = @import("commands/dispatch.zig");
const input_history_mod = @import("session/input_history.zig");
const session_store = @import("session/session_store.zig");
const code_index = @import("knowledge/code_index.zig");
const file_read_mod = @import("tools/file_read.zig");
const error_recovery = @import("turn/error_recovery.zig");
const model_switcher = @import("session/model_switcher.zig");
const ModelSwitcher = model_switcher.ModelSwitcher; // 2026-12-29 Phase A1：re-export 删除，下层直接 import session/model_switcher.zig
const json_tree = @import("util/json_tree.zig");
const slash_cmds = @import("util/slash_commands.zig");
const runtime_registry = @import("tools/runtime_registry.zig");
const skills_mod = @import("skills/mod.zig");
const hooks_mod = @import("hooks/hooks.zig");
const mcp_mod = @import("mcp/mod.zig");
const mcp_connect = @import("mcp/connect.zig"); // Phase A3：connectMcpServer / findMcpSession 的归属
const registry = @import("tools/registry.zig");
const denial_tracker_mod = @import("tools/denial_tracker.zig");
const version_mod = @import("util/version.zig");
const op_log = @import("checkpoint/op_log.zig");
const file_history = @import("checkpoint/file_history.zig");
const rollback_mod = @import("checkpoint/rollback.zig");
const llm = @import("llm/mod.zig");
const attachment = @import("task/attachment.zig");
const at_ref = @import("util/at_ref.zig");
const image_prep = @import("util/image_prep.zig");
const clipboard = @import("util/clipboard.zig");
const frame_mod = @import("llm/frame.zig");
const schedule_wakeup = @import("tools/schedule_wakeup.zig");
const compaction = @import("llm/compaction.zig");
const config_mod = @import("config.zig");
const util_time = @import("util/time.zig");
const file_cache_mod = @import("util/file_cache.zig");
const system_prompt_mod = @import("system_prompt.zig");
const logger = @import("util/log.zig");
const fs_ops = @import("util/fs_ops.zig");
const memory_mod = @import("memory/mod.zig");
const injection_mod = @import("memory/injection.zig");
const extraction_mod = @import("memory/extraction.zig");
const database_mod = @import("storage/database.zig");
const system_dirs_mod = @import("util/system_dirs.zig");
const math_mod = @import("math/mod.zig");
const embedding_mod = @import("util/embedding.zig");
const tokens_mod = @import("util/tokens.zig");
const mpsc_queue = @import("task/mpsc_queue.zig");
const task_mod = @import("task/mod.zig");
const agent_dispatch = @import("tools/agent_dispatch.zig");
const effort_mod = @import("llm/effort.zig");
const openai_mod = @import("llm/openai.zig");

const knowledge_search = @import("knowledge/search.zig");
const knowledge_graph = @import("knowledge/graph.zig");
const knowledge_graph_tool = @import("tools/knowledge_graph.zig");
const memory_search_tool = @import("tools/memory_search.zig");
const researcher_mod = @import("research/optimization_researcher.zig");
const env = @import("util/env.zig");
const turn_clock = @import("util/turn_clock.zig");
const task_store = @import("tools/task_store.zig");
const session_notes_mod = @import("tools/notes_store.zig");
const tool_recall_mod = @import("tools/tool_recall.zig");
const env_context = @import("tools/env_context.zig");
const format_mod = @import("util/format.zig");
const diff_util = @import("util/diff.zig");
const cancel_mod = @import("util/cancel.zig");
const llm_watchdog = @import("util/llm_watchdog.zig");
const self_diagnostic = @import("runtime/self_diagnostic.zig");
const decision_trace = @import("runtime/decision_trace.zig");
const runtime_monitor = @import("runtime/monitor.zig");
const runtime_rules = @import("runtime/rules.zig");
const allocator = std.heap.smp_allocator;

/// The REPL's cron scheduler, for mid-turn UI slices (same pattern as
/// lineinput.setSessionGuard): drainDue used to run ONLY at the loop
/// top, so a marathon turn starved health checks and memory decay for
/// its entire duration. Both turn-phase UI loops (streaming + tools)
/// now drain due tasks on their quiet 100ms slices.
var cron_ptr: ?*task_mod.CronScheduler = null;

// Agent-loop cap lives in settings.agent_loop_limit (default 50, clamp
// 1..200) — see the turn loop's max_agent_iters.
pub const MAX_CONTEXT_TOKENS: u32 = 128_000;

/// 提示符百分比标红的水位（2026-12-17，用户定 80%）：压缩梯子 75% 起压
/// （turn/history.zig COMPACT_ONSET），压前没有别的征兆——≥ 这个值把 [NN%]
/// 染红。高于起压线 5 个点是用户口径：回合末尾停在 75–80% 的会话，下一条
/// 消息会在没有标红的情况下压缩。
pub const CONTEXT_WARN_PCT: u32 = 80;

/// Code-change diff preview (TUI) — see renderCodeDiff. Cap one edit's
/// block at 15 rows × 110 display columns so a big rewrite can't flood
/// the screen; oversized files skip the preview instead of diffing them.
/// v0.7.5 (user call): show the WHOLE diff — no folding. The cap only
/// guards pathological sizes (a 1000-line generated blob would flood the
/// screen past any usefulness).
const DIFF_READ_CAP: usize = 1024 * 1024; // diff-size consts moved to turn/tools.zig

/// Ctrl+T 输出风格 toggle 的接线上下文：on_style_toggle 是无参回调
/// （与 on_verbose_toggle 同形），只能经模块级取 run() 的常驻局部。
/// 主循环开始前赋值；回调仅在按键时解引用，彼时必然已就绪。
const StyleToggleCtx = struct {
    switcher: *ModelSwitcher,
    applied_prompt_setting: *?[]const u8,
    applied_output_style: *[]const u8,
    sys_prompt_owned: *?[]u8,
    sys_prompt: *[]const u8,
    history: *std.ArrayList(llm.Message),
    io: std.Io,
};
var style_toggle_ctx: ?StyleToggleCtx = null;

/// Ctrl+O 回溯展开（2026-12-09 一期）的接线上下文：on_verbose_expand 是
/// 无参回调，经模块级取 run() 的转写 writer（同 style_toggle_ctx 契约）。
const VerboseExpandCtx = struct {
    ow: *std.Io.Writer,
    fw: *std.Io.File.Writer,
};
var verbose_expand_ctx: ?VerboseExpandCtx = null;

/// 离开 key 档时补打的输出条数上限：一批工具通常 1–5 个，3 条够看清
/// 「刚才那步做了什么」，又不至于把刚静下来的屏幕再刷一遍；要全文走 /last。
const EXPAND_HIDDEN_MAX: usize = 3;

/// Ctrl+O 切档反馈行之后调用：把 key 档期间被藏起来、且还没展开过的
/// 工具输出按**当前档位**补打（旧→新，最多 EXPAND_HIDDEN_MAX 条）。
/// 此前 Ctrl+O 只影响后续输出——用户「现在就想看刚才那条」时按了
/// 没反应，唯一出路 /last 又是命令、回合中要排队。记账在
/// turn/tools.zig 的 LastTools（markHidden / hiddenRefs）；没有待展开
/// 的就是 no-op。转写里补打，不动历史（模型侧一直拿的是完整结果）。
fn expandHiddenOutputs(ow: *std.Io.Writer) void {
    var refs: [EXPAND_HIDDEN_MAX]turn_tools.LastTools.HiddenRef = undefined;
    const got = turn_tools.LastTools.hiddenRefs(&refs);
    if (got.len == 0) return;
    var i = got.len;
    while (i > 0) {
        i -= 1;
        const r = got[i];
        std.Io.Writer.print(ow, "  \x1b[2m↳ 展开 /last {d}：{s}\x1b[0m\n", .{ r.n, r.name }) catch {};
        turn_tools.printToolBody(ow, r.output, null);
    }
    // 只清展开过的：超过上限的那几条留着，下次离开 key 档接着补。
    turn_tools.LastTools.clearHiddenRefs(got);
}

/// 回合中的命令排空（2026-12-09 一期；2026-12-10 二期加 `gap`）。
/// `gap = true`：轮间安全点——工具批次收尾后、下一次 LLM 请求前（没有流
/// 在飞、history 一致、没有工具在跑），取 slash_commands.Midturn 分到
/// instant / display / settings 的全部命令。
/// `gap = false`：工具阶段按键循环的每一圈——只取 **instant** 类（只读且
/// 只碰内存/文件：/help /stats /trace /history /tasks /last /tools /context
/// /version /skills /terminal-setup）。此时工具在工作线程上跑，主线程空闲；
/// 即时类命令与工具不共享状态，也不开菜单（读数据库的 /knowledge、开面板
/// 的 /bg 归 display，只到轮间）。两条路径里动会话的命令都等回合结束。
/// 执行方式照搬 turn/ask.zig 的 y/N 门：先取下 live region（命令的
/// 输出与菜单都按提示符态打印），跑完再把 region 挂回去——不重挂的话
/// 之后整轮的 regionStatus 都是空操作（error_recovery.zig 的死代码
/// 注释记着这个坑）。命令出错只打印，不中断回合。每条命令执行前在转写
/// 里留一行「↳ 轮间执行 /xxx」——它和上一条工具输出隔着别的行，没有这行
/// 就不知道下面那段输出是谁产生的。
fn runMidturnCommands(ctx: *dispatch_mod.ReplCtx, w: *std.Io.Writer, gap: bool) void {
    const tag: []const u8 = if (gap) "轮间执行" else "立即执行";
    while (lineinput.queuedTakeRunnable(gap)) |cmd| {
        // 队列排空即压缩，槽位随后失效——先 dupe。槽位在 take 时已标记
        // 消费：dupe 失败必须如实说一声，否则这条命令「被取走却没执行」
        // 且无人知道（审查 F2；仅内存不足会走到这里）。
        const c = allocator.dupe(u8, cmd) catch {
            std.Io.Writer.print(ctx.ow, "  \x1b[2m[{s} 未能执行（内存不足），请重新输入]\x1b[0m\n", .{cmd}) catch {};
            std.Io.File.Writer.flush(ctx.file_writer) catch {};
            continue;
        };
        defer allocator.free(c);
        // 排队时有没有回显过：turn/stream.zig 在每次生成开始前用 null
        // writer 预排空上一窗口积压的按键，那条路径入队的命令没有排队回显
        //（queued_echoed=false，靠消费时补）——这里就是它的消费点。
        const echoed = lineinput.last_take_echoed;
        if (lineinput.regionUp()) lineinput.regionEnd(w);
        if (!echoed) lineinput.echoCommittedDirect(w, c);
        std.Io.Writer.print(ctx.ow, "  \x1b[2m↳ {s} {s}\x1b[0m\n", .{ tag, c }) catch {};
        std.Io.File.Writer.flush(ctx.file_writer) catch {};
        const dres = dispatch_mod.dispatchSlash(ctx, c) catch |err| blk: {
            std.Io.Writer.print(ctx.ow, "  [命令 {s} 执行失败: {}]\n", .{ c, err }) catch {};
            break :blk dispatch_mod.DispatchOutcome.handled;
        };
        // 目录里的命令除 /quit 都返回 .handled，而 /quit 是 wait 类、到不了
        // 这里；真遇到别的结果如实说明，按「回合结束后再说」处理。
        if (dres != .handled) {
            // 它已经出队，不会在回合结束后自动重跑——如实说明。
            std.Io.Writer.print(ctx.ow, "  \x1b[2m[{s} 没有被完整处理，需要的话请重新输入]\x1b[0m\n", .{c}) catch {};
        }
        if (!lineinput.regionUp()) lineinput.regionBegin(w, "⏳ 命令已执行 · 继续回合 · Esc 中断 · Enter 排队");
        std.Io.File.Writer.flush(ctx.file_writer) catch {};
    }
}

/// 输入区目录标签：上一级/当前两级（"proj/agent"）。根路径/盘根（"/"、
/// "C:\"）取不到两级 → 空串 = 纯横线；分隔符兼容 Windows 的 '\'。
/// 结果写入 out（放不下退化到当前级），调用方同步交给 regionDirSet
/// 拷走。
fn shortDirLabel(out: []u8, cwd: []const u8) []const u8 {
    const sep = if (std.mem.lastIndexOfScalar(u8, cwd, '/')) |i| i else blk: {
        const wi = std.mem.lastIndexOfScalar(u8, cwd, '\\') orelse return cwd;
        break :blk wi;
    };
    const cur = cwd[sep + 1 ..];
    const parent_part = cwd[0..sep];
    const psep = if (std.mem.lastIndexOfScalar(u8, parent_part, '/')) |i| i else blk: {
        const wi = std.mem.lastIndexOfScalar(u8, parent_part, '\\') orelse return cur;
        break :blk wi;
    };
    const parent = parent_part[psep + 1 ..];
    return std.mem.print(out, "{s}/{s}", .{ parent, cur }) catch cur;
}




/// 记忆块注入（2026-11-27 记忆修复批次 #8）。取最近 1000 条做候选，按
/// "0.5×e 衰减 + 0.5×与锚点的余弦"排序（injection.buildMemoryBlockTracked），
/// 预算内拼成一块追加到 system 消息末尾；入选条目全部续期（touch）。
/// 返回注入条数（0 = 库空，或预算一条都放不下）。
///
/// 排序、预算、行格式都没变，变的只是**时机**和**锚点**：原先启动时建块、
/// 锚点是"最近更新的一条记忆"（代理）；现在推迟到第一条真实消息——
///   ① 锚点就是这条消息；
///   ② 上次会话的延迟提取在启动时后台起跑，这时多半已落库；
///   ③ 只敲命令就退出的会话不白注入；/clear 之后下一条消息重新注入
///      （原先 /clear 之后整个进程都没有记忆）。
/// 块追加在 system 消息末尾，此时本会话还没发过任何请求，前缀缓存无代价。
fn injectMemoryBlock(
    ms: *memory_mod.MemorySystem,
    switcher: *ModelSwitcher,
    history: *std.ArrayList(llm.Message),
    memory_block: *?[]u8,
    injected_count: *usize,
    block_ids: *std.ArrayList([16]u8),
    anchor: ?[]const f32,
    alloc: std.mem.Allocator,
) usize {
    var rows_arena = std.heap.ArenaAllocator.init(alloc);
    defer rows_arena.deinit();
    // 候选池 1000 而不是 20：排序只能重排 SQL 返回的行，LIMIT 太小会把
    // 更老但更有价值的记忆挡在排序之前。行分配在 arena 上，一次 reset 回收。
    // 两层一起取（续批 #21）：项目层最近 1000 条 + 用户层全量。
    const entries = ms.retrieveTiersArena(rows_arena.allocator(), 1000) catch return 0;
    // T1.2：预算按当前模型的窗口缩放（8K→x0.66 … 128K→x1.66）。
    const ctx_est = llm.provider.contextEstimate(switcher.modelName(), switcher.backend);
    const eff_budget = injection_mod.effectiveBudget(switcher.settings.memory_budget_tokens, ctx_est);
    var touched: std.ArrayList([16]u8) = .empty;
    defer touched.deinit(alloc);
    const block_opt = injection_mod.buildMemoryBlockTracked(alloc, entries, eff_budget, anchor, &touched) catch return 0;
    const block = block_opt orelse return 0;
    if (!turn_history.appendSystemBlock(history, alloc, block.text)) {
        alloc.free(block.text);
        return 0;
    }
    memory_block.* = block.text;
    // 如实计数：装进预算的条数，不是候选池大小。
    injected_count.* = block.included;
    for (touched.items) |id| {
        // 注入即续期：清理任务以"30 天没更新"为候选，在用的记忆要留在口径外。
        ms.touchAmong(entries, id);
        block_ids.append(alloc, id) catch {};
    }
    logger.info("memory: injected {d} entries (anchored on the first message)", .{block.included});
    return block.included;
}

/// 记忆块重排：按当前库重排 system 消息上的记忆块。两个触发方共用——话题
/// 漂移（T1.3）与「上次会话的提取刚落库」（2026-12-10）。块建在首条消息时，
/// 而延迟档的后台提取多半在那之后才入库：新事实此前只能靠每回合的尾注
/// （词面余弦 ≥ 0.20、最多 4 条）露面，单轮会话里完全看不到。
/// 成功返回 true；块文本与续期清单的归属同 injectMemoryBlock。
fn reRankMemoryBlock(
    ms: *memory_mod.MemorySystem,
    switcher: *ModelSwitcher,
    history: *std.ArrayList(llm.Message),
    memory_block: *?[]u8,
    injected_count: *usize,
    block_ids: *std.ArrayList([16]u8),
    anchor: []const f32,
    alloc: std.mem.Allocator,
) bool {
    var rows_arena = std.heap.ArenaAllocator.init(alloc);
    defer rows_arena.deinit();
    const entries = ms.retrieveTiersArena(rows_arena.allocator(), 1000) catch return false;
    const ctx_est = llm.provider.contextEstimate(switcher.modelName(), switcher.backend);
    const eff_budget = injection_mod.effectiveBudget(switcher.settings.memory_budget_tokens, ctx_est);
    // 入选条目同步续期并顶替去重清单（#7/#10）。
    var touched: std.ArrayList([16]u8) = .empty;
    defer touched.deinit(alloc);
    const nb = injection_mod.buildMemoryBlockTracked(alloc, entries, eff_budget, anchor, &touched) catch return false;
    const blk = nb orelse return false;
    if (!turn_history.swapMemoryBlockText(history, alloc, memory_block.*.?, blk.text)) {
        alloc.free(blk.text); // no block matched: don't leak
        return false;
    }
    alloc.free(memory_block.*.?);
    memory_block.* = blk.text;
    injected_count.* = blk.included;
    block_ids.clearRetainingCapacity();
    for (touched.items) |id| {
        ms.touchAmong(entries, id);
        block_ids.append(alloc, id) catch {};
    }
    return true;
}

pub fn run(io: std.Io, stdin_file: std.Io.File, stdout_file: std.Io.File) !void {
    // Windows one-shot: VT output + UTF-8 console CP (posix no-op).
    termio.init();
    // Terminal-write serialization needs the Io instance (std.Io.Mutex
    // lock/unlock take it) — inject before any region call below.
    lineinput.setIo(io);
    // SESSION-scoped raw mode (2026-11-06): raw used to be entered per
    // readLine call, so the tty sat in cooked+echo for every entire TURN —
    // the line discipline echoed mid-turn keystrokes as ^[[C/^R garbage
    // and line-buffered input away from the editor. One guard for the
    // whole session; every exit path restores via defer, crashes via the
    // guard's INT/TERM signal restore. Mid-turn y/N gates temporarily go
    // cooked (menu.CookedGuard) around their reads.
    var tty_guard = menu.RawGuard{};
    tty_guard.enterNoSig();
    // 正常退出在收尾一开始就把终端还给 shell（releaseSessionTty，2026-12-10，
    // 函数末尾显式调用）；它同时挂成 defer（见下）——run 里有两处提前 `return`
    // 不经过函数末尾（读输入出错、Ctrl-D / 双击 Ctrl-C 退出），此前只靠这两个
    // 兜底 defer（pop + 一次性清队列，没有沉降、没有后续清队列），
    // Herdr 里双击 Ctrl-C 退出后 shell 上的 `9;5u9;5u` 即此（2026-12-17 pty
    // 实测：该路径 pop→exit 仅 8 ms，pop 后到达的 CSI-u 原样漏）。
    var tty_released = false;
    defer if (!tty_released) tty_guard.restore();
    lineinput.setSessionGuard(&tty_guard);
    // SESSION-scoped keyboard protocols (2026-11-12): bracketed paste +
    // kitty disambiguate + xterm modifyOtherKeys level 1. Pushed for the
    // WHOLE session (not per-readLine — that left every mid-turn keystroke
    // without them: Shift+Enter degraded to Enter = queue, pastes lost
    // their 200~ wrapper = no folding). modifyOtherKeys L1 is what makes
    // Shift+Enter/Ctrl+Enter arrive as CSI 13;2u/13;5u on xterm-family
    // terminals (VS Code, Windows Terminal, VTE) — level 1 on purpose:
    // it only re-encodes MODIFIED well-known keys, never plain letters,
    // so Alt+letter etc. keep their legacy encodings. macOS Terminal.app
    // honors none of these — the \`+Enter / Ctrl+J / Option+Enter
    // fallbacks remain. Popped on every normal exit path (defer); a hard
    // crash leaks the modes like mouse mode did — cosmetic, terminal
    // reset clears it.
    if (tty_guard.active) {
        termio.writeProtocol(true); // push bracketed paste + kitty + modifyOtherKeys
    }
    defer if (tty_guard.active and !tty_released) {
        termio.writeProtocol(false); // pop: terminal left as found
        termio.discardPendingInput(); // 丢队列残留：旧协议编码的按键（9;5u 类）不得泄漏给 shell
    };
    // P3c: Ctrl+O cycles tool-output display level (prompt AND mid-turn).
    // 2026-12-09 两态升三态（用户诉求"关=只看关键链路"）：full → brief →
    // key 循环。切档即写盘（settings.tool_output_display），重启不回落；
    // 复用 style_toggle_ctx 拿 switcher/io（与 Ctrl+T 同一"ctx 在主循环前
    // 落地、回调只在按键时解引用"契约——此处 on_verbose_toggle 的装配点
    // 早于 ctx 赋值，按键只会发生在 readLine 内，彼时必然已就绪）。
    lineinput.on_verbose_toggle = struct {
        fn cb() []const u8 {
            const next: turn_tools.DisplayLevel = switch (turn_tools.displayLevel()) {
                .full => .brief,
                .brief => .key,
                .key => .full,
            };
            turn_tools.tool_display.store(@backingInt(next), .monotonic);
            const label: []const u8 = switch (next) {
                .full => "\x1b[2m[工具输出: 全量——完整过程（Ctrl+O 切简要）]\x1b[0m",
                .brief => "\x1b[2m[工具输出: 简要——长输出只出前 3 行（Ctrl+O 切关键链路）]\x1b[0m",
                .key => "\x1b[2m[工具输出: 关键链路——只留工具头与状态行（Ctrl+O 切全量）]\x1b[0m",
            };
            if (style_toggle_ctx) |c| {
                c.switcher.settings.tool_output_display = turn_tools.displayLevelName(next);
                config_mod.saveSettings(&c.switcher.settings, allocator, c.io) catch |e| {
                    logger.warning("display-level save failed: {}", .{e});
                    return label;
                };
                // Own save — keep the hot-reload baseline in step (same as
                // autoSaveSettings), or the next prompt would "reload" it.
                _ = config_mod.refreshBaseline(allocator, c.io);
            }
            return label;
        }
    }.cb; // Ctrl-Z manual suspend needs it
    // Ctrl+T toggles output style (default ↔ concise), prompt AND
    // mid-turn — mirror of Ctrl+O's wiring above. Style settings live in
    // the ModelSwitcher the ctx points at; ctx lands before the main
    // loop (vars must exist first), and the callback only fires on a
    // keypress inside readLine — never before.
    lineinput.on_style_toggle = struct {
        fn cb() []const u8 {
            const c = style_toggle_ctx orelse return "\x1b[2m[风格切换未就绪]\x1b[0m";
            const next: []const u8 = if (std.mem.eql(u8, c.switcher.settings.output_style, system_prompt_mod.STYLE_CONCISE))
                system_prompt_mod.STYLE_DEFAULT
            else
                system_prompt_mod.STYLE_CONCISE;
            dispatch_mod.applyOutputStyle(c.switcher, c.applied_prompt_setting, c.applied_output_style, c.sys_prompt_owned, c.sys_prompt, c.history, allocator, c.io, next) catch |e| {
                logger.warning("style toggle failed: {}", .{e});
                return "\x1b[2m[风格切换失败（详见日志）]\x1b[0m";
            };
            return if (std.mem.eql(u8, next, system_prompt_mod.STYLE_CONCISE))
                "\x1b[2m[输出风格: concise——结果优先，省略开场白/过程/复述（Ctrl+T 切回）]\x1b[0m"
            else
                "\x1b[2m[输出风格: default——完整叙述（Ctrl+T 切 concise）]\x1b[0m";
        }
    }.cb;
    // Ctrl+V 粘图的回调：按键只在 readLine 里触发，那时 tk.paste_ctx 已就绪。
    lineinput.on_paste_image = tk.onPasteImage;
    lineinput.on_paste_text = tk.onPastedText;
    // Writer setup
    var write_buf: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.initStreaming(stdout_file, io, &write_buf);
    const w = &file_writer.interface;
    // 退出归还终端挂成 defer（2026-12-17）：run 里两处提前 `return`（读输入出错、
    // Ctrl-D / 双击 Ctrl-C 退出）不经过函数末尾的显式调用。在 tty_guard 那两个
    // 兜底 defer 与 file_writer 之后声明 → 离开作用域时先于它们执行，兜底被
    // `tty_released` 短路（否则双重 pop，会连带弹掉终端里更早的协议栈条目）。
    defer releaseSessionTty(&tty_guard, &file_writer, &tty_released);
    // Turn-body transcript writer (P0-b mechanism): funnels every business
    // print through the live-region protocol — line-atomic ABOVE the
    // region while it is up, verbatim passthrough while it is down. A
    // direct write over the persistent input row (the diff-preview bug
    // class) becomes impossible; the region MECHANICS calls
    // (regionBegin/End/Freeze/Status, editorLiveKey) keep using `w`.
    var region_wr = lineinput.RegionWriter{ .real = w, .table_alloc = allocator };
    const ow = &region_wr.interface;
    // Ctrl+O 的回溯展开（2026-12-09 一期）：lineinput 打完切档反馈行后调它。
    verbose_expand_ctx = .{ .ow = ow, .fw = &file_writer };
    lineinput.on_verbose_expand = struct {
        fn cb() void {
            const x = verbose_expand_ctx orelse return;
            expandHiddenOutputs(x.ow);
            std.Io.File.Writer.flush(x.fw) catch {};
        }
    }.cb;

    // Reader setup
    var read_buf: [4096]u8 = undefined;
    var file_reader = std.Io.File.Reader.init(stdin_file, io, &read_buf);
    const r = &file_reader.interface;

    // Load settings
    const settings = config_mod.loadSettings(allocator, io) catch config_mod.Settings{};
    // 损坏的配置文件（2026-12-14，TODO P60 B6）：此前读不出来 / 解析不了的
    // settings 文件被静默整份忽略——里面的拒绝规则、询问规则、钩子全部不生效，
    // 没有任何提示。现在：醒目提示 + 挪成 .broken 备份（放在基线之前——挪完
    // 指纹才不会在第一个提示符触发一次假的热重载）；交互会话另按只读启动（见
    // current_mode 之后）。
    var forced_readonly = false;
    {
        const broken = config_mod.brokenSettingsFiles();
        if (broken.len > 0) {
            forced_readonly = true;
            for (broken) |bf| {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 配置文件 {s} {s}——本次启动没有应用它里面的任何设置（权限规则 / 钩子 / 模型等）。\x1b[0m\n", .{ bf.path, config_mod.brokenKindLabel(bf.kind) }) catch {};
            }
            if (config_mod.quarantineBrokenSettings(allocator, io) == broken.len) {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 已把它挪成 .broken 备份（同名已存在时带时间后缀）：照备份修好、改回原名后重启即恢复。\x1b[0m\n", .{}) catch {};
            } else {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 有没能挪走的（读不出来 / 刚被改动 / 目录只读）：它们还在原地，下次启动仍会报。\x1b[0m\n", .{}) catch {};
            }
        }
    }

    // Initialize model switcher
    var switcher = ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    // Session state
    var current_mode: auth.PermissionMode = switcher.settings.permission_mode;
    // 配置损坏的会话按只读启动（TODO P60 B6）：原本该生效的规则不在了，先别让
    // 它改东西。只动运行时（不写回设置）；用户 /mode 显式切换后不再强留。
    if (forced_readonly) {
        std.Io.Writer.print(w, "  \x1b[33m⚠ 本次会话按只读（plan）启动；确要写操作请 /mode 切换。\x1b[0m\n", .{}) catch {};
        current_mode = .plan;
    }
    _ = config_mod.refreshBaseline(allocator, io);
    var log = op_log.OperationLog.init(allocator);
    defer log.deinit();
    // Process-wide FileRead cache (repeat reads of unchanged files skip IO
    // and re-formatting); freshness is validated per read via stat.
    file_cache_mod.globalInit(allocator);
    defer file_cache_mod.deinitGlobal();
    // 项目根锚定：main.zig 已在横幅处初始化（含继承提示）；此处幂等兜底
    // （直接单测调用 repl.run 的形态）。
    if (zivroot.rootLen() == 0) zivroot.init(io);
    // T1(2026-11-22):traces 存量清理——每回合一文件默认开,只增不删
    // 是长期运行的唯一无界磁盘增长点;启动清一次,回合尾写后再清增量。
    {
        var prb: [std.fs.max_path_bytes]u8 = undefined;
        const n = decision_trace.pruneTraces(io, zivroot.sub(&prb, "traces"), decision_trace.TRACES_KEEP, allocator);
        if (n > 0) logger.info("traces pruned {d} (keep {d})", .{ n, decision_trace.TRACES_KEEP });
    }
    // T1.1 通知收件箱在启动期初始化——后续 waiter 线程的 pushNote 无
    // 惰性 init 竞争窗口。
    attachment.ensureInit();
    var fhist_buf: [std.fs.max_path_bytes]u8 = undefined;
    var fhist = file_history.FileHistoryState.init(allocator, try allocator.dupe(u8, zivroot.sub(&fhist_buf, "checkpoints")));
    // The /config snapshot cap used to be write-only — the state hardcoded
    // 100 and nothing read the setting.
    fhist.max_snapshots = switcher.settings.max_snapshots;
    defer fhist.deinit();
    var rollback_engine = rollback_mod.RollbackEngine.init(allocator, &fhist, &log);
    var message_count: usize = 0;

    // ──── Conversation history ────
    var history = std.ArrayList(llm.Message).empty;
    defer history.deinit(allocator);
    // Rewind-on-recall callback (2026-11-13, CC v2.1.73 parity): ↑ / Esc
    // taking back the newest unanswered message also removes it from the
    // conversation — restore-and-rewind in one step, no resubmit dupes.
    lineinput.takeback_ctx = @ptrCast(&history);
    lineinput.on_takeback = tk.onTakeback; // Phase C1：回调实现搬到 turn/takeback.zig

    // ──── Persistent memory (episodic tier, cross-session) ────
    var injected_count: usize = 0;
    var dotziv_buf: [std.fs.max_path_bytes]u8 = undefined;
    std.Io.Dir.cwd().createDirPath(io, zivroot.sub(&dotziv_buf, ".")) catch {};
    // Persistent diagnostics: the interactive-stderr mute hides every log
    // line in TUI mode, so gateway failures used to leave no trail at all.
    var logs_buf: [std.fs.max_path_bytes]u8 = undefined;
    logger.setLogFile(io, zivroot.sub(&logs_buf, "logs"));
    var mem_db: ?database_mod.Database = blk: {
        var memdb_buf: [std.fs.max_path_bytes]u8 = undefined;
        var db = database_mod.Database.init(allocator, zivroot.sub(&memdb_buf, "memory.db")) catch break :blk null;
        db.runMigrations() catch {
            // 并发启动的另一窗口可能正持写锁跑同一段迁移（图去重是
            // BEGIN IMMEDIATE 的全表事务，大图上能超过 2s 的 busy_timeout）：
            // 稍候重试一次再放弃——迁移失败 = 本会话记忆整体静默禁用，
            // 代价不成比例（2026-12-20）。迁移本身幂等，重跑无害。
            util_time.sleepMs(1500);
            db.runMigrations() catch {
                logger.warning("memory: migrations failed (still busy after retry), memory disabled", .{});
                db.deinit();
                break :blk null;
            };
        };
        break :blk db;
    };
    defer if (mem_db) |*db| db.deinit();
    // 用户层记忆库（2026-11-27 续批 #21）：跨项目的偏好放用户数据目录，与
    // 各项目的库分开。打不开（没有 HOME、目录只读）就是没有用户层——一切
    // 照旧只写项目层。声明在 mem_sys 之前：defer 后进先出，mem_sys 先释放
    // 语句缓存，库后关。
    var user_db: ?database_mod.Database = blk: {
        const dir = system_dirs_mod.dataDir(allocator) catch break :blk null;
        defer allocator.free(dir);
        system_dirs_mod.ensureDir(dir, io) catch break :blk null;
        const path = std.fs.path.join(allocator, &.{ dir, "memory.db" }) catch break :blk null;
        defer allocator.free(path);
        var db = database_mod.Database.init(allocator, path) catch break :blk null;
        db.runMigrations() catch {
            // 同上（2026-12-20）：先重试一次再弃用这一层。
            util_time.sleepMs(1500);
            db.runMigrations() catch {
                logger.warning("memory: user-tier migrations failed (still busy after retry), user tier disabled", .{});
                db.deinit();
                break :blk null;
            };
        };
        break :blk db;
    };
    defer if (user_db) |*db| db.deinit();
    // P3 session persistence: every turn boundary flushes new history into
    // .ziv/sessions.db; /resume brings a past conversation (blocks, model,
    // mode) back. Best-effort — the REPL runs fine without it.
    const sess_store: ?*session_store.SessionStore = blk: {
        var sessdb_buf: [std.fs.max_path_bytes]u8 = undefined;
        const store = session_store.SessionStore.open(allocator, zivroot.sub(&sessdb_buf, "sessions.db"), ".", switcher.modelName(), current_mode) orelse break :blk null;
        break :blk store;
    };
    defer if (sess_store) |st| {
        st.flush(history.items);
        st.markExit(false); // no-op when /quit/EOF already marked clean
        st.close();
    };
    // Crash recovery hint: a session row with no exit mark means the last
    // process died mid-conversation — surface it before the first prompt.
    if (sess_store) |st| {
        if (session_store.lastUncleanSession(allocator, &st.db, st.session_id) catch null) |unc| {
            defer {
                allocator.free(unc.model);
                allocator.free(unc.permission_mode);
                if (unc.first_line) |f| allocator.free(f);
            }
            if (unc.id != st.session_id) {
                std.Io.Writer.print(w, "  [检测到未正常退出的会话 #{d}（{s}…）— /resume 可恢复]\n\n", .{
                    unc.id,
                    unc.first_line orelse "(无消息)",
                }) catch {};
                std.Io.File.Writer.flush(&file_writer) catch {};
            }
        }
    }
    var mem_sys: ?memory_mod.MemorySystem = if (mem_db != null)
        memory_mod.MemorySystem.init(allocator, &mem_db.?)
    else
        null;
    defer if (mem_sys) |*ms| ms.deinit();
    tk.takeback_mem = if (mem_sys) |*ms| ms else null;
    tk.takeback_log = &log;
    // 接入用户层（库打不开时 hasUserStore() 为 false，写入回落项目层）。
    if (mem_sys) |*ms| {
        if (user_db) |*udb| ms.attachUserStore(udb);
    }
    // 向量索引对版（2026-12-11）：嵌入算法 2026-12-10 改过，老库里的向量是旧
    // 算法算的——/memory search 的"相近"读的就是它们，余弦不可比。启动时重建一次。
    if (mem_sys) |*ms| _ = memory_ops.reindexVectorsIfNeeded(ms);
    // Semantic tier: the knowledge graph shares the memory database.
    var kgraph: ?knowledge_graph.KnowledgeGraph = if (mem_db != null)
        knowledge_graph.KnowledgeGraph.init(allocator, &mem_db.?)
    else
        null;
    defer if (kgraph) |*g| g.deinit(); // finalize cached stmts before db close
    // 知识图谱快照（2026-12-11，KnowledgeGraph 工具读它）：启动冻一份，之后
    // 有新事实落库（图谱跟着写）时在提示符处重建——那时没有回合在飞。
    knowledge_graph_tool.refresh(allocator, if (kgraph) |*g| g else null);
    defer knowledge_graph_tool.clear(allocator);
    // 记忆行快照（MemorySearch 工具的读源，2026-12-11）：行变过才重建。
    memory_search_tool.refreshIfNeeded(allocator, if (mem_sys) |*ms| ms else null);
    defer memory_search_tool.clear(allocator);

    // "已有事实"清单要在这次补提**起跑之前**建好（2026-12-11 真模型核对）：
    // 启动时这次补提就是"下次启动提取上次会话"的主路径，清单空着模型没法
    // 回抄 supersedes——循环顶那次刷新（下方）来得太晚，提示词里一直是空的。
    if (mem_sys) |*ms| memory_ops.refreshExistingPromptIfNeeded(allocator, ms);

    // 延迟提取（2026-11-10）：上次退出存档的会话转录在后台补提（LLM），
    // 结果经 .reply 文件交接，提示符循环顶落库——启动零延迟。
    if (mem_db != null) {
        if (memory_ops.backgroundLlmConfig(allocator, &switcher)) |cfg| {
            // 修复批 C4：无 key / 无后端的配置不可能跑模型提取——不 spawn
            //（此前每轮循环都起一个立即退出的线程），直接释放快照。
            if (memory_ops.llmExtractionPossible(cfg)) {
                memory_ops.spawnPendingExtraction(cfg, allocator, io);
            } else {
                var c2 = cfg;
                c2.deinit(allocator);
            }
        }
        // 记忆健康信号（2026-12-10）：积压里有一直在失败重试的、或有存档放了
        // 超过一天还没提的——启动时说一次。此前提取静默失效了 27 天没人发现。
        {
            const bl = memory_ops.pendingBacklog(allocator, io);
            const stale = if (bl.oldest_ms) |ms| util_time.nowMillis() - ms > 24 * 3600 * 1000 else false;
            if (bl.retrying > 0 or bl.gave_up > 0 or (bl.archives > 0 and stale)) {
                var buf: [320]u8 = undefined;
                const line = memory_ops.backlogLine(&buf, bl, util_time.nowMillis()) orelse "";
                std.Io.Writer.print(w, "  \x1b[2m[{s}——后台提取恢复后会自动补提]\x1b[0m\n", .{line}) catch {};
            }
        }
    }

    // ──── P3: runtime layer — typed event bus + cron (main-thread exec) ────
    // Threading contract: the cron scheduler thread never runs task code, it
    // just queues due indices which the loop-top drain executes here (SQLite
    // THREADSAFE=2 rule). emit 本身任意线程可调（2026-12-11 起环有锁：agent_dispatch
    // 在工具线程上报子代理的成败），但碰库的处理器只会挂在主线程的 emit 上。
    var evbus = task_mod.EventBus.init(allocator);
    defer evbus.deinit();
    var monitor = runtime_monitor.RuntimeMonitor.init(allocator);
    // Live stats the health check reads (updated in the main loop below).
    var live_llm_calls = std.atomic.Value(u32).init(0);
    var live_llm_429s = std.atomic.Value(u32).init(0); // real 429s → monitor rule
    var live_llm_neterrs = std.atomic.Value(u32).init(0); // 网络类失败 → monitor 的网络规则（2026-12-11）
    var live_est_tokens = std.atomic.Value(u32).init(0);
    monitor.setLiveStats(&live_llm_429s, &live_est_tokens);
    // Test hook: ZIV_CRON_SCALE=60 compresses the timeline (81.5min → ~82s)
    // so scheduled maintenance is observable in a smoke run.
    var cron_scale: u64 = 1;
    // π hours ≈ 3.14h — the roadmap's π-period graph scan cadence.
    const graph_scan_interval_ms: i64 = @intFromFloat(math_mod.constants.PI * 60.0 * 60.0 * 1000.0);
    if (env.get("ZIV_CRON_SCALE")) |v| {
        if (std.fmt.parseInt(u64, v, 10)) |s| {
            if (s >= 1) cron_scale = s;
        } else |_| {}
    }
    var decay_ctx = memory_ops.MemoryDecayCtx{ .mem = if (mem_sys) |*ms| ms else null };
    var health_ctx = memory_ops.HealthCtx{
        .monitor = &monitor,
        .bus = &evbus,
        .w = w,
        .ow = ow,
        .file_writer = &file_writer,
        .switcher = &switcher,
        .llm_429s = &live_llm_429s,
        .est_tokens = &live_est_tokens,
        .llm_neterrs = &live_llm_neterrs,
        .mem = if (mem_sys) |*ms| ms else null,
    };
    var cron = task_mod.CronScheduler.init(allocator);
    defer cron.deinit();
    cron_ptr = &cron;
    defer cron_ptr = null;
    if (mem_db != null) {
        cron.addTask(.{
            .name = "memory_decay",
            .interval_ms = task_mod.cron.CronScheduler.MEMORY_DECAY_INTERVAL / cron_scale,
            .last_run = std.atomic.Value(i64).init(0),
            .enabled = std.atomic.Value(bool).init(true),
            .task_fn = memory_ops.memoryDecayTask,
            .ctx = @ptrCast(&decay_ctx),
        }) catch {};
    }
    cron.addTask(.{
        .name = "health_check",
        .interval_ms = task_mod.cron.CronScheduler.HEALTH_CHECK_INTERVAL / cron_scale,
        .last_run = std.atomic.Value(i64).init(0),
        .enabled = std.atomic.Value(bool).init(true),
        .task_fn = memory_ops.healthCheckTask,
        .ctx = @ptrCast(&health_ctx),
    }) catch {};
    // P5 π 周期图谱扫描：启动即扫一次（/knowledge 立即有数据），此后
    // 每 π 小时刷新孤立节点/断边报告。last_run 置为当前时刻，避免 cron
    // 启动后 200ms 内立刻把刚扫完的图谱再扫一遍。
    var graph_scan_ctx = memory_ops.GraphScanCtx{ .kg = if (kgraph) |*g| g else null };
    memory_ops.runGraphScan(if (kgraph) |*g| g else null);
    cron.addTask(.{
        .name = "graph_scan",
        .interval_ms = graph_scan_interval_ms,
        .last_run = std.atomic.Value(i64).init(util_time.nowMillis()),
        .enabled = std.atomic.Value(bool).init(true),
        .task_fn = memory_ops.graphScanTask,
        .ctx = @ptrCast(&graph_scan_ctx),
    }) catch {};
    cron.start() catch logger.warning("cron: scheduler unavailable", .{});

    // MCP (T3/T4/M6): mcp.json config + live stdio sessions. Tools are
    // bridged into the runtime registry as mcp__<server>__<tool> on connect.
    var mcp_cfg = mcp_mod.config.McpConfig.init(allocator, io);
    defer mcp_cfg.deinit();
    mcp_cfg.load();
    // mcp_sessions 随运行时注册表声明（见下 reg 处）：退出收尾要摘桥，得拿着 reg。

    // Skills (T7/T8): SKILL.md packs from ~/.config/ziv/skills + ./.ziv/skills.
    var skill_loader = skills_mod.loader.SkillLoader.init(allocator, io);
    defer skill_loader.deinit();
    skill_loader.load();
    if (skill_loader.skills.items.len > 0) {
        logger.info("skills: {d} loaded", .{skill_loader.skills.items.len});
    }

    // Add system prompt as first message, appending cross-session memories
    // recovered from .ziv/memory.db (most recent first, token-budgeted).
    // The runtime build embeds the current date/time so date questions don't
    // cost a Bash round trip; on build failure fall back to the static prompt.
    var sys_prompt_owned = system_prompt_mod.buildSystemPrompt(allocator, switcher.settings.system_prompt, switcher.settings.output_style) catch null;
    defer if (sys_prompt_owned) |sp| allocator.free(sp);
    var sys_prompt: []const u8 = sys_prompt_owned orelse system_prompt_mod.default_system_prompt;
    // What the baked history[0] prompt was built from — /config and the
    // settings hot reload compare against it to know when to rebuild.
    var applied_prompt_setting: ?[]const u8 = switcher.settings.system_prompt;
    var applied_output_style: []const u8 = switcher.settings.output_style;
    // 工具输出显示档（2026-12-09 三态）：settings → 进程级原子。启动时
    // 应用一次；热重载同点同步（见下方 fingerprint 分支）。
    turn_tools.tool_display.store(@backingInt(turn_tools.displayLevelFromSetting(switcher.settings.tool_output_display)), .monotonic);
    var memory_block: ?[]u8 = null;
    defer if (memory_block) |mb| allocator.free(mb);
    // T1.3 topic-drift re-anchor state: baseline = the topic vector the
    // CURRENT memory block was ranked for (adopted from the first 3 user
    // turns); a live-topic cosine below 1/φ (≈0.618) re-ranks the block
    // around the new topic — at most once per session (prompt-cache
    // friendly) and only when a block exists to re-rank.
    var mem_topic_baseline: ?[]f32 = null;
    defer if (mem_topic_baseline) |v| allocator.free(v);
    var mem_block_rebuilt = false;
    // 现有记忆块是"第几批落库的事实"之后建的（memory_ops.landedFactSeq）：序号
    // 变了 = 有新事实入库、块里还没有 → 提示符处重排一次（见下方 collect 之后）。
    var mem_block_fact_seq: u64 = memory_ops.landedFactSeq();
    // 图谱快照对应"第几批落库的事实"（applyLlmExtraction 写图谱）。
    var kgraph_snap_seq: u64 = memory_ops.graphSeq();
    // P6-③ + F1: per-question code context text (index-backed). NEVER enters
    // history — injected as an ephemeral request tail (turn_overlay.codeContextOverlay)
    // so persisted bytes stay identical across requests and the gateway
    // prefix cache survives question changes. Rebuilt only when the raw
    // snippets differ; freed/nil when the index has no fresh hits.
    var code_block: ?[]u8 = null;
    defer if (code_block) |cb| allocator.free(cb);
    // B5（2026-11-15）：请求尾注的最终合成文本 = 代码上下文（可选）+
    // 会话读迹清单（可选）。每个提示符重建并冻结——回合内字节恒定的
    // F1 契约不变；turn_overlay.codeContextOverlay 与校准分母都消费这一份。
    var overlay_text: ?[]u8 = null;
    defer if (overlay_text) |ot| allocator.free(ot);
    // 请求尾注的追加段（2026-11-27 记忆修复批次 #10）：按问题检索到的相关
    // 记忆，提示符处重建、回合内冻结（F1）。会话笔记的回显在 agent 循环里
    // 每次迭代现取（修复批 B8），不在这里。
    var related_text: ?[]u8 = null;
    defer if (related_text) |rt| allocator.free(rt);
    // F2（2026-11-15）：字符估算 ↔ 网关实测的会话校准系数（1.0 = 未校
    // 准）。每个响应后用 usage.input_tokens 更新；压力梯子读
    // applyCalibration(est_ctx, token_calib)。
    var token_calib: f64 = 1.0;
    // T8: plan-file anchor — .ziv/plan.md summarized into the system
    // prompt (own 150-token budget), refreshed by content fingerprint.
    var plan_block: ?[]u8 = null;
    defer if (plan_block) |pb| allocator.free(pb);
    var plan_raw_last: ?[]u8 = null;
    defer if (plan_raw_last) |pr| allocator.free(pr);
    // T4.2: key-facts block distilled by every compaction — survives
    // truncation in the system prompt (≤200 tokens).
    var facts_block: ?[]u8 = null;
    defer if (facts_block) |f| allocator.free(f);

    // 记忆首注状态（2026-11-27 记忆修复批次 #8/#9）。记忆块不再在启动时建，
    // 推迟到第一条真实消息（见下方 injectMemoryBlock 调用点与上面的说明）。
    // /clear 把 mem_injected 复位——下一条消息按新话题重新注入。
    var mem_injected = false;
    // 已进记忆块的条目 id：按问题检索（请求尾注）拿它去重，块里有的不再重复。
    var mem_block_ids: std.ArrayList([16]u8) = .empty;
    defer mem_block_ids.deinit(allocator);
    // Skill manifest: one line per skill, budgeted (bodies load on invoke).
    var skill_manifest: ?[]u8 = null;
    defer if (skill_manifest) |m| allocator.free(m);
    skill_manifest = skill_loader.buildManifest(allocator, 300) catch null;
    // Completion catalog tail: skills are invocable commands (/<name>) —
    // push them into the line editor for the popup + syntax coloring.
    // (Re-pushed on every /skill reload; see dispatch.)
    skill_loader.pushToPopup();
    // Project rules (ziv.md single source — global + project layers, each
    // with its own budget; generated on demand from AGENTS.md/CLAUDE.md,
    // see rules/ziv_md.zig). Loaded AFTER the manifest so the block order
    // matches what appendSystemBlock produces on hot reload.
    var rules_state = rules_mod.loadStartup(allocator, io, true);
    defer rules_mod.freeRulesState(allocator, &rules_state);
    if (rules_state.generated_path) |gp| {
        try std.Io.Writer.print(w, "  [已生成 {s} —— 整合自外来规则文件（AGENTS.md/CLAUDE.md），此后以 ziv.md 为准；/agents 查看管理]\n", .{gp});
        try std.Io.File.Writer.flush(&file_writer);
    }
    var rules_text: ?[]u8 = rules_mod.buildBlockText(allocator, &rules_state);
    defer if (rules_text) |rt| allocator.free(rt);
    var rules_fp_last = rules_mod.fingerprint(io);
    if (rules_text) |rt| {
        logger.info("rules: injected ~{d} tokens (global={s} project={s})", .{
            tokens_mod.estimateTokens(rt),
            if (rules_state.global != null) "y" else "n",
            if (rules_state.project != null) "y" else "n",
        });
    }
    const sys_block_count: usize = 1 + @as(usize, @intFromBool(memory_block != null)) + @as(usize, @intFromBool(skill_manifest != null)) + @as(usize, @intFromBool(rules_text != null));
    var sys_blocks = try allocator.alloc(llm.ContentBlock, sys_block_count);
    sys_blocks[0] = .{ .text = sys_prompt };
    var sys_i: usize = 1;
    if (memory_block) |mb| {
        sys_blocks[sys_i] = .{ .text = mb };
        sys_i += 1;
    }
    if (skill_manifest) |sm| {
        sys_blocks[sys_i] = .{ .text = sm };
        sys_i += 1;
    }
    if (rules_text) |rt| sys_blocks[sys_i] = .{ .text = rt };
    try history.append(allocator, .{
        .role = .system,
        .content = sys_blocks,
        .timestamp = util_time.nowMillis(),
    });
    // 环境块（2026-12-08 效率批 A，tools/env_context.zig）：工作目录 / OS 与
    // shell / 项目类型与测试命令 / 目录树快照 / git 状态，作为 system 消息的
    // 末块。模型此前拿不到任何环境信息——每跑先探查一轮，还有一跑自己给
    // Bash 填了 working_directory "/home" 后全盘 find（178 s）。
    // 声明在 history 之后：defer 先于 history.deinit 释放文本（同 plan_block）。
    var env_block: ?[]u8 = null;
    defer if (env_block) |eb| allocator.free(eb);
    var env_git: env_context.GitState = .none;
    var env_git_slow = false;
    {
        const snap = env_context.build(allocator, io);
        env_block = snap.text;
        env_git = snap.git;
        env_git_slow = snap.git_slow;
        if (env_block) |eb| {
            if (!turn_history.appendSystemBlock(&history, allocator, eb)) {
                allocator.free(eb);
                env_block = null;
            }
        }
    }

    // Session token tracking
    var total_input_tokens: u64 = 0;
    var total_cached_tokens: u64 = 0; // M3.1：网关前缀缓存命中累计（/stats）
    var total_output_tokens: u64 = 0;
    // Time-to-first-token（2026-12-01 效率观测）：每个流式成功响应记一次，
    // /stats 显示均值与最近值——感知延迟的大头就在这里。
    var ttft_sum_ms: u64 = 0;
    var ttft_samples: u32 = 0;
    var ttft_last_ms: i64 = -1;
    // 思考 token 累计（2026-12-06）：/stats 的 Reasoning 行——优化/写功能类
    // 任务里它占输出的九成以上，是"时间去哪了"的第一指标。
    var total_reasoning_tokens: u64 = 0;

    // 工具 / 报错窗口计数：/diagnose 的实测指标，对话边界清零。
    // （独立的反思引擎 2026-12-11 并入提取——教训由提取顺带产出，见 EXTRACT_INSTRUCTION。）
    var window_tools: u32 = 0;
    var window_errors: u32 = 0;

    // M8-deep: live decision trace — one trace per user query, steps added
    // at each real agent-loop decision point; /diagnose reads it.
    var live_trace: ?decision_trace.DecisionTrace = null;
    defer if (live_trace) |*t| t.deinit();

    // Runtime tool registry (M1): built-ins + (later) MCP dynamic tools.
    // Everything downstream — /tools, /run, agent loop, orchestration —
    // reads this one list.
    var reg = runtime_registry.RuntimeRegistry.init(allocator);
    defer reg.deinit();

    // MCP 会话列表（接在 reg 之后声明：它的 defer 先于 reg.deinit 跑——摘桥时
    // 注册表得还活着）。这里的 shutdownSessions 只是兜底：三条退出路径（/quit、
    // Ctrl-D / 双击 Ctrl-C、读输入出错）都在 Goodbye 之前显式调过，走到这里时
    // 列表通常已空（2026-12-30；此前它是唯一的断连点，排在最后跑，子进程成孤儿）。
    var mcp_sessions = std.ArrayList(*mcp_mod.session.McpSession).empty;
    defer {
        mcp_connect.shutdownSessions(&mcp_sessions, &reg, io);
        mcp_sessions.deinit(allocator);
    }

    // AskUserQuestion: hand the stub the live REPL reader/writer so "ask
    // the user" actually asks (it used to return "(Awaiting user response)"
    // and the model kept going on a fabricated answer). Attached before any
    // defs cache is built.
    var ask_ctx = turn_ask.AskUserCtx{ .r = r, .w = w, .ow = ow, .file_writer = &file_writer };
    for (reg.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.def.name, "AskUserQuestion")) {
            entry.def.execute_ctx_fn = turn_ask.askUserExecute;
            entry.def.execute_ctx = @ptrCast(&ask_ctx);
        }
        // ToolSearch（2026-12-16）：把运行时注册表交给它——搜的是当前真有的工具
        // （含 agent 与 mcp__*），不再是内置静态表。
        if (std.mem.eql(u8, entry.def.name, "ToolSearch")) {
            entry.def.execute_ctx_fn = @import("tools/tool_search.zig").executeCtx;
            entry.def.execute_ctx = @ptrCast(&reg);
        }
    }

    // T9.1 plan 出环门：plan 模式下模型可调 plan_approve 呈批；批准后
    // 在工具体里镜像 /mode 切换链（模式+落盘+指纹重置）。
    var plan_approve_ctx = turn_ask.PlanApproveCtx{
        .ask = &ask_ctx,
        .current_mode = &current_mode,
        .switcher = &switcher,
        .io = io,
        .bus = &evbus, // 批准 → solution_selected 事件（2026-12-11）
    };
    for (reg.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.def.name, "plan_approve")) {
            entry.def.execute_ctx_fn = turn_ask.planApproveExecute;
            entry.def.execute_ctx = @ptrCast(&plan_approve_ctx);
        }
    }

    // T6.3: register the parallel-subagent dispatch tool. ctx holds the live
    // switcher (source) and re-reads model/backend/key/rules/budget at every
    // dispatch; workers build their OWN provider per job from that snapshot.
    var dispatch_ctx = agent_dispatch.DispatchCtx{
        .alloc = allocator,
        .io = io,
        .tools = &reg,
        // 活的模型状态：下面的 backend / model / key / base_url / 规则 / 预算
        // 只是启动时的初值，每次派发入口从它重读（2026-12-15）。
        .source = &switcher,
        .concurrency = &switcher.settings.subagent_concurrency,
        .bus = &evbus,
        .history = &history, // M4 fork：只读借用（dispatch 期间主线程阻塞在此）
        .backend = switcher.backend,
        .model = switcher.modelName(),
        .api_key = switch (switcher.backend) {
            .openai => switcher.settings.api_keys.openai,
            .claude => switcher.settings.api_keys.anthropic,
            .ollama => null,
        },
        .base_url = switch (switcher.backend) {
            .openai => switcher.settings.api_keys.openai_base_url,
            .claude => switcher.settings.api_keys.anthropic_base_url,
            .ollama => null,
        },
        .ollama_host = switcher.settings.api_keys.ollama_host,
        // 子代理输出预算与主会话同源（思考型模型的思考 token 计入
        // 输出预算——见 subagent.zig response_budget 注释）。
        .response_budget = switcher.settings.max_tokens,
        // 全能力素材（write:true 用）：模式指针热切换实时生效；规则切片
        // 指向 settings（retired 不释放，生命周期安全）。auto / default 下带写
        // 权限的派发先过权限门问用户；批准后这一次按 accept_edits 走，没批准
        // 时 auto 降为 default（2026-12-14，TODO P60 B5）。
        .perm_mode = &current_mode,
        .allow_rules = switcher.settings.allow_rules,
        .deny_rules = switcher.settings.deny_rules,
        .ask_rules = switcher.settings.ask_rules,
        // 子代理与主循环同一套强度策略（llm/effort.zig）：传指针，dispatch
        // 时才读当前档（同上面的 concurrency）——会话中途 /effort 换档，下
        // 一次 dispatch 就跟上。启动时解析一次的旧做法只改得到主循环。
        .effort_setting_text = &switcher.settings.reasoning_effort,
    };
    // 「当前网关不支持 reasoning_effort」的提示整个会话只打一次（回合循环
    // 里读；见那里的注释）。
    var effort_notice_shown = false;
    // T6.4 status: the subagent dispatch tool is ENABLED by default
    // (2026-11-04). The old "intermittent hang after an agent-tool turn"
    // was root-caused on 2026-10-30 (TODO P38): the gateway occasionally
    // accepts a request and then never answers, and the provider layer had
    // no timeout — the dynamic-tool path itself was exonerated. Every LLM
    // request is now guarded by the stall watchdog (util/llm_watchdog.zig,
    // default 180s idle — pushed forward by every received byte since
    // 2026-11-05, ZIV_LLM_TIMEOUT_MS), and the default-on E2E
    // re-validation ran both shapes against a real mock gateway
    // (tests/agent_e2e.zig): happy fan-out AND the P38 stall (gateway
    // accepts, never answers → watchdog kills → fail-fast retry fails →
    // dispatch still returns merged output, bounded). Opt OUT with
    // ZIV_AGENT_TOOL=0 / false.
    const agent_tool_enabled = blk: {
        const v = env.get("ZIV_AGENT_TOOL") orelse break :blk true;
        break :blk !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false"));
    };
    if (agent_tool_enabled) reg.registerDynamic(
        "agent",
        "Run 1-10 focused subagents in parallel and get their merged reports. Default is READ-ONLY (research/verification fan-out). Set 'write':true to let them edit files: the user is asked first (auto/default modes); once granted, file reads/writes are allowed for this dispatch while shell commands and other confirm-tier operations stay denied (headless); write dispatches run serially. File changes made by write-enabled subagents are NOT snapshotted — /rewind cannot undo them, so rely on git. Each subagent has its own context. Optional: 'tools' narrows what each subagent may use; 'fork' makes them inherit the recent conversation tail (~16K tokens); 'max_turns' caps turns (1-16).",
        "{\"type\":\"object\",\"properties\":{\"tasks\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"1-10 self-contained task descriptions\"},\"tools\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional tool-name whitelist for every subagent (narrows only)\"},\"fork\":{\"type\":\"boolean\",\"description\":\"Inherit the recent conversation tail (~16K tokens) instead of starting fresh\"},\"write\":{\"type\":\"boolean\",\"description\":\"Lets subagents edit files: the user is asked first; once granted, file writes are allowed for this dispatch (shell commands and other confirm-tier operations stay denied); forces serial execution. Changes are not snapshotted (/rewind cannot undo them). Default false = read-only\"},\"max_turns\":{\"type\":\"integer\",\"description\":\"Per-subagent turn cap (1-16, default 16)\"}},\"required\":[\"tasks\"]}",
        agent_dispatch.executeWithCtx,
        @ptrCast(&dispatch_ctx),
        false,
        false,
    ) catch |e| logger.warning("agent tool registration failed: {}", .{e});

    // MCP 自动连接（2026-11-10）：配置了就连——不该让人再敲 /mcp connect。
    // ZIV_MCP_AUTOSTART=0 或 settings.mcp_autostart=false 关闭。失败只记
    // 日志不打断启动（网关类工具离线是常态）。握手走短预算（默认 3s，
    // ZIV_MCP_AUTOSTART_TIMEOUT_MS 可调）：这里拖住的是每次冷启动，一个
    // 挂起的 server 不配罚全体用户 20s（实测修复前 20.7s 才出提示符）。
    if (switcher.settings.mcp_autostart and env_flag_off("ZIV_MCP_AUTOSTART") == false) {
        const autostart_timeout: u32 = blk: {
            const v = env.get("ZIV_MCP_AUTOSTART_TIMEOUT_MS") orelse break :blk 3000;
            break :blk std.fmt.parseInt(u32, v, 10) catch 3000;
        };
        for (mcp_cfg.servers.items) |*entry| {
            if (!entry.enabled) continue;
            mcp_connect.connectMcpServer(entry, &mcp_sessions, &reg, allocator, io, w, &file_writer, autostart_timeout, switcher.settings.mcp_trust_readonly_hint) catch |err| {
                logger.warning("mcp autostart {s}: {}", .{ entry.name, err });
            };
        }
    }

    // Consecutive-denial watchdog (designed anti-loop for dont_ask/auto
    // modes): after N denials in a row, say so instead of silently
    // starving the agent.
    var denial_state = denial_tracker_mod.DenialTracker.init(5);

    // Input history for the line editor (up/down navigation).
    var input_history: std.ArrayList([]u8) = .empty;
    defer {
        for (input_history.items) |h| allocator.free(h);
        input_history.deinit(allocator);
    }
    // Last submitted input — the Esc-recall source (interrupt or short
    // window after submit). Owned here; lineinput only borrows it.
    var last_sent: ?[]u8 = null;
    defer if (last_sent) |ls| allocator.free(ls);
    // Cross-session: ↑-recall survives restarts. Without this a fresh ziv
    // shows no history (the magenta recall styling silently did nothing)
    // until the user submits a new line — reported as "feature broken".
    input_history_mod.loadInputHistory(allocator, io, &input_history);

    try std.Io.Writer.writeAll(w,
        \\Type your message (or /help for commands):
        \\
    );
    try std.Io.File.Writer.flush(&file_writer);

    // P4: a message queued during generation (Enter pressed mid-stream)
    // that never hit a tool-round injection point auto-sends as the next
    // turn — the main loop consumes it instead of calling readLine.
    var auto_submit: ?[]u8 = null;
    // T5.2 Stop 钩子连续续跑计数（用户真实输入时重置）。
    var stop_hook_continues: u8 = 0;

    // T3.2 ScheduleWakeup：模型自定时唤醒（one-shot，auto_submit 触发
    // 回合）。注册即主线程串行（neverConcurrencySafe）+ 子代理拉黑
    // （subagent.zig deny_tools）→ addTask 只在主线程调用（RPN 210 缓解）。
    var wakeup_ctx = schedule_wakeup.WakeupCtx{
        .sched = &cron,
        .auto_submit = &auto_submit,
        .alloc = allocator,
    };
    reg.registerDynamic(
        "ScheduleWakeup",
        "Schedule a one-shot wakeup for this session: after the delay the model continues autonomously with the given prompt (use for polling external work like CI, deploys, long builds — instead of idling). One pending wakeup at a time (a new call replaces it); session-scoped, not persisted",
        "{\"type\":\"object\",\"properties\":{\"delay_seconds\":{\"type\":\"integer\",\"description\":\"Seconds until wakeup (60-3600, clamped)\"},\"prompt\":{\"type\":\"string\",\"description\":\"The prompt to continue with when the wakeup fires (1-2000 chars)\"}},\"required\":[\"prompt\"]}",
        schedule_wakeup.scheduleWakeupExecute,
        @ptrCast(&wakeup_ctx),
        false,
        // read_only：只碰内存/时间。plan 模式放行（轮询正是自主场景）、
        // default 免询问——曾与并发标志合用导致两处全被锁死。
        true,
    ) catch |e| logger.warning("ScheduleWakeup registration failed: {}", .{e});

    // ToolRecall（2026-11-27 记忆修复批次 #14）：模型按编号取回本会话任意一次
    // 工具输出的全文。历史里只有截到 16 KiB 的副本，压缩后更只剩 512 B 的
    // 头；全文一直在操作日志里（会话级内存），此前没有任何取回通道——
    // /history 只列工具名，/last 只留最近 8 条各 8 KiB 且模型读不到。
    // 只读、可并发：日志只在回合之间由主线程追加（finishToolCall），工具
    // 批次进行中没有写入方。
    reg.registerDynamic("ToolRecall", tool_recall_mod.DESCRIPTION, tool_recall_mod.SCHEMA, tool_recall_mod.execute, @ptrCast(&log), true, true) catch |e| logger.warning("ToolRecall registration failed: {}", .{e});

    // Ctrl+T style toggle goes live once every var it touches exists.
    style_toggle_ctx = .{
        .switcher = &switcher,
        .applied_prompt_setting = &applied_prompt_setting,
        .applied_output_style = &applied_output_style,
        .sys_prompt_owned = &sys_prompt_owned,
        .sys_prompt = &sys_prompt,
        .history = &history,
        .io = io,
    };
    var paste_ctx_storage = tk.PasteCtx{ .switcher = &switcher, .io = io, .alloc = allocator, .w = w };
    tk.paste_ctx = &paste_ctx_storage;

    // T5.2 SessionStart 钩子：启动完成后触发。先装一次配置——首轮
    // loop-top 的 setConfig 要到第一次用户输入后才跑，不预装则首启
    // 的 SessionStart 永远没有钩子可执行。
    hooks_mod.setConfig(.{
        .pre = switcher.settings.hooks_pre,
        .post = switcher.settings.hooks_post,
        .stop = switcher.settings.hooks_stop,
        .pre_compact = switcher.settings.hooks_pre_compact,
        .session_start = switcher.settings.hooks_session_start,
    });
    hooks_mod.sessionStartHook(allocator, io);

    while (true) {
        // Turn boundary: persist whatever the finished turn appended (one
        // transaction per turn — roadmap P3 "每轮结束原子追加").
        if (sess_store) |st| st.flush(history.items);

        // 延迟提取回收（2026-11-10）：上次会话的后台补提结果在此落库
        // （主线程 DB 写；一次一份，小步走）。
        // 同步档超时后被弃的提取（第三轮复审 I-1）：线程收尾了的在这里回收。
        memory_ops.reapAbandonedExtractions(allocator);
        if (mem_sys) |*ms| {
            memory_ops.collectPendingExtraction(ms, if (kgraph) |*g| g else null, &evbus, w, allocator, io);
            // 上次会话的提取刚入库（2026-12-10）：记忆块按新库重排——此时没有
            // 请求在飞，改写 system 消息只影响下一条消息的前缀缓存。每会话至多
            // 一次，与漂移重排共用名额（mem_block_rebuilt）。
            memory_ops.applyForgetRequests(ms, w);

            memory_ops.refreshExistingPromptIfNeeded(allocator, ms);
            // 记忆行快照：上面刚有删除 / 落库的话在这里重建（工具读的是它）。
            memory_search_tool.refreshIfNeeded(allocator, ms);
            // MemorySearch 查到的行续期：块外的行只有这条路会用到了它们，
            // 不续期的话每回合都要查的那几条满 30 天就被清理掉。
            if (memory_search_tool.takeTouched(allocator)) |hits| {
                defer allocator.free(hits);
                // 绝大多数循环没有命中：不为一次空转去读一遍库。
                if (hits.len > 0) {
                    var hit_arena = std.heap.ArenaAllocator.init(allocator);
                    defer hit_arena.deinit();
                    if (ms.retrieveTiersArena(hit_arena.allocator(), 1000)) |entries| {
                        for (hits) |id| ms.touchAmong(entries, id);
                    } else |_| {}
                }
            } else |_| {}
            if (memory_ops.graphSeq() != kgraph_snap_seq) {
                kgraph_snap_seq = memory_ops.graphSeq();
                knowledge_graph_tool.refresh(allocator, if (kgraph) |*g| g else null);
            }
            if (!mem_block_rebuilt and memory_block != null and memory_ops.landedFactSeq() != mem_block_fact_seq) {
                if (turn_history.topicVectorOfLastUserTurns(&history, allocator)) |cur| {
                    defer allocator.free(cur);
                    if (reRankMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, cur, allocator)) {
                        mem_block_rebuilt = true;
                        mem_block_fact_seq = memory_ops.landedFactSeq();
                        logger.info("memory: block re-ranked — facts from the previous session landed", .{});
                        std.Io.Writer.print(w, "  \x1b[2m[上次会话学到的新记忆已并入本会话的记忆块（{d} 条）]\x1b[0m\n", .{injected_count}) catch {};
                    }
                }
            }
            // B2（2026-11-22）：补位 spawn——上一份 worker 结束后此处取
            // 下一份，会话期间逐步清积压（busy 闸防重；仅主线程调用）。
            if (memory_ops.backgroundLlmConfig(allocator, &switcher)) |cfg| {
                // 同上（修复批 C4）：不可能跑就不起线程。
                if (memory_ops.llmExtractionPossible(cfg)) {
                    memory_ops.spawnPendingExtraction(cfg, allocator, io);
                } else {
                    var c2 = cfg;
                    c2.deinit(allocator);
                }
            }
        }
        // 钩子异常的可见提示（2026-12-14，TODO P60 B2）：PreToolUse 超时 / 起不来 /
        // 非 2 的非零退出都是放行——语义不变，但此前只有 ziv.log 里有一行。钩子
        // 可能在工具线程上跑，所以由这里（提示符循环顶、主线程）统一打印。
        // （2026-12-15 起队列带标签：MCP 的超时 / 自动重连结果也从这里出。）
        if (hooks_mod.takeNotices(allocator)) |lines| {
            for (lines) |n| {
                std.Io.Writer.print(w, "\x1b[33m[{s}] {s}\x1b[0m\n", .{ n.tag, n.text }) catch {};
            }
            hooks_mod.freeNotices(allocator, lines);
        }

        // Hot-reload: a settings file changed on disk since the last prompt
        // (external edit) → reload everything and resync the live permission
        // mode. Own saves refresh the baseline, so this never fires for them.
        const settings_fp = config_mod.settingsFingerprint(allocator, io);
        if (settings_fp != config_mod.hot_reload_baseline) {
            config_mod.hot_reload_baseline = settings_fp;
            if (config_mod.loadSettings(allocator, io)) |fresh| {
                // 会话中途改坏的配置文件（重载时才发现）：**这一轮不应用**——
                // 应用了的话，那份文件里的规则、钩子、模型、key 当场消失（审查
                // 发现：提示写的是"沿用之前的设置"，实际却换了）。不挪文件
                // （可能只是编辑器写到一半）；用户修好之后文件再变，下一次重载
                // 才应用。基线已经更新，不会反复报。
                if (config_mod.brokenSettingsFiles().len > 0) {
                    for (config_mod.brokenSettingsFiles()) |bf| {
                        std.Io.Writer.print(w, "  \x1b[33m⚠ 配置文件 {s} {s}——这次没有重新加载设置，仍沿用之前的；修好它之后才会应用。下次启动它会被挪成 .broken。\x1b[0m\n", .{ bf.path, config_mod.brokenKindLabel(bf.kind) }) catch {};
                    }
                    try std.Io.File.Writer.flush(&file_writer);
                } else {
                    const old_model = switcher.modelName();
                    model_switcher.applyReloadedSettings(&switcher, fresh);
                    // 配置损坏后被迫只读的会话：用户没有显式 /mode 切走之前，热重载
                    // 不把它放出 plan（TODO P60 B6）。
                    if (!(forced_readonly and current_mode == .plan)) current_mode = switcher.settings.permission_mode;
                    // Model changed on disk: re-apply to the live name buffer,
                    // or the prompt and every request keep the OLD model while
                    // /config shows the new one (双源状态分裂).
                    if (!std.mem.eql(u8, fresh.default_model, old_model)) {
                        switcher.switchModel(fresh.default_model) catch |err| {
                            logger.warning("reload: model switch to {s} failed: {}", .{ fresh.default_model, err });
                        };
                    }
                    turn_history.reapplySystemPromptIfNeeded(&applied_prompt_setting, &applied_output_style, &sys_prompt_owned, &sys_prompt, &history, allocator, switcher.settings.system_prompt, switcher.settings.output_style);
                    // 显示档跟随热重载（与 permission_mode 同批即时应用）。
                    turn_tools.tool_display.store(@backingInt(turn_tools.displayLevelFromSetting(switcher.settings.tool_output_display)), .monotonic);
                    logger.info("settings reloaded: mode={s}", .{@tagName(current_mode)});
                    try std.Io.Writer.print(w, "  [settings reloaded | mode: {s}]\n\n", .{auth.modeLabel(current_mode)});
                    try std.Io.File.Writer.flush(&file_writer);
                }
            } else |_| {}
        }

        // M6 Hooks：回合边界换装（与热重载同点——外部改 hooks 立即生效；
        // 执行线程只在回合内读，无并发换装窗口，skills gate 同款纪律）。
        hooks_mod.setConfig(.{
            .pre = switcher.settings.hooks_pre,
            .post = switcher.settings.hooks_post,
            .stop = switcher.settings.hooks_stop,
            .pre_compact = switcher.settings.hooks_pre_compact,
            .session_start = switcher.settings.hooks_session_start,
        });

        // T8: sync the plan anchor with .ziv/plan.md (fingerprint-gated;
        // also covers the very first prompt — the file may predate us).
        turn_history.refreshPlanAnchor(&history, &plan_block, &plan_raw_last, allocator, io);
        // ziv.md hot reload: mtime+size per layer (cheap; content hashing
        // buys nothing at this cadence). Same tick as the settings reload
        // and plan refresh — one prompt-boundary sweep.
        const rfp = rules_mod.fingerprint(io);
        if (!rules_mod.sameFingerprint(rfp, rules_fp_last)) {
            rules_fp_last = rfp;
            _ = turn_history.reloadRulesBlock(&history, &rules_state, &rules_text, allocator, io, w, &file_writer);
        }

        // 健康检查读的上下文水位要先刷新（2026-12-11 审查）：drainDue 在下面这行
        // store 之前跑，看到的是**上一个提示符**的估值——上一回合里刚压缩过的话，
        // 整个下一回合它都在误报"上下文窗口接近上限"。
        live_est_tokens.store(@intCast(@min(turn_history.estimateHistoryTokens(history.items), std.math.maxInt(u32))), .monotonic);
        // P3: run cron tasks that came due (same main-thread contract).
        cron.drainDue();

        // Prompt with mode indicator + model + context usage
        const mode_str = switch (current_mode) {
            .default => "ziv",
            .accept_edits => "ziv[edit]",
            .plan => "ziv[plan]",
            .bypass => "ziv[bypass]",
            .dont_ask => "ziv[dontask]",
            .auto => "ziv[auto]",
        };
        const est_ctx = turn_history.estimateHistoryTokens(history.items);
        live_est_tokens.store(@intCast(@min(est_ctx, std.math.maxInt(u32))), .monotonic); // P3: health-check context signal
        // Parity: the prompt % uses the SAME adaptive ceiling and the SAME
        // calibrated estimate as the pressure ladder — display and decision
        // must not diverge on small-context models.
        const ctx_ceiling = switcher.effectiveContextCeiling();
        const ctx_pct = @as(u32, @intFromFloat(@as(f64, @floatFromInt(turn_history.applyCalibration(est_ctx, token_calib))) / @as(f64, @floatFromInt(ctx_ceiling)) * 100.0));
        // 压前预警（2026-12-17）：≥80% 把百分比染红——梯子 75% 起压，但压前
        // 用户在界面上看不到任何征兆（旧的 ≥80% 转录提示行早已不在）。序列
        // 嵌在提示符文本里：lineinput.strWidth 量宽时跳过 CSI；进转录的回显
        // 走 stripCsi 还原成纯文本。红色后恢复青色（活输入行的提示符本色），
        // 不能用 [0m——那会把后面的 "] > " 掉成默认色。
        const ctx_hot = ctx_pct >= CONTEXT_WARN_PCT;
        var prompt_buf: [160]u8 = undefined;
        const prompt = std.mem.print(&prompt_buf, "{s} ({s}) [{s}{d}%{s}] > ", .{
            mode_str,                            switcher.modelName(),
            if (ctx_hot) "\x1b[1;31m" else "",    ctx_pct,
            if (ctx_hot) "\x1b[36m" else "",
        }) catch "> ";
        // The turn-scoped live region's input row renders with this SAME
        // prefix — one input area identity across turn and prompt.
        lineinput.regionPromptSet(prompt);
        // 输入区横线的目录标签（2026-11-13 用户定纲）：只取上一级/当前
        // 两级。cwd 会话内不变（工具的 cd 跑在子进程里），提示符级取一次。
        {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.process.currentPath(io, &cwd_buf)) |dlen| {
                var label_buf: [160]u8 = undefined;
                lineinput.regionDirSet(shortDirLabel(&label_buf, cwd_buf[0..dlen]));
            } else |_| {}
        }

        // Read line via the raw-mode editor: arrows move the cursor,
        // up/down walk history (or move between lines on multi-line input),
        // Backspace/Delete/Home/End work, pasted multi-line text arrives as
        // ONE input. The returned slice is allocator-owned and may exceed
        // 4 KiB after a big paste — freed at the end of this iteration.
        var from_auto_queue = false;
        var auto_from_user_queue = false; // 自动提交的其实是用户回合中排队的那几条（不是模型 / harness 写的）
        var maybe_line: ?[]u8 = null;
        // Queue refill (2026-12-01): a queued COMMAND dispatched by the
        // previous iteration ran no turn, so the turn-end drain never saw
        // the items behind it — take the next one here. Only when the slot
        // is free: an auto_submit set by the turn end (user input has
        // priority over Stop/wakeup prompts there) is already decided.
        if (auto_submit == null) {
            fillAutoSubmitFromQueue(allocator, &auto_submit);
            auto_from_user_queue = auto_submit != null;
        }
        if (auto_submit) |a| {
            from_auto_queue = true;
            auto_submit = null;
            maybe_line = a;
            lineinput.regionEnd(w);
            // The auto-sent message gets the committed echo UNLESS the
            // queue-time echo already showed it (with its ↳ 已排队 marker).
            if (!lineinput.last_take_echoed) lineinput.echoCommittedDirect(w, a);
            std.Io.File.Writer.flush(&file_writer) catch {};
        } else {
            maybe_line = lineinput.readLine(w, r, &file_writer, prompt, &input_history, allocator) catch |err| {
                std.debug.print("Error reading input: {}\n", .{err});
                // 终端已坏（主端关闭等）：先把 MCP 子进程收掉再走 defer 链。
                mcp_connect.shutdownSessions(&mcp_sessions, &reg, io);
                return;
            };
            // T5.2：真实键入（非 auto_submit——用户排队幸存者/Stop 续跑/
            // wakeup 都走上面分支）才重置 Stop 续跑计数。排队输入不重置
            // 属保守方向：上限更易触发，死循环防护只强不弱。
            if (maybe_line != null) stop_hook_continues = 0;
            // auto 分类器的"回退提示模式"（2026-12-29，P65 2.5）只管一个回合：
            // 下一条真实用户输入时解除。
            if (maybe_line != null) turn_ask.resetClassifierSuspension();
        }
        const line = maybe_line orelse {
            // Ctrl-D on an empty line (EOF): same session-end cleanup as
            // /quit — this path used to skip memory extraction, silently
            // losing the session's learnings on a common exit habit.
            if (mem_sys) |*ms| {
                // 两档决策收敛在 memory_ops.sessionEndExtraction（2026-11-27）：
                // 有模型 → 只存档、下次启动后台提取；没有模型 → 关键词兜底。
                memory_ops.sessionEndExtraction(ms, if (kgraph) |*g| g else null, &history, &evbus, w, &file_writer, allocator, io, memory_ops.backgroundLlmConfig(allocator, &switcher), switcher.settings.max_tokens, &monitor);
            }
            if (sess_store) |st| {
                st.flush(history.items);
                st.markExit(true);
            }
            // MCP 子进程在 Goodbye 之前收（2026-12-30，见 mcp/connect.shutdownSessions）。
            mcp_connect.shutdownSessions(&mcp_sessions, &reg, io);
            try std.Io.Writer.writeAll(w, "\nGoodbye!\n");
            try std.Io.File.Writer.flush(&file_writer);
            return;
        };
        // Loop-body scope: freed on every continue/break/return below.
        defer allocator.free(line);

        if (line.len == 0) continue;

        var input = std.mem.trim(u8, line, " \t\r\n");
        if (input.len == 0) continue;
        // 手输/拖进来的绝对路径以 / 开头但不是命令（2026-12-16；粘贴进来的由
        // lineinput.on_paste_text 在落编辑器时就换成 [Image #N]）：图片文件改成
        // @引用附图，不再报 Unknown command。带空格的路径交给粘贴钩子，这里不碰。
        var at_input: ?[]u8 = null;
        defer if (at_input) |x| allocator.free(x);
        if (input.len > 1 and input[0] == '/' and std.mem.indexOfAny(u8, input, " \t\n") == null and
            llm.provider.ImageMediaType.fromPath(input) != null)
        {
            if (std.Io.Dir.cwd().statFile(io, input, .{})) |st| {
                if (st.kind == .file) {
                    if (allocator.print("@{s}", .{input})) |x| {
                        at_input = x;
                        input = x;
                    } else |_| {}
                }
            } else |_| {}
        }
        if (!from_auto_queue) input_history_mod.saveInputHistory(allocator, &input_history);

        var ctx = dispatch_mod.ReplCtx{
            .w = w,
            .ow = ow,
            .r = r,
            .io = io,
            .file_writer = &file_writer,
            .history = &history,
            .switcher = &switcher,
            .current_mode = &current_mode,
            .log = &log,
            .fhist = &fhist,
            .rollback_engine = &rollback_engine,
            .message_count = &message_count,
            .injected_count = &injected_count,
            .evbus = &evbus,
            .mem_sys = &mem_sys,
            .kgraph = &kgraph,
            .mcp_cfg = &mcp_cfg,
            .mcp_sessions = &mcp_sessions,
            .skill_loader = &skill_loader,
            .skill_manifest = skill_manifest,
            .skill_manifest_slot = &skill_manifest,
            .rules_state = &rules_state,
            .rules_text = rules_text,
            .rules_text_slot = &rules_text,
            .rules_fp = &rules_fp_last,
            .sys_prompt = &sys_prompt,
            .sys_prompt_owned = &sys_prompt_owned,
            .applied_prompt_setting = &applied_prompt_setting,
            .applied_output_style = &applied_output_style,
            .memory_block = &memory_block,
            // 记忆首注状态（2026-11-27）：/clear 要复位它们，下一条消息重新注入。
            .mem_injected = &mem_injected,
            .mem_block_rebuilt = &mem_block_rebuilt,
            .mem_topic_baseline = &mem_topic_baseline,
            .mem_block_ids = &mem_block_ids,
            // /context 的占用口径与提示符同源（校准系数）。
            .token_calib = &token_calib,
            .facts_block = &facts_block,
            .plan_block = &plan_block,
            .plan_raw_last = &plan_raw_last,
            .env_block = &env_block,
            .total_input_tokens = &total_input_tokens,
            .total_output_tokens = &total_output_tokens,
            .total_cached_tokens = &total_cached_tokens,
            .ttft_sum_ms = &ttft_sum_ms,
            .ttft_samples = &ttft_samples,
            .ttft_last_ms = &ttft_last_ms,
            .total_reasoning_tokens = &total_reasoning_tokens,
            .monitor = &monitor,
            .live_llm_calls = &live_llm_calls,
            .live_llm_429s = &live_llm_429s,
            .live_est_tokens = &live_est_tokens,
            .live_trace = &live_trace,
            .reg = &reg,
            .denial_state = &denial_state,
            .window_tools = &window_tools,
            .sessions = sess_store,
            .window_errors = &window_errors,
            .prompt = prompt,
            .forced_readonly = &forced_readonly,
        };
        const dres = try dispatch_mod.dispatchSlash(&ctx, input);
        if (dres == .quit) break;
        if (dres == .handled) continue;
        if (dres == .message) {
            // T5.2 复审修正：Stop 续跑计数只在 readLine 真实键入时重置
            // （见下方 else 分支）。曾放在这里——续跑指令自身走 auto_submit
            // → 本分支 → 每次把自己计数清零，上限 2 形同虚设。
            // plan 模式契约(2026-11-22 用户实测事故):模型对 deny 现场
            // 指引的服从度撑不起行为转变——被拒后换姿势(FileEdit→Bash
            // 探测)而不是转向 plan_approve。每个用户回合随行注入先验
            // 契约(CC plan-mode reminder 同款):只调研、计划成即呈批、
            // 聊天消息不算批准。
            // 新的一回合：重发会再生成的帧（plan 契约、@引用）从现在起重新记——
            // 必须在下面注入之前清，否则刚记的时间戳就被抹掉了。
            tk.takeback_regen_n = 0;
            if (current_mode == .plan) {
                const plan_text = try allocator.dupe(u8,
                    \\<system-reminder>
                    \\You are in PLAN MODE. Contract:
                    \\1. Research and read only — NEVER attempt writes/edits/exec that modify anything; blocked writes will not succeed no matter the tool or phrasing.
                    \\2. When your plan is complete, call the plan_approve tool to present it. That is the ONLY exit: once the user approves, the session leaves plan mode and you execute immediately.
                    \\3. The user's chat messages (e.g. "可以/执行/go ahead") are NOT approval — do not start writes based on them; present the plan via plan_approve instead.
                    \\</system-reminder>
                );
                const plan_frame_at = util_time.nowMillis();
                tk.noteRegenerableFrame(plan_frame_at);
                try tk.appendUserText(&history, allocator, plan_text, plan_frame_at);
            }
            // T7 @引用：用户行里的 @path[:行域] 展开为随行文件内容帧
            // （只读喂料不设询问；读不动的文件标注跳过）。先于异步通知。
            // 图片 ref（2026-12-16，TODO P63）：解码压缩成 JPEG，作为提问消息的
            // 兄弟块入史（OpenAI 兼容格式要求图与文字在同一条 user 消息里）。
            var prompt_images: []llm.provider.ImageBlock = &.{};
            if (at_ref.renderRefsEx(allocator, io, input, !tk.images_rejected and switcher.imageSupport() != .no)) |rendered_in| {
                var rendered = rendered_in;
                defer rendered.deinit(allocator);
                if (rendered.text) |frame| {
                    const ref_frame_at = util_time.nowMillis();
                    tk.noteRegenerableFrame(ref_frame_at);
                    try tk.appendUserText(&history, allocator, frame, ref_frame_at);
                    rendered.text = null; // 所有权已移交 history，下面的 deinit 不许再释放
                }
                for (rendered.notes) |n| {
                    std.Io.Writer.print(ow, "\x1b[2m  [Image] {s}\x1b[0m\n", .{n}) catch {};
                }
                prompt_images = rendered.images;
                rendered.images = &.{}; // 所有权移交到下面的 user_blocks
            }
            // T1.2 随行注入：用户行入史前一拍 drain 收件箱，合并为单帧
            // system-reminder user 消息——通知不触发回合，只在用户真的
            // 发话时随行送达（bg 任务完成等事实；CC getAttachments 同款
            // 语义）。reminder 所有权随 blocks 移交 history。
            if (attachment.drainAndRender(allocator, ow)) |reminder| {
                try tk.appendUserText(&history, allocator, reminder, util_time.nowMillis());
            }
            // Ctrl+V 粘进来的图：随这条提问入史——但只附占位 `[Image #N]` 还在文本里的
            // 那些张（2026-12-16 审查：此前不管占位在不在全附上，用户删掉占位想丢图
            // 丢不掉）。命令行提交（/ 开头）时全部丢弃。
            var kept_images: usize = 0;
            {
                var keep: usize = 0;
                for (tk.pasted_images.items, 0..) |img, i| {
                    // 新旧两种占位前缀都认（旧会话撤回的草稿里是 [图 #N]）
                    const wanted = tk.nthPasteToken(input, 0) != null and blk: {
                        var j: usize = 0;
                        while (tk.nextPasteTok(input, j)) |t| : (j = t.close + 1) {
                            if (t.v == i + 1) break :blk true;
                        }
                        break :blk false;
                    };
                    if (wanted) {
                        tk.pasted_images.items[keep] = img;
                        keep += 1;
                    } else {
                        allocator.free(img.data);
                        if (img.source.len > 0) allocator.free(img.source);
                    }
                }
                tk.pasted_images.shrinkRetainingCapacity(keep);
                kept_images = keep;
            }
            if (kept_images > 0 and std.mem.startsWith(u8, std.mem.trim(u8, input, " \t\r\n"), "/")) {
                tk.pastedFreeAll();
                kept_images = 0;
            }
            var user_blocks = try allocator.alloc(llm.ContentBlock, 1 + prompt_images.len + kept_images);
            user_blocks[0] = .{ .text = try allocator.dupe(u8, input) };
            for (prompt_images, 0..) |img, i| user_blocks[1 + i] = .{ .image = img };
            if (prompt_images.len > 0) allocator.free(prompt_images);
            for (tk.pasted_images.items, 0..) |img, i| user_blocks[1 + prompt_images.len + i] = .{ .image = img };
            if (kept_images > 0) tk.pasted_images.clearRetainingCapacity(); // 所有权移交 history
            const prompt_at = util_time.nowMillis();
            try history.append(allocator, .{
                .role = .user,
                .content = user_blocks,
                .timestamp = prompt_at,
                // 回合的起点标记（llm/effort.zig scanTurn）：强度与护栏按它
                // 区分"规划轮"和"续轮"。回合内追进来的 user 消息都不带。
                .is_prompt = true,
            });
            // 工作记忆（2026-12-11）：用户这句话里立的规矩当场收进去，不等
            // 退出提取。读它的两处——子代理的系统提示（agent/subagent.zig）、
            // 压缩后的保留块（turn/history.zig buildKeptBlock，按消息时间戳
            // 只收已被压掉的那些，所以这里的时间戳要与消息一致）。
            // 自动提交的文本里，ScheduleWakeup 的 prompt 是模型自己写的、Stop
            // 续跑指令是 harness 写的——不是用户说的话，不收；回合中排队的用户
            // 文本走的是同一条自动提交，要收（2026-12-11 审查）。
            if (!from_auto_queue or auto_from_user_queue) {
                if (mem_sys) |*ms| _ = ms.captureSessionRule(input, prompt_at);
            }
        }

        // 记忆首注（2026-11-27 记忆修复批次 #8/#9）：记忆块在第一条真实消息
        // 时才建，锚点就是这条消息（injectMemoryBlock 上方列了三条理由）。
        if (!mem_injected) {
            mem_injected = true;
            if (mem_sys) |*ms| {
                // 上次会话的补提结果若已就绪，先收进来再排块——提示符循环顶
                // 也会收，但用户打字的那几秒里它可能刚好才落盘。
                memory_ops.collectPendingExtraction(ms, if (kgraph) |*g| g else null, &evbus, w, allocator, io);
                const anchor: ?[]f32 = turn_history.topicVectorOfLastUserTurns(&history, allocator);
                _ = injectMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, anchor, allocator);
                mem_block_fact_seq = memory_ops.landedFactSeq();
                // 刚收进来的上次会话的事实也在 MemorySearch 的快照里（否则
                // 第一回合它答"没有这条记忆"，而记忆块里明明有）。
                memory_search_tool.refreshIfNeeded(allocator, ms);
                // 基线 = 首条消息的话题：之后每回合拿最近 3 条用户消息的话题
                // 与它比，余弦跌破 0.618 才重排（每会话最多一次，下方）。
                if (mem_topic_baseline) |old| allocator.free(old);
                mem_topic_baseline = anchor; // 所有权移交（null 一并移交）
                // 清理任务以"注入即续期"为前提：本会话的第一次清理必须排在
                // 第一次注入之后。cron 在循环顶的首次触发因 injected=false
                // 直接返回，这里补跑（失败只记日志口径）。
                // 修复批 B7：① 补跑**每进程至多一次**（catchup_done）——/clear
                // 复位 mem_injected 后每次首注都补跑一轮，"每轮清剩余候选的
                // 38.2%"会复利清盘；② 补跑排在**检索之后**——先让本条消息
                // 把相关的过期记忆续期，再清剩下的。
                decay_ctx.injected = true;
            }
        }
        // 每回合的按问题检索（#10）：用当前消息再查一遍全库，相关的几条走
        // 请求尾注（不进历史，前缀缓存不受影响）。块里已有的条目不重复。
        // 默认关（settings.related_memory_retrieval，2026-12-11）：真实库 +
        // 真实提问实测它带回的几乎全是噪声（TODO P55 B）。关着的时候块外的
        // 记忆不再被检索续期——装不进记忆块又满 30 天没碰的，会被清理。
        if (mem_sys) |*ms| {
            if (related_text) |rt| allocator.free(rt);
            related_text = null;
            if (switcher.settings.related_memory_retrieval) {
                var rel_arena = std.heap.ArenaAllocator.init(allocator);
                defer rel_arena.deinit();
                related_text = memory_ops.retrieveRelated(ms, allocator, rel_arena.allocator(), input, mem_block_ids.items);
            }
        }
        // B7：检索续期完，再补跑第一次清理（每进程一次）。
        if (decay_ctx.injected and !decay_ctx.catchup_done) {
            decay_ctx.catchup_done = true;
            memory_ops.memoryDecayTask(@ptrCast(&decay_ctx)) catch |e| logger.warning("memory decay sweep failed: {}", .{e});
            // 清理可能删了行：本回合的 MemorySearch 快照别再端出刚删掉的那几条。
            if (mem_sys) |*ms| memory_search_tool.refreshIfNeeded(allocator, ms);
        }

        // 提示计数（事件记录用）。反思窗口 2026-12-11 并入提取，不再收集提问原文。
        message_count += 1;
        evbus.emit(.{ .user_query_start = {} }); // P3 event record

        // Arm Esc-recall: Esc during generation (interrupt) or within a few
        // seconds at the next empty prompt pulls this text back into the
        // editor for editing/resending.
        if (last_sent) |ls| allocator.free(ls);
        if (tk.takeback_merged) |m| allocator.free(m);
        tk.takeback_merged = null;
        tk.takebackFreeExtras(); // ↑ 撤回不并预填：收回的补充消息没人用，放掉
        last_sent = allocator.dupe(u8, input) catch null;
        lineinput.recall_text = last_sent;

        // M8-deep: one fresh decision trace per query; /diagnose reads it
        // live instead of always synthesizing the static fallback.
        if (live_trace) |*t| t.deinit();
        if (allocator.dupe(u8, input)) |q| {
            live_trace = decision_trace.DecisionTrace.init(allocator, q);
        } else |_| {}

        // First link of the designed 7-phase chain. The static fallback in
        // runDiagnose carries this phase, but once live traces exist that
        // fallback never runs — without this step no live trace could ever
        // flag the memory tier as a diagnosis root cause.
        if (live_trace) |*t| {
            traceAddStep(t, .memory_retrieval, if (injected_count > 0) 0.8 else 0.3, "first user message", "memory block", if (injected_count > 0) "e-decay + topic-cosine injection (anchored on the first message)" else "no memories injected", 0, allocator) catch {};
        }

        // P6-③ + F1（2026-11-15 前缀缓存修复）：per-question code context
        // 改为「请求时尾注入」——不再写进 history[0]（system 消息内部）。
        // 按问题变化的块放在消息序列头部，等于每个新问题都击穿网关前缀
        // 缓存（其后整段会话全价重读，M3 的阈值调优挡不住这种频率）。
        // 现在历史字节跨请求恒定；块以临时 user 消息追加在请求末尾随发
        // 随弃（见 turn_overlay.codeContextOverlay），回合内多次迭代共享同一份字节。
        // 无命中时照旧清空——陈旧的代码上下文会误导。
        {
            const nb = code_index.buildContextBlock(allocator, io, input, 8);
            if (nb) |raw| {
                defer allocator.free(raw);
                var swap_needed = true;
                if (code_block) |cb| {
                    // Compare the RAW tail under the fixed preamble — the
                    // stored text is preamble + raw (wrapped below).
                    if (cb.len >= turn_overlay.code_context_wrap_prefix.len and
                        std.mem.eql(u8, cb[0..turn_overlay.code_context_wrap_prefix.len], turn_overlay.code_context_wrap_prefix) and
                        std.mem.eql(u8, cb[turn_overlay.code_context_wrap_prefix.len..], raw))
                    {
                        swap_needed = false;
                    }
                }
                if (swap_needed) {
                    // A trailing user message needs an explicit "reference,
                    // not a new request" frame so the model doesn't answer it.
                    const wrapped = allocator.print("{s}{s}", .{ turn_overlay.code_context_wrap_prefix, raw }) catch null;
                    if (wrapped) |wtxt| {
                        if (code_block) |cb| allocator.free(cb);
                        code_block = wtxt;
                    }
                }
            } else if (code_block) |cb| {
                allocator.free(cb);
                code_block = null;
            }
        }
        // B5：合成请求尾注 = 代码上下文（可选）+ 读迹清单（file_read 的
        // 会话注册表快照，提示符时冻结）。读迹让模型全程知道"本会话读过
        // 哪些文件、各多少行"——折叠/瘦身后仍可一次零 IO 调用取回。
        {
            const read_list = file_read_mod.readFilesText(allocator);
            defer if (read_list) |rl| allocator.free(rl);
            const code_part: []const u8 = code_block orelse "";
            const has_list = read_list != null;
            const combined: ?[]u8 = blk: {
                if (code_part.len > 0 and has_list) {
                    break :blk allocator.print("{s}\nRecently read files (re-read with FileRead offset/limit to recall — repeats are cached):\n{s}", .{ code_part, read_list.? }) catch null;
                } else if (code_part.len > 0) {
                    break :blk allocator.dupe(u8, code_part) catch null;
                } else if (has_list) {
                    break :blk allocator.print("Reference context for the current session — not a new request.\nRecently read files (re-read with FileRead offset/limit to recall — repeats are cached):\n{s}", .{read_list.?}) catch null;
                }
                break :blk null;
            };
            // 追加段（2026-11-27 记忆修复批次 #10；修复批 B8 改）：相关记忆
            // 接在原有合成文本之后（上面三段的字节保持不变）。**会话笔记
            // 不再烘进 overlay_text**——它改为 agent 循环里每次迭代现取：
            // 长任务的回合中途写的笔记，本回合的下一个请求就要能看到
            // （回合内压缩把 tool_use 折掉之后，尾注是唯一载体）；尾消息
            // 本就逐轮变化（历史在长），刷新它没有前缀缓存代价。
            var full: ?[]u8 = combined;
            const related_part: []const u8 = related_text orelse "";
            if (related_part.len > 0) {
                const base: []const u8 = full orelse "";
                const lead: []const u8 = if (base.len > 0) "\n" else "";
                if (allocator.print("{s}{s}{s}", .{ base, lead, related_part })) |joined| {
                    if (full) |old| allocator.free(old);
                    full = joined;
                } else |_| {}
            }
            // 逐回合 git 状态（2026-12-08 效率批 A，tools/env_context.zig）：
            // 环境块里的改动数是启动快照，这里每个提示符刷新一次，随请求
            // 尾注下发（回合内冻结——F1 契约不变）。只在仓库里、且启动探测
            // 不慢时做：提示符前不该为大仓的 untracked 扫描多等几百毫秒。
            if (env_git == .repo and !env_git_slow) {
                if (env_context.gitStatus(allocator, io)) |gs| {
                    defer allocator.free(gs);
                    const base: []const u8 = full orelse "";
                    const lead: []const u8 = if (base.len == 0) "Reference context for this turn — not a new request.\n" else "\n";
                    // status_text 要么是字面量，要么是 status_owned（只有后者要释放）。
                    var status_owned: ?[]u8 = null;
                    defer if (status_owned) |so| allocator.free(so);
                    const status_text: []const u8 = if (std.mem.eql(u8, gs, "clean"))
                        "Git status: clean (no changes vs HEAD)"
                    else blk: {
                        status_owned = allocator.print("Git status (working tree vs HEAD):\n{s}", .{std.mem.trimEnd(u8, gs, "\n")}) catch null;
                        break :blk status_owned orelse gs;
                    };
                    if (allocator.print("{s}{s}{s}", .{ base, lead, status_text })) |joined| {
                        if (full) |old| allocator.free(old);
                        full = joined;
                    } else |_| {}
                }
            }
            if (full) |ft| {
                if (overlay_text) |ot| allocator.free(ot);
                overlay_text = ft;
            } else if (overlay_text) |ot| {
                allocator.free(ot);
                overlay_text = null;
            }
        }

        // 回合循环（turn/loop.zig，2026-12-30 Phase C3 搬出）：一次 runTurn = 这条消息
        // 触发的完整回合；会话级状态经 TurnCtx 借出，回合级计数随 TurnSummary 交回。
        const turn_summary = try turn_loop.runTurn(.{
            .io = io,
            .r = r,
            .w = w,
            .ow = ow,
            .file_writer = &file_writer,
            .history = &history,
            .switcher = &switcher,
            .current_mode = &current_mode,
            .log = &log,
            .fhist = &fhist,
            .sess_store = sess_store,
            .mem_sys = if (mem_sys) |*ms| ms else null,
            .evbus = &evbus,
            .reg = &reg,
            .cron = cron_ptr,
            .input = input,
            .last_sent = last_sent,
            .overlay_text = overlay_text,
            .token_calib = &token_calib,
            .facts_block = &facts_block,
            .live_trace = &live_trace,
            .effort_notice_shown = &effort_notice_shown,
            .denial_state = &denial_state,
            .total_input_tokens = &total_input_tokens,
            .total_output_tokens = &total_output_tokens,
            .total_cached_tokens = &total_cached_tokens,
            .ttft_sum_ms = &ttft_sum_ms,
            .ttft_samples = &ttft_samples,
            .ttft_last_ms = &ttft_last_ms,
            .total_reasoning_tokens = &total_reasoning_tokens,
            .window_tools = &window_tools,
            .window_errors = &window_errors,
            .live_llm_calls = &live_llm_calls,
            .live_llm_429s = &live_llm_429s,
            .live_llm_neterrs = &live_llm_neterrs,
            .live_est_tokens = &live_est_tokens,
            .midturn_ctx = @ptrCast(&ctx),
            .midturn_cmds = struct {
                fn tramp(op: *anyopaque, ww: *std.Io.Writer, gap: bool) void {
                    const rc: *dispatch_mod.ReplCtx = @ptrCast(@alignCast(op));
                    runMidturnCommands(rc, ww, gap);
                }
            }.tramp,
        });
        const turn_t0 = turn_summary.t0;
        const turn_in = turn_summary.in_tokens;
        const turn_out = turn_summary.out_tokens;
        const turn_reasoning_tokens = turn_summary.reasoning_tokens;
        const turn_llm_calls = turn_summary.llm_calls;
        const turn_llm_ms = turn_summary.llm_ms;
        const turn_tool_calls = turn_summary.tool_calls;
        const turn_tool_ms = turn_summary.tool_ms;
        const agent_iterations = turn_summary.iterations;
        const max_agent_iters = turn_summary.max_iters;
        // T5.2：正常完成（region 存活到 teardown）才问 Stop——中断路径
        // （Esc/传输错误已提前撤 region）用户已显式叫停，不问续跑。
        const turn_completed_normally = lineinput.regionUp();
        // Turn over: the live region comes down HERE — one teardown for
        // every exit path (completion, error break, Esc). Paths that
        // already ended it before their own message printing arrive with
        // it down. A still-up region (normal completion) FREEZES: the ①
        // turn summary becomes the status row's final text, that row
        // stays as the transcript tail, and the next prompt renders
        // exactly where the input row was. Zero-usage turns (nothing was
        // generated) keep the plain regionEnd + spacer.
        if (turn_completed_normally) region_wr.flushTableBlock();
        // 2026-12-16 审查修正：此前写成 `if (regionUp()) { … if (usage>0) {完成} else {中断} }`——
        // 中断路径 region 已撤，整块被跳过，"⏱ 中断" 行和 turn(aborted) 日志从来没出过
        // （实测确认）；正常完成但 usage 为 0 的回合反而会走进"中断"分支。改按显式的
        // turn_completed_normally 分：正常且 usage>0 → 冻结完成行；其余 → regionEnd（幂等），
        // 其中非正常的打中断汇总。
        if (turn_completed_normally and turn_in + turn_out > 0) {
            var sb: [192]u8 = undefined;
            var llm_tb: [24]u8 = undefined;
            var tool_tb: [24]u8 = undefined;
            var total_tb: [24]u8 = undefined;
            var think_tb: [40]u8 = undefined;
            var ctb: [16]u8 = undefined;
            const think_seg: []const u8 = if (turn_reasoning_tokens > 0)
                (std.mem.print(&think_tb, " · 思考 {s}", .{format_mod.writeCompactTokens(&ctb, turn_reasoning_tokens)}) catch "")
            else
                "";
            // Non-empty fallback: regionStatus("") would erase the
            // region rows instead of freezing a summary.
            // 时长走 util/time.writeElapsed（分/时分级）；思考 token
            // （2026-12-06）只在 >0 时出现——优化/写功能类任务里它就是
            // 回合耗时的九成，一眼看出"时间花在想还是花在做"。
            const summary = std.mem.print(&sb, "✓ 完成 · in {d} → out {d} · LLM {d}次 {s} · 工具 {d}个 {s} · 总 {s}{s}", .{
                turn_in,
                turn_out,
                turn_llm_calls,
                util_time.writeElapsed(&llm_tb, turn_llm_ms, .precise),
                turn_tool_calls,
                util_time.writeElapsed(&tool_tb, turn_tool_ms, .precise),
                util_time.writeElapsed(&total_tb, util_time.nowMillis() - turn_t0, .precise),
                think_seg,
            }) catch "✓ 完成";
            lineinput.regionStatus(w, summary);
            // 冻结进转写的是完整原文：实时状态缓冲只有 96 字节
            // （lineinput.pending_status_buf），真实量级的回合里行尾的
            // 「· 思考 N」会被它切掉（2026-12-06 复查实测）。
            lineinput.regionFreeze(w, summary);
            // Same numbers into the persistent log — the frozen row
            // scrolls away; ziv.log is where post-mortems read.
            logger.info("turn: llm {d} calls {d}ms · tools {d} calls {d}ms · reasoning {d} tok · total {d}ms", .{ turn_llm_calls, turn_llm_ms, turn_tool_calls, turn_tool_ms, turn_reasoning_tokens, util_time.nowMillis() - turn_t0 });
        } else {
            lineinput.regionEnd(w);
            // Aborted/failed exits (Esc, TTFT give-up, transport error)
            // arrive with the region already down — the frozen-row
            // summary above never runs, so the turn's cost was silent
            // (2026-11-05 23:51 incident: 157.9s spent, TUI showed
            // nothing). Same breakdown, as a transcript line instead.
            if (!turn_completed_normally and (turn_llm_calls > 0 or turn_tool_calls > 0)) {
                var all_llm_tb: [24]u8 = undefined;
                var all_tool_tb: [24]u8 = undefined;
                var abort_tb: [24]u8 = undefined;
                var think_tb: [40]u8 = undefined;
                var ctb: [16]u8 = undefined;
                const think_seg: []const u8 = if (turn_reasoning_tokens > 0)
                    (std.mem.print(&think_tb, " · 思考 {s}", .{format_mod.writeCompactTokens(&ctb, turn_reasoning_tokens)}) catch "")
                else
                    "";
                const ts = task_store.global();
                var tseg_b: [48]u8 = undefined;
                const undone = ts.count() -| ts.completedCount();
                const tseg: []const u8 = if (undone > 0)
                    std.mem.print(&tseg_b, " · 未完任务 {d}（/tasks 查看）", .{undone}) catch ""
                else
                    "";
                std.Io.Writer.print(ow, "  \x1b[2m⏱ 中断 · LLM {d}次 {s} · 工具 {d}个 {s} · 已进行 {s}{s}{s} · 逐步耗时见 .ziv/traces/（/trace 直读）\x1b[0m\n", .{
                    turn_llm_calls,
                    util_time.writeElapsed(&all_llm_tb, turn_llm_ms, .precise),
                    turn_tool_calls,
                    util_time.writeElapsed(&all_tool_tb, turn_tool_ms, .precise),
                    util_time.writeElapsed(&abort_tb, util_time.nowMillis() - turn_t0, .precise),
                    think_seg,
                    tseg,
                }) catch {};
                logger.info("turn(aborted): llm {d} calls {d}ms · tools {d} calls {d}ms · reasoning {d} tok · total {d}ms", .{ turn_llm_calls, turn_llm_ms, turn_tool_calls, turn_tool_ms, turn_reasoning_tokens, util_time.nowMillis() - turn_t0 });
            }
            try std.Io.Writer.writeAll(w, "\n");
        }
        try std.Io.File.Writer.flush(&file_writer);

        // T5.2 Stop 钩子：回合收尾（全退出路径汇聚于此）。exit 2 = 阻止
        // 收工——把续跑指令塞进 auto_submit，下一轮立即自动发送；连续
        // 续跑上限 2（防钩子配置错误死循环），用户真实输入重置计数。
        // 仅正常完成且有实际生成的回合触发；若用户在回合尾排队了输入
        // （下方 queued 幸存者并槽会占用/覆盖 auto_submit），用户输入优
        // 先于续跑指令——这是声明语义，静默丢弃续跑。
        if (turn_completed_normally and turn_in + turn_out > 0 and hooks_mod.stopHook(allocator, io)) {
            if (stop_hook_continues < 2) {
                if (auto_submit == null) {
                    auto_submit = allocator.dupe(u8, "[stop-hook] 上一个回合被 Stop 钩子叫停收工；请检查结果完整性与未竟事项，必要时继续完成") catch null;
                    if (auto_submit != null) {
                        stop_hook_continues += 1;
                        std.Io.Writer.print(ow, "\x1b[2m  [Stop hook 阻止收工 — 自动续跑（{d}/2）]\x1b[0m\n", .{stop_hook_continues}) catch {};
                    }
                }
            } else {
                std.Io.Writer.print(ow, "\x1b[2m  [Stop hook 仍要求续跑 — 已达连续上限 2，交还控制权]\x1b[0m\n", .{}) catch {};
            }
        }

        // ③ Turn telemetry: persist the decision trace (per-step
        // durations, JSONL) before the next query re-inits it. Default
        // ON; ZIV_TRACE=0/false opts out. A failed write is a warning —
        // telemetry must never break a turn.
        if (live_trace) |*t| {
            const trace_off = blk: {
                const v = env.get("ZIV_TRACE") orelse break :blk false;
                break :blk std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false");
            };
            if (!trace_off and t.getSteps().len > 0) {
                t.complete();
                var traces_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (t.writeJsonlFile(io, zivroot.sub(&traces_buf, "traces"), allocator)) {
                    // /trace reads this path back — record it on success only.
                    var path_b: [160]u8 = undefined;
                    var tr2: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.mem.print(&path_b, "{s}/{d}.jsonl", .{ zivroot.sub(&tr2, "traces"), t.started_at })) |p| {
                        turn_clock.setTracePath(p);
                    } else |_| {}
                    // T1:写后清增量(刚写的最新一份在保留窗内永不会被删)。
                    _ = decision_trace.pruneTraces(io, zivroot.sub(&tr2, "traces"), decision_trace.TRACES_KEEP, allocator);
                } else |e| {
                    logger.warning("trace persist failed: {}", .{e});
                }
            }
        }

        if (agent_iterations >= max_agent_iters) {
            try std.Io.Writer.print(w, "\x1b[2m  [Agent loop limit ({d}) reached — 重发任意消息接着跑（↑ 可取回最后输入）；上限经 settings.json 的 agent_loop_limit 调整]\x1b[0m\n", .{max_agent_iters});
            // Recoverable giveup: history stays legal, a fresh submit
            // resumes — no prefill (CC-parity: suggestions are skipped
            // after failures; the next move is the user's).
        }

        // Skill 工具门解除（2026-11-10 C 项）：门只管 skill 生效的那一个
        // 回合——回合一结束恢复全量（下一个 /skill 重新武装）。
        skills_mod.gate.disarm();

        // T1.3: topic-drift re-anchor — checked after EVERY completed turn
        // (cheap: ≤3 hash embeddings + one cosine), fires at most once. 另一个
        // 触发方：回合中（轮间安全点）落库的新事实，上一行提示符处没赶上。
        if (!mem_block_rebuilt and memory_block != null) {
            if (mem_sys) |*ms| {
                if (turn_history.topicVectorOfLastUserTurns(&history, allocator)) |cur| {
                    if (mem_topic_baseline) |base| {
                        const drift = turn_history.shouldReanchor(base, cur);
                        const landed = memory_ops.landedFactSeq() != mem_block_fact_seq;
                        if (drift or landed) {
                            if (reRankMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, cur, allocator)) {
                                mem_block_rebuilt = true;
                                mem_block_fact_seq = memory_ops.landedFactSeq();
                                logger.info("memory: block re-ranked ({s})", .{if (drift) "topic drift, cosine < 0.618" else "facts landed"});
                                if (landed) {
                                    std.Io.Writer.print(w, "  \x1b[2m[新入库的记忆已并入本会话的记忆块（{d} 条）]\x1b[0m\n", .{injected_count}) catch {};
                                }
                            }
                        }
                    } else {
                        mem_topic_baseline = allocator.dupe(f32, cur) catch null;
                    }
                    allocator.free(cur);
                }
            }
        }

        evbus.emit(.{ .user_query_end = .{ .tools = window_tools, .errors = window_errors } }); // P3 event record

        // P4: queue survivors (queued during the FINAL stream, after the
        // last tool round) auto-send as the next turn via the single
        // auto_submit slot: a leading COMMAND goes alone (dispatchSlash
        // runs it at the loop top — no turn), otherwise the leading run of
        // messages is joined with '\n' as one multi-line message. Items
        // behind a command are taken by the loop-top refill, iteration by
        // iteration. The old take-one silently dropped every survivor
        // past the first.
        if (lineinput.queuedHas()) {
            // 复审 🟡3：槽位可能还持有 Stop 续跑指令或 wakeup prompt
            //（本回合尾静默段 drainDue 填入）——用户输入优先覆盖它们
            // 是声明语义，但覆盖必须先释放，否则每次撞车漏一块。
            if (auto_submit) |stale| allocator.free(stale);
            auto_submit = null;
            fillAutoSubmitFromQueue(allocator, &auto_submit);
        }

        try std.Io.Writer.writeAll(w, "\n");
        try std.Io.File.Writer.flush(&file_writer);
    }

    // 所有正常退出（/quit、Ctrl-D、双击 Ctrl-C）都汇到这里。第一件事就是
    // 把终端还给 shell——排在下面约 30 个资源回收的 defer 之前（2026-12-10）。
    releaseSessionTty(&tty_guard, &file_writer, &tty_released);
}

/// 退出时归还终端（2026-12-10）。此前它挂在 run() 最后才执行的 defer 上：
/// `Goodbye!` 打完，先跑关数据库 / join cron 线程 / 断 MCP 等约 30 个回收
/// defer，最后才弹协议 + 恢复模式。这段时间终端仍是 raw + kitty 协议，
/// 用户按的每个 Ctrl 键都以 CSI-u 进队列只累积不排空；回收一旦变慢、
/// 卡住或被 kill，这些字节就原样漏给 shell（zsh 显示成 `9;5u7;5u`），
/// 被信号杀掉时协议还永远留在终端里。现在：输出发完 → 弹协议 → 短暂
/// 沉降（丢掉在途的按键，见 termio.settleInput）→ 恢复模式 → 之后才回收。
/// 2026-12-17 起除函数末尾显式调用外还挂成 run() 的 defer：run 有两处提前
/// `return` 不经过末尾（读输入出错、Ctrl-D / 双击 Ctrl-C 退出）。
/// `released` 置位后 run() 的那两个 defer 不再重复 pop（重复弹会连带弹掉
/// 终端里更早的协议栈条目）。
fn releaseSessionTty(guard: *menu.RawGuard, file_writer: *std.Io.File.Writer, released: *bool) void {
    if (released.* or !guard.active) return;
    released.* = true;
    // 缓冲里的输出（Goodbye 等）先发完再弹协议：反过来的话终端会先切回
    // 旧按键编码，而这段输出之后才到。
    std.Io.File.Writer.flush(file_writer) catch {};
    termio.writeProtocol(false);
    termio.settleInput(80); // 等安静 80 ms（封顶 320 ms），不再固定 80 ms
    guard.restore();
    // 恢复模式之后继续清队列直到进程退出（2026-12-17）：终端处理 pop 的延迟
    // 长于沉降窗口时，这期间到达的 CSI-u 按键（Herdr 退出后 shell 上的
    // `9;5u9;5u`）会留在 cooked 队列里等 shell 读。进程没退 shell 不读，
    // ziv 仍能 TCSAFLUSH——起一个 detached 线程每 10 ms 清一次，不拖慢回收。
    termio.keepDrainingUntilExit();
    menu.ignoreInterrupt();
}

/// Turn-end / loop-top drain of the mid-turn queue into `auto_submit`
/// (2026-12-01). A leading COMMAND (typed `/…` during the generation) is
/// submitted alone — the prompt loop hands it to dispatchSlash, no turn
/// runs; it used to be injected into the model's history at a tool round
/// and cost an LLM round-trip answering "no such command". Otherwise the
/// leading run of MESSAGES is joined with '\n' as one multi-line message
/// (unchanged P4 semantics). Items behind a command stay queued: the loop
/// top calls this again on the next iteration. `last_take_echoed` keeps
/// the value of the last take for the loop-top committed echo.
fn fillAutoSubmitFromQueue(alloc: std.mem.Allocator, auto_submit: *?[]u8) void {
    if (auto_submit.* != null) return;
    if (!lineinput.queuedHas()) return;
    if (lineinput.queuedHeadIsCmd()) {
        const c = lineinput.queuedTakeAny() orelse return;
        auto_submit.* = alloc.dupe(u8, c) catch null;
        return;
    }
    var joined: std.ArrayList(u8) = .empty;
    while (!lineinput.queuedHeadIsCmd()) {
        const m = lineinput.queuedTakeAny() orelse break;
        if (joined.items.len > 0) joined.append(alloc, '\n') catch break;
        joined.appendSlice(alloc, m) catch break;
    }
    if (joined.items.len == 0) {
        joined.deinit(alloc);
        return;
    }
    auto_submit.* = joined.toOwnedSlice(alloc) catch blk: {
        joined.deinit(alloc);
        break :blk null;
    };
}





test "fillAutoSubmitFromQueue: command alone, then the message run behind it" {
    // Queue shaped like a mid-turn typing session (QUEUED_MAX = 4):
    // "/stats", "hello", "there", "/help". Each refill takes ONE command or
    // ONE run of consecutive messages ('\n'-joined), preserving the user's
    // order; a non-empty slot is left alone (turn-end priority rule).
    const a = std.testing.allocator;
    lineinput.queued_count = 0;
    lineinput.queued_read = 0;
    @memset(&lineinput.queued_done, false);
    @memset(&lineinput.queued_cmd, false);
    @memset(&lineinput.queued_echoed, false);
    defer {
        lineinput.queued_count = 0;
        lineinput.queued_read = 0;
    }
    const items = [4][]const u8{ "/stats", "hello", "there", "/help" };
    for (items, 0..) |it, i| {
        @memcpy(lineinput.queued_msgs[i][0..it.len], it);
        lineinput.queued_lens[i] = it.len;
        lineinput.queued_cmd[i] = it[0] == '/';
        lineinput.queued_wait[i] = false;
        lineinput.queued_instant[i] = false;
    }
    lineinput.queued_count = items.len;

    var slot: ?[]u8 = null;
    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("/stats", slot.?);
    a.free(slot.?);
    slot = null;

    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("hello\nthere", slot.?);
    a.free(slot.?);
    slot = null;

    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("/help", slot.?);
    a.free(slot.?);
    slot = null;

    try std.testing.expect(!lineinput.queuedHas());
    fillAutoSubmitFromQueue(a, &slot); // empty queue: no-op
    try std.testing.expect(slot == null);

    // Occupied slot is never overwritten here (callers free a stale
    // Stop/wakeup prompt first when user input should win).
    @memcpy(lineinput.queued_msgs[0][0..5], "later");
    lineinput.queued_lens[0] = 5;
    lineinput.queued_cmd[0] = false;
    lineinput.queued_count = 1;
    lineinput.queued_read = 0;
    slot = try a.dupe(u8, "occupied");
    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("occupied", slot.?);
    a.free(slot.?);
    lineinput.queued_count = 0;
    lineinput.queued_read = 0;
}

/// Append one step to the live decision trace (all strings duped; the
/// trace frees them in deinit).
const traceAddStep = decision_trace.addTraceStep; // Phase B4：实现搬到 decision_trace.zig（梯子也要用）

// Turn timing/round/trace-path state lives in util/turn_clock.zig (R2:
// three loose globals → one atomic namespaced object, single writer).





test "pasted image path: resolve unescapes and expands ~ (2026-12-16)" {
    try std.testing.expectEqualStrings("/a b/c.png", tk.pastedResolve("/a\\ b/c.png").?);
    const home = env.get("HOME") orelse return error.SkipZigTest;
    const tilde = tk.pastedResolve("~/x y.png").?;
    try std.testing.expectEqualStrings(home, tilde[0..home.len]);
    try std.testing.expectEqualStrings("/x y.png", tilde[home.len..]);
    // 放不下 → null，不截断成半个路径
    var long: [5000]u8 = @splat('a');
    long[0] = '/';
    try std.testing.expect(tk.pastedResolve(&long) == null);
}
