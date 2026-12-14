//! Code index — P6's retrieval layer. `.ziv/index.db` holds an FTS5 index
//! over file CONTENTS (line-granular rows); FileRead deposits successful
//! reads into it, and buildContextBlock (below) turns the user's question
//! into a few relevant snippets for the request tail.
//!
//! **Grep 不走这份索引**（2026-12-15）。它只收得到经 FileRead 读过的文件，
//! 此前「字面量模式 + 索引里命中 ≥1 条且未过期 → 直接返回、不再跑 rg」的
//! 捷径等于用读过的那几个文件冒充全仓：读过 a.zig 之后搜一个只在 b.zig 出现
//! 的词，永远只返回 a.zig。索引不知道自己漏了什么，覆盖完整性无从判断，
//! 所以字面量查询这一路连同 queryLiteral / queryFrom 一并删除；全仓搜索
//! 一律交给 rg。buildContextBlock 留下——它本来就是「相关性 top-k」。
//!
//! Freshness: every file row carries mtime+size; a stale-or-missing entry
//! never serves a snippet (the snippet is dropped, not answered stale).
//!
//! Threading: tools run on the pool while the REPL lives on main — every
//! entry point serializes on a module Io mutex (same contract as
//! lineinput's tty_mu): **一个连接同一时间只给一个线程用**。sqlite 本身
//! 2026-12-14 起按 THREADSAFE=2 编译（见 build.zig 的注释）：库的全局状态
//! 线程安全，工具线程写索引、主线程同时跑定时任务读记忆库不再有风险；
//! 这把锁仍然要——多线程模式只保证"不同连接可并发"，同一个连接并发用
//! 仍是未定义行为。

const std = @import("std");
const database_mod = @import("../storage/database.zig");
const util_time = @import("../util/time.zig");
const logger = @import("../util/log.zig");
const fs_ops = @import("../util/fs_ops.zig");

/// One shared connection per process, opened lazily on first use (tools
/// may run before the REPL wires anything). Null = index unavailable
/// (read-only cwd, sqlite open failure) — callers fall back cleanly.
var global_conn: ?database_mod.Database = null;
var global_failed: bool = false;
var global_mu: std.Io.Mutex = .init;

fn conn(alloc: std.mem.Allocator) ?*database_mod.Database {
    _ = alloc;
    // 连接是进程级的，它的内存（path 等）也必须是进程级的（2026-12-12）：此前
    // 用调用方传进来的分配器——那常是一个回合 / 一个测试的 arena。arena 回收
    // 之后这里还握着它分配的 path，下一次 closeGlobal 去释放就是野指针
    // （单测里已经实测到 SIGSEGV）。
    if (global_failed) return null;
    if (global_conn == null) {
        const zivroot = @import("../util/zivroot.zig");
        var idx_buf: [std.fs.max_path_bytes]u8 = undefined;
        global_conn = database_mod.Database.init(std.heap.smp_allocator, zivroot.sub(&idx_buf, "index.db")) catch {
            global_failed = true;
            return null;
        };
        ensureSchema(&global_conn.?) catch {
            global_conn.?.deinit();
            global_conn = null;
            global_failed = true;
            return null;
        };
    }
    return &global_conn.?;
}

fn ensureSchema(db: *database_mod.Database) !void {
    try db.exec(
        \\CREATE TABLE IF NOT EXISTS code_files (
        \\    path TEXT PRIMARY KEY,
        \\    mtime_ns INTEGER NOT NULL,
        \\    size INTEGER NOT NULL,
        \\    line_count INTEGER NOT NULL
        \\);
    );
    // External-content FTS would need a content table mirror; plain FTS5
    // with UNINDEXED columns keeps rows self-contained.
    try db.exec(
        \\CREATE VIRTUAL TABLE IF NOT EXISTS code_lines USING fts5(
        \\    body,
        \\    path UNINDEXED,
        \\    lineno UNINDEXED
        \\);
    );
}

pub fn closeGlobal() void {
    if (global_conn) |*db| db.deinit();
    global_conn = null;
    global_failed = false;
}

