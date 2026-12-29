const std = @import("std");

const version_mod = @import("util/version.zig");

pub const math = @import("math/mod.zig");
pub const llm_mod = @import("llm/mod.zig");
pub const decision_trace = @import("runtime/decision_trace.zig");
pub const tools = @import("tools/mod.zig");
pub const task_mod = @import("task/mod.zig");
pub const storage = @import("storage/mod.zig");
pub const memory_mod = @import("memory/mod.zig");
pub const knowledge = @import("knowledge/mod.zig");
pub const research = @import("research/optimization_researcher.zig");
pub const util = @import("util/mod.zig");
pub const checkpoint = @import("checkpoint/mod.zig");
pub const integration_tests = @import("tests/integration.zig");

// Collect every module's tests into the test build. The `pub const` imports
// above are lazily analyzed (nothing references them in test mode), so
// without this block `zig build test` silently runs zero tests. Files are
// listed individually: `_ = @import("x/mod.zig")` does NOT transitively
// collect tests from x's submodules (pub consts stay lazily analyzed).
test {
    _ = @import("knowledge/graph.zig");
    _ = @import("knowledge/code_index.zig");
    _ = @import("knowledge/search.zig");
    _ = @import("util/attachment.zig");
    _ = @import("util/at_ref.zig");
    _ = @import("util/ssrf.zig");
    _ = @import("util/image_prep.zig");
    _ = @import("util/clipboard.zig");
    _ = @import("tools/tool_search.zig");
    _ = @import("tools/schedule_wakeup.zig");
    _ = @import("tools/memory_forget.zig"); // 2026-12-10：MemoryForget 队列
    _ = @import("tools/knowledge_graph.zig"); // 2026-12-11：图谱快照与工具
    _ = @import("tools/memory_search.zig"); // 2026-12-11：记忆行快照 + MemorySearch
    _ = @import("tools/web_fetch.zig");
    _ = @import("llm/claude.zig");
    _ = @import("llm/compaction.zig");
    _ = @import("llm/effort.zig");
    _ = @import("util/json_tree.zig");
    _ = @import("turn/stream.zig");
    _ = @import("turn/ask.zig");
    _ = @import("turn/tools.zig");
    _ = @import("turn/history.zig");
    _ = @import("turn/error_recovery.zig");
    _ = @import("session/memory_ops.zig");
    _ = @import("commands/config_menu.zig");
    _ = @import("session/model_switcher.zig");
    _ = @import("commands/history_cmds.zig");
    _ = @import("session/input_history.zig");
    _ = @import("session/session_store.zig");
    _ = @import("commands/dispatch.zig");
    _ = @import("llm/message.zig");
    _ = @import("llm/mod.zig");
    _ = @import("llm/frame.zig");
    _ = @import("llm/ollama.zig");
    _ = @import("llm/openai.zig");
    _ = @import("llm/provider.zig");
    _ = @import("llm/streaming.zig");
    _ = @import("math/constants.zig");
    _ = @import("math/e_growth.zig");
    _ = @import("math/phi_condense.zig");
    _ = @import("math/pi_ring.zig");
    _ = @import("memory/episodic.zig");
    _ = @import("memory/extraction.zig");
    _ = @import("memory/fact_dedup.zig");
    _ = @import("memory/injection.zig");
    _ = @import("memory/memory.zig");
    _ = @import("memory/working.zig");
    _ = @import("memory/worth.zig");
    _ = @import("research/optimization_researcher.zig");
    _ = @import("repl.zig");
    _ = @import("runtime/builtin_rules.zig");
    _ = @import("runtime/error_handler.zig");
    _ = @import("runtime/monitor.zig");
    _ = @import("runtime/self_diagnostic.zig");
    _ = @import("storage/database.zig");
    _ = @import("storage/vector.zig");
    _ = @import("task/cron.zig");
    _ = @import("task/event_bus.zig");
    _ = @import("task/mpsc_queue.zig");
    _ = @import("task/thread_pool.zig");
    _ = @import("tests/integration.zig");
    _ = @import("tests/agent_e2e.zig");
    _ = @import("tests/guards.zig"); // 2026-12-29 P65：目录级 import 图护栏 + 命令目录一致性
    _ = @import("tools/auth_mode.zig");
    _ = @import("tools/classifier.zig");
    _ = @import("tools/denial_tracker.zig");
    _ = @import("tools/orchestration.zig");
    _ = @import("tools/registry.zig");
    _ = @import("tools/rule_parser.zig");
    _ = @import("tools/task_store.zig");
    _ = @import("tools/task_get.zig");
    _ = @import("tools/notes_store.zig");
    _ = @import("tools/tool_recall.zig");
    _ = @import("tools/bg_task.zig");
    _ = @import("util/embedding.zig");
    _ = @import("util/menu.zig");
    _ = @import("util/lineinput.zig");
    _ = @import("util/slash_commands.zig");
    _ = @import("mcp/mod.zig");
    _ = @import("mcp/jsonrpc.zig");
    _ = @import("mcp/session.zig");
    _ = @import("skills/loader.zig");
    _ = @import("hooks/hooks.zig");
    _ = @import("tools/runtime_registry.zig");
    _ = @import("util/binary_check.zig");
    _ = @import("util/treesitter.zig");
    _ = @import("util/cancel.zig");
    _ = @import("util/diff.zig");
    _ = @import("util/env.zig");
    _ = @import("util/file_cache.zig");
    _ = @import("util/find_executable.zig");
    _ = @import("util/format.zig");
    _ = @import("util/version.zig");
    _ = @import("util/rss.zig"); // 2026-12-29 P65 2.5：mem_usage_high 规则的 RSS 数据源
    _ = @import("util/fs_ops.zig");
    _ = @import("util/glob_match.zig");
    _ = @import("util/http_body.zig");
    _ = @import("util/hash.zig");
    _ = @import("util/json_helpers.zig");
    _ = @import("util/lockfile.zig");
    _ = @import("util/memoize.zig");
    _ = @import("util/path.zig");
    _ = @import("util/platform.zig");
    _ = @import("util/sanitization.zig");
    _ = @import("util/semver.zig");
    _ = @import("util/shell_quote.zig");
    _ = @import("util/string_utils.zig");
    _ = @import("util/system_dirs.zig");
    _ = @import("util/tempfile.zig");
    _ = @import("util/time.zig");
    _ = @import("util/tokens.zig");
    _ = @import("agent/subagent.zig");
    _ = @import("agent/oneshot.zig");
    _ = @import("tools/agent_dispatch.zig");
    _ = @import("util/uuid.zig");
}

