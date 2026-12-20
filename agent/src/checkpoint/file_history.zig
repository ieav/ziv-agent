/// File history — snapshot-based file backup and restore system.
/// Tracks file changes and enables rollback to any checkpoint.
const std = @import("std");
const wincompat = @import("../util/wincompat.zig");
const hash_mod = @import("../util/hash.zig");
const time_mod = @import("../util/time.zig");
const logger = @import("../util/log.zig");
const fs_ops = @import("../util/fs_ops.zig");

pub const FileBackup = struct {
    backup_path: ?[]const u8,
    version: u32,
    content_hash: [16]u8,
    backup_time: i64,
};

pub const Snapshot = struct {
    message_id: [16]u8,
    backups: std.StringHashMap(FileBackup),
    timestamp: i64,
};

pub const FileHistoryState = struct {
    allocator: std.mem.Allocator,
    snapshots: std.ArrayList(Snapshot),
    tracked_files: std.StringHashMap(void),
    sequence: u32,
    max_snapshots: u32,
    checkpoint_dir: []const u8,
    dir_ensured: bool = false,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, checkpoint_dir: []const u8) Self {
        return .{
            .allocator = allocator,
            .snapshots = std.ArrayList(Snapshot).empty,
            .tracked_files = std.StringHashMap(void).init(allocator),
            .sequence = 0,
            .max_snapshots = 100,
            .checkpoint_dir = checkpoint_dir,
        };
    }

    fn freeSnapshotBackups(self: *Self, snap_in: Snapshot) void {
        var snap = snap_in;
        var iter = snap.backups.iterator();
        while (iter.next()) |entry| {
            if (entry.value_ptr.backup_path) |bp| {
                self.allocator.free(bp);
            }
            self.allocator.free(entry.key_ptr.*);
        }
        snap.backups.deinit();
    }

    pub fn deinit(self: *Self) void {
        // Clean up snapshots
        for (self.snapshots.items) |snap| {
            self.freeSnapshotBackups(snap);
        }
        self.snapshots.deinit(self.allocator);

        // Clean up tracked files
        var iter = self.tracked_files.iterator();
        while (iter.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
        }
        self.tracked_files.deinit();
        self.allocator.free(self.checkpoint_dir);
    }

    /// Track a file edit — create backup before modification.
    /// If the file exists, its content is backed up to the checkpoint directory.
    /// If the file doesn't exist yet, it's recorded as "new" (rollback will delete it).
    pub fn trackEdit(self: *Self, file_path: []const u8, message_id: [16]u8, io: std.Io) !void {
        // Ensure checkpoint directory exists (idempotent, runs once)
        if (!self.dir_ensured) {
            std.Io.Dir.cwd().createDirPath(io, self.checkpoint_dir) catch {};
            self.dir_ensured = true;
        }

        // Register file as tracked (idempotent)
        const gop = try self.tracked_files.getOrPut(file_path);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.allocator.dupe(u8, file_path);
        }

        // Find or create snapshot for this message
        var snap_idx: ?usize = null;
        for (self.snapshots.items, 0..) |snap, i| {
            if (std.mem.eql(u8, &snap.message_id, &message_id)) {
                snap_idx = i;
                break;
            }
        }
        if (snap_idx == null) {
            try self.makeSnapshot(message_id);
            snap_idx = self.snapshots.items.len - 1;
        }
        const snap = &self.snapshots.items[snap_idx.?];

        // Try to read current file content. A read FAILURE is not "file
        // doesn't exist": a >100 MB or unreadable (EACCES) existing file
        // used to fall into the "new file" branch below, and rollback would
        // then DELETE it — data loss beyond the edit being undone. Only
        // FileNotFound means new; any other failure leaves the file out of
        // rollback coverage (same policy as a failed backup write).
        const cwd = std.Io.Dir.cwd();
        const content: ?[]u8 = std.Io.Dir.readFileAlloc(cwd, io, file_path, self.allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| blk: {
            if (err != error.FileNotFound) {
                logger.warning("Backup read failed ({s}) — {s} left out of rollback coverage", .{ @errorName(err), file_path });
                return;
            }
            break :blk null;
        };

        if (content) |data| {
            defer self.allocator.free(data);

            // Compute hash (first 16 bytes of SHA-256)
            const full_hash = hash_mod.sha256(data);
            var content_hash: [16]u8 = undefined;
            @memcpy(&content_hash, full_hash[0..16]);

            // Skip if unchanged since last backup
            if (snap.backups.get(file_path)) |existing| {
                if (std.mem.eql(u8, &existing.content_hash, &content_hash)) return;
            }

            // Write the new backup file FIRST — only after it exists on disk
            // do we replace the old entry, so a failed write leaves the
            // snapshot with its previous valid backup instead of silently
            // dropping the file from rollback coverage.
            // The pid in the name keeps concurrent ziv windows (which each
            // start their sequence at 1) from overwriting each other's
            // backups — a /rewind then restored the OTHER window's snapshot.
            self.sequence += 1;
            const basename_start = std.mem.lastIndexOfScalar(u8, file_path, '/') orelse 0;
            const basename = if (basename_start > 0) file_path[basename_start + 1 ..] else file_path;
            const backup_path = self.allocator.print("{s}/{d}_{d}_{s}", .{
                self.checkpoint_dir,
                wincompat.pid(),
                self.sequence,
                basename,
            }) catch return;

            cwd.writeFile(io, .{ .sub_path = backup_path, .data = data }) catch {
                logger.warning("Backup write failed: {s}", .{backup_path});
                self.allocator.free(backup_path);
                return;
            };

            if (snap.backups.fetchRemove(file_path)) |old| {
                if (old.value.backup_path) |bp| self.allocator.free(bp);
                self.allocator.free(old.key);
            }

            const path_key = try self.allocator.dupe(u8, file_path);
            try snap.backups.put(path_key, .{
                .backup_path = backup_path,
                .version = self.sequence,
                .content_hash = content_hash,
                .backup_time = time_mod.nowMillis(),
            });
        } else {
            // File doesn't exist yet — record as "new file" (backup_path = null)
            // Rollback will delete it
            if (snap.backups.get(file_path) == null) {
                const path_key = try self.allocator.dupe(u8, file_path);
                try snap.backups.put(path_key, .{
                    .backup_path = null,
                    .version = self.sequence,
                    .content_hash = @splat(0),
                    .backup_time = time_mod.nowMillis(),
                });
            }
        }
    }

    /// Create a snapshot of all tracked files.
    pub fn makeSnapshot(self: *Self, message_id: [16]u8) !void {
        self.sequence += 1;
        const snap = Snapshot{
            .message_id = message_id,
            .backups = std.StringHashMap(FileBackup).init(self.allocator),
            .timestamp = time_mod.nowMillis(),
        };
        try self.snapshots.append(self.allocator, snap);

        // Evict oldest if over limit
        if (self.snapshots.items.len > self.max_snapshots) {
            const old = self.snapshots.orderedRemove(0);
            self.freeSnapshotBackups(old);
        }
    }

    /// Get diff stats for a snapshot.
    pub fn getDiffStats(_: *Self, _: [16]u8) DiffStats {
        return .{ .additions = 0, .deletions = 0, .files_changed = 0 };
    }

    /// Restore all files from a snapshot by index.
    /// Returns lists of restored (from backup) and deleted (were new) file paths.
    /// Caller owns the returned slices.
    pub const RestoreResult = struct {
        restored: []const []const u8,
        deleted: []const []const u8,
        /// Files whose restore attempt failed (backup unreadable, target
        /// unwritable, delete failed) — surfaced instead of silently
        /// skipped, so "Rollback complete" can no longer report success
        /// over unrestored files.
        failed: []const []const u8,
    };

    pub fn restoreSnapshot(self: *Self, snapshot_idx: usize, io: std.Io) !RestoreResult {
        if (snapshot_idx >= self.snapshots.items.len) return error.InvalidSnapshot;

        logger.info("Restoring snapshot {d} ({d} files)", .{ snapshot_idx, self.snapshots.items[snapshot_idx].backups.count() });

        var restored = std.ArrayList([]const u8).empty;
        defer restored.deinit(self.allocator);
        var deleted = std.ArrayList([]const u8).empty;
        defer deleted.deinit(self.allocator);
        var failed = std.ArrayList([]const u8).empty;
        defer failed.deinit(self.allocator);

        const cwd = std.Io.Dir.cwd();
        const snap = &self.snapshots.items[snapshot_idx];
        var iter = snap.backups.iterator();
        while (iter.next()) |entry| {
            const fp = entry.key_ptr.*;
            const bkp = entry.value_ptr.*;

            if (bkp.backup_path) |bp| {
                // Restore from backup file
                const data = (std.Io.Dir.readFileAlloc(cwd, io, bp, self.allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch {
                    try failed.append(self.allocator, try self.allocator.dupe(u8, fp));
                    continue;
                });
                defer self.allocator.free(data);
                // 原子写 + 保权限位（2026-12-20）：安全网不该比被它兜底的
                // 正向写路径更弱——原地 truncate 写恢复到一半崩掉/满盘会把
                // 文件截成半份（备份还在但当前内容已丢），0755 脚本回滚后
                // 变 0644 直接跑不起来。与 FileWrite 同一个
                // writeFileAtomicPreserving（tmp+rename、stat 保 mode、穿软链）。
                fs_ops.writeFileAtomicPreserving(io, fp, data, self.allocator) catch {
                    logger.warning("Restore write failed: {s}", .{fp});
                    try failed.append(self.allocator, try self.allocator.dupe(u8, fp));
                    continue;
                };
                try restored.append(self.allocator, try self.allocator.dupe(u8, fp));
            } else {
                // File was newly created — delete on rollback
                cwd.deleteFile(io, fp) catch {
                    logger.warning("Restore delete failed: {s}", .{fp});
                    try failed.append(self.allocator, try self.allocator.dupe(u8, fp));
                    continue;
                };
                try deleted.append(self.allocator, try self.allocator.dupe(u8, fp));
            }
        }

        return .{
            .restored = try restored.toOwnedSlice(self.allocator),
            .deleted = try deleted.toOwnedSlice(self.allocator),
            .failed = try failed.toOwnedSlice(self.allocator),
        };
    }

    /// 快照之后这个文件有没有真的变过（给「报错的编辑要不要记成回滚点」用）。
    /// 快照里没有这个文件 → false（回滚本来也管不到它）；快照记的是「新建」
    /// 而文件现在存在 → 变过；有备份而现在内容哈希不同（或文件没了）→ 变过。
    pub fn snapshotChangedSince(self: *Self, message_id: [16]u8, file_path: []const u8, io: std.Io) bool {
        const idx = self.findSnapshotForMessage(message_id) orelse return false;
        const bkp = self.snapshots.items[idx].backups.get(file_path) orelse return false;
        const cwd = std.Io.Dir.cwd();
        const content: ?[]u8 = std.Io.Dir.readFileAlloc(cwd, io, file_path, self.allocator, std.Io.Limit.limited(100 * 1024 * 1024)) catch |err| blk: {
            if (err != error.FileNotFound) return true; // 读不出来：按变过处理（保守）
            break :blk null;
        };
        if (content) |data| {
            defer self.allocator.free(data);
            if (bkp.backup_path == null) return true;
            const full_hash = hash_mod.sha256(data);
            return !std.mem.eql(u8, full_hash[0..16], &bkp.content_hash);
        }
        return bkp.backup_path != null;
    }

    /// Find snapshot index for a given message_id.
    pub fn findSnapshotForMessage(self: *Self, message_id: [16]u8) ?usize {
        for (self.snapshots.items, 0..) |snap, i| {
            if (std.mem.eql(u8, &snap.message_id, &message_id)) return i;
        }
        return null;
    }
};

