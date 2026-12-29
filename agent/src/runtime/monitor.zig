/// Runtime monitor — periodically runs detection rules and reports issues.
///
/// 2026-12-11 接上用起来（它此前只被"喂常量"地跑着）：
///   · 原始设计（DESIGN §三）是**一个后台线程**每 30 s 跑一遍规则，失败的规则
///     发事件、能自动修的修、需要人介入的通知 REPL。线程版从未启动过：总线
///     只允许主线程 emit（环下标不是原子的），而规则实际由 60 s 的健康检查
///     定时任务在主线程驱动同一个 `runChecks`——回合中的 UI 片刻也会跑。
///     调度这件事已经有主了，线程那几个函数（start / stop / monitorLoop，
///     后者还有一句实参与 emit 签名不符、因从未被分析而没报错的调用）删掉。
///   · 规则的结果现在有四个去处：`[monitor]` 提示行（没过的规则一变就打，
///     healthCheckTask）、`/context` 的检测规则栏、**退出存档的会话信号**
///     （哪些规则没过、各几次——给教训提取当线索，见 memory_ops
///     sessionSignalsText）、本文件自己的计数（runChecksCounted）。
///   · 哪些规则真的有数据源：`ruleHasDataSource`。没有的（并发压力——在飞任务
///     数没有便宜的读法；内存占用自 2026-12-29 起喂 RSS，Windows 上仍无）在
///     /context 里如实标"未启用"，不再显示成"全部通过"。
const std = @import("std");
const rules = @import("rules.zig");
pub const FailedCheck = rules.FailedCheck;
const builtin = @import("builtin_rules.zig");

/// 每条规则各失败了几次（按下标；规则表是编译期的，不会超过这个数）。
pub const MAX_RULES: usize = 16;

