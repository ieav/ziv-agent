/// Event bus — 事件环（π ring buffer 存最近 1024 条，读者只有 summarize：健康检查与
/// 退出存档的"会话信号"）。2026-12-29 P65 A5：零订阅者的 pub/sub 半边已删。
///
/// 2026-12-11：这套总线从落地起就**没有任何订阅方**——事件只进 π 环，环的唯一
/// 读者是已并入提取的反思引擎。现在：
///   · 环的读者是"会话信号"（session/memory_ops.zig sessionSignalsText）：退出
///     存档时把这一会儿出过的问题（工具报错、子代理失败、思考吃光预算、用户
///     打断、健康检查告警）的计数写进转录尾部，给教训提取当线索——只收异常，
///     例行事件（提问开始 / 结束、记忆更新…）不进存档；
///   · 每种事件都有发送方了（见 EventType 各项注释）。
///
/// 线程：emit 可以从任意线程调（agent_dispatch 在工具线程上报子代理的完成 /
/// 失败）——环的下标不是原子的，所以 emit / clear / summarize
/// 由一把自旋锁护住（临界区是 memcpy 级）。订阅方至今为零；有的话处理器在
/// **调用线程**上同步执行，所以需要主线程语义的订阅方只能由主线程上的 emit
/// 触发。
const std = @import("std");
const time_mod = @import("../util/time.zig");
const math = @import("../math/mod.zig");

pub const EventType = enum {
    task_completed, // 子代理扇出全部成功（tools/agent_dispatch.zig）
    task_failed, // 子代理扇出有失败（同上）
    memory_updated, // 一批事实落库（session/memory_ops.zig）
    knowledge_updated, // 提取给知识图谱加了节点 / 边（同上）
    lessons_produced, // 这批事实里有教训（lesson_learned）
    budget_burned, // 思考吃光输出预算、请求被重发（repl.zig 恢复梯子）
    error_detected, // 工具报错（repl.zig）
    resource_warning, // 健康检查有规则没过（memory_ops.zig healthCheckTask）
    user_query_start,
    user_query_end,
    user_intervention_needed, // 健康检查里有 critical / error 级规则没过
    user_concern_raised, // 用户在生成中按 Esc 打断
    diagnosis_completed, // /diagnose 跑完
    research_started,
    research_completed, // /research
    solution_selected, // plan 模式下用户批准了方案
};

/// P3: typed payloads (numbers only — no borrowed strings, so the π ring
/// history is lifetime-safe by construction and any later reader can read
/// old events without dangling).
pub const EventData = union(EventType) {
    task_completed: struct { jobs: u8 },
    task_failed: struct { ok: u8, failed: u8 },
    memory_updated: struct { stored: u8 },
    knowledge_updated: struct { added: u8 },
    lessons_produced: struct { count: u8, background: bool },
    budget_burned: void,
    error_detected: struct { errors: u32 },
    resource_warning: struct { failed_checks: u8 },
    user_query_start: void,
    user_query_end: struct { tools: u32, errors: u32 },
    user_intervention_needed: void,
    user_concern_raised: void,
    diagnosis_completed: void,
    research_started: void,
    research_completed: void,
    solution_selected: void,
};

pub const Event = struct {
    event_type: EventType,
    timestamp: i64,
    data: EventData,
};

pub const EventBus = struct {
    allocator: std.mem.Allocator,
    event_log: math.PiRingBuffer(Event, 1024),

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator) Self {
        return .{
            .allocator = allocator,
            .event_log = math.PiRingBuffer(Event, 1024).init(),
        };
    }

    pub fn deinit(self: *Self) void {
        _ = self; // 2026-12-29 P65 A5：订阅表删除后没有需要释放的东西（环是定长数组）
    }

    /// 自旋锁（std.Thread.Mutex 在 0.17 已移除）：环的下标不是原子的，而
    /// agent_dispatch 在工具线程上 emit。没有等待方，临界区是 memcpy 级。
    var bus_lock = std.atomic.Value(bool).init(false);

    fn lock() void {
        while (bus_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {}
    }

    fn unlock() void {
        bus_lock.store(false, .release);
    }

    /// 任意线程可调（见文件头）。
    pub fn emit(self: *Self, data: EventData) void {
        const event = Event{
            .event_type = std.meta.activeTag(data),
            .timestamp = time_mod.nowMillis(),
            .data = data,
        };

        {
            lock();
            defer unlock();
            // Log to π ring buffer
            self.event_log.push(event);
        }
    }

    /// 丢掉环里的全部事件（换一段对话：/clear、/resume——会话信号不跨对话）。
    pub fn clear(self: *Self) void {
        lock();
        defer unlock();
        self.event_log.count = 0;
        self.event_log.head = 0;
    }

    /// 环里的事件数（没有并发 emit 时读；测试用）。
    pub fn eventCount(self: *const Self) usize {
        return self.event_log.count;
    }

    /// 这一会儿"出过的问题"的计数（会话信号，2026-12-11）。只收异常类事件；
    /// 例行的（提问开始 / 结束、记忆更新…）不在这里。环满了会盖掉最早的，
    /// 所以是下限。
    pub const Signals = struct {
        tool_errors: u32 = 0,
        subagent_ok: u32 = 0,
        subagent_failed: u32 = 0,
        budget_burned: u32 = 0,
        health_warnings: u32 = 0,
        intervention_needed: u32 = 0,
        user_concerns: u32 = 0,

        pub fn any(self: Signals) bool {
            return self.tool_errors + self.subagent_failed + self.budget_burned +
                self.health_warnings + self.intervention_needed + self.user_concerns > 0;
        }
    };

    pub fn summarize(self: *Self, out: *Signals) void {
        lock();
        defer unlock();
        out.* = .{};
        const log = &self.event_log;
        var i: usize = 0;
        while (i < log.count) : (i += 1) {
            const evt = log.get(i) orelse continue;
            switch (evt.data) {
                .error_detected => |d| out.tool_errors += d.errors,
                .task_completed => |d| out.subagent_ok += d.jobs,
                .task_failed => |d| {
                    out.subagent_ok += d.ok;
                    out.subagent_failed += d.failed;
                },
                .budget_burned => out.budget_burned += 1,
                .resource_warning => |d| out.health_warnings += d.failed_checks,
                .user_intervention_needed => out.intervention_needed += 1,
                .user_concern_raised => out.user_concerns += 1,
                else => {},
            }
        }
    }
};

