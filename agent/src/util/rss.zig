//! 当前常驻内存（字节）——给 runtime 的 `mem_usage_high` 规则喂数
//! （2026-12-29，TODO P65 2.5）。此前 healthCheckTask 写死
//! `memory_used_bytes = 0`，规则永远"通过"，/context 如实标"未启用"。
//! 这个进程曾每次 dispatch 泄 ~20 MB（P59 A2；smp_allocator 没有泄漏检测）——
//! 运行时 RSS 是真实长会话里唯一能抓到下一次泄漏的兜底。
//!
//!   · macOS：`mach task_info(TASK_BASIC_INFO).resident_size`——**当前值**。
//!     不用 getrusage 的峰值：stb 解一张 8000×8000 的图瞬时 256 MB，峰值会把
//!     一次大图当成永久泄漏。
//!   · Linux：打开 /proc/self/statm 需要一个 Io，这里退到 getrusage 的峰值
//!     （ru_maxrss，KiB）——接受"大图后误报"的平台差异，总比常量 0 强。
//!   · Windows / 其它：null → 规则在该平台仍标"未启用"。
const std = @import("std");
const builtin = @import("builtin");

pub fn residentBytes() ?u64 {
    switch (builtin.os.tag) {
        .driverkit, .ios, .maccatalyst, .macos, .tvos, .visionos, .watchos => {
            const task_port = std.c.mach_task_self();
            // mach_task_self may fail "if there are any resource failures or other errors".
            if (task_port == std.c.TASK.NULL) return null;
            var info_count = std.c.MACH.TASK.BASIC.INFO_COUNT;
            var info: std.c.mach_task_basic_info = undefined;
            const kr = std.c.task_info(task_port, std.c.MACH.TASK.BASIC.INFO, @as(std.c.task_info_t, @ptrCast(&info)), &info_count);
            if (kr != 0) return null;
            return @intCast(info.resident_size);
        },
        .linux => {
            // RUSAGE_SELF = 0；Linux 的 ru_maxrss 单位是 KiB（macOS 是字节）。
            const ru = std.posix.getrusage(0);
            if (ru.maxrss <= 0) return null;
            return @as(u64, @intCast(ru.maxrss)) * 1024;
        },
        else => return null,
    }
}

test "residentBytes: a live process reports a plausible resident size where supported" {
    // 实测（2026-12-29，pty 套件里的活会话）：18–28 MB。下限 1 MB 只排除
    // "返回了垃圾的 0/负数"；没有上限——长会话本来就可能更大。
    if (residentBytes()) |n| {
        try std.testing.expect(n > 1 * 1024 * 1024);
    }
}