pub const DiffStats = struct {
    additions: usize,
    deletions: usize,
    files_changed: usize,
};

// ── tests ──────────────────────────────────────────────────────────────

test "trackEdit + snapshotChangedSince + restoreSnapshot (2026-12-15)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_len = std.process.currentPath(io, &cwd_buf) catch return error.TestUnexpectedResult;
    const saved = try alloc.dupe(u8, cwd_buf[0..saved_len]);
    defer alloc.free(saved);
    const scratch = std.mem.print(&cwd_buf, "/tmp/ziv_fh_{d}", .{time_mod.nowMillis()}) catch return error.TestUnexpectedResult;
    std.Io.Dir.cwd().createDirPath(io, scratch) catch return error.TestUnexpectedResult;
    std.process.setCurrentPath(io, scratch) catch return error.TestUnexpectedResult;
    var restored = false;
    defer if (!restored) {
        std.process.setCurrentPath(io, saved) catch {};
    };
    const cwd = std.Io.Dir.cwd();
    try cwd.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });

    var fhist = FileHistoryState.init(alloc, try alloc.dupe(u8, "ck"));
    var fh_freed = false;
    defer if (!fh_freed) fhist.deinit();
    const sid: [16]u8 = @splat(7);
    try fhist.trackEdit("a.txt", sid, io); // 已有文件：备份
    try fhist.trackEdit("b.txt", sid, io); // 还不存在：记成「新建」

    // 快照之后什么都没变。
    try std.testing.expect(!fhist.snapshotChangedSince(sid, "a.txt", io));
    try std.testing.expect(!fhist.snapshotChangedSince(sid, "b.txt", io));
    // 不在快照里的文件：管不到。
    try std.testing.expect(!fhist.snapshotChangedSince(sid, "zzz.txt", io));
    // 「新建」的文件现在存在了 → 变过。
    try cwd.writeFile(io, .{ .sub_path = "b.txt", .data = "new\n" });
    try std.testing.expect(fhist.snapshotChangedSince(sid, "b.txt", io));
    // 已有文件内容变了 → 变过；删了 → 变过。
    try cwd.writeFile(io, .{ .sub_path = "a.txt", .data = "two\n" });
    try std.testing.expect(fhist.snapshotChangedSince(sid, "a.txt", io));
    try cwd.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    try cwd.deleteFile(io, "a.txt");
    try std.testing.expect(fhist.snapshotChangedSince(sid, "a.txt", io));
    try cwd.writeFile(io, .{ .sub_path = "a.txt", .data = "changed again\n" });

    // 回滚：a.txt 回到原件，b.txt（快照时不存在）被删。
    const r = try fhist.restoreSnapshot(0, io);
    defer {
        for (r.restored) |p| alloc.free(p);
        alloc.free(r.restored);
        for (r.deleted) |p| alloc.free(p);
        alloc.free(r.deleted);
        for (r.failed) |p| alloc.free(p);
        alloc.free(r.failed);
    }
    try std.testing.expectEqual(@as(usize, 1), r.restored.len);
    try std.testing.expectEqual(@as(usize, 1), r.deleted.len);
    try std.testing.expectEqual(@as(usize, 0), r.failed.len);
    const back = try cwd.readFileAlloc(io, "a.txt", alloc, .limited(64));
    defer alloc.free(back);
    try std.testing.expectEqualStrings("one\n", back);
    try std.testing.expectError(error.FileNotFound, cwd.statFile(io, "b.txt", .{}));

    fhist.deinit();
    fh_freed = true;
    std.process.setCurrentPath(io, saved) catch {};
    restored = true;
    std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
}