/// Deposit a successful full read. `contents` is the RAW file text.
/// Stale-but-identical mtime+size skips the rewrite (idempotent).
pub fn upsertFile(alloc: std.mem.Allocator, io: std.Io, path: []const u8, mtime_ns: i64, size: usize, contents: []const u8) void {
    global_mu.lockUncancelable(io);
    defer global_mu.unlock(io);
    const db = conn(alloc) orelse return;
    upsertInto(alloc, db, path, mtime_ns, size, contents);
}

/// Core (test-injectable): same deposit, against an explicit connection.
pub fn upsertInto(alloc: std.mem.Allocator, db: *database_mod.Database, path: []const u8, mtime_ns: i64, size: usize, contents: []const u8) void {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const qpath = database_mod.Database.quoteString(a, path) catch return;
    // Fresh entry already indexed? Skip (idempotent upserts from repeats).
    {
        const sql = a.print("SELECT mtime_ns, size FROM code_files WHERE path = {s}", .{qpath}) catch return;
        var st = database_mod.Statement.prepare(a, db, sql) catch return;
        defer st.finalize();
        if (st.step() catch false) {
            const m = st.columnInt64(0);
            const s = st.columnInt64(1);
            if (m == mtime_ns and s == @as(i64, @intCast(size))) return;
        }
    }
    // Full rewrite under one transaction.
    db.exec("BEGIN") catch return;
    var ok = true;
    {
        const del1 = a.print("DELETE FROM code_files WHERE path = {s}", .{qpath}) catch blk: {
            ok = false;
            break :blk "";
        };
        if (ok) db.exec(del1) catch {
            ok = false;
        };
        const del2 = a.print("DELETE FROM code_lines WHERE path = {s}", .{qpath}) catch blk: {
            ok = false;
            break :blk "";
        };
        if (ok) db.exec(del2) catch {
            ok = false;
        };
        var lineno: u32 = 0;
        var it = std.mem.splitScalar(u8, contents, '\n');
        while (true) {
            if (!ok) break;
            const line = it.next() orelse break;
            lineno += 1;
            if (line.len == 0) continue;
            const qline = database_mod.Database.quoteString(a, line) catch {
                ok = false;
                break;
            };
            const ins = a.print("INSERT INTO code_lines (body, path, lineno) VALUES ({s}, {s}, {d})", .{ qline, qpath, lineno }) catch {
                ok = false;
                break;
            };
            db.exec(ins) catch {
                ok = false;
                break;
            };
        }
        if (ok) {
            const insf = a.print("INSERT INTO code_files (path, mtime_ns, size, line_count) VALUES ({s}, {d}, {d}, {d})", .{ qpath, mtime_ns, @as(i64, @intCast(size)), lineno }) catch blk: {
                ok = false;
                break :blk "";
            };
            if (ok) db.exec(insf) catch {
                ok = false;
            };
        }
    }
    if (ok) {
        db.exec("COMMIT") catch {};
    } else {
        db.exec("ROLLBACK") catch {};
    }
}

fn freshOnDisk(io: std.Io, path: []const u8, mtime_ns: i64, size: i64) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.mtime.nanoseconds == mtime_ns and @as(i64, @intCast(st.size)) == size;
}

