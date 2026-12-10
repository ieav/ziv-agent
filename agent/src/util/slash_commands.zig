//! Canonical slash-command catalog — single source of truth consumed by
//! the line editor's syntax coloring, the completion popup, the
//! unknown-command hint, and /help's rendered listing. The dispatch chain
//! (commands/dispatch.zig) stays the semantics layer: adding a command
//! means ONE dispatch arm + ONE row here, and every display surface
//! follows. (2026-11-13: replaced the bare-name array that had drifted —
//! /style /bg /last /trace /tasks /plan /resume were missing, so they
//! colored as "unknown" in the editor and never got did-you-mean hits.)

const std = @import("std");

pub const Group = enum {
    meta,
    model_config,
    conversation,
    task_bg,
    memory,
    mcp_skill,

    pub fn label(self: Group) []const u8 {
        return switch (self) {
            .meta => "General",
            .model_config => "Model & Config",
            .conversation => "Conversation",
            .task_bg => "Tasks & Background",
            .memory => "Memory & Self-improvement",
            .mcp_skill => "MCP & Skills",
        };
    }
};

/// 回合中（TURN）排队的命令何时执行（2026-12-09 一期）。此前一刀切
/// 「命令一律等回合结束」：20 轮的回合里敲 /config 要等 20 轮。
///   instant  只读显示且只碰内存/文件（不读数据库、不开菜单）——工具还在
///            跑的时候就即时执行（工具阶段的按键循环在主线程，工具在
///            工作线程，两者不共享状态）；
///   display  只读显示但读数据库或开菜单（/knowledge /bg /memory list…）
///            ——轮间安全点执行；
///   settings 改设置——轮间安全点执行（此时没有流在飞、history 一致、
///            没有工具在跑；provider 每轮现取，换模型下一轮生效）；
///   wait     动会话（改写 history / 结束会话 / 执行工具 / 起进程）
///            或未知命令——仍等回合结束。
/// 「轮间安全点」= 工具批次收尾后、下一次 LLM 请求前（repl.zig 的
/// P4 注入点之前）。模型在一次长生成里时没有安全点，display/settings
/// 同样要等这次生成结束。
pub const Midturn = enum {
    instant,
    display,
    settings,
    wait,

    /// 排队回显用的一句话。
    pub fn queueNote(self: Midturn) []const u8 {
        return switch (self) {
            .instant => "↳ 命令排队 · 立即执行",
            .display => "↳ 命令排队 · 下一轮间隙执行",
            .settings => "↳ 命令排队 · 下一轮间隙生效",
            .wait => "↳ 命令排队 · 回合结束后执行",
        };
    }
};

/// One catalog row. `args` doubles as the popup's argument hint and the
/// /help usage column ("<name>", "[N]"); empty = no-arg command.
pub const CommandSpec = struct {
    name: []const u8,
    aliases: []const []const u8 = &.{},
    args: []const u8 = "",
    desc: []const u8,
    group: Group,
    /// 回合中排队时的执行时机；默认 wait（新命令不声明就不冒险）。
    midturn: Midturn = .wait,
    /// 子命令白名单（2026-12-10 二期）：非空时 `midturn` 只对首个参数落在
    /// 表里的写法生效（"" = 不带参数），其余写法一律 wait——给 /memory
    /// 这种「list / search 只读，pin / forget 改库」的命令用。
    midturn_subs: ?[]const []const u8 = null,
};

/// 一条以 `/` 开头的输入在回合中属于哪一类。取首个词查目录；不在
/// 目录里（技能名、拼错、带换行的粘贴）一律 wait。
pub fn midturnClass(input: []const u8) Midturn {
    if (input.len < 2 or input[0] != '/') return .wait;
    if (std.mem.indexOfScalar(u8, input, '\n') != null) return .wait;
    const rest = input[1..];
    const tok = rest[0 .. std.mem.indexOfAny(u8, rest, " \t") orelse rest.len];
    const idx = indexOfCommand(tok) orelse return .wait;
    const row = table[idx];
    if (row.midturn_subs) |subs| {
        const after = std.mem.trim(u8, rest[tok.len..], " \t");
        const sub = after[0 .. std.mem.indexOfAny(u8, after, " \t") orelse after.len];
        var listed = false;
        for (subs) |s| {
            if (std.ascii.eqlIgnoreCase(s, sub)) {
                listed = true;
                break;
            }
        }
        if (!listed) return .wait;
    }
    return row.midturn;
}

