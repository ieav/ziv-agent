/// Agent dispatch tool (T6.3-T6.5, P2 re-opened T6.4) — parallel subagent
/// fan-out. The MAIN agent spawns up to 10 focused subagents
/// (agent/subagent.zig) and gets their merged reports. Default semantics
/// stay READ-ONLY (no write param); `write:true` grants FULL permissions
/// through the caller's real rules — ask-tier calls still denied (headless
/// discipline), and write dispatches run SERIALLY (parallel agents editing
/// the same file lose updates; serial is the simplest correct v1).
/// Concurrency is configurable (settings.subagent_concurrency, default 4,
/// clamp 1..10); each worker thread owns a PRIVATE Io.Threaded + provider
/// (B-pattern — sharing the main loop's io across threads is unsafe at the
/// std layer) and claims jobs through a shared atomic index in
/// priority-descending order. The calling thread joins the worker pool;
/// spawn failures degrade to fewer workers, never to a hang (the P1 stall
/// watchdog caps every request).
const std = @import("std");
const wincompat = @import("../util/wincompat.zig");
const registry = @import("registry.zig");
const runtime_registry = @import("runtime_registry.zig");
const effort_mod = @import("../llm/effort.zig");
const llm = @import("../llm/mod.zig");
const subagent = @import("../agent/subagent.zig");
const tokens = @import("../util/tokens.zig");
const event_bus = @import("../task/event_bus.zig");
const cancel_mod = @import("../util/cancel.zig");
const openai = @import("../llm/openai.zig");
const claude = @import("../llm/claude.zig");
const ollama = @import("../llm/ollama.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher;

pub const MAX_SUBAGENTS: usize = 10;
const SUMMARY_TOKEN_CAP: u32 = 500;

/// Context built once by the REPL: everything a worker needs to construct
/// its OWN provider instance (no sharing with the streaming main loop)
/// plus the shared read-only tool registry.
pub const DispatchCtx = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    tools: *runtime_registry.RuntimeRegistry,
    /// 活的模型状态（2026-12-15）。非空时，下面这些「快照」字段在**每次派发
    /// 入口**从它重新读一遍——此前它们是 REPL 启动时按值拷贝、此后不再更新
    /// 的：会话中途 `/model` 换模型，子代理仍打旧后端 / 旧 Key（跨后端切换
    /// 后 100% 失败），模型名切片的长度还冻在启动那一刻（`gpt-4o` →
    /// `deepseek-chat` 发出去的是 `deepse`，反过来 `glm-5.4` 后面拖着旧名字
    /// 的尾巴）；热重载与「a」学到的规则、调大的 max_tokens 也都对子代理
    /// 不生效。线程：读在工具线程（派发入口，一次）；写在主线程，而
    /// `/model` `/mode` `/config` `/effort` 都是 settings 类命令，只在轮间
    /// 安全点执行——工具运行期间没有写方。null = 测试 / 非 REPL 调用，字段
    /// 照构造时的值用。
    source: ?*const ModelSwitcher = null,
    model_buf: [64]u8 = undefined,
    backend: llm.BackendType,
    model: []const u8,
    api_key: ?[]const u8,
    base_url: ?[]const u8,
    ollama_host: []const u8,
    /// P2: workers per dispatch — a POINTER into the live settings so /config
    /// changes apply to the next dispatch without rebuilding the ctx.
    /// Clamped to 1..8 at the config layer; 1 runs everything on the
    /// calling thread (the serial escape hatch).
    concurrency: *const u32,
    /// P3: session event bus for task_completed/task_failed emits. 这个工具在
    /// **工具线程**上跑——总线的 emit 自 2026-12-11 起有锁，任意线程可调。
    bus: ?*event_bus.EventBus = null,
    /// M4 fork：父会话历史（dispatch 期间主线程阻塞在本工具里，历史
    /// 稳定，只读借用安全）。null = fork 不可用（REPL 未接线）。
    history: ?*const std.ArrayList(llm.Message) = null,
    /// 全能力素材（write:true 时组 PermissionsContext 注入子代理）。
    /// mode 用指针——/mode 热切换对下一次 dispatch 生效；规则切片指
    /// 向 switcher.settings（retired 不释放，生命周期安全）。null =
    /// REPL 未接线 → write 请求静默降级为只读。
    perm_mode: ?*const registry.PermissionMode = null,
    allow_rules: []const registry.PermissionRule = &.{},
    deny_rules: []const registry.PermissionRule = &.{},
    ask_rules: []const registry.PermissionRule = &.{},
    /// 子代理每轮 LLM 输出预算（token）——与主会话同源（settings.
    /// max_tokens）：思考型模型的思考 token 计入输出预算，固定小值
    /// 会让思考模型"想完就没字"（subagent.zig response_budget 注释）。
    /// REPL/oneshot 构造 ctx 时接线；0 = 让 subagent 用默认兜底。
    response_budget: u32 = 0,
    /// 子代理的推理强度策略——与主循环同一份设置（llm/effort.zig）。指向
    /// switcher.settings.reasoning_effort 的指针，dispatch 时才解析（effortSettingOf，
    /// 同 concurrency）：/effort 会话中途换档对下一次 dispatch 生效。启动时
    /// 读一次存值的旧做法只改得到主循环，子代理要重启才跟上。
    /// 线程约定：worker 线程在这里读，写方（/effort、/config、设置热重载）
    /// 只在提示符边界运行——dispatch 期间主线程阻塞在本工具里，回合中敲入
    /// 的命令排队到回合结束。所以是无数据竞争的单写者场景，不需要原子量。
    /// null = 未接线（测试/非 REPL 调用）→ max。
    effort_setting_text: ?*const []const u8 = null,
};

