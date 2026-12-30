/// Configuration system — hierarchical settings loading from multiple sources.
/// Priority (implemented): local_settings > project_settings > user_settings,
/// with environment variables filling only unset API keys / base URLs.
/// (The session/cli_args tiers from the original design were never built.)
const std = @import("std");
const system_dirs = @import("util/system_dirs.zig");
const fs_ops = @import("util/fs_ops.zig");
const json_helpers = @import("util/json_helpers.zig");
const auth_mode = @import("tools/auth_mode.zig");
const env_mod = @import("util/env.zig");
const zivroot = @import("util/zivroot.zig");
const rule_parser = @import("tools/rule_parser.zig");
const hooks_mod = @import("hooks/hooks.zig");
const registry_mod = @import("tools/registry.zig");
const effort_mod = @import("llm/effort.zig");
const logger = @import("util/log.zig");
const time_mod = @import("util/time.zig");

pub const SettingSource = enum {
    user_settings,
    project_settings,
    local_settings,
    cli_args,
    session,
};

pub const Settings = struct {
    permission_mode: auth_mode.PermissionMode = .default,
    /// MCP 启动自动连接（2026-11-10：配置了就该连上，不该让人再敲
    /// /mcp connect）。ZIV_MCP_AUTOSTART=0 可关。
    mcp_autostart: bool = true,
    /// 信任 MCP 服务器自宣的 readOnlyHint(默认 false,2026-11-22):
    /// true 时 RO-hint 的 MCP 工具在 default/plan 模式按只读放行;
    /// false 时一律走 ask 门(hint 是服务器自宣、不可审计)。改动需
    /// 重连 MCP 会话生效(注册时读取)。
    mcp_trust_readonly_hint: bool = false,
    /// 输出风格（Concise Output Style）：default = 现行为；concise =
    /// 结果优先（省略开场白/过程叙述/结尾复述）。非法值回落 default。
    output_style: []const u8 = "default",
    /// 工具输出显示档（2026-12-09 三态）：full = 完整过程（≤50 行 +
    /// 8 KiB，超出截断标记）；brief = 前 3 行 + 折叠标记；key = 关键
    /// 链路（工具体 0 行、调用头单行摘要、diff 不展开，只留状态类小
    /// 输出）。默认 key——"过程刷屏"是既有最大噪音源。Ctrl+O 循环切
    /// 档即写盘，/config 有同名项；非法值回落 key。
    tool_output_display: []const u8 = "key",
    allow_rules: []const auth_mode.PermissionRule = &.{},
    deny_rules: []const auth_mode.PermissionRule = &.{},
    ask_rules: []const auth_mode.PermissionRule = &.{},
    /// M6 Hooks（src/hooks/hooks.zig）：Pre/PostToolUse 外部钩子。空表
    /// = 无钩子（零开销——执行口先查长度再走配置）。
    hooks_pre: []const hooks_mod.HookEntry = &.{},
    hooks_post: []const hooks_mod.HookEntry = &.{},
    /// T5.1 生命周期钩子（2026-11-19）：Stop/PreCompact/SessionStart。
    hooks_stop: []const hooks_mod.HookEntry = &.{},
    hooks_pre_compact: []const hooks_mod.HookEntry = &.{},
    hooks_session_start: []const hooks_mod.HookEntry = &.{},
    api_keys: ApiKeys = .{},
    env_sourced: ApiKeysEnvSourced = .{},
    default_model: []const u8 = "gpt-4o",
    /// Explicit backend override ("openai"/"claude"/"ollama"). When set it
    /// beats name-based detection, so custom model names (glm-4.6, deepseek-…)
    /// can be routed through a configured compatible gateway.
    default_backend: ?[]const u8 = null,
    /// Response budget. 16384, not 4096: reasoning models stream their
    /// thinking as output tokens (GLM reasoning_content, Claude thinking),
    /// and a heavy turn can burn 4K+ before writing a word of the actual
    /// answer — at 4096 the model literally ran out of room mid-thought
    /// (the "out=4096, zero content" empty-response pathology).
    max_tokens: u32 = 16384,
    /// 推理强度（2026-12-06 真模型基准）：auto = 首轮 high、工具轮 low、
    /// 工具报错后升回 high、单轮想过头时下一轮提醒（llm/effort.zig）；
    /// max/high/low = 每轮固定。默认 auto：基准里优化/写功能类任务快
    /// 4–14 倍，修复类持平；max 不发参数，发出的字节与改动前相同（一键
    /// 回到原行为）。非法值回落 auto。仅对认 reasoning_effort 的模型生效
    /// （GLM-5.2+），网关 400 时自动去参并本会话停发。
    reasoning_effort: []const u8 = "auto",
    /// Cross-session memory injection budget (tokens): how much of the
    /// system prompt the memory block may occupy. Manual knob (T1.1);
    /// adaptive per-model scaling arrives with T1.2. 1200 default — 800
    /// starved mature projects; larger defaults wait for the extraction
    /// quality gate (T2.x) to land first.
    memory_budget_tokens: u32 = 1200,
    /// P2: concurrent subagent workers per agent dispatch. 1 = serial
    /// (escape hatch); clamped to 1..10 on load. Default 4: 只读 fan-out
    /// 的并行收益仍在、网关限流风险可控（写型 dispatch 恒串行，不受
    /// 此值影响）。
    subagent_concurrency: u32 = 4,
    /// P4: automatic error recovery (429/timeout backoff retries, overflow
    /// auto-compact). Off → every error goes straight to the selector.
    auto_fix: bool = true,
    /// P2.5: automatic DEEP compaction under context pressure — LLM
    /// extraction (summary + recent rounds verbatim) before any φ
    /// truncation. Off → pressure falls straight to the lossy φ path.
    auto_deep_compact: bool = true,
    /// 按问题检索（每回合拿当前消息再查一遍记忆库，字面相近的几条走请求
    /// 尾注）。**默认关**（2026-12-11）：真实库 + 真实提问实测，97% 的提问都会
    /// 带回东西、几乎全是噪声（TODO P55 B）。记忆块照常注入；要开回来在
    /// settings.json 里设 true。
    related_memory_retrieval: bool = false,
    /// Agent-loop iterations per turn (LLM rounds). A systematic
    /// debugging marathon legitimately needs more than 50 — reaching the
    /// cap now prefills 「继续」 instead of a bare stop; raise via
    /// settings.json. Clamp at parse: 1..200.
    agent_loop_limit: u32 = 50,
    /// F2②（2026-11-15）：模型上下文窗口覆盖（tokens，0 = 按内置静态表
    /// 估）。静态表对表外模型一律按 32K 算（真窗口更大 → 每次会话被过
    /// 早压缩、摘要套摘要信息衰减），对表内但实际窗口更小的变体又会撞
    /// 400——显式配置永远最准。提示符 % 与压缩梯子共用此口径。
    context_window: u32 = 0,
    max_snapshots: u32 = 100,
    checkpointing_enabled: bool = true,
    system_prompt: ?[]const u8 = null,
    /// 受管键的来源层（2026-12-15）：加载时每个键**最后一次**由哪一层给出
    /// （local > project > user）。保存用户层时，被更高层给出的键不动——它归
    /// 那一层管（`syncOverriddenLayersAt` 会把运行时的改动写回那一层）。
    /// 此前 saveSettings 把三层合并后的整份值写回用户层：在带
    /// `.ziv/settings.json` 的仓库里按一次 Ctrl+O，项目层的 hooks / 规则 /
    /// permission_mode / system_prompt 就被永久写进全局配置、带到所有项目。
    origins: [@typeInfo(ManagedKey).@"enum".field_names.len]SettingSource = @splat(.user_settings),

    pub fn originOf(self: *const Settings, key: ManagedKey) SettingSource {
        return self.origins[@backingInt(key)];
    }

    fn noteOrigin(self: *Settings, key: ManagedKey, layer: SettingSource) void {
        self.origins[@backingInt(key)] = layer;
    }

    /// 这个键现在是不是归用户层管（没被项目 / 本地层覆盖）。
    pub fn ownedByUserLayer(self: *const Settings, key: ManagedKey) bool {
        return self.originOf(key) == .user_settings;
    }
    /// saveSettings 管的键。api_keys 的子键也各占一项。
    pub const ManagedKey = enum {
        permission_mode,
        output_style,
        tool_output_display,
        reasoning_effort,
        default_model,
        default_backend,
        system_prompt,
        max_tokens,
        memory_budget_tokens,
        subagent_concurrency,
        agent_loop_limit,
        context_window,
        max_snapshots,
        auto_fix,
        auto_deep_compact,
        related_memory_retrieval,
        checkpointing_enabled,
        mcp_autostart,
        mcp_trust_readonly_hint,
        openai,
        openai_base_url,
        anthropic,
        anthropic_base_url,
        brave,
        ollama_host,
    };
    pub const ApiKeys = struct {
        openai: ?[]const u8 = null,
        openai_base_url: ?[]const u8 = null,
        anthropic: ?[]const u8 = null,
        anthropic_base_url: ?[]const u8 = null,
        ollama_host: []const u8 = "http://localhost:11434",
        brave_api_key: ?[]const u8 = null,
    };

    /// Which api_keys fields were filled from the environment. Env values
    /// are transient (they point into environ and may be secrets) —
    /// saveSettings must not silently persist them to disk.
    pub const ApiKeysEnvSourced = struct {
        openai: bool = false,
        openai_base_url: bool = false,
        anthropic: bool = false,
        anthropic_base_url: bool = false,
        brave: bool = false,
    };
};

