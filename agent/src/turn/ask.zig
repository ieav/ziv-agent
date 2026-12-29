/// Ask/gate interactions (P1 extraction from repl.zig — pure move):
/// AskUserQuestion tool execution (cooked read with Esc-cancel) and the
/// shared permission gate (6-step pipeline, auto-mode classifier).
const std = @import("std");
const registry = @import("../tools/registry.zig");
const auth = @import("../tools/auth_mode.zig");
const classifier_mod = @import("../tools/classifier.zig");
const effort_mod = @import("../llm/effort.zig");
const denial_tracker_mod = @import("../tools/denial_tracker.zig");
const config_mod = @import("../config.zig");
const lineinput = @import("../util/lineinput.zig");
const menu = @import("../util/menu.zig");
const llm = @import("../llm/mod.zig");
const logger = @import("../util/log.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher; // 直接取定义处（2026-12-29，P65 Phase A1：不再经 repl.zig 转手）

/// AskUserQuestion execution context: the live REPL reader/writer.
/// `w` is the REAL writer (region lifecycle); `ow` is the region-aware
/// transcript writer for the printed lines.
pub const AskUserCtx = struct {
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    ow: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
};

/// T9.1 plan_approve 的 REPL 上下文：借用 ask 的交互四件套 + 模式与
/// 配置的稳定引用（批准动作镜像 /mode 的切换+落盘+指纹重置链）。
pub const PlanApproveCtx = struct {
    ask: *AskUserCtx,
    current_mode: *auth.PermissionMode,
    switcher: *ModelSwitcher,
    io: std.Io,
    /// 批准 → 发 solution_selected（2026-12-11：这个事件此前没有发送方）。
    /// 本工具同步执行在主线程上，emit 合规。
    bus: ?*@import("../task/event_bus.zig").EventBus = null,
};

/// T9.1 plan 出环门体：把模型递来的计划摘要呈给用户三选一。
///   批准   → 切出 plan（default）+ 落盘，模型本回合即可执行；
///   继续   → 决议回传（模型继续完善计划，留在 plan 模式）；
///   放弃   → 决议回传（模型停止规划收尾）。
/// 自由文本答案按「继续 + 用户反馈」处理。非 plan 模式调用返回指引
/// 而不是切模式（防误用）。选项提问复用 askUserExecute 的编号列表。
pub fn planApproveExecute(ctx_opaque: ?*anyopaque, alloc: std.mem.Allocator, input: std.json.Value, io: std.Io) anyerror!registry.ToolResult {
    const pctx: *PlanApproveCtx = @ptrCast(@alignCast(ctx_opaque orelse return error.NoCtx));
    const summary = registry.getStringField(input, "summary") orelse "";

    if (pctx.current_mode.* != .plan) {
        return registry.ToolResult{
            .output = try alloc.dupe(u8, "not in plan mode — nothing to approve. Finish planning with /plan and /mode plan first, or just proceed"),
        };
    }

    // 组装选项式提问（经 askUserExecute 渲染编号列表）。summary 是模型
    // 文本，拼进 JSON 前必须转义（引号/反斜杠/控制字符）。
    var qaw: std.Io.Writer.Allocating = .init(alloc);
    defer qaw.deinit();
    const qw = &qaw.writer;
    try qw.writeAll("{\"question\":\"批准以下计划并开始执行？\\n\\n");
    try escapeJsonTo(qw, summary);
    try qw.writeAll("\\n\\n1) 批准——切出计划模式开始执行\\n2) 继续完善计划\\n3) 放弃计划\",\"options\":[\"批准并执行\",\"继续完善计划\",\"放弃计划\"]}");
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const qinput = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), qaw.writer.buffered(), .{}) catch
        return error.QuestionBuildFailed;

    // Esc 取消/Esc 反馈都经 askUserExecute 的返回值（expected_stop 标记
    // 或「user cancelled」文案）——统一按「未批准、留在 plan」处理。
    const ans = try askUserExecute(@ptrCast(pctx.ask), alloc, qinput, io);

    // 决议 → 动作。精确匹配选项原文（askUserExecute 数字选择返回选项
    // verbatim；自由文本原样）——子串匹配会把「先不要批准」误判成批准。
    // 批准：镜像 dispatch /mode 的切换链（current_mode +
    // settings.permission_mode + saveSettings + 指纹重置，防热重载回卷）。
    if (std.mem.eql(u8, ans.output, "批准并执行")) {
        pctx.current_mode.* = .default;
        pctx.switcher.settings.permission_mode = .default;
        config_mod.saveSettings(&pctx.switcher.settings, alloc, pctx.io) catch {};
        const repl_mod = @import("../repl.zig");
        repl_mod.settings_fp_baseline = config_mod.settingsFingerprint(alloc, pctx.io);
        logger.info("plan approved: mode -> default (persisted)", .{});
        if (pctx.bus) |b| b.emit(.solution_selected);
        return registry.ToolResult{
            .output = try alloc.dupe(u8, "PLAN_APPROVED — the user approved the plan; the session left plan mode and you may execute now"),
        };
    }
    if (std.mem.eql(u8, ans.output, "放弃计划")) {
        return registry.ToolResult{
            .output = try alloc.dupe(u8, "PLAN_REJECTED — the user dropped the plan; stop planning and summarize what was learned"),
        };
    }
    // 「继续完善」或自由文本反馈：原样回传给模型。
    return registry.ToolResult{
        .output = try alloc.print("PLAN_REFINE — the user wants the plan reworked; feedback: {s}", .{ans.output}),
    };
}

