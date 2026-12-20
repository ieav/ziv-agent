/// Raw-mode line editor for the REPL prompt: arrows move the cursor,
/// up/down walk input history, Backspace/Delete/Home/End work, UTF-8
/// advances per character. Multi-line input is supported Claude-Code-style:
///   - Enter submits; Ctrl+J, Option+Enter (ESC+CR/LF), Shift+Enter via
///     terminal keyboard protocols (CSI 13;2u), and a trailing `\`+Enter
///     all insert a newline.
///   - Bracketed paste (CSI 200~…201~) lands as ONE input with embedded
///     newlines (CRLF normalized).
///   - The WHOLE buffer renders (every logical line, soft-wrapped by
///     display width); huge inputs show a cursor-centered window with
///     ↟/↡ clipped-line counts. Rendering is block-based: the previous
///     paint's rows are cleared as a unit, so overwidth lines cannot
///     smear across the screen.
///   - Up/Down on a multi-line buffer move between lines; from the first
///     (or last) line they walk history as before.
/// Falls back to plain single-line reading on non-TTY stdin (pipes/scripts
/// keep the old behavior byte-for-byte).
const std = @import("std");
const termio = @import("./termio.zig");
const builtin = @import("builtin");
const wincompat = @import("wincompat.zig");
const lineinput_cmds = @import("slash_commands.zig");
const menu = @import("menu.zig");
const util_time = @import("time.zig");

/// Hard cap on a single input (typing or paste): guards the growth loop.
pub const INPUT_CAP: usize = 1 << 20; // 1 MiB

/// Rough display width: CJK/emoji count 2 columns, ASCII 1, UTF-8
/// continuation bytes 0 (they belong to the char that started them).
fn charWidth(b: u8) usize {
    if (b < 0x20) return 0;
    if (b < 0x80) return 1;
    if (b < 0xC0) return 0; // continuation
    if (b < 0xE0) return 1; // 2-byte scripts (latin ext etc.)
    if (b < 0xF8) return 2; // CJK / most emoji
    return 2;
}

/// 码点级宽度：utf8proc 的 Unicode 表（2026-11-10 起替代手写歧义窄表
/// ——那只是打地鼠，utf8proc 把整个 East Asian Width 类别一次根治）。
const uwidth = @import("uwidth.zig");

fn charWidthCp(cp: u21, lead_byte: u8) usize {
    const w = uwidth.charWidth(cp);
    if (w > 0) return w;
    // utf8proc 给控制/组合符 0——表格场景按不可见处理；但 strWidth 的
    // 老口径对前导字节至少给 1（安全兜底，防全 0 单元格塌缩）。
    return charWidth(lead_byte);
}

/// ESC [ … 终止字节（0x40–0x7E）的 CSI 序列不占列——提示符文本里嵌着
/// SGR（上下文 ≥80% 时百分比标红，2026-12-17），量宽时跳过序列本身。
/// 没有终止字节的残缺序列返回 null，交给老口径逐字节数（不吞后面的正文）。
fn csiSeqLen(s: []const u8, i: usize) ?usize {
    if (s[i] != 0x1b or i + 1 >= s.len or s[i + 1] != '[') return null;
    var j = i + 2;
    while (j < s.len) : (j += 1) {
        if (s[j] >= 0x40 and s[j] <= 0x7E) return j - i + 1;
    }
    return null;
}

/// 去掉 CSI 序列的副本——提示符进**转录**（已提交回显 / 排队回显）时用：
/// 标红只属于活输入行，转录里的提示符保持纯文本。
fn stripCsi(dst: []u8, s: []const u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (csiSeqLen(s, i)) |len| {
            i += len;
            continue;
        }
        if (n >= dst.len) break;
        dst[n] = s[i];
        n += 1;
        i += 1;
    }
    return dst[0..n];
}

fn strWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (csiSeqLen(s, i)) |len| {
            i += len;
            continue;
        }
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > s.len) break; // 截断尾：按已见字节计
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += len;
            continue;
        };
        w += charWidthCp(cp, s[i]);
        i += len;
    }
    // 截断尾的残余字节按旧口径补计（不完美输入的防御，不影响正常表）。
    return w;
}

/// Echo caps for the committed input: a huge paste must not flood the
/// transcript — beyond these, the echo shows the head plus a dim marker.
const ECHO_CAP_LINES: usize = MAX_VIEW_ROWS;
const ECHO_CAP_BYTES: usize = 8192;

/// Re-render the committed input in the history color so the user's sent
/// message stays visible in the transcript (the typed block is erased on
/// submit — this echo IS what remains of it). Multi-line and wrapped
/// content echoes in full: it is one-shot output that is never cleared
/// again, so terminal wrapping is harmless here. Only huge inputs are
/// capped at ECHO_CAP_LINES / ECHO_CAP_BYTES with a "… 另有 N 行" marker.
fn renderCommitted(w: *std.Io.Writer, prompt: []const u8, line: []const u8) !void {
    if (line.len == 0) {
        try w.writeAll("\n");
        return;
    }
    const total_lines = std.mem.count(u8, line, "\n") + 1;
    var body = line;
    if (body.len > ECHO_CAP_BYTES) {
        var cut = ECHO_CAP_BYTES;
        while (cut > 0 and (body[cut] & 0xC0) == 0x80) cut -= 1; // char boundary
        body = body[0..cut];
    }
    try w.writeAll("\r\x1b[2K");
    try w.writeAll(prompt);
    try w.writeAll("\x1b[1;35m");
    var rest = body;
    var shown: usize = 0;
    while (rest.len > 0 and shown < ECHO_CAP_LINES) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        if (shown > 0) try w.writeAll("\n");
        try w.writeAll(rest[0..nl]);
        shown += 1;
        rest = if (nl < rest.len) rest[nl + 1 ..] else rest[nl..];
    }
    try w.writeAll("\x1b[0m");
    if (total_lines > shown or line.len > body.len) {
        var hidden = total_lines -| shown;
        if (line.len > body.len and hidden == 0) hidden = 1; // byte-cut mid-line
        try w.print("\n\x1b[2m… 另有 {d} 行\x1b[0m", .{hidden});
    }
    try w.writeAll("\n");
}

/// Terminal width for callers outside the editor (the stream line
/// buffer's soft-wrap flush points).
pub fn currentTermWidth() usize {
    return @max(effWidth(), 8);
}

/// Terminal column count via TIOCGWINSZ; 80 as the conservative fallback.
fn termWidth() usize {
    return wincompat.termWidth();
}

/// Test hooks: nonzero overrides TIOCGWINSZ so renderer math is testable.
pub var force_width: usize = 0;
pub var force_height: usize = 0;

fn effWidth() usize {
    return if (force_width != 0) force_width else termWidth();
}

/// Terminal row count via TIOCGWINSZ; 24 as the conservative fallback
/// (the scroll-region math clamps on tiny terminals anyway).
fn termHeight() usize {
    if (force_height != 0) return force_height;
    return wincompat.termHeight();
}

/// Physical rows the input block may occupy (prompt + wrapped lines). A
/// taller layout — a huge paste — shows a cursor-centered window instead:
/// repainting unbounded rows per keystroke would both flicker and scroll
/// the transcript out of view.
pub const MAX_VIEW_ROWS: usize = 16;

/// Upper bound on rows a single clear walks. last_rows is set by ourselves
/// (≤ MAX_VIEW_ROWS + edge rows), but a SIGWINCH between renders can shrink
/// the screen under an older, taller block — stays bounded regardless.
const CLEAR_ROW_CAP: usize = 32;

test "strWidth skips CSI sequences; stripCsi removes them (prompt % in red, 2026-12-17)" {
    const hot = "ziv (glm) [\x1b[1;31m82%\x1b[36m] > ";
    try std.testing.expectEqual(@as(usize, 18), strWidth(hot));
    try std.testing.expectEqual(strWidth("ziv (glm) [82%] > "), strWidth(hot));
    // 残缺序列（没有终止字节）不吞后面的正文，按老口径逐字节数（ESC 0 列）。
    try std.testing.expectEqual(@as(usize, 3), strWidth("a\x1b[3"));
    try std.testing.expect(csiSeqLen("ab", 0) == null);
    try std.testing.expect(csiSeqLen("\x1b[3", 0) == null);
    try std.testing.expectEqual(@as(usize, 7), csiSeqLen("\x1b[1;31m", 0).?);
    var pb: [192]u8 = undefined;
    try std.testing.expectEqualStrings("ziv (glm) [82%] > ", stripCsi(&pb, hot));
    // 目标太短：截断在字符边界，不越界。
    var tiny: [6]u8 = undefined;
    try std.testing.expectEqualStrings("ziv (g", stripCsi(&tiny, hot));
}

test "committed input echoes in full: magenta, multi-line, capped pastes" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try renderCommitted(&aw.writer, "> ", "hello");
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[2K") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "> \x1b[1;35mhello\x1b[0m\n") != null);

    var aw_cjk: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw_cjk.deinit();
    try renderCommitted(&aw_cjk.writer, "> ", "今天几号");
    try std.testing.expect(std.mem.indexOf(u8, aw_cjk.written(), "\x1b[1;35m今天几号\x1b[0m\n") != null);

    // Empty submit: nothing to show, bare newline as before.
    var aw3: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw3.deinit();
    try renderCommitted(&aw3.writer, "> ", "");
    try std.testing.expectEqualStrings("\n", aw3.written());

    // Multi-line echoes EVERY line (the typed block was erased on submit —
    // this echo is the only trace of the sent message).
    var aw4: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw4.deinit();
    try renderCommitted(&aw4.writer, "> ", "a\nb");
    try std.testing.expect(std.mem.indexOf(u8, aw4.written(), "> \x1b[1;35ma\nb\x1b[0m\n") != null);

    // Past the line cap: first ECHO_CAP_LINES lines + a dim "more" marker.
    var aw5: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw5.deinit();
    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(std.testing.allocator);
    for (0..20) |i| {
        if (i > 0) try big.append(std.testing.allocator, '\n');
        var lb: [10]u8 = undefined;
        const ls = try std.mem.print(&lb, "line{d}", .{i + 1});
        try big.appendSlice(std.testing.allocator, ls);
    }
    try renderCommitted(&aw5.writer, "> ", big.items);
    const out5 = aw5.written();
    try std.testing.expect(std.mem.indexOf(u8, out5, "line16") != null);
    try std.testing.expect(std.mem.indexOf(u8, out5, "line17") == null); // hidden
    try std.testing.expect(std.mem.indexOf(u8, out5, "… 另有 4 行") != null);

    // Past the byte cap: cut at a char boundary, marker shows hidden lines.
    var aw6: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw6.deinit();
    var huge_buf: [10000]u8 = undefined;
    var hl: usize = 0;
    while (hl + 3 <= huge_buf.len) : (hl += 3) @memcpy(huge_buf[hl..][0..3], "中");
    try renderCommitted(&aw6.writer, "> ", huge_buf[0..hl]);
    try std.testing.expect(std.mem.indexOf(u8, aw6.written(), "… 另有 ") != null);
}

/// Step back one UTF-8 character from pos.
fn prevChar(buf: []const u8, pos: usize) usize {
    var p = pos;
    while (p > 0 and (buf[p - 1] & 0xC0) == 0x80) p -= 1;
    return if (p > 0) p - 1 else 0;
}

fn nextChar(buf: []const u8, pos: usize) usize {
    var p = pos;
    if (p < buf.len) p += 1;
    while (p < buf.len and (buf[p] & 0xC0) == 0x80) p += 1;
    return p;
}

/// ASCII case-insensitive substring test (for the reverse search).
fn ciContains(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(hay[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return true;
    }
    return false;
}

/// Snap a byte offset down to the start of the UTF-8 char containing it.
/// A boundary AFTER a complete char (buf[p-1] is a continuation byte that
/// belongs to a finished char) must NOT move — only a p sitting mid-char
/// (buf[p] itself a continuation byte) steps back. p == buf.len is always
/// a boundary (reading buf[p] there would be out of bounds — PTY recall
/// regression).
fn snapBack(buf: []const u8, pos: usize) usize {
    var p = @min(pos, buf.len);
    if (p == buf.len) return p;
    while (p > 0 and (buf[p] & 0xC0) == 0x80) p -= 1;
    return p;
}

const LineSpan = struct { start: usize, end: usize };

/// Move one DISPLAY row up (-1) / down (+1), keeping the display column
/// and clamping to the target row's end — soft-wrap aware, so ↑/↓ work
/// inside a long wrapped line exactly like between logical lines. Null
/// on the first/last display row (the caller falls back to history
/// navigation). This replaces the old logical-line-only moveVertically,
/// whose '\n' check made ↑ on a wrapped single line jump to HISTORY.
fn moveVerticallyDisplay(
    buf: []const u8,
    pos: usize,
    dir: i8,
    tw: usize,
    pw: usize,
    pills: []const ?PasteStat,
) ?usize {
    // Walk display rows once, remembering each row's [start,end) bytes.
    var rows: [96]LineSpan = undefined;
    var nrows: usize = 0;
    {
        var first = true;
        var it = std.mem.splitScalar(u8, buf, '\n');
        while (it.next()) |logical| {
            const base: usize = @intFromPtr(logical.ptr) - @intFromPtr(buf.ptr);
            const avail: usize = if (first) (if (tw > pw) tw - pw else 1) else tw;
            var col: usize = 0;
            var i: usize = 0;
            var rs: usize = 0;
            while (i <= logical.len) {
                const cw = if (i < logical.len) glyphWidth(logical, i, pills) else 0;
                if (i == logical.len or (col > 0 and col + cw > avail)) {
                    if (nrows < rows.len) {
                        rows[nrows] = .{ .start = base + rs, .end = base + i };
                        nrows += 1;
                    }
                    rs = i;
                    col = 0;
                    if (i == logical.len) break;
                }
                col += cw;
                i = nextGlyph(logical, i);
            }
            first = false;
        }
    }
    if (nrows < 2) return null;
    // Current row + column (caret at a row boundary belongs to the next
    // row — same rule as collectBlockRowsCareting).
    var cur: usize = 0;
    for (rows[0..nrows], 0..) |r, ri| {
        if (pos < r.end or (pos == r.end and ri == nrows - 1)) {
            cur = ri;
            break;
        }
    } else cur = nrows - 1;
    // Column in DISPLAY units from the row start.
    var col: usize = 0;
    {
        var i = rows[cur].start;
        while (i < pos and i < rows[cur].end) : (i = nextGlyph(buf, i)) {
            col += glyphWidth(buf, i, pills);
        }
    }
    const target = if (dir < 0) cur -| 1 else @min(cur + 1, nrows - 1);
    if (target == cur) return null; // already on the edge row
    // Walk the target row to the same column.
    var ti = rows[target].start;
    var tc: usize = 0;
    while (ti < rows[target].end) {
        const cw = glyphWidth(buf, ti, pills);
        if (tc + cw > col) break;
        tc += cw;
        ti = nextGlyph(buf, ti);
    }
    return snapBack(buf, ti);
}

/// Bounds of the line (newline-delimited span) containing `pos`.
fn lineOf(buf: []const u8, pos: usize) LineSpan {
    var s = @min(pos, buf.len);
    while (s > 0 and buf[s - 1] != '\n') s -= 1;
    var e = s;
    while (e < buf.len and buf[e] != '\n') e += 1;
    return .{ .start = s, .end = e };
}

/// Move one display line up (-1) or down (+1), keeping the byte column and
/// clamping to the target line's end. Null when already on the first/last
/// line (the caller falls back to history navigation — Claude-Code style).
fn moveVertically(buf: []const u8, pos: usize, dir: i8) ?usize {
    const cur = lineOf(buf, pos);
    const col = pos - cur.start;
    if (dir < 0) {
        if (cur.start == 0) return null;
        const prev = lineOf(buf, cur.start - 1);
        const np = prev.start + @min(col, prev.end - prev.start);
        return snapBack(buf, np);
    } else {
        if (cur.end >= buf.len) return null;
        const next = lineOf(buf, cur.end + 1);
        const np = next.start + @min(col, next.end - next.start);
        return snapBack(buf, np);
    }
}

/// ── Paste-fold (Claude-Code-style pills) ─────────────────────────────
///
/// A big paste does not balloon the input box: the buffer holds a 3-byte
/// unforgeable marker (NUL, slot digit, NUL) and the full content lives in
/// an Editor side slot. The renderer shows a one-line pill
/// ("[📄 粘贴 · N 行 · B]"); submit expands markers back to the full text.
/// Fold thresholds: a paste beyond EITHER becomes a pill. Claude-Code-
/// parity sizing (2026-11-12, user call): 3 lines / 512 bytes — the old
/// 8/1024 let a half-screen paste still balloon the input box. Small
/// pastes keep today's behavior (raw text in the buffer).
pub const PASTE_FOLD_LINES: usize = 3;
pub const PASTE_FOLD_BYTES: usize = 512;

/// Simultaneous pills per prompt; a further big paste lands raw.
pub const PASTE_SLOTS: usize = 4;

/// What a folded paste remembers for display and expansion.
const PasteSlot = struct {
    data: []u8, // allocator-owned; freed when readLine ends
    lines: usize,
};

fn pillText(stat: PasteStat, buf: []u8) []const u8 {
    return std.mem.print(buf, "[📄 粘贴 · {d} 行 · {d}B]", .{ stat.lines, stat.bytes }) catch "[📄 粘贴]";
}

const PasteStat = struct { lines: usize, bytes: usize };

/// Marker bytes at buf[i]? Returns the marker length (3) or 0. A NUL can
/// be neither typed (c >= 0x20 filter) nor pasted (pasteSlice drops < 0x20
/// control bytes) — markers exist only where pasteBody put them.
fn markerLen(buf: []const u8, i: usize) usize {
    if (buf[i] == 0 and i + 2 < buf.len and
        buf[i + 1] >= '0' and buf[i + 1] < '0' + PASTE_SLOTS and buf[i + 2] == 0) return 3;
    return 0;
}

/// A marker occupies bytes [i-3, i).
fn markerEndsAt(buf: []const u8, i: usize) bool {
    return i >= 3 and markerLen(buf, i - 3) == 3;
}

/// Display width of one glyph (marker → its pill text width).
fn glyphWidth(buf: []const u8, i: usize, pills: []const ?PasteStat) usize {
    if (markerLen(buf, i) == 3) {
        const slot = buf[i + 1] - '0';
        var tb: [48]u8 = undefined;
        const stat = pills[slot] orelse PasteStat{ .lines = 0, .bytes = 0 };
        return strWidth(pillText(stat, &tb));
    }
    return strWidth(buf[i..nextChar(buf, i)]);
}

/// Step one display unit forward (marker is atomic, like one wide char).
fn nextGlyph(buf: []const u8, i: usize) usize {
    if (markerLen(buf, i) == 3) return i + 3;
    return nextChar(buf, i);
}

/// Step one display unit back (marker is atomic).
fn prevGlyph(buf: []const u8, i: usize) usize {
    if (markerEndsAt(buf, i)) return i - 3;
    return prevChar(buf, i);
}

/// The marker bytes for a slot, as a slice into a 3-byte buffer.
fn markerBytes(slot: usize, buf: *[3]u8) []const u8 {
    buf[0] = 0;
    buf[1] = @intCast('0' + slot);
    buf[2] = 0;
    return buf;
}

/// Expand every marker in `line` using `pills`; allocator-owned result.
/// Returns null when `line` contains no marker (caller keeps the original).
fn expandPasted(alloc: std.mem.Allocator, line: []const u8, data_of: []const ?PasteSlot) !?[]u8 {
    if (std.mem.indexOfScalar(u8, line, 0) == null) return null;
    var total = line.len;
    var i: usize = 0;
    while (i < line.len) {
        if (markerLen(line, i) == 3) {
            const slot = line[i + 1] - '0';
            total -= 3;
            if (data_of[slot]) |d| total += d.data.len;
            i += 3;
        } else i += 1;
    }
    const out = try alloc.alloc(u8, total);
    var w: usize = 0;
    i = 0;
    while (i < line.len) {
        if (markerLen(line, i) == 3) {
            const slot = line[i + 1] - '0';
            if (data_of[slot]) |d| {
                @memcpy(out[w..][0..d.data.len], d.data);
                w += d.data.len;
            }
            i += 3;
        } else {
            out[w] = line[i];
            w += 1;
            i += 1;
        }
    }
    return out[0..w];
}

/// One soft-wrap scan of a logical line: the physical rows it occupies at
/// `first_avail` (row-0 budget: terminal width minus the prompt) then
/// `avail` per continuation row, and the (row, col) cell where `cursor`
/// (a byte offset) sits. Wide chars never split across rows: a char that
/// does not fit starts the next row; a char wider than a fresh row is
/// forced in (col > 0 guard) so progress never stalls. Paste markers count
/// as one glyph of their pill's display width.
const LineScan = struct { rows: usize, cursor_row: usize, cursor_col: usize };

fn scanLine(seg: []const u8, first_avail: usize, avail: usize, cursor: usize, pills: []const ?PasteStat) LineScan {
    var rows: usize = 1;
    var budget = first_avail;
    var col: usize = 0;
    var cur_row: usize = 0;
    var cur_col: usize = 0;
    var cur_seen = false;
    var i: usize = 0;
    while (i < seg.len) {
        const next = nextGlyph(seg, i);
        const cw = glyphWidth(seg, i, pills);
        if (col > 0 and col + cw > budget) {
            rows += 1;
            col = 0;
            budget = avail;
        }
        if (!cur_seen and cursor <= i) {
            cur_seen = true;
            cur_row = rows - 1;
            cur_col = col;
        }
        col += cw;
        i = next;
    }
    if (!cur_seen) {
        cur_row = rows - 1;
        cur_col = col;
    }
    return .{ .rows = rows, .cursor_row = cur_row, .cursor_col = cur_col };
}

/// Write `s` clipped to `budget` display columns, "…" when cut. Single-row
/// UI (the reverse-search line) must never autowrap — that is exactly how
/// the overwidth-input explosion used to start.
fn writeClipped(w: *std.Io.Writer, s: []const u8, budget: usize, pills: []const ?PasteStat) !void {
    if (budget < 2) return;
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const is_marker = markerLen(s, i) == 3;
        const next = if (is_marker) i + 3 else nextChar(s, i);
        const cw = glyphWidth(s, i, pills);
        if (col + cw > budget - 1) {
            try w.writeAll("…");
            return;
        }
        if (is_marker) {
            const slot = s[i + 1] - '0';
            var tb: [48]u8 = undefined;
            const stat = pills[slot] orelse PasteStat{ .lines = 0, .bytes = 0 };
            try w.writeAll(pillText(stat, &tb));
        } else {
            try w.writeAll(s[i..next]);
        }
        col += cw;
        i = next;
    }
}

/// What a parsed CSI sequence asks the editor to do.
const CsiAction = enum { up, down, left, right, home, end, delete, newline, esc, ctrl, paste_start, word_left, word_right, ignore };

/// kitty disambiguate mode re-encodes ctrl+letter as CSI <codepoint>;5u
/// (ctrl+shift as ;6u). Reverse it to the C0 control byte the main key
/// switch already dispatches (97..122 → 0x01..0x1A). null when the
/// sequence is anything else.
fn ctrlLetterByte(seq: []const u8) ?u8 {
    const semi = std.mem.indexOfScalar(u8, seq, ';') orelse return null;
    const code = std.fmt.parseInt(u16, seq[0..semi], 10) catch return null;
    if (code < 97 or code > 122) return null;
    const mods = seq[semi + 1 ..];
    if (!std.mem.eql(u8, mods, "5u") and !std.mem.eql(u8, mods, "6u")) return null;
    return @intCast(code - 96);
}

fn pillInRow(span: []const u8) ?u8 {
    var i: usize = 0;
    while (i + 2 < span.len) : (i += 1) {
        if (span[i] == 0 and span[i + 1] >= '0' and span[i + 1] < '0' + PASTE_SLOTS and span[i + 2] == 0) {
            return span[i + 1] - '0';
        }
    }
    return null;
}

fn dumpPastePill(slot: u8, w: ?*std.Io.Writer) void {
    const ww = w orelse return;
    const ed = live_ed orelse return;
    const p = ed.pastes[slot] orelse return;
    var hb: [96]u8 = undefined;
    const head = std.mem.print(&hb, "\x1b[2m—— 展开折叠粘贴 #{d}（{d} 行，提交时仍作为一条消息）——\x1b[0m", .{ slot + 1, p.lines }) catch "";
    if (head.len > 0) regionPrintLine(ww, head);
    var rest = p.data;
    var shown: usize = 0;
    while (rest.len > 0 and shown < 50) : (shown += 1) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        var lb: [4096]u8 = undefined;
        const line = std.mem.print(&lb, "{s}", .{rest[0..nl]}) catch break;
        regionPrintLine(ww, line);
        rest = if (nl < rest.len) rest[nl + 1 ..] else "";
    }
    regionPrintLine(ww, "");
}

/// Classify a CSI sequence body (without ESC [ — e.g. "A", "3~", "13;2u",
/// "200~"). Unknown sequences resolve to .ignore instead of leaking their
/// parameter bytes into the buffer as text.
fn classifyCsi(seq: []const u8) CsiAction {
    if (std.mem.eql(u8, seq, "A")) return .up;
    if (std.mem.eql(u8, seq, "B")) return .down;
    if (std.mem.eql(u8, seq, "C")) return .right;
    if (std.mem.eql(u8, seq, "D")) return .left;
    // Ctrl+←/→ (xterm 1;5D/C) and Option+←/→ (iTerm2 1;3D/C): word hops —
    // the most-missed everyday editing keys, previously .ignore.
    if (std.mem.eql(u8, seq, "1;5D") or std.mem.eql(u8, seq, "1;3D")) return .word_left;
    if (std.mem.eql(u8, seq, "1;5C") or std.mem.eql(u8, seq, "1;3C")) return .word_right;
    if (std.mem.eql(u8, seq, "H") or std.mem.eql(u8, seq, "1~")) return .home;
    if (std.mem.eql(u8, seq, "F") or std.mem.eql(u8, seq, "4~")) return .end;
    if (std.mem.eql(u8, seq, "3~")) return .delete;
    if (std.mem.eql(u8, seq, "200~")) return .paste_start;
    // Kitty / xterm modifyOtherKeys: Shift+Enter = 13;2u, Ctrl+Enter = 13;5u.
    if (seq.len >= 4 and std.mem.startsWith(u8, seq, "13;") and seq[seq.len - 1] == 'u') return .newline;
    // Kitty keyboards (disambiguate mode) encode a bare Esc as CSI 27u —
    // map it so Esc keeps its recall semantics under the pushed protocol.
    if (seq.len >= 3 and std.mem.startsWith(u8, seq, "27") and seq[seq.len - 1] == 'u') return .esc;
    // Same mode re-encodes EVERY ctrl+letter as CSI <code>;5u — without
    // this mapping Ctrl-C/Ctrl-R/Ctrl-A… silently die on kitty terminals
    // (spec: "ctrl+c will no longer generate SIGINT, but instead be
    // delivered as a CSI u escape code").
    if (seq.len >= 4 and ctrlLetterByte(seq) != null) return .ctrl;
    return .ignore;
}

/// CRLF/CR normalization for pasted bytes: '\r' becomes '\n' and the '\n'
/// of a following CRLF pair is swallowed. Returns null for swallowed bytes.
fn pasteNormalize(pc: u8, skip_lf: *bool) ?u8 {
    if (pc == '\r') {
        skip_lf.* = true;
        return '\n';
    }
    if (pc == '\n' and skip_lf.*) {
        skip_lf.* = false;
        return null;
    }
    skip_lf.* = false;
    return pc;
}

/// Test hook: force the editor path even when stdin is not a TTY.
pub var force_editor = false;

/// ── P1 (tui-event-loop): the session editor ─────────────────────────
/// ONE Editor instance for the whole process, lazily created on the
/// first readLine and reused by every later one AND by the
/// generation-period key pump (editorLiveKey) — the buffer survives
/// across a turn boundary, so a draft typed mid-generation is the SAME
/// draft the next prompt opens with. No handoff, no typeahead merge.
/// The initial allocation (and any growth) lives until editorDeinit.
var live_ed: ?*Editor = null;
var live_ed_buf: []u8 = &.{};

pub fn editorLive() ?*Editor {
    return live_ed;
}

/// Session teardown (process exit / tests): releases the persistent
/// buffer. After this the next readLine lazily re-creates the editor.
pub fn editorDeinit(alloc: std.mem.Allocator) void {
    if (live_ed) |ed| {
        ed.releaseSlots();
        ed.liveStageDiscard();
        if (ed.draft_owned) |d| alloc.free(d);
        alloc.destroy(ed);
        live_ed = null;
    }
    if (live_ed_buf.len > 0) {
        alloc.free(live_ed_buf);
        live_ed_buf = &.{};
    }
    // Popup extras outlive single readLine calls (module-level) — free
    // them with the editor they serve.
    setExtraCommands(alloc, &.{});
    extra_alloc = null;
}

// ── Esc-to-recall handshake (set by the REPL, consumed by readLine) ──

/// Borrowed text the next prompt should preload into the editor (Esc
/// interrupt / short-window recall of the last sent message). Caller keeps
/// ownership until it replaces the value.
pub var recall_text: ?[]const u8 = null;
/// Gate for the PRELOAD only: a normal completed turn leaves recall_text
/// armed (for the short-window Esc recall) but must NOT prefill the next
/// prompt — only an Esc INTERRUPT does that.
pub var recall_prefill = false;
/// Prefill slot (2026-11-13 split from recall_text): recoverable-giveup
/// paths ("继续" after an error-menu ignore, the agent-loop limit) preload
/// the editor WITHOUT clobbering the Esc-recall source — Esc must keep
/// meaning "take back what I JUST SENT", not whatever the recovery path
/// wanted to suggest next.
pub var prefill_text: ?[]const u8 = null;
pub var prefill_pending = false;
/// CC-parity rewind-on-recall (2026-11-13): true while the newest input
/// history entry is a message the turn DIED on (error, no assistant
/// reply). Recalling it with ↑ (or Esc-retracting it) then takes the
/// message back OUT of the conversation in the same step — v2.1.73
/// "restores the interrupted prompt and rewinds the conversation".
/// The REPL arms it after a fatal error and disarms on the next submit.
pub var rewind_pending: bool = false;
/// Callback: remove the trailing (unanswered) user message from the
/// conversation history. Set by repl.run with takeback_ctx = *ArrayList(Message).
pub var takeback_ctx: ?*anyopaque = null;
pub var on_takeback: ?*const fn (?*anyopaque) void = null;

fn takebackLastMessage() void {
    if (on_takeback) |cb| cb(takeback_ctx);
    rewind_pending = false;
}
/// Esc-recall windows (2026-11-13, user-semantics fix): a SHORT second
/// chance, not a standing undo. Both must hold —
///   · RECALL_AT_PROMPT_MS: within this long of the prompt reappearing
///     (the turn just ended; the user saw the reply and regrets the send).
///     The prompt-level recall re-arms each time readLine opens.
///   · RECALL_AFTER_SUBMIT_MS: hard cap from the submit itself — a message
///     from many turns ago is never recallable.
/// The old fixed 60s window let Esc yank back a message dozens of seconds
/// old; the pre-fix 5s-from-submit expired before most turns ENDED (dead
/// code). At-prompt re-arm + submit cap gives "just-sent regret" exactly.
pub const RECALL_AT_PROMPT_MS: i64 = 10_000;
pub const RECALL_AFTER_SUBMIT_MS: i64 = 120_000;
pub var last_submit_ms: i64 = 0;
/// When the current readLine opened (the prompt appeared). The Esc recall
/// is valid only briefly after this.
pub var prompt_shown_at_ms: i64 = 0;

/// ── Turn-scoped live region state ─────────────────────────────────────
/// The persistent editor IS the live draft (P1): keystrokes during a
/// generation edit it directly via editorLiveKey; the input row renders
/// its tail. Enter QUEUES the draft as a message: the agent loop injects
/// it between tool rounds, and anything still queued when the turn ends
/// auto-submits as the next message.
/// The drawn region occupies TWO screen rows (status on top, input below).
pub var pending_shown: bool = false;
/// Status row ABOVE the pending input row (elapsed wait / queue info).
/// Written by the REPL's tick handler; both rows form the turn-scoped
/// live region. Empty = no status row. The status sits ABOVE the input
/// row so the input row is always the LAST screen row — the natural
/// prompt-at-bottom position.
pub var pending_status_buf: [96]u8 = undefined;
pub var pending_status_len: usize = 0;
/// The REAL prompt prefix ("ziv (model) [42%] > ") for the region's input
/// row — set by the REPL whenever it builds the prompt. The turn-scoped
/// input row renders with the SAME identity as the readLine editor, so
/// typed text never changes appearance or position when the turn ends
/// (the old "⌨" dim row next to a bright editor row read as two
/// different input areas).
pub var pending_prompt_buf: [192]u8 = undefined;
pub var pending_prompt_len: usize = 0;
/// The drawn region occupies TWO screen rows (status on top, input below).
pub var pending_status_shown: bool = false;

pub fn regionPromptSet(s: []const u8) void {
    const n = @min(s.len, pending_prompt_buf.len);
    @memcpy(pending_prompt_buf[0..n], s[0..n]);
    pending_prompt_len = n;
}

fn pendingPrompt() []const u8 {
    return pending_prompt_buf[0..pending_prompt_len];
}

pub fn pendingStatusSet(s: []const u8) void {
    var n = @min(s.len, pending_status_buf.len);
    // 不切在多字节字符中间：截断点落在续字节（10xxxxxx）上就回退到字符
    // 边界——按字节硬截会在行尾留下半个汉字（2026-12-06 复查）。
    while (n > 0 and n < s.len and (s[n] & 0xC0) == 0x80) n -= 1;
    @memcpy(pending_status_buf[0..n], s[0..n]);
    pending_status_len = n;
}

pub fn queuedCount() usize {
    var n: usize = 0;
    for (queued_read..queued_count) |i| {
        if (!queued_done[i]) n += 1;
    }
    return n;
}

pub const QUEUED_MAX: usize = 4;
pub const QUEUED_CAP: usize = 2048;
pub var queued_msgs: [QUEUED_MAX][QUEUED_CAP]u8 = undefined;
pub var queued_lens: [QUEUED_MAX]usize = @splat(0);
pub var queued_count: usize = 0;
/// Read cursor: slots below it are consumed. Slots are NOT shifted on
/// take — an eager shift used to overwrite the very slice being returned
/// (take #1 handed out slot 0's bytes AFTER copying message 2 into it).
/// Compaction happens only when the queue drains fully.
pub var queued_read: usize = 0;
/// Per-slot consumed mark. Commands (`/…`) queued mid-turn are SKIPPED by
/// the tool-round injection (queuedTake) and stay here for the turn-end /
/// loop-top auto-submit, so consumption is no longer a single cursor.
pub var queued_done: [QUEUED_MAX]bool = @splat(false);
/// The slot holds a slash command (typed with a leading '/' during a
/// generation). Commands never go to the model: they are dispatched by
/// the prompt loop after the turn (2026-12-01 — `/stats` typed mid-turn
/// used to be injected as a user message and cost an LLM round-trip that
/// answered "no such command").
pub var queued_cmd: [QUEUED_MAX]bool = @splat(false);
/// 命令槽的执行时机（2026-12-09 一期，分类见 slash_commands.Midturn）：
/// false = 只读/设置类，回合中的**轮间安全点**就执行（queuedTakeRunnable，
/// repl.zig 在工具批次收尾后调用）；true = 动会话/未知命令，仍等回合结束。
/// 普通消息槽的值无意义。
pub var queued_wait: [QUEUED_MAX]bool = @splat(false);
/// 命令槽是否「即时类」（2026-12-10 二期，Midturn.instant）：工具还在跑的
/// 时候就执行——工具阶段的按键循环用 queuedTakeRunnable(false) 只取这类。
/// 这类命令只碰内存/文件、不开菜单，与工作线程上的工具不共享状态。
pub var queued_instant: [QUEUED_MAX]bool = @splat(false);
/// P1 visibility: whether each slot's message was already ECHOED into the
/// transcript at QUEUE time (the user must SEE what they queued, not a
/// bare counter). Injection/auto-send consult the flag via
/// last_take_echoed to avoid double echoes.
pub var queued_echoed: [QUEUED_MAX]bool = @splat(false);
/// Set by queuedTake: whether the returned message was already echoed.
pub var last_take_echoed: bool = false;

fn queuedCompactIfDrained() void {
    for (queued_read..queued_count) |i| {
        if (!queued_done[i]) return;
    }
    queued_count = 0;
    queued_read = 0;
    @memset(&queued_lens, 0);
    @memset(&queued_echoed, false);
    @memset(&queued_done, false);
    @memset(&queued_cmd, false);
    @memset(&queued_wait, false);
    @memset(&queued_instant, false);
}

/// Advance the read cursor past consumed slots, then compact when empty.
fn queuedAdvance() void {
    while (queued_read < queued_count and queued_done[queued_read]) queued_read += 1;
    queuedCompactIfDrained();
}

/// True while unconsumed items remain (messages or commands).
pub fn queuedHas() bool {
    return queuedCount() > 0;
}

/// True when the OLDEST unconsumed item is a command.
pub fn queuedHeadIsCmd() bool {
    for (queued_read..queued_count) |i| {
        if (queued_done[i]) continue;
        return queued_cmd[i];
    }
    return false;
}

fn queuedTakeMatching(include_cmds: bool) ?[]const u8 {
    for (queued_read..queued_count) |i| {
        if (queued_done[i]) continue;
        if (queued_cmd[i] and !include_cmds) continue; // commands wait for the turn to end; later messages still flow
        queued_done[i] = true;
        last_take_echoed = queued_echoed[i];
        const out = queued_msgs[i][0..queued_lens[i]];
        queuedAdvance();
        return out;
    }
    queuedAdvance();
    return null;
}

/// Hand out the oldest unconsumed MESSAGE — command slots are skipped in
/// place (a `/…` typed mid-turn is a side request: it must not block the
/// messages typed after it from reaching the model this turn). The slice
/// stays valid until the queue fully drains (compaction) — read or dupe
/// it promptly. `last_take_echoed` reports whether it was already shown
/// in the transcript at queue time.
pub fn queuedTake() ?[]const u8 {
    return queuedTakeMatching(false);
}

/// 轮间命令排空（2026-12-09 一期；2026-12-10 二期加 `gap`）：交出最靠前的、
/// 尚未消费的**可执行**命令。`gap = true`（轮间安全点）：queued_cmd 且非
/// queued_wait 的都算；`gap = false`（工具还在跑）：只取即时类
/// （queued_instant）。普通消息不挡路（它们由 queuedTake 注入）；但队列更
/// 靠前若有此刻不能执行的命令则返回 null——保持用户的先后顺序，不让后面
/// 的命令插到它前面。返回的切片在队列排空前有效，调用方 promptly dupe。
pub fn queuedTakeRunnable(gap: bool) ?[]const u8 {
    for (queued_read..queued_count) |i| {
        if (queued_done[i]) continue;
        if (!queued_cmd[i]) continue; // messages flow at injection
        if (queued_wait[i] or (!gap and !queued_instant[i])) return null; // not executable here: keep order
        queued_done[i] = true;
        last_take_echoed = queued_echoed[i];
        const out = queued_msgs[i][0..queued_lens[i]];
        queuedAdvance();
        return out;
    }
    queuedAdvance();
    return null;
}

/// Hand out the oldest unconsumed item, command or message alike — the
/// turn-end / prompt-loop-top drain that feeds `auto_submit` (commands go
/// through dispatchSlash there; consecutive messages are joined by the
/// caller).
pub fn queuedTakeAny() ?[]const u8 {
    return queuedTakeMatching(true);
}

/// P1: the live draft = the persistent editor's buffer (generation-period
/// keystrokes edit the SAME draft the prompt shows). Empty when no editor
/// exists yet (before the first readLine).
fn liveDraft() []const u8 {
    const ed = live_ed orelse return "";
    return ed.buf[0..ed.len];
}

/// Whether the live editor is browsing input history (browse rows paint
/// magenta in the prompt renderer; the pinned block uses the same rule's
/// negation for slash coloring eligibility).
fn self_browsing() bool {
    const ed = live_ed orelse return false;
    return ed.browsing;
}

/// Display-capped tail of the live draft, cut at a UTF-8 boundary and
/// fitting the terminal width minus the prompt prefix (the input row must
/// stay ONE row — an overflowing echo would wrap over the status row).
/// ── P3: turn-scoped live region (DECSTBM scroll-region protocol) ────
/// The terminal is split by a scroll region: rows [1, H-2] are the
/// TRANSCRIPT (scrolls), the bottom TWO rows are PINNED (status above,
/// the prompt-identical input row below) and are written with absolute
/// cursor addressing only. A transcript line prints at the region's
/// bottom-left and scrolls WITHIN the region — the pinned rows are never
/// cleared for transcript growth, which is exactly what flickered in the
/// old clear-and-repaint protocol. Repaints touch only the changed row.
/// Height the region was armed with (resize detection re-applies bounds).
var region_h: usize = 0;

/// Max editor block rows during a generation (prompt-identical window on
/// the draft). Raised 6 → 12 (2026-11-13 user call: "only a few rows
/// then it hides" — six rows buried most multi-line drafts behind the ↟
/// marker); liveBlockCap still shrinks it on short terminals.
const MAX_LIVE_BLOCK_ROWS: usize = 12;

/// Effective block-row cap for the CURRENT window: never more display
/// rows (↟ marker included) than the screen can spare after the rule +
/// status rows and at least ONE transcript row. A short window (h < 10)
/// used to paint the pinned band past the screen bottom — the
/// "input area beyond the window" report class; the block now shrinks
/// to fit instead of overflowing.
fn liveBlockCap() usize {
    const spare = @max(region_h, 4) -| 3; // rule + status + ≥1 transcript row
    return @max(@min(MAX_LIVE_BLOCK_ROWS, spare), 1);
}

/// The editor block's CURRENT row count (>=1): soft-wrapped display rows
/// of the persistent draft, prompt sharing row 0, tail-windowed with a
/// "↟ +N" marker row when clipped — the same reading model as the
/// readLine editor, so a multi-line draft during a generation is fully
/// legible (P3b).
/// Display width of a slice counting paste markers as their pill width
/// (same glyph semantics as collectBlockRowsInto / writeRowWithPills).
fn glyphStrWidth(s: []const u8, pills: []const ?PasteStat) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        w += glyphWidth(s, i, pills);
        i = nextGlyph(s, i);
    }
    return w;
}

