/// Operation log — record every tool invocation for auditing and rollback.
const std = @import("std");
const uuid = @import("../util/uuid.zig");
const time_mod = @import("../util/time.zig");

pub const OperationRecord = struct {
    op_id: [16]u8,
    timestamp: i64,
    tool_name: []const u8,
    input: []const u8,
    output: []const u8,
    snapshot_id: ?[16]u8,
    rollback_safe: bool,
    /// Conversation length (history.items.len) at the moment this op was
    /// recorded — the EXACT rewind boundary for /rewind's dialogue part.
    /// Millisecond timestamps cannot split messages inside one fast turn;
    /// an index can. 0 = "not a conversation checkpoint" (records that are
    /// never rollback points, or tests).
    history_len: usize = 0,
    /// Conversation epoch when recorded. /compact, /clear and /undo REWRITE
    /// the history, so an old point's history_len then indexes unrelated
    /// messages — rewinding to it would delete innocent new dialogue. Those
    /// operations bump the epoch; points from a stale epoch rewind FILES
    /// ONLY.
    epoch: u64 = 0,
    /// The user prompt of the turn this op belonged to (owned excerpt,
    /// recorded at op time so it stays readable even after the history it
    /// indexed was compacted/cleared — the epoch guard kills the dialogue
    /// rewind, not the label). /rewind shows it beside each point: a bare
    /// index/tool-name list gave no clue which business step was which.
    turn_label: []const u8 = "",
    /// 工具调用的 id（对应历史里的 tool_use 块）；"" = 不是工具调用记录。
    tool_use_id: []const u8 = "",
    /// 这条记录是一次真实的工具调用，其 output 是全文、可被 ToolRecall 取回
    /// （2026-11-27 记忆修复批次 #14）。操作日志本来就把每次工具输出整份
    /// 保留到会话结束，此前只是没有任何取回通道。
    recallable: bool = false,
};