/// 顶层键名是否归 saveSettings 管（其余键保存时原样保留）。
fn isManagedTopLevel(name: []const u8) bool {
    const containers = [_][]const u8{ "api_keys", "allow_rules", "deny_rules", "ask_rules", "hooks" };
    for (containers) |c| {
        if (std.mem.eql(u8, name, c)) return true;
    }
    const scalars = [_][]const u8{ "permission_mode", "output_style", "tool_output_display", "reasoning_effort", "default_model", "default_backend", "system_prompt", "max_tokens", "memory_budget_tokens", "subagent_concurrency", "agent_loop_limit", "context_window", "max_snapshots", "auto_fix", "auto_deep_compact", "related_memory_retrieval", "checkpointing_enabled", "mcp_autostart", "mcp_trust_readonly_hint" };
    for (scalars) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

fn isManagedApiSubkey(name: []const u8) bool {
    const known = [_][]const u8{ "openai", "openai_base_url", "anthropic", "anthropic_base_url", "brave", "ollama_host" };
    for (known) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

/// 损坏的配置文件（2026-12-14，TODO P60 B6）。此前读不出来 / 解析不了的
/// settings 文件被**静默整份忽略**——里面配的拒绝规则、询问规则、钩子全部不
/// 生效，而且没有任何提示：手改配置少个逗ma，下次启动以为规则还在。
pub const BrokenKind = enum { unreadable, too_large, invalid_json };

pub const BrokenFile = struct {
    kind: BrokenKind,
    /// 模块级缓冲里的拷贝；下一次 loadSettings 之前有效。
    path: []const u8,
};

var broken_bufs: [3][std.fs.max_path_bytes]u8 = undefined;
var broken_files: [3]BrokenFile = undefined;
var broken_n: usize = 0;

fn noteBroken(kind: BrokenKind, path: []const u8) void {
    if (broken_n == broken_files.len) return;
    if (path.len > broken_bufs[broken_n].len) return;
    @memcpy(broken_bufs[broken_n][0..path.len], path);
    broken_files[broken_n] = .{ .kind = kind, .path = broken_bufs[broken_n][0..path.len] };
    broken_n += 1;
}

/// 最近一次 loadSettings 遇到的损坏文件（没有就是空切片）。
pub fn brokenSettingsFiles() []const BrokenFile {
    return broken_files[0..broken_n];
}

pub fn brokenKindLabel(kind: BrokenKind) []const u8 {
    return switch (kind) {
        .unreadable => "读不出来",
        .too_large => "超过 1 MiB 上限",
        .invalid_json => "不是合法的 JSON",
    };
}

/// 把损坏的配置文件挪成 `<原文件名>.broken`（已有同名备份则覆盖），返回挪了
/// 几份。挪走之后：这份坏配置不会再被任何一次加载读到，用户照原样重建即可，
/// 原文留在 .broken 里等着对照。挪不动的（目录只读）留在原地，下次启动还会报。
/// 刚被改动过（这段时间之内）的坏文件不挪：可能正被外部工具写到一半——ziv
/// 自己的写是原子的，`shell 重定向 > file`、`jq > file` 这类不是（审查发现：
/// 定时的 `ziv -p` 恰好在截断窗口里读到半截文件，把它挪走，写入方继续往
/// 已改名的 inode 里写，settings.json 从此消失）。单测把它调成 0。
pub var quarantine_fresh_ms: i64 = 2000;

fn fileAgeMs(io: std.Io, path: []const u8) ?i64 {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    const mtime_ms: i64 = @intCast(@divTrunc(st.mtime.nanoseconds, 1_000_000));
    return time_mod.nowMillis() - mtime_ms;
}

pub fn quarantineBrokenSettings(allocator: std.mem.Allocator, io: std.Io) usize {
    var moved: usize = 0;
    for (brokenSettingsFiles()) |bf| {
        // 读不出来的不挪：内容可能完好，只是此刻读不到（权限、网络家目录、
        // 瞬时 I/O）——挪走一份好配置比留着更糟。它还在原地，下次启动照样报。
        if (bf.kind == .unreadable) {
            logger.warning("settings: {s} cannot be read right now ({s}) — left in place; nothing from it is in effect", .{ bf.path, brokenKindLabel(bf.kind) });
            continue;
        }
        if (fileAgeMs(io, bf.path)) |age| {
            if (age < quarantine_fresh_ms) {
                logger.warning("settings: {s} is broken ({s}) but was modified {d}ms ago — left in place (it may still be being written); nothing from it is in effect", .{ bf.path, brokenKindLabel(bf.kind), age });
                continue;
            }
        }
        const backup = backupName(allocator, io, bf.path) orelse continue;
        defer allocator.free(backup);
        std.Io.Dir.cwd().rename(bf.path, std.Io.Dir.cwd(), backup, io) catch {
            logger.warning("settings: {s} is broken ({s}) and could not be moved to {s}", .{ bf.path, brokenKindLabel(bf.kind), backup });
            continue;
        };
        moved += 1;
        logger.warning("settings: {s} is broken ({s}) — moved to {s}; nothing from it is in effect", .{ bf.path, brokenKindLabel(bf.kind), backup });
    }
    broken_n = 0;
    return moved;
}

/// `<文件名>.broken`；已经有了就带时间后缀（上一次事故的原文不该被这一次
/// 盖掉——审查发现）。
fn backupName(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    const plain = allocator.print("{s}.broken", .{path}) catch return null;
    if (std.Io.Dir.cwd().statFile(io, plain, .{})) |_| {
        allocator.free(plain);
        return allocator.print("{s}.broken-{d}", .{ path, time_mod.nowMillis() }) catch null;
    } else |_| {}
    return plain;
}

/// Load settings from all sources, merged in priority order.
pub fn loadSettings(allocator: std.mem.Allocator, io: std.Io) !Settings {
    var settings = Settings{};
    broken_n = 0;

    // Load from each source in order (later overrides earlier)
    loadFromUserSettings(&settings, allocator, io) catch {};
    loadFromProjectSettings(&settings, allocator, io) catch {};
    loadFromLocalSettings(&settings, allocator, io) catch {};

    // Environment variable fallback for API keys and base URLs
    if (settings.api_keys.openai == null) {
        if (env_mod.get("OPENAI_API_KEY")) |k| {
            settings.api_keys.openai = k;
            settings.env_sourced.openai = true;
        }
    }
    if (settings.api_keys.openai_base_url == null) {
        if (env_mod.get("OPENAI_BASE_URL")) |u| {
            settings.api_keys.openai_base_url = u;
            settings.env_sourced.openai_base_url = true;
        }
    }
    if (settings.api_keys.anthropic == null) {
        if (env_mod.get("ANTHROPIC_API_KEY")) |k| {
            settings.api_keys.anthropic = k;
            settings.env_sourced.anthropic = true;
        }
    }
    if (settings.api_keys.anthropic_base_url == null) {
        if (env_mod.get("ANTHROPIC_BASE_URL")) |u| {
            settings.api_keys.anthropic_base_url = u;
            settings.env_sourced.anthropic_base_url = true;
        }
    }
    if (settings.api_keys.brave_api_key == null) {
        if (env_mod.get("BRAVE_API_KEY")) |k| {
            settings.api_keys.brave_api_key = k;
            settings.env_sourced.brave = true;
        }
    }

    recordLayerHashes(allocator, io);
    return settings;
}

/// Content fingerprint of every settings file that exists (user + project +
/// local). The REPL compares this between prompts and hot-reloads external
/// edits — a settings.json change applies on the next prompt instead of
/// requiring a restart. Content-based (not mtime): `touch` stays a no-op.
pub fn settingsFingerprint(allocator: std.mem.Allocator, io: std.Io) u64 {
    var h: u64 = 0x9e3779b97f4a7c15;
    const user_dir = system_dirs.configDir(allocator) catch return h;
    defer allocator.free(user_dir);
    const user_path = std.fs.path.join(allocator, &.{ user_dir, "settings.json" }) catch return h;
    defer allocator.free(user_path);
    h = h *% 1000003 +% hashSettingsFile(user_path, allocator, io);
    var fp1: [std.fs.max_path_bytes]u8 = undefined;
    var fp2: [std.fs.max_path_bytes]u8 = undefined;
    h = h *% 1000003 +% hashSettingsFile(zivroot.sub(&fp1, "settings.json"), allocator, io);
    h = h *% 1000003 +% hashSettingsFile(zivroot.sub(&fp2, "settings.local.json"), allocator, io);
    return h;
}

/// 热重载基线（2026-12-29，P65 Phase A2）：上次加载 / 自己保存后 settings 文件的
/// 指纹。此前是 repl.zig 的 `pub var settings_fp_baseline`，5 个文件经 repl_mod
/// 读写——下层为了一个全局变量反向依赖最上层的 repl.zig。现在归 config 模块。
pub var hot_reload_baseline: u64 = 0;

/// 重新取指纹并刷新基线，返回新值。自己的保存之后必须调用——否则下一个提示符
/// 把自己的写入当成外部编辑，触发一次假重载（P59 曾实测 /style 落盘后把运行时
/// 模型回卷）。
pub fn refreshBaseline(allocator: std.mem.Allocator, io: std.Io) u64 {
    hot_reload_baseline = settingsFingerprint(allocator, io);
    return hot_reload_baseline;
}

fn hashSettingsFile(path: []const u8, allocator: std.mem.Allocator, io: std.Io) u64 {
    const contents = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, std.Io.Limit.limited(64 * 1024)) catch return 0;
    defer allocator.free(contents);
    return std.hash.Wyhash.hash(0, contents);
}

fn loadFromUserSettings(settings: *Settings, allocator: std.mem.Allocator, io: std.Io) !void {
    const dir = system_dirs.configDir(allocator) catch return;
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    loadJsonIntoSettings(settings, allocator, io, path, .user_settings) catch {};
}

fn loadFromProjectSettings(settings: *Settings, allocator: std.mem.Allocator, io: std.Io) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    loadJsonIntoSettings(settings, allocator, io, zivroot.sub(&pb, "settings.json"), .project_settings) catch {};
}

fn loadFromLocalSettings(settings: *Settings, allocator: std.mem.Allocator, io: std.Io) !void {
    var lb: [std.fs.max_path_bytes]u8 = undefined;
    loadJsonIntoSettings(settings, allocator, io, zivroot.sub(&lb, "settings.local.json"), .local_settings) catch {};
}

/// 把一层文件读进 settings。`layer` 是这一份文件所在的层：受管的标量键
/// 「后层覆盖前层」，并记下来源（Settings.origins）；规则表与钩子
/// **合并**（2026-12-15，此前是整表覆盖——项目层只要写了 deny_rules，用户层
/// 手写的拒绝规则就整体消失；要收紧请用 deny 规则，它在管线里优先于 allow）。
fn loadJsonIntoSettings(settings: *Settings, allocator: std.mem.Allocator, io: std.Io, path: []const u8, layer: SettingSource) !void {
    const contents = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, std.Io.Limit.limited(1024 * 1024)) catch |e| {
        // 文件不存在（含父目录不存在）是常态；其余的读失败要留痕。
        if (e != error.FileNotFound and e != error.NotDir and e != error.OutOfMemory) {
            noteBroken(if (e == error.StreamTooLong) .too_large else .unreadable, path);
        }
        return;
    };
    defer allocator.free(contents);

    const parsed = json_helpers.parse(allocator, contents) catch {
        noteBroken(.invalid_json, path);
        return;
    };
    defer parsed.deinit();
    const value = parsed.value;
    if (value != .object) {
        noteBroken(.invalid_json, path); // 合法 JSON 但不是对象（数组 / 字符串）：同样一份配置都没读进去
        return;
    }

    // NOTE: every string assigned below must be duped — slices into `parsed`
    // dangle after this function returns (the DOM is freed by defer above).
    if (json_helpers.getString(value, "default_model")) |model| {
        settings.noteOrigin(.default_model, layer);
        settings.default_model = try allocator.dupe(u8, model);
    }
    if (json_helpers.getInt(value, "max_snapshots")) |ms| {
        if (ms > 0 and ms <= 10000) {
            settings.noteOrigin(.max_snapshots, layer);
            settings.max_snapshots = @intCast(ms);
        }
    }
    if (json_helpers.getInt(value, "max_tokens")) |mt| {
        if (mt > 0 and mt <= 128000) {
            settings.noteOrigin(.max_tokens, layer);
            settings.max_tokens = @intCast(mt);
        }
    }
    if (json_helpers.getInt(value, "memory_budget_tokens")) |mb| {
        if (mb >= 200 and mb <= 8000) {
            settings.noteOrigin(.memory_budget_tokens, layer);
            settings.memory_budget_tokens = @intCast(mb);
        }
    }
    if (json_helpers.getBool(value, "auto_fix")) |af| {
        settings.noteOrigin(.auto_fix, layer);
        settings.auto_fix = af;
    }
    if (json_helpers.getBool(value, "auto_deep_compact")) |adc| {
        settings.noteOrigin(.auto_deep_compact, layer);
        settings.auto_deep_compact = adc;
    }
    if (json_helpers.getBool(value, "related_memory_retrieval")) |rmr| {
        settings.noteOrigin(.related_memory_retrieval, layer);
        settings.related_memory_retrieval = rmr;
    }
    if (json_helpers.getInt(value, "subagent_concurrency")) |sc| {
        if (sc >= 1 and sc <= 10) {
            settings.noteOrigin(.subagent_concurrency, layer);
            settings.subagent_concurrency = @intCast(sc);
        }
    }
    if (json_helpers.getBool(value, "mcp_autostart")) |ma| {
        settings.noteOrigin(.mcp_autostart, layer);
        settings.mcp_autostart = ma;
    }
    if (json_helpers.getBool(value, "mcp_trust_readonly_hint")) |t| {
        settings.noteOrigin(.mcp_trust_readonly_hint, layer);
        settings.mcp_trust_readonly_hint = t;
    }
    if (json_helpers.getString(value, "output_style")) |os| {
        if (@import("system_prompt.zig").styleValid(os)) {
            settings.noteOrigin(.output_style, layer);
            settings.output_style = try allocator.dupe(u8, os);
        }
    }
    if (json_helpers.getString(value, "tool_output_display")) |td| {
        // 三个合法字面量；非法值回落字段默认 key（与档位原子默认一致）。
        if (std.mem.eql(u8, td, "full") or std.mem.eql(u8, td, "brief") or std.mem.eql(u8, td, "key")) {
            settings.noteOrigin(.tool_output_display, layer);
            settings.tool_output_display = try allocator.dupe(u8, td);
        }
    }
    if (json_helpers.getString(value, "reasoning_effort")) |re| {
        if (effort_mod.settingValid(re)) {
            settings.noteOrigin(.reasoning_effort, layer);
            settings.reasoning_effort = try allocator.dupe(u8, re);
        }
    }
    if (json_helpers.getInt(value, "agent_loop_limit")) |al| {
        if (al >= 1 and al <= 200) {
            settings.noteOrigin(.agent_loop_limit, layer);
            settings.agent_loop_limit = @intCast(al);
        }
    }
    if (json_helpers.getInt(value, "context_window")) |cw| {
        if (cw >= 0 and cw <= 10_000_000) {
            settings.noteOrigin(.context_window, layer);
            settings.context_window = @intCast(cw);
        }
    }
    if (json_helpers.getBool(value, "checkpointing_enabled")) |ce| {
        settings.noteOrigin(.checkpointing_enabled, layer);
        settings.checkpointing_enabled = ce;
    }

    // Parse permission mode
    if (json_helpers.getString(value, "permission_mode")) |mode_str| {
        settings.noteOrigin(.permission_mode, layer);
        if (std.mem.eql(u8, mode_str, "default")) settings.permission_mode = .default else if (std.mem.eql(u8, mode_str, "accept_edits")) settings.permission_mode = .accept_edits else if (std.mem.eql(u8, mode_str, "plan")) settings.permission_mode = .plan else if (std.mem.eql(u8, mode_str, "bypass")) settings.permission_mode = .bypass else if (std.mem.eql(u8, mode_str, "dont_ask")) settings.permission_mode = .dont_ask else if (std.mem.eql(u8, mode_str, "auto")) settings.permission_mode = .auto;
    }

    if (json_helpers.getString(value, "default_backend")) |b| {
        if (std.mem.eql(u8, b, "openai") or std.mem.eql(u8, b, "claude") or std.mem.eql(u8, b, "ollama")) {
            settings.noteOrigin(.default_backend, layer);
            settings.default_backend = try allocator.dupe(u8, b);
        }
    }

    // Parse API keys
    if (json_helpers.getObject(value, "api_keys")) |keys| {
        if (json_helpers.getString(keys, "openai")) |k| {
            settings.noteOrigin(.openai, layer);
            settings.api_keys.openai = try allocator.dupe(u8, k);
        }
        if (json_helpers.getString(keys, "openai_base_url")) |u| {
            settings.noteOrigin(.openai_base_url, layer);
            settings.api_keys.openai_base_url = try allocator.dupe(u8, u);
        }
        if (json_helpers.getString(keys, "anthropic")) |k| {
            settings.noteOrigin(.anthropic, layer);
            settings.api_keys.anthropic = try allocator.dupe(u8, k);
        }
        if (json_helpers.getString(keys, "anthropic_base_url")) |u| {
            settings.noteOrigin(.anthropic_base_url, layer);
            settings.api_keys.anthropic_base_url = try allocator.dupe(u8, u);
        }
        if (json_helpers.getString(keys, "brave")) |k| {
            settings.noteOrigin(.brave, layer);
            settings.api_keys.brave_api_key = try allocator.dupe(u8, k);
        }
        // 2026-12-12（P49 C14）：这个键一直只写不读——saveSettings 写出它、
        // /config 菜单也能改，但在这里手改永远不生效（加载时根本不认）。
        // 空串不取：它要拼成 URL（"{host}/api/tags"）。
        if (json_helpers.getString(keys, "ollama_host")) |h| {
            if (h.len > 0) {
                settings.noteOrigin(.ollama_host, layer);
                settings.api_keys.ollama_host = try allocator.dupe(u8, h);
            }
        }
    }

    // Parse system prompt
    if (json_helpers.getString(value, "system_prompt")) |sp| {
        settings.noteOrigin(.system_prompt, layer);
        settings.system_prompt = try allocator.dupe(u8, sp);
    }

    // Parse permission rule lists ("Bash(git status)" or "FileRead" form)
    if (json_helpers.getArray(value, "allow_rules")) |arr| {
        const added = parseRuleArray(allocator, arr, .allow, layer) catch null;
        if (added) |ad| settings.allow_rules = mergeRuleArrays(allocator, settings.allow_rules, ad);
    }
    if (json_helpers.getArray(value, "deny_rules")) |arr| {
        const added = parseRuleArray(allocator, arr, .deny, layer) catch null;
        if (added) |ad| settings.deny_rules = mergeRuleArrays(allocator, settings.deny_rules, ad);
    }
    if (json_helpers.getArray(value, "ask_rules")) |arr| {
        const added = parseRuleArray(allocator, arr, .ask, layer) catch null;
        if (added) |ad| settings.ask_rules = mergeRuleArrays(allocator, settings.ask_rules, ad);
    }

    // M6 hooks: {"PreToolUse":[{"matcher":"Bash","command":"..."}], ...}
    applyHooksJson(settings, allocator, value, layer);
}

