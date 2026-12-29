/// Skill loader (T7.1/T8.1) — discovers SKILL.md packs in
/// ~/.config/ziv/skills/<name>/ and ./.ziv/skills/<name>/ (project-local),
/// parses the Claude-compatible frontmatter subset (name / description /
/// when_to_use), and builds the system-prompt manifest within a token
/// budget. Skills are prompt-only in v1: invoking /<skill-name> injects
/// the skill body into the conversation.
const std = @import("std");
const wincompat = @import("../util/wincompat.zig");
const time_mod = @import("../util/time.zig");
const env_mod = @import("../util/env.zig");
const tokens = @import("../util/tokens.zig");
const lineinput = @import("../util/lineinput.zig");

pub const Skill = struct {
    name: []const u8,
    description: []const u8,
    /// T7.1: optional frontmatter `tools:` hint (comma-separated). Purely
    /// advisory — shown at trigger time so the user sees what the skill
    /// intends to use. Empty when absent (backward compatible).
    tools: []const u8 = "",
    when_to_use: ?[]const u8,
    /// Absolute path of the SKILL.md file (body re-read on invoke).
    path: []const u8,
    source: Source,
};

pub const Source = enum { user, project };

/// A skill directory that was SCANNED but did not load, with the reason.
/// Silent skipping was invisible: a bad frontmatter looked like "the skill
/// isn't there" and there was no way to tell (ZIV_SKILL_DEBUG aside).
pub const Problem = struct {
    /// Directory name under the skill root (owned).
    dir: []const u8,
    /// Human-readable reason (owned, static wording + path context).
    reason: []const u8,
};