/// P6-③ prompt pipeline: build the per-question code context block from
/// the index. Keywords come from the question (ASCII words ≥3 chars,
/// stopworded, lowercased); each becomes an FTS5 prefix term (term*) joined
/// by OR, ranked by bm25, freshness-gated. Result is a deterministic
/// sorted block so an unchanged topic yields byte-identical text — the
/// caller can then skip the swap and keep the prompt cache warm.
/// Null when nothing fresh matched (caller drops the old block).
pub fn buildContextBlock(alloc: std.mem.Allocator, io: std.Io, question: []const u8, max_snippets: usize) ?[]u8 {
    const mu_lock = true;
    _ = mu_lock;
    global_mu.lockUncancelable(io);
    defer global_mu.unlock(io);
    const db = conn(alloc) orelse return null;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    // Keywords → "t1*" OR "t2*" … (quotes rejected per-term).
    var terms: std.ArrayList([]const u8) = .empty;
    defer terms.deinit(a);
    var it = std.mem.tokenizeAny(u8, question, " \t\r\n,.;:!?()[]{}\"'`~^|<>=+-*/\\_#@$%&");
    while (it.next()) |word| {
        if (word.len < 3) continue;
        var lbuf: [64]u8 = undefined;
        if (word.len > lbuf.len) continue;
        const w = std.ascii.lowerString(lbuf[0..word.len], word);
        if (isStopword(w)) continue;
        // Dedup terms.
        var dup = false;
        for (terms.items) |t| {
            if (std.mem.eql(u8, t, w)) dup = true;
        }
        if (dup) continue;
        terms.append(a, a.dupe(u8, w) catch continue) catch continue;
        if (terms.items.len >= 6) break;
    }
    if (terms.items.len == 0) return null;

    var expr: std.ArrayList(u8) = .empty;
    defer expr.deinit(a);
    for (terms.items, 0..) |t, i| {
        if (i > 0) expr.appendSlice(a, " OR ") catch return null;
        expr.print(a, "{s}*", .{t}) catch return null;
    }

    // bm25-ranked prefix query, freshness-gated like queryLiteral.
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(a);
    sql.print(
        a,
        "SELECT code_lines.path, code_lines.lineno, code_lines.body, f.mtime_ns, f.size FROM code_lines " ++
            "JOIN code_files f ON f.path = code_lines.path " ++
            "WHERE code_lines MATCH '{s}' ORDER BY rank LIMIT {d}",
        .{ expr.items, max_snippets * 4 },
    ) catch return null;

    const Snip = struct { path: []const u8, lineno: i64, body: []const u8 };
    var snips: std.ArrayList(Snip) = .empty;
    defer snips.deinit(a);
    var per_file: usize = 0;
    var last_file: []const u8 = "";
    var st2 = database_mod.Statement.prepare(a, db, sql.items) catch return null;
    defer st2.finalize();
    while (st2.step() catch false) {
        const p = st2.columnText(0);
        if (!freshOnDisk(io, p, st2.columnInt64(3), st2.columnInt64(4))) continue;
        if (std.mem.eql(u8, p, last_file)) {
            per_file += 1;
            if (per_file >= 2) continue; // ≤2 lines per file
        } else {
            per_file = 0;
            last_file = p;
        }
        snips.append(a, .{ .path = p, .lineno = st2.columnInt64(1), .body = st2.columnText(2) }) catch break;
        if (snips.items.len >= max_snippets) break;
    }
    if (snips.items.len == 0) return null;

    // Deterministic block text (already ordered by rank; keep that order —
    // relevance-first, and rank order is stable for the same query).
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    aw.writer.print("Relevant code from this workspace (top {d} by relevance):\n", .{snips.items.len}) catch return null;
    for (snips.items) |sn| {
        const body = sn.body[0..@min(sn.body.len, 120)];
        aw.writer.print("- {s}:{d}: {s}\n", .{ sn.path, sn.lineno, body }) catch break;
    }
    var list = aw.toArrayList();
    last_injected = snips.items.len;
    return list.toOwnedSlice(alloc) catch null;
}

/// How many snippets the last buildContextBlock produced (/stats surface).
pub var last_injected: usize = 0;

const stopwords = [_][]const u8{
    "the",  "and",   "for",   "with",  "that", "this", "from",  "what",  "how",
    "why",  "are",   "was",   "were",  "you",  "your", "into",  "not",   "but",
    "all",  "can",   "does",  "did",   "has",  "have", "will",  "would", "should",
    "when", "which", "there", "their", "them", "then", "than",  "some",  "about",
    "just", "like",  "also",  "make",  "made", "use",  "using", "get",   "set",
    "put",  "add",   "new",   "old",   "one",  "two",  "how",
};

fn isStopword(w: []const u8) bool {
    for (stopwords) |sw| {
        if (std.mem.eql(u8, w, sw)) return true;
    }
    return false;
}

// ── tests ────────────────────────────────────────────────────────────