fn blockRows() usize {
    if (liveDraft().len == 0) return 1;
    const pills: [PASTE_SLOTS]?PasteStat = if (live_ed) |e| e.pasteStats() else @splat(null);
    var rows: usize = 0;
    var first = true;
    var it = std.mem.splitScalar(u8, liveDraft(), '\n');
    const tw = currentTermWidth();
    // Row 0 shares its first display row with the prompt prefix — the
    // wrap budget here MUST match collectBlockRowsInto's (same-source
    // rule): space allocation and rendering both subtract the prompt's
    // width, or a line that fits the SPLIT's budget wraps in the painter
    // and the extra row lands on the status line. Markers count as ONE
    // glyph of their pill's width (same rule everywhere).
    const pw = strWidth(pendingPrompt());
    while (it.next()) |logical| {
        const avail: usize = if (first) (if (tw > pw) tw - pw else 1) else tw;
        // Wrapped-row count by display width (wide chars never split —
        // count like scanLine but only the row total).
        var col: usize = 0;
        var r: usize = 1;
        var i: usize = 0;
        while (i < logical.len) {
            const cw = glyphWidth(logical, i, &pills);
            if (col > 0 and col + cw > avail) {
                r += 1;
                col = 0;
            }
            col += cw;
            i = nextGlyph(logical, i);
        }
        first = false;
        rows += r;
    }
    if (rows > MAX_LIVE_BLOCK_ROWS) rows = MAX_LIVE_BLOCK_ROWS + 1; // + ↟ marker row
    return @max(@min(rows, liveBlockCap()), 1); // short window: shrink to fit
}

/// Split row = last transcript row = H - (1 rule + 1 status + block rows).
/// CC-style layout: dim rule line frames the input area from above, the
/// status line (model/mode/keys) sits BELOW the block, at the bottom.
fn regionRows() usize {
    const h = @max(region_h, 4);
    const split = h -| (2 + blockRows() + popupVisibleRows());
    return @max(split, 1);
}

/// (Re)apply the scroll-region bounds and paint all pinned rows fresh:
/// one status row + the editor block's rows.
var last_block_rows: usize = 0;

/// Serializes every terminal-mutating sequence across threads. During a
/// turn the UI thread repaints the pinned rows (keystrokes via
/// renderPendingLine, the 500ms status tick via regionStatus) WHILE the
/// tool/stream worker prints transcript lines (regionPrintLine through
/// RegionWriter). Each print is a multi-step escape dance sharing ONE
/// DECSC cursor slot (`\x1b8` restore flow → write → `\x1b7` save flow →
/// park); a status/keystroke paint interleaved between the write and the
/// save stores the PARKED input-row position as the transcript flow, and
/// every later transcript line then lands ON the input block — the
/// "long turn corrupts the input area" bug. One lock per whole
/// operation; public fns hold it, internal *Locked fns assume it.
var tty_mu: std.Io.Mutex = .init;

/// std.Io.Mutex's lock/unlock take the Io instance; the terminal paths
/// here only ever see *std.Io.Writer, so repl.run injects its Io once at
/// startup. Null (unit tests, pre-init) degrades to NO locking — those
/// callers are single-threaded by construction.
var tty_io: ?std.Io = null;

pub fn setIo(io: std.Io) void {
    tty_io = io;
}

// ── Slash completion popup (Claude Code contract; 2026-11-13) ──
//
// Three states, mirroring Claude Code's typeahead:
//   S0 plain input      — draft not /-headed (popup hidden)
//   S1 list             — "/query" single line, no space: filtered list
//                         pinned below the editor block, selection always
//                         exists (default 0); ↑↓/Tab/Enter/Esc per CC
//   S2 argument hint    — "/name " (exactly one trailing space) on a
//                         known command: list closed, status row shows
//                         the command's args hint instead of the keymap
// Tab adopts without sending (no-arg commands fill "/name", arg-taking
// ones "/name " → S2); Enter adopts and submits; Esc closes and mutes
// re-triggering until the draft changes. Popup is PROMPT-ONLY: the
// mid-turn key pump (editorLiveKey) keeps popup_enabled=false so ↑↓
// keep their queue/history meaning during generation, and the flow-mode
// renderer (non-pinned tests) never paints it.

/// One popup row. Strings are either static catalog literals or
/// extra_cmds entries (owned by setExtraCommands — stable for as long as
/// the popup can reference them).
pub const PopupItem = struct {
    name: []const u8,
    args: []const u8 = "",
    desc: []const u8,
    via_alias: ?[]const u8 = null,
};

/// Dynamic catalog tail (skills): injected by the REPL at startup and on
/// every /skill reload. Dupes both strings — the loader's own slices die
/// on reload.
pub const ExtraCmd = struct { name: []const u8, desc: []const u8 };

var extra_cmds: []ExtraCmd = &.{}; // valid prefix of extra_full
var extra_full: []ExtraCmd = &.{}; // the actual allocation (free target)
var extra_alloc: ?std.mem.Allocator = null;

pub fn setExtraCommands(alloc: std.mem.Allocator, items: []const ExtraCmd) void {
    if (extra_alloc) |a| {
        for (extra_cmds) |ec| {
            a.free(ec.name);
            a.free(ec.desc);
        }
        a.free(extra_full);
        extra_cmds = &.{};
        extra_full = &.{};
    }
    extra_alloc = alloc;
    const own = alloc.alloc(ExtraCmd, items.len) catch {
        extra_alloc = null;
        return;
    };
    var n: usize = 0;
    outer: for (items) |it| {
        const nm = alloc.dupe(u8, it.name) catch break :outer;
        const ds = alloc.dupe(u8, it.desc) catch {
            alloc.free(nm);
            break :outer;
        };
        own[n] = .{ .name = nm, .desc = ds };
        n += 1;
    }
    // OOM mid-way truncates the tail (skills are a convenience, not a
    // correctness surface); members loop over the VALID prefix only.
    extra_cmds = own[0..n];
    extra_full = own;
    popup_name_w = 0; // name-column cache must track the new extras
}

/// Extra-catalog name lookup (skills color like known commands).
fn extraKnown(query: []const u8) bool {
    for (extra_cmds) |ec| {
        if (std.ascii.eqlIgnoreCase(ec.name, query)) return true;
    }
    return false;
}

const POPUP_MAX: usize = 48;
var popup_items: [POPUP_MAX]PopupItem = undefined;
var popup_n: usize = 0;
var popup_open: bool = false;
var popup_sel: usize = 0;
var popup_top: usize = 0;
var popup_enabled: bool = false; // readLine sets true; mid-turn pump stays false
/// Esc-muted until the draft changes: a snapshot of the draft at dismiss
/// time (empty length = not muted).
var popup_muted_buf: [256]u8 = undefined;
var popup_muted_len: usize = 0;
/// S2: the command the current "/name " draft addresses ("" = not S2).
var popup_hint_name: []const u8 = "";
var popup_hint_args: []const u8 = "";

/// Visible popup rows — the CC cap min(6, rows-3), floored at 3 so tiny
/// terminals still show something. Counts into the pinned band height.
fn popupVisibleRows() usize {
    if (!popup_open or popup_n == 0) return 0;
    const cap = @min(@as(usize, 6), @max(termHeight() -| 5, 3));
    return @min(popup_n, cap);
}

/// Filter the catalog + extras for `query` (no slash) into the static
/// popup array. Builtin rows keep Claude Code's rank order (exact name >
/// exact alias > name prefix > alias prefix > description substring);
/// skills (prefix > description) append after the builtin block. No
/// allocation: a bounded insertion over ≤ 30+skills rows.
fn popupFill(query: []const u8) void {
    popup_n = 0;
    var hits: [POPUP_MAX]lineinput_cmds.Match = undefined;
    var nh: usize = 0;
    // Builtin block via the shared ranked filter (insertion over a
    // stack copy — filterRanked needs an allocator we may not have).
    for (lineinput_cmds.table, 0..) |c, i| {
        if (nh >= hits.len) break;
        const via: ?[]const u8 = blk: {
            if (query.len == 0) break :blk null;
            if (std.ascii.eqlIgnoreCase(c.name, query)) break :blk null; // exact name
            for (c.aliases) |a| {
                if (std.ascii.eqlIgnoreCase(a, query)) break :blk a; // exact alias
            }
            break :blk null;
        };
        const rank = builtinRank(c, query);
        if (rank == 255) continue;
        hits[nh] = .{ .idx = i, .via_alias = via };
        popup_ranks[nh] = rank;
        popup_keys[nh] = rankKey(c, query, rank);
        nh += 1;
    }
    // stable insertion sort by (rank, key)
    var a: usize = 1;
    while (a < nh) : (a += 1) {
        const h = hits[a];
        const r = popup_ranks[a];
        const k = popup_keys[a];
        var b: usize = a;
        while (b > 0 and (popup_ranks[b - 1] > r or (popup_ranks[b - 1] == r and popup_keys[b - 1] > k))) : (b -= 1) {
            hits[b] = hits[b - 1];
            popup_ranks[b] = popup_ranks[b - 1];
            popup_keys[b] = popup_keys[b - 1];
        }
        hits[b] = h;
        popup_ranks[b] = r;
        popup_keys[b] = k;
    }
    for (hits[0..nh]) |h| {
        const c = lineinput_cmds.table[h.idx];
        popup_items[popup_n] = .{ .name = c.name, .args = c.args, .desc = c.desc, .via_alias = h.via_alias };
        popup_n += 1;
    }
    // Skills block: name prefix first, then description substring.
    if (query.len == 0) {
        for (extra_cmds) |ec| {
            if (popup_n >= POPUP_MAX) break;
            popup_items[popup_n] = .{ .name = ec.name, .desc = ec.desc };
            popup_n += 1;
        }
        return;
    }
    for (extra_cmds) |ec| {
        if (popup_n >= POPUP_MAX) break;
        if (!std.ascii.startsWithIgnoreCase(ec.name, query)) continue;
        popup_items[popup_n] = .{ .name = ec.name, .desc = ec.desc };
        popup_n += 1;
    }
    if (query.len >= 2) {
        for (extra_cmds) |ec| {
            if (popup_n >= POPUP_MAX) break;
            if (std.ascii.startsWithIgnoreCase(ec.name, query)) continue; // already added
            if (!ciContains(ec.desc, query)) continue;
            popup_items[popup_n] = .{ .name = ec.name, .desc = ec.desc };
            popup_n += 1;
        }
    }
}

var popup_ranks: [POPUP_MAX]u8 = undefined;
var popup_keys: [POPUP_MAX]usize = undefined;

/// Rank of a builtin spec for query; 255 = no match. Mirrors
/// slash_commands.rankQuery without allocation.
fn builtinRank(c: lineinput_cmds.CommandSpec, q: []const u8) u8 {
    if (q.len == 0) return 4; // whole catalog, uniform rank → table order
    if (std.ascii.eqlIgnoreCase(c.name, q)) return 0;
    for (c.aliases) |a| {
        if (std.ascii.eqlIgnoreCase(a, q)) return 1;
    }
    if (std.ascii.startsWithIgnoreCase(c.name, q)) return 2;
    for (c.aliases) |a| {
        if (std.ascii.startsWithIgnoreCase(a, q)) return 3;
    }
    if (q.len >= 2 and ciContains(c.desc, q)) return 5;
    return 255;
}

fn rankKey(c: lineinput_cmds.CommandSpec, q: []const u8, rank: u8) usize {
    if (rank == 2) return c.name.len; // shorter prefix hit first
    if (rank == 3) {
        for (c.aliases) |a| {
            if (std.ascii.startsWithIgnoreCase(a, q)) return a.len;
        }
    }
    return 0;
}

/// Recompute the popup state from the live draft. Idempotent; runs at
/// every pinned repaint (writeEditorBlock entry) so every edit path —
/// typing, backspace, adopt, paste — converges without per-key hooks.
fn popupSyncFromDraft() void {
    popup_hint_name = "";
    popup_hint_args = "";
    if (!popup_enabled or !pending_shown) {
        popup_open = false;
        return;
    }
    const ed = live_ed orelse {
        popup_open = false;
        return;
    };
    const draft = ed.buf[0..ed.len];
    // Un-mute once the draft differs from the muted snapshot.
    if (popup_muted_len > 0 and !std.mem.eql(u8, draft, popup_muted_buf[0..popup_muted_len])) {
        popup_muted_len = 0;
    }
    var want_open = false;
    if (draft.len > 0 and draft[0] == '/' and !ed.browsing and
        std.mem.indexOfScalar(u8, draft, '\n') == null)
    {
        if (std.mem.indexOfScalar(u8, draft, ' ')) |sp| {
            // "/name " or "/name args…": S2 hint only for the exact
            // one-trailing-space form of a KNOWN command (builtin only —
            // skills carry no declared args).
            if (sp + 1 == draft.len) {
                if (lineinput_cmds.indexOfCommand(draft[1..sp])) |ti| {
                    const c = lineinput_cmds.table[ti];
                    if (c.args.len > 0) {
                        popup_hint_name = c.name;
                        popup_hint_args = c.args;
                    }
                }
            }
        } else if (ed.pos >= 1 and popup_muted_len == 0) {
            // Cursor inside the token (not on the '/' itself).
            want_open = true;
        }
    }
    if (!want_open) {
        popup_open = false;
        return;
    }
    const prev_name: ?[]const u8 = if (popup_open and popup_sel < popup_n) popup_items[popup_sel].name else null;
    popupFill(draft[1..]);
    if (popup_n == 0) {
        popup_open = false;
        return;
    }
    // Selection preservation across refilters: find the same command by
    // name (CC matches by id; name is our id). Fall back to 0.
    popup_sel = 0;
    if (prev_name) |pn| {
        for (popup_items[0..popup_n], 0..) |it, i| {
            if (std.mem.eql(u8, it.name, pn)) {
                popup_sel = i;
                break;
            }
        }
    }
    popup_open = true;
}

/// Adopt the selected row into the draft (Tab/Enter). No-arg commands
/// fill "/name" (dispatch's exact-match arms would reject a trailing
/// space); arg-taking ones fill "/name " which lands in S2 showing the
/// args hint. The next sync closes S1 — Tab leaves the command unsent.
fn popupAdopt(ed: *Editor) void {
    if (popup_n == 0 or popup_sel >= popup_n) return;
    const it = popup_items[popup_sel];
    ed.len = 0;
    ed.pos = 0;
    ed.nav = null;
    ed.browsing = false;
    ed.insertBytes("/") catch {};
    ed.insertBytes(it.name) catch {};
    if (it.args.len > 0) ed.insertBytes(" ") catch {};
    popup_open = false;
    popup_muted_len = 0;
}

/// Close the popup and mute re-triggering for THIS draft (Esc). The
/// snapshot un-mutes on the next edit (popupSyncFromDraft).
fn popupMute(ed: *Editor) void {
    popup_open = false;
    const draft = ed.buf[0..ed.len];
    const n = @min(draft.len, popup_muted_buf.len);
    @memcpy(popup_muted_buf[0..n], draft[0..n]);
    popup_muted_len = n;
}

/// True when the draft is a bare slash token ("/que", single line, no
/// space, cursor inside) — the popup-eligible shape.
fn draftSlashToken(ed: *Editor) bool {
    const d = ed.buf[0..ed.len];
    return d.len > 0 and d[0] == '/' and
        std.mem.indexOfScalar(u8, d, ' ') == null and
        std.mem.indexOfScalar(u8, d, '\n') == null and
        ed.pos >= 1;
}

/// The split row the CURRENTLY PAINTED pinned band sits below — from the
/// PAINT-TIME ledgers (region_h + last_block_rows), NOT the live draft:
/// submit empties the draft via takeLine BEFORE anyone repaints, so a
/// plain regionRows() then under-reports the painted band and leaves the
/// old rule/block rows orphaned (they ride the next arm's SU push into
/// the transcript as junk — pty-verified 2026-11-12). Every eraser
/// (regionEnd, regionApply re-apply) must clear down to THIS row.
fn paintedSplit() usize {
    if (region_h == 0) return regionRows();
    return @max(@max(region_h, 4) -| (2 +| last_block_rows), 1);
}

/// repaint hook: converge the popup state to the live draft before any
/// pinned-band layout math (regionRows counts popupVisibleRows). Idempotent.
fn popupSync() void {
    popupSyncFromDraft();
}

/// P3c Ctrl+O（与 Claude Code 的 verbose 开关同键）：循环工具输出显示档
/// 全量 → 简要 → 关键链路（2026-12-09 两态升三态）。回调由 repl 装配
/// （layering：util 层不 import turn 层）。回调返回新档位文案，供此处
/// 打印一行转录提示。
pub var on_verbose_toggle: ?*const fn () []const u8 = null;

/// Ctrl+O 之后紧随的回调（2026-12-09）：repl 用它在切档反馈行之后把
/// key 档期间被藏起来的输出按新档位补打（lineinput 不懂工具输出）。
/// 无参——与 on_verbose_toggle 同形；repl 经模块级上下文拿 writer。
pub var on_verbose_expand: ?*const fn () void = null;

/// Ctrl+T（Toggle 助记）：输出风格 default ↔ concise 互切。与
/// on_verbose_toggle 同模式——lineinput 不懂风格语义，只管按键与
/// 打印回调返回的反馈行。提示符与回合中都可按。
pub var on_style_toggle: ?*const fn () []const u8 = null;

/// Ctrl+V：从系统剪贴板粘一张图（2026-12-16，TODO P63）。回调自己读剪贴板、
/// 把图存进待提交列表，返回要插进编辑器的占位文本（如 `[Image #1]`）；null = 没有
/// 图 / 失败（回调自己打说明行）。与 on_style_toggle 同形——lineinput 不懂剪贴板。
pub var on_paste_image: ?*const fn () ?[]const u8 = null;

/// 终端粘贴落编辑器前的改写钩子（2026-12-16）：整段粘贴内容交给回调，返回
/// 非null = 用返回文本替代原文插进编辑器（回调自己打说明行）；null = 原样插入。
/// 用途：终端把剪贴板里的图粘成文件路径（Herdr / iTerm2 / 拖文件）→ 换成 `[Image #N]`。
/// 提示符与回合中两条路径都经 absorbPasted，一处挂钩两边生效。
pub var on_paste_text: ?*const fn (body: []const u8) ?[]const u8 = null;

fn ttyLock() void {
    const io = tty_io orelse return;
    tty_mu.lockUncancelable(io);
}

fn ttyUnlock() void {
    const io = tty_io orelse return;
    tty_mu.unlock(io);
}

/// Push the real writer's buffered bytes OUT before releasing tty_mu.
/// Every locked op then leaves the buffer empty, so the REPL's legacy
/// call-site flushes (outside any lock) can never race a half-written
/// escape sequence — on an empty buffer they are harmless no-ops.
fn flushReal(w: *std.Io.Writer) void {
    std.Io.Writer.flush(w) catch {};
}

