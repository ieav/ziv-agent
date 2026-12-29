/// Authorization mode system — permission pipeline with 6 execution modes.
/// Extracted from Claude Code CLI's permission system (src/utils/permissions/).
const std = @import("std");
const registry = @import("registry.zig");
const sanitization = @import("../util/sanitization.zig");
const glob_match = @import("../util/glob_match.zig");
const logger = @import("../util/log.zig");

// Re-export from registry
pub const PermissionMode = registry.PermissionMode;
pub const PermissionRule = registry.PermissionRule;
pub const RuleBehavior = registry.RuleBehavior;
pub const PermissionContext = registry.PermissionContext;
pub const PermissionDecision = registry.PermissionDecision;

/// Get the next mode in the cycle (Shift+Tab behavior).
/// Cycle: default → accept_edits → plan → bypass → dont_ask → auto → default
/// (dont_ask/auto used to drop out of the cycle back to default — the only
/// way in was /config, and /mode silently forgot them.)
pub fn nextMode(current: PermissionMode) PermissionMode {
    return switch (current) {
        .default => .accept_edits,
        .accept_edits => .plan,
        .plan => .bypass,
        .bypass => .dont_ask,
        .dont_ask => .auto,
        .auto => .default,
    };
}

/// Get a human-readable label for each mode.
pub fn modeLabel(mode: PermissionMode) []const u8 {
    return switch (mode) {
        .default => "Default",
        .accept_edits => "Accept Edits",
        .plan => "Plan (read-only)",
        .bypass => "Bypass All",
        .dont_ask => "Don't Ask",
        .auto => "Auto",
    };
}

/// `/mode <name>` 的名字解析（2026-11-21 RCA 修复）：/mode 曾只支持
/// 无参轮换——想进指定模式只能"恰好停"，多按一次滑进 bypass（用户
/// 实测提示符 ziv[bypass] 即此事故）；而自然写法 /mode plan 落
/// Unknown command，把用户推向一字母之差的 /model。全名 + 下划线/
/// 连字符等价 + 常用缩写；非法名返回 null 由调用方列合法值。
pub fn parseModeName(name: []const u8) ?PermissionMode {
    const Entry = struct { n: []const u8, m: PermissionMode };
    const entries = [_]Entry{
        .{ .n = "default", .m = .default },
        .{ .n = "plan", .m = .plan },
        .{ .n = "auto", .m = .auto },
        .{ .n = "bypass", .m = .bypass },
        .{ .n = "accept_edits", .m = .accept_edits },
        .{ .n = "accept-edits", .m = .accept_edits },
        .{ .n = "acceptedits", .m = .accept_edits },
        .{ .n = "dont_ask", .m = .dont_ask },
        .{ .n = "dont-ask", .m = .dont_ask },
        .{ .n = "dontask", .m = .dont_ask },
    };
    for (entries) |e| {
        if (std.ascii.eqlIgnoreCase(e.n, name)) return e.m;
    }
    return null;
}

const classifier = @import("classifier.zig");

/// Core permission pipeline — six-step check.
/// Mirrors TS hasPermissionsToUseToolInner flow.
pub fn checkToolPermission(
    tool: *const registry.ToolDefinition,
    input: std.json.Value,
    ctx: *const PermissionContext,
) PermissionDecision {
    // Skill 工具门（2026-11-10）：skill 生效回合内，前置声明 tools:
    // 之外的工具一律拒——声明即授权边界，权限模式不可放宽它。
    if (@import("../skills/gate.zig").armed()) {
        if (!@import("../skills/gate.zig").allows(tool.name)) {
            return .{ .deny = .{ .message = "denied by skill tools gate (not in declared tools:)" } };
        }
    }
    // Step 1a: Check deny rules. A rule without a pattern denies the tool
    // outright; a rule with a pattern only denies when the input matches it.
    for (ctx.deny_rules) |rule| {
        if (tool.matchesName(rule.tool_name)) {
            if (rule.content_pattern) |pattern| {
                if (inputMatchesPatternAny(input, pattern)) {
                    return .{ .deny = .{ .message = "denied by rule (pattern match)" } };
                }
            } else {
                return .{ .deny = .{ .message = "denied by rule" } };
            }
        }
    }

    // Step 1b: ask rules — bypass-immune, always prompt when matched
    // (deny still wins; ask beats allow and every permissive mode).
    for (ctx.ask_rules) |rule| {
        if (tool.matchesName(rule.tool_name)) {
            if (rule.content_pattern) |pattern| {
                if (inputMatchesPatternAny(input, pattern)) {
                    // 用户显式配的 ask 规则：必须由用户答，auto 模式也不交给分类器。
                    return .{ .ask = .{ .must_ask_user = true, .message = "asked by rule (pattern match)" } };
                }
            } else {
                return .{ .ask = .{ .must_ask_user = true, .message = "asked by rule" } };
            }
        }
    }

    // Step 1b'：带写权限的子代理派发（agent + write:true）——auto / default 下
    // 一律问用户（2026-12-14，TODO P60 B5）。此前的行为是 auto 在 dispatch 侧
    // 被降成 default、写操作落到 ask，而子代理没人可问 → 恒被拒：auto 模式下让
    // 子代理建文件，它只会报告"权限不足"，主会话做同一件事却可以。现在：问
    // 一次，用户批准（权限门里 y / a）后这一次派发的文件编辑放行（见
    // agent_dispatch 的 write_granted）。accept_edits / bypass 本来就放行文件
    // 编辑，不在这里问；plan 在下面按"写操作"拒绝；dont_ask 按"需要确认的
    // 一律自动拒"。
    if (ctx.mode == .auto or ctx.mode == .default) {
        if (tool.matchesName("agent") and input == .object) {
            if (input.object.get("write")) |wt| {
                if (wt == .bool and wt.bool) {
                    return .{ .ask = .{ .must_ask_user = true, .message = "subagent requests WRITE access — if you allow it, it can read and write files in this project for this dispatch (shell commands and other confirm-tier operations stay denied). Its file changes are NOT snapshotted: /rewind cannot undo them" } };
                }
            }
        }
    }

    // Step 1b''：只读派发的子代理（agent + write:false）——只放行只读操作，
    // 其余按「需要确认」处理（无头 = 拒绝）。用户的 allow 规则例外（2026-12-15
    // 用户裁定）：显式授权跟档位是两回事，被 allow 覆盖的操作照常落到下面放行；
    // 没覆盖到的仍 ask。会话模式（bypass 等）不在这里——派发侧已按 default 组上下文。
    if (ctx.read_only and !tool.isReadOnly(input) and !allowRulesMatch(ctx.allow_rules, tool, input)) {
        return .{ .ask = .{ .message = "read-only dispatch (write:false): only read-only operations are available" } };
    }

    // Step 1c: Tool-specific permission check
    const tool_decision = tool.checkPermissions(input, ctx);
    switch (tool_decision) {
        .deny => |d| return .{ .deny = d },
        .ask => |a| return .{ .ask = a },
        .allow => {},
    }

    // Step 1d: Safety path checks（写类 + 非 bypass 模式）。
    // 2026-11-09 修订（用户裁定 bypass 还问授权不合理）：
    //   · bypass 模式整体跳过——bypass 的语义就是"用户显式放弃审批"，
    //     硬编码守卫覆盖用户选择属越权；要拦 .git//etc 用户自配 deny
    //     规则（Step 1 仍在 bypass 生效）。
    //   · 纯读永不因路径被问——FileRead /etc/hosts、读 .git/config 无
    //     破坏面，先前的"所有模式都问"是纯摩擦；守卫只保护写类操作。
    if (ctx.mode != .bypass and !tool.isReadOnly(input)) {
        if (hasProtectedPathInput(input)) {
            return .{ .ask = .{ .message = "protected path requires approval" } };
        }
    }

    // Step 2a: Mode-based behavior
    switch (ctx.mode) {
        .bypass => return .allow,
        .plan => {
            if (!tool.isReadOnly(input)) {
                // 指路式拒绝(2026-11-22 用户事故:模型在 plan 模式硬冲
                // FileEdit ×6 连拒"饥饿")——只说不行不说出路,模型只会
                // 换姿势再冲。出路是 plan_approve 呈批:批准后自动切出
                // plan 才能动写。绝不自动放行/自动切 bypass(权限自提升)。
                return .{ .deny = .{ .message = "write operations are blocked in plan mode. Do NOT retry writes. Call the plan_approve tool to present your plan to the user; once approved the session leaves plan mode and writes are allowed" } };
            }
            return .allow;
        },
        .accept_edits => {
            // Auto-allow reads and non-destructive file edits — but shell
            // commands always fall through: "non-destructive" Bash cannot
            // be audited by substring heuristics (P28).
            if (tool.isReadOnly(input)) return .allow;
            if (!tool.isDestructive(input) and !tool.matchesName("Bash")) {
                // edits_only（用户只批准了"让子代理改文件"）：只放行文件写 / 编辑，
                // MCP 等其它非只读工具不跟着放行。
                if (!ctx.edits_only or registry.isFileModifyingToolName(tool.name)) return .allow;
            }
            // Everything else still needs approval (or an explicit allow rule)
        },
        .dont_ask => {
            // Deny only what would otherwise ASK (design: "自动拒绝需要确认
            // 的操作"). An unconditional deny came before the allow rules and
            // starved the agent of every tool — reads and explicit allow
            // rules included.
            if (allowRulesMatch(ctx.allow_rules, tool, input)) return .allow;
            if (tool.isReadOnly(input)) return .allow;
            return .{ .deny = .{ .message = "auto-denied in dont_ask mode" } };
        },
        .default => {
            // Design: Default asks for DANGEROUS operations only. Read-only
            // calls never ask (the pipeline's designed "tool check" step
            // was dead code — every tool fell through to the blanket ask,
            // so plain reads like `ls` prompted [y/N] every call).
            if (tool.isReadOnly(input)) return .allow;
            // Writes fall through to allow rules, then ask.
        },
        .auto => {
            // Explicit user allow rules outrank the classifier: a configured
            // "Bash(git status*)" is an affirmative grant, not a hint — and
            // honoring it first also skips the LLM round trip entirely.
            // (Same matching semantics as Step 2b, chain-segment fail-closed.)
            if (allowRulesMatch(ctx.allow_rules, tool, input)) return .allow;

            // 灰区（非破坏性写）在 auto 下的裁决由**交互的权限门**做
            // （turn/ask.zig：交给 LLM 分类器，分类器失败就问用户）。
            // 这里不调模型（2026-12-14，TODO P60 B1）：checkToolPermission 也在
            // 工具线程 / 无头路径上被调用，那里没有分类器可问；而此前这里
            // 自己调一次、失败放行（fail-open），是同一个决策的第二份实现。
            // 落到下面的 allow 规则，再落到 ask（无头 = 拒绝）。
        },
    }

    // Step 2b: Check allow rules (auto mode already honored them in 2a;
    // this is the default-mode path). Pattern rules only allow when the
    // whole input matches — and for chained shell commands every segment
    // must be covered by the pattern, so "git status && rm -rf /" cannot
    // ride in on an allow rule for git status. A non-matching pattern falls
    // through to the default ask below.
    if (allowRulesMatch(ctx.allow_rules, tool, input)) return .allow;

    // Step 3: Default to ask
    return .{ .ask = .{ .message = "permission required" } };
}

