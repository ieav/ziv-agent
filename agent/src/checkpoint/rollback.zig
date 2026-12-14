/// Rollback engine — restore files to a previous checkpoint.
const std = @import("std");
const file_history = @import("file_history.zig");
const op_log = @import("op_log.zig");

pub const RollbackPoint = struct {
    op_id: [16]u8,
    tool_name: []const u8,
    timestamp: i64,
    files_affected: usize,
    /// Conversation length when the op was recorded: /rewind truncates the
    /// history back to this many messages (index-precise, unlike ms
    /// timestamps). The session-start sentinel rewinds to 1 (system only).
    history_len: usize,
    /// Conversation epoch at record time; a mismatch with the log's current
    /// epoch means the history was rewritten since (compact/clear/undo) and
    /// the dialogue part of the rewind must be skipped.
    epoch: u64,
    /// The owning turn's user prompt (borrowed from the op log's record —
    /// valid while the log owns its records). /rewind's display label.
    turn_label: []const u8,
};

pub const RollbackResult = struct {
    restored_files: []const []const u8,
    deleted_files: []const []const u8,
    errors: []const RollbackError,
};

pub const RollbackError = struct {
    file_path: []const u8,
    message: []const u8,
};

pub const RollbackPreview = struct {
    files_to_restore: usize,
    files_to_delete: usize,
    operations_to_undo: usize,
};

/// Sentinel op_id meaning "roll back everything (session start state)".
pub const session_start_op_id: [16]u8 = @splat(0);