/// 用户在权限门里批准了"这一次带写权限的派发"（2026-12-14，TODO P60 B5）。
/// 权限门（turn/ask.zig，主线程、工具执行之前）置位；executeWithCtx 取走即
/// 清零——一次批准只管一次派发。工具批次先过门、后执行，所以不需要更复杂的
/// 同步。
/// 是**计数**不是布尔（审查发现）：同一轮里模型可能发几个 agent 调用，门对
/// 每个带写权限的都问过一次、各记一份额度；布尔的话先执行的只读派发会把它
/// 清掉，后面那个被批准的写派发拿不到。只在 `write:true` 的派发上取用。
pub var write_grants = std.atomic.Value(u32).init(0);

pub fn grantWriteOnce() void {
    _ = write_grants.fetchAdd(1, .release);
}

/// 本次 dispatch 的强度档：读活设置的当前值（见 DispatchCtx.effort_setting_text）。
pub fn effortSettingOf(ctx: *const DispatchCtx) effort_mod.Setting {
    const text = ctx.effort_setting_text orelse return .max;
    return effort_mod.parseSetting(text.*) orelse .max;
}

/// M4 fork 继承的 token 帽：父历史只取尾部（最新上下文最相关，
/// 且控制子代理首请求体量）。
pub const FORK_TOKEN_CAP: u32 = 16_000;

/// 从尾部往前取 ≤cap tokens 的连续切片（跳过 index 0 的 system——
/// 子代理有自己的 system prompt，避免双 system）。
pub fn forkTail(messages: []const llm.Message, cap: u32) []const llm.Message {
    if (messages.len <= 1) return &.{};
    var acc: u32 = 0;
    var start = messages.len;
    while (start > 1) {
        start -= 1;
        acc += messageTokens(messages[start]);
        if (acc > cap) {
            start += 1; // 超帽的最后一条退回
            break;
        }
    }
    if (start < 1) start = 1;
    if (start >= messages.len) return &.{};
    return repairForkBounds(messages[start..]);
}

/// 切片两头的配对修复（2026-11-27 记忆修复批次 #16）。按 token 帽切出来的
/// 尾部常常两头都不完整：
///   · 开头是一条纯 tool_result 的 user 消息——它应答的 assistant tool_use 被
///     切在外面（孤儿头）；
///   · 结尾是一条带 tool_use 的 assistant 消息——它的结果还没进历史（悬空
///     尾）。`agent` 调用本身就是这样：dispatch 在工具批次里同步执行，父历史
///     的最后一条正是带 agent tool_use 的那条。
/// 严格的 OpenAI 兼容网关对这两种孤儿直接 400（主循环每次改写历史后都调
/// repairToolPairing，fork 这里漏了）。继承切片是只读借用，所以只挪边界：
/// 只读、零分配。
pub fn repairForkBounds(messages: []const llm.Message) []const llm.Message {
    var start: usize = 0;
    var end: usize = messages.len;
    while (start < end and isPureToolResult(messages[start])) start += 1;
    while (end > start and hasToolUse(messages[end - 1])) end -= 1;
    return messages[start..end];
}

fn isPureToolResult(m: llm.Message) bool {
    if (m.role != .user or m.content.len == 0) return false;
    for (m.content) |b| {
        if (b != .tool_result) return false;
    }
    return true;
}

fn hasToolUse(m: llm.Message) bool {
    if (m.role != .assistant) return false;
    for (m.content) |b| {
        if (b == .tool_use) return true;
    }
    return false;
}

/// 单消息 token 估算（块级求和；tool_use 参数 DOM 不展开按次计）。
fn messageTokens(m: llm.Message) u32 {
    var acc: u32 = 0;
    for (m.content) |b| switch (b) {
        .text => |t| acc += tokens.estimateTokens(t),
        .tool_result => |tr| acc += tokens.estimateTokens(tr.content),
        .tool_use => acc += 64,
        // 图按尺寸估（fork 尾部带图却不计数，子代理会超窗）。
        .image => |img| acc += img.estimateTokens(),
        else => {},
    };
    return acc;
}

