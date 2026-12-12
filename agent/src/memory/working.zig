//! Working memory — 本会话里用户当场立下的规矩 / 纠正（2026-12-11 定位）。
//!
//! 此前它是"每次有记忆行落库就拷一份"的进程内 LRU：事实只在会话结束时提取，
//! 任务过程中这一层是空的，而且没有任何读它的地方。
//!
//! 现在的分工（"什么时候读哪一层记忆"，USAGE §5）：
//!   · 会话笔记（`SessionNotes`）——模型自己记的任务状态，每轮注入；
//!   · **工作记忆（这里）——用户立下的规矩，话音落下就收**（不调模型：
//!     `extraction.sessionRuleSentence` 取那一句，再过 `worth` 的门），读在
//!     两处：派子代理时进它的系统提示（agent/subagent.zig）、压缩后进保留块
//!     （turn/history.zig buildKeptBlock）。不落库；退出提取照旧从用户发言里
//!     提取，不受这里影响；
//!   · 记忆块 / `MemorySearch`——长期记忆（session/memory_ops.zig、
//!     tools/memory_search.zig）。
//!
//! 线程口径：收规矩在主线程（用户发话时）；子代理在工具线程上读，读的是主
//! 线程发布的**清单快照**（自旋锁护住替换与拷贝，临界区是 memcpy 级）。
const std = @import("std");
const types = @import("types.zig");

/// 一条会话规矩：那句原话 + 说出来的时刻（消息的时间戳）。
pub const Rule = struct { text: []const u8, at: i64 };

/// 规矩的类型标记（MemoryEntry.description）。
pub const RULE_KIND = "session_rule";


pub const WorkingMemory = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(types.MemoryEntry),
    max_entries: usize,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, max_entries: usize) Self {
        return .{
            .allocator = allocator,
            .entries = std.ArrayList(types.MemoryEntry).empty,
            .max_entries = max_entries,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.description);
            self.allocator.free(entry.content);
        }
        self.entries.deinit(self.allocator);
    }

    /// 收一条规矩（内容归工作记忆所有）。同一句已经在里面 → false，不重复
    /// 占位；满了挤掉最早的一条。
    pub fn addRule(self: *Self, text: []const u8, at: i64) !bool {
        for (self.entries.items) |e| {
            if (std.mem.eql(u8, e.content, text)) return false;
        }
        // 先占位再挤：满了先挤再 append 的话，append 失败（内存不足）就白丢一条。
        try self.entries.ensureUnusedCapacity(self.allocator, 1);
        const content = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(content);
        const name = try self.allocator.dupe(u8, nameOf(text));
        errdefer self.allocator.free(name);
        const description = try self.allocator.dupe(u8, RULE_KIND);
        errdefer self.allocator.free(description);

        if (self.entries.items.len >= self.max_entries) {
            const old = self.entries.orderedRemove(0);
            self.allocator.free(old.name);
            self.allocator.free(old.description);
            self.allocator.free(old.content);
        }
        self.entries.appendAssumeCapacity(.{
            .id = std.mem.zeroes([16]u8),
            .mem_type = .user,
            .name = name,
            .description = description,
            .content = content,
            .access_count = 0,
            .created_at = at,
            .updated_at = at,
        });
        return true;
    }

    fn nameOf(text: []const u8) []const u8 {
        // 与其它记忆行同一口径：name = 正文前 48 字节（UTF-8 边界回退）。
        var end = @min(text.len, 48);
        while (end > 0 and end < text.len and (text[end] & 0xC0) == 0x80) end -= 1;
        return text[0..end];
    }

    /// 作废某一刻起（含）收的规矩（见文件头 RULE_KIND 上方的说明）。调用方
    /// 负责随后 publish。
    pub fn dropFrom(self: *Self, at: i64) usize {
        const before = self.entries.items.len;
        var kept: usize = 0;
        for (self.entries.items) |e| {
            if (e.created_at >= at) {
                self.allocator.free(e.name);
                self.allocator.free(e.description);
                self.allocator.free(e.content);
                continue;
            }
            self.entries.items[kept] = e;
            kept += 1;
        }
        self.entries.shrinkRetainingCapacity(kept);
        return before - kept;
    }

    /// 当前的规矩，按说出来的先后。
    pub fn rules(self: *const Self) []const types.MemoryEntry {
        return self.entries.items;
    }

    pub fn count(self: *const Self) usize {
        return self.entries.items.len;
    }

    pub fn clear(self: *Self) void {
        for (self.entries.items) |entry| {
            self.allocator.free(entry.name);
            self.allocator.free(entry.description);
            self.allocator.free(entry.content);
        }
        self.entries.clearRetainingCapacity();
    }

    /// 把清单发布给其它线程（主线程调用；每次收 / 清之后）。
    pub fn publish(self: *const Self, alloc: std.mem.Allocator) void {
        var buf: [64]Rule = undefined;
        var n: usize = 0;
        for (self.entries.items) |e| {
            if (n == buf.len) break;
            buf[n] = .{ .text = e.content, .at = e.created_at };
            n += 1;
        }
        publishRules(alloc, buf[0..n]);
    }
};

// ──── 发布的清单（进程级一份：一个进程一个会话）────

/// 自旋锁（std.Thread.Mutex 在 0.17 已移除，同 tools/memory_forget.zig 的惯例）。
var snap_lock = std.atomic.Value(bool).init(false);