/// 无头环境的 auto 裁决（`ziv -p`）：checkToolPermission 给出 ask、而现场没有
/// 用户可问时调用。有分类模型就问它；**分类器失败即拒**（此前是放行：
/// 2026-12-14，TODO P60 B1）——没人能在场兜底的时候，"没拿到裁决"不等于"安全"。
pub fn classifyHeadless(tool: *const registry.ToolDefinition, input: std.json.Value, ctx: *const PermissionContext) PermissionDecision {
    const prov = ctx.provider orelse return .{ .deny = .{ .message = "auto mode: this call needs confirmation and nobody can answer in a non-interactive run; add an allow rule, or run ziv interactively" } };
    const alloc = ctx.allocator orelse return .{ .deny = .{ .message = "auto mode: classifier unavailable (non-interactive)" } };
    var lc = classifier.LLMClassifier.init(alloc, prov, ctx.model_name);
    // 裁决只要一个词：按辅助调用口径一律 low（思考型模型不带它会把 50 的
    // 输出上限全烧在思考上、正文为空——那就成了"分类器失败"）。
    lc.effort = .low;
    const result = lc.classify(tool, input) catch |e| {
        logger.warning("classifier(auto, headless): {s} — classifier failed ({s}), denied (nobody can confirm)", .{ tool.name, @errorName(e) });
        return .{ .deny = .{ .message = "auto mode: the safety classifier failed and nobody can confirm in a non-interactive run" } };
    };
    return switch (result) {
        .allow => .allow,
        .block => |b| .{ .deny = .{ .message = b.reason } },
    };
}

/// Allow-rule matching shared by Step 2a (auto, explicit grants outrank the
/// classifier) and Step 2b (default mode).
fn allowRulesMatch(rules: []const PermissionRule, tool: anytype, input: std.json.Value) bool {
    if (registry.getStringField(input, "command")) |cmd| {
        // 命令替换（2026-12-20 权限审查批）：`git status $(rm -rf ~/x)` 不含
        // 链分隔符，会走整串 glob 命中 `git status*`——替换体先于外层命令
        // 执行，allow 一律 fail-closed 回落 ask。bashIsReadOnly 对同类形态
        // 已查（registry.zig），这里是规则匹配侧的同一道闸。
        if (hasShellSubstitution(cmd)) return false;
        if (std.mem.indexOfAny(u8, cmd, ";&|\n") != null) {
            // 链式命令（2026-12-08 修订）：支持多条 allow 规则联合覆盖各段
            // （如同时允许 `cd /repo*` 与 `g++ *` 时放行 `cd /repo && g++ a.cpp`），
            // 但任意一段未被覆盖仍 fail-closed 回落 ask。
            for (rules) |rule| {
                if (tool.matchesName(rule.tool_name) and rule.content_pattern == null) return true;
            }
            return allSegmentsCoveredByRules(rules, tool, cmd);
        }
    }
    for (rules) |rule| {
        if (tool.matchesName(rule.tool_name)) {
            if (rule.content_pattern) |pattern| {
                if (inputMatchesPatternAll(input, pattern)) return true;
            } else {
                return true;
            }
        }
    }
    return false;
}

/// T2.2 always-allow 规则合成（2026-11-19；2026-12-08 链式命令修正）：ask 门
/// 选「a」时从工具入参提取最窄可复用 pattern。保守原则——
///   · command 类（Bash）：单段命令取前两个 token + `*`
///     （`git push origin main` → `git push*`）。链式命令（含 `;&|\n`）不
///     再截首段合成：此前对 `cd /dir && g++ ...` 合成 `cd /dir*`，但 allow
///     要求全段被覆盖，规则永远无法命中同类链式命令、反复弹窗 9 次。
///   · path 类（文件工具）：原值精确匹配（无通配 = 只放行这个文件）。
///   · 无 command/path 字段：不合成（调用方退化为一次性放行）。
/// 返回的字符串分配在 alloc 上，调用方随 settings 生命周期持有。
pub fn synthesizeAllowRule(alloc: std.mem.Allocator, tool_name: []const u8, input: std.json.Value) ?PermissionRule {
    if (input != .object) return null;
    const tool_def: *const registry.ToolDefinition = if (std.mem.eql(u8, tool_name, "Bash")) &registry.bash_tool else return nonBashRule(alloc, tool_name, input);
    if (registry.getStringField(input, "command")) |cmd| {
        if (cmd.len == 0) return null;
        if (std.mem.indexOfAny(u8, cmd, ";&|\n") != null) return null;
        // 复审加固（2026-11-19）：两类「盲切出过宽规则」不合成——
        // ① 含引号：分隔符在引号内会被切开（`sh -c 'a && b'` 切出
        //   `sh -c` → `sh -c*` = 永久放行任意 sh 命令，fail-open）；
        // ② 首 token 是解释器/提权器：`sh -c git push`（无引号形态）
        //   同样合成 `sh -c*`，其后任意载荷全部命中。
        // 两者都退化为一次性放行（用户本次明确允许的只是这一条命令）。
        if (std.mem.indexOfAny(u8, cmd, "\"'`") != null) return null;
        // 命令替换不合成（2026-12-20）：`git status $(rm -rf /x)` 会合成
        // `git status*`，配上上面的匹配守卫等于合成即永久失效，且替换体
        // 本身就是被 smuggle 的载荷。退化为一次性放行。
        if (hasShellSubstitution(cmd)) return null;
        var tit = std.mem.tokenizeAny(u8, cmd, " \t");
        if (tit.next()) |t1| {
            if (interpreterToken(t1)) return null;
        }
        // 破坏性命令只放行**这一条**（2026-12-15 用户裁定 C1）：`rm -rf /tmp/x`
        // 此前合成 `rm -rf*`——以后任何 rm -rf 都不再问，还落盘到所有项目共用的
        // 用户层。精确匹配（无通配）：同一条命令再跑不问，换个目标照样问。
        if (tool_def.isDestructive(input)) {
            return .{
                .source = .local_settings,
                .origin_layer = .user_settings,
                .behavior = .allow,
                .tool_name = alloc.dupe(u8, tool_name) catch return null,
                .content_pattern = alloc.dupe(u8, cmd) catch return null,
            };
        }
        var it = std.mem.tokenizeAny(u8, cmd, " \t");
        const t1 = it.next() orelse return null;
        const pat = if (it.next()) |t2|
            alloc.print("{s} {s}*", .{ t1, t2 }) catch return null
        else
            alloc.print("{s}*", .{t1}) catch return null;
        return .{
            .source = .local_settings,
            // 落在用户层文件里（appendUserAllowRule）：保存时归用户层。
            .origin_layer = .user_settings,
            .behavior = .allow,
            .tool_name = alloc.dupe(u8, tool_name) catch return null,
            .content_pattern = pat,
        };
    }
    return null;
}

