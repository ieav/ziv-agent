/// Tool orchestration — partition tool calls into concurrency-safe/unsafe batches.
/// Safe tools execute in parallel, unsafe tools execute serially.
const std = @import("std");
const registry = @import("registry.zig");
const code_index = @import("../knowledge/code_index.zig");
const math = @import("../math/mod.zig");
const cancel = @import("../util/cancel.zig");
const util_time = @import("../util/time.zig");
const hooks = @import("../hooks/hooks.zig");
const bg_tasks = @import("bg_tasks.zig");

pub const ToolCall = struct {
    tool_name: []const u8,
    input: std.json.Value,
    tool_use_id: []const u8,
};

pub const ToolCallBatch = struct {
    is_concurrency_safe: bool,
    calls: []const ToolCall,
};

pub const BatchResult = struct {
    tool_use_id: []const u8,
    result: registry.ToolResult,
};

/// Partition tool calls into batches based on concurrency safety.
/// Adjacent safe calls are grouped together; unsafe calls stand alone.
pub fn partitionToolCalls(
    calls: []const ToolCall,
    tools_def: []const registry.ToolDefinition,
    allocator: std.mem.Allocator,
) ![]ToolCallBatch {
    var batches = std.ArrayList(ToolCallBatch).empty;
    defer batches.deinit(allocator);

    var safe_batch = std.ArrayList(ToolCall).empty;
    defer safe_batch.deinit(allocator);

    for (calls) |call| {
        const tool = findTool(tools_def, call.tool_name);
        const is_safe = if (tool) |t| t.isConcurrencySafe(call.input) else false;

        if (is_safe) {
            try safe_batch.append(allocator, call);
        } else {
            // Flush accumulated safe batch
            if (safe_batch.items.len > 0) {
                try batches.append(allocator, .{
                    .is_concurrency_safe = true,
                    .calls = try safe_batch.toOwnedSlice(allocator),
                });
            }
            // Unsafe call stands alone
            try batches.append(allocator, .{
                .is_concurrency_safe = false,
                .calls = try allocator.dupe(ToolCall, &[_]ToolCall{call}),
            });
        }
    }

    // Flush remaining safe batch
    if (safe_batch.items.len > 0) {
        try batches.append(allocator, .{
            .is_concurrency_safe = true,
            .calls = try safe_batch.toOwnedSlice(allocator),
        });
    }

    return batches.toOwnedSlice(allocator);
}

/// 一个并行批次最多同时在飞的调用数：压力 = 在飞后台任务数（与批量大小无关）。
pub fn batchCap(hw: usize) usize {
    return @max(math.effectiveConcurrency(bg_tasks.runningCount(), hw), 1);
}

/// Execute batches — safe batches run in parallel, unsafe batches serially.
///
/// Parallelism model: one thread per call, spawned in waves bounded by the
/// e-based concurrency function (effectiveConcurrency(0, hw)). This replaces
/// the old per-batch ThreadPool, which — for every batch — initialized a
/// pool, spawned hw/2 idle-polling workers, and joined/destroyed them, even
/// for two-call batches. Threads now exist only while there is work, in the
/// amount there is work for; join() replaces both the worker nanosleep
/// polling and the submitter's 1ms spin-wait. A spawn failure degrades that
/// single call to serial — semantics never depend on the pool existing.
pub fn executeBatches(
    batches: []const ToolCallBatch,
    allocator: std.mem.Allocator,
    io: std.Io,
    tools_def: []const registry.ToolDefinition,
) ![]BatchResult {
    var results = std.ArrayList(BatchResult).empty;
    defer results.deinit(allocator);

    const hw = std.Thread.getCpuCount() catch 4;
    // e 自适应并发的压力输入（2026-12-30，P66 修正）：公式 hw/(1+load/hw) 的语义是
    // "系统压力越大留越多余量"。此前喂的是本批排队的调用数——活越多 worker 越少
    // （8 核 16 个并行调用只给 3 个，2 个反而 6 个），正撞设计意图。ziv 自己的后台
    // 任务（Bash run_in_background）是唯一真实的压力源；没有后台任务时走 auto
    // 分支（hw/2，封顶 8）。见 batchCap()。
    const cap = batchCap(hw);

    for (batches) |batch| {
        if (batch.is_concurrency_safe and batch.calls.len > 1) {
            const ctxs = try allocator.alloc(ParallelCall, batch.calls.len);
            defer allocator.free(ctxs);
            const threads = try allocator.alloc(?std.Thread, batch.calls.len);
            defer allocator.free(threads);

            // Wave execution: at most `cap` calls in flight at once.
            var start: usize = 0;
            while (start < batch.calls.len) {
                const wave_end = @min(start + cap, batch.calls.len);
                for (batch.calls[start..wave_end], start..) |call, i| {
                    ctxs[i] = .{ .call = call, .allocator = allocator, .io = io, .tools_def = tools_def };
                    threads[i] = std.Thread.spawn(.{}, parallelCallThread, .{&ctxs[i]}) catch null;
                    if (threads[i] == null) {
                        // Spawn failed — run this call on the current thread.
                        parallelCallThread(&ctxs[i]);
                    }
                }
                // Blocking join replaces the old spin-wait; result writes
                // happen-before join returns.
                for (batch.calls[start..wave_end], start..) |_, i| {
                    if (threads[i]) |t| t.join();
                }
                start = wave_end;
            }

            for (ctxs) |*c| {
                try results.append(allocator, .{ .tool_use_id = c.call.tool_use_id, .result = c.result });
            }
        } else {
            // Serial execution for unsafe tools (and single-call batches)
            for (batch.calls) |call| {
                const result = executeToolCall(call, allocator, io, tools_def);
                try results.append(allocator, .{ .tool_use_id = call.tool_use_id, .result = result });
            }
        }
    }

    return results.toOwnedSlice(allocator);
}