pub const SkillLoader = struct {
    allocator: std.mem.Allocator,
    skills: std.ArrayList(Skill) = .empty,
    /// Scan problems from the LAST load/reload (owned; cleared each scan).
    problems: std.ArrayList(Problem) = .empty,
    io: std.Io,
    /// Test seams: override the scan roots so tests don't pick up the
    /// host's real skill directories (user root: ZIV_SKILLS_DIR fallback).
    user_dir_override: ?[]const u8 = null,
    project_dir_override: ?[]const u8 = null,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Self {
        return .{ .allocator = allocator, .io = io };
    }

    pub fn deinit(self: *Self) void {
        for (self.skills.items) |s| {
            self.allocator.free(s.name);
            self.allocator.free(s.description);
            if (s.when_to_use) |w| self.allocator.free(w);
            if (s.tools.len > 0) self.allocator.free(s.tools);
            self.allocator.free(s.path);
        }
        self.skills.deinit(self.allocator);
        self.clearProblems();
        self.problems.deinit(self.allocator);
    }

    fn clearProblems(self: *Self) void {
        for (self.problems.items) |p| {
            self.allocator.free(p.dir);
            self.allocator.free(p.reason);
        }
        self.problems.clearRetainingCapacity();
    }

    fn addProblem(self: *Self, dir_name: []const u8, comptime fmt: []const u8, args: anytype) void {
        const reason = self.allocator.print(fmt, args) catch return;
        const dir = self.allocator.dupe(u8, dir_name) catch {
            self.allocator.free(reason);
            return;
        };
        self.problems.append(self.allocator, .{ .dir = dir, .reason = reason }) catch {
            self.allocator.free(reason);
            self.allocator.free(dir);
        };
    }

    /// Scan both skill roots. Unreadable dirs are skipped — a bad skill
    /// must never break startup — but every skip is RECORDED in problems
    /// so /skills can surface it.
    pub fn load(self: *Self) void {
        self.loadRoot(true) catch {};
        self.loadRoot(false) catch {};
        // Name collisions were resolved during load (project replaced user).
    }

    /// Hot rescan: drop the current skill list and scan again. Used by
    /// /skill reload so a freshly added/deleted pack takes effect without
    /// restarting the session. Frees every owned skill field first — the
    /// old list must not outlive the rescan (manifest rebuild follows).
    pub fn reload(self: *Self) void {
        for (self.skills.items) |s| {
            self.allocator.free(s.name);
            self.allocator.free(s.description);
            if (s.when_to_use) |w| self.allocator.free(w);
            if (s.tools.len > 0) self.allocator.free(s.tools);
            self.allocator.free(s.path);
        }
        self.skills.clearRetainingCapacity();
        self.clearProblems();
        self.load();
    }

    fn loadRoot(self: *Self, user_root: bool) !void {
        const root = if (user_root) try self.userRoot() else try self.projectRoot();
        defer self.allocator.free(root);
        self.loadDir(root, if (user_root) Source.user else Source.project) catch {};
    }

    fn userRoot(self: *Self) ![]u8 {
        if (self.user_dir_override) |d| return self.allocator.dupe(u8, d);
        if (env_mod.get("ZIV_SKILLS_DIR")) |d| return self.allocator.dupe(u8, d);
        // system_dirs knows the platform layout (XDG / %APPDATA%).
        const cfg = try @import("../util/system_dirs.zig").configDir(self.allocator);
        defer self.allocator.free(cfg);
        return std.fs.path.join(self.allocator, &.{ cfg, "skills" });
    }

    fn projectRoot(self: *Self) ![]u8 {
        if (self.project_dir_override) |d| return self.allocator.dupe(u8, d);
        const zivroot = @import("../util/zivroot.zig");
            var sb: [std.fs.max_path_bytes]u8 = undefined;
            return self.allocator.dupe(u8, zivroot.sub(&sb, "skills"));
    }

    fn loadDir(self: *Self, root: []const u8, source: Source) !void {
        const dir_opt = if (std.fs.path.isAbsolute(root))
            std.Io.Dir.openDirAbsolute(self.io, root, .{ .iterate = true })
        else
            std.Io.Dir.cwd().openDir(self.io, root, .{ .iterate = true });
        var dir = dir_opt catch |e| {
            if (env_mod.get("ZIV_SKILL_DEBUG") != null) std.debug.print("[skill] openDir fail {s}: {}\n", .{ root, e });
            return;
        };
        defer dir.close(self.io);
        var it = dir.iterate();
        if (env_mod.get("ZIV_SKILL_DEBUG") != null) std.debug.print("[skill] scanning {s}\n", .{root});
        while (true) {
            const entry_opt = it.next(self.io) catch null;
            const entry = entry_opt orelse break;
            // 软链指向的技能目录也算（dotfiles / 共享技能包常这么组织）。
            var kb: [std.fs.max_path_bytes]u8 = undefined;
            if (@import("../util/fs_ops.zig").entryKindFollowing(self.io, root, entry.name, entry.kind, &kb) != .directory) continue;
            const skill_md = self.allocator.print("{s}/{s}/SKILL.md", .{ root, entry.name }) catch continue;
            defer self.allocator.free(skill_md);
            const text = std.Io.Dir.cwd().readFileAlloc(self.io, skill_md, self.allocator, .limited(256 * 1024)) catch |e| {
                if (env_mod.get("ZIV_SKILL_DEBUG") != null) std.debug.print("[skill] read fail {s}: {}\n", .{ skill_md, e });
                // Invisible skips were the #1 "installed but nothing
                // happened" trap — record for /skills.
                self.addProblem(entry.name, "SKILL.md 读取失败（{s}）", .{@errorName(e)});
                continue;
            };
            defer self.allocator.free(text);

            const fm = parseFrontmatter(text) orelse {
                if (env_mod.get("ZIV_SKILL_DEBUG") != null) std.debug.print("[skill] fm fail {s}\n", .{skill_md});
                self.addProblem(entry.name, "frontmatter 无效——需 --- 包裹的 key: value 头（name/description）", .{});
                continue;
            };
            // name defaults to the directory name; description is required
            // (without it the LLM can't decide when to use the skill).
            if (fm.description.len == 0) {
                self.addProblem(entry.name, "frontmatter 缺 description（无它模型无法判断何时使用，已跳过）", .{});
                continue;
            }

            const skill = Skill{
                .name = self.allocator.dupe(u8, if (fm.name.len > 0) fm.name else entry.name) catch continue,
                .description = self.allocator.dupe(u8, fm.description) catch continue,
                .when_to_use = if (fm.when_to_use.len > 0) (self.allocator.dupe(u8, fm.when_to_use) catch null) else null,
                .tools = if (fm.tools.len > 0) (self.allocator.dupe(u8, fm.tools) catch continue) else "",
                .path = self.allocator.dupe(u8, skill_md) catch continue,
                .source = source,
            };
            // Name collision: project-local replaces user-global (more
            // specific); a user skill never overwrites a project one.
            if (self.findByName(skill.name)) |existing| {
                if (existing.source == .project or skill.source == .user) {
                    // 丢弃的这份也要释放（2026-12-16 软链测试抓到：同层同名——真目录 +
                    // 指向它的软链——第二个的五段字符串此前直接漏掉）。
                    self.allocator.free(skill.name);
                    self.allocator.free(skill.description);
                    if (skill.when_to_use) |w| self.allocator.free(w);
                    if (skill.tools.len > 0) self.allocator.free(skill.tools);
                    self.allocator.free(skill.path);
                    continue;
                }
                self.allocator.free(existing.name);
                self.allocator.free(existing.description);
                if (existing.when_to_use) |w| self.allocator.free(w);
                if (existing.tools.len > 0) self.allocator.free(existing.tools);
                self.allocator.free(existing.path);
                existing.* = skill;
                continue;
            }
            self.skills.append(self.allocator, skill) catch {};
        }
    }

    pub fn findByName(self: *const Self, name: []const u8) ?*Skill {
        var i = self.skills.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.skills.items[i].name, name)) return &self.skills.items[i];
        }
        return null;
    }

    /// System-prompt manifest: one line per skill, newest-source-first
    /// within a token budget. Body text is NOT included — only /<name>
    /// invocation pulls it in.
    pub fn buildManifest(self: *const Self, allocator: std.mem.Allocator, budget_tokens: u32) !?[]u8 {
        if (self.skills.items.len == 0) return null;
        var aw: std.Io.Writer.Allocating = .init(allocator);
        defer aw.deinit();
        const w = &aw.writer;
        try w.writeAll("Available skills (invoke with /<name>):\n");
        var used: u32 = 8;
        var included: usize = 0;
        var i = self.skills.items.len;
        while (i > 0) {
            i -= 1;
            const s = self.skills.items[i];
            var line_buf: [640]u8 = undefined;
            // when_to_use 进清单（2026-11-27 记忆修复批次 #16）：此前只解析、
            // 不注入——技能里写的"什么场景该触发"模型从来看不到，选技能只能
            // 靠一句描述。截断都回退到 UTF-8 边界（原描述的 400 B 切口会切断汉字）。
            // 修复批 C7：带 when 的行把描述压到 240 B——预算 300 token 没变，
            // 不压的话长描述技能从"装得下 2 个"变"只装得下 1 个"，超出的
            // 技能被静默丢出清单。
            const desc_cap: usize = if (s.when_to_use != null) 240 else 400;
            const line = if (s.when_to_use) |when|
                std.mem.print(&line_buf, "- /{s}: {s} (when: {s})\n", .{
                    s.name,
                    s.description[0..utf8Cut(s.description, desc_cap)],
                    when[0..utf8Cut(when, 120)],
                }) catch continue
            else
                std.mem.print(&line_buf, "- /{s}: {s}\n", .{
                    s.name,
                    s.description[0..utf8Cut(s.description, desc_cap)],
                }) catch continue;
            const cost = tokens.estimateTokens(line);
            if (used + cost > budget_tokens and included > 0) break;
            try w.writeAll(line);
            used += cost;
            included += 1;
        }
        if (included == 0) return null;
        var list = aw.toArrayList();
        const out: ?[]u8 = try list.toOwnedSlice(allocator);
        return out;
    }

    /// Read the skill body (everything after the frontmatter).
    pub fn readBody(self: *const Self, skill: *const Skill, allocator: std.mem.Allocator) ![]u8 {
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, skill.path, allocator, .limited(1024 * 1024)) catch
            return error.SkillUnreadable;
        defer allocator.free(text);
        const fm = parseFrontmatter(text) orelse return allocator.dupe(u8, text);
        return allocator.dupe(u8, text[fm.body_start..]);
    }

    /// 把当前技能推给补全目录（lineinput 持有拷贝——reload 会重建列表，直接
    /// 借用不安全）。启动与 /skill reload 两处调用。2026-12-29 P65 Phase A3 从
    /// repl.zig 搬来（纯移动）。
    pub fn pushToPopup(self: *SkillLoader) void {
        var items: std.ArrayList(lineinput.ExtraCmd) = .empty;
        defer items.deinit(std.heap.smp_allocator);
        for (self.skills.items) |sk| {
            items.append(std.heap.smp_allocator, .{ .name = sk.name, .desc = sk.description }) catch break;
        }
        lineinput.setExtraCommands(std.heap.smp_allocator, items.items);
    }
};