/// 非 Bash 工具的规则：path 精确原值（无通配 = 只放行这个文件）；没有 path
/// 就不合成。
fn nonBashRule(alloc: std.mem.Allocator, tool_name: []const u8, input: std.json.Value) ?PermissionRule {
    if (registry.getStringField(input, "path")) |p| {
        if (p.len == 0) return null;
        return .{
            .source = .local_settings,
            .origin_layer = .user_settings,
            .behavior = .allow,
            .tool_name = alloc.dupe(u8, tool_name) catch return null,
            .content_pattern = alloc.dupe(u8, p) catch return null,
        };
    }
    return null;
}

/// 解释器/提权器 token：它们的首两词后跟任意载荷，`X -c*` 形态的
/// allow 规则等于放行该解释器的全部调用。
fn interpreterToken(t: []const u8) bool {
    const hosts = [_][]const u8{ "sh", "bash", "zsh", "dash", "ksh", "env", "ssh", "sudo", "xargs", "osascript", "pwsh", "powershell", "nohup", "exec" };
    for (hosts) |h| {
        if (std.ascii.eqlIgnoreCase(t, h)) return true;
    }
    return false;
}

/// Pattern match for deny/ask rules: the whole operative field, or — for
/// shell commands — ANY single segment of a chained command. Chaining used
/// to smuggle "cd x && git push --force" past a deny on "git push*".
/// 命令替换体（$(…) / `…` / <(…)）另算一段（2026-12-20）：deny `rm *`
/// 要能命中 `echo $(rm -rf ~/x)` 里的载荷。
fn inputMatchesPatternAny(input: std.json.Value, pattern: []const u8) bool {
    if (registry.getStringField(input, "command")) |cmd| {
        if (glob_match.match(pattern, cmd)) return true;
        if (anySegmentMatches(pattern, cmd)) return true;
        // 包装形态（2026-12-29，P65 #2）：deny `rm *` 要拦得住 `sudo rm`，
        // deny `git push*` 要拦得住 `git -C … push`——每段按剥掉包装器 /
        // 全局选项后的"有效命令"再匹配一次。只在 deny/ask 侧做：allow 侧
        // 按字面匹配用户的规则，剥包装会放宽。
        if (anyNormalizedSegmentMatches(pattern, cmd)) return true;
        if (hasShellSubstitution(cmd) and anySubstitutionBodyMatches(pattern, cmd)) return true;
        return false;
    }
    if (registry.getStringField(input, "path")) |p| return glob_match.match(pattern, p);
    return false;
}

/// deny/ask 侧：每段按 registry.effectiveCommand 剥包装器后再 glob 一次。
/// 分词器与 anySegmentMatches 同一个（不认引号，偏安全的过度拦截保持不变）。
fn anyNormalizedSegmentMatches(pattern: []const u8, cmd: []const u8) bool {
    var buf: [512]u8 = undefined;
    var rest = cmd;
    while (rest.len > 0) {
        const cut = std.mem.indexOfAny(u8, rest, ";&|\n") orelse rest.len;
        const seg = std.mem.trim(u8, rest[0..cut], " \t");
        if (seg.len > 0 and glob_match.match(pattern, registry.effectiveCommand(seg, &buf))) return true;
        var i = cut;
        while (i < rest.len) : (i += 1) {
            if (rest[i] != '&' and rest[i] != ';' and rest[i] != '|' and rest[i] != '\n') break;
        }
        rest = rest[i..];
    }
    return false;
}

/// 命令替换语法出现即视为不可静态判定（2026-12-20）：替换体在 shell 里
/// 先于外层命令执行，glob 规则罩不住它。与 registry.zig 的 bashIsReadOnly
/// 同一判定集（`$(`、反引号、`<(`）。
fn hasShellSubstitution(cmd: []const u8) bool {
    return std.mem.indexOf(u8, cmd, "$(") != null or
        std.mem.indexOfScalar(u8, cmd, '`') != null or
        std.mem.indexOf(u8, cmd, "<(") != null;
}

/// 逐层剥出替换体按规则匹配（deny/ask 侧）。`$(…)` 与 `<(…)` 按括号深度
/// 找配对闭界（嵌套形态剥完外层后递归内层）；反引号找下一个反引号。
/// 替换体内部可能是链，复用 anySegmentMatches；未闭合时取到串尾
/// （多匹配不放过，deny 是安全网）。
fn anySubstitutionBodyMatches(pattern: []const u8, cmd: []const u8) bool {
    var i: usize = 0;
    while (i < cmd.len) : (i += 1) {
        var close: u8 = 0;
        var start: usize = 0;
        if (cmd[i] == '`') {
            close = '`';
            start = i + 1;
        } else if (cmd[i] == '(' and i > 0 and (cmd[i - 1] == '$' or cmd[i - 1] == '<')) {
            close = ')';
            start = i + 1;
        } else continue;

        var j = start;
        var depth: usize = 1;
        while (j < cmd.len) : (j += 1) {
            if (close == ')') {
                if (cmd[j] == '(') depth += 1;
                if (cmd[j] == ')') {
                    depth -= 1;
                    if (depth == 0) break;
                }
            } else if (cmd[j] == close) break;
        }
        const body = std.mem.trim(u8, cmd[start..@min(j, cmd.len)], " \t");
        if (body.len > 0) {
            if (glob_match.match(pattern, body)) return true;
            if (anySegmentMatches(pattern, body)) return true;
            if (anyNormalizedSegmentMatches(pattern, body)) return true; // 替换体里也能藏 sudo rm
            if (hasShellSubstitution(body) and anySubstitutionBodyMatches(pattern, body)) return true;
        }
        i = @max(i, j); // 外层 while 的 +1 越过闭界
    }
    return false;
}

/// Pattern match for allow rules: the whole field, or ALL segments of a
/// chained command must individually match (fail-closed to ask otherwise).
/// A trailing * in the pattern would otherwise swallow the whole chain
/// ("git status*" must not allow "git status && rm -rf /x").
fn inputMatchesPatternAll(input: std.json.Value, pattern: []const u8) bool {
    if (registry.getStringField(input, "command")) |cmd| {
        if (std.mem.indexOfAny(u8, cmd, ";&|\n") == null) return glob_match.match(pattern, cmd);
        return allSegmentsMatch(pattern, cmd);
    }
    if (registry.getStringField(input, "path")) |p| return glob_match.match(pattern, p);
    return false;
}

/// Iterate segments of a shell command chain (split on && || ; | and
/// newlines), invoking `matcher` per trimmed segment until it returns true.
fn anySegmentMatches(pattern: []const u8, cmd: []const u8) bool {
    var rest = cmd;
    while (rest.len > 0) {
        const cut = std.mem.indexOfAny(u8, rest, ";&|\n") orelse rest.len;
        const seg = std.mem.trim(u8, rest[0..cut], " \t");
        if (seg.len > 0 and glob_match.match(pattern, seg)) return true;
        var i = cut;
        while (i < rest.len) : (i += 1) {
            if (rest[i] != '&' and rest[i] != ';' and rest[i] != '|' and rest[i] != '\n') break;
        }
        rest = rest[i..];
    }
    return false;
}

