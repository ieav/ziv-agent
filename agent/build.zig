const std = @import("std");

/// tree-sitter（③ 里程碑 1）：核心 + 六语法全部编进模块。scanner 符号
/// 带语言前缀（现代 tree-sitter 惯例），无链接冲突，无需分静态库。
/// 每语法需要自己的 include 路径（scanner.c include "tree_sitter/parser.h"）。
fn addTreeSitter(b: *std.Build, mod: *std.Build.Module) void {
    // -O2 恒定：tree-sitter 是查表密集型 C，-O0 下 1MB python 解析要 2s
    // （实测 2026-11-08），交互回合不可接受；Zig 侧照旧跟随全局 optimize。
    // -std=gnu11（不是 c11）：核心的 parser.c/tree.c 调 POSIX fdopen()
    // （dot-graph 调试输出），严格 ISO 模式下 musl 头不暴露其声明——
    // macOS/BSD libc 恰好暴露所以本机过、交叉 linux-musl 炸（发版
    // 2026-11-09 实测四缺二）。gnu 模式恒暴露 POSIX/BSD 扩展。
    mod.addCSourceFiles(.{
        .files = &.{
            "deps/tree-sitter/lib/src/lib.c",
            "deps/tree-sitter/python/src/parser.c",
            "deps/tree-sitter/python/src/scanner.c",
            "deps/tree-sitter/javascript/src/parser.c",
            "deps/tree-sitter/javascript/src/scanner.c",
            "deps/tree-sitter/typescript/src/parser.c",
            "deps/tree-sitter/typescript/src/scanner.c",
            "deps/tree-sitter/tsx/src/parser.c",
            "deps/tree-sitter/tsx/src/scanner.c",
            "deps/tree-sitter/java/src/parser.c",
            "deps/tree-sitter/zig/src/parser.c",
        },
        .flags = &.{ "-std=gnu11", "-O2" },
    });
    mod.addIncludePath(b.path("deps/tree-sitter/lib/include"));
    mod.addIncludePath(b.path("deps/tree-sitter/lib/src"));
    inline for (.{ "python", "javascript", "typescript", "tsx", "java", "zig" }) |lang| {
        mod.addIncludePath(b.path("deps/tree-sitter/" ++ lang ++ "/src"));
    }
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // utf8proc C 头的 Zig 绑定（0.17 的 @cImport 已移除——translate-c
    // 是官方替代路径，产物作为普通模块引入）。
    const utf8proc_tc = b.addTranslateC(.{
        .root_source_file = b.path("deps/utf8proc/utf8proc.h"),
        .target = target,
        .optimize = optimize,
    });
    const utf8proc_mod = utf8proc_tc.createModule();

    // tree-sitter api.h 的 Zig 绑定（与 utf8proc 同路径：translate-c）。
    const ts_tc = b.addTranslateC(.{
        .root_source_file = b.path("deps/tree-sitter/lib/include/tree_sitter/api.h"),
        .target = target,
        .optimize = optimize,
    });
    const ts_mod = ts_tc.createModule();

    // stb（图片解码 / JPEG 编码）门面的 Zig 绑定：同样走 translate-c。
    const stb_tc = b.addTranslateC(.{
        .root_source_file = b.path("deps/stb/stb_ziv.h"),
        .target = target,
        .optimize = optimize,
    });
    const stb_mod = stb_tc.createModule();

    // Root module with SQLite C source
    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .strip = b.option(bool, "strip", "Strip debug symbols from the binary") orelse false,
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    root_mod.addCSourceFiles(.{
        .files = &.{
                "deps/sqlite3/sqlite3.c",
                "deps/utf8proc/utf8proc.c",
            },
        .flags = &.{
        // THREADSAFE=2（2026-12-14，TODO P60 B3；此前是 0）：0 = sqlite 的全局
        // 状态（内存分配器、互斥量桩）完全不耐多线程，**任何**两个线程同时调
        // sqlite 都可能损坏——而 ziv 确实有工具线程写代码索引（自带锁）、主线程
        // 同时跑定时任务读记忆库的情形。2 = 多线程模式：全局状态线程安全，但
        // 一个连接同一时间仍只能一个线程用（现有约定：记忆 / 会话 / 图谱库只在
        // 主线程；代码索引的连接由 code_index 的互斥量串行化）。
            "-DSQLITE_THREADSAFE=2",
            "-DUTF8PROC_STATIC",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DEFAULT_journal_mode=WAL",
            "-DSQLITE_ENABLE_FTS5",
        },
    });
    root_mod.addIncludePath(b.path("deps/sqlite3"));
    // sqlite-vec：静态链接（-DSQLITE_CORE 不走 load_extension API）。
    root_mod.addCSourceFile(.{
        .file = b.path("deps/sqlite_vec/sqlite-vec.c"),
        .flags = &.{"-DSQLITE_CORE"},
    });
    root_mod.addImport("utf8proc", utf8proc_mod);
    addTreeSitter(b, root_mod);
    root_mod.addImport("treesitter", ts_mod);
    root_mod.addCSourceFile(.{ .file = b.path("deps/stb/stb_ziv.c"), .flags = &.{} });
    root_mod.addIncludePath(b.path("deps/stb"));
    root_mod.addImport("stb", stb_mod);

    // Main executable
    const exe = b.addExecutable(.{
        .name = "ziv",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    // Run
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the ziv agent");
    run_step.dependOn(&run_cmd.step);

    // Tests
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCSourceFiles(.{
        .files = &.{
                "deps/sqlite3/sqlite3.c",
                "deps/utf8proc/utf8proc.c",
            },
        .flags = &.{
        // THREADSAFE=2（2026-12-14，TODO P60 B3；此前是 0）：0 = sqlite 的全局
        // 状态（内存分配器、互斥量桩）完全不耐多线程，**任何**两个线程同时调
        // sqlite 都可能损坏——而 ziv 确实有工具线程写代码索引（自带锁）、主线程
        // 同时跑定时任务读记忆库的情形。2 = 多线程模式：全局状态线程安全，但
        // 一个连接同一时间仍只能一个线程用（现有约定：记忆 / 会话 / 图谱库只在
        // 主线程；代码索引的连接由 code_index 的互斥量串行化）。
            "-DSQLITE_THREADSAFE=2",
            "-DUTF8PROC_STATIC",
            "-DSQLITE_OMIT_LOAD_EXTENSION",
            "-DSQLITE_DEFAULT_journal_mode=WAL",
            "-DSQLITE_ENABLE_FTS5",
        },
    });
    test_mod.addIncludePath(b.path("deps/sqlite3"));
    test_mod.addCSourceFile(.{
        .file = b.path("deps/sqlite_vec/sqlite-vec.c"),
        .flags = &.{"-DSQLITE_CORE"},
    });
    test_mod.addImport("utf8proc", utf8proc_mod);
    addTreeSitter(b, test_mod);
    test_mod.addImport("treesitter", ts_mod);
    test_mod.addCSourceFile(.{ .file = b.path("deps/stb/stb_ziv.c"), .flags = &.{} });
    test_mod.addIncludePath(b.path("deps/stb"));
    test_mod.addImport("stb", stb_mod);

    const unit_tests = b.addTest(.{
        .root_module = test_mod,
    });
    const run_unit_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
