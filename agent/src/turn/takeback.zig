//! Esc / ↑ 撤回、回合中追加消息的收回、Ctrl+V 粘图的收回——"把发出去的东西拿回输入框"
//! 这一族（2026-12-30 P65 Phase C1 从 repl.zig 搬出，纯移动）。状态是模块级的：
//! 回调由 lineinput 在按键时触发，没有比模块级更窄的宿主；repl 在 run() 启动时
//! 赋 takeback_mem / takeback_log / paste_ctx。
const std = @import("std");
const llm = @import("../llm/mod.zig");
const op_log = @import("../checkpoint/op_log.zig");
const lineinput = @import("../util/lineinput.zig");
const util_time = @import("../util/time.zig");
const memory_mod = @import("../memory/mod.zig");
const task_mod = @import("../task/mod.zig");
const allocator = std.heap.smp_allocator;
const turn_history = @import("history.zig");
const clipboard = @import("../util/clipboard.zig");
const env = @import("../util/env.zig");
const image_prep = @import("../util/image_prep.zig");
const frame_mod = @import("../llm/frame.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher;

/// 工作记忆的宿主：Esc 取回的回调定义在 mem_sys 之前，拿它来作废被撤回的
/// 那条消息里立的规矩（run() 启动时赋值）。
pub var takeback_mem: ?*memory_mod.MemorySystem = null;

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
pub var takeback_log: ?*op_log.OperationLog = null;
pub var takeback_regen_ts: [2]i64 = .{ 0, 0 };
pub var takeback_regen_n: usize = 0;
pub var takeback_extras: std.ArrayList([]const u8) = .empty;
/// 并进了补充消息的预填文本（alloc 持有；下一次提交 / 撤回时释放）。
pub var takeback_merged: ?[]u8 = null;
/// 最近一次撤回是否整回合改写了历史（调用方据此多打一行提示）。
pub var takeback_rewound = false;

// ── Ctrl+V 粘贴的图（2026-12-16，TODO P63）──────────────────────────────
/// 粘进来、还没随提问入史的图。提交时并入提问消息；命令行（/ 开头）提交时丢弃。
pub var pasted_images: std.ArrayList(llm.provider.ImageBlock) = .empty;
/// 网关 400 过一次带图的请求：本会话此后不再附图（provider.imageSupport 判不出
/// 的模型靠这条兜底）。
pub var images_rejected = false;

/// 历史里有没有图（最近的消息里）。
pub fn historyHasImages(history: *std.ArrayList(llm.Message)) bool {
    for (history.items) |msg| {
        for (msg.content) |b| if (b == .image) return true;
    }
    return false;
}

/// 去掉历史里所有的图：图所在的 user 消息若只剩图，换成一行说明；否则只摘图。
/// 返回摘了几张。所有权：图字节在这里释放。
pub fn stripImagesFromHistory(alloc: std.mem.Allocator, history: *std.ArrayList(llm.Message)) usize {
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
pub const PasteCtx = struct {
    switcher: *ModelSwitcher,
    io: std.Io,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
};
pub var paste_ctx: ?*PasteCtx = null;
var paste_token_buf: [32]u8 = undefined;

pub fn pastedFreeAll() void {
    const a = allocator;
    for (pasted_images.items) |img| {
        a.free(img.data);
        if (img.source.len > 0) a.free(img.source);
    }
    pasted_images.clearRetainingCapacity();
}

/// Ctrl+V 的回调（lineinput）：读剪贴板 → 预处理 → 存进 pasted_images → 返回占位文本。
pub fn onPasteImage() ?[]const u8 {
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
pub fn onPastedText(body_in: []const u8) ?[]const u8 {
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
pub fn pastedResolve(raw: []const u8) ?[]const u8 {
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

pub fn pastedPathIsImage(raw: []const u8) bool {
    const io = paste_ctx.?.io;
    const path = pastedResolve(raw) orelse return false;
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file and llm.provider.ImageMediaType.fromPath(path) != null;
}

/// 读图片文件 → 预处理 → 进待提交列表；失败打一行说明，返回 false。
pub fn pastedAttachPath(c: *PasteCtx, raw: []const u8) bool {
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
pub fn pastedTokens(from: usize) ?[]const u8 {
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

pub fn newSnapshotId() [16]u8 {
    var sid: [16]u8 = undefined;
    const ts: u64 = @bitCast(util_time.nowMillis());
    const seq: u64 = snap_seq.fetchAdd(1, .monotonic);
    for (&sid, 0..) |*byte, i| {
        byte.* = @truncate(ts +% (seq +% @as(u64, i)) *% 0x9e3779b97f4a7c15);
    }
    return sid;
}

/// 提交点记下一个「重发会再生成」的随行帧（plan 契约 / @引用）。
pub fn noteRegenerableFrame(ts: i64) void {
    if (takeback_regen_n < takeback_regen_ts.len) {
        takeback_regen_ts[takeback_regen_n] = ts;
        takeback_regen_n += 1;
    }
}

pub fn isRegenerableFrame(ts: i64) bool {
    for (takeback_regen_ts[0..takeback_regen_n]) |t| {
        if (t == ts) return true;
    }
    return false;
}

pub fn takebackFreeExtras() void {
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
pub fn isPastedImageSource(source: []const u8) bool {
    return std.mem.eql(u8, source, "clipboard") or std.mem.startsWith(u8, source, "pasted:");
}

/// 粘贴图的占位：`[Image #N]`（2026-12-16 起，Claude Code 同款；此前是 `[图 #N]`）。
/// 旧前缀只认不生成——旧会话撤回的草稿里还有，匹配时不能把它当普通文字。
const PASTE_TOK_PFX = "[Image #";
const PASTE_TOK_OLD_PFX = "[图 #";

const PasteTok = struct { at: usize, v: usize, close: usize };

/// 从 `from` 起找下一个占位（新旧前缀都认），数字后必须紧跟 `]`。
pub fn nextPasteTok(text: []const u8, from: usize) ?PasteTok {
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
pub fn nthPasteToken(text: []const u8, n: usize) ?usize {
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
pub fn renumberPasteTokens(text: []const u8) []const u8 {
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
pub fn takebackDropRegenerable(h: *std.ArrayList(llm.Message)) void {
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
/// 把一条单块文本作为 user 消息入史（2026-12-30，P65 Phase B3：此前五处手写同一段
/// alloc + append）。文本所有权随之移交 history（clearHistory / freeMessage 释放）。
pub fn appendUserText(history: *std.ArrayList(llm.Message), alloc: std.mem.Allocator, text: []const u8, ts: i64) !void {
    const blocks = try alloc.alloc(llm.ContentBlock, 1);
    blocks[0] = .{ .text = text };
    try history.append(alloc, .{ .role = .user, .content = blocks, .timestamp = ts });
}

/// Esc / Ctrl-C 打断后的统一撤回（2026-12-30，P65 Phase B1）。此前是四份复制
/// （生成期 / 首字节退避等待 / 退避重试等待 / 预算重发），其中等待的两份漏发了
/// `user_concern_raised`——用户打断是教训提取的会话信号，四处一律发（用户裁定）。
/// 取下 region → 回卷本回合的提问与追加 → 提示 → 把原文预填进输入框；调用方随后
/// `break` 结束回合。`waiting`：打断的是退避等待（提示词写"已中断等待"）。
pub fn takebackOnInterrupt(
    ow: *std.Io.Writer,
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    evbus: *task_mod.EventBus,
    last_sent: ?[]const u8,
    waiting: bool,
) !void {
    lineinput.regionEnd(w);
    if (lineinput.on_takeback) |cb| cb(lineinput.takeback_ctx);
    lineinput.rewind_pending = false;
    evbus.emit(.user_concern_raised); // 用户打断 = 会话信号（2026-12-11）
    const msg: []const u8 = if (waiting)
        "\n  [Esc — 已中断等待，输入已撤回，可直接编辑重发]\n"
    else
        "\n  [Esc — 已中断，输入已撤回，可直接编辑重发]\n";
    try std.Io.Writer.writeAll(ow, msg);
    takebackNote(ow, takeback_extras.items.len > 0);
    try std.Io.Writer.print(ow, "\n", .{});
    const back = takebackPrefillText(last_sent);
    lineinput.recall_text = back;
    lineinput.prefill_text = back;
    lineinput.prefill_pending = true;
    try std.Io.File.Writer.flush(file_writer);
}

pub fn takebackPrefillText(last_sent: ?[]const u8) ?[]const u8 {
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
pub fn takebackNote(ow: *std.Io.Writer, merged_extras: bool) void {
    if (!takeback_rewound) return;
    std.Io.Writer.print(ow, "  \x1b[2m[本回合已经执行的操作不随撤回撤销——改过的文件可用 /rewind 回滚{s}]\x1b[0m\n", .{
        if (merged_extras) "；回合中追加的消息已并回输入框" else "",
    }) catch {};
}

/// lineinput 的撤回回调（↑ / Esc 取回最新一条未回答的消息 = 从对话里摘掉它；
/// 2026-12-30 Phase C1 从 run() 的匿名 struct 搬来）。`ctx` 是 history 的指针
/// （repl 在启动时 `lineinput.takeback_ctx = @ptrCast(&history)`）。
pub fn onTakeback(ctx: ?*anyopaque) void {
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

// ── 测试（随家族一起从 repl.zig 搬来）──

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
