/// Memory types — defines the memory taxonomy for the three-tier memory system.
const std = @import("std");

/// 被后来的说法推翻的行：`description` 改写成这个前缀 + 原来的事实类型。
/// 行留在库里（/memory list 可见、/memory pin 恢复），只是不再注入、不参与
/// 查重（2026-12-10）。不直接删——删错了真事实就永久丢了。
pub const SUPERSEDED_PREFIX = "superseded:";

pub const MemoryType = enum {
    user, // User preferences, role, knowledge
    feedback, // Corrections and guidance from user
    project, // Project-specific context
    reference, // External references and resources
};

/// 记忆所在的层（2026-11-27 续批 #21）。与 MemoryType 是两个维度：
/// type 说"这是什么"（用户偏好 / 项目事实 / 反馈），tier 说"存在哪、跟谁走"。
pub const Tier = enum {
    /// 项目层：<项目根>/.ziv/memory.db，只在这个项目里注入。
    project,
    /// 用户层：用户数据目录下的 memory.db，跨项目注入。
    user,
};

pub const MemoryEntry = struct {
    id: [16]u8,
    mem_type: MemoryType,
    name: []const u8,
    description: []const u8,
    content: []const u8,
    access_count: u32,
    created_at: i64,
    updated_at: i64,
    /// 这条记忆在哪个层。写入时以调用方选的库为准（MemorySystem.storeTo），
    /// 读出来时由存储层填好——续期、删除要按它回到正确的库。
    tier: Tier = .project,
    /// 用户置顶（scope='pinned'，续批 #20）：注入排最前，不进自动清理。
    pinned: bool = false,

    /// 这条是不是已被后来的说法推翻（见 SUPERSEDED_PREFIX）。
    pub fn superseded(self: MemoryEntry) bool {
        return std.mem.startsWith(u8, self.description, SUPERSEDED_PREFIX);
    }
};

pub const MemoryTier = enum {
    working, // In-memory LRU, current session
    episodic, // SQLite, past interaction history
    semantic, // Knowledge graph, extracted facts
};
