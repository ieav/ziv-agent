/// KnowledgeGraph 工具 + 图谱快照（2026-12-11）。
///
/// 知识图谱是会话提取时顺手建的：对话里出现的实体（文件、模块、技术、命令、
/// 人）各成一个节点，实体之间的短关系是边。它此前只写不读（只有 /knowledge
/// 数个数）——用户的要求是"准备好常规常用的操作，别遇到的时候毫无招架之力"。
///
/// 线程口径：工具在工具线程上执行，而 SQLite 以 THREADSAFE=0 编译、库只能在
/// 主线程碰。所以这里不查库——主线程在**提示符处**（没有回合在飞）把整张图
/// 冻结成一份内存快照，工具只读快照。替换只发生在提示符处，上一回合的工具
/// 批次早已结束，不存在边读边换。图很大的话快照截到上限（最近的节点优先）。
const std = @import("std");
const registry = @import("registry.zig");
const graph = @import("../knowledge/graph.zig");

/// 快照里最多放多少节点 / 多少条边。边取最近创建的；节点先取这些边两端的
/// （它们决定 neighbors / summary 有没有内容），再用最早的节点补满。
pub const MAX_NODES: usize = 2000;
pub const MAX_EDGES: usize = 4000;

pub const Node = struct { id: i64 = 0, name: []const u8, kind: []const u8 };
pub const Edge = struct { from: usize, to: usize, relation: []const u8 };

pub const Snapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// 快照时图里的总数（可能大于 nodes / edges 的长度：超上限被截掉）。
    total_nodes: usize,
    total_edges: usize,
    nodes: []Node,
    edges: []Edge,
};

/// 当前快照（主线程在提示符处替换；工具线程只读这个指针指向的内容）。
var current: ?*Snapshot = null;

fn destroy(s: *Snapshot, alloc: std.mem.Allocator) void {
    s.*.arena.deinit();
    alloc.destroy(s);
}

/// 释放当前快照（没有图 / 图谱关了）。
pub fn clear(alloc: std.mem.Allocator) void {
    if (current) |s| destroy(s, alloc);
    current = null;
}

/// 主线程、提示符处调用：从库重建快照并替换。
pub fn refresh(alloc: std.mem.Allocator, kg: ?*graph.KnowledgeGraph) void {
    const g = kg orelse {
        clear(alloc);
        return;
    };
    const s = alloc.create(Snapshot) catch return;
    s.* = .{ .arena = std.heap.ArenaAllocator.init(alloc), .total_nodes = 0, .total_edges = 0, .nodes = &.{}, .edges = &.{} };
    const a = s.arena.allocator();
    var ok = true;
    blk: {
        s.total_nodes = g.nodeCount() catch 0;
        s.total_edges = g.edgeCount() catch 0;
        var nodes: std.ArrayList(Node) = .empty;
        // ① 最近这些边两端的节点先占位：图超过 MAX_NODES 个节点时，只取最早的
        // 节点会让新边的两端都在快照外、整条边被丢掉（工具回来几乎是空图）。
        const hot = g.nodesOfRecentEdges(MAX_EDGES, MAX_NODES) catch {
            ok = false;
            break :blk;
        };
        defer g.freeNodeRows(hot);
        for (hot) |r| {
            const nm = a.dupe(u8, r.entity) catch {
                ok = false;
                break :blk;
            };
            const kd = a.dupe(u8, r.entity_type) catch {
                ok = false;
                break :blk;
            };
            nodes.append(a, .{ .id = r.id, .name = nm, .kind = kd }) catch {
                ok = false;
                break :blk;
            };
        }
        // ② 再用最早的节点补满（边按下标对，节点表按 id 去重）。
        if (nodes.items.len < MAX_NODES) {
            const rows = g.oldestNodes(MAX_NODES) catch {
                ok = false;
                break :blk;
            };
            defer g.freeNodeRows(rows);
            for (rows) |r| {
                if (nodes.items.len == MAX_NODES) break;
                if (findNodeId(nodes.items, r.id) != null) continue;
                const nm = a.dupe(u8, r.entity) catch {
                    ok = false;
                    break :blk;
                };
                const kd = a.dupe(u8, r.entity_type) catch {
                    ok = false;
                    break :blk;
                };
                nodes.append(a, .{ .id = r.id, .name = nm, .kind = kd }) catch {
                    ok = false;
                    break :blk;
                };
            }
        }
        s.nodes = nodes.toOwnedSlice(a) catch {
            ok = false;
            break :blk;
        };
        const erows = g.recentEdges(MAX_EDGES) catch {
            ok = false;
            break :blk;
        };
        defer g.freeEdgeRows(erows);
        var edges: std.ArrayList(Edge) = .empty;
        for (erows) |e| {
            const fi = findExact(s.nodes, e.from_entity) orelse continue;
            const ti = findExact(s.nodes, e.to_entity) orelse continue;
            edges.append(a, .{ .from = fi, .to = ti, .relation = a.dupe(u8, e.relation) catch {
                ok = false;
                break :blk;
            } }) catch {
                ok = false;
                break :blk;
            };
        }
        s.edges = edges.toOwnedSlice(a) catch {
            ok = false;
            break :blk;
        };
    }
    if (!ok) {
        destroy(s, alloc);
        return; // 保留上一份快照
    }
    clear(alloc);
    current = s;
}

