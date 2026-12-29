//! `/help` 的渲染（2026-12-29，P65 Phase A3 从 repl.zig 搬出，纯移动）。
//! 从命令目录（util/slash_commands.zig）单一源渲染——help 永远不会和补全弹层、
//! 编辑器着色漂移。
const std = @import("std");
const slash_cmds = @import("../util/slash_commands.zig");

pub fn printHelp(w: *std.Io.Writer) !void {
    try std.Io.Writer.writeAll(w, "Available commands:\n");
    // Rendered from the canonical catalog (util/slash_commands.zig) so
    // help can never drift from the completion popup or the editor's
    // syntax coloring. Usage column width is measured across the WHOLE
    // table once — stable alignment, no per-group jitter.
    var usage_w: usize = 0;
    for (slash_cmds.table) |c| {
        var n: usize = 1 + c.name.len;
        for (c.aliases) |a| n += 3 + a.len;
        if (c.args.len > 0) n += 1 + c.args.len;
        usage_w = @max(usage_w, n);
    }
    const groups = [_]slash_cmds.Group{ .meta, .model_config, .conversation, .task_bg, .memory, .mcp_skill };
    for (groups) |g| {
        var printed_header = false;
        for (slash_cmds.table) |c| {
            if (c.group != g) continue;
            if (!printed_header) {
                try std.Io.Writer.print(w, "\n{s}:\n", .{g.label()});
                printed_header = true;
            }
            try std.Io.Writer.writeAll(w, "  ");
            var b: [128]u8 = undefined;
            var uw = std.Io.Writer.fixed(&b);
            try helpUsageOf(&uw, c);
            const usage = b[0..uw.end];
            try std.Io.Writer.writeAll(w, usage);
            var pad = usage_w - usage.len;
            while (pad > 0) : (pad -= 1) try std.Io.Writer.writeAll(w, " ");
            try std.Io.Writer.print(w, "  {s}\n", .{c.desc});
        }
    }
    try std.Io.Writer.writeAll(w,
        \\
        \\Models (use /model to switch):
        \\  Claude:   claude-opus-4-6, claude-sonnet-4-6, claude-haiku-4-5
        \\  OpenAI:   gpt-4o, gpt-4o-mini, o3-mini
        \\  Ollama:   llama3.2, qwen2.5, deepseek-r1 (local)
        \\
        \\Permission modes (cycle with /mode):
        \\  Default       — Ask for dangerous operations
        \\  Accept Edits  — Auto-accept file edits
        \\  Plan          — Read-only mode
        \\  Bypass        — Skip all permission checks
        \\  Don't Ask     — Auto-deny whatever would ask (reads still run)
        \\  Auto          — LLM classifier decides
        \\
        \\Keys:
        \\  Enter 发送 · Shift+Enter / Ctrl+Enter 换行（需终端支持 kitty/
        \\  modifyOtherKeys 协议，否则用 `\`+Enter / Ctrl+J / Option+Enter）
        \\  敲 / 弹命令补全：↑↓ 选择 · Tab 补全不发送 · Enter 选中执行 · Esc 关闭
        \\  多行/超长粘贴自动折叠为一条消息（提交时展开） · Ctrl+R 历史搜索
        \\  行编辑（提示符与回合中同样生效）：
        \\    Ctrl-A/E 行首/行尾 · Ctrl-B/F 左右移 · Ctrl-U/K 删至行首/行尾
        \\    Ctrl-W 删前一个词 · Ctrl-D 向前删 · Home/End/←→/↑↓ 历史
        \\  Esc / Ctrl-C 中断生成或撤回刚发的消息 · Ctrl-C 快速连按两次退出
        \\  Ctrl+O 工具输出显示档循环：全量 → 简要(前3行) → 关键链路(仅工具头)（提示符与回合中都可切，写入配置）
        \\  Ctrl+T 输出风格 default/concise 互切（同 /style）
        \\
        \\Example:
        \\  /config                       Open configuration menu
        \\  /model claude-sonnet-4-6      Switch to Claude Sonnet
        \\  /compact                      Summarize the conversation (LLM)
        \\  /run Bash {"command":"ls"}
        \\
    );
}

/// Usage column for one catalog row: "/name, /alias <args>".
fn helpUsageOf(w: *std.Io.Writer, c: slash_cmds.CommandSpec) !void {
    try std.Io.Writer.print(w, "/{s}", .{c.name});
    for (c.aliases) |a| {
        try std.Io.Writer.print(w, ", /{s}", .{a});
    }
    if (c.args.len > 0) try std.Io.Writer.print(w, " {s}", .{c.args});
}