test "upsertInto: a second deposit with the same mtime+size is a no-op, a changed file re-indexes (2026-12-15)" {
    // 字面量查询那一路删掉之后（见文件头），这里直接数表里的行——保住
    // 「重复读不重写、改了才重写」这条不变量的覆盖。
    const alloc = std.testing.allocator;
    const util_time2 = @import("../util/time.zig");
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_ci_{d}", .{util_time2.nowMillis()});
    try fs_ops.ensureDir(dir);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    defer std.Io.Dir.cwd().deleteTree(io_state.io(), dir) catch {};
    var vbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&vbuf, "{s}/index.db", .{dir});
    var db = try database_mod.Database.init(alloc, db_path);
    defer db.deinit();
    try ensureSchema(&db);
    const count = struct {
        fn f(a: std.mem.Allocator, d: *database_mod.Database, comptime table: []const u8) !i64 {
            const q = try a.print("SELECT COUNT(*) FROM " ++ table, .{});
            defer a.free(q);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            var st = try database_mod.Statement.prepare(arena.allocator(), d, q);
            defer st.finalize();
            if (!(try st.step())) return 0;
            return st.columnInt64(0);
        }
    }.f;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const body1 = "pub fn hybridSplit() usize {\n    return 46;\n}\n";
    upsertInto(alloc, &db, "alpha.zig", 1_000, body1.len, body1);
    const files1 = try count(arena.allocator(), &db, "code_files");
    const lines1 = try count(arena.allocator(), &db, "code_lines");
    try std.testing.expectEqual(@as(i64, 1), files1);
    try std.testing.expectEqual(@as(i64, 3), lines1);
    // 同 mtime+size 再存一次：不重写（行数不变）。
    upsertInto(alloc, &db, "alpha.zig", 1_000, body1.len, body1);
    try std.testing.expectEqual(files1, try count(arena.allocator(), &db, "code_files"));
    try std.testing.expectEqual(lines1, try count(arena.allocator(), &db, "code_lines"));
    // 文件变了（mtime 不同、行数不同）：旧行清掉、新行进来。
    const body2 = "pub fn hybridSplit() usize {\n    return 99;\n}\n// extra\n";
    upsertInto(alloc, &db, "alpha.zig", 2_000, body2.len, body2);
    try std.testing.expectEqual(@as(i64, 1), try count(arena.allocator(), &db, "code_files"));
    try std.testing.expectEqual(@as(i64, 4), try count(arena.allocator(), &db, "code_lines"));
}

test "buildContextBlock: question keywords retrieve fresh snippets (P6-③)" {
    const alloc = std.testing.allocator;
    const util_time2 = @import("../util/time.zig");
    var dbuf: [128]u8 = undefined;
    const dir = try std.mem.print(&dbuf, "/tmp/ziv_ci_ctx_{d}", .{util_time2.nowMillis()});
    try fs_ops.ensureDir(dir);
    var pbuf: [160]u8 = undefined;
    const file_a = try std.mem.print(&pbuf, "{s}/widget.zig", .{dir});
    try fs_ops.writeFile(file_a, "pub const WIDGET_MARKER = 7;\npub fn widgetRender() void {}\nconst unrelated = 1;\n");
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    defer std.Io.Dir.cwd().deleteTree(io_state.io(), dir) catch {};
    const io = io_state.io();
    var vbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&vbuf, "{s}/index.db", .{dir});
    var db = try database_mod.Database.init(alloc, db_path);
    defer db.deinit();
    try ensureSchema(&db);
    const st = try std.Io.Dir.cwd().statFile(io, file_a, .{});
    upsertInto(alloc, &db, file_a, @as(i64, @intCast(st.mtime.nanoseconds)), st.size, "pub const WIDGET_MARKER = 7;\npub fn widgetRender() void {}\nconst unrelated = 1;\n");

    // injectable core: run the builder against an explicit connection by
    // temporarily pointing the global at it (the builder is global-conn
    // shaped; tests borrow it under the same mutex discipline).
    const saved = global_conn;
    const saved_failed = global_failed;
    global_conn = db;
    global_failed = false;
    defer {
        global_conn = saved;
        global_failed = saved_failed;
        if (global_conn == null) {} // saved was null: nothing to restore
    }
    // stopword question: only the real keyword survives.
    const block = buildContextBlock(alloc, io, "how does the widget render work", 8) orelse return error.TestUnexpectedResult;
    defer alloc.free(block);
    try std.testing.expect(std.mem.indexOf(u8, block, "widget.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "WIDGET_MARKER") != null);
    try std.testing.expect(last_injected >= 1);
    // Unrelated question → no block (caller drops stale context).
    const none = buildContextBlock(alloc, io, "pasta carbonara dinner", 8);
    try std.testing.expect(none == null);
}