fn findTool(tools_def: []const registry.ToolDefinition, name: []const u8) ?*const registry.ToolDefinition {
    for (tools_def) |*tool| {
        if (tool.matchesName(name)) return tool;
    }
    return null;
}

/// Per-call context handed to worker threads.
const ParallelCall = struct {
    call: ToolCall,
    allocator: std.mem.Allocator,
    io: std.Io,
    tools_def: []const registry.ToolDefinition,
    result: registry.ToolResult = .{ .output = "", .is_error = true }, // 空串是 free 容忍的唯一字面量；worker 必先赋值
};

fn parallelCallThread(ctx: *ParallelCall) void {
    ctx.result = executeToolCall(ctx.call, ctx.allocator, ctx.io, ctx.tools_def);
}

fn executeToolCall(
    call: ToolCall,
    allocator: std.mem.Allocator,
    io: std.Io,
    tools_def: []const registry.ToolDefinition,
) registry.ToolResult {
    // Ownership rule: ToolResult.output transfers to history, which FREES
    // it (freeContentBlocks) — every output must therefore be allocator-
    // owned. A string literal here would crash /clear and compaction.
    // (OOM degrade: an empty string is the one literal free() tolerates —
    // Allocator.free no-ops on zero-length slices.)
    if (cancel.toolBatchCancelled()) {
        // User cancelled the batch (Esc): every not-yet-started call
        // short-circuits to an error result — the tool_use id STILL gets
        // a tool_result, so history stays API-valid, and the batch
        // finishes fast instead of running the remaining calls.
        return .{ .output = allocator.dupe(u8, "cancelled by user (not run)") catch "", .is_error = true };
    }
    const tool = findTool(tools_def, call.tool_name) orelse
        return .{ .output = allocator.dupe(u8, "Tool not found") catch "", .is_error = true };

    // M6 Hooks：PreToolUse（权限已在此之前的审批阶段通过；exit 2 → 阻断
    // 消息作为 tool_result 回给模型）。顺序恒定：权限 → Pre → 执行 → Post。
    if (hooks.preToolUse(allocator, io, call.tool_name, call.input)) |block_msg| {
        return .{ .output = block_msg, .is_error = true };
    }
    const result = tool.execute(allocator, call.input, io) catch
        registry.ToolResult{ .output = allocator.dupe(u8, "Tool execution error") catch "", .is_error = true };
    hooks.postToolUse(allocator, io, call.tool_name, call.input, result.output);
    return result;
}