fn findNodeId(nodes: []const Node, id: i64) ?usize {
    for (nodes, 0..) |n, i| {
        if (n.id == id) return i;
    }
    return null;
}

fn findExact(nodes: []const Node, name: []const u8) ?usize {
    for (nodes, 0..) |n, i| {
        if (std.mem.eql(u8, n.name, name)) return i;
    }
    return null;
}

fn degree(s: *const Snapshot, i: usize) usize {
    var n: usize = 0;
    for (s.edges) |e| {
        if (e.from == i or e.to == i) n += 1;
    }
    return n;
}

fn containsFold(hay: []const u8, needle: []const u8) bool {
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

fn line(text: []const u8, limit: usize) []const u8 {
    var s = text;
    if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[0..nl];
    var end = @min(s.len, limit);
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const s = current orelse return .{ .output = try alloc.dupe(u8, "KnowledgeGraph: no graph in this project yet (nothing has been extracted, or the memory database is unavailable).") };
    const entity = registry.getStringField(input, "entity") orelse "";
    const text = registry.getStringField(input, "text") orelse "";
    const action = registry.getStringField(input, "action") orelse
        if (entity.len > 0) "neighbors" else if (text.len > 0) "search" else "summary";

    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;

    if (std.mem.eql(u8, action, "search")) {
        if (text.len == 0) return .{ .output = try alloc.dupe(u8, "KnowledgeGraph: 'text' is required for action=search."), .is_error = true };
        var n: usize = 0;
        for (s.nodes, 0..) |node, i| {
            if (!containsFold(node.name, text)) continue;
            n += 1;
            if (n > 20) continue;
            try w.print("- {s} ({s}, {d} relation(s))\n", .{ line(node.name, 80), node.kind, degree(s, i) });
        }
        if (n == 0) {
            try w.print("No entity contains \"{s}\". The graph has {d} entities; try a shorter fragment or action=summary.\n", .{ line(text, 60), s.nodes.len });
        } else {
            try w.print("({d} match(es){s})\n", .{ n, if (n > 20) ", first 20 shown" else "" });
        }
    } else if (std.mem.eql(u8, action, "neighbors")) {
        if (entity.len == 0) return .{ .output = try alloc.dupe(u8, "KnowledgeGraph: 'entity' is required for action=neighbors."), .is_error = true };
        const idx = findExact(s.nodes, entity) orelse blk: {
            // 没有完全同名的：唯一的片段匹配也算；多个就列出来让模型选。
            var hit: ?usize = null;
            var matches: usize = 0;
            for (s.nodes, 0..) |node, i| {
                if (!containsFold(node.name, entity)) continue;
                matches += 1;
                hit = i;
            }
            if (matches == 0) {
                try w.print("No entity is named \"{s}\" and none contains it.\n", .{line(entity, 60)});
                break :blk null;
            }
            if (matches > 1) {
                try w.print("\"{s}\" is ambiguous — {d} entities contain it, use the exact name:\n", .{ line(entity, 60), matches });
                var shown: usize = 0;
                for (s.nodes) |node| {
                    if (!containsFold(node.name, entity)) continue;
                    shown += 1;
                    if (shown > 8) break;
                    try w.print("- {s}\n", .{line(node.name, 80)});
                }
                break :blk null;
            }
            break :blk hit;
        };
        if (idx) |i| {
            try w.print("{s} ({s}) — {d} relation(s):\n", .{ line(s.nodes[i].name, 80), s.nodes[i].kind, degree(s, i) });
            for (s.edges) |e| {
                if (e.from == i) {
                    try w.print("- {s} --[{s}]--> {s}\n", .{ line(s.nodes[i].name, 60), e.relation, line(s.nodes[e.to].name, 60) });
                } else if (e.to == i) {
                    try w.print("- {s} --[{s}]--> {s}\n", .{ line(s.nodes[e.from].name, 60), e.relation, line(s.nodes[i].name, 60) });
                }
            }
        }
    } else if (std.mem.eql(u8, action, "summary")) {
        try w.print("Knowledge graph: {d} entities, {d} relations", .{ s.total_nodes, s.total_edges });
        if (s.nodes.len < s.total_nodes or s.edges.len < s.total_edges) try w.print(" (snapshot keeps the {d} oldest entities / {d} newest relations)", .{ s.nodes.len, s.edges.len });
        try w.print("\n", .{});
        // 连接最多的前几个实体：一眼看出这张图在讲什么。
        var top: [10]usize = @splat(0);
        var top_deg: [10]usize = @splat(0);
        var top_n: usize = 0;
        for (s.nodes, 0..) |_, i| {
            const d = degree(s, i);
            if (d == 0) continue;
            var at: usize = top_n;
            while (at > 0 and top_deg[at - 1] < d) at -= 1;
            if (at >= top.len) continue;
            var k: usize = @min(top_n, top.len - 1);
            while (k > at) : (k -= 1) {
                top[k] = top[k - 1];
                top_deg[k] = top_deg[k - 1];
            }
            top[at] = i;
            top_deg[at] = d;
            if (top_n < top.len) top_n += 1;
        }
        if (top_n == 0) {
            try w.print("No relations yet — use action=search to look up entities by name.\n", .{});
        } else {
            try w.print("Most connected:\n", .{});
            for (top[0..top_n], top_deg[0..top_n]) |i, d| {
                try w.print("- {s} ({s}, {d})\n", .{ line(s.nodes[i].name, 60), s.nodes[i].kind, d });
            }
        }
    } else {
        return .{ .output = try alloc.dupe(u8, "KnowledgeGraph: unknown action — use search | neighbors | summary."), .is_error = true };
    }
    var list = aw.toArrayList();
    return .{ .output = try list.toOwnedSlice(alloc) };
}

test "KnowledgeGraph tool: summary, search, neighbors, ambiguity (2026-12-11)" {
    const alloc = std.testing.allocator;
    clear(alloc);
    defer clear(alloc);
    // 参数 DOM 与工具输出都放在这一个 arena 里（leaky 解析的 DOM 由 arena 回收）。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    // 快照由测试分配器创建、clear() 按同一分配器释放（与 REPL 的生命周期一致）。
    const s = try alloc.create(Snapshot);
    s.* = .{ .arena = std.heap.ArenaAllocator.init(alloc), .total_nodes = 4, .total_edges = 3, .nodes = &.{}, .edges = &.{} };
    const sa = s.arena.allocator();
    s.nodes = try sa.dupe(Node, &.{
        .{ .name = "PROGRESS.md", .kind = "concept" },
        .{ .name = "algorithms/", .kind = "concept" },
        .{ .name = "Ziv", .kind = "person" },
        .{ .name = "terminal", .kind = "concept" },
    });
    s.edges = try sa.dupe(Edge, &.{
        .{ .from = 0, .to = 1, .relation = "records progress of" },
        .{ .from = 2, .to = 1, .relation = "maintains" },
        .{ .from = 2, .to = 3, .relation = "works in" },
    });
    current = s;

    const call = struct {
        fn run(al: std.mem.Allocator, json: []const u8) !registry.ToolResult {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, al, json, .{});
            return execute(al, parsed, undefined);
        }
    }.run;

    var r = try call(a, "{}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "4 entities, 3 relations") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Ziv (person, 2)") != null);
    r = try call(a, "{\"action\":\"search\",\"text\":\"progress\"}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "PROGRESS.md (concept, 1 relation(s))") != null);
    r = try call(a, "{\"entity\":\"Ziv\"}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Ziv --[maintains]--> algorithms/") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "Ziv --[works in]--> terminal") != null);
    // 片段不唯一：列候选，不猜。
    r = try call(a, "{\"entity\":\"o\"}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "is ambiguous") != null);
    r = try call(a, "{\"action\":\"search\",\"text\":\"nothing-like-this\"}");
    try std.testing.expect(std.mem.indexOf(u8, r.output, "No entity contains") != null);
    r = try call(a, "{\"action\":\"nope\"}");
    try std.testing.expect(r.is_error);
    // 没有快照：说清楚，不报错。
    clear(alloc);
    r = try call(a, "{}");
    try std.testing.expect(!r.is_error);
    try std.testing.expect(std.mem.indexOf(u8, r.output, "no graph in this project yet") != null);
}
