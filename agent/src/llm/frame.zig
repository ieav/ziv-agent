//! harness 代注入帧的识别（2026-11-27 修复批 B5）。
//!
//! plan 模式契约、后台通知合并帧、@引用展开都以 `<system-reminder>` 开头；
//! 技能调用以 `[Skill: ` 开头。它们都不是用户说的话——会话提取、话题向量、
//! 关键事实提炼三处要跳过它们。此前判定散在 memory_ops 与 history 两份拷贝，
//! 且技能帧把用户随技能写的 Task 段一起丢了：`/bug-fix 登录接口报 500` 里
//! 「登录接口报 500」这句用户原话进不了任何提取。这里统一成一份：
//!   · isHarnessFrame —— 是否代注入帧；
//!   · skillTaskText  —— 技能帧里 `\n\nTask: ` 之后用户真正写的文本
//!     （占位 "follow the skill instructions" / 空任务 → null）。
const std = @import("std");
const provider = @import("provider.zig");

pub const Message = provider.Message;

pub fn isHarnessFrame(msg: Message) bool {
    if (msg.role != .user) return false;
    for (msg.content) |block| {
        if (block != .text) continue;
        return std.mem.startsWith(u8, block.text, "<system-reminder>") or
            std.mem.startsWith(u8, block.text, "[Skill: ");
    }
    return false;
}

/// 技能帧里的用户任务文本。技能正文本身不返回（那不是用户说的话）。
pub fn skillTaskText(msg: Message) ?[]const u8 {
    if (msg.role != .user) return null;
    for (msg.content) |block| {
        if (block != .text) continue;
        if (!std.mem.startsWith(u8, block.text, "[Skill: ")) return null;
        // 取**最后一个** "\n\nTask: "：技能正文自己也可能含这个词（或经
        // $ARGUMENTS 替换后带进来），真正的 Task 段永远在末尾（复审）。
        const at = std.mem.lastIndexOf(u8, block.text, "\n\nTask: ") orelse return null;
        const task = block.text[at + "\n\nTask: ".len ..];
        if (task.len == 0) return null;
        if (std.mem.eql(u8, task, "follow the skill instructions")) return null;
        return task;
    }
    return null;
}

/// `text` 必须是字面量（comptime）：块数组放进每个调用点自己的静态存储。此前是函数
/// 栈上的数组取地址返回——出函数即悬垂，macOS 上栈没被改写所以"能用"，Linux 的栈布局
/// 不同，CI 上 content 读到垃圾、skillTaskText 返回 null 后 `.?` panic（2026-12-30）。
fn mkUser(comptime text: []const u8) Message {
    const S = struct {
        const blocks = [_]provider.ContentBlock{.{ .text = text }};
    };
    return .{ .role = .user, .content = @constCast(&S.blocks), .timestamp = 0 };
}

test "isHarnessFrame / skillTaskText (B5)" {
    const skill_frame = mkUser("[Skill: bug-fix]\n# Body\nsteps…\n\nTask: 登录接口报 500，线上不要重启 pod");
    try std.testing.expect(isHarnessFrame(skill_frame));
    try std.testing.expectEqualStrings("登录接口报 500，线上不要重启 pod", skillTaskText(skill_frame).?);

    // 技能正文里也出现 "Task: " 时取末尾那个（真正的 Task 段）。
    try std.testing.expectEqualStrings("真正的任务", skillTaskText(mkUser("[Skill: demo]\nExample:\n\nTask: 示例文本\n\nTask: 真正的任务")).?);
    // 占位任务 / 无任务段 → null（整条跳过）。
    try std.testing.expect(skillTaskText(mkUser("[Skill: demo]\nbody\n\nTask: follow the skill instructions")) == null);
    try std.testing.expect(skillTaskText(mkUser("[Skill: demo]\nbody without a task section")) == null);

    // 非 harness 帧。
    try std.testing.expect(!isHarnessFrame(mkUser("real user text")));
    try std.testing.expect(skillTaskText(mkUser("real user text")) == null);
    // <system-reminder> 帧：整条跳过，没有 Task 可保留。
    const rem = mkUser("<system-reminder>\nYou are in PLAN MODE.</system-reminder>");
    try std.testing.expect(isHarnessFrame(rem));
    try std.testing.expect(skillTaskText(rem) == null);
}