pub const table = [_]CommandSpec{
    // ── General ──
    .{ .name = "help", .aliases = &.{"h"}, .desc = "Show this help", .group = .meta, .midturn = .instant },
    .{ .name = "quit", .aliases = &.{ "q", "exit" }, .desc = "Exit ziv", .group = .meta },
    .{ .name = "version", .desc = "Show version", .group = .meta, .midturn = .instant },
    .{ .name = "stats", .desc = "Session statistics and token usage", .group = .meta, .midturn = .instant },
    .{ .name = "tools", .desc = "List registered tools (built-in + dynamic)", .group = .meta, .midturn = .instant },
    .{ .name = "run", .args = "<ToolName> <json>", .desc = "Execute a tool directly (same permission gate + hooks)", .group = .meta },
    .{ .name = "terminal-setup", .desc = "Shift+Enter setup guide for this terminal", .group = .meta, .midturn = .instant },
    // ── Model & Config ──
    .{ .name = "model", .aliases = &.{"models"}, .args = "[name]", .desc = "Model picker (arrows+Enter); /model <name> switches", .group = .model_config, .midturn = .settings },
    .{ .name = "mode", .args = "[name]", .desc = "Permission mode picker (arrows+Enter); /mode <name> switches", .group = .model_config, .midturn = .settings },
    .{ .name = "config", .desc = "Interactive configuration menu", .group = .model_config, .midturn = .settings },
    .{ .name = "style", .args = "[name]", .desc = "Output style picker (arrows+Enter); /style <name>, also Ctrl+T", .group = .model_config, .midturn = .settings },
    .{ .name = "effort", .args = "[auto|max|high|low]", .desc = "Reasoning effort picker (arrows+Enter); /effort <level> sets", .group = .model_config, .midturn = .settings },
    // ── Conversation ──
    .{ .name = "compact", .args = "[focus|phi]", .desc = "Summarize older history (LLM); phi = truncate, no LLM", .group = .conversation },
    .{ .name = "clear", .aliases = &.{ "reset", "new" }, .desc = "Clear conversation, start fresh", .group = .conversation },
    .{ .name = "resume", .args = "[id]", .desc = "Resume a past session (picker when no id)", .group = .conversation },
    .{ .name = "context", .desc = "Context/token usage + live health checks", .group = .conversation, .midturn = .instant },
    .{ .name = "trace", .desc = "Last turn's per-step timing (.ziv/traces)", .group = .conversation, .midturn = .instant },
    .{ .name = "undo", .desc = "Undo last exchange", .group = .conversation },
    .{ .name = "history", .desc = "Show operation history", .group = .conversation, .midturn = .instant },
    .{ .name = "rewind", .desc = "Rewind files AND conversation to a checkpoint", .group = .conversation },
    .{ .name = "plan", .args = "[goal|off]", .desc = "Plan file anchored into the system prompt", .group = .conversation },
    // ── Tasks & Background ──
    .{ .name = "tasks", .desc = "Show the task list and progress", .group = .task_bg, .midturn = .instant },
    .{ .name = "bg", .desc = "Background tasks panel (status/output/stop)", .group = .task_bg, .midturn = .display },
    .{ .name = "last", .args = "[N]", .desc = "Show a recent tool's full output (N=1 newest)", .group = .task_bg, .midturn = .instant },
    // ── Memory & Self-improvement ──
    // 子命令（list / search / show / pin / unpin / forget / user / project）。
    // 补全弹窗里回车 = 采纳补全再提交，带 args 的命令采纳后是 "/memory "
    // （多一个空格）——dispatch 两种写法都认。
    .{ .name = "memory", .args = "[list|search|pin|forget|…]", .desc = "Browse / pin / forget / move memories (pick one when no id)", .group = .memory, .midturn = .display, .midturn_subs = &.{ "", "list", "search", "show" } },
    .{ .name = "research", .args = "<topic>", .desc = "Web research with phi-curated solutions", .group = .memory },
    .{ .name = "diagnose", .args = "<concern>", .desc = "Self-diagnose a weak answer vs your concern", .group = .memory },
    .{ .name = "knowledge", .desc = "Knowledge graph stats (semantic tier)", .group = .memory, .midturn = .display },
    // ── MCP & Skills ──
    .{ .name = "skills", .desc = "List available skills (/<name> to invoke)", .group = .mcp_skill, .midturn = .instant },
    .{ .name = "skill", .args = "[new|show|remove|reload]", .desc = "Manage skills (menu when no subcommand; pick a skill by name)", .group = .mcp_skill },
    .{ .name = "mcp", .args = "list|install|add|...", .desc = "MCP 服务器：list · connect · disconnect · install · add（不带名时从列表里选）", .group = .mcp_skill, .midturn = .display, .midturn_subs = &.{ "", "list" } },
    .{ .name = "agents", .args = "init|sync|reload", .desc = "Project rules (ziv.md): status and management", .group = .mcp_skill, .midturn = .display, .midturn_subs = &.{""} },
};

