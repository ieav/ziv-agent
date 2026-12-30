//! 结构护栏（2026-12-29，TODO P65）——三条源码级回归网，`zig build test` 内强制。
//!
//! ① 目录级 import 图（R1-R5）带**基线**（ratchet）：新违规即红；基线里的条目
//!    被修掉后必须同步删掉（否则红）——基线只减不增。没有护栏时 2026-11-06 的
//!    拆分验收（repl ≤ 2000 行）达成后 11 天回涨 39%，这次让回涨有代价。
//! ② 命令目录 ↔ dispatch 一致性：`util/slash_commands.zig` 的每条命令在
//!    `commands/dispatch.zig` 里都要有分发臂——有目录没臂 = 输入框高亮成已知
//!    命令却回 Unknown command（P49 登记的两处漂移之一）。
//!
//! ③ 巨石行数 ratchet（2026-12-30，P66）：memory_ops.zig / lineinput.zig 总行数只减不增。
//!
//! 三条都读 `src/` 源码（同 registry.zig 的字面量守卫），cwd 必须是 agent/
//! （`zig build test` 的约定）。找不到 src/ 直接红——护栏不许静默空转（main.zig
//! 的懒分析曾让整套单测空转半年，TODO P37）。
const std = @import("std");
const slash_cmds = @import("../util/slash_commands.zig");

// ───────────────────────── ① import 图 ─────────────────────────

/// "上层"目录：下层不得反向依赖它们。
const upper_dirs = [_][]const u8{
    "tools",  "turn",       "commands", "session", "hooks",    "mcp",
    "skills", "checkpoint", "agent",    "runtime", "research", "rules",
};

/// 底座目录：对上层 + llm 的依赖必须为 0（2026-12-29 实测就是 0，锁住）。
const lower_dirs = [_][]const u8{ "memory", "knowledge", "storage", "math", "task" };

const Edge = struct {
    from: []const u8, // 相对 src/ 的文件路径
    to: []const u8,
};

fn dirOf(rel: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, rel, '/')) |i| return rel[0..i];
    return "<root>";
}

fn inList(list: []const []const u8, s: []const u8) bool {
    for (list) |x| {
        if (std.mem.eql(u8, x, s)) return true;
    }
    return false;
}

// ── 基线（2026-12-29 实测；只减不增）──

/// R1：反向 import repl.zig 的文件。**2026-12-29 Phase A3 后归零**——13 个符号各归其位
/// （ModelSwitcher / effectiveContextCeiling → session，settings 基线 → config，
/// connectMcpServer → mcp，printHelp / printKnowledge → commands，trace 摘要 → runtime，
/// 两个 system 块维护函数 → turn，pushToPopup → skills）。新增即红，不要再加基线。
const baseline_r1 = [_]Edge{};

/// R2：util → 上层 / task。**2026-12-29 Phase A4 后归零**：env_context（要执行 Bash /
/// DirTree 工具）搬到 tools/，attachment（用 BoundedMPSC）搬到 task/——它们本来就不是
/// util。新增即红，不要再加基线。
const baseline_r2 = [_]Edge{};

/// R3：llm → 上层。effort.zig 用 registry 的工具名判定"写文件的那一轮"
///（llm/effort.zig:34-36 自己承认）；effort 挪到 turn/ 时解开。
const baseline_r3 = [_]Edge{
    .{ .from = "llm/effort.zig", .to = "tools/registry.zig" },
};

/// R4：底座 → 上层：现在就是 0 条。
const baseline_r4 = [_]Edge{};

/// R5：目录级环（无序对）。`<root>↔x` 多数是 x 里的文件 import 根目录的
/// config.zig / system_prompt.zig（叶子模块，允许）——环的另一半是 repl.zig。
const baseline_cycles = [_]Edge{
    .{ .from = "<root>", .to = "agent" },
    .{ .from = "<root>", .to = "commands" },
    .{ .from = "<root>", .to = "mcp" },
    .{ .from = "<root>", .to = "session" },
    .{ .from = "<root>", .to = "tests" },
    .{ .from = "<root>", .to = "turn" },
    .{ .from = "agent", .to = "rules" },
    .{ .from = "agent", .to = "tools" },
    .{ .from = "llm", .to = "tools" },
    .{ .from = "llm", .to = "util" },
    .{ .from = "session", .to = "tools" },
};