test "partitionToolCalls" {
    const alloc = std.testing.allocator;
    const tools_list = registry.default_tools;

    const calls = [_]ToolCall{
        .{ .tool_name = "FileRead", .input = .null, .tool_use_id = "1" },
        .{ .tool_name = "FileRead", .input = .null, .tool_use_id = "2" },
        .{ .tool_name = "FileWrite", .input = .null, .tool_use_id = "3" },
        .{ .tool_name = "FileRead", .input = .null, .tool_use_id = "4" },
    };

    const batches = try partitionToolCalls(&calls, tools_list, alloc);
    defer {
        for (batches) |b| alloc.free(b.calls);
        alloc.free(batches);
    }

    // Should have 3 batches: [safe: 1,2] [unsafe: 3] [safe: 4]
    try std.testing.expectEqual(@as(usize, 3), batches.len);
    try std.testing.expect(batches[0].is_concurrency_safe);
    try std.testing.expectEqual(@as(usize, 2), batches[0].calls.len);
    try std.testing.expect(!batches[1].is_concurrency_safe);
    try std.testing.expect(batches[2].is_concurrency_safe);
}

test "batchCap: pressure is background load, never the batch size (2026-12-30)" {
    // 旧实现把批量里排队的调用数当压力喂给 hw/(1+load/hw)：8 核 16 个并行调用
    // 只给 3 个 worker，2 个调用反而 6 个。现在压力 = 在飞后台任务数。
    if (bg_tasks.runningCount() != 0) return; // 别的测试留下的在飞任务：无压力形态无法验
    const hw: usize = 8;
    const auto = math.effectiveConcurrency(0, hw);
    try std.testing.expectEqual(auto, batchCap(hw));
    try std.testing.expectEqual(@as(usize, 4), auto); // hw/2
    // 旧公式在 16 个调用时的值——必须比 auto 少，证明那时确实是反的。
    try std.testing.expect(math.effectiveConcurrency(16, hw) < auto);
    // 1 核机器永远串行。
    try std.testing.expectEqual(@as(usize, 1), batchCap(1));
}

test "executeBatches runs safe batch in parallel with ordered results" {
    defer code_index.closeGlobal(); // FileRead in the batch opens the global index lazily
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // Prepare a temp file for the concurrent FileReads.
    const tmp_path = "/tmp/ziv_orch_parallel_test.txt";
    {
        var io2_state = std.Io.Threaded.init(alloc, .{});
        defer io2_state.deinit();
        try std.Io.Dir.cwd().writeFile(io2_state.io(), .{ .sub_path = tmp_path, .data = "PARALLEL_OK" });
    }
    defer {
        var io3_state = std.Io.Threaded.init(alloc, .{});
        defer io3_state.deinit();
        std.Io.Dir.cwd().deleteFile(io3_state.io(), tmp_path) catch {};
    }

    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(alloc);
    try obj.put(alloc, "path", .{ .string = tmp_path });

    const calls = [_]ToolCall{
        .{ .tool_name = "FileRead", .input = .{ .object = obj }, .tool_use_id = "t1" },
        .{ .tool_name = "FileRead", .input = .{ .object = obj }, .tool_use_id = "t2" },
        .{ .tool_name = "FileRead", .input = .{ .object = obj }, .tool_use_id = "t3" },
        .{ .tool_name = "FileRead", .input = .{ .object = obj }, .tool_use_id = "t4" },
    };

    const batches = try partitionToolCalls(&calls, registry.default_tools, alloc);
    defer {
        for (batches) |b| alloc.free(b.calls);
        alloc.free(batches);
    }

    const results = try executeBatches(batches, alloc, io, registry.default_tools);
    defer alloc.free(results);

    try std.testing.expectEqual(@as(usize, 4), results.len);
    // Results come back in the original call order.
    const expected_ids = [_][]const u8{ "t1", "t2", "t3", "t4" };
    for (results, expected_ids) |r, want| {
        try std.testing.expectEqualStrings(want, r.tool_use_id);
        try std.testing.expect(!r.result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.result.output, "PARALLEL_OK") != null);
        alloc.free(r.result.output);
    }
}

