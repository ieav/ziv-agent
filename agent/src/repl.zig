/// Enhanced REPL for Ziv — reads user input, dispatches commands and queries.
/// Supports multi-model switching, tool execution, permission modes, operation history,
/// conversation management (compact/clear/context/undo/rewind), and interactive config.
/// Adapted for Zig 0.16 I/O API.
const std = @import("std");
const termio = @import("util/termio.zig");
const wincompat = @import("util/wincompat.zig");
const tools_mod = @import("tools/mod.zig");
const orchestration_mod = @import("tools/orchestration.zig");
const auth = @import("tools/auth_mode.zig");
const classifier_mod = @import("tools/classifier.zig");
const menu = @import("util/menu.zig");
const zivroot = @import("util/zivroot.zig");

fn env_flag_off(name: []const u8) bool {
    const v = @import("util/env.zig").get(name) orelse return false;
    return std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false");
}
const lineinput = @import("util/lineinput.zig");
const stream_mod = @import("turn/stream.zig");
const turn_ask = @import("turn/ask.zig");
const turn_tools = @import("turn/tools.zig");
const turn_history = @import("turn/history.zig");
pub const rules_mod = @import("rules/ziv_md.zig");
const memory_ops = @import("session/memory_ops.zig");
const config_menu = @import("commands/config_menu.zig");
const history_cmds = @import("commands/history_cmds.zig");
const dispatch_mod = @import("commands/dispatch.zig");
const input_history_mod = @import("session/input_history.zig");
const session_store = @import("session/session_store.zig");
const code_index = @import("knowledge/code_index.zig");
const file_read_mod = @import("tools/file_read.zig");
const error_recovery = @import("turn/error_recovery.zig");
const model_switcher = @import("session/model_switcher.zig");
const ModelSwitcher = model_switcher.ModelSwitcher; // 2026-12-29 Phase A1：re-export 删除，下层直接 import session/model_switcher.zig
const json_tree = @import("util/json_tree.zig");
const slash_cmds = @import("util/slash_commands.zig");
const runtime_registry = @import("tools/runtime_registry.zig");
const skills_mod = @import("skills/mod.zig");
const hooks_mod = @import("hooks/hooks.zig");
const mcp_mod = @import("mcp/mod.zig");
const registry = @import("tools/registry.zig");
const denial_tracker_mod = @import("tools/denial_tracker.zig");
const version_mod = @import("util/version.zig");
const op_log = @import("checkpoint/op_log.zig");
const file_history = @import("checkpoint/file_history.zig");
const rollback_mod = @import("checkpoint/rollback.zig");
const llm = @import("llm/mod.zig");
const attachment = @import("util/attachment.zig");
const at_ref = @import("util/at_ref.zig");
const image_prep = @import("util/image_prep.zig");
const clipboard = @import("util/clipboard.zig");
const frame_mod = @import("llm/frame.zig");
const schedule_wakeup = @import("tools/schedule_wakeup.zig");
const compaction = @import("llm/compaction.zig");
const config_mod = @import("config.zig");
const util_time = @import("util/time.zig");
const file_cache_mod = @import("util/file_cache.zig");
const system_prompt_mod = @import("system_prompt.zig");
const logger = @import("util/log.zig");
const fs_ops = @import("util/fs_ops.zig");
const memory_mod = @import("memory/mod.zig");
const injection_mod = @import("memory/injection.zig");
const extraction_mod = @import("memory/extraction.zig");
const database_mod = @import("storage/database.zig");
const system_dirs_mod = @import("util/system_dirs.zig");
const math_mod = @import("math/mod.zig");
const embedding_mod = @import("util/embedding.zig");
const tokens_mod = @import("util/tokens.zig");
const mpsc_queue = @import("task/mpsc_queue.zig");
const task_mod = @import("task/mod.zig");
const agent_dispatch = @import("tools/agent_dispatch.zig");
const effort_mod = @import("llm/effort.zig");
const openai_mod = @import("llm/openai.zig");

const knowledge_search = @import("knowledge/search.zig");
const knowledge_graph = @import("knowledge/graph.zig");
const knowledge_graph_tool = @import("tools/knowledge_graph.zig");
const memory_search_tool = @import("tools/memory_search.zig");
const researcher_mod = @import("research/optimization_researcher.zig");
const env = @import("util/env.zig");
const turn_clock = @import("util/turn_clock.zig");
const task_store = @import("tools/task_store.zig");
const session_notes_mod = @import("tools/notes_store.zig");
const tool_recall_mod = @import("tools/tool_recall.zig");
const env_context = @import("util/env_context.zig");
const format_mod = @import("util/format.zig");
const diff_util = @import("util/diff.zig");
const cancel_mod = @import("util/cancel.zig");
const llm_watchdog = @import("util/llm_watchdog.zig");
const self_diagnostic = @import("runtime/self_diagnostic.zig");
const decision_trace = @import("runtime/decision_trace.zig");
const runtime_monitor = @import("runtime/monitor.zig");
const runtime_rules = @import("runtime/rules.zig");
const error_handler = @import("runtime/error_handler.zig");
const allocator = std.heap.smp_allocator;

/// The REPL's cron scheduler, for mid-turn UI slices (same pattern as
/// lineinput.setSessionGuard): drainDue used to run ONLY at the loop
/// top, so a marathon turn starved health checks and memory decay for
/// its entire duration. Both turn-phase UI loops (streaming + tools)
/// now drain due tasks on their quiet 100ms slices.
var cron_ptr: ?*task_mod.CronScheduler = null;

/// 工作记忆的宿主：Esc 取回的回调定义在 mem_sys 之前，拿它来作废被撤回的
/// 那条消息里立的规矩（run() 启动时赋值）。
var takeback_mem: ?*memory_mod.MemorySystem = null;

// ── Esc / ↑ 撤回（2026-12-15 重做）────────────────────────────────────
// 撤回回调原先只看「末尾是 user 角色」就弹掉最后一条——而工具结果在 history
// 里也是 user 角色。工具跑完之后、模型生成长回答时按 Esc（最常见的那种）：
// 被弹掉的是 tool_result 那条，留下悬空的 assistant(tool_use)，重发即 400。
// 现在先找到本回合的提问（is_prompt）：
//   · 提问还没被回答（第一轮生成期）→ 弹掉提问，行为同前；
//   · 本回合已跑过工具 / 有回合中追加的消息 → **整回合撤回到提问**，再
//     repairToolPairing；op_log 的 epoch +1（与 /undo 同口径：这一回合的
//     回滚点此后只回滚文件、不动对话）。
// 提交时排在提问前面、重发会再生成的帧（plan 契约、@引用）一并摘掉——否则
// 每 Esc 重发一次就多一份。后台通知帧不可再生：提交点之前的留在原位，回合
// 中注入的挪到历史末尾。回合中追加的补充消息（queuedTake 注入的用户话）
// 收回来并进预填文本——用户说过的话不能静默丢失。
var takeback_log: ?*op_log.OperationLog = null;
var takeback_regen_ts: [2]i64 = .{ 0, 0 };
var takeback_regen_n: usize = 0;
var takeback_extras: std.ArrayList([]const u8) = .empty;
/// 并进了补充消息的预填文本（alloc 持有；下一次提交 / 撤回时释放）。
var takeback_merged: ?[]u8 = null;
/// 最近一次撤回是否整回合改写了历史（调用方据此多打一行提示）。
var takeback_rewound = false;

// ── Ctrl+V 粘贴的图（2026-12-16，TODO P63）──────────────────────────────
/// 粘进来、还没随提问入史的图。提交时并入提问消息；命令行（/ 开头）提交时丢弃。
var pasted_images: std.ArrayList(llm.provider.ImageBlock) = .empty;
/// 网关 400 过一次带图的请求：本会话此后不再附图（provider.imageSupport 判不出
/// 的模型靠这条兜底）。
var images_rejected = false;

/// 历史里有没有图（最近的消息里）。
fn historyHasImages(history: *std.ArrayList(llm.Message)) bool {
    for (history.items) |msg| {
        for (msg.content) |b| if (b == .image) return true;
    }
    return false;
}

/// 去掉历史里所有的图：图所在的 user 消息若只剩图，换成一行说明；否则只摘图。
/// 返回摘了几张。所有权：图字节在这里释放。
fn stripImagesFromHistory(alloc: std.mem.Allocator, history: *std.ArrayList(llm.Message)) usize {
    var stripped: usize = 0;
    for (history.items) |*msg| {
        var n_img: usize = 0;
        for (msg.content) |b| if (b == .image) {
            n_img += 1;
        };
        if (n_img == 0) continue;
        stripped += n_img;
        const kept = alloc.alloc(llm.ContentBlock, msg.content.len - n_img) catch continue;
        var k: usize = 0;
        for (msg.content) |b| {
            if (b == .image) {
                alloc.free(b.image.data);
                if (b.image.source.len > 0) alloc.free(b.image.source);
                continue;
            }
            kept[k] = b;
            k += 1;
        }
        // 只剩图的消息不能留成空 content（2026-12-20）：函数头注释承诺的
        // 「换成一行说明」此前没有代码——空 content 的 user 消息正是本文件
        // 3243 行注释里点名会被严格网关拒掉的形态，重试再 400 一次、图也
        // 已释放，这条提问就白费了。OOM 时退回空切片（仍不悬空）。
        if (k == 0) {
            const blocks = alloc.alloc(llm.ContentBlock, 1) catch {
                alloc.free(kept);
                alloc.free(@constCast(msg.content));
                msg.content = &.{};
                continue;
            };
            alloc.free(kept);
            alloc.free(@constCast(msg.content));
            blocks[0] = .{ .text = "[image removed: the gateway rejected image content]" };
            msg.content = blocks;
            continue;
        }
        alloc.free(@constCast(msg.content));
        msg.content = kept;
    }
    return stripped;
}
const PasteCtx = struct {
    switcher: *ModelSwitcher,
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
};
var paste_ctx: ?*PasteCtx = null;
var paste_token_buf: [32]u8 = undefined;

fn pastedFreeAll() void {
    const a = allocator;
    for (pasted_images.items) |img| {
        a.free(img.data);
        if (img.source.len > 0) a.free(img.source);
    }
    pasted_images.clearRetainingCapacity();
}

/// Ctrl+V 的回调（lineinput）：读剪贴板 → 预处理 → 存进 pasted_images → 返回占位文本。
fn onPasteImage() ?[]const u8 {
    const c = paste_ctx orelse return null;
    if (images_rejected or c.switcher.imageSupport() == .no) {
        lineinput.regionPrintLine(c.w, "\x1b[2m[当前模型不支持图片，未附图——/model 换多模态模型]\x1b[0m");
        return null;
    }
    const clip = clipboard.readImage(c.alloc, c.io) catch |err| {
        const why: []const u8 = switch (err) {
            error.NoImage => "剪贴板里没有图片",
            error.UnsupportedPlatform => "读不到剪贴板：这个平台没接，或 Linux 下没有图形会话",
            error.ToolMissing => "没装读剪贴板的工具（Linux：X11 装 xclip，Wayland 装 wl-clipboard）",
            else => "读剪贴板失败",
        };
        lineinput.regionPrintLine(c.w, std.fmt.bufPrint(&paste_token_buf, "\x1b[2m[{s}]\x1b[0m", .{why}) catch "[读剪贴板失败]");
        return null;
    };
    defer c.alloc.free(clip.data);
    const prep = image_prep.prepare(c.alloc, clip.data) catch |err| {
        const why: []const u8 = switch (err) {
            error.NotAnImage => "剪贴板里的内容不是可解码的图片",
            error.TooLargePixels => "剪贴板图片像素超过 8000×8000",
            else => "图片处理失败",
        };
        lineinput.regionPrintLine(c.w, std.fmt.bufPrint(&paste_token_buf, "\x1b[2m[{s}]\x1b[0m", .{why}) catch "[图片处理失败]");
        return null;
    };
    const source = c.alloc.dupe(u8, "clipboard") catch {
        c.alloc.free(prep.data);
        return null;
    };
    pasted_images.append(c.alloc, .{ .media_type = .jpeg, .data = prep.data, .width = prep.width, .height = prep.height, .source = source }) catch {
        c.alloc.free(prep.data);
        c.alloc.free(source);
        return null;
    };
    var nb: [160]u8 = undefined;
    lineinput.regionPrintLine(c.w, std.fmt.bufPrint(&nb, "\x1b[2m[Image] 剪贴板 {d}×{d} → JPEG {s}（随下一条消息发送）\x1b[0m", .{ prep.width, prep.height, fmtKb(&kb_buf, prep.data.len) }) catch "[附图]");
    return std.fmt.bufPrint(&paste_token_buf, "[Image #{d}]", .{pasted_images.items.len}) catch null;
}

var kb_buf: [24]u8 = undefined;

/// 附图说明行的大小：≥10 KB 取整，否则一位小数（小图不再显示 0 KB）。
fn fmtKb(buf: []u8, n: usize) []const u8 {
    if (n >= 10 * 1024) return std.fmt.bufPrint(buf, "{d} KB", .{n / 1024}) catch "?";
    return std.fmt.bufPrint(buf, "{d}.{d} KB", .{ n / 1024, (n % 1024) * 10 / 1024 }) catch "?";
}

var pasted_path_buf: [4096]u8 = undefined;
var pasted_tokens_buf: [192]u8 = undefined;

/// 终端粘贴钩子（lineinput.on_paste_text，2026-12-16）：终端把剪贴板里的图粘成
/// **文件路径**——Herdr / iTerm2 / 往终端里拖文件都这样（Claude Code 同场景显示
/// [Image #N]）。此前路径以 / 开头被当斜杠命令，报 Unknown command。整段粘贴
/// 只含图片文件路径（一个或多个；Terminal.app 把空格转义成 `\ `，也认）→ 逐个
/// 读文件附图，返回 `[Image #N]` 占位串替代原文；其它内容 → null，原样插入。
/// 先验后附：任一路径不是图片文件就整段原样插入，不附一半。
fn onPastedText(body_in: []const u8) ?[]const u8 {
    const c = paste_ctx orelse return null;
    if (images_rejected or c.switcher.imageSupport() == .no) return null;
    const body = std.mem.trim(u8, body_in, " \t\r");
    if (body.len == 0 or (body[0] != '/' and body[0] != '~')) return null;
    if (std.mem.indexOfAny(u8, body, "\n\t\r") != null) return null;
    const n_before = pasted_images.items.len;
    // 候选 1：整段就是一个路径（iTerm2 不转义空格）。
    if (pastedPathIsImage(body)) {
        return if (pastedAttachPath(c, body)) pastedTokens(n_before) else null;
    }
    // 候选 2：空白分隔的多个路径，`\ ` 转义的空格留在路径里。
    var count: usize = 0;
    var i: usize = 0;
    while (nextPathToken(body, &i)) |tok| {
        if (!pastedPathIsImage(tok)) return null;
        count += 1;
        if (count > 8) return null;
    }
    if (count == 0) return null;
    i = 0;
    while (nextPathToken(body, &i)) |tok| {
        if (!pastedAttachPath(c, tok)) {
            for (pasted_images.items[n_before..]) |img| {
                allocator.free(img.data);
                if (img.source.len > 0) allocator.free(img.source);
            }
            pasted_images.shrinkRetainingCapacity(n_before);
            return null;
        }
    }
    return pastedTokens(n_before);
}

/// 从 `i` 起取一个路径词：跳过空白，吃到未转义的空白为止；`\x` → `x`。
fn nextPathToken(body: []const u8, i: *usize) ?[]const u8 {
    while (i.* < body.len and (body[i.*] == ' ' or body[i.*] == '\t')) i.* += 1;
    if (i.* >= body.len) return null;
    const start = i.*;
    while (i.* < body.len) : (i.* += 1) {
        const ch = body[i.*];
        if (ch == '\\' and i.* + 1 < body.len) {
            i.* += 1;
            continue;
        }
        if (ch == ' ' or ch == '\t') break;
    }
    return body[start..i.*];
}

/// 去转义 + `~/` 展开，写进 pasted_path_buf；放不下 → null。
fn pastedResolve(raw: []const u8) ?[]const u8 {
    var n: usize = 0;
    var s = raw;
    if (std.mem.startsWith(u8, raw, "~/")) {
        const home = env.get("HOME") orelse return null;
        if (home.len >= pasted_path_buf.len) return null;
        @memcpy(pasted_path_buf[0..home.len], home);
        n = home.len;
        s = raw[1..]; // 保留开头的 /
    }
    var k: usize = 0;
    while (k < s.len) : (k += 1) {
        var ch = s[k];
        if (ch == '\\' and k + 1 < s.len) {
            k += 1;
            ch = s[k];
        }
        if (n >= pasted_path_buf.len) return null;
        pasted_path_buf[n] = ch;
        n += 1;
    }
    return pasted_path_buf[0..n];
}

fn pastedPathIsImage(raw: []const u8) bool {
    const io = paste_ctx.?.io;
    const path = pastedResolve(raw) orelse return false;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file and llm.provider.ImageMediaType.fromPath(path) != null;
}

/// 读图片文件 → 预处理 → 进待提交列表；失败打一行说明，返回 false。
fn pastedAttachPath(c: *PasteCtx, raw: []const u8) bool {
    const path = pastedResolve(raw) orelse return false;
    const st = std.Io.Dir.cwd().statFile(c.io, path, .{}) catch return false;
    if (st.size > image_prep.MAX_SOURCE_BYTES) {
        lineinput.regionPrintLine(c.w, "\x1b[2m[图片文件过大，未附图]\x1b[0m");
        return false;
    }
    const bytes = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), c.io, path, c.alloc, .limited(image_prep.MAX_SOURCE_BYTES)) catch {
        lineinput.regionPrintLine(c.w, "\x1b[2m[读图片文件失败，未附图]\x1b[0m");
        return false;
    };
    defer c.alloc.free(bytes);
    const prep = image_prep.prepare(c.alloc, bytes) catch {
        lineinput.regionPrintLine(c.w, "\x1b[2m[图片文件不是可解码的图片，未附图]\x1b[0m");
        return false;
    };
    // source 带 "pasted:" 前缀：撤回时凭它和 `@图` 的图块（source 是裸路径、
    // 重发会重新读文件）区分开——粘贴来的图要收回待提交列表。
    const source = c.alloc.print("pasted:{s}", .{path}) catch {
        c.alloc.free(prep.data);
        return false;
    };
    pasted_images.append(c.alloc, .{ .media_type = .jpeg, .data = prep.data, .width = prep.width, .height = prep.height, .source = source }) catch {
        c.alloc.free(prep.data);
        c.alloc.free(source);
        return false;
    };
    var nb: [320]u8 = undefined;
    const note = std.fmt.bufPrint(&nb, "\x1b[2m[Image] {s} {d}×{d} → JPEG {s}（随下一条消息发送）\x1b[0m", .{ std.fs.path.basename(path), prep.width, prep.height, fmtKb(&kb_buf, prep.data.len) }) catch "[附图]";
    lineinput.regionPrintLine(c.w, note);
    return true;
}

/// 第 from+1 张起的占位串（空格分隔），写进 pasted_tokens_buf。
fn pastedTokens(from: usize) ?[]const u8 {
    var f = std.Io.Writer.fixed(&pasted_tokens_buf);
    for (from..pasted_images.items.len) |k| {
        if (k > from) std.Io.Writer.writeAll(&f, " ") catch return null;
        std.Io.Writer.print(&f, "[Image #{d}]", .{k + 1}) catch return null;
    }
    return f.buffered();
}

/// 快照 id 的进程内序号：id 此前只由毫秒时间戳算出，不同批次撞上同一毫秒
/// 就共用一个快照——后一批的备份把前一批的原始备份覆盖掉，/rewind 再也回不到
/// 最初的样子。
var snap_seq = std.atomic.Value(u32).init(0);

fn newSnapshotId() [16]u8 {
    var sid: [16]u8 = undefined;
    const ts: u64 = @bitCast(util_time.nowMillis());
    const seq: u64 = snap_seq.fetchAdd(1, .monotonic);
    for (&sid, 0..) |*byte, i| {
        byte.* = @truncate(ts +% (seq +% @as(u64, i)) *% 0x9e3779b97f4a7c15);
    }
    return sid;
}

/// 提交点记下一个「重发会再生成」的随行帧（plan 契约 / @引用）。
fn noteRegenerableFrame(ts: i64) void {
    if (takeback_regen_n < takeback_regen_ts.len) {
        takeback_regen_ts[takeback_regen_n] = ts;
        takeback_regen_n += 1;
    }
}

fn isRegenerableFrame(ts: i64) bool {
    for (takeback_regen_ts[0..takeback_regen_n]) |t| {
        if (t == ts) return true;
    }
    return false;
}

fn takebackFreeExtras() void {
    for (takeback_extras.items) |e| allocator.free(e);
    takeback_extras.clearRetainingCapacity();
}

fn takebackPopFree(h: *std.ArrayList(llm.Message)) void {
    if (h.items.len == 0) return;
    const last = h.pop().?;
    turn_history.freeMessage(last, allocator);
}

/// 撤回时把提问里 **粘进来的图**（Ctrl+V 剪贴板图、终端粘的图片文件路径）收回
/// 待提交列表（所有权转移：块里的字节指针清空，freeMessage 不会再释放），重发时
/// 自动重新附上——2026-12-16 审查：此前图随提问一起释放，预填的 占位 还在、
/// 重发时图没了，没有提示。`@图` 的图块（source 是裸路径）不收回：重发时 `@`
/// 会重新读文件，收回来会重复。
///
/// 序号：收回的图追加在列表末尾，新序号未必等于原占位里的（之前 Ctrl-C 丢过
/// 带图的草稿就会错位）——文本里第 j 个 占位 对应第 j 张收回的图，把
/// 「原 N → 新序号」记进 pasted_renum，预填文本按它改写（renumberPasteTokens）。
fn harvestPastedImages(msg: llm.Message) void {
    pasted_renum_n = 0;
    var j: usize = 0;
    const text = if (msg.content.len > 0 and msg.content[0] == .text) msg.content[0].text else "";
    for (@constCast(msg.content)) |*b| {
        if (b.* != .image) continue;
        if (!isPastedImageSource(b.image.source)) continue;
        pasted_images.append(allocator, b.image) catch continue;
        b.image.data = "";
        b.image.source = "";
        if (j < pasted_renum.len) {
            if (nthPasteToken(text, j)) |from| {
                pasted_renum[pasted_renum_n] = .{ from, pasted_images.items.len };
                pasted_renum_n += 1;
            }
        }
        j += 1;
    }
}

/// 粘贴来源的图块：Ctrl+V 的 "clipboard"、终端粘路径的 "pasted:<path>"。
fn isPastedImageSource(source: []const u8) bool {
    return std.mem.eql(u8, source, "clipboard") or std.mem.startsWith(u8, source, "pasted:");
}

/// 粘贴图的占位：`[Image #N]`（2026-12-16 起，Claude Code 同款；此前是 `[图 #N]`）。
/// 旧前缀只认不生成——旧会话撤回的草稿里还有，匹配时不能把它当普通文字。
const PASTE_TOK_PFX = "[Image #";
const PASTE_TOK_OLD_PFX = "[图 #";

const PasteTok = struct { at: usize, v: usize, close: usize };

/// 从 `from` 起找下一个占位（新旧前缀都认），数字后必须紧跟 `]`。
fn nextPasteTok(text: []const u8, from: usize) ?PasteTok {
    var i = from;
    while (true) {
        const n1 = std.mem.indexOfPos(u8, text, i, PASTE_TOK_PFX);
        const n2 = std.mem.indexOfPos(u8, text, i, PASTE_TOK_OLD_PFX);
        const at = if (n1 != null and n2 != null) @min(n1.?, n2.?) else (n1 orelse n2 orelse return null);
        const digits = at + (if (n2 != null and n2.? == at) PASTE_TOK_OLD_PFX.len else PASTE_TOK_PFX.len);
        var k = digits;
        var v: usize = 0;
        while (k < text.len and std.ascii.isDigit(text[k])) : (k += 1) v = v * 10 + (text[k] - '0');
        if (k < text.len and text[k] == ']' and k > digits) return .{ .at = at, .v = v, .close = k };
        i = digits;
    }
}

/// 文本里第 `n` 个（0 起）占位的序号；没有 → null。
fn nthPasteToken(text: []const u8, n: usize) ?usize {
    var seen: usize = 0;
    var i: usize = 0;
    while (nextPasteTok(text, i)) |t| {
        if (seen == n) return t.v;
        seen += 1;
        i = t.close + 1;
    }
    return null;
}

var pasted_renum: [16][2]usize = undefined;
var pasted_renum_n: usize = 0;

/// 按 pasted_renum 改写占位序号；没有要改的就原样返回（不分配）。
fn renumberPasteTokens(text: []const u8) []const u8 {
    if (pasted_renum_n == 0) return text;
    var aw: std.Io.Writer.Allocating = .init(allocator);
    var i: usize = 0;
    while (i < text.len) {
        const t = nextPasteTok(text, i) orelse break;
        var to: ?usize = null;
        for (pasted_renum[0..pasted_renum_n]) |r| {
            if (r[0] == t.v) to = r[1];
        }
        if (to) |tv| {
            aw.writer.writeAll(text[i..t.at]) catch {};
            aw.writer.print("[Image #{d}]", .{tv}) catch {};
            i = t.close + 1;
        } else {
            aw.writer.writeAll(text[i..t.close]) catch {};
            i = t.close;
        }
    }
    if (i < text.len) aw.writer.writeAll(text[i..]) catch {};
    return aw.toOwnedSlice() catch text;
}

/// 摘掉历史末尾紧邻的、重发会再生成的帧。
fn takebackDropRegenerable(h: *std.ArrayList(llm.Message)) void {
    while (h.items.len > 1) {
        const last = h.items[h.items.len - 1];
        if (!frame_mod.isHarnessFrame(last) or !isRegenerableFrame(last.timestamp)) break;
        takebackPopFree(h);
    }
}

/// 整回合撤回到提问（含提问）。回合中注入的后台通知帧保留（挪到末尾）；
/// 回合中追加的补充消息收进 takeback_extras。
fn takebackRewindTurn(h: *std.ArrayList(llm.Message), prompt_idx: usize) void {
    var kept: std.ArrayList(llm.Message) = .empty;
    defer kept.deinit(allocator);
    var i = h.items.len;
    while (i > prompt_idx + 1) {
        i -= 1;
        const m = h.items[i];
        if (frame_mod.isHarnessFrame(m)) {
            // 所有权移交 kept；下面 shrink 时不释放它。
            kept.append(allocator, m) catch {
                turn_history.freeMessage(m, allocator);
            };
            continue;
        }
        if (m.role == .user) {
            for (m.content) |b| {
                if (b != .text) continue;
                if (std.mem.trim(u8, b.text, " \t\r\n").len > 0) {
                    const copy = allocator.dupe(u8, b.text) catch break;
                    takeback_extras.append(allocator, copy) catch {
                        allocator.free(copy);
                    };
                }
                break;
            }
        }
        turn_history.freeMessage(m, allocator);
    }
    harvestPastedImages(h.items[prompt_idx]);
    turn_history.freeMessage(h.items[prompt_idx], allocator);
    h.shrinkRetainingCapacity(prompt_idx);
    var k = kept.items.len;
    while (k > 0) {
        k -= 1; // kept 是从末尾往前收的：倒回去才是原顺序
        const m = kept.items[k];
        h.append(allocator, m) catch {
            turn_history.freeMessage(m, allocator);
        };
    }
    kept.clearRetainingCapacity(); // 所有权已移交 history
    turn_history.repairToolPairing(h, allocator);
}

/// 撤回之后给编辑器预填的文本：原提问 + 收回来的补充消息。返回值借用自
/// last_sent 或 takeback_merged（后者由下一次提交 / 撤回释放）。
fn takebackPrefillText(last_sent: ?[]const u8) ?[]const u8 {
    const base = last_sent orelse return null;
    if (takeback_extras.items.len == 0) {
        if (pasted_renum_n == 0) return base;
        const re = renumberPasteTokens(base);
        if (re.ptr == base.ptr) return base;
        if (takeback_merged) |old| allocator.free(old);
        takeback_merged = @constCast(re);
        return re;
    }
    var aw: std.Io.Writer.Allocating = .init(allocator);
    aw.writer.print("{s}", .{base}) catch {};
    // extras 是从末尾往前收的：倒序才是用户说话的顺序。
    var k = takeback_extras.items.len;
    while (k > 0) {
        k -= 1;
        aw.writer.print("\n\n{s}", .{takeback_extras.items[k]}) catch {};
    }
    takebackFreeExtras();
    var merged = aw.toOwnedSlice() catch return base;
    if (pasted_renum_n > 0) {
        const re = renumberPasteTokens(merged);
        if (re.ptr != merged.ptr) {
            allocator.free(merged);
            merged = @constCast(re);
        }
    }
    if (takeback_merged) |old| allocator.free(old);
    takeback_merged = merged;
    return merged;
}

/// 整回合撤回之后多打的一行提示（文件改动仍在、补充消息已并回输入框）。
fn takebackNote(ow: *std.Io.Writer, merged_extras: bool) void {
    if (!takeback_rewound) return;
    std.Io.Writer.print(ow, "  \x1b[2m[本回合已经执行的操作不随撤回撤销——改过的文件可用 /rewind 回滚{s}]\x1b[0m\n", .{
        if (merged_extras) "；回合中追加的消息已并回输入框" else "",
    }) catch {};
}

// Agent-loop cap lives in settings.agent_loop_limit (default 50, clamp
// 1..200) — see the turn loop's max_agent_iters.
pub const MAX_CONTEXT_TOKENS: u32 = 128_000;

/// 提示符百分比标红的水位（2026-12-17，用户定 80%）：压缩梯子 75% 起压
/// （turn/history.zig COMPACT_ONSET），压前没有别的征兆——≥ 这个值把 [NN%]
/// 染红。高于起压线 5 个点是用户口径：回合末尾停在 75–80% 的会话，下一条
/// 消息会在没有标红的情况下压缩。
pub const CONTEXT_WARN_PCT: u32 = 80;

/// Code-change diff preview (TUI) — see renderCodeDiff. Cap one edit's
/// block at 15 rows × 110 display columns so a big rewrite can't flood
/// the screen; oversized files skip the preview instead of diffing them.
/// v0.7.5 (user call): show the WHOLE diff — no folding. The cap only
/// guards pathological sizes (a 1000-line generated blob would flood the
/// screen past any usefulness).
const DIFF_READ_CAP: usize = 1024 * 1024; // diff-size consts moved to turn/tools.zig

/// Baseline fingerprint of all settings files, refreshed by (a) startup,
/// (b) every own-save (autoSaveSettings, /mode, model picker). When a prompt
/// observes a different fingerprint, the file was edited externally → reload.
pub var settings_fp_baseline: u64 = 0;

/// Ctrl+T 输出风格 toggle 的接线上下文：on_style_toggle 是无参回调
/// （与 on_verbose_toggle 同形），只能经模块级取 run() 的常驻局部。
/// 主循环开始前赋值；回调仅在按键时解引用，彼时必然已就绪。
const StyleToggleCtx = struct {
    switcher: *ModelSwitcher,
    applied_prompt_setting: *?[]const u8,
    applied_output_style: *[]const u8,
    sys_prompt_owned: *?[]u8,
    sys_prompt: *[]const u8,
    history: *std.ArrayList(llm.Message),
    io: std.Io,
};
var style_toggle_ctx: ?StyleToggleCtx = null;

