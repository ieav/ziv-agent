//! 记忆检索的词面基线（2026-12-10 第 3 批）。
//!
//! 用的是与 ziv 同一份嵌入（src/util/embedding.zig，只依赖 std）和同一套
//! 按问题检索的口径（memory/injection.zig rankRelated：余弦 ≥ 阈值、最多 4
//! 条、短于 12 字节的提问不查）。样本在 memory-baseline.json，人工编写。
//!
//!   cd agent && zig run --dep emb -Mroot=scripts/memory_baseline.zig -Memb=src/util/embedding.zig
//!
//! （embedding.zig 作为单独模块挂进来：zig 不允许 import 模块根目录之外的
//! 文件。）
//!
//! 改 embedding、分词或 RELATED_MIN_COS 前后各跑一次，把数字记进
//! docs/memory-fix-plan.md。这里量的是**词面**检索的极限：同义改写召不回
//! 是方法本身的上限，不是调参能解决的。
const std = @import("std");
const emb = @import("emb");

const MIN_QUERY_BYTES = 12; // = memory/injection.zig RELATED_MIN_QUERY_BYTES
const MAX_HITS = 4; // = RELATED_MAX

const Case = struct {
    query: []const u8,
    relevant: []const []const u8,
    near: []const []const u8,
};
const Set = struct {
    pool: []const []const u8,
    cases: []const Case,
};

fn has(list: []const []const u8, text: []const u8) bool {
    for (list) |t| {
        if (std.mem.eql(u8, t, text)) return true;
    }
    return false;
}

pub fn main(init: std.process.Init) !void {
    // 进程级分配器，退出时由系统回收（与 ziv 主程序同一口径）。
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    defer args_it.deinit();
    _ = args_it.next(); // skip argv[0]
    const path = args_it.next() orelse "scripts/memory-baseline.json";
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20));
    const parsed = try std.json.parseFromSliceLeaky(Set, alloc, text, .{ .ignore_unknown_fields = true });

    var memos: std.ArrayList([]const u8) = .empty;
    var vecs: std.ArrayList([emb.DIMS]f32) = .empty;
    for (parsed.pool) |p| try push(alloc, &memos, &vecs, p);
    for (parsed.cases) |c| {
        for (c.relevant) |m| if (!has(memos.items, m)) try push(alloc, &memos, &vecs, m);
        for (c.near) |m| if (!has(memos.items, m)) try push(alloc, &memos, &vecs, m);
    }

    const thresholds = [_]f32{ 0.15, 0.20, 0.25, 0.30, 0.35, 0.40 };
    var rel_hit: [thresholds.len]usize = @splat(0);
    var rel_total: usize = 0;
    var noise_hit: [thresholds.len]usize = @splat(0);
    var noise_total: usize = 0;
    var gated: usize = 0;

    var qbuf: [emb.DIMS]f32 = undefined;
    const Hit = struct { idx: usize, score: f32 };
    var hits: [MAX_HITS]Hit = undefined;
    for (parsed.cases) |c| {
        if (std.mem.trim(u8, c.query, " \t\r\n").len < MIN_QUERY_BYTES) gated += 1;
        emb.embedInto(&qbuf, c.query);
        // 前 4（与 rankRelated 同一个插入排序）。
        var n: usize = 0;
        for (vecs.items, 0..) |*v, vi| {
            const score = emb.cosine(&qbuf, v);
            var at: usize = n;
            while (at > 0 and hits[at - 1].score < score) at -= 1;
            if (at >= MAX_HITS) continue;
            var k: usize = @min(n, MAX_HITS - 1);
            while (k > at) : (k -= 1) hits[k] = hits[k - 1];
            hits[at] = .{ .idx = vi, .score = score };
            if (n < MAX_HITS) n += 1;
        }
        for (thresholds, 0..) |t, ti| {
            for (hits[0..n]) |h| {
                if (h.score < t) continue;
                const m = memos.items[h.idx];
                if (has(c.relevant, m)) rel_hit[ti] += 1;
                if (has(c.near, m) or has(parsed.pool, m)) noise_hit[ti] += 1;
            }
        }
        rel_total += c.relevant.len;
        noise_total += c.near.len + parsed.pool.len;
    }

    std.debug.print("cases {d} · memories {d} · short queries gated {d}\n", .{ parsed.cases.len, memos.items.len, gated });
    std.debug.print("threshold  hits-in-top4   of which noise   noise rate\n", .{});
    for (thresholds, 0..) |t, ti| {
        const total = rel_hit[ti] + noise_hit[ti];
        const rate: f64 = if (total == 0) 0 else @as(f64, @floatFromInt(noise_hit[ti])) / @as(f64, @floatFromInt(total));
        std.debug.print("  {d:.2}       {d:>3}              {d:>3}            {d:.0}%\n", .{ t, total, noise_hit[ti], rate * 100 });
    }
}

fn push(alloc: std.mem.Allocator, memos: *std.ArrayList([]const u8), vecs: *std.ArrayList([emb.DIMS]f32), text: []const u8) !void {
    try memos.append(alloc, text);
    var v: [emb.DIMS]f32 = undefined;
    emb.embedInto(&v, text);
    try vecs.append(alloc, v);
}