fn ruleOrigin(layer: SettingSource) registry_mod.RuleOrigin {
    return switch (layer) {
        .user_settings => .user_settings,
        .project_settings => .project_settings,
        .local_settings => .local_settings,
        else => .session,
    };
}

fn hookOrigin(layer: SettingSource) hooks_mod.HookOrigin {
    return switch (layer) {
        .user_settings => .user_settings,
        .project_settings => .project_settings,
        .local_settings => .local_settings,
        else => .session,
    };
}

/// 两张规则表合并（后层的接在前层后面；匹配与顺序无关——deny / ask / allow
/// 各自独立判定）。内存不够时保留原表。
fn mergeRuleArrays(allocator: std.mem.Allocator, existing: []const auth_mode.PermissionRule, added: []const auth_mode.PermissionRule) []const auth_mode.PermissionRule {
    if (added.len == 0) return existing;
    const out = allocator.alloc(auth_mode.PermissionRule, existing.len + added.len) catch return existing;
    @memcpy(out[0..existing.len], existing);
    @memcpy(out[existing.len..], added);
    if (existing.len > 0) allocator.free(@constCast(existing)); // 上一层刚解析出来的那张
    if (added.len > 0) allocator.free(@constCast(added));
    return out;
}

fn mergeHookArrays(allocator: std.mem.Allocator, existing: []const hooks_mod.HookEntry, added: []const hooks_mod.HookEntry) []const hooks_mod.HookEntry {
    if (added.len == 0) return existing;
    const out = allocator.alloc(hooks_mod.HookEntry, existing.len + added.len) catch return existing;
    @memcpy(out[0..existing.len], existing);
    @memcpy(out[existing.len..], added);
    if (existing.len > 0) allocator.free(@constCast(existing));
    if (added.len > 0) allocator.free(@constCast(added));
    return out;
}

/// Hooks 子树解析（独立成函数供往返测试直接喂 DOM）。
/// `layer`：这份钩子来自哪一层（default = 直接喂 DOM 的往返测试，当作用户层）。
fn applyHooksJson(settings: *Settings, allocator: std.mem.Allocator, value: std.json.Value, layer: SettingSource) void {
    const h = json_helpers.getObject(value, "hooks") orelse return;
    if (json_helpers.getArray(h, "PreToolUse")) |arr| {
        if (parseHookArray(allocator, arr, layer)) |ad| settings.hooks_pre = mergeHookArrays(allocator, settings.hooks_pre, ad) else |_| {}
    }
    if (json_helpers.getArray(h, "PostToolUse")) |arr| {
        if (parseHookArray(allocator, arr, layer)) |ad| settings.hooks_post = mergeHookArrays(allocator, settings.hooks_post, ad) else |_| {}
    }
    if (json_helpers.getArray(h, "Stop")) |arr| {
        if (parseHookArray(allocator, arr, layer)) |ad| settings.hooks_stop = mergeHookArrays(allocator, settings.hooks_stop, ad) else |_| {}
    }
    if (json_helpers.getArray(h, "PreCompact")) |arr| {
        if (parseHookArray(allocator, arr, layer)) |ad| settings.hooks_pre_compact = mergeHookArrays(allocator, settings.hooks_pre_compact, ad) else |_| {}
    }
    if (json_helpers.getArray(h, "SessionStart")) |arr| {
        if (parseHookArray(allocator, arr, layer)) |ad| settings.hooks_session_start = mergeHookArrays(allocator, settings.hooks_session_start, ad) else |_| {}
    }
}

/// Parse a hooks array of {matcher, command} objects (dupe'd onto the
/// settings allocator — session-lifetime; malformed entries are skipped,
/// not fatal: one bad hook must not take the rest of the settings down).
fn parseHookArray(allocator: std.mem.Allocator, arr: []std.json.Value, layer: SettingSource) ![]hooks_mod.HookEntry {
    var entries = std.ArrayList(hooks_mod.HookEntry).empty;
    errdefer entries.deinit(allocator);
    for (arr) |item| {
        if (item != .object) continue;
        const cmd = json_helpers.getString(item, "command") orelse continue;
        if (cmd.len == 0) continue;
        try entries.append(allocator, .{
            .matcher = if (json_helpers.getString(item, "matcher")) |m| try allocator.dupe(u8, m) else "",
            .command = try allocator.dupe(u8, cmd),
            .origin_layer = hookOrigin(layer),
        });
    }
    return entries.toOwnedSlice(allocator);
}

/// Serialize the hooks object back (comma-spliced like writeRuleArray).
fn writeHooks(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), settings: *const Settings) void {
    const pre = settings.hooks_pre;
    const post = settings.hooks_post;
    const stop = settings.hooks_stop;
    const pre_compact = settings.hooks_pre_compact;
    const session_start = settings.hooks_session_start;
    if (pre.len == 0 and post.len == 0 and stop.len == 0 and pre_compact.len == 0 and session_start.len == 0) return;
    const tail = std.mem.trim(u8, buf.items, " \t\n");
    if (std.mem.endsWith(u8, tail, "}") or std.mem.endsWith(u8, tail, "]")) {
        if (buf.items.len > 0) buf.items[buf.items.len - 1] = ',';
    }
    buf.appendSlice(allocator, "\n  \"hooks\": {") catch return;
    var first_event = true;
    if (pre.len > 0) {
        buf.appendSlice(allocator, "\n    \"PreToolUse\": [") catch return;
        writeHookEntries(allocator, buf, pre);
        buf.appendSlice(allocator, "]") catch return;
        first_event = false;
    }
    if (post.len > 0) {
        if (!first_event) buf.appendSlice(allocator, ",") catch return;
        buf.appendSlice(allocator, "\n    \"PostToolUse\": [") catch return;
        writeHookEntries(allocator, buf, post);
        buf.appendSlice(allocator, "]") catch return;
        first_event = false;
    }
    if (stop.len > 0) {
        if (!first_event) buf.appendSlice(allocator, ",") catch return;
        buf.appendSlice(allocator, "\n    \"Stop\": [") catch return;
        writeHookEntries(allocator, buf, stop);
        buf.appendSlice(allocator, "]") catch return;
        first_event = false;
    }
    if (pre_compact.len > 0) {
        if (!first_event) buf.appendSlice(allocator, ",") catch return;
        buf.appendSlice(allocator, "\n    \"PreCompact\": [") catch return;
        writeHookEntries(allocator, buf, pre_compact);
        buf.appendSlice(allocator, "]") catch return;
        first_event = false;
    }
    if (session_start.len > 0) {
        if (!first_event) buf.appendSlice(allocator, ",") catch return;
        buf.appendSlice(allocator, "\n    \"SessionStart\": [") catch return;
        writeHookEntries(allocator, buf, session_start);
        buf.appendSlice(allocator, "]") catch return;
    }
    buf.appendSlice(allocator, "\n  }\n") catch return;
}

fn writeHookEntries(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), entries: []const hooks_mod.HookEntry) void {
    for (entries, 0..) |e, i| {
        if (i > 0) buf.appendSlice(allocator, ",") catch return;
        buf.appendSlice(allocator, "\n      {\"matcher\": \"") catch return;
        for (e.matcher) |ch| escapeJsonChar(allocator, buf, ch);
        buf.appendSlice(allocator, "\", \"command\": \"") catch return;
        for (e.command) |ch| escapeJsonChar(allocator, buf, ch);
        buf.appendSlice(allocator, "\"}") catch return;
    }
    buf.appendSlice(allocator, "\n    ") catch return;
}

fn escapeJsonChar(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), ch: u8) void {
    switch (ch) {
        '"' => buf.appendSlice(allocator, "\\\"") catch {},
        '\\' => buf.appendSlice(allocator, "\\\\") catch {},
        '\n' => buf.appendSlice(allocator, "\\n") catch {},
        '\r' => buf.appendSlice(allocator, "\\r") catch {},
        '\t' => buf.appendSlice(allocator, "\\t") catch {},
        else => buf.append(allocator, ch) catch {},
    }
}

/// Parse a JSON array of rule strings into PermissionRules (dupe'd onto
/// the settings allocator — session-lifetime, like every other field).
fn parseRuleArray(
    allocator: std.mem.Allocator,
    arr: []std.json.Value,
    behavior: auth_mode.RuleBehavior,
    layer: SettingSource,
) ![]auth_mode.PermissionRule {
    var rules = std.ArrayList(auth_mode.PermissionRule).empty;
    errdefer rules.deinit(allocator);
    for (arr) |item| {
        if (item != .string) continue;
        const parsed = rule_parser.parse(item.string) orelse continue;
        try rules.append(allocator, .{
            .source = .user_settings,
            .origin_layer = ruleOrigin(layer),
            .behavior = behavior,
            .tool_name = try allocator.dupe(u8, parsed.tool_name),
            .content_pattern = if (parsed.pattern) |p| try allocator.dupe(u8, p) else null,
        });
    }
    return rules.toOwnedSlice(allocator);
}