const Frontmatter = struct {
    name: []const u8 = "",
    description: []const u8 = "",
    tools: []const u8 = "",
    when_to_use: []const u8 = "",
    body_start: usize = 0,
};

/// Minimal `---` frontmatter parser: key: value lines between the opening
/// and closing `---`, values may be single- or double-quoted.
pub fn parseFrontmatter(text: []const u8) ?Frontmatter {
    if (!std.mem.startsWith(u8, text, "---")) return null;
    const first_nl = std.mem.indexOfScalar(u8, text, '\n') orelse return null;
    var rest = text[first_nl + 1 ..];
    var out = Frontmatter{};
    while (true) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return null;
        var line = std.mem.trim(u8, rest[0..nl], " \t\r");
        rest = rest[nl + 1 ..];
        if (std.mem.eql(u8, line, "---")) {
            out.body_start = @intFromPtr(rest.ptr) - @intFromPtr(text.ptr);
            return out;
        }
        if (line.len == 0 or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        var value = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) {
            value = value[1 .. value.len - 1];
        }
        if (std.mem.eql(u8, key, "name")) {
            out.name = value;
        } else if (std.mem.eql(u8, key, "description")) {
            out.description = value;
        } else if (std.mem.eql(u8, key, "when_to_use")) {
            out.when_to_use = value;
        } else if (std.mem.eql(u8, key, "tools")) {
            out.tools = value; // T7.1: advisory tool hint, comma-separated
        }
    }
}