/// One job slot: the task text (owned by ctx.alloc) plus its result,
/// written by exactly ONE worker — no locking needed.
const AgentJob = struct {
    ctx: *DispatchCtx,
    task_text: []u8,
    result: ?subagent.SubagentResult = null,
    failed: bool = false,
    /// P3: live turn counter (observed by the subagent's progress hook)
    /// and the retry bookkeeping.
    progress: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    failed_turns: usize = 0,
    retried: bool = false,
    /// M4：本 job 的工具白名单（null=全量）与 fork 继承切片（空=不继承）。
    allowed_tools: ?[]const []const u8 = null,
    inherited: []const llm.Message = &.{},
    max_turns: usize = subagent.MAX_TURNS,
    /// 实时观测（2026-11-09）：UI 状态行读 progress/finished 都是原子，
    /// 主线程渲染与 worker 写入无数据竞争；result 本体仍只归 worker。
    finished: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

/// 派发入口：把快照字段从活的模型状态重新读一遍（见 DispatchCtx.source）。
fn refreshSnapshot(ctx: *DispatchCtx, sw: *const ModelSwitcher) void {
    const s = &sw.settings;
    ctx.backend = sw.backend;
    // 模型名拷进自己的缓冲：switcher 的名字就地更新，切片长度不能借用。
    const name = sw.modelName();
    const len = @min(name.len, ctx.model_buf.len);
    @memcpy(ctx.model_buf[0..len], name[0..len]);
    ctx.model = ctx.model_buf[0..len];
    ctx.api_key = switch (sw.backend) {
        .openai => s.api_keys.openai,
        .claude => s.api_keys.anthropic,
        .ollama => null,
    };
    ctx.base_url = switch (sw.backend) {
        .openai => s.api_keys.openai_base_url,
        .claude => s.api_keys.anthropic_base_url,
        .ollama => null,
    };
    ctx.ollama_host = s.api_keys.ollama_host;
    ctx.response_budget = s.max_tokens;
    ctx.allow_rules = s.allow_rules;
    ctx.deny_rules = s.deny_rules;
    ctx.ask_rules = s.ask_rules;
}

pub fn executeWithCtx(opaque_ctx: ?*anyopaque, alloc: std.mem.Allocator, input: std.json.Value, io: std.Io) anyerror!registry.ToolResult {
    _ = io;
    const ctx: *DispatchCtx = @ptrCast(@alignCast(opaque_ctx orelse return error.NoContext));
    if (ctx.source) |sw| refreshSnapshot(ctx, sw);

    // tasks: array of strings, or single "task" string. Optional aligned
    // "priorities" array (ints; default 0) orders worker claims.
    var tasks: std.ArrayList([]const u8) = .empty;
    defer tasks.deinit(alloc);
    var prios_buf: [MAX_SUBAGENTS]u8 = @splat(0);
    if (input == .object) {
        if (input.object.get("tasks")) |arr| {
            if (arr == .array) {
                for (arr.array.items) |it| {
                    if (it == .string) try tasks.append(alloc, it.string);
                }
            }
        } else if (input.object.get("task")) |t| {
            if (t == .string) try tasks.append(alloc, t.string);
        }
        if (input.object.get("priorities")) |parr| {
            if (parr == .array) {
                for (parr.array.items, 0..) |it, i| {
                    if (i >= MAX_SUBAGENTS) break;
                    if (it == .integer) prios_buf[i] = @intCast(std.math.clamp(it.integer, 0, 255));
                }
            }
        }
    }
    if (tasks.items.len == 0) {
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing field: tasks (array of task descriptions)") catch "", .is_error = true };
    }
    const n = @min(tasks.items.len, MAX_SUBAGENTS);

    // M4 参数：tools 白名单（只能收窄）/ fork 继承 / max_turns。
    // 全能力（write:true）：经调用方真实权限规则放行——ask 档在无头
    // 环境仍然拒绝（与 -p 同语义）；deny/allow/bypass/dont_ask 照常
    // 生效。写型 dispatch 强制串行（并行子代理改同一文件会丢更新）。
    var allowed: ?[]const []const u8 = null;
    var fork = false;
    var write = false;
    var max_turns: usize = subagent.MAX_TURNS;
    if (input == .object) {
        if (input.object.get("tools")) |tarr| {
            if (tarr == .array and tarr.array.items.len > 0) {
                var list: std.ArrayList([]const u8) = .empty;
                for (tarr.array.items) |it| {
                    if (it == .string) try list.append(alloc, it.string);
                }
                if (list.items.len > 0) allowed = try list.toOwnedSlice(alloc);
            }
        }
        if (input.object.get("fork")) |f| {
            if (f == .bool) fork = f.bool;
        }
        if (input.object.get("write")) |wt| {
            if (wt == .bool) write = wt.bool;
        }
        if (input.object.get("max_turns")) |mt| {
            if (mt == .integer and mt.integer >= 1) max_turns = @min(@as(usize, @intCast(mt.integer)), subagent.MAX_TURNS);
        }
    }

    // 组全能力权限上下文。auto / default 下带写权限的派发会先过权限门问用户
    // （auth_mode.checkToolPermission 的 Step 1b'）：
    //   · 用户批准 → 这一次按 accept_edits 走（文件编辑放行；命令行等需要
    //     确认的在无头环境仍然拒）——此前是恒拒，auto 模式下子代理建不了文件；
    //   · 没批准（没经过权限门的调用方）→ auto 降为 default（写操作落到 ask =
    //     拒），维持原样。
    var granted = false;
    if (write and write_grants.load(.acquire) > 0) granted = write_grants.fetchSub(1, .acq_rel) > 0;
    // 这次派发的子代理是不是真的能改文件（决定结果里打不打"没有快照"的提示）。
    var write_effective = false;
    var perm_ctx_storage: ?registry.PermissionContext = null;
    if (ctx.perm_mode) |mp| {
        const original = mp.*;
        var mode = original;
        if (write) {
            if (granted and (original == .auto or original == .default)) {
                mode = .accept_edits;
            } else if (original == .auto) {
                mode = .default;
            }
            write_effective = granted or original == .accept_edits or original == .bypass;
        } else {
            // 只读派发不继承宽放档：bypass / accept_edits / auto 一律按 default
            // 走（auto 的灰区也没有人可问，子代理是无头的）；plan / dont_ask 本来
            // 更严，照用。此前在 bypass 会话里带上会话模式 = 「只读」子代理也能写。
            if (original != .plan and original != .dont_ask) mode = .default;
        }
        // 只读派发带上用户的 deny / ask 规则（2026-12-15）：此前 write:false 不组
        // 权限上下文，子代理落回一张**空规则表**——用户配的 deny（禁止读 .env、
        // 禁止 WebFetch）对它一概不生效。allow 规则照常继承（2026-12-15 用户裁定）：
        // 用户的 allow 是显式授权，不是档位——泄漏的是会话模式（bypass），把 allow
        // 一起砍掉是过度修正。没被 allow 覆盖的非只读操作仍落 ask = 无头拒绝。
        perm_ctx_storage = .{
            .mode = mode,
            .allow_rules = ctx.allow_rules,
            .deny_rules = ctx.deny_rules,
            .ask_rules = ctx.ask_rules,
            .read_only = !write,
            .provider = null,
            .allocator = ctx.alloc,
            .model_name = ctx.model,
            // 用户只批准了"改文件"：accept_edits 分支放行的只有文件写 / 编辑，
            // MCP 等其它非只读工具不跟着放行。
            .edits_only = write and granted and mode == .accept_edits,
        };
    }
    var inherited: []const llm.Message = &.{};
    if (fork) {
        if (ctx.history) |h| inherited = forkTail(h.items, FORK_TOKEN_CAP);
    }
    // 审查 B 项：白名单切片本体在 merge 后释放（字符串借用自输入 DOM，
    // 只释放数组）。放 defer 保证所有 return 路径都覆盖——workers 在
    // mergeJobs 返回前全部 join，此刻无并发读者。
    defer if (allowed) |a| alloc.free(a);

    const jobs = try alloc.create([MAX_SUBAGENTS]AgentJob);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        jobs[i] = .{
            .ctx = ctx,
            .task_text = try ctx.alloc.dupe(u8, tasks.items[i]),
            .allowed_tools = allowed,
            .inherited = inherited,
            .max_turns = max_turns,
        };
    }

    // Claim order: priority-descending, STABLE (equal priorities keep the
    // task order — n <= 10, a tiny insertion sort beats std.sort).
    var order: [MAX_SUBAGENTS]usize = undefined;
    for (0..n) |k| order[k] = k;
    var k: usize = 1;
    while (k < n) : (k += 1) {
        const v = order[k];
        var j = k;
        while (j > 0 and prios_buf[order[j - 1]] < prios_buf[v]) : (j -= 1) order[j] = order[j - 1];
        order[j] = v;
    }

    var wctx = WorkerCtx{
        .ctx = ctx,
        .jobs = jobs,
        .order = order,
        .order_len = n,
        .next = std.atomic.Value(u32).init(0),
        .perm_ctx = if (perm_ctx_storage) |*pc| pc else null,
    };

    // P3 cancel: during a dispatch the terminal is in COOKED mode with
    // ISIG on, so Ctrl-C arrives as a real SIGINT — route it to the
    // cooperative flag instead of killing the session. Restored after.
    const sig_guard = wincompat.SigintGuard.install(onDispatchSigint);
    defer sig_guard.restore();
    active_cancel.store(&wctx.cancel, .release);
    defer active_cancel.store(null, .release);
    // Esc / Ctrl-C 在工具阶段走的是批次取消槽位（raw 模式下没有 SIGINT）：
    // 注册钩子，槽位一置位就同步到本次派发的标志——在飞的子代理每一轮、
    // 每个工具调用前都看它，LLM 请求的看门狗也按它提前掐断连接。
    // （此前只有 workerMain 在领下一个任务前才同步：没轮到的会停，开跑的
    // 停不下来。）
    const prev_hook = cancel_mod.batch_cancel_hook;
    cancel_mod.batch_cancel_hook = onBatchCancel;
    defer cancel_mod.batch_cancel_hook = prev_hook;

    // 写型 dispatch 一律串行：并发只给只读研究型 fan-out（只读派发现在也带
    // 权限上下文，串行的条件看 write 而不是「有没有上下文」）。
    const conc = if (write) 1 else @min(@as(usize, @max(ctx.concurrency.*, 1)), n);
    var threads: [MAX_SUBAGENTS - 1]?std.Thread = @splat(null);
    var spawned: usize = 0;
    while (spawned < conc - 1) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, workerMain, .{&wctx}) catch break;
    }
    // UI 泵从这刻起可渲染子代理实时进度（bump gen：让可能仍持有旧代
    // 读数的一次 liveSummary 作废——见 live_dispatch 的 seqlock 注释）。
    _ = live_gen.fetchAdd(1, .release);
    live_dispatch.store(&wctx, .release);
    workerMain(&wctx); // the calling thread is the last worker
    for (threads[0..spawned]) |t| t.?.join();
    // Teardown ORDER is the seqlock contract: clear the pointer FIRST,
    // bump the generation SECOND. Jobs are then RETIRED (destroyed at
    // the next dispatch's teardown) rather than freed — a stale-snapshot
    // reader from THIS generation must still find live memory.
    live_dispatch.store(null, .release);
    _ = live_gen.fetchAdd(1, .release);

    const canceled = wctx.cancel.load(.acquire);
    if (ctx.bus) |b| {
        var ok_jobs: u8 = 0;
        var fail_jobs: u8 = 0;
        for (jobs[0..n]) |*j| {
            // result 为 null = 没跑完（没轮到，或在飞时被打断）：subagent.run
            // 把出错也折进了 summary（err = true），所以"跑了但失败"的 result
            // 不为空。
            if (j.result != null) ok_jobs += 1 else fail_jobs += 1;
        }
        // 用户按 Esc 取消是主动的控制流（与工具结果的 expected_stop 同一口径）：
        // 没轮到的不算失败，否则会话信号里写"5 个子代理任务 N 个失败"、
        // 任务健康规则跟着误报（2026-12-11 审查发现）。
        if (canceled) {
            if (ok_jobs > 0) b.emit(.{ .task_completed = .{ .jobs = ok_jobs } });
        } else if (fail_jobs == 0) {
            b.emit(.{ .task_completed = .{ .jobs = ok_jobs } });
        } else {
            b.emit(.{ .task_failed = .{ .ok = ok_jobs, .failed = fail_jobs } });
        }
    }
    const tr = try mergeJobs(alloc, ctx, jobs, n, canceled, write_effective);
    // Retire, don't destroy: the previous generation dies here (its
    // readers are long gone — a full dispatch lifetime has passed), this
    // one stays readable for any stale-snapshot livenessSummary reader.
    // The LAST retire before process exit leaks to the allocator's
    // process teardown — smp_allocator has no leak gate; the alternative
    // (grace-period tracking per reader) costs more than one array.
    if (retired_jobs) |old| alloc.destroy(old);
    retired_jobs = jobs;
    // 超限任务必须可见：静默丢弃会让模型以为全部已派（容量升到 10 后
    // 这个坑从"理论"变"现实"）——拼一行提示让它分批。
    if (tasks.items.len > n) {
        const dropped = tasks.items.len - n;
        const note = alloc.print("{s}\n(超出单次上限 {d}：后 {d} 个任务未执行——请分批派发)\n", .{ tr.output, MAX_SUBAGENTS, dropped }) catch return tr;
        alloc.free(tr.output);
        return registry.ToolResult{ .output = note };
    }
    return tr;
}