/// (Re)apply the scroll-region bounds and paint all pinned rows fresh.
/// The transcript FLOW position (where the conversation prints) is the
/// cursor position at arm time — preserved across the DECSTBM change by
/// DECSC/DECRC. From then on: transcript lines print RELATIVELY at the
/// flow position (content grows downward from the top — no bottom-gap),
/// pinned rows paint with ABSOLUTE positioning, and the visible cursor
/// parks at the input block's end (the typing position).
fn regionApply(w: *std.Io.Writer) void {
    const h = @max(termHeight(), 4);
    // Popup state must converge BEFORE any split math (regionRows counts
    // the popup rows) — same convergence point as the keystroke path.
    popupSyncFromDraft();
    // OLD layout, captured BEFORE the ledgers update: a SHRINKING block
    // (line delete mid-edit, resize down) leaves its old rule/block rows
    // orphaned ABOVE the new rule line; DECSTBM then expands over them
    // and they scroll into the transcript as junk rows. The re-apply
    // branch clears the union of old+new pinned bands below.
    const prev_split = paintedSplit();
    region_h = h;
    const split = regionRows();
    last_block_rows = blockRows() + popupVisibleRows();
    if (!pending_shown) {
        // FIRST ARM. The cursor sits at the FLOW position (right after
        // the committed echo) — on an UNKNOWN row R (full-screen shell
        // history puts it at the bottom; a fresh screen near the top).
        // If R is below the split, naive printing lands ON the pinned
        // rows and erases itself ("nothing visible"). Fix WITHOUT
        // knowing R: scroll the WHOLE screen up by the pinned-row count
        // (SU), then move the cursor up the same amount — the content
        // that was at R is now at R-N, and CUU clamps at the top margin
        // for fresh screens, so every case lands inside the region.
        const n = h - split; // pinned rows: status + block
        std.Io.Writer.writeAll(w, "\x1b7") catch {}; // save flow (R,col)
        std.Io.Writer.writeAll(w, "\x1b[r") catch {}; // full-screen region
        std.Io.Writer.print(w, "\x1b[{d}S", .{n}) catch {}; // push all up n
        std.Io.Writer.print(w, "\x1b[1;{d}r", .{split}) catch {}; // real bounds (homes)
        std.Io.Writer.writeAll(w, "\x1b8") catch {}; // back to (R,col)
        std.Io.Writer.print(w, "\x1b[{d}A", .{n}) catch {}; // follow content: R-n (clamped)
        std.Io.Writer.writeAll(w, "\x1b7") catch {}; // re-save corrected flow
    } else {
        // RE-APPLY (block height changed / resize): the DECSC slot still
        // holds the FLOW position — do NOT touch it. DECSTBM homes the
        // cursor, which is fine: everything below paints absolutely and
        // parks explicitly. (Saving here would clobber the flow with the
        // parked typing position — every later transcript line then
        // printed ONTO the input block and erased itself: "nothing
        // visible".)
        std.Io.Writer.print(w, "\x1b[1;{d}r", .{split}) catch {};
        // Stale-band clear: wipe every row from the OLDER layout's rule
        // line down (union of old and new pinned bands — at most 8+ rows,
        // idempotent). Grow: old band ⊂ new band, harmless; shrink: the
        // orphaned rows above the new rule die HERE instead of leaking
        // into the transcript when DECSTBM expands over them.
        var stale_row = @min(prev_split, split) + 1;
        while (stale_row <= h) : (stale_row += 1) {
            std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{stale_row}) catch {};
        }
    }
    // Input-area frame: dim rule line ABOVE the block…
    paintRuleLine(w, split + 1);
    // …status line (prompt info + keys) at the very bottom.
    std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{@max(region_h, 4)}) catch {};
    if (pending_status_len > 0) {
        std.Io.Writer.print(w, "\x1b[2m{s}\x1b[0m", .{pending_status_buf[0..pending_status_len]}) catch {};
    } else {
        paintHintRow(w);
    }
    writeEditorBlock(w);
    pending_shown = true;
    pending_status_shown = true;
}

/// Display-cell location of the caret: row index + column, computed by
/// the SAME glyph walk that paints rows (single cursor model — the armed
/// renderer used to have none, so ↑/← moved ed.pos while the visible
/// caret stayed glued to the draft's tail).
///
/// Row membership: a caret at a soft-wrap boundary belongs to the NEXT
/// row (col 0); at a logical line's end it stays on that line's last row
/// (col = row width). The caret at draft.len lands on the final row.
const CaretScan = struct { nrows: usize, caret_row: usize, caret_col: usize };

fn collectBlockRowsCareting(
    out: *[64][]const u8,
    tw: usize,
    pw: usize,
    caret: usize,
    pills: []const ?PasteStat,
    draft: []const u8,
) CaretScan {
    var cs = CaretScan{ .nrows = 0, .caret_row = 0, .caret_col = 0 };
    var caret_done = caret > draft.len; // out-of-range: park on the last row
    var first_logical = true;
    var iter = std.mem.splitScalar(u8, draft, '\n');
    while (iter.next()) |logical| {
        const base: usize = @intFromPtr(logical.ptr) - @intFromPtr(draft.ptr);
        const avail: usize = if (first_logical) (if (tw > pw) tw - pw else 1) else tw;
        var col: usize = 0;
        var i: usize = 0;
        var row_start: usize = 0;
        while (i <= logical.len) {
            const cw = if (i < logical.len) glyphWidth(logical, i, pills) else 0;
            if (i == logical.len or (col > 0 and col + cw > avail)) {
                const row_end = base + i; // exclusive (soft wrap) / line end
                if (!caret_done and (caret < row_end or (caret == row_end and i == logical.len))) {
                    caret_done = true; // first match wins — later rows must not overwrite
                    cs.caret_row = cs.nrows;
                    const cut = caret -| base;
                    cs.caret_col = glyphStrWidth(logical[row_start..@min(cut, i)], pills) + (if (cs.nrows == 0) pw else 0);
                }
                if (cs.nrows < out.len) {
                    out[cs.nrows] = logical[row_start..i];
                    cs.nrows += 1;
                }
                row_start = i;
                col = 0;
                if (i == logical.len) break;
            }
            col += cw;
            i = nextGlyph(logical, i);
        }
        first_logical = false;
    }
    if (cs.nrows == 0) cs.nrows = 1; // empty draft: one blank row
    // Defensive: a caret past the end (or unmatched) parks on the last row.
    if (cs.caret_row >= cs.nrows) cs.caret_row = cs.nrows - 1;
    return cs;
}

/// Soft-wrapped display rows of the live draft — the painter's own walk.
/// Paste markers step as ONE glyph (nextGlyph) of their pill's width, so
/// a marker can never be split across rows or leak its inner bytes into
/// a row (the raw nextChar walk used to cut markers mid-triplet).
fn collectBlockRowsInto(out: *[64][]const u8, tw: usize, pw: usize) usize {
    const ed = live_ed;
    const pills: [PASTE_SLOTS]?PasteStat = if (ed) |e| e.pasteStats() else @splat(null);
    return collectBlockRowsCareting(out, tw, pw, std.math.maxInt(usize), &pills, liveDraft()).nrows;
}

/// Emit one display row: raw bytes when it holds no marker, otherwise a
/// glyph walk that renders each marker as its cyan pill text. A marker's
/// NUL bytes must NEVER reach the terminal raw (they used to leak as a
/// literal '0' — the "paste shows garbage instead of a pill" defect).
fn writeRowWithPills(w: *std.Io.Writer, row: []const u8, pills: []const ?PasteStat) void {
    if (std.mem.indexOfScalar(u8, row, 0) == null) {
        std.Io.Writer.writeAll(w, row) catch {};
        return;
    }
    var i: usize = 0;
    while (i < row.len) {
        if (markerLen(row, i) == 3) {
            const slot = row[i + 1] - '0';
            var tb: [48]u8 = undefined;
            const stat = pills[slot] orelse PasteStat{ .lines = 0, .bytes = 0 };
            std.Io.Writer.print(w, "\x1b[36m{s}\x1b[0m", .{pillText(stat, &tb)}) catch {};
            i += 3;
        } else {
            const n = nextChar(row, i);
            std.Io.Writer.writeAll(w, row[i..n]) catch {};
            i = n;
        }
    }
}

/// 输入区上边界横线的目录标签（2026-11-13 用户定纲：输入区显示当前
/// 所在目录，只取上一级/当前两级，如 "proj/agent"）。REPL 在构建提示符
/// 时设置；为空 = 纯横线（单测/非 TTY 形态）。cwd 会话内不变（工具的
/// cd 跑在子进程里），提示符级刷新足够。
pub var rule_dir_buf: [160]u8 = undefined;
pub var rule_dir_len: usize = 0;

pub fn regionDirSet(s: []const u8) void {
    const n = @min(s.len, rule_dir_buf.len);
    @memcpy(rule_dir_buf[0..n], s[0..n]);
    rule_dir_len = n;
}

fn paintRuleLine(w: *std.Io.Writer, row: usize) void {
    const tw = @max(currentTermWidth(), 8);
    std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K\x1b[2m", .{row}) catch {};
    const dir = rule_dir_buf[0..rule_dir_len];
    if (dir.len == 0) {
        var i: usize = 0;
        while (i < tw) : (i += 1) std.Io.Writer.writeAll(w, "─") catch {};
    } else {
        // "─ dir " 前缀 + 横线补满：整行恒为 tw 显示列（标签按显示宽
        // 截断，窄终端至少留 1 列横线收尾）。
        var head: [192]u8 = undefined;
        var f = std.Io.Writer.fixed(&head);
        std.Io.Writer.writeAll(&f, "─ ") catch {};
        writeClipped(&f, dir, @max(tw -| 4, 2), &.{}) catch {};
        std.Io.Writer.writeAll(&f, " ") catch {};
        const shown = f.buffered();
        std.Io.Writer.writeAll(w, shown) catch {};
        var fill = tw -| strWidth(shown);
        while (fill > 0) : (fill -= 1) std.Io.Writer.writeAll(w, "─") catch {};
    }
    std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
}

/// Popup name-column width — computed over the WHOLE catalog (+extras)
/// so the column never jitters while the filter narrows (CC's stable
/// maxColumnWidth). Lazily cached; invalidated when extras change.
var popup_name_w: usize = 0;

fn popupNameWidth() usize {
    if (popup_name_w > 0) return popup_name_w;
    var m: usize = 0;
    for (lineinput_cmds.table) |c| {
        var n: usize = 1 + c.name.len;
        if (c.args.len > 0) n += 1 + c.args.len;
        var amax: usize = 0;
        for (c.aliases) |a| amax = @max(amax, a.len);
        if (amax > 0) n += 3 + amax; // worst-case " (alias)" suffix
        m = @max(m, n);
    }
    for (extra_cmds) |ec| m = @max(m, 1 + ec.name.len);
    popup_name_w = m;
    return m;
}

/// Paint the popup's visible rows at absolute rows starting
/// `row_idx` — the band between the editor block and the status row.
/// Selected row: cyan "❯ /name <args>"; others: dim, two-space gutter.
/// Scroll window keeps the SELECTION centered (CC behavior).
fn writePopupRows(w: *std.Io.Writer, row_idx: usize) void {
    const vis = popupVisibleRows();
    if (!popup_open or vis == 0) return;
    if (popup_n <= vis) {
        popup_top = 0;
    } else {
        var top = popup_sel -| (vis / 2);
        if (top + vis > popup_n) top = popup_n - vis;
        popup_top = top;
    }
    const tw = @max(currentTermWidth(), 8);
    const nw = popupNameWidth();
    var i: usize = 0;
    var row = row_idx;
    while (i < vis) : (i += 1) {
        const it = popup_items[popup_top + i];
        const sel = popup_top + i == popup_sel;
        std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{row}) catch {};
        if (sel) {
            std.Io.Writer.writeAll(w, "\x1b[36m❯ ") catch {};
        } else {
            std.Io.Writer.writeAll(w, "\x1b[2m  ") catch {};
        }
        var nb: [128]u8 = undefined;
        var f = std.Io.Writer.fixed(&nb);
        std.Io.Writer.print(&f, "/{s}", .{it.name}) catch {};
        if (it.via_alias) |a| std.Io.Writer.print(&f, " ({s})", .{a}) catch {};
        if (it.args.len > 0) std.Io.Writer.print(&f, " {s}", .{it.args}) catch {};
        const name_field = nb[0..f.end];
        std.Io.Writer.writeAll(w, name_field) catch {};
        if (sel) std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
        var pad = nw -| name_field.len;
        while (pad > 0) : (pad -= 1) std.Io.Writer.writeAll(w, " ") catch {};
        std.Io.Writer.writeAll(w, "  ") catch {};
        // Description: width-aware clip to what remains of the row.
        const budget = tw -| @min(2 + nw + 2, tw);
        writeClipped(w, it.desc, budget, &.{}) catch {};
        std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
        row += 1;
    }
}

/// Paint the editor block into its pinned rows (absolute): every soft-
/// wrapped display row of the draft, the prompt prefix sharing row 0,
/// tail-windowed to the live block cap with a dim "↟ +N" marker row when
/// clipped. Cursor parks at the end of the LAST row's text — the typing
/// position.
fn writeEditorBlock(w: *std.Io.Writer) void {
    const split = regionRows();
    const tw = currentTermWidth();

    // The REAL prompt ("ziv[bypass] (model) [N%] > ") prefixes row 0 —
    // the input area identifies itself like a terminal prompt line. It
    // used to render nowhere at all (only the committed echo carried it),
    // which read as "not a real input box". Row 0's wrap budget gives the
    // prompt its columns first.
    const prompt = pendingPrompt();
    const pw = strWidth(prompt);
    var rows_buf: [64][]const u8 = undefined;
    const nrows: usize = collectBlockRowsInto(&rows_buf, tw, pw);

    // Marker row shares the cap: (cap-1) content rows + ↟ = cap total.
    const cap = liveBlockCap();
    const hidden = nrows -| (cap -| 1);
    // View window: always the TAIL — the newest rows matter while typing;
    // the ↟ marker below states how many older rows are hidden above.
    const start = if (hidden > 0) hidden else 0;
    var row_idx = split + 2; // +1 transcript split, +1 rule line
    if (hidden > 0) {
        std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K\x1b[2m↟ +{d} 行\x1b[0m", .{ row_idx, hidden }) catch {};
        row_idx += 1;
    }
    // P3c 配色：与提示符层编辑器同一套斜杠规则——已知命令 cyan、
    // 未知灰（StyleState 的判定在 emitLineP 侧；此处是钉行区的孪生
    // 实现，token 上限钳到本显示行的字节范围防软换行越界）。
    var slash_tok: usize = 0;
    var slash_known = false;
    {
        const draft = liveDraft();
        if (!self_browsing() and draft.len > 0 and draft[0] == '/') {
            const l0_len = std.mem.indexOfScalar(u8, draft, '\n') orelse draft.len;
            const tok_end = std.mem.indexOfScalar(u8, draft[0..l0_len], ' ') orelse l0_len;
            slash_tok = tok_end;
            // Skills (extra catalog) color like builtin commands.
            slash_known = lineinput_cmds.isKnownCommand(draft[0..tok_end]) or
                (tok_end > 1 and extraKnown(draft[1..tok_end]));
        }
    }
    const pills: [PASTE_SLOTS]?PasteStat = if (live_ed) |e| e.pasteStats() else @splat(null);
    var shown = start;
    while (shown < nrows and shown - start < cap) : (shown += 1) {
        std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{row_idx}) catch {};
        const row = rows_buf[shown];
        // Row 0 carries the prompt prefix (cyan, like a shell prompt);
        // continuation rows are bare.
        if (shown == 0 and pw > 0) {
            std.Io.Writer.print(w, "\x1b[36m{s}\x1b[0m", .{prompt}) catch {};
        }
        const color_head = shown == 0 and slash_tok > 0 and slash_tok <= row.len;
        if (color_head) {
            std.Io.Writer.writeAll(w, if (slash_known) "\x1b[36m" else "\x1b[90m") catch {};
            std.Io.Writer.writeAll(w, row[0..slash_tok]) catch {};
            std.Io.Writer.writeAll(w, "\x1b[0m") catch {};
            writeRowWithPills(w, row[slash_tok..], &pills);
        } else {
            writeRowWithPills(w, row, &pills);
        }
        row_idx += 1;
    }
    if (nrows > 0 and start >= nrows) {
        // Degenerate (shouldn't happen): keep an empty input row.
        std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{row_idx}) catch {};
    }
    // Completion popup band: between the editor block and the status row.
    writePopupRows(w, row_idx);
    // Park the caret at ed.pos's cell — every repaint ends with the
    // caret visible where editing will continue, not wherever the last
    // writeAll left it (the "arrow keys feel dead" root cause).
    parkCursor(w);
}

/// True while the region is armed — REPL output funnels through
/// regionPrintLine/RegionWriter so the persistent input row is never
/// overwritten.
pub fn regionUp() bool {
    return pending_shown;
}

/// Show the region with the given status: split the screen and pin the
/// two rows. The cursor ends on the input row after its text.
pub fn regionBegin(w: *std.Io.Writer, status: []const u8) void {
    ttyLock();
    defer ttyUnlock();
    pendingStatusSet(status);
    regionApply(w);
    flushReal(w);
}

/// Print one complete output line into the TRANSCRIPT area: park at the
/// scroll region's bottom-left and write (the trailing newline scrolls
/// the region; the pinned rows are untouched). Region down = plain
/// passthrough at the cursor.
pub fn regionPrintLine(w: *std.Io.Writer, line: []const u8) void {
    ttyLock();
    defer ttyUnlock();
    regionPrintLineLocked(w, line);
    flushReal(w);
}

fn regionPrintLineLocked(w: *std.Io.Writer, line: []const u8) void {
    if (!pending_shown) {
        std.Io.Writer.writeAll(w, line) catch {};
        if (line.len == 0 or line[line.len - 1] != '\n') {
            std.Io.Writer.writeAll(w, "\n") catch {};
        }
        return;
    }
    // Resize between frames: re-apply bounds before printing.
    if (termHeight() != region_h) regionApply(w);
    // Return to the flow position (saved by the last print/paint), write
    // RELATIVELY — the conversation grows downward from wherever it is;
    // the trailing newline scrolls the region only at its bottom row.
    std.Io.Writer.writeAll(w, "\x1b8") catch {};
    std.Io.Writer.writeAll(w, line) catch {};
    if (line.len == 0 or line[line.len - 1] != '\n') {
        std.Io.Writer.writeAll(w, "\n") catch {};
    }
    // Save the ADVANCED flow position, then park the visible cursor on
    // the input block's last row (the typing position).
    std.Io.Writer.writeAll(w, "\x1b7") catch {};
    parkCursor(w);
}

/// Park the visible caret at ed.pos's display cell. The armed renderer
/// used to hardcode the draft's TAIL (last logical line, end column) —
/// ↑/←/Home moved the buffer position while the caret never followed,
/// which read as "arrow keys don't work". Same glyph model as the row
/// painter, prompt-prefix and tail-window offsets included.
fn parkCursor(w: *std.Io.Writer) void {
    const tw = @max(currentTermWidth(), 8);
    const h = @max(region_h, 4);
    const ed = live_ed;
    const draft = liveDraft();
    const pills: [PASTE_SLOTS]?PasteStat = if (ed) |e| e.pasteStats() else @splat(null);
    const prompt = pendingPrompt();
    const pw = strWidth(prompt);
    const pos: usize = if (ed) |e| @min(e.pos, e.len) else 0;

    var rows_buf: [64][]const u8 = undefined;
    const cs = collectBlockRowsCareting(&rows_buf, tw, pw, pos, &pills, draft);
    const cap = liveBlockCap();
    const hidden = cs.nrows -| (cap -| 1);
    const start = if (hidden > 0) hidden else 0;
    // Screen row: split+2 (rule) + marker row + (caret_row - window start);
    // a caret scrolled out of the tail window clamps onto its edge row.
    var row = regionRows() + 2 + @intFromBool(hidden > 0) + (cs.caret_row -| start);
    row = @min(row, h - 1);
    var col = if (cs.caret_col == 0) 1 else cs.caret_col + 1;
    col = @min(col, tw);
    std.Io.Writer.print(w, "\x1b[{d};{d}H", .{ row, col }) catch {};
}

/// In-place repaint of the pinned rows (keystroke path): status row only
/// when its text changed is handled by regionStatus; here both rows get
/// refreshed (the draft changed).
pub fn renderPendingLine(w: *std.Io.Writer) void {
    ttyLock();
    defer ttyUnlock();
    renderPendingLineLocked(w);
    flushReal(w);
}

fn renderPendingLineLocked(w: *std.Io.Writer) void {
    if (liveDraft().len == 0 and pending_status_len == 0) {
        // TUI v2 常驻输入区：空草稿只重画（提示符行仍在 pinned 块里），
        // 不再解除 region——旧自动解除是"输入区消失"类观感的来源。
        if (pending_shown) {
            popupSyncFromDraft();
            writeEditorBlock(w);
        }
        return;
    }
    if (!pending_shown) {
        regionApply(w);
        return;
    }
    // Popup first: an open/closing popup changes the pinned band height
    // the comparison below (and writeEditorBlock) must already see.
    popupSyncFromDraft();
    // Terminal resize OR a draft whose row count changed (multi-line
    // growth/shrink — popup open/close included) re-applies the DECSTBM
    // bounds; otherwise repaint only the block's rows.
    if (termHeight() != region_h or blockRows() + popupVisibleRows() != last_block_rows) {
        regionApply(w);
        return;
    }
    writeEditorBlock(w);
}

/// End of turn: reset the scroll region, erase the pinned rows, park the
/// cursor directly below the transcript's last line — the next prompt
/// prints exactly there. Typed draft text is NOT frozen into the
/// transcript (the persistent editor keeps it for the next prompt).
pub fn regionEnd(w: *std.Io.Writer) void {
    ttyLock();
    defer ttyUnlock();
    regionEndLocked(w);
    flushReal(w);
}

fn regionEndLocked(w: *std.Io.Writer) void {
    if (!pending_shown) {
        pendingStatusSet("");
        return;
    }
    // Erase down to the OLDER of the draft-based and PAINT-based splits:
    // after a submit the draft is already empty (takeLine ran first), so
    // regionRows() alone claims a taller transcript than what was painted
    // and the old rule/block rows survive — then the next arm's SU push
    // rides them into the transcript as junk (the multi-line submit leak).
    const split = @min(regionRows(), paintedSplit());
    // Erase every pinned row (status + block), reset the scroll region,
    // and leave the cursor AT THE FLOW POSITION — directly below the
    // transcript's last line, where the next prompt naturally prints.
    // (The old protocol parked on a PINNED row; the next turn's status
    // paint overwrote the message echoed there — "history invisible".)
    // ␛8 FIRST: every caller enters here PARKED on the input row (after
    // regionPrintLine's parkCursor — submit→turn rebuild, regionFreeze,
    // modalEnter), so a bare ␛7 would save the PARK position as "flow",
    // clobbering the true flow slot regionPrintLine just saved. The next
    // first-arm dance then derives a MID-ROW flow anchor and every turn
    // line prints from column N onto the transcript — the committed
    // echo gets overprinted ("sent message invisible", 2026-11-13 pyte
    // repro). Restore the real flow, re-save it, then tear down.
    std.Io.Writer.writeAll(w, "\x1b8\x1b7") catch {}; // to FLOW, re-save it
    var row = region_h;
    var b: [32]u8 = undefined;
    while (row > split) : (row -= 1) {
        const seq = std.mem.print(&b, "\x1b[{d};1H\x1b[2K", .{row}) catch break;
        std.Io.Writer.writeAll(w, seq) catch {};
    }
    std.Io.Writer.writeAll(w, "\x1b[r\x1b8") catch {}; // reset bounds, back to flow
    pending_shown = false;
    pending_status_shown = false;
    region_h = 0;
    last_block_rows = 0;
    pendingStatusSet("");
}

/// End of turn, NORMAL completion: the status text (set via regionStatus
/// right before — the "✓ 完成 · in N → out M" summary) scrolls into the
/// TRANSCRIPT as its last line, then the region comes down. The summary
/// stays visible directly above the next prompt; the in/out numbers the
/// user tracks are never lost.
///
/// `full` is the COMPLETE summary text. The live status buffer is capped at
/// 96 bytes (pending_status_buf — the live row must not wrap onto the input
/// row), and the frozen line used to be printed from that buffer: a real
/// multi-round turn lost the tail of its summary, since 2026-12-06 the
/// "· 思考 N" segment ("… · 总 105ms · 思考" with the count gone). The
/// transcript line wraps like any other, so it prints `full`; empty `full`
/// falls back to the buffer.
pub fn regionFreeze(w: *std.Io.Writer, full: []const u8) void {
    ttyLock();
    defer ttyUnlock();
    if (pending_shown and pending_status_len > 0) {
        var buf: [256]u8 = undefined;
        const line: []const u8 = if (full.len > 0) full else pending_status_buf[0..pending_status_len];
        const summary = std.mem.print(&buf, "\x1b[2m{s}\x1b[0m\n", .{line}) catch "";
        regionPrintLineLocked(w, summary);
    }
    regionEndLocked(w);
    flushReal(w);
}

/// Paint the status row (absolute) and park the cursor back on the
/// input row's end. Caller sets pending_status first.
/// 输入区上边界 hint（空闲态的 meta 行）。列宽感知截断——字节切会砍
/// 烂多字节字符（⏵/·/CJK），且字节位≠显示列。两个绘制点（regionApply
/// 与 paintStatusRow）共用本函数——两处内联曾在 S22 开发中漂移过一次。
/// S2 参数提示态（"/name " 尾随空格）改显命令的参数形状。
fn paintHintRow(w: *std.Io.Writer) void {
    if (popup_hint_args.len > 0) {
        var hb: [96]u8 = undefined;
        var f = std.Io.Writer.fixed(&hb);
        std.Io.Writer.print(&f, "⏵ /{s} {s} — 补参数后 Enter 发送（Esc 关闭提示）", .{ popup_hint_name, popup_hint_args }) catch {};
        const shown = f.buffered();
        clipDimRow(w, shown);
        return;
    }
    const hint = "⏵ Enter 发送 · / 命令面板 · ↑↓ 历史/选择 · Tab 补全 · Esc 撤回 · Ctrl+R 搜索";
    clipDimRow(w, hint);
}

/// Width-aware dim row for the hint line (shared by both hint forms).
fn clipDimRow(w: *std.Io.Writer, s: []const u8) void {
    const tw = currentTermWidth();
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const next = nextChar(s, i);
        const cw = strWidth(s[i..next]);
        if (col + cw > tw) break;
        col += cw;
        i = next;
    }
    std.Io.Writer.print(w, "\x1b[2m{s}\x1b[0m", .{s[0..i]}) catch {};
}

fn paintStatusRow(w: *std.Io.Writer) void {
    // CC layout: the status line is the BOTTOM row (region_h) — the row
    // right above the block is the rule line. Must match regionApply.
    std.Io.Writer.print(w, "\x1b[{d};1H\x1b[2K", .{@max(region_h, 4)}) catch {};
    if (pending_status_len > 0) {
        std.Io.Writer.print(w, "\x1b[2m{s}\x1b[0m", .{pending_status_buf[0..pending_status_len]}) catch {};
    } else {
        paintHintRow(w);
    }
    parkCursor(w);
}

/// Refresh the status row only (tick path); the region stays put.
pub fn regionStatus(w: *std.Io.Writer, status: []const u8) void {
    ttyLock();
    defer ttyUnlock();
    pendingStatusSet(status);
    if (!pending_shown) return;
    if (termHeight() != region_h) {
        regionApply(w);
        flushReal(w);
        return;
    }
    paintStatusRow(w);
    // P3c 心跳自愈：500ms 节拍连带重绘输入块——任何瞬态擦除（首挂载
    // 滚屏舞步边界、外部清屏、resize 竞态、未知触发）在半秒内复原，
    // 对"发送后输入区消失"类问题免疫（2026-11-07 用户报障的根治策略）。
    writeEditorBlock(w);
    flushReal(w);
}

/// MODAL 生命周期（TUI v2，docs/tui-architecture.md）：菜单/面板打开前
/// 解除 region（菜单回到流内自绘——现行为）；退出时清流位置以下残留。
/// 收口在这里，menu.select 的全部调用点自动覆盖。
/// 不重 arm（2026-11-13 用户定纲：信息一律在输入区上方）：退出即
/// regionApply 会把光标 park 进编辑行，调用方随后的业务写（/config 的
/// 读取提示「回车=保留 · -=清除」、menu.readLine 的逐字节回显、结果
/// 行）全部落进输入区内部。region 保持解除，这些文本自然走流位置
/// （输入区上方）；规范 IDLE 态由下一次 readLine 进入时的 regionApply
/// 重建——dispatch 返回到 readLine 之间只有亚毫秒的窗口。
pub fn modalEnter(w: *std.Io.Writer) void {
    regionEnd(w);
}

pub fn modalExit(w: *std.Io.Writer) void {
    ttyLock();
    defer ttyUnlock();
    // 清掉菜单半绘残留（流位置以下）。region 维持解除（见上）。
    std.Io.Writer.writeAll(w, "\x1b[J") catch {};
    flushReal(w);
}

/// ── Region-aware transcript writer (the P0-b mechanism) ────────────
///
/// The REPL's business output during a turn funnels through this
/// UNBUFFERED Writer: with the live region UP every write is
/// line-atomic — bytes accumulate until '\n', then print ABOVE the
/// region via regionPrintLine; with the region DOWN bytes forward
/// verbatim (cursor codes, interactive prompts, and multi-write logical
/// lines keep their exact byte stream). Business code can therefore
/// print PLAINLY; a stray direct write can no longer scribble over the
/// persistent input row and desync the region's cursor anchor — the bug
/// class where the diff preview ate transcript rows.
///
/// Reentrancy rule: the region MECHANICS functions (regionBegin/End/
/// Freeze/Status, renderPendingLine, escProbe echo) must keep receiving
/// the REAL writer — this wrapper is for transcript text only.
/// ── Markdown table rendering (v0.7.5) ───────────────────────────────
/// Consecutive transcript lines that look like markdown table rows are
/// buffered and printed as ONE aligned block: column widths computed in
/// DISPLAY columns (CJK counts 2 — strWidth), separator rows (|---|)
/// rendered as a rule line, and an over-wide table shrunk to the current
/// terminal width by truncating the widest cells first. Printed rows are
/// committed — a later resize cannot reflow them (terminal scrollback is
/// immutable; no TUI can), but every table is CORRECT for the width at
/// print time.
/// A candidate table row: starts and ends with '|' after trimming.
fn isTableRow(line: []const u8) bool {
    const t = std.mem.trim(u8, line, " \t");
    return t.len >= 2 and t[0] == '|' and t[t.len - 1] == '|';
}

/// A separator row: every cell between the pipes is only -, :, or empty.
fn isTableSeparator(line: []const u8) bool {
    if (!isTableRow(line)) return false;
    var it = splitCells(line);
    while (it.next()) |cell| {
        for (cell) |ch| {
            if (ch != '-' and ch != ':') return false;
        }
    }
    return true;
}

/// Split "| a | b |" into cells "a", "b" (trimmed; no leading/trailing
/// empty artifacts). Allocator needed only for the slice list.
const CellIter = struct {
    rest: []const u8,
    fn next(self: *CellIter) ?[]const u8 {
        const r = std.mem.trim(u8, self.rest, " \t");
        if (r.len == 0) return null;
        // r starts with '|'
        var rest = r[1..];
        const bar = std.mem.indexOfScalar(u8, rest, '|') orelse return null; // no closing bar
        const cell = std.mem.trim(u8, rest[0..bar], " \t");
        rest = rest[bar..];
        self.rest = rest;
        return cell;
    }
};