pub fn main(init: std.process.Init) !void {
    // 复审 🟢9：通知收件箱在一切入口（repl/oneshot/-p）之前初始化——
    // 任何路径起 BgTask waiter 时 ensureInit 已完成，无惰性竞争窗口。
    @import("util/attachment.zig").ensureInit();
    // Windows console one-shot BEFORE any output byte: VT processing +
    // UTF-8 codepage (posix no-op). The banner used to print first —
    // under the ORIGINAL console CP — so on a default cmd.exe (GBK) the
    // UTF-8 banner decoded as garbage ("Windows 打开有乱码", 2026-11-13).
    const termio = @import("util/termio.zig");
    termio.init();

    // Create I/O context (Zig 0.16 Threaded Io)
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    // Shutdown handlers: registered AFTER io_state's defer so runAll still
    // executes while the io context is LIVE (LIFO — a handler that logs
    // flushes through a live writer; running it post-deinit was UB), yet
    // early enough to cover --version/--help/-p/VT-gate returns below —
    // the console-codepage restore (registered inside termio.init on
    // windows) must run on those exits too, or a probe leaves the shell
    // switched to CP 65001. Empty registry = no-op on posix.
    const cleanup = @import("util/cleanup.zig");
    defer cleanup.runAll();
    const io: std.Io = io_state.io();

    const stdout_file = std.Io.File.stdout();
    const stdin_file = std.Io.File.stdin();

    // Create buffered writer
    var write_buf: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.initStreaming(stdout_file, io, &write_buf);
    const w = &file_writer.interface;

    // CLI arguments: version/help short-circuit BEFORE the banner and
    // self-tests — `ziv --version` is a probe, not a REPL launch.
    // `-p` (M7 non-interactive) likewise exits before any TUI setup: raw
    // mode, banner and self-tests are all REPL-only concerns.
    // Windows needs the allocator variant (wargv → UTF-8 conversion).
    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, std.heap.smp_allocator);
    defer args_it.deinit();
    _ = args_it.next(); // skip argv[0]
    var print_prompt: ?[]const u8 = null;
    while (args_it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--version") or std.mem.eql(u8, arg, "-V")) {
            try std.Io.Writer.print(w, "ziv {s} (Zig {s})\n", .{ version_mod.version, @import("builtin").zig_version_string });
            try std.Io.File.Writer.flush(&file_writer);
            return;
        }
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try std.Io.Writer.writeAll(w,
                \\ziv — self-learning agent CLI
                \\
                \\Usage:
                \\  ziv                start the interactive REPL
                \\  ziv -p "prompt"    one non-interactive agent turn, print the
                \\                     result and exit (prompt omitted → read stdin)
                \\  ziv --version      print version and exit
                \\  ziv --help         show this help and exit
                \\
                \\Inside the REPL, /help lists slash commands.
                \\
            );
            try std.Io.File.Writer.flush(&file_writer);
            return;
        }
        if ((std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--print")) and print_prompt == null) {
            // Next arg is the prompt; absent/empty → read stdin to EOF
            // (`echo hi | ziv -p`). First -p wins; later ones stay literal
            // so a prompt containing "-p" round-trips.
            const next = args_it.next();
            print_prompt = if (next != null and next.?.len > 0) next.? else "";
            continue;
        }
    }

    // M7: non-interactive one-shot. Empty-string prompt means "stdin".
    if (print_prompt) |pp| {
        const oneshot = @import("agent/oneshot.zig");
        var prompt_buf: ?[]u8 = null;
        defer if (prompt_buf) |pb| std.heap.smp_allocator.free(pb);
        const prompt: []const u8 = blk: {
            if (pp.len > 0) break :blk pp;
            // Read stdin to EOF (bounded — a runaway pipe shouldn't OOM).
            var rbuf: [4096]u8 = undefined;
            var fr = std.Io.File.Reader.init(stdin_file, io, &rbuf);
            const drained = std.Io.Reader.allocRemaining(&fr.interface, std.heap.smp_allocator, .limited(4 * 1024 * 1024)) catch |e| {
                var ebuf: [256]u8 = undefined;
                var ew_stream = std.Io.File.Writer.initStreaming(std.Io.File.stderr(), io, &ebuf);
                try std.Io.Writer.print(&ew_stream.interface, "ziv -p: reading stdin failed ({s})\n", .{@errorName(e)});
                try std.Io.File.Writer.flush(&ew_stream);
                return;
            };
            prompt_buf = drained;
            break :blk std.mem.trim(u8, drained, " \t\r\n");
        };
        // Answer → stdout (what a pipe consumes); diagnostics → stderr, so
        // `ziv -p ... | jq` never sees error chatter mixed into the stream.
        var ebuf: [512]u8 = undefined;
        var ew_stream = std.Io.File.Writer.initStreaming(std.Io.File.stderr(), io, &ebuf);
        const code = oneshot.run(std.heap.smp_allocator, io, w, &ew_stream.interface, prompt) catch 1;
        try std.Io.File.Writer.flush(&file_writer);
        try std.Io.File.Writer.flush(&ew_stream);
        if (code != 0) {
            cleanup.runAll(); // exit() skips the defer — restore the console CP
            std.process.exit(code);
        }
        return;
    }

    // VT gate (windows): the whole TUI is escape-sequence based (scroll
    // regions, absolute addressing, SGR). A legacy conhost ("Use legacy
    // console" checked) rejects ENABLE_VIRTUAL_TERMINAL_PROCESSING —
    // without this gate ziv prints its UI as raw ESC-byte soup. ASCII-only
    // message: the console may still be on a non-UTF-8 codepage here.
    if (@import("builtin").os.tag == .windows and termio.stdoutIsTty() and !termio.vtEnabled()) {
        try std.Io.Writer.writeAll(w,
            \\ziv: this console does not support ANSI/VT escape sequences.
            \\The interactive UI cannot render here.
            \\Use Windows Terminal (recommended), or uncheck
            \\"Use legacy console" in cmd.exe Properties > Terminal.
            \\
        );
        try std.Io.File.Writer.flush(&file_writer);
        cleanup.runAll(); // exit() skips the defer — restore the console CP
        std.process.exit(1);
    }

    // Startup banner. Naming, for whoever reads this cold:
    //   · "ziv"  — the project name, nothing more (no acronym; see
    //     DESIGN.md Context).
    //   · version — from util/version.zig, the single source release.sh
    //     also reads.
    //   · "(Self-learning)" — the extract→store→inject flywheel
    //     (DESIGN §一/§六: extract → φ-condense → store → e-decay inject).
    //   · π/e/φ — the three math constants driving every threshold.
    // Alignment: lines are padded PROGRAMMATICALLY to the box width (38)
    // via format.writePadded — hand-counted spaces broke whenever an
    // ambiguous-width char (em-dash renders 1 OR 2 columns depending on
    // the terminal font) was off by one guess. Banner text therefore uses
    // ASCII hyphens; CJK chars (always 2) and π/φ/· (1 in practice) are
    // what displayWidth() models.
    const banner_mod = @import("util/format.zig");
    const BOX_INNER = 38;
    try std.Io.Writer.writeAll(w,
        \\╔══════════════════════════════════════╗
        \\
    );
    try std.Io.Writer.writeAll(w, "║  ");
    try banner_mod.writePadded(w, "Ziv - v" ++ version_mod.version ++ " | (Self-learning)", BOX_INNER - 2);
    try std.Io.Writer.writeAll(w, "║\n║  ");
    try banner_mod.writePadded(w, "π 圆融 · e 增长 · φ 浓缩", BOX_INNER - 2);
    try std.Io.Writer.writeAll(w,
        \\║
        \\╚══════════════════════════════════════╝
        \\
    );
    try std.Io.Writer.print(w, "  π   = {d:.10}\n", .{math.constants.PI});
    try std.Io.Writer.print(w, "  e   = {d:.10}\n", .{math.constants.E});
    try std.Io.Writer.print(w, "  φ   = {d:.10}\n\n", .{math.constants.PHI});

    // Working directory, ~-compressed under $HOME and highlighted: ziv's
    // memory/checkpoint data lands in the .ziv/ of THIS directory — one
    // glance at the banner says where that is.
    {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.currentPath(io, &cwd_buf)) |len| {
            const cwd = cwd_buf[0..len];
            var disp_buf: [std.fs.max_path_bytes]u8 = undefined;
            var shown: []const u8 = cwd;
            if (@import("util/env.zig").homeDir()) |home| {
                if (cwd.len >= home.len and std.mem.startsWith(u8, cwd, home)) {
                    const rest = cwd[home.len..];
                    if (rest.len == 0) {
                        shown = "~";
                    } else if (rest[0] == '/') {
                        if (std.mem.print(&disp_buf, "~{s}", .{rest})) |s| {
                            shown = s;
                        } else |_| {}
                    }
                }
            }
            try std.Io.Writer.print(w, "  \x1b[1;36mcwd: {s}\x1b[0m\n", .{shown});
            // 项目根锚定（docs/ziv-project-root.md）：子目录启动继承上级
            // .ziv——横幅直接可见，用户知道记忆/会话/索引挂在哪里。
            const zivroot = @import("util/zivroot.zig");
            zivroot.init(io);
            if (zivroot.inherited) {
                try std.Io.Writer.print(w, "  \x1b[2m⤴ 使用项目存储 {s}/.ziv（记忆/会话/索引共享）\x1b[0m\n", .{zivroot.rootDir()});
            }
            try std.Io.Writer.writeAll(w, "\n");
        } else |_| {}
    }
    try std.Io.File.Writer.flush(&file_writer);

    // Startup self-check: the full unit-test suite compiled into the
    // binary (same set as `zig build test`) — proof the build is alive on
    // THIS platform. Silent on success; failures are loud.
    @import("util/log.zig").initFromEnv();
    const result = runTests();
    switch (result) {
        .ok => {},
        .fail => |err| {
            try std.Io.Writer.print(w, "\x1b[1;31m  ⚠ self-test FAILED: {}\x1b[0m\n\n", .{err});
            try std.Io.File.Writer.flush(&file_writer);
        },
    }

    // Start REPL. Every exit path (/quit, EOF, double Ctrl-C) unwinds to
    // the top-of-main cleanup defer (bash tool group-kill, console-CP
    // restore, anything registered via util/cleanup.zig).
    const repl = @import("repl.zig");
    try repl.run(io, stdin_file, stdout_file);
}

const TestResult = union(enum) {
    ok,
    fail: anyerror,
};

fn runTests() TestResult {
    const s0 = math.sigmoid(0);
    if (@abs(s0 - 0.5) > 1e-10) return .{ .fail = error.TestFailed };

    const c = math.condensationTarget(1000);
    if (c != 618) return .{ .fail = error.TestFailed };

    // Verify φ hash distribution
    const h1 = math.fibonacciHash(1, 4);
    const h2 = math.fibonacciHash(2, 4);
    if (h1 == h2) return .{ .fail = error.TestFailed };

    // Verify e decay
    const d = math.expDecay(1.0, std.math.ln2, 1.0);
    if (@abs(d - 0.5) > 1e-8) return .{ .fail = error.TestFailed };

    return .ok;
}
