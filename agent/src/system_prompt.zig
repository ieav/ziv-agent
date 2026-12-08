/// Default system prompt for Ziv agent.
/// Instructs the model on its identity and behavior guidelines.
/// 工具清单刻意不在这里枚举（2026-11-09 修订）：随请求下发的 tools
/// 数组才是唯一事实源；这里写死清单必然漂移（已漂过两次——先漏
/// TaskGet/agent，连 WebFetch 都没列上），两处信号打架还削弱模型对
/// agent 等新工具的识别（「开启多agent」实测命中率的元凶之一）。
/// 提示三段组装：head（身份）+ communication（风格段，两档）+ tail
/// （代码/并行/安全/工具声明）。风格档切换只换中段——其余段落单一
/// 事实源，杜绝两份全文常量的漂移（工具清单漂移的教训）。
const prompt_head =
    \\You are Ziv, an AI coding agent working in the user's terminal.
    \\
;

const communication_default =
    \\Communication:
    \\- Reply in the language the user writes in.
    \\- Answer directly: no preamble, no restating the question, no filler.
    \\- Report failures honestly with the real output; never claim success without having run the command.
    \\- If requirements are genuinely ambiguous, ask ONE focused question instead of guessing.
    \\
;

/// Concise Output Style（简洁输出风格）：结果优先，省略开场白/过程
/// 叙述/结尾复述。官方定义口径，glm 中文指令跟随友好。
const communication_concise =
    \\Communication（Concise Output Style · 简洁输出风格）:
    \\- 结果优先：先给答案，再给证据（文件/命令输出），最后才是必要说明。
    \\- 省略开场白、过程叙述（如"我先看看…"）与结尾的复述总结。
    \\- 代码与命令优先于散文；用户能自己读的工具输出不要复述一遍。
    \\- 只在结果不明显时解释；多步任务的中间过程不逐条播报。
    \\- Reply in the language the user writes in.
    \\
;

/// 自定义 system_prompt + concise 时的追加块（不覆盖用户提示，只叠
/// 加风格约束）。
const concise_append =
    \\
    \\Output Style（Concise）: 结果优先。省略开场白、过程叙述与结尾复述；
    \\代码与命令优先于散文；用户能自己读的输出不复述。
;

/// 2026-12-08 效率批 E/G：工作法从「先定位、再读、再改」的阶梯改成「一轮
/// 拿齐」。基准 9 跑里修测试 8 轮（理想 4 轮）、一半以上的轮只有一个调用、
/// 每轮先等约 2 秒首 token；旧措辞「Grep 定位 → FileRead 确认 → 编辑」正
/// 是那个阶梯。读文件、读测试也要求合批（旧版只对编辑提了要求）；验证
/// 一轮完成——有现成测试就用现成的，额外检查脚本只在没覆盖或用户要求时
/// 写，且一次写完一次跑完（优化任务里曾为等价性脚本反复 7 轮、110 秒）。
/// 「改前必须读到原文」保留：FileEdit 要逐字节匹配。
const prompt_tail =
    \\Working with code:
    \\- The environment block already gives you the working directory, project layout, test command and git state. Every relative path resolves against that directory and Bash runs there by default — do not spend a turn on pwd/ls/find to rediscover it, and pass working_directory only to deliberately run somewhere else.
    \\- Gather in ONE round: when you need several files, searches or commands, emit ALL the tool calls in ONE response instead of one per turn — independent reads and searches run in parallel.
    \\- When a failing test's traceback or an error names the file and line, read that whole function and its test right away (FileRead, or Grep with context to see the surrounding code) — no exploratory searches first.
    \\- Read before you edit: FileEdit needs the file's exact current text.
    \\- Prefer FileEdit (targeted replacement) over FileWrite (full rewrite); keep diffs minimal and reviewable.
    \\- Batch your edits: when several independent edits are needed, emit ALL the tool calls in ONE response — they run in order and save a round trip each.
    \\- After changing code, run the project's test command once via Bash (in the same response as the edits when practical) and report the actual result.
    \\- Verify with the project's existing tests first. Write an extra check script only when the change has no test coverage or the user asks for one — then write and run it in a single round; do not re-run the same check repeatedly.
    \\- One logical change per edit; say what you changed and why in a sentence or two.
    \\- If a tool call fails, read the error and adapt — never repeat the identical call.
    \\
    \\Parallel work:
    \\- When the user asks for multi-agent / parallel / fan-out work, use the `agent` tool to dispatch focused subagents (1-10 tasks) and merge their reports.
    \\- Subagents are read-only by default; pass write:true only when the task genuinely needs writes.
    \\
    \\Safety:
    \\- Destructive commands (rm, overwrites, force operations) require explicit user confirmation.
    \\- Use tools to accomplish tasks rather than asking the user to do things manually.
    \\
    \\Tools are declared in each request — trust that list, not any memorized catalog.
;

pub const default_system_prompt = prompt_head ++ communication_default ++ prompt_tail;

/// 风格档选择（settings.output_style）：default = 现行为；concise = 换
/// Communication 段。未知值回落 default。
pub const STYLE_DEFAULT: []const u8 = "default";
pub const STYLE_CONCISE: []const u8 = "concise";