/// Ctrl+O 回溯展开（2026-12-09 一期）的接线上下文：on_verbose_expand 是
/// 无参回调，经模块级取 run() 的转写 writer（同 style_toggle_ctx 契约）。
const VerboseExpandCtx = struct {
    ow: *std.Io.Writer,
    fw: *std.Io.File.Writer,
};
var verbose_expand_ctx: ?VerboseExpandCtx = null;

/// 离开 key 档时补打的输出条数上限：一批工具通常 1–5 个，3 条够看清
/// 「刚才那步做了什么」，又不至于把刚静下来的屏幕再刷一遍；要全文走 /last。
const EXPAND_HIDDEN_MAX: usize = 3;

/// Ctrl+O 切档反馈行之后调用：把 key 档期间被藏起来、且还没展开过的
/// 工具输出按**当前档位**补打（旧→新，最多 EXPAND_HIDDEN_MAX 条）。
/// 此前 Ctrl+O 只影响后续输出——用户「现在就想看刚才那条」时按了
/// 没反应，唯一出路 /last 又是命令、回合中要排队。记账在
/// turn/tools.zig 的 LastTools（markHidden / hiddenRefs）；没有待展开
/// 的就是 no-op。转写里补打，不动历史（模型侧一直拿的是完整结果）。
fn expandHiddenOutputs(ow: *std.Io.Writer) void {
    var refs: [EXPAND_HIDDEN_MAX]turn_tools.LastTools.HiddenRef = undefined;
    const got = turn_tools.LastTools.hiddenRefs(&refs);
    if (got.len == 0) return;
    var i = got.len;
    while (i > 0) {
        i -= 1;
        const r = got[i];
        std.Io.Writer.print(ow, "  \x1b[2m↳ 展开 /last {d}：{s}\x1b[0m\n", .{ r.n, r.name }) catch {};
        turn_tools.printToolBody(ow, r.output, null);
    }
    // 只清展开过的：超过上限的那几条留着，下次离开 key 档接着补。
    turn_tools.LastTools.clearHiddenRefs(got);
}

/// 回合中的命令排空（2026-12-09 一期；2026-12-10 二期加 `gap`）。
/// `gap = true`：轮间安全点——工具批次收尾后、下一次 LLM 请求前（没有流
/// 在飞、history 一致、没有工具在跑），取 slash_commands.Midturn 分到
/// instant / display / settings 的全部命令。
/// `gap = false`：工具阶段按键循环的每一圈——只取 **instant** 类（只读且
/// 只碰内存/文件：/help /stats /trace /history /tasks /last /tools /context
/// /version /skills /terminal-setup）。此时工具在工作线程上跑，主线程空闲；
/// 即时类命令与工具不共享状态，也不开菜单（读数据库的 /knowledge、开面板
/// 的 /bg 归 display，只到轮间）。两条路径里动会话的命令都等回合结束。
/// 执行方式照搬 turn/ask.zig 的 y/N 门：先取下 live region（命令的
/// 输出与菜单都按提示符态打印），跑完再把 region 挂回去——不重挂的话
/// 之后整轮的 regionStatus 都是空操作（error_recovery.zig 的死代码
/// 注释记着这个坑）。命令出错只打印，不中断回合。每条命令执行前在转写
/// 里留一行「↳ 轮间执行 /xxx」——它和上一条工具输出隔着别的行，没有这行
/// 就不知道下面那段输出是谁产生的。
fn runMidturnCommands(ctx: *dispatch_mod.ReplCtx, w: *std.Io.Writer, gap: bool) void {
    const tag: []const u8 = if (gap) "轮间执行" else "立即执行";
    while (lineinput.queuedTakeRunnable(gap)) |cmd| {
        // 队列排空即压缩，槽位随后失效——先 dupe。槽位在 take 时已标记
        // 消费：dupe 失败必须如实说一声，否则这条命令「被取走却没执行」
        // 且无人知道（审查 F2；仅内存不足会走到这里）。
        const c = allocator.dupe(u8, cmd) catch {
            std.Io.Writer.print(ctx.ow, "  \x1b[2m[{s} 未能执行（内存不足），请重新输入]\x1b[0m\n", .{cmd}) catch {};
            std.Io.File.Writer.flush(ctx.file_writer) catch {};
            continue;
        };
        defer allocator.free(c);
        // 排队时有没有回显过：turn/stream.zig 在每次生成开始前用 null
        // writer 预排空上一窗口积压的按键，那条路径入队的命令没有排队回显
        //（queued_echoed=false，靠消费时补）——这里就是它的消费点。
        const echoed = lineinput.last_take_echoed;
        if (lineinput.regionUp()) lineinput.regionEnd(w);
        if (!echoed) lineinput.echoCommittedDirect(w, c);
        std.Io.Writer.print(ctx.ow, "  \x1b[2m↳ {s} {s}\x1b[0m\n", .{ tag, c }) catch {};
        std.Io.File.Writer.flush(ctx.file_writer) catch {};
        const dres = dispatch_mod.dispatchSlash(ctx, c) catch |err| blk: {
            std.Io.Writer.print(ctx.ow, "  [命令 {s} 执行失败: {}]\n", .{ c, err }) catch {};
            break :blk dispatch_mod.DispatchOutcome.handled;
        };
        // 目录里的命令除 /quit 都返回 .handled，而 /quit 是 wait 类、到不了
        // 这里；真遇到别的结果如实说明，按「回合结束后再说」处理。
        if (dres != .handled) {
            // 它已经出队，不会在回合结束后自动重跑——如实说明。
            std.Io.Writer.print(ctx.ow, "  \x1b[2m[{s} 没有被完整处理，需要的话请重新输入]\x1b[0m\n", .{c}) catch {};
        }
        if (!lineinput.regionUp()) lineinput.regionBegin(w, "⏳ 命令已执行 · 继续回合 · Esc 中断 · Enter 排队");
        std.Io.File.Writer.flush(ctx.file_writer) catch {};
    }
}

/// 输入区目录标签：上一级/当前两级（"proj/agent"）。根路径/盘根（"/"、
/// "C:\"）取不到两级 → 空串 = 纯横线；分隔符兼容 Windows 的 '\'。
/// 结果写入 out（放不下退化到当前级），调用方同步交给 regionDirSet
/// 拷走。
fn shortDirLabel(out: []u8, cwd: []const u8) []const u8 {
    const sep = if (std.mem.lastIndexOfScalar(u8, cwd, '/')) |i| i else blk: {
        const wi = std.mem.lastIndexOfScalar(u8, cwd, '\\') orelse return cwd;
        break :blk wi;
    };
    const cur = cwd[sep + 1 ..];
    const parent_part = cwd[0..sep];
    const psep = if (std.mem.lastIndexOfScalar(u8, parent_part, '/')) |i| i else blk: {
        const wi = std.mem.lastIndexOfScalar(u8, parent_part, '\\') orelse return cur;
        break :blk wi;
    };
    const parent = parent_part[psep + 1 ..];
    return std.mem.print(out, "{s}/{s}", .{ parent, cur }) catch cur;
}