/// Serialize a permission rule list back to "Tool(pattern)" JSON strings.
fn writeRuleArray(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, rules: []const auth_mode.PermissionRule) void {
    if (rules.len == 0) return;
    // Previous fields end with ",\n" already; the api_keys object closes
    // with a bare "}" and a previous rule array with a bare "]" — append
    // the missing comma so the file stays parseable.
    const tail = std.mem.trim(u8, buf.items, " \t\n");
    if (std.mem.endsWith(u8, tail, "}") or std.mem.endsWith(u8, tail, "]")) {
        // Splice the separator onto the previous line instead of emitting
        // an ugly standalone comma line.
        if (buf.items.len > 0) buf.items[buf.items.len - 1] = ',';
    }
    buf.appendSlice(allocator, "\n  \"") catch return;
    buf.appendSlice(allocator, name) catch return;
    buf.appendSlice(allocator, "\": [") catch return;
    for (rules, 0..) |rule, i| {
        if (i > 0) buf.appendSlice(allocator, ", ") catch return;
        buf.append(allocator, '"') catch return;
        appendEscaped(allocator, buf, rule.tool_name);
        if (rule.content_pattern) |ptn| {
            buf.append(allocator, '(') catch return;
            appendEscaped(allocator, buf, ptn);
            buf.append(allocator, ')') catch return;
        }
        buf.append(allocator, '"') catch return;
    }
    // No trailing comma: rule arrays are the last fields before the
    // closing brace.
    buf.appendSlice(allocator, "]\n") catch return;
}

/// Append `value` to `buf` with JSON string escaping.
fn appendEscaped(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), value: []const u8) void {
    for (value) |ch| {
        switch (ch) {
            '"' => buf.appendSlice(allocator, "\\\"") catch return,
            '\\' => buf.appendSlice(allocator, "\\\\") catch return,
            '\n' => buf.appendSlice(allocator, "\\n") catch return,
            '\r' => buf.appendSlice(allocator, "\\r") catch return,
            '\t' => buf.appendSlice(allocator, "\\t") catch return,
            else => buf.append(allocator, ch) catch return,
        }
    }
}

/// Save settings to user config file (~/.config/ziv/settings.json).
fn writeJsonTopField(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: []const u8) void {
    writeJsonField(allocator, buf, "  ", name, value);
}

fn writeJsonNestedField(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: []const u8) void {
    writeJsonField(allocator, buf, "    ", name, value);
    // Last field of the object: writeJsonField ends with ",\n" — swap the
    // comma for a space so the closing brace has no trailing comma.
    if (buf.items.len >= 2 and buf.items[buf.items.len - 2] == ',') {
        buf.items[buf.items.len - 2] = ' ';
    }
}

fn writeJsonField(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), indent: []const u8, name: []const u8, value: []const u8) void {
    buf.appendSlice(allocator, indent) catch return;
    buf.appendSlice(allocator, "\"") catch return;
    buf.appendSlice(allocator, name) catch return;
    buf.appendSlice(allocator, "\": \"") catch return;
    for (value) |ch| {
        switch (ch) {
            '"' => buf.appendSlice(allocator, "\\\"") catch return,
            '\\' => buf.appendSlice(allocator, "\\\\") catch return,
            '\n' => buf.appendSlice(allocator, "\\n") catch return,
            '\r' => buf.appendSlice(allocator, "\\r") catch return,
            '\t' => buf.appendSlice(allocator, "\\t") catch return,
            else => buf.append(allocator, ch) catch return,
        }
    }
    buf.appendSlice(allocator, "\",\n") catch return;
}

fn writeJsonStringField(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), name: []const u8, value: []const u8) void {
    buf.appendSlice(allocator, "    \"") catch return;
    buf.appendSlice(allocator, name) catch return;
    buf.appendSlice(allocator, "\": \"") catch return;
    for (value) |ch| {
        switch (ch) {
            '"' => buf.appendSlice(allocator, "\\\"") catch return,
            '\\' => buf.appendSlice(allocator, "\\\\") catch return,
            '\n' => buf.appendSlice(allocator, "\\n") catch return,
            '\r' => buf.appendSlice(allocator, "\\r") catch return,
            '\t' => buf.appendSlice(allocator, "\\t") catch return,
            else => buf.append(allocator, ch) catch return,
        }
    }
    buf.appendSlice(allocator, "\",\n") catch return;
}

/// 保存到用户层 `~/.config/ziv/settings.json`。
///
/// 2026-12-15 起三条纪律（此前是把三层合并后的整份设置从结构体重建一遍）：
///   1. **被项目 / 本地层给出的键不写**（Settings.origins）：它们归那一层管，
///      运行时的改动由 syncOverriddenLayersAt 写回那一层。此前在带
///      `.ziv/settings.json` 的仓库里按一次 Ctrl+O，项目层的 hooks / 规则 /
///      permission_mode / system_prompt 就被永久写进全局配置、带到所有项目；
///   2. **规则表与钩子只写用户层来源的条目**（三层现在是合并的）；
///   3. **文件里不认识的键原样保留**（读—改—写：顶层与 api_keys 里的未知键、
///      未知子键）——此前任何一次保存都会把它们冲掉。
/// 受管键的写法不变（逐键手写格式，测试与 pty 都在断言这个文本）。
pub fn saveSettings(settings: *const Settings, allocator: std.mem.Allocator, io: std.Io) !void {
    const dir = system_dirs.configDir(allocator) catch |err| return err;
    defer allocator.free(dir);

    // Ensure directory exists
    system_dirs.ensureDir(dir, io) catch |err| return err;

    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    try saveSettingsAt(settings, allocator, io, path);
    // 用户层写完之后：被项目 / 本地层覆盖的键同步写回那一层（否则下次热重载
    // 又被盖回去——见 syncOverriddenLayersAt）。
    var paths_buf: [2][std.fs.max_path_bytes]u8 = undefined;
    syncOverriddenLayersAt(settings, allocator, io, zivroot.sub(&paths_buf[0], "settings.json"), zivroot.sub(&paths_buf[1], "settings.local.json"));
}

/// 只写用户层那一份文件（`saveSettings` 去掉「写回所属层」的部分；单测用临时
/// 路径直接调）。
pub fn saveSettingsAt(settings: *const Settings, allocator: std.mem.Allocator, io: std.Io, path: []const u8) !void {

    // 现有文件（读—改—写的「读」）：只为了保住不认识的键；读不出来 / 不是
    // 对象就当空文件（坏文件在启动时已被隔离成 .broken）。
    var existing: ?std.json.Value = null;
    var existing_parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (existing_parsed) |*pp| pp.deinit();
    if (std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, .limited(1024 * 1024))) |text| {
        defer allocator.free(text);
        if (std.json.parseFromSlice(std.json.Value, allocator, text, .{})) |parsed| {
            if (parsed.value == .object) {
                existing_parsed = parsed;
                existing = parsed.value; // 字符串切片指向 parsed 的 arena：写完才 deinit
            } else {
                parsed.deinit();
            }
        } else |_| {}
    } else |_| {}

    // Build JSON
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    const u = struct {
        fn f(st: *const Settings, key: Settings.ManagedKey) bool {
            return st.ownedByUserLayer(key);
        }
    }.f;

    buf.appendSlice(allocator, "{\n") catch return;

    // default_model (escaped — a quote/backslash here corrupts the file)
    if (u(settings, .default_model)) writeJsonTopField(allocator, &buf, "default_model", settings.default_model);
    if (u(settings, .max_tokens)) buf.print(allocator, "  \"max_tokens\": {d},\n", .{settings.max_tokens}) catch {};
    if (u(settings, .memory_budget_tokens)) buf.print(allocator, "  \"memory_budget_tokens\": {d},\n", .{settings.memory_budget_tokens}) catch {};
    if (u(settings, .subagent_concurrency)) buf.print(allocator, "  \"subagent_concurrency\": {d},\n", .{settings.subagent_concurrency}) catch {};
    if (u(settings, .auto_fix)) buf.print(allocator, "  \"auto_fix\": {},\n", .{settings.auto_fix}) catch {};
    if (u(settings, .auto_deep_compact)) buf.print(allocator, "  \"auto_deep_compact\": {},\n", .{settings.auto_deep_compact}) catch {};
    if (u(settings, .related_memory_retrieval)) buf.print(allocator, "  \"related_memory_retrieval\": {},\n", .{settings.related_memory_retrieval}) catch {};
    if (u(settings, .agent_loop_limit)) buf.print(allocator, "  \"agent_loop_limit\": {d},\n", .{settings.agent_loop_limit}) catch {};
    if (u(settings, .context_window)) buf.print(allocator, "  \"context_window\": {d},\n", .{settings.context_window}) catch {};
    if (u(settings, .max_snapshots)) buf.print(allocator, "  \"max_snapshots\": {d},\n", .{settings.max_snapshots}) catch {};
    if (u(settings, .checkpointing_enabled)) buf.print(allocator, "  \"checkpointing_enabled\": {},\n", .{settings.checkpointing_enabled}) catch {};
    if (u(settings, .mcp_autostart)) buf.print(allocator, "  \"mcp_autostart\": {},\n", .{settings.mcp_autostart}) catch {};
    if (u(settings, .mcp_trust_readonly_hint)) buf.print(allocator, "  \"mcp_trust_readonly_hint\": {},\n", .{settings.mcp_trust_readonly_hint}) catch {};
    if (u(settings, .output_style)) buf.print(allocator, "  \"output_style\": \"{s}\",\n", .{settings.output_style}) catch {};
    if (u(settings, .tool_output_display)) buf.print(allocator, "  \"tool_output_display\": \"{s}\",\n", .{settings.tool_output_display}) catch {};
    // reasoning_effort（受控词表，无需转义）
    if (u(settings, .reasoning_effort)) buf.print(allocator, "  \"reasoning_effort\": \"{s}\",\n", .{settings.reasoning_effort}) catch {};
    // permission_mode
    if (u(settings, .permission_mode)) {
        const mode_str = @tagName(settings.permission_mode);
        buf.print(allocator, "  \"permission_mode\": \"{s}\",\n", .{mode_str}) catch {};
    }
    if (settings.default_backend) |b| {
        if (u(settings, .default_backend)) writeJsonTopField(allocator, &buf, "default_backend", b);
    }

    // system_prompt
    if (settings.system_prompt) |sp| {
        if (u(settings, .system_prompt)) {
            buf.appendSlice(allocator, "  \"system_prompt\": \"") catch {};
            // Simple escaping for JSON string
            for (sp) |ch| {
                switch (ch) {
                    '"' => buf.appendSlice(allocator, "\\\"") catch {},
                    '\\' => buf.appendSlice(allocator, "\\\\") catch {},
                    '\n' => buf.appendSlice(allocator, "\\n") catch {},
                    '\r' => buf.appendSlice(allocator, "\\r") catch {},
                    '\t' => buf.appendSlice(allocator, "\\t") catch {},
                    else => buf.append(allocator, ch) catch {},
                }
            }
            buf.appendSlice(allocator, "\",\n") catch {};
        }
    }

    // api_keys (escaped: a quote/backslash in a key would corrupt the file
    // and the next load would silently drop EVERYTHING)
    buf.appendSlice(allocator, "  \"api_keys\": {\n") catch {};
    // Env-sourced keys/URLs are transient and may be secrets — never
    // persist them to disk on autoSave.
    if (settings.api_keys.openai != null and !settings.env_sourced.openai and u(settings, .openai)) {
        writeJsonStringField(allocator, &buf, "openai", settings.api_keys.openai.?);
    }
    if (settings.api_keys.openai_base_url != null and !settings.env_sourced.openai_base_url and u(settings, .openai_base_url)) {
        writeJsonStringField(allocator, &buf, "openai_base_url", settings.api_keys.openai_base_url.?);
    }
    if (settings.api_keys.anthropic != null and !settings.env_sourced.anthropic and u(settings, .anthropic)) {
        writeJsonStringField(allocator, &buf, "anthropic", settings.api_keys.anthropic.?);
    }
    if (settings.api_keys.anthropic_base_url != null and !settings.env_sourced.anthropic_base_url and u(settings, .anthropic_base_url)) {
        writeJsonStringField(allocator, &buf, "anthropic_base_url", settings.api_keys.anthropic_base_url.?);
    }
    if (settings.api_keys.brave_api_key != null and !settings.env_sourced.brave and u(settings, .brave)) {
        writeJsonStringField(allocator, &buf, "brave", settings.api_keys.brave_api_key.?);
    }
    if (u(settings, .ollama_host)) writeJsonStringField(allocator, &buf, "ollama_host", settings.api_keys.ollama_host);
    // api_keys 里不认识的子键：原样保留。
    if (existing) |doc| {
        if (doc.object.get("api_keys")) |ak| {
            if (ak == .object) {
                writeUnknownEntries(allocator, &buf, "    ", ak.object, isManagedApiSubkey);
            }
        }
    }
    endLastField(&buf);
    buf.appendSlice(allocator, "  }\n") catch {};

    // Permission rule lists (symmetric with the load side) —— 只写用户层来源的
    // 条目：三层的表现在是合并的，项目层的规则归项目文件。
    {
        var oa = false;
        var od = false;
        var ok = false;
        const ua = userOriginRules(allocator, settings.allow_rules, &oa);
        defer if (oa) allocator.free(@constCast(ua));
        const ud = userOriginRules(allocator, settings.deny_rules, &od);
        defer if (od) allocator.free(@constCast(ud));
        const uk = userOriginRules(allocator, settings.ask_rules, &ok);
        defer if (ok) allocator.free(@constCast(uk));
        writeRuleArray(allocator, &buf, "allow_rules", ua);
        writeRuleArray(allocator, &buf, "deny_rules", ud);
        writeRuleArray(allocator, &buf, "ask_rules", uk);
    }

    // M6 hooks（symmetric with the load side——漏写会让任何一次
    // autoSaveSettings 静默清掉用户钩子）——同样只写用户层来源的。
    {
        var hs = settings.*;
        var o1 = false;
        var o2 = false;
        var o3 = false;
        var o4 = false;
        var o5 = false;
        const pre = userOriginHooks(allocator, settings.hooks_pre, &o1);
        defer if (o1) allocator.free(@constCast(pre));
        const post = userOriginHooks(allocator, settings.hooks_post, &o2);
        defer if (o2) allocator.free(@constCast(post));
        const stop = userOriginHooks(allocator, settings.hooks_stop, &o3);
        defer if (o3) allocator.free(@constCast(stop));
        const pc = userOriginHooks(allocator, settings.hooks_pre_compact, &o4);
        defer if (o4) allocator.free(@constCast(pc));
        const ss = userOriginHooks(allocator, settings.hooks_session_start, &o5);
        defer if (o5) allocator.free(@constCast(ss));
        hs.hooks_pre = pre;
        hs.hooks_post = post;
        hs.hooks_stop = stop;
        hs.hooks_pre_compact = pc;
        hs.hooks_session_start = ss;
        writeHooks(allocator, &buf, &hs);
    }

    // 顶层不认识的键：原样保留（接在受管键之后）。
    if (existing) |doc| {
        writeUnknownEntries(allocator, &buf, "  ", doc.object, isManagedTopLevel);
    }

    // 未知键每个都以 ",\n" 结尾：收尾前把最后一个的逗号去掉。
    endLastField(&buf);
    buf.appendSlice(allocator, "}\n") catch {};

    // Write file（F2 原子落盘——见 writeFileAtomic 注释）
    writeFileAtomic(io, path, buf.items, allocator) catch |err| return err;
}