/// Table index of the command whose name or alias equals `query`
/// (case-insensitive), or null. The REPL's exit trio is accepted in any
/// case; matching is uniform here so /QUIT highlights like /quit.
pub fn indexOfCommand(query: []const u8) ?usize {
    if (query.len == 0) return null;
    for (table, 0..) |c, i| {
        if (std.ascii.eqlIgnoreCase(c.name, query)) return i;
        for (c.aliases) |a| {
            if (std.ascii.eqlIgnoreCase(a, query)) return i;
        }
    }
    return null;
}

/// True when `tok` (a full first token like "/run") is a known command.
/// Partial words ("/mod") are not commands — they color dim until complete.
pub fn isKnownCommand(tok: []const u8) bool {
    if (tok.len < 2 or tok[0] != '/') return false;
    return indexOfCommand(tok[1..]) != null;
}

/// A ranked catalog hit for the completion popup / did-you-mean.
/// `via_alias` is set when the query matched an alias rather than the
/// name (display "(alias)" like Claude Code does).
pub const Match = struct {
    idx: usize,
    via_alias: ?[]const u8 = null,
};

/// Match quality, lower = better. Claude Code's priority skeleton:
/// exact name > exact alias > name prefix (shorter first) > alias prefix
/// > description substring.
const Rank = enum(u8) {
    exact_name = 0,
    exact_alias = 1,
    name_prefix = 2,
    alias_prefix = 3,
    desc_substring = 4,
};

const Ranked = struct {
    match: Match,
    rank: Rank,
    /// Secondary key within name/alias prefix ranks: shorter target first
    /// (closer to exact).
    key: usize,
};

const RankInfo = struct {
    rank: Rank,
    key: usize,
    via_alias: ?[]const u8 = null,
};

fn rankQuery(c: CommandSpec, q: []const u8) ?RankInfo {
    if (std.ascii.eqlIgnoreCase(c.name, q)) return .{ .rank = .exact_name, .key = 0 };
    for (c.aliases) |a| {
        if (std.ascii.eqlIgnoreCase(a, q)) return .{ .rank = .exact_alias, .key = 0, .via_alias = a };
    }
    if (std.ascii.startsWithIgnoreCase(c.name, q)) return .{ .rank = .name_prefix, .key = c.name.len };
    for (c.aliases) |a| {
        if (std.ascii.startsWithIgnoreCase(a, q)) return .{ .rank = .alias_prefix, .key = a.len, .via_alias = a };
    }
    // Single letters hitting descriptions would drown the list in noise —
    // require at least 2 chars for the description tier.
    if (q.len >= 2 and ciContains(c.desc, q)) return .{ .rank = .desc_substring, .key = 0 };
    return null;
}

