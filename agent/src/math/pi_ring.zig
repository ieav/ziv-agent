/// 定长环形缓冲（最近 N 条事件的 FIFO）。名字里的 π 是历史：立项时设计了"π 分数
/// 旋转索引"做经验回放的均匀采样（`getByPiIndex`），消费者"反思引擎"2026-12-11 删除，
/// 索引本身 2026-12-30 删除（P65 A5d；它连自己的测试都只敢断言覆盖 ≥ 一半——取整碰撞
/// 本来就不均匀）。现在的读者（EventBus.summarize）按 FIFO 走。
const std = @import("std");

pub fn PiRingBuffer(comptime T: type, comptime capacity: usize) type {
    return struct {
        buffer: [capacity]Entry,
        head: usize,
        count: usize,

        const Self = @This();

        pub const Entry = struct {
            data: T,
            valid: bool = false,
        };

        pub fn init() Self {
            var buf = Self{
                .buffer = undefined,
                .head = 0,
                .count = 0,
            };
            // Initialize all entries as invalid
            for (&buf.buffer) |*entry| {
                entry.valid = false;
            }
            return buf;
        }

        /// Push an item; overwrites oldest when full (circular).
        pub fn push(self: *Self, item: T) void {
            self.buffer[self.head] = .{ .data = item, .valid = true };
            self.head = (self.head + 1) % capacity;
            if (self.count < capacity) self.count += 1;
        }

        /// Get by sequential (FIFO) index.
        pub fn get(self: *Self, index: usize) ?T {
            if (index >= self.count) return null;
            const physical = (self.head + capacity - self.count + index) % capacity;
            if (!self.buffer[physical].valid) return null;
            return self.buffer[physical].data;
        }

        pub fn isFull(self: *const Self) bool {
            return self.count >= capacity;
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.count == 0;
        }
    };
}

test "PiRingBuffer basic push and get" {
    var ring = PiRingBuffer(u32, 8).init();
    try std.testing.expect(ring.isEmpty());

    ring.push(10);
    ring.push(20);
    ring.push(30);
    try std.testing.expectEqual(@as(usize, 3), ring.count);

    try std.testing.expectEqual(@as(u32, 10), ring.get(0).?);
    try std.testing.expectEqual(@as(u32, 20), ring.get(1).?);
    try std.testing.expectEqual(@as(u32, 30), ring.get(2).?);
    try std.testing.expect(ring.get(3) == null);
}

test "PiRingBuffer circular overwrite" {
    var ring = PiRingBuffer(u32, 4).init();
    for (0..6) |i| ring.push(@intCast(i));
    // Buffer: [4, 5, 2, 3] with head=2
    try std.testing.expectEqual(@as(usize, 4), ring.count);
    try std.testing.expectEqual(@as(u32, 2), ring.get(0).?);
    try std.testing.expectEqual(@as(u32, 3), ring.get(1).?);
    try std.testing.expectEqual(@as(u32, 4), ring.get(2).?);
    try std.testing.expectEqual(@as(u32, 5), ring.get(3).?);
}