/// 最后一个字段后面的 ",\n" 换成 " \n"（对象的最后一个字段不能带逗号；
/// 用空格而不是删字符，列对齐不变——与 writeJsonNestedField 同一做法）。
fn endLastField(buf: *std.ArrayList(u8)) void {
    if (buf.items.len >= 2 and buf.items[buf.items.len - 2] == ',') {
        buf.items[buf.items.len - 2] = ' ';
    }
}

/// 把 `obj` 里 `managed(name)` 判为「不归我管」的键按 `"name": <值>,\n` 追加
/// （值的写法用 Stringify 的紧凑写法）。受管键一个都不动——它们由调用方写。
fn writeUnknownEntries(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), indent: []const u8, obj: std.json.ObjectMap, managed: *const fn ([]const u8) bool) void {
    var spliced = false;
    var it = obj.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (managed(key)) continue;
        if (!spliced) {
            // 接在前一个字段后面：前一字段以 } / ] 收尾的话要补逗号（字符串
            // 字段自带 ",\n"；对象刚开、还没写字段时以 { 收尾——都不用补）。
            spliced = true;
            const tail = std.mem.trim(u8, buf.items, " \t\n");
            if (std.mem.endsWith(u8, tail, "}") or std.mem.endsWith(u8, tail, "]")) {
                buf.items[buf.items.len - 1] = ',';
            }
        }
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        aw.writer.writeAll(indent) catch return;
        aw.writer.writeAll("\"") catch return;
        writeJsonEscapedTo(&aw.writer, key) catch return;
        aw.writer.writeAll("\": ") catch return;
        std.json.Stringify.value(e.value_ptr.*, .{}, &aw.writer) catch return;
        aw.writer.writeAll(",\n") catch return;
        buf.appendSlice(allocator, aw.written()) catch return;
    }
}

/// 规则表里归用户层的那些。全是用户层来源时**原样返回借用切片**（`owned` =
/// false，调用方不要释放）；否则浅拷贝一份（结构体数组新分配，字符串共用）。
fn userOriginRules(allocator: std.mem.Allocator, rules: []const auth_mode.PermissionRule, owned: *bool) []const auth_mode.PermissionRule {
    owned.* = false;
    var n: usize = 0;
    for (rules) |r| {
        if (r.origin_layer == .user_settings) n += 1;
    }
    if (n == rules.len) return rules;
    const out = allocator.alloc(auth_mode.PermissionRule, n) catch return &.{};
    owned.* = true;
    var k: usize = 0;
    for (rules) |r| {
        if (r.origin_layer == .user_settings) {
            out[k] = r;
            k += 1;
        }
    }
    return out;
}

/// 同 userOriginRules。
fn userOriginHooks(allocator: std.mem.Allocator, entries: []const hooks_mod.HookEntry, owned: *bool) []const hooks_mod.HookEntry {
    owned.* = false;
    var n: usize = 0;
    for (entries) |e| {
        if (e.origin_layer == .user_settings) n += 1;
    }
    if (n == entries.len) return entries;
    const out = allocator.alloc(hooks_mod.HookEntry, n) catch return &.{};
    owned.* = true;
    var k: usize = 0;
    for (entries) |e| {
        if (e.origin_layer == .user_settings) {
            out[k] = e;
            k += 1;
        }
    }
    return out;
}

// ─── 被高优先级层覆盖的键：写回那一层（2026-12-10，TODO P52 缺陷 3）──────────
//
// 三层加载是「后层整字段覆盖前层」：local > project > user。而运行时改设置
// （/mode、/style、/config、/model…）只写用户层——项目层 `.ziv/settings.json`
// 里只要写过 permission_mode，`/mode plan` 就在下一次热重载时被盖回去，
// 菜单却已经说了「已保存」。现在用户层写完后，把项目 / 本地层文件里**已经
// 存在**的受管键改成当前值：
//   · 只动那一层文件里已有的键——不往项目文件里加新键（更不会把用户层的
//     API Key 带进可能入库的 `.ziv/settings.json`）；
//   · 值没变的键不写（文件不会被无故重排）；JSON 坏 / 不是对象的文件不碰；
//   · 规则表（allow / deny / ask）与钩子不在此列——它们是整表语义，另有落点
//     约定（appendUserAllowRule 的注释）。
// 写回后三层口径一致，热重载得到的仍是刚保存的值。

fn jsonValueText(a: std.mem.Allocator, v: std.json.Value) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    std.json.Stringify.value(v, .{}, &aw.writer) catch return "";
    return aw.writer.buffered();
}

fn jsonStringText(a: std.mem.Allocator, s: []const u8) []const u8 {
    var aw: std.Io.Writer.Allocating = .init(a);
    const w = &aw.writer;
    w.writeAll("\"") catch {};
    writeJsonEscapedTo(w, s) catch {};
    w.writeAll("\"") catch {};
    return aw.writer.buffered();
}

/// `key` 在设置里当前值的 JSON 文本；null = 不受管（原样保留）。`api_keys`
/// 另走 syncedApiKeysText（只动那一层文件里已有的子键）。
fn syncedValueText(settings: *const Settings, a: std.mem.Allocator, key: []const u8) ?[]const u8 {
    const eq = std.mem.eql;
    if (eq(u8, key, "permission_mode")) return jsonStringText(a, @tagName(settings.permission_mode));
    if (eq(u8, key, "output_style")) return jsonStringText(a, settings.output_style);
    if (eq(u8, key, "tool_output_display")) return jsonStringText(a, settings.tool_output_display);
    if (eq(u8, key, "reasoning_effort")) return jsonStringText(a, settings.reasoning_effort);
    if (eq(u8, key, "default_model")) return jsonStringText(a, settings.default_model);
    if (eq(u8, key, "default_backend")) {
        const b = settings.default_backend orelse return null;
        return jsonStringText(a, b);
    }
    if (eq(u8, key, "system_prompt")) {
        const sp = settings.system_prompt orelse return null;
        return jsonStringText(a, sp);
    }
    if (eq(u8, key, "max_tokens")) return a.print("{d}", .{settings.max_tokens}) catch null;
    if (eq(u8, key, "memory_budget_tokens")) return a.print("{d}", .{settings.memory_budget_tokens}) catch null;
    if (eq(u8, key, "subagent_concurrency")) return a.print("{d}", .{settings.subagent_concurrency}) catch null;
    if (eq(u8, key, "agent_loop_limit")) return a.print("{d}", .{settings.agent_loop_limit}) catch null;
    if (eq(u8, key, "context_window")) return a.print("{d}", .{settings.context_window}) catch null;
    if (eq(u8, key, "max_snapshots")) return a.print("{d}", .{settings.max_snapshots}) catch null;
    if (eq(u8, key, "auto_fix")) return if (settings.auto_fix) "true" else "false";
    if (eq(u8, key, "auto_deep_compact")) return if (settings.auto_deep_compact) "true" else "false";
    if (eq(u8, key, "related_memory_retrieval")) return if (settings.related_memory_retrieval) "true" else "false";
    if (eq(u8, key, "checkpointing_enabled")) return if (settings.checkpointing_enabled) "true" else "false";
    if (eq(u8, key, "mcp_autostart")) return if (settings.mcp_autostart) "true" else "false";
    if (eq(u8, key, "mcp_trust_readonly_hint")) return if (settings.mcp_trust_readonly_hint) "true" else "false";
    return null;
}

/// 那一层文件里的 `api_keys` 对象：只把**它已有的**子键换成设置里的当前值
/// （环境变量来的密钥不落盘——与 saveSettings 同一条纪律），其余子键原样。
/// 返回 (文本, 是否有变化)；不是对象 → null。
fn syncedApiKeysText(settings: *const Settings, a: std.mem.Allocator, existing: std.json.Value) ?struct { text: []const u8, changed: bool } {
    if (existing != .object) return null;
    const eq = std.mem.eql;
    var changed = false;
    var entries: std.ArrayList([]const u8) = .empty;
    var it = existing.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        var want: ?[]const u8 = null;
        if (eq(u8, k, "openai") and !settings.env_sourced.openai) want = settings.api_keys.openai;
        if (eq(u8, k, "openai_base_url") and !settings.env_sourced.openai_base_url) want = settings.api_keys.openai_base_url;
        if (eq(u8, k, "anthropic") and !settings.env_sourced.anthropic) want = settings.api_keys.anthropic;
        if (eq(u8, k, "anthropic_base_url") and !settings.env_sourced.anthropic_base_url) want = settings.api_keys.anthropic_base_url;
        if (eq(u8, k, "brave") and !settings.env_sourced.brave) want = settings.api_keys.brave_api_key;
        if (eq(u8, k, "ollama_host")) want = settings.api_keys.ollama_host;
        const cur = jsonValueText(a, e.value_ptr.*);
        var value_text = cur;
        if (want) |wv| {
            value_text = jsonStringText(a, wv);
            if (!eq(u8, cur, value_text)) changed = true;
        }
        var aw: std.Io.Writer.Allocating = .init(a);
        aw.writer.writeAll("\"") catch {};
        writeJsonEscapedTo(&aw.writer, k) catch {};
        aw.writer.writeAll("\": ") catch {};
        aw.writer.writeAll(value_text) catch {};
        entries.append(a, aw.writer.buffered()) catch return null;
    }
    var out: std.Io.Writer.Allocating = .init(a);
    out.writer.writeAll("{") catch return null;
    for (entries.items, 0..) |en, i| {
        if (i > 0) out.writer.writeAll(", ") catch return null;
        out.writer.writeAll(en) catch return null;
    }
    out.writer.writeAll("}") catch return null;
    return .{ .text = out.writer.buffered(), .changed = changed };
}

/// 把一份层文件里受管的键改成设置里的当前值。返回是否写了文件。
fn syncLayerFile(settings: *const Settings, allocator: std.mem.Allocator, io: std.Io, path: []const u8) bool {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, a, .limited(256 * 1024)) catch return false;
    const parsed = std.json.parseFromSlice(std.json.Value, a, text, .{}) catch return false; // 坏文件不碰
    if (parsed.value != .object) return false;
    const obj = parsed.value.object;

    var entries: std.ArrayList([]const u8) = .empty;
    var changed = false;
    var it = obj.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        var value_text = jsonValueText(a, e.value_ptr.*);
        if (syncedValueText(settings, a, key)) |want| {
            if (!std.mem.eql(u8, value_text, want)) changed = true;
            value_text = want;
        } else if (std.mem.eql(u8, key, "api_keys")) {
            if (syncedApiKeysText(settings, a, e.value_ptr.*)) |r| {
                if (r.changed) changed = true;
                value_text = r.text;
            }
        }
        var aw: std.Io.Writer.Allocating = .init(a);
        aw.writer.writeAll("\"") catch return false;
        writeJsonEscapedTo(&aw.writer, key) catch return false;
        aw.writer.writeAll("\": ") catch return false;
        aw.writer.writeAll(value_text) catch return false;
        entries.append(a, aw.writer.buffered()) catch return false;
    }
    if (!changed) return false;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll("{\n") catch return false;
    for (entries.items, 0..) |en, i| {
        if (i > 0) w.writeAll(",\n") catch return false;
        w.writeAll("  ") catch return false;
        w.writeAll(en) catch return false;
    }
    w.writeAll("\n}\n") catch return false;
    writeFileAtomic(io, path, w.buffered(), allocator) catch return false;
    return true;
}