const Walker = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    files: std.ArrayList([]const u8) = .empty,

    fn walk(self: *Walker, dir: std.Io.Dir, prefix: []const u8, depth: u8) !void {
        if (depth > 6) return;
        var it = dir.iterate();
        while (it.next(self.io) catch null) |ent| {
            if (ent.name.len == 0 or ent.name[0] == '.') continue;
            const rel = try self.alloc.print("{s}{s}", .{ prefix, ent.name });
            switch (ent.kind) {
                .directory => {
                    var sub = dir.openDir(self.io, ent.name, .{ .iterate = true }) catch continue;
                    defer sub.close(self.io);
                    try self.walk(sub, try self.alloc.print("{s}/", .{rel}), depth + 1);
                },
                .file => if (std.mem.endsWith(u8, ent.name, ".zig")) {
                    try self.files.append(self.alloc, rel);
                },
                else => {},
            }
        }
    }
};

/// 行内 `//` 注释起点（`http://` 里的 `//` 前面是 `:`，不算）。
fn commentStart(line: []const u8) ?usize {
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, line, i, "//")) |at| {
        if (at == 0 or line[at - 1] != ':') return at;
        i = at + 2;
    }
    return null;
}

const import_needle = "@import(\"";

const ImportIter = struct {
    text: []const u8,
    pos: usize = 0,

    fn next(self: *ImportIter) ?[]const u8 {
        while (true) {
            const at = std.mem.indexOfPos(u8, self.text, self.pos, import_needle) orelse return null;
            const line_start = if (std.mem.lastIndexOfScalar(u8, self.text[0..at], '\n')) |ls| ls + 1 else 0;
            if (commentStart(self.text[line_start..at]) != null) {
                self.pos = std.mem.indexOfScalarPos(u8, self.text, at, '\n') orelse self.text.len;
                continue;
            }
            const start = at + import_needle.len;
            const end = std.mem.indexOfScalarPos(u8, self.text, start, '"') orelse {
                self.pos = start;
                continue;
            };
            self.pos = end + 1;
            return self.text[start..end];
        }
    }
};

const Report = struct {
    lines: std.ArrayList([]const u8) = .empty,
    alloc: std.mem.Allocator,

    fn add(self: *Report, comptime fmt: []const u8, args: anytype) void {
        const s = self.alloc.print(fmt, args) catch return;
        self.lines.append(self.alloc, s) catch {};
    }

    fn dump(self: *Report) void {
        for (self.lines.items) |l| std.debug.print("  {s}\n", .{l});
    }
};

fn edgeIn(list: []const Edge, e: Edge) bool {
    for (list) |b| {
        if (std.mem.eql(u8, b.from, e.from) and std.mem.eql(u8, b.to, e.to)) return true;
    }
    return false;
}