pub const OperationLog = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(OperationRecord),
    current_position: u32,
    /// Bumped whenever the conversation is rewritten (compact/clear/undo);
    /// see OperationRecord.epoch.
    epoch: u64 = 0,
    /// ToolRecall 的起点（2026-11-27 修复批 B4）：/clear、/resume 换掉整段
    /// 对话时把起点移到当前末尾——被换走的那段对话的工具输出（可能含
    /// .env 之类）不再可取回。/rewind 弹出记录不动起点（它本就是回退）。
    recall_floor: usize = 0,

    const Self = @This();

    /// 释放一条记录的字符串（deinit 与 /rewind 弹出共用——修复批 C3：
    /// rollbackTo 此前漏释放 turn_label，本批加的 tool_use_id 一并收口）。
    pub fn freeRecord(self: *Self, rec: OperationRecord) void {
        self.allocator.free(rec.tool_name);
        self.allocator.free(rec.input);
        self.allocator.free(rec.output);
        if (rec.turn_label.len > 0) self.allocator.free(rec.turn_label);
        if (rec.tool_use_id.len > 0) self.allocator.free(rec.tool_use_id);
    }

    /// 把 ToolRecall 的起点移到当前末尾（对话边界）。
    pub fn setRecallFloor(self: *Self) void {
        self.recall_floor = self.records.items.len;
    }

    /// Invalidate every recorded conversation checkpoint: the history they
    /// indexed has been rewritten. File rollback for old points stays
    /// available — only the dialogue truncation is disabled.
    pub fn bumpEpoch(self: *Self) void {
        self.epoch += 1;
    }

    pub fn init(alloc: std.mem.Allocator) Self {
        return .{
            .allocator = alloc,
            .records = std.ArrayList(OperationRecord).empty,
            .current_position = 0,
        };
    }

    pub fn deinit(self: *Self) void {
        for (self.records.items) |rec| self.freeRecord(rec);
        self.records.deinit(self.allocator);
    }

    /// Record a new operation. `turn_label` ("" when not applicable) is
    /// the owning turn's user prompt — see OperationRecord.turn_label.
    pub fn record(
        self: *Self,
        tool_name: []const u8,
        input: []const u8,
        output: []const u8,
        snapshot_id: ?[16]u8,
        rollback_safe: bool,
        history_len: usize,
        turn_label: []const u8,
    ) ![16]u8 {
        // uuid, not timestamp-spice: two ops in the same millisecond used
        // to collide on op_id (uuid was imported but never used).
        var id: [16]u8 = undefined;
        uuid.randomBytes(&id);

        try self.records.append(self.allocator, .{
            .op_id = id,
            .timestamp = time_mod.nowMillis(),
            .tool_name = try self.allocator.dupe(u8, tool_name),
            .input = try self.allocator.dupe(u8, input),
            .output = try self.allocator.dupe(u8, output),
            .snapshot_id = snapshot_id,
            .rollback_safe = rollback_safe,
            .history_len = history_len,
            .epoch = self.epoch,
            .turn_label = if (turn_label.len > 0) try self.allocator.dupe(u8, turn_label) else "",
        });
        self.current_position = @intCast(self.records.items.len);
        return id;
    }

    /// 记一次工具调用（ToolRecall 的数据源）：record() 之上多带 tool_use_id，
    /// 并标记 recallable。
    pub fn recordTool(
        self: *Self,
        tool_name: []const u8,
        output: []const u8,
        snapshot_id: ?[16]u8,
        rollback_safe: bool,
        history_len: usize,
        turn_label: []const u8,
        tool_use_id: []const u8,
    ) ![16]u8 {
        // ToolRecall 自己不进可取回清单：取回的结果再被取回没有意义，还会把
        // 编号挤掉——实测 /run ToolRecall {"n":1} 永远指向上一次取回的结果。
        // 两个调用点都忽略返回的 id，这里给一个不对应任何记录的 id 即可。
        if (std.mem.eql(u8, tool_name, "ToolRecall")) {
            var detached: [16]u8 = undefined;
            uuid.randomBytes(&detached);
            return detached;
        }
        const id = try self.record(tool_name, "executed", output, snapshot_id, rollback_safe, history_len, turn_label);
        const rec = &self.records.items[self.records.items.len - 1];
        rec.tool_use_id = try self.allocator.dupe(u8, tool_use_id);
        rec.recallable = true;
        return id;
    }

    /// 可取回的工具调用条数（起点之后的）。
    pub fn recallableCount(self: *const Self) usize {
        var n: usize = 0;
        for (self.records.items[@min(self.recall_floor, self.records.items.len)..]) |rec| {
            if (rec.recallable) n += 1;
        }
        return n;
    }

    /// 第 n 近的一次可取回的工具调用（n = 1 最新）。没有 → null。
    pub fn recallableAt(self: *const Self, n: usize) ?*const OperationRecord {
        if (n == 0) return null;
        var seen: usize = 0;
        var i = self.records.items.len;
        while (i > self.recall_floor) {
            i -= 1;
            if (!self.records.items[i].recallable) continue;
            seen += 1;
            if (seen == n) return &self.records.items[i];
        }
        return null;
    }

    /// 对外的取回句柄：本条记录 op_id（每条记录一个随机 16 字节）的前
    /// RECALL_ID_HEX 位十六进制。
    ///
    /// 复审 I-1：初版用 provider 的 tool_use_id 当"稳定句柄"，但那个 id 不归
    /// ziv 管——Ollama 后端一律合成 `ot_{单次响应内下标}`（`llm/ollama.zig`
    /// parseToolCall），每个回合的第一次工具调用都是 `ot_0`；OpenAI 兼容
    /// 网关缺 id 时合成 `call_{i}`，同理。隔一回合按 id 续读会静默拿到另一个
    /// 回合另一次调用的输出。op_id 才是真正跨回合唯一的。
    pub const RECALL_ID_HEX: usize = 12;

    pub fn recallHandle(rec: *const OperationRecord, out: *[RECALL_ID_HEX]u8) []const u8 {
        const hex = "0123456789abcdef";
        for (0..RECALL_ID_HEX / 2) |i| {
            out[i * 2] = hex[rec.op_id[i] >> 4];
            out[i * 2 + 1] = hex[rec.op_id[i] & 0xF];
        }
        return out[0..RECALL_ID_HEX];
    }

    /// 按句柄取一次调用：与句柄**逐字符相等**的才算命中（句柄是固定长度，
    /// 不做前缀匹配）；命中多条（理论上几乎不可能）→ null，调用方提示用 n。
    pub fn recallableByHandle(self: *const Self, handle: []const u8) ?*const OperationRecord {
        if (handle.len != RECALL_ID_HEX) return null;
        var buf: [RECALL_ID_HEX]u8 = undefined;
        var found: ?*const OperationRecord = null;
        var i = self.records.items.len;
        while (i > self.recall_floor) {
            i -= 1;
            const rec = &self.records.items[i];
            if (!rec.recallable) continue;
            if (!std.mem.eql(u8, Self.recallHandle(rec, &buf), handle)) continue;
            if (found != null) return null;
            found = rec;
        }
        return found;
    }

    /// Get operations since a given snapshot.
    pub fn getOperationsSince(self: *Self, snapshot_id: [16]u8) []const OperationRecord {
        for (self.records.items, 0..) |rec, i| {
            if (rec.snapshot_id) |sid| {
                if (std.mem.eql(u8, &sid, &snapshot_id)) {
                    return self.records.items[i..];
                }
            }
        }
        return self.records.items;
    }

    /// Check if we can rollback to a given operation.
    pub fn canRollbackTo(self: *Self, op_id: [16]u8) bool {
        for (self.records.items) |rec| {
            if (std.mem.eql(u8, &rec.op_id, &op_id)) {
                return rec.rollback_safe;
            }
        }
        return false;
    }

    /// Get all rollback-safe operation IDs.
    pub fn rollbackPoints(self: *Self) std.ArrayList([16]u8) {
        var points = std.ArrayList([16]u8).empty;
        for (self.records.items) |rec| {
            if (rec.rollback_safe and rec.snapshot_id != null) {
                points.append(self.allocator, rec.op_id) catch {};
            }
        }
        return points;
    }
};

