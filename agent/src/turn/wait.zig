//! 可中断的退避等待（2026-12-30 P65 Phase C2 从 repl.zig 搬出，纯移动）。
const std = @import("std");
const menu = @import("../util/menu.zig");
const termio = @import("../util/termio.zig");
const lineinput = @import("../util/lineinput.zig");
const format_mod = @import("../util/format.zig");
const util_time = @import("../util/time.zig");

/// 退避等待（429/网络类自动重试之间）：200ms 一片，Esc/Ctrl-C 立即中止
/// （返回 true）。2026-12-06 之前这里是裸 sleepMs——账户并发占满时网关
/// 要等到"别的请求跑完"（几十秒），退避随之变长，期间既看不到状态、
/// 也取消不了。等待期终端进 raw：编辑键由编辑器泵消费，不泄漏给 shell。
/// 2026-12-09：等待期状态行实时刷新（剩余秒数 + spinner 帧）——最长
/// 60s 的退避此前是全屏幕静止，用户无从区分"在等"和"卡死"（TODO P45
/// 登记「退避等待期间状态行不走」即此）。regionStatus 与流式 tick 同一
/// 通道，回合 region 此时仍在（streamComplete 的错误返回不拆 region）。
pub fn waitInterruptible(ms: u32, label: []const u8, r: ?*std.Io.Reader, w: *std.Io.Writer, fw: *std.Io.File.Writer) bool {
    if (r) |rr| {
        var guard = menu.RawGuard{};
        guard.enterNoSig();
        if (guard.active) {
            defer guard.restore();
            var waited: u32 = 0;
            var frame: usize = 0;
            while (waited < ms) : (waited += 200) {
                const slice: i32 = @intCast(@min(@as(u32, 200), ms - waited));
                if (termio.pollInput(slice) == 1) {
                    if (lineinput.editorLiveKey(rr, w)) return true;
                } else {
                    var sb: [128]u8 = undefined;
                    const st = std.mem.print(&sb, "{s} {s} · 剩余 {d}s/{d}s · Esc 取消", .{
                        format_mod.spinnerFrame(frame),
                        label,
                        (ms - waited + 999) / 1000,
                        (ms + 999) / 1000,
                    }) catch label;
                    frame += 1;
                    lineinput.regionStatus(w, st);
                    std.Io.File.Writer.flush(fw) catch {};
                }
            }
            return false;
        }
    }
    util_time.sleepMs(ms);
    return false;
}