/// Case-insensitive substring (std.ascii has no indexOfIgnoreCase in
/// 0.17; same naive scan as lineinput's ciContains).
fn ciContains(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(hay[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return true;
    }
    return false;
}

/// Filter the catalog for `query` (WITHOUT the leading '/'; empty = the
/// whole catalog in table order) and rank Claude-Code-style. Caller owns
/// the returned slice. Stable within equal rank+key (table order).
pub fn filterRanked(allocator: std.mem.Allocator, query: []const u8) ![]Match {
    var ranked: std.ArrayList(Ranked) = .empty;
    errdefer ranked.deinit(allocator);
    for (table, 0..) |c, i| {
        // Empty query (bare "/"): the whole catalog, UNIFORM rank+key so
        // the stable sort degenerates to table order (grouped listing).
        const r: Ranked = if (query.len == 0)
            .{ .match = .{ .idx = i }, .rank = .name_prefix, .key = 0 }
        else if (rankQuery(c, query)) |r0|
            .{ .match = .{ .idx = i, .via_alias = r0.via_alias }, .rank = r0.rank, .key = r0.key }
        else
            continue;
        try ranked.append(allocator, r);
    }
    const slice = try ranked.toOwnedSlice(allocator);
    // Insertion sort: stable, and n ≤ 30 makes the O(n²) irrelevant.
    std.sort.insertion(Ranked, slice, {}, struct {
        fn before(_: void, a: Ranked, b: Ranked) bool {
            if (a.rank != b.rank) return @backingInt(a.rank) < @backingInt(b.rank);
            return a.key < b.key;
        }
    }.before);
    const out = try allocator.alloc(Match, slice.len);
    for (slice, 0..) |r, i| out[i] = r.match;
    allocator.free(slice);
    return out;
}

test "ranking: /mo keeps /mode first — a description must not resurrect a dropped prefix match" {
    // 2026-12-10 S24 回归：/mcp 的说明里写了 "remove"，含子串 "mo"。选择保持
    // 规则是「上次选中的命令还在列表里就继续选它」——敲 /m 时最短的名字 /mcp
    // 被选中，再敲 o 本该因 /mcp 落选而回到 /mode；说明文字里的 "mo" 让它
    // 以「描述命中」的身份留在列表里并继续被选中。说明措辞不许引入别的命令
    // 名前缀的子串。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const out = try filterRanked(arena.allocator(), "mo");
    defer arena.allocator().free(out);
    try std.testing.expect(out.len > 0);
    try std.testing.expectEqualStrings("mode", table[out[0].idx].name);
    for (out) |m| try std.testing.expect(!std.mem.eql(u8, table[m.idx].name, "mcp"));
}

/// Suggest known commands for the unknown-command hint (dispatch).
/// `input` is the raw submitted line ("/pla"). Returns STATIC name/alias
/// slices (no leading '/', nothing to free beyond the outer slice).
pub fn suggestMatching(allocator: std.mem.Allocator, input: []const u8) ![]const []const u8 {
    const q = if (input.len > 0 and input[0] == '/') input[1..] else input;
    const hits = try filterRanked(allocator, q);
    defer allocator.free(hits);
    var out: std.ArrayList([]const u8) = .empty;
    errdefer out.deinit(allocator);
    for (hits) |h| {
        const c = table[h.idx];
        try out.append(allocator, if (h.via_alias) |a| a else c.name);
    }
    return out.toOwnedSlice(allocator);
}

test "isKnownCommand matches full commands and aliases" {
    try std.testing.expect(isKnownCommand("/run"));
    try std.testing.expect(isKnownCommand("/q"));
    try std.testing.expect(isKnownCommand("/models")); // alias of /model
    try std.testing.expect(isKnownCommand("/bg")); // 2026-11-13 gap fix
    try std.testing.expect(isKnownCommand("/style"));
    try std.testing.expect(isKnownCommand("/effort")); // 2026-12-06 推理强度
    try std.testing.expect(isKnownCommand("/plan"));
    try std.testing.expect(isKnownCommand("/resume"));
    try std.testing.expect(!isKnownCommand("/mod"));
    try std.testing.expect(!isKnownCommand("run"));
    try std.testing.expect(!isKnownCommand(""));
    try std.testing.expect(!isKnownCommand("/"));
}

test "midturnClass: display/settings run at the next round gap, the rest wait" {
    try std.testing.expect(midturnClass("/config") == .settings);
    try std.testing.expect(midturnClass("/mode plan") == .settings);
    try std.testing.expect(midturnClass("/MODEL glm-4.6") == .settings); // alias, case-insensitive
    try std.testing.expect(midturnClass("/last") == .instant); // 只碰内存/文件：工具运行中也即时执行
    try std.testing.expect(midturnClass("/last 2") == .instant);
    try std.testing.expect(midturnClass("/stats") == .instant);
    try std.testing.expect(midturnClass("/context") == .instant);
    // 读数据库 / 开菜单的只读命令：只到轮间。
    try std.testing.expect(midturnClass("/knowledge") == .display);
    try std.testing.expect(midturnClass("/bg") == .display);
    try std.testing.expect(midturnClass("/memory") == .display);
    try std.testing.expect(midturnClass("/memory list 5") == .display);
    try std.testing.expect(midturnClass("/memory SEARCH token") == .display); // 子命令大小写不敏感
    // 子命令白名单之外一律等：改库的、起进程的、重写规则块的。
    try std.testing.expect(midturnClass("/memory forget 12") == .wait);
    try std.testing.expect(midturnClass("/memory pin 3") == .wait);
    try std.testing.expect(midturnClass("/mcp") == .display);
    try std.testing.expect(midturnClass("/mcp list") == .display);
    try std.testing.expect(midturnClass("/mcp connect fs") == .wait);
    try std.testing.expect(midturnClass("/mcp install filesystem") == .wait);
    try std.testing.expect(midturnClass("/agents") == .display);
    try std.testing.expect(midturnClass("/agents sync") == .wait);
    // 动会话的、执行工具的、未知的、技能名、多行粘贴：一律等回合结束。
    try std.testing.expect(midturnClass("/clear") == .wait);
    try std.testing.expect(midturnClass("/compact") == .wait);
    try std.testing.expect(midturnClass("/run Bash {}") == .wait);
    try std.testing.expect(midturnClass("/nope") == .wait);
    try std.testing.expect(midturnClass("/myskill do it") == .wait);
    try std.testing.expect(midturnClass("/stats\nmore") == .wait);
    try std.testing.expect(midturnClass("plain message") == .wait);
    // /quit 的任何写法都不能被轮间吃掉。
    try std.testing.expect(midturnClass("/q") == .wait);
}

test "table integrity: unique names, aliases collide with nothing, every row has a desc" {
    for (table, 0..) |c, i| {
        try std.testing.expect(c.desc.len > 0);
        // name uniqueness
        for (table[i + 1 ..]) |d| {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(c.name, d.name));
        }
        // an alias must not collide with ANY name or other alias —
        // indexOfCommand would become ambiguous
        for (c.aliases) |a| {
            try std.testing.expect(!std.ascii.eqlIgnoreCase(a, c.name));
            for (table, 0..) |d, j| {
                if (i == j) continue;
                try std.testing.expect(!std.ascii.eqlIgnoreCase(a, d.name));
                for (d.aliases) |b| {
                    try std.testing.expect(!std.ascii.eqlIgnoreCase(a, b));
                }
            }
        }
    }
}

