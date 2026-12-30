//! Slash-command dispatcher — the /-command if/else tree carved out of
//! run()'s loop body and struct-ified (P1 ⑦): ReplCtx pointer-links the
//! run() session state (single storage, no copy drift), dispatchSlash
//! returns an outcome that drives the prompt loop. Heavy command bodies
//! live beside their domains (memory_ops / config_menu / history_cmds /
//! turn_*); this module is the routing.

const std = @import("std");
const llm = @import("../llm/mod.zig");
const auth = @import("../tools/auth_mode.zig");
const config_mod = @import("../config.zig");
const lineinput = @import("../util/lineinput.zig");
const util_time = @import("../util/time.zig");
const logger = @import("../util/log.zig");
const env = @import("../util/env.zig");
const runtime_monitor = @import("../runtime/monitor.zig");
const version_mod = @import("../util/version.zig");
const fs_ops = @import("../util/fs_ops.zig");
const slash_cmds = @import("../util/slash_commands.zig");
const mcp_mod = @import("../mcp/mod.zig");
const system_prompt_mod = @import("../system_prompt.zig");
const skills_mod = @import("../skills/mod.zig");
const hooks_mod = @import("../hooks/hooks.zig");
const memory_ops = @import("../session/memory_ops.zig");
const config_menu = @import("config_menu.zig");
const effort_mod = @import("../llm/effort.zig");
const history_cmds = @import("history_cmds.zig");
const turn_ask = @import("../turn/ask.zig");
const turn_history = @import("../turn/history.zig");
const stream_mod = @import("../turn/stream.zig");

/// /run 的工具在工作线程上跑、主线程轮询按键（2026-12-15）。此前主线程同步
/// execute：`/run Bash {"command":"sleep 100"}`、`/run agent …` 起来后 Esc 无效，
/// 只能等它自己结束。取消走与 agent 回合同一个槽位（util/cancel.toolBatchCancel）
/// ——Bash / MCP 的看门狗看到它就杀进程组，agent 派发的钩子把在飞的子代理停掉。
const RunJob = struct {
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    err: ?anyerror = null,
    result: registry.ToolResult = .{ .output = "" },
    fn run(self: *@This(), def: *const registry.ToolDefinition, input: std.json.Value, al: std.mem.Allocator, io: std.Io) void {
        self.result = def.execute(al, input, io) catch |e| {
            self.err = e;
            self.done.store(true, .release);
            return;
        };
        self.done.store(true, .release);
    }
};