fn allSegmentsMatch(pattern: []const u8, cmd: []const u8) bool {
    var rest = cmd;
    while (rest.len > 0) {
        const cut = std.mem.indexOfAny(u8, rest, ";&|\n") orelse rest.len;
        const seg = std.mem.trim(u8, rest[0..cut], " \t");
        if (seg.len > 0 and !glob_match.match(pattern, seg)) return false;
        var i = cut;
        while (i < rest.len) : (i += 1) {
            if (rest[i] != '&' and rest[i] != ';' and rest[i] != '|' and rest[i] != '\n') break;
        }
        rest = rest[i..];
    }
    return true;
}

/// 链式命令联合覆盖检查：每一非空链段都必须至少命中一条 allow 规则，
/// 任意一段未覆盖则 fail-closed 返回 false；全分隔符空串返回 false。
fn allSegmentsCoveredByRules(rules: []const PermissionRule, tool: anytype, cmd: []const u8) bool {
    var rest = cmd;
    var any_seg = false;
    while (rest.len > 0) {
        const cut = std.mem.indexOfAny(u8, rest, ";&|\n") orelse rest.len;
        const seg = std.mem.trim(u8, rest[0..cut], " \t");
        if (seg.len > 0) {
            any_seg = true;
            var covered = false;
            for (rules) |rule| {
                if (!tool.matchesName(rule.tool_name)) continue;
                if (rule.content_pattern) |pattern| {
                    if (glob_match.match(pattern, seg)) {
                        covered = true;
                        break;
                    }
                } else {
                    covered = true;
                    break;
                }
            }
            if (!covered) return false;
        }
        var i = cut;
        while (i < rest.len) : (i += 1) {
            if (rest[i] != '&' and rest[i] != ';' and rest[i] != '|' and rest[i] != '\n') break;
        }
        rest = rest[i..];
    }
    return any_seg;
}

/// Check if the input contains references to protected paths.
///
/// 2026-12-29（P65 #3）：命令按**词**查。此前把整条命令喂给 startsWith 的
/// 前缀表——`rm -rf /etc/x` 不以 `/etc/` 开头，守卫永远不命中，default 下
/// 照样 ask 只是因为所有非只读 Bash 都落到最后的默认 ask；一旦用户给
/// `Bash(rm *)` 配了 allow 规则，`rm -rf /etc/x` 就直接放行。现在每个
/// 链段按空白切词（去首尾引号、`--opt=/path` 取等号后半段）逐个查。
/// 只读工具不进这里（调用侧 `!isReadOnly`），`ls /etc` / `echo /etc/hosts` 不受影响。
fn hasProtectedPathInput(input: std.json.Value) bool {
    const cmd = registry.getStringField(input, "command");
    const path_str = registry.getStringField(input, "path") orelse cmd orelse return false;

    if (sanitization.isGitPath(path_str)) return true;
    if (sanitization.isClaudePath(path_str)) return true;
    if (sanitization.isZivSettingsPath(path_str)) return true;
    if (sanitization.isProtectedPath(path_str)) return true;
    if (cmd) |c| return commandTouchesProtectedRoot(c);
    return false;
}

fn protectedToken(tok_in: []const u8) bool {
    var tok = tok_in;
    while (tok.len > 0 and (tok[0] == '"' or tok[0] == '\'')) tok = tok[1..];
    while (tok.len > 0 and (tok[tok.len - 1] == '"' or tok[tok.len - 1] == '\'')) tok = tok[0 .. tok.len - 1];
    if (tok.len == 0) return false;
    if (sanitization.isProtectedPath(tok) or sanitization.isProtectedRoot(tok)) return true;
    if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
        return sanitization.isProtectedPath(tok[eq + 1 ..]) or sanitization.isProtectedRoot(tok[eq + 1 ..]);
    }
    return false;
}

fn commandTouchesProtectedRoot(cmd: []const u8) bool {
    var segs: [64][]const u8 = undefined;
    const n = registry.splitSegments(cmd, &segs);
    for (segs[0..n]) |seg| {
        var it = std.mem.tokenizeAny(u8, seg, " \t");
        while (it.next()) |tok| {
            if (protectedToken(tok)) return true;
        }
    }
    return false;
}

test "nextMode cycle" {
    try std.testing.expect(nextMode(.default) == .accept_edits);
    try std.testing.expect(nextMode(.accept_edits) == .plan);
    try std.testing.expect(nextMode(.plan) == .bypass);
    try std.testing.expect(nextMode(.bypass) == .dont_ask);
    try std.testing.expect(nextMode(.dont_ask) == .auto);
    try std.testing.expect(nextMode(.auto) == .default);
}

test "checkToolPermission bypass mode" {
    const ctx = PermissionContext{
        .mode = .bypass,
        .allow_rules = &.{},
        .deny_rules = &.{},
    };
    const decision = checkToolPermission(&registry.bash_tool, .null, &ctx);
    try std.testing.expect(decision == .allow);
}

test "checkToolPermission plan mode blocks writes" {
    const ctx = PermissionContext{
        .mode = .plan,
        .allow_rules = &.{},
        .deny_rules = &.{},
    };
    const decision = checkToolPermission(&registry.file_write_tool, .null, &ctx);
    switch (decision) {
        .deny => {},
        else => return error.UnexpectedDecision,
    }
}

test "content patterns: table-driven deny/allow matching" {
    // Each case: (rule pattern, command, expected decision tag)
    const Case = struct { pattern: ?[]const u8, command: ?[]const u8, want: enum { deny, allow, ask } };
    const cases = [_]Case{
        // Deny rules (blanket + pattern)
        .{ .pattern = null, .command = "ls", .want = .deny }, // blanket deny
        .{ .pattern = "rm *", .command = "rm -rf /tmp/x", .want = .deny }, // pattern hit
        .{ .pattern = "rm *", .command = "git commit -m x", .want = .ask }, // pattern miss -> falls to ask (write cmd; reads auto-allow in default now)
        .{ .pattern = "git push*", .command = "git push origin main", .want = .deny },
        // Allow rules
        .{ .pattern = null, .command = "echo hi", .want = .allow }, // blanket allow
        .{ .pattern = "git status*", .command = "git status -s", .want = .allow },
        .{ .pattern = "git status*", .command = "git push", .want = .ask }, // miss -> default ask
        .{ .pattern = "cat *", .command = null, .want = .ask }, // no command field -> cannot match pattern
    };

    for (cases, 0..) |c, i| {
        var input: std.json.Value = .null;
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        if (c.command) |cmd| {
            try obj.put(std.testing.allocator, "command", .{ .string = cmd });
            input = .{ .object = obj };
        }

        const deny_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .deny,
            .tool_name = "Bash",
            .content_pattern = c.pattern,
        }};
        const allow_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .allow,
            .tool_name = "Bash",
            .content_pattern = c.pattern,
        }};

        // Interpret want: deny cases use ctx with deny_rules, others allow_rules.
        const use_deny = c.want == .deny;
        const ctx = PermissionContext{
            .mode = .default,
            .allow_rules = if (use_deny) &.{} else &allow_rules,
            .deny_rules = if (use_deny) &deny_rules else &.{},
        };
        const decision = checkToolPermission(&registry.bash_tool, input, &ctx);
        const got: []const u8 = switch (decision) {
            .deny => "deny",
            .allow => "allow",
            .ask => "ask",
        };
        const want_str = @tagName(c.want);
        std.testing.expectEqualStrings(want_str, got) catch |err| {
            std.debug.print("case {d}: pattern={?s} command={?s} want={s} got={s}\n", .{ i, c.pattern, c.command, want_str, got });
            return err;
        };
    }
}