pub const RollbackEngine = struct {
    history: *file_history.FileHistoryState,
    op_log: *op_log.OperationLog,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, history: *file_history.FileHistoryState, log: *op_log.OperationLog) Self {
        return .{
            .allocator = allocator,
            .history = history,
            .op_log = log,
        };
    }

    /// List all rollback points (operations that have snapshots and are rollback-safe).
    pub fn listRollbackPoints(self: *Self) ![]RollbackPoint {
        var points = std.ArrayList(RollbackPoint).empty;
        defer points.deinit(self.allocator);

        // 批次级回滚点（2026-12-15）：一个工具批次里的改文件调用共用一个快照
        // （批次开始前各文件的样子）。此前每个调用各列一点——选到同批次的第二个
        // 调用，恢复的仍是批次开始前的状态，把第一个调用的改动也一并撤掉了。
        // 现在同一快照只列第一个调用。
        var listed_snap: ?[16]u8 = null;
        for (self.op_log.records.items) |rec| {
            if (rec.rollback_safe and rec.snapshot_id != null) {
                if (listed_snap) |ls| {
                    if (std.mem.eql(u8, &ls, &rec.snapshot_id.?)) continue;
                }
                // Evicted snapshot (past the max-snapshots cap): the point
                // can no longer restore anything — listing it offered a
                // "rewind" that truncated the dialogue but restored no files.
                const snap_idx = self.history.findSnapshotForMessage(rec.snapshot_id.?) orelse continue;
                listed_snap = rec.snapshot_id;
                var files_affected: usize = 0;
                var iter = self.history.snapshots.items[snap_idx].backups.iterator();
                while (iter.next()) |_| {
                    files_affected += 1;
                }
                try points.append(self.allocator, .{
                    .op_id = rec.op_id,
                    .tool_name = rec.tool_name,
                    .timestamp = rec.timestamp,
                    .files_affected = files_affected,
                    .history_len = if (rec.history_len > 0) rec.history_len else 1,
                    .epoch = rec.epoch,
                    .turn_label = rec.turn_label,
                });
            }
        }

        return points.toOwnedSlice(self.allocator);
    }

    /// Preview what a rollback would do without executing it.
    pub fn previewRollback(self: *Self, target_op_id: [16]u8) !RollbackPreview {
        var preview = RollbackPreview{
            .files_to_restore = 0,
            .files_to_delete = 0,
            .operations_to_undo = 0,
        };

        // Find target operation index. The all-zero sentinel means
        // "undo everything back to the session start state".
        var target_idx: ?usize = null;
        if (std.mem.eql(u8, &target_op_id, &session_start_op_id)) {
            target_idx = std.math.maxInt(usize);
        }
        if (target_idx == null) {
            for (self.op_log.records.items, 0..) |rec, i| {
                if (std.mem.eql(u8, &rec.op_id, &target_op_id)) {
                    target_idx = i;
                    break;
                }
            }
        }
        if (target_idx == null) return error.OperationNotFound;

        // Count operations and files from target+1 to end. 与目标共用快照的
        // 记录（同一批次的后续调用）不算在「要撤销的操作」里——它们本来就
        // 不单独成点，恢复的也是同一个快照。
        const start_idx: usize = if (target_idx.? == std.math.maxInt(usize)) 0 else target_idx.? + 1;
        const target_snap: ?[16]u8 = if (target_idx.? == std.math.maxInt(usize)) null else self.op_log.records.items[target_idx.?].snapshot_id;
        var i: usize = start_idx;
        while (i < self.op_log.records.items.len) : (i += 1) {
            const rec = self.op_log.records.items[i];
            if (!rec.rollback_safe) continue; // 报错 / 没改动的操作：不恢复任何东西，也不算数
            if (rec.snapshot_id != null and target_snap != null and std.mem.eql(u8, &rec.snapshot_id.?, &target_snap.?)) continue;
            preview.operations_to_undo += 1;

            if (rec.snapshot_id) |sid| {
                if (self.history.findSnapshotForMessage(sid)) |snap_idx| {
                    var iter = self.history.snapshots.items[snap_idx].backups.iterator();
                    while (iter.next()) |entry| {
                        if (entry.value_ptr.backup_path != null) {
                            preview.files_to_restore += 1;
                        } else {
                            preview.files_to_delete += 1;
                        }
                    }
                }
            }
        }

        return preview;
    }

    /// Execute a rollback to the given operation point.
    /// Restores all files modified by operations after the target.
    /// Removes the undone operations from the log.
    pub fn rollbackTo(self: *Self, target_op_id: [16]u8, io: std.Io) !RollbackResult {
        var restored_list = std.ArrayList([]const u8).empty;
        defer restored_list.deinit(self.allocator);
        var deleted_list = std.ArrayList([]const u8).empty;
        defer deleted_list.deinit(self.allocator);
        var error_list = std.ArrayList(RollbackError).empty;
        defer error_list.deinit(self.allocator);

        // Find target operation. The all-zero sentinel means
        // "undo everything back to the session start state".
        var target_idx: ?usize = null;
        if (std.mem.eql(u8, &target_op_id, &session_start_op_id)) {
            target_idx = std.math.maxInt(usize);
        }
        if (target_idx == null) {
            for (self.op_log.records.items, 0..) |rec, i| {
                if (std.mem.eql(u8, &rec.op_id, &target_op_id)) {
                    target_idx = i;
                    break;
                }
            }
        }
        if (target_idx == null) return error.OperationNotFound;

        // Restore snapshots in reverse order (latest first)
        const start_idx: usize = if (target_idx.? == std.math.maxInt(usize)) 0 else target_idx.? + 1;
        const target_snap: ?[16]u8 = if (target_idx.? == std.math.maxInt(usize)) null else self.op_log.records.items[target_idx.?].snapshot_id;
        var ri: usize = self.op_log.records.items.len;
        while (ri > start_idx) {
            ri -= 1;
            const rec = self.op_log.records.items[ri];
            // 同批次的后续调用与目标共用快照：恢复一次就够（下面会按逆序
            // 恢复到它），不重复列「Restored」。
            if (rec.snapshot_id != null and target_snap != null and std.mem.eql(u8, &rec.snapshot_id.?, &target_snap.?)) continue;
            if (!rec.rollback_safe) continue; // 没有可恢复的东西（报错 / 没改动）

            if (rec.snapshot_id) |sid| {
                if (self.history.findSnapshotForMessage(sid)) |snap_idx| {
                    const result = self.history.restoreSnapshot(snap_idx, io) catch |err| {
                        try error_list.append(self.allocator, .{
                            .file_path = "(snapshot)",
                            .message = @errorName(err),
                        });
                        continue;
                    };

                    for (result.restored) |fp| {
                        try restored_list.append(self.allocator, fp);
                    }
                    for (result.deleted) |fp| {
                        try deleted_list.append(self.allocator, fp);
                    }
                    // Per-file IO failures — static messages: freeResult
                    // treats error strings as literals.
                    for (result.failed) |fp| {
                        try error_list.append(self.allocator, .{
                            .file_path = fp,
                            .message = "restore failed (backup missing or target unwritable)",
                        });
                    }
                    self.allocator.free(result.restored);
                    self.allocator.free(result.deleted);
                    self.allocator.free(result.failed);
                } else {
                    // Snapshot evicted: say so instead of silently leaving
                    // this op's files modified while still truncating the log.
                    try error_list.append(self.allocator, .{
                        .file_path = "(evicted snapshot)",
                        .message = "snapshot no longer available — files not restored",
                    });
                }
            }
        }

        // Remove undone operations from log. For the session-start sentinel
        // (maxInt) everything is undone; compute the keep-count without the
        // maxInt+1 overflow.
        const keep_count: usize = if (target_idx.? == std.math.maxInt(usize)) 0 else target_idx.? + 1;
        while (self.op_log.records.items.len > keep_count) {
            const removed = self.op_log.records.pop() orelse break;
            self.op_log.freeRecord(removed);
        }
        // 修复批复审 I-3：回退可能跨过 /clear、/resume 设下的 ToolRecall 起点
        // （弹到起点之下）。起点是下标，不清的话此后 M-k 条新记录全在起点
        // 之下——列表报「No tool calls」，直到日志长度重新超过起点。钳到当前
        // 长度：边界之前的输出照旧不可取回，之后的新调用可见。
        self.op_log.recall_floor = @min(self.op_log.recall_floor, self.op_log.records.items.len);

        return .{
            .restored_files = try restored_list.toOwnedSlice(self.allocator),
            .deleted_files = try deleted_list.toOwnedSlice(self.allocator),
            .errors = try error_list.toOwnedSlice(self.allocator),
        };
    }

    /// Free a RollbackResult's allocated slices.
    pub fn freeResult(self: *Self, result: RollbackResult) void {
        for (result.restored_files) |fp| self.allocator.free(fp);
        self.allocator.free(result.restored_files);
        for (result.deleted_files) |fp| self.allocator.free(fp);
        self.allocator.free(result.deleted_files);
        self.allocator.free(result.errors);
    }
};

