/// Formatting utilities — numbers, tokens, costs, durations.
const std = @import("std");
const uwidth = @import("uwidth.zig");

/// Format a byte count as human-readable (e.g., "1.5 MB").
/// Caller owns the returned slice.
pub fn formatBytes(allocator: std.mem.Allocator, bytes: u64) ![]u8 {
    if (bytes < 1024) return allocator.print("{d} B", .{bytes});
    if (bytes < 1024 * 1024) return allocator.print("{d:.1} KB", .{@as(f64, @floatFromInt(bytes)) / 1024.0});
    if (bytes < 1024 * 1024 * 1024) return allocator.print("{d:.1} MB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0)});
    return allocator.print("{d:.1} GB", .{@as(f64, @floatFromInt(bytes)) / (1024.0 * 1024.0 * 1024.0)});
}

/// Format a token count with comma separators (e.g., "1,234,567").
/// Caller owns the returned slice.
pub fn formatTokens(allocator: std.mem.Allocator, tokens: u32) ![]u8 {
    return allocator.print("{d}", .{tokens});
}

/// Format a cost in USD (e.g., "$0.0423").
/// Caller owns the returned slice.
pub fn formatCost(allocator: std.mem.Allocator, cost_usd: f64) ![]u8 {
    return allocator.print("${d:.4}", .{cost_usd});
}

/// Format duration in milliseconds as human-readable (same tiers as
/// util/time.writeElapsed — that function is the single source of truth).
/// Caller owns the returned slice.
pub fn formatDuration(allocator: std.mem.Allocator, ms: i64) ![]u8 {
    const time_mod = @import("time.zig");
    var buf: [32]u8 = undefined;
    return allocator.dupe(u8, time_mod.writeElapsed(&buf, ms, .precise));
}

/// Compact token count for status rows: 868 -> "868", 12640 -> "12.6K",
/// 45143 -> "45.1K", 234567 -> "235K", 1234567 -> "1.2M". Zero-alloc.
pub fn writeCompactTokens(buf: []u8, n: u64) []const u8 {
    if (n < 1000) return std.mem.print(buf, "{d}", .{n}) catch buf[0..0];
    if (n < 1_000_000) {
        if (n < 100_000) {
            const k = @as(f64, @floatFromInt(n)) / 1000.0;
            return std.mem.print(buf, "{d:.1}K", .{k}) catch buf[0..0];
        }
        return std.mem.print(buf, "{d}K", .{n / 1000}) catch buf[0..0];
    }
    return std.mem.print(buf, "{d:.1}M", .{@as(f64, @floatFromInt(n)) / 1_000_000.0}) catch buf[0..0];
}

/// Format a percentage with one decimal place.
/// Caller owns the returned slice.
pub fn formatPercent(allocator: std.mem.Allocator, value: f64) ![]u8 {
    return allocator.print("{d:.1}%", .{value * 100.0});
}

/// Spinner frames for status rows (2026-12-09): the elapsed-seconds counter
/// updates but the TEXT stays identical, which reads as frozen at a glance.
/// A rotating braille frame makes aliveness unmistakable. Zero-alloc, pure
/// function of the caller's tick counter (stream tick_n / wait slices /
/// tool-phase refresh count) — cadence stays on the existing 100–500ms
/// throttles because regionStatus redraws the whole editor block.
const SPINNER_FRAMES = "⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏"; // 10 frames × 3 UTF-8 bytes

pub fn spinnerFrame(n: usize) []const u8 {
    const i = (n % 10) * 3;
    return SPINNER_FRAMES[i .. i + 3];
}

test "formatBytes" {
    const alloc = std.testing.allocator;
    const b1 = try formatBytes(alloc, 500);
    defer alloc.free(b1);
    try std.testing.expectEqualStrings("500 B", b1);

    const b2 = try formatBytes(alloc, 1536);
    defer alloc.free(b2);
    try std.testing.expectEqualStrings("1.5 KB", b2);
}

test "formatDuration" {
    const alloc = std.testing.allocator;
    const d1 = try formatDuration(alloc, 500);
    defer alloc.free(d1);
    try std.testing.expectEqualStrings("500ms", d1);

    const d2 = try formatDuration(alloc, 2500);
    defer alloc.free(d2);
    try std.testing.expectEqualStrings("2.5s", d2);
}

test "formatDuration tiers and compact tokens" {
    const alloc = std.testing.allocator;
    const d = try formatDuration(alloc, 4_830_000);
    defer alloc.free(d);
    try std.testing.expectEqualStrings("1h 20min 30s", d);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("868", writeCompactTokens(&buf, 868));
    try std.testing.expectEqualStrings("12.6K", writeCompactTokens(&buf, 12_640));
    try std.testing.expectEqualStrings("234K", writeCompactTokens(&buf, 234_567)); // 截断，不四舍五入
    try std.testing.expectEqualStrings("1.2M", writeCompactTokens(&buf, 1_234_567));
}

/// Display width of a UTF-8 string — utf8proc 码点级 Unicode 表
/// （2026-11-10 起：歧义宽度 —±× 等按 1 列，与终端渲染一致；旧首字节
/// 分类把所有 3 字节当 2 列，CJK 文本外的表格必歪）。控制符按 0。
pub fn displayWidth(s: []const u8) usize {
    var w: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            i += 1;
            continue;
        };
        if (i + len > s.len) break;
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            i += len;
            continue;
        };
        if (cp >= 0x20) w += uwidth.charWidth(cp);
        i += len;
    }
    return w;
}

/// Write `s`, then pad with spaces up to `width` DISPLAY columns (no
/// truncation — an over-wide cell just pushes the column).
pub fn writePadded(writer: *std.Io.Writer, s: []const u8, width: usize) !void {
    try writer.writeAll(s);
    const pad = width -| displayWidth(s);
    for (0..pad) |_| try writer.writeByte(' ');
}

test "displayWidth counts CJK as double columns" {
    try std.testing.expectEqual(@as(usize, 3), displayWidth("abc"));
    try std.testing.expectEqual(@as(usize, 8), displayWidth("中文abcd")); // 2+2+4
}