fn lock() void {
    while (snap_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
}

fn unlock() void {
    snap_lock.store(false, .release);
}

/// 快照：`rules` 数组 + 一块连续的正文（各条的 text 指进 `text`）。分配它的
/// 分配器随快照带着——释放时用同一个。
const Published = struct { alloc: std.mem.Allocator, rules: []Rule, text: []u8 };
var snapshot: ?*Published = null;

fn freeSnapshot() void {
    if (snapshot) |s| {
        // 空清单的快照两个切片都是空的（指针无效）：长度为 0 不还给分配器。
        if (s.rules.len > 0) s.alloc.free(s.rules);
        if (s.text.len > 0) s.alloc.free(s.text);
        s.alloc.destroy(s);
    }
    snapshot = null;
}

fn publishRules(alloc: std.mem.Allocator, list: []const Rule) void {
    var bytes: usize = 0;
    for (list) |r| bytes += r.text.len;
    const p = alloc.create(Published) catch return; // 分配不到就保留上一份
    p.* = .{ .alloc = alloc, .rules = &.{}, .text = &.{} };
    if (list.len > 0) {
        p.rules = alloc.alloc(Rule, list.len) catch {
            alloc.destroy(p);
            return;
        };
        p.text = alloc.alloc(u8, bytes) catch {
            alloc.free(p.rules);
            alloc.destroy(p);
            return;
        };
        var off: usize = 0;
        for (list, 0..) |r, i| {
            @memcpy(p.text[off..][0..r.text.len], r.text);
            p.rules[i] = .{ .text = p.text[off .. off + r.text.len], .at = r.at };
            off += r.text.len;
        }
    }
    lock();
    defer unlock();
    freeSnapshot();
    snapshot = p;
}

/// 读当前清单的**副本**（任意线程；调用方用 `freeRules` 释放）。
/// 没有规矩 → null。读与替换都在锁里，拷贝期间主线程换不掉它。
pub fn rulesSnapshot(alloc: std.mem.Allocator) ?[]Rule {
    lock();
    defer unlock();
    const cur = snapshot orelse return null;
    if (cur.rules.len == 0) return null;
    const out = alloc.alloc(Rule, cur.rules.len) catch return null;
    var n: usize = 0;
    for (cur.rules) |r| {
        out[n] = .{ .text = alloc.dupe(u8, r.text) catch {
            for (out[0..n]) |done| alloc.free(done.text);
            alloc.free(out);
            return null;
        }, .at = r.at };
        n += 1;
    }
    return out;
}

/// 释放 `rulesSnapshot` 的返回值。
pub fn freeRules(alloc: std.mem.Allocator, rs: []Rule) void {
    for (rs) |r| alloc.free(r.text);
    alloc.free(rs);
}

/// 丢掉发布的清单（/clear 换对话、测试收尾）。
pub fn clearPublished() void {
    lock();
    defer unlock();
    freeSnapshot();
}

// ──── Tests ────

test "WorkingMemory collects session rules in order, dedupes, evicts, clears" {
    var wm = WorkingMemory.init(std.testing.allocator, 3);
    defer wm.deinit();

    try std.testing.expect(try wm.addRule("以后注释一律写中文。", 10));
    try std.testing.expect(try wm.addRule("别动测试文件。", 20));
    // 同一句再说一遍：不重复。
    try std.testing.expect(!try wm.addRule("以后注释一律写中文。", 30));
    try std.testing.expectEqual(@as(usize, 2), wm.count());
    try std.testing.expectEqualStrings("以后注释一律写中文。", wm.rules()[0].content);
    try std.testing.expectEqualStrings("别动测试文件。", wm.rules()[1].content);
    try std.testing.expectEqual(@as(i64, 20), wm.rules()[1].created_at);
    try std.testing.expectEqualStrings(RULE_KIND, wm.rules()[0].description);

    // 满了（上限 3）：挤掉最早的一条。
    _ = try wm.addRule("尽量复用现有的函数。", 40);
    _ = try wm.addRule("统一用蛇形命名。", 50);
    try std.testing.expectEqual(@as(usize, 3), wm.count());
    try std.testing.expectEqualStrings("别动测试文件。", wm.rules()[0].content);

    wm.clear();
    try std.testing.expectEqual(@as(usize, 0), wm.count());
}

test "published rules snapshot: other threads read a stable copy, empty after clear (2026-12-11)" {
    const alloc = std.testing.allocator;
    clearPublished();
    defer clearPublished();
    try std.testing.expect(rulesSnapshot(alloc) == null);

    var wm = WorkingMemory.init(alloc, 8);
    defer wm.deinit();
    _ = try wm.addRule("不要一次写太多。", 10);
    _ = try wm.addRule("以后注释一律写中文。", 20);
    wm.publish(alloc);

    const snap = rulesSnapshot(alloc).?;
    // 拷贝之后主线程再改，读到的这份不变。
    wm.clear();
    wm.publish(alloc);
    try std.testing.expectEqual(@as(usize, 2), snap.len);
    try std.testing.expectEqualStrings("不要一次写太多。", snap[0].text);
    try std.testing.expectEqualStrings("以后注释一律写中文。", snap[1].text);
    try std.testing.expectEqual(@as(i64, 20), snap[1].at);
    freeRules(alloc, snap);

    // 清空之后发布的是空清单。
    try std.testing.expect(rulesSnapshot(alloc) == null);
}