pub const RuntimeMonitor = struct {
    allocator: std.mem.Allocator,
    rules_list: []const rules.RuntimeRule,
    context: rules.RuntimeContext,
    total_checks: std.atomic.Value(usize),
    total_failures: std.atomic.Value(usize),
    /// 每条规则没过的**次数**——按"失败集合发生变化"计（一次事故一条），不按
    /// 检查的 tick 计；否则一条一直没过的规则每次检查都 +1，2 小时的会话在
    /// 退出存档里就是"x120"。/context 的现场检查不计。
    rule_fail_counts: [MAX_RULES]u32 = @splat(0),
    /// 2026-11-10 #2：/context 现场检查前同步实测原子量。
    live_llm_calls: ?*std.atomic.Value(u32) = null,
    live_llm_429s: ?*std.atomic.Value(u32) = null,
    live_est_tokens: ?*std.atomic.Value(u32) = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .rules_list = builtin.builtin_rules,
            .context = .{
                .memory_used_bytes = 0,
                .memory_limit_bytes = 100 * 1024 * 1024,
                .memory_entry_count = 0,
                .api_calls_last_minute = 0,
                .api_rate_limit = 60,
                .db_integrity_ok = true,
                .current_tokens = 0,
                .max_tokens = 128000,
                .task_failed_count = 0,
                .task_total_count = 0,
                .network_timeout_count = 0,
                .active_tasks = 0,
                .max_concurrent_tasks = 4,
            },
            .total_checks = std.atomic.Value(usize).init(0),
            .total_failures = std.atomic.Value(usize).init(0),
        };
    }

    /// 2026-11-10 #2：实测原子量同步——规则吃真实 429/上下文水位。
    pub fn setLiveStats(
        self: *Self,
        calls: *std.atomic.Value(u32),
        errs: *std.atomic.Value(u32),
        tokens: *std.atomic.Value(u32),
    ) void {
        self.live_llm_calls = calls;
        self.live_llm_429s = errs;
        self.live_est_tokens = tokens;
    }

    pub fn syncLiveStats(self: *Self) void {
        if (self.live_llm_429s) |c| self.context.api_rate_limited_count = c.load(.monotonic);
        if (self.live_est_tokens) |t| self.context.current_tokens = t.load(.monotonic);
        if (self.live_llm_calls) |l| self.context.api_calls_last_minute = l.load(.monotonic);
    }

    pub fn updateContext(self: *Self, ctx: rules.RuntimeContext) void {
        self.context = ctx;
    }

    /// Run all checks once and return failures. 不发事件、不计数——纯检查
    /// （/context 的现场检查用它；healthCheckTask 先跑它、再按需记一次）。
    pub fn runChecks(self: *Self, failures: *std.ArrayList(rules.FailedCheck)) !void {
        for (self.rules_list) |rule| {
            const result = rule.check_fn(&self.context);
            switch (result) {
                .pass => {},
                .fail => |info| try failures.append(self.allocator, info),
            }
        }
    }

    /// 记一次检查（总次数）。每一次健康检查都计，不管有没有失败。
    pub fn noteCheck(self: *Self) void {
        _ = self.total_checks.fetchAdd(1, .monotonic);
    }

    /// 把一次检查的失败记进计数（没过的规则各一次）。返回这次有没有
    /// critical / error 级的规则没过（需要人介入的那种）。调用方决定哪些次
    /// 计入——健康检查只在失败集合变化时计（一次事故一条）。
    pub fn noteFailures(self: *Self, failures: *std.ArrayList(rules.FailedCheck)) bool {
        var needs_user = false;
        for (self.rules_list, 0..) |rule, i| {
            var failed = false;
            for (failures.items) |f| {
                if (std.mem.eql(u8, f.rule_id, rule.id)) failed = true;
            }
            if (!failed) continue;
            _ = self.total_failures.fetchAdd(1, .monotonic);
            if (i < MAX_RULES) self.rule_fail_counts[i] += 1;
            if (rule.severity == .critical or rule.severity == .@"error") needs_user = true;
        }
        return needs_user;
    }

    /// runChecks + 每次都计（总次数与失败都计）。测试和"每次都要计"的调用方用。
    pub fn runChecksCounted(self: *Self, failures: *std.ArrayList(rules.FailedCheck)) !bool {
        try self.runChecks(failures);
        self.noteCheck();
        return self.noteFailures(failures);
    }

    /// 换一段对话（/clear、/resume）：计数归零——会话信号不跨对话，按规则
    /// 的计数也一样。
    pub fn resetFailCounts(self: *Self) void {
        self.rule_fail_counts = @splat(0);
        self.total_checks.store(0, .monotonic);
        self.total_failures.store(0, .monotonic);
    }

    /// 这条规则有没有真的数据源。没有的规则喂的是常量，永远不会没过——
    /// 报"通过"是假安心，/context 里标"未启用"。
    /// mem_usage_high 自 2026-12-29（P65 2.5）起喂 RSS：读得到的平台启用，
    /// 读不到的（Windows）仍标未启用。concurrency_pressure 仍无数据源。
    pub fn ruleHasDataSource(rule_id: []const u8) bool {
        if (std.mem.eql(u8, rule_id, "mem_usage_high")) return @import("../util/rss.zig").residentBytes() != null;
        return !std.mem.eql(u8, rule_id, "concurrency_pressure");
    }

    pub fn stats(self: *const Self) MonitorStats {
        return .{
            .total_checks = self.total_checks.load(.monotonic),
            .total_failures = self.total_failures.load(.monotonic),
            .rules_count = self.rules_list.len,
        };
    }

    /// 没过的规则按次数从多到少写成一串：`context_overflow x4, api_rate_limit x1`。
    /// 返回列了几条（0 = 一条都没没过过）。
    pub fn warnSummary(self: *const Self, w: *std.Io.Writer, max_rules: usize) !usize {
        var idx: [MAX_RULES]usize = undefined;
        var n: usize = 0;
        const count = @min(self.rules_list.len, MAX_RULES);
        for (0..count) |i| {
            if (self.rule_fail_counts[i] == 0) continue;
            var at: usize = n;
            while (at > 0 and self.rule_fail_counts[idx[at - 1]] < self.rule_fail_counts[i]) at -= 1;
            var k: usize = n;
            while (k > at) : (k -= 1) idx[k] = idx[k - 1];
            idx[at] = i;
            n += 1;
        }
        var listed: usize = 0;
        for (idx[0..n]) |i| {
            if (listed == max_rules) break;
            if (listed > 0) try w.writeAll(", ");
            try w.print("{s} x{d}", .{ self.rules_list[i].id, self.rule_fail_counts[i] });
            listed += 1;
        }
        return listed;
    }
};