test "guard: directory-level import graph stays within baseline (R1-R5)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // src/ 必须存在：护栏不许因 cwd 不对而静默空转。
    var src = std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |e| {
        std.debug.print("import-graph guard: cannot open src/ from cwd ({s}) — run `zig build test` from agent/\n", .{@errorName(e)});
        return e;
    };
    defer src.close(io);

    var wk = Walker{ .alloc = alloc, .io = io };
    try wk.walk(src, "", 0);
    try std.testing.expect(wk.files.items.len > 100); // 扫到的是整棵树，不是空目录

    var file_set = std.StringHashMap(void).init(alloc);
    for (wk.files.items) |f| try file_set.put(f, {});

    var edges: std.ArrayList(Edge) = .empty;
    var seen = std.StringHashMap(void).init(alloc);
    for (wk.files.items) |from| {
        const text = src.readFileAlloc(io, from, alloc, .limited(8 * 1024 * 1024)) catch continue;
        var it = ImportIter{ .text = text };
        while (it.next()) |spec| {
            if (spec.len == 0) continue;
            const to = if (spec[0] == '.') blk: {
                const d = std.fs.path.dirname(from) orelse "";
                break :blk std.fs.path.resolve(alloc, &.{ d, spec }) catch continue;
            } else alloc.dupe(u8, spec) catch continue;
            if (!file_set.contains(to)) continue; // 具名模块（stb/utf8proc/treesitter）或不存在
            if (std.mem.eql(u8, to, from)) continue;
            const key = alloc.print("{s}\x00{s}", .{ from, to }) catch continue;
            if (seen.contains(key)) continue;
            try seen.put(key, {});
            try edges.append(alloc, .{ .from = from, .to = to });
        }
    }
    try std.testing.expect(edges.items.len > 50); // 解析到的是真图

    var rep = Report{ .alloc = alloc };
    var used_r1: [baseline_r1.len]bool = @splat(false);
    var used_r2: [baseline_r2.len]bool = @splat(false);
    var used_r3: [baseline_r3.len]bool = @splat(false);
    var used_cycles: [baseline_cycles.len]bool = @splat(false);

    // 目录对 → 是否双向都有边
    var pair_set = std.StringHashMap(void).init(alloc);
    for (edges.items) |e| try pair_set.put(alloc.print("{s}\x00{s}", .{ dirOf(e.from), dirOf(e.to) }) catch continue, {});

    for (edges.items) |e| {
        const fd = dirOf(e.from);
        const td = dirOf(e.to);

        // R1：下层不得 import repl.zig（根入口 main.zig 与 config.zig /
        // system_prompt.zig 两个叶子模块不受限）
        if (std.mem.eql(u8, e.to, "repl.zig") and !std.mem.eql(u8, fd, "<root>")) {
            if (edgeIn(&baseline_r1, e)) {
                for (baseline_r1, 0..) |b, i| {
                    if (std.mem.eql(u8, b.from, e.from)) used_r1[i] = true;
                }
            } else rep.add("R1 reverse dependency on repl.zig: {s} -> {s} (move the symbol out of repl.zig, see TODO P65 Phase A)", .{ e.from, e.to });
        }
        // R2：util 不得 import 上层 / task
        if (std.mem.eql(u8, fd, "util") and (inList(&upper_dirs, td) or std.mem.eql(u8, td, "task"))) {
            if (edgeIn(&baseline_r2, e)) {
                for (baseline_r2, 0..) |b, i| {
                    if (std.mem.eql(u8, b.from, e.from) and std.mem.eql(u8, b.to, e.to)) used_r2[i] = true;
                }
            } else rep.add("R2 util -> upper layer: {s} -> {s}", .{ e.from, e.to });
        }
        // R3：llm 不得 import 上层
        if (std.mem.eql(u8, fd, "llm") and inList(&upper_dirs, td)) {
            if (edgeIn(&baseline_r3, e)) {
                for (baseline_r3, 0..) |b, i| {
                    if (std.mem.eql(u8, b.from, e.from) and std.mem.eql(u8, b.to, e.to)) used_r3[i] = true;
                }
            } else rep.add("R3 llm -> upper layer: {s} -> {s}", .{ e.from, e.to });
        }
        // R4：底座不得 import 上层 / llm
        if (inList(&lower_dirs, fd) and (inList(&upper_dirs, td) or std.mem.eql(u8, td, "llm"))) {
            if (!edgeIn(&baseline_r4, e)) rep.add("R4 lower layer -> upper layer: {s} -> {s}", .{ e.from, e.to });
        }
    }

    // R5：目录环只减不增（每个环只报一次）
    var reported_cycles = std.StringHashMap(void).init(alloc);
    for (edges.items) |e| {
        const a = dirOf(e.from);
        const b = dirOf(e.to);
        if (std.mem.eql(u8, a, b)) continue;
        const back = alloc.print("{s}\x00{s}", .{ b, a }) catch continue;
        if (!pair_set.contains(back)) continue;
        var listed = false;
        for (baseline_cycles) |c| {
            if ((std.mem.eql(u8, c.from, a) and std.mem.eql(u8, c.to, b)) or
                (std.mem.eql(u8, c.from, b) and std.mem.eql(u8, c.to, a))) listed = true;
        }
        if (listed) {
            // 每个环只记一次：按字典序小的那一侧标记
            if (std.mem.order(u8, a, b) == .lt) {
                for (baseline_cycles, 0..) |c, i| {
                    if (std.mem.eql(u8, c.from, a) and std.mem.eql(u8, c.to, b)) used_cycles[i] = true;
                    if (std.mem.eql(u8, c.from, b) and std.mem.eql(u8, c.to, a)) used_cycles[i] = true;
                }
            }
        } else if (std.mem.order(u8, a, b) == .lt) {
            const rk = alloc.print("{s}\x00{s}", .{ a, b }) catch continue;
            if (reported_cycles.contains(rk)) continue;
            try reported_cycles.put(rk, {});
            rep.add("R5 new directory cycle: {s} <-> {s}", .{ a, b });
        }
    }

    // 基线只减不增：条目对应的违规已消失 → 必须从基线删除
    for (baseline_r1, 0..) |b, i| {
        if (!used_r1[i]) rep.add("BASELINE STALE (remove from guards.zig baseline_r1): {s} -> {s}", .{ b.from, b.to });
    }
    for (baseline_r2, 0..) |b, i| {
        if (!used_r2[i]) rep.add("BASELINE STALE (remove from guards.zig baseline_r2): {s} -> {s}", .{ b.from, b.to });
    }
    for (baseline_r3, 0..) |b, i| {
        if (!used_r3[i]) rep.add("BASELINE STALE (remove from guards.zig baseline_r3): {s} -> {s}", .{ b.from, b.to });
    }
    for (baseline_cycles, 0..) |c, i| {
        if (!used_cycles[i]) rep.add("BASELINE STALE (remove from guards.zig baseline_cycles): {s} <-> {s}", .{ c.from, c.to });
    }

    if (rep.lines.items.len > 0) {
        std.debug.print("import-graph guard: {d} violation(s) / {d} files / {d} cross-directory imports\n", .{ rep.lines.items.len, wk.files.items.len, edges.items.len });
        rep.dump();
    }
    try std.testing.expectEqual(@as(usize, 0), rep.lines.items.len);
}

