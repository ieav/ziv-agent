//! 记忆检索的词面基线（2026-12-10 第 3 批）。
//!
//! 用的是与 ziv 同一份嵌入（src/util/embedding.zig，只依赖 std）和同一套
//! 按问题检索的口径（memory/injection.zig rankRelated：余弦 ≥ 阈值、最多 4
//! 条、短于 12 字节的提问不查）。样本在 memory-baseline.json，人工编写。
//!
//!   cd agent && zig run --dep emb --dep math -Mroot=scripts/memory_baseline.zig \
//!          -Memb=src/util/embedding.zig -Mmath=src/math/mod.zig
//!
//! （embedding.zig / math 作为单独模块挂进来：zig 不允许 import 模块根目录之外的
//! 文件；math 是 `--tune` 用的黄金分割搜索所在，不带 `--dep math` 编不过。）
//!
//! 改 embedding、分词或 RELATED_MIN_COS 前后各跑一次，把数字记进
//! docs/memory-fix-plan.md。这里量的是**词面**检索的极限：同义改写召不回
//! 是方法本身的上限，不是调参能解决的。
//!
//! `--tune`（2026-12-30，P65：黄金分割搜索第一次有了消费者）：不再手挑 6 个阈值
//! 逐个试，用 math.phi_condense.goldenSectionSearch 在 [0.05, 0.80] 上直接找
//! `漏掉的相关 + 混进的噪声` 最小的阈值（DESIGN §一 黄金分割的定位就是"超参优化"）：
//!
//!   cd agent && zig run --dep emb --dep math -Mroot=scripts/memory_baseline.zig \
//!          -Memb=src/util/embedding.zig -Mmath=src/math/mod.zig -- --tune [baseline.json]
//!
//! 目标函数是阶跃的（命中数整数跳），黄金分割会收敛到最优平台内部的一点；
//! 平台左端点（多收一条）与右端点（多拒一条）同分，脚本把平台两端一并打出，
//! 并与原 6 点网格的最优对照。样本只有十几个提问，结论是"量级"不是"小数点后两位"。
const std = @import("std");
const emb = @import("emb");
const math = @import("math");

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
    var tune = false;
    var path: []const u8 = "scripts/memory-baseline.json";
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--tune")) {
            tune = true;
        } else {
            path = arg;
        }
    }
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

    // 每个提问先算好前 4（与 rankRelated 同一个插入排序）及其标签，阈值只是在这份
    // 固定结果上画线——网格与 --tune 共用。
    const Scored = struct { score: f32, relevant: bool };
    var per_case: std.ArrayList([]Scored) = .empty;
    var qbuf: [emb.DIMS]f32 = undefined;
    const Hit = struct { idx: usize, score: f32 };
    var hits: [MAX_HITS]Hit = undefined;
    for (parsed.cases) |c| {
        if (std.mem.trim(u8, c.query, " \t\r\n").len < MIN_QUERY_BYTES) {
            gated += 1;
            continue;
        }
        emb.embedInto(&qbuf, c.query);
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
        const row = try alloc.alloc(Scored, n);
        for (hits[0..n], 0..) |h, i| row[i] = .{ .score = h.score, .relevant = has(c.relevant, memos.items[h.idx]) };
        try per_case.append(alloc, row);
        rel_total += c.relevant.len;
        noise_total += c.near.len + parsed.pool.len;
    }
    for (thresholds, 0..) |t, ti| {
        for (per_case.items) |row| {
            for (row) |h| {
                if (h.score < t) continue;
                if (h.relevant) rel_hit[ti] += 1 else noise_hit[ti] += 1;
            }
        }
    }

    std.debug.print("cases {d} · memories {d} · short queries gated {d}\n", .{ parsed.cases.len, memos.items.len, gated });
    std.debug.print("threshold  hits-in-top4   of which noise   noise rate\n", .{});
    for (thresholds, 0..) |t, ti| {
        const total = rel_hit[ti] + noise_hit[ti];
        const rate: f64 = if (total == 0) 0 else @as(f64, @floatFromInt(noise_hit[ti])) / @as(f64, @floatFromInt(total));
        std.debug.print("  {d:.2}       {d:>3}              {d:>3}            {d:.0}%\n", .{ t, total, noise_hit[ti], rate * 100 });
    }

    if (tune) {
        const Ctx = struct {
            rows: []const []Scored,
            rel_total: usize,
            fn loss(self: @This(), t: f64) f64 {
                var tp: usize = 0;
                var fp: usize = 0;
                for (self.rows) |row| {
                    for (row) |h| {
                        if (h.score < t) continue;
                        if (h.relevant) tp += 1 else fp += 1;
                    }
                }
                return @floatFromInt((self.rel_total - tp) + fp); // 漏掉的相关 + 混进的噪声
            }
        };
        const ctx = Ctx{ .rows = per_case.items, .rel_total = rel_total };
        const TOL = 0.002;
        const best = math.goldenSectionSearch(Ctx, Ctx.loss, ctx, 0.05, 0.80, TOL);
        // 阶跃目标：最优平台的两端（左端多收、右端多拒同分）一并打出。
        var lo = best;
        while (lo - TOL >= 0.05 and ctx.loss(lo - TOL) <= ctx.loss(best)) lo -= TOL;
        var hi = best;
        while (hi + TOL <= 0.80 and ctx.loss(hi + TOL) <= ctx.loss(best)) hi += TOL;
        var grid_best = thresholds[0];
        var grid_loss: f64 = std.math.floatMax(f64);
        for (thresholds) |t| {
            const l = ctx.loss(t);
            if (l < grid_loss) {
                grid_loss = l;
                grid_best = t;
            }
        }
        std.debug.print("\n--tune · 黄金分割搜索（math.goldenSectionSearch，[0.05, 0.80]，tol {d}）\n", .{TOL});
        std.debug.print("  最优阈值 ≈ {d:.3}（同分平台 {d:.3} – {d:.3}）· loss = {d:.0}\n", .{ best, lo, hi, ctx.loss(best) });
        std.debug.print("  对照：6 点网格最优 {d:.2} · loss = {d:.0}\n", .{ grid_best, grid_loss });
        std.debug.print("  样本只有十几个提问：结论是量级，不是小数点后两位；同义改写召不回是词面方法的上限。\n", .{});
    }
}

fn push(alloc: std.mem.Allocator, memos: *std.ArrayList([]const u8), vecs: *std.ArrayList([emb.DIMS]f32), text: []const u8) !void {
    try memos.append(alloc, text);
    var v: [emb.DIMS]f32 = undefined;
    emb.embedInto(&v, text);
    try vecs.append(alloc, v);
}