test "freeRecord releases every owned string; a real /rewind clamps the recall floor (C3 + 复审 I-3)" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    // 真实的回退引擎：freeRecord / 钳制都在被测代码里执行，不在测试里手写。
    // std.testing.allocator 盯住弹出时释放的每个字段（turn_label /
    // tool_use_id 是此前 /rewind 漏掉的两个）。
    // FileHistoryState.init 直接持有传入的字符串（deinit 会释放它）——
    // 必须给堆分配的。
    const ckpt_dir = try std.fmt.allocPrint(alloc, "/tmp/ziv_rewind_clamp_{d}", .{time_mod.nowMillis()});
    var fhist = @import("file_history.zig").FileHistoryState.init(alloc, ckpt_dir);
    defer std.Io.Dir.cwd().deleteTree(io, ckpt_dir) catch {};
    defer fhist.deinit(); // 释放 ckpt_dir（后进先出：先删目录再释放路径）
    var log = OperationLog.init(alloc);
    var engine = @import("rollback.zig").RollbackEngine.init(alloc, &fhist, &log);

    _ = try log.recordTool("FileEdit", "out-1", null, true, 1, "turn label one", "call_a");
    _ = try log.recordTool("Bash", "out-2", null, true, 2, "turn label two", "call_b");
    _ = try log.recordTool("FileRead", "out-3", null, false, 3, "", "");
    // /clear：起点移到末尾（3 条之后）。
    log.setRecallFloor();
    try std.testing.expectEqual(@as(usize, 3), log.recall_floor);
    // /rewind 到会话起点（全零哨兵）：记录全部弹出。
    _ = engine.rollbackTo(@splat(0), io) catch {};
    try std.testing.expectEqual(@as(usize, 0), log.records.items.len);
    // 钳制必须发生在 rollbackTo 里：起点跟着回到当前长度。
    try std.testing.expectEqual(@as(usize, 0), log.recall_floor);
    // 新调用可见——此前起点仍是 3，前 3 条新记录全在起点之下，列表报空。
    _ = try log.recordTool("Grep", "AFTER-REWIND-OUTPUT", null, false, 4, "", "call_c");
    try std.testing.expectEqual(@as(usize, 1), log.recallableCount());
    try std.testing.expectEqualStrings("AFTER-REWIND-OUTPUT", log.recallableAt(1).?.output);
    // deinit 走同一个 freeRecord：剩下的记录也由它释放。
    log.deinit();
}