test "EventBus emit counts into the ring" {
    var bus = EventBus.init(std.testing.allocator);
    defer bus.deinit();

    bus.emit(.{ .task_completed = .{ .jobs = 2 } });
    try std.testing.expectEqual(@as(usize, 1), bus.eventCount());

    bus.emit(.{ .task_failed = .{ .ok = 1, .failed = 1 } });
    try std.testing.expectEqual(@as(usize, 2), bus.eventCount());
}

test "summarize counts only what went wrong; clear empties the ring (2026-12-11)" {
    var bus = EventBus.init(std.testing.allocator);
    defer bus.deinit();

    var sig: EventBus.Signals = .{};
    bus.summarize(&sig);
    try std.testing.expect(!sig.any());

    // 例行事件不进会话信号。
    bus.emit(.{ .user_query_start = {} });
    bus.emit(.{ .memory_updated = .{ .stored = 3 } });
    bus.emit(.{ .knowledge_updated = .{ .added = 2 } });
    bus.emit(.{ .lessons_produced = .{ .count = 1, .background = false } });
    bus.summarize(&sig);
    try std.testing.expect(!sig.any());

    // 异常类逐项计数。
    bus.emit(.{ .error_detected = .{ .errors = 1 } });
    bus.emit(.{ .error_detected = .{ .errors = 1 } });
    bus.emit(.{ .task_completed = .{ .jobs = 4 } });
    bus.emit(.{ .task_failed = .{ .ok = 6, .failed = 3 } });
    bus.emit(.{ .budget_burned = {} });
    bus.emit(.{ .budget_burned = {} });
    bus.emit(.{ .resource_warning = .{ .failed_checks = 2 } });
    bus.emit(.{ .user_intervention_needed = {} });
    bus.emit(.{ .user_concern_raised = {} });
    bus.summarize(&sig);
    try std.testing.expect(sig.any());
    try std.testing.expectEqual(@as(u32, 2), sig.tool_errors);
    try std.testing.expectEqual(@as(u32, 10), sig.subagent_ok);
    try std.testing.expectEqual(@as(u32, 3), sig.subagent_failed);
    try std.testing.expectEqual(@as(u32, 2), sig.budget_burned);
    try std.testing.expectEqual(@as(u32, 2), sig.health_warnings);
    try std.testing.expectEqual(@as(u32, 1), sig.intervention_needed);
    try std.testing.expectEqual(@as(u32, 1), sig.user_concerns);

    // 换一段对话：环清空，信号归零。
    bus.clear();
    try std.testing.expectEqual(@as(usize, 0), bus.eventCount());
    bus.summarize(&sig);
    try std.testing.expect(!sig.any());

    // 多线程 emit 不丢事件（锁护住环下标）。
    const Writer = struct {
        fn run(b: *EventBus) void {
            for (0..200) |_| b.emit(.{ .error_detected = .{ .errors = 1 } });
        }
    };
    const t1 = try std.Thread.spawn(.{}, Writer.run, .{&bus});
    const t2 = try std.Thread.spawn(.{}, Writer.run, .{&bus});
    Writer.run(&bus);
    t1.join();
    t2.join();
    try std.testing.expectEqual(@as(usize, 600), bus.eventCount());
    bus.summarize(&sig);
    try std.testing.expectEqual(@as(u32, 600), sig.tool_errors);
}
