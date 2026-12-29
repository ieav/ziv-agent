/// Utility modules — collection of reusable tools from Claude Code CLI patterns.
/// 2026-12-29 P65 Phase A5：11 个零消费者的文件已删（shell_quote / path / string_utils /
/// memoize / semver / lockfile / http_client / tempfile / subprocess / platform /
/// binary_check），各自被谁替代见 TODO P65。
pub const cancel = @import("cancel.zig");
pub const hash = @import("hash.zig");
pub const uuid = @import("uuid.zig");
pub const log = @import("log.zig");
pub const format = @import("format.zig");
pub const env = @import("env.zig");
pub const system_dirs = @import("system_dirs.zig");
pub const json_helpers = @import("json_helpers.zig");
pub const tokens = @import("tokens.zig");
pub const time = @import("time.zig");
pub const file_cache = @import("file_cache.zig");
pub const find_executable = @import("find_executable.zig");
pub const sanitization = @import("sanitization.zig");
pub const cleanup = @import("cleanup.zig");
pub const diff = @import("diff.zig");
pub const fs_ops = @import("fs_ops.zig");
pub const glob_match = @import("glob_match.zig");
pub const ripgrep = @import("ripgrep.zig");

// Re-export common types
pub const CancelToken = cancel.CancelToken;
pub const FileStateCache = file_cache.FileStateCache;
pub const TokenBudget = tokens.TokenBudget;