const WorkerCtx = struct {
    ctx: *DispatchCtx,
    jobs: *[MAX_SUBAGENTS]AgentJob,
    order: [MAX_SUBAGENTS]usize,
    order_len: usize,
    next: std.atomic.Value(u32),
    /// 全能力权限上下文（dispatch 栈上，worker 借用——join 完才返回）。
    perm_ctx: ?*const registry.PermissionContext = null,
    /// P3 cooperative cancel — set by the dispatch SIGINT handler; checked
    /// before claiming a job and inside the subagent every turn/tool.
    cancel: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

/// Active dispatch cancel flag for the SIGINT handler (async-signal-safe:
/// the handler only does an atomic store). Atomic POINTER: the handler can
/// fire on any thread, and a plain var read could observe the stale value
/// written at the previous dispatch's teardown — storing into that freed
/// WorkerCtx would be a UAF write.
var active_cancel: std.atomic.Value(?*std.atomic.Value(bool)) = std.atomic.Value(?*std.atomic.Value(bool)).init(null);

/// 活跃 dispatch 的观测句柄（与 active_cancel 同生命周期）：REPL 工具
/// 相位的 UI 泵每 500ms 读 liveSummary 渲染子代理实时进度。
///
/// 跨线程生命周期（2026-11-10 UAF 修复）：工具线程写、主线程 UI 循环
/// 读。seqlock 模式——写侧换装（store）与拆除（store(null) + destroy
/// jobs）之间递增 live_gen；读侧 gen1 → 读数据 → gen2 双检，gen 变化
/// 即作废本次读（gen 未变 ⟹ 拆除未发生 ⟹ 数据全程有效）。指针本体
/// atomic 存储，无撕裂。
var live_dispatch: std.atomic.Value(?*WorkerCtx) = std.atomic.Value(?*WorkerCtx).init(null);
var live_gen: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Retired jobs array from the PREVIOUS dispatch. A seqlock reader may
/// hold an entire coherent PRE-teardown snapshot (every load read values
/// from before the teardown propagated) — the gen check then passes while
/// the memory is already freed. Seqlock prevents torn reads, not
/// read-after-free of a stale snapshot. Retiring keeps one generation
/// alive: destroy happens at the NEXT dispatch's teardown, a full
/// dispatch lifetime later — no reader that old survives.
/// Cross-thread safety: dispatches run serially on (possibly different)
/// tool threads; the handoff goes through the main thread's done-load /
/// next-spawn chain, which establishes happens-before.
var retired_jobs: ?*[MAX_SUBAGENTS]AgentJob = null;

/// 子代理实时进度行（写入 buf，返回切片；无活跃 dispatch → null）。
/// 只读原子量：progress（当前轮次）/ finished。最多列 6 个 + 省略号。
/// seqlock 双检：换代即作废（数据可能已随旧 dispatch 销毁）。
pub fn liveSummary(buf: []u8) ?[]const u8 {
    const g1 = live_gen.load(.acquire);
    const wctx = live_dispatch.load(.acquire) orelse return null;
    var fbs = std.Io.Writer.fixed(buf);
    const w = &fbs;
    const shown = @min(wctx.order_len, 6);
    w.print("agent {d}/{d}：", .{ countDone(wctx), wctx.order_len }) catch return null;
    var i: usize = 0;
    while (i < shown) : (i += 1) {
        const j = &wctx.jobs[i];
        if (i > 0) w.writeAll(" · ") catch break;
        if (j.finished.load(.acquire)) {
            w.print("#{d} ✓", .{i + 1}) catch break;
        } else {
            w.print("#{d} t{d}", .{ i + 1, j.progress.load(.acquire) }) catch break;
        }
    }
    if (wctx.order_len > shown) w.writeAll(" · …") catch {};
    // Generation moved under us → a teardown (or a new dispatch) happened
    // mid-read; the summary may reference freed jobs. Drop it — the next
    // 500ms tick renders the fresh state.
    if (live_gen.load(.acquire) != g1) return null;
    return buf[0..w.end];
}

fn countDone(wctx: *WorkerCtx) usize {
    var n: usize = 0;
    for (wctx.jobs[0..wctx.order_len]) |*j| {
        if (j.finished.load(.acquire)) n += 1;
    }
    return n;
}

fn onDispatchSigint(_: std.posix.SIG) callconv(.c) void {
    if (active_cancel.load(.acquire)) |c| c.store(true, .release);
}

/// 工具批次被取消（Esc）→ 本次派发的协作取消标志（见 cancel.batch_cancel_hook）。
fn onBatchCancel() void {
    if (active_cancel.load(.acquire)) |c| c.store(true, .release);
}

/// One worker: private io + provider created AND destroyed on THIS thread
/// (B-pattern), reused across every job it claims.
fn workerMain(w: *WorkerCtx) void {
    var io_state = std.Io.Threaded.init(w.ctx.alloc, .{});
    defer io_state.deinit();
    const wio = io_state.io();
    var storage: ProviderStorage = undefined;
    const provider = makeProviderInto(w.ctx, wio, &storage);
    defer provider.deinit();
    while (true) {
        // Esc-during-tools cancels the batch (util/cancel.tool_batch_cancel):
        // bridge it into THIS dispatch's cooperative flag so in-flight
        // subagents (which poll it every turn/tool) stop too, not just the
        // not-yet-claimed jobs.
        if (cancel_mod.toolBatchCancelled()) w.cancel.store(true, .release);
        if (w.cancel.load(.acquire)) break;
        const c = w.next.fetchAdd(1, .monotonic);
        if (c >= w.order_len) break;
        const idx = w.order[c];
        runJob(w, idx, provider, wio);
    }
}

fn runJob(w: *WorkerCtx, idx: usize, provider: llm.Provider, wio: std.Io) void {
    const job = &w.jobs[idx];
    const res = subagent.run(.{
        .task = job.task_text,
        .alloc = w.ctx.alloc,
        .io = wio,
        .provider = provider,
        .tools = w.ctx.tools,
        .cancel = &w.cancel,
        .progress = &job.progress,
        .allowed_tools = job.allowed_tools,
        .inherited = if (job.inherited.len > 0) job.inherited else null,
        .max_turns = job.max_turns,
        .perm_ctx = w.perm_ctx,
        .response_budget = if (w.ctx.response_budget > 0) w.ctx.response_budget else 4096,
        .effort_setting = effortSettingOf(w.ctx),
        // F4b：应急折叠阈值随实际模型的窗口走（32K 模型早折，200K 晚折）。
        .context_ceiling = llm.provider.contextEstimate(w.ctx.model, w.ctx.backend),
    });
    finishJob(&w.jobs[idx], res);
    // P3 retry: fail-FAST jobs (≤3 turns in) get exactly one 1s-backoff
    // retry — the P1 watchdog converts gateway stalls into exactly this
    // failure class. Jobs that already made real progress keep their
    // failure: rerunning from zero would just double the bill.
    if (w.jobs[idx].failed and !w.jobs[idx].retried and
        w.jobs[idx].failed_turns <= 3 and !w.cancel.load(.acquire))
    {
        w.jobs[idx].retried = true;
        wincompat.sleepMs(1000);
        const res2 = subagent.run(.{
            .task = job.task_text,
            .alloc = w.ctx.alloc,
            .io = wio,
            .provider = provider,
            .tools = w.ctx.tools,
            .cancel = &w.cancel,
            .progress = &job.progress,
            .allowed_tools = job.allowed_tools,
            .inherited = if (job.inherited.len > 0) job.inherited else null,
            .max_turns = job.max_turns,
            .perm_ctx = w.perm_ctx,
            .response_budget = if (w.ctx.response_budget > 0) w.ctx.response_budget else 4096,
            .effort_setting = effortSettingOf(w.ctx),
            .context_ceiling = llm.provider.contextEstimate(w.ctx.model, w.ctx.backend),
        });
        finishJob(&w.jobs[idx], res2);
    }
}

fn finishJob(job: *AgentJob, res: subagent.SubagentResult) void {
    job.finished.store(true, .release);
    job.result = res;
    // Structured failure flag — NOT a "subagent failed" summary prefix
    // (rewording the error text used to silently change retry semantics).
    if (res.err) {
        job.failed = true;
        job.failed_turns = res.turns_used;
        res.deinit(job.ctx.alloc);
        job.result = null;
    }
}

/// T6.5: merge — each summary capped at ~500 tokens with per-agent stats.
/// Frees job payloads; the arrays themselves are freed by the caller.
fn mergeJobs(alloc: std.mem.Allocator, ctx: *DispatchCtx, jobs: *[MAX_SUBAGENTS]AgentJob, n: usize, canceled: bool, write: bool) !registry.ToolResult {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;
    if (write) {
        // 子代理的文件改动不留快照、不进操作日志（2026-12-14，TODO P60 B4：
        // 补功能另开一批，先把这件事说在结果里——用户和模型都看得到）。
        try w.writeAll("[注意：子代理改过的文件没有快照，/rewind 回滚不了——需要回退请用 git]\n");
    }
    if (canceled) try w.writeAll("(已按用户中断取消：未完成的子任务被中断)\n");
    var i: usize = 0;
    while (i < n) : (i += 1) {
        defer if (jobs[i].result) |r| r.deinit(ctx.alloc);
        defer ctx.alloc.free(jobs[i].task_text);
        try w.print("## 子任务 {d}\n", .{i + 1});
        if (jobs[i].result) |r| {
            const cut = subagent.utf8TokenCut(r.summary, SUMMARY_TOKEN_CAP);
            try w.print("{s}\n(轮次 {d} · 工具调用 {d} · tokens {d}/{d})\n", .{ cut, r.turns_used, r.tool_calls, r.tokens_in, r.tokens_out });
            if (cut.len < r.summary.len) try w.writeAll("(截断)\n");
        } else if (jobs[i].failed) {
            try w.writeAll("(子代理执行失败)\n");
        } else {
            try w.writeAll("(仍在运行——超时放弃等待)\n");
        }
    }
    var list = aw.toArrayList();
    return registry.ToolResult{ .output = try list.toOwnedSlice(alloc) };
}

/// Provider STORAGE (probe-crash root cause): OpenAIProvider.init returns
/// a VALUE whose toProvider() points at itself — storing that value on
/// makeProvider's stack and returning the type-erased Provider dangles
/// (0xAA poison crash under Debug). Callers own the storage; this union
/// holds any backend's concrete provider.
pub const ProviderStorage = union(llm.BackendType) {
    openai: openai.OpenAIProvider,
    claude: claude.ClaudeProvider,
    ollama: ollama.OllamaProvider,

    pub fn provider(self: *ProviderStorage) llm.Provider {
        return switch (self.*) {
            inline else => |*p| p.toProvider(),
        };
    }
};

/// Build a provider INTO caller-owned storage; the returned Provider is
/// valid as long as `storage` lives.
fn makeProviderInto(ctx: *DispatchCtx, job_io: std.Io, storage: *ProviderStorage) llm.Provider {
    switch (ctx.backend) {
        .openai => storage.* = .{ .openai = openai.OpenAIProvider.init(ctx.alloc, job_io, .{
            .api_key = ctx.api_key orelse "",
            .model = ctx.model,
            .base_url = ctx.base_url orelse "https://api.openai.com/v1",
        }) },
        .claude => storage.* = .{ .claude = claude.ClaudeProvider.init(ctx.alloc, job_io, .{
            .api_key = ctx.api_key orelse "",
            .model = ctx.model,
            .base_url = ctx.base_url orelse "https://api.anthropic.com",
        }) },
        .ollama => storage.* = .{
            .ollama = ollama.OllamaProvider.init(ctx.alloc, job_io, .{
                .model = ctx.model,
                .base_url = ctx.ollama_host,
                // 与主会话同一个有效窗口（settings.context_window 覆盖时跟着走）。
                .num_ctx = llm.provider.effectiveContextWindow(ctx.model, .ollama, if (ctx.source) |sw| sw.settings.context_window else 0),
            }),
        },
    }
    return storage.provider();
}

test "forkTail: tail slice, skips system, honors cap (M4)" {
    const a = std.testing.allocator;
    const mkMsg = struct {
        fn mk(al: std.mem.Allocator, text: []const u8) llm.Message {
            const b = al.alloc(llm.ContentBlock, 1) catch unreachable;
            b[0] = .{ .text = @constCast(text) };
            return .{ .role = .user, .content = b, .timestamp = 0 };
        }
    }.mk;
    var msgs: std.ArrayList(llm.Message) = .empty;
    defer {
        for (msgs.items) |m| a.free(m.content);
        msgs.deinit(a);
    }
    try msgs.append(a, mkMsg(a, "SYSTEM")); // index 0 — 永不继承
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        try msgs.append(a, mkMsg(a, "padding message body text for cap estimation"));
    }
    // 大帽：继承除 system 外全部。
    const full = forkTail(msgs.items, 1_000_000);
    try std.testing.expectEqual(msgs.items.len - 1, full.len);
    // 小帽：只留尾部若干条，且不包含 system。
    const small = forkTail(msgs.items, 30);
    try std.testing.expect(small.len > 0 and small.len < full.len);
    try std.testing.expect(!std.mem.eql(u8, small[0].content[0].text, "SYSTEM"));
    // 单条就超帽 → 空。
    try std.testing.expectEqual(@as(usize, 0), forkTail(msgs.items, 1).len);
    // 只剩 system → 空。
    const only_sys = [_]llm.Message{msgs.items[0]};
    try std.testing.expectEqual(@as(usize, 0), forkTail(&only_sys, 1_000_000).len);
}

