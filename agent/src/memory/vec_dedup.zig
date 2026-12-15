//! 语义去重（2026-11-10 ② sqlite-vec）：记忆入库前经向量 KNN 查重，
//! 替代纯字符串比较——同一件事的两种说法（「退出太慢」vs「/quit 等
//! 待过长」）字符串不重、语义重。向量 = 本地 hash 嵌入（util/embedding，
//! 256 维，零网络），KNN 由内嵌 sqlite-vec 的 vec0 虚表完成。
//! 降级契约：vec_ready=false 时全部函数变 no-op（旧库/异常环境不受影响）。

const std = @import("std");
const database = @import("../storage/database.zig");
const c = @import("../storage/sqlite_c.zig");
const embedding = @import("../util/embedding.zig");

/// 向量算法的版本标记记在哪（库里的一个小表）。
const META_SQL = "CREATE TABLE IF NOT EXISTS vec_meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)";

/// 重复判定阈值：hash 嵌入的 cosine 相似度 ≥ 此值视为同一语义。
/// 实测定标（2026-11-10，256 维 bag-of-hash bigram）：
///   改写对 0.45 / 0.40（「退出速度太慢…」vs「退出耗时太长…」）
///   相似洞察 0.49（「工具真实失败率过高」vs「工具失败率高」）
///   无关对 0.10 / 0.07
/// 分离度 ~4x——0.35 落在带余量的分界点（阈值初稿 0.92 是拍脑袋，
/// 实测即错：那套嵌入的量级根本到不了 0.9）。
pub const DUP_THRESHOLD: f32 = 0.35;

/// vec0 虚表（memory_id 与 memories.id 的 hex 对齐）。
const TABLE_SQL =
    "CREATE VIRTUAL TABLE IF NOT EXISTS vec_memories USING vec0(" ++
    "memory_id TEXT PRIMARY KEY, embedding float[" ++ "256" ++ "] distance_metric=cosine);";

/// 幂等建表。返回 false = 向量特性不可用（未注册/建表失败）。
pub fn ensureTable(db: *database.Database) bool {
    if (!db.vec_ready) return false;
    return c.sqlite3_exec(db.db, TABLE_SQL, null, null, null) == c.SQLITE_OK;
}

fn hexId(id: [16]u8, out: *[32]u8) []const u8 {
    const hex = "0123456789abcdef";
    for (id, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xF];
    }
    return out[0..32];
}

/// 记忆入库后建索引（best-effort：失败不影响主流程）。
pub fn indexMemory(db: *database.Database, id: [16]u8, content: []const u8) void {
    if (!indexMemoryRow(db, id, content)) return;
    // 这条是按现在的算法算的：顺手把版本标记写上（正常入库路径）。
    markIndexCurrent(db);
}

/// 只写行向量、不动版本标记——整张重建用（标记在 rebuild 全部写完后才打，
/// 中途被杀下次启动才会重做；见 session/memory_ops.reindexVectorsIfNeeded）。
pub fn indexMemoryNoMark(db: *database.Database, id: [16]u8, content: []const u8) void {
    _ = indexMemoryRow(db, id, content);
}