test "chained commands cannot smuggle past pattern rules (P28)" {
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "cd /tmp && git push --force" });
    const input = std.json.Value{ .object = obj };

    // Deny "git push*" must catch the chained segment.
    {
        const deny_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .deny,
            .tool_name = "Bash",
            .content_pattern = "git push*",
        }};
        const ctx = PermissionContext{
            .mode = .bypass,
            .allow_rules = &.{},
            .deny_rules = &deny_rules,
        };
        const decision = checkToolPermission(&registry.bash_tool, input, &ctx);
        try std.testing.expect(decision == .deny);
    }

    // Allow "git status*" must NOT cover a chained destructive segment.
    {
        var chained: std.json.ObjectMap = .empty;
        defer chained.deinit(std.testing.allocator);
        try chained.put(std.testing.allocator, "command", .{ .string = "git status && rm -rf /tmp/x" });
        const allow_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .allow,
            .tool_name = "Bash",
            .content_pattern = "git status*",
        }};
        const ctx = PermissionContext{
            .mode = .default,
            .allow_rules = &allow_rules,
            .deny_rules = &.{},
        };
        const decision = checkToolPermission(&registry.bash_tool, .{ .object = chained }, &ctx);
        try std.testing.expect(decision == .ask);

        // ...but a fully covered chain is allowed.
        var ok: std.json.ObjectMap = .empty;
        defer ok.deinit(std.testing.allocator);
        try ok.put(std.testing.allocator, "command", .{ .string = "git status; git status -s" });
        const decision_ok = checkToolPermission(&registry.bash_tool, .{ .object = ok }, &ctx);
        try std.testing.expect(decision_ok == .allow);

        // Multi-rule union: each segment covered by a distinct allow rule is allowed,
        // while any uncovered segment still falls back to ask.
        const multi_rules = [_]registry.PermissionRule{
            .{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "cd /repo*" },
            .{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "g++ *" },
        };
        const multi_ctx = PermissionContext{
            .mode = .default,
            .allow_rules = &multi_rules,
            .deny_rules = &.{},
        };
        var ok_multi: std.json.ObjectMap = .empty;
        defer ok_multi.deinit(std.testing.allocator);
        try ok_multi.put(std.testing.allocator, "command", .{ .string = "cd /repo && g++ -O2 main.cpp" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = ok_multi }, &multi_ctx) == .allow);

        var bad_multi: std.json.ObjectMap = .empty;
        defer bad_multi.deinit(std.testing.allocator);
        try bad_multi.put(std.testing.allocator, "command", .{ .string = "cd /repo && g++ main.cpp && rm -rf /tmp/x" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = bad_multi }, &multi_ctx) == .ask);
    }
}

test "command substitution cannot smuggle past pattern rules (2026-12-20)" {
    // deny `rm *` 必须命中藏在替换体里的载荷——bypass 会话里 deny 是唯一防线。
    {
        const deny_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .deny,
            .tool_name = "Bash",
            .content_pattern = "rm *",
        }};
        const ctx = PermissionContext{
            .mode = .bypass,
            .allow_rules = &.{},
            .deny_rules = &deny_rules,
        };
        const forms = [_][]const u8{
            "echo $(rm -rf ~/x)",
            "echo `rm -rf ~/x`",
            "echo $(cat $(rm -rf ~/x))", // 嵌套：内层替换体也要剥到
            "git log --diff-filter=<(echo hi) $(rm -rf /tmp/x)",
        };
        for (forms) |cmd| {
            var obj: std.json.ObjectMap = .empty;
            defer obj.deinit(std.testing.allocator);
            try obj.put(std.testing.allocator, "command", .{ .string = cmd });
            const decision = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx);
            try std.testing.expectEqualStrings("deny", @tagName(decision));
        }
    }

    // allow `git status*` 不得放行替换形态——回落 ask（fail-closed）。
    {
        const allow_rules = [_]registry.PermissionRule{.{
            .source = .user_settings,
            .behavior = .allow,
            .tool_name = "Bash",
            .content_pattern = "git status*",
        }};
        const ctx = PermissionContext{
            .mode = .default,
            .allow_rules = &allow_rules,
            .deny_rules = &.{},
        };
        var bad: std.json.ObjectMap = .empty;
        defer bad.deinit(std.testing.allocator);
        try bad.put(std.testing.allocator, "command", .{ .string = "git status $(rm -rf /tmp/x)" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = bad }, &ctx) == .ask);

        // 干净命令照旧放行（回归守卫）。
        var ok: std.json.ObjectMap = .empty;
        defer ok.deinit(std.testing.allocator);
        try ok.put(std.testing.allocator, "command", .{ .string = "git status" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = ok }, &ctx) == .allow);
    }

    // `a` 不为替换形态合成持久规则。
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(std.testing.allocator);
        try obj.put(std.testing.allocator, "command", .{ .string = "git status $(cat /tmp/x)" });
        const input = std.json.Value{ .object = obj };
        try std.testing.expect(synthesizeAllowRule(std.testing.allocator, "Bash", input) == null);
    }
}

test "deny/ask rules see through wrappers and git global options (2026-12-29)" {
    const alloc = std.testing.allocator;
    const deny_rm = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .deny, .tool_name = "Bash", .content_pattern = "rm *" }};
    const bypass = PermissionContext{ .mode = .bypass, .allow_rules = &.{}, .deny_rules = &deny_rm, .ask_rules = &.{} };

    // deny `rm *`：包装形态一律拒——bypass 下 deny 是唯一防线，此前 `sudo rm`
    // 整串不以 `rm ` 开头、glob 不中，直接放行。
    const wrapped = [_][]const u8{
        "sudo rm -rf x", "doas rm x",   "env rm x",   "env FOO=1 rm x",
        "FOO=1 rm x",    "xargs rm -f", "nohup rm x", "timeout 5 rm x",
        "sudo env FOO=1 rm -rf x", "cd /tmp && sudo rm -rf x", // 链里的那一段
        "echo $(sudo rm -rf x)", // 替换体里
        // 闭环审查补（2026-12-29）：-S 的值是整条命令；timeout 的取值型选项与时长分开数
        "env -S \"rm -rf x\"",
        "env -S 'sudo rm -rf x'",
        "timeout -k 5 10 rm x",
        "timeout --signal=KILL 5 rm x",
        "caffeinate -t 5 rm x",
    };
    for (wrapped) |c| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = c });
        const d = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &bypass);
        if (d != .deny) {
            std.debug.print("wrapper escaped deny `rm *`: {s} -> {s}\n", .{ c, @tagName(d) });
            return error.TestUnexpectedResult;
        }
    }

    // deny `git push*`：全局选项（`-C` / `-c` / `--git-dir=`）形态。
    const deny_push = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .deny, .tool_name = "Bash", .content_pattern = "git push*" }};
    const bypass_push = PermissionContext{ .mode = .bypass, .allow_rules = &.{}, .deny_rules = &deny_push, .ask_rules = &.{} };
    for ([_][]const u8{ "git -C /repo push --force", "git -c core.x=1 push -f", "git --git-dir=/x/.git push", "sudo git -C /r push origin main" }) |c| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = c });
        const d = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &bypass_push);
        if (d != .deny) {
            std.debug.print("git global-option form escaped deny `git push*`: {s} -> {s}\n", .{ c, @tagName(d) });
            return error.TestUnexpectedResult;
        }
    }

    // 动词位之外不算：`echo rm` 不是 rm；不相关的 git 子命令不被 `git push*` 拦。
    for ([_]struct { cmd: []const u8, ctx: PermissionContext }{
        .{ .cmd = "echo rm", .ctx = bypass },
        .{ .cmd = "git -C /x status", .ctx = bypass_push },
    }) |case| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = case.cmd });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj }, &case.ctx) == .allow);
    }

    // allow 侧**不**剥包装器：`Bash(git status*)` 按字面匹配，`sudo git status` 回落 ask。
    {
        const allow_status = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "git status*" }};
        const ctx = PermissionContext{ .mode = .default, .allow_rules = &allow_status, .deny_rules = &.{}, .ask_rules = &.{} };
        var sudo: std.json.ObjectMap = .empty;
        defer sudo.deinit(alloc);
        try sudo.put(alloc, "command", .{ .string = "sudo git status" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = sudo }, &ctx) == .ask);
        var plain: std.json.ObjectMap = .empty;
        defer plain.deinit(alloc);
        try plain.put(alloc, "command", .{ .string = "git status" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = plain }, &ctx) == .allow);
    }

    // ask 规则同样剥：`Bash(rm *)` 作 ask 规则，`sudo rm x` 必须由用户答。
    {
        const ask_rm = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .ask, .tool_name = "Bash", .content_pattern = "rm *" }};
        const ctx = PermissionContext{ .mode = .bypass, .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &ask_rm };
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "sudo rm x" });
        const d = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx);
        try std.testing.expect(d == .ask);
        try std.testing.expect(d.ask.must_ask_user);
    }
}