test "forkTail repairs tool pairing at both cut edges (2026-11-27)" {
    const a = std.testing.allocator;
    const mkText = struct {
        fn mk(al: std.mem.Allocator, role: llm.MessageRole, text: []const u8) llm.Message {
            const b = al.alloc(llm.ContentBlock, 1) catch unreachable;
            b[0] = .{ .text = @constCast(text) };
            return .{ .role = role, .content = b, .timestamp = 0 };
        }
    }.mk;
    const mkUse = struct {
        fn mk(al: std.mem.Allocator, id: []const u8) llm.Message {
            const b = al.alloc(llm.ContentBlock, 1) catch unreachable;
            b[0] = .{ .tool_use = .{ .id = id, .name = "Bash", .input = .null } };
            return .{ .role = .assistant, .content = b, .timestamp = 0 };
        }
    }.mk;
    const mkRes = struct {
        fn mk(al: std.mem.Allocator, id: []const u8) llm.Message {
            const b = al.alloc(llm.ContentBlock, 1) catch unreachable;
            b[0] = .{ .tool_result = .{ .tool_use_id = id, .content = "result" } };
            return .{ .role = .user, .content = b, .timestamp = 0 };
        }
    }.mk;
    var msgs = [_]llm.Message{
        mkText(a, .system, "SYSTEM"),
        mkText(a, .user, "user question"),
        mkUse(a, "t1"),
        mkRes(a, "t1"),
        mkText(a, .user, "secret 暗号"),
        mkUse(a, "agent-call"), // 父历史此刻的最后一条：agent 调用自己，结果未回
    };
    defer for (msgs) |m| a.free(m.content);

    // 帽 80 tokens：从尾部数到 R1 之前正好，A1 一加就超——切口落在 R1 上：
    // 开头是孤儿 tool_result，结尾是悬空的 agent tool_use。两头都要修掉。
    const tail = forkTail(&msgs, 80);
    try std.testing.expectEqual(@as(usize, 1), tail.len);
    try std.testing.expectEqualStrings("secret 暗号", tail[0].content[0].text);

    // 本就完整的切片不动：assistant tool_use 紧跟它的结果。
    const valid = repairForkBounds(msgs[2..5]);
    try std.testing.expectEqual(@as(usize, 3), valid.len);
    try std.testing.expect(valid[0].content[0] == .tool_use);
}