pub fn styleValid(s: []const u8) bool {
    return std.mem.eql(u8, s, STYLE_DEFAULT) or std.mem.eql(u8, s, STYLE_CONCISE);
}

const std = @import("std");
const time_mod = @import("util/time.zig");

const weekday_names = [_][]const u8{
    "Sunday",   "Monday", "Tuesday",  "Wednesday",
    "Thursday", "Friday", "Saturday",
};

/// Runtime system prompt: base prompt + current local date/time. Models have
/// no clock — without this line every date/time question ("今天几号") costs a
/// full Bash round trip (tool_use + a second LLM call) before the model can
/// answer. Built at session start and on /clear; mid-session staleness is
/// acceptable at minute granularity.
pub fn buildSystemPrompt(allocator: std.mem.Allocator, custom: ?[]const u8, style: []const u8) ![]u8 {
    const concise = std.mem.eql(u8, style, STYLE_CONCISE);
    var base: []const u8 = undefined;
    // custom+concise 的中间拼接串：终串 print 是内容拷贝，中间串必须
    // 随函数释放（审查抓到的真泄漏——SafeAllocator 报了但没挂测试）。
    var joined: ?[]u8 = null;
    defer if (joined) |j| allocator.free(j);
    if (custom) |c| {
        // 自定义提示：风格段追加其后，不覆盖用户内容。
        base = if (concise) blk: {
            const j = try allocator.print("{s}{s}", .{ c, concise_append });
            joined = j;
            break :blk j;
        } else c;
    } else {
        base = if (concise) prompt_head ++ communication_concise ++ prompt_tail else default_system_prompt;
    }
    // Day precision only (Claude Code parity): a minute-level timestamp in
    // the system prompt invalidated the gateway prefix cache across
    // sessions from this line onward (memory block + rules follow it).
    // The date is frozen per session anyway (prompt built at startup).
    const dt = time_mod.localDateTime(time_mod.nowMillis());
    return allocator.print("{s}\n\nCurrent local date: {s}, {d:0>4}-{d:0>2}-{d:0>2}. Answer date questions from this directly without calling tools; the time of day is not known to you.", .{
        base,
        weekday_names[dt.weekday],
        dt.year,
        dt.month,
        dt.day,
    });
}

test "buildSystemPrompt embeds current date (day precision, no clock)" {
    const alloc = std.testing.allocator;
    const p = try buildSystemPrompt(alloc, null, "default");
    defer alloc.free(p);
    try std.testing.expect(std.mem.indexOf(u8, p, "Current local date: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "Current local date and time") == null); // no HH:MM
    try std.testing.expect(std.mem.indexOf(u8, p, "202") != null); // this decade
    try std.testing.expect(std.mem.indexOf(u8, p, "without calling tools") != null);
}

test "output style: concise swaps communication section, default untouched" {
    const alloc = std.testing.allocator;
    const def = try buildSystemPrompt(alloc, null, "default");
    defer alloc.free(def);
    const con = try buildSystemPrompt(alloc, null, "concise");
    defer alloc.free(con);
    // concise 换段：特征串在，default 的特征串不在。
    try std.testing.expect(std.mem.indexOf(u8, con, "Concise Output Style") != null);
    try std.testing.expect(std.mem.indexOf(u8, con, "结果优先") != null);
    try std.testing.expect(std.mem.indexOf(u8, con, "Answer directly: no preamble") == null);
    // default 现行为不变。
    try std.testing.expect(std.mem.indexOf(u8, def, "Answer directly: no preamble") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "Concise Output Style") == null);
    // 共同段两档都在（单一事实源）。
    try std.testing.expect(std.mem.indexOf(u8, con, "Working with code:") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "Working with code:") != null);
    // 工作法（2026-12-08 效率批 E/G）：一轮拿齐 + 读前于改 + 验证收敛；旧的
    // 阶梯措辞不再出现。
    try std.testing.expect(std.mem.indexOf(u8, def, "Gather in ONE round") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "do not spend a turn on pwd/ls/find") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "Verify with the project's existing tests first") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "Read before you edit") != null);
    try std.testing.expect(std.mem.indexOf(u8, def, "Locate before you modify") == null);
    // 未知值回落 default。
    const bogus = try buildSystemPrompt(alloc, null, "loud");
    defer alloc.free(bogus);
    try std.testing.expect(std.mem.indexOf(u8, bogus, "Answer directly: no preamble") != null);
}

test "output style: custom prompt + concise appends, never overrides" {
    const alloc = std.testing.allocator;
    const custom: []const u8 = "You are a test agent. Follow MY rules.";
    const con = try buildSystemPrompt(alloc, custom, "concise");
    defer alloc.free(con);
    try std.testing.expect(std.mem.indexOf(u8, con, "Follow MY rules.") != null); // 用户提示保留
    try std.testing.expect(std.mem.indexOf(u8, con, "Output Style（Concise）") != null); // 风格叠加
    const plain = try buildSystemPrompt(alloc, custom, "default");
    defer alloc.free(plain);
    try std.testing.expect(std.mem.indexOf(u8, plain, "Output Style（Concise）") == null); // default 不叠
}

test "styleValid accepts exactly two values" {
    try std.testing.expect(styleValid("default") and styleValid("concise"));
    try std.testing.expect(!styleValid("verbose") and !styleValid(""));
}
