//! `/knowledge` 的命令体（2026-12-29，P65 Phase A3 从 repl.zig 搬出，纯移动：
//! 原样，只换了 allocator 的来源）。此前 dispatch 经 repl_mod 取它——下层为了
//! 一个打印函数反向依赖最上层的 repl.zig。
const std = @import("std");
const knowledge_graph = @import("../knowledge/graph.zig");
const knowledge_graph_tool = @import("../tools/knowledge_graph.zig");
const memory_ops = @import("../session/memory_ops.zig");

const allocator = std.heap.smp_allocator;

/// `/knowledge`——知识图谱的常用操作（2026-12-11 补齐读路径；此前只有计数）。
///
///   /knowledge                    概况：节点 / 边数、体检、最近几个实体
///   /knowledge find <实体>         这个实体连着什么（出边、入边各带关系名）
///   /knowledge search <片段>      实体名包含这段文字的节点
///   /knowledge edges [N]          最近的关系（默认 20 条）
///   /knowledge orphans            没有任何边连着的节点
///   /knowledge forget <实体>      删掉一个节点和它的全部边（名字要完全一致）
///
/// 名字可以不完全一致：`find` 在没有同名节点时接受**唯一**的片段匹配，多个
/// 就列出来让人选——不猜。主线程调用（回合中属于"轮间只读显示"）。
pub fn printKnowledge(kg: ?*knowledge_graph.KnowledgeGraph, args: []const u8, w: *std.Io.Writer) !void {
    if (kg == null) {
        try std.Io.Writer.writeAll(w, "  Knowledge graph unavailable (database disabled).\n\n");
        return;
    }
    const g: *knowledge_graph.KnowledgeGraph = kg.?;
    var it = std.mem.tokenizeAny(u8, args, " \t");
    const sub = it.next() orelse "";
    // 子命令在 args 里可能前面有空格：按位置切，不能按 token 长度切
    // （"/knowledge find Ziv" 曾被切成 "d Ziv"）。
    const rest = std.mem.trim(u8, args[(if (sub.len > 0) std.mem.indexOf(u8, args, sub).? else 0) + sub.len ..], " \t");

    if (std.ascii.eqlIgnoreCase(sub, "search")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge search <text>\n\n");
            return;
        }
        const rows = g.searchNodes(rest, 20) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNodeRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.print(w, "  No entity contains \"{s}\".\n\n", .{rest});
            return;
        }
        try std.Io.Writer.print(w, "  Entities containing \"{s}\" ({d}{s}):\n", .{ rest, rows.len, if (rows.len == 20) "+, first 20 shown" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
        try std.Io.Writer.writeAll(w, "  /knowledge find <实体> 看它连着什么。\n\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "find")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge find <entity>   (a unique name fragment also works)\n\n");
            return;
        }
        const id = g.findNodeId(rest) orelse blk: {
            const rows = g.searchNodes(rest, 50) catch break :blk null;
            defer g.freeNodeRows(rows);
            if (rows.len == 0) {
                try std.Io.Writer.print(w, "  No entity is named \"{s}\" and none contains it.\n\n", .{rest});
                break :blk null;
            }
            if (rows.len > 1) {
                try std.Io.Writer.print(w, "  \"{s}\" matches {d} entities — use the exact name:\n", .{ rest, rows.len });
                for (rows[0..@min(rows.len, 12)]) |r| try std.Io.Writer.print(w, "    {s}\n", .{knowledgeLine(r.entity, 80)});
                try std.Io.Writer.writeAll(w, "\n");
                break :blk null;
            }
            break :blk rows[0].id;
        };
        const nid = id orelse return;
        const rows = g.neighbors(nid, 60) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNeighborRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.print(w, "  \"{s}\" has no relations (an isolated node).\n\n", .{rest});
            return;
        }
        try std.Io.Writer.print(w, "  \"{s}\" — {d} relation(s):\n", .{ rest, rows.len });
        for (rows) |r| {
            if (r.outgoing) {
                try std.Io.Writer.print(w, "    --[{s}]--> {s}  ({s})\n", .{ knowledgeLine(r.relation, 48), knowledgeLine(r.entity, 64), r.entity_type });
            } else {
                try std.Io.Writer.print(w, "    <--[{s}]-- {s}  ({s})\n", .{ knowledgeLine(r.relation, 48), knowledgeLine(r.entity, 64), r.entity_type });
            }
        }
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "edges")) {
        const n: usize = if (rest.len > 0) (std.fmt.parseInt(usize, rest, 10) catch 20) else 20;
        const rows = g.recentEdges(@min(n, 200)) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeEdgeRows(rows);
        const total = g.edgeCount() catch rows.len;
        try std.Io.Writer.print(w, "  Relations: {d} total{s}:\n", .{ total, if (rows.len < total) " (newest first)" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  --[{s}]-->  {s}\n", .{ knowledgeLine(r.from_entity, 48), knowledgeLine(r.relation, 40), knowledgeLine(r.to_entity, 48) });
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "orphans")) {
        const rows = g.orphanNodes(40) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNodeRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.writeAll(w, "  No isolated nodes — every entity has at least one relation.\n\n");
            return;
        }
        try std.Io.Writer.print(w, "  Isolated nodes ({d}{s}):\n", .{ rows.len, if (rows.len == 40) "+, first 40 shown" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
        try std.Io.Writer.writeAll(w, "  /knowledge forget <实体> 可删。\n\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "forget")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge forget <entity>   (exact name)\n\n");
            return;
        }
        const nid = g.findNodeId(rest) orelse {
            try std.Io.Writer.print(w, "  No entity is exactly named \"{s}\" — /knowledge search <片段> 找名字。\n\n", .{rest});
            return;
        };
        const removed = g.removeNode(nid) catch {
            try std.Io.Writer.writeAll(w, "  (failed to delete the node)\n\n");
            return;
        };
        try std.Io.Writer.print(w, "  Removed \"{s}\" and {d} relation(s) from the knowledge graph.\n\n", .{ knowledgeLine(rest, 80), removed });
        // 这里直接改了库（不经事实落库）：立刻重建快照，否则 KnowledgeGraph
        // 工具到下一次落库之前还看得到被删的节点。此时没有回合在飞。
        knowledge_graph_tool.refresh(allocator, g);
        return;
    }
    if (sub.len > 0) {
        try std.Io.Writer.print(w, "  Unknown subcommand \"{s}\". Usage: /knowledge · find <entity> · search <text> · edges [N] · orphans · forget <entity>\n\n", .{sub});
        return;
    }

    // 概况（原行为）。
    // P5: π 图谱扫描报告（孤立节点/断边）。
    if (memory_ops.last_graph_scan) |h| {
        if (h.orphan_nodes > 0 or h.broken_edges > 0) {
            try std.Io.Writer.print(w, "  \x1b[2m[图谱扫描: {d} 孤立节点 / {d} 断边 — 提取链路自查]\x1b[0m\n", .{ h.orphan_nodes, h.broken_edges });
        } else {
            try std.Io.Writer.print(w, "  \x1b[2m[图谱扫描: 健康（{d} 节点 / {d} 边全连通）]\x1b[0m\n", .{ h.total_nodes, h.total_edges });
        }
    }
    const total = g.nodeCount() catch 0;
    if (total == 0) {
        try std.Io.Writer.writeAll(w, "  Knowledge graph is empty — nodes are added when sessions extract memories.\n\n");
        return;
    }
    const rows = g.recentNodes(8) catch {
        try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
        return;
    };
    defer g.freeNodeRows(rows);
    try std.Io.Writer.print(w, "  Knowledge graph: {d} entities, {d} relations. Most recent:\n", .{ total, g.edgeCount() catch 0 });
    for (rows) |r| {
        try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
    }
    try std.Io.Writer.writeAll(w, "  Subcommands: find <entity> · search <text> · edges [N] · orphans · forget <entity>\n\n");
}

/// 图谱的一行：取到首个换行、最多 `limit` 字节、不切 UTF-8。
fn knowledgeLine(text: []const u8, limit: usize) []const u8 {
    var s = text;
    if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[0..nl];
    var end = @min(s.len, limit);
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}