test "dispatch constants stay bounded" {
    // 2026-11-08 容量 3→10（全能力多 agent 需求）；10 也是网关限流
    // 面的合理上界——20 路并发 LLM 流必撞 429。
    try std.testing.expectEqual(@as(usize, 10), MAX_SUBAGENTS);
    try std.testing.expect(SUMMARY_TOKEN_CAP == 500);
}

test "subagent effort reads the live setting at dispatch time (2026-12-06 closure fix)" {
    // 旧做法：REPL 启动时解析一次存进 ctx——会话中途 /effort 换档只改得到
    // 主循环。现在是取指针：同一个 ctx，设置一变，下一次 dispatch 就跟上。
    var text: []const u8 = "auto";
    var conc: u32 = 1;
    var ctx = DispatchCtx{
        .alloc = std.testing.allocator,
        .io = undefined,
        .tools = undefined,
        .backend = .openai,
        .model = "mock-model",
        .api_key = null,
        .base_url = null,
        .ollama_host = "",
        .concurrency = &conc,
        .effort_setting_text = &text,
    };
    try std.testing.expectEqual(effort_mod.Setting.auto, effortSettingOf(&ctx));
    text = "low";
    try std.testing.expectEqual(effort_mod.Setting.low, effortSettingOf(&ctx));
    text = "High"; // 大小写不敏感，同 parseSetting
    try std.testing.expectEqual(effort_mod.Setting.high, effortSettingOf(&ctx));
    text = "junk"; // 设置文件被外部改坏：回落 max（= 原行为）
    try std.testing.expectEqual(effort_mod.Setting.max, effortSettingOf(&ctx));
    // 未接线（测试 / 非 REPL 调用）：max。
    ctx.effort_setting_text = null;
    try std.testing.expectEqual(effort_mod.Setting.max, effortSettingOf(&ctx));
}