comptime {
    // 超出 MAX_RULES 的规则会被静默漏计：规则表变大的那一刻就要在这里报错。
    std.debug.assert(builtin.builtin_rules.len <= MAX_RULES);
}

pub const MonitorStats = struct {
    total_checks: usize,
    total_failures: usize,
    rules_count: usize,
};

test "RuntimeMonitor runChecks" {
    var monitor = RuntimeMonitor.init(std.testing.allocator);

    // Default context should pass all checks
    var failures: std.ArrayList(rules.FailedCheck) = .empty;
    defer failures.deinit(std.testing.allocator);

    try monitor.runChecks(&failures);
    try std.testing.expectEqual(@as(usize, 0), failures.items.len);
    // 纯检查不计数；健康检查的那一次才计。
    try std.testing.expectEqual(@as(usize, 0), monitor.stats().total_checks);
    _ = try monitor.runChecksCounted(&failures);
    const s = monitor.stats();
    try std.testing.expectEqual(@as(usize, 1), s.total_checks);
}

test "runChecksCounted counts failing rules per rule and flags the ones that need the user (2026-12-11)" {
    const alloc = std.testing.allocator;
    var monitor = RuntimeMonitor.init(alloc);
    var failures: std.ArrayList(rules.FailedCheck) = .empty;
    defer failures.deinit(alloc);

    // 上下文过 61.8%：warning 级——计数，但不算"需要人介入"。
    monitor.updateContext(monitor.context);
    monitor.context.current_tokens = 90_000;
    monitor.context.max_tokens = 100_000;
    monitor.context.api_rate_limited_count = 2;
    for (0..3) |_| {
        failures.clearRetainingCapacity();
        try std.testing.expect(!try monitor.runChecksCounted(&failures));
    }
    try std.testing.expectEqual(@as(usize, 3), monitor.stats().total_checks);
    try std.testing.expectEqual(@as(usize, 6), monitor.stats().total_failures); // 两条规则 × 3 次
    {
        var buf: [256]u8 = undefined;
        var fw = std.Io.Writer.fixed(&buf);
        try std.testing.expectEqual(@as(usize, 2), try monitor.warnSummary(&fw, 4));
        // 次数相同按规则表顺序。
        try std.testing.expectEqualStrings("api_rate_limit x3, context_overflow x3", fw.buffered());
    }
    // /context 的现场检查不计数。
    failures.clearRetainingCapacity();
    try monitor.runChecks(&failures);
    try std.testing.expectEqual(@as(usize, 3), monitor.stats().total_checks);

    // critical 级规则没过（库完整性）：需要人介入。
    monitor.context.db_integrity_ok = false;
    failures.clearRetainingCapacity();
    try std.testing.expect(try monitor.runChecksCounted(&failures));
    {
        var buf: [256]u8 = undefined;
        var fw = std.Io.Writer.fixed(&buf);
        try std.testing.expectEqual(@as(usize, 2), try monitor.warnSummary(&fw, 2)); // 上限 2：只列次数最多的前 2 条
        try std.testing.expect(std.mem.indexOf(u8, fw.buffered(), "storage_corruption") == null);
    }
    // 没有数据源的规则如实标出来。mem_usage_high 自 2026-12-29 起喂 RSS：
    // 读得到的平台（macOS / Linux）有数据源，读不到的（Windows）仍标未启用。
    try std.testing.expect(RuntimeMonitor.ruleHasDataSource("mem_usage_high") == (@import("../util/rss.zig").residentBytes() != null));
    try std.testing.expect(!RuntimeMonitor.ruleHasDataSource("concurrency_pressure"));
    try std.testing.expect(RuntimeMonitor.ruleHasDataSource("context_overflow"));
}