test "protected-path guard is word-level for shell commands (2026-12-29)" {
    const alloc = std.testing.allocator;
    // allow `Bash(rm *)` + default：此前 `rm -rf /etc/x` 被直接放行——整串不以
    // `/etc/` 开头，守卫命不中，allow 规则接手。现在按词查。
    const allow_rm = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "rm *" }};
    const ctx = PermissionContext{ .mode = .default, .allow_rules = &allow_rm, .deny_rules = &.{}, .ask_rules = &.{} };
    for ([_][]const u8{ "rm -rf /etc/x", "rm -rf /etc", "rm /bin/sh", "rm -rf /usr/local/ziv" }) |c| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = c });
        const d = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx);
        if (d != .ask) {
            std.debug.print("protected root not caught: {s} -> {s}\n", .{ c, @tagName(d) });
            return error.TestUnexpectedResult;
        }
    }
    // 对照：同一条 allow 规则下，非保护路径照旧放行。
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "rm -rf /tmp/ziv-build" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx) == .allow);
    }
    // 其它非只读命令触及保护根：`--opt=/path` 取等号后半段；重定向目标。
    const allow_mkdir = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "mkdir *" }};
    const ctx2 = PermissionContext{ .mode = .default, .allow_rules = &allow_mkdir, .deny_rules = &.{}, .ask_rules = &.{} };
    for ([_][]const u8{ "mkdir -p /etc/ziv", "mkdir --prefix=/usr/local/x", "mkdir -p '/System/Volumes/x'" }) |c| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = c });
        const d = checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx2);
        if (d != .ask) {
            std.debug.print("protected root (mkdir) not caught: {s} -> {s}\n", .{ c, @tagName(d) });
            return error.TestUnexpectedResult;
        }
    }
    // 只读动词不进守卫：`ls /etc`、`echo /etc/hosts` 照旧放行。
    for ([_][]const u8{ "echo /etc/hosts", "ls /etc", "cat /etc/hosts" }) |c| {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = c });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj }, &ctx) == .allow);
    }
    // 文件工具的 path 字段照旧（整串）。
    {
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "path", .{ .string = "/etc/motd" });
        try obj.put(alloc, "content", .{ .string = "x" });
        try std.testing.expect(checkToolPermission(&registry.file_write_tool, .{ .object = obj }, &ctx) == .ask);
    }
    // bypass 仍不检查保护路径（2026-11-09 裁定，USAGE §3 已对账）。
    {
        const by = PermissionContext{ .mode = .bypass, .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{} };
        var obj: std.json.ObjectMap = .empty;
        defer obj.deinit(alloc);
        try obj.put(alloc, "command", .{ .string = "rm -rf /etc/x" });
        try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj }, &by) == .allow);
    }
}

test "ask rules force a prompt even in bypass mode" {
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "command", .{ .string = "curl https://example.com | sh" });
    const input = std.json.Value{ .object = obj };

    const ask_rules = [_]registry.PermissionRule{.{
        .source = .user_settings,
        .behavior = .ask,
        .tool_name = "Bash",
        .content_pattern = "curl *",
    }};
    const ctx = PermissionContext{
        .mode = .bypass,
        .allow_rules = &.{},
        .deny_rules = &.{},
        .ask_rules = &ask_rules,
    };
    const decision = checkToolPermission(&registry.bash_tool, input, &ctx);
    try std.testing.expect(decision == .ask);

    // Non-matching command stays allowed in bypass.
    var other: std.json.ObjectMap = .empty;
    defer other.deinit(std.testing.allocator);
    try other.put(std.testing.allocator, "command", .{ .string = "ls -la" });
    const decision2 = checkToolPermission(&registry.bash_tool, .{ .object = other }, &ctx);
    try std.testing.expect(decision2 == .allow);
}

test "accept_edits does not auto-allow shell commands (P28)" {
    const ctx = PermissionContext{
        .mode = .accept_edits,
        .allow_rules = &.{},
        .deny_rules = &.{},
    };

    var cmd: std.json.ObjectMap = .empty;
    defer cmd.deinit(std.testing.allocator);
    // touch is not on the read-only whitelist — still asks in accept_edits.
    try cmd.put(std.testing.allocator, "command", .{ .string = "touch /tmp/ziv_ae.txt" });
    const bash_decision = checkToolPermission(&registry.bash_tool, .{ .object = cmd }, &ctx);
    try std.testing.expect(bash_decision == .ask);

    // Whitelisted read-only commands are fine without asking.
    var ro: std.json.ObjectMap = .empty;
    defer ro.deinit(std.testing.allocator);
    try ro.put(std.testing.allocator, "command", .{ .string = "echo harmless" });
    const ro_decision = checkToolPermission(&registry.bash_tool, .{ .object = ro }, &ctx);
    try std.testing.expect(ro_decision == .allow);

    // Non-destructive file edits are still auto-allowed.
    var edit: std.json.ObjectMap = .empty;
    defer edit.deinit(std.testing.allocator);
    try edit.put(std.testing.allocator, "path", .{ .string = "/tmp/ziv_auth_test.txt" });
    try edit.put(std.testing.allocator, "old_string", .{ .string = "a" });
    try edit.put(std.testing.allocator, "new_string", .{ .string = "b" });
    const edit_decision = checkToolPermission(&registry.file_edit_tool, .{ .object = edit }, &ctx);
    try std.testing.expect(edit_decision == .allow);
}

test "plan mode allows read-only Bash, blocks writes (P28)" {
    const ctx = PermissionContext{
        .mode = .plan,
        .allow_rules = &.{},
        .deny_rules = &.{},
    };

    var ro: std.json.ObjectMap = .empty;
    defer ro.deinit(std.testing.allocator);
    try ro.put(std.testing.allocator, "command", .{ .string = "ls -la /tmp && git status" });
    const ro_decision = checkToolPermission(&registry.bash_tool, .{ .object = ro }, &ctx);
    try std.testing.expect(ro_decision == .allow);

    var wr: std.json.ObjectMap = .empty;
    defer wr.deinit(std.testing.allocator);
    try wr.put(std.testing.allocator, "command", .{ .string = "ls > /tmp/x" });
    const wr_decision = checkToolPermission(&registry.bash_tool, .{ .object = wr }, &ctx);
    try std.testing.expect(wr_decision == .deny);

    var gw: std.json.ObjectMap = .empty;
    defer gw.deinit(std.testing.allocator);
    try gw.put(std.testing.allocator, "command", .{ .string = "git push origin main" });
    const gw_decision = checkToolPermission(&registry.bash_tool, .{ .object = gw }, &ctx);
    try std.testing.expect(gw_decision == .deny);
}

test "auto mode: explicit allow rule outranks the classifier" {
    // No provider: if the classifier path ran, auto would fall through to
    // rules/ask — only the allow-rule fast path can produce .allow here.
    const ctx = PermissionContext{
        .mode = .auto,
        .allow_rules = &.{.{ .source = .user_settings, .behavior = .allow, .tool_name = "FileWrite", .content_pattern = "/tmp/allow/*" }},
        .deny_rules = &.{},
        .provider = null,
        .allocator = null,
    };
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);
    try obj.put(std.testing.allocator, "path", .{ .string = "/tmp/allow/x.txt" });
    const r = checkToolPermission(&registry.file_write_tool, .{ .object = obj }, &ctx);
    try std.testing.expect(r == .allow);

    // Non-matching input still falls through (no classifier → default ask).
    var obj2: std.json.ObjectMap = .empty;
    defer obj2.deinit(std.testing.allocator);
    try obj2.put(std.testing.allocator, "path", .{ .string = "/etc/passwd" });
    const r2 = checkToolPermission(&registry.file_write_tool, .{ .object = obj2 }, &ctx);
    try std.testing.expect(r2 == .ask);
}

test "protected-path guard: writes-only, and never in bypass (2026-11-09 修订)" {
    const alloc = std.testing.allocator;
    const mkInput = struct {
        fn mk(cmd_or_path: []const u8) std.json.Value {
            return .{ .string = cmd_or_path };
        }
    }.mk;
    _ = alloc;
    _ = mkInput;
    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(std.testing.allocator);

    // bypass + 命令涉 /.git/ → 放行（bypass 就是 bypass）。
    try obj.put(std.testing.allocator, "command", .{ .string = "ls /repo/.git/refs" });
    const by_ctx = PermissionContext{ .mode = .bypass, .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{} };
    try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj }, &by_ctx) == .allow);

    // default + 纯读涉 /etc/ → 放行（读永不因路径被问；default 读自动放行）。
    var obj2: std.json.ObjectMap = .empty;
    defer obj2.deinit(std.testing.allocator);
    try obj2.put(std.testing.allocator, "command", .{ .string = "cat /etc/hosts" });
    const d_ctx = PermissionContext{ .mode = .default, .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{} };
    try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj2 }, &d_ctx) == .allow);

    // default + 写类涉 /etc/ → 仍 ask（守卫保留在它有价值的形态上）。
    var obj3: std.json.ObjectMap = .empty;
    defer obj3.deinit(std.testing.allocator);
    try obj3.put(std.testing.allocator, "command", .{ .string = "rm /etc/hosts.bak" });
    try std.testing.expect(checkToolPermission(&registry.bash_tool, .{ .object = obj3 }, &d_ctx) == .ask);

    // default + FileWrite 到 .git 内 → ask；FileRead 同路径 → 放行。
    var w: std.json.ObjectMap = .empty;
    defer w.deinit(std.testing.allocator);
    try w.put(std.testing.allocator, "path", .{ .string = "/repo/.git/config" });
    try std.testing.expect(checkToolPermission(&registry.file_write_tool, .{ .object = w }, &d_ctx) == .ask);
    try std.testing.expect(checkToolPermission(&registry.file_read_tool, .{ .object = w }, &d_ctx) == .allow);
}