/// 项目 / 本地层文件在**最近一次加载或本模块写回之后**的内容指纹（[0]=项目
/// [1]=本地；文件不存在 = 0）。写回前先比对：对不上 = 这期间被外部改过
/// （用户正在手改 `.ziv/settings.json`）——运行时里的值是旧的，写回去会把
/// 手改的内容冲掉（比如刚把权限收紧成 plan，回 ziv 按一下 Ctrl+O 就被旧值
/// 盖回 bypass）。这一层这一回不碰，留给提示符循环顶的热重载去合并。
var layer_hash: [2]u64 = .{ 0, 0 };

fn layerPaths(project_buf: []u8, local_buf: []u8) [2][]const u8 {
    return .{ zivroot.sub(project_buf, "settings.json"), zivroot.sub(local_buf, "settings.local.json") };
}

/// loadSettings 的收尾：记下当前两层文件的内容指纹。热重载也走
/// loadSettings，所以重载后指纹跟着新。
fn recordLayerHashes(allocator: std.mem.Allocator, io: std.Io) void {
    var bufs: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = layerPaths(&bufs[0], &bufs[1]);
    recordLayerHashesAt(allocator, io, paths[0], paths[1]);
}

pub fn recordLayerHashesAt(allocator: std.mem.Allocator, io: std.Io, project_path: []const u8, local_path: []const u8) void {
    layer_hash[0] = hashSettingsFile(project_path, allocator, io);
    layer_hash[1] = hashSettingsFile(local_path, allocator, io);
}

/// saveSettings 的收尾（带显式路径的版本供单测用临时文件）：先项目层、后
/// 本地层——两层都定义了同一个键时本地层优先，最终以它为准。带「外部改过
/// 就不碰」的指纹守卫（见 layer_hash）；自己写回后更新指纹。
pub fn syncOverriddenLayersAt(settings: *const Settings, allocator: std.mem.Allocator, io: std.Io, project_path: []const u8, local_path: []const u8) void {
    for ([2][]const u8{ project_path, local_path }, 0..) |path, i| {
        if (hashSettingsFile(path, allocator, io) != layer_hash[i]) continue; // 外部改过：不碰
        if (syncLayerFile(settings, allocator, io, path)) layer_hash[i] = hashSettingsFile(path, allocator, io);
    }
}

test "overridden keys are written back to the layer that defines them" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const dir = ".zig-cache/t-p52-layers";
    std.Io.Dir.cwd().createDirPath(io, dir) catch return error.TestSetup;
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const project = dir ++ "/settings.json";
    const local = dir ++ "/settings.local.json";
    const bad = dir ++ "/broken.json";

    const project_src = "{\n  \"permission_mode\": \"bypass\",\n  \"max_tokens\": 4096,\n  \"api_keys\": {\n    \"openai\": \"old-key\",\n    \"note\": \"keep\"\n  },\n  \"custom_thing\": [1, 2],\n  \"mystery\": {\"a\": true}\n}\n";
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = project, .data = project_src });
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = local, .data = "{\"output_style\": \"default\", \"permission_mode\": \"bypass\"}\n" });
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = bad, .data = "{not json" });

    // 全是字面量：Settings{} 的默认值与这里赋的值都不归测试释放（释放只读
    // 段里的字面量 = P47 那类崩溃）。
    var settings = Settings{};
    settings.permission_mode = .plan;
    settings.max_tokens = 8192;
    settings.output_style = "concise";
    settings.api_keys.openai = "new-key";
    recordLayerHashesAt(alloc, io, project, local); // 等价于「刚加载完」
    syncOverriddenLayersAt(&settings, alloc, io, project, local);
    _ = syncLayerFile(&settings, alloc, io, bad);

    const pt = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, project, alloc, .limited(64 * 1024));
    defer alloc.free(pt);
    // 受管的键改了；外来键、外来子键原样；没有新增任何键。
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"permission_mode\": \"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"max_tokens\": 8192") != null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"openai\": \"new-key\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"note\": \"keep\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"custom_thing\": [1,2]") != null); // 值被原样回写（Stringify 的紧凑写法）
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"mystery\": {\"a\":true}") != null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "auto_fix") == null);
    try std.testing.expect(std.mem.indexOf(u8, pt, "\"anthropic\"") == null);
    // 该层没写的键不动：项目层没有 output_style → 不补。
    try std.testing.expect(std.mem.indexOf(u8, pt, "output_style") == null);
    const lt = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, local, alloc, .limited(64 * 1024));
    defer alloc.free(lt);
    try std.testing.expect(std.mem.indexOf(u8, lt, "\"output_style\": \"concise\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, lt, "\"permission_mode\": \"plan\"") != null);
    const bt = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, bad, alloc, .limited(64 * 1024));
    defer alloc.free(bt);
    try std.testing.expectEqualStrings("{not json", bt); // 坏文件不碰

    // 幂等：值都一致了再同步一次，文件逐字节不变（不无故重排）。
    syncOverriddenLayersAt(&settings, alloc, io, project, local);
    const pt2 = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, project, alloc, .limited(64 * 1024));
    defer alloc.free(pt2);
    try std.testing.expectEqualStrings(pt, pt2);

    // 指纹守卫：加载之后文件被外部改过（用户正在手改）——运行时里的值是旧的，
    // 这一层这一回不碰，手改的内容留给热重载。
    recordLayerHashesAt(alloc, io, project, local);
    const hand_edit = "{\n  \"permission_mode\": \"plan\",\n  \"hand-edited\": true\n}\n";
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = project, .data = hand_edit });
    var stale = Settings{}; // 运行时还是旧值（权限没收紧）
    stale.permission_mode = .bypass;
    syncOverriddenLayersAt(&stale, alloc, io, project, local);
    const kept = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, project, alloc, .limited(64 * 1024));
    defer alloc.free(kept);
    try std.testing.expectEqualStrings(hand_edit, kept);
    // 「重新加载」之后指纹跟上，写回恢复工作。
    recordLayerHashesAt(alloc, io, project, local);
    syncOverriddenLayersAt(&settings, alloc, io, project, local);
    const resumed = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, project, alloc, .limited(64 * 1024));
    defer alloc.free(resumed);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "\"permission_mode\": \"plan\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, resumed, "\"hand-edited\": true") != null);
}

/// settings.json 原子落盘(F2,2026-11-20)。实现 2026-11-22 提公用到
/// util/fs_ops.writeFileAtomic(记忆转录落盘同款防半截需求)——tmp+rename
/// 与 0600 的细节见彼处注释。
const writeFileAtomic = fs_ops.writeFileAtomic;

/// T2.2 学到的 allow 规则上限（2026-11-19）：防「a」无界膨胀。
pub const LEARNED_RULES_CAP: usize = 200;

/// T2.2 always-allow 学习落盘（2026-11-19；同日审查修正落点）：把 ask
/// 门「a」批准合成的规则**合并追加**进 user 层 settings.json 的
/// allow_rules（读旧 → 去重合并 → 整体写回，其他键原样保留）。
/// 落点必须是 user 层：ziv 三层加载是「后层整字段覆盖前层」——若写
/// local 层，local 的 allow_rules 会在下次加载时把 user 层手写规则整
/// 体顶掉（写入方×加载方口径必须一致）。三个刻意行为：
///   · 旧文件存在但 JSON 坏 → error.UnparseableLocalSettings，不覆盖
///     （防吞用户手改）；调用方降级为一次性放行并提示。
///   · 已有同串规则 → 幂等（不重复追加）。
///   · 与 saveSettings 的整文件写回兼容：运行时已把规则 append 进
///     switcher.settings，任何 autoSave 写出的 allow_rules 同样含它。
pub fn appendUserAllowRule(
    allocator: std.mem.Allocator,
    io: std.Io,
    tool_name: []const u8,
    pattern: ?[]const u8,
) !void {
    const dir = system_dirs.configDir(allocator) catch return error.NoConfigDir;
    defer allocator.free(dir);
    const path = try std.fs.path.join(allocator, &.{ dir, "settings.json" });
    defer allocator.free(path);
    return appendAllowRuleAtPath(allocator, io, path, tool_name, pattern);
}

/// 带显式路径的核心版（单测用临时路径，不碰真实配置）。
pub fn appendAllowRuleAtPath(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    tool_name: []const u8,
    pattern: ?[]const u8,
) !void {
    // 复审 🟡5（2026-11-19）：只有「不存在」才按新文件建；其余读错
    // （权限拒绝/≥256 KiB 的 StreamTooLong 等）一律上抛拒写。曾是一律
    // catch ""——超限的旧文件会被当成空文件，用仅含一条新规则的整写
    // 覆盖，其余键全丢。
    const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, allocator, .limited(256 * 1024)) catch |read_err| blk: {
        if (read_err == error.FileNotFound) break :blk "";
        return read_err;
    };
    defer if (text.len > 0) allocator.free(text);

    var parsed: ?std.json.Parsed(std.json.Value) = null;
    defer if (parsed) |*p| p.deinit();
    if (text.len > 0) {
        parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch
            return error.UnparseableLocalSettings;
        if (parsed.?.value != .object) return error.UnparseableLocalSettings;
    }

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();
    const w = &aw.writer;

    // allow_rules 永远排首键（简化逗号管理）；其他键用 Stringify 原样回写。
    try w.writeAll("{\n  \"allow_rules\": [");
    var count: usize = 0;
    var already_present = false;
    if (parsed != null) {
        if (parsed.?.value.object.get("allow_rules")) |arr| {
            if (arr == .array) {
                for (arr.array.items) |item| {
                    if (item != .string) continue;
                    if (count >= LEARNED_RULES_CAP) break;
                    if (count > 0) try w.writeAll(", ");
                    try w.writeAll("\"");
                    try writeJsonEscapedTo(w, item.string);
                    try w.writeAll("\"");
                    count += 1;
                    // 幂等：与待写规则同串则已存在（下方跳过追加）。
                    if (ruleStringEquals(item.string, tool_name, pattern)) already_present = true;
                }
            }
        }
    }
    if (!already_present) {
        if (count >= LEARNED_RULES_CAP) return error.LearnedRulesCapReached;
        if (count > 0) try w.writeAll(", ");
        try w.writeAll("\"");
        try w.writeAll(tool_name);
        if (pattern) |ptn| {
            try w.writeAll("(");
            try writeJsonEscapedTo(w, ptn);
            try w.writeAll(")");
        }
        try w.writeAll("\"");
        count += 1;
    }
    try w.writeAll("]");

    // 其他键原样回写（含嵌套值——Stringify 处理任意 Value）。
    if (parsed != null) {
        var it = parsed.?.value.object.iterator();
        while (it.next()) |e| {
            if (std.mem.eql(u8, e.key_ptr.*, "allow_rules")) continue;
            try w.writeAll(",\n  \"");
            try writeJsonEscapedTo(w, e.key_ptr.*);
            try w.writeAll("\": ");
            try std.json.Stringify.value(e.value_ptr.*, .{}, w);
        }
    }
    try w.writeAll("\n}\n");

    // .ziv 目录可能不存在（zivroot 回落 cwd 且无 .ziv）——补建父目录。
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
    try writeFileAtomic(io, path, aw.writer.buffered(), allocator);
}

/// 「Tool(pattern)」规则串与 (tool, pattern) 分量的等值比较（幂等去重用）。
fn ruleStringEquals(rule_text: []const u8, tool_name: []const u8, pattern: ?[]const u8) bool {
    var buf: [512]u8 = undefined;
    const rebuilt = if (pattern) |ptn|
        std.mem.print(&buf, "{s}({s})", .{ tool_name, ptn }) catch return false
    else
        std.mem.print(&buf, "{s}", .{tool_name}) catch return false;
    return std.mem.eql(u8, rule_text, rebuilt);
}

