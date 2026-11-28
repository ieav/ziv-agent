//! Session notes — the model's own running notes for THIS session
//! （2026-11-27 记忆修复批次 #15）。
//!
//! 短期记忆此前完全被动：会话里的进展、决定、待办只能散落在对话里，压缩时
//! 靠摘要"顺便"带走，模型没有地方主动记。这里给一块会话级的便签：
//!   · 模型经 SessionNotes 工具读写（append / set / read / clear）；
//!   · 每个提示符把它拼进请求尾注回显（repl 的 overlay 追加段）——不进
//!     history，所以不受压缩/折叠影响，也不破前缀缓存（每个请求现取（修复批 B8））；
//!   · 退出/清空时并入提取转录（memory_ops.sessionEndExtraction）：会话里
//!     定下的决定、确认过的事实不依赖"恰好落在转录末尾 24K 里"；
//!   · /clear 清空；进程级单例，随 ziv 退出消失——它是工作记忆，长期沉淀
//!     走提取链，这里不做持久化。
//!
//! 线程模型同 task_store：工具在工作线程写、主线程在提示符处读，自旋锁护住。
const std = @import("std");

/// 便签上限（字节）。尾注每个请求都带，不能无界；超限的写入被拒并提示
/// 先整理（set 整体覆盖）。
pub const NOTES_CAP: usize = 4 * 1024;

pub const OVERLAY_HEADER = "Your session notes for this conversation (your own running notes — keep them current with the SessionNotes tool; not a new request):\n";

var mu: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);
var notes: std.ArrayList(u8) = .empty;
const galloc = std.heap.smp_allocator;

fn lock() void {
    while (mu.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
}

fn unlock() void {
    mu.store(false, .release);
}

pub const Result = struct {
    ok: bool,
    /// 写入后的便签字节数。
    len: usize,
};

/// 追加一段（前补换行、尾补换行）。超过 NOTES_CAP → ok=false，便签不变。
pub fn append(text: []const u8) Result {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    lock();
    defer unlock();
    if (trimmed.len == 0) return .{ .ok = true, .len = notes.items.len };
    const lead: usize = if (notes.items.len > 0 and notes.items[notes.items.len - 1] != '\n') 1 else 0;
    const need = lead + trimmed.len + 1;
    if (notes.items.len + need > NOTES_CAP) return .{ .ok = false, .len = notes.items.len };
    const before = notes.items.len;
    notes.ensureUnusedCapacity(galloc, need) catch return .{ .ok = false, .len = before };
    if (lead == 1) notes.appendAssumeCapacity('\n');
    notes.appendSliceAssumeCapacity(trimmed);
    notes.appendAssumeCapacity('\n');
    return .{ .ok = true, .len = notes.items.len };
}

/// 整体覆盖。超过 NOTES_CAP → ok=false，便签不变。
pub fn set(text: []const u8) Result {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len > NOTES_CAP) return .{ .ok = false, .len = currentLen() };
    const copy = galloc.dupe(u8, trimmed) catch return .{ .ok = false, .len = currentLen() };
    lock();
    defer unlock();
    notes.clearAndFree(galloc);
    notes = std.ArrayList(u8).fromOwnedSlice(@constCast(copy));
    return .{ .ok = true, .len = notes.items.len };
}

pub fn clear() void {
    lock();
    defer unlock();
    notes.clearAndFree(galloc);
}

fn currentLen() usize {
    lock();
    defer unlock();
    return notes.items.len;
}

/// 当前便签的副本（调用方释放）；空 → null。
pub fn snapshot(alloc: std.mem.Allocator) ?[]u8 {
    lock();
    defer unlock();
    if (notes.items.len == 0) return null;
    return alloc.dupe(u8, notes.items) catch null;
}

/// 请求尾注的回显段（调用方释放）：表头 + 便签。空 → null。
pub fn overlayText(alloc: std.mem.Allocator) ?[]u8 {
    lock();
    defer unlock();
    if (notes.items.len == 0) return null;
    return std.fmt.allocPrint(alloc, "{s}{s}", .{ OVERLAY_HEADER, notes.items }) catch null;
}

/// 测试隔离：清空并复位全局状态。
pub fn resetForTest() void {
    clear();
}

test "notes: append joins lines, caps, set replaces, clear empties" {
    resetForTest();
    defer clear();

    var r = append("  决定：用 WAL 模式  ");
    try std.testing.expect(r.ok);
    try std.testing.expectEqual(@as(usize, "决定：用 WAL 模式\n".len), r.len);
    r = append("已排除：缓存失效");
    try std.testing.expect(r.ok);
    // 空追加不变。
    try std.testing.expectEqual(r.len, append(" \n ").len);

    const snap = snapshot(std.testing.allocator).?;
    defer std.testing.allocator.free(snap);
    try std.testing.expectEqualStrings("决定：用 WAL 模式\n已排除：缓存失效\n", snap);

    // 超上限：拒绝且便签不变。
    const big = try std.testing.allocator.alloc(u8, NOTES_CAP + 1); // 上限 +1：set 必须拒绝
    defer std.testing.allocator.free(big);
    @memset(big, 'x');
    try std.testing.expect(!append(big).ok);
    try std.testing.expect(!set(big).ok);
    try std.testing.expectEqual(r.len, currentLen());

    const overlay = overlayText(std.testing.allocator).?;
    defer std.testing.allocator.free(overlay);
    try std.testing.expect(std.mem.startsWith(u8, overlay, OVERLAY_HEADER));
    try std.testing.expect(std.mem.endsWith(u8, overlay, "已排除：缓存失效\n"));

    try std.testing.expect(set("新的唯一一条").ok);
    const snap2 = snapshot(std.testing.allocator).?;
    defer std.testing.allocator.free(snap2);
    try std.testing.expectEqualStrings("新的唯一一条", snap2);

    clear();
    try std.testing.expect(snapshot(std.testing.allocator) == null);
    try std.testing.expect(overlayText(std.testing.allocator) == null);
}