test "T2.2 synthesizeAllowRule: conservative pattern extraction" {
    const alloc = std.testing.allocator;

    // Bash 双 token：`git push origin main` → `git push*`
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const two = parseInputForTest(a, "{\"command\":\"git push origin main\"}");
    if (synthesizeAllowRule(alloc, "Bash", two)) |r| {
        defer {
            alloc.free(r.tool_name);
            alloc.free(r.content_pattern.?);
        }
        try std.testing.expectEqualStrings("Bash", r.tool_name);
        try std.testing.expectEqualStrings("git push*", r.content_pattern.?);
        try std.testing.expect(r.behavior == .allow);
        try std.testing.expect(r.source == .local_settings);
    } else return error.NoRule;

    // 单 token：`make` → `make*`
    const one = parseInputForTest(a, "{\"command\":\"make\"}");
    if (synthesizeAllowRule(alloc, "Bash", one)) |r| {
        defer {
            alloc.free(r.tool_name);
            alloc.free(r.content_pattern.?);
        }
        try std.testing.expectEqualStrings("make*", r.content_pattern.?);
    } else return error.NoRule;

    // 破坏性命令（2026-12-15，C1）：精确匹配这一条，不带 `*`。
    const rm = parseInputForTest(a, "{\"command\":\"rm -rf /tmp/x\"}");
    if (synthesizeAllowRule(alloc, "Bash", rm)) |r| {
        defer {
            alloc.free(r.tool_name);
            alloc.free(r.content_pattern.?);
        }
        try std.testing.expectEqualStrings("rm -rf /tmp/x", r.content_pattern.?);
        // 这条规则命中原命令，不命中换了目标的同类命令。
        const rules = [_]PermissionRule{r};
        const again = parseInputForTest(a, "{\"command\":\"rm -rf /tmp/x\"}");
        const other = parseInputForTest(a, "{\"command\":\"rm -rf /tmp/y\"}");
        try std.testing.expect(allowRulesMatch(&rules, &registry.bash_tool, again));
        try std.testing.expect(!allowRulesMatch(&rules, &registry.bash_tool, other));
    } else return error.NoRule;
    const force_push = parseInputForTest(a, "{\"command\":\"git push --force origin main\"}");
    if (synthesizeAllowRule(alloc, "Bash", force_push)) |r| {
        defer {
            alloc.free(r.tool_name);
            alloc.free(r.content_pattern.?);
        }
        try std.testing.expectEqualStrings("git push --force origin main", r.content_pattern.?);
    } else return error.NoRule;

    // 链式命令不合成单条规则（2026-12-08 RCA：只取首段生成的规则无法匹配
    // 同类链式命令，导致重复弹窗和日志刷屏）。
    const chain = parseInputForTest(a, "{\"command\":\"git push && rm -rf /\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "Bash", chain) == null);
    const cd_chain = parseInputForTest(a, "{\"command\":\"cd /repo && g++ main.cpp\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "Bash", cd_chain) == null);

    // path：精确原值（无通配 = 只放行这个文件）
    const path_in = parseInputForTest(a, "{\"path\":\"/tmp/notes/a.txt\"}");
    if (synthesizeAllowRule(alloc, "FileWrite", path_in)) |r| {
        defer {
            alloc.free(r.tool_name);
            alloc.free(r.content_pattern.?);
        }
        try std.testing.expectEqualStrings("/tmp/notes/a.txt", r.content_pattern.?);
    } else return error.NoRule;

    // 复审：引号链与解释器首 token 不合成（过宽防线）
    const quoted = parseInputForTest(a, "{\"command\":\"sh -c 'git push && evil'\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "Bash", quoted) == null);
    const interp = parseInputForTest(a, "{\"command\":\"bash -c git push\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "Bash", interp) == null);

    // 无 command/path：不合成
    const bare = parseInputForTest(a, "{\"query\":\"hello\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "WebSearch", bare) == null);
    // 空串也不合成
    const empty_cmd = parseInputForTest(a, "{\"command\":\"\"}");
    try std.testing.expect(synthesizeAllowRule(alloc, "Bash", empty_cmd) == null);
}

/// 测试缝：字符串 → std.json.Value（leaky 进 arena；调用方用
/// ArenaAllocator 包 testing.allocator，deinit 时统一归还）。
fn parseInputForTest(arena_alloc: std.mem.Allocator, s: []const u8) std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena_alloc, s, .{}) catch unreachable;
}

test "parseModeName: full names, hyphen/slash variants, case-insensitive; junk rejected" {
    const pm = @import("../tools/registry.zig").PermissionMode;
    _ = pm;
    try std.testing.expect(parseModeName("plan") == .plan);
    try std.testing.expect(parseModeName("PLAN") == .plan);
    try std.testing.expect(parseModeName("default") == .default);
    try std.testing.expect(parseModeName("bypass") == .bypass);
    try std.testing.expect(parseModeName("accept_edits") == .accept_edits);
    try std.testing.expect(parseModeName("accept-edits") == .accept_edits);
    try std.testing.expect(parseModeName("dont-ask") == .dont_ask);
    try std.testing.expect(parseModeName("auto") == .auto);
    // 2026-11-21 事故形态:/model plan 的 "plan" 在这里是合法模式名,
    // 但 "plan mode"/"--help" 这类垃圾必须拒
    try std.testing.expect(parseModeName("plan mode") == null);
    try std.testing.expect(parseModeName("--help") == null);
    try std.testing.expect(parseModeName("") == null);
    try std.testing.expect(parseModeName("yolo") == null);
}

test "a write-enabled subagent dispatch asks the user in auto/default and is granted per dispatch (2026-12-14)" {
    var agent_tool = registry.bash_tool;
    agent_tool.name = "agent";
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(std.testing.allocator);
    try input.put(std.testing.allocator, "write", .{ .bool = true });
    const ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .default };
    const d = checkToolPermission(&agent_tool, .{ .object = input }, &ctx);
    try std.testing.expect(d == .ask);
    try std.testing.expect(std.mem.indexOf(u8, d.ask.message, "WRITE access") != null);
    try std.testing.expect(d.ask.must_ask_user); // auto 的权限门不把它交给分类器
    // auto 同样问；accept_edits / bypass 本来就放行文件编辑，不问。
    const auto_ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .auto };
    try std.testing.expect(checkToolPermission(&agent_tool, .{ .object = input }, &auto_ctx) == .ask);
    const edits_ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .accept_edits };
    try std.testing.expect(checkToolPermission(&agent_tool, .{ .object = input }, &edits_ctx) == .allow);
    // 只读派发（没有 write）不走这条规则。
    var ro: std.json.ObjectMap = .empty;
    defer ro.deinit(std.testing.allocator);
    try ro.put(std.testing.allocator, "write", .{ .bool = false });
    const ro_ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .accept_edits };
    try std.testing.expect(checkToolPermission(&agent_tool, .{ .object = ro }, &ro_ctx) == .allow);
}

test "headless auto: no classifier available means deny, not allow (2026-12-14)" {
    const ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .auto }; // 没有 provider / allocator
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(std.testing.allocator);
    try input.put(std.testing.allocator, "path", .{ .string = "notes.txt" });
    const d = classifyHeadless(&registry.file_write_tool, .{ .object = input }, &ctx);
    try std.testing.expect(d == .deny);
    try std.testing.expect(std.mem.indexOf(u8, d.deny.message, "non-interactive") != null);
}