test "claim order: priority descending, stable within equals" {
    // Mirrors the insertion-sort inline in executeWithCtx.
    const prios = [_]u8{ 1, 5, 3 };
    var order: [3]usize = .{ 0, 1, 2 };
    var k: usize = 1;
    while (k < 3) : (k += 1) {
        const v = order[k];
        var j = k;
        while (j > 0 and prios[order[j - 1]] < prios[v]) : (j -= 1) order[j] = order[j - 1];
        order[j] = v;
    }
    // p1 (5) first, then p3 (3), then p0 (1)
    try std.testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, &order);

    // equal priorities keep original order (stability)
    const eq = [_]u8{ 2, 2, 2 };
    var order2: [3]usize = .{ 0, 1, 2 };
    k = 1;
    while (k < 3) : (k += 1) {
        const v = order2[k];
        var j = k;
        while (j > 0 and eq[order2[j - 1]] < eq[v]) : (j -= 1) order2[j] = order2[j - 1];
        order2[j] = v;
    }
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, &order2);
}

test "liveSummary renders per-subagent progress from atomics only" {
    // 模拟一个 3 任务 dispatch：#1 完成、#2 跑到 t4、#3 未开始。
    var jobs: [MAX_SUBAGENTS]AgentJob = undefined;
    for (&jobs) |*j| j.* = .{ .ctx = undefined, .task_text = @constCast("t") };
    jobs[0].finished.store(true, .release);
    jobs[1].progress.store(4, .release);
    var wctx = WorkerCtx{
        .ctx = undefined,
        .jobs = &jobs,
        .order = undefined,
        .order_len = 3,
        .next = std.atomic.Value(u32).init(0),
    };
    _ = live_gen.fetchAdd(1, .release);
    live_dispatch.store(&wctx, .release);
    defer live_dispatch.store(null, .release);
    var buf: [128]u8 = undefined;
    const s = liveSummary(&buf) orelse return error.NoSummary;
    try std.testing.expect(std.mem.indexOf(u8, s, "agent 1/3") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "#1 ✓") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "#2 t4") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "#3 t0") != null);
    // 无活跃 dispatch → null（UI 回落泛化状态行）。
    live_dispatch.store(null, .release);
    _ = live_gen.fetchAdd(1, .release);
    try std.testing.expect(liveSummary(&buf) == null);
}