/// 退避等待（429/网络类自动重试之间）：200ms 一片，Esc/Ctrl-C 立即中止
/// （返回 true）。2026-12-06 之前这里是裸 sleepMs——账户并发占满时网关
/// 要等到"别的请求跑完"（几十秒），退避随之变长，期间既看不到状态、
/// 也取消不了。等待期终端进 raw：编辑键由编辑器泵消费，不泄漏给 shell。
/// 2026-12-09：等待期状态行实时刷新（剩余秒数 + spinner 帧）——最长
/// 60s 的退避此前是全屏幕静止，用户无从区分"在等"和"卡死"（TODO P45
/// 登记「退避等待期间状态行不走」即此）。regionStatus 与流式 tick 同一
/// 通道，回合 region 此时仍在（streamComplete 的错误返回不拆 region）。
fn waitInterruptible(ms: u32, label: []const u8, r: ?*std.Io.Reader, w: *std.Io.Writer, fw: *std.Io.File.Writer) bool {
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

/// 一次请求的尾注文本：代码上下文/相关记忆（overlay_text，借用）+ 会话笔记
/// （每次现取——回合中途写的笔记下一个请求就要可见）+ 可选的思考提醒
/// （note，llm/effort.zig 的护栏，排在最后，正文在这里现写）。alloc 持有；
/// 三者皆无 → null。内存不足一律降级（少一段尾注），不让回合因此失败。
fn buildIterTail(alloc: std.mem.Allocator, overlay_text: ?[]const u8, note: ?effort_mod.TailNote) !?[]u8 {
    var base: ?[]u8 = null;
    errdefer if (base) |b| alloc.free(b);
    if (session_notes_mod.overlayText(alloc)) |fresh_notes| {
        if (overlay_text) |ot| {
            if (alloc.print("{s}\n{s}", .{ ot, fresh_notes })) |joined| {
                base = joined;
                alloc.free(fresh_notes);
            } else |_| {
                // 拼接失败（OOM）：保住代码上下文，这一迭代丢笔记。
                alloc.free(fresh_notes);
                base = alloc.dupe(u8, ot) catch null;
            }
        } else {
            base = fresh_notes;
        }
    } else if (overlay_text) |ot| {
        base = alloc.dupe(u8, ot) catch null;
    }
    const n = note orelse return base;
    var note_buf: [effort_mod.NUDGE_MAX_BYTES]u8 = undefined;
    const reminder = effort_mod.writeNote(&note_buf, n);
    // OOM：保住已有的尾注，这一次请求不带提醒（下次请求会重新判定）。
    const joined = alloc.print("{s}{s}{s}", .{ base orelse "", if (base != null) "\n\n" else "", reminder }) catch return base;
    if (base) |b| alloc.free(b);
    return joined;
}

/// ziv.md hot reload: refresh both layers and swap/append/remove the
/// rules block in history[0]. Returns true when anything changed. The
/// swap can legitimately fail (e.g. /clear rebuilt the system message and
/// dropped the block) — that path degrades to append, self-healing.
pub fn reloadRulesBlock(
    history: *std.ArrayList(llm.Message),
    rules_state: *rules_mod.RulesState,
    rules_text: *?[]u8,
    alloc: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
) bool {
    rules_mod.freeRulesState(alloc, rules_state);
    rules_state.* = rules_mod.loadStartup(alloc, io, false); // never generates on reload
    const fresh = rules_mod.buildBlockText(alloc, rules_state);
    if (fresh) |nt| {
        if (rules_text.*) |ot| {
            if (turn_history.swapMemoryBlockText(history, alloc, ot, nt)) {
                alloc.free(ot);
                rules_text.* = nt;
            } else if (turn_history.appendSystemBlock(history, alloc, nt)) {
                alloc.free(ot);
                rules_text.* = nt;
            } else {
                alloc.free(nt); // block update failed; old text stays for the next tick
            }
        } else if (turn_history.appendSystemBlock(history, alloc, nt)) {
            rules_text.* = nt;
        } else {
            alloc.free(nt);
        }
        if (rules_text.* != null and rules_text.*.?.ptr == nt.ptr) {
            std.Io.Writer.print(w, "  [ziv.md 已重载 · ~{d} tokens]\n", .{tokens_mod.estimateTokens(nt)}) catch {};
            std.Io.File.Writer.flush(file_writer) catch {};
            return true;
        }
        return false;
    }
    // New content empty: drop the block if one exists.
    if (rules_text.*) |ot| {
        // 摘不掉（内存不足）就留着文本和槽位，别在 system 消息里留悬空块
        // （第三轮复审 n-3）。
        if (turn_history.dropSystemBlock(history, alloc, @constCast(ot))) rules_text.* = null;
        std.Io.Writer.print(w, "  [ziv.md 已移除（内容为空/文件删除）]\n", .{}) catch {};
        std.Io.File.Writer.flush(file_writer) catch {};
        return true;
    }
    return false;
}

/// F1（2026-11-15）：代码上下文尾注的固定前缀——显式声明"这是当前问题
/// 的参照材料，不是新请求"，防止模型把尾随的 user 消息当成新指令作答。
const code_context_wrap_prefix = "Reference context for the current question (from the workspace index — not a new request):\n";

/// F1：请求消息 = 稳定历史 + 可选的临时尾消息。块文本由会话态
/// `code_block` 拥有（跨回合存活）；这里只分配消息数组与块数组，由
/// freeCodeContextOverlay 成对释放。时间戳取回合固定值——回合内多次
/// 迭代的请求字节完全一致，网关前缀缓存全程保留。
fn codeContextOverlay(
    alloc: std.mem.Allocator,
    history_items: []const llm.Message,
    block_text: ?[]const u8,
    ts: i64,
) !?[]llm.Message {
    const bt = block_text orelse return null;
    const blocks = try alloc.alloc(llm.ContentBlock, 1);
    errdefer alloc.free(blocks);
    blocks[0] = .{ .text = bt };
    const arr = try alloc.alloc(llm.Message, history_items.len + 1);
    errdefer alloc.free(arr);
    @memcpy(arr[0..history_items.len], history_items);
    arr[history_items.len] = .{ .role = .user, .content = blocks, .timestamp = ts };
    return arr;
}

fn freeCodeContextOverlay(alloc: std.mem.Allocator, overlay: []llm.Message) void {
    if (overlay.len == 0) return;
    alloc.free(@constCast(overlay[overlay.len - 1].content));
    alloc.free(overlay);
}

/// F2②（2026-11-15）：settings.context_window > 0 时优先于静态表。静态
/// 表（provider.contextEstimate）对表外模型一律按 32K 算（真窗口更大
/// → 过早压缩、摘要套摘要信息衰减），对表内但实际窗口更小的变体会撞
/// 400——用户显式配置的窗口永远最准。显示与梯子共用此口径。
/// pub（2026-11-27）：/context 的显示也走它——此前 /context 按写死的 128K
/// 算占用，和提示符里的百分比、压缩梯子两套口径。
pub fn effectiveContextCeiling(switcher: *ModelSwitcher) u32 {
    return llm.provider.effectiveContextWindow(switcher.modelName(), switcher.backend, switcher.settings.context_window);
}

/// 记忆块注入（2026-11-27 记忆修复批次 #8）。取最近 1000 条做候选，按
/// "0.5×e 衰减 + 0.5×与锚点的余弦"排序（injection.buildMemoryBlockTracked），
/// 预算内拼成一块追加到 system 消息末尾；入选条目全部续期（touch）。
/// 返回注入条数（0 = 库空，或预算一条都放不下）。
///
/// 排序、预算、行格式都没变，变的只是**时机**和**锚点**：原先启动时建块、
/// 锚点是"最近更新的一条记忆"（代理）；现在推迟到第一条真实消息——
///   ① 锚点就是这条消息；
///   ② 上次会话的延迟提取在启动时后台起跑，这时多半已落库；
///   ③ 只敲命令就退出的会话不白注入；/clear 之后下一条消息重新注入
///      （原先 /clear 之后整个进程都没有记忆）。
/// 块追加在 system 消息末尾，此时本会话还没发过任何请求，前缀缓存无代价。
fn injectMemoryBlock(
    ms: *memory_mod.MemorySystem,
    switcher: *ModelSwitcher,
    history: *std.ArrayList(llm.Message),
    memory_block: *?[]u8,
    injected_count: *usize,
    block_ids: *std.ArrayList([16]u8),
    anchor: ?[]const f32,
    alloc: std.mem.Allocator,
) usize {
    var rows_arena = std.heap.ArenaAllocator.init(alloc);
    defer rows_arena.deinit();
    // 候选池 1000 而不是 20：排序只能重排 SQL 返回的行，LIMIT 太小会把
    // 更老但更有价值的记忆挡在排序之前。行分配在 arena 上，一次 reset 回收。
    // 两层一起取（续批 #21）：项目层最近 1000 条 + 用户层全量。
    const entries = ms.retrieveTiersArena(rows_arena.allocator(), 1000) catch return 0;
    // T1.2：预算按当前模型的窗口缩放（8K→x0.66 … 128K→x1.66）。
    const ctx_est = llm.provider.contextEstimate(switcher.modelName(), switcher.backend);
    const eff_budget = injection_mod.effectiveBudget(switcher.settings.memory_budget_tokens, ctx_est);
    var touched: std.ArrayList([16]u8) = .empty;
    defer touched.deinit(alloc);
    const block_opt = injection_mod.buildMemoryBlockTracked(alloc, entries, eff_budget, anchor, &touched) catch return 0;
    const block = block_opt orelse return 0;
    if (!turn_history.appendSystemBlock(history, alloc, block.text)) {
        alloc.free(block.text);
        return 0;
    }
    memory_block.* = block.text;
    // 如实计数：装进预算的条数，不是候选池大小。
    injected_count.* = block.included;
    for (touched.items) |id| {
        // 注入即续期：清理任务以"30 天没更新"为候选，在用的记忆要留在口径外。
        ms.touchAmong(entries, id);
        block_ids.append(alloc, id) catch {};
    }
    logger.info("memory: injected {d} entries (anchored on the first message)", .{block.included});
    return block.included;
}

/// 记忆块重排：按当前库重排 system 消息上的记忆块。两个触发方共用——话题
/// 漂移（T1.3）与「上次会话的提取刚落库」（2026-12-10）。块建在首条消息时，
/// 而延迟档的后台提取多半在那之后才入库：新事实此前只能靠每回合的尾注
/// （词面余弦 ≥ 0.20、最多 4 条）露面，单轮会话里完全看不到。
/// 成功返回 true；块文本与续期清单的归属同 injectMemoryBlock。
fn reRankMemoryBlock(
    ms: *memory_mod.MemorySystem,
    switcher: *ModelSwitcher,
    history: *std.ArrayList(llm.Message),
    memory_block: *?[]u8,
    injected_count: *usize,
    block_ids: *std.ArrayList([16]u8),
    anchor: []const f32,
    alloc: std.mem.Allocator,
) bool {
    var rows_arena = std.heap.ArenaAllocator.init(alloc);
    defer rows_arena.deinit();
    const entries = ms.retrieveTiersArena(rows_arena.allocator(), 1000) catch return false;
    const ctx_est = llm.provider.contextEstimate(switcher.modelName(), switcher.backend);
    const eff_budget = injection_mod.effectiveBudget(switcher.settings.memory_budget_tokens, ctx_est);
    // 入选条目同步续期并顶替去重清单（#7/#10）。
    var touched: std.ArrayList([16]u8) = .empty;
    defer touched.deinit(alloc);
    const nb = injection_mod.buildMemoryBlockTracked(alloc, entries, eff_budget, anchor, &touched) catch return false;
    const blk = nb orelse return false;
    if (!turn_history.swapMemoryBlockText(history, alloc, memory_block.*.?, blk.text)) {
        alloc.free(blk.text); // no block matched: don't leak
        return false;
    }
    alloc.free(memory_block.*.?);
    memory_block.* = blk.text;
    injected_count.* = blk.included;
    block_ids.clearRetainingCapacity();
    for (touched.items) |id| {
        ms.touchAmong(entries, id);
        block_ids.append(alloc, id) catch {};
    }
    return true;
}

pub fn run(io: std.Io, stdin_file: std.Io.File, stdout_file: std.Io.File) !void {
    // Windows one-shot: VT output + UTF-8 console CP (posix no-op).
    termio.init();
    // Terminal-write serialization needs the Io instance (std.Io.Mutex
    // lock/unlock take it) — inject before any region call below.
    lineinput.setIo(io);
    // SESSION-scoped raw mode (2026-11-06): raw used to be entered per
    // readLine call, so the tty sat in cooked+echo for every entire TURN —
    // the line discipline echoed mid-turn keystrokes as ^[[C/^R garbage
    // and line-buffered input away from the editor. One guard for the
    // whole session; every exit path restores via defer, crashes via the
    // guard's INT/TERM signal restore. Mid-turn y/N gates temporarily go
    // cooked (menu.CookedGuard) around their reads.
    var tty_guard = menu.RawGuard{};
    tty_guard.enterNoSig();
    // 正常退出在收尾一开始就把终端还给 shell（releaseSessionTty，2026-12-10，
    // 函数末尾显式调用）；它同时挂成 defer（见下）——run 里有两处提前 `return`
    // 不经过函数末尾（读输入出错、Ctrl-D / 双击 Ctrl-C 退出），此前只靠这两个
    // 兜底 defer（pop + 一次性清队列，没有沉降、没有后续清队列），
    // Herdr 里双击 Ctrl-C 退出后 shell 上的 `9;5u9;5u` 即此（2026-12-17 pty
    // 实测：该路径 pop→exit 仅 8 ms，pop 后到达的 CSI-u 原样漏）。
    var tty_released = false;
    defer if (!tty_released) tty_guard.restore();
    lineinput.setSessionGuard(&tty_guard);
    // SESSION-scoped keyboard protocols (2026-11-12): bracketed paste +
    // kitty disambiguate + xterm modifyOtherKeys level 1. Pushed for the
    // WHOLE session (not per-readLine — that left every mid-turn keystroke
    // without them: Shift+Enter degraded to Enter = queue, pastes lost
    // their 200~ wrapper = no folding). modifyOtherKeys L1 is what makes
    // Shift+Enter/Ctrl+Enter arrive as CSI 13;2u/13;5u on xterm-family
    // terminals (VS Code, Windows Terminal, VTE) — level 1 on purpose:
    // it only re-encodes MODIFIED well-known keys, never plain letters,
    // so Alt+letter etc. keep their legacy encodings. macOS Terminal.app
    // honors none of these — the \`+Enter / Ctrl+J / Option+Enter
    // fallbacks remain. Popped on every normal exit path (defer); a hard
    // crash leaks the modes like mouse mode did — cosmetic, terminal
    // reset clears it.
    if (tty_guard.active) {
        termio.writeProtocol(true); // push bracketed paste + kitty + modifyOtherKeys
    }
    defer if (tty_guard.active and !tty_released) {
        termio.writeProtocol(false); // pop: terminal left as found
        termio.discardPendingInput(); // 丢队列残留：旧协议编码的按键（9;5u 类）不得泄漏给 shell
    };
    // P3c: Ctrl+O cycles tool-output display level (prompt AND mid-turn).
    // 2026-12-09 两态升三态（用户诉求"关=只看关键链路"）：full → brief →
    // key 循环。切档即写盘（settings.tool_output_display），重启不回落；
    // 复用 style_toggle_ctx 拿 switcher/io（与 Ctrl+T 同一"ctx 在主循环前
    // 落地、回调只在按键时解引用"契约——此处 on_verbose_toggle 的装配点
    // 早于 ctx 赋值，按键只会发生在 readLine 内，彼时必然已就绪）。
    lineinput.on_verbose_toggle = struct {
        fn cb() []const u8 {
            const next: turn_tools.DisplayLevel = switch (turn_tools.displayLevel()) {
                .full => .brief,
                .brief => .key,
                .key => .full,
            };
            turn_tools.tool_display.store(@backingInt(next), .monotonic);
            const label: []const u8 = switch (next) {
                .full => "\x1b[2m[工具输出: 全量——完整过程（Ctrl+O 切简要）]\x1b[0m",
                .brief => "\x1b[2m[工具输出: 简要——长输出只出前 3 行（Ctrl+O 切关键链路）]\x1b[0m",
                .key => "\x1b[2m[工具输出: 关键链路——只留工具头与状态行（Ctrl+O 切全量）]\x1b[0m",
            };
            if (style_toggle_ctx) |c| {
                c.switcher.settings.tool_output_display = turn_tools.displayLevelName(next);
                config_mod.saveSettings(&c.switcher.settings, allocator, c.io) catch |e| {
                    logger.warning("display-level save failed: {}", .{e});
                    return label;
                };
                // Own save — keep the hot-reload baseline in step (same as
                // autoSaveSettings), or the next prompt would "reload" it.
                settings_fp_baseline = config_mod.settingsFingerprint(allocator, c.io);
            }
            return label;
        }
    }.cb; // Ctrl-Z manual suspend needs it
    // Ctrl+T toggles output style (default ↔ concise), prompt AND
    // mid-turn — mirror of Ctrl+O's wiring above. Style settings live in
    // the ModelSwitcher the ctx points at; ctx lands before the main
    // loop (vars must exist first), and the callback only fires on a
    // keypress inside readLine — never before.
    lineinput.on_style_toggle = struct {
        fn cb() []const u8 {
            const c = style_toggle_ctx orelse return "\x1b[2m[风格切换未就绪]\x1b[0m";
            const next: []const u8 = if (std.mem.eql(u8, c.switcher.settings.output_style, system_prompt_mod.STYLE_CONCISE))
                system_prompt_mod.STYLE_DEFAULT
            else
                system_prompt_mod.STYLE_CONCISE;
            dispatch_mod.applyOutputStyle(c.switcher, c.applied_prompt_setting, c.applied_output_style, c.sys_prompt_owned, c.sys_prompt, c.history, allocator, c.io, next) catch |e| {
                logger.warning("style toggle failed: {}", .{e});
                return "\x1b[2m[风格切换失败（详见日志）]\x1b[0m";
            };
            return if (std.mem.eql(u8, next, system_prompt_mod.STYLE_CONCISE))
                "\x1b[2m[输出风格: concise——结果优先，省略开场白/过程/复述（Ctrl+T 切回）]\x1b[0m"
            else
                "\x1b[2m[输出风格: default——完整叙述（Ctrl+T 切 concise）]\x1b[0m";
        }
    }.cb;
    // Ctrl+V 粘图的回调：按键只在 readLine 里触发，那时 paste_ctx 已就绪。
    lineinput.on_paste_image = onPasteImage;
    lineinput.on_paste_text = onPastedText;
    // Writer setup
    var write_buf: [4096]u8 = undefined;
    var file_writer = std.Io.File.Writer.initStreaming(stdout_file, io, &write_buf);
    const w = &file_writer.interface;
    // 退出归还终端挂成 defer（2026-12-17）：run 里两处提前 `return`（读输入出错、
    // Ctrl-D / 双击 Ctrl-C 退出）不经过函数末尾的显式调用。在 tty_guard 那两个
    // 兜底 defer 与 file_writer 之后声明 → 离开作用域时先于它们执行，兜底被
    // `tty_released` 短路（否则双重 pop，会连带弹掉终端里更早的协议栈条目）。
    defer releaseSessionTty(&tty_guard, &file_writer, &tty_released);
    // Turn-body transcript writer (P0-b mechanism): funnels every business
    // print through the live-region protocol — line-atomic ABOVE the
    // region while it is up, verbatim passthrough while it is down. A
    // direct write over the persistent input row (the diff-preview bug
    // class) becomes impossible; the region MECHANICS calls
    // (regionBegin/End/Freeze/Status, editorLiveKey) keep using `w`.
    var region_wr = lineinput.RegionWriter{ .real = w, .table_alloc = allocator };
    const ow = &region_wr.interface;
    // Ctrl+O 的回溯展开（2026-12-09 一期）：lineinput 打完切档反馈行后调它。
    verbose_expand_ctx = .{ .ow = ow, .fw = &file_writer };
    lineinput.on_verbose_expand = struct {
        fn cb() void {
            const x = verbose_expand_ctx orelse return;
            expandHiddenOutputs(x.ow);
            std.Io.File.Writer.flush(x.fw) catch {};
        }
    }.cb;

    // Reader setup
    var read_buf: [4096]u8 = undefined;
    var file_reader = std.Io.File.Reader.init(stdin_file, io, &read_buf);
    const r = &file_reader.interface;

    // Load settings
    const settings = config_mod.loadSettings(allocator, io) catch config_mod.Settings{};
    // 损坏的配置文件（2026-12-14，TODO P60 B6）：此前读不出来 / 解析不了的
    // settings 文件被静默整份忽略——里面的拒绝规则、询问规则、钩子全部不生效，
    // 没有任何提示。现在：醒目提示 + 挪成 .broken 备份（放在基线之前——挪完
    // 指纹才不会在第一个提示符触发一次假的热重载）；交互会话另按只读启动（见
    // current_mode 之后）。
    var forced_readonly = false;
    {
        const broken = config_mod.brokenSettingsFiles();
        if (broken.len > 0) {
            forced_readonly = true;
            for (broken) |bf| {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 配置文件 {s} {s}——本次启动没有应用它里面的任何设置（权限规则 / 钩子 / 模型等）。\x1b[0m\n", .{ bf.path, config_mod.brokenKindLabel(bf.kind) }) catch {};
            }
            if (config_mod.quarantineBrokenSettings(allocator, io) == broken.len) {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 已把它挪成 .broken 备份（同名已存在时带时间后缀）：照备份修好、改回原名后重启即恢复。\x1b[0m\n", .{}) catch {};
            } else {
                std.Io.Writer.print(w, "  \x1b[33m⚠ 有没能挪走的（读不出来 / 刚被改动 / 目录只读）：它们还在原地，下次启动仍会报。\x1b[0m\n", .{}) catch {};
            }
        }
    }

    // Initialize model switcher
    var switcher = ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    // Session state
    var current_mode: auth.PermissionMode = switcher.settings.permission_mode;
    // 配置损坏的会话按只读启动（TODO P60 B6）：原本该生效的规则不在了，先别让
    // 它改东西。只动运行时（不写回设置）；用户 /mode 显式切换后不再强留。
    if (forced_readonly) {
        std.Io.Writer.print(w, "  \x1b[33m⚠ 本次会话按只读（plan）启动；确要写操作请 /mode 切换。\x1b[0m\n", .{}) catch {};
        current_mode = .plan;
    }
    settings_fp_baseline = config_mod.settingsFingerprint(allocator, io);
    var log = op_log.OperationLog.init(allocator);
    defer log.deinit();
    // Process-wide FileRead cache (repeat reads of unchanged files skip IO
    // and re-formatting); freshness is validated per read via stat.
    file_cache_mod.globalInit(allocator);
    defer file_cache_mod.deinitGlobal();
    // 项目根锚定：main.zig 已在横幅处初始化（含继承提示）；此处幂等兜底
    // （直接单测调用 repl.run 的形态）。
    if (zivroot.rootLen() == 0) zivroot.init(io);
    // T1(2026-11-22):traces 存量清理——每回合一文件默认开,只增不删
    // 是长期运行的唯一无界磁盘增长点;启动清一次,回合尾写后再清增量。
    {
        var prb: [std.fs.max_path_bytes]u8 = undefined;
        const n = decision_trace.pruneTraces(io, zivroot.sub(&prb, "traces"), decision_trace.TRACES_KEEP, allocator);
        if (n > 0) logger.info("traces pruned {d} (keep {d})", .{ n, decision_trace.TRACES_KEEP });
    }
    // T1.1 通知收件箱在启动期初始化——后续 waiter 线程的 pushNote 无
    // 惰性 init 竞争窗口。
    attachment.ensureInit();
    var fhist_buf: [std.fs.max_path_bytes]u8 = undefined;
    var fhist = file_history.FileHistoryState.init(allocator, try allocator.dupe(u8, zivroot.sub(&fhist_buf, "checkpoints")));
    // The /config snapshot cap used to be write-only — the state hardcoded
    // 100 and nothing read the setting.
    fhist.max_snapshots = switcher.settings.max_snapshots;
    defer fhist.deinit();
    var rollback_engine = rollback_mod.RollbackEngine.init(allocator, &fhist, &log);
    var message_count: usize = 0;

    // ──── Conversation history ────
    var history = std.ArrayList(llm.Message).empty;
    defer history.deinit(allocator);
    // Rewind-on-recall callback (2026-11-13, CC v2.1.73 parity): ↑ / Esc
    // taking back the newest unanswered message also removes it from the
    // conversation — restore-and-rewind in one step, no resubmit dupes.
    lineinput.takeback_ctx = @ptrCast(&history);
    lineinput.on_takeback = struct {
        fn cb(ctx: ?*anyopaque) void {
            const h: *std.ArrayList(llm.Message) = @ptrCast(@alignCast(ctx orelse return));
            if (h.items.len == 0) return;
            takebackFreeExtras();
            takeback_rewound = false;
            // 本回合的提问（见 takeback_log 处的说明）。
            var prompt_idx: ?usize = null;
            var i = h.items.len;
            while (i > 1) {
                i -= 1;
                if (h.items[i].is_prompt) {
                    prompt_idx = i;
                    break;
                }
            }
            var prompt_ts: i64 = 0;
            if (prompt_idx) |pi| {
                prompt_ts = h.items[pi].timestamp;
                if (h.items.len - 1 == pi) {
                    harvestPastedImages(h.items[h.items.len - 1]);
                    takebackPopFree(h); // 提问还没被回答：只弹它
                } else {
                    takebackRewindTurn(h, pi);
                    takeback_rewound = true;
                }
            } else {
                // 没有标记的历史（不该出现）：退回旧行为——末尾是 user 才弹。
                const last = h.items[h.items.len - 1];
                if (last.role != .user) return;
                prompt_ts = last.timestamp;
                takebackPopFree(h);
            }
            takebackDropRegenerable(h);
            // 这条消息被撤走了：它里面立的规矩一并作废（否则用户取回、删掉
            // 那句话重发之后，旧规矩还在往子代理那里送）。mem_sys 在回调定义
            // 之后才建，所以经进程级的指针拿（2026-12-11 审查）。
            if (takeback_mem) |ms| _ = ms.dropSessionRulesFrom(prompt_ts);
            // 整回合撤回改写了历史：这一回合的回滚点此后只回滚文件（epoch
            // 与 /undo 同口径）。
            if (takeback_rewound) {
                if (takeback_log) |lg| lg.bumpEpoch();
            }
        }
    }.cb;

    // ──── Persistent memory (episodic tier, cross-session) ────
    var injected_count: usize = 0;
    var dotziv_buf: [std.fs.max_path_bytes]u8 = undefined;
    std.Io.Dir.cwd().createDirPath(io, zivroot.sub(&dotziv_buf, ".")) catch {};
    // Persistent diagnostics: the interactive-stderr mute hides every log
    // line in TUI mode, so gateway failures used to leave no trail at all.
    var logs_buf: [std.fs.max_path_bytes]u8 = undefined;
    logger.setLogFile(io, zivroot.sub(&logs_buf, "logs"));
    var mem_db: ?database_mod.Database = blk: {
        var memdb_buf: [std.fs.max_path_bytes]u8 = undefined;
        var db = database_mod.Database.init(allocator, zivroot.sub(&memdb_buf, "memory.db")) catch break :blk null;
        db.runMigrations() catch {
            // 并发启动的另一窗口可能正持写锁跑同一段迁移（图去重是
            // BEGIN IMMEDIATE 的全表事务，大图上能超过 2s 的 busy_timeout）：
            // 稍候重试一次再放弃——迁移失败 = 本会话记忆整体静默禁用，
            // 代价不成比例（2026-12-20）。迁移本身幂等，重跑无害。
            util_time.sleepMs(1500);
            db.runMigrations() catch {
                logger.warning("memory: migrations failed (still busy after retry), memory disabled", .{});
                db.deinit();
                break :blk null;
            };
        };
        break :blk db;
    };
    defer if (mem_db) |*db| db.deinit();
    // 用户层记忆库（2026-11-27 续批 #21）：跨项目的偏好放用户数据目录，与
    // 各项目的库分开。打不开（没有 HOME、目录只读）就是没有用户层——一切
    // 照旧只写项目层。声明在 mem_sys 之前：defer 后进先出，mem_sys 先释放
    // 语句缓存，库后关。
    var user_db: ?database_mod.Database = blk: {
        const dir = system_dirs_mod.dataDir(allocator) catch break :blk null;
        defer allocator.free(dir);
        system_dirs_mod.ensureDir(dir, io) catch break :blk null;
        const path = std.fs.path.join(allocator, &.{ dir, "memory.db" }) catch break :blk null;
        defer allocator.free(path);
        var db = database_mod.Database.init(allocator, path) catch break :blk null;
        db.runMigrations() catch {
            // 同上（2026-12-20）：先重试一次再弃用这一层。
            util_time.sleepMs(1500);
            db.runMigrations() catch {
                logger.warning("memory: user-tier migrations failed (still busy after retry), user tier disabled", .{});
                db.deinit();
                break :blk null;
            };
        };
        break :blk db;
    };
    defer if (user_db) |*db| db.deinit();
    // P3 session persistence: every turn boundary flushes new history into
    // .ziv/sessions.db; /resume brings a past conversation (blocks, model,
    // mode) back. Best-effort — the REPL runs fine without it.
    const sess_store: ?*session_store.SessionStore = blk: {
        var sessdb_buf: [std.fs.max_path_bytes]u8 = undefined;
        const store = session_store.SessionStore.open(allocator, zivroot.sub(&sessdb_buf, "sessions.db"), ".", switcher.modelName(), current_mode) orelse break :blk null;
        break :blk store;
    };
    defer if (sess_store) |st| {
        st.flush(history.items);
        st.markExit(false); // no-op when /quit/EOF already marked clean
        st.close();
    };
    // Crash recovery hint: a session row with no exit mark means the last
    // process died mid-conversation — surface it before the first prompt.
    if (sess_store) |st| {
        if (session_store.lastUncleanSession(allocator, &st.db, st.session_id) catch null) |unc| {
            defer {
                allocator.free(unc.model);
                allocator.free(unc.permission_mode);
                if (unc.first_line) |f| allocator.free(f);
            }
            if (unc.id != st.session_id) {
                std.Io.Writer.print(w, "  [检测到未正常退出的会话 #{d}（{s}…）— /resume 可恢复]\n\n", .{
                    unc.id,
                    unc.first_line orelse "(无消息)",
                }) catch {};
                std.Io.File.Writer.flush(&file_writer) catch {};
            }
        }
    }
    var mem_sys: ?memory_mod.MemorySystem = if (mem_db != null)
        memory_mod.MemorySystem.init(allocator, &mem_db.?)
    else
        null;
    defer if (mem_sys) |*ms| ms.deinit();
    takeback_mem = if (mem_sys) |*ms| ms else null;
    takeback_log = &log;
    // 接入用户层（库打不开时 hasUserStore() 为 false，写入回落项目层）。
    if (mem_sys) |*ms| {
        if (user_db) |*udb| ms.attachUserStore(udb);
    }
    // 向量索引对版（2026-12-11）：嵌入算法 2026-12-10 改过，老库里的向量是旧
    // 算法算的——/memory search 的"相近"读的就是它们，余弦不可比。启动时重建一次。
    if (mem_sys) |*ms| _ = memory_ops.reindexVectorsIfNeeded(ms);
    // Semantic tier: the knowledge graph shares the memory database.
    var kgraph: ?knowledge_graph.KnowledgeGraph = if (mem_db != null)
        knowledge_graph.KnowledgeGraph.init(allocator, &mem_db.?)
    else
        null;
    defer if (kgraph) |*g| g.deinit(); // finalize cached stmts before db close
    // 知识图谱快照（2026-12-11，KnowledgeGraph 工具读它）：启动冻一份，之后
    // 有新事实落库（图谱跟着写）时在提示符处重建——那时没有回合在飞。
    knowledge_graph_tool.refresh(allocator, if (kgraph) |*g| g else null);
    defer knowledge_graph_tool.clear(allocator);
    // 记忆行快照（MemorySearch 工具的读源，2026-12-11）：行变过才重建。
    memory_search_tool.refreshIfNeeded(allocator, if (mem_sys) |*ms| ms else null);
    defer memory_search_tool.clear(allocator);

    // "已有事实"清单要在这次补提**起跑之前**建好（2026-12-11 真模型核对）：
    // 启动时这次补提就是"下次启动提取上次会话"的主路径，清单空着模型没法
    // 回抄 supersedes——循环顶那次刷新（下方）来得太晚，提示词里一直是空的。
    if (mem_sys) |*ms| memory_ops.refreshExistingPromptIfNeeded(allocator, ms);

    // 延迟提取（2026-11-10）：上次退出存档的会话转录在后台补提（LLM），
    // 结果经 .reply 文件交接，提示符循环顶落库——启动零延迟。
    if (mem_db != null) {
        if (memory_ops.backgroundLlmConfig(allocator, &switcher)) |cfg| {
            // 修复批 C4：无 key / 无后端的配置不可能跑模型提取——不 spawn
            //（此前每轮循环都起一个立即退出的线程），直接释放快照。
            if (memory_ops.llmExtractionPossible(cfg)) {
                memory_ops.spawnPendingExtraction(cfg, allocator, io);
            } else {
                var c2 = cfg;
                c2.deinit(allocator);
            }
        }
        // 记忆健康信号（2026-12-10）：积压里有一直在失败重试的、或有存档放了
        // 超过一天还没提的——启动时说一次。此前提取静默失效了 27 天没人发现。
        {
            const bl = memory_ops.pendingBacklog(allocator, io);
            const stale = if (bl.oldest_ms) |ms| util_time.nowMillis() - ms > 24 * 3600 * 1000 else false;
            if (bl.retrying > 0 or bl.gave_up > 0 or (bl.archives > 0 and stale)) {
                var buf: [320]u8 = undefined;
                const line = memory_ops.backlogLine(&buf, bl, util_time.nowMillis()) orelse "";
                std.Io.Writer.print(w, "  \x1b[2m[{s}——后台提取恢复后会自动补提]\x1b[0m\n", .{line}) catch {};
            }
        }
    }

    // ──── P3: runtime layer — typed event bus + cron (main-thread exec) ────
    // Threading contract: the cron scheduler thread never runs task code, it
    // just queues due indices which the loop-top drain executes here (SQLite
    // THREADSAFE=2 rule). emit 本身任意线程可调（2026-12-11 起环有锁：agent_dispatch
    // 在工具线程上报子代理的成败），但碰库的处理器只会挂在主线程的 emit 上。
    var evbus = task_mod.EventBus.init(allocator);
    defer evbus.deinit();
    var monitor = runtime_monitor.RuntimeMonitor.init(allocator);
    // Live stats the health check reads (updated in the main loop below).
    var live_llm_calls = std.atomic.Value(u32).init(0);
    var live_llm_429s = std.atomic.Value(u32).init(0); // real 429s → monitor rule
    var live_llm_neterrs = std.atomic.Value(u32).init(0); // 网络类失败 → monitor 的网络规则（2026-12-11）
    var live_est_tokens = std.atomic.Value(u32).init(0);
    monitor.setLiveStats(&live_llm_calls, &live_llm_429s, &live_est_tokens);
    // Test hook: ZIV_CRON_SCALE=60 compresses the timeline (81.5min → ~82s)
    // so scheduled maintenance is observable in a smoke run.
    var cron_scale: u64 = 1;
    // π hours ≈ 3.14h — the roadmap's π-period graph scan cadence.
    const graph_scan_interval_ms: i64 = @intFromFloat(math_mod.constants.PI * 60.0 * 60.0 * 1000.0);
    if (env.get("ZIV_CRON_SCALE")) |v| {
        if (std.fmt.parseInt(u64, v, 10)) |s| {
            if (s >= 1) cron_scale = s;
        } else |_| {}
    }
    var decay_ctx = memory_ops.MemoryDecayCtx{ .mem = if (mem_sys) |*ms| ms else null };
    var health_ctx = memory_ops.HealthCtx{
        .monitor = &monitor,
        .bus = &evbus,
        .w = w,
        .ow = ow,
        .file_writer = &file_writer,
        .switcher = &switcher,
        .llm_calls = &live_llm_calls,
        .llm_429s = &live_llm_429s,
        .est_tokens = &live_est_tokens,
        .llm_neterrs = &live_llm_neterrs,
        .mem = if (mem_sys) |*ms| ms else null,
    };
    var cron = task_mod.CronScheduler.init(allocator);
    defer cron.deinit();
    cron_ptr = &cron;
    defer cron_ptr = null;
    if (mem_db != null) {
        cron.addTask(.{
            .name = "memory_decay",
            .interval_ms = task_mod.cron.CronScheduler.MEMORY_DECAY_INTERVAL / cron_scale,
            .last_run = std.atomic.Value(i64).init(0),
            .enabled = std.atomic.Value(bool).init(true),
            .task_fn = memory_ops.memoryDecayTask,
            .ctx = @ptrCast(&decay_ctx),
        }) catch {};
    }
    cron.addTask(.{
        .name = "health_check",
        .interval_ms = task_mod.cron.CronScheduler.HEALTH_CHECK_INTERVAL / cron_scale,
        .last_run = std.atomic.Value(i64).init(0),
        .enabled = std.atomic.Value(bool).init(true),
        .task_fn = memory_ops.healthCheckTask,
        .ctx = @ptrCast(&health_ctx),
    }) catch {};
    // P5 π 周期图谱扫描：启动即扫一次（/knowledge 立即有数据），此后
    // 每 π 小时刷新孤立节点/断边报告。last_run 置为当前时刻，避免 cron
    // 启动后 200ms 内立刻把刚扫完的图谱再扫一遍。
    var graph_scan_ctx = memory_ops.GraphScanCtx{ .kg = if (kgraph) |*g| g else null };
    memory_ops.runGraphScan(if (kgraph) |*g| g else null);
    cron.addTask(.{
        .name = "graph_scan",
        .interval_ms = graph_scan_interval_ms,
        .last_run = std.atomic.Value(i64).init(util_time.nowMillis()),
        .enabled = std.atomic.Value(bool).init(true),
        .task_fn = memory_ops.graphScanTask,
        .ctx = @ptrCast(&graph_scan_ctx),
    }) catch {};
    cron.start() catch logger.warning("cron: scheduler unavailable", .{});

    // MCP (T3/T4/M6): mcp.json config + live stdio sessions. Tools are
    // bridged into the runtime registry as mcp__<server>__<tool> on connect.
    var mcp_cfg = mcp_mod.config.McpConfig.init(allocator, io);
    defer mcp_cfg.deinit();
    mcp_cfg.load();
    var mcp_sessions = std.ArrayList(*mcp_mod.session.McpSession).empty;
    defer {
        for (mcp_sessions.items) |sess| {
            sess.disconnect(io);
            sess.deinit();
            allocator.destroy(sess);
        }
        mcp_sessions.deinit(allocator);
    }

    // Skills (T7/T8): SKILL.md packs from ~/.config/ziv/skills + ./.ziv/skills.
    var skill_loader = skills_mod.loader.SkillLoader.init(allocator, io);
    defer skill_loader.deinit();
    skill_loader.load();
    if (skill_loader.skills.items.len > 0) {
        logger.info("skills: {d} loaded", .{skill_loader.skills.items.len});
    }

    // Add system prompt as first message, appending cross-session memories
    // recovered from .ziv/memory.db (most recent first, token-budgeted).
    // The runtime build embeds the current date/time so date questions don't
    // cost a Bash round trip; on build failure fall back to the static prompt.
    var sys_prompt_owned = system_prompt_mod.buildSystemPrompt(allocator, switcher.settings.system_prompt, switcher.settings.output_style) catch null;
    defer if (sys_prompt_owned) |sp| allocator.free(sp);
    var sys_prompt: []const u8 = sys_prompt_owned orelse system_prompt_mod.default_system_prompt;
    // What the baked history[0] prompt was built from — /config and the
    // settings hot reload compare against it to know when to rebuild.
    var applied_prompt_setting: ?[]const u8 = switcher.settings.system_prompt;
    var applied_output_style: []const u8 = switcher.settings.output_style;
    // 工具输出显示档（2026-12-09 三态）：settings → 进程级原子。启动时
    // 应用一次；热重载同点同步（见下方 fingerprint 分支）。
    turn_tools.tool_display.store(@backingInt(turn_tools.displayLevelFromSetting(switcher.settings.tool_output_display)), .monotonic);
    var memory_block: ?[]u8 = null;
    defer if (memory_block) |mb| allocator.free(mb);
    // T1.3 topic-drift re-anchor state: baseline = the topic vector the
    // CURRENT memory block was ranked for (adopted from the first 3 user
    // turns); a live-topic cosine below 1/φ (≈0.618) re-ranks the block
    // around the new topic — at most once per session (prompt-cache
    // friendly) and only when a block exists to re-rank.
    var mem_topic_baseline: ?[]f32 = null;
    defer if (mem_topic_baseline) |v| allocator.free(v);
    var mem_block_rebuilt = false;
    // 现有记忆块是"第几批落库的事实"之后建的（memory_ops.landedFactSeq）：序号
    // 变了 = 有新事实入库、块里还没有 → 提示符处重排一次（见下方 collect 之后）。
    var mem_block_fact_seq: u64 = memory_ops.landedFactSeq();
    // 图谱快照对应"第几批落库的事实"（applyLlmExtraction 写图谱）。
    var kgraph_snap_seq: u64 = memory_ops.graphSeq();
    // P6-③ + F1: per-question code context text (index-backed). NEVER enters
    // history — injected as an ephemeral request tail (codeContextOverlay)
    // so persisted bytes stay identical across requests and the gateway
    // prefix cache survives question changes. Rebuilt only when the raw
    // snippets differ; freed/nil when the index has no fresh hits.
    var code_block: ?[]u8 = null;
    defer if (code_block) |cb| allocator.free(cb);
    // B5（2026-11-15）：请求尾注的最终合成文本 = 代码上下文（可选）+
    // 会话读迹清单（可选）。每个提示符重建并冻结——回合内字节恒定的
    // F1 契约不变；codeContextOverlay 与校准分母都消费这一份。
    var overlay_text: ?[]u8 = null;
    defer if (overlay_text) |ot| allocator.free(ot);
    // 请求尾注的追加段（2026-11-27 记忆修复批次 #10）：按问题检索到的相关
    // 记忆，提示符处重建、回合内冻结（F1）。会话笔记的回显在 agent 循环里
    // 每次迭代现取（修复批 B8），不在这里。
    var related_text: ?[]u8 = null;
    defer if (related_text) |rt| allocator.free(rt);
    // F2（2026-11-15）：字符估算 ↔ 网关实测的会话校准系数（1.0 = 未校
    // 准）。每个响应后用 usage.input_tokens 更新；压力梯子读
    // applyCalibration(est_ctx, token_calib)。
    var token_calib: f64 = 1.0;
    // T8: plan-file anchor — .ziv/plan.md summarized into the system
    // prompt (own 150-token budget), refreshed by content fingerprint.
    var plan_block: ?[]u8 = null;
    defer if (plan_block) |pb| allocator.free(pb);
    var plan_raw_last: ?[]u8 = null;
    defer if (plan_raw_last) |pr| allocator.free(pr);
    // T4.2: key-facts block distilled by every compaction — survives
    // truncation in the system prompt (≤200 tokens).
    var facts_block: ?[]u8 = null;
    defer if (facts_block) |f| allocator.free(f);

    // 记忆首注状态（2026-11-27 记忆修复批次 #8/#9）。记忆块不再在启动时建，
    // 推迟到第一条真实消息（见下方 injectMemoryBlock 调用点与上面的说明）。
    // /clear 把 mem_injected 复位——下一条消息按新话题重新注入。
    var mem_injected = false;
    // 已进记忆块的条目 id：按问题检索（请求尾注）拿它去重，块里有的不再重复。
    var mem_block_ids: std.ArrayList([16]u8) = .empty;
    defer mem_block_ids.deinit(allocator);
    // Skill manifest: one line per skill, budgeted (bodies load on invoke).
    var skill_manifest: ?[]u8 = null;
    defer if (skill_manifest) |m| allocator.free(m);
    skill_manifest = skill_loader.buildManifest(allocator, 300) catch null;
    // Completion catalog tail: skills are invocable commands (/<name>) —
    // push them into the line editor for the popup + syntax coloring.
    // (Re-pushed on every /skill reload; see dispatch.)
    pushSkillsToPopup(&skill_loader);
    // Project rules (ziv.md single source — global + project layers, each
    // with its own budget; generated on demand from AGENTS.md/CLAUDE.md,
    // see rules/ziv_md.zig). Loaded AFTER the manifest so the block order
    // matches what appendSystemBlock produces on hot reload.
    var rules_state = rules_mod.loadStartup(allocator, io, true);
    defer rules_mod.freeRulesState(allocator, &rules_state);
    if (rules_state.generated_path) |gp| {
        try std.Io.Writer.print(w, "  [已生成 {s} —— 整合自外来规则文件（AGENTS.md/CLAUDE.md），此后以 ziv.md 为准；/agents 查看管理]\n", .{gp});
        try std.Io.File.Writer.flush(&file_writer);
    }
    var rules_text: ?[]u8 = rules_mod.buildBlockText(allocator, &rules_state);
    defer if (rules_text) |rt| allocator.free(rt);
    var rules_fp_last = rules_mod.fingerprint(io);
    if (rules_text) |rt| {
        logger.info("rules: injected ~{d} tokens (global={s} project={s})", .{
            tokens_mod.estimateTokens(rt),
            if (rules_state.global != null) "y" else "n",
            if (rules_state.project != null) "y" else "n",
        });
    }
    const sys_block_count: usize = 1 + @as(usize, @intFromBool(memory_block != null)) + @as(usize, @intFromBool(skill_manifest != null)) + @as(usize, @intFromBool(rules_text != null));
    var sys_blocks = try allocator.alloc(llm.ContentBlock, sys_block_count);
    sys_blocks[0] = .{ .text = sys_prompt };
    var sys_i: usize = 1;
    if (memory_block) |mb| {
        sys_blocks[sys_i] = .{ .text = mb };
        sys_i += 1;
    }
    if (skill_manifest) |sm| {
        sys_blocks[sys_i] = .{ .text = sm };
        sys_i += 1;
    }
    if (rules_text) |rt| sys_blocks[sys_i] = .{ .text = rt };
    try history.append(allocator, .{
        .role = .system,
        .content = sys_blocks,
        .timestamp = util_time.nowMillis(),
    });
    // 环境块（2026-12-08 效率批 A，util/env_context.zig）：工作目录 / OS 与
    // shell / 项目类型与测试命令 / 目录树快照 / git 状态，作为 system 消息的
    // 末块。模型此前拿不到任何环境信息——每跑先探查一轮，还有一跑自己给
    // Bash 填了 working_directory "/home" 后全盘 find（178 s）。
    // 声明在 history 之后：defer 先于 history.deinit 释放文本（同 plan_block）。
    var env_block: ?[]u8 = null;
    defer if (env_block) |eb| allocator.free(eb);
    var env_git: env_context.GitState = .none;
    var env_git_slow = false;
    {
        const snap = env_context.build(allocator, io);
        env_block = snap.text;
        env_git = snap.git;
        env_git_slow = snap.git_slow;
        if (env_block) |eb| {
            if (!turn_history.appendSystemBlock(&history, allocator, eb)) {
                allocator.free(eb);
                env_block = null;
            }
        }
    }

    // Session token tracking
    var total_input_tokens: u64 = 0;
    var total_cached_tokens: u64 = 0; // M3.1：网关前缀缓存命中累计（/stats）
    var total_output_tokens: u64 = 0;
    // Time-to-first-token（2026-12-01 效率观测）：每个流式成功响应记一次，
    // /stats 显示均值与最近值——感知延迟的大头就在这里。
    var ttft_sum_ms: u64 = 0;
    var ttft_samples: u32 = 0;
    var ttft_last_ms: i64 = -1;
    // 思考 token 累计（2026-12-06）：/stats 的 Reasoning 行——优化/写功能类
    // 任务里它占输出的九成以上，是"时间去哪了"的第一指标。
    var total_reasoning_tokens: u64 = 0;

    // 工具 / 报错窗口计数：/diagnose 的实测指标，对话边界清零。
    // （独立的反思引擎 2026-12-11 并入提取——教训由提取顺带产出，见 EXTRACT_INSTRUCTION。）
    var window_tools: u32 = 0;
    var window_errors: u32 = 0;

    // M8-deep: live decision trace — one trace per user query, steps added
    // at each real agent-loop decision point; /diagnose reads it.
    var live_trace: ?decision_trace.DecisionTrace = null;
    defer if (live_trace) |*t| t.deinit();

    // Runtime tool registry (M1): built-ins + (later) MCP dynamic tools.
    // Everything downstream — /tools, /run, agent loop, orchestration —
    // reads this one list.
    var reg = runtime_registry.RuntimeRegistry.init(allocator);
    defer reg.deinit();

    // AskUserQuestion: hand the stub the live REPL reader/writer so "ask
    // the user" actually asks (it used to return "(Awaiting user response)"
    // and the model kept going on a fabricated answer). Attached before any
    // defs cache is built.
    var ask_ctx = turn_ask.AskUserCtx{ .r = r, .w = w, .ow = ow, .file_writer = &file_writer };
    for (reg.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.def.name, "AskUserQuestion")) {
            entry.def.execute_ctx_fn = turn_ask.askUserExecute;
            entry.def.execute_ctx = @ptrCast(&ask_ctx);
        }
        // ToolSearch（2026-12-16）：把运行时注册表交给它——搜的是当前真有的工具
        // （含 agent 与 mcp__*），不再是内置静态表。
        if (std.mem.eql(u8, entry.def.name, "ToolSearch")) {
            entry.def.execute_ctx_fn = @import("tools/tool_search.zig").executeCtx;
            entry.def.execute_ctx = @ptrCast(&reg);
        }
    }

    // T9.1 plan 出环门：plan 模式下模型可调 plan_approve 呈批；批准后
    // 在工具体里镜像 /mode 切换链（模式+落盘+指纹重置）。
    var plan_approve_ctx = turn_ask.PlanApproveCtx{
        .ask = &ask_ctx,
        .current_mode = &current_mode,
        .switcher = &switcher,
        .io = io,
        .bus = &evbus, // 批准 → solution_selected 事件（2026-12-11）
    };
    for (reg.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.def.name, "plan_approve")) {
            entry.def.execute_ctx_fn = turn_ask.planApproveExecute;
            entry.def.execute_ctx = @ptrCast(&plan_approve_ctx);
        }
    }

    // T6.3: register the parallel-subagent dispatch tool. ctx holds the live
    // switcher (source) and re-reads model/backend/key/rules/budget at every
    // dispatch; workers build their OWN provider per job from that snapshot.
    var dispatch_ctx = agent_dispatch.DispatchCtx{
        .alloc = allocator,
        .io = io,
        .tools = &reg,
        // 活的模型状态：下面的 backend / model / key / base_url / 规则 / 预算
        // 只是启动时的初值，每次派发入口从它重读（2026-12-15）。
        .source = &switcher,
        .concurrency = &switcher.settings.subagent_concurrency,
        .bus = &evbus,
        .history = &history, // M4 fork：只读借用（dispatch 期间主线程阻塞在此）
        .backend = switcher.backend,
        .model = switcher.modelName(),
        .api_key = switch (switcher.backend) {
            .openai => switcher.settings.api_keys.openai,
            .claude => switcher.settings.api_keys.anthropic,
            .ollama => null,
        },
        .base_url = switch (switcher.backend) {
            .openai => switcher.settings.api_keys.openai_base_url,
            .claude => switcher.settings.api_keys.anthropic_base_url,
            .ollama => null,
        },
        .ollama_host = switcher.settings.api_keys.ollama_host,
        // 子代理输出预算与主会话同源（思考型模型的思考 token 计入
        // 输出预算——见 subagent.zig response_budget 注释）。
        .response_budget = switcher.settings.max_tokens,
        // 全能力素材（write:true 用）：模式指针热切换实时生效；规则切片
        // 指向 settings（retired 不释放，生命周期安全）。auto / default 下带写
        // 权限的派发先过权限门问用户；批准后这一次按 accept_edits 走，没批准
        // 时 auto 降为 default（2026-12-14，TODO P60 B5）。
        .perm_mode = &current_mode,
        .allow_rules = switcher.settings.allow_rules,
        .deny_rules = switcher.settings.deny_rules,
        .ask_rules = switcher.settings.ask_rules,
        // 子代理与主循环同一套强度策略（llm/effort.zig）：传指针，dispatch
        // 时才读当前档（同上面的 concurrency）——会话中途 /effort 换档，下
        // 一次 dispatch 就跟上。启动时解析一次的旧做法只改得到主循环。
        .effort_setting_text = &switcher.settings.reasoning_effort,
    };
    // 「当前网关不支持 reasoning_effort」的提示整个会话只打一次（回合循环
    // 里读；见那里的注释）。
    var effort_notice_shown = false;
    // T6.4 status: the subagent dispatch tool is ENABLED by default
    // (2026-11-04). The old "intermittent hang after an agent-tool turn"
    // was root-caused on 2026-10-30 (TODO P38): the gateway occasionally
    // accepts a request and then never answers, and the provider layer had
    // no timeout — the dynamic-tool path itself was exonerated. Every LLM
    // request is now guarded by the stall watchdog (util/llm_watchdog.zig,
    // default 180s idle — pushed forward by every received byte since
    // 2026-11-05, ZIV_LLM_TIMEOUT_MS), and the default-on E2E
    // re-validation ran both shapes against a real mock gateway
    // (tests/agent_e2e.zig): happy fan-out AND the P38 stall (gateway
    // accepts, never answers → watchdog kills → fail-fast retry fails →
    // dispatch still returns merged output, bounded). Opt OUT with
    // ZIV_AGENT_TOOL=0 / false.
    const agent_tool_enabled = blk: {
        const v = env.get("ZIV_AGENT_TOOL") orelse break :blk true;
        break :blk !(std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false"));
    };
    if (agent_tool_enabled) reg.registerDynamic(
        "agent",
        "Run 1-10 focused subagents in parallel and get their merged reports. Default is READ-ONLY (research/verification fan-out). Set 'write':true to let them edit files: the user is asked first (auto/default modes); once granted, file reads/writes are allowed for this dispatch while shell commands and other confirm-tier operations stay denied (headless); write dispatches run serially. File changes made by write-enabled subagents are NOT snapshotted — /rewind cannot undo them, so rely on git. Each subagent has its own context. Optional: 'tools' narrows what each subagent may use; 'fork' makes them inherit the recent conversation tail (~16K tokens); 'max_turns' caps turns (1-16).",
        "{\"type\":\"object\",\"properties\":{\"tasks\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"1-10 self-contained task descriptions\"},\"tools\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"Optional tool-name whitelist for every subagent (narrows only)\"},\"fork\":{\"type\":\"boolean\",\"description\":\"Inherit the recent conversation tail (~16K tokens) instead of starting fresh\"},\"write\":{\"type\":\"boolean\",\"description\":\"Lets subagents edit files: the user is asked first; once granted, file writes are allowed for this dispatch (shell commands and other confirm-tier operations stay denied); forces serial execution. Changes are not snapshotted (/rewind cannot undo them). Default false = read-only\"},\"max_turns\":{\"type\":\"integer\",\"description\":\"Per-subagent turn cap (1-16, default 16)\"}},\"required\":[\"tasks\"]}",
        agent_dispatch.executeWithCtx,
        @ptrCast(&dispatch_ctx),
        false,
        false,
    ) catch |e| logger.warning("agent tool registration failed: {}", .{e});

    // MCP 自动连接（2026-11-10）：配置了就连——不该让人再敲 /mcp connect。
    // ZIV_MCP_AUTOSTART=0 或 settings.mcp_autostart=false 关闭。失败只记
    // 日志不打断启动（网关类工具离线是常态）。握手走短预算（默认 3s，
    // ZIV_MCP_AUTOSTART_TIMEOUT_MS 可调）：这里拖住的是每次冷启动，一个
    // 挂起的 server 不配罚全体用户 20s（实测修复前 20.7s 才出提示符）。
    if (switcher.settings.mcp_autostart and env_flag_off("ZIV_MCP_AUTOSTART") == false) {
        const autostart_timeout: u32 = blk: {
            const v = env.get("ZIV_MCP_AUTOSTART_TIMEOUT_MS") orelse break :blk 3000;
            break :blk std.fmt.parseInt(u32, v, 10) catch 3000;
        };
        for (mcp_cfg.servers.items) |*entry| {
            if (!entry.enabled) continue;
            connectMcpServer(entry, &mcp_sessions, &reg, allocator, io, w, &file_writer, autostart_timeout, switcher.settings.mcp_trust_readonly_hint) catch |err| {
                logger.warning("mcp autostart {s}: {}", .{ entry.name, err });
            };
        }
    }

    // Consecutive-denial watchdog (designed anti-loop for dont_ask/auto
    // modes): after N denials in a row, say so instead of silently
    // starving the agent.
    var denial_state = denial_tracker_mod.DenialTracker.init(5);

    // Input history for the line editor (up/down navigation).
    var input_history: std.ArrayList([]u8) = .empty;
    defer {
        for (input_history.items) |h| allocator.free(h);
        input_history.deinit(allocator);
    }
    // Last submitted input — the Esc-recall source (interrupt or short
    // window after submit). Owned here; lineinput only borrows it.
    var last_sent: ?[]u8 = null;
    defer if (last_sent) |ls| allocator.free(ls);
    // Cross-session: ↑-recall survives restarts. Without this a fresh ziv
    // shows no history (the magenta recall styling silently did nothing)
    // until the user submits a new line — reported as "feature broken".
    input_history_mod.loadInputHistory(allocator, io, &input_history);

    try std.Io.Writer.writeAll(w,
        \\Type your message (or /help for commands):
        \\
    );
    try std.Io.File.Writer.flush(&file_writer);

    // P4: a message queued during generation (Enter pressed mid-stream)
    // that never hit a tool-round injection point auto-sends as the next
    // turn — the main loop consumes it instead of calling readLine.
    var auto_submit: ?[]u8 = null;
    // T5.2 Stop 钩子连续续跑计数（用户真实输入时重置）。
    var stop_hook_continues: u8 = 0;

    // T3.2 ScheduleWakeup：模型自定时唤醒（one-shot，auto_submit 触发
    // 回合）。注册即主线程串行（neverConcurrencySafe）+ 子代理拉黑
    // （subagent.zig deny_tools）→ addTask 只在主线程调用（RPN 210 缓解）。
    var wakeup_ctx = schedule_wakeup.WakeupCtx{
        .sched = &cron,
        .auto_submit = &auto_submit,
        .alloc = allocator,
    };
    reg.registerDynamic(
        "ScheduleWakeup",
        "Schedule a one-shot wakeup for this session: after the delay the model continues autonomously with the given prompt (use for polling external work like CI, deploys, long builds — instead of idling). One pending wakeup at a time (a new call replaces it); session-scoped, not persisted",
        "{\"type\":\"object\",\"properties\":{\"delay_seconds\":{\"type\":\"integer\",\"description\":\"Seconds until wakeup (60-3600, clamped)\"},\"prompt\":{\"type\":\"string\",\"description\":\"The prompt to continue with when the wakeup fires (1-2000 chars)\"}},\"required\":[\"prompt\"]}",
        schedule_wakeup.scheduleWakeupExecute,
        @ptrCast(&wakeup_ctx),
        false,
        // read_only：只碰内存/时间。plan 模式放行（轮询正是自主场景）、
        // default 免询问——曾与并发标志合用导致两处全被锁死。
        true,
    ) catch |e| logger.warning("ScheduleWakeup registration failed: {}", .{e});

    // ToolRecall（2026-11-27 记忆修复批次 #14）：模型按编号取回本会话任意一次
    // 工具输出的全文。历史里只有截到 16 KiB 的副本，压缩后更只剩 512 B 的
    // 头；全文一直在操作日志里（会话级内存），此前没有任何取回通道——
    // /history 只列工具名，/last 只留最近 8 条各 8 KiB 且模型读不到。
    // 只读、可并发：日志只在回合之间由主线程追加（finishToolCall），工具
    // 批次进行中没有写入方。
    reg.registerDynamic("ToolRecall", tool_recall_mod.DESCRIPTION, tool_recall_mod.SCHEMA, tool_recall_mod.execute, @ptrCast(&log), true, true) catch |e| logger.warning("ToolRecall registration failed: {}", .{e});

    // Ctrl+T style toggle goes live once every var it touches exists.
    style_toggle_ctx = .{
        .switcher = &switcher,
        .applied_prompt_setting = &applied_prompt_setting,
        .applied_output_style = &applied_output_style,
        .sys_prompt_owned = &sys_prompt_owned,
        .sys_prompt = &sys_prompt,
        .history = &history,
        .io = io,
    };
    var paste_ctx_storage = PasteCtx{ .switcher = &switcher, .io = io, .alloc = allocator, .w = w };
    paste_ctx = &paste_ctx_storage;

    // T5.2 SessionStart 钩子：启动完成后触发。先装一次配置——首轮
    // loop-top 的 setConfig 要到第一次用户输入后才跑，不预装则首启
    // 的 SessionStart 永远没有钩子可执行。
    hooks_mod.setConfig(.{
        .pre = switcher.settings.hooks_pre,
        .post = switcher.settings.hooks_post,
        .stop = switcher.settings.hooks_stop,
        .pre_compact = switcher.settings.hooks_pre_compact,
        .session_start = switcher.settings.hooks_session_start,
    });
    hooks_mod.sessionStartHook(allocator, io);

    while (true) {
        // Turn boundary: persist whatever the finished turn appended (one
        // transaction per turn — roadmap P3 "每轮结束原子追加").
        if (sess_store) |st| st.flush(history.items);

        // 延迟提取回收（2026-11-10）：上次会话的后台补提结果在此落库
        // （主线程 DB 写；一次一份，小步走）。
        // 同步档超时后被弃的提取（第三轮复审 I-1）：线程收尾了的在这里回收。
        memory_ops.reapAbandonedExtractions(allocator);
        if (mem_sys) |*ms| {
            memory_ops.collectPendingExtraction(ms, if (kgraph) |*g| g else null, &evbus, w, allocator, io);
            // 上次会话的提取刚入库（2026-12-10）：记忆块按新库重排——此时没有
            // 请求在飞，改写 system 消息只影响下一条消息的前缀缓存。每会话至多
            // 一次，与漂移重排共用名额（mem_block_rebuilt）。
            memory_ops.applyForgetRequests(ms, w);

            memory_ops.refreshExistingPromptIfNeeded(allocator, ms);
            // 记忆行快照：上面刚有删除 / 落库的话在这里重建（工具读的是它）。
            memory_search_tool.refreshIfNeeded(allocator, ms);
            // MemorySearch 查到的行续期：块外的行只有这条路会用到了它们，
            // 不续期的话每回合都要查的那几条满 30 天就被清理掉。
            if (memory_search_tool.takeTouched(allocator)) |hits| {
                defer allocator.free(hits);
                // 绝大多数循环没有命中：不为一次空转去读一遍库。
                if (hits.len > 0) {
                    var hit_arena = std.heap.ArenaAllocator.init(allocator);
                    defer hit_arena.deinit();
                    if (ms.retrieveTiersArena(hit_arena.allocator(), 1000)) |entries| {
                        for (hits) |id| ms.touchAmong(entries, id);
                    } else |_| {}
                }
            } else |_| {}
            if (memory_ops.graphSeq() != kgraph_snap_seq) {
                kgraph_snap_seq = memory_ops.graphSeq();
                knowledge_graph_tool.refresh(allocator, if (kgraph) |*g| g else null);
            }
            if (!mem_block_rebuilt and memory_block != null and memory_ops.landedFactSeq() != mem_block_fact_seq) {
                if (turn_history.topicVectorOfLastUserTurns(&history, allocator)) |cur| {
                    defer allocator.free(cur);
                    if (reRankMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, cur, allocator)) {
                        mem_block_rebuilt = true;
                        mem_block_fact_seq = memory_ops.landedFactSeq();
                        logger.info("memory: block re-ranked — facts from the previous session landed", .{});
                        std.Io.Writer.print(w, "  \x1b[2m[上次会话学到的新记忆已并入本会话的记忆块（{d} 条）]\x1b[0m\n", .{injected_count}) catch {};
                    }
                }
            }
            // B2（2026-11-22）：补位 spawn——上一份 worker 结束后此处取
            // 下一份，会话期间逐步清积压（busy 闸防重；仅主线程调用）。
            if (memory_ops.backgroundLlmConfig(allocator, &switcher)) |cfg| {
                // 同上（修复批 C4）：不可能跑就不起线程。
                if (memory_ops.llmExtractionPossible(cfg)) {
                    memory_ops.spawnPendingExtraction(cfg, allocator, io);
                } else {
                    var c2 = cfg;
                    c2.deinit(allocator);
                }
            }
        }
        // 钩子异常的可见提示（2026-12-14，TODO P60 B2）：PreToolUse 超时 / 起不来 /
        // 非 2 的非零退出都是放行——语义不变，但此前只有 ziv.log 里有一行。钩子
        // 可能在工具线程上跑，所以由这里（提示符循环顶、主线程）统一打印。
        // （2026-12-15 起队列带标签：MCP 的超时 / 自动重连结果也从这里出。）
        if (hooks_mod.takeNotices(allocator)) |lines| {
            for (lines) |n| {
                std.Io.Writer.print(w, "\x1b[33m[{s}] {s}\x1b[0m\n", .{ n.tag, n.text }) catch {};
            }
            hooks_mod.freeNotices(allocator, lines);
        }

        // Hot-reload: a settings file changed on disk since the last prompt
        // (external edit) → reload everything and resync the live permission
        // mode. Own saves refresh the baseline, so this never fires for them.
        const settings_fp = config_mod.settingsFingerprint(allocator, io);
        if (settings_fp != settings_fp_baseline) {
            settings_fp_baseline = settings_fp;
            if (config_mod.loadSettings(allocator, io)) |fresh| {
                // 会话中途改坏的配置文件（重载时才发现）：**这一轮不应用**——
                // 应用了的话，那份文件里的规则、钩子、模型、key 当场消失（审查
                // 发现：提示写的是"沿用之前的设置"，实际却换了）。不挪文件
                // （可能只是编辑器写到一半）；用户修好之后文件再变，下一次重载
                // 才应用。基线已经更新，不会反复报。
                if (config_mod.brokenSettingsFiles().len > 0) {
                    for (config_mod.brokenSettingsFiles()) |bf| {
                        std.Io.Writer.print(w, "  \x1b[33m⚠ 配置文件 {s} {s}——这次没有重新加载设置，仍沿用之前的；修好它之后才会应用。下次启动它会被挪成 .broken。\x1b[0m\n", .{ bf.path, config_mod.brokenKindLabel(bf.kind) }) catch {};
                    }
                    try std.Io.File.Writer.flush(&file_writer);
                } else {
                    const old_model = switcher.modelName();
                    model_switcher.applyReloadedSettings(&switcher, fresh);
                    // 配置损坏后被迫只读的会话：用户没有显式 /mode 切走之前，热重载
                    // 不把它放出 plan（TODO P60 B6）。
                    if (!(forced_readonly and current_mode == .plan)) current_mode = switcher.settings.permission_mode;
                    // Model changed on disk: re-apply to the live name buffer,
                    // or the prompt and every request keep the OLD model while
                    // /config shows the new one (双源状态分裂).
                    if (!std.mem.eql(u8, fresh.default_model, old_model)) {
                        switcher.switchModel(fresh.default_model) catch |err| {
                            logger.warning("reload: model switch to {s} failed: {}", .{ fresh.default_model, err });
                        };
                    }
                    reapplySystemPromptIfNeeded(&applied_prompt_setting, &applied_output_style, &sys_prompt_owned, &sys_prompt, &history, allocator, switcher.settings.system_prompt, switcher.settings.output_style);
                    // 显示档跟随热重载（与 permission_mode 同批即时应用）。
                    turn_tools.tool_display.store(@backingInt(turn_tools.displayLevelFromSetting(switcher.settings.tool_output_display)), .monotonic);
                    logger.info("settings reloaded: mode={s}", .{@tagName(current_mode)});
                    try std.Io.Writer.print(w, "  [settings reloaded | mode: {s}]\n\n", .{auth.modeLabel(current_mode)});
                    try std.Io.File.Writer.flush(&file_writer);
                }
            } else |_| {}
        }

        // M6 Hooks：回合边界换装（与热重载同点——外部改 hooks 立即生效；
        // 执行线程只在回合内读，无并发换装窗口，skills gate 同款纪律）。
        hooks_mod.setConfig(.{
            .pre = switcher.settings.hooks_pre,
            .post = switcher.settings.hooks_post,
            .stop = switcher.settings.hooks_stop,
            .pre_compact = switcher.settings.hooks_pre_compact,
            .session_start = switcher.settings.hooks_session_start,
        });

        // T8: sync the plan anchor with .ziv/plan.md (fingerprint-gated;
        // also covers the very first prompt — the file may predate us).
        turn_history.refreshPlanAnchor(&history, &plan_block, &plan_raw_last, allocator, io);
        // ziv.md hot reload: mtime+size per layer (cheap; content hashing
        // buys nothing at this cadence). Same tick as the settings reload
        // and plan refresh — one prompt-boundary sweep.
        const rfp = rules_mod.fingerprint(io);
        if (!rules_mod.sameFingerprint(rfp, rules_fp_last)) {
            rules_fp_last = rfp;
            _ = reloadRulesBlock(&history, &rules_state, &rules_text, allocator, io, w, &file_writer);
        }

        // 健康检查读的上下文水位要先刷新（2026-12-11 审查）：drainDue 在下面这行
        // store 之前跑，看到的是**上一个提示符**的估值——上一回合里刚压缩过的话，
        // 整个下一回合它都在误报"上下文窗口接近上限"。
        live_est_tokens.store(@intCast(@min(turn_history.estimateHistoryTokens(history.items), std.math.maxInt(u32))), .monotonic);
        // P3: run cron tasks that came due (same main-thread contract).
        cron.drainDue();

        // Prompt with mode indicator + model + context usage
        const mode_str = switch (current_mode) {
            .default => "ziv",
            .accept_edits => "ziv[edit]",
            .plan => "ziv[plan]",
            .bypass => "ziv[bypass]",
            .dont_ask => "ziv[dontask]",
            .auto => "ziv[auto]",
        };
        var est_ctx = turn_history.estimateHistoryTokens(history.items);
        live_est_tokens.store(@intCast(@min(est_ctx, std.math.maxInt(u32))), .monotonic); // P3: health-check context signal
        // Parity: the prompt % uses the SAME adaptive ceiling and the SAME
        // calibrated estimate as the pressure ladder — display and decision
        // must not diverge on small-context models.
        const ctx_ceiling = effectiveContextCeiling(&switcher);
        const ctx_pct = @as(u32, @intFromFloat(@as(f64, @floatFromInt(turn_history.applyCalibration(est_ctx, token_calib))) / @as(f64, @floatFromInt(ctx_ceiling)) * 100.0));
        // 压前预警（2026-12-17）：≥80% 把百分比染红——梯子 75% 起压，但压前
        // 用户在界面上看不到任何征兆（旧的 ≥80% 转录提示行早已不在）。序列
        // 嵌在提示符文本里：lineinput.strWidth 量宽时跳过 CSI；进转录的回显
        // 走 stripCsi 还原成纯文本。红色后恢复青色（活输入行的提示符本色），
        // 不能用 [0m——那会把后面的 "] > " 掉成默认色。
        const ctx_hot = ctx_pct >= CONTEXT_WARN_PCT;
        var prompt_buf: [160]u8 = undefined;
        const prompt = std.mem.print(&prompt_buf, "{s} ({s}) [{s}{d}%{s}] > ", .{
            mode_str,                            switcher.modelName(),
            if (ctx_hot) "\x1b[1;31m" else "",    ctx_pct,
            if (ctx_hot) "\x1b[36m" else "",
        }) catch "> ";
        // The turn-scoped live region's input row renders with this SAME
        // prefix — one input area identity across turn and prompt.
        lineinput.regionPromptSet(prompt);
        // 输入区横线的目录标签（2026-11-13 用户定纲）：只取上一级/当前
        // 两级。cwd 会话内不变（工具的 cd 跑在子进程里），提示符级取一次。
        {
            var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
            if (std.process.currentPath(io, &cwd_buf)) |dlen| {
                var label_buf: [160]u8 = undefined;
                lineinput.regionDirSet(shortDirLabel(&label_buf, cwd_buf[0..dlen]));
            } else |_| {}
        }

        // Read line via the raw-mode editor: arrows move the cursor,
        // up/down walk history (or move between lines on multi-line input),
        // Backspace/Delete/Home/End work, pasted multi-line text arrives as
        // ONE input. The returned slice is allocator-owned and may exceed
        // 4 KiB after a big paste — freed at the end of this iteration.
        var from_auto_queue = false;
        var auto_from_user_queue = false; // 自动提交的其实是用户回合中排队的那几条（不是模型 / harness 写的）
        var maybe_line: ?[]u8 = null;
        // Queue refill (2026-12-01): a queued COMMAND dispatched by the
        // previous iteration ran no turn, so the turn-end drain never saw
        // the items behind it — take the next one here. Only when the slot
        // is free: an auto_submit set by the turn end (user input has
        // priority over Stop/wakeup prompts there) is already decided.
        if (auto_submit == null) {
            fillAutoSubmitFromQueue(allocator, &auto_submit);
            auto_from_user_queue = auto_submit != null;
        }
        if (auto_submit) |a| {
            from_auto_queue = true;
            auto_submit = null;
            maybe_line = a;
            lineinput.regionEnd(w);
            // The auto-sent message gets the committed echo UNLESS the
            // queue-time echo already showed it (with its ↳ 已排队 marker).
            if (!lineinput.last_take_echoed) lineinput.echoCommittedDirect(w, a);
            std.Io.File.Writer.flush(&file_writer) catch {};
        } else {
            maybe_line = lineinput.readLine(w, r, &file_writer, prompt, &input_history, allocator) catch |err| {
                std.debug.print("Error reading input: {}\n", .{err});
                return;
            };
            // T5.2：真实键入（非 auto_submit——用户排队幸存者/Stop 续跑/
            // wakeup 都走上面分支）才重置 Stop 续跑计数。排队输入不重置
            // 属保守方向：上限更易触发，死循环防护只强不弱。
            if (maybe_line != null) stop_hook_continues = 0;
            // auto 分类器的"回退提示模式"（2026-12-29，P65 2.5）只管一个回合：
            // 下一条真实用户输入时解除。
            if (maybe_line != null) turn_ask.resetClassifierSuspension();
        }
        const line = maybe_line orelse {
            // Ctrl-D on an empty line (EOF): same session-end cleanup as
            // /quit — this path used to skip memory extraction, silently
            // losing the session's learnings on a common exit habit.
            if (mem_sys) |*ms| {
                // 两档决策收敛在 memory_ops.sessionEndExtraction（2026-11-27）：
                // 有模型 → 只存档、下次启动后台提取；没有模型 → 关键词兜底。
                memory_ops.sessionEndExtraction(ms, if (kgraph) |*g| g else null, &history, &evbus, w, &file_writer, allocator, io, memory_ops.backgroundLlmConfig(allocator, &switcher), switcher.settings.max_tokens, &monitor);
            }
            if (sess_store) |st| {
                st.flush(history.items);
                st.markExit(true);
            }
            try std.Io.Writer.writeAll(w, "\nGoodbye!\n");
            try std.Io.File.Writer.flush(&file_writer);
            return;
        };
        // Loop-body scope: freed on every continue/break/return below.
        defer allocator.free(line);

        if (line.len == 0) continue;

        var input = std.mem.trim(u8, line, " \t\r\n");
        if (input.len == 0) continue;
        // 手输/拖进来的绝对路径以 / 开头但不是命令（2026-12-16；粘贴进来的由
        // lineinput.on_paste_text 在落编辑器时就换成 [Image #N]）：图片文件改成
        // @引用附图，不再报 Unknown command。带空格的路径交给粘贴钩子，这里不碰。
        var at_input: ?[]u8 = null;
        defer if (at_input) |x| allocator.free(x);
        if (input.len > 1 and input[0] == '/' and std.mem.indexOfAny(u8, input, " \t\n") == null and
            llm.provider.ImageMediaType.fromPath(input) != null)
        {
            if (std.Io.Dir.cwd().statFile(io, input, .{})) |st| {
                if (st.kind == .file) {
                    if (allocator.print("@{s}", .{input})) |x| {
                        at_input = x;
                        input = x;
                    } else |_| {}
                }
            } else |_| {}
        }
        if (!from_auto_queue) input_history_mod.saveInputHistory(allocator, &input_history);

        var ctx = dispatch_mod.ReplCtx{
            .w = w,
            .ow = ow,
            .r = r,
            .io = io,
            .file_writer = &file_writer,
            .history = &history,
            .switcher = &switcher,
            .current_mode = &current_mode,
            .log = &log,
            .fhist = &fhist,
            .rollback_engine = &rollback_engine,
            .message_count = &message_count,
            .injected_count = &injected_count,
            .evbus = &evbus,
            .mem_sys = &mem_sys,
            .kgraph = &kgraph,
            .mcp_cfg = &mcp_cfg,
            .mcp_sessions = &mcp_sessions,
            .skill_loader = &skill_loader,
            .skill_manifest = skill_manifest,
            .skill_manifest_slot = &skill_manifest,
            .rules_state = &rules_state,
            .rules_text = rules_text,
            .rules_text_slot = &rules_text,
            .rules_fp = &rules_fp_last,
            .sys_prompt = &sys_prompt,
            .sys_prompt_owned = &sys_prompt_owned,
            .applied_prompt_setting = &applied_prompt_setting,
            .applied_output_style = &applied_output_style,
            .memory_block = &memory_block,
            // 记忆首注状态（2026-11-27）：/clear 要复位它们，下一条消息重新注入。
            .mem_injected = &mem_injected,
            .mem_block_rebuilt = &mem_block_rebuilt,
            .mem_topic_baseline = &mem_topic_baseline,
            .mem_block_ids = &mem_block_ids,
            // /context 的占用口径与提示符同源（校准系数）。
            .token_calib = &token_calib,
            .facts_block = &facts_block,
            .plan_block = &plan_block,
            .plan_raw_last = &plan_raw_last,
            .env_block = &env_block,
            .total_input_tokens = &total_input_tokens,
            .total_output_tokens = &total_output_tokens,
            .total_cached_tokens = &total_cached_tokens,
            .ttft_sum_ms = &ttft_sum_ms,
            .ttft_samples = &ttft_samples,
            .ttft_last_ms = &ttft_last_ms,
            .total_reasoning_tokens = &total_reasoning_tokens,
            .monitor = &monitor,
            .live_llm_calls = &live_llm_calls,
            .live_llm_429s = &live_llm_429s,
            .live_est_tokens = &live_est_tokens,
            .live_trace = &live_trace,
            .reg = &reg,
            .denial_state = &denial_state,
            .window_tools = &window_tools,
            .sessions = sess_store,
            .window_errors = &window_errors,
            .prompt = prompt,
            .forced_readonly = &forced_readonly,
        };
        const dres = try dispatch_mod.dispatchSlash(&ctx, input);
        if (dres == .quit) break;
        if (dres == .handled) continue;
        if (dres == .message) {
            // T5.2 复审修正：Stop 续跑计数只在 readLine 真实键入时重置
            // （见下方 else 分支）。曾放在这里——续跑指令自身走 auto_submit
            // → 本分支 → 每次把自己计数清零，上限 2 形同虚设。
            // plan 模式契约(2026-11-22 用户实测事故):模型对 deny 现场
            // 指引的服从度撑不起行为转变——被拒后换姿势(FileEdit→Bash
            // 探测)而不是转向 plan_approve。每个用户回合随行注入先验
            // 契约(CC plan-mode reminder 同款):只调研、计划成即呈批、
            // 聊天消息不算批准。
            // 新的一回合：重发会再生成的帧（plan 契约、@引用）从现在起重新记——
            // 必须在下面注入之前清，否则刚记的时间戳就被抹掉了。
            takeback_regen_n = 0;
            if (current_mode == .plan) {
                const pb = try allocator.alloc(llm.ContentBlock, 1);
                pb[0] = .{ .text = try allocator.dupe(u8,
                    \\<system-reminder>
                    \\You are in PLAN MODE. Contract:
                    \\1. Research and read only — NEVER attempt writes/edits/exec that modify anything; blocked writes will not succeed no matter the tool or phrasing.
                    \\2. When your plan is complete, call the plan_approve tool to present it. That is the ONLY exit: once the user approves, the session leaves plan mode and you execute immediately.
                    \\3. The user's chat messages (e.g. "可以/执行/go ahead") are NOT approval — do not start writes based on them; present the plan via plan_approve instead.
                    \\</system-reminder>
                ) };
                const plan_frame_at = util_time.nowMillis();
                noteRegenerableFrame(plan_frame_at);
                try history.append(allocator, .{
                    .role = .user,
                    .content = pb,
                    .timestamp = plan_frame_at,
                });
            }
            // T7 @引用：用户行里的 @path[:行域] 展开为随行文件内容帧
            // （只读喂料不设询问；读不动的文件标注跳过）。先于异步通知。
            // 图片 ref（2026-12-16，TODO P63）：解码压缩成 JPEG，作为提问消息的
            // 兄弟块入史（OpenAI 兼容格式要求图与文字在同一条 user 消息里）。
            var prompt_images: []llm.provider.ImageBlock = &.{};
            if (at_ref.renderRefsEx(allocator, io, input, !images_rejected and switcher.imageSupport() != .no)) |rendered_in| {
                var rendered = rendered_in;
                defer rendered.deinit(allocator);
                if (rendered.text) |frame| {
                    const fb = try allocator.alloc(llm.ContentBlock, 1);
                    fb[0] = .{ .text = frame };
                    const ref_frame_at = util_time.nowMillis();
                    noteRegenerableFrame(ref_frame_at);
                    try history.append(allocator, .{
                        .role = .user,
                        .content = fb,
                        .timestamp = ref_frame_at,
                    });
                    rendered.text = null; // 所有权已移交 history，下面的 deinit 不许再释放
                }
                for (rendered.notes) |n| {
                    std.Io.Writer.print(ow, "\x1b[2m  [Image] {s}\x1b[0m\n", .{n}) catch {};
                }
                prompt_images = rendered.images;
                rendered.images = &.{}; // 所有权移交到下面的 user_blocks
            }
            // T1.2 随行注入：用户行入史前一拍 drain 收件箱，合并为单帧
            // system-reminder user 消息——通知不触发回合，只在用户真的
            // 发话时随行送达（bg 任务完成等事实；CC getAttachments 同款
            // 语义）。reminder 所有权随 blocks 移交 history。
            if (attachment.drainAndRender(allocator, ow)) |reminder| {
                const rb = try allocator.alloc(llm.ContentBlock, 1);
                rb[0] = .{ .text = reminder };
                try history.append(allocator, .{
                    .role = .user,
                    .content = rb,
                    .timestamp = util_time.nowMillis(),
                });
            }
            // Ctrl+V 粘进来的图：随这条提问入史——但只附占位 `[Image #N]` 还在文本里的
            // 那些张（2026-12-16 审查：此前不管占位在不在全附上，用户删掉占位想丢图
            // 丢不掉）。命令行提交（/ 开头）时全部丢弃。
            var kept_images: usize = 0;
            {
                var keep: usize = 0;
                for (pasted_images.items, 0..) |img, i| {
                    // 新旧两种占位前缀都认（旧会话撤回的草稿里是 [图 #N]）
                    const wanted = nthPasteToken(input, 0) != null and blk: {
                        var j: usize = 0;
                        while (nextPasteTok(input, j)) |t| : (j = t.close + 1) {
                            if (t.v == i + 1) break :blk true;
                        }
                        break :blk false;
                    };
                    if (wanted) {
                        pasted_images.items[keep] = img;
                        keep += 1;
                    } else {
                        allocator.free(img.data);
                        if (img.source.len > 0) allocator.free(img.source);
                    }
                }
                pasted_images.shrinkRetainingCapacity(keep);
                kept_images = keep;
            }
            if (kept_images > 0 and std.mem.startsWith(u8, std.mem.trim(u8, input, " \t\r\n"), "/")) {
                pastedFreeAll();
                kept_images = 0;
            }
            var user_blocks = try allocator.alloc(llm.ContentBlock, 1 + prompt_images.len + kept_images);
            user_blocks[0] = .{ .text = try allocator.dupe(u8, input) };
            for (prompt_images, 0..) |img, i| user_blocks[1 + i] = .{ .image = img };
            if (prompt_images.len > 0) allocator.free(prompt_images);
            for (pasted_images.items, 0..) |img, i| user_blocks[1 + prompt_images.len + i] = .{ .image = img };
            if (kept_images > 0) pasted_images.clearRetainingCapacity(); // 所有权移交 history
            const prompt_at = util_time.nowMillis();
            try history.append(allocator, .{
                .role = .user,
                .content = user_blocks,
                .timestamp = prompt_at,
                // 回合的起点标记（llm/effort.zig scanTurn）：强度与护栏按它
                // 区分"规划轮"和"续轮"。回合内追进来的 user 消息都不带。
                .is_prompt = true,
            });
            // 工作记忆（2026-12-11）：用户这句话里立的规矩当场收进去，不等
            // 退出提取。读它的两处——子代理的系统提示（agent/subagent.zig）、
            // 压缩后的保留块（turn/history.zig buildKeptBlock，按消息时间戳
            // 只收已被压掉的那些，所以这里的时间戳要与消息一致）。
            // 自动提交的文本里，ScheduleWakeup 的 prompt 是模型自己写的、Stop
            // 续跑指令是 harness 写的——不是用户说的话，不收；回合中排队的用户
            // 文本走的是同一条自动提交，要收（2026-12-11 审查）。
            if (!from_auto_queue or auto_from_user_queue) {
                if (mem_sys) |*ms| _ = ms.captureSessionRule(input, prompt_at);
            }
        }

        // 记忆首注（2026-11-27 记忆修复批次 #8/#9）：记忆块在第一条真实消息
        // 时才建，锚点就是这条消息（injectMemoryBlock 上方列了三条理由）。
        if (!mem_injected) {
            mem_injected = true;
            if (mem_sys) |*ms| {
                // 上次会话的补提结果若已就绪，先收进来再排块——提示符循环顶
                // 也会收，但用户打字的那几秒里它可能刚好才落盘。
                memory_ops.collectPendingExtraction(ms, if (kgraph) |*g| g else null, &evbus, w, allocator, io);
                const anchor: ?[]f32 = turn_history.topicVectorOfLastUserTurns(&history, allocator);
                _ = injectMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, anchor, allocator);
                mem_block_fact_seq = memory_ops.landedFactSeq();
                // 刚收进来的上次会话的事实也在 MemorySearch 的快照里（否则
                // 第一回合它答"没有这条记忆"，而记忆块里明明有）。
                memory_search_tool.refreshIfNeeded(allocator, ms);
                // 基线 = 首条消息的话题：之后每回合拿最近 3 条用户消息的话题
                // 与它比，余弦跌破 0.618 才重排（每会话最多一次，下方）。
                if (mem_topic_baseline) |old| allocator.free(old);
                mem_topic_baseline = anchor; // 所有权移交（null 一并移交）
                // 清理任务以"注入即续期"为前提：本会话的第一次清理必须排在
                // 第一次注入之后。cron 在循环顶的首次触发因 injected=false
                // 直接返回，这里补跑（失败只记日志口径）。
                // 修复批 B7：① 补跑**每进程至多一次**（catchup_done）——/clear
                // 复位 mem_injected 后每次首注都补跑一轮，"每轮清剩余候选的
                // 38.2%"会复利清盘；② 补跑排在**检索之后**——先让本条消息
                // 把相关的过期记忆续期，再清剩下的。
                decay_ctx.injected = true;
            }
        }
        // 每回合的按问题检索（#10）：用当前消息再查一遍全库，相关的几条走
        // 请求尾注（不进历史，前缀缓存不受影响）。块里已有的条目不重复。
        // 默认关（settings.related_memory_retrieval，2026-12-11）：真实库 +
        // 真实提问实测它带回的几乎全是噪声（TODO P55 B）。关着的时候块外的
        // 记忆不再被检索续期——装不进记忆块又满 30 天没碰的，会被清理。
        if (mem_sys) |*ms| {
            if (related_text) |rt| allocator.free(rt);
            related_text = null;
            if (switcher.settings.related_memory_retrieval) {
                var rel_arena = std.heap.ArenaAllocator.init(allocator);
                defer rel_arena.deinit();
                related_text = memory_ops.retrieveRelated(ms, allocator, rel_arena.allocator(), input, mem_block_ids.items);
            }
        }
        // B7：检索续期完，再补跑第一次清理（每进程一次）。
        if (decay_ctx.injected and !decay_ctx.catchup_done) {
            decay_ctx.catchup_done = true;
            memory_ops.memoryDecayTask(@ptrCast(&decay_ctx)) catch |e| logger.warning("memory decay sweep failed: {}", .{e});
            // 清理可能删了行：本回合的 MemorySearch 快照别再端出刚删掉的那几条。
            if (mem_sys) |*ms| memory_search_tool.refreshIfNeeded(allocator, ms);
        }

        // 提示计数（事件记录用）。反思窗口 2026-12-11 并入提取，不再收集提问原文。
        message_count += 1;
        evbus.emit(.{ .user_query_start = {} }); // P3 event record

        // Arm Esc-recall: Esc during generation (interrupt) or within a few
        // seconds at the next empty prompt pulls this text back into the
        // editor for editing/resending.
        if (last_sent) |ls| allocator.free(ls);
        if (takeback_merged) |m| allocator.free(m);
        takeback_merged = null;
        takebackFreeExtras(); // ↑ 撤回不并预填：收回的补充消息没人用，放掉
        last_sent = allocator.dupe(u8, input) catch null;
        lineinput.recall_text = last_sent;

        // M8-deep: one fresh decision trace per query; /diagnose reads it
        // live instead of always synthesizing the static fallback.
        if (live_trace) |*t| t.deinit();
        if (allocator.dupe(u8, input)) |q| {
            live_trace = decision_trace.DecisionTrace.init(allocator, q);
        } else |_| {}

        // First link of the designed 7-phase chain. The static fallback in
        // runDiagnose carries this phase, but once live traces exist that
        // fallback never runs — without this step no live trace could ever
        // flag the memory tier as a diagnosis root cause.
        if (live_trace) |*t| {
            traceAddStep(t, .memory_retrieval, if (injected_count > 0) 0.8 else 0.3, "first user message", "memory block", if (injected_count > 0) "e-decay + topic-cosine injection (anchored on the first message)" else "no memories injected", 0, allocator) catch {};
        }

        // P6-③ + F1（2026-11-15 前缀缓存修复）：per-question code context
        // 改为「请求时尾注入」——不再写进 history[0]（system 消息内部）。
        // 按问题变化的块放在消息序列头部，等于每个新问题都击穿网关前缀
        // 缓存（其后整段会话全价重读，M3 的阈值调优挡不住这种频率）。
        // 现在历史字节跨请求恒定；块以临时 user 消息追加在请求末尾随发
        // 随弃（见 codeContextOverlay），回合内多次迭代共享同一份字节。
        // 无命中时照旧清空——陈旧的代码上下文会误导。
        {
            const nb = code_index.buildContextBlock(allocator, io, input, 8);
            if (nb) |raw| {
                defer allocator.free(raw);
                var swap_needed = true;
                if (code_block) |cb| {
                    // Compare the RAW tail under the fixed preamble — the
                    // stored text is preamble + raw (wrapped below).
                    if (cb.len >= code_context_wrap_prefix.len and
                        std.mem.eql(u8, cb[0..code_context_wrap_prefix.len], code_context_wrap_prefix) and
                        std.mem.eql(u8, cb[code_context_wrap_prefix.len..], raw))
                    {
                        swap_needed = false;
                    }
                }
                if (swap_needed) {
                    // A trailing user message needs an explicit "reference,
                    // not a new request" frame so the model doesn't answer it.
                    const wrapped = allocator.print("{s}{s}", .{ code_context_wrap_prefix, raw }) catch null;
                    if (wrapped) |wtxt| {
                        if (code_block) |cb| allocator.free(cb);
                        code_block = wtxt;
                    }
                }
            } else if (code_block) |cb| {
                allocator.free(cb);
                code_block = null;
            }
        }
        // B5：合成请求尾注 = 代码上下文（可选）+ 读迹清单（file_read 的
        // 会话注册表快照，提示符时冻结）。读迹让模型全程知道"本会话读过
        // 哪些文件、各多少行"——折叠/瘦身后仍可一次零 IO 调用取回。
        {
            const read_list = file_read_mod.readFilesText(allocator);
            defer if (read_list) |rl| allocator.free(rl);
            const code_part: []const u8 = code_block orelse "";
            const has_list = read_list != null;
            const combined: ?[]u8 = blk: {
                if (code_part.len > 0 and has_list) {
                    break :blk allocator.print("{s}\nRecently read files (re-read with FileRead offset/limit to recall — repeats are cached):\n{s}", .{ code_part, read_list.? }) catch null;
                } else if (code_part.len > 0) {
                    break :blk allocator.dupe(u8, code_part) catch null;
                } else if (has_list) {
                    break :blk allocator.print("Reference context for the current session — not a new request.\nRecently read files (re-read with FileRead offset/limit to recall — repeats are cached):\n{s}", .{read_list.?}) catch null;
                }
                break :blk null;
            };
            // 追加段（2026-11-27 记忆修复批次 #10；修复批 B8 改）：相关记忆
            // 接在原有合成文本之后（上面三段的字节保持不变）。**会话笔记
            // 不再烘进 overlay_text**——它改为 agent 循环里每次迭代现取：
            // 长任务的回合中途写的笔记，本回合的下一个请求就要能看到
            // （回合内压缩把 tool_use 折掉之后，尾注是唯一载体）；尾消息
            // 本就逐轮变化（历史在长），刷新它没有前缀缓存代价。
            var full: ?[]u8 = combined;
            const related_part: []const u8 = related_text orelse "";
            if (related_part.len > 0) {
                const base: []const u8 = full orelse "";
                const lead: []const u8 = if (base.len > 0) "\n" else "";
                if (allocator.print("{s}{s}{s}", .{ base, lead, related_part })) |joined| {
                    if (full) |old| allocator.free(old);
                    full = joined;
                } else |_| {}
            }
            // 逐回合 git 状态（2026-12-08 效率批 A，util/env_context.zig）：
            // 环境块里的改动数是启动快照，这里每个提示符刷新一次，随请求
            // 尾注下发（回合内冻结——F1 契约不变）。只在仓库里、且启动探测
            // 不慢时做：提示符前不该为大仓的 untracked 扫描多等几百毫秒。
            if (env_git == .repo and !env_git_slow) {
                if (env_context.gitStatus(allocator, io)) |gs| {
                    defer allocator.free(gs);
                    const base: []const u8 = full orelse "";
                    const lead: []const u8 = if (base.len == 0) "Reference context for this turn — not a new request.\n" else "\n";
                    // status_text 要么是字面量，要么是 status_owned（只有后者要释放）。
                    var status_owned: ?[]u8 = null;
                    defer if (status_owned) |so| allocator.free(so);
                    const status_text: []const u8 = if (std.mem.eql(u8, gs, "clean"))
                        "Git status: clean (no changes vs HEAD)"
                    else blk: {
                        status_owned = allocator.print("Git status (working tree vs HEAD):\n{s}", .{std.mem.trimEnd(u8, gs, "\n")}) catch null;
                        break :blk status_owned orelse gs;
                    };
                    if (allocator.print("{s}{s}{s}", .{ base, lead, status_text })) |joined| {
                        if (full) |old| allocator.free(old);
                        full = joined;
                    } else |_| {}
                }
            }
            if (full) |ft| {
                if (overlay_text) |ot| allocator.free(ot);
                overlay_text = ft;
            } else if (overlay_text) |ot| {
                allocator.free(ot);
                overlay_text = null;
            }
        }

        // Agent loop
        var agent_iterations: usize = 0;
        // TTFT auto-retries left this turn: a gateway that accepted the
        // request but sent no first byte gets killed at the TTFT deadline
        // (provider-side) and transparently retried — "发了消息模型一直
        // 没响应" self-heals instead of idling on the 180s watchdog.
        var ttft_retries: u8 = 0;
        // P4 auto-fix ladder budget: transient-error backoff retries this
        // turn (429 / network class; TTFT has its own counter above).
        var auto_fix_retries: u8 = 0;
        // P2.5 提炼优先梯子预算：每回合最多 2 次 LLM 深压，防压缩→膨胀
        // →再压缩循环烧钱；预算尽或 LLM 不可用 → φ 截断兜底。
        var deep_compacts: u8 = 0;
        // T4.1 摘要熔断：回合开始衰减 cooldown（连败 3 次熔断后按
        // 1→2→4→8 回合退避，期间梯子直落 φ，退尽后半开重试一次）。
        turn_history.summaryBreakerTurnTick();
        var result_blocks = std.ArrayList(llm.ContentBlock).empty;
        defer result_blocks.deinit(allocator);
        // One emergency compaction per turn on ContextOverflow — a second
        // overflow after compacting falls through to the manual hint.
        var overflow_compacted = false;
        // ① Turn summary: tokens accumulate across the turn's generations
        // and surface ONCE — in the status row the region FREEZES at turn
        // end — instead of a stat line after every generation.
        const turn_t0 = util_time.nowMillis();
        var turn_in: u64 = 0;
        var turn_out: u64 = 0;
        // ① Turn timing — same clock (util_time.nowMillis) and same
        // boundaries everywhere downstream: LLM = per generation
        // (llm_t0 → accepted response), tools = per batch (batch_t0 →
        // all results collected), turn = turn_t0 → teardown. Surfaced in
        // the frozen turn-end status row + ziv.log + .ziv/traces/*.jsonl.
        var turn_llm_ms: i64 = 0;
        var turn_llm_calls: u32 = 0;
        var turn_tool_ms: i64 = 0;
        var turn_tool_calls: u32 = 0;
        // 推理强度（2026-12-06，llm/effort.zig）：每回合读一次设置（提示符间
        // 可被 /effort 或外部改 settings.json 更新）。本轮用什么强度、要不要
        // 带思考提醒，都在每次请求前现算（effortForRequest / tailNote 只看
        // 即将发出的历史）——回合循环里不再保存任何策略状态。
        const effort_setting = effort_mod.parseSetting(switcher.settings.reasoning_effort) orelse .max;
        // 回合累计思考 token：只用于显示（冻结行）和预算重发时提醒里的数字。
        var turn_reasoning_tokens: u64 = 0;

        // The live region (status row + prompt-identical input row) now
        // spans the WHOLE turn: begun once here, ended once after the
        // loop. Generations and tool rounds only swap the STATUS text —
        // the input row never disappears mid-turn (the old per-phase
        // begin/end flickered the bottom two rows on every iteration).
        // Transcript prints inside the loop go through `ow` (region-aware);
        // only the region lifecycle calls below keep `w`.
        turn_clock.turnStart(turn_t0);
        lineinput.regionBegin(w, "⏳ 本轮 0.0s · 累计 0.0s · Esc 中断 · Enter 排队");
        // 压后回执（每回合一次）：压缩确实发生过之后打一行"已压缩至 X% —
        // 继续本回合"。压前的预警是提示符百分比标红（CONTEXT_WARN_PCT）——
        // 旧的 ≥80% 转录提示行（v0.7.7）已不在。
        var ctx_warned = false;

        // Per-turn read (hot-reloadable): settings.json agent_loop_limit,
        // clamped at parse. The hard 50 cut mid-investigation on a
        // debugging marathon (53 tools / 29 min) motivated the knob +
        // the 「继续」 prefill below.
        const max_agent_iters: usize = @max(1, switcher.settings.agent_loop_limit);

        while (agent_iterations < max_agent_iters) : (agent_iterations += 1) {
            // Compaction check + context estimate in one pass. (v0.7.6:
            // the old per-turn WRITE cap (15) is gone — the Claude-Code/
            // Codex model gates on CONTEXT PRESSURE, not write counts:
            // compaction runs first, and only when the estimate stays
            // above the guard AFTER compacting does the turn end. Long
            // multi-file tasks now run to completion inside one turn.)
            // P2.5 提炼优先压力梯子（2026-11-07 定纲：信息先提炼存续，
            // 截断只兜底，回合尽量不断——"任务能一直往下执行，信息能一直
            // 压缩"）。收敛性由 turn/history.zig 的滚动压缩不变量测试锁定。
            //   ≤75%     不动（COMPACT_ONSET；提示符 ≥80% 标红）
            //   >75%     LLM 深压（摘要+近5轮原文+瘦身）——信息以摘要滚动存续
            //   不可用    φ 截断 + 瘦身（maybeCompact 旧路径，有损兜底）
            //   仍 >92%  收窄保留窗（keep=2）再深压；再不行 φ 硬砍
            //   仍 >92%  病态（单条消息/系统提示自身超窗）——唯一断点
            {
                // fix #3（2026-11-15 长链路效率）：每轮迭代重估。est_ctx 原先
                // 只在回合开始算一次、压缩分支内更新——回合内工具轮追加的
                // 消息对梯子全盲，长链路一路"ok"到撞网关 400，再走有损
                // phi 应急。现在增长可见，梯子按设计走 hybrid 提炼。O(n)
                // 扫描在历史有界的前提下可忽略（≤50 轮 × 有界消息数）。
                est_ctx = turn_history.estimateHistoryTokens(history.items);
                const ceiling = effectiveContextCeiling(&switcher);
                // F2：梯子读校准刻度——字符估算 × 会话系数（首响应后归真）。
                var est_eff = turn_history.applyCalibration(est_ctx, token_calib);
                const level = turn_history.pressureLadder(est_eff, ceiling);

                // 提炼可用性：开关开 + provider 可达 + full 档（flash/本地
                // 档不付摘要往返）+ 预算未尽 + 历史够长（hybrid 无从下刀
                // 的短史走 φ）。
                const prov_ok = switcher.getProvider() catch null;
                const deep_ok = switcher.settings.auto_deep_compact and prov_ok != null and
                    llm.provider.capabilityTier(switcher.modelName(), switcher.backend) == .full and
                    deep_compacts < 2 and history.items.len > 8 and
                    !turn_history.summaryBreakerOpen();

                if (level != .ok) {
                    if (deep_ok and level == .extract) {
                        deep_compacts += 1;
                        const before_pct = est_eff * 100 / ceiling;
                        std.Io.Writer.print(ow, "\x1b[2m  [上下文 {d}% — 自动提炼压缩（LLM 摘要 + 近5轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
                        // 压缩是主线程上的同步 LLM 调用（长历史可达数十秒）
                        // ——状态行先声明在做什么，否则这块是"死屏"窗口
                        // （2026-12-09；动画做不了，先把"在等"说清楚）。
                        lineinput.regionStatus(w, "⏳ 提炼压缩中 · LLM 摘要（长历史可能数十秒）· Esc 稍后可中断生成");
                        std.Io.File.Writer.flush(&file_writer) catch {};
                        try std.Io.File.Writer.flush(&file_writer);
                        turn_history.compactHistoryKeep(&history, &switcher, &log, allocator, ow, &file_writer, &total_input_tokens, &total_output_tokens, &facts_block, "", turn_history.HYBRID_KEEP) catch {};
                        est_ctx = turn_history.estimateHistoryTokens(history.items);
                        est_eff = turn_history.applyCalibration(est_ctx, token_calib);
                        if (live_trace) |*t| {
                            var tb: [96]u8 = undefined;
                            const desc = std.mem.print(&tb, "deep ~{d}% -> ~{d}%", .{ before_pct, est_eff * 100 / ceiling }) catch "deep compact";
                            traceAddStep(t, .context_assembly, 0.85, "context pressure", desc, "llm extraction", 0, allocator) catch {};
                        }
                    } else if (deep_ok and level == .emergency) {
                        // 收窄保留窗再提炼：keep=2 是信息保全的最后一级。
                        deep_compacts += 1;
                        const before_pct = est_eff * 100 / ceiling;
                        std.Io.Writer.print(ow, "\x1b[2m  [上下文 {d}% — 紧急提炼（摘要 + 近2轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
                        lineinput.regionStatus(w, "⏳ 紧急提炼中 · LLM 摘要（长历史可能数十秒）");
                        std.Io.File.Writer.flush(&file_writer) catch {};
                        try std.Io.File.Writer.flush(&file_writer);
                        turn_history.compactHistoryKeep(&history, &switcher, &log, allocator, ow, &file_writer, &total_input_tokens, &total_output_tokens, &facts_block, "", 2) catch {};
                        est_ctx = turn_history.estimateHistoryTokens(history.items);
                        est_eff = turn_history.applyCalibration(est_ctx, token_calib);
                        if (live_trace) |*t| {
                            var tb: [96]u8 = undefined;
                            const desc = std.mem.print(&tb, "emergency keep=2 ~{d}% -> ~{d}%", .{ before_pct, est_eff * 100 / ceiling }) catch "emergency compact";
                            traceAddStep(t, .context_assembly, 0.9, "context pressure", desc, "llm extraction (narrow)", 0, allocator) catch {};
                        }
                    }

                    // 压后目标（2026-11-08）：压完要真的小——首轮深压后仍
                    // >45% 且预算未尽，收窄保留窗再压一轮（回合内工具结果
                    // 折叠由 applyHybridLayout 统一处理）。原先 <75% 即停。
                    if (deep_compacts == 1 and level == .extract) {
                        const pct_now = @as(f64, @floatFromInt(est_eff)) / @as(f64, @floatFromInt(ceiling));
                        const prov2 = switcher.getProvider() catch null;
                        // 熔断器开着就不发（第三轮复审 I-4）：首轮深压刚把熔断器打满时，
                        // 这第二发温度 0、同一份转录，多半再失败一次——白付。
                        if (pct_now > turn_history.POST_COMPACT_TARGET and prov2 != null and
                            !turn_history.summaryBreakerOpen() and
                            switcher.settings.auto_deep_compact and
                            llm.provider.capabilityTier(switcher.modelName(), switcher.backend) == .full and
                            history.items.len > 8)
                        {
                            deep_compacts += 1;
                            const before_pct = est_eff * 100 / ceiling;
                            std.Io.Writer.print(ow, "\x1b[2m  [压后仍 {d}%（目标 ≤45%）— 收窄再提炼（摘要 + 近2轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
                            lineinput.regionStatus(w, "⏳ 收窄再提炼中 · LLM 摘要（长历史可能数十秒）");
                            std.Io.File.Writer.flush(&file_writer) catch {};
                            try std.Io.File.Writer.flush(&file_writer);
                            turn_history.compactHistoryKeep(&history, &switcher, &log, allocator, ow, &file_writer, &total_input_tokens, &total_output_tokens, &facts_block, "", 2) catch {};
                            est_ctx = turn_history.estimateHistoryTokens(history.items);
                            est_eff = turn_history.applyCalibration(est_ctx, token_calib);
                        }
                    }

                    // 提炼不可用/没压够 → φ 截断 + 瘦身（有损兜底）。ceiling
                    // 透传：用户配置的窗口（effectiveContextCeiling）优先于
                    // 静态表，否则 override 下 phi 的内部门槛永远不满足。
                    // 闭环修复 ②（2026-11-15 审计）：maybeCompact 内部用【裸
                    // 估算】对 61.8%×ceiling 的门槛，而梯子用【校准值】——
                    // calib>1.22 时会「梯子说必须压、phi 按兵不动」，随后被
                    // 误诊为『提炼与截断均已用尽』。把 ceiling÷calib 传入：
                    // 裸估算对 ceiling/calib ⟺ 校准估算对 ceiling，两把尺
                    // 子归一（token_calib 夹逼 [0.5,3.0]，除法无溢出）。
                    if (turn_history.pressureLadder(est_eff, ceiling) != .ok) {
                        const phi_ceiling: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(ceiling)) / token_calib)));
                        const cmp_ev = turn_history.maybeCompact(&history, allocator, ow, &file_writer, &log, &facts_block, switcher.modelName(), switcher.backend, phi_ceiling);
                        est_ctx = cmp_ev.tokens;
                        est_eff = turn_history.applyCalibration(est_ctx, token_calib);
                        if (cmp_ev.compacted) {
                            if (live_trace) |*t| {
                                var tb: [96]u8 = undefined;
                                const desc = std.mem.print(&tb, "phi+slim ~{d} -> ~{d} tok", .{ cmp_ev.before_tokens, cmp_ev.tokens }) catch "phi+slim";
                                traceAddStep(t, .context_assembly, 0.8, "context pressure", desc, "auto-compaction", 0, allocator) catch {};
                            }
                        }
                    }

                    // 唯一断点：一切手段后仍 >92% —— 病态情形（单条消息或
                    // 系统提示自身超窗，压缩无从下手）。
                    const pct_final = @as(f64, @floatFromInt(est_eff)) / @as(f64, @floatFromInt(ceiling));
                    if (pct_final > 0.92) {
                        const pct100: u32 = @intFromFloat(pct_final * 100.0);
                        std.Io.Writer.print(ow, "\x1b[2m  [上下文 {d}% — 提炼与截断均已用尽仍超窗（单条消息/系统提示过大？）。本回合到此为止，发送新消息继续；/clear 可立即释放]\x1b[0m\n", .{pct100}) catch {};
                        try std.Io.File.Writer.flush(&file_writer);
                        break;
                    }
                    if (!ctx_warned) {
                        ctx_warned = true;
                        std.Io.Writer.print(ow, "\x1b[2m  [上下文已压缩至 {d}% — 继续本回合]\x1b[0m\n", .{est_eff * 100 / ceiling}) catch {};
                        try std.Io.File.Writer.flush(&file_writer);
                    }
                }
            }

            // Get provider
            const prov = switcher.getProvider() catch |err| {
                lineinput.regionEnd(w);
                if (err == error.MissingApiKey) {
                    try std.Io.Writer.print(ow, "  [No API key for {s} — use /config to set it]\n\n", .{switcher.backendLabel()});
                } else {
                    try std.Io.Writer.print(ow, "  [Provider error: {}]\n\n", .{err});
                }
                try std.Io.File.Writer.flush(&file_writer);
                break;
            };

            // Call LLM with full history
            if (live_trace) |*t| {
                var ctx_buf: [96]u8 = undefined;
                const out_desc = std.mem.print(&ctx_buf, "history={d} ctx~{d}t", .{ history.items.len, est_ctx }) catch "history";
                traceAddStep(t, .context_assembly, if (est_ctx < MAX_CONTEXT_TOKENS) 0.9 else 0.5, "messages + memory block", out_desc, "compaction-checked assembly", 0, allocator) catch {};
            }
            // Pre-call log demoted to debug: the user-facing summary line after
            // the call carries model/history/tokens — printing both cluttered
            // the REPL with a duplicate [INF] line per turn.
            logger.debug("LLM call: model={s} history_len={d} max_tokens={d}", .{
                switcher.modelName(), history.items.len, switcher.settings.max_tokens,
            });
            // Stream the response: text deltas print live as they arrive.
            const llm_t0 = util_time.nowMillis();
            var had_thinking = false;
            // 强度与思考提醒都只看"即将发出的请求"（llm/effort.zig）：
            //   · 强度：规划轮 / plan 模式 / 待发给模型的工具结果里有报错 → high，
            //     其余续轮 low；固定档逐字照办（null = 不发参数）。
            //   · 提醒：上一轮想过头（且不是写文件的那一轮），或累计每满一步。
            //     它是这一次请求的一次性尾注——请求失败重发时，同一个请求
            //     重新得到同一条提醒，不存在"装填后丢失"。
            const view = effort_mod.RequestView{ .msgs = history.items, .plan_mode = current_mode == .plan };
            const round_effort = effort_mod.effortForRequest(effort_setting, view);
            const note = effort_mod.tailNote(effort_setting, view);
            // 这次请求实际带出去的提醒（预算重发时会换成另一条）：产生回应
            // 时记到助手消息上，护栏的累计计数由此得出。
            var sent_note: ?effort_mod.TailNote = note;
            if (note) |n| {
                var ntb: [16]u8 = undefined;
                std.Io.Writer.print(ow, "\x1b[2m  [思考护栏 · 上一轮 {s} tok —— 本次请求已带提醒：少想多做]\x1b[0m\n", .{format_mod.writeCompactTokens(&ntb, n.round_tokens)}) catch {};
            }
            // 思考护栏 · 流式截断：auto 档的普通续轮，本轮思考超过预算就
            // 中止、原样重发并带提醒（一次）。预算与文案同样是请求的函数。
            var guard_cut = false;
            var cut_buf: [effort_mod.NUDGE_MAX_BYTES]u8 = undefined;
            const cut = effort_mod.roundBudget(effort_setting, view);
            const guard: ?stream_mod.Guard = if (cut) |c|
                .{ .budget_tokens = c.budget_tokens, .note = effort_mod.writeCutNote(&cut_buf, c) }
            else
                null;
            // F1: ephemeral code-context tail — request-only, freed with the
            // iteration（拼装见 buildIterTail：代码上下文/相关记忆 + 会话
            // 笔记 + 思考提醒）。
            const iter_tail: ?[]u8 = try buildIterTail(allocator, overlay_text, note);
            defer if (iter_tail) |t| allocator.free(t);
            const tail_for_request: ?[]const u8 = iter_tail orelse overlay_text;
            const ctx_overlay: ?[]llm.Message = try codeContextOverlay(allocator, history.items, tail_for_request, turn_t0);
            defer if (ctx_overlay) |ov| freeCodeContextOverlay(allocator, ov);
            const req_msgs: []const llm.Message = ctx_overlay orelse history.items;
            const first_resp = stream_mod.streamComplete(prov, cron_ptr, req_msgs, .{
                .max_tokens = switcher.settings.max_tokens,
                .temperature = 0.7,
                .reasoning_effort = round_effort,
                // Declare the tools so the model can actually call them.
                .tools = reg.toolSpecs(),
                // Interactive stream: the UI loop's cancel flag (P2) —
                // Esc/Ctrl-C fails the pump's idle wait cross-thread.
                .cancel_flag = null, // set by streamComplete's StreamJob
            }, r, w, ow, &file_writer, allocator, &had_thinking, guard, &guard_cut) catch |err| {
                // Every failed attempt enters the live trace — TTFT
                // timeouts, gateway errors, the backoff retries between
                // them (2026-11-07: a session lost 17.7 s to a dead gateway
                // and /trace showed three empty steps). Esc is user intent,
                // not a failure: left out so /diagnose's weak-step scan
                // does not blame the model for a cancel.
                if (err != error.EscCancelled) {
                    if (live_trace) |*t| {
                        var eb: [64]u8 = undefined;
                        const why = std.mem.print(&eb, "error: {s}", .{@errorName(err)}) catch "error";
                        traceAddStep(t, .llm_generation, 0.0, "history + system prompt", "error", why, @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
                    }
                }
                // The region stays up through streamComplete's error
                // returns — turn-ENDING paths drop it before printing,
                // turn-CONTINUING paths print above it.
                if (err == error.EscCancelled) {
                    // Esc: abort this exchange and pull the input back into
                    // the editor — restore AND rewind in one step (CC
                    // v2.1.73 parity): the unanswered user message also
                    // leaves the conversation, so resubmitting never
                    // duplicates it.
                    lineinput.regionEnd(w);
                    if (lineinput.on_takeback) |cb| cb(lineinput.takeback_ctx);
                    lineinput.rewind_pending = false;
                    evbus.emit(.user_concern_raised); // 用户打断 = 会话信号（2026-12-11）
                    try std.Io.Writer.print(ow, "\n  [Esc — 已中断，输入已撤回，可直接编辑重发]\n", .{});
                    takebackNote(ow, takeback_extras.items.len > 0);
                    try std.Io.Writer.print(ow, "\n", .{});
                    const back = takebackPrefillText(last_sent);
                    lineinput.recall_text = back;
                    lineinput.prefill_text = back;
                    lineinput.prefill_pending = true;
                    try std.Io.File.Writer.flush(&file_writer);
                    break;
                }
                if (err == error.FirstByteTimeout) {
                    // 监控的网络规则（2026-12-11 审查补）：无首字节响应就是一次
                    // 超时——它走自己的重试梯子、到不了下面那处计数，三次都在
                    // 这一支里发生，规则一次也看不到。
                    _ = live_llm_neterrs.fetchAdd(1, .monotonic);
                    // Gateway accepted the request but produced nothing
                    // within the (body-scaled) TTFT budget. Nothing was
                    // shown or stored yet, so a retry is invisible-safe:
                    // re-run this generation from the same history.
                    if (ttft_retries < 2) {
                        ttft_retries += 1;
                        // 2026-11-07: back off between TTFT retries (1s/2s)
                        // — an instant retry hammers a gateway that is
                        // already struggling, and each re-send re-bills the
                        // full input. 2026-12-09: 裸 sleepMs 换可中断等待
                        // ——Esc 也能撤回（与自动重试梯子同路径）。
                        const backoff_s: u32 = @intCast(ttft_retries);
                        std.Io.Writer.print(ow, "\x1b[2m  [网关 {d}s 无响应 — 退避 {d}s 后自动重试 {d}/2…]\x1b[0m\n", .{ @divTrunc(llm_watchdog.currentTtftMs(), 1000), backoff_s, ttft_retries }) catch {};
                        try std.Io.File.Writer.flush(&file_writer);
                        var tb_: [64]u8 = undefined;
                        const ttft_label = std.mem.print(&tb_, "网关无响应，退避后重试 {d}/2", .{ttft_retries}) catch "网关无响应，退避重试";
                        if (waitInterruptible(backoff_s * 1000, ttft_label, r, w, &file_writer)) {
                            lineinput.regionEnd(w);
                            if (lineinput.on_takeback) |cb| cb(lineinput.takeback_ctx);
                            lineinput.rewind_pending = false;
                            try std.Io.Writer.print(ow, "\n  [Esc — 已中断等待，输入已撤回，可直接编辑重发]\n", .{});
                            takebackNote(ow, takeback_extras.items.len > 0);
                            try std.Io.Writer.print(ow, "\n", .{});
                            const back = takebackPrefillText(last_sent);
                            lineinput.recall_text = back;
                            lineinput.prefill_text = back;
                            lineinput.prefill_pending = true;
                            try std.Io.File.Writer.flush(&file_writer);
                            break;
                        }
                        continue;
                    }
                    lineinput.regionEnd(w);
                    // 2026-11-07: three dead first-bytes = sustained outage,
                    // not a blip — fall into the shared error path below
                    // (one red label; the next move — retry, /model, Esc
                    // takeback — belongs to the user, CC-parity 2026-11-13).
                    try std.Io.Writer.print(ow, "\x1b[2m  [网关连续 3 次无首字节响应]\x1b[0m\n", .{});
                    try std.Io.File.Writer.flush(&file_writer);
                }
                logger.err("LLM call failed: {}", .{err});
                // Context overflow: compact once and retry instead of
                // stranding the session — every retry would otherwise send
                // the same oversized history and fail identically.
                if (err == error.ContextOverflow and !overflow_compacted) {
                    overflow_compacted = true;
                    // PreCompact 钩子（2026-12-12，P49 E19）：这是四条压缩路径里
                    // 不经 compactHistoryKeep 的两条之一——此前只有摘要式压缩
                    // 触发它，这里的 φ 截断 + 瘦身和 /compact phi 都不触发。
                    hooks_mod.preCompactHook(allocator, io);
                    turn_history.applyFactsUpdate(&history, &facts_block, allocator, turn_history.compactHistoryImpl(&history, allocator, facts_block));
                    // P2: a history of FEW messages with FAT tool results
                    // has nothing for φ to cut — the retry would send the
                    // same oversized payload and fail identically. Tier-3
                    // slimming is the only lever that bites there.
                    const ov_slim = turn_history.slimToolResults(history.items, allocator);
                    log.bumpEpoch();
                    if (ov_slim.slimmed > 0) {
                        std.Io.Writer.print(ow, "  [Context overflow — history auto-compacted, {d} tool outputs slimmed, retrying]\n", .{ov_slim.slimmed}) catch {};
                    } else {
                        std.Io.Writer.print(ow, "  [Context overflow — history auto-compacted, retrying]\n", .{}) catch {};
                    }
                    try std.Io.File.Writer.flush(&file_writer);
                    continue;
                }
                // P4 auto-fix ladder (unified): transient errors back off
                // and retry on their own before anything user-facing.
                // 账户并发占满（网关 429 + 错误码 1302）等的是"别的请求跑完"，
                // 不是每分钟配额窗口——走专用长梯子（见 error_recovery）。
                const account_limited = err == error.RateLimit and error_recovery.isAccountConcurrencyLimit(llm.provider.lastErrorDetail());
                if (error_recovery.backoffPlanFor(err, switcher.settings.auto_fix, auto_fix_retries, account_limited)) |plan| {
                    auto_fix_retries += 1;
                    if (err == error.RateLimit) {
                        _ = live_llm_429s.fetchAdd(1, .monotonic);
                    } else {
                        _ = live_llm_neterrs.fetchAdd(1, .monotonic); // 监控的网络规则（超时 / 连接被拒 / 被重置）
                    }
                    const max_retries: usize = if (account_limited)
                        error_recovery.ACCOUNT_LIMIT_WAITS_MS.len
                    else if (err == error.GatewayOverloaded)
                        error_recovery.GATEWAY_WAITS_MS.len
                    else
                        error_recovery.MAX_AUTO_RETRIES;
                    std.Io.Writer.print(ow, "\x1b[2m  [{s} — 退避 {d}s 后自动重试 {d}/{d}…]\x1b[0m\n", .{ plan.reason, plan.ms / 1000, auto_fix_retries, max_retries }) catch {};
                    try std.Io.File.Writer.flush(&file_writer);
                    var wb: [96]u8 = undefined;
                    const wait_label = std.mem.print(&wb, "{s} · 重试 {d}/{d}", .{ plan.reason, auto_fix_retries, max_retries }) catch plan.reason;
                    if (waitInterruptible(plan.ms, wait_label, r, w, &file_writer)) {
                        // Esc during the wait: same restore+rewind path as a
                        // generation-phase cancel.
                        lineinput.regionEnd(w);
                        if (lineinput.on_takeback) |cb| cb(lineinput.takeback_ctx);
                        lineinput.rewind_pending = false;
                        try std.Io.Writer.print(ow, "\n  [Esc — 已中断等待，输入已撤回，可直接编辑重发]\n", .{});
                        takebackNote(ow, takeback_extras.items.len > 0);
                        try std.Io.Writer.print(ow, "\n", .{});
                        const back = takebackPrefillText(last_sent);
                        lineinput.recall_text = back;
                        lineinput.prefill_text = back;
                        lineinput.prefill_pending = true;
                        try std.Io.File.Writer.flush(&file_writer);
                        break;
                    }
                    continue;
                }
                // 带图的请求被网关 400（2026-12-16，TODO P63）：模型 / 网关不收图——去掉历史里
                // 的图（留一行说明），记住"这个会话不收图"，同一回合重发一次。
                if (err == error.InvalidRequest and !images_rejected and historyHasImages(&history)) {
                    images_rejected = true;
                    const stripped = stripImagesFromHistory(allocator, &history);
                    std.Io.Writer.print(ow, "  \x1b[2m[网关拒绝了带图的请求（400）——已去掉 {d} 张图按纯文字重发；本会话不再附图，换多模态模型后新会话生效]\x1b[0m\n", .{stripped}) catch {};
                    try std.Io.File.Writer.flush(&file_writer);
                    continue;
                }
                lineinput.regionEnd(w);
                if (err == error.RateLimit) {
                    _ = live_llm_429s.fetchAdd(1, .monotonic); // monitor: real-429 evidence
                } else if (err == error.NetworkTimeout or err == error.ConnectionRefused or err == error.ConnectionResetByPeer) {
                    _ = live_llm_neterrs.fetchAdd(1, .monotonic);
                }
                // CC-parity error surface (2026-11-13, user call): retries
                // ran (auto ladder above); what remains is ONE red label +
                // the gateway's reason + the log pointer. The interactive
                // recovery menu and the「继续」prefill are GONE — Claude
                // Code ends the turn with a plain error label, keeps the
                // message in the conversation, and leaves the next move to
                // the user (Esc retract / ↑ rewind-on-recall, both armed
                // via rewind_pending below).
                lineinput.rewind_pending = true;
                // 2026-11-20：带上当前模型名——/model 切到无效名（plan/
                // --help 类事故）后请求全 404，用户感知"模型不响应"却
                // 无从归因；名字就在错误行里，一眼挂钩。
                try std.Io.Writer.print(ow, "  \x1b[31m[API Error: {s} — 当前模型: {s} ({s})]\x1b[0m\n", .{ @errorName(err), switcher.modelName(), switcher.backendLabel() });
                if (err == error.ContextOverflow) {
                    try std.Io.Writer.print(ow, "  [Still too long after compaction — try /compact phi or /clear]\n", .{});
                }
                // The gateway's own reason, surfaced through the provider's
                // structured error-detail channel (no more "see the [ERR]
                // log line above" — the reason belongs IN the interface).
                if (llm.provider.lastErrorDetail().len > 0) {
                    var db: [520]u8 = undefined;
                    const dline = std.mem.print(&db, "  \x1b[2m[网关返回: {s}]\x1b[0m\n", .{llm.provider.lastErrorDetail()}) catch "";
                    try std.Io.Writer.writeAll(ow, dline);
                }
                // Point at the persistent trail — the TUI mutes stderr, so
                // without this hint a session's diagnostics are invisible.
                if (logger.logFilePath().len > 0) {
                    var lb: [300]u8 = undefined;
                    const lline = std.mem.print(&lb, "  \x1b[2m[详细日志: {s}，上一会话在同目录 ziv.log.prev]\x1b[0m\n", .{logger.logFilePath()}) catch "";
                    try std.Io.Writer.writeAll(ow, lline);
                }
                try std.Io.Writer.writeAll(ow, "\n");
                try std.Io.File.Writer.flush(&file_writer);
                break;
            };

            if (guard_cut) {
                // 被中止的那次没有 usage 上报（流被掐断）：按预算计入，实际
                // 只多不少。重发产出的回应标成"带提醒产出"（护栏的累计计数
                // 由此得出），这一次计入两次 LLM 调用。
                if (cut) |c| {
                    sent_note = .{ .kind = c.kind, .round_tokens = c.budget_tokens, .turn_tokens = turn_reasoning_tokens + c.budget_tokens };
                    turn_reasoning_tokens += c.budget_tokens;
                    total_reasoning_tokens += c.budget_tokens;
                    turn_out += c.budget_tokens;
                    total_output_tokens += c.budget_tokens;
                }
            }
            // 网关不认 reasoning_effort：openai 后端已去参重试成功——整个会话
            // 提示一次（/effort 菜单里同样会标注"当前模型不支持"）。标志是
            // 会话级的：按回合存的话，之后每个回合的首轮都会再打一遍"已自动
            // 去掉该参数重发"，而那个回合根本没有重发。
            if (round_effort != null and !effort_notice_shown and openai_mod.effortRejected()) {
                effort_notice_shown = true;
                std.Io.Writer.print(ow, "\x1b[2m  [当前网关不支持 reasoning_effort —— 已自动去掉该参数重发，本会话按模型默认强度]\x1b[0m\n", .{}) catch {};
                try std.Io.File.Writer.flush(&file_writer);
            }
            // 工具调用参数是完整但非严格 JSON（2026-12-20）：与截断不同，
            // 这不是预算问题——升档/加倍重发只会复现同样的坏 JSON。已
            // 整份作废不执行；如实提示，重发由用户决定。
            if (first_resp.malformed_calls > 0) {
                std.Io.Writer.print(ow, "\x1b[33m  [{d} 个工具调用的参数不是合法 JSON（非截断——输出未到上限），未执行；重发通常复现同样结果]\x1b[0m\n", .{first_resp.malformed_calls}) catch {};
                try std.Io.File.Writer.flush(&file_writer);
            }

            // Reasoning-budget escalation: a thinking model can spend the
            // ENTIRE output cap on reasoning_content — zero visible text,
            // out == max_tokens. Resending at the same cap reproduces the
            // failure (the old "[…如非预期可重发]" advice was a trap), so
            // escalate the budget level by level instead.
            //
            // 2026-12-11（分诊 2026-12-09/10 的五次「三分钟只回一个词」）：
            //   · 判定从「0 个内容块」放宽到 reasoningAteBudget——正文只剩
            //     几个 token 同样是预算被思考吃光（那五次都是 16,382 思考 +
            //     2 个 token 的「状态」「IS」），此前被当成正常回答收下；
            //   · 重试分两步。auto 档先**降 low、预算不变**重发一次：上一批
            //     实测思考型模型在 low 下提取类任务思考为 0，加预算只是让
            //     失控的思考多跑一倍时间（16K 要三分多钟）。固定档不动档位
            //     （用户显式选的），照旧一级级加预算；降档重试也不加预算。
            var response = first_resp;
            var eff_cap = switcher.settings.max_tokens;
            var ate = llm.provider.reasoningAteBudget(response, eff_cap);
            const recovery_effort: ?llm.provider.ReasoningEffort = if (effort_setting == .auto) .low else null;
            var budget_retries: u32 = 0; // 这一轮因为预算被吃光多发的请求（收尾行的 LLM 次数要算上）
            var recovered_at_low = false; // 最终回答来自"关掉思考"的那次重发
            var retry_failed = false; // 重发本身没成（传输错误）——手里还是重试前的那份
            if (ate and (recovery_effort != null or eff_cap < stream_mod.MAX_OUTPUT_BUDGET)) {
                var esc_after_retry = false;
                var first_try = true;
                while (true) {
                    const prev_cap = eff_cap;
                    const same_cap = first_try and recovery_effort != null;
                    if (!same_cap) {
                        if (eff_cap >= stream_mod.MAX_OUTPUT_BUDGET) break;
                        eff_cap = @min(eff_cap * 2, stream_mod.MAX_OUTPUT_BUDGET);
                    }
                    first_try = false;
                    const retry_effort = recovery_effort orelse round_effort;
                    logger.info("budget escalation: out={d} (reasoning {d}) == cap {d} with no usable output, retrying at max_tokens={d} effort={s}", .{
                        response.usage.output_tokens, response.usage.reasoning_tokens, prev_cap, eff_cap, if (retry_effort) |e| e.name() else "default",
                    });
                    // 预算被思考吃光 = 想得过头的极端形态：auto 档重发时带上
                    // 提醒（同一份消息，只多一条尾注）。被丢弃的那次尝试不在
                    // 历史里——它的思考量、含它在内的回合累计由这里传进去。
                    var retry_tail: ?[]u8 = null;
                    defer if (retry_tail) |t| allocator.free(t);
                    var retry_overlay: ?[]llm.Message = null;
                    defer if (retry_overlay) |ov| freeCodeContextOverlay(allocator, ov);
                    var retry_msgs: []const llm.Message = req_msgs;
                    // 重发失败时手里还是重试前那一份——它是上一个 sent_note 那次
                    // 请求产出的，标注要跟着还原（2026-12-11 审查）。
                    const sent_before_retry = sent_note;
                    if (effort_mod.escalationNote(effort_setting, view, response.usage.reasoning_tokens, turn_reasoning_tokens + response.usage.reasoning_tokens)) |esc| {
                        sent_note = esc;
                        retry_tail = try buildIterTail(allocator, overlay_text, esc);
                        retry_overlay = try codeContextOverlay(allocator, history.items, retry_tail orelse overlay_text, turn_t0);
                        retry_msgs = retry_overlay orelse history.items;
                    }
                    if (same_cap) {
                        if (response.truncated_calls > 0) {
                            // 工具调用的参数被上限截断（2026-12-15）：不是"没有正文"，
                            // 是调用没发完——如实说。
                            std.Io.Writer.print(ow, "\x1b[2m  [{d} 个工具调用的参数被输出上限截断（输出 {d} tok 用满了上限 {d}），未执行 — 降为 low 以同一预算重试…]\x1b[0m\n", .{
                                response.truncated_calls, response.usage.output_tokens, prev_cap,
                            }) catch {};
                        } else if (response.usage.reasoning_tokens > 0) {
                            // 网关不报思考量时别写"思考 0 tok"（2026-12-11 审查）。
                            std.Io.Writer.print(ow, "\x1b[2m  [思考耗尽输出预算（思考 {d} tok，上限 {d}，正文只剩几个 token）— 降为 low 以同一预算重试…]\x1b[0m\n", .{
                                response.usage.reasoning_tokens, prev_cap,
                            }) catch {};
                        } else {
                            std.Io.Writer.print(ow, "\x1b[2m  [思考耗尽输出预算（输出 {d} tok 用满了上限 {d}，没有可用正文）— 降为 low 以同一预算重试…]\x1b[0m\n", .{
                                response.usage.output_tokens, prev_cap,
                            }) catch {};
                        }
                    } else if (response.truncated_calls > 0) {
                        std.Io.Writer.print(ow, "\x1b[2m  [{d} 个工具调用的参数被输出上限截断（输出 {d} tok = 上限 {d}），未执行 — 以 {d} tokens 预算重试…]\x1b[0m\n", .{
                            response.truncated_calls, response.usage.output_tokens, prev_cap, eff_cap,
                        }) catch {};
                    } else {
                        std.Io.Writer.print(ow, "\x1b[2m  [思考耗尽输出预算（输出 {d} tok = 上限 {d}，没有可用正文）— 以 {d} tokens 预算重试…]\x1b[0m\n", .{
                            response.usage.output_tokens, prev_cap, eff_cap,
                        }) catch {};
                    }
                    try std.Io.File.Writer.flush(&file_writer);
                    evbus.emit(.budget_burned); // 会话信号：这次请求的输出预算被思考吃光、正在重发
                    // 被丢弃的那次是真花了钱的：先记账再重发——重发被打断（Esc）
                    // 时这笔账此前会漏掉（2026-12-11 审查）。
                    total_input_tokens += response.usage.input_tokens;
                    total_output_tokens += response.usage.output_tokens;
                    total_cached_tokens += response.usage.cached_tokens;
                    turn_reasoning_tokens += response.usage.reasoning_tokens;
                    total_reasoning_tokens += response.usage.reasoning_tokens;
                    turn_in += response.usage.input_tokens;
                    turn_out += response.usage.output_tokens;
                    budget_retries += 1;
                    const next = stream_mod.streamComplete(prov, cron_ptr, retry_msgs, .{
                        .max_tokens = eff_cap,
                        .temperature = 0.7,
                        .reasoning_effort = retry_effort,
                        .tools = reg.toolSpecs(),
                        .cancel_flag = null,
                    }, r, w, ow, &file_writer, allocator, &had_thinking, null, null) catch |err2| {
                        if (err2 == error.EscCancelled) {
                            esc_after_retry = true; // the Esc recall below owns the messaging
                        } else {
                            retry_failed = true;
                            // 手里还是重试前那一份，它的用量上面已经记过账了：清零，
                            // 否则下面的通用记账会再记一遍（第二轮审查发现）。
                            response.usage = std.mem.zeroes(llm.provider.Usage);
                            response.ttft_ms = -1;
                            sent_note = sent_before_retry;
                            // 监控的网络 / 限速规则：预算重发里的这类失败也要计数
                            // （此前只有主路径的两处计）。
                            if (err2 == error.RateLimit) {
                                _ = live_llm_429s.fetchAdd(1, .monotonic);
                            } else if (err2 == error.NetworkTimeout or err2 == error.ConnectionRefused or err2 == error.ConnectionResetByPeer) {
                                _ = live_llm_neterrs.fetchAdd(1, .monotonic);
                            }
                            logger.info("budget escalation retry failed: {s}", .{@errorName(err2)});
                            std.Io.Writer.print(ow, "  \x1b[2m[预算重试失败：{s} — 下面保留的是重试前那一次的输出，不可用]\x1b[0m\n", .{@errorName(err2)}) catch {};
                        }
                        break;
                    };
                    response = next;
                    ate = llm.provider.reasoningAteBudget(response, eff_cap);
                    if (!ate) {
                        recovered_at_low = retry_effort == .low;
                        break; // recovered, or the retry failed in a way more budget won't fix
                    }
                }
                if (esc_after_retry) {
                    // Same restore+rewind path as the main Esc branch above.
                    lineinput.regionEnd(w);
                    if (lineinput.on_takeback) |cb| cb(lineinput.takeback_ctx);
                    lineinput.rewind_pending = false;
                    evbus.emit(.user_concern_raised); // 用户打断 = 会话信号（2026-12-11）
                    try std.Io.Writer.print(ow, "\n  [Esc — 已中断，输入已撤回，可直接编辑重发]\n", .{});
                    takebackNote(ow, takeback_extras.items.len > 0);
                    try std.Io.Writer.print(ow, "\n", .{});
                    const back = takebackPrefillText(last_sent);
                    lineinput.recall_text = back;
                    lineinput.prefill_text = back;
                    lineinput.prefill_pending = true;
                    try std.Io.File.Writer.flush(&file_writer);
                    break;
                }
                if (ate and !retry_failed) {
                    // 重试都没拿回可用的回答：照旧把这次的结果交给下面（空的
                    // 走"输出预算耗尽"提示；只剩几个 token 的照实说它是什么）。
                    if (response.truncated_calls > 0) {
                        std.Io.Writer.print(ow, "  \x1b[2m[重试后工具调用的参数仍被输出上限截断（上限 {d}）— 未执行；请调大 max_tokens，或把这一步拆小后重发]\x1b[0m\n", .{eff_cap}) catch {};
                    } else {
                        std.Io.Writer.print(ow, "  \x1b[2m[重试后模型仍把输出预算花在思考上（本轮思考 {d} tok）—{s}换模型，或 /clear 后继续]\x1b[0m\n", .{
                            response.usage.reasoning_tokens,
                            if (effort_setting == .auto) " 可以" else " 可 /effort auto（会自动降档重试）、",
                        }) catch {};
                    }
                    try std.Io.File.Writer.flush(&file_writer);
                }
                if (!ate and recovered_at_low) {
                    // 2026-12-11 真模型实测：需要推理的问题在 low（关闭思考）下会答错
                    // （「9.11 和 9.9 哪个大」答成 9.11 大）——用户得知道这份回答是
                    // 怎么来的。
                    std.Io.Writer.print(ow, "  \x1b[2m[这次的回答是关闭思考（low）后重试得到的——需要推理的问题可能答错；可以 /effort high 重问，或调大 max_tokens]\x1b[0m\n", .{}) catch {};
                    try std.Io.File.Writer.flush(&file_writer);
                }
            } else if (ate) {
                // 固定档 + 预算已是上限：梯子走不了，但不能一声不吭地把残句当回答。
                if (response.truncated_calls > 0) {
                    std.Io.Writer.print(ow, "  \x1b[2m[工具调用的参数被输出上限截断（上限 {d}），未执行——请调大 max_tokens，或把这一步拆小后重发]\x1b[0m\n", .{eff_cap}) catch {};
                } else {
                    std.Io.Writer.print(ow, "  \x1b[2m[思考用光了输出预算（本轮思考 {d} tok，上限 {d}），正文只剩几个 token——这次回答不可用；/effort auto 会自动降档重试，也可以调大 max_tokens]\x1b[0m\n", .{ response.usage.reasoning_tokens, eff_cap }) catch {};
                }
                try std.Io.File.Writer.flush(&file_writer);
            }

            logger.info("LLM response: stop={s} tokens_in={d} tokens_out={d} blocks={d}", .{
                @tagName(response.stop_reason),
                response.usage.input_tokens,
                response.usage.output_tokens,
                response.content.len,
            });

            // Track token usage — session totals plus the ① turn summary
            // (surfaced once, in the frozen turn-end status row).
            total_input_tokens += response.usage.input_tokens;
            total_output_tokens += response.usage.output_tokens;
            total_cached_tokens += response.usage.cached_tokens; // M3.1：前缀缓存命中
            turn_reasoning_tokens += response.usage.reasoning_tokens;
            total_reasoning_tokens += response.usage.reasoning_tokens;
            turn_in += response.usage.input_tokens;
            turn_out += response.usage.output_tokens;
            if (response.ttft_ms >= 0) { // streaming path only; -1 = unknown
                ttft_sum_ms += @intCast(response.ttft_ms);
                ttft_samples += 1;
                ttft_last_ms = response.ttft_ms;
            }
            // F2（2026-11-15）：用本响应实测 input_tokens 校准会话系数——
            // 估算对象 est_ctx 就是本次请求的字符估算（同一段历史，压缩分
            // 支未在请求与响应之间动过手）。梯子从下一次压力检查起读校准
            // 刻度。网关不报 usage 时 updateTokenCalibration 自行跳过。
            // 闭环修复 ③（审计）：分母补上尾注块——实测含 code context 尾
            // 注而 est_ctx 只估历史，不补会系统性高估 calib（尾注数百
            // token，短会话里偏差可观）。
            // 复审 N-9：会话笔记改为每迭代现取后不在 overlay_text 里了，
            // 分母要用本轮请求实际发出去的尾注（tail_for_request）。
            const overlay_tokens: u32 = if (tail_for_request) |tt| turn_history.estimateTextTokens(tt) else 0;
            turn_history.updateTokenCalibration(&token_calib, response.usage.input_tokens, est_ctx +| overlay_tokens);
            // Timing 口径: one window per generation, llm_t0 → accepted
            // response. The rare budget-escalation retry keeps the same
            // llm_t0, folding the discarded attempt into this window — a
            // bounded overcount, simpler than threading a second t0
            // through the escalation loop.
            turn_llm_calls += 1 + @as(u32, @intFromBool(guard_cut)) + budget_retries; // 截断 / 预算重发都是真的请求
            turn_clock.roundDone(turn_llm_calls); // StreamJob ticker mirror
            turn_llm_ms += util_time.nowMillis() - llm_t0;

            // Live decision trace: generation step — output carries the
            // token account and TTFT so /trace can answer "where did the
            // time go" without a separate /stats run.
            if (live_trace) |*t| {
                if (guard_cut) {
                    // 被截断的那次尝试没有 usage（流被掐断），单列一步——/trace
                    // 里能看到这一轮多花了一次请求，以及是护栏截的。
                    var cut_tb2: [96]u8 = undefined;
                    const cut_desc = std.mem.print(&cut_tb2, "reasoning past the {d}-token budget — aborted, resent with a note", .{cut.?.budget_tokens}) catch "thinking guard";
                    traceAddStep(t, .llm_generation, 0.5, "history + system prompt", cut_desc, "thinking guard", @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
                }
                const gen_conf: f64 = if (response.usage.output_tokens > 0) 0.9 else 0.4;
                const shape: []const u8 = if (response.content.len > 0) "content blocks" else "empty response";
                var ttft_buf: [24]u8 = undefined;
                const ttft_s: []const u8 = if (response.ttft_ms >= 0)
                    std.mem.print(&ttft_buf, "{d}ms", .{response.ttft_ms}) catch "?"
                else
                    "n/a";
                var desc_buf: [160]u8 = undefined;
                const out_desc: []const u8 = std.mem.print(&desc_buf, "{s} · in {d} / out {d} / cached {d} · ttft {s}", .{
                    shape, response.usage.input_tokens, response.usage.output_tokens, response.usage.cached_tokens, ttft_s,
                }) catch shape;
                traceAddStep(t, .llm_generation, gen_conf, "history + system prompt", out_desc, @tagName(response.stop_reason), @intCast(util_time.nowMillis() - llm_t0), allocator) catch {};
            }

            // Text/thinking deltas were already printed live by streamComplete;
            // tool calls too ([calling tool: X] on the stream event) — a
            // second announce here was pure duplication.
            for (response.content) |block| {
                switch (block) {
                    .tool_use => {},
                    .tool_result => |tr| {
                        const label = if (tr.is_error) "error" else "result";
                        try std.Io.Writer.print(ow, "  [tool {s}: ", .{label});
                        var at_ls = false;
                        try memory_ops.writeMarginLines(ow, tr.content, "  ", &at_ls);
                        try std.Io.Writer.writeAll(ow, "]\n");
                    },
                    else => {},
                }
            }
            _ = live_llm_calls.fetchAdd(1, .monotonic); // P3: health-check api-rate signal
            // ① The per-generation stat line is gone: in/out surfaces once,
            // in the turn-end status row the region freezes below.
            try std.Io.File.Writer.flush(&file_writer);

            // Append assistant response to history. The streaming aggregator
            // already produced REPL-owned blocks (strings duped onto the
            // session allocator; no DOM arena involved), so no deep copy
            // or arena release is needed here.
            const stop_reason = response.stop_reason;
            // Skip fully-empty responses: they pollute history, and the
            // Claude wire format would carry them as an empty-content
            // message some endpoints reject (OpenAI/Ollama skip them).
            if (response.content.len > 0) {
                try history.append(allocator, .{
                    .role = .assistant,
                    .content = response.content,
                    .timestamp = util_time.nowMillis(),
                    // 思考护栏的依据记在消息上（llm/effort.zig）：这一轮想了
                    // 多少、产生它的请求带没带提醒。判定因此只是下一个请求
                    // 的纯函数，回合循环里不用另存状态。
                    .reasoning_tokens = response.usage.reasoning_tokens,
                    .nudged = sent_note != null,
                });
            } else {
                // Empty with zero fanfare is the most confusing variant:
                // name the actual flavor instead of a blanket "resend".
                // ① budget exhausted (thinking burned the cap — escalation
                //    already tried up to stream_mod.MAX_OUTPUT_BUDGET);
                // ② reasoning-only output (no cap hit, still no text);
                // ③ plain empty (rare).
                if (stream_mod.outputBudgetExhausted(stop_reason, response.usage.output_tokens, eff_cap)) {
                    std.Io.Writer.print(ow, "  \x1b[2m[输出预算耗尽：模型生成 {d} tokens（达上限 {d}）但正文为空 — 思考型模型建议 /config 将「最大 tokens」调大（当前 {d}）后重发]\x1b[0m\n", .{
                        response.usage.output_tokens, eff_cap, switcher.settings.max_tokens,
                    }) catch {};
                } else if (had_thinking) {
                    std.Io.Writer.print(ow, "  \x1b[2m[模型只输出了思考过程（reasoning），未产出正文 — 重发通常可得到正文]\x1b[0m\n", .{}) catch {};
                } else {
                    std.Io.Writer.print(ow, "  \x1b[2m[模型返回空响应（0 内容块，stop={s}）— 如非预期可重发]\x1b[0m\n", .{@tagName(stop_reason)}) catch {};
                }
                try std.Io.File.Writer.flush(&file_writer);
                // Ownership never moved to history — release the (empty)
                // block slice ourselves; zero-length free is a no-op-safe.
                allocator.free(@constCast(response.content));
            }

            // Record in operation log
            _ = log.record("LLMResponse", input, "response", null, false, 0, "") catch {};
            if (live_trace) |*t| {
                traceAddStep(t, .response_postprocess, 0.95, "stream aggregation", "blocks appended to history", "REPL-owned copy", 0, allocator) catch {};
            }

            // Check if tool calling is needed
            if (stop_reason != .tool_use) break;

            // Execute tool calls — reuse result_blocks, clear from previous iteration
            result_blocks.clearRetainingCapacity();

            var has_tool_use = false;
            // Esc-cancel / worker-failure markers, hoisted to iteration
            // scope: the turn-break after the tool-result history append
            // (below) reads them from outside the `prepared` block.
            // batch_aborted = end the turn after this batch (Esc OR worker
            // failure); worker_failed = additionally skip finishToolCall
            // (no results exist — manual failure results were appended).
            // A user Esc does NOT skip finishToolCall: the cancelled batch
            // still yields one result per tool_use id, and those results
            // are exactly what the model must see on the next turn.
            var batch_aborted = false;
            var user_cancelled = false;
            var worker_failed = false;
            // Phase 1 (serial): permission gate + pre-execution backup for
            // every tool_use; approved calls are collected for phase 2.
            var prepared = std.ArrayList(turn_tools.PreparedCall).empty;
            var total_calls: u32 = 0;
            defer {
                for (prepared.items) |pc| {
                    if (pc.old_content) |oc| allocator.free(oc);
                }
                prepared.deinit(allocator);
            }

            // 本批次改文件的调用共用的快照 id（见下面 trackEdit 处的说明）。
            var batch_snap_id: ?[16]u8 = null;
            // Iterate the owned copy in history — the response was freed above.
            const last_assistant = history.items[history.items.len - 1].content;
            for (last_assistant) |block| {
                if (block == .tool_use) {
                    has_tool_use = true;
                    total_calls += 1;
                    const tc = block.tool_use;

                    // Find tool definition
                    const tool_def = reg.findByName(tc.name) orelse {
                        std.Io.Writer.print(ow, "  [Unknown tool: {s}]\n", .{tc.name}) catch {};
                        // History blocks own every string: the id must be
                        // duped (it borrows the assistant message's copy —
                        // freeing both was a double free) and literals too.
                        try result_blocks.append(allocator, .{ .tool_result = .{
                            .tool_use_id = try allocator.dupe(u8, tc.id),
                            .content = try allocator.dupe(u8, "Tool not found"),
                            .is_error = true,
                        } });
                        continue;
                    };

                    // Permission check (shared gate; auto mode may delegate
                    // the ambiguous ask case to the LLM classifier).先过门、
                    // 再备份（2026-12-15）：此前备份在门之前——被拒的编辑照样
                    // 写盘占一个快照槽，还带着一个回滚点。
                    const approved = try turn_ask.permissionGate(tool_def, tc.input, current_mode, &switcher, allocator, r, w, ow, &file_writer, &denial_state);
                    if (!approved) {
                        // 原因带给模型（此前一律 "denied by permission gate"）。
                        try result_blocks.append(allocator, .{ .tool_result = .{
                            .tool_use_id = try allocator.dupe(u8, tc.id),
                            .content = try allocator.dupe(u8, turn_ask.last_denial_reason orelse "denied by permission gate"),
                            .is_error = true,
                        } });
                        continue;
                    }

                    // Backup file before modification (for rollback support).
                    // 一个批次一个快照：批次里所有改文件的调用共用 batch_snap_id，
                    // 快照里存的是**批次开始前**各文件的样子（批次内同一文件的
                    // 第二次编辑看到的还是旧原件——两次编辑之间没有执行机会）。
                    // 回滚点因此按批次列（rollback.zig listRollbackPoints），
                    // 与快照的内容一致。
                    var snap_id: ?[16]u8 = null;
                    var snap_path: ?[]const u8 = null;
                    if (turn_tools.isFileModifyingTool(tc.name)) {
                        if (registry.getStringField(tc.input, "path")) |fp| {
                            // The /config toggle used to be a placebo —
                            // snapshots were taken unconditionally.
                            if (switcher.settings.checkpointing_enabled) {
                                if (batch_snap_id == null) batch_snap_id = newSnapshotId();
                                fhist.trackEdit(fp, batch_snap_id.?, io) catch {};
                                snap_id = batch_snap_id;
                                snap_path = fp;
                            }
                        }
                    }

                    // Capture pre-write bytes for the diff preview.
                    // renderCodeDiff runs post-execution (finishToolCall),
                    // when the old content is already gone.
                    var old_content: ?[]u8 = null;
                    var old_unavailable = false;
                    if (turn_tools.isFileModifyingTool(tc.name) and
                        registry.getStringField(tc.input, "old_string") == null and
                        registry.getStringField(tc.input, "content") != null)
                    {
                        if (registry.getStringField(tc.input, "path")) |fp| {
                            if (std.Io.Dir.cwd().statFile(io, fp, .{})) |st| {
                                if (st.size > DIFF_READ_CAP) {
                                    old_unavailable = true;
                                } else if (std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, fp, allocator, std.Io.Limit.limited(DIFF_READ_CAP))) |oc| {
                                    old_content = oc;
                                } else |read_err| {
                                    // FileNotFound → genuinely new file (all-green);
                                    // anything else → skip the preview rather than
                                    // mislabel the overwrite as a new file.
                                    if (read_err != error.FileNotFound) old_unavailable = true;
                                }
                            } else |stat_err| {
                                if (stat_err != error.FileNotFound) old_unavailable = true;
                            }
                        }
                    }
                    errdefer if (old_content) |oc| allocator.free(oc);

                    try prepared.append(allocator, .{
                        .call = .{ .tool_name = tc.name, .input = tc.input, .tool_use_id = tc.id },
                        .snap_id = snap_id,
                        .snap_path = snap_path,
                        .old_content = old_content,
                        .old_unavailable = old_unavailable,
                    });
                }
            }

            // Live decision trace: selection step (permission outcomes).
            if (live_trace) |*t| {
                if (total_calls > 0) {
                    const conf: f64 = if (total_calls == 0) 0.9 else @as(f64, @floatFromInt(prepared.items.len)) / @as(f64, @floatFromInt(total_calls));
                    var sel_buf: [96]u8 = undefined;
                    const out_desc = std.mem.print(&sel_buf, "approved={d} rejected={d}", .{ prepared.items.len, total_calls - prepared.items.len }) catch "selection";
                    traceAddStep(t, .tool_selection, conf, "tool_use blocks", out_desc, "permission gate", 0, allocator) catch {};
                }
            }

            // Phase 2: execute approved calls. partitionToolCalls groups
            // concurrency-safe tools into batches that run in parallel on
            // the e-bounded thread pool; unsafe tools run serially. Results
            // come back in the original call order.
            if (prepared.items.len > 0) {
                const call_view = try allocator.alloc(orchestration_mod.ToolCall, prepared.items.len);
                defer allocator.free(call_view);
                for (prepared.items, 0..) |p, i| call_view[i] = p.call;

                const batches = try orchestration_mod.partitionToolCalls(call_view, reg.definitions(), allocator);
                defer {
                    for (batches) |b| allocator.free(b.calls);
                    allocator.free(batches);
                }
                // P4: tool batches run on a WORKER thread; the UI loop
                // stays alive underneath — full editing during a long
                // Bash run, and the status row carries a LIVE clock (the
                // old static status could not tick because the main
                // thread WAS the executor). Esc has no effect here (tools
                // are not cancellable); it is consumed by the editor
                // pump, never leaked into the next prompt.
                const batch_t0 = util_time.nowMillis();
                const ToolJob = struct {
                    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
                    err: ?anyerror = null,
                    results: ?[]orchestration_mod.BatchResult = null,
                    fn run(
                        self: *@This(),
                        bts: []const orchestration_mod.ToolCallBatch,
                        al: std.mem.Allocator,
                        i_o: std.Io,
                        defs: []const registry.ToolDefinition,
                    ) void {
                        executeBatches(self, bts, al, i_o, defs);
                    }
                    fn executeBatches(
                        self: *@This(),
                        bts: []const orchestration_mod.ToolCallBatch,
                        al: std.mem.Allocator,
                        i_o: std.Io,
                        defs: []const registry.ToolDefinition,
                    ) void {
                        const res = orchestration_mod.executeBatches(bts, al, i_o, defs) catch |e| {
                            self.err = e;
                            self.done.store(true, .release);
                            return;
                        };
                        self.results = res;
                        self.done.store(true, .release);
                    }
                    /// Status text with the LIVE turn clock (UI loop side).
                    fn statusText(t0: i64, llm_rounds: u32, n_calls: usize, first_tool: []const u8, buf: []u8) []const u8 {
                        var eb: [24]u8 = undefined;
                        const elapsed = util_time.writeElapsed(&eb, util_time.nowMillis() - t0, .precise);
                        // Task progress (②: the task system existed but the
                        // TUI never surfaced it — "长任务进行到哪" answered
                        // at a glance). Empty store → segment omitted.
                        const ts = task_store.global();
                        var task_seg: [40]u8 = undefined;
                        const tseg: []const u8 = if (ts.count() > 0)
                            std.mem.print(&task_seg, " · 任务 {d}/{d}", .{ ts.completedCount(), ts.count() }) catch ""
                        else
                            "";
                        return if (n_calls == 1)
                            std.mem.print(buf, "⚙ 工具 {s}{s} · LLM {d}轮 · 回合 {s}", .{ first_tool, tseg, llm_rounds, elapsed }) catch "⚙ 执行工具"
                        else
                            std.mem.print(buf, "⚙ 执行 {d} 个工具（{s}…）{s} · LLM {d}轮 · 回合 {s}", .{ n_calls, first_tool, tseg, llm_rounds, elapsed }) catch "⚙ 执行工具";
                    }
                };
                var tool_job = ToolJob{};
                var tool_results: []orchestration_mod.BatchResult = undefined;
                // batch_aborted/user_cancelled live at iteration scope (see
                // their declaration above); set by the UI loop (Esc) or the
                // worker-failure path below. Tool results are still appended
                // to history so every tool_use id keeps a tool_result.
                // Interactive tools (AskUserQuestion, plan_approve — 复审
                // 🔴1) read stdin COOKED on the calling thread — running
                // them inside the worker would race the UI loop for fd 0
                // (pollInput/editorLiveKey 与工具体里的 streamDelimiter
                // 两个读者抢同一个 Reader)。Any batch containing one runs
                // synchronously (the pre-P4 shape; the y/N permission gate
                // already behaves this way). 凭 ToolDefinition.is_interactive
                // 判定——名字硬编码漏过 plan_approve 正是 🔴1 的事故形态。
                var has_interactive = false;
                for (prepared.items) |p| {
                    if (reg.findByName(p.call.tool_name)) |pdef| {
                        if (pdef.is_interactive) has_interactive = true;
                    }
                }
                // Fresh cancel slot per batch — a stale `true` from a
                // previous Esc would silently no-op every tool in this one.
                cancel_mod.toolBatchReset();
                // 工具附图的开关（FileRead 读图片）：按当前模型每批次前设置。
                image_prep.setModelAcceptsImages(!images_rejected and switcher.imageSupport() != .no);
                const th = if (has_interactive) null else std.Thread.spawn(.{}, ToolJob.run, .{ &tool_job, batches, allocator, io, reg.definitions() }) catch null;
                {
                    if (th) |t| {
                        t.detach();
                        // UI loop while the tools run: editor + live clock.
                        // 25 ms poll quantum (was 100): the loop is also the
                        // join point — a 1–20 ms FileRead/Grep batch used to
                        // cost a flat ~100 ms of wall time (traces: 101–106
                        // ms per batch, 5–7 batches per turn). Status-line
                        // throttle (500 ms) and cron drain keep their own
                        // clocks; 40 wakeups/s while a tool runs is nothing.
                        var last_status: i64 = 0;
                        var status_frame: usize = 0;
                        while (!tool_job.done.load(.acquire)) {
                            // 即时命令（2026-12-10 二期）：只读且只碰内存/文件的
                            // 命令不等轮间——工具在工作线程上跑，这里直接执行。
                            // 每圈都查：命令可能是上一段生成期间排进来的（那边
                            // 不执行），不必等新按键。取消中的批次不再接命令。
                            if (!user_cancelled) runMidturnCommands(&ctx, w, false);
                            const n = termio.pollInput(25);
                            if (n == 1) {
                                if (lineinput.editorLiveKey(r, w) and !user_cancelled) {
                                    // Esc/Ctrl-C during tools: cancel the
                                    // batch. An in-flight Bash is group-
                                    // killed by its watchdog (this is the
                                    // only escape from `timeout: 0`); not-
                                    // yet-started calls short-circuit to
                                    // "cancelled (not run)". The batch still
                                    // yields one result per tool_use id.
                                    user_cancelled = true;
                                    batch_aborted = true;
                                    cancel_mod.toolBatchCancel();
                                    lineinput.regionStatus(w, "⏳ 正在取消工具批次…");
                                    std.Io.File.Writer.flush(&file_writer) catch {};
                                }
                            } else if (n == 0 and !user_cancelled) {
                                // Quiet slice: drain due cron tasks (health
                                // check / memory decay) so a long batch no
                                // longer starves them for the whole turn.
                                live_est_tokens.store(@intCast(@min(turn_history.estimateHistoryTokens(history.items), std.math.maxInt(u32))), .monotonic); // 见提示符循环顶的同类注释
                                if (cron_ptr) |cp| cp.drainDue();
                                // 这里**不**重建记忆快照（第二轮审查发现）：工具线程上可能正有
                                // MemorySearch 在读它，重建 = 释放它正在读的内存。回合中清理
                                // 任务删掉的行，快照要等下一个提示符才跟上（只读、影响很窄）。
                                const now = util_time.nowMillis();
                                if (now - last_status >= 500) {
                                    last_status = now;
                                    status_frame += 1;
                                    // 2026-12-09：状态行首字符是 spinner 帧
                                    // ——长 Bash/watch 里文字与计时不变，
                                    // 转动的帧是"活着"的直接证据。
                                    const spin = format_mod.spinnerFrame(status_frame);
                                    // 子代理 dispatch 进行中 → 状态行换实时
                                    // 进度（agent 2/5：#1 ✓ · #2 t4 · …），
                                    // 其余工具维持泛化状态行。
                                    var asb: [128]u8 = undefined;
                                    if (agent_dispatch.liveSummary(&asb)) |live| {
                                        var lsb: [144]u8 = undefined;
                                        const with_spin = std.mem.print(&lsb, "{s} {s}", .{ spin, live }) catch live;
                                        lineinput.regionStatus(w, with_spin);
                                    } else {
                                        var sb: [104]u8 = undefined;
                                        var fb: [112]u8 = undefined;
                                        const plain = ToolJob.statusText(turn_t0, turn_llm_calls, prepared.items.len, prepared.items[0].call.tool_name, &sb);
                                        const with_spin = std.mem.print(&fb, "{s} {s}", .{ spin, plain }) catch plain;
                                        lineinput.regionStatus(w, with_spin);
                                    }
                                    std.Io.File.Writer.flush(&file_writer) catch {};
                                }
                            }
                        }
                        // The slot must not leak a `true` into later batches
                        // (subagent tool runs its own inner batches).
                        cancel_mod.toolBatchReset();
                        if (tool_job.results) |res| {
                            tool_results = res;
                        } else {
                            // The worker failed (alloc etc.). Returning here
                            // would strand every tool_use id without a
                            // tool_result — invalid history for strict APIs
                            // on the next request. Record failure results
                            // and end the turn gracefully instead.
                            // tool_results stays undefined — every use below
                            // is guarded by !worker_failed.
                            if (tool_job.err) |e| logger.err("tool batch worker failed: {}", .{e});
                            batch_aborted = true;
                            worker_failed = true;
                            for (prepared.items) |p| {
                                try result_blocks.append(allocator, .{ .tool_result = .{
                                    .tool_use_id = try allocator.dupe(u8, p.call.tool_use_id),
                                    .content = try allocator.dupe(u8, "tool batch failed (internal error); not executed"),
                                    .is_error = true,
                                } });
                            }
                            std.Io.Writer.print(ow, "  [工具批次内部错误 — 本回合结束，结果已按失败记录]\n", .{}) catch {};
                            try std.Io.File.Writer.flush(&file_writer);
                        }
                    } else {
                        // No thread: synchronous fallback (pre-P4 shape).
                        tool_results = try orchestration_mod.executeBatches(batches, allocator, io, reg.definitions());
                    }
                }

                // Worker failure is the ONLY path that skips finishToolCall
                // (results don't exist). A user cancel runs it normally —
                // the cancelled/partial results must land in history.
                if (!worker_failed) {
                    const results = tool_results;
                    defer allocator.free(results);

                    var batch_errors: u32 = 0;
                    // Fixed for the whole turn: the prompt every op in this
                    // batch belongs to — /rewind shows it beside each point.
                    const turn_label = turn_history.turnLabelAt(history.items, history.items.len);
                    for (prepared.items, 0..) |p_in, i| {
                        window_tools += 1;
                        var p = p_in;
                        // 报错的改文件调用：文件与快照一模一样就什么都还没改，
                        // 不记成回滚点（见 finishToolCall 的说明）。
                        if (results[i].result.is_error and p.snap_id != null) {
                            if (p.snap_path) |fp| {
                                p.file_unchanged = !fhist.snapshotChangedSince(p.snap_id.?, fp, io);
                            }
                        }
                        // history_len 传「工具结果入史之后」的长度：结果消息是紧跟着
                        // 追加的那一条（见 finishToolCall 的参数说明）。
                        const errored = try turn_tools.finishToolCall(p, results[i].result, allocator, &log, &result_blocks, w, ow, &file_writer, history.items.len + 1, util_time.nowMillis() - batch_t0, turn_label);
                        if (errored) {
                            batch_errors += 1;
                            // expected_stop (timeout kill / user cancel / declined
                            // question) is deliberate control flow — feeding it to an
                            // error-rate signal (at the time: the reflection window; now
                            // /diagnose and the exit archive's session signals) diagnosed a
                            // timeout-driven debugging marathon as "unstable
                            // environment" and stored that as a cross-session
                            // "insight" (2026-11-06).
                            if (!results[i].result.expected_stop) {
                                window_errors += 1;
                                evbus.emit(.{ .error_detected = .{ .errors = 1 } }); // P3 event record
                            }
                        }
                    }

                    // Timing 口径: one window per batch, dispatch
                    // (batch_t0) → all results collected; tools counted
                    // per call — a parallel batch folds each tool's time
                    // into the batch window (wall time, not exclusive).
                    turn_tool_ms += util_time.nowMillis() - batch_t0;
                    turn_tool_calls += @intCast(prepared.items.len);
                    // 下一轮升不升档不在这里记：强度判定直接读模型即将看到的
                    // 工具结果里的 is_error（effort.effortForRequest）——工具
                    // 不存在、被拒、执行出错一视同仁，也不受"本批没有可执行
                    // 调用"之类的分支影响。
                    // Live decision trace: execution step for this batch.
                    if (live_trace) |*t| {
                        const conf = 1.0 - @as(f64, @floatFromInt(batch_errors)) / @as(f64, @floatFromInt(prepared.items.len));
                        var step_buf: [96]u8 = undefined;
                        const out_desc = std.mem.print(&step_buf, "tools={d} errors={d}", .{ prepared.items.len, batch_errors }) catch "batch";
                        traceAddStep(t, .tool_execution, conf, "approved batch", out_desc, "permission gate + thread pool", @intCast(util_time.nowMillis() - batch_t0), allocator) catch {};
                    }
                }
            }

            if (!has_tool_use) break; // Safety: no tool_use blocks despite stop_reason

            // Append tool results as user message to history
            const result_slice = try result_blocks.toOwnedSlice(allocator);
            if (result_slice.len > 0) {
                try history.append(allocator, .{
                    .role = .user,
                    .content = result_slice,
                    .timestamp = util_time.nowMillis(),
                });
            }
            // P3b（2026-12-08）：长回合中途增量落盘——SessionStore.flush 只追加
            // self.persisted..history.len，避免数小时多步回合异常中断时整轮丢失
            // （主线程执行，遵守 SQLite THREADSAFE=2）。
            if (sess_store) |st| st.flush(history.items);

            // Esc-cancelled or internally-failed batch: the turn stops
            // HERE, with valid history — the tool results (cancelled /
            // partial / failure) are already appended, so the model sees
            // exactly what happened when the conversation resumes.
            if (batch_aborted) {
                lineinput.regionEnd(w);
                if (user_cancelled) {
                    std.Io.Writer.print(ow, "\n  [Esc — 工具批次已取消，回合结束。取消/部分结果已记录，可直接继续对话]\n\n", .{}) catch {};
                }
                try std.Io.File.Writer.flush(&file_writer);
                break;
            }

            // 轮间命令（2026-12-09 一期）：回合中排队的只读/设置类命令在
            // 这个安全点执行（工具批次已收尾、下一次请求还没发）——排在
            // 消息注入之前，这样 /mode plan、/model X 对下一轮请求就生效。
            runMidturnCommands(&ctx, w, true);
            // P4 mid-turn injection: messages the user typed + Enter'd
            // while the model was generating enter the conversation HERE —
            // the next iteration's request includes them, so supplements
            // land one tool-round later without interrupting anything.
            // T1.2 工具轮间续投：回合进行中完成的 bg 任务通知在同一位置
            // 并入（比等下一次用户发话更即时；同为 user 消息形态）。
            if (attachment.drainAndRender(allocator, ow)) |reminder| {
                const rb = try allocator.alloc(llm.ContentBlock, 1);
                rb[0] = .{ .text = reminder };
                try history.append(allocator, .{
                    .role = .user,
                    .content = rb,
                    .timestamp = util_time.nowMillis(),
                });
            }
            while (lineinput.queuedTake()) |qm| {
                const q = try allocator.dupe(u8, qm); // slot shifts on next take
                const qb = try allocator.alloc(llm.ContentBlock, 1);
                qb[0] = .{ .text = q };
                const q_at = util_time.nowMillis();
                try history.append(allocator, .{
                    .role = .user,
                    .content = qb,
                    .timestamp = q_at,
                });
                // 回合中追进来的用户话也是用户说的话：立的规矩当场收（同一个
                // 回合里之后派出的子代理就带得上）。时间戳与消息一致。
                if (mem_sys) |*ms| _ = ms.captureSessionRule(q, q_at);
                evbus.emit(.{ .user_query_start = {} });
                // Committed-style echo — ONLY when the queue-time echo
                // didn't already show it (null-w drain queues skip that).
                if (!lineinput.last_take_echoed) lineinput.regionEchoCommitted(w, q);
                std.Io.File.Writer.flush(&file_writer) catch {};
            }

            try std.Io.File.Writer.flush(&file_writer);
        }

        // T5.2：正常完成（region 存活到 teardown）才问 Stop——中断路径
        // （Esc/传输错误已提前撤 region）用户已显式叫停，不问续跑。
        const turn_completed_normally = lineinput.regionUp();
        // Turn over: the live region comes down HERE — one teardown for
        // every exit path (completion, error break, Esc). Paths that
        // already ended it before their own message printing arrive with
        // it down. A still-up region (normal completion) FREEZES: the ①
        // turn summary becomes the status row's final text, that row
        // stays as the transcript tail, and the next prompt renders
        // exactly where the input row was. Zero-usage turns (nothing was
        // generated) keep the plain regionEnd + spacer.
        if (turn_completed_normally) region_wr.flushTableBlock();
        // 2026-12-16 审查修正：此前写成 `if (regionUp()) { … if (usage>0) {完成} else {中断} }`——
        // 中断路径 region 已撤，整块被跳过，"⏱ 中断" 行和 turn(aborted) 日志从来没出过
        // （实测确认）；正常完成但 usage 为 0 的回合反而会走进"中断"分支。改按显式的
        // turn_completed_normally 分：正常且 usage>0 → 冻结完成行；其余 → regionEnd（幂等），
        // 其中非正常的打中断汇总。
        if (turn_completed_normally and turn_in + turn_out > 0) {
            var sb: [192]u8 = undefined;
            var llm_tb: [24]u8 = undefined;
            var tool_tb: [24]u8 = undefined;
            var total_tb: [24]u8 = undefined;
            var think_tb: [40]u8 = undefined;
            var ctb: [16]u8 = undefined;
            const think_seg: []const u8 = if (turn_reasoning_tokens > 0)
                (std.mem.print(&think_tb, " · 思考 {s}", .{format_mod.writeCompactTokens(&ctb, turn_reasoning_tokens)}) catch "")
            else
                "";
            // Non-empty fallback: regionStatus("") would erase the
            // region rows instead of freezing a summary.
            // 时长走 util/time.writeElapsed（分/时分级）；思考 token
            // （2026-12-06）只在 >0 时出现——优化/写功能类任务里它就是
            // 回合耗时的九成，一眼看出"时间花在想还是花在做"。
            const summary = std.mem.print(&sb, "✓ 完成 · in {d} → out {d} · LLM {d}次 {s} · 工具 {d}个 {s} · 总 {s}{s}", .{
                turn_in,
                turn_out,
                turn_llm_calls,
                util_time.writeElapsed(&llm_tb, turn_llm_ms, .precise),
                turn_tool_calls,
                util_time.writeElapsed(&tool_tb, turn_tool_ms, .precise),
                util_time.writeElapsed(&total_tb, util_time.nowMillis() - turn_t0, .precise),
                think_seg,
            }) catch "✓ 完成";
            lineinput.regionStatus(w, summary);
            // 冻结进转写的是完整原文：实时状态缓冲只有 96 字节
            // （lineinput.pending_status_buf），真实量级的回合里行尾的
            // 「· 思考 N」会被它切掉（2026-12-06 复查实测）。
            lineinput.regionFreeze(w, summary);
            // Same numbers into the persistent log — the frozen row
            // scrolls away; ziv.log is where post-mortems read.
            logger.info("turn: llm {d} calls {d}ms · tools {d} calls {d}ms · reasoning {d} tok · total {d}ms", .{ turn_llm_calls, turn_llm_ms, turn_tool_calls, turn_tool_ms, turn_reasoning_tokens, util_time.nowMillis() - turn_t0 });
        } else {
            lineinput.regionEnd(w);
            // Aborted/failed exits (Esc, TTFT give-up, transport error)
            // arrive with the region already down — the frozen-row
            // summary above never runs, so the turn's cost was silent
            // (2026-11-05 23:51 incident: 157.9s spent, TUI showed
            // nothing). Same breakdown, as a transcript line instead.
            if (!turn_completed_normally and (turn_llm_calls > 0 or turn_tool_calls > 0)) {
                var all_llm_tb: [24]u8 = undefined;
                var all_tool_tb: [24]u8 = undefined;
                var abort_tb: [24]u8 = undefined;
                var think_tb: [40]u8 = undefined;
                var ctb: [16]u8 = undefined;
                const think_seg: []const u8 = if (turn_reasoning_tokens > 0)
                    (std.mem.print(&think_tb, " · 思考 {s}", .{format_mod.writeCompactTokens(&ctb, turn_reasoning_tokens)}) catch "")
                else
                    "";
                const ts = task_store.global();
                var tseg_b: [48]u8 = undefined;
                const undone = ts.count() -| ts.completedCount();
                const tseg: []const u8 = if (undone > 0)
                    std.mem.print(&tseg_b, " · 未完任务 {d}（/tasks 查看）", .{undone}) catch ""
                else
                    "";
                std.Io.Writer.print(ow, "  \x1b[2m⏱ 中断 · LLM {d}次 {s} · 工具 {d}个 {s} · 已进行 {s}{s}{s} · 逐步耗时见 .ziv/traces/（/trace 直读）\x1b[0m\n", .{
                    turn_llm_calls,
                    util_time.writeElapsed(&all_llm_tb, turn_llm_ms, .precise),
                    turn_tool_calls,
                    util_time.writeElapsed(&all_tool_tb, turn_tool_ms, .precise),
                    util_time.writeElapsed(&abort_tb, util_time.nowMillis() - turn_t0, .precise),
                    think_seg,
                    tseg,
                }) catch {};
                logger.info("turn(aborted): llm {d} calls {d}ms · tools {d} calls {d}ms · reasoning {d} tok · total {d}ms", .{ turn_llm_calls, turn_llm_ms, turn_tool_calls, turn_tool_ms, turn_reasoning_tokens, util_time.nowMillis() - turn_t0 });
            }
            try std.Io.Writer.writeAll(w, "\n");
        }
        try std.Io.File.Writer.flush(&file_writer);

        // T5.2 Stop 钩子：回合收尾（全退出路径汇聚于此）。exit 2 = 阻止
        // 收工——把续跑指令塞进 auto_submit，下一轮立即自动发送；连续
        // 续跑上限 2（防钩子配置错误死循环），用户真实输入重置计数。
        // 仅正常完成且有实际生成的回合触发；若用户在回合尾排队了输入
        // （下方 queued 幸存者并槽会占用/覆盖 auto_submit），用户输入优
        // 先于续跑指令——这是声明语义，静默丢弃续跑。
        if (turn_completed_normally and turn_in + turn_out > 0 and hooks_mod.stopHook(allocator, io)) {
            if (stop_hook_continues < 2) {
                if (auto_submit == null) {
                    auto_submit = allocator.dupe(u8, "[stop-hook] 上一个回合被 Stop 钩子叫停收工；请检查结果完整性与未竟事项，必要时继续完成") catch null;
                    if (auto_submit != null) {
                        stop_hook_continues += 1;
                        std.Io.Writer.print(ow, "\x1b[2m  [Stop hook 阻止收工 — 自动续跑（{d}/2）]\x1b[0m\n", .{stop_hook_continues}) catch {};
                    }
                }
            } else {
                std.Io.Writer.print(ow, "\x1b[2m  [Stop hook 仍要求续跑 — 已达连续上限 2，交还控制权]\x1b[0m\n", .{}) catch {};
            }
        }

        // ③ Turn telemetry: persist the decision trace (per-step
        // durations, JSONL) before the next query re-inits it. Default
        // ON; ZIV_TRACE=0/false opts out. A failed write is a warning —
        // telemetry must never break a turn.
        if (live_trace) |*t| {
            const trace_off = blk: {
                const v = env.get("ZIV_TRACE") orelse break :blk false;
                break :blk std.mem.eql(u8, v, "0") or std.mem.eql(u8, v, "false");
            };
            if (!trace_off and t.getSteps().len > 0) {
                t.complete();
                var traces_buf: [std.fs.max_path_bytes]u8 = undefined;
                if (t.writeJsonlFile(io, zivroot.sub(&traces_buf, "traces"), allocator)) {
                    // /trace reads this path back — record it on success only.
                    var path_b: [160]u8 = undefined;
                    var tr2: [std.fs.max_path_bytes]u8 = undefined;
                    if (std.mem.print(&path_b, "{s}/{d}.jsonl", .{ zivroot.sub(&tr2, "traces"), t.started_at })) |p| {
                        turn_clock.setTracePath(p);
                    } else |_| {}
                    // T1:写后清增量(刚写的最新一份在保留窗内永不会被删)。
                    _ = decision_trace.pruneTraces(io, zivroot.sub(&tr2, "traces"), decision_trace.TRACES_KEEP, allocator);
                } else |e| {
                    logger.warning("trace persist failed: {}", .{e});
                }
            }
        }

        if (agent_iterations >= max_agent_iters) {
            try std.Io.Writer.print(w, "\x1b[2m  [Agent loop limit ({d}) reached — 重发任意消息接着跑（↑ 可取回最后输入）；上限经 settings.json 的 agent_loop_limit 调整]\x1b[0m\n", .{max_agent_iters});
            // Recoverable giveup: history stays legal, a fresh submit
            // resumes — no prefill (CC-parity: suggestions are skipped
            // after failures; the next move is the user's).
        }

        // Skill 工具门解除（2026-11-10 C 项）：门只管 skill 生效的那一个
        // 回合——回合一结束恢复全量（下一个 /skill 重新武装）。
        skills_mod.gate.disarm();

        // T1.3: topic-drift re-anchor — checked after EVERY completed turn
        // (cheap: ≤3 hash embeddings + one cosine), fires at most once. 另一个
        // 触发方：回合中（轮间安全点）落库的新事实，上一行提示符处没赶上。
        if (!mem_block_rebuilt and memory_block != null) {
            if (mem_sys) |*ms| {
                if (turn_history.topicVectorOfLastUserTurns(&history, allocator)) |cur| {
                    if (mem_topic_baseline) |base| {
                        const drift = turn_history.shouldReanchor(base, cur);
                        const landed = memory_ops.landedFactSeq() != mem_block_fact_seq;
                        if (drift or landed) {
                            if (reRankMemoryBlock(ms, &switcher, &history, &memory_block, &injected_count, &mem_block_ids, cur, allocator)) {
                                mem_block_rebuilt = true;
                                mem_block_fact_seq = memory_ops.landedFactSeq();
                                logger.info("memory: block re-ranked ({s})", .{if (drift) "topic drift, cosine < 0.618" else "facts landed"});
                                if (landed) {
                                    std.Io.Writer.print(w, "  \x1b[2m[新入库的记忆已并入本会话的记忆块（{d} 条）]\x1b[0m\n", .{injected_count}) catch {};
                                }
                            }
                        }
                    } else {
                        mem_topic_baseline = allocator.dupe(f32, cur) catch null;
                    }
                    allocator.free(cur);
                }
            }
        }

        evbus.emit(.{ .user_query_end = .{ .tools = window_tools, .errors = window_errors } }); // P3 event record

        // P4: queue survivors (queued during the FINAL stream, after the
        // last tool round) auto-send as the next turn via the single
        // auto_submit slot: a leading COMMAND goes alone (dispatchSlash
        // runs it at the loop top — no turn), otherwise the leading run of
        // messages is joined with '\n' as one multi-line message. Items
        // behind a command are taken by the loop-top refill, iteration by
        // iteration. The old take-one silently dropped every survivor
        // past the first.
        if (lineinput.queuedHas()) {
            // 复审 🟡3：槽位可能还持有 Stop 续跑指令或 wakeup prompt
            //（本回合尾静默段 drainDue 填入）——用户输入优先覆盖它们
            // 是声明语义，但覆盖必须先释放，否则每次撞车漏一块。
            if (auto_submit) |stale| allocator.free(stale);
            auto_submit = null;
            fillAutoSubmitFromQueue(allocator, &auto_submit);
        }

        try std.Io.Writer.writeAll(w, "\n");
        try std.Io.File.Writer.flush(&file_writer);
    }

    // 所有正常退出（/quit、Ctrl-D、双击 Ctrl-C）都汇到这里。第一件事就是
    // 把终端还给 shell——排在下面约 30 个资源回收的 defer 之前（2026-12-10）。
    releaseSessionTty(&tty_guard, &file_writer, &tty_released);
}