/// 最小 JSON 字符串转义（5 字符类，与 config.appendEscaped 语义一致；
/// 模型 summary 含引号/换行时保 qjson 可解析）。
fn escapeJsonTo(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            // 控制字符必须 \u00XX——裸字节会把 JSON 写成非法（复审 🟡6）
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
}

/// Real AskUserQuestion body — prompt the user and return their answer.
/// With `options` (2-8 short choices) the prompt renders a numbered list
/// and a digit selects — the A-or-B decision no longer costs the user a
/// typed sentence. Anything else typed stays a free-text answer (the
/// question may legitimately need nuance), Enter skips, Esc cancels.
pub fn askUserExecute(ctx_opaque: ?*anyopaque, alloc: std.mem.Allocator, input: std.json.Value, io: std.Io) anyerror!registry.ToolResult {
    _ = io;
    const ctx: *AskUserCtx = @ptrCast(@alignCast(ctx_opaque orelse return error.NoAskContext));
    const question = registry.getStringField(input, "question") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: question") catch "", .is_error = true };
    // Collect up to 8 options (schema documents 2-8; enforcement here is
    // defensive — the model controls the array).
    var opts_buf: [8][]const u8 = undefined;
    var n_opts: usize = 0;
    if (input == .object) {
        if (input.object.get("options")) |oarr| {
            if (oarr == .array) {
                for (oarr.array.items) |it| {
                    if (n_opts >= opts_buf.len) break;
                    if (it == .string) {
                        opts_buf[n_opts] = it.string;
                        n_opts += 1;
                    }
                }
            }
        }
    }

    // Interactive prompt/read happens with the turn-scoped region DOWN:
    // the question + typed answer need the bottom rows and cooked-input
    // echo, and a direct print with the region up would smear the
    // persistent input row. The region is re-begun before returning (the
    // tool phase still owns the screen bottom).
    lineinput.regionEnd(ctx.w);
    try std.Io.Writer.print(ctx.ow, "\n  [model asks] {s}\n", .{question});
    if (n_opts >= 2) {
        for (opts_buf[0..n_opts], 0..) |o, i| {
            try std.Io.Writer.print(ctx.ow, "    {d}. {s}\n", .{ i + 1, o });
        }
        try std.Io.Writer.print(ctx.ow, "  选择 1-{d}（Enter=跳过，Esc=取消，其他输入=自由回答）: ", .{n_opts});
    } else {
        try std.Io.Writer.print(ctx.ow, "  Your answer (Enter=skip, Esc=cancel): ", .{});
    }
    try std.Io.File.Writer.flush(ctx.file_writer);
    // Cooked-with-echo for the answer read (2026-11-06 session-raw
    // follow-up): raw mode would leave the user typing blind with Enter
    // delivered as \r — streamDelimiter waits for \n and blocks forever.
    // Same guard as the y/N permission gate and the /rewind confirm.
    var cooked = menu.CookedGuard{};
    cooked.enter();
    defer cooked.restore();
    var ans_aw: std.Io.Writer.Allocating = .init(alloc);
    defer ans_aw.deinit();
    _ = std.Io.Reader.streamDelimiter(ctx.r, &ans_aw.writer, '\n') catch {
        lineinput.regionBegin(ctx.w, "⚙ 执行工具 · Esc 中断");
        return registry.ToolResult{ .output = alloc.dupe(u8, "user input unavailable") catch "", .is_error = true };
    };
    ctx.r.toss(1);
    const ans = std.mem.trim(u8, ans_aw.written(), " \t\r\n");
    // Esc / Ctrl-C in the cooked read arrive as control bytes (ISIG is
    // off) — a leading one means CANCEL, not an answer; feeding the
    // model the raw byte used to turn "user pressed Esc" into junk text.
    if (ans.len > 0 and (ans[0] == 0x1b or ans[0] == 0x03)) {
        lineinput.regionBegin(ctx.w, "⚙ 执行工具 · Esc 中断");
        return registry.ToolResult{ .output = alloc.dupe(u8, "user cancelled the question (Esc)") catch "", .expected_stop = true };
    }
    // Numbered pick: a bare digit/number within range selects the option
    // VERBATIM — the model gets the exact choice text back, not "2".
    if (n_opts >= 2 and ans.len > 0 and ans.len <= 2) {
        if (std.fmt.parseInt(u8, ans, 10)) |pick| {
            if (pick >= 1 and pick <= n_opts) {
                lineinput.regionBegin(ctx.w, "⚙ 执行工具 · Esc 中断");
                return registry.ToolResult{ .output = try alloc.dupe(u8, opts_buf[pick - 1]) };
            }
        } else |_| {}
    }
    lineinput.regionBegin(ctx.w, "⚙ 执行工具 · Esc 中断");
    return registry.ToolResult{
        .output = try alloc.dupe(u8, if (ans.len > 0) ans else "(no answer given)"),
    };
}

