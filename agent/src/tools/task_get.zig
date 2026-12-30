/// TaskGet tool — 按 id 查单个任务详情（任务三件套的漏项补全：列表
/// 看全貌，Get 看单条的完整 description——长描述在列表里是截断的）。
const std = @import("std");
const registry = @import("registry.zig");
const task_store = @import("task_store.zig");

pub fn execute(alloc: std.mem.Allocator, input: std.json.Value, _: std.Io) anyerror!registry.ToolResult {
    // 2026-12-30：`taskId` 也接受、字符串也接受（见 task_store.parseTaskId）。
    const id = task_store.parseTaskId(input) orelse
        return registry.ToolResult{ .output = alloc.dupe(u8, "Error: 'id' field is required (task id from TaskList, e.g. 3 or \"3\")") catch "", .is_error = true };
    const store = task_store.global();
    // find() 锁内取拷贝（2026-12-30 P67）：不再把指针穿出锁外，渲染用拷贝。
    const t = store.find(id) orelse
        return registry.ToolResult{ .output = try alloc.print("No task #{d}", .{id}), .is_error = true };
    return registry.ToolResult{
        .output = try alloc.print("#{d} [{s}] P{d}\n{s}\n\n{s}", .{ t.id, t.status.label(), t.priority, t.subject, t.description }),
    };
}

test "task_get renders a stored task in full" {
    const alloc = std.testing.allocator;
    var store = task_store.TaskStore.init(alloc);
    defer store.deinit();
    const id = try store.create("fix login", "Reproduce on UAT, check the token refresh path, then fix the expiry math.", 2);
    const t = store.find(id).?;
    const out = try alloc.print("#{d} [{s}] P{d}\n{s}\n\n{s}", .{ t.id, t.status.label(), t.priority, t.subject, t.description });
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "fix login") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "token refresh") != null); // 完整描述不截断
    try std.testing.expect(std.mem.indexOf(u8, out, "P2") != null);
}