/// Writer 版 JSON 转义（语义同 appendEscaped，写往 Io.Writer 而非 ArrayList）。
fn writeJsonEscapedTo(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |ch| {
        switch (ch) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            '\t' => try w.writeAll("\\t"),
            // 控制字符必须 \u00XX（复审 🟡6）：裸字节会把 user
            // settings.json 写成非法 JSON，下次 loadJsonIntoSettings
            // 整文件静默丢弃（catch {}）——一次坏写丢全部配置。
            else => {
                if (ch < 0x20) {
                    try w.print("\\u{x:0>4}", .{ch});
                } else {
                    try w.writeByte(ch);
                }
            },
        }
    }
}

test "api_keys.ollama_host is read back on load; an empty value keeps the default (2026-12-12)" {
    // 此前这个键只写不读：saveSettings 写出它，手改却永远不生效。
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var pbuf: [512]u8 = undefined;
    const path = try std.mem.print(&pbuf, "{s}/ziv_cfg_ollama_{d}.json", .{ @import("util/time.zig").tmpRoot(), @import("util/time.zig").nowMillis() });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"api_keys\":{\"ollama_host\":\"http://nas.local:11434\"}}" });
    var settings = Settings{};
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqualStrings("http://nas.local:11434", settings.api_keys.ollama_host);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"api_keys\":{\"ollama_host\":\"\"}}" });
    var empty = Settings{};
    try loadJsonIntoSettings(&empty, a, io, path, .user_settings);
    try std.testing.expectEqualStrings("http://localhost:11434", empty.api_keys.ollama_host);
}

test "a broken settings file is reported and moved to .broken; a missing one is not broken (2026-12-14)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var pbuf: [512]u8 = undefined;
    const stamp = @import("util/time.zig").nowMillis();
    const path = try std.mem.print(&pbuf, "{s}/ziv_cfg_broken_{d}.json", .{ @import("util/time.zig").tmpRoot(), stamp });
    const backup = try a.print("{s}.broken", .{path});
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.cwd().deleteFile(io, backup) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var settings = Settings{};
    // 测试里文件都是刚写的：关掉"刚被改动过就不挪"的窗口（⑥ 里单独验证它）。
    const saved_fresh = quarantine_fresh_ms;
    quarantine_fresh_ms = 0;
    defer quarantine_fresh_ms = saved_fresh;
    // ① 不存在：常态，不算损坏。
    broken_n = 0;
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 0), brokenSettingsFiles().len);
    // ② 非法 JSON（少个逗号）。
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"permission_mode\": \"plan\" \"max_tokens\": 99}" });
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), brokenSettingsFiles().len);
    try std.testing.expect(brokenSettingsFiles()[0].kind == .invalid_json);
    try std.testing.expectEqualStrings(path, brokenSettingsFiles()[0].path);
    // 挪成 .broken：原文件不在、备份在、清单清空；再挪一次是 0。
    try std.testing.expectEqual(@as(usize, 1), quarantineBrokenSettings(a, io));
    try std.testing.expectEqual(@as(usize, 0), brokenSettingsFiles().len);
    try std.testing.expect(!fileExists(io, path));
    try std.testing.expect(fileExists(io, backup));
    try std.testing.expectEqual(@as(usize, 0), quarantineBrokenSettings(a, io));
    // ③ 合法 JSON 但不是对象：同样一份配置都没读进去。
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "[1, 2, 3]" });
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), brokenSettingsFiles().len);
    try std.testing.expect(brokenSettingsFiles()[0].kind == .invalid_json);
    broken_n = 0;
    // ④ 超过 1 MiB 上限：同样算损坏（原因标"超过上限"）。
    const big = try a.alloc(u8, 1024 * 1024 + 16);
    @memset(big, ' ');
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = big });
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), brokenSettingsFiles().len);
    try std.testing.expect(brokenSettingsFiles()[0].kind == .too_large);
    broken_n = 0;
    std.Io.Dir.cwd().deleteFile(io, backup) catch {};
    // ⑤ 读不出来（这里用一个同名目录模拟）：原因标"读不出来"。
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.createDirPath(std.Io.Dir.cwd(), io, path) catch {};
    defer std.Io.Dir.cwd().deleteDir(io, path) catch {};
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), brokenSettingsFiles().len);
    try std.testing.expect(brokenSettingsFiles()[0].kind == .unreadable);
    // 读不出来的**不挪**：内容可能完好，只是此刻读不到。
    try std.testing.expectEqual(@as(usize, 0), quarantineBrokenSettings(a, io));
    try std.testing.expect(fileExists(io, path));
    broken_n = 0;
    std.Io.Dir.cwd().deleteDir(io, path) catch {};

    // ⑥ 刚被改动的坏文件不挪（可能正被外部工具写到一半）；过了窗口才挪，
    //    而且已有的 .broken 不被盖掉——新备份带时间后缀。
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{oops}" }) catch {};
    quarantine_fresh_ms = 60_000;
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 0), quarantineBrokenSettings(a, io));
    try std.testing.expect(fileExists(io, path));
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = backup, .data = "older incident" }) catch {};
    quarantine_fresh_ms = 0;
    try loadJsonIntoSettings(&settings, a, io, path, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), quarantineBrokenSettings(a, io));
    try std.testing.expect(!fileExists(io, path));
    // 旧的 .broken 原样在，新备份另存。
    const older = try std.Io.Dir.cwd().readFileAlloc(io, backup, a, .limited(64));
    try std.testing.expectEqualStrings("older incident", older);
    var found_new = false;
    const new_prefix = try a.print("{s}.broken-", .{basenameOf(path)});
    const any_prefix = try a.print("{s}.broken", .{basenameOf(path)});
    var dir = try std.Io.Dir.cwd().openDir(io, dirnameOf(path), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, new_prefix)) found_new = true;
    }
    try std.testing.expect(found_new);
    std.Io.Dir.cwd().deleteFile(io, backup) catch {};
    // 带后缀的那份也清掉。
    var dir2 = try std.Io.Dir.cwd().openDir(io, dirnameOf(path), .{ .iterate = true });
    defer dir2.close(io);
    var it2 = dir2.iterate();
    while (try it2.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, any_prefix)) dir2.deleteFile(io, entry.name) catch {};
    }
}

fn dirnameOf(path: []const u8) []const u8 {
    return std.fs.path.dirname(path) orelse ".";
}

fn basenameOf(path: []const u8) []const u8 {
    return std.fs.path.basename(path);
}

fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

test "parseRuleArray parses Tool(pattern) rule strings" {
    const alloc = std.testing.allocator;
    var input_items = [_]std.json.Value{
        .{ .string = "Bash(git status*)" },
        .{ .string = "FileRead" },
        .{ .string = "bad rule (unclosed" },
    };
    const rules = try parseRuleArray(alloc, &input_items, .deny, .user_settings);
    defer {
        for (rules) |r| {
            alloc.free(r.tool_name);
            if (r.content_pattern) |p| alloc.free(p);
        }
        alloc.free(rules);
    }

    try std.testing.expectEqual(@as(usize, 2), rules.len);
    try std.testing.expectEqualStrings("Bash", rules[0].tool_name);
    try std.testing.expectEqualStrings("git status*", rules[0].content_pattern.?);
    try std.testing.expect(rules[1].content_pattern == null);
}

test "hooks: parse + serialize round-trip survives a settings save" {
    const alloc = std.testing.allocator;
    // 手工构造 loadFromJson 会产出的等价 JSON（parseHookArray 的输入面）。
    const json_src =
        \\{"hooks": {
        \\  "PreToolUse":  [{"matcher": "Bash", "command": "./guard.sh \"quote\""},
        \\                 {"command": "exit 0"}],
        \\  "PostToolUse": [{"matcher": "FileEdit", "command": "make lint"}],
        \\  "IgnoredEvent": [{"command": "x"}]
        \\}}
    ;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const parsed = json_helpers.parse(alloc, json_src) catch return error.ParseFailed;
    defer parsed.deinit();
    var settings = Settings{};
    applyHooksJson(&settings, alloc, parsed.value, .user_settings);
    defer {
        for (settings.hooks_pre) |e| {
            alloc.free(e.matcher);
            alloc.free(e.command);
        }
        alloc.free(settings.hooks_pre);
        for (settings.hooks_post) |e| {
            alloc.free(e.matcher);
            alloc.free(e.command);
        }
        alloc.free(settings.hooks_post);
    }
    try std.testing.expectEqual(@as(usize, 2), settings.hooks_pre.len);
    try std.testing.expectEqualStrings("Bash", settings.hooks_pre[0].matcher);
    try std.testing.expectEqualStrings("./guard.sh \"quote\"", settings.hooks_pre[0].command);
    try std.testing.expectEqualStrings("", settings.hooks_pre[1].matcher); // 空 matcher = 全部工具
    try std.testing.expectEqual(@as(usize, 1), settings.hooks_post.len);

    // 序列化往返：写出的 JSON 必须能重新解析出同样的钩子（autoSave 不丢
    // 配置）。writeHooks 产出的是 settings 对象内的片段——补上外层 {} 再解析。
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    buf.append(alloc, '{') catch return error.OutOfMemory;
    writeHooks(alloc, &buf, &settings);
    buf.append(alloc, '}') catch return error.OutOfMemory;
    const reparsed = json_helpers.parse(alloc, buf.items) catch return error.ReparseFailed;
    defer reparsed.deinit();
    const h = reparsed.value.object.get("hooks").?;
    try std.testing.expectEqual(@as(usize, 2), h.object.get("PreToolUse").?.array.items.len);
    const first = h.object.get("PreToolUse").?.array.items[0].object;
    try std.testing.expectEqualStrings("Bash", first.get("matcher").?.string);
    try std.testing.expectEqualStrings("./guard.sh \"quote\"", first.get("command").?.string);
}

test "output_style: parse, invalid fallback, serialize round-trip" {
    const alloc = std.testing.allocator;
    const parsed = try json_helpers.parse(alloc, "{\"output_style\":\"concise\"}");
    defer parsed.deinit();
    var settings = Settings{};
    var s2 = Settings{};
    var s3 = Settings{};
    defer for ([_]*Settings{ &settings, &s2, &s3 }) |st| {
        // dupe 的值释放；default 字面量不可 free（指针非堆）。
        if (!std.mem.eql(u8, st.output_style, "default")) alloc.free(st.output_style);
    };
    try loadJsonFieldIntoSettingsForStyleTest(&settings, alloc, parsed.value);
    try std.testing.expectEqualStrings("concise", settings.output_style);
    // 非法值回落 default。
    const bad = try json_helpers.parse(alloc, "{\"output_style\":\"shouty\"}");
    defer bad.deinit();
    try loadJsonFieldIntoSettingsForStyleTest(&s2, alloc, bad.value);
    try std.testing.expectEqualStrings("default", s2.output_style);
    // 序列化往返（autoSave 不丢）。
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    buf.append(alloc, '{') catch return error.OutOfMemory;
    buf.print(alloc, "  \"output_style\": \"{s}\",\n", .{settings.output_style}) catch {};
    buf.appendSlice(alloc, "  \"x\": 1}\n") catch {};
    const reparsed = try json_helpers.parse(alloc, buf.items);
    defer reparsed.deinit();
    try loadJsonFieldIntoSettingsForStyleTest(&s3, alloc, reparsed.value);
    try std.testing.expectEqualStrings("concise", s3.output_style);
}

fn loadJsonFieldIntoSettingsForStyleTest(settings: *Settings, allocator: std.mem.Allocator, value: std.json.Value) !void {
    if (json_helpers.getString(value, "output_style")) |os| {
        if (@import("system_prompt.zig").styleValid(os)) {
            settings.output_style = try allocator.dupe(u8, os);
        }
    }
}

test "reasoning_effort: parse, invalid fallback, serialize round-trip" {
    const alloc = std.testing.allocator;
    const effort = @import("llm/effort.zig");
    var settings = Settings{};
    var s2 = Settings{};
    defer for ([_]*Settings{ &settings, &s2 }) |st| {
        // settings 被 dupe 成 "auto"（要释放）；s2 回落的是默认字面量（不可 free）。
        if (st == &settings) alloc.free(st.reasoning_effort);
    };
    const parsed = try json_helpers.parse(alloc, "{\"reasoning_effort\":\"auto\"}");
    defer parsed.deinit();
    try loadJsonFieldIntoSettingsForEffortTest(&settings, alloc, parsed.value);
    try std.testing.expectEqualStrings("auto", settings.reasoning_effort);
    // 非法值回落默认 auto。
    const bad = try json_helpers.parse(alloc, "{\"reasoning_effort\":\"medium\"}");
    defer bad.deinit();
    try loadJsonFieldIntoSettingsForEffortTest(&s2, alloc, bad.value);
    try std.testing.expectEqualStrings("auto", s2.reasoning_effort);
    // 序列化往返（autoSave 不丢）：每个合法档位都能原样读回。
    for (effort.menu_order) |level| {
        var s3 = Settings{};
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(alloc);
        try buf.appendSlice(alloc, "{  \"reasoning_effort\": \"");
        try buf.appendSlice(alloc, level.name());
        try buf.appendSlice(alloc, "\",\n  \"x\": 1}\n");
        const reparsed = try json_helpers.parse(alloc, buf.items);
        defer reparsed.deinit();
        try loadJsonFieldIntoSettingsForEffortTest(&s3, alloc, reparsed.value);
        try std.testing.expectEqualStrings(level.name(), s3.reasoning_effort);
        alloc.free(s3.reasoning_effort); // 每个合法档位都被 dupe（包括字面量相同的 "max"）
    }
}