/// T7.1: count the body's top-level list items ("- " lines outside code
/// fences) — a cheap "how many steps does this skill declare" signal for
/// the trigger-time preview.
pub fn countSteps(body: []const u8) usize {
    var n: usize = 0;
    var in_fence = false;
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |ln| {
        const t = std.mem.trim(u8, ln, " \t\r");
        if (std.mem.startsWith(u8, t, "```")) {
            in_fence = !in_fence;
            continue;
        }
        if (in_fence) continue;
        if (std.mem.startsWith(u8, t, "- ")) n += 1;
    }
    return n;
}

// ── Tests ──

test "parseFrontmatter extracts the Claude subset" {
    const sample =
        \\---
        \\name: code-review
        \\description: "Review code for quality and bugs"
        \\when_to_use: reviewing PRs or diffs
        \\allowed-tools: Read, Grep
        \\---
        \\
        \\# Body starts here
        \\Review the diff carefully.
    ;
    const fm = parseFrontmatter(sample).?;
    try std.testing.expectEqualStrings("code-review", fm.name);
    try std.testing.expectEqualStrings("Review code for quality and bugs", fm.description);
    try std.testing.expectEqualStrings("reviewing PRs or diffs", fm.when_to_use);
    try std.testing.expect(std.mem.startsWith(u8, sample[fm.body_start..], "\n# Body starts here"));

    // no frontmatter -> null; unterminated -> null
    try std.testing.expect(parseFrontmatter("plain text") == null);
    try std.testing.expect(parseFrontmatter("---\nname: x\n") == null);
}

