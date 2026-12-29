//! 请求尾注与临时叠加层（2026-12-30 P65 Phase C2 从 repl.zig 搬出，纯移动）：
//! 代码上下文 / 相关记忆 / 会话笔记 / 思考提醒拼成请求尾注；按问题变化的块以
//! 临时 user 消息追加在请求末尾、随发随弃（历史字节跨请求恒定，网关前缀缓存得以保留）。
const std = @import("std");
const llm = @import("../llm/mod.zig");
const effort_mod = @import("../llm/effort.zig");
const session_notes_mod = @import("../tools/notes_store.zig");

/// 一次请求的尾注文本：代码上下文/相关记忆（overlay_text，借用）+ 会话笔记
/// （每次现取——回合中途写的笔记下一个请求就要可见）+ 可选的思考提醒
/// （note，llm/effort.zig 的护栏，排在最后，正文在这里现写）。alloc 持有；
/// 三者皆无 → null。内存不足一律降级（少一段尾注），不让回合因此失败。
pub fn buildIterTail(alloc: std.mem.Allocator, overlay_text: ?[]const u8, note: ?effort_mod.TailNote) !?[]u8 {
    var base: ?[]u8 = null;
    errdefer if (base) |b| alloc.free(b);
    if (session_notes_mod.overlayText(alloc)) |fresh_notes| {
        if (overlay_text) |ot| {
            if (alloc.print("{s}\n{s}", .{ ot, fresh_notes })) |joined| {
                base = joined;
                alloc.free(fresh_notes);
            } else |_| {
                // 拼接失败（OOM）：保住代码上下文，这一迭代丢笔记。
                alloc.free(fresh_notes);
                base = alloc.dupe(u8, ot) catch null;
            }
        } else {
            base = fresh_notes;
        }
    } else if (overlay_text) |ot| {
        base = alloc.dupe(u8, ot) catch null;
    }
    const n = note orelse return base;
    var note_buf: [effort_mod.NUDGE_MAX_BYTES]u8 = undefined;
    const reminder = effort_mod.writeNote(&note_buf, n);
    // OOM：保住已有的尾注，这一次请求不带提醒（下次请求会重新判定）。
    const joined = alloc.print("{s}{s}{s}", .{ base orelse "", if (base != null) "\n\n" else "", reminder }) catch return base;
    if (base) |b| alloc.free(b);
    return joined;
}

/// F1（2026-11-15）：代码上下文尾注的固定前缀——显式声明"这是当前问题
/// 的参照材料，不是新请求"，防止模型把尾随的 user 消息当成新指令作答。
pub const code_context_wrap_prefix = "Reference context for the current question (from the workspace index — not a new request):\n";

/// F1：请求消息 = 稳定历史 + 可选的临时尾消息。块文本由会话态
/// `code_block` 拥有（跨回合存活）；这里只分配消息数组与块数组，由
/// freeCodeContextOverlay 成对释放。时间戳取回合固定值——回合内多次
/// 迭代的请求字节完全一致，网关前缀缓存全程保留。
pub fn codeContextOverlay(
    alloc: std.mem.Allocator,
    history_items: []const llm.Message,
    block_text: ?[]const u8,
    ts: i64,
) !?[]llm.Message {
    const bt = block_text orelse return null;
    const blocks = try alloc.alloc(llm.ContentBlock, 1);
    errdefer alloc.free(blocks);
    blocks[0] = .{ .text = bt };
    const arr = try alloc.alloc(llm.Message, history_items.len + 1);
    errdefer alloc.free(arr);
    @memcpy(arr[0..history_items.len], history_items);
    arr[history_items.len] = .{ .role = .user, .content = blocks, .timestamp = ts };
    return arr;
}

pub fn freeCodeContextOverlay(alloc: std.mem.Allocator, overlay: []llm.Message) void {
    if (overlay.len == 0) return;
    alloc.free(@constCast(overlay[overlay.len - 1].content));
    alloc.free(overlay);
}