fn splitCells(line: []const u8) CellIter {
    return .{ .rest = std.mem.trim(u8, line, " \t") };
}

/// Render the buffered table block into `out` (already newline-joined
/// rows). Width-adaptive: total display width ≤ term width, shrinking
/// the widest columns first (truncate cells with an ellipsis at a rune
/// boundary).
fn renderTableBlock(alloc: std.mem.Allocator, rows: []const []const u8, term_w: usize, out: *std.ArrayList(u8)) !void {
    // Parse all rows into cells; track column count.
    var cell_rows: std.ArrayList([]const []const u8) = .empty;
    defer {
        for (cell_rows.items) |cr| alloc.free(cr);
        cell_rows.deinit(alloc);
    }
    var max_cols: usize = 0;
    var has_sep = false;
    for (rows) |row| {
        if (isTableSeparator(row)) {
            has_sep = true;
            continue; // replaced by a rule line
        }
        var cells: std.ArrayList([]const u8) = .empty;
        errdefer cells.deinit(alloc);
        var it = splitCells(row);
        while (it.next()) |c| try cells.append(alloc, c);
        max_cols = @max(max_cols, cells.items.len);
        try cell_rows.append(alloc, try cells.toOwnedSlice(alloc));
    }
    if (cell_rows.items.len == 0) return;
    if (max_cols == 0) max_cols = 1;

    // Column widths in display columns ( widest cell per column ).
    const widths = try alloc.alloc(usize, max_cols);
    defer alloc.free(widths);
    @memset(widths, 0);
    for (cell_rows.items) |cr| {
        for (cr, 0..) |c, i| widths[i] = @max(widths[i], strWidth(c));
    }

    // 行宽口径（2026-11-10 修正）：一行 = │×(cols+1) + 每列(2 空格+宽)
    // = widthsTotal + 3*cols + 1（旧式少算 cols，宽表会超预算一列宽）。
    // 2026-12-17：左右各留缝——左边 1 空格缩进（与流式正文的 margin seed 对齐，
    // 边框不贴第 0 列），右边 2 列余量。
    const indent: usize = 1;
    const budget: usize = if (term_w > 4 + indent) term_w - 2 - indent else 10; // small margin
    // Shrink the widest column by one display column until the table
    // fits the terminal (cells then clip with an ellipsis at emit time).
    while (widthsTotal(widths, max_cols) + 3 * max_cols + 1 > budget) {
        var widest: usize = 0;
        for (widths[1..], 1..) |wd, i| {
            if (wd > widths[widest]) widest = i;
        }
        if (widths[widest] <= 3) break; // nothing left to shave
        widths[widest] -= 1;
    }

    // Emit（2026-11-10 用户定纲：既然画表就画实心制表线）：
    //   ┌────┬────┐   边框线整体 dim，数据行正常亮度——层级分明。
    //   │ a  │ b  │   分隔行(|---|)只保留为表头下的 ├─┼─┤ 规则线。
    //   └────┴────┘
    const dim = "\x1b[2m";
    const rst = "\x1b[0m";
    // 顶边
    try out.appendSlice(alloc, dim);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, "\u{250C}");
    for (widths, 0..) |wd, i| {
        if (i > 0) try out.appendSlice(alloc, "\u{252C}");
        var k: usize = 0;
        while (k < wd + 2) : (k += 1) try out.appendSlice(alloc, "\u{2500}");
    }
    try out.appendSlice(alloc, "\u{2510}");
    try out.appendSlice(alloc, rst ++ "\n");
    // 数据行（has_sep 时表头下画 ├─┼─┤）
    for (cell_rows.items, 0..) |cr, ri| {
        if (has_sep and ri == 1) {
            try out.appendSlice(alloc, dim);
            try out.append(alloc, ' ');
            try out.appendSlice(alloc, "\u{251C}");
            for (widths, 0..) |wd, i| {
                if (i > 0) try out.appendSlice(alloc, "\u{253C}");
                var k: usize = 0;
                while (k < wd + 2) : (k += 1) try out.appendSlice(alloc, "\u{2500}");
            }
            try out.appendSlice(alloc, "\u{2524}");
            try out.appendSlice(alloc, rst ++ "\n");
        }
        try out.append(alloc, ' ');
        try out.appendSlice(alloc, "\u{2502}");
        for (0..max_cols) |ci| {
            const cell = if (ci < cr.len) cr[ci] else "";
            try out.append(alloc, ' ');
            try appendClipped(alloc, out, cell, widths[ci]);
            var pad = widths[ci] -| strWidth(cell);
            while (pad > 0) : (pad -= 1) try out.append(alloc, ' ');
            try out.appendSlice(alloc, " \u{2502}");
        }
        try out.append(alloc, '\n');
    }
    // 底边
    try out.appendSlice(alloc, dim);
    try out.append(alloc, ' ');
    try out.appendSlice(alloc, "\u{2514}");
    for (widths, 0..) |wd, i| {
        if (i > 0) try out.appendSlice(alloc, "\u{2534}");
        var k: usize = 0;
        while (k < wd + 2) : (k += 1) try out.appendSlice(alloc, "\u{2500}");
    }
    try out.appendSlice(alloc, "\u{2518}");
    try out.appendSlice(alloc, rst ++ "\n");
}

fn widthsTotal(w: []const usize, n: usize) usize {
    var t: usize = 0;
    for (w[0..n]) |x| t += x;
    return t;
}

/// Append `s` clipped to `budget` display columns (ellipsis when cut, at
/// a rune boundary).
fn appendClipped(alloc: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8, budget: usize) !void {
    var col: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const next = nextChar(s, i);
        const cw = strWidth(s[i..next]);
        if (col + cw > budget) {
            if (budget >= 2) try out.appendSlice(alloc, "…");
            return;
        }
        try out.appendSlice(alloc, s[i..next]);
        col += cw;
        i = next;
    }
}

pub const RegionWriter = struct {
    real: *std.Io.Writer,
    /// Scratch allocator for the markdown-table renderer (null = table
    /// rendering disabled, passthrough).
    table_alloc: ?std.mem.Allocator = null,
    /// Buffered table rows (markdown table detected; flushed as one
    /// aligned block when the table ends).
    table_rows: std.ArrayList([]const u8) = .empty,
    /// Logical line under construction. A complete line (or a full
    /// accumulator — lines longer than the cap flush in pieces, since
    /// regionPrintLine terminates a newline-less payload) prints above
    /// the region immediately. Invariant: line_len < LINE_CAP between
    /// feeds, so the memcpy below always advances.
    line: [LINE_CAP]u8 = undefined,
    line_len: usize = 0,
    interface: std.Io.Writer = .{ .vtable = &vt, .buffer = &.{} },

    pub const LINE_CAP: usize = 8192;

    const vt = std.Io.Writer.VTable{
        .drain = drain,
        .flush = flush,
    };

    fn fromIface(w: *std.Io.Writer) *RegionWriter {
        return @alignCast(@fieldParentPtr("interface", w));
    }

    /// Buffer `bytes` up to the next '\n'; each complete line prints
    /// above the region as one regionPrintLine call. Markdown-table rows
    /// are held back and flushed as one ALIGNED block when the table
    /// ends (see renderTableBlock).
    fn feed(self: *RegionWriter, bytes: []const u8) void {
        ttyLock();
        defer ttyUnlock();
        self.feedLocked(bytes);
    }

    fn feedLocked(self: *RegionWriter, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const nl = std.mem.indexOfScalar(u8, rest, '\n');
            const take = if (nl) |i| i + 1 else rest.len;
            var seg = rest[0..take];
            rest = rest[take..];
            while (seg.len > 0) {
                const n = @min(seg.len, LINE_CAP - self.line_len);
                @memcpy(self.line[self.line_len..][0..n], seg[0..n]);
                self.line_len += n;
                seg = seg[n..];
                const complete = self.line[self.line_len - 1] == '\n';
                if (complete or self.line_len == LINE_CAP) {
                    self.emitLine(self.line[0..self.line_len]);
                    self.line_len = 0;
                }
            }
        }
    }

    /// One complete (or cap-flushed) line: table rows buffer, everything
    /// else flushes any open table first and prints.
    fn emitLine(self: *RegionWriter, raw: []const u8) void {
        const body = if (raw.len > 0 and raw[raw.len - 1] == '\n') raw[0 .. raw.len - 1] else raw;
        if (self.table_alloc) |alloc| {
            if (isTableRow(body)) {
                const dup = alloc.dupe(u8, body) catch {
                    self.flushTableBlockLocked();
                    regionPrintLineLocked(self.real, raw);
                    return;
                };
                self.table_rows.append(alloc, dup) catch {
                    alloc.free(dup);
                    self.flushTableBlockLocked();
                    regionPrintLineLocked(self.real, raw);
                    return;
                };
                if (self.table_rows.items.len >= 64) self.flushTableBlockLocked(); // safety
                return;
            }
        }
        self.flushTableBlockLocked();
        regionPrintLineLocked(self.real, raw);
    }

    /// Emit the buffered table (if any) as one aligned block.
    pub fn flushTableBlock(self: *RegionWriter) void {
        ttyLock();
        defer ttyUnlock();
        self.flushTableBlockLocked();
        flushReal(self.real);
    }

    fn flushTableBlockLocked(self: *RegionWriter) void {
        if (self.table_rows.items.len == 0) return;
        const alloc = self.table_alloc orelse {
            self.table_rows.clearRetainingCapacity();
            return;
        };
        var out: std.ArrayList(u8) = .empty;
        renderTableBlock(alloc, self.table_rows.items, currentTermWidth(), &out) catch {
            out.deinit(alloc);
            for (self.table_rows.items) |r| regionPrintLineLocked(self.real, r);
            self.clearTableRows();
            return;
        };
        regionPrintLineLocked(self.real, out.items);
        out.deinit(alloc);
        self.clearTableRows();
    }

    fn clearTableRows(self: *RegionWriter) void {
        const alloc = self.table_alloc orelse {
            self.table_rows = .empty;
            return;
        };
        for (self.table_rows.items) |r| alloc.free(@constCast(r));
        self.table_rows.deinit(alloc);
        self.table_rows = .empty;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self = fromIface(w);
        ttyLock();
        defer ttyUnlock();
        var consumed: usize = 0;
        if (regionUp()) {
            for (data[0 .. data.len - 1]) |s| self.feedLocked(s);
            var i: usize = 0;
            while (i < splat) : (i += 1) self.feedLocked(data[data.len - 1]);
            for (data[0 .. data.len - 1]) |s| consumed += s.len;
            consumed += data[data.len - 1].len * splat;
            flushReal(self.real);
            return consumed;
        }
        // Region down: verbatim passthrough. Buffered table rows and a
        // partial line buffered while the region was up go out first so
        // ordering is preserved.
        self.flushTableBlockLocked();
        if (self.line_len > 0) {
            std.Io.Writer.writeAll(self.real, self.line[0..self.line_len]) catch return error.WriteFailed;
            self.line_len = 0;
        }
        for (data[0 .. data.len - 1]) |s| {
            try std.Io.Writer.writeAll(self.real, s);
            consumed += s.len;
        }
        var i: usize = 0;
        while (i < splat) : (i += 1) {
            try std.Io.Writer.writeAll(self.real, data[data.len - 1]);
            consumed += data[data.len - 1].len;
        }
        return consumed;
    }

    /// Emit a buffered partial line (region up) — e.g. before the turn
    /// hands the bottom rows to a blocking interactive read. The REAL
    /// writer's flush stays the caller's job: the REPL flushes
    /// File.Writer explicitly at every print site, exactly as before.
    fn flush(w: *std.Io.Writer) std.Io.Writer.Error!void {
        const self = fromIface(w);
        ttyLock();
        defer ttyUnlock();
        self.flushTableBlockLocked();
        if (self.line_len > 0 and regionUp()) {
            regionPrintLineLocked(self.real, self.line[0..self.line_len]);
            self.line_len = 0;
        }
    }
};

test "RegionWriter: line-atomic above the region, verbatim when down" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    resetPendingState();
    regionBegin(&aw.writer, "st");
    const drawn = aw.written().len;
    var rw = RegionWriter{ .real = &aw.writer };

    // A logical line split across THREE writes (the old leak shape:
    // "  [tool result: " + body + "]\n") must emit NOTHING until the
    // newline — a partial write into the region rows is exactly the
    // corruption this writer exists to prevent.
    try std.Io.Writer.writeAll(&rw.interface, "  [tool result: ");
    try std.Io.Writer.writeAll(&rw.interface, "abc");
    try std.testing.expectEqual(drawn, aw.written().len); // fully buffered
    try std.Io.Writer.print(&rw.interface, "]\n", .{});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "  [tool result: abc]\n") != null);
    // It printed INTO the transcript area via the FLOW protocol: DECRC
    // back to the flow position, relative write, DECSC re-save — the
    // pinned rows are never touched by transcript growth.
    try std.testing.expect(std.mem.indexOf(u8, aw.written()[drawn..], "\x1b8  [tool result: abc]\n\x1b7") != null);
    // print() through the unbuffered interface is chunk-safe too.
    try std.Io.Writer.print(&rw.interface, "x={d}\n", .{7});
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "x=7\n") != null);

    // A partial line buffered while UP must come out in order once the
    // region drops, and post-drop writes pass through verbatim.
    try std.Io.Writer.writeAll(&rw.interface, "tail");
    regionEnd(&aw.writer);
    try std.Io.Writer.writeAll(&rw.interface, "+end\n");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "tail+end\n") != null);
    const before_plain = aw.written().len;
    try std.Io.Writer.writeAll(&rw.interface, "plain\n");
    try std.testing.expectEqual(before_plain + "plain\n".len, aw.written().len);
}

test "regionFreeze keeps the summary row and frees the prompt row" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    resetPendingState();
    regionBegin(&aw.writer, "✓ 完成 · in 3 → out 4 · 1.5s");
    const drawn = aw.written().len;
    regionFreeze(&aw.writer, "✓ 完成 · in 3 → out 4 · 1.5s");
    const out = aw.written()[drawn..];
    // The summary scrolled INTO the transcript as its last line (dim)…
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[2m✓ 完成 · in 3 → out 4 · 1.5s\x1b[0m") != null);
    // …the scroll region reset and the pinned rows were erased.
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[r") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[23;1H\x1b[2K") != null);
    try std.testing.expect(!regionUp());
}

test "regionFreeze prints the full summary even past the 96-byte live buffer (2026-12-06)" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    resetPendingState();
    // A real multi-round turn: 100+ bytes — longer than pending_status_buf.
    const row = "✓ 完成 · in 456789 → out 123456 · LLM 45次 2min 37s · 工具 123个 2min 37s · 总 2min 37s · 思考 45.1K";
    try std.testing.expect(row.len > 96);
    regionBegin(&aw.writer, row);
    // The LIVE buffer holds only the capped prefix (what the status row
    // showed for the instant before the freeze)…
    try std.testing.expectEqual(@as(usize, 96), pending_status_len);
    const drawn = aw.written().len;
    regionFreeze(&aw.writer, row);
    const out = aw.written()[drawn..];
    // …while the frozen transcript line is the complete row, tail included.
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[2m" ++ row ++ "\x1b[0m") != null);
    // Empty `full` → the capped buffer, as before the parameter existed.
    resetPendingState();
    regionBegin(&aw.writer, "✓ 完成 · in 3 → out 4");
    const drawn2 = aw.written().len;
    regionFreeze(&aw.writer, "");
    try std.testing.expect(std.mem.indexOf(u8, aw.written()[drawn2..], "\x1b[2m✓ 完成 · in 3 → out 4\x1b[0m") != null);
}

test "pendingStatusSet never cuts inside a multi-byte character" {
    defer pendingStatusSet("");
    // 94 ASCII bytes, then 思考: the 96-byte cap would land on the 3rd byte of 思.
    var s: []const u8 = "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123" ++ "思考";
    try std.testing.expectEqual(@as(usize, 94 + 6), s.len);
    pendingStatusSet(s);
    // Backs off to the character boundary (94), not 96 (mid-思).
    try std.testing.expectEqual(@as(usize, 94), pending_status_len);
    try std.testing.expectEqualStrings(s[0..94], pending_status_buf[0..pending_status_len]);
    // A cut that already lands on a boundary stays put.
    s = "01234567890123456789012345678901234567890123456789012345678901234567890123456789012345678901234" ++ "思考";
    pendingStatusSet(s);
    try std.testing.expectEqual(@as(usize, 95), pending_status_len);
}

/// Bracketed-paste state for the generation-period input path: a paste
/// during streaming feeds the editor as CONTENT (CR → newline, never
/// submit) instead of cancelling the generation the way a bare Esc does.
pub var paste_active: bool = false;

/// What a captured ESC-following sequence means.
const EscSeq = enum { cancel, paste_start, paste_end, newline };

fn classifyEscSeq(seq: []const u8) EscSeq {
    if (std.mem.eql(u8, seq, "[200~")) return .paste_start;
    if (std.mem.eql(u8, seq, "[201~")) return .paste_end;
    // Shift/Ctrl+Enter — legacy encoding (ESC then CR/LF, so `seq` is a
    // single "\r"/"\n") or kitty CSI-u ("13;<mods>u"). The editor inserts
    // a NEWLINE for these; the generation-period probe must do the SAME
    // into the pending buffer — classifying them as cancel killed the
    // turn and recalled the just-sent message the moment a supplement
    // went multi-line.
    if (seq.len == 1 and (seq[0] == '\r' or seq[0] == '\n')) return .newline;
    // `seq` includes the '[' introducer (captureEscSeq strips only the ESC).
    if (seq.len >= 4 and std.mem.startsWith(u8, seq, "[13;") and seq[seq.len - 1] == 'u') return .newline;
    return .cancel;
}

/// Capture the bytes following an ESC promptly (5ms per byte, `~`-styles
/// are 4-5 long). Returns the captured sequence WITHOUT the ESC. Checks
/// the reader's OWN buffer before polling the fd — a burst "ESC[200~…"
/// lands in ONE read and the kernel fd goes dry, so a poll-only loop
/// would see an empty sequence and misclassify.
fn captureEscSeq(r: *std.Io.Reader) [16]u8 {
    // 16: mouse SGR sequences ("[<0;100;200M") run past the old 8-byte cap.
    var seq: [16]u8 = @splat(0);
    var n: usize = 0;
    while (n < seq.len) {
        if (r.bufferedLen() == 0) {
            if (termio.pollInput(5) != 1) break;
        }
        const b = r.takeByte() catch break;
        seq[n] = b;
        n += 1;
        // '[' sits INSIDE the final-byte range — only a byte AFTER the
        // introducer (or any non-'[' first byte) in 0x40..0x7E ends it.
        if (n >= 2 and b >= 0x40 and b <= 0x7E) break;
        if (n == 1 and b != '[') break; // lone Esc — no sequence follows
    }
    return seq;
}

/// Committed-style echo of a queued user message that has now ENTERED the
/// conversation (mid-turn injection or auto-send at turn end): the real
/// prompt prefix + magenta text, identical to a normally submitted line —
/// every user message looks alike in the transcript. Region-safe: prints
/// ABOVE the live region when it is up.
pub fn regionEchoCommitted(w: *std.Io.Writer, line: []const u8) void {
    // Full multi-line echo: the typed block was erased on submit, this is
    // its only trace — a 380-byte single-string cap used to silently drop
    // most of a long paste. Per-line budget: ECHO_CAP_LINES lines /
    // ECHO_CAP_BYTES bytes with an explicit truncation marker (whole
    // lines hidden → "另有 N 行"; a line SLICED mid-way by the byte cap →
    // "本行已截断 N 字节" — the old condition missed the single-line
    // case entirely: a >8K one-line paste truncated with NO marker).
    var rest = line;
    var shown_lines: usize = 0;
    var shown_bytes: usize = 0;
    var eaten_nl: usize = 0;
    var sliced = false; // byte cap cut a line mid-way (not at its \n)
    while (rest.len > 0 and shown_lines < ECHO_CAP_LINES and shown_bytes < ECHO_CAP_BYTES) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        var cut = nl;
        if (shown_bytes + nl > ECHO_CAP_BYTES) {
            cut = ECHO_CAP_BYTES - shown_bytes;
            while (cut > 0 and (rest[cut] & 0xC0) == 0x80) cut -= 1;
        }
        if (shown_lines == 0) {
            var pb: [192]u8 = undefined;
            regionPrintLine(w, echoLine(&echo_head_buf, stripCsi(&pb, pendingPrompt()), "\x1b[1;35m", rest[0..cut], "\x1b[0m", false));
        } else {
            regionPrintLine(w, echoLine(&echo_body_buf, "", "\x1b[1;35m", rest[0..cut], "\x1b[0m", false));
        }
        shown_lines += 1;
        shown_bytes += cut;
        if (cut < nl) sliced = true;
        rest = if (nl < rest.len) blk: {
            eaten_nl += 1;
            break :blk rest[nl + 1 ..];
        } else "";
        if (sliced) break;
    }
    const lines = std.mem.count(u8, line, "\n") + 1;
    const whole_hidden = lines -| shown_lines; // whole lines never shown
    if (whole_hidden > 0 or sliced) {
        var mb: [96]u8 = undefined;
        const marker = if (whole_hidden == 0)
            std.mem.print(&mb, "\x1b[2m… 本行已截断 {d} 字节（/last 或 ↑ 召回全文）\x1b[0m", .{line.len -| (shown_bytes + eaten_nl)}) catch ""
        else
            std.mem.print(&mb, "\x1b[2m… 另有 {d} 行（/last 或 ↑ 召回全文）\x1b[0m", .{whole_hidden + @intFromBool(sliced)}) catch "";
        regionPrintLine(w, marker);
    }
}

var echo_head_buf: [8448]u8 = undefined;
var echo_body_buf: [8448]u8 = undefined;

fn echoLine(buf: []u8, head: []const u8, sgr: []const u8, text: []const u8, reset: []const u8, with_nl: bool) []const u8 {
    var f = std.Io.Writer.fixed(buf);
    std.Io.Writer.writeAll(&f, head) catch {};
    std.Io.Writer.writeAll(&f, sgr) catch {};
    std.Io.Writer.writeAll(&f, text) catch {};
    std.Io.Writer.writeAll(&f, reset) catch {};
    if (with_nl) std.Io.Writer.writeAll(&f, "\n") catch {};
    return f.buffered();
}

/// Same echo at the cursor (region down — the auto-send path right after
/// a turn ended).
pub fn echoCommittedDirect(w: *std.Io.Writer, line: []const u8) void {
    var buf: [640]u8 = undefined;
    std.Io.Writer.writeAll(w, committedBuf(&buf, line)) catch {};
}

/// Build "<prompt><magenta>text<reset>\n" into buf; head-capped at a
/// UTF-8 boundary. buf must be >= prompt(<=192) + text cap(380) + escapes:
/// 640 keeps every write below the cap — a mid-write overflow would drop
/// the trailing SGR reset and bleed magenta into the transcript.
fn committedBuf(buf: []u8, line: []const u8) []const u8 {
    var f = std.Io.Writer.fixed(buf);
    var pb: [192]u8 = undefined;
    std.Io.Writer.writeAll(&f, stripCsi(&pb, pendingPrompt())) catch return "\n";
    std.Io.Writer.writeAll(&f, "\x1b[1;35m") catch return "\n";
    var cut = @min(line.len, 380);
    while (cut > 0 and cut < line.len and (line[cut] & 0xC0) == 0x80) cut -= 1;
    std.Io.Writer.writeAll(&f, line[0..cut]) catch {};
    if (cut < line.len) std.Io.Writer.writeAll(&f, "…") catch {};
    std.Io.Writer.writeAll(&f, "\x1b[0m\n") catch {};
    return f.buffered();
}

/// ── P1: generation-period key pump ──────────────────────────────────
/// During a turn the SAME persistent editor handles keystrokes as the
/// prompt does — one identity, full editing capability (D2). Bytes come
/// from the stream callback's stdin drain and the provider stall waits
/// (waitSlice .input → liveSpoolPut). Enter queues the draft (existing
/// queue semantics); ONLY Esc/Ctrl-C cancel the generation (D4) —
/// editing keys can no longer kill a turn.
/// Bytes captured by the provider's stall wait (one at a time, ESC-led
/// sequences already resolved there): drained by editorLiveKey before
/// the reader.
pub var live_spool: [64]u8 = undefined;
pub var live_spool_len: usize = 0;

pub fn liveSpoolPut(b: u8) void {
    if (live_spool_len < live_spool.len) {
        live_spool[live_spool_len] = b;
        live_spool_len += 1;
    }
}

/// History walk shared by the prompt path and the live pump (D2 parity:
/// ↑/↓ during a generation browse history exactly like at the prompt).
fn editorHistoryUp(ed: *Editor) void {
    const history = ed.history orelse return;
    const alloc = ed.grow orelse return;
    if (ed.nav == null) {
        // A stale draft from an earlier navigation round (↓ back to
        // bottom, Ctrl-C) must be released before re-duping.
        if (ed.draft_owned) |d| {
            alloc.free(d);
            ed.draft_owned = null;
        }
        ed.draft_owned = alloc.dupe(u8, ed.buf[0..ed.len]) catch null;
        ed.nav = history.items.len;
    }
    if (ed.nav.? > 0) {
        ed.nav.? -= 1;
        ed.loadHistory(history.items[ed.nav.?]);
        ed.browsing = true;
    }
}

fn editorHistoryDown(ed: *Editor) void {
    const history = ed.history orelse return;
    if (ed.nav == null) return;
    if (ed.nav.? + 1 < history.items.len) {
        ed.nav.? += 1;
        ed.loadHistory(history.items[ed.nav.?]);
    } else {
        ed.nav = null;
        if (ed.draft_owned) |d| ed.loadHistory(d);
        ed.browsing = false;
    }
}

/// Apply one C0 ctrl-letter binding to the editor (shared by the kitty
/// CSI-u path in liveCsiEdit and the legacy raw-byte path in
/// editorLiveKey — the SAME key must edit the SAME way everywhere).
/// Ctrl-R search is prompt-only (its UI owns extra rows); Ctrl-C is the
/// caller's cancel. Returns false for keys this layer ignores.
fn applyCtrlEdit(ed: *Editor, b: u8) bool {
    switch (b) {
        0x01 => ed.pos = 0,
        0x05 => ed.pos = ed.len,
        0x02 => {
            if (ed.pos > 0) ed.pos = prevGlyph(ed.buf[0..ed.len], ed.pos);
        },
        0x06 => {
            if (ed.pos < ed.len) ed.pos = nextGlyph(ed.buf[0..ed.len], ed.pos);
        },
        0x17 => ed.deleteWordBack(),
        0x15 => ed.deleteToStart(),
        0x0b => ed.deleteToEnd(),
        0x04 => ed.deleteAt(),
        else => return false, // 0x12 (Ctrl-R) and friends: ignored live
    }
    return true;
}

/// True when `b` is a legacy-encoded ctrl byte the mid-turn editor edits
/// with (the subset of C0 the prompt switch also binds, minus the keys
/// with turn-specific semantics: Ctrl-C cancel, Ctrl-O/T toggles,
/// Ctrl-R search, Ctrl-Z suspend).
fn isLiveCtrlEdit(b: u8) bool {
    return switch (b) {
        0x01, 0x02, 0x04, 0x05, 0x06, 0x0b, 0x15, 0x17 => true,
        else => false,
    };
}

/// Apply one classified CSI body (without ESC/[) to the editor.
/// Returns false when the sequence is NOT an editing key (caller treats
/// it as a cancel — e.g. kitty CSI 27u = the Esc key).
/// ↑/↓ inside a multi-display-row draft: move the caret one DISPLAY row
/// (soft-wrap aware). True when handled; single-row drafts return false
/// and the caller walks history instead.
fn displayRowMove(ed: *Editor, dir: i8) bool {
    const tw = @max(currentTermWidth(), 8);
    const pills = ed.pasteStats();
    const np = moveVerticallyDisplay(ed.buf[0..ed.len], ed.pos, dir, tw, strWidth(pendingPrompt()), &pills) orelse return false;
    ed.pos = np;
    return true;
}

fn liveCsiEdit(ed: *Editor, body: []const u8) bool {
    switch (classifyCsi(body)) {
        .right => {
            if (ed.pos < ed.len) ed.pos = nextChar(ed.buf[0..ed.len], ed.pos);
        },
        .left => {
            if (ed.pos > 0) ed.pos = prevChar(ed.buf[0..ed.len], ed.pos);
        },
        .up => {
            if (!displayRowMove(ed, -1)) editorHistoryUp(ed);
        },
        .down => {
            if (!displayRowMove(ed, 1)) editorHistoryDown(ed);
        },
        .home => ed.pos = 0,
        .end => ed.pos = ed.len,
        .delete => ed.deleteAt(),
        .word_left => ed.wordLeft(),
        .word_right => ed.wordRight(),
        .newline => ed.insertBytes("\n") catch {},
        .ctrl => {
            // Reuse the prompt's ctrl bindings where they edit; Ctrl-R
            // search is prompt-only (its UI owns extra rows), Ctrl-C is
            // handled by the caller as cancel.
            const b = ctrlLetterByte(body) orelse return true;
            _ = applyCtrlEdit(ed, b);
        },
        .esc => return false,
        .ignore => {},
        .paste_start => {}, // unreachable live: paste mode is handled upstream
    }
    return true;
}