// ─────────────────── ② 命令目录 ↔ dispatch ───────────────────

test "guard: every catalog slash command has a dispatch arm" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const src = std.Io.Dir.cwd().readFileAlloc(io, "src/commands/dispatch.zig", alloc, .limited(4 * 1024 * 1024)) catch |e| {
        std.debug.print("catalog guard: cannot read src/commands/dispatch.zig from cwd ({s}) — run `zig build test` from agent/\n", .{@errorName(e)});
        return e;
    };
    defer alloc.free(src);

    var missing: usize = 0;
    for (slash_cmds.table) |spec| {
        var buf: [80]u8 = undefined;
        const needle = std.mem.print(&buf, "/{s}", .{spec.name}) catch unreachable;
        // 分发臂以 `"/name"` 字面量开头（`startsWith(input, "/mcp")` 等）；
        // 带参形态 `"/name "` 也包含它。
        if (std.mem.indexOf(u8, src, needle) == null) {
            missing += 1;
            std.debug.print("  CATALOG WITHOUT DISPATCH ARM: /{s} (in slash_commands.table, no \"/{s}\" literal in dispatch.zig)\n", .{ spec.name, spec.name });
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}


// ───────────────── ③ 巨石行数 ratchet（P66 T6，2026-12-30）─────────────────

/// 只减不增的行数基线（总行数 = 换行符数，含测试）。P49 登记的真正痛点是"没有
/// 护栏地长"——repl.zig 验收 ≤2000 后 11 天回涨 39%，memory_ops 三周 +21%。拆分
/// 不立专项（风险/收益不划算），但长回去要有代价：超过即红；低于基线必须同步
/// 下调（否则 STALE 红），和 R1-R5 同一机制。要登记新文件先量再写，不要求一次降到位。
const size_baselines = [_]struct { file: []const u8, lines: usize }{
    .{ .file = "session/memory_ops.zig", .lines = 8560 },
    .{ .file = "util/lineinput.zig", .lines = 5692 },
};

test "guard: monolith files do not grow beyond baseline (line count ratchet)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var src = std.Io.Dir.cwd().openDir(io, "src", .{}) catch |e| {
        std.debug.print("size guard: cannot open src/ from cwd — run `zig build test` from agent/\n", .{});
        return e;
    };
    defer src.close(io);
    for (size_baselines) |b| {
        const text = src.readFileAlloc(io, b.file, std.testing.allocator, .limited(16 * 1024 * 1024)) catch |e| {
            std.debug.print("size guard: cannot read {s}: {}\n", .{ b.file, e });
            return e;
        };
        defer std.testing.allocator.free(text);
        const lines = std.mem.count(u8, text, "\n");
        if (lines > b.lines) {
            std.debug.print("  MONOLITH GREW: {s} is {d} lines, baseline {d} — move code out (P49 boundaries); if the growth is justified, raise the baseline in the same commit and say why\n", .{ b.file, lines, b.lines });
        } else if (lines < b.lines) {
            std.debug.print("  SIZE BASELINE STALE: {s} is {d} lines, baseline {d} — lower the baseline (ratchet only goes down)\n", .{ b.file, lines, b.lines });
        }
        try std.testing.expectEqual(b.lines, lines);
    }
}
