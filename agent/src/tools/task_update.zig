/// TaskUpdate tool — change a task's status (pending/in_progress/completed).
const std = @import("std");
const registry = @import("registry.zig");
const task_store = @import("task_store.zig");

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    const task_id_str = registry.getStringField(input, "taskId") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: taskId") catch "", .is_error = true };
    const status = registry.getStringField(input, "status") orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Missing required field: status (pending|in_progress|completed)") catch "", .is_error = true };

    const task_id = std.fmt.parseInt(usize, task_id_str, 10) catch
        return registry.ToolResult{ .output = alloc.dupe(u8, "Invalid taskId: must be a number") catch "", .is_error = true };

    const store = task_store.global();
    const reason: []const u8 = switch (store.update(task_id, status)) {
        .ok => "",
        // 多 agent 下状态只许前进：迟到的子代理不能把别人标完的任务拉回去。
        .regression => "status only moves forward (pending → in_progress → completed); reopen is not supported",
        .unknown_id => "unknown task id",
        .bad_status => "invalid status",
    };
    if (reason.len > 0) {
        return registry.ToolResult{
            .output = try alloc.print("Task update failed: {s}", .{reason}),
            .is_error = true,
        };
    }

    const task = store.find(task_id).?;
    return registry.ToolResult{
        .output = try alloc.print("Task #{d} → {s} — {s}", .{ task.id, task.status.label(), task.subject }),
    };
}