/// Enter during a generation: queue the editor's draft as a message
/// (mid-turn injection / auto-send at turn end — unchanged semantics),
/// then reset the draft. Confirmation flashes in the STATUS row.
fn liveQueueSubmit(ed: *Editor, w: ?*std.Io.Writer) bool {
    if (ed.len == 0) return false;
    if (queued_count >= QUEUED_MAX) return false;
    const alloc = ed.grow orelse return false;
    const line = ed.takeLine(alloc) catch return false;
    defer alloc.free(line);
    // 截到帽上时对齐 UTF-8 边界（2026-12-20）：此前在任意字节处硬切——
    // 截点落在 CJK/emoji 中间会把非法 UTF-8 注入历史，随后发给网关可能
    // 整回合 400。同函数的回显路径（380 字符处）一直有这个回退，排队路径
    // 漏了。截断还要**说出来**：只打「已排队」时用户以为全文都在。
    var n = @min(line.len, QUEUED_CAP);
    if (n < line.len) {
        while (n > 0 and (line[n] & 0xC0) == 0x80) n -= 1;
    }
    @memcpy(queued_msgs[queued_count][0..n], line[0..n]);
    queued_lens[queued_count] = n;
    const was_cut = n < line.len;
    queued_echoed[queued_count] = w != null;
    queued_done[queued_count] = false;
    // A leading '/' makes it a command: never injected into the model's
    // history, dispatched by the prompt loop once the turn ends.
    queued_cmd[queued_count] = line.len > 0 and line[0] == '/';
    queued_wait[queued_count] = false;
    queued_instant[queued_count] = false;
    var queue_note: []const u8 = if (was_cut) "↳ 已排队（超过排队上限，已截断）" else "↳ 已排队";
    if (queued_cmd[queued_count]) {
        const cls = lineinput_cmds.midturnClass(line);
        queued_wait[queued_count] = cls == .wait;
        queued_instant[queued_count] = cls == .instant;
        queue_note = cls.queueNote();
    }
    queued_count += 1;
    if (w) |ww| {
        // VISIBILITY (the "排队+1 啥也看不见" fix): the queued message
        // echoes into the TRANSCRIPT immediately — committed-style, with
        // a dim queue marker — so the user sees WHAT they sent, not a
        // counter. Injection/auto-send skip their own echo (the flag).
        var buf: [768]u8 = undefined;
        var f = std.Io.Writer.fixed(&buf);
        var pb: [192]u8 = undefined;
        std.Io.Writer.writeAll(&f, stripCsi(&pb, pendingPrompt())) catch {};
        std.Io.Writer.writeAll(&f, "\x1b[1;35m") catch {};
        var cut = @min(line.len, 380);
        while (cut > 0 and cut < line.len and (line[cut] & 0xC0) == 0x80) cut -= 1;
        std.Io.Writer.writeAll(&f, line[0..cut]) catch {};
        if (cut < line.len) std.Io.Writer.writeAll(&f, "…") catch {};
        std.Io.Writer.print(&f, "\x1b[0m\x1b[2m {s}\x1b[0m\n", .{queue_note}) catch {};
        // Echo + status repaint under ONE hold (review ① 2026-11-06): the
        // old shape called locked regionPrintLine, released, then painted
        // the status row UNLOCKED — the exact DECSC-clobber interleave the
        // tty mutex exists to kill, reachable on every mid-turn Enter.
        ttyLock();
        regionPrintLineLocked(ww, f.buffered());
        var sb: [96]u8 = undefined;
        const st = std.mem.print(&sb, "↳ 已排队 {d} 条 · 本轮生效或回合后自动发送", .{queuedCount()}) catch "";
        pendingStatusSet(st);
        if (pending_shown) {
            if (termHeight() != region_h) {
                regionApply(ww);
            } else {
                paintStatusRow(ww);
            }
        }
        flushReal(ww);
        ttyUnlock();
    }
    return true;
}

/// Drain every available keystroke into the persistent editor. Returns
/// true when the user cancelled the generation (Esc / Ctrl-C). `w` null
/// in drain contexts — capture without echo.
pub fn editorLiveKey(r: *std.Io.Reader, w: ?*std.Io.Writer) bool {
    const ed = live_ed orelse return false;
    while (true) {
        var c: u8 = undefined;
        if (live_spool_len > 0) {
            c = live_spool[0];
            live_spool_len -= 1;
            std.mem.copyForwards(u8, live_spool[0..live_spool_len], live_spool[1 .. live_spool_len + 1]);
        } else {
            if (r.bufferedLen() == 0) {
                if (termio.pollInput(0) != 1) return false;
            }
            c = r.takeByte() catch return false;
        }
        if (paste_active) {
            // Paste content, STAGED until 201~ (2026-11-12): the mid-turn
            // pump folds big pastes exactly like the prompt path — bytes
            // accumulate in liveStageByte, the terminator runs the shared
            // absorbPasted fold decision. An in-paste ESC that is not the
            // terminator is dropped (prompt-path parity: control bytes
            // other than \n/\t never enter the buffer — it used to splice
            // raw ESC+seq bytes into the editor, the one behavior that
            // differed from the prompt path).
            if (c == 0x1b) {
                const seq = captureEscSeq(r);
                const sl = std.mem.sliceTo(&seq, 0);
                if (classifyEscSeq(sl) == .paste_end) {
                    paste_active = false;
                    ed.liveAbsorb() catch {};
                    if (w) |ww| renderPendingLine(ww);
                    continue;
                }
                continue;
            }
            ed.liveStageByte(c) catch {};
            continue;
        }
        if (c == 0x03) {
            // Ctrl-C cancels like Esc; swallow an immediately-following
            // second press so it cannot leak into the next prompt.
            if (termio.pollInput(5) == 1) {
                _ = r.takeByte() catch {};
            }
            return true;
        }
        if (c != 0x1b) {
            if (c == 0x0F) {
                // Ctrl+O: tool-output verbosity toggle (works mid-turn and
                // at the prompt — one muscle memory everywhere).
                if (on_verbose_toggle) |cb| {
                    if (w) |ww| regionPrintLine(ww, cb()); // self-locking
                }
                // 回溯展开紧跟反馈行：没有 writer 的调用方（生成前的
                // null-writer 预排空）连档位文案都不打，也不单独补打输出
                // （审查 F8）——被藏条目的标记留着，下次按键再展开。
                if (w != null) {
                    if (on_verbose_expand) |ex| ex();
                }
                if (w) |ww| renderPendingLine(ww);
                continue;
            }
            if (c == 0x14) {
                // Ctrl+T: output-style toggle (same pattern as Ctrl+O).
                if (on_style_toggle) |cb| {
                    if (w) |ww| regionPrintLine(ww, cb());
                }
                if (w) |ww| renderPendingLine(ww);
                continue;
            }
            if (c == 0x16) {
                // Ctrl+V：粘剪贴板里的图；有图就插占位文本。
                if (on_paste_image) |cb| {
                    if (cb()) |tok| ed.insertBytes(tok) catch {};
                }
                if (w) |ww| renderPendingLine(ww);
                continue;
            }
            if (c == '\r') {
                _ = liveQueueSubmit(ed, w);
            } else if (c == 0x7f or c == 0x08) {
                ed.backspace();
                ed.browsing = false;
            } else if (isLiveCtrlEdit(c)) {
                // Legacy-encoded ctrl keys (Ctrl-U/A/E/W/K/B/F/D on
                // non-kitty terminals) used to fall through here silently
                // — only the CSI-u re-encoding reached liveCsiEdit, so the
                // mid-turn editor "lost" the prompt's readline bindings.
                // Same key, same edit, both encodings.
                _ = applyCtrlEdit(ed, c);
            } else if (c >= 0x20 or c == '\n' or c == '\t') {
                ed.insertBytes(&.{c}) catch {};
                ed.browsing = false;
            }
            if (w) |ww| renderPendingLine(ww);
            continue;
        }
        // ESC: classify what follows. Editing CSIs edit; newline inserts;
        // only a REAL Esc key cancels (D4). Unknown sequences (mouse, focus,
        // …) must not leak as text — the classifier swallows them.
        const seq = captureEscSeq(r);
        const sl = std.mem.sliceTo(&seq, 0);
        switch (classifyEscSeq(sl)) {
            .paste_start => paste_active = true,
            .paste_end => {},
            .newline => ed.insertBytes("\n") catch {},
            .cancel => {
                if (sl.len == 0) return true; // lone Esc
                if (!liveCsiEdit(ed, sl[1..])) return true; // CSI 27u etc.
            },
        }
        if (w) |ww| renderPendingLine(ww);
    }
}

/// Streaming painter for the input block's content rows: walks soft-wrapped
/// rows of each logical line, writing only rows in [top, bot) of the
/// content-row space. `gr` is the CURRENT content row; `painted` counts
/// the rows that actually hit the terminal.
const BlockPainter = struct {
    w: *std.Io.Writer,
    top: usize,
    bot: usize,
    gr: usize = 0,
    painted: usize = 0,
    row_open: bool = false, // a visible row is under the cursor

    fn openRow(self: *BlockPainter) !void {
        if (self.gr < self.top or self.gr >= self.bot) return; // clipped
        if (self.row_open) try self.w.writeAll("\r\n");
        self.row_open = true;
        self.painted += 1;
    }
};

const StyleKind = enum { none, cyan, gray, mag };

/// SGR state shared across the block's lines: what is currently emitted,
/// plus the per-render styling decisions (browsing magenta, slash-command
/// token colors, whether the prompt shares content row 0).
const StyleState = struct {
    cur: StyleKind = .none,
    browse: bool = false,
    is_first: bool = false, // painting line 0 of the buffer
    slash_tok: usize = 0, // cyan/gray up to this byte on line 0
    slash_known: bool = false,
    allow_prompt: bool = false,
};

/// Non-blocking CSI pickup after an ESC that a context cannot follow with
/// the blocking seq2 read (search mode): kitty terminals deliver Esc as
/// one burst ESC[27u, so the body is already buffered — swallow it (with
/// a 5 ms grace for split reads) instead of leaking "[27u" as text. A
/// lone legacy Esc (nothing promptly following) returns null. The one
/// byte taken while probing is NOT pushback-able: '\r' (alt+enter) is
/// reported so the caller can handle it; anything else is dropped.
fn tryTakeCsi(r: *std.Io.Reader, body: *[16]u8) ?struct { seq: []const u8, alt_enter: bool } {
    if (r.bufferedLen() == 0) {
        if (termio.pollInput(5) != 1) return null;
    }
    const c = r.takeByte() catch return null;
    if (c != '[') {
        if (c == '\r') return .{ .seq = "", .alt_enter = true };
        return .{ .seq = "", .alt_enter = false }; // rare alt+letter: dropped
    }
    var n: usize = 0;
    while (n < body.len) {
        if (r.bufferedLen() == 0) {
            if (termio.pollInput(5) != 1) break;
        }
        const b = r.takeByte() catch break;
        body[n] = b;
        n += 1;
        if ((b >= 0x40 and b <= 0x7E) and b != ';') break; // final byte
    }
    if (n == 0) return null;
    return .{ .seq = body[0..n], .alt_enter = false };
}

const Editor = struct {
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    r: *std.Io.Reader,
    prompt: []const u8,
    buf: []u8,
    len: usize = 0,
    pos: usize = 0,
    /// Set in readLine: grow the buffer on overflow (typing and paste);
    /// tests construct the editor with a fixed buffer and no grower.
    grow: ?std.mem.Allocator = null,
    owned_buf: ?[]u8 = null, // the heap allocation behind buf when growing
    /// True while the line shows a HISTORY entry (up/down navigation): the
    /// line renders bold magenta so it is instantly tellable apart from a
    /// fresh draft. Editing drops back to the draft style.
    browsing: bool = false,
    /// Rows occupied by the last painted block and the block-relative row
    /// the cursor is parked on. The next render clears exactly that region
    /// before repainting. Anything that prints OUTSIDE render() (the
    /// reverse-search line, Ctrl-C status text) must reset both to 0 so
    /// the next render starts fresh instead of clearing at a stale anchor.
    last_rows: usize = 0,
    park_row: usize = 0,
    /// Byte re-injected by the CSI handler (kitty ctrl+letter → C0): the
    /// main loop picks it up as the next key press so every existing
    /// binding runs through its ORIGINAL dispatch path — no logic forks.
    injected: ?u8 = null,
    /// Folded-paste side slots: full content behind each buffer marker.
    /// data is grow-allocator owned; readLine frees them on every exit.
    pastes: [PASTE_SLOTS]?PasteSlot = @splat(null),
    /// Mid-turn paste staging (2026-11-12): bytes accumulate here
    /// (CRLF-normalized, control-filtered — pasteBody's rules) until
    /// 201~, then liveAbsorb runs the SAME fold decision as the prompt
    /// path. Empty/&.{} between pastes; grow-owned while staging.
    live_stage: []u8 = &.{},
    live_stage_len: usize = 0,
    /// Line count, seeded at 1 like pasteBody's plines (a body with no
    /// newline is ONE line).
    live_stage_lines: usize = 1,
    live_skip_lf: bool = false,
    /// ── P1 (tui-event-loop): session-shared editor state ──
    /// The editor instance now outlives a single readLine call (the
    /// generation-period key pump drives the SAME buffer), so navigation
    /// state moves from readLine locals into the editor where both key
    /// sources see it.
    history: ?*std.ArrayList([]u8) = null,
    nav: ?usize = null, // history index while navigating
    draft_owned: ?[]u8 = null, // pre-navigation draft (heap: line may be long)

    /// Free every folded-paste slot (buffer markers referencing them die
    /// with the buffer content they annotated).
    fn releaseSlots(self: *Editor) void {
        const g = self.grow orelse {
            self.pastes = @splat(null);
            return;
        };
        for (&self.pastes) |*ps| {
            if (ps.*) |d| g.free(d.data);
            ps.* = null;
        }
    }

    /// Stage one raw byte of a mid-turn paste.
    fn liveStageByte(self: *Editor, pc: u8) !void {
        const g = self.grow orelse return;
        const nb = pasteNormalize(pc, &self.live_skip_lf) orelse return;
        if (nb < 0x20 and nb != '\t' and nb != '\n') return;
        if (self.live_stage_len >= self.live_stage.len) {
            if (self.live_stage.len >= INPUT_CAP) return; // cap: drop tail
            const cap = @min(@max(self.live_stage.len * 2, 256), INPUT_CAP);
            const grown = try g.realloc(self.live_stage, cap);
            self.live_stage = grown;
        }
        self.live_stage[self.live_stage_len] = nb;
        self.live_stage_len += 1;
        if (nb == '\n') self.live_stage_lines += 1;
    }

    /// Fold decision for the staged body (shared with pasteBody), then
    /// reset the staging state. Slot path: the (possibly realloc'd)
    /// block's ownership moves into the paste slot.
    fn liveAbsorb(self: *Editor) !void {
        const g = self.grow orelse return;
        var block = self.live_stage;
        var is_slot = false;
        try self.absorbPasted(block[0..self.live_stage_len], self.live_stage_lines, &block, &is_slot);
        if (!is_slot) g.free(block);
        self.live_stage = &.{};
        self.live_stage_len = 0;
        self.live_stage_lines = 1;
    }

    /// Drop a partially-staged paste (turn ended before 201~ arrived,
    /// editor teardown) — frees the block and resets the counters.
    fn liveStageDiscard(self: *Editor) void {
        if (self.grow) |g| {
            if (self.live_stage.len > 0) g.free(self.live_stage);
        }
        self.live_stage = &.{};
        self.live_stage_len = 0;
        self.live_stage_lines = 1;
    }

    /// Reset to a fresh empty draft: submit/queue handoff. Paste slots
    /// were expanded into the taken line; nav/draft state ends with the
    /// draft that used it.
    pub fn clearForNewDraft(self: *Editor) void {
        self.len = 0;
        self.pos = 0;
        self.browsing = false;
        self.nav = null;
        if (self.draft_owned) |d| {
            if (self.grow) |g| g.free(d);
            self.draft_owned = null;
        }
        self.releaseSlots();
        self.last_rows = 0;
        self.park_row = 0;
    }

    /// Expand folded pastes, return the line as a fresh allocation, and
    /// leave the editor as an empty draft. Null on allocation failure
    /// (editor keeps its content — the caller may retry).
    pub fn takeLine(self: *Editor, alloc: std.mem.Allocator) ![]u8 {
        var exp: ?[]u8 = null;
        if (std.mem.indexOfScalar(u8, self.buf[0..self.len], 0) != null) {
            exp = expandPasted(alloc, self.buf[0..self.len], &self.pastes) catch null;
        }
        const line = exp orelse try alloc.dupe(u8, self.buf[0..self.len]);
        self.clearForNewDraft();
        return line;
    }

    fn pasteStats(self: *const Editor) [PASTE_SLOTS]?PasteStat {
        var st: [PASTE_SLOTS]?PasteStat = @splat(null);
        for (self.pastes, 0..) |p, i| {
            if (p) |d| st[i] = .{ .lines = d.lines, .bytes = d.data.len };
        }
        return st;
    }

    /// Erase the previously painted block: lift the cursor back to the
    /// block's top-left (park_row rows up), clear every row it occupied
    /// (CUD, never \n — clearing must not scroll), and leave the cursor at
    /// the block's top row. Resets last_rows/park_row to 0.
    fn clearBlock(self: *Editor) !void {
        // Armed (TUI v2 pinned area): the block lives on ABSOLUTE rows —
        // a relative walk here would eat the status/hint row and the
        // transcript (the multi-line ghosting root cause). Reset the
        // ledger only; the pinned painter refreshes absolutely.
        if (pending_shown) {
            self.last_rows = 0;
            self.park_row = 0;
            return;
        }
        try self.csi1("\x1b[{d}A", self.park_row);
        const n = @min(self.last_rows, CLEAR_ROW_CAP);
        if (n > 0) {
            try self.w.writeAll("\r\x1b[2K");
            var i: usize = 1;
            while (i < n) : (i += 1) try self.w.writeAll("\x1b[B\r\x1b[2K");
            try self.csi1("\x1b[{d}A", n - 1);
        }
        self.last_rows = 0;
        self.park_row = 0;
    }

    /// Emit a one-parameter CSI (cursor up/down/right) when n > 0.
    fn csi1(self: *Editor, comptime fmt: []const u8, n: usize) !void {
        if (n == 0) return;
        var b: [16]u8 = undefined;
        const seq = std.mem.print(&b, fmt, .{n}) catch return;
        try self.w.writeAll(seq);
    }

    /// Paint the input block: prompt + every windowed logical line,
    /// soft-wrapped at the terminal width. Overwidth lines wrap onto
    /// several physical rows — the block-aware clear makes that safe, which
    /// the old single-row `\r\x1b[2K` repaint was not (each keystroke on an
    /// overwidth line used to smear one more full copy onto the screen).
    /// Huge buffers window around the cursor with ↟/↡ clipped counts.
    fn render(self: *Editor) !void {
        // Armed: this editor IS the pinned draft (readLine registers it
        // as live_ed) — repaint through the ABSOLUTE pinned-area painter.
        // The relative ledger below is the flow-mode (region down) path.
        if (pending_shown) {
            renderPendingLineLocked(self.w);
            flushReal(self.w);
            return;
        }
        const term_w = @max(effWidth(), 8);
        const had_block = self.last_rows > 0;
        try self.clearBlock();
        if (!had_block) try self.w.writeAll("\r\x1b[2K");

        const line = self.buf[0..self.len];
        const prompt_w = strWidth(self.prompt);
        const first_avail = if (term_w > prompt_w) term_w - prompt_w else 1;

        // ── Census: total logical lines, the cursor's line, offset in it.
        const total_lines = std.mem.count(u8, line, "\n") + 1;
        var line_start: usize = 0;
        var cur_line: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, line_start, '\n')) |nl| {
            if (self.pos > nl) {
                cur_line += 1;
                line_start = nl + 1;
            } else break;
        }

        // ── Logical-line window: all lines, or a window around the cursor.
        //    The window is MAX-2 lines so the ↟/↡ edge rows still fit the
        //    block cap.
        const row_budget = MAX_VIEW_ROWS - 2;
        var spans: [MAX_VIEW_ROWS]LineSpan = undefined;
        var nspans: usize = 0;
        var clip_above: usize = 0;
        var clip_below: usize = 0;
        {
            var first: usize = 0;
            var last: usize = total_lines; // exclusive
            if (total_lines > row_budget) {
                const half = row_budget / 2;
                first = cur_line -| half;
                last = @min(first + row_budget, total_lines);
                first = last - row_budget;
            }
            clip_above = first;
            clip_below = total_lines - last;
            var s: usize = 0;
            var li: usize = 0;
            while (li < last and s <= line.len) : (li += 1) {
                const e = std.mem.indexOfScalarPos(u8, line, s, '\n') orelse line.len;
                if (li >= first) {
                    spans[nspans] = .{ .start = s, .end = e };
                    nspans += 1;
                }
                s = if (e < line.len) e + 1 else line.len;
            }
        }

        // ── Row scan of the windowed lines: rows per line, the cursor's
        //    content-row and column. Paste markers count as one glyph of
        //    their pill's width (a folded paste never balloons the block).
        const pills = self.pasteStats();
        var total_line_rows: usize = 0;
        var cur_gr: usize = 0;
        var cur_col: usize = 0;
        for (spans[0..nspans]) |sp| {
            const is_line0 = sp.start == 0;
            const fa = if (is_line0) first_avail else term_w;
            const sc = if (sp.start == line_start)
                scanLine(line[sp.start..sp.end], fa, term_w, self.pos - sp.start, &pills)
            else
                scanLine(line[sp.start..sp.end], fa, term_w, 0, &pills);
            if (sp.start == line_start) {
                cur_gr = total_line_rows + sc.cursor_row;
                cur_col = sc.cursor_col;
            }
            total_line_rows += sc.rows;
        }

        // ── Physical-row window: cap the block height, cursor centered.
        //    Same budget as the line window: edges + content ≤ MAX.
        var row_top: usize = 0;
        var row_bot: usize = total_line_rows;
        if (total_line_rows > row_budget) {
            row_top = cur_gr -| (row_budget / 2);
            row_top = @min(row_top, total_line_rows - row_budget);
            row_bot = row_top + row_budget;
        }
        const edge_top = clip_above > 0 or row_top > 0;
        const edge_bot = clip_below > 0 or row_bot < total_line_rows;

        // Slash-command highlight state (line 0, fresh drafts only).
        var st = StyleState{ .browse = self.browsing, .allow_prompt = row_top == 0 and clip_above == 0 };
        if (!self.browsing and line.len > 0 and line[0] == '/') {
            const l0_len = std.mem.indexOfScalar(u8, line, '\n') orelse line.len;
            const tok_end = std.mem.indexOfScalar(u8, line[0..l0_len], ' ') orelse l0_len;
            st.slash_tok = tok_end;
            st.slash_known = lineinput_cmds.isKnownCommand(line[0..tok_end]) or
                (tok_end > 1 and extraKnown(line[1..tok_end]));
        }

        // ── Paint: top edge row, content rows through the walker, bottom
        //    edge row. Color transitions fire at emit time only, so rows
        //    clipped out of the window never leak SGR codes.
        var p = BlockPainter{ .w = self.w, .top = row_top, .bot = row_bot };
        var prompt_done = false;
        if (edge_top) {
            if (clip_above > 0) {
                try self.w.print("\x1b[2m↟ +{d} 行\x1b[0m", .{clip_above});
            } else {
                try self.w.writeAll("\x1b[2m…\x1b[0m");
            }
            p.row_open = true; // content starts on the NEXT row
        }
        for (spans[0..nspans]) |sp| {
            const is_line0 = sp.start == 0;
            st.is_first = is_line0;
            try self.emitLineP(&p, line[sp.start..sp.end], if (is_line0) first_avail else term_w, term_w, &prompt_done, &st);
        }
        if (edge_bot and p.row_open) {
            try self.w.writeAll("\r\n");
            if (clip_below > 0) {
                try self.w.print("\x1b[2m↡ +{d} 行\x1b[0m", .{clip_below});
            } else {
                try self.w.writeAll("\x1b[2m…\x1b[0m");
            }
        }
        if (st.cur != .none) try self.w.writeAll("\x1b[0m");

        // ── Park the cursor at its cell; record the block shape.
        var rows_total = p.painted + @as(usize, if (edge_top) 1 else 0) + @as(usize, if (edge_bot and p.row_open) 1 else 0);
        if (rows_total == 0) rows_total = 1; // degenerate: keep an anchor row
        self.last_rows = rows_total;
        var tr = cur_gr -| row_top;
        if (edge_top) tr += 1;
        if (tr >= rows_total) tr = rows_total - 1;
        self.park_row = tr;
        var tc = cur_col;
        if (cur_gr == 0 and st.allow_prompt) tc += prompt_w; // row 0 shares with the prompt
        tc = @min(tc, term_w - 1);
        try self.w.writeAll("\r");
        try self.csi1("\x1b[{d}A", rows_total - 1 - tr);
        try self.csi1("\x1b[{d}C", tc);
        try std.Io.File.Writer.flush(self.file_writer);
    }

    /// Paint one logical line soft-wrapped through `p`. `first_avail` is
    /// row 0's budget (line 0 shares its first row with the prompt); every
    /// continuation row gets `avail`. Wide chars never split: one that
    /// doesn't fit starts the next row, and one wider than a fresh row is
    /// forced in so the walk always advances.
    fn emitLineP(
        self: *Editor,
        p: *BlockPainter,
        seg: []const u8,
        first_avail: usize,
        avail: usize,
        prompt_done: *bool,
        st: *StyleState,
    ) !void {
        var budget = first_avail;
        var col: usize = 0;
        var i: usize = 0;
        var started = false;
        // 流式路径（region 未挂）的提示符不带颜色：去掉嵌着的 SGR（标红的
        // 百分比只属于挂载区），否则红色后的恢复序列会把这一行后续的
        // 正文染青。
        var ppb: [192]u8 = undefined;
        const prompt_plain = stripCsi(&ppb, self.prompt);
        const pills = self.pasteStats();
        while (i < seg.len) {
            const is_marker = markerLen(seg, i) == 3;
            const next = if (is_marker) i + 3 else nextChar(seg, i);
            const cw = glyphWidth(seg, i, &pills);
            if (!started or (col > 0 and col + cw > budget)) {
                if (started) {
                    p.gr += 1;
                    col = 0;
                    budget = avail;
                }
                started = true;
                try p.openRow();
                if (!prompt_done.*) {
                    prompt_done.* = true;
                    if (p.row_open and st.allow_prompt and p.gr == 0) try self.w.writeAll(prompt_plain);
                }
            }
            if (p.row_open) {
                if (is_marker) {
                    // A folded paste renders as its pill — never raw NULs.
                    // The pill carries its own dim style; the surrounding
                    // style state re-transitions on the next glyph.
                    const slot = seg[i + 1] - '0';
                    var tb: [48]u8 = undefined;
                    const stat = pills[slot] orelse PasteStat{ .lines = 0, .bytes = 0 };
                    if (st.cur != .none) try self.w.writeAll("\x1b[0m");
                    st.cur = .none;
                    try self.w.writeAll("\x1b[36m");
                    try self.w.writeAll(pillText(stat, &tb));
                    try self.w.writeAll("\x1b[0m");
                } else {
                    const desired: StyleKind = if (st.browse)
                        .mag
                    else if (st.is_first and i < st.slash_tok)
                        (if (st.slash_known) .cyan else .gray)
                    else
                        .none;
                    if (desired != st.cur) {
                        if (st.cur != .none) try self.w.writeAll("\x1b[0m");
                        switch (desired) {
                            .cyan => try self.w.writeAll("\x1b[36m"),
                            .gray => try self.w.writeAll("\x1b[90m"),
                            .mag => try self.w.writeAll("\x1b[1;35m"),
                            .none => {},
                        }
                        st.cur = desired;
                    }
                    try self.w.writeAll(seg[i..next]);
                }
            }
            col += cw;
            i = next;
        }
        if (!started) {
            // Empty line: still one (blank) physical row; the prompt may
            // land here on an empty buffer.
            try p.openRow();
            if (!prompt_done.*) {
                prompt_done.* = true;
                if (p.row_open and st.allow_prompt and p.gr == 0) try self.w.writeAll(prompt_plain);
            }
        }
        p.gr += 1;
    }

    /// Grow the backing buffer to fit `extra` more bytes. No-op without a
    /// grower (fixed-buffer editor, tests) or past INPUT_CAP.
    fn ensureCapacity(self: *Editor, extra: usize) !void {
        if (self.len + extra <= self.buf.len) return;
        const g = self.grow orelse return;
        if (self.buf.len >= INPUT_CAP) return;
        var new_cap = self.buf.len;
        while (new_cap < self.len + extra and new_cap < INPUT_CAP) new_cap *= 2;
        if (new_cap < self.len + extra) new_cap = @min(INPUT_CAP, self.len + extra);
        const old = self.owned_buf orelse return;
        const nb = try g.realloc(old, new_cap);
        self.owned_buf = nb;
        self.buf = nb;
    }

    fn insertBytes(self: *Editor, bytes: []const u8) !void {
        if (self.len + bytes.len > self.buf.len) {
            try self.ensureCapacity(bytes.len);
            if (self.len + bytes.len > self.buf.len) return; // still capped
        }
        std.mem.copyBackwards(u8, self.buf[self.pos + bytes.len .. self.len + bytes.len], self.buf[self.pos..self.len]);
        @memcpy(self.buf[self.pos..][0..bytes.len], bytes);
        self.pos += bytes.len;
        self.len += bytes.len;
    }

    fn insert(self: *Editor, b: u8) !void {
        try self.insertBytes(&[1]u8{b});
    }

    fn backspace(self: *Editor) void {
        if (self.pos == 0) return;
        // A paste pill deletes atomically (marker = 3 bytes, one unit).
        const start = prevGlyph(self.buf[0..self.len], self.pos);
        const cut = self.pos - start;
        std.mem.copyForwards(u8, self.buf[start .. self.len - cut], self.buf[self.pos..self.len]);
        self.len -= cut;
        self.pos = start;
    }

    /// Ctrl-W: delete back one WORD (whitespace-delimited, UTF-8 aware).
    fn deleteWordBack(self: *Editor) void {
        if (self.pos == 0) return;
        var p = self.pos;
        while (p > 0 and self.buf[p - 1] == ' ') p -= 1; // skip trailing spaces
        while (p > 0 and self.buf[p - 1] != ' ') p = prevChar(self.buf[0..self.len], p);
        const cut = self.pos - p;
        std.mem.copyForwards(u8, self.buf[p .. self.len - cut], self.buf[self.pos..self.len]);
        self.len -= cut;
        self.pos = p;
    }

    /// Option+← / Ctrl+← / ESC b: caret back one word.
    fn wordLeft(self: *Editor) void {
        var p = self.pos;
        while (p > 0 and self.buf[p - 1] == ' ') p = prevChar(self.buf[0..self.len], p);
        while (p > 0 and self.buf[p - 1] != ' ') p = prevChar(self.buf[0..self.len], p);
        self.pos = p;
    }

    /// Option+→ / Ctrl+→ / ESC f: caret forward to the NEXT word's start
    /// (skip trailing spaces after the current word; the caret never
    /// parks between words).
    fn wordRight(self: *Editor) void {
        var p = self.pos;
        while (p < self.len and self.buf[p] == ' ') p = nextChar(self.buf[0..self.len], p);
        while (p < self.len and self.buf[p] != ' ') p = nextChar(self.buf[0..self.len], p);
        while (p < self.len and self.buf[p] == ' ') p = nextChar(self.buf[0..self.len], p);
        self.pos = p;
    }

    /// Ctrl-U: delete from cursor to line start.
    fn deleteToStart(self: *Editor) void {
        if (self.pos == 0) return;
        std.mem.copyForwards(u8, self.buf[0 .. self.len - self.pos], self.buf[self.pos..self.len]);
        self.len -= self.pos;
        self.pos = 0;
    }

    /// Ctrl-K: delete from cursor to line end.
    fn deleteToEnd(self: *Editor) void {
        self.len = self.pos;
    }

    fn deleteAt(self: *Editor) void {
        if (self.pos >= self.len) return;
        const end = nextGlyph(self.buf[0..self.len], self.pos);
        const cut = end - self.pos;
        std.mem.copyForwards(u8, self.buf[self.pos .. self.len - cut], self.buf[end..self.len]);
        self.len -= cut;
    }

    fn loadHistory(self: *Editor, item: []const u8) void {
        // History entries can be far larger than the fresh 8 KiB buffer
        // (a 1 MiB paste) — grow first instead of silently truncating the
        // recall (which used to splice a truncated twin back into history).
        self.ensureCapacity(item.len) catch {};
        const n = @min(item.len, self.buf.len);
        @memcpy(self.buf[0..n], item[0..n]);
        self.len = n;
        self.pos = snapBack(self.buf[0..n], n); // never park mid-UTF-8
        // The replaced buffer may have carried paste markers — their slots
        // are unreachable now; free them (expanded history text never has
        // markers, so this only drops the live draft's pills).
        self.releaseSlots();
    }

    /// Stream the bracketed-paste body until the 201~ terminator (matched
    /// byte-by-byte so a lone ESC inside the content survives), normalizing
    /// CRLF. Over-cap bytes are dropped, not fatal. BIG pastes (beyond
    /// PASTE_FOLD_LINES or PASTE_FOLD_BYTES) fold into a one-line pill: the
    /// buffer keeps a 3-byte marker, the content an Editor side slot, and
    /// submit expands it back — the model receives the exact same bytes an
    /// unfolded paste would have produced.
    fn pasteBody(self: *Editor) !void {
        const term = "\x1b[201~";
        const g = self.grow orelse {
            // No grower (fixed-buffer tests): stream raw, fold unavailable.
            var mi0: usize = 0;
            try self.pasteStreamRaw(term, &mi0);
            self.browsing = false;
            return;
        };
        // Stage the whole paste on the heap FIRST — the fold decision needs
        // the full line count and size before touching the editor buffer.
        var staged: []u8 = g.alloc(u8, 4096) catch {
            var mi0: usize = 0;
            try self.pasteStreamRaw(term, &mi0);
            self.browsing = false;
            return;
        };
        var staged_is_slot = false; // freed by the Editor, not this defer
        defer if (!staged_is_slot) g.free(staged);
        var slen: usize = 0;
        var plines: usize = 1;
        var skip_lf = false;
        var mi: usize = 0; // partial terminator match length
        while (mi < term.len) {
            const pc = self.r.takeByte() catch {
                // EOF mid-paste: a partially matched terminator was real
                // content (e.g. a trailing lone ESC), not the marker.
                if (mi > 0) slen = try stageBytes(g, &staged, slen, term[0..mi], &plines, &skip_lf);
                break;
            };
            if (pc == term[mi]) {
                mi += 1;
                continue;
            }
            if (mi > 0) {
                slen = try stageBytes(g, &staged, slen, term[0..mi], &plines, &skip_lf);
                mi = 0;
            }
            if (pc == term[0]) {
                mi = 1;
                continue;
            }
            slen = try stageBytes(g, &staged, slen, &[1]u8{pc}, &plines, &skip_lf);
        }
        const body_len = slen;
        try self.absorbPasted(staged[0..body_len], plines, &staged, &staged_is_slot);
    }

    /// Absorb a fully-staged, normalized paste body: fold decision +
    /// slot placement (or raw insert). Shared by the prompt path
    /// (pasteBody) and the mid-turn pump (editorLiveKey) — the SAME paste
    /// folds the SAME way everywhere. `staged`/`staged_is_slot` are the
    /// caller's staging buffer bookkeeping: on fold-to-slot the ownership
    /// of the exact-sized body moves into the slot (caller skips its
    /// free).
    fn absorbPasted(self: *Editor, body: []u8, plines: usize, staged: *[]u8, staged_is_slot: *bool) !void {
        // 改写钩子先行（2026-12-16）：图片文件路径的粘贴换成 [Image #N] 占位，
        // 不走折叠判定；回调返回 null 才按原文走下面的老路。
        if (on_paste_text) |cb| {
            if (cb(body)) |rep| {
                try self.insertBytes(rep);
                self.browsing = false;
                return;
            }
        }
        const g = self.grow orelse {
            try self.insertBytes(body);
            self.browsing = false;
            return;
        };
        const big = plines > PASTE_FOLD_LINES or body.len > PASTE_FOLD_BYTES;
        if (big and body.len > 0) {
            var slot: ?usize = null;
            for (self.pastes, 0..) |p, i| {
                if (p == null) {
                    slot = i;
                    break;
                }
            }
            if (slot) |s| {
                // Shrink staging to the exact body; it becomes slot data.
                var data: []u8 = undefined;
                if (g.realloc(staged.*, body.len)) |exact| {
                    data = exact;
                    staged_is_slot.* = true;
                    staged.* = exact;
                } else |_| {
                    data = body; // shrink failed: keep the block
                    staged_is_slot.* = true;
                }
                self.pastes[s] = .{ .data = data, .lines = plines };
                var m: [3]u8 = undefined;
                try self.insertBytes(markerBytes(s, &m));
                self.browsing = false;
                return;
            }
            // All slots taken: fall through, paste lands raw.
        }
        try self.insertBytes(body);
        self.browsing = false;
    }

    /// Fallback path (no grower): stream the paste straight into the
    /// buffer, same semantics as before folding existed.
    fn pasteStreamRaw(self: *Editor, term: []const u8, mi: *usize) !void {
        var skip_lf = false;
        while (mi.* < term.len) {
            const pc = self.r.takeByte() catch {
                if (mi.* > 0) try self.pasteSlice(term[0..mi.*], &skip_lf);
                break;
            };
            if (pc == term[mi.*]) {
                mi.* += 1;
                continue;
            }
            if (mi.* > 0) {
                try self.pasteSlice(term[0..mi.*], &skip_lf);
                mi.* = 0;
            }
            if (pc == term[0]) {
                mi.* = 1;
                continue;
            }
            try self.pasteSlice(&[1]u8{pc}, &skip_lf);
        }
    }

    /// Stage normalized bytes (CRLF→LF; control bytes except tab dropped —
    /// the same rules as pasteSlice) into a growing buffer, counting lines.
    /// CRLF may split across calls, so skip_lf lives with the caller.
    fn stageBytes(g: std.mem.Allocator, staged: *[]u8, slen: usize, bytes: []const u8, plines: *usize, skip_lf: *bool) !usize {
        var n = slen;
        for (bytes) |pc| {
            const nb = pasteNormalize(pc, skip_lf) orelse continue;
            if (nb < 0x20 and nb != '\t' and nb != '\n') continue;
            if (n >= staged.len) {
                if (staged.len >= INPUT_CAP) return n; // cap: drop the tail
                const grown = g.realloc(staged.*, @min(staged.len * 2, INPUT_CAP)) catch return n;
                staged.* = grown;
            }
            if (nb == '\n') plines.* += 1;
            staged.*[n] = nb;
            n += 1;
        }
        return n;
    }

    fn pasteSlice(self: *Editor, bytes: []const u8, skip_lf: *bool) !void {
        for (bytes) |pc| {
            const nb = pasteNormalize(pc, skip_lf) orelse continue;
            // Invisible control bytes (ESC, NUL, …) ride along in pasted
            // terminal output and would silently contaminate the message;
            // keep newline and tab only. ('\n' must be listed explicitly —
            // 0x0A < 0x20, and dropping it silently collapsed multi-line
            // pastes onto one line, contradicting the documented behavior.)
            if (nb < 0x20 and nb != '\t' and nb != '\n') continue;
            try self.insertBytes(&[1]u8{nb});
        }
    }
};

