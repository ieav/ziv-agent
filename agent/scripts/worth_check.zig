//! 入库前过滤（src/memory/worth.zig）在一份标注样本上的成绩。
//!
//! 样本是一个 JSON 数组，每项 {"content": "...", "label": "keep" | "junk"}。
//! 改 worth.zig 的规则前后各跑一次，看两个数：噪声被拒了多少、有用的是否
//! 被误拒。
//!
//!   cd agent && zig run --dep worth -Mroot=scripts/worth_check.zig -Mworth=src/memory/worth.zig -- <样本.json>
//!
//! 真实库的行不进 git（是用户的私有记忆）：从库里导出到临时目录再跑——
//!   sqlite3 memory.db "select json_group_array(json_object('content',content,'label',case when substr(hex(id),1,8) in (<噪声 id 前缀>) then 'junk' else 'keep' end)) from memories"
const std = @import("std");
const worth = @import("worth");

const Sample = struct { content: []const u8, label: []const u8 };

pub fn main(init: std.process.Init) !void {
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, alloc);
    _ = args_it.next(); // skip argv[0]
    const path = args_it.next() orelse {
        std.debug.print("usage: worth_check <sample.json>\n", .{});
        return error.Usage;
    };
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(16 << 20));
    const samples = try std.json.parseFromSliceLeaky([]Sample, alloc, text, .{ .ignore_unknown_fields = true });

    var junk_rejected: usize = 0;
    var junk_total: usize = 0;
    var keep_kept: usize = 0;
    var keep_total: usize = 0;
    std.debug.print("--- 误拒（有用却被拒）---\n", .{});
    for (samples) |s| {
        const v = worth.judge(s.content);
        const is_junk = std.mem.eql(u8, s.label, "junk");
        if (is_junk) {
            junk_total += 1;
            if (v != .keep) junk_rejected += 1;
        } else {
            keep_total += 1;
            if (v == .keep) keep_kept += 1 else std.debug.print("[{s}] {s}\n", .{ worth.label(v), oneLine(s.content) });
        }
    }
    std.debug.print("--- 漏拒（噪声却放行）---\n", .{});
    for (samples) |s| {
        if (!std.mem.eql(u8, s.label, "junk")) continue;
        if (worth.judge(s.content) == .keep) std.debug.print("{s}\n", .{oneLine(s.content)});
    }
    std.debug.print("=== 噪声拒 {d}/{d} · 有用留 {d}/{d} ===\n", .{ junk_rejected, junk_total, keep_kept, keep_total });
}

fn oneLine(s: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, s, '\n') orelse s.len;
    return s[0..@min(end, 60)];
}