/// T2.1/T2.2「总是允许」学习（2026-11-19；同日审查修正落点）：ask 门
/// 答 a 时把合成的最窄 allow 规则同时落两处——运行时 settings（本回合
/// 起免询问）+ user 层 settings.json 合并追加（跨会话；local 层是整字
/// 段覆盖语义，写它会顶掉 user 手写规则，禁用）。字符串与数组全部上
/// smp_allocator 进程级持有（permissionGate 的 alloc 可能是回合作用
/// 域，借它会悬垂）；上限 config.LEARNED_RULES_CAP 条封顶。任何失败
/// 只降级为一次性放行。
fn learnAlwaysRule(switcher: *ModelSwitcher, tool_name: []const u8, pattern: ?[]const u8, ow: *std.Io.Writer, file_writer: *std.Io.File.Writer) void {
    const gpa = std.heap.smp_allocator;
    if (switcher.settings.allow_rules.len >= config_mod.LEARNED_RULES_CAP) {
        std.Io.Writer.print(ow, "  [learned-rule cap ({d}) reached — allowed once only]\n", .{config_mod.LEARNED_RULES_CAP}) catch {};
        return;
    }
    const old = switcher.settings.allow_rules;
    // 幂等（复审 🟢6）：同 (tool, pattern) 已在运行时规则里 → 只补文件
    // 侧（appendUserAllowRule 自身幂等），运行时不重复追加——重复条目
    // 对匹配无增益，却会被下次 autoSave 扁平化写回 user 层持续膨胀。
    var already_present = false;
    for (old) |r| {
        if (std.mem.eql(u8, r.tool_name, tool_name)) {
            const ep = r.content_pattern orelse "";
            const np = pattern orelse "";
            if (std.mem.eql(u8, ep, np)) {
                already_present = true;
                break;
            }
        }
    }
    if (already_present) {
        // 规则已在运行时 allow_rules 里却仍触发了 ask（如链式命令未全段覆盖、
        // 受保护路径或 ask 规则优先）——不再重复落盘或刷 always-allow learned 日志。
        if (pattern) |ptn| {
            std.Io.Writer.print(ow, "  [rule already active: {s}({s}) — allowed once]\n", .{ tool_name, ptn }) catch {};
        } else {
            std.Io.Writer.print(ow, "  [rule already active: {s} — allowed once]\n", .{tool_name}) catch {};
        }
        std.Io.File.Writer.flush(file_writer) catch {};
        return;
    }
    {
        // 复审修正（2026-11-19）：任何分配失败整条丢弃（一次性放行）——
        // 原 dupe(pattern) 失败静默落成「无 pattern 裸规则」= fail-open
        // 放行该工具全部调用，与「失败只降级为一次性放行」的声明相反。
        const owned_pattern: ?[]const u8 = if (pattern) |ptn| gpa.dupe(u8, ptn) catch null else null;
        if (pattern != null and owned_pattern == null) {
            std.Io.Writer.writeAll(ow, "  [rule allocation failed — allowed once only]\n") catch {};
            return;
        }
        const n = gpa.alloc(auth.PermissionRule, old.len + 1) catch {
            if (owned_pattern) |op| gpa.free(op);
            std.Io.Writer.writeAll(ow, "  [rule allocation failed — allowed once only]\n") catch {};
            return;
        };
        @memcpy(n[0..old.len], old);
        n[old.len] = .{
            .source = .local_settings,
            .origin_layer = .user_settings, // 落在用户层文件（appendUserAllowRule）
            .behavior = .allow,
            .tool_name = gpa.dupe(u8, tool_name) catch {
                if (owned_pattern) |op| gpa.free(op);
                gpa.free(n);
                std.Io.Writer.writeAll(ow, "  [rule allocation failed — allowed once only]\n") catch {};
                return;
            },
            .content_pattern = owned_pattern,
        };
        // 旧切片来自三层加载（会话生命周期），不 free——每次学习一条的
        // 一次性小泄漏，200 条封顶（与 settings 其余字段的既定取舍一致）。
        switcher.settings.allow_rules = n;
    }

    config_mod.appendUserAllowRule(gpa, switcher.io, tool_name, pattern) catch |err| {
        std.Io.Writer.print(ow, "  [rule active this session only — could not write user settings.json: {}]\n", .{err}) catch {};
        std.Io.File.Writer.flush(file_writer) catch {};
        return;
    };
    // 刷新指纹基线：运行时状态已含规则，省掉下一提示符的整配置重载
    // （重载无害但会打 [settings reloaded] 噪音）。
    const repl_mod = @import("../repl.zig");
    repl_mod.settings_fp_baseline = config_mod.settingsFingerprint(gpa, switcher.io);
    if (pattern) |ptn| {
        std.Io.Writer.print(ow, "  [always allowed: {s}({s}) — merged into user settings.json]\n", .{ tool_name, ptn }) catch {};
    } else {
        std.Io.Writer.print(ow, "  [always allowed: {s} — merged into user settings.json]\n", .{tool_name}) catch {};
    }
    std.Io.File.Writer.flush(file_writer) catch {};
    logger.info("always-allow learned: {s}({s})", .{ tool_name, if (pattern) |ptn| ptn else "(no pattern)" });
}