/// Consume the rest of a line that overflowed the caller's buffer, so the
/// next read starts at a fresh line instead of mid-content.
fn drainRestOfLine(r: *std.Io.Reader) void {
    var sink: [1024]u8 = undefined;
    while (true) {
        var sw = std.Io.Writer.fixed(&sink);
        _ = std.Io.Reader.streamDelimiter(r, &sw, '\n') catch return; // EOF / read error
        r.toss(1); // consume the delimiter streamDelimiter left buffered
        if (sw.end < sink.len) return; // end of line reached with room to spare
        // Sink filled exactly — the line may continue; check again.
    }
}

/// Read a line with full cursor editing and multi-line support. Returns an
/// allocator-owned slice (caller frees — it may exceed 4 KiB after a paste),
/// or null on EOF / Ctrl-D / double Ctrl-C on an empty line. `history`
/// receives committed non-empty lines and drives up/down navigation.
/// fd 0 is a terminal? (Raw mode itself is owned by the SESSION guard in
/// repl.run — scoping it per-prompt left every mid-turn keystroke to the
/// cooked line discipline, which echoed control keys as ^[[C/^R garbage
/// and line-buffered input the editor never saw until Enter.)
fn stdinIsTty() bool {
    return termio.stdinIsTty();
}

/// The session RawGuard (repl.run), for Ctrl-Z's manual suspend: restore
/// cooked while stopped, re-enter raw on resume. Null in tests/pipe mode.
var session_guard: ?*menu.RawGuard = null;

pub fn setSessionGuard(g: *menu.RawGuard) void {
    session_guard = g;
}

/// The Esc recall is live: shortly after the prompt reappeared AND the
/// submitted message is still fresh (see the consts above).
fn recallWindowOpen() bool {
    const now = util_time.nowMillis();
    return now - prompt_shown_at_ms < RECALL_AT_PROMPT_MS and
        now - last_submit_ms < RECALL_AFTER_SUBMIT_MS;
}

pub fn readLine(
    w: *std.Io.Writer,
    r: *std.Io.Reader,
    file_writer: *std.Io.File.Writer,
    prompt: []const u8,
    history: *std.ArrayList([]u8),
    alloc: std.mem.Allocator,
) !?[]u8 {
    if (!stdinIsTty() and !force_editor) {
        // Non-TTY: behave exactly like the old reader, except an overlong
        // line is truncated instead of being mistaken for EOF — the old
        // path returned null (Goodbye!) and left the tail of the long line
        // polluting the next read.
        var buf: [4096]u8 = undefined;
        var bw = std.Io.Writer.fixed(&buf);
        const n = std.Io.Reader.streamDelimiter(r, &bw, '\n') catch |err| switch (err) {
            error.WriteFailed => {
                drainRestOfLine(r);
                return try alloc.dupe(u8, buf[0..]);
            },
            else => return null,
        };
        r.toss(1);
        return try alloc.dupe(u8, buf[0..n]);
    }

    // Keyboard protocols (bracketed paste + kitty disambiguate +
    // modifyOtherKeys) are SESSION-scoped now — pushed once in repl.run,
    // alive across turns. readLine used to push/pop per call, which
    // dropped them for every mid-turn keystroke: Shift+Enter degraded to
    // Enter (= queue), and pastes lost their 200~ wrapper (= no folding
    // during a turn). readLine just consumes what the session provides.

    // P1: the persistent session editor — the first call lazily creates
    // it; every later readLine AND the generation-period key pump
    // (editorLiveKey) reuse the SAME buffer. A draft typed mid-generation
    // simply IS the draft the next prompt opens with — no handoff, no
    // typeahead merge. IO handles re-bind per call (identical in
    // production; keeps tests independent).
    if (live_ed == null) {
        const initial = try alloc.alloc(u8, 8192);
        live_ed_buf = initial;
        const created = try alloc.create(Editor);
        created.* = .{
            .w = w,
            .file_writer = file_writer,
            .r = r,
            .prompt = prompt,
            .buf = initial,
            .grow = alloc,
            .owned_buf = initial,
        };
        live_ed = created;
    }
    const ed = live_ed.?;
    ed.w = w;
    ed.file_writer = file_writer;
    ed.r = r;
    ed.prompt = prompt;
    ed.grow = alloc;
    ed.history = history;
    // Prompt reappeared: the Esc-recall decision window re-arms here
    // (bounded overall by RECALL_AFTER_SUBMIT_MS from the submit itself).
    prompt_shown_at_ms = util_time.nowMillis();
    // Stale mid-turn paste state (the turn ended before 201~ arrived):
    // absorb what was staged — the pasted bytes are user content and
    // belong in the editor, not on the floor — then clear the flag so
    // the next prompt starts clean.
    if (paste_active) {
        paste_active = false;
        ed.liveAbsorb() catch ed.liveStageDiscard();
    }

    var ctrl_c_at: i64 = 0; // last Ctrl-C press — two rapid presses (≤1s) exit gracefully
    // Completion popup lives ONLY at the prompt: the mid-turn key pump
    // (editorLiveKey) renders with this false, so ↑↓ keep their queue/
    // history meaning while a turn runs. Every exit path resets it.
    popup_enabled = true;
    defer popup_enabled = false;
    // Ctrl+R reverse search state.
    var search_on = false;
    var search_q: [128]u8 = undefined;
    var search_ql: usize = 0;
    var search_from: usize = 0; // history cursor (counts down from newest)
    var search_failed = false;

    // Open pre-filled: the recalled (Esc-INTERRUPTED) message first, then
    // any bytes typed ahead during generation. A normally completed turn
    // arms recall_text for the short-window Esc recall but does NOT
    // prefill — every prompt used to open with the previous message.
    if (prefill_pending) {
        prefill_pending = false;
        if (prefill_text) |t| {
            ed.insertBytes(t) catch {};
        } else if (recall_text) |t| {
            ed.insertBytes(t) catch {};
        }
    } else if (recall_prefill) {
        recall_prefill = false;
        if (recall_text) |t| {
            ed.insertBytes(t) catch {};
        }
    }
    // TUI v2 常驻输入区：进入提示符即 arm（pinned 提示行 + hint 行），
    // 全部出口统一解除——终端永不残留 DECSTBM 滚动区。回合机制照旧
    // （readLine 返回后 regionBegin 首挂载，与原生命周期兼容）。
    {
        ttyLock();
        if (!pending_shown) regionApply(w) else writeEditorBlock(w);
        ttyUnlock();
        flushReal(w);
    }
    defer regionEnd(w);
    while (true) {
        // Kitty ctrl+letter arrives as CSI u and is mapped back to its C0
        // byte by the CSI handler — dispatch it through this same switch.
        const c = if (ed.injected) |b| blk: {
            ed.injected = null;
            break :blk b;
        } else ed.r.takeByte() catch return null;
        // Any other key breaks a pending double-Ctrl-C sequence. prev_cc
        // keeps the window alive across one CSI key event: the introducer
        // byte resets it here, and the .ctrl path (the SAME key press,
        // kitty-encoded) restores it before the C0 byte re-dispatches.
        const prev_cc = ctrl_c_at;
        if (c != 0x03) ctrl_c_at = 0;

        if (c == 0x0F) {
            // Ctrl+O: same verbosity toggle at the prompt level.
            // regionPrintLine takes tty_mu itself — an outer lock here
            // self-deadlocks (Io.Mutex is NOT reentrant; found live).
            if (on_verbose_toggle) |cb| {
                regionPrintLine(w, cb());
            }
            if (on_verbose_expand) |ex| ex();
            renderPendingLine(w);
            continue;
        }

        if (c == 0x14) {
            // Ctrl+T: output-style toggle at the prompt level.
            if (on_style_toggle) |cb| {
                regionPrintLine(w, cb());
            }
            renderPendingLine(w);
            continue;
        }
        if (c == 0x16) {
            // Ctrl+V：粘剪贴板里的图（提示符下）。
            if (on_paste_image) |cb| {
                if (cb()) |tok| try ed.insertBytes(tok);
            }
            renderPendingLine(w);
            continue;
        }

        // ── Ctrl+R reverse search mode ──
        if (search_on) {
            switch (c) {
                0x12 => { // Ctrl+R again: next older match
                    if (search_from > 0) search_from -= 1;
                },
                0x7f, 0x08 => { // shrink query, rematch from the top
                    if (search_ql > 0) search_ql -= 1;
                    search_from = history.items.len;
                },
                0x1b => { // Esc: leave search, keep the current match.
                    // Do NOT fall into the normal Esc branch — its seq2
                    // read BLOCKS for the next key (screen frozen on the
                    // search line) and an immediately following Enter
                    // would hit the Option+Enter newline path instead of
                    // submitting.
                    //
                    // kitty terminals send Esc as CSI 27u (and a repeated
                    // Ctrl+R as CSI 114;5u) — both arrive as one burst
                    // behind this ESC. Swallow the body and route it:
                    // repeated Ctrl+R pages older matches IN search; other
                    // sequences leave search; a lone legacy Esc (nothing
                    // following) leaves search as before. Without the
                    // swallow, "[27u" leaks into the buffer as text.
                    var csi: [16]u8 = undefined;
                    if (tryTakeCsi(ed.r, &csi)) |tk| {
                        if (tk.alt_enter) {
                            // ESC+CR = Option+Enter: leave search, newline.
                            search_on = false;
                            ed.insertBytes("\n") catch {};
                            try ed.render();
                            continue;
                        }
                        if (classifyCsi(tk.seq) == .ctrl) {
                            const b = ctrlLetterByte(tk.seq) orelse 0;
                            if (b == 0x12 and search_from > 0) {
                                search_from -= 1; // older match, STAY in search
                                // prong ends → the re-search/print block below runs
                            } else {
                                // Other ctrl keys: leave search, re-dispatch.
                                search_on = false;
                                ctrl_c_at = prev_cc; // same key press, keep the window
                                ed.injected = b;
                                continue;
                            }
                        }
                        if (classifyCsi(tk.seq) == .esc) {
                            // plain Esc (CSI 27u): leave search
                            search_on = false;
                            try ed.render();
                            continue;
                        }
                        // Arrows etc. during search: leave search (the
                        // sequence is already consumed).
                        search_on = false;
                        try ed.render();
                        continue;
                    }
                    search_on = false;
                    try ed.render();
                    continue;
                },
                '\r' => { // Enter: accept — fall through to normal submit
                    search_on = false;
                },
                else => {
                    if (c >= 0x20 and search_ql < search_q.len) {
                        search_q[search_ql] = c;
                        search_ql += 1;
                        search_from = history.items.len;
                    } else {
                        search_on = false; // other control keys leave search
                    }
                },
            }
            if (search_on) {
                // (Re)find the newest match at/below search_from.
                search_failed = true;
                var i = @min(search_from, history.items.len);
                while (i > 0) {
                    i -= 1;
                    if (ciContains(history.items[i], search_q[0..search_ql])) {
                        ed.loadHistory(history.items[i]);
                        ed.browsing = true;
                        search_from = i;
                        search_failed = false;
                        break;
                    }
                }
                // Leave the painted block before drawing the search line —
                // it is a separate single row, and printing over a parked
                // block would strand the block state at a stale anchor.
                try ed.clearBlock();
                try ed.w.print("\r\x1b[2K(reverse-i-search)`{s}': ", .{search_q[0..search_ql]});
                if (search_failed and search_ql > 0) {
                    // (Empty query always matches the newest entry; red
                    // noise for it helped nobody.)
                    try ed.w.writeAll("\x1b[31m(failing)\x1b[0m");
                } else {
                    const span = lineOf(ed.buf[0..ed.len], @min(ed.pos, ed.len));
                    // Clip the match: a long hit must not autowrap the
                    // search row (same explosion class as overwidth input).
                    const budget = @max(@as(usize, 8), @as(usize, @max(effWidth(), 8)) -| (19 + search_ql));
                    try writeClipped(ed.w, ed.buf[span.start..span.end], budget, &ed.pasteStats());
                }
                try std.Io.File.Writer.flush(file_writer);
                continue;
            }
            // Search exited with a pending key ('\r'/Esc/other ctrl):
            // fall into the normal dispatch below.
        }
        if (c == 0x1b) {
            // A LONE Esc (nothing follows within a few ms) is the Esc key:
            // at an empty prompt inside the recall window it pulls the last
            // message back into the editor. The old takeByte-catch form
            // only fired on EOF — a blocking reader waits instead of
            // returning EOS, so the prompt-level recall was DEAD CODE (and
            // the byte after Esc got swallowed). Poll, menu.readKey-style.
            if (ed.r.bufferedLen() == 0 and termio.pollInput(25) <= 0) {
                // Popup open: a lone Esc closes it (and mutes re-trigger
                // for this draft) BEFORE the recall machinery gets a
                // shot — CC's overlay priority (autocomplete before
                // interrupt/recall).
                if (popup_open) {
                    popupMute(ed);
                    try ed.render();
                    continue;
                }
                // Empty draft OR a still-unedited prefill ("继续" after a
                // recoverable error): the recall REPLACES the suggestion —
                // Esc means "give me back what I sent", not "keep the
                // recovery path's placeholder".
                const draft_is_prefill = prefill_text != null and
                    std.mem.eql(u8, ed.buf[0..ed.len], prefill_text.?);
                if ((ed.len == 0 or draft_is_prefill) and recall_text != null and
                    recallWindowOpen())
                {
                    if (draft_is_prefill) {
                        ed.len = 0; // REPLACE the suggestion, not append to it
                        ed.pos = 0;
                        ed.nav = null;
                        ed.browsing = false;
                    }
                    // Rewind-on-recall（2026-12-20）：回合死于 API 错误时
                    // repl 置了 rewind_pending 并注释宣传「Esc 撤回」——但
                    // 这里只召回文本、那条未获回答的消息留在历史里，重发 =
                    // 同一问题两份。与 ↑ 历史路径同一条纪律：召回最新一条的
                    // 同时把它从对话里摘掉。
                    if (rewind_pending) {
                        takebackLastMessage();
                    }
                    ed.insertBytes(recall_text.?) catch {};
                    recall_text = null;
                    try ed.render();
                    continue;
                }
                try ed.render(); // lone ESC outside the recall case: ignore
                continue;
            }
            const seq2 = ed.r.takeByte() catch {
                try ed.render();
                continue;
            };
            if (seq2 == '\r' or seq2 == '\n') {
                // Option/Alt+Enter: newline, not submit.
                try ed.insertBytes("\n");
                ed.browsing = false;
                try ed.render();
                continue;
            }
            if (seq2 == 'b' or seq2 == 'B') {
                // Option+b (emacs/readline word-back): caret one word left.
                ed.wordLeft();
                try ed.render();
                continue;
            }
            if (seq2 == 'f' or seq2 == 'F') {
                // Option+f: caret one word right.
                ed.wordRight();
                try ed.render();
                continue;
            }
            if (seq2 != '[') continue; // other alt-keys: ignore
            // Collect the CSI body: params until a final byte (letter/~).
            var seq: [16]u8 = undefined;
            var sl: usize = 0;
            var final_seen = false;
            while (sl < seq.len) {
                const b = ed.r.takeByte() catch break;
                seq[sl] = b;
                sl += 1;
                if ((b >= 0x40 and b <= 0x7E) and b != ';') {
                    final_seen = true;
                    break;
                }
            }
            if (!final_seen) {
                try ed.render();
                continue; // truncated/garbage CSI: swallow
            }
            switch (classifyCsi(seq[0..sl])) {
                .right => {
                    if (ed.pos < ed.len) ed.pos = nextChar(ed.buf[0..ed.len], ed.pos);
                },
                .left => {
                    if (ed.pos > 0) ed.pos = prevChar(ed.buf[0..ed.len], ed.pos);
                },
                .word_left => ed.wordLeft(),
                .word_right => ed.wordRight(),
                .up => {
                    // Popup first (CC arbitration: >1 visible items and
                    // the arrows belong to the list, wrap-around; history
                    // keeps them otherwise).
                    if (popup_open and popupVisibleRows() > 1) {
                        popup_sel = (popup_sel + popup_n - 1) % popup_n;
                        try ed.render();
                        continue;
                    }
                    // Multi-display-row draft (soft wrap included): move
                    // between rows first; from the top row, Up walks
                    // history as before. The old '\n'-only check made ↑ on
                    // a wrapped single line jump to HISTORY.
                    if (displayRowMove(ed, -1)) {
                        try ed.render();
                        continue;
                    }
                    if (history.items.len == 0) continue;
                    if (ed.nav == null) {
                        // A stale draft from an earlier navigation round
                        // (↓ back to bottom, Ctrl-C) must be released before
                        // re-duping — overwriting the pointer leaked it.
                        if (ed.draft_owned) |d| {
                            alloc.free(d);
                            ed.draft_owned = null;
                        }
                        ed.draft_owned = alloc.dupe(u8, ed.buf[0..ed.len]) catch null;
                        ed.nav = history.items.len;
                    }
                    if (ed.nav.? > 0) {
                        ed.nav.? -= 1;
                        // Rewind-on-recall: the newest entry while the turn
                        // died without a reply comes back together with its
                        // removal from the conversation.
                        if (rewind_pending and ed.nav.? == history.items.len - 1) {
                            takebackLastMessage();
                        }
                        ed.loadHistory(history.items[ed.nav.?]);
                        ed.browsing = true;
                    }
                },
                .down => {
                    // Popup navigation first (wrap-around), same arbitration as Up.
                    if (popup_open and popupVisibleRows() > 1) {
                        popup_sel = (popup_sel + 1) % popup_n;
                        try ed.render();
                        continue;
                    }
                    if (displayRowMove(ed, 1)) {
                        try ed.render();
                        continue;
                    }
                    if (ed.nav == null) continue;
                    if (ed.nav.? + 1 < history.items.len) {
                        ed.nav.? += 1;
                        ed.loadHistory(history.items[ed.nav.?]);
                    } else {
                        ed.nav = null;
                        if (ed.draft_owned) |d| ed.loadHistory(d);
                        ed.browsing = false;
                    }
                },
                .home => ed.pos = 0,
                .end => ed.pos = ed.len,
                .delete => ed.deleteAt(),
                .newline => {
                    // Shift/Ctrl+Enter via kitty / modifyOtherKeys protocols.
                    try ed.insertBytes("\n");
                    ed.browsing = false;
                },
                .esc => {
                    // CSI 27u = the Esc key on kitty keyboards. Popup
                    // closing outranks the recall rules here too.
                    if (popup_open) {
                        popupMute(ed);
                    }
                    // Same recall rules as a lone ESC byte (see the poll
                    // branch: empty draft or unedited prefill).
                    const draft_is_prefill = prefill_text != null and
                        std.mem.eql(u8, ed.buf[0..ed.len], prefill_text.?);
                    if ((ed.len == 0 or draft_is_prefill) and recall_text != null and
                        recallWindowOpen())
                    {
                        if (draft_is_prefill) {
                            ed.len = 0; // REPLACE the suggestion, not append
                            ed.pos = 0;
                            ed.nav = null;
                            ed.browsing = false;
                        }
                        ed.insertBytes(recall_text.?) catch {};
                        recall_text = null;
                    }
                },
                .ctrl => {
                    // kitty disambiguate: ctrl+letter → CSI <code>;5u.
                    // Reverse to the C0 byte and re-dispatch — the main
                    // switch keeps the single source of truth for every
                    // ctrl binding (double Ctrl-C exit, Ctrl-R search, …).
                    // Restore the double-Ctrl-C window the introducer byte
                    // reset above: this IS the Ctrl-C key press, not
                    // another key between two presses.
                    ctrl_c_at = prev_cc;
                    ed.injected = ctrlLetterByte(seq[0..sl]);
                    continue;
                },
                .paste_start => try ed.pasteBody(),
                .ignore => {},
            }
            try ed.render();
            continue;
        }
        switch (c) {
            '\r' => {
                // Popup selection is confirmation (CC's execute-on-return):
                // adopt the highlighted command into the draft, then let
                // the normal submit path run it.
                if (popup_open and popup_n > 0) popupAdopt(ed);
                if (ed.len > 0 and ed.buf[ed.len - 1] == '\\') {
                    // Trailing `\` + Enter = line continuation (Claude-Code
                    // fallback for terminals without Shift+Enter): drop the
                    // backslash, insert a newline, keep editing.
                    ed.len -= 1;
                    ed.pos = @min(ed.pos, ed.len);
                    try ed.insertBytes("\n");
                    ed.browsing = false;
                } else {
                    // Armed: clearBlock only resets the RELATIVE ledger —
                    // the absolute block rows stay visible (the user keeps
                    // seeing what they sent) until the next regionApply;
                    // its stale-band clear reaps them when the empty draft
                    // re-splits. The echo below prints ABOVE the region.
                    try ed.clearBlock();
                    // P1: takeLine expands folded pastes, hands the line
                    // out as its own allocation, and leaves the persistent
                    // editor as a fresh empty draft. On OOM the editor
                    // KEEPS its content — show it again and let the user
                    // retry (the session survives).
                    const line = ed.takeLine(alloc) catch {
                        renderPendingLine(w);
                        continue;
                    };
                    // Re-render the committed line in the history color so
                    // sent messages stay distinguishable in the transcript.
                    // Region 安全回显：常驻 armed 下经 regionPrintLine 打进
                    // 转录（defer 的 regionEnd 随后解除）。
                    regionEchoCommitted(w, line);
                    try std.Io.File.Writer.flush(file_writer);
                    last_submit_ms = util_time.nowMillis();
                    recall_text = null; // submitted: recall window re-arms only via Esc interrupt
                    rewind_pending = false; // a fresh submit settles the old one
                    if (line.len > 0 and (history.items.len == 0 or !std.mem.eql(u8, history.items[history.items.len - 1], line))) {
                        const duped = alloc.dupe(u8, line) catch null;
                        if (duped) |o| {
                            history.append(alloc, o) catch alloc.free(o);
                        }
                    }
                    return line; // caller frees; the editor already reset
                }
            },
            '\n' => {
                // Ctrl+J (and terminals where Enter sends LF): literal
                // newline — raw-mode CR is the submit key.
                try ed.insertBytes("\n");
                ed.browsing = false;
            },
            0x7f, 0x08 => {
                ed.backspace();
                ed.browsing = false;
            },
            0x03 => {
                // Ctrl-C: with the popup open, the first press only closes
                // it (CC's overlay priority — Esc's sibling); it neither
                // clears the line nor counts toward the double-press exit.
                if (popup_open) {
                    popupMute(ed);
                    renderPendingLine(w);
                    continue;
                }
                // Ctrl-C: a single press just clears the line (terminal users
                // often hit Ctrl-C reflexively, e.g. copy attempts). Two
                // RAPID presses (≤1s — the old 3s window let a much later,
                // unrelated press exit the session) return null = EOF, which
                // the REPL treats to the full session-end cleanup — same as
                // /quit.
                const now = util_time.nowMillis();
                // The status text prints at the BLOCK top, not at the parked
                // cursor cell (mid-block splices into painted content).
                try ed.clearBlock();
                if (ctrl_c_at != 0 and now - ctrl_c_at <= 1000) {
                    try ed.w.writeAll("^C\n");
                    try std.Io.File.Writer.flush(file_writer);
                    return null;
                }
                ctrl_c_at = now;
                ed.len = 0;
                ed.pos = 0;
                ed.nav = null;
                ed.browsing = false;
                try ed.w.writeAll("^C  (1 秒内再按一次 Ctrl-C 退出)\n");
                // Status text moved the cursor out of the block — drop the
                // block state so the next render starts on this fresh row.
                ed.last_rows = 0;
                ed.park_row = 0;
            },
            0x1a => {
                // Ctrl-Z: ISIG is off in raw mode, so suspend manually —
                // restore the terminal, stop with the default disposition,
                // then re-enter raw mode once the shell resumes us.
                // Windows has no job control: the key is a no-op there.
                // 2026-12-10：挂起期间终端归 shell，键盘协议（kitty /
                // modifyOtherKeys / 括号粘贴）必须一并弹掉——此前只恢复
                // 模式，协议留在终端里，挂起期间 shell 里每个 Ctrl 键都是
                // CSI-u 编码（zsh 显示成 `9;5u`）。弹完沉降一小段丢掉在途
                // 按键；resume 后重新推回。
                if (builtin.os.tag == .windows) {
                    continue;
                } else if (session_guard) |g| {
                    if (g.active) {
                        std.Io.File.Writer.flush(ed.file_writer) catch {};
                        termio.writeProtocol(false);
                        termio.settleInput(60);
                        g.restore();
                        termio.discardPendingInput();
                        const dfl_tstp: std.posix.Sigaction = .{
                            .handler = .{ .handler = @ptrFromInt(0) },
                            .mask = std.posix.sigemptyset(),
                            .flags = 0,
                        };
                        std.posix.sigaction(.TSTP, &dfl_tstp, null);
                        std.posix.raise(.TSTP) catch {};
                        g.enterNoSig();
                        termio.writeProtocol(true);
                        termio.discardPendingInput();
                    }
                }
            },
            0x04 => { // Ctrl-D: EOF on empty line, delete-forward otherwise
                if (ed.len == 0) {
                    try ed.w.writeAll("\n");
                    return null;
                }
                ed.deleteAt();
            },
            0x01 => ed.pos = 0, // Ctrl-A: line start
            0x05 => ed.pos = ed.len, // Ctrl-E: line end
            '\t' => {
                // Tab: popup accept (CC's autocomplete:accept — fill
                // "/name" / "/name " WITHOUT sending); re-open a muted
                // popup when the draft is still a bare slash token;
                // otherwise the literal tab stays (pasted code/markdown
                // tables need it).
                if (popup_open and popup_n > 0) {
                    popupAdopt(ed);
                    try ed.render();
                } else if (draftSlashToken(ed)) {
                    popup_muted_len = 0; // Tab is an explicit summon
                    popupSyncFromDraft();
                    try ed.render();
                } else {
                    try ed.insert('\t');
                }
            },
            0x02 => { // Ctrl-B: back one display unit (pill = one unit)
                if (ed.pos > 0) ed.pos = prevGlyph(ed.buf[0..ed.len], ed.pos);
            },
            0x06 => { // Ctrl-F: forward one display unit (pill = one unit)
                if (ed.pos < ed.len) ed.pos = nextGlyph(ed.buf[0..ed.len], ed.pos);
            },
            0x17 => ed.deleteWordBack(), // Ctrl-W
            0x15 => ed.deleteToStart(), // Ctrl-U
            0x0b => ed.deleteToEnd(), // Ctrl-K
            0x12 => { // Ctrl+R: reverse history search (needs something to search)
                if (history.items.len > 0) {
                    popup_open = false; // the search row replaces the popup
                    search_on = true;
                    search_ql = 0;
                    search_from = history.items.len;
                    search_failed = false;
                }
            },
            else => {
                if (c >= 0x20) {
                    try ed.insert(c);
                    ed.browsing = false;
                    // UTF-8 coalescing: one key press arrives as one read
                    // burst, so a CJK char's continuation bytes are already
                    // buffered — insert them before the repaint instead of
                    // rendering a torn partial char 2-3 times per keystroke.
                    // A non-continuation byte re-dispatches via `injected`.
                    if (c >= 0xC0) {
                        while (ed.r.bufferedLen() > 0) {
                            const cb = ed.r.takeByte() catch break;
                            if ((cb & 0xC0) != 0x80) {
                                ed.injected = cb;
                                break;
                            }
                            try ed.insert(cb);
                        }
                    }
                }
            },
        }
        try ed.render();
    }
}