test "SkillLoader discovers and dedupes by name (project wins)" {
    // Fixture skills under a temp dir; the loader reads ZIV_SKILLS_DIR.
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // 0.17 has no Dir.realpath; use a unique absolute fixture dir instead.
    const root = try std.testing.allocator.print("{s}/ziv_skill_fixture_{d}", .{ time_mod.tmpRoot(), wincompat.pid() });
    defer std.testing.allocator.free(root);
    std.Io.Dir.cwd().createDirPath(io, root) catch {};

    // user skill
    {
        const d = try std.testing.allocator.print("{s}/skills/user-skill", .{root});
        defer std.testing.allocator.free(d);
        const skills_dir = try std.testing.allocator.print("{s}/skills", .{root});
        defer std.testing.allocator.free(skills_dir);
        std.Io.Dir.createDirAbsolute(io, skills_dir, .default_dir) catch {};
        std.Io.Dir.createDirAbsolute(io, d, .default_dir) catch {};
        const p = try std.testing.allocator.print("{s}/skills/user-skill/SKILL.md", .{root});
        defer std.testing.allocator.free(p);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "---\nname: greet\ndescription: Say hi politely\n---\nBody: say hi.\n" });
    }
    // project skill with the SAME name -> must win
    {
        try std.Io.Dir.cwd().createDirPath(io, ".ziv/skills/proj-skill");
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ".ziv/skills/proj-skill/SKILL.md", .data = "---\nname: greet\ndescription: Project greeting wins\n---\nBody: project.\n" });
    }
    defer std.Io.Dir.cwd().deleteFile(io, ".ziv/skills/proj-skill/SKILL.md") catch {};
    defer std.Io.Dir.cwd().deleteDir(io, ".ziv/skills/proj-skill") catch {};
    defer std.Io.Dir.cwd().deleteDir(io, ".ziv/skills") catch {};

    const user_root = try std.testing.allocator.print("{s}/skills", .{root});
    defer std.testing.allocator.free(user_root);

    var loader = SkillLoader.init(std.testing.allocator, io);
    defer loader.deinit();
    loader.user_dir_override = user_root;
    loader.load();
    // Same name in both roots -> ONE entry, project wins.
    try std.testing.expectEqual(@as(usize, 1), loader.skills.items.len);
    const skill = loader.findByName("greet").?;
    try std.testing.expectEqualStrings("Project greeting wins", skill.description);

    const body = try loader.readBody(skill, std.testing.allocator);
    defer std.testing.allocator.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "project.") != null);

    const manifest = (try loader.buildManifest(std.testing.allocator, 200)).?;
    defer std.testing.allocator.free(manifest);
    try std.testing.expect(std.mem.indexOf(u8, manifest, "/greet:") != null);

    // fixture cleanup (recursive-by-hand: only what we created)
    const rm = try std.testing.allocator.print("{s}/user-skill/SKILL.md", .{user_root});
    defer std.testing.allocator.free(rm);
    std.Io.Dir.deleteFileAbsolute(io, rm) catch {};
}

/// 截到 `max` 字节，不切断 UTF-8 字符。
fn utf8Cut(text: []const u8, max: usize) usize {
    if (text.len <= max) return text.len;
    var cut = max;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return cut;
}

test "manifest carries when_to_use and never cuts a rune (2026-11-27)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    var loader = SkillLoader.init(std.testing.allocator, io_state.io());
    defer loader.deinit();
    const a = std.testing.allocator;
    try loader.skills.append(a, .{
        .name = try a.dupe(u8, "release"),
        .description = try a.dupe(u8, "Cut a release"),
        .when_to_use = try a.dupe(u8, "when the user asks to ship a version"),
        .path = try a.dupe(u8, "/x/SKILL.md"),
        .source = .user,
    });
    // 260 个汉字的描述（"描述文字" × 65 = 780 B）：400 B 的旧切口落在第 134 个字中间。
    const unit = "描述文字";
    const long_desc = try a.alloc(u8, unit.len * 65);
    defer a.free(long_desc);
    for (0..65) |k| @memcpy(long_desc[k * unit.len ..][0..unit.len], unit);
    try loader.skills.append(a, .{
        .name = try a.dupe(u8, "plain"),
        .description = try a.dupe(u8, long_desc),
        .when_to_use = null,
        .path = try a.dupe(u8, "/y/SKILL.md"),
        .source = .user,
    });
    const manifest = (try loader.buildManifest(a, 4000)).?;
    defer a.free(manifest);
    // 带 when_to_use 的技能：清单行多一段 "(when: …)"。
    try std.testing.expect(std.mem.indexOf(u8, manifest, "- /release: Cut a release (when: when the user asks to ship a version)\n") != null);
    // 不带的保持原格式；描述截断回退到字符边界——133 个完整的字（399 B）。
    try std.testing.expect(std.mem.indexOf(u8, manifest, "(when:") == std.mem.lastIndexOf(u8, manifest, "(when:"));
    const plain_at = std.mem.indexOf(u8, manifest, "- /plain: ") orelse return error.TestUnexpectedResult;
    const line_end = std.mem.indexOfPos(u8, manifest, plain_at, "\n") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, "- /plain: ".len + 399), line_end - plain_at);
    try std.testing.expect(std.unicode.utf8ValidateSlice(manifest[plain_at..line_end]));
}

test "frontmatter tools hint parses and body steps count (T7.1)" {
    const md =
        \\---
        \\name: release
        \\description: Cut a release
        \\tools: Grep, FileRead, Bash
        \\---
        \\Steps:
        \\- bump version
        \\- run tests
        \\- tag
        \\
        \\```sh
        \\- this is code, not a step
        \\```
        \\
    ;
    const fm = parseFrontmatter(md).?;
    try std.testing.expectEqualStrings("release", fm.name);
    try std.testing.expectEqualStrings("Grep, FileRead, Bash", fm.tools);
    const body = md[@intCast(fm.body_start)..];
    try std.testing.expectEqual(@as(usize, 3), countSteps(body));

    // Old skill without `tools:` parses unchanged (backward compat).
    const legacy = "---\nname: x\ndescription: y\n---\nno lists";
    const fm2 = parseFrontmatter(legacy).?;
    try std.testing.expectEqualStrings("", fm2.tools);
    try std.testing.expectEqual(@as(usize, 0), countSteps("no lists"));
}