fn loadJsonFieldIntoSettingsForEffortTest(settings: *Settings, allocator: std.mem.Allocator, value: std.json.Value) !void {
    if (json_helpers.getString(value, "reasoning_effort")) |re| {
        if (effort_mod.settingValid(re)) {
            settings.reasoning_effort = try allocator.dupe(u8, re);
        }
    }
}

test "T2.2 appendAllowRuleAtPath: merge, idempotency, foreign keys, bad-file guard" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const path = ".zig-cache/t422-settings.local.json";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    std.Io.Dir.cwd().createDirPath(io, ".zig-cache") catch return error.TestSetup; // CI 上缓存目录不在 agent/（2026-12-30）

    // ① 首写：空文件不存在 → 创建，含一条规则 + 一个外来键
    {
        std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{
            .sub_path = path,
            .data = "{\n  \"permission_mode\": \"plan\",\n  \"allow_rules\": [\"Bash(git status*)\"]\n}\n",
        }) catch return error.TestSetup;
    }
    try appendAllowRuleAtPath(alloc, io, path, "Bash", "git push*");

    const after1 = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .limited(64 * 1024));
    defer alloc.free(after1);
    const p1 = try std.json.parseFromSlice(std.json.Value, alloc, after1, .{});
    defer p1.deinit();
    try std.testing.expect(p1.value == .object);
    const rules1 = p1.value.object.get("allow_rules").?;
    try std.testing.expectEqual(@as(usize, 2), rules1.array.items.len);
    try std.testing.expectEqualStrings("Bash(git status*)", rules1.array.items[0].string);
    try std.testing.expectEqualStrings("Bash(git push*)", rules1.array.items[1].string);
    // 外来键原样保留
    try std.testing.expectEqualStrings("plan", p1.value.object.get("permission_mode").?.string);

    // ② 幂等：同规则再写 → 不重复
    try appendAllowRuleAtPath(alloc, io, path, "Bash", "git push*");
    const after2 = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .limited(64 * 1024));
    defer alloc.free(after2);
    const p2 = try std.json.parseFromSlice(std.json.Value, alloc, after2, .{});
    defer p2.deinit();
    try std.testing.expectEqual(@as(usize, 2), p2.value.object.get("allow_rules").?.array.items.len);

    // ③ 坏 JSON → 拒写且不动文件
    {
        const bad = "{ not json";
        std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = path, .data = bad }) catch return error.TestSetup;
    }
    try std.testing.expectError(error.UnparseableLocalSettings, appendAllowRuleAtPath(alloc, io, path, "Bash", "ls*"));
    const after3 = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .limited(64 * 1024));
    defer alloc.free(after3);
    try std.testing.expectEqualStrings("{ not json", after3);

    // ④ 超限（≥256 KiB）读错 → 上抛拒写且不动文件（复审 🟡5：曾把
    // StreamTooLong 当空文件，整写覆盖会丢掉其余全部键）
    {
        const big = try alloc.alloc(u8, 256 * 1024 + 1);
        defer alloc.free(big);
        @memset(big, 'x');
        std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = path, .data = big }) catch return error.TestSetup;
    }
    try std.testing.expectError(error.StreamTooLong, appendAllowRuleAtPath(alloc, io, path, "Bash", "ls*"));
    const stat4 = try std.Io.Dir.cwd().statFile(io, path, .{});
    try std.testing.expectEqual(@as(u64, 256 * 1024 + 1), stat4.size);
}

test "F2 writeFileAtomic: replace takes effect, no .tmp residue" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const path = ".zig-cache/f2-atomic.json";
    const tmp = ".zig-cache/f2-atomic.json.tmp";
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
    std.Io.Dir.cwd().createDirPath(io, ".zig-cache") catch return error.TestSetup; // 同上

    std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = path, .data = "{\"old\":true}" }) catch return error.TestSetup;
    try writeFileAtomic(io, path, "{\"new\":1}", alloc);

    const after = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, path, alloc, .limited(1024));
    defer alloc.free(after);
    try std.testing.expectEqualStrings("{\"new\":1}", after);
    // rename 后临时文件不残留
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, tmp, .{}));
    // 审查补丁断言：替换后权限为 0600（API key 不落 0644；POSIX only）
    if (@import("builtin").os.tag != .windows) {
        const st = try std.Io.Dir.cwd().statFile(io, path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), @backingInt(st.permissions) & 0o777);
    }
}

test "T5.1 lifecycle hooks round-trip: Stop/PreCompact/SessionStart survive save" {
    const alloc = std.testing.allocator;
    const json_src =
        \\{"hooks": {
        \\  "Stop":        [{"command": "./check_done.sh"}],
        \\  "PreCompact":  [{"command": "echo compacting"}],
        \\  "SessionStart":[{"command": "./boot.sh"}]
        \\}}
    ;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const parsed = json_helpers.parse(alloc, json_src) catch return error.ParseFailed;
    defer parsed.deinit();
    var settings = Settings{};
    applyHooksJson(&settings, alloc, parsed.value, .user_settings);
    defer {
        for (settings.hooks_stop) |e| {
            alloc.free(e.matcher);
            alloc.free(e.command);
        }
        alloc.free(settings.hooks_stop);
        for (settings.hooks_pre_compact) |e| {
            alloc.free(e.matcher);
            alloc.free(e.command);
        }
        alloc.free(settings.hooks_pre_compact);
        for (settings.hooks_session_start) |e| {
            alloc.free(e.matcher);
            alloc.free(e.command);
        }
        alloc.free(settings.hooks_session_start);
    }
    try std.testing.expectEqual(@as(usize, 1), settings.hooks_stop.len);
    try std.testing.expectEqual(@as(usize, 1), settings.hooks_pre_compact.len);
    try std.testing.expectEqual(@as(usize, 1), settings.hooks_session_start.len);
    try std.testing.expectEqualStrings("./check_done.sh", settings.hooks_stop[0].command);

    // 往返：autoSave 写回不得丢三事件（M6 教训：漏写 = 静默清钩子）。
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    buf.append(alloc, '{') catch return error.OutOfMemory;
    writeHooks(alloc, &buf, &settings);
    buf.append(alloc, '}') catch return error.OutOfMemory;
    const reparsed = json_helpers.parse(alloc, buf.items) catch return error.ReparseFailed;
    defer reparsed.deinit();
    const h = reparsed.value.object.get("hooks").?;
    try std.testing.expect(h.object.get("Stop") != null);
    try std.testing.expect(h.object.get("PreCompact") != null);
    try std.testing.expect(h.object.get("SessionStart") != null);
    try std.testing.expectEqualStrings("./check_done.sh", h.object.get("Stop").?.array.items[0].object.get("command").?.string);
}

test "three layers: rules and hooks merge; saving the user layer keeps only what is the user's (2026-12-15)" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const dir = ".zig-cache/t-layers-merge";
    std.Io.Dir.cwd().createDirPath(io, dir) catch return error.TestSetup;
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    const user_f = dir ++ "/user.json";
    const proj_f = dir ++ "/proj.json";

    // ── 加载：规则与钩子合并，标量键后层覆盖并记来源 ──
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = user_f, .data =
        \\{"deny_rules": ["Bash(rm -rf /tmp/a*)"], "permission_mode": "default", "max_tokens": 9000,
        \\ "hooks": {"PreToolUse": [{"matcher": "Bash", "command": "./user-guard.sh"}]}}
    });
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = proj_f, .data =
        \\{"deny_rules": ["FileRead(.env*)"], "permission_mode": "plan",
        \\ "hooks": {"PreToolUse": [{"matcher": "FileWrite", "command": "./proj-guard.sh"}]}}
    });
    var settings = Settings{};
    defer {
        for (settings.deny_rules) |r| {
            alloc.free(r.tool_name);
            if (r.content_pattern) |p| alloc.free(p);
        }
        if (settings.deny_rules.len > 0) alloc.free(@constCast(settings.deny_rules));
        for (settings.hooks_pre) |h| {
            alloc.free(h.matcher);
            alloc.free(h.command);
        }
        if (settings.hooks_pre.len > 0) alloc.free(@constCast(settings.hooks_pre));
    }
    try loadJsonIntoSettings(&settings, alloc, io, user_f, .user_settings);
    try loadJsonIntoSettings(&settings, alloc, io, proj_f, .project_settings);
    // 规则表：两条都在（此前项目层的表把用户层的整表顶掉）。
    try std.testing.expectEqual(@as(usize, 2), settings.deny_rules.len);
    try std.testing.expect(settings.deny_rules[0].origin_layer == .user_settings);
    try std.testing.expect(settings.deny_rules[1].origin_layer == .project_settings);
    // 钩子同样合并。
    try std.testing.expectEqual(@as(usize, 2), settings.hooks_pre.len);
    try std.testing.expectEqualStrings("./user-guard.sh", settings.hooks_pre[0].command);
    try std.testing.expectEqualStrings("./proj-guard.sh", settings.hooks_pre[1].command);
    try std.testing.expect(settings.hooks_pre[1].origin_layer == .project_settings);
    // 标量：后层覆盖 + 来源。
    try std.testing.expect(settings.permission_mode == .plan);
    try std.testing.expect(!settings.ownedByUserLayer(.permission_mode));
    try std.testing.expectEqual(@as(u32, 9000), settings.max_tokens); // 项目层没写 → 用户层的
    try std.testing.expect(settings.ownedByUserLayer(.max_tokens));

    // ── 保存用户层 ──
    // 用户文件里先放一个不认识的顶层键与一个不认识的 api_keys 子键。
    try std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = user_f, .data =
        \\{"custom_top": [1, 2], "api_keys": {"vendor_x": "keep-me"}}
    });
    // 运行时把「被项目层覆盖的 permission_mode」改掉：不进用户文件。
    settings.permission_mode = .accept_edits;
    // 学到的一条 allow 规则（origin = user）。
    const learned = [_]auth_mode.PermissionRule{.{ .source = .local_settings, .origin_layer = .user_settings, .behavior = .allow, .tool_name = "Bash", .content_pattern = "npm test*" }};
    const prev_allow = settings.allow_rules;
    settings.allow_rules = &learned;
    defer settings.allow_rules = prev_allow;
    try saveSettingsAt(&settings, alloc, io, user_f);
    const text = try std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, user_f, alloc, .limited(64 * 1024));
    defer alloc.free(text);
    const doc = try std.json.parseFromSlice(std.json.Value, alloc, text, .{});
    defer doc.deinit();
    const obj = doc.value.object;
    // 不认识的键、子键都在。
    try std.testing.expectEqual(@as(usize, 2), obj.get("custom_top").?.array.items.len);
    try std.testing.expectEqualStrings("keep-me", obj.get("api_keys").?.object.get("vendor_x").?.string);
    // 被项目层给出的键不写。
    try std.testing.expect(obj.get("permission_mode") == null);
    // 归用户层的键照写。
    try std.testing.expectEqual(@as(i64, 9000), obj.get("max_tokens").?.integer);
    // 规则：只有用户层的（项目层的 deny、allow 里没有的东西都不进来）。
    const denies = obj.get("deny_rules").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), denies.len);
    try std.testing.expectEqualStrings("Bash(rm -rf /tmp/a*)", denies[0].string);
    const allows = obj.get("allow_rules").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), allows.len);
    try std.testing.expectEqualStrings("Bash(npm test*)", allows[0].string);
    // 钩子：只有用户层的那条。
    const hooks = obj.get("hooks").?.object.get("PreToolUse").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), hooks.len);
    try std.testing.expectEqualStrings("./user-guard.sh", hooks[0].object.get("command").?.string);

    // 写出去的文件能原样再读回来（没有尾逗号之类的语法错）。
    var again = Settings{};
    var a2 = std.heap.ArenaAllocator.init(alloc);
    defer a2.deinit(); // 读进来的字符串 / 表都挂在 arena 上
    try loadJsonIntoSettings(&again, a2.allocator(), io, user_f, .user_settings);
    try std.testing.expectEqual(@as(usize, 1), again.deny_rules.len);
    try std.testing.expectEqual(@as(usize, 1), again.allow_rules.len);
    try std.testing.expectEqual(@as(usize, 1), again.hooks_pre.len);
    try std.testing.expect(again.permission_mode == .default); // 用户层自己的值没被动过
}