/// `true` = 用户按了 Esc / Ctrl-C（批次已取消，工具带着取消结果回来）。
fn runToolWithEsc(ctx: *ReplCtx, tool_name: []const u8, def: *const registry.ToolDefinition, input: std.json.Value, al: std.mem.Allocator, job: *RunJob) bool {
    cancel_mod.toolBatchReset(); // 新批次一个新槽位——上一批残留的 true 会让工具空跑
    const th = std.Thread.spawn(.{}, RunJob.run, .{ job, def, input, al, ctx.io }) catch {
        // 起不了线程（极端资源情况）：退回同步执行，行为同前。
        job.result = def.execute(al, input, ctx.io) catch |e| {
            job.err = e;
            return false;
        };
        return false;
    };
    th.detach();
    lineinput.regionBegin(ctx.w, "⚙ /run · Esc 中断");
    var frame: usize = 0;
    var last_status: i64 = 0;
    var run_cancelled = false;
    while (!job.done.load(.acquire)) {
        const n = termio.pollInput(25);
        if (n == 1) {
            if (lineinput.editorLiveKey(ctx.r, ctx.w) and !run_cancelled) {
                run_cancelled = true;
                cancel_mod.toolBatchCancel();
                lineinput.regionStatus(ctx.w, "⏳ 正在取消 /run…");
                std.Io.File.Writer.flush(ctx.file_writer) catch {};
            }
        } else if (n == 0 and !run_cancelled) {
            const now = util_time.nowMillis();
            if (now - last_status >= 500) {
                last_status = now;
                frame += 1;
                var sb: [128]u8 = undefined;
                const st = std.mem.print(&sb, "{s} /run {s} · Esc 中断", .{ format_mod.spinnerFrame(frame), tool_name }) catch "⚙ /run";
                lineinput.regionStatus(ctx.w, st);
                std.Io.File.Writer.flush(ctx.file_writer) catch {};
            }
        }
    }
    cancel_mod.toolBatchReset(); // 槽位不能带着 true 进下一个批次
    lineinput.regionEnd(ctx.w);
    return run_cancelled;
}
const session_store_mod = @import("../session/session_store.zig");
const session_store_mod_code = @import("../knowledge/code_index.zig");
const menu = @import("../util/menu.zig");
const zivroot = @import("../util/zivroot.zig");
const turn_tools = @import("../turn/tools.zig");
const registry = @import("../tools/registry.zig");
const cancel_mod = @import("../util/cancel.zig");
const format_mod = @import("../util/format.zig");
const termio = @import("../util/termio.zig");
const op_log = @import("../checkpoint/op_log.zig");
const file_history = @import("../checkpoint/file_history.zig");
const turn_clock = @import("../util/turn_clock.zig");
const rollback_mod = @import("../checkpoint/rollback.zig");
const task_store = @import("../tools/task_store.zig");
const session_notes_mod = @import("../tools/notes_store.zig");
const task_mod = @import("../task/mod.zig");
const memory_mod = @import("../memory/mod.zig");
const decision_trace = @import("../runtime/decision_trace.zig");
const runtime_registry = @import("../tools/runtime_registry.zig");
const knowledge_graph = @import("../knowledge/graph.zig");
const denial_tracker_mod = @import("../tools/denial_tracker.zig");
const mcp_connect = @import("../mcp/connect.zig");
const help_mod = @import("help.zig");
const knowledge_cmds = @import("knowledge_cmds.zig");
const env_context = @import("../tools/env_context.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher; // 直接取定义处（2026-12-29，P65 Phase A1：不再经 repl.zig 转手）
const rules_mod = @import("../rules/ziv_md.zig");
const allocator = std.heap.smp_allocator; // same stateless global as repl.zig

/// One slash-command dispatch — carved out of run()'s loop body (P1 ⑦).
/// Outcome drives the loop: .handled re-prompts, .quit ends the session,
/// .message/.skill fall through to the agent turn (skill = its body is
/// already appended as the user message).
pub const DispatchOutcome = enum { message, skill, handled, quit };

/// REPL session state shared by the prompt loop and the dispatcher — the
/// run() setup both touch, pointer-linked to run's locals so each value
/// has exactly one storage (no copy drift). Built fresh each prompt.
pub const ReplCtx = struct {
    w: *std.Io.Writer,
    ow: *std.Io.Writer,
    r: *std.Io.Reader,
    io: std.Io,
    file_writer: *std.Io.File.Writer,
    history: *std.ArrayList(llm.Message),
    switcher: *ModelSwitcher,
    current_mode: *auth.PermissionMode,
    log: *op_log.OperationLog,
    fhist: *file_history.FileHistoryState,
    rollback_engine: *rollback_mod.RollbackEngine,
    message_count: *usize,
    injected_count: *usize,
    evbus: *task_mod.EventBus,
    mem_sys: *?memory_mod.MemorySystem,
    kgraph: *?knowledge_graph.KnowledgeGraph,
    mcp_cfg: *mcp_mod.config.McpConfig,
    mcp_sessions: *std.ArrayList(*mcp_mod.session.McpSession),
    skill_loader: *skills_mod.loader.SkillLoader,
    skill_manifest: ?[]u8,
    /// /skill reload 的重建目标：指向 run() 的 skill_manifest 槽位
    /// （值字段 skill_manifest 是当前在 system 消息里的那份；reload 改写本体后紧跟着换块）。
    skill_manifest_slot: *?[]u8,
    /// ziv.md 规则块（rules/ziv_md.zig）：state 指针与 text 槽位供
    /// /agents reload；text 值快照供 /clear 重建 system 块时带上规则。
    rules_state: *rules_mod.RulesState,
    rules_text: ?[]const u8,
    rules_text_slot: *?[]u8,
    rules_fp: *rules_mod.Fingerprint,
    sys_prompt: *[]const u8,
    sys_prompt_owned: *?[]u8,
    applied_prompt_setting: *?[]const u8,
    applied_output_style: *[]const u8,
    memory_block: *?[]u8,
    /// 记忆首注状态（2026-11-27 记忆修复批次 #8/#9）：/clear 复位 injected
    /// 与重排标志、清空话题基线和去重清单——下一条消息按新话题重新注入。
    mem_injected: *bool,
    mem_block_rebuilt: *bool,
    mem_topic_baseline: *?[]f32,
    mem_block_ids: *std.ArrayList([16]u8),
    /// /context 的占用口径：与提示符百分比、压缩梯子同源的校准系数。
    token_calib: *f64,
    facts_block: *?[]u8,
    plan_block: *?[]u8,
    plan_raw_last: *?[]u8,
    /// 环境块槽位（tools/env_context.zig）：/clear 重建 system 消息时带上——
    /// 它是项目状态，换对话不换项目（重建前先刷新一次）。
    env_block: *?[]u8,
    total_input_tokens: *u64,
    total_output_tokens: *u64,
    total_cached_tokens: *u64,
    /// Time-to-first-token 累计（ms）、样本数与最近值（/stats 一行）。
    ttft_sum_ms: *u64,
    ttft_samples: *u32,
    ttft_last_ms: *i64,
    /// 思考 token 累计（2026-12-06）：/stats 的 Reasoning 行。
    total_reasoning_tokens: *u64,
    /// 诊断实测包（2026-11-10）：与 /stats 同源的原子量与累计量。
    monitor: *runtime_monitor.RuntimeMonitor,
    live_llm_calls: *std.atomic.Value(u32),
    live_llm_429s: *std.atomic.Value(u32),
    live_est_tokens: *std.atomic.Value(u32),
    live_trace: *?decision_trace.DecisionTrace,
    reg: *runtime_registry.RuntimeRegistry,
    denial_state: *denial_tracker_mod.DenialTracker,
    window_tools: *u32,
    sessions: ?*session_store_mod.SessionStore,
    window_errors: *u32,
    prompt: []const u8,
    /// 配置损坏后被迫只读（TODO P60 B6）：为真时活权限门停在 plan，/mode 与
    /// /config 的"把设置同步到活变量"不做——除非用户真的改了模式（那时清零）。
    /// 审查发现：此前打开 /config 或 /mode 选择器后按 Esc、什么都没改，也会
    /// 把只读解除。
    forced_readonly: *bool,
};

/// 输出风格切换的单一实现（/style 命令与 Ctrl+T 快捷键共用）：写
/// settings 持久化，经 reapplySystemPromptIfNeeded 立即重建 system
/// prompt 并替换 history[0] 的 system 块（memory/skill-manifest 等后续
/// 块原样保留），下一回合生效。重复切到同值时 reapply 双键短路幂等。
pub fn applyOutputStyle(
    switcher: *ModelSwitcher,
    applied_prompt_setting: *?[]const u8,
    applied_output_style: *[]const u8,
    sys_prompt_owned: *?[]u8,
    sys_prompt: *[]const u8,
    history: *std.ArrayList(llm.Message),
    alloc: std.mem.Allocator,
    io: std.Io,
    next_style: []const u8,
) !void {
    switcher.settings.output_style = try alloc.dupe(u8, next_style);
    config_mod.saveSettings(&switcher.settings, alloc, io) catch {};
    // 保存之后刷新热重载基线（2026-12-12，P49 C16）：7 处 saveSettings 调用点
    // 里只有这里漏了。不刷新的话，下一个提示符指纹对不上 → 一次假的
    // "settings reloaded"，顺带把 /model <名>（只改运行时、不落盘）切过去的
    // 模型回卷成默认。pty S75 锁定。
    _ = config_mod.refreshBaseline(alloc, io);
    turn_history.reapplySystemPromptIfNeeded(applied_prompt_setting, applied_output_style, sys_prompt_owned, sys_prompt, history, alloc, switcher.settings.system_prompt, next_style);
}

/// 对话边界收尾（修复批复审 I-1/I-2）：/clear 与 /resume 共用**一份**序列。
/// 此前两处各抄一份，/resume 那份抄漏了当时的反思收尾、话题基线与去重清单的自洽——
/// 「清了基线和清单、却留着按旧对话排的记忆块」让漂移重排在恢复后永不
/// 触发、尾注去重失效（复审确认的回归）。
///
/// 做的事，按顺序：
///   1. 对即将被换走的对话跑记忆提取（与 /quit 同口径）；
///   2. 工具 / 报错窗口清零（留着被换走对话的数字会污染 /diagnose）；
///   3. 清会话笔记（记的是被换走的对话）；
///   4. 摘掉关键事实块（同理）；
///   5. epoch +1（旧 rewind 点不再索引新对话）、ToolRecall 起点前移；
///   6. 记忆注入状态整体复位：摘掉记忆块、injected 清零、话题基线与去重
///      清单作废——**下一条消息按新对话的话题重新注入**。记忆块不是项目
///      状态（它是按某一段对话排的序），换了对话就该重排。
///   7. （2026-12-11）工作记忆里上一段对话的规矩清掉；事件环清空——会话
///      信号不跨对话（先提取：存档尾部要带上一段的信号）。
/// 调用方随后自己 clearHistory / 重建或保留 system 消息。
/// 对话里最后一条用户提示的时间戳（普通提示或技能帧；没有 → 0）。
fn lastPromptTs(history: *const std.ArrayList(llm.Message)) i64 {
    var i = history.items.len;
    while (i > 0) : (i -= 1) {
        const m = history.items[i - 1];
        if (m.role != .user) continue;
        if (m.is_prompt or memory_ops.skillTaskText(m) != null) return m.timestamp;
    }
    return 0;
}

/// /undo、/rewind 把对话截回去之后：被截掉的那些用户消息里立的规矩一并作废
/// （工作记忆，2026-12-11 审查）。调用方在截之前记下最后一条提示的时间戳；
/// 截之后它变了 = 有提示被撤走——从那一条起（含）全部作废。压缩也会拿走
/// 消息，但那是另一条路（保留块会把规矩留下），不经过这里。
fn dropRulesRemovedWith(ctx: *ReplCtx, last_prompt_before: i64) void {
    const ms = if (ctx.mem_sys.*) |*m| m else return;
    if (lastPromptTs(ctx.history) == last_prompt_before) return;
    _ = ms.dropSessionRulesFrom(last_prompt_before);
}

fn closeConversation(ctx: *ReplCtx) void {
    // 破坏性命令的「第一次拒 / 第二次问 / 点头过的」是会话内的记忆：归零。
    turn_ask.resetDestructiveGate(allocator);
    turn_ask.resetClassifierSuspension();
    if (ctx.mem_sys.*) |*ms| {
        memory_ops.sessionEndExtraction(ms, if (ctx.kgraph.*) |*g| g else null, ctx.history, ctx.evbus, ctx.w, ctx.file_writer, allocator, ctx.io, memory_ops.backgroundLlmConfig(allocator, ctx.switcher), ctx.switcher.settings.max_tokens, ctx.monitor);
        ms.clearSessionRules();
    }
    ctx.evbus.clear();
    // 工具 / 报错窗口清零：留着被换走那段对话的数字会污染 /diagnose。
    memory_ops.resetToolWindow(ctx.window_tools, ctx.window_errors);
    // 监控按规则的计数 likewise：会话信号不跨对话，计数也不跨。
    ctx.monitor.resetFailCounts();
    session_notes_mod.clear();
    // 摘块 + 释放走 dropSystemBlock：摘不掉（内存不足）就留着文本和槽位——
    // /clear 紧接着整体重建 system 消息，/resume 之后还继续用（第三轮复审 n-3）。
    if (ctx.facts_block.*) |fb| {
        if (turn_history.dropSystemBlock(ctx.history, allocator, fb)) ctx.facts_block.* = null;
    }
    if (ctx.memory_block.*) |mb| {
        if (turn_history.dropSystemBlock(ctx.history, allocator, mb)) ctx.memory_block.* = null; // the end-of-session defer must not double-free
    }
    ctx.injected_count.* = 0;
    ctx.mem_injected.* = false;
    ctx.mem_block_rebuilt.* = false;
    if (ctx.mem_topic_baseline.*) |old| allocator.free(old);
    ctx.mem_topic_baseline.* = null;
    ctx.mem_block_ids.clearRetainingCapacity();
    ctx.log.bumpEpoch();
    ctx.log.setRecallFloor();
}

/// /skill reload 与 /skill remove 共用：重扫技能目录 → 同步补全 → 重建 system
/// 提示里的技能清单块（只换清单块，其余块原样保留，见 dispatchSlash 里的
/// 说明）。返回 system 消息是否已与新清单一致（复审 N-h）：
///   · remove 此前只做了第一步——清单块和补全里还留着已删除的技能，模型会去
///     调一个不存在的技能；
///   · reload 此前先释放旧清单再改 history，还不看替换函数的返回值：内存
///     不足时旧清单已被释放、history 没改成（块里挂着已释放的文本），却
///     打印"已同步"。现在先建新清单、再改 history、最后才释放旧的；改不
///     成就保留旧清单并如实返回 false。
/// 只有内存不足时才会返回 false。
fn rescanSkills(ctx: *ReplCtx) bool {
    ctx.skill_loader.reload();
    // Completion catalog follows the rescan (skills are /<name> commands in
    // the popup and the coloring).
    ctx.skill_loader.pushToPopup();
    const old: ?[]u8 = ctx.skill_manifest_slot.*;
    // 建不出清单（内存不足）就是没同步成——哪怕新旧都是空的也不报"已同步"
    // （第三轮复审 n-1）。返回 null 则是合法的"没有可列的技能"，不算失败。
    const new: ?[]u8 = ctx.skill_loader.buildManifest(allocator, 300) catch return false;
    if (new) |nm| {
        // 比对只认旧清单的指针身份（replaceSystemBlockByIdentity 不解引用旧文本）。
        if (ctx.history.items.len > 0 and !turn_history.replaceSystemBlockByIdentity(ctx.history, allocator, old, nm)) {
            // 没换成（内存不足）：history 里还是旧块。新清单不进槽位——否则
            // /clear 重建 system 消息时会凭空多出一份清单。旧清单继续生效。
            allocator.free(nm);
            return false;
        }
        if (old) |om| allocator.free(om);
        ctx.skill_manifest_slot.* = nm;
        ctx.skill_manifest = nm;
        return true;
    }
    // 新清单为空：没有技能了，或者（还有技能却）建不出来。
    if (old) |om| {
        if (ctx.history.items.len > 0) {
            const removed = turn_history.replaceSystemBlockByIdentity(ctx.history, allocator, om, null);
            if (!removed and turn_history.systemBlockPresent(ctx.history, om)) return false; // 内存不足：块还在
        }
        allocator.free(om);
    }
    ctx.skill_manifest_slot.* = null;
    ctx.skill_manifest = null;
    return true;
}

pub fn dispatchSlash(ctx: *ReplCtx, input_orig: []const u8) !DispatchOutcome {
    // S2 submit shape: the popup's Tab adopt leaves "/name " (trailing
    // space) and Enter sends it as-is — the exact-match arms below use
    // eql and would reject it. Single-line slash inputs are uniformly
    // right-trimmed; argument payloads keep their interior spacing.
    const input = if (std.mem.startsWith(u8, input_orig, "/") and std.mem.indexOfScalar(u8, input_orig, '\n') == null)
        std.mem.trim(u8, input_orig, " \t")
    else
        input_orig;
    // ──── Meta commands ────
    // Multi-line input (pasted text, `\`+Enter drafts) is always a
    // MESSAGE — a pasted blob that happens to start with '/' must not
    // trip the command dispatcher.
    if (std.mem.startsWith(u8, input, "/") and std.mem.indexOfScalar(u8, input, '\n') == null) {
        if (std.ascii.eqlIgnoreCase(input, "/quit") or std.ascii.eqlIgnoreCase(input, "/q") or std.ascii.eqlIgnoreCase(input, "/exit")) {
            // Session-end extraction on whatever the window still holds:
            // killing the window mid-exit used to lose the whole session's
            // learnings (the independent reflection step was folded into
            // extraction on 2026-12-11).
            if (ctx.mem_sys.*) |*ms| {
                // 两档决策收敛在 memory_ops.sessionEndExtraction（2026-11-27）：
                // 有模型 → 只存档、下次启动后台提取；没有模型 → 关键词兜底。
                memory_ops.sessionEndExtraction(ms, if (ctx.kgraph.*) |*g| g else null, ctx.history, ctx.evbus, ctx.w, ctx.file_writer, allocator, ctx.io, memory_ops.backgroundLlmConfig(allocator, ctx.switcher), ctx.switcher.settings.max_tokens, ctx.monitor);
            }
            // Visibility: queued-but-unsent messages die with the
            // session — say so instead of dropping silently.
            if (lineinput.queuedHas()) {
                try std.Io.Writer.print(ctx.w, "\x1b[2m  [{d} 条排队消息未发送，已丢弃]\x1b[0m\n", .{lineinput.queuedCount()});
            }
            if (ctx.sessions) |st| {
                st.flush(ctx.history.items);
                st.markExit(true);
            }
            // MCP 子进程在 Goodbye 之前收（2026-12-30，见 mcp/connect.shutdownSessions）：
            // 此前断连是 repl 最晚跑的 defer，而 Goodbye 一出外部就可能 SIGTERM / SIGHUP。
            mcp_connect.shutdownSessions(ctx.mcp_sessions, ctx.reg, ctx.io);
            try std.Io.Writer.writeAll(ctx.w, "Goodbye!\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .quit;
        } else if (std.mem.eql(u8, input, "/help") or std.mem.eql(u8, input, "/h")) {
            try help_mod.printHelp(ctx.w);
            // Dynamic catalog tail: skills are invocable commands (/<name>)
            // but live in the loader, not the static table — list them so
            // /help answers "what can I type" in one place.
            if (ctx.skill_loader.skills.items.len > 0) {
                try std.Io.Writer.writeAll(ctx.w, "\nSkills (invoke with /<name>, manage with /skills):\n");
                for (ctx.skill_loader.skills.items) |skill| {
                    try std.Io.Writer.print(ctx.w, "  /{s} — {s}\n", .{ skill.name, skill.description });
                }
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/mcp")) {
            const rest_mcp_in = std.mem.trim(u8, input[4..], " \t");
            // 选择器（2026-12-10）：交互终端下 remove / connect / disconnect
            // 不带服务器名 → 从已配置的服务器里选；不带参数仍是列表（它在
            // 回合中属于「轮间只读显示」，不能变成等人按键的菜单）。选出来的
            // 写法之后与手输走同一段代码。
            var picked_mcp: [192]u8 = undefined;
            var rest_mcp = rest_mcp_in;
            if (menu.isTty()) {
                rest_mcp = (try completeMcpArgs(ctx, allocator, rest_mcp, &picked_mcp)) orelse {
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
            }
            if (rest_mcp.len == 0 or std.mem.eql(u8, rest_mcp, "list")) {
                if (ctx.mcp_cfg.servers.items.len == 0) {
                    try std.Io.Writer.writeAll(ctx.w, "  No MCP servers configured. /mcp install <name> | /mcp add <name> <command>\n\n");
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "  MCP servers:\n");
                    for (ctx.mcp_cfg.servers.items) |srv| {
                        const sess = mcp_connect.findMcpSession(ctx.mcp_sessions.items, srv.name);
                        const state = if (sess) |ss| (if (ss.connected) "connected" else "down") else "off";
                        try std.Io.Writer.print(ctx.w, "    {s} [{s}] — {s}\n", .{ srv.name, state, if (srv.url) |u| u else srv.command });
                    }
                    try std.Io.Writer.writeAll(ctx.w, "\n");
                }
            } else if (std.mem.startsWith(u8, rest_mcp, "install ")) {
                const want = std.mem.trim(u8, rest_mcp[8..], " \t");
                var found = false;
                for (mcp_mod.config.McpConfig.known_servers) |ks| {
                    if (std.mem.eql(u8, ks.name, want)) {
                        try ctx.mcp_cfg.upsert(ks.name, ks.command);
                        try std.Io.Writer.print(ctx.w, "  Installed {s} -> {s}\n  Connect with: /mcp connect {s}\n\n", .{ ks.name, ks.command, ks.name });
                        found = true;
                        break;
                    }
                }
                if (!found) try std.Io.Writer.print(ctx.w,
                    \\  Unknown package '{s}'. Known: playwright, filesystem, memory, fetch, sequential-thinking
                    \\  任意服务器直接装：/mcp add <名> npx -y <包名>   或   /mcp add <名> https://<host>/mcp
                    \\
                , .{want});
            } else if (std.mem.startsWith(u8, rest_mcp, "add ")) {
                const args_str = std.mem.trim(u8, rest_mcp[4..], " \t");
                const sp = std.mem.indexOfScalar(u8, args_str, ' ') orelse {
                    try std.Io.Writer.writeAll(ctx.w, "  Usage: /mcp add <name> <command...>\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                const val = std.mem.trim(u8, args_str[sp + 1 ..], " \t");
                if (std.mem.startsWith(u8, val, "http://") or std.mem.startsWith(u8, val, "https://")) {
                    try ctx.mcp_cfg.upsertUrl(args_str[0..sp], val);
                } else {
                    try ctx.mcp_cfg.upsert(args_str[0..sp], val);
                }
                try std.Io.Writer.print(ctx.w, "  Added. Connect with: /mcp connect {s}\n\n", .{args_str[0..sp]});
            } else if (std.mem.startsWith(u8, rest_mcp, "remove ")) {
                const want = std.mem.trim(u8, rest_mcp[7..], " \t");
                if (mcp_connect.findMcpSession(ctx.mcp_sessions.items, want)) |sess| {
                    mcp_mod.session.unbridgeSessionTools(sess, ctx.reg);
                    sess.disconnect(ctx.io);
                    // 会话对象一并销毁（2026-12-20）：remove 已释放配置条目，
                    // 留在列表里的会话还持着它的借用指针（cfg_name/cfg_url/
                    // env/headers）——悬空到下一次重构就是 UAF。工具已摘桥、
                    // 连接已断，deinit 收自持资源后从列表摘除。**例外**：还有
                    // 调用在飞（call_mutex 被工具线程持有）时不能销毁——飞行
                    // 中的 trampoline 拿着指回会话的指针，此刻 deinit 就是
                    // UAF。退回旧行为（留在列表、对象存活），配置条目已释放
                    // 的悬空借用由「下一次同名 add + connect 走 reap 路径」收。
                    if (sess.call_mutex.tryLock()) {
                        sess.call_mutex.unlock(ctx.io);
                        sess.deinit();
                        allocator.destroy(sess);
                        for (ctx.mcp_sessions.items, 0..) |s, i| {
                            if (s == sess) {
                                _ = ctx.mcp_sessions.orderedRemove(i);
                                break;
                            }
                        }
                    } else {
                        std.Io.Writer.print(ctx.w, "  \x1b[2m[{s} 有调用在飞——会话对象留待下次连接时回收]\x1b[0m\n", .{want}) catch {};
                    }
                }
                if (ctx.mcp_cfg.remove(want)) {
                    try std.Io.Writer.print(ctx.w, "  Removed {s}\n\n", .{want});
                } else {
                    try std.Io.Writer.print(ctx.w, "  No such server: {s}\n\n", .{want});
                }
            } else if (std.mem.startsWith(u8, rest_mcp, "connect ")) {
                const want = std.mem.trim(u8, rest_mcp[8..], " \t");
                const entry = ctx.mcp_cfg.find(want) orelse {
                    try std.Io.Writer.print(ctx.w, "  No such server: {s} (see /mcp list)\n\n", .{want});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                try mcp_connect.connectMcpServer(entry, ctx.mcp_sessions, ctx.reg, allocator, ctx.io, ctx.w, ctx.file_writer, 0, ctx.switcher.settings.mcp_trust_readonly_hint);
            } else if (std.mem.startsWith(u8, rest_mcp, "disconnect ")) {
                const want = std.mem.trim(u8, rest_mcp[11..], " \t");
                if (mcp_connect.findMcpSession(ctx.mcp_sessions.items, want)) |sess| {
                    mcp_mod.session.unbridgeSessionTools(sess, ctx.reg);
                    sess.disconnect(ctx.io);
                    try std.Io.Writer.print(ctx.w, "  {s} disconnected\n\n", .{want});
                } else {
                    try std.Io.Writer.print(ctx.w, "  {s} was not connected\n\n", .{want});
                }
            } else {
                try std.Io.Writer.writeAll(ctx.w, "  Usage: /mcp [list|install|add|remove|connect|disconnect] ...\n\n");
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/skills")) {
            if (ctx.skill_loader.skills.items.len == 0 and ctx.skill_loader.problems.items.len == 0) {
                try std.Io.Writer.writeAll(ctx.w, "  No skills found. /skill new <名> 创建，或放 SKILL.md 到 ~/.config/ziv/skills/<名>/ 或 .ziv/skills/<名>/，然后 /skill reload\n\n");
            } else {
                try std.Io.Writer.writeAll(ctx.w, "  Skills (invoke with /<name>):\n");
                for (ctx.skill_loader.skills.items) |skill| {
                    try std.Io.Writer.print(ctx.w, "    /{s} — {s} [{s}]\n", .{ skill.name, skill.description, @tagName(skill.source) });
                }
                // Failed packs are visible, not silent: an invalid
                // frontmatter used to look exactly like "not installed".
                if (ctx.skill_loader.problems.items.len > 0) {
                    try std.Io.Writer.writeAll(ctx.w, "  ⚠ 未加载（修复后 /skill reload）:\n");
                    for (ctx.skill_loader.problems.items) |p| {
                        try std.Io.Writer.print(ctx.w, "    {s}: {s}\n", .{ p.dir, p.reason });
                    }
                }
                try std.Io.Writer.writeAll(ctx.w, "\n");
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/skill") or std.mem.startsWith(u8, input, "/skill ")) {
            // Skill 管理：new/show/remove/reload。注意与 /skills 及
            // /<技能名> 调用的边界——本分支在前（内置命令优先），名为
            // "skill" 的用户技能会被遮蔽（保留名）。
            const rest_in = std.mem.trim(u8, input[6..], " \t");
            // 选择器（2026-12-10）：交互终端下不带子命令 → 子菜单；show /
            // remove 不带技能名 → 从已加载的技能里选。选出来的写法之后与手输
            // 走同一段代码（带参行为一字未变）；管道 / 脚本仍是原来的用法提示。
            var picked: [224]u8 = undefined;
            var rest = rest_in;
            if (menu.isTty()) {
                rest = (try completeSkillArgs(ctx, allocator, rest, &picked)) orelse {
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
            }
            if (rest.len == 0) {
                try std.Io.Writer.writeAll(ctx.w,
                    \\  用法:
                    \\    /skill new <名>     创建技能模板（项目级 .ziv/skills/<名>/SKILL.md）
                    \\    /skill show <名>    查看技能全文（frontmatter + 正文）
                    \\    /skill remove <名>  删除技能（确认后删整个目录）
                    \\    /skill reload       重扫技能目录，立即生效（无需重启会话）
                    \\
                    \\
                );
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.eql(u8, rest, "reload")) {
                // 清单重建 + 同步 history[0]（2026-11-27 记忆修复批次 #12）：
                // **只换清单块**，其余块（记忆 / 规则 / 计划 / 关键事实）原样
                // 保留。旧实现按"system → 记忆 → 清单 → 规则"的固定清单重建，
                // 计划块（T8）和关键事实块（T4.2）被静默丢掉——而
                // refreshPlanAnchor 按内容指纹判断"没变"不会再补回来，直到
                // plan.md 被改动。更早的版本连规则块也丢过（code-review
                // 2026-11-11），同一个坑的第二次。
                // 2026-11-27 修复批 A1：手写的"重建块数组"容量少算一个，有
                // 技能时 reload 直接 index out of bounds panic。改用三个已有
                // 单测覆盖的原语，四种组合不再有手写算术：
                //   有旧清单 + 新非空 → 换块；有旧清单 + 新为空 → 删块；
                //   无旧清单 + 新非空 → 追加；无旧清单 + 新为空 → 不动。
                // 全部收在 rescanSkills 里（与 /skill remove 共用，见那里）。
                const synced = rescanSkills(ctx);
                try std.Io.Writer.print(ctx.w, "  已重扫：{d} 个技能", .{ctx.skill_loader.skills.items.len});
                if (ctx.skill_loader.problems.items.len > 0) {
                    try std.Io.Writer.print(ctx.w, "，{d} 个未加载（/skills 查看）", .{ctx.skill_loader.problems.items.len});
                }
                if (synced) {
                    try std.Io.Writer.writeAll(ctx.w, "。system 提示清单已同步。\n\n");
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "。system 提示清单没有同步（内存不足），模型看到的仍是旧清单——稍后再跑一次 /skill reload。\n\n");
                }
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.startsWith(u8, rest, "new ")) {
                const name = std.mem.trim(u8, rest[4..], " \t");
                if (name.len == 0 or name.len > 64) {
                    try std.Io.Writer.writeAll(ctx.w, "  名字长度需 1-64\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                }
                // Path-safety: the name becomes a directory — reject
                // separators and traversal outright.
                for (name) |ch| {
                    if (ch == '/' or ch == '\\' or ch < 0x20) {
                        try std.Io.Writer.writeAll(ctx.w, "  名字不能包含路径分隔符\n\n");
                        try std.Io.File.Writer.flush(ctx.file_writer);
                        return .handled;
                    }
                }
                if (std.mem.indexOf(u8, name, "..") != null) {
                    try std.Io.Writer.writeAll(ctx.w, "  名字不能包含 ..\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                }
                var pb: [std.fs.max_path_bytes]u8 = undefined;
                const rel = std.mem.print(&pb, "skills/{s}/SKILL.md", .{name}) catch {
                    try std.Io.Writer.writeAll(ctx.w, "  路径过长\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                var zb: [std.fs.max_path_bytes]u8 = undefined;
                const abs = zivroot.sub(&zb, rel);
                var db: [std.fs.max_path_bytes]u8 = undefined;
                const rel_dir = std.mem.print(&db, "skills/{s}", .{name}) catch "";
                if (rel_dir.len > 0) {
                    var db2: [std.fs.max_path_bytes]u8 = undefined;
                    const dir_abs = zivroot.sub(&db2, rel_dir);
                    std.Io.Dir.cwd().createDirPath(ctx.io, dir_abs) catch {};
                }
                const tmpl = allocator.print(
                    \\---
                    \\name: {s}
                    \\description: 一句话说明这个技能做什么（必填——无它模型无法判断何时使用）
                    \\when_to_use: 什么场景下该触发这个技能
                    \\tools: FileRead, Grep
                    \\---
                    \\
                    \\# {s}
                    \\
                    \\- 步骤一
                    \\- 步骤二
                    \\
                    \\任务参数经 $ARGUMENTS 占位注入正文。
                    \\
                , .{ name, name }) catch {
                    try std.Io.Writer.writeAll(ctx.w, "  模板生成失败（内存）\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                defer allocator.free(tmpl);
                std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = abs, .data = tmpl }) catch {
                    try std.Io.Writer.print(ctx.w, "  写入失败: {s}\n\n", .{abs});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                try std.Io.Writer.print(ctx.w, "  已创建: {s}\n  编辑后运行 /skill reload 生效；/skills 查看。\n\n", .{abs});
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.startsWith(u8, rest, "show ")) {
                const name = std.mem.trim(u8, rest[5..], " \t");
                const skill = ctx.skill_loader.findByName(name) orelse {
                    try std.Io.Writer.print(ctx.w, "  无此技能: {s}（/skills 列出）\n\n", .{name});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, skill.path, allocator, .limited(256 * 1024)) catch {
                    try std.Io.Writer.print(ctx.w, "  读取失败: {s}\n\n", .{skill.path});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                defer allocator.free(text);
                try std.Io.Writer.print(ctx.w, "  ── {s}（{s}）──\n", .{ skill.name, skill.path });
                var at_ls = false;
                try memory_ops.writeMarginLines(ctx.w, text, "  ", &at_ls);
                if (!at_ls) try std.Io.Writer.writeAll(ctx.w, "\n");
                try std.Io.Writer.writeAll(ctx.w, "\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.startsWith(u8, rest, "remove ")) {
                const name = std.mem.trim(u8, rest[7..], " \t");
                const skill = ctx.skill_loader.findByName(name) orelse {
                    try std.Io.Writer.print(ctx.w, "  无此技能: {s}（/skills 列出）\n\n", .{name});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                const dir_of = std.fs.path.dirname(skill.path) orelse {
                    try std.Io.Writer.writeAll(ctx.w, "  路径异常，拒绝删除\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                // Destructive: explicit confirmation with the full path.
                // Piped (non-TTY) sessions are REFUSED outright — the
                // confirmation selector reads raw keys and would consume
                // the piped command stream (a digit byte selects outright).
                if (!menu.isTty()) {
                    try std.Io.Writer.print(ctx.w, "  /skill remove 需要交互终端确认（管道模式拒绝）。路径: {s}\n\n", .{dir_of});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                }
                // 确认前把要删的完整路径摆出来（注释一直写着 "with the full path"，
                // 菜单标题里却没有——第四轮复审 nit）。
                try std.Io.Writer.print(ctx.w, "  将删除整个目录：{s}\n", .{dir_of});
                const items = [_][]const u8{ "删除（整个目录）", "取消" };
                const pick = (menu.select(ctx.w, ctx.r, ctx.file_writer, "确认删除？", &items, 1) catch null) orelse {
                    try std.Io.Writer.writeAll(ctx.w, "  已取消\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                if (pick != 0) {
                    try std.Io.Writer.writeAll(ctx.w, "  已取消\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                }
                std.Io.Dir.cwd().deleteTree(ctx.io, dir_of) catch {
                    try std.Io.Writer.print(ctx.w, "  删除失败: {s}\n\n", .{dir_of});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                // 删完与 reload 走同一条路：重扫 + 同步补全 + 换 system 提示里的
                // 清单块。此前只重扫——清单块里还留着已删除的技能（复审 N-h）。
                // 提示里的路径先拷一份：dir_of 是 skill.path 的子切片，重扫第一步
                // 就把它释放了（第三轮复审 I-2：此前打印的是已释放的内存）。
                const dir_copy: ?[]u8 = allocator.dupe(u8, dir_of) catch null;
                defer if (dir_copy) |dc| allocator.free(dc);
                const synced = rescanSkills(ctx);
                try std.Io.Writer.print(ctx.w, "  已删除 {s}（剩 {d} 个技能）", .{ dir_copy orelse "(路径已释放)", ctx.skill_loader.skills.items.len });
                if (!synced) try std.Io.Writer.writeAll(ctx.w, "；system 提示清单没有同步（内存不足），模型看到的仍是旧清单——稍后 /skill reload");
                try std.Io.Writer.writeAll(ctx.w, "\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            try std.Io.Writer.print(ctx.w, "  未知子命令: {s}（/skill 查看用法）\n\n", .{rest});
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/agents")) {
            // Project rules management (rules/ziv_md.zig): ziv.md is the
            // single source; AGENTS.md/CLAUDE.md are foreign bootstrap
            // material. /agents sync refreshes only the fenced external
            // region of ziv.md.
            const rest_a = std.mem.trim(u8, input[7..], " \t");
            if (rest_a.len == 0) {
                const st = ctx.rules_state.*;
                try std.Io.Writer.writeAll(ctx.w, "  项目规则（ziv.md 单一源，大小写不敏感识别）:\n");
                if (st.global) |g| {
                    const gt: []const u8 = if (g.truncated) "（已截断）" else "";
                    try std.Io.Writer.print(ctx.w, "    全局: {s} · ~{d} tokens{s}\n", .{ g.path, g.full_tokens, gt });
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "    全局: 无（~/.config/ziv/ziv.md，纯手写不自动生成）\n");
                }
                if (st.project) |p| {
                    const pt: []const u8 = if (p.truncated) "（已截断）" else "";
                    try std.Io.Writer.print(ctx.w, "    项目: {s} · ~{d} tokens{s}\n", .{ p.path, p.full_tokens, pt });
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "    项目: 无（有 AGENTS.md/CLAUDE.md 时 /agents init 可整合生成）\n");
                }
                try std.Io.Writer.writeAll(ctx.w,
                    \\  子命令: /agents init（生成/整合） · /agents sync（刷新外来内容区） · /agents reload（重读注入）
                    \\
                );
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.eql(u8, rest_a, "init")) {
                if (rules_mod.maybeGenerate(allocator, ctx.io)) |gp| {
                    defer allocator.free(gp);
                    try std.Io.Writer.print(ctx.w, "  已生成 {s}（整合自 AGENTS.md/CLAUDE.md，此后以它为准）\n", .{gp});
                    ctx.rules_fp.* = rules_mod.fingerprint(ctx.io);
                    _ = turn_history.reloadRulesBlock(ctx.history, ctx.rules_state, ctx.rules_text_slot, allocator, ctx.io, ctx.w, ctx.file_writer);
                    ctx.rules_text = ctx.rules_text_slot.*;
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "  未生成：ziv.md 已存在，或项目根没有 AGENTS.md/CLAUDE.md\n\n");
                }
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.eql(u8, rest_a, "sync")) {
                switch (rules_mod.syncExternal(allocator, ctx.io)) {
                    .replaced => |r| {
                        try std.Io.Writer.print(ctx.w, "  已刷新外来内容区（来源：{s}{s}{s}）；标记区外的专属规则原样保留\n", .{
                            if (r.agents) "AGENTS.md" else "",
                            if (r.agents and r.claude) " + " else "",
                            if (r.claude) "CLAUDE.md" else "",
                        });
                    },
                    .regenerated => |r| {
                        try std.Io.Writer.print(ctx.w, "  ziv.md 无标记区——已备份到 ziv.md.bak 并重新整合（来源：{s}{s}{s}；自定义内容请从备份找回）\n", .{
                            if (r.agents) "AGENTS.md" else "",
                            if (r.agents and r.claude) " + " else "",
                            if (r.claude) "CLAUDE.md" else "",
                        });
                    },
                    .no_ziv_md => try std.Io.Writer.writeAll(ctx.w, "  项目根没有 ziv.md（先 /agents init）\n"),
                    .no_foreign_files => try std.Io.Writer.writeAll(ctx.w, "  项目根没有 AGENTS.md/CLAUDE.md——没有可同步的外来内容\n"),
                    .write_failed => try std.Io.Writer.writeAll(ctx.w, "  写入失败（权限/磁盘？）\n"),
                }
                ctx.rules_fp.* = rules_mod.fingerprint(ctx.io);
                _ = turn_history.reloadRulesBlock(ctx.history, ctx.rules_state, ctx.rules_text_slot, allocator, ctx.io, ctx.w, ctx.file_writer);
                ctx.rules_text = ctx.rules_text_slot.*;
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (std.mem.eql(u8, rest_a, "reload")) {
                if (turn_history.reloadRulesBlock(ctx.history, ctx.rules_state, ctx.rules_text_slot, allocator, ctx.io, ctx.w, ctx.file_writer)) {
                    ctx.rules_text = ctx.rules_text_slot.*;
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "  ziv.md 无变化或无内容\n\n");
                }
                ctx.rules_fp.* = rules_mod.fingerprint(ctx.io);
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            try std.Io.Writer.print(ctx.w, "  未知子命令: {s}（/agents 查看用法）\n\n", .{rest_a});
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/style")) {
            // Concise Output Style：/style 查看；/style concise|default 切换
            // （也绑 Ctrl+T 快捷键，两入口同一实现 applyOutputStyle）。
            const rest_in = std.mem.trim(u8, input[6..], " \t");
            // 不带参数（2026-12-10）：交互终端出两档选择器，选中后走与带参
            // 完全相同的一段；管道 / 脚本仍是原来的一行状态。
            var rest = rest_in;
            if (rest.len == 0 and menu.isTty()) {
                const cur_is_concise = std.mem.eql(u8, ctx.switcher.settings.output_style, "concise");
                var lb: [2][96]u8 = undefined;
                var items = [_][]const u8{
                    "default — 完整叙述",
                    "concise — 结果优先（省略开场白 / 过程 / 结尾复述）",
                };
                // 当前档标 ●、光标落上去（INV4：菜单显示的当前值 = 实际值）。
                items[if (cur_is_concise) 1 else 0] = config_menu.try_std_fmt(&lb[0], "{s}  ●", .{items[if (cur_is_concise) 1 else 0]});
                const sp = (menu.select(ctx.w, ctx.r, ctx.file_writer, "输出风格（Esc 取消 · 也可会话中 Ctrl+T 互切）:", &items, if (cur_is_concise) 1 else 0) catch null) orelse {
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                rest = if (sp == 0) "default" else "concise";
            }
            if (rest.len == 0) {
                try std.Io.Writer.print(ctx.w, "  当前输出风格: {s}（default / concise；/style concise 或 Ctrl+T 切换）\n\n", .{ctx.switcher.settings.output_style});
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (!system_prompt_mod.styleValid(rest)) {
                try std.Io.Writer.print(ctx.w, "  未知风格 {s}（可选：default, concise）\n\n", .{rest});
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            try applyOutputStyle(ctx.switcher, ctx.applied_prompt_setting, ctx.applied_output_style, ctx.sys_prompt_owned, ctx.sys_prompt, ctx.history, allocator, ctx.io, rest);
            try std.Io.Writer.print(ctx.w, "  输出风格已切换: {s}（下一回合生效）\n\n", .{rest});
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/tools")) {
            try std.Io.Writer.writeAll(ctx.w, "Registered tools:\n");
            for (ctx.reg.definitions()) |tool| {
                const safety = if (tool.is_concurrency_safe_fn != null) "safe" else "serial";
                try std.Io.Writer.print(ctx.w, "  {s} - {s} [{s}|{s}]\n", .{
                    tool.name,
                    tool.description,
                    if (tool.is_read_only) "read" else "write",
                    safety,
                });
            }
            try std.Io.Writer.print(ctx.w, "\n  Total: {d} tools\n\n", .{ctx.reg.count()});
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/run ")) {
            const rest = input[5..];
            const space_idx = std.mem.indexOfScalar(u8, rest, ' ') orelse {
                try std.Io.Writer.writeAll(ctx.w, "Usage: /run <ToolName> <json-input>\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            const tool_name = rest[0..space_idx];
            const json_str = rest[space_idx + 1 ..];

            // Per-command arena: the DOM (and every string the tool
            // pulled out of it) dies at the end of the /run arm.
            var run_arena = std.heap.ArenaAllocator.init(allocator);
            defer run_arena.deinit();
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, run_arena.allocator(), json_str, .{}) catch {
                try std.Io.Writer.writeAll(ctx.w, "Invalid JSON input\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };

            // TUI v2：/run 与 agent 回合同一工具头格式（⏺ Name(args)，
            // stream.zig 单一事实源）——信息呈现的一致性。
            stream_mod.printToolCallPreview(ctx.w, allocator, tool_name, parsed);
            try std.Io.File.Writer.flush(ctx.file_writer);
            logger.info("Tool /run: {s}", .{tool_name});

            // Permission gate — /run goes through the same pipeline as
            // agent-loop tool calls (previously it bypassed the mode
            // entirely, letting Plan mode perform writes).
            const run_tool = ctx.reg.findByName(tool_name) orelse {
                try std.Io.Writer.print(ctx.w, "  Unknown tool: {s}\n\n", .{tool_name});
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            if (!try turn_ask.permissionGate(run_tool, parsed, ctx.current_mode.*, ctx.switcher, allocator, ctx.r, ctx.w, ctx.ow, ctx.file_writer, ctx.denial_state)) return .handled;

            // M6 Hooks：/run 与 agent 回合同一条纪律（权限语义 /run 一直是
            // 操作员直达豁免，但钩子不是权限——guard/lint 对手工触发同样
            // 该生效，否则「/run 测钩子没反应」会成为一桩悬案）。放在文件
            // 备份之前：被阻断的编辑根本不该发生，也就不该留编辑前快照。
            if (hooks_mod.preToolUse(allocator, ctx.io, tool_name, parsed)) |block_msg| {
                try std.Io.Writer.print(ctx.w, "  \x1b[31mBLOCKED by PreToolUse hook:\x1b[0m\n", .{});
                turn_tools.printToolBody(ctx.w, block_msg, null);
                try std.Io.Writer.writeAll(ctx.w, "\n");
                allocator.free(block_msg);
                _ = ctx.log.record(tool_name, "pre-hook", "blocked", null, false, ctx.history.items.len, "") catch {};
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }

            // Backup file before modification (for /run commands)
            var run_snap_id: ?[16]u8 = null;
            if (turn_tools.isFileModifyingTool(tool_name)) {
                if (registry.getStringField(parsed, "path")) |fp| {
                    var sid: [16]u8 = undefined;
                    const ts = util_time.nowMillis();
                    for (&sid, 0..) |*byte, i| {
                        byte.* = @truncate(@as(u64, @bitCast(ts)) +% @as(u64, i) *% 0x9e3779b97f4a7c15);
                    }
                    if (ctx.switcher.settings.checkpointing_enabled) {
                        ctx.fhist.trackEdit(fp, sid, ctx.io) catch {};
                        run_snap_id = sid;
                    }
                }
            }

            var run_job = RunJob{};
            const run_cancelled = runToolWithEsc(ctx, tool_name, run_tool, parsed, allocator, &run_job);
            if (run_cancelled) {
                try std.Io.Writer.print(ctx.w, "  \x1b[2m[Esc — /run 已取消]\x1b[0m\n", .{});
            }
            if (run_job.err) |err| {
                logger.err("Tool /run failed: {s} error={}", .{ tool_name, err });
                try std.Io.Writer.print(ctx.w, "  Tool error: {}\n\n", .{err});
                _ = ctx.log.record(tool_name, "execution", "error", run_snap_id, false, ctx.history.items.len, turn_history.turnLabelAt(ctx.history.items, ctx.history.items.len)) catch {};
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            const result = run_job.result;
            hooks_mod.postToolUse(allocator, ctx.io, tool_name, parsed, result.output);

            // Same /last ring as agent-loop calls (finishToolCall) —
            // the expansion valve must cover manual /run too.
            turn_tools.LastTools.push(tool_name, result.output);

            // /run 是显式"给我看输出"的命令——key 档（关键链路，藏工具体）
            // 不该连它一起藏。临时抬到至少 brief（/run 只在提示符态执行，
            // 无并发工具批次，改-恢复这个原子没有竞态窗口）。full/brief
            // 保持所选档不变（2026-12-09 三态）。
            const run_level = turn_tools.displayLevel();
            if (run_level == .key) turn_tools.tool_display.store(@backingInt(turn_tools.DisplayLevel.brief), .monotonic);
            defer if (run_level == .key) turn_tools.tool_display.store(@backingInt(turn_tools.DisplayLevel.key), .monotonic);

            if (result.is_error) {
                try std.Io.Writer.print(ctx.w, "  \x1b[31mERROR:\x1b[0m\n", .{});
                turn_tools.printToolBody(ctx.w, result.output, turn_tools.langForToolInput(tool_name, parsed));
                try std.Io.Writer.writeAll(ctx.w, "\n");
            } else {
                turn_tools.printToolBody(ctx.w, result.output, turn_tools.langForToolInput(tool_name, parsed)); // dim + Ctrl+O fold, same as the agent-loop phase
                try std.Io.Writer.writeAll(ctx.w, "\n");
            }
            // recordTool（2026-11-27）：/run 的输出同样可被 ToolRecall 取回。
            _ = ctx.log.recordTool(tool_name, result.output, run_snap_id, run_snap_id != null, ctx.history.items.len, turn_history.turnLabelAt(ctx.history.items, ctx.history.items.len), "") catch {};
            registry.freeToolResultImages(allocator, result);
            allocator.free(result.output);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/mode ")) {
            // /mode <name> 直切(2026-11-21):当年的无参轮换要求"恰好停",多
            // 按一次滑进 bypass;名字解析见 auth.parseModeName。
            const arg = std.mem.trim(u8, input[6..], " \t");
            if (arg.len == 0) {
                try std.Io.Writer.writeAll(ctx.w, "  用法：/mode <模式名>（不带参数：打开选择器）\n  可选：default | plan | auto | accept_edits | dont_ask | bypass\n\n");
            } else if (auth.parseModeName(arg)) |m| {
                ctx.forced_readonly.* = false; // 用户显式选择
                ctx.current_mode.* = m;
                ctx.switcher.settings.permission_mode = m;
                config_mod.saveSettings(&ctx.switcher.settings, allocator, ctx.io) catch {};
                _ = config_mod.refreshBaseline(allocator, ctx.io);
                try std.Io.Writer.print(ctx.w, "  Permission mode: {s} (已保存)\n\n", .{auth.modeLabel(m)});
            } else {
                try std.Io.Writer.print(ctx.w, "  未知模式：{s}\n  可选：default | plan | auto | accept_edits | dont_ask | bypass\n\n", .{arg});
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/mode")) {
            // 不带参数（2026-12-10）：交互终端出选择器（六档、光标在当前档、
            // 每档一行说明）——取代旧的「轮换到下一档」：轮换要求恰好停在
            // 目标档，多按一次滑进 bypass（2026-11-21 事故）。管道 / 脚本里
            // 没有方向键，保留轮换。
            if (menu.isTty()) {
                const before = ctx.switcher.settings.permission_mode;
                const effective: ?auth.PermissionMode = if (ctx.forced_readonly.*) .plan else null;
                try config_menu.runModePicker(ctx.w, ctx.r, ctx.file_writer, ctx.switcher, allocator, ctx.io, effective);
                // 菜单只改 settings；活权限门读的是 current_mode——与 /config
                // 分支出口同一行同步，否则选了不生效、重启才跟上。
                // 被迫只读的会话：用户真的选了一档才解除；按 Esc 什么都没改就保持 plan。
                if (ctx.switcher.settings.permission_mode != before) ctx.forced_readonly.* = false;
                if (!ctx.forced_readonly.*) ctx.current_mode.* = ctx.switcher.settings.permission_mode;
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            // Cycle permission mode
            ctx.forced_readonly.* = false; // 用户显式选择
            ctx.current_mode.* = auth.nextMode(ctx.current_mode.*);
            // Persist the mode choice — it was runtime-only before, so
            // every restart silently fell back to the configured mode.
            ctx.switcher.settings.permission_mode = ctx.current_mode.*;
            config_mod.saveSettings(&ctx.switcher.settings, allocator, ctx.io) catch {};
            _ = config_mod.refreshBaseline(allocator, ctx.io);
            try std.Io.Writer.print(ctx.w, "  Permission mode: {s} (已保存)\n\n", .{auth.modeLabel(ctx.current_mode.*)});
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/effort")) {
            // 推理强度选择器（2026-12-06）：方向键选档，每档带说明——不必记
            // 参数值。/config 里有同一入口。
            try config_menu.runEffortPicker(ctx.w, ctx.r, ctx.file_writer, ctx.switcher, allocator, ctx.io);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/effort ")) {
            const level = std.mem.trim(u8, input[8..], " \t");
            if (effort_mod.parseSetting(level)) |setting| {
                try config_menu.applyEffortSetting(ctx.w, ctx.file_writer, ctx.switcher, allocator, ctx.io, setting);
            } else {
                try std.Io.Writer.print(ctx.w, "  未知档位 {s}（可选：auto | max | high | low；直接敲 /effort 打开选择菜单）\n\n", .{level});
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/model") or std.mem.eql(u8, input, "/models")) {
            // Interactive model picker (arrow keys + Enter); q shows the
            // plain text listing instead.
            try config_menu.runModelPicker(ctx.w, ctx.r, ctx.file_writer, ctx.switcher, ctx.io);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/model ")) {
            // Switch model: /model <name>
            const new_model = std.mem.trim(u8, input[7..], " \t");
            // 入口校验(2026-11-20 双事故:/model --help、/model plan 都
            // 被当模型名切过):flag/空白/超长直接拒;未知名只警示不拦
            // ——网关自定义名不在内置表。
            if (modelArgProblem(new_model)) |problem| {
                switch (problem) {
                    .flag => try std.Io.Writer.print(ctx.w, "  未知选项：{s}\n  用法：/model <模型名>；交互菜单：/model\n\n", .{new_model}),
                    .too_long => try std.Io.Writer.print(ctx.w, "  模型名过长（>{d} 字符）：{s}…\n\n", .{ @as(usize, 63), new_model[0..12] }),
                    else => try std.Io.Writer.writeAll(ctx.w, "  用法：/model <模型名>；交互菜单：/model\n\n"),
                }
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            if (llm.findKnownModel(new_model) == null and !std.mem.eql(u8, new_model, ctx.switcher.modelName())) {
                // 2026-11-21 RCA 升级：灰色小字实测会被忽略（用户切到
                // 'plan' 后 404"不响应"无从归因）——黄字 + 后果写明。
                // 仍放行：菜单"自定义…"项与这条路等价（网关自定义名合法）。
                try std.Io.Writer.print(ctx.w, "  \x1b[33m⚠ '{s}' 不在内置模型表——网关自定义名请继续；切错名字后续请求会全部失败（权限模式请用 /mode <名>）\x1b[0m\n", .{new_model});
            }
            ctx.switcher.switchModel(new_model) catch |err| {
                if (err == error.MissingApiKey) {
                    // Report the backend that VALIDATED the key
                    // (effectiveBackend honors default_backend) — the
                    // name-prefix detector could point at Ollama
                    // (keyless) while the gateway backend rejected us.
                    try std.Io.Writer.print(ctx.w, "  Error: API key not configured for {s} backend.\n", .{ctx.switcher.effectiveBackend(new_model).label()});
                    try std.Io.Writer.writeAll(ctx.w, "  Use /config to set API keys, or add to ~/.config/ziv/settings.json.\n\n");
                } else {
                    try std.Io.Writer.print(ctx.w, "  Error switching model: {}\n\n", .{err});
                }
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            try std.Io.Writer.print(ctx.w, "  Switched to {s} ({s})\n\n", .{ ctx.switcher.modelName(), ctx.switcher.backendLabel() });
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/config")) {
            const mode_before = ctx.switcher.settings.permission_mode;
            const effective: ?auth.PermissionMode = if (ctx.forced_readonly.*) .plan else null;
            try config_menu.runConfigMenu(ctx.w, ctx.r, ctx.file_writer, ctx.switcher, allocator, ctx.io, effective);
            // The live permission gate reads `current_mode`, which the
            // menu never touched — without this resync a mode picked in
            // /config never reached the gate until restart.
            // 被迫只读的会话：只有用户在菜单里真的改了权限模式才解除（看一眼就
            // 按 Esc 不算）。
            if (ctx.switcher.settings.permission_mode != mode_before) ctx.forced_readonly.* = false;
            if (!ctx.forced_readonly.*) ctx.current_mode.* = ctx.switcher.settings.permission_mode;
            // A changed system prompt must reach the baked history[0]
            // this session, not after the next restart.
            turn_history.reapplySystemPromptIfNeeded(ctx.applied_prompt_setting, ctx.applied_output_style, ctx.sys_prompt_owned, ctx.sys_prompt, ctx.history, allocator, ctx.switcher.settings.system_prompt, ctx.switcher.settings.output_style);
            return .handled;
        } else if (std.mem.eql(u8, input, "/compact phi")) {
            // Original φ truncation strategy, kept as an explicit option
            // (also what auto-compaction runs).修复批 B10：此分支必须排在
            // 通配 "/compact " 之前——旧顺序里 focus=="phi" 直接 return，
            // 这个分支永不可达，敲 /compact phi 什么也不发生（而所有失败
            // 提示都指向它）。
            // （PreCompact 钩子在 compactHistoryPhi 里触发：没什么可压就不触发。）
            try turn_history.compactHistoryPhi(ctx.history, allocator, ctx.io, ctx.w, ctx.log, ctx.facts_block);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/compact") or std.mem.startsWith(u8, input, "/compact ")) {
            // Claude-style: LLM summarizes the OLDER conversation; the
            // summary replaces it and the most recent messages are kept
            // verbatim (v0.7.7 — the old version summarized everything,
            // including what you just said). Optional free text after
            // the command steers the summary:
            //   /compact 重点保留数据库迁移的决策
            const focus = std.mem.trim(u8, input["/compact".len..], " \t");
            try turn_history.compactHistory(ctx.history, ctx.switcher, ctx.log, allocator, ctx.w, ctx.file_writer, ctx.total_input_tokens, ctx.total_output_tokens, ctx.facts_block, focus);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/clear") or std.mem.eql(u8, input, "/reset") or std.mem.eql(u8, input, "/new")) {
            // P3: /clear starts a FRESH session row — the old conversation
            // stays resumable instead of being overwritten by the new one.
            if (ctx.sessions) |st| st.rotate(".", ctx.switcher.modelName(), ctx.current_mode.*);
            // Close the conversation BEFORE the window is orphaned (/quit
            // and Ctrl-D do the same): killing the window mid-exit used to
            // lose the whole session's learnings.
            // 对话边界收尾（提取 + 清窗口 + 清笔记 + epoch +
            // recall 起点 + 注入状态复位）走 closeConversation——与 /resume
            // 同一份序列（修复批复审 I-1/I-2：两份手写序列曾再次漂移）。
            closeConversation(ctx);
            turn_history.clearHistory(ctx.history, allocator);
            // 重建 system 消息（2026-11-27 记忆修复批次 #9/#12）。/clear 之后留下
            // 的是"项目状态"，不是"会话状态"：
            //   · 提示词重新 build——内嵌的日期时间要新鲜（跨午夜的会话不能
            //     还在回答昨天的日期）；
            //   · 技能清单、项目规则保留（旧教训：两者都曾被这里丢过）；
            //   · 计划块保留——.ziv/plan.md 是项目状态。旧实现按固定清单重建
            //     时把它丢了，而 refreshPlanAnchor 按内容指纹判断"没变"不会
            //     补回来，直到 plan.md 被改动；
            //   · 记忆块摘掉，但下一条消息会按新话题重新注入（旧实现摘掉之后
            //     整个进程都没有记忆）；
            //   · 关键事实块丢掉并清空槽位——那是被清掉的对话的事实。旧实现
            //     已把它从 system 消息里丢掉，槽位却还留着，下次截断式压缩又
            //     合并回来。
            //   · 环境块刷新后保留（2026-12-08 效率批 A）——工作目录、目录树、
            //     git 分支是项目状态；刷新一次是因为两段对话之间项目可能变了。
            // defer 负责释放 sys_prompt_owned 持有的旧值，这里的换装保持单一所有权。
            // 先分配、再释放（第五轮复审 Y-2）：新 prompt 与新块数组都到手之后
            // 才释放旧 prompt——此前先释放再 try alloc，内存不足时 history[0] 的
            // 正文（仍指着旧 prompt）悬空。与压缩的"先分配、再清空"同一个标准。
            const fresh_prompt: ?[]u8 = system_prompt_mod.buildSystemPrompt(allocator, ctx.switcher.settings.system_prompt, ctx.switcher.settings.output_style) catch null;
            const fresh_count: usize = 1 +
                @as(usize, @intFromBool(ctx.skill_manifest != null)) +
                @as(usize, @intFromBool(ctx.rules_text != null)) +
                @as(usize, @intFromBool(ctx.plan_block.* != null)) +
                @as(usize, @intFromBool(ctx.env_block.* != null));
            const fresh_blocks = allocator.alloc(llm.ContentBlock, fresh_count) catch |e| {
                if (fresh_prompt) |fp| allocator.free(fp);
                return e;
            };
            if (ctx.sys_prompt_owned.*) |sp| allocator.free(sp);
            ctx.sys_prompt_owned.* = fresh_prompt;
            ctx.sys_prompt.* = ctx.sys_prompt_owned.* orelse system_prompt_mod.default_system_prompt;
            fresh_blocks[0] = .{ .text = ctx.sys_prompt.* };
            var fi: usize = 1;
            if (ctx.skill_manifest) |sm| {
                fresh_blocks[fi] = .{ .text = sm };
                fi += 1;
            }
            if (ctx.rules_text) |rt| {
                fresh_blocks[fi] = .{ .text = rt };
                fi += 1;
            }
            if (ctx.plan_block.*) |pb| {
                fresh_blocks[fi] = .{ .text = pb };
                fi += 1;
            }
            // 环境块在重建后的块表里的下标（槽位为空 = 这次没带）。
            const env_idx: ?usize = if (ctx.env_block.* != null) fi else null;
            if (ctx.env_block.*) |eb| fresh_blocks[fi] = .{ .text = eb };
            if (ctx.history.items.len > 0) {
                allocator.free(ctx.history.items[0].content);
                ctx.history.items[0].content = fresh_blocks;
            } else {
                allocator.free(fresh_blocks);
            }
            // 环境块刷新（2026-12-08 效率批 A）——放在块表分配并换装**之后**
            // （审查更正：此前先释放旧文本、再分配新块表，分配失败时 system
            // 消息还指着已释放的文本，违反本函数「先分配、再释放」的规矩）。
            // 建不出来（内存不足）就留着旧块，不让 system 消息少一块。
            {
                const snap = env_context.build(allocator, ctx.io);
                if (snap.text) |fresh_env| {
                    const old_env = ctx.env_block.*;
                    var adopted = true;
                    if (env_idx) |bi| {
                        if (ctx.history.items.len > 0) fresh_blocks[bi] = .{ .text = fresh_env };
                    } else if (ctx.history.items.len > 0) {
                        // 启动时没建出来、现在有了：补挂到 system 消息末尾。
                        adopted = turn_history.appendSystemBlock(ctx.history, allocator, fresh_env);
                    }
                    if (adopted) {
                        ctx.env_block.* = fresh_env;
                        if (old_env) |oe| allocator.free(oe);
                    } else {
                        allocator.free(fresh_env);
                    }
                }
            }
            // 记忆块、事实块、注入状态、会话笔记、epoch、recall 起点已在
            // closeConversation 里处理；上面的重建丢掉了旧块数组。没摘掉的
            // （内存不足时 dropSystemBlock 保留槽位）现在块已经不在 system 消息
            // 里了——把槽位里那份文本放掉，免得日后一次压缩把被清掉的对话的
            // 事实并回来（第四轮复审 nit）。
            if (ctx.facts_block.*) |fb| {
                if (!turn_history.systemBlockPresent(ctx.history, fb)) {
                    allocator.free(fb);
                    ctx.facts_block.* = null;
                }
            }
            if (ctx.memory_block.*) |mb| {
                if (!turn_history.systemBlockPresent(ctx.history, mb)) {
                    allocator.free(mb);
                    ctx.memory_block.* = null;
                }
            }
            ctx.message_count.* = 0;
            ctx.total_input_tokens.* = 0;
            ctx.total_output_tokens.* = 0;
            _ = ctx.log.record("ClearHistory", "/", "/", null, false, 0, "") catch {};
            try std.Io.Writer.writeAll(ctx.w, "  Conversation cleared. Starting fresh.\n\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/context")) {
            // 占用口径与提示符百分比、压缩梯子同源（2026-11-27）：校准后的估算
            // 除以当前模型的有效窗口，不再按写死的 128K 算。
            const context_ceiling = ctx.switcher.effectiveContextCeiling();
            const context_est = turn_history.applyCalibration(turn_history.estimateHistoryTokens(ctx.history.items), ctx.token_calib.*);
            try history_cmds.showContext(ctx.history, ctx.total_input_tokens.*, ctx.total_output_tokens.*, ctx.w, context_est, context_ceiling);
            // 检测规则现场跑 + 建议分级（2026-11-10 #2）：auto_fixable
            // 的建议直接给出一键动作文案，人按不按都在他——自动改配置
            // 不做（越权风险），「动得了」落在可执行指引而非暗改。
            const mon = ctx.monitor;
            mon.syncLiveStats();
            var failures: std.ArrayList(runtime_monitor.FailedCheck) = .empty;
            defer failures.deinit(allocator);
            mon.runChecks(&failures) catch {};
            // 如实交代（2026-12-11 审查修正）：哪些规则是现场算的、哪些沿用
            // 定时检查的结论、哪些没有数据源——笼统的"全部通过"是假安心。
            var live: usize = 0;
            for (mon.rules_list) |rule| {
                if (runtime_monitor.RuntimeMonitor.ruleHasDataSource(rule.id)) live += 1;
            }
            if (failures.items.len > 0) {
                try std.Io.Writer.writeAll(ctx.w, "  检测规则:\n");
                for (failures.items) |f| {
                    try std.Io.Writer.print(ctx.w, "    ⚠ [{s}] {s}\n", .{ f.rule_id, f.message });
                    for (f.suggested_fixes) |fix| {
                        const mark: []const u8 = if (fix.auto_fixable) "可自动" else "需确认";
                        try std.Io.Writer.print(ctx.w, "      → ({s}) {s}\n", .{ mark, fix.description });
                    }
                }
            } else {
                try std.Io.Writer.print(ctx.w, "  检测规则: 有数据源的 {d} 条全部通过\n", .{live});
            }
            for (mon.rules_list) |rule| {
                if (runtime_monitor.RuntimeMonitor.ruleHasDataSource(rule.id)) continue;
                try std.Io.Writer.print(ctx.w, "    · 未启用 [{s}] {s}——没有数据源\n", .{ rule.id, rule.name });
            }
            try std.Io.Writer.writeAll(ctx.w, "  （限速与上下文是现场算的；任务成败 / 库完整性 / 网络沿用最近一次定时检查的结论，库完整性每 10 分钟查一次）\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/trace")) {
            // P2: per-step timing of the last turn, read straight from
            // the .ziv/traces/*.jsonl the turn-end telemetry wrote —
            // the data has existed since 2026-11-05, this is its
            // in-TUI window.
            if (turn_clock.tracePath().len == 0) {
                try std.Io.Writer.print(ctx.w, "  本会话尚无 trace（任一回合结束后生成；ZIV_TRACE=0 可关闭落盘）\n\n", .{});
            } else {
                const tpath = turn_clock.tracePath();
                var fbuf: [131072]u8 = undefined;
                if (std.Io.Dir.cwd().readFile(ctx.io, tpath, &fbuf)) |data| {
                    var lines_it = std.mem.splitScalar(u8, data, '\n');
                    const header = lines_it.next() orelse "";
                    var qb: [96]u8 = undefined;
                    const qtxt = decision_trace.traceHeaderSummary(header, &qb) catch "（表头解析失败）";
                    try std.Io.Writer.print(ctx.w, "  ⏱ 上一回合 {s}\n", .{qtxt});
                    var step_no: usize = 0;
                    while (lines_it.next()) |ln| {
                        if (ln.len == 0) continue;
                        step_no += 1;
                        if (step_no > 80) break;
                        var sb: [96]u8 = undefined;
                        if (decision_trace.traceStepSummary(ln, &sb)) |s| {
                            try std.Io.Writer.print(ctx.w, "    {d:>3}. {s}\n", .{ step_no, s });
                        }
                    }
                    if (step_no > 80) try std.Io.Writer.print(ctx.w, "    …（超 80 步截断；全量见文件）\n", .{});
                    try std.Io.Writer.print(ctx.w, "  文件: {s}\n\n", .{tpath});
                } else |_| {
                    try std.Io.Writer.print(ctx.w, "  读取 trace 失败（文件可能已被移动）: {s}\n\n", .{tpath});
                }
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/tasks")) {
            // ②: the task system (TaskCreate/TaskUpdate) had a full
            // store + render() but no TUI surface at all.
            const ts = task_store.global();
            if (ts.count() == 0) {
                try std.Io.Writer.print(ctx.w, "  任务列表为空（模型用 TaskCreate 建任务后在此查看进度）\n\n", .{});
            } else {
                const rendered = ts.render(allocator) catch {
                    try std.Io.Writer.print(ctx.w, "  任务列表渲染失败\n\n", .{});
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                };
                defer allocator.free(rendered);
                try std.Io.Writer.print(ctx.w, "{s}\n", .{rendered});
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/bg")) {
            // P5 M1 后台任务面板：列表（状态/耗时/命令）+ 停止 + 输出预览。
            // 交互规则沿配置规程：Enter 进操作 / Esc 逐层退出零副作用。
            try runBgTasksMenu(ctx.w, ctx.r, ctx.file_writer, allocator, ctx.io);
            return .handled;
        } else if (std.mem.eql(u8, input, "/last") or std.mem.startsWith(u8, input, "/last ")) {
            // ③: full output of a recent tool — the one-line preview in
            // the transcript deliberately truncates; this is the
            // expansion valve (/last = newest, /last 3 = third newest).
            var n: usize = 1;
            if (std.mem.startsWith(u8, input, "/last ")) {
                const arg = std.mem.trim(u8, input["/last ".len..], " \t");
                n = std.fmt.parseInt(usize, arg, 10) catch 1;
            }
            if (turn_tools.LastTools.get(n)) |e| {
                try std.Io.Writer.print(ctx.w, "  ── {s}（最近第 {d} 条，{d} 字节）──\n", .{ e.name, n, e.output.len });
                var at_ls = false;
                try memory_ops.writeMarginLines(ctx.w, e.output, "  ", &at_ls);
                if (!at_ls) try std.Io.Writer.writeAll(ctx.w, "\n");
                try std.Io.Writer.writeAll(ctx.w, "\n");
            } else {
                try std.Io.Writer.print(ctx.w, "  无记录（/last=最近一条，/last N=第 N 近，最多保留 {d} 条）\n\n", .{turn_tools.LastTools.N});
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/memory") or std.mem.startsWith(u8, input, "/memory ")) {
            // 不带参数 = 状态；list / search / show / pin / unpin / forget /
            // user / project 见 memory_ops.runMemoryCommand（续批 #20/#21）。
            const rest = if (input.len > "/memory".len) input["/memory".len..] else "";
            try memory_ops.runMemoryCommand(allocator, if (ctx.mem_sys.*) |*ms| ms else null, ctx.injected_count.*, ctx.mem_block_ids.items, rest, ctx.w, .{ .r = ctx.r, .file_writer = ctx.file_writer }, ctx.io);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/research ")) {
            const topic = std.mem.trim(u8, input["/research ".len..], " \t");
            if (topic.len == 0) {
                try std.Io.Writer.writeAll(ctx.w, "  Usage: /research <topic>\n\n");
            } else {
                ctx.evbus.emit(.research_started); // 2026-12-11：事件此前没有发送方
                try memory_ops.runResearch(topic, allocator, ctx.io, ctx.w, ctx.switcher.settings.api_keys.brave_api_key);
                ctx.evbus.emit(.research_completed);
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/knowledge") and
            (input.len == "/knowledge".len or input["/knowledge".len] == ' ' or input["/knowledge".len] == '\t'))
        {
            // 只认裸命令和带空格的子命令：/knowledgeX 不是它（落到链尾当消息）。
            const rest_k = if (input.len > "/knowledge".len) input["/knowledge".len..] else "";
            try knowledge_cmds.printKnowledge(if (ctx.kgraph.*) |*g| g else null, rest_k, ctx.w);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.startsWith(u8, input, "/diagnose")) {
            const rest = if (input.len > "/diagnose".len) input["/diagnose".len..] else "";
            const concern = std.mem.trim(u8, rest, " \t");
            if (concern.len == 0) {
                try std.Io.Writer.writeAll(ctx.w, "  Usage: /diagnose <your concern about the last answer>\n\n");
            } else {
                const m = memory_ops.LiveMetrics{
                    .llm_calls = ctx.live_llm_calls.load(.monotonic),
                    .llm_429s = ctx.live_llm_429s.load(.monotonic),
                    .tool_calls = ctx.window_tools.*,
                    .tool_errors = ctx.window_errors.*,
                    .compacts_done = turn_history.compacts_done,
                    .tokens_reclaimed = turn_history.tokens_reclaimed,
                    .cache_hit_tokens = ctx.total_cached_tokens.*,
                    .cache_total_tokens = ctx.total_input_tokens.*,
                    .est_ctx_tokens = ctx.live_est_tokens.load(.monotonic),
                    .ctx_ceiling = llm.provider.contextEstimate(ctx.switcher.modelName(), ctx.switcher.backend),
                };
                try memory_ops.runDiagnose(if (ctx.live_trace.*) |*t| t else null, concern, ctx.injected_count.*, ctx.window_tools.*, ctx.window_errors.*, allocator, ctx.w, m);
                ctx.evbus.emit(.diagnosis_completed);
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/undo")) {
            // Only invalidate older rewind points when something was
            // actually removed — a no-op undo must not rewrite history.
            const last_prompt_before = lastPromptTs(ctx.history);
            if (try history_cmds.undoLastExchange(ctx.history, allocator, ctx.w) > 0) {
                ctx.log.bumpEpoch();
                dropRulesRemovedWith(ctx, last_prompt_before);
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/history")) {
            if (ctx.log.records.items.len == 0) {
                try std.Io.Writer.writeAll(ctx.w, "  No operations recorded yet.\n\n");
            } else {
                try std.Io.Writer.print(ctx.w, "  Operation history ({d} operations):\n", .{ctx.log.records.items.len});
                for (ctx.log.records.items, 0..) |rec, i| {
                    try std.Io.Writer.print(ctx.w, "    [{d}] {s}\n", .{ i + 1, rec.tool_name });
                }
                try std.Io.Writer.writeAll(ctx.w, "\n");
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/rewind")) {
            const last_prompt_before = lastPromptTs(ctx.history);
            try history_cmds.rewindOperation(ctx.rollback_engine, ctx.history, ctx.w, ctx.r, ctx.file_writer, allocator, ctx.io);
            dropRulesRemovedWith(ctx, last_prompt_before);
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/plan") or std.mem.startsWith(u8, input, "/plan ")) {
            const plan_arg = std.mem.trim(u8, input[5..], " \t");
            if (std.mem.eql(u8, plan_arg, "off")) {
                var zr1: [std.fs.max_path_bytes]u8 = undefined;
                std.Io.Dir.cwd().deleteFile(ctx.io, zivroot.sub(&zr1, "plan.md")) catch {};
                turn_history.refreshPlanAnchor(ctx.history, ctx.plan_block, ctx.plan_raw_last, allocator, ctx.io);
                try std.Io.Writer.writeAll(ctx.w, "  计划已停用（.ziv/plan.md 已删除，system 锚点已移除）\n\n");
            } else if (plan_arg.len == 0) {
                if (ctx.plan_raw_last.*) |pr| {
                    try std.Io.Writer.print(ctx.w, "  当前计划（.ziv/plan.md）：\n{s}\n\n", .{pr});
                } else {
                    try std.Io.Writer.writeAll(ctx.w, "  当前无计划。用法：/plan <目标> 创建 ｜ /plan off 停用\n\n");
                }
            } else {
                var zr2: [std.fs.max_path_bytes]u8 = undefined;
                std.Io.Dir.cwd().createDirPath(ctx.io, zivroot.sub(&zr2, ".")) catch {};
                var tp: [4096]u8 = undefined;
                const template = std.mem.print(&tp, "# 计划：{s}\n\n- [ ] （补充步骤；勾选为 [x] 后，system 注入的摘要自动更新）\n", .{plan_arg}) catch "";
                if (template.len > 0) {
                    var zr3: [std.fs.max_path_bytes]u8 = undefined;
                    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = zivroot.sub(&zr3, "plan.md"), .data = template }) catch {
                        try std.Io.Writer.writeAll(ctx.w, "  写入 .ziv/plan.md 失败\n\n");
                        try std.Io.File.Writer.flush(ctx.file_writer);
                        return .handled;
                    };
                    turn_history.refreshPlanAnchor(ctx.history, ctx.plan_block, ctx.plan_raw_last, allocator, ctx.io);
                    try std.Io.Writer.writeAll(ctx.w, "  计划已创建并锚定到 system prompt（每轮自动同步勾选进度）\n\n");
                }
            }
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/stats")) {
            const est_tokens = turn_history.estimateHistoryTokens(ctx.history.items);
            try std.Io.Writer.print(ctx.w, "  Messages: {d} | History tokens: ~{d} | Operations: {d}\n", .{
                ctx.message_count.*,
                est_tokens,
                ctx.log.records.items.len,
            });
            try std.Io.Writer.print(ctx.w, "  Code context: {d} snippets (last turn, from .ziv/index.db)\n", .{session_store_mod_code.last_injected});
            // P5 T3.3 前缀稳定代理指标：压缩触发越少，网关前缀缓存越稳。
            try std.Io.Writer.print(ctx.w, "  Compaction: {d} passes, ~{d} tokens reclaimed (onset 75%)\n", .{ turn_history.compacts_done, turn_history.tokens_reclaimed });
            // M3.1 直接指标：网关前缀缓存命中率（网关不报则恒 0%）。
            if (ctx.total_input_tokens.* > 0) {
                const hit_pct = ctx.total_cached_tokens.* * 100 / ctx.total_input_tokens.*;
                try std.Io.Writer.print(ctx.w, "  Cache: {d}/{d} tokens hit ({d}%) — prefix caching\n", .{ ctx.total_cached_tokens.*, ctx.total_input_tokens.*, hit_pct });
            }
            // TTFT：感知延迟的大头（网关 + 模型首字节）；流式成功响应才计。
            if (ctx.ttft_samples.* > 0) {
                var avg_tb: [24]u8 = undefined;
                var last_tb: [24]u8 = undefined;
                const avg: i64 = @intCast(ctx.ttft_sum_ms.* / ctx.ttft_samples.*);
                try std.Io.Writer.print(ctx.w, "  TTFT: avg {s} · last {s} (time to first token, {d} samples)\n", .{
                    util_time.writeElapsed(&avg_tb, avg, .precise),
                    util_time.writeElapsed(&last_tb, ctx.ttft_last_ms.*, .precise),
                    ctx.ttft_samples.*,
                });
            }
            // Reasoning（2026-12-06）：思考 token 占输出的比例——"时间去哪了"
            // 的第一指标（优化/写功能类任务里它占九成以上）。
            if (ctx.total_output_tokens.* > 0) {
                const pct = ctx.total_reasoning_tokens.* * 100 / ctx.total_output_tokens.*;
                try std.Io.Writer.print(ctx.w, "  Reasoning: {d} tokens ({d}% of output) · effort: {s}\n", .{ ctx.total_reasoning_tokens.*, pct, ctx.switcher.settings.reasoning_effort });
            }
            try std.Io.Writer.print(ctx.w, "  Mode: {s} | Model: {s} ({s}) | Tier: {s}\n", .{
                auth.modeLabel(ctx.current_mode.*),
                ctx.switcher.modelName(),
                ctx.switcher.backendLabel(),
                @tagName(llm.provider.capabilityTier(ctx.switcher.modelName(), ctx.switcher.backend)),
            });
            try std.Io.Writer.print(ctx.w, "  Total: {d} in / {d} out tokens\n\n", .{
                ctx.total_input_tokens.*,
                ctx.total_output_tokens.*,
            });
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/terminal-setup")) {
            // Claude-Code-style Shift+Enter enabler: ziv understands the
            // sequences; this tells the TERMINAL to actually send one.
            const term = env.get("TERM_PROGRAM") orelse "";
            try std.Io.Writer.writeAll(ctx.w,
                \\  Shift+Enter 换行配置指引
                \\
                \\  ─ kitty 键盘协议终端（开箱即用）────────────────
                \\    kitty / WezTerm / foot / ghostty / Alacritty ≥0.13 /
                \\    iTerm2 ≥3.5 / VS Code（较新 xterm.js）：
                \\    ziv 启动时已自动启用协议，Shift+Enter 直接换行。
                \\
                \\  ─ 通用（所有终端立即可用）────────────────────────
                \\    · 行尾反斜杠 `\` + Enter   续行
                \\    · Ctrl+J                  插入换行
                \\
            );
            if (std.mem.eql(u8, term, "vscode")) {
                try std.Io.Writer.writeAll(ctx.w,
                    \\
                    \\  ─ VS Code 集成终端 ────────────────────────────
                    \\    Settings → Keyboard Shortcuts → Terminal: Run Recent Command?
                    \\    简单做法：keybindings.json 加一条
                    \\      { "key": "shift+enter", "command": "workbench.action.terminal.sendSequence",
                    \\        "args": { "text": "\n" }, "when": "terminalFocus" }
                    \\
                );
            } else if (std.mem.eql(u8, term, "iTerm.app")) {
                try std.Io.Writer.writeAll(ctx.w,
                    \\
                    \\  ─ iTerm2 ──────────────────────────────────────
                    \\    Settings → Profiles → Keys → Key Mappings → +:
                    \\      Shortcut: Shift+Enter  Action: Send Escape Sequence
                    \\      Esc+ 输入: \r    （ziv 识别 ESC+CR 为换行）
                    \\
                );
            } else if (std.mem.eql(u8, term, "WezTerm")) {
                try std.Io.Writer.writeAll(ctx.w,
                    \\
                    \\  ─ WezTerm ─────────────────────────────────────
                    \\    wezterm.lua:
                    \\      keys = { { key="Enter", mods="SHIFT", action=wezterm.action{SendString="\n"} } }
                    \\
                );
            } else {
                try std.Io.Writer.writeAll(ctx.w,
                    \\
                    \\  ─ 其他终端（含 Apple Terminal）─────────────────
                    \\    Apple Terminal 不支持 kitty 协议，也不支持单键改映射，
                    \\    推荐用 `\`+Enter 或 Ctrl+J。
                    \\
                );
            }
            try std.Io.Writer.writeAll(ctx.w, "\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/resume") or std.mem.startsWith(u8, input, "/resume ")) {
            const st = ctx.sessions orelse {
                try std.Io.Writer.writeAll(ctx.w, "  Session store unavailable (.ziv/sessions.db not writable).\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            var pick: ?i64 = null;
            const arg = std.mem.trim(u8, input["/resume".len..], " \t");
            if (arg.len > 0) {
                pick = std.fmt.parseInt(i64, arg, 10) catch null;
                if (pick == null) {
                    try std.Io.Writer.writeAll(ctx.w, "  Usage: /resume [会话编号]\n\n");
                    try std.Io.File.Writer.flush(ctx.file_writer);
                    return .handled;
                }
            }
            // Owned full slice + visible count: excluded infos are freed
            // immediately, but the ARRAY must be freed with its original
            // length (shrinking a slice breaks allocator size checks).
            const list_full = session_store_mod.listRecent(allocator, &st.db, 9) catch null;
            var n_vis: usize = 0;
            if (list_full) |lf| {
                for (lf) |s2| {
                    if (s2.id == st.session_id) {
                        // The live process's OWN startup row must not be
                        // offered — it sits first (newest) with 0 rounds and
                        // traps the default selection.
                        session_store_mod.freeInfo(allocator, s2);
                        continue;
                    }
                    lf[n_vis] = s2;
                    n_vis += 1;
                }
            }
            const list: []session_store_mod.SessionInfo = if (list_full) |lf| lf[0..n_vis] else &[_]session_store_mod.SessionInfo{};
            defer {
                for (list) |*s2| session_store_mod.freeInfo(allocator, s2.*);
                if (list_full) |lf| allocator.free(lf);
            }
            {
                if (pick == null) {
                    if (list.len == 0) {
                        try std.Io.Writer.writeAll(ctx.w, "  还没有可恢复的会话。\n\n");
                        try std.Io.File.Writer.flush(ctx.file_writer);
                        return .handled;
                    }
                    var labels: std.ArrayList([]const u8) = .empty;
                    defer labels.deinit(allocator);
                    for (list) |s2| {
                        const when = util_time.formatIso(allocator, s2.started_at) catch " ?";
                        const line = allocator.print("#{d} · {s} · {d} 轮 · {s}{s}", .{
                            s2.id,
                            when,
                            s2.rounds,
                            s2.first_line orelse "(无消息)",
                            if (s2.ended_at == null) " · 未正常退出" else "",
                        }) catch continue;
                        allocator.free(when);
                        labels.append(allocator, line) catch allocator.free(line);
                    }
                    const sel = (menu.select(ctx.w, ctx.r, ctx.file_writer, "恢复会话（当前对话将被替换；q 取消）:", labels.items, 0) catch null) orelse {
                        for (labels.items) |l| allocator.free(@constCast(l));
                        return .handled;
                    };
                    for (labels.items) |l| allocator.free(@constCast(l));
                    pick = list[sel].id;
                }
            }
            const id = pick.?;
            if (id == st.session_id) {
                try std.Io.Writer.writeAll(ctx.w, "  那是当前会话自身的行。/resume 选择其它会话。\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            }
            const meta = session_store_mod.metaOf(allocator, &st.db, id) catch {
                try std.Io.Writer.print(ctx.w, "  会话 #{d} 不存在。/resume 查看列表。\n\n", .{id});
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            defer {
                allocator.free(meta.model);
                allocator.free(meta.permission_mode);
            }
            const msgs = session_store_mod.loadMessages(allocator, &st.db, id) catch {
                try std.Io.Writer.writeAll(ctx.w, "  读取会话消息失败。\n\n");
                try std.Io.File.Writer.flush(ctx.file_writer);
                return .handled;
            };
            // Replace the live conversation: clear frees the current one,
            // then the loaded heap-owned messages move in. The persisted
            // SYSTEM message is skipped — the live one (built by THIS
            // process, carrying the CURRENT skills/memory/plan anchor
            // blocks) stays; restoring the old one would duplicate it and
            // free history[0] out from under the live anchor pointers.
            //
            // 修复批 B3 + 复审 I-1/I-2：被换走的对话是完整的一段会话——收尾
            // 走 closeConversation（与 /clear 同一份序列）：提取、清工具 /
            // 报错窗口与笔记、摘事实块与记忆块、epoch、ToolRecall 起点、
            // 注入状态复位。下一条消息按**恢复后**的对话重新注入记忆。
            closeConversation(ctx);
            const db_rows = msgs.len;
            turn_history.clearHistory(ctx.history, allocator);
            var moved: usize = 0;
            for (msgs, 0..) |m, mi| {
                if (mi == 0 and m.role == .system) {
                    session_store_mod.freeMessage(m, allocator);
                    continue;
                }
                ctx.history.append(allocator, m) catch {
                    session_store_mod.freeMessage(m, allocator);
                    continue;
                };
                moved += 1;
            }
            allocator.free(msgs);
            ctx.switcher.switchModel(meta.model) catch {
                std.Io.Writer.print(ctx.w, "  (模型 {s} 切换失败，保持当前模型)\n", .{meta.model}) catch {};
            };
            if (std.meta.stringToEnum(auth.PermissionMode, meta.permission_mode)) |m2| {
                ctx.current_mode.* = m2;
                // 恢复出来的会话带着它自己的模式：这是用户的显式动作。
                ctx.forced_readonly.* = false;
            }
            // persisted = DB row count (NOT appended count — the skipped
            // system row still occupies seq 0): the next flush must insert
            // AFTER the last restored row, not REPLACE it.
            if (moved == 0) {
                try std.Io.Writer.print(ctx.w, "  会话 #{d} 没有可恢复的消息（仅系统提示符）。\n\n", .{id});
            }
            st.adopt(id, db_rows);
            const est = turn_history.estimateHistoryTokens(ctx.history.items);
            try std.Io.Writer.print(ctx.w, "  已恢复会话 #{d}：{d} 条消息（~{d} tokens · 模型 {s} · 模式 {s}）。继续对话即可。\n\n", .{
                id, moved, est, meta.model, meta.permission_mode,
            });
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (std.mem.eql(u8, input, "/version")) {
            try std.Io.Writer.writeAll(ctx.w, "  Ziv v" ++ version_mod.version ++ " (Zig " ++ @import("builtin").zig_version_string ++ ")\n\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        } else if (input.len > 1 and ctx.skill_loader.findByName(if (std.mem.indexOfScalar(u8, input[1..], ' ')) |sp| input[1 .. 1 + sp] else input[1..]) != null) {
            // /<skill-name> [task...]: known skill -> inject its body as
            // the user message (v1: prompt-only skills) and fall through
            // to the normal agent path.
            const rest = input[1..];
            const sp_end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
            const skill = ctx.skill_loader.findByName(rest[0..sp_end]).?;
            const task = std.mem.trim(u8, rest[sp_end..], " \t");
            const body = ctx.skill_loader.readBody(skill, allocator) catch "";
            // T7.2: trigger-time preview — the user sees the declared
            // shape (steps + advisory tools) before the model runs it.
            {
                const steps = skills_mod.loader.countSteps(body);
                var pb: [96]u8 = undefined;
                const prev = std.mem.print(&pb, "  ▶ skill {s} · {d} 步{s}{s}\n", .{
                    skill.name,
                    steps,
                    if (skill.tools.len > 0) " · 工具: " else "",
                    skill.tools,
                }) catch "  ▶ skill\n";
                try std.Io.Writer.writeAll(ctx.w, prev);
                try std.Io.File.Writer.flush(ctx.file_writer);
            }
            defer if (body.len > 0) allocator.free(body);
            // $ARGUMENTS substitution: skills can template the whole
            // argument string into their body (Claude-compatible).
            var expanded: []const u8 = body;
            var did_subst = false;
            if (std.mem.indexOf(u8, body, "$ARGUMENTS") != null) {
                const arg_val = if (task.len > 0) task else "";
                // Only mark ownership on success — the old catch-body
                // fallback aliased `expanded` to `body` while did_subst
                // stayed true, double-freeing one of them at scope exit.
                if (std.mem.replaceOwned(u8, allocator, body, "$ARGUMENTS", arg_val)) |replaced| {
                    expanded = replaced;
                    did_subst = true;
                } else |_| {}
            }
            defer if (did_subst) allocator.free(expanded);
            // C 项（2026-11-10）：前置声明 tools: 武装为强制门——本回合
            // 只许清单内工具（空声明 = 不设限，老 skill 兼容）。
            // C 项（2026-11-10）：前置声明 tools: 武装为强制门——本回合
            // 只许清单内工具（空声明 = 不设限，老 skill 兼容）。arm 必须在
            // 全部可失败操作之后：中途失败 return 会绕过回合尾的 disarm，
            // 门就跨回合残留（下回合普通工具被误拒）。
            const msg = allocator.print("[Skill: {s}]\n{s}\n\nTask: {s}", .{
                skill.name,
                expanded,
                if (task.len > 0) task else "follow the skill instructions",
            }) catch return .handled;
            var skill_blocks = try allocator.alloc(llm.ContentBlock, 1);
            skill_blocks[0] = .{ .text = msg };
            const frame_ts = util_time.nowMillis();
            try ctx.history.append(allocator, .{
                .role = .user,
                .content = skill_blocks,
                .timestamp = frame_ts,
            });
            // 工作记忆（2026-12-11 审查补）：技能命令里用户写的 Task 段也是
            // 用户说的话——里面立的规矩同样当场收（时间戳与这一帧一致）。
            if (task.len > 0) {
                if (ctx.mem_sys.*) |*ms| _ = ms.captureSessionRule(task, frame_ts);
            }
            skills_mod.gate.arm(skill.tools);
            return .skill;
        } else {
            // 以 / 开头但 是一个存在的文件/目录（拖进终端的路径、图片由 repl
            // 先改成 @引用）：是消息不是命令，按普通提问发出去（2026-12-16）。
            if (std.Io.Dir.cwd().statFile(ctx.io, input, .{})) |st| {
                if (st.kind == .file or st.kind == .directory) return .message;
            } else |_| {}
            try std.Io.Writer.print(ctx.w, "Unknown command: {s}", .{input});
            // Typo hints from the canonical command table (same ranked
            // filter as the completion popup: exact > prefix > substring,
            // aliases included).
            if (slash_cmds.suggestMatching(allocator, input) catch null) |hits| {
                defer allocator.free(hits);
                if (hits.len > 0) {
                    try std.Io.Writer.writeAll(ctx.w, "\nDid you mean:");
                    for (hits[0..@min(hits.len, 5)]) |h| {
                        try std.Io.Writer.print(ctx.w, " /{s}", .{h});
                    }
                }
            }
            try std.Io.Writer.writeAll(ctx.w, "\nType /help for available commands.\n\n");
            try std.Io.File.Writer.flush(ctx.file_writer);
            return .handled;
        }
    }
    return .message;
}

/// /bg 面板（P5 M1）。TTY：menu.select 两层（任务 → 操作）；管道/非
/// TTY：纯文本列表。停止 = 杀整组（waiter 收割落状态）。
/// `/skill` 的参数补齐（2026-12-10）。`rest` 已是完整的写法（带子命令且带
/// 名）→ 原样返回；否则出菜单，把选出来的写法写进 `buf` 返回。null = 用户
/// 取消或没有可选的对象（已提示）——调用方按「已处理、什么都不做」返回。
fn completeSkillArgs(ctx: *ReplCtx, alloc: std.mem.Allocator, rest: []const u8, buf: []u8) !?[]const u8 {
    const bare_show = std.mem.eql(u8, rest, "show");
    const bare_remove = std.mem.eql(u8, rest, "remove");
    if (rest.len != 0 and !bare_show and !bare_remove) return rest;
    var sub: []const u8 = rest;
    var for_remove = bare_remove;
    if (rest.len == 0) {
        const items = [_][]const u8{
            "新建技能…（输入名称）",
            "查看技能（从已加载的技能里选）",
            "删除技能（从已加载的技能里选，需确认）",
            "重扫技能目录（立即生效，无需重启）",
            "取消",
        };
        const pick = (menu.select(ctx.w, ctx.r, ctx.file_writer, "Skill 管理:", &items, 0) catch null) orelse return null;
        for_remove = pick == 2;
        sub = switch (pick) {
            0 => "new ",
            1 => "show",
            2 => "remove",
            3 => "reload",
            else => return null,
        };
        if (pick == 3) return sub;
        if (pick == 0) {
            var nb: [80]u8 = undefined;
            const name = (menu.readLine(ctx.r, ctx.w, ctx.file_writer, "  技能名（1-64 字符，成为目录名）: ", &nb) catch return null) orelse return null;
            if (name.len == 0) return null;
            return try std.mem.print(buf, "new {s}", .{name});
        }
    }
    const skills = ctx.skill_loader.skills.items;
    if (skills.len == 0) {
        try std.Io.Writer.print(ctx.w, "  没有已加载的技能（/skills 查看加载情况）\n\n", .{});
        return null;
    }
    var labels = try alloc.alloc([]const u8, skills.len);
    defer {
        for (labels) |l| alloc.free(l);
        alloc.free(labels);
    }
    for (skills, 0..) |sk, i| {
        labels[i] = try alloc.print("{s} — {s}", .{ sk.name, if (sk.description.len > 0) sk.description else "(无描述)" });
    }
    const idx = (menu.select(ctx.w, ctx.r, ctx.file_writer, if (for_remove) "选择要删除的技能:" else "选择要查看的技能:", labels, 0) catch null) orelse return null;
    return try std.mem.print(buf, "{s} {s}", .{ sub, skills[idx].name });
}

/// `/mcp` 的参数补齐（2026-12-10）：remove / connect / disconnect 不带服务器名
/// → 从已配置的服务器里选（标明连接状态）。其余写法原样返回。
fn completeMcpArgs(ctx: *ReplCtx, alloc: std.mem.Allocator, rest: []const u8, buf: []u8) !?[]const u8 {
    const is_sub = struct {
        fn f(s: []const u8) bool {
            return std.mem.eql(u8, s, "remove") or std.mem.eql(u8, s, "connect") or std.mem.eql(u8, s, "disconnect");
        }
    }.f;
    if (!is_sub(rest)) return rest;
    const servers = ctx.mcp_cfg.servers.items;
    if (servers.len == 0) {
        try std.Io.Writer.print(ctx.w, "  没有已配置的 MCP 服务器。/mcp install <名> | /mcp add <名> <命令或 URL>\n\n", .{});
        return null;
    }
    var labels = try alloc.alloc([]const u8, servers.len);
    defer {
        for (labels) |l| alloc.free(l);
        alloc.free(labels);
    }
    for (servers, 0..) |srv, i| {
        const sess = mcp_connect.findMcpSession(ctx.mcp_sessions.items, srv.name);
        const state: []const u8 = if (sess) |ss| (if (ss.connected) "connected" else "down") else "off";
        labels[i] = try alloc.print("{s} [{s}] — {s}", .{ srv.name, state, if (srv.url) |u| u else srv.command });
    }
    const title: []const u8 = if (std.mem.eql(u8, rest, "remove")) "选择要移除的服务器:" else if (std.mem.eql(u8, rest, "connect")) "选择要连接的服务器:" else "选择要断开的服务器:";
    const idx = (menu.select(ctx.w, ctx.r, ctx.file_writer, title, labels, 0) catch null) orelse return null;
    return try std.mem.print(buf, "{s} {s}", .{ rest, servers[idx].name });
}

fn runBgTasksMenu(w: *std.Io.Writer, r: *std.Io.Reader, file_writer: *std.Io.File.Writer, alloc: std.mem.Allocator, io: std.Io) !void {
    const bg_tasks = @import("../tools/bg_tasks.zig");
    while (true) {
        const snap = bg_tasks.snapshot(alloc) catch {
            try std.Io.Writer.writeAll(w, "  后台任务快照失败\n\n");
            try std.Io.File.Writer.flush(file_writer);
            return;
        };
        defer {
            for (snap) |s| alloc.free(s.command);
            alloc.free(snap);
        }
        if (snap.len == 0) {
            try std.Io.Writer.writeAll(w, "  无后台任务（Bash 工具带 run_in_background:true 启动的命令在此查看/停止）\n\n");
            try std.Io.File.Writer.flush(file_writer);
            return;
        }
        if (!menu.isTty()) {
            for (snap) |s| {
                const state = if (s.running) "● 运行中" else if (s.signaled) "✗ 被杀" else "✓ 完成";
                var eb: [24]u8 = undefined;
                try std.Io.Writer.print(w, "  #{d} [{s} {s}] {s}\n", .{ s.id, state, util_time.writeElapsed(&eb, s.elapsed_ms, .coarse), s.command });
            }
            try std.Io.Writer.writeAll(w, "\n");
            try std.Io.File.Writer.flush(file_writer);
            return;
        }
        var items = alloc.alloc([]const u8, snap.len + 1) catch return;
        defer alloc.free(items);
        for (snap, 0..) |s, i| {
            const state = if (s.running) "● 运行中" else if (s.signaled) "✗ 被杀" else "✓ 完成";
            var eb: [24]u8 = undefined;
            items[i] = alloc.print("[#{d} {s} {s}] {s}", .{ s.id, state, util_time.writeElapsed(&eb, s.elapsed_ms, .coarse), truncFor(s.command, 44) }) catch continue;
        }
        items[snap.len] = "返回";
        defer for (items[0..snap.len]) |it| alloc.free(@constCast(it));
        const picked = (menu.select(w, r, file_writer, "后台任务（Enter 操作 · Esc 返回）", items, 0) catch return) orelse return;
        if (picked >= snap.len) return;
        const t = snap[picked];
        if (t.running) {
            const act_items = [_][]const u8{ "停止（杀整组）", "查看输出", "返回" };
            const act = (menu.select(w, r, file_writer, "操作：", &act_items, 0) catch continue) orelse continue;
            if (act == 0) {
                _ = bg_tasks.stop(t.id);
                try std.Io.Writer.print(w, "  已发停止信号（#{d}）\n\n", .{t.id});
                try std.Io.File.Writer.flush(file_writer);
            } else if (act == 1) {
                printBgPreview(w, alloc, io, t.id);
            }
        } else {
            printBgPreview(w, alloc, io, t.id);
        }
    }
}

fn printBgPreview(w: *std.Io.Writer, alloc: std.mem.Allocator, io: std.Io, id: u32) void {
    const bg_tasks = @import("../tools/bg_tasks.zig");
    const tail = bg_tasks.previewOf(alloc, io, id) orelse {
        std.Io.Writer.print(w, "  （#{d} 无输出）\n\n", .{id}) catch {};
        return;
    };
    defer alloc.free(tail);
    std.Io.Writer.print(w, "  ── #{d} 输出预览 ──\n", .{id}) catch {};
    var it = std.mem.splitScalar(u8, tail, '\n');
    var n: usize = 0;
    while (it.next()) |ln| {
        if (n >= 30) {
            var task_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
            std.Io.Writer.print(w, "  …（预览 30 行为帽，全文见 {s}/{d}.log）\n", .{ zivroot.sub(&task_dir_buf, "tasks"), id }) catch {};
            break;
        }
        std.Io.Writer.print(w, "  {s}\n", .{ln}) catch {};
        n += 1;
    }
    std.Io.Writer.writeAll(w, "\n") catch {};
}

fn truncFor(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    return s[0 .. max - 1];
}

// ── /model 参数校验（2026-11-20 双事故）─────────────────────────────

pub const ModelArgProblem = enum { blank, flag, has_space, too_long };

/// `/model <name>` 的静态校验：flag 形态（--help/-h）、空白垃圾、超长
/// （model_name_buf 64 字节，switchModel 的 @min 截断会静默改名）全部
/// 拒绝在 switchModel 之前。名字是否"存在"不在此判——网关自定义名合法，
/// 由调用方给警示行。
pub fn modelArgProblem(name: []const u8) ?ModelArgProblem {
    if (name.len == 0) return .blank;
    if (name[0] == '-') return .flag;
    if (std.mem.indexOfAny(u8, name, " \t") != null) return .has_space;
    if (name.len > 63) return .too_long;
    return null;
}

test "modelArgProblem: flags, blank, spaces, oversize rejected; real names pass" {
    // 2026-11-20 事故形态
    try std.testing.expect(modelArgProblem("--help") == .flag);
    try std.testing.expect(modelArgProblem("-h") == .flag);
    try std.testing.expect(modelArgProblem("") == .blank);
    try std.testing.expect(modelArgProblem("gpt 4o") == .has_space);
    var xs64: [64]u8 = undefined;
    @memset(&xs64, 'x');
    var xs63: [63]u8 = undefined;
    @memset(&xs63, 'x');
    try std.testing.expect(modelArgProblem(&xs64) == .too_long);
    // 真实名（含网关自定义形态）不受影响
    try std.testing.expect(modelArgProblem("gpt-4o") == null);
    try std.testing.expect(modelArgProblem("glm-5.3") == null);
    try std.testing.expect(modelArgProblem("deepseek-v3") == null);
    try std.testing.expect(modelArgProblem(&xs63) == null);
}