/// 这一行有没有向量。
pub fn isIndexed(db: *database.Database, id: [16]u8) bool {
    if (!ensureTable(db)) return true; // 向量特性不可用：当作不缺
    var hex_buf: [32]u8 = undefined;
    const hex = hexId(id, &hex_buf);
    var stmt: ?*c.sqlite3_stmt = null;
    const sql = "SELECT 1 FROM vec_memories WHERE memory_id = ? LIMIT 1";
    if (c.sqlite3_prepare_v2(db.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return true;
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_text(stmt, 1, hex.ptr, 32, c.SQLITE_STATIC);
    return c.sqlite3_step(stmt) == c.SQLITE_ROW;
}

/// `rows` 里还没有向量的行补建（best-effort），返回补了几条。
pub fn indexMissingRows(db: *database.Database, rows: anytype) usize {
    if (!db.vec_ready) return 0;
    var n: usize = 0;
    for (rows) |r| {
        if (isIndexed(db, r.id)) continue;
        if (indexMemoryRow(db, r.id, r.content)) n += 1;
    }
    return n;
}

fn indexMemoryRow(db: *database.Database, id: [16]u8, content: []const u8) bool {
    if (!ensureTable(db)) return false;
    var vec: [embedding.DIMS]f32 = undefined;
    embedding.embedInto(&vec, content);
    var hex_buf: [32]u8 = undefined;
    const hex = hexId(id, &hex_buf);

    const ins_sql = "INSERT OR REPLACE INTO vec_memories(memory_id, embedding) VALUES (?, ?)";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db.db, ins_sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return false;
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_text(stmt, 1, hex.ptr, 32, c.SQLITE_STATIC);
    const bytes = std.mem.sliceAsBytes(&vec);
    _ = c.sqlite3_bind_blob(stmt, 2, bytes.ptr, @intCast(bytes.len), c.SQLITE_STATIC);
    return c.sqlite3_step(stmt) == c.SQLITE_DONE;
}

/// 库里的向量是不是按现在的嵌入算法算的（embedding.ALGO_VERSION）。向量特性
/// 不可用 / 表刚建（空的）→ true，不必重建。
///
/// 2026-12-11 审查：嵌入的分词 2026-12-10 改过（认中文标点、不再截断），老库
/// 里的行向量还是旧算法算的——新算的查询向量和它们不是同一套特征，`knn` 的
/// 余弦不可比（实测同一对文本新旧混算是 0.59，新对新是 0.63）。
pub fn indexIsCurrent(db: *database.Database) bool {
    if (!db.vec_ready) return true;
    if (c.sqlite3_exec(db.db, META_SQL, null, null, null) != c.SQLITE_OK) return true;
    var stmt: ?*c.sqlite3_stmt = null;
    const sql = "SELECT value FROM vec_meta WHERE key = 'algo'";
    if (c.sqlite3_prepare_v2(db.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return true;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) {
        // 还没有版本标记：表是空的才算对版（老库建过向量却没有标记 → 重建）。
        return countIndexed(db) == 0;
    }
    const text = c.sqlite3_column_text(stmt, 0) orelse return false;
    return std.mem.eql(u8, std.mem.sliceTo(text, 0), embedding.ALGO_VERSION);
}

fn countIndexed(db: *database.Database) usize {
    var stmt: ?*c.sqlite3_stmt = null;
    const sql = "SELECT COUNT(*) FROM vec_memories";
    if (c.sqlite3_prepare_v2(db.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return 0;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return 0;
    return @intCast(c.sqlite3_column_int64(stmt, 0));
}

/// 清空向量表（重建的第一步；行向量随后由调用方逐条重写）。
pub fn clearIndex(db: *database.Database) void {
    if (!ensureTable(db)) return;
    _ = c.sqlite3_exec(db.db, "DELETE FROM vec_memories", null, null, null);
}

/// 记下"这张表是按现在的算法建的"。
pub fn markIndexCurrent(db: *database.Database) void {
    if (!ensureTable(db)) return;
    if (c.sqlite3_exec(db.db, META_SQL, null, null, null) != c.SQLITE_OK) return;
    const sql = "INSERT OR REPLACE INTO vec_meta(key, value) VALUES ('algo', ?)";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db.db, sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return;
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_text(stmt, 1, embedding.ALGO_VERSION.ptr, @intCast(embedding.ALGO_VERSION.len), c.SQLITE_STATIC);
    _ = c.sqlite3_step(stmt);
}

/// 语义查重：库中已有与 content 足够相似的记忆 → true。
/// 无向量特性/查询失败 → false（fail-open：不因降级误杀入库）。
pub fn isSemanticDup(db: *database.Database, content: []const u8) bool {
    if (!ensureTable(db)) return false;
    var vec: [embedding.DIMS]f32 = undefined;
    embedding.embedInto(&vec, content);
    const q_sql = "SELECT distance FROM vec_memories WHERE embedding MATCH ? AND k = 1";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db.db, q_sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return false;
    defer _ = c.sqlite3_finalize(stmt);
    const bytes = std.mem.sliceAsBytes(&vec);
    _ = c.sqlite3_bind_blob(stmt, 1, bytes.ptr, @intCast(bytes.len), c.SQLITE_STATIC);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return false;
    // vec0 cosine 的 distance = 1 - cosine → 阈值换算。
    const dist: f32 = @floatCast(c.sqlite3_column_double(stmt, 0));
    return (1.0 - dist) >= DUP_THRESHOLD;
}

/// 删除记忆时同步清向量（best-effort）。
pub fn forgetMemory(db: *database.Database, id: [16]u8) void {
    if (!db.vec_ready) return;
    var hex_buf: [32]u8 = undefined;
    const hex = hexId(id, &hex_buf);
    const del_sql = "DELETE FROM vec_memories WHERE memory_id = ?";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db.db, del_sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return;
    defer _ = c.sqlite3_finalize(stmt);
    _ = c.sqlite3_bind_text(stmt, 1, hex.ptr, 32, c.SQLITE_STATIC);
    _ = c.sqlite3_step(stmt);
}

/// 向量索引的一条近邻。
pub const Hit = struct { id: [16]u8, cosine: f32 };

/// 读向量索引（2026-12-11：此前只写不读）：与 `content` 词面最近的至多
/// `out.len` 条，余弦降序。返回写进了几条；向量特性不可用 / 查询失败 → 0。
/// 用途：`/memory search` 的"相近"一栏——不含关键字、但用词相近的记忆
/// （「打招呼」带出「只打招呼时等指令」）。模型侧的 MemorySearch 读的是内存
/// 快照、在进程内算同一套向量（工具线程不能碰库）；只有主线程的调用方
/// 走这里。 vec0 的 distance = 1 - cosine。
pub fn knn(db: *database.Database, content: []const u8, out: []Hit) usize {
    if (out.len == 0 or !ensureTable(db)) return 0;
    var vec: [embedding.DIMS]f32 = undefined;
    embedding.embedInto(&vec, content);
    const q_sql = "SELECT memory_id, distance FROM vec_memories WHERE embedding MATCH ? AND k = ?";
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(db.db, q_sql.ptr, -1, &stmt, null) != c.SQLITE_OK) return 0;
    defer _ = c.sqlite3_finalize(stmt);
    const bytes = std.mem.sliceAsBytes(&vec);
    _ = c.sqlite3_bind_blob(stmt, 1, bytes.ptr, @intCast(bytes.len), c.SQLITE_STATIC);
    _ = c.sqlite3_bind_int64(stmt, 2, @intCast(out.len));
    var n: usize = 0;
    while (n < out.len and c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        const txt = c.sqlite3_column_text(stmt, 0) orelse continue;
        const hex = std.mem.sliceTo(txt, 0);
        if (hex.len != 32) continue;
        var id: [16]u8 = undefined;
        var ok = true;
        for (&id, 0..) |*b, i| {
            const hi = hexVal(hex[i * 2]) catch {
                ok = false;
                break;
            };
            const lo = hexVal(hex[i * 2 + 1]) catch {
                ok = false;
                break;
            };
            b.* = (hi << 4) | lo;
        }
        if (!ok) continue;
        const dist: f32 = @floatCast(c.sqlite3_column_double(stmt, 1));
        out[n] = .{ .id = id, .cosine = 1.0 - dist };
        n += 1;
    }
    return n;
}

fn hexVal(ch: u8) !u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => error.InvalidHex,
    };
}

// ──── Tests：真库 + 真扩展 ────

test "vec_dedup: knn reads the index back — nearest first, forget removes, empty table yields nothing (2026-12-11)" {
    const alloc = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&pbuf, "/tmp/ziv_vec_knn_test_{d}.db", .{@import("../util/time.zig").nowMillis()});
    var db = try database.Database.init(alloc, db_path);
    defer db.deinit();
    try std.testing.expect(db.vec_ready);

    var hits: [4]Hit = undefined;
    try std.testing.expectEqual(@as(usize, 0), knn(&db, "随便查点什么", &hits)); // 空表

    const id_greet = [_]u8{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1 };
    const id_wal = [_]u8{ 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2 };
    const id_quick = [_]u8{ 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3, 3 };
    indexMemory(&db, id_greet, "用户只是打招呼时不要接着写项目，必须等待明确的任务指令");
    indexMemory(&db, id_wal, "数据库统一用 WAL 模式，不要改成 delete 模式");
    indexMemory(&db, id_quick, "quicksort 的最坏复杂度是 n 方");

    const n = knn(&db, "打招呼", &hits);
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqual(id_greet, hits[0].id); // 最近的第一
    try std.testing.expect(hits[0].cosine > hits[1].cosine and hits[1].cosine >= hits[2].cosine);
    // k 比表里的条数小：只返回 k 条。
    var two: [2]Hit = undefined;
    try std.testing.expectEqual(@as(usize, 2), knn(&db, "WAL 模式", &two));
    try std.testing.expectEqual(id_wal, two[0].id);
    // 删掉之后再查：没有了。
    forgetMemory(&db, id_greet);
    try std.testing.expectEqual(@as(usize, 2), knn(&db, "打招呼", &hits));
    try std.testing.expect(hits[0].id[0] != 1);
}

test "vec_dedup: paraphrase detected, distinct not, degrade safe" {
    const alloc = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&pbuf, "/tmp/ziv_vec_test_{d}.db", .{@import("../util/time.zig").nowMillis()});
    // 测试库留在 /tmp（无 Io 实例做清理——残留无害）。
    var db = try database.Database.init(alloc, db_path);
    defer db.deinit();

    try std.testing.expect(db.vec_ready); // 扩展注册成功（测试环境铁律）

    const id1 = [_]u8{1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1};
    indexMemory(&db, id1, "退出速度太慢了，每次都要等很久才能完全退出");
    // 改写（同一语义、不同措辞）→ 查重命中。
    try std.testing.expect(isSemanticDup(&db, "退出耗时太长，每次 /quit 都要等待很久"));
    // 无关内容 → 不命中。
    try std.testing.expect(!isSemanticDup(&db, "quicksort 的最坏复杂度是 n 方"));
    // 删除后不再命中。
    forgetMemory(&db, id1);
    try std.testing.expect(!isSemanticDup(&db, "退出耗时太长，每次 /quit 都要等待很久"));
}