test "a granted write dispatch lets the subagent edit files only — not every non-read-only tool (2026-12-14)" {
    var other = registry.file_write_tool;
    other.name = "mcp__tapd__send_message"; // 非只读、非破坏性、不叫 Bash：MCP 工具的形态
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(std.testing.allocator);
    try input.put(std.testing.allocator, "path", .{ .string = "notes.txt" });
    // 主会话自己选的 accept_edits：照旧放行。
    const plain = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .accept_edits };
    try std.testing.expect(checkToolPermission(&other, .{ .object = input }, &plain) == .allow);
    // 用户只批准了"让子代理改文件"（edits_only）：MCP 工具落到 ask（无头 = 拒）……
    const granted = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .accept_edits, .edits_only = true };
    try std.testing.expect(checkToolPermission(&other, .{ .object = input }, &granted) == .ask);
    // ……文件写 / 编辑放行。
    try std.testing.expect(checkToolPermission(&registry.file_write_tool, .{ .object = input }, &granted) == .allow);
    try std.testing.expect(checkToolPermission(&registry.file_edit_tool, .{ .object = input }, &granted) == .allow);
}

test "ziv's own settings files and relative .git paths are protected: writing them asks (2026-12-14)" {
    const ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .accept_edits };
    for ([_][]const u8{ ".ziv/settings.local.json", ".ziv/settings.json", "/home/u/proj/.ziv/settings.json", ".git/hooks/pre-commit", ".claude/settings.json" }) |path| {
        var input: std.json.ObjectMap = .empty;
        defer input.deinit(std.testing.allocator);
        try input.put(std.testing.allocator, "path", .{ .string = path });
        try input.put(std.testing.allocator, "content", .{ .string = "x" });
        const d = checkToolPermission(&registry.file_write_tool, .{ .object = input }, &ctx);
        if (d != .ask) {
            std.debug.print("not protected: {s} -> {s}\n", .{ path, @tagName(d) });
            return error.TestUnexpectedResult;
        }
    }
    // 普通文件照常放行。
    var ok_input: std.json.ObjectMap = .empty;
    defer ok_input.deinit(std.testing.allocator);
    try ok_input.put(std.testing.allocator, "path", .{ .string = "src/main.zig" });
    try ok_input.put(std.testing.allocator, "content", .{ .string = "x" });
    try std.testing.expect(checkToolPermission(&registry.file_write_tool, .{ .object = ok_input }, &ctx) == .allow);
}

test "the user's own ask rules must be answered by the user (auto mode does not hand them to the classifier) (2026-12-14)" {
    const rules = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .ask, .tool_name = "Bash", .content_pattern = "git push*" }};
    const ctx = PermissionContext{ .allow_rules = &.{}, .deny_rules = &.{}, .ask_rules = &rules, .mode = .auto };
    var input: std.json.ObjectMap = .empty;
    defer input.deinit(std.testing.allocator);
    try input.put(std.testing.allocator, "command", .{ .string = "git push origin main" });
    const d = checkToolPermission(&registry.bash_tool, .{ .object = input }, &ctx);
    try std.testing.expect(d == .ask);
    try std.testing.expect(d.ask.must_ask_user);
}

test "read-only dispatch: non-reads ask unless the user's allow rule covers them (2026-12-15)" {
    const rules = [_]registry.PermissionRule{.{ .source = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "npm test*" }};
    const check = struct {
        fn f(rules_: []const registry.PermissionRule, cmd: []const u8) PermissionDecision {
            const ctx = PermissionContext{ .allow_rules = rules_, .deny_rules = &.{}, .ask_rules = &.{}, .mode = .default, .read_only = true };
            var m: std.json.ObjectMap = .empty;
            defer m.deinit(std.testing.allocator);
            m.put(std.testing.allocator, "command", .{ .string = cmd }) catch unreachable;
            return checkToolPermission(&registry.bash_tool, .{ .object = m }, &ctx);
        }
    }.f;
    // 只读命令：照常放行。
    try std.testing.expect(check(&.{}, "ls") == .allow);
    // 非只读、没有规则覆盖：ask（无头 = 拒绝）。
    try std.testing.expect(check(&.{}, "npm test") == .ask);
    try std.testing.expect(check(&.{}, "npm run build && rm -rf out") == .ask);
    // 用户的 allow 规则显式授权：放行（档位不继承，授权继承）。
    try std.testing.expect(check(&rules, "npm test") == .allow);
    // 规则没覆盖到的命令照旧 ask。
    try std.testing.expect(check(&rules, "npm run build") == .ask);
}

test "Bash read-only: find -exec / -delete and env <command> are not reads (2026-12-14)" {
    const check = struct {
        fn f(cmd: []const u8) bool {
            var m: std.json.ObjectMap = .empty;
            defer m.deinit(std.testing.allocator);
            m.put(std.testing.allocator, "command", .{ .string = cmd }) catch unreachable;
            return registry.bash_tool.isReadOnly(.{ .object = m });
        }
    }.f;
    try std.testing.expect(check("find . -name '*.zig'"));
    // 裸 `env` 2026-12-20 起不再只读（免确认 dump 环境含密钥）。
    try std.testing.expect(!check("env"));
    try std.testing.expect(!check("find . -name x -exec rm {} +"));
    try std.testing.expect(!check("find . -delete"));
    try std.testing.expect(!check("find . -fls out.txt"));
    try std.testing.expect(!check("env rm -rf src"));
}

/// auto 模式下破坏性命令的两步口径（2026-12-15，用户裁定）：**第一次直接
/// 拒**（不给分类器、不弹窗）；模型把**同一条命令原样**再发一次 → 弹确认，
/// 用户点头才执行；点头过的这一条在本会话内不再问。换了个写法（多一个参数、
/// 改一个路径）算新的第一次。`/clear` 归零。无头路径不走这里（没有人可问，
/// 恒拒——见 classifyHeadless）。
pub const DestructiveGate = struct {
    last_denied: ?[]const u8 = null,
    approved: std.ArrayList([]const u8) = .empty,
    const MAX_APPROVED: usize = 64;

    pub const Verdict = enum { deny_first_time, ask_user, approved };

    pub fn verdict(self: *const @This(), key: []const u8) Verdict {
        for (self.approved.items) |k| {
            if (std.mem.eql(u8, k, key)) return .approved;
        }
        if (self.last_denied) |k| {
            if (std.mem.eql(u8, k, key)) return .ask_user;
        }
        return .deny_first_time;
    }

    pub fn noteDenied(self: *@This(), alloc: std.mem.Allocator, key: []const u8) void {
        const copy = alloc.dupe(u8, key) catch return;
        if (self.last_denied) |old| alloc.free(old);
        self.last_denied = copy;
    }

    pub fn noteApproved(self: *@This(), alloc: std.mem.Allocator, key: []const u8) void {
        if (self.verdict(key) == .approved) return;
        if (self.approved.items.len >= MAX_APPROVED) return; // 封顶：后面的仍走两步
        const copy = alloc.dupe(u8, key) catch return;
        self.approved.append(alloc, copy) catch {
            alloc.free(copy);
        };
    }

    pub fn reset(self: *@This(), alloc: std.mem.Allocator) void {
        if (self.last_denied) |old| alloc.free(old);
        self.last_denied = null;
        for (self.approved.items) |k| alloc.free(k);
        self.approved.clearRetainingCapacity();
    }
};

test "DestructiveGate: deny first, ask on an exact repeat, remember approvals (2026-12-15)" {
    const alloc = std.testing.allocator;
    var g = DestructiveGate{};
    defer {
        g.reset(alloc);
        g.approved.deinit(alloc);
    }
    try std.testing.expectEqual(DestructiveGate.Verdict.deny_first_time, g.verdict("rm -rf build"));
    g.noteDenied(alloc, "rm -rf build");
    // 原样重发 → 问用户；换了个写法 → 又是第一次。
    try std.testing.expectEqual(DestructiveGate.Verdict.ask_user, g.verdict("rm -rf build"));
    try std.testing.expectEqual(DestructiveGate.Verdict.deny_first_time, g.verdict("rm -rf build/"));
    // 用户点头过 → 之后不再问。
    g.noteApproved(alloc, "rm -rf build");
    try std.testing.expectEqual(DestructiveGate.Verdict.approved, g.verdict("rm -rf build"));
    // 另一条被拒之后，「上一条被拒的」换成它。
    g.noteDenied(alloc, "git push --force");
    try std.testing.expectEqual(DestructiveGate.Verdict.deny_first_time, g.verdict("rm -rf build/"));
    try std.testing.expectEqual(DestructiveGate.Verdict.ask_user, g.verdict("git push --force"));
    g.reset(alloc);
    try std.testing.expectEqual(DestructiveGate.Verdict.deny_first_time, g.verdict("git push --force"));
    try std.testing.expectEqual(DestructiveGate.Verdict.deny_first_time, g.verdict("rm -rf build"));
}