test "reload drops stale skills and surfaces problems" {
    // tmp root: one good skill, one broken (no description) pack.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var io_state = std.Io.Threaded.init(a, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const ts: u32 = @truncate(@as(u64, @bitCast(@import("../util/time.zig").nowMillis())));
    const base = a.print("{s}/ziv_skill_reload_{d}", .{ time_mod.tmpRoot(), ts }) catch unreachable;
    const good_dir = a.print("{s}/good", .{base}) catch unreachable;
    const bad_dir = a.print("{s}/bad", .{base}) catch unreachable;
    std.Io.Dir.cwd().createDirPath(io, good_dir) catch unreachable;
    std.Io.Dir.cwd().createDirPath(io, bad_dir) catch unreachable;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = a.print("{s}/SKILL.md", .{good_dir}) catch unreachable, .data = "---\nname: good\ndescription: works\n---\n- step" }) catch unreachable;
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = a.print("{s}/SKILL.md", .{bad_dir}) catch unreachable, .data = "---\nname: bad\ndescription:\n---\n- step" }) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, base) catch {};

    var loader = SkillLoader.init(std.testing.allocator, io);
    defer loader.deinit();
    loader.user_dir_override = base;
    // Empty project root OUTSIDE base (a subdir of base would itself be
    // scanned as a pack without SKILL.md — found live): without this
    // override the test would also scan the HOST's real .ziv/skills.
    const empty_root = a.print("{s}_empty", .{base}) catch unreachable;
    std.Io.Dir.cwd().createDirPath(io, empty_root) catch unreachable;
    defer std.Io.Dir.cwd().deleteTree(io, empty_root) catch {};
    loader.project_dir_override = empty_root;
    loader.load();
    try std.testing.expectEqual(@as(usize, 1), loader.skills.items.len);
    try std.testing.expectEqual(@as(usize, 1), loader.problems.items.len);
    try std.testing.expectEqualStrings("bad", loader.problems.items[0].dir);

    // Remove the good pack on disk; reload must drop it from the list
    // (the stale-skill trap: pre-reload there was NO rescan path at all).
    std.Io.Dir.cwd().deleteTree(io, good_dir) catch unreachable;
    loader.reload();
    try std.testing.expectEqual(@as(usize, 0), loader.skills.items.len);
    try std.testing.expectEqual(@as(usize, 1), loader.problems.items.len);
}

test "a symlinked skill directory is discovered (2026-12-16)" {
    var io_state = std.Io.Threaded.init(std.testing.allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const a = std.testing.allocator;
    const root = try a.print("{s}/ziv_skill_symlink_{d}", .{ time_mod.tmpRoot(), wincompat.pid() });
    defer a.free(root);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    std.Io.Dir.cwd().createDirPath(io, root) catch {};
    defer std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const real = try a.print("{s}/real-skill", .{root});
    defer a.free(real);
    try std.Io.Dir.cwd().createDirPath(io, real);
    const md = try a.print("{s}/SKILL.md", .{real});
    defer a.free(md);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = md, .data = "---\nname: linked\ndescription: via symlink\n---\nBody.\n" });
    const link = try a.print("{s}/link-skill", .{root});
    defer a.free(link);
    // 软链目录：dotfiles / 共享技能包的常见组织方式，此前被 iterate 的 .sym_link 跳过。
    std.Io.Dir.cwd().symLink(io, real, link, .{}) catch |e| {
        if (e == error.Unsupported or e == error.AccessDenied) return error.SkipZigTest;
        return e;
    };
    var loader = SkillLoader.init(a, io);
    defer loader.deinit();
    loader.user_dir_override = root;
    loader.load();
    // 真目录 + 软链都扫到，同名去重 → 1 个。
    try std.testing.expectEqual(@as(usize, 1), loader.skills.items.len);
    try std.testing.expectEqualStrings("via symlink", loader.findByName("linked").?.description);
}