/// 退出时归还终端（2026-12-10）。此前它挂在 run() 最后才执行的 defer 上：
/// `Goodbye!` 打完，先跑关数据库 / join cron 线程 / 断 MCP 等约 30 个回收
/// defer，最后才弹协议 + 恢复模式。这段时间终端仍是 raw + kitty 协议，
/// 用户按的每个 Ctrl 键都以 CSI-u 进队列只累积不排空；回收一旦变慢、
/// 卡住或被 kill，这些字节就原样漏给 shell（zsh 显示成 `9;5u7;5u`），
/// 被信号杀掉时协议还永远留在终端里。现在：输出发完 → 弹协议 → 短暂
/// 沉降（丢掉在途的按键，见 termio.settleInput）→ 恢复模式 → 之后才回收。
/// 2026-12-17 起除函数末尾显式调用外还挂成 run() 的 defer：run 有两处提前
/// `return` 不经过末尾（读输入出错、Ctrl-D / 双击 Ctrl-C 退出）。
/// `released` 置位后 run() 的那两个 defer 不再重复 pop（重复弹会连带弹掉
/// 终端里更早的协议栈条目）。
fn releaseSessionTty(guard: *menu.RawGuard, file_writer: *std.Io.File.Writer, released: *bool) void {
    if (released.* or !guard.active) return;
    released.* = true;
    // 缓冲里的输出（Goodbye 等）先发完再弹协议：反过来的话终端会先切回
    // 旧按键编码，而这段输出之后才到。
    std.Io.File.Writer.flush(file_writer) catch {};
    termio.writeProtocol(false);
    termio.settleInput(80); // 等安静 80 ms（封顶 320 ms），不再固定 80 ms
    guard.restore();
    // 恢复模式之后继续清队列直到进程退出（2026-12-17）：终端处理 pop 的延迟
    // 长于沉降窗口时，这期间到达的 CSI-u 按键（Herdr 退出后 shell 上的
    // `9;5u9;5u`）会留在 cooked 队列里等 shell 读。进程没退 shell 不读，
    // ziv 仍能 TCSAFLUSH——起一个 detached 线程每 10 ms 清一次，不拖慢回收。
    termio.keepDrainingUntilExit();
    menu.ignoreInterrupt();
}