/// Shared permission gate for the agent loop and /run.
/// deny → prints and returns false; allow → true; ask → interactive y/N,
/// except in auto mode where a reachable LLM classifier decides. If the
/// classifier FAILS (gateway error, empty or off-topic reply) the call falls
/// back to the interactive y/N — it used to be allowed silently (2026-12-14,
/// TODO P60 B1: the "fail closed" branch below was unreachable because the
/// classifier swallowed its own errors and returned allow).
fn b_reason(v: classifier_mod.ClassifierResult) []const u8 {
    return switch (v) {
        .allow => "",
        .block => |b| b.reason,
    };
}

/// auto 模式破坏性命令的两步口径的状态（会话级；/clear 归零——见 dispatch 的
/// closeConversation）。
var destructive_gate = auth.DestructiveGate{};
var destructive_asked = false;

/// `/clear` 等对话边界：归零。
pub fn resetDestructiveGate(alloc: std.mem.Allocator) void {
    destructive_gate.reset(alloc);
}

/// 两步口径的键（2026-12-29，P65 2.5）：Bash 用命令原文；没有 command 字段的
/// 破坏性工具（MCP 的 destructiveHint、MemoryForget…）此前键恒为 `""`——所有
/// 这类工具共用一个槽：第一个被拒后其余全变 ask_user、点头也记不住。现在
/// 用"工具名 + 入参 JSON"。
fn destructiveKey(alloc: std.mem.Allocator, tool_def: *const registry.ToolDefinition, input: std.json.Value, buf: []u8) []const u8 {
    if (registry.getStringField(input, "command")) |cmd| return std.mem.trim(u8, cmd, " \t\r\n");
    const json = std.json.Stringify.valueAlloc(alloc, input, .{}) catch return tool_def.name;
    defer alloc.free(json);
    return std.mem.print(buf, "{s} {s}", .{ tool_def.name, json }) catch tool_def.name;
}

