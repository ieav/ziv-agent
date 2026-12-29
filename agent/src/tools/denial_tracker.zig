/// Denial tracker — track consecutive permission denials to prevent loops.
/// Falls back to prompting mode after too many consecutive denials.
///
/// 落地（2026-12-29，P65 2.5；此前这句只是承诺，实际只打一行警告）：
///   · auto 模式：连续拒绝到阈值后，本回合余下的灰区裁决不再交 LLM 分类器，
///     直接问用户（turn/ask.zig 的 classifier_suspended；下一条真实用户输入
///     时解除）；
///   · 其它模式：只打印提示（default 本来就在问；dont_ask 是用户显式选的
///     "一律拒"，不回退）。
const std = @import("std");

pub const DenialTracker = struct {
    consecutive_denials: u32,
    total_denials: u32,
    max_consecutive: u32, // threshold to fall back to prompt mode (auto) / warn (others)

    const Self = @This();

    pub fn init(max_consecutive: u32) Self {
        return .{
            .consecutive_denials = 0,
            .total_denials = 0,
            .max_consecutive = max_consecutive,
        };
    }

    /// Record a denial. Returns true if we should fall back to prompting.
    pub fn recordDenial(self: *Self) bool {
        self.consecutive_denials += 1;
        self.total_denials += 1;
        return self.consecutive_denials >= self.max_consecutive;
    }

    /// Record an approval — resets consecutive counter.
    pub fn recordApproval(self: *Self) void {
        self.consecutive_denials = 0;
    }

    /// Check if we're in denial loop territory.
    pub fn isLooping(self: *const Self) bool {
        return self.consecutive_denials >= self.max_consecutive;
    }

    /// Reset all counters.
    pub fn reset(self: *Self) void {
        self.consecutive_denials = 0;
        self.total_denials = 0;
    }
};

test "DenialTracker" {
    var tracker = DenialTracker.init(3);
    try std.testing.expect(!tracker.isLooping());

    _ = tracker.recordDenial();
    _ = tracker.recordDenial();
    try std.testing.expect(!tracker.isLooping());

    const should_prompt = tracker.recordDenial();
    try std.testing.expect(should_prompt);
    try std.testing.expect(tracker.isLooping());

    tracker.recordApproval();
    try std.testing.expect(!tracker.isLooping());
    try std.testing.expectEqual(@as(u32, 3), tracker.total_denials);
}