/// Turn-end / loop-top drain of the mid-turn queue into `auto_submit`
/// (2026-12-01). A leading COMMAND (typed `/…` during the generation) is
/// submitted alone — the prompt loop hands it to dispatchSlash, no turn
/// runs; it used to be injected into the model's history at a tool round
/// and cost an LLM round-trip answering "no such command". Otherwise the
/// leading run of MESSAGES is joined with '\n' as one multi-line message
/// (unchanged P4 semantics). Items behind a command stay queued: the loop
/// top calls this again on the next iteration. `last_take_echoed` keeps
/// the value of the last take for the loop-top committed echo.
fn fillAutoSubmitFromQueue(alloc: std.mem.Allocator, auto_submit: *?[]u8) void {
    if (auto_submit.* != null) return;
    if (!lineinput.queuedHas()) return;
    if (lineinput.queuedHeadIsCmd()) {
        const c = lineinput.queuedTakeAny() orelse return;
        auto_submit.* = alloc.dupe(u8, c) catch null;
        return;
    }
    var joined: std.ArrayList(u8) = .empty;
    while (!lineinput.queuedHeadIsCmd()) {
        const m = lineinput.queuedTakeAny() orelse break;
        if (joined.items.len > 0) joined.append(alloc, '\n') catch break;
        joined.appendSlice(alloc, m) catch break;
    }
    if (joined.items.len == 0) {
        joined.deinit(alloc);
        return;
    }
    auto_submit.* = joined.toOwnedSlice(alloc) catch blk: {
        joined.deinit(alloc);
        break :blk null;
    };
}