/// DenialTracker 的"回退提示模式"（2026-12-29，P65 2.5）：auto 模式下连续 5 次
/// 拒绝 = 模型在跟分类器 / 规则兜圈子——本回合余下的灰区裁决不再交分类器，
/// 直接问用户（y/N 里答 `a` 能学规则，正是绕出循环的出口）。下一条真实用户
/// 输入时解除（repl 提示符处）；dont_ask 不回退（用户显式选了"一律拒"）。
var classifier_suspended: bool = false;

pub fn resetClassifierSuspension() void {
    classifier_suspended = false;
}

/// 最近一次权限门拒绝的原因（借用 decision 里的静态文案；repl 取去写进
/// tool_result，下次进门清空）。
pub var last_denial_reason: ?[]const u8 = null;

pub fn permissionGate(
    tool_def: *const registry.ToolDefinition,
    input: std.json.Value,
    mode: auth.PermissionMode,
    switcher: *ModelSwitcher,
    alloc: std.mem.Allocator,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
    /// Region-aware transcript writer: business prints go through it so
    /// they land above the live region when one is up (verbatim when not).
    ow: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    denials: *denial_tracker_mod.DenialTracker,
) !bool {
    const perm_ctx = registry.PermissionContext{
        .mode = mode,
        .allow_rules = switcher.settings.allow_rules,
        .deny_rules = switcher.settings.deny_rules,
        .ask_rules = switcher.settings.ask_rules,
        .provider = switcher.getProvider() catch null,
        .allocator = alloc,
        .model_name = switcher.modelName(),
    };
    last_denial_reason = null;
    destructive_asked = false;
    var decision = auth.checkToolPermission(tool_def, input, &perm_ctx);
    // 这一问必须由用户本人答（带写权限的子代理派发、用户配的 ask 规则）：记在
    // 交给分类器之前。批准标记只认这一种——用户为别的理由答的 y，不该顺带
    // 变成"允许子代理写文件"（审查发现）。
    const must_answer = decision == .ask and decision.ask.must_ask_user;

    // Auto mode: delegate ambiguous (ask) calls to the LLM classifier.
    // 标了 must_ask_user 的（带写权限的子代理派发）不交给分类器：那是"把写权限
    // 交给子代理"的授权决定，得用户本人点头的那个 y 才会留下批准标记。
    if (mode == .auto and decision == .ask and !decision.ask.must_ask_user and tool_def.isDestructive(input)) {
        // 破坏性命令（2026-12-15，用户裁定）：不交给分类器。第一次直接拒，并在
        // 给模型的回话里说明「用户明确要的话原样重发一次」；原样重发 → 下面
        // 的 y/N 由用户本人答；点头过的本会话内不再问。
        var dkey_buf: [512]u8 = undefined;
        const dkey = destructiveKey(alloc, tool_def, input, &dkey_buf);
        switch (destructive_gate.verdict(dkey)) {
            .approved => decision = .{ .allow = {} },
            .ask_user => {
                decision.ask.message = "destructive command — it was refused once already; the model is asking again";
                destructive_asked = true;
            },
            .deny_first_time => {
                destructive_gate.noteDenied(alloc, dkey);
                logger.info("destructive gate(auto): {s} refused on first sight", .{dkey});
                decision = .{ .deny = .{ .message = "destructive operation — not run. If the user explicitly asked for exactly this command, repeat it unchanged once to request confirmation" } };
            },
        }
    } else if (mode == .auto and decision == .ask and !decision.ask.must_ask_user) {
        if (classifier_suspended) {
            // 回退提示模式（见 classifier_suspended 的说明）：不问分类器，直接问用户。
            decision.ask.message = "permission required — the auto-mode classifier is suspended for the rest of this turn after repeated denials; answer 'a' to add an allow rule and break the loop";
        } else if (switcher.getProvider() catch null) |p| {
            var lc = classifier_mod.LLMClassifier.init(alloc, p, switcher.modelName());
            lc.effort = effort_mod.auxEffort(effort_mod.parseSetting(switcher.settings.reasoning_effort) orelse .max);
            // 分类器失败：decision 保持 .ask → 走下面的交互 y/N。不放行
            // （旧实现的实际情况），也不直接拒（那句 unreachable 的旧注释写的是
            // 拒绝——拒掉会让网关抖一下就整轮停摆，用户明明在场，问一句即可）。
            const cr = lc.classify(tool_def, input) catch |e| blk: {
                logger.warning("classifier(auto): {s} — classifier failed ({s}), asking the user instead", .{ tool_def.name, @errorName(e) });
                break :blk null;
            };
            if (cr) |v| {
                decision = switch (v) {
                    .allow => .{ .allow = {} },
                    .block => .{ .deny = .{ .message = b_reason(v) } },
                };
                logger.info("classifier(auto): {s} -> {s}", .{ tool_def.name, switch (v) {
                    .allow => "allow",
                    .block => "block",
                } });
            }
        }
    }

    switch (decision) {
        .deny => |d| {
            // 拒绝的原因带给模型（repl 把它写进 tool_result）：此前一律是
            // 「denied by permission gate」，模型不知道为什么被拒、该换什么。
            last_denial_reason = d.message;
            if (denials.recordDenial()) {
                std.Io.Writer.print(ow, "  [{d} consecutive denials — the agent is being starved; try /mode, an allow rule, or /config]\n", .{denials.consecutive_denials}) catch {};
                // auto：本回合余下的灰区裁决改问用户（DenialTracker 文档一直写着
                // "Falls back to prompting mode"，此前只打印一行）。
                if (mode == .auto and !classifier_suspended) {
                    classifier_suspended = true;
                    std.Io.Writer.print(ow, "  [auto：分类器本回合暂停，需要确认的操作直接问你]\n", .{}) catch {};
                }
            }
            std.Io.Writer.print(ow, "  [Permission denied: {s}]\n", .{d.message}) catch {};
            try std.Io.File.Writer.flush(file_writer);
            return false;
        },
        .allow => {
            denials.recordApproval();
            return true;
        },
        .ask => |a| {
            // Interactive y/N happens with the turn region DOWN (the prompt
            // + cooked-input echo own the bottom rows; a direct print with
            // the region up smears the persistent input row). Re-begun on
            // EVERY exit — the tool phase still owns the screen bottom.
            lineinput.regionEnd(w);
            // 按 a 会放行什么，先给用户看（2026-12-15）：此前只写 "a=always"，
            // 合成出来的规则（如 Bash(rm -rf*)）要翻 settings 文件才知道。
            // 这份规则同时就是按 a 时学到的那条——学完释放（learnAlwaysRule 自己拷贝）。
            const always_rule = auth.synthesizeAllowRule(alloc, tool_def.name, input);
            defer if (always_rule) |ar| {
                alloc.free(ar.tool_name);
                if (ar.content_pattern) |cp| alloc.free(cp);
            };
            if (always_rule) |ar| {
                const pat = ar.content_pattern orelse "";
                try std.Io.Writer.print(ow, "  Tool {s}: {s}. Allow? [y/N/a] (a=always → {s}({s})): ", .{ tool_def.name, a.message, ar.tool_name, pat });
            } else {
                // 合成不出可复用规则：a 与 y 同效（只放行这一次），按键不变、说清楚。
                try std.Io.Writer.print(ow, "  Tool {s}: {s}. Allow? [y/N/a] (a=allowed once — no reusable rule): ", .{ tool_def.name, a.message });
            }
            try std.Io.File.Writer.flush(file_writer);

            // Cooked-with-echo for the answer read (session is raw now —
            // without this the user types blind and Enter never terminates
            // the delimiter read). No-op on non-TTY stdin.
            var cooked = menu.CookedGuard{};
            cooked.enter();
            defer cooked.restore();
            // Allocating answer buffer: the old fixed 64-byte reader turned
            // a long pasted answer into "Cancelled" and left the tail of the
            // line polluting the next read.
            var ans_aw: std.Io.Writer.Allocating = .init(alloc);
            defer ans_aw.deinit();
            _ = std.Io.Reader.streamDelimiter(r, &ans_aw.writer, '\n') catch {
                try std.Io.Writer.writeAll(ow, "\n  [Cancelled]\n");
                try std.Io.File.Writer.flush(file_writer);
                lineinput.regionBegin(w, "⚙ 执行工具 · Esc 中断");
                return false;
            };
            r.toss(1);
            const ans = std.mem.trim(u8, ans_aw.written(), " \t\r\n");
            if (std.mem.eql(u8, ans, "a") or std.mem.eql(u8, ans, "A")) {
                // T2.1「a = 总是允许」：合成最窄规则（command 前两 token +
                // `*` / path 精确），运行时生效 + Local 层落盘；合成不出
                // 可复用 pattern 时退化为一次性放行。
                if (always_rule) |rule| {
                    learnAlwaysRule(switcher, rule.tool_name, rule.content_pattern, ow, file_writer);
                } else if (registry.getStringField(input, "command")) |cmd| {
                    if (std.mem.indexOfAny(u8, cmd, ";&|\n") != null) {
                        try std.Io.Writer.writeAll(ow, "  [chained command — allowed once only (allow rules require every segment to be covered)]\n");
                    } else {
                        try std.Io.Writer.writeAll(ow, "  [no reusable pattern in this input — allowed once only]\n");
                    }
                    try std.Io.File.Writer.flush(file_writer);
                } else {
                    try std.Io.Writer.writeAll(ow, "  [no reusable pattern in this input — allowed once only]\n");
                    try std.Io.File.Writer.flush(file_writer);
                }
            } else if (!std.mem.eql(u8, ans, "y") and !std.mem.eql(u8, ans, "Y")) {
                _ = denials.recordDenial();
                try std.Io.Writer.writeAll(ow, "  [Denied by user]\n");
                try std.Io.File.Writer.flush(file_writer);
                lineinput.regionBegin(w, "⚙ 执行工具 · Esc 中断");
                return false;
            }
            denials.recordApproval();
            // 破坏性命令的第二次：用户点过头了，本会话内记住这一条（键与两步
            // 口径同一套：Bash 用命令原文，其它破坏性工具用工具名 + 入参）。
            if (destructive_asked) {
                var dkey_buf: [512]u8 = undefined;
                destructive_gate.noteApproved(alloc, destructiveKey(alloc, tool_def, input, &dkey_buf));
            }
            // 带写权限的子代理派发（2026-12-14，TODO P60 B5）：用户批准 = 这一次
            // 派发的文件编辑放行。标记给 dispatch 取用（它取走即清零）；只对
            // 真正请求了 write 的 agent 调用置位。
            if (must_answer and tool_def.matchesName("agent") and input == .object) {
                if (input.object.get("write")) |wt| {
                    if (wt == .bool and wt.bool) @import("../tools/agent_dispatch.zig").grantWriteOnce();
                }
            }
            lineinput.regionBegin(w, "⚙ 执行工具 · Esc 中断");
            return true;
        },
    }
}