test "filterRanked: exact beats prefix, empty query lists the catalog" {
    const all = try filterRanked(std.testing.allocator, "");
    defer std.testing.allocator.free(all);
    try std.testing.expectEqual(table.len, all.len);

    // "mode" exact-matches /mode; /model is only a prefix match and ranks below
    const hits = try filterRanked(std.testing.allocator, "mode");
    defer std.testing.allocator.free(hits);
    try std.testing.expect(hits.len >= 2);
    try std.testing.expectEqualStrings("mode", table[hits[0].idx].name);
    try std.testing.expectEqualStrings("model", table[hits[1].idx].name);

    // alias prefix: "mo" should surface /model via name prefix; "res" finds
    // /resume (name) and /reset via alias
    const res = try filterRanked(std.testing.allocator, "res");
    defer std.testing.allocator.free(res);
    var saw_resume = false;
    var saw_clear_via_reset = false;
    for (res) |h| {
        if (std.mem.eql(u8, table[h.idx].name, "resume") and h.via_alias == null) saw_resume = true;
        if (std.mem.eql(u8, table[h.idx].name, "clear") and h.via_alias != null and std.mem.eql(u8, h.via_alias.?, "reset")) saw_clear_via_reset = true;
    }
    try std.testing.expect(saw_resume);
    try std.testing.expect(saw_clear_via_reset);
}

test "suggestMatching finds prefixes (display names, no slash)" {
    const hits = try suggestMatching(std.testing.allocator, "/m");
    defer std.testing.allocator.free(hits);
    try std.testing.expect(hits.len >= 3); // mode model memory mcp...
    const pla = try suggestMatching(std.testing.allocator, "/pla");
    defer std.testing.allocator.free(pla);
    try std.testing.expectEqual(@as(usize, 1), pla.len); // the drift bug: /plan was invisible
    try std.testing.expectEqualStrings("plan", pla[0]);
}