// ── tests ──────────────────────────────────────────────────────────────

test "listRollbackPoints: calls sharing a snapshot (one batch) are ONE point (2026-12-15)" {
    const alloc = std.testing.allocator;
    var fhist = file_history.FileHistoryState.init(alloc, try alloc.dupe(u8, ".zig-cache/rollback-test-ck"));
    defer fhist.deinit();
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const snap_a: [16]u8 = @splat(1);
    const snap_b: [16]u8 = @splat(2);
    const snap_c: [16]u8 = @splat(3);
    try fhist.makeSnapshot(snap_a);
    try fhist.makeSnapshot(snap_b);
    try fhist.makeSnapshot(snap_c);
    // 批次 1：同一快照的两个调用；批次 2：一个调用；snap_c 的记录不可回滚。
    _ = try log.recordTool("FileEdit", "ok", snap_a, true, 4, "turn one", "c1");
    _ = try log.recordTool("FileWrite", "ok", snap_a, true, 4, "turn one", "c2");
    _ = try log.recordTool("FileEdit", "ok", snap_b, true, 8, "turn two", "c3");
    _ = try log.recordTool("FileEdit", "unchanged", snap_c, false, 12, "turn two", "c4");

    var engine = RollbackEngine.init(alloc, &fhist, &log);
    const points = try engine.listRollbackPoints();
    defer alloc.free(points);
    try std.testing.expectEqual(@as(usize, 2), points.len);
    try std.testing.expectEqual(@as(usize, 4), points[0].history_len);
    try std.testing.expectEqual(@as(usize, 8), points[1].history_len);

    // 选批次 1 的那一个点：预览只算一条操作（同批次的第二个调用不再单列，
    // 但回滚仍恢复到批次开始前）。
    const preview = try engine.previewRollback(points[0].op_id);
    try std.testing.expectEqual(@as(usize, 1), preview.operations_to_undo);
}