test "editor: insert, move left, insert, backspace, submit (forced path)" {
    const alloc = std.testing.allocator;
    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| alloc.free(h);
        history.deinit(alloc);
    }

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // Drive the pure buffer ops (the parts that don't need a terminal).
    var buf: [64]u8 = undefined;
    var ed = Editor{ .w = &aw.writer, .file_writer = undefined, .r = undefined, .prompt = ">", .buf = &buf };
    try ed.insert('a');
    try ed.insert('b');
    try ed.insert('c');
    try std.testing.expectEqualStrings("abc", ed.buf[0..ed.len]);
    ed.pos = prevChar(ed.buf[0..ed.len], ed.pos); // left -> after 'ab'
    try ed.insert('X'); // abXc
    try std.testing.expectEqualStrings("abXc", ed.buf[0..ed.len]);
    ed.backspace(); // abc
    try std.testing.expectEqualStrings("abc", ed.buf[0..ed.len]);
    ed.pos = nextChar(ed.buf[0..ed.len], ed.pos);
    try std.testing.expectEqual(@as(usize, 3), ed.pos);
    // UTF-8: append 中文 (3 bytes each) then walk back one char.
    for ("中") |b| try ed.insert(b);
    try std.testing.expectEqualStrings("abc中", ed.buf[0..ed.len]);
    ed.pos = prevChar(ed.buf[0..ed.len], ed.pos);
    try std.testing.expectEqual(@as(usize, 3), ed.pos); // before the CJK char
}

test "charWidth basics" {
    try std.testing.expectEqual(@as(usize, 1), charWidth('a'));
    try std.testing.expectEqual(@as(usize, 2), charWidth(0xE4)); // CJK lead
    try std.testing.expectEqual(@as(usize, 0), charWidth(0xB8)); // continuation
}

test "snapBack is safe at buffer end and lands on char starts" {
    const buf = "ab\xe4\xb8\xad"; // 'a','b','中'
    try std.testing.expectEqual(@as(usize, 5), snapBack(buf, buf.len)); // end is a boundary
    try std.testing.expectEqual(@as(usize, 2), snapBack(buf, 4)); // mid-中 -> start
    try std.testing.expectEqual(@as(usize, 2), snapBack(buf, 3));
    try std.testing.expectEqual(@as(usize, 0), snapBack(buf, 0));
    // Regression: pos == buf.len must not read buf[pos].
    try std.testing.expectEqual(@as(usize, 5), snapBack(buf, 99)); // clamped
}

test "loadHistory truncates on a char boundary (fixed buffer)" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var buf: [4]u8 = undefined; // smaller than the entry below
    var ed = Editor{ .w = &aw.writer, .file_writer = undefined, .r = undefined, .prompt = ">", .buf = &buf };
    ed.loadHistory("中中"); // 6 bytes into 4 — truncated at 4 (lead of 2nd 中)
    try std.testing.expectEqual(@as(usize, 4), ed.len);
    // Park at end: byte 3 is a lead byte, pos stays (nothing better exists).
    try std.testing.expectEqual(@as(usize, 4), ed.pos);
}

test "classifyCsi maps keys and keyboard protocols" {
    try std.testing.expect(classifyCsi("A") == .up);
    try std.testing.expect(classifyCsi("B") == .down);
    try std.testing.expect(classifyCsi("C") == .right);
    try std.testing.expect(classifyCsi("D") == .left);
    try std.testing.expect(classifyCsi("H") == .home);
    try std.testing.expect(classifyCsi("1~") == .home);
    try std.testing.expect(classifyCsi("4~") == .end);
    try std.testing.expect(classifyCsi("3~") == .delete);
    try std.testing.expect(classifyCsi("200~") == .paste_start);
    // Shift+Enter (13;2u) and Ctrl+Enter (13;5u) insert newlines.
    try std.testing.expect(classifyCsi("13;2u") == .newline);
    try std.testing.expect(classifyCsi("13;5u") == .newline);
    // Unknown sequences (mouse, focus, …) must not leak as text.
    try std.testing.expect(classifyCsi("0;10;5M") == .ignore);
    try std.testing.expect(classifyCsi("I") == .ignore);
}

test "lineOf and moveVertically navigate multi-line buffers" {
    const buf = "ab\ncdef\nghi";
    // Cursor at end of "cdef" (pos 7): line span is 3..7.
    try std.testing.expectEqual(LineSpan{ .start = 3, .end = 7 }, lineOf(buf, 7));
    // Up keeps the column, clamped to the shorter line above.
    try std.testing.expectEqual(@as(usize, 2), moveVertically(buf, 7, -1).?); // col 4 -> clamp 2
    // Down from "ab" col 2 -> same column on "cdef" (pos 5, after "cd").
    try std.testing.expectEqual(@as(usize, 5), moveVertically(buf, 2, 1).?);
    // First line up / last line down: null (history fallback).
    try std.testing.expect(moveVertically(buf, 1, -1) == null);
    try std.testing.expect(moveVertically(buf, buf.len, 1) == null);
}

test "pasteNormalize converts CRLF and lone CR to LF" {
    var skip = false;
    try std.testing.expectEqual(@as(?u8, '\n'), pasteNormalize('\r', &skip));
    try std.testing.expectEqual(@as(?u8, null), pasteNormalize('\n', &skip)); // CR swallowed
    try std.testing.expectEqual(@as(?u8, 'x'), pasteNormalize('x', &skip));
    try std.testing.expectEqual(@as(?u8, '\n'), pasteNormalize('\n', &skip)); // bare LF kept
}

test "scanLine wraps by display width and locates the cursor cell" {
    // 20 CJK chars (width 2 each), budget 10 cols: 5 chars per row → 4 rows.
    const seg = "一二三四五六七八九十甲乙丙丁戊己庚辛壬癸";
    var none: [PASTE_SLOTS]?PasteStat = @splat(null);
    const sc = scanLine(seg, 10, 10, 12 * 3, &none); // cursor before the 13th char
    try std.testing.expectEqual(@as(usize, 4), sc.rows);
    try std.testing.expectEqual(@as(usize, 2), sc.cursor_row);
    try std.testing.expectEqual(@as(usize, 4), sc.cursor_col); // 2 chars into the row
    // Cursor at EOL: last row, col 10 (exact fill; render clamps for parking).
    const sc2 = scanLine(seg, 10, 10, seg.len, &none);
    try std.testing.expectEqual(@as(usize, 3), sc2.cursor_row);
    try std.testing.expectEqual(@as(usize, 10), sc2.cursor_col);
    // Degenerate narrow budget: the first wide char is forced into row 0.
    const sc3 = scanLine(seg[0..6], 1, 10, 0, &none);
    try std.testing.expectEqual(@as(usize, 2), sc3.rows);
    try std.testing.expectEqual(@as(usize, 0), sc3.cursor_row);
    try std.testing.expectEqual(@as(usize, 0), sc3.cursor_col);
}

test "classifyCsi maps kitty Esc (27u)" {
    try std.testing.expect(classifyCsi("27u") == .esc);
    try std.testing.expect(classifyCsi("27;1u") == .esc);
    try std.testing.expect(classifyCsi("13;2u") == .newline);
}

test "ctrlLetterByte reverses kitty ctrl+letter CSI u encodings" {
    // The keys ziv binds (spec legacy table: codepoint - 96 = C0 byte).
    try std.testing.expectEqual(@as(?u8, 0x03), ctrlLetterByte("99;5u")); // Ctrl-C
    try std.testing.expectEqual(@as(?u8, 0x12), ctrlLetterByte("114;5u")); // Ctrl-R
    try std.testing.expectEqual(@as(?u8, 0x04), ctrlLetterByte("100;5u")); // Ctrl-D
    try std.testing.expectEqual(@as(?u8, 0x1a), ctrlLetterByte("122;5u")); // Ctrl-Z
    try std.testing.expectEqual(@as(?u8, 0x0a), ctrlLetterByte("106;5u")); // Ctrl-J
    try std.testing.expectEqual(@as(?u8, 0x01), ctrlLetterByte("97;6u")); // ctrl+shift kept C0, like legacy
    // Non-letters / other modifiers stay unmapped.
    try std.testing.expect(ctrlLetterByte("13;2u") == null);
    try std.testing.expect(ctrlLetterByte("27u") == null);
    try std.testing.expect(ctrlLetterByte("99;7u") == null); // ctrl+alt — legacy was ESC+C0, ignore
    try std.testing.expect(ctrlLetterByte("51;5u") == null); // '3' has no C0 mapping here
    // classifyCsi routes them to the .ctrl action.
    try std.testing.expect(classifyCsi("99;5u") == .ctrl);
    try std.testing.expect(classifyCsi("114;5u") == .ctrl);
    try std.testing.expect(classifyCsi("200~") == .paste_start); // unaffected
}

/// Editor whose render() flushes to /dev/null (render always flushes).
fn testEditor(aw: *std.Io.Writer.Allocating, fw: *std.Io.File.Writer, buf: []u8) Editor {
    return .{ .w = &aw.writer, .file_writer = fw, .r = undefined, .prompt = "> ", .buf = buf };
}

test "render paints a bounded block and clears it whole on repaint" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const nf = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer nf.close(io_state.io());
    var fw_buf: [256]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.{ .handle = nf.handle, .flags = .{ .nonblocking = false } }, io_state.io(), &fw_buf);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    const old_w = force_width;
    defer force_width = old_w;
    force_width = 20;

    // 30 CJK chars = 60 cols: 9 on row 0 (18-col budget after "> "),
    // 10 per continuation row → 9+10+10+1.
    var buf: [256]u8 = undefined;
    var ed = testEditor(&aw, &fw, &buf);
    try ed.insertBytes("一二三四五六七八九十甲乙丙丁戊己庚辛壬癸一二三四五六七八九十");
    try ed.render();
    try std.testing.expectEqual(@as(usize, 4), ed.last_rows);
    try std.testing.expectEqual(@as(usize, 3), ed.park_row); // cursor at EOL

    // Repaint must clear EVERY row of the previous block — the old
    // single-row clear smeared one full copy per keystroke (the screen
    // explosion on overwidth input).
    const before = aw.written().len;
    try ed.render();
    const second = aw.written()[before..];
    var clears: usize = 0;
    var idx: usize = 0;
    while (std.mem.indexOfPos(u8, second, idx, "\x1b[2K")) |p| {
        clears += 1;
        idx = p + 1;
    }
    try std.testing.expectEqual(@as(usize, 4), clears);
}

test "flow-mode render strips the prompt's SGR and still measures its true width (2026-12-17)" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const nf = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer nf.close(io_state.io());
    var fw_buf: [256]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.{ .handle = nf.handle, .flags = .{ .nonblocking = false } }, io_state.io(), &fw_buf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const old_w = force_width;
    defer force_width = old_w;
    force_width = 40;
    var buf: [64]u8 = undefined;
    var ed = testEditor(&aw, &fw, &buf);
    ed.prompt = "ziv (glm) [\x1b[1;31m82%\x1b[36m] > ";
    try ed.insertBytes("abc");
    try ed.render();
    const out = aw.written();
    // 提示符纯文本（18 列），没有红色序列；光标右移 18+3 = 21 格。
    try std.testing.expect(std.mem.indexOf(u8, out, "ziv (glm) [82%] > abc") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1;31m") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[21C") != null);
}

test "render shows every logical line, not just the cursor's" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const nf = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer nf.close(io_state.io());
    var fw_buf: [256]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.{ .handle = nf.handle, .flags = .{ .nonblocking = false } }, io_state.io(), &fw_buf);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    const old_w = force_width;
    defer force_width = old_w;
    force_width = 40;

    var buf: [64]u8 = undefined;
    var ed = testEditor(&aw, &fw, &buf);
    try ed.insertBytes("aaaa\nbbbb");
    try ed.render();
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "> aaaa\r\nbbbb") != null);
}

test "render windows huge multi-line buffers around the cursor" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const nf = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer nf.close(io_state.io());
    var fw_buf: [256]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.{ .handle = nf.handle, .flags = .{ .nonblocking = false } }, io_state.io(), &fw_buf);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    const old_w = force_width;
    defer force_width = old_w;
    force_width = 40;

    var buf: [512]u8 = undefined;
    var ed = testEditor(&aw, &fw, &buf);
    // 30 lines "l01".."l30"; cursor on line 20 (0-based 19).
    for (0..30) |i| {
        if (i > 0) try ed.insertBytes("\n");
        var lb: [8]u8 = undefined;
        const ls = try std.mem.print(&lb, "l{d:0>2}", .{i + 1});
        try ed.insertBytes(ls);
    }
    // Walk the cursor to line 20's end: skip 19 newlines from the start.
    var nl_seen: usize = 0;
    var p: usize = 0;
    while (nl_seen < 19) : (p += 1) {
        if (ed.buf[p] == '\n') nl_seen += 1;
    }
    ed.pos = p; // after the 19th newline = start of line 20
    try ed.render();
    const out = aw.written();
    // Window: cur_line 19, budget 14 → lines 0-based 12..25 (1-based 13..26),
    // 12 clipped above, 4 below; block = 14 rows + 2 edges = 16.
    try std.testing.expect(std.mem.indexOf(u8, out, "↟ +12 行") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "↡ +4 行") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "l20") != null); // cursor line visible
    try std.testing.expect(ed.last_rows <= MAX_VIEW_ROWS);
}

// ── Paste-fold tests ──────────────────────────────────────────────────

test "marker helpers: detect, step atomically, unforgeable via paste" {
    var m: [3]u8 = undefined;
    const mk = markerBytes(2, &m);
    try std.testing.expectEqualSlices(u8, &.{ 0, '2', 0 }, mk);
    const buf = "ab\x00" ++ "2" ++ "\x00" ++ "cd";
    try std.testing.expectEqual(@as(usize, 3), markerLen(buf, 2));
    try std.testing.expectEqual(@as(usize, 0), markerLen(buf, 0));
    // Glyph stepping jumps the whole marker in both directions.
    try std.testing.expectEqual(@as(usize, 5), nextGlyph(buf, 2));
    try std.testing.expectEqual(@as(usize, 2), prevGlyph(buf, 5));
    // NULs never survive staging (control-byte filter) — markers
    // unforgeable through the paste path.
    {
        var sbuf: [8]u8 = undefined;
        var staged: []u8 = &sbuf;
        var pl: usize = 1;
        var sk = false;
        const n = try Editor.stageBytes(std.testing.allocator, &staged, 0, "a\x00b", &pl, &sk);
        try std.testing.expectEqual(@as(usize, 2), n); // NUL dropped
        try std.testing.expectEqualStrings("ab", staged[0..n]);
    }
}

test "expandPasted replaces markers with the full stored paste" {
    const alloc = std.testing.allocator;
    const data0: []u8 = try alloc.dupe(u8, "LINE-A\nLINE-B\nLINE-C");
    defer alloc.free(data0);
    const data1: []u8 = try alloc.dupe(u8, "second paste");
    defer alloc.free(data1);
    var slots: [PASTE_SLOTS]?PasteSlot = @splat(null);
    slots[0] = .{ .data = data0, .lines = 3 };
    slots[1] = .{ .data = data1, .lines = 1 };
    var m0: [3]u8 = undefined;
    var m1: [3]u8 = undefined;
    const line = try alloc.print("before {s} mid {s} after", .{ markerBytes(0, &m0), markerBytes(1, &m1) });
    defer alloc.free(line);
    const exp = (try expandPasted(alloc, line, &slots)).?;
    defer alloc.free(exp);
    try std.testing.expectEqualStrings("before LINE-A\nLINE-B\nLINE-C mid second paste after", exp);
    // No marker → null (caller keeps the original slice).
    try std.testing.expect((try expandPasted(alloc, "plain", &slots)) == null);
}

test "glyphWidth gives a pill real width for layout math" {
    var none: [PASTE_SLOTS]?PasteStat = @splat(null);
    // Slot without data: degenerate pill still has text width.
    var buf: [8]u8 = .{ 0, '0', 0, 0, 0, 0, 0, 0 };
    const w_bare = glyphWidth(buf[0..3], 0, &none);
    try std.testing.expect(w_bare > 0);
    // With stats the pill is wider.
    var stats: [PASTE_SLOTS]?PasteStat = @splat(null);
    stats[0] = .{ .lines = 40, .bytes = 2100 };
    const w_full = glyphWidth(buf[0..3], 0, &stats);
    try std.testing.expect(w_full > w_bare);
    _ = &buf;
}

test "backspace deletes a pill atomically" {
    var buf: [16]u8 = undefined;
    var ed = Editor{ .w = undefined, .file_writer = undefined, .r = undefined, .prompt = ">", .buf = &buf };
    try ed.insertBytes("ab");
    var m: [3]u8 = undefined;
    try ed.insertBytes(markerBytes(1, &m));
    try std.testing.expectEqual(@as(usize, 5), ed.len);
    ed.backspace(); // one press removes the whole marker
    try std.testing.expectEqualStrings("ab", ed.buf[0..ed.len]);
    try std.testing.expectEqual(@as(usize, 2), ed.pos);
}

test "pasteBody folds a big paste into a marker + slot" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // 20 short lines > PASTE_FOLD_LINES → folds.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(alloc);
    for (0..20) |i| {
        if (i > 0) try body.append(alloc, '\n');
        try body.appendSlice(alloc, "row");
    }
    const stream = try alloc.print("{s}\x1b[201~", .{body.items});
    defer alloc.free(stream);
    var reader = std.Io.Reader.fixed(stream);
    const buf = try alloc.alloc(u8, 64);
    defer alloc.free(buf);
    var ed = Editor{
        .w = &aw.writer,
        .file_writer = undefined,
        .r = &reader,
        .prompt = ">",
        .buf = buf,
        .grow = alloc,
        .owned_buf = buf,
    };
    try ed.pasteBody();
    try std.testing.expectEqual(@as(usize, 3), ed.len); // just the marker
    try std.testing.expect(markerLen(ed.buf[0..ed.len], 0) == 3);
    const slot = ed.pastes[0].?;
    try std.testing.expectEqual(@as(usize, 20), slot.lines);
    try std.testing.expectEqualStrings(body.items, slot.data);
    alloc.free(slot.data); // readLine's defer would; here manual

    // Small paste (< thresholds) lands raw, no marker, no slot.
    var reader2 = std.Io.Reader.fixed("tiny\x1b[201~");
    const buf2 = try alloc.alloc(u8, 64);
    defer alloc.free(buf2);
    var ed2 = Editor{ .w = &aw.writer, .file_writer = undefined, .r = &reader2, .prompt = ">", .buf = buf2, .grow = alloc, .owned_buf = buf2 };
    try ed2.pasteBody();
    try std.testing.expectEqualStrings("tiny", ed2.buf[0..ed2.len]);
    try std.testing.expect(ed2.pastes[0] == null);
}

test "folded paste renders as a pill and keeps the block tiny" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const nf = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer nf.close(io_state.io());
    var fw_buf: [256]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(.{ .handle = nf.handle, .flags = .{ .nonblocking = false } }, io_state.io(), &fw_buf);

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const old_w = force_width;
    defer force_width = old_w;
    force_width = 80;

    var buf: [64]u8 = undefined;
    var ed = testEditor(&aw, &fw, &buf);
    ed.grow = alloc;
    const pd = try alloc.dupe(u8, "line\nline\nline");
    ed.pastes[0] = .{ .data = pd, .lines = 40 };
    var m: [3]u8 = undefined;
    try ed.insertBytes("see ");
    try ed.insertBytes(markerBytes(0, &m));
    try ed.render();
    // Pill text present, block is ONE row, cursor parked after the pill.
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "[📄 粘贴 · 40 行") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, out, 0) == null); // no NUL leaked
    try std.testing.expectEqual(@as(usize, 1), ed.last_rows);
    alloc.free(pd);
}

// ── P1: generation-period key pump tests ──

/// Full test reset: region flags, queue, spool, paste state, and the
/// persistent editor's draft (slots/draft freed through its grow
/// allocator — testing.allocator leak checks stay honest).
fn resetPendingState() void {
    live_spool_len = 0;
    paste_active = false;
    pending_shown = false;
    pending_status_shown = false;
    rule_dir_len = 0;
    queued_count = 0;
    queued_read = 0;
    @memset(&queued_lens, 0);
    @memset(&queued_done, false);
    @memset(&queued_cmd, false);
    @memset(&queued_wait, false);
    @memset(&queued_instant, false);
    if (live_ed) |ed| ed.clearForNewDraft();
}

/// Create the persistent editor for pump tests (no reader interaction
/// needed beyond Reader.fixed drains).
fn editorEnsure(alloc: std.mem.Allocator, w: *std.Io.Writer, r: *std.Io.Reader, prompt: []const u8) *Editor {
    if (live_ed) |ed| {
        ed.w = w;
        ed.r = r;
        ed.prompt = prompt;
        ed.grow = alloc;
        return ed;
    }
    const initial = alloc.alloc(u8, 8192) catch @panic("OOM");
    live_ed_buf = initial;
    const created = alloc.create(Editor) catch @panic("OOM");
    created.* = .{
        .w = w,
        .file_writer = undefined,
        .r = r,
        .prompt = prompt,
        .buf = initial,
        .grow = alloc,
        .owned_buf = initial,
    };
    live_ed = created;
    return created;
}

test "editorLiveKey: typing edits the draft, Enter queues it FIFO" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var fr0 = std.Io.Reader.fixed("");
    const ed = editorEnsure(alloc, &aw.writer, &fr0, "> ");
    var fr = std.Io.Reader.fixed("abc");
    ed.r = &fr;
    try std.testing.expect(!editorLiveKey(&fr, null));
    try std.testing.expectEqualStrings("abc", ed.buf[0..ed.len]);

    // Enter (queued submit): the draft MOVES into the queue and the
    // editor resets — Enter during a generation is 排队, not prompt submit.
    var fr_enter = std.Io.Reader.fixed("\r");
    ed.r = &fr_enter;
    try std.testing.expect(!editorLiveKey(&fr_enter, null));
    try std.testing.expectEqual(@as(usize, 1), queued_count);
    try std.testing.expectEqualStrings("abc", queued_msgs[0][0..queued_lens[0]]);
    try std.testing.expectEqual(@as(usize, 0), ed.len); // draft reset

    // CJK + backspace-rune + queue: same semantics as the prompt editor.
    var fr2 = std.Io.Reader.fixed("\u{4E2D}\u{6587}x\x7f\x7f\r");
    ed.r = &fr2;
    try std.testing.expect(!editorLiveKey(&fr2, null));
    try std.testing.expectEqual(@as(usize, 2), queued_count);
    try std.testing.expectEqualStrings("\u{4E2D}", queued_msgs[1][0..queued_lens[1]]);
}

test "editorLiveKey: arrows EDIT, lone Esc cancels, Shift+Enter newlines" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var fr = std.Io.Reader.fixed("ab\x1b[D");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, null));
    try std.testing.expectEqualStrings("ab", ed.buf[0..ed.len]);
    try std.testing.expectEqual(@as(usize, 1), ed.pos); // Left moved the cursor

    // Shift+Enter (legacy ESC+CR): newline AT THE CURSOR (full editor
    // semantics — the cursor sits after 'a'), NOT a cancel.
    var fr2 = std.Io.Reader.fixed("\x1b\r");
    ed.r = &fr2;
    try std.testing.expect(!editorLiveKey(&fr2, null));
    try std.testing.expectEqualStrings("a\nb", ed.buf[0..ed.len]);

    // Lone Esc (nothing follows within the 5ms capture): cancels.
    var fr3 = std.Io.Reader.fixed("\x1b");
    ed.r = &fr3;
    try std.testing.expect(editorLiveKey(&fr3, null));
}

test "editorLiveKey: paste feeds the draft as content, CR queues it" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const burst = "\x1b[200~hello paste\x1b[201~\r";
    var fr = std.Io.Reader.fixed(burst);
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, null)); // paste must NOT cancel
    try std.testing.expectEqualStrings("hello paste", queued_msgs[0][0..queued_lens[0]]);
    try std.testing.expectEqual(@as(usize, 0), ed.len);
    try std.testing.expect(!paste_active);
}

test "mid-turn queue: a '/command' keeps its place and is never handed to the model" {
    // Typed during a generation: "hello", "/stats", "bye". The tool-round
    // injection (queuedTake) hands out BOTH messages in order and skips the
    // command in place — a side request typed mid-turn must not block the
    // messages typed after it. The command stays for the turn-end drain.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var fr0 = std.Io.Reader.fixed("");
    const ed = editorEnsure(alloc, &aw.writer, &fr0, "> ");
    inline for (.{ "hello", "/stats", "bye" }) |line| {
        var fr = std.Io.Reader.fixed(line ++ "\r");
        ed.r = &fr;
        try std.testing.expect(!editorLiveKey(&fr, null));
    }
    try std.testing.expectEqual(@as(usize, 3), queued_count);
    try std.testing.expect(!queued_cmd[0]);
    try std.testing.expect(queued_cmd[1]);
    try std.testing.expect(!queued_cmd[2]);

    // Model-facing take: "hello", then "bye" (command skipped), then null.
    const first = queuedTake() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("hello", first);
    const second = queuedTake() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("bye", second);
    try std.testing.expect(queuedTake() == null);
    try std.testing.expect(queuedHas()); // the command alone remains
    try std.testing.expectEqual(@as(usize, 1), queuedCount());
    try std.testing.expect(queuedHeadIsCmd());

    // Turn-end drain: the command, alone.
    const cmd = queuedTakeAny() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("/stats", cmd);
    try std.testing.expect(!queuedHas());
    try std.testing.expectEqual(@as(usize, 0), queuedCount());
    try std.testing.expect(queuedTakeAny() == null); // fully drained + compacted
}

test "editorLiveKey: mid-turn big paste folds into a pill (prompt parity)" {
    // 5 lines > PASTE_FOLD_LINES(3) → the SAME fold decision as the
    // prompt path: marker in the buffer, body in a slot, expandPasted
    // restores it on submit.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const body = "one\ntwo\nthree\nfour\nfive";
    const burst = "\x1b[200~" ++ body ++ "\x1b[201~";
    var fr = std.Io.Reader.fixed(burst);
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, null));
    try std.testing.expectEqual(@as(usize, 3), ed.len); // marker only
    try std.testing.expect(markerLen(ed.buf[0..ed.len], 0) == 3);
    const slot = ed.pastes[0].?;
    try std.testing.expectEqualStrings(body, slot.data);
    try std.testing.expectEqual(@as(usize, 5), slot.lines);
    try std.testing.expect(!paste_active);
    try std.testing.expectEqual(@as(usize, 0), ed.live_stage_len);
}

test "editorLiveKey: a partially-staged paste still lands in the draft" {
    // Turn ended mid-paste (no 201~): readLine's stale-reset absorbs the
    // staged bytes — user content belongs in the editor, not on the floor.
    // This test drives the absorb half of that reset directly.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var fr0 = std.Io.Reader.fixed("");
    const ed = editorEnsure(alloc, &aw.writer, &fr0, "> ");
    ed.insertBytes("x") catch {};
    try ed.liveStageByte('a');
    try ed.liveStageByte('\r'); // CRLF-normalized to \n while staging
    try ed.liveStageByte('b');
    try ed.liveAbsorb();
    try std.testing.expectEqualStrings("xa\nb", ed.buf[0..ed.len]);
    try std.testing.expectEqual(@as(usize, 0), ed.live_stage_len);
    try std.testing.expectEqual(@as(usize, 0), ed.live_stage.len); // detached
}