test "executeBatches preserves order across many calls (wave looping)" {
    defer code_index.closeGlobal(); // FileRead in the batch opens the global index lazily
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // 16 calls — more than typical e-based caps, forcing multi-wave execution.
    const tmp_path = "/tmp/ziv_orch_waves_test.txt";
    {
        var io2_state = std.Io.Threaded.init(alloc, .{});
        defer io2_state.deinit();
        try std.Io.Dir.cwd().writeFile(io2_state.io(), .{ .sub_path = tmp_path, .data = "WAVE_OK" });
    }
    defer {
        var io3_state = std.Io.Threaded.init(alloc, .{});
        defer io3_state.deinit();
        std.Io.Dir.cwd().deleteFile(io3_state.io(), tmp_path) catch {};
    }

    var obj: std.json.ObjectMap = .empty;
    defer obj.deinit(alloc);
    try obj.put(alloc, "path", .{ .string = tmp_path });

    var calls: [16]ToolCall = undefined;
    for (&calls, 0..) |*c, i| {
        c.* = .{ .tool_name = "FileRead", .input = .{ .object = obj }, .tool_use_id = "w1" };
        c.tool_use_id = switch (i % 3) {
            0 => "a",
            1 => "b",
            else => "c",
        };
    }

    const batches = try partitionToolCalls(&calls, registry.default_tools, alloc);
    defer {
        for (batches) |b| alloc.free(b.calls);
        alloc.free(batches);
    }
    const results = try executeBatches(batches, alloc, io, registry.default_tools);
    defer {
        for (results) |r| alloc.free(r.result.output);
        alloc.free(results);
    }

    try std.testing.expectEqual(@as(usize, 16), results.len);
    for (results) |r| {
        try std.testing.expect(!r.result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, r.result.output, "WAVE_OK") != null);
    }
}

test "executeBatches cancel short-circuits remaining calls (all ids keep results)" {
    defer code_index.closeGlobal(); // FileRead in the batch opens the global index lazily
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    defer cancel.toolBatchReset(); // never leak a `true` into other tests
    const io = io_state.io();

    // Two serial Bash calls (Bash is never concurrency-safe → one batch
    // each): the first hangs with timeout 0, the second must NEVER run.
    // 复合形态：裸 `sleep 30` 会被 bash 的前台 sleep 护栏在 spawn 前拒绝，
    // 到不了被 cancel 打断的现场。
    var slow_obj: std.json.ObjectMap = .empty;
    defer slow_obj.deinit(alloc);
    try slow_obj.put(alloc, "command", .{ .string = "sleep 30; echo x" });
    try slow_obj.put(alloc, "timeout", .{ .integer = 0 });
    var ok_obj: std.json.ObjectMap = .empty;
    defer ok_obj.deinit(alloc);
    try ok_obj.put(alloc, "command", .{ .string = "printf RAN" });

    const calls = [_]ToolCall{
        .{ .tool_name = "Bash", .input = .{ .object = slow_obj }, .tool_use_id = "slow" },
        .{ .tool_name = "Bash", .input = .{ .object = ok_obj }, .tool_use_id = "never" },
    };

    const batches = try partitionToolCalls(&calls, registry.default_tools, alloc);
    defer {
        for (batches) |b| alloc.free(b.calls);
        alloc.free(batches);
    }

    // Fire the cancel ~300ms in, while `sleep 30` is mid-flight.
    const canceller = try std.Thread.spawn(.{}, struct {
        fn run() void {
            const t0 = util_time.nowMillis();
            while (util_time.nowMillis() - t0 < 300) {
                util_time.sleepMs(10);
            }
            cancel.toolBatchCancel();
        }
    }.run, .{});
    canceller.detach();

    const t0 = util_time.nowMillis();
    const results = try executeBatches(batches, alloc, io, registry.default_tools);
    defer {
        // Both outputs are allocator-owned (the history ownership rule).
        for (results) |r| alloc.free(r.result.output);
        alloc.free(results);
    }
    const elapsed = util_time.nowMillis() - t0;

    // Every call yields a result, in the original order — the invariant
    // the REPL's history validity depends on (one tool_result per
    // tool_use id, whatever happened).
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expectEqualStrings("slow", results[0].tool_use_id);
    try std.testing.expectEqualStrings("never", results[1].tool_use_id);
    // First: killed mid-flight by the cancel watchdog.
    try std.testing.expect(results[0].result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, results[0].result.output, "cancelled by user") != null);
    // Second: short-circuited before starting.
    try std.testing.expect(results[1].result.is_error);
    try std.testing.expectEqualStrings("cancelled by user (not run)", results[1].result.output);
    // Bounded: cancelled at ~300ms, never anywhere near `sleep 30`.
    try std.testing.expect(elapsed < 10_000);
}