/// `/knowledge`——知识图谱的常用操作（2026-12-11 补齐读路径；此前只有计数）。
///
///   /knowledge                    概况：节点 / 边数、体检、最近几个实体
///   /knowledge find <实体>         这个实体连着什么（出边、入边各带关系名）
///   /knowledge search <片段>      实体名包含这段文字的节点
///   /knowledge edges [N]          最近的关系（默认 20 条）
///   /knowledge orphans            没有任何边连着的节点
///   /knowledge forget <实体>      删掉一个节点和它的全部边（名字要完全一致）
///
/// 名字可以不完全一致：`find` 在没有同名节点时接受**唯一**的片段匹配，多个
/// 就列出来让人选——不猜。主线程调用（回合中属于"轮间只读显示"）。
pub fn printKnowledge(kg: ?*knowledge_graph.KnowledgeGraph, args: []const u8, w: *std.Io.Writer) !void {
    if (kg == null) {
        try std.Io.Writer.writeAll(w, "  Knowledge graph unavailable (database disabled).\n\n");
        return;
    }
    const g: *knowledge_graph.KnowledgeGraph = kg.?;
    var it = std.mem.tokenizeAny(u8, args, " \t");
    const sub = it.next() orelse "";
    // 子命令在 args 里可能前面有空格：按位置切，不能按 token 长度切
    // （"/knowledge find Ziv" 曾被切成 "d Ziv"）。
    const rest = std.mem.trim(u8, args[(if (sub.len > 0) std.mem.indexOf(u8, args, sub).? else 0) + sub.len ..], " \t");

    if (std.ascii.eqlIgnoreCase(sub, "search")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge search <text>\n\n");
            return;
        }
        const rows = g.searchNodes(rest, 20) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNodeRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.print(w, "  No entity contains \"{s}\".\n\n", .{rest});
            return;
        }
        try std.Io.Writer.print(w, "  Entities containing \"{s}\" ({d}{s}):\n", .{ rest, rows.len, if (rows.len == 20) "+, first 20 shown" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
        try std.Io.Writer.writeAll(w, "  /knowledge find <实体> 看它连着什么。\n\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "find")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge find <entity>   (a unique name fragment also works)\n\n");
            return;
        }
        const id = g.findNodeId(rest) orelse blk: {
            const rows = g.searchNodes(rest, 50) catch break :blk null;
            defer g.freeNodeRows(rows);
            if (rows.len == 0) {
                try std.Io.Writer.print(w, "  No entity is named \"{s}\" and none contains it.\n\n", .{rest});
                break :blk null;
            }
            if (rows.len > 1) {
                try std.Io.Writer.print(w, "  \"{s}\" matches {d} entities — use the exact name:\n", .{ rest, rows.len });
                for (rows[0..@min(rows.len, 12)]) |r| try std.Io.Writer.print(w, "    {s}\n", .{knowledgeLine(r.entity, 80)});
                try std.Io.Writer.writeAll(w, "\n");
                break :blk null;
            }
            break :blk rows[0].id;
        };
        const nid = id orelse return;
        const rows = g.neighbors(nid, 60) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNeighborRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.print(w, "  \"{s}\" has no relations (an isolated node).\n\n", .{rest});
            return;
        }
        try std.Io.Writer.print(w, "  \"{s}\" — {d} relation(s):\n", .{ rest, rows.len });
        for (rows) |r| {
            if (r.outgoing) {
                try std.Io.Writer.print(w, "    --[{s}]--> {s}  ({s})\n", .{ knowledgeLine(r.relation, 48), knowledgeLine(r.entity, 64), r.entity_type });
            } else {
                try std.Io.Writer.print(w, "    <--[{s}]-- {s}  ({s})\n", .{ knowledgeLine(r.relation, 48), knowledgeLine(r.entity, 64), r.entity_type });
            }
        }
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "edges")) {
        const n: usize = if (rest.len > 0) (std.fmt.parseInt(usize, rest, 10) catch 20) else 20;
        const rows = g.recentEdges(@min(n, 200)) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeEdgeRows(rows);
        const total = g.edgeCount() catch rows.len;
        try std.Io.Writer.print(w, "  Relations: {d} total{s}:\n", .{ total, if (rows.len < total) " (newest first)" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  --[{s}]-->  {s}\n", .{ knowledgeLine(r.from_entity, 48), knowledgeLine(r.relation, 40), knowledgeLine(r.to_entity, 48) });
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "orphans")) {
        const rows = g.orphanNodes(40) catch {
            try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
            return;
        };
        defer g.freeNodeRows(rows);
        if (rows.len == 0) {
            try std.Io.Writer.writeAll(w, "  No isolated nodes — every entity has at least one relation.\n\n");
            return;
        }
        try std.Io.Writer.print(w, "  Isolated nodes ({d}{s}):\n", .{ rows.len, if (rows.len == 40) "+, first 40 shown" else "" });
        for (rows) |r| try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
        try std.Io.Writer.writeAll(w, "  /knowledge forget <实体> 可删。\n\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "forget")) {
        if (rest.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /knowledge forget <entity>   (exact name)\n\n");
            return;
        }
        const nid = g.findNodeId(rest) orelse {
            try std.Io.Writer.print(w, "  No entity is exactly named \"{s}\" — /knowledge search <片段> 找名字。\n\n", .{rest});
            return;
        };
        const removed = g.removeNode(nid) catch {
            try std.Io.Writer.writeAll(w, "  (failed to delete the node)\n\n");
            return;
        };
        try std.Io.Writer.print(w, "  Removed \"{s}\" and {d} relation(s) from the knowledge graph.\n\n", .{ knowledgeLine(rest, 80), removed });
        // 这里直接改了库（不经事实落库）：立刻重建快照，否则 KnowledgeGraph
        // 工具到下一次落库之前还看得到被删的节点。此时没有回合在飞。
        knowledge_graph_tool.refresh(allocator, g);
        return;
    }
    if (sub.len > 0) {
        try std.Io.Writer.print(w, "  Unknown subcommand \"{s}\". Usage: /knowledge · find <entity> · search <text> · edges [N] · orphans · forget <entity>\n\n", .{sub});
        return;
    }

    // 概况（原行为）。
    // P5: π 图谱扫描报告（孤立节点/断边）。
    if (memory_ops.last_graph_scan) |h| {
        if (h.orphan_nodes > 0 or h.broken_edges > 0) {
            try std.Io.Writer.print(w, "  \x1b[2m[图谱扫描: {d} 孤立节点 / {d} 断边 — 提取链路自查]\x1b[0m\n", .{ h.orphan_nodes, h.broken_edges });
        } else {
            try std.Io.Writer.print(w, "  \x1b[2m[图谱扫描: 健康（{d} 节点 / {d} 边全连通）]\x1b[0m\n", .{ h.total_nodes, h.total_edges });
        }
    }
    const total = g.nodeCount() catch 0;
    if (total == 0) {
        try std.Io.Writer.writeAll(w, "  Knowledge graph is empty — nodes are added when sessions extract memories.\n\n");
        return;
    }
    const rows = g.recentNodes(8) catch {
        try std.Io.Writer.writeAll(w, "  (failed to read knowledge graph)\n\n");
        return;
    };
    defer g.freeNodeRows(rows);
    try std.Io.Writer.print(w, "  Knowledge graph: {d} entities, {d} relations. Most recent:\n", .{ total, g.edgeCount() catch 0 });
    for (rows) |r| {
        try std.Io.Writer.print(w, "    {s}  ({s})\n", .{ knowledgeLine(r.entity, 80), r.entity_type });
    }
    try std.Io.Writer.writeAll(w, "  Subcommands: find <entity> · search <text> · edges [N] · orphans · forget <entity>\n\n");
}

/// 图谱的一行：取到首个换行、最多 `limit` 字节、不切 UTF-8。
fn knowledgeLine(text: []const u8, limit: usize) []const u8 {
    var s = text;
    if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[0..nl];
    var end = @min(s.len, limit);
    while (end > 0 and end < s.len and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

/// Append one step to the live decision trace (all strings duped; the
/// trace frees them in deinit).
/// One compact row from a trace JSONL step line: "phase  Nms". Header
/// lines (query/total — no "phase" key) return null. Field scanning, not
/// JSON parsing: /trace stays light and the field order is fixed by
/// decision_trace.toJsonl.
pub fn traceStepSummary(line: []const u8, buf: []u8) ?[]const u8 {
    const phase_key = "\"phase\":\"";
    const p0 = std.mem.indexOf(u8, line, phase_key) orelse return null;
    const p1 = p0 + phase_key.len;
    const p2 = std.mem.indexOfScalarPos(u8, line, p1, '"') orelse return null;
    const ms_key = "\"ms\":";
    const m0 = std.mem.indexOf(u8, line, ms_key) orelse return null;
    const m1 = m0 + ms_key.len;
    const m2 = std.mem.indexOfScalarPos(u8, line, m1, ',') orelse line.len;
    const ms = std.fmt.parseInt(i64, line[m1..m2], 10) catch return null;
    var eb: [24]u8 = undefined;
    // 步骤耗时走统一口径：< 1 s 保持毫秒（memory_retrieval 0ms、tool 101ms），
    // 之上换算成秒（llm_generation 5.6s）。
    return std.mem.print(buf, "{s:<18} {s}", .{ line[p1..p2], util_time.writeElapsed(&eb, ms, .precise) }) catch null;
}

/// Header row of a trace file: "「query」 · N 步 · 总 X.Ys".
pub fn traceHeaderSummary(header: []const u8, buf: []u8) ![]const u8 {
    const qk = "\"query\":\"";
    const q0 = std.mem.indexOf(u8, header, qk) orelse return error.BadHeader;
    const q1 = q0 + qk.len;
    var q_end = std.mem.indexOf(u8, header, "\",\"steps\":") orelse header.len;
    if (q_end < q1) q_end = header.len;
    var query = header[q1..q_end];
    if (query.len > 24) {
        query = query[0..24];
        // Back off to a UTF-8 boundary — a mid-CJK cut would mojibake.
        while (query.len > 0 and (query[query.len - 1] & 0xC0) == 0x80) query = query[0 .. query.len - 1];
        if (query.len > 0) query = query[0 .. query.len - 1];
    }
    const tk = "\"total_ms\":";
    const t0 = std.mem.indexOf(u8, header, tk) orelse return error.BadHeader;
    const t1 = t0 + tk.len;
    const t2 = std.mem.indexOfScalarPos(u8, header, t1, ',') orelse header.len;
    const total_ms = std.fmt.parseInt(i64, header[t1..t2], 10) catch 0;
    const sk = "\"steps\":";
    const s0 = std.mem.indexOf(u8, header, sk) orelse return error.BadHeader;
    const s1 = s0 + sk.len;
    const s2 = std.mem.indexOfScalarPos(u8, header, s1, ',') orelse header.len;
    var eb: [24]u8 = undefined;
    return std.mem.print(buf, "「{s}」 · {s} 步 · 总 {s}", .{ query, header[s1..s2], util_time.writeElapsed(&eb, total_ms, .precise) });
}

test "trace line summary: step rows parsed, header skipped" {
    var buf: [96]u8 = undefined;
    const step_line = "{\"step\":3,\"phase\":\"llm_generation\",\"ts\":1793893800607,\"ms\":66895,\"conf\":0.90,\"in\":\"history + system prompt\",\"out\":\"content blocks\",\"why\":\"tool_use\"}";
    const s = traceStepSummary(step_line, &buf).?;
    try std.testing.expect(std.mem.indexOf(u8, s, "llm_generation") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "1min 06s") != null); // 66895ms → 统一时长口径
    // Header rows carry no "phase" key — they must yield null, not garbage.
    const header_line = "{\"query\":\"继续\",\"steps\":9,\"total_ms\":157941,\"started_at\":1793893733712}";
    try std.testing.expect(traceStepSummary(header_line, &buf) == null);
}

test "trace header summary: query, steps, total seconds" {
    var buf: [96]u8 = undefined;
    const header = "{\"query\":\"继续任务\",\"steps\":9,\"total_ms\":157941,\"started_at\":1793893733712}";
    const s = try traceHeaderSummary(header, &buf);
    try std.testing.expect(std.mem.indexOf(u8, s, "继续任务") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "2min 37s") != null); // 157941ms
    // Long CJK queries truncate on a UTF-8 boundary (no mojibake tail).
    const long_header = "{\"query\":\"一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十\",\"steps\":2,\"total_ms\":1000,\"started_at\":1}";
    const s2 = try traceHeaderSummary(long_header, &buf);
    try std.testing.expect(s2.len <= buf.len);
}

test "fillAutoSubmitFromQueue: command alone, then the message run behind it" {
    // Queue shaped like a mid-turn typing session (QUEUED_MAX = 4):
    // "/stats", "hello", "there", "/help". Each refill takes ONE command or
    // ONE run of consecutive messages ('\n'-joined), preserving the user's
    // order; a non-empty slot is left alone (turn-end priority rule).
    const a = std.testing.allocator;
    lineinput.queued_count = 0;
    lineinput.queued_read = 0;
    @memset(&lineinput.queued_done, false);
    @memset(&lineinput.queued_cmd, false);
    @memset(&lineinput.queued_echoed, false);
    defer {
        lineinput.queued_count = 0;
        lineinput.queued_read = 0;
    }
    const items = [4][]const u8{ "/stats", "hello", "there", "/help" };
    for (items, 0..) |it, i| {
        @memcpy(lineinput.queued_msgs[i][0..it.len], it);
        lineinput.queued_lens[i] = it.len;
        lineinput.queued_cmd[i] = it[0] == '/';
        lineinput.queued_wait[i] = false;
        lineinput.queued_instant[i] = false;
    }
    lineinput.queued_count = items.len;

    var slot: ?[]u8 = null;
    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("/stats", slot.?);
    a.free(slot.?);
    slot = null;

    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("hello\nthere", slot.?);
    a.free(slot.?);
    slot = null;

    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("/help", slot.?);
    a.free(slot.?);
    slot = null;

    try std.testing.expect(!lineinput.queuedHas());
    fillAutoSubmitFromQueue(a, &slot); // empty queue: no-op
    try std.testing.expect(slot == null);

    // Occupied slot is never overwritten here (callers free a stale
    // Stop/wakeup prompt first when user input should win).
    @memcpy(lineinput.queued_msgs[0][0..5], "later");
    lineinput.queued_lens[0] = 5;
    lineinput.queued_cmd[0] = false;
    lineinput.queued_count = 1;
    lineinput.queued_read = 0;
    slot = try a.dupe(u8, "occupied");
    fillAutoSubmitFromQueue(a, &slot);
    try std.testing.expectEqualStrings("occupied", slot.?);
    a.free(slot.?);
    lineinput.queued_count = 0;
    lineinput.queued_read = 0;
}

fn traceAddStep(
    t: *decision_trace.DecisionTrace,
    phase: decision_trace.DecisionPhase,
    confidence: f64,
    input: []const u8,
    output: []const u8,
    reasoning: []const u8,
    duration_ms: i64,
    alloc: std.mem.Allocator,
) !void {
    try t.addStep(.{
        .step_id = @intCast(t.getSteps().len + 1),
        .phase = phase,
        .timestamp = util_time.nowMillis(),
        .input = try alloc.dupe(u8, input),
        .output = try alloc.dupe(u8, output),
        .reasoning = try alloc.dupe(u8, reasoning),
        .confidence = confidence,
        .duration_ms = duration_ms,
        .alternatives = &.{},
        .dependencies = &.{},
    });
}

/// Streaming aggregation state: prints text deltas live while assembling a
/// CompleteResponse equivalent owned by the REPL (no DOM arena).
/// Turn start (P1): the stream tick's status row shows BOTH the current
/// round's elapsed time and the CUMULATIVE turn time — the old per-
/// generation timer reset to 0.0s on every round, hiding what the
/// previous rounds cost. Main-thread only: set by run() right before
/// regionBegin, read by streamCb's tick on the same thread.
// Turn timing/round/trace-path state lives in util/turn_clock.zig (R2:
// three loose globals → one atomic namespaced object, single writer).

pub fn findMcpSession(sessions: []*mcp_mod.session.McpSession, name: []const u8) ?*mcp_mod.session.McpSession {
    for (sessions) |sess| {
        if (std.mem.eql(u8, sess.name, name)) return sess;
    }
    return null;
}

/// Spawn + handshake + bridge one server's tools into the runtime registry.
pub fn connectMcpServer(
    entry: *mcp_mod.config.ServerEntry,
    sessions: *std.ArrayList(*mcp_mod.session.McpSession),
    reg: *runtime_registry.RuntimeRegistry,
    alloc: std.mem.Allocator,
    io: std.Io,
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    /// 0 = 默认 20s（手动 /mcp connect，人在主动等）。启动自动连接传
    /// 短预算：挂起的 server 拖住的是每一次冷启动（实测 20.7s 才出
    /// 提示符），3s 是「等一个正常 server 起来」的合理上限。
    handshake_timeout_ms: u32,
    /// 信任服务器自宣 readOnlyHint（settings.mcp_trust_readonly_hint）。
    trust_readonly_hint: bool,
) !void {
    if (findMcpSession(sessions.items, entry.name)) |existing| {
        if (existing.connected) {
            try std.Io.Writer.print(w, "  {s} already connected ({d} tools)\n\n", .{ entry.name, existing.tool_names.items.len });
            return;
        }
        // Stale "down" session from a failed attempt: reap it so we never
        // hold two entries for one server.
        mcp_mod.session.unbridgeSessionTools(existing, reg);
        existing.disconnect(io);
        existing.deinit();
        alloc.free(existing.name);
        alloc.destroy(existing);
        for (sessions.items, 0..) |sess, i| {
            if (sess == existing) {
                _ = sessions.orderedRemove(i);
                break;
            }
        }
    }
    const sess = try alloc.create(mcp_mod.session.McpSession);
    errdefer alloc.destroy(sess);
    sess.* = .{ .allocator = alloc, .name = try alloc.dupe(u8, entry.name), .allocator_io = io };
    errdefer alloc.free(sess.name);
    var cfg = mcp_mod.session.ServerConfig{ .name = entry.name };
    if (handshake_timeout_ms > 0) cfg.handshake_timeout_ms = handshake_timeout_ms;
    // argv 的所有权归本函数：释放放在**函数作用域**（2026-12-16 启动崩溃 RCA）。
    // 此前 `defer freeArgv` 写在下面的 else 块里——defer 的作用域是所在的块，
    // if/else 一结束它就执行了：argv 提前释放、cfg.argv 悬空，session 记配置时
    // 拷贝的是已释放内存（Debug 构建 @memcpy "arguments alias" panic，Release
    // 静默拷垃圾）。凡是配了 stdio 类型 MCP 服务器的 ziv 从 P61 起都起不来。
    var argv_owned: ?[][]const u8 = null;
    defer if (argv_owned) |v| mcp_mod.config.freeArgv(alloc, v);
    if (entry.url) |u| {
        cfg.url = u;
        cfg.headers = blk: {
            // mcp.json 的 headers（鉴权 Token 等，2026-12-15）：字符串借自配置条目。
            const hs = alloc.alloc(std.http.Header, entry.headers.len) catch break :blk &.{};
            for (hs, entry.headers) |*dst, kv| dst.* = .{ .name = kv.name, .value = kv.value };
            break :blk hs;
        };
    } else {
        const argv = entry.argv(alloc) catch {
            try std.Io.Writer.writeAll(w, "  Failed to parse command\n\n");
            sess.deinit();
            alloc.free(sess.name);
            alloc.destroy(sess);
            return;
        };
        cfg.argv = argv;
        cfg.env = entry.env;
        argv_owned = argv;
    }
    cfg.call_timeout_ms = entry.timeout_ms;
    defer if (cfg.headers.len > 0) alloc.free(cfg.headers);
    sess.connect(io, cfg) catch |err| {
        try std.Io.Writer.print(w, "  Connect failed: {s}\n  ({s}: {s})\n\n", .{ @errorName(err), if (entry.url != null) "url" else "command", if (entry.url) |u| u else entry.command });
        sess.deinit();
        alloc.free(sess.name);
        alloc.destroy(sess);
        try std.Io.File.Writer.flush(file_writer);
        return;
    };
    sessions.append(allocator, sess) catch {
        // Append failed: the child is already spawned — close it before
        // the errdefers free the session.
        sess.disconnect(io);
        return error.OutOfMemory;
    };
    mcp_mod.session.bridgeSessionTools(sess, reg, trust_readonly_hint) catch {};
    logger.info("mcp: {s} connected ({d} tools bridged)", .{ entry.name, sess.tool_names.items.len });
    try std.Io.Writer.print(w, "  {s} connected: {d} tools available as mcp__{s}__*\n\n", .{ entry.name, sess.tool_names.items.len, entry.name });
    try std.Io.File.Writer.flush(file_writer);
}

/// True when both slice-optionals are null or hold equal bytes.
fn sameOptSlice(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return std.mem.eql(u8, a.?, b.?);
}

/// Rebuild the baked system-prompt text (history[0] block 0) after the
/// setting changed via /config or a settings hot reload. Without this the
/// menu reported "(已保存)" while the model kept answering with the old
/// prompt until /clear or restart — the baked-in variant of
/// "配置仅启动加载" (bug-patterns.md).
pub fn reapplySystemPromptIfNeeded(
    applied: *?[]const u8,
    applied_style: *[]const u8,
    owned: *?[]u8,
    prompt: *[]const u8,
    history: *std.ArrayList(llm.Message),
    alloc: std.mem.Allocator,
    setting: ?[]const u8,
    style: []const u8,
) void {
    // 双键对比：system_prompt 与 output_style 任一变化都要重建提示
    // （T4 坑：漏 style 键则 /style 切换不生效——开发计划风险表 #2）。
    if (sameOptSlice(applied.*, setting) and std.mem.eql(u8, applied_style.*, style)) return;
    applied.* = setting;
    applied_style.* = style;
    if (owned.*) |sp| alloc.free(sp);
    owned.* = system_prompt_mod.buildSystemPrompt(alloc, setting, style) catch null;
    prompt.* = owned.* orelse system_prompt_mod.default_system_prompt;
    if (history.items.len == 0) return;
    // Content blocks are const — rebuild the slice with the new prompt,
    // carrying over any memory/skill-manifest blocks after it.
    const old = history.items[0].content;
    const nb = alloc.alloc(llm.ContentBlock, old.len) catch return;
    nb[0] = .{ .text = prompt.* };
    for (old[1..], 1..) |b, i| nb[i] = b;
    alloc.free(@constCast(old));
    history.items[0].content = nb;
}

/// 把 loader 当前技能推给补全目录（lineinput 持有拷贝——loader reload
/// 会重建列表，直接借用不安全）。启动与 /skill reload 两处调用。
pub fn pushSkillsToPopup(loader: *skills_mod.loader.SkillLoader) void {
    var items: std.ArrayList(lineinput.ExtraCmd) = .empty;
    defer items.deinit(allocator);
    for (loader.skills.items) |sk| {
        items.append(allocator, .{ .name = sk.name, .desc = sk.description }) catch break;
    }
    lineinput.setExtraCommands(allocator, items.items);
}

/// Usage column for one catalog row: "/name, /alias <args>".
fn helpUsageOf(w: *std.Io.Writer, c: slash_cmds.CommandSpec) !void {
    try std.Io.Writer.print(w, "/{s}", .{c.name});
    for (c.aliases) |a| {
        try std.Io.Writer.print(w, ", /{s}", .{a});
    }
    if (c.args.len > 0) try std.Io.Writer.print(w, " {s}", .{c.args});
}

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

test "pasted image path: tokenizer keeps escaped spaces, splitter stops at bare ones (2026-12-16)" {
    var i: usize = 0;
    const body = "/a\\ b/c.png   /d.png\\  /e.png";
    const t1 = nextPathToken(body, &i).?;
    try std.testing.expectEqualStrings("/a\\ b/c.png", t1);
    const t2 = nextPathToken(body, &i).?;
    try std.testing.expectEqualStrings("/d.png\\ ", t2); // `\ `：转义的空格留在词里，到下个裸空白才停
    const t3 = nextPathToken(body, &i).?;
    try std.testing.expectEqualStrings("/e.png", t3);
    try std.testing.expect(nextPathToken(body, &i) == null);
}

test "pasted image path: resolve unescapes and expands ~ (2026-12-16)" {
    try std.testing.expectEqualStrings("/a b/c.png", pastedResolve("/a\\ b/c.png").?);
    const home = env.get("HOME") orelse return error.SkipZigTest;
    const tilde = pastedResolve("~/x y.png").?;
    try std.testing.expectEqualStrings(home, tilde[0..home.len]);
    try std.testing.expectEqualStrings("/x y.png", tilde[home.len..]);
    // 放不下 → null，不截断成半个路径
    var long: [5000]u8 = @splat('a');
    long[0] = '/';
    try std.testing.expect(pastedResolve(&long) == null);
}

test "takeback: pasted image sources are told apart from @-image blocks; token lookup + renumber (2026-12-16)" {
    try std.testing.expect(isPastedImageSource("clipboard"));
    try std.testing.expect(isPastedImageSource("pasted:/a b/c.png"));
    try std.testing.expect(!isPastedImageSource("/a b/c.png"));
    const text = "look [Image #3] and [图 #5] then [Image #x] [Image #7]";
    try std.testing.expectEqual(@as(?usize, 3), nthPasteToken(text, 0));
    try std.testing.expectEqual(@as(?usize, 5), nthPasteToken(text, 1));
    try std.testing.expectEqual(@as(?usize, 7), nthPasteToken(text, 2));
    try std.testing.expectEqual(@as(?usize, null), nthPasteToken(text, 3));
    pasted_renum[0] = .{ 3, 1 };
    pasted_renum[1] = .{ 5, 2 };
    pasted_renum_n = 2;
    defer pasted_renum_n = 0;
    const out = renumberPasteTokens(text);
    defer if (out.ptr != text.ptr) allocator.free(@constCast(out));
    // 旧前缀的占位改写后也变成新前缀
    try std.testing.expectEqualStrings("look [Image #1] and [Image #2] then [Image #x] [Image #7]", out);
    const same = renumberPasteTokens("no tokens [图 #9]");
    defer if (same.ptr != "no tokens [图 #9]".ptr) allocator.free(@constCast(same));
    try std.testing.expectEqualStrings("no tokens [图 #9]", same);
}