test "editorLiveKey: queue submit confirms via status row, not transcript" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    regionPromptSet("> ");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "⏳ 等待响应 1.0s");
    aw.clearRetainingCapacity();
    var fr = std.Io.Reader.fixed("note\r");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, &aw.writer));
    // The confirmation flashed into the ABSOLUTE status row (DECSTBM
    // protocol: status is a pinned row, not a transcript line).
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[24;1H\x1b[2K\x1b[2m↳ 已排队 1 条") != null);
    try std.testing.expectEqual(@as(usize, 0), ed.len);
}

test "esc sequence classification: paste markers vs cancel" {
    try std.testing.expect(classifyEscSeq("[200~") == .paste_start);
    try std.testing.expect(classifyEscSeq("[201~") == .paste_end);
    try std.testing.expect(classifyEscSeq("[A") == .cancel);
    try std.testing.expect(classifyEscSeq("") == .cancel);
}

test "live region: DECSTBM split, pinned rows, transcript scrolls in region" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("ziv (m) [10%] > ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;

    // Turn start: scroll region splits the screen (rows 1..22 transcript,
    // 23 status, 24 input); the input row carries the REAL prompt prefix.
    regionBegin(w, "⏳ 等待响应 0.0s");
    const begin_out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, begin_out, "\x1b[1;21r") != null);
    try std.testing.expect(std.mem.indexOf(u8, begin_out, "\x1b[24;1H\x1b[2K\x1b[2m⏳ 等待响应 0.0s") != null);
    // Input row carries the REAL prompt prefix (cyan) — the input area
    // identifies itself like a terminal prompt line.
    try std.testing.expect(std.mem.indexOf(u8, begin_out, "\x1b[23;1H\x1b[2K\x1b[36mziv (m) [10%] > \x1b[0m") != null);
    try std.testing.expect(std.mem.indexOf(u8, begin_out, "⌨") == null);

    // Keystrokes through the persistent editor: ONLY the input row
    // repaints (absolute) — status and transcript untouched.
    aw.clearRetainingCapacity();
    var fr = std.Io.Reader.fixed("hi");
    const ed = editorEnsure(alloc, w, &fr, "ziv (m) [10%] > ");
    try std.testing.expect(!editorLiveKey(&fr, w));
    const typed = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, typed, "\x1b[23;1H\x1b[2K\x1b[36mziv (m) [10%] > \x1b[0mhi") != null);
    try std.testing.expect(std.mem.indexOf(u8, typed, "⏳") == null); // no status repaint
    _ = ed;

    // Transcript line: DECRC to the flow position + RELATIVE write + DECSC
    // re-save — content grows downward from wherever it is (no bottom
    // jump, no gap); the pinned rows are never cleared or repainted for
    // transcript growth.
    aw.clearRetainingCapacity();
    regionPrintLine(w, "  response line 1\n");
    const printed = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, printed, "\x1b8  response line 1\n\x1b7") != null);
    try std.testing.expect(std.mem.count(u8, printed, "\x1b[2K") == 0); // no row erasing
    try std.testing.expect(std.mem.indexOf(u8, printed, "ziv (m) [10%] > hi") == null); // input row not redrawn

    // Status tick (P3c 心跳自愈): status row AND the editor block repaint —
    // any transient wipe of the pinned input row self-heals within one
    // 500ms tick (2026-11-07: the "input area disappears after send"
    // report's root strategy).
    aw.clearRetainingCapacity();
    regionStatus(w, "⏳ 本轮 1.2s");
    const ticked = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, ticked, "\x1b[24;1H\x1b[2K\x1b[2m⏳ 本轮 1.2s") != null);
    // Editor block DID repaint (self-heal contract).
    try std.testing.expect(std.mem.indexOf(u8, ticked, "\x1b[23;1H\x1b[2K") != null);

    // Turn end: scroll region reset, pinned rows erased, region down.
    aw.clearRetainingCapacity();
    regionEnd(w);
    const ended = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, ended, "\x1b[r") != null);
    try std.testing.expect(std.mem.count(u8, ended, "\x1b[2K") == 3); // rule + input + status
    try std.testing.expect(!regionUp());
}

test "rule line carries the short cwd label, still exactly term-width" {
    // 2026-11-13 用户定纲：输入区横线显示上一级/当前两级目录。空标签
    // 保持纯横线（旧形态）；有标签时 "─ dir " 前缀 + 横线补满，整行
    // 恒为终端宽——宽表/窄终端都不越界。
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 40;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    // 空标签：纯横线 40 列。
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");
    try std.testing.expect(std.mem.count(u8, aw.written(), "─") == 40);

    // 有标签："─ ziv-repo/agent " 占 17 列（含标签首的 1 根横线），补 23
    // 根 = 40；整行横线字形共 24。
    regionEnd(&aw.writer);
    regionDirSet("ziv-repo/agent");
    defer regionDirSet("");
    aw.clearRetainingCapacity();
    regionBegin(&aw.writer, "st");
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[2m─ ziv-repo/agent ") != null);
    try std.testing.expect(std.mem.count(u8, out, "─") == 24);
    regionEnd(&aw.writer);
}

test "caret parks at its own display row, not the draft's tail (armed)" {
    // The armed renderer had NO cursor model: parkCursor hardcoded the
    // LAST logical line, so ↑/← moved ed.pos but the visible caret never
    // followed — "arrow keys don't work in the input box". The invariant:
    // after any repaint the caret sits at ed.pos's display cell.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 60;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");
    var fr = std.Io.Reader.fixed("");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    ed.insertBytes("line1\nab") catch {};
    ed.pos = 5; // caret at end of "line1" (display row 0)
    aw.clearRetainingCapacity();
    writeEditorBlock(&aw.writer);
    const out = aw.written();
    // blockRows=2 → split = 24-4 = 20 → rule 21, rows 22/23. Caret on
    // display row 0 → screen row 22 (NOT the old hardcoded h-1 = 23).
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[22;") != null);
    // And the final park targets row 22 at the end of "line1".
    try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[22;8H")); // col = pw(2) + "line1"(5) + 1
}

test "display-line navigation: wrapped single line up/down stays in buffer" {
    // A single logical line soft-wrapped to several display rows: ↑/↓
    // used to check `indexOf('\n')` — found none, loaded HISTORY instead
    // of moving within the wrapped text. Display-row semantics must move
    // the caret regardless of how the rows came to be.
    var buf: [256]u8 = undefined;
    // 60-col width: "aaaa...70 chars" wraps to 2 display rows.
    var ed = Editor{ .w = undefined, .file_writer = undefined, .r = undefined, .prompt = ">", .buf = &buf };
    const as: [70]u8 = @splat('a');
    ed.insertBytes(&as) catch {};

    ed.pos = 65; // on the second display row
    const up = moveVerticallyDisplay(ed.buf[0..ed.len], ed.pos, -1, 60, 0, &@as([PASTE_SLOTS]?PasteStat, @splat(null)));
    try std.testing.expect(up != null); // moved up a display row (old code: history jump)
    try std.testing.expectEqual(@as(usize, 5), up.?); // same column on row 0
    const down = moveVerticallyDisplay(ed.buf[0..ed.len], up.?, 1, 60, 0, &@as([PASTE_SLOTS]?PasteStat, @splat(null)));
    try std.testing.expectEqual(@as(usize, 65), down.?); // round trip
    // Edges: top row up / bottom row down → null (history fallback).
    try std.testing.expect(moveVerticallyDisplay(ed.buf[0..ed.len], 0, -1, 60, 0, &@as([PASTE_SLOTS]?PasteStat, @splat(null))) == null);
    try std.testing.expect(moveVerticallyDisplay(ed.buf[0..ed.len], 70, 1, 60, 0, &@as([PASTE_SLOTS]?PasteStat, @splat(null))) == null);
}

test "wordLeft/wordRight hop words; tab inserts" {
    var buf: [64]u8 = undefined;
    var ed = Editor{ .w = undefined, .file_writer = undefined, .r = undefined, .prompt = ">", .buf = &buf };
    ed.insertBytes("foo bar  baz") catch {};
    ed.pos = ed.len;
    ed.wordLeft();
    try std.testing.expectEqual(@as(usize, 9), ed.pos); // before "baz"
    ed.wordLeft();
    try std.testing.expectEqual(@as(usize, 4), ed.pos); // before "bar"
    ed.wordRight();
    try std.testing.expectEqual(@as(usize, 9), ed.pos); // after "bar " → before baz
    ed.wordRight();
    try std.testing.expectEqual(@as(usize, ed.len), ed.pos);
    // Tab inserts a literal tab (it used to fall through the < 0x20 filter).
    ed.clearForNewDraft();
    ed.insert('\t') catch {};
    try std.testing.expectEqualStrings("\t", ed.buf[0..ed.len]);
}

test "blockRows and collectBlockRowsInto share the prompt row-0 budget" {
    // Same-source contract: the SPACE ledger (blockRows → split → pinned
    // row indices) and the PAINTER (collectBlockRowsInto → rows actually
    // drawn) must wrap row 0 at the SAME budget (tw - prompt width). A
    // pre-fix divergence — blockRows using full tw — let a boundary-width
    // draft fit the split's 1-row budget while the painter drew 2 rows,
    // the second landing on the status line.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 20;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> "); // 2 cols → row-0 budget 18

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // Arm first: liveBlockCap reads region_h, which only regionApply sets
    // (resetPendingState does not touch it).
    regionBegin(&aw.writer, "st");
    var fr = std.Io.Reader.fixed("");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    ed.insertBytes("aaaaaaaaaaaaaaaaaaa") catch {}; // 19 cols > 18 → wraps
    try std.testing.expectEqual(@as(usize, 2), blockRows());

    var rows_buf: [64][]const u8 = undefined;
    const painted = collectBlockRowsInto(&rows_buf, 20, 2);
    try std.testing.expectEqual(@as(usize, 2), painted);

    // Boundary from the other side: 18 cols exactly fills row 0 — one
    // display row everywhere.
    ed.clearForNewDraft();
    ed.insertBytes("aaaaaaaaaaaaaaaaaa") catch {}; // 18 cols
    try std.testing.expectEqual(@as(usize, 1), blockRows());
    try std.testing.expectEqual(@as(usize, 1), collectBlockRowsInto(&rows_buf, 20, 2));
}

test "live region: multi-line draft renders as a full editor block (P3b)" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");

    // Three logical lines: block grows to 3 rows → split moves to 20.
    var fr = std.Io.Reader.fixed("a\nb\nc");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, &aw.writer));
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1;19r") != null); // DECSTBM re-split
    // Each logical line paints its own absolute pinned row (21..23; 20 is
    // the rule line, 24 the status row) — row 0 carries the prompt prefix.
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[21;1H\x1b[2K\x1b[36m> \x1b[0ma") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[22;1H\x1b[2Kb") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[23;1H\x1b[2Kc") != null);
    _ = ed;
}

test "live region: block shrink clears the stale band above the new rule" {
    // The submit/Ctrl-C/delete path: blockRows 3 → 2 moves the rule DOWN
    // one row; the OLD rule row (20) and old block rows are now transcript
    // territory. regionApply's re-apply branch must wipe the union band —
    // pty-verified pre-fix: the stale rule + first draft line scrolled
    // into the transcript as junk after a multi-line submit.
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");

    var fr = std.Io.Reader.fixed("a\nb\nc");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, &aw.writer)); // 3 rows: split 19
    aw.clearRetainingCapacity();

    // Delete 'c' and the newline → 2 rows → split 20; old rule row 20 is
    // ABOVE the new rule (21) and only the stale-band clear reaps it.
    ed.backspace();
    ed.backspace();
    renderPendingLine(&aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[1;20r") != null); // re-split
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[20;1H\x1b[2K") != null); // old rule row reaped
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[24;1H\x1b[2K") != null); // status repainted
}

test "regionEnd after multi-line submit clears the whole painted band" {
    // readLine defers regionEnd AFTER takeLine already emptied the draft:
    // a naive regionRows() split (1-row block → 21) would reap only rows
    // 22-24 and orphan the painted rows 20-21 — the next arm's SU push
    // then scrolls them into the transcript (the pty-verified leak).
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");

    var fr = std.Io.Reader.fixed("a\nb\nc");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, &aw.writer)); // 3 rows: split 19
    aw.clearRetainingCapacity();

    ed.len = 0; // takeLine semantics: draft empty BEFORE regionEnd runs
    ed.pos = 0;
    regionEnd(&aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[20;1H\x1b[2K") != null); // old rule row
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[21;1H\x1b[2K") != null); // old first block row
    try std.testing.expect(std.mem.count(u8, out, "\x1b[2K") >= 5); // whole band 20..24
}

test "regionEchoCommitted: byte cap slices a long single line with a marker" {
    // A >8K single-line paste (no newlines) truncated silently pre-fix:
    // shown_lines == lines == 1 and rest consumed → the old marker
    // condition never fired. The sliced path must say how much is hidden.
    const alloc = std.testing.allocator;
    resetPendingState();
    defer resetPendingState();
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const big = try alloc.alloc(u8, ECHO_CAP_BYTES + 500);
    defer alloc.free(big);
    @memset(big, 'x');
    regionEchoCommitted(&aw.writer, big);
    const out = aw.written();
    // Exactly the byte cap shown (ASCII needs no UTF-8 backoff)…
    try std.testing.expectEqual(ECHO_CAP_BYTES, std.mem.count(u8, out, "x"));
    // …and the marker names the hidden remainder.
    try std.testing.expect(std.mem.indexOf(u8, out, "已截断") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "500") != null);
}

test "live region: slash commands keep their colors in the pinned input row (P3c)" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    force_height = 24;
    defer force_height = 0;
    regionPromptSet("> ");

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    regionBegin(&aw.writer, "st");

    // Type a KNOWN command mid-turn: the pinned input row must paint it
    // cyan, exactly like the prompt-level editor (the regression behind
    // "回合中 /指令没有颜色").
    var fr = std.Io.Reader.fixed("/stats");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    _ = editorLiveKey(&fr, &aw.writer);
    const out = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[36m/stats\x1b[0m") != null);
    _ = ed;
}

test "ambiguous-width chars (em dash) align as narrow (2026-11-10 取证)" {
    // 用户实测：第 2 列「185」(3 列) 与「—」(终端按 1 列渲染) 同列时，
    // ziv 旧口径把 — 按 2 列计 → 该行竖线左移一格。歧义窄字符须按 1。
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    resetPendingState();
    defer resetPendingState();
    force_width = 100;
    defer force_width = 0;
    regionBegin(&aw.writer, "st");
    var rw = RegionWriter{ .real = &aw.writer, .table_alloc = alloc };
    const tbl = "| 项 | 数 | 备注 |\n|---|---|---|\n| a | 185 | x |\n| b | — | y |\n| c | ±3 | z |\nend\n";
    try std.Io.Writer.writeAll(&rw.interface, tbl);
    rw.flushTableBlock();
    const out = aw.written();
    // 收集 │ 行，比较每行 │ 的显示列位置（歧义字符按 1 计后应全一致）。
    // 2026-12-17 起表格左边有 1 空格缩进，识别前先剥掉。
    var rows: std.ArrayList([]const u8) = .empty;
    defer rows.deinit(alloc);
    var it = std.mem.splitScalar(u8, out, '\n');
    while (it.next()) |ln| {
        var t2 = std.mem.trimStart(u8, ln, "\x1b8");
        t2 = std.mem.trimStart(u8, t2, "\x1b[2m");
        t2 = std.mem.trimStart(u8, t2, " ");
        if (std.mem.startsWith(u8, t2, "\u{2502}")) rows.append(alloc, t2) catch break;
    }
    try std.testing.expectEqual(@as(usize, 4), rows.items.len);
    var cols: [4][]const usize = undefined;
    var lens: [4]usize = undefined;
    for (rows.items, 0..) |ln, ri| {
        var buf: [16]usize = undefined;
        var n: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        while (i < ln.len) {
            const nl = std.unicode.utf8ByteSequenceLength(ln[i]) catch 1;
            if (ln[i] == '\u{2502}' and n < buf.len) {
                buf[n] = col;
                n += 1;
            }
            const end = @min(i + nl, ln.len);
            const cp: u21 = if (nl > 1) (std.unicode.utf8Decode(ln[i..end]) catch 0xFFFD) else ln[i];
            col += charWidthCp(cp, ln[i]);
            i += @max(nl, 1);
        }
        const heap = alloc.dupe(usize, buf[0..n]) catch return error.TestUnexpectedResult;
        cols[ri] = heap;
        lens[ri] = n;
        _ = &heap;
    }
    defer for (cols) |c| alloc.free(@constCast(c));
    for (1..4) |ri| {
        try std.testing.expectEqual(lens[0], lens[ri]);
        try std.testing.expectEqualSlices(usize, cols[0][0..lens[0]], cols[ri][0..lens[ri]]);
    }
    try std.testing.expect(std.mem.indexOf(u8, out, "end") != null);
}

test "markdown table renders aligned and width-clipped" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    resetPendingState();
    defer resetPendingState();
    force_width = 80;
    defer force_width = 0;
    regionBegin(&aw.writer, "st");

    var rw = RegionWriter{ .real = &aw.writer, .table_alloc = alloc };
    // A CJK table: columns must align by DISPLAY width (板块 = 4 cols,
    // 一、常用底层算法 = 18) — the renderer pads every cell to its
    // column's width so the pipes form straight columns.
    const tbl = " | 板块 | 计划 | 已完成 |\n |---|---|---|\n | 一、常用底层算法 | 55 | **55** |\n | 二、LLM 算法 | 100 | **25** |\ndone\n";
    try std.Io.Writer.writeAll(&rw.interface, tbl);
    rw.flushTableBlock();

    // Collect the rendered DATA lines (start with │——border lines start
    // with ┌/├/└ and are excluded by construction). 2026-12-17 起左边有
    // 1 空格缩进，识别前先剥掉；存原行（含缩进），每行同加 1 列不影响对齐。
    var lines: std.ArrayList([]const u8) = .empty;
    defer lines.deinit(alloc);
    var it = std.mem.splitScalar(u8, aw.written(), '\n');
    while (it.next()) |ln| {
        var t2 = std.mem.trimStart(u8, ln, "\x1b8");
        t2 = std.mem.trimStart(u8, t2, "\x1b[2m");
        t2 = std.mem.trimStart(u8, t2, " ");
        if (std.mem.startsWith(u8, t2, "\u{2502}")) try lines.append(alloc, ln);
    }
    try std.testing.expectEqual(@as(usize, 3), lines.items.len);
    // 实心边框三件套（2026-11-10 用户定纲：画表就画实心线）。
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\u{250C}") != null); // ┌
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\u{251C}") != null); // ├ （表头规则线）
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\u{2514}") != null); // └
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "|---|") == null); // 原始分隔行已消化
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\u{2502} 板块") != null);
    // THE invariant: pipe byte-offsets identical across the data rows
    // (padding aligned the columns).
    // Pipe positions in DISPLAY columns (CJK = 2): alignment is a
    // display property — byte offsets differ when CJK/ASCII mix.
    const pipeCols = struct {
        fn of(line: []const u8, buf: *[32]usize) usize {
            var n: usize = 0;
            var col: usize = 0;
            var i: usize = 0;
            while (i < line.len) {
                const next = nextChar(line, i);
                if (line[i] == '\u{2502}') {
                    if (n < buf.len) {
                        buf[n] = col;
                        n += 1;
                    }
                }
                col += strWidth(line[i..next]);
                i = next;
            }
            return n;
        }
    };
    // Reference = the FIRST data row（边框行不含 │，天然被排除）。
    var ref: [32]usize = undefined;
    const ref_n = pipeCols.of(lines.items[1], &ref);
    for (lines.items[2..]) |ln| {
        var cur: [32]usize = undefined;
        const cur_n = pipeCols.of(ln, &cur);
        try std.testing.expectEqual(ref_n, cur_n);
        try std.testing.expectEqualSlices(usize, ref[0..ref_n], cur[0..cur_n]);
    }
    // Separator rendered as a rule line, post-table text intact.
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "\u{2500}") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "done") != null);
}

test "over-wide table clips to terminal width" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    resetPendingState();
    defer resetPendingState();
    force_width = 40; // narrow terminal
    defer force_width = 0;
    regionBegin(&aw.writer, "st");

    var rw = RegionWriter{ .real = &aw.writer, .table_alloc = alloc };
    const long = "01234567890123456789012345678901234567890123456789";
    try std.Io.Writer.print(&rw.interface, " | {s} | b |\n |---|---|\n | {s} | c |\ntail\n", .{ long, long });
    rw.flushTableBlock();
    const out = aw.written();
    // No rendered row may exceed the width budget: clipped cells end
    // with the ellipsis.
    try std.testing.expect(std.mem.indexOf(u8, out, "…") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "tail\n") != null);
}

test "RegionWriter renders streamed markdown tables, not raw pipes" {
    // The 2026-11-06 wiring regression this locks: model text streams in
    // as margin-seeded lines through the RegionWriter — pipe tables must
    // come out as aligned blocks with a rule line, never raw |---|.
    // drain() gates the table path on regionUp(); tests have no live
    // region, so enter one step down at feed() — the exact function the
    // region-up branch dispatches to. Same-file access keeps the seam
    // private.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    var aw = std.Io.Writer.Allocating.fromArrayList(std.testing.allocator, &out);
    var rw = RegionWriter{ .real = &aw.writer, .table_alloc = std.testing.allocator };
    rw.feed(" | 节奏 | 完成时间 |\n|---|---|\n| 每天 1 轮 | ~27 天 |\nplain line\n");
    out = aw.toArrayList();
    const s = out.items;
    try std.testing.expect(std.mem.indexOf(u8, s, "|---|") == null); // raw separator gone
    try std.testing.expect(std.mem.indexOf(u8, s, "\u{2500}") != null); // rule line rendered
    try std.testing.expect(std.mem.indexOf(u8, s, "节奏") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "plain line") != null);
}

// ── Phase 0 lock tests (tui-event-loop plan) ─────────────────────────
// End-to-end readLine through a REAL Io (Threaded) + /dev/null
// File.Writer + Reader.fixed input. These lock the behaviors the event-
// loop refactor must preserve verbatim; assertions here must survive
// every later phase (call shape may change, behavior may not).

/// Shared rig for one readLine call. `input` is the byte stream the
/// "user" produces.
const ReadRig = struct {
    io_state: std.Io.Threaded,
    devnull: std.Io.File,
    fw_buf: [64]u8 = undefined,
    fw: std.Io.File.Writer,
    aw: std.Io.Writer.Allocating,
    fr: std.Io.Reader,
    history: std.ArrayList([]u8) = .empty,
    alloc: std.mem.Allocator,

    fn init(alloc: std.mem.Allocator, input: []const u8) !ReadRig {
        var io_state = std.Io.Threaded.init(alloc, .{});
        const devnull = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
        var rig = ReadRig{
            .io_state = io_state,
            .devnull = devnull,
            .fw = undefined,
            .aw = .init(alloc),
            .fr = std.Io.Reader.fixed(input),
            .alloc = alloc,
        };
        rig.fw = std.Io.File.Writer.initStreaming(rig.devnull, rig.io_state.io(), &rig.fw_buf);
        return rig;
    }

    fn deinit(self: *ReadRig) void {
        editorDeinit(self.alloc);
        self.devnull.close(self.io_state.io());
        self.io_state.deinit();
        for (self.history.items) |h| self.alloc.free(h);
        self.history.deinit(self.alloc);
        self.aw.deinit();
    }

    fn call(self: *ReadRig) !?[]u8 {
        force_editor = true;
        defer force_editor = false;
        return readLine(&self.aw.writer, &self.fr, &self.fw, "> ", &self.history, self.alloc);
    }
};

test "readLine e2e: multi-line via Shift+Enter CSI-u, Enter submits" {
    const alloc = std.testing.allocator;
    var rig = try ReadRig.init(alloc, "line1\x1b[13;2uline2\r");
    defer rig.deinit();
    const line = (try rig.call()).?;
    defer alloc.free(line);
    try std.testing.expectEqualStrings("line1\nline2", line);
    // Committed echo shows the multi-line body (the typed block is erased
    // on submit — the echo is its only trace).
    // Per-line echo: the two lines are separate regionPrintLine writes
    // (positioning sequences between them) — assert each survived.
    try std.testing.expect(std.mem.indexOf(u8, rig.aw.written(), "line1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rig.aw.written(), "line2") != null);
}

test "readLine e2e: big paste folds to a pill, submit expands it back" {
    const alloc = std.testing.allocator;
    var blob: std.ArrayList(u8) = .empty;
    defer blob.deinit(alloc);
    for (0..12) |i| {
        if (i > 0) try blob.append(alloc, '\n');
        try blob.appendSlice(alloc, "paste line");
    }
    const input = try alloc.print("\x1b[200~{s}\x1b[201~\r", .{blob.items});
    defer alloc.free(input);

    var rig = try ReadRig.init(alloc, input);
    defer rig.deinit();
    const line = (try rig.call()).?;
    defer alloc.free(line);
    // The model must receive the EXACT bytes an unfolded paste would have
    // produced — markers expanded, all 12 lines intact.
    try std.testing.expectEqualStrings(blob.items, line);
    try std.testing.expect(std.mem.indexOfScalar(u8, line, 0) == null); // no marker bytes
}

test "readLine e2e: up-arrow recalls the previous submission" {
    // Two readLine calls share one history list; each gets its own Io
    // lifetime (Threaded Io is not re-initiable inside one rig).
    try runSecondRecall(std.testing.allocator);
}

fn runSecondRecall(alloc: std.mem.Allocator) !void {
    var history: std.ArrayList([]u8) = .empty;
    defer {
        for (history.items) |h| alloc.free(h);
        history.deinit(alloc);
    }
    {
        var rig = try ReadRig.init(alloc, "first input\r");
        defer rig.deinit();
        rig.history = history; // readLine appends into THIS list
        const l = (try rig.call()).?;
        alloc.free(l);
        history = rig.history;
        rig.history = .empty; // ownership moved out — deinit must not touch it
    }
    {
        var rig = try ReadRig.init(alloc, "\x1b[A\r");
        defer rig.deinit();
        rig.history = history;
        const l = (try rig.call()).?;
        defer alloc.free(l);
        try std.testing.expectEqualStrings("first input", l);
        history = rig.history;
        rig.history = .empty;
    }
}

test "readLine non-TTY: byte-compat line read, overlong truncated not EOF" {
    const alloc = std.testing.allocator;
    var history: std.ArrayList([]u8) = .empty;
    defer history.deinit(alloc);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const devnull = try std.Io.Dir.openFileAbsolute(io_state.io(), "/dev/null", .{ .mode = .write_only });
    defer devnull.close(io_state.io());
    var fw_buf: [64]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(devnull, io_state.io(), &fw_buf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // force_editor stays false and stdin is not a TTY under the test
    // runner → the pipe-compatible path, byte-for-byte like the old one.
    var fr = std.Io.Reader.fixed("hello pipe\nJUNK");
    const l = try readLine(&aw.writer, &fr, &fw, "> ", &history, alloc);
    defer alloc.free(l.?);
    try std.testing.expectEqualStrings("hello pipe", l.?);

    // Overlong: truncated to the fixed 4096, returns a line (NOT null —
    // the old code mistook WriteFailed for EOF and said Goodbye).
    const big = try alloc.alloc(u8, 5000);
    defer alloc.free(big);
    @memset(big, 'x');
    big[4999] = '\n';
    var fr2 = std.Io.Reader.fixed(big);
    const l2 = try readLine(&aw.writer, &fr2, &fw, "> ", &history, alloc);
    defer alloc.free(l2.?);
    try std.testing.expect(l2.?.len == 4096);
}

test "editorLiveKey: Shift+Enter during generation is a newline, not a cancel" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var fr = std.Io.Reader.fixed("\x1b\r");
    const ed = editorEnsure(alloc, &aw.writer, &fr, "> ");
    try std.testing.expect(!editorLiveKey(&fr, null));
    try std.testing.expectEqualStrings("\n", ed.buf[0..ed.len]);
}

test "popupFill: exact beats prefix, extras append, prefix finds skills" {
    // GPA-checked: extras are dupe-owned and released by the reset call.
    setExtraCommands(std.testing.allocator, &.{.{ .name = "deploy", .desc = "ship it" }});
    defer setExtraCommands(std.testing.allocator, &.{});
    popupFill("mode");
    try std.testing.expect(popup_n >= 2);
    try std.testing.expectEqualStrings("mode", popup_items[0].name); // exact name first
    try std.testing.expectEqualStrings("model", popup_items[1].name); // prefix second
    popupFill("");
    try std.testing.expect(popup_n >= lineinput_cmds.table.len + 1); // catalog + skill
    try std.testing.expectEqualStrings("deploy", popup_items[popup_n - 1].name);
    popupFill("dep");
    try std.testing.expectEqual(@as(usize, 1), popup_n); // skill prefix hit
    try std.testing.expectEqualStrings("deploy", popup_items[0].name);
    popupFill("zzz");
    try std.testing.expectEqual(@as(usize, 0), popup_n);
}

test "queuedTakeRunnable: gap mode runs display/settings/instant; tool-phase mode runs instant only; wait-class keeps order" {
    const alloc = std.testing.allocator;
    defer editorDeinit(alloc);
    resetPendingState();
    // 队列（旧→新，上限 QUEUED_MAX=4）：消息、即时命令、设置命令、wait 类命令。
    const items = [_][]const u8{ "note", "/version", "/config", "/clear" };
    for (items, 0..) |it, i| {
        @memcpy(queued_msgs[i][0..it.len], it);
        queued_lens[i] = it.len;
        queued_cmd[i] = it[0] == '/';
        queued_wait[i] = false;
        queued_instant[i] = false;
        if (queued_cmd[i]) {
            const cls = lineinput_cmds.midturnClass(it);
            queued_wait[i] = cls == .wait;
            queued_instant[i] = cls == .instant;
        }
    }
    queued_count = items.len;
    try std.testing.expect(queued_instant[1]); // /version
    try std.testing.expect(!queued_instant[2]); // /config
    try std.testing.expect(queued_wait[3]); // /clear

    // 工具还在跑：只取即时类；/config 挡在 /clear 前面也取不到。
    try std.testing.expectEqualStrings("/version", queuedTakeRunnable(false) orelse return error.TestUnexpectedResult);
    try std.testing.expect(queuedTakeRunnable(false) == null);
    // 普通消息不被命令挡：注入照常取到 "note"。
    try std.testing.expectEqualStrings("note", queuedTake() orelse return error.TestUnexpectedResult);
    // 轮间：设置类交出；到 /clear 停住。
    try std.testing.expectEqualStrings("/config", queuedTakeRunnable(true) orelse return error.TestUnexpectedResult);
    try std.testing.expect(queuedTakeRunnable(true) == null);
    // wait 类由回合尾取走，队列排空、状态归零。
    try std.testing.expectEqualStrings("/clear", queuedTakeAny() orelse return error.TestUnexpectedResult);
    try std.testing.expect(queuedTakeRunnable(true) == null);
    try std.testing.expect(!queuedHas());
    try std.testing.expectEqual(@as(usize, 0), queued_count);
}
