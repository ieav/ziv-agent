//! 图片预处理（2026-12-16，TODO P63）：解码 → 透明底铺白 → 长边压到 MAX_EDGE
//! → JPEG。为什么要压：按 token 计费的模型一张大图很贵（Claude 按 w×h/750、
//! OpenAI 按瓦片），很多网关对 base64 体积也有上限；而 GLM-5.4 实测 64px 的图
//! 会看错、256px 以上稳定——所以下限不能太小，1568 是各家的推荐上限。
//!
//! 解码 / 编码走 stb（deps/stb/stb_ziv.h 门面，translate-c 绑定）；缩放是自己写的
//! 面积平均降采样（stb 的 resize 头已从 master 移走，且这里只需要缩小）。
const std = @import("std");
const c = @import("stb");
const provider = @import("../llm/provider.zig");

/// 当前模型收不收图（主线程按 switcher.imageSupport() 每批次前设置；工具在工作
/// 线程上读它）。false 时 FileRead 读图片按旧行为拒绝并说明原因。
var model_accepts_images = std.atomic.Value(bool).init(true);

pub fn setModelAcceptsImages(v: bool) void {
    model_accepts_images.store(v, .release);
}

pub fn modelAcceptsImages() bool {
    return model_accepts_images.load(.acquire);
}

/// 预处理后的长边上限（像素）。
pub const MAX_EDGE: usize = 1568;
pub const JPEG_QUALITY: c_int = 85;
/// 解码像素上限（8000×8000）：防一张巨图把内存吃光。
pub const MAX_DECODE_PIXELS: usize = 64_000_000;
/// 源文件上限（入口处先按字节数拒，解码前）。
pub const MAX_SOURCE_BYTES: usize = 10 * 1024 * 1024;

pub const Prepared = struct {
    /// JPEG 字节（alloc 持有）。
    data: []u8,
    width: u32,
    height: u32,

    pub fn block(self: Prepared, source: []const u8) provider.ImageBlock {
        return .{ .media_type = .jpeg, .data = self.data, .width = self.width, .height = self.height, .source = source };
    }
};

pub const PrepError = error{
    /// 解不出图（不是图片 / 损坏 / 格式不支持）。
    NotAnImage,
    TooLargePixels,
    EncodeFailed,
    OutOfMemory,
};

/// 把任意支持的图片字节预处理成 JPEG。
pub fn prepare(alloc: std.mem.Allocator, bytes: []const u8) PrepError!Prepared {
    var w: c_int = 0;
    var h: c_int = 0;
    var ch: c_int = 0;
    // desired_channels = 0：按文件本身的通道数（灰度 1、RGB 3、带 alpha 4）。
    const px = c.ziv_stbi_load(bytes.ptr, @intCast(bytes.len), &w, &h, &ch, 0) orelse return error.NotAnImage;
    defer c.ziv_stbi_free(px);
    if (w <= 0 or h <= 0) return error.NotAnImage;
    const sw: usize = @intCast(w);
    const sh: usize = @intCast(h);
    if (sw * sh > MAX_DECODE_PIXELS) return error.TooLargePixels;
    const nch: usize = if (ch <= 0) 3 else @intCast(ch);

    // 统一成 RGB；透明底铺白（PNG 截图的透明区域按白底，模型看到的和人眼一致）。
    const rgb = try alloc.alloc(u8, sw * sh * 3);
    defer alloc.free(rgb);
    var i: usize = 0;
    while (i < sw * sh) : (i += 1) {
        const p = i * nch;
        switch (nch) {
            1 => {
                rgb[i * 3] = px[p];
                rgb[i * 3 + 1] = px[p];
                rgb[i * 3 + 2] = px[p];
            },
            2 => {
                rgb[i * 3] = px[p];
                rgb[i * 3 + 1] = px[p];
                rgb[i * 3 + 2] = px[p];
            },
            4 => {
                const a: u32 = px[p + 3];
                rgb[i * 3] = @intCast((@as(u32, px[p]) * a + 255 * (255 - a)) / 255);
                rgb[i * 3 + 1] = @intCast((@as(u32, px[p + 1]) * a + 255 * (255 - a)) / 255);
                rgb[i * 3 + 2] = @intCast((@as(u32, px[p + 2]) * a + 255 * (255 - a)) / 255);
            },
            else => {
                rgb[i * 3] = px[p];
                rgb[i * 3 + 1] = px[p + 1];
                rgb[i * 3 + 2] = px[p + 2];
            },
        }
    }

    const edge = @max(sw, sh);
    var outw = sw;
    var outh = sh;
    var src: []const u8 = rgb;
    var scaled: ?[]u8 = null;
    defer if (scaled) |s| alloc.free(s);
    if (edge > MAX_EDGE) {
        outw = @max(1, sw * MAX_EDGE / edge);
        outh = @max(1, sh * MAX_EDGE / edge);
        // 四舍五入到整数像素，保持比例不差一行。
        if (sw * MAX_EDGE % edge * 2 >= edge and outw < MAX_EDGE) outw += 1;
        if (sh * MAX_EDGE % edge * 2 >= edge and outh < MAX_EDGE) outh += 1;
        scaled = try downscale(alloc, rgb, sw, sh, outw, outh);
        src = scaled.?;
    }

    var sink = Sink{ .aw = .init(alloc) };
    errdefer sink.aw.deinit();
    const ok = c.ziv_stbi_write_jpg(&sink, writeCb, @intCast(outw), @intCast(outh), 3, JPEG_QUALITY, src.ptr);
    if (ok == 0) return error.EncodeFailed;
    const data = try sink.aw.toOwnedSlice();
    return .{ .data = data, .width = @intCast(outw), .height = @intCast(outh) };
}

const Sink = struct { aw: std.Io.Writer.Allocating };

fn writeCb(ctx: ?*anyopaque, data: ?*anyopaque, len: c_int) callconv(.c) void {
    const s: *Sink = @ptrCast(@alignCast(ctx orelse return));
    const bytes: [*]const u8 = @ptrCast(data orelse return);
    s.aw.writer.writeAll(bytes[0..@intCast(len)]) catch {};
}

/// 面积平均降采样：目标像素取它覆盖的源矩形里所有像素的均值。
/// 源矩形按整数边界取（sx0 = x·sw/dw … sx1 = (x+1)·sw/dw，至少一行/列），
/// 边界上的半像素不做加权——对照片 / 截图足够，实现只有几十行。
pub fn downscale(alloc: std.mem.Allocator, rgb: []const u8, sw: usize, sh: usize, dw: usize, dh: usize) ![]u8 {
    const out = try alloc.alloc(u8, dw * dh * 3);
    errdefer alloc.free(out);
    var y: usize = 0;
    while (y < dh) : (y += 1) {
        const sy0 = y * sh / dh;
        const sy1 = @max(sy0 + 1, (y + 1) * sh / dh);
        var x: usize = 0;
        while (x < dw) : (x += 1) {
            const sx0 = x * sw / dw;
            const sx1 = @max(sx0 + 1, (x + 1) * sw / dw);
            var r: u64 = 0;
            var g: u64 = 0;
            var b: u64 = 0;
            var n: u64 = 0;
            var sy = sy0;
            while (sy < sy1) : (sy += 1) {
                var sx = sx0;
                while (sx < sx1) : (sx += 1) {
                    const p = (sy * sw + sx) * 3;
                    r += rgb[p];
                    g += rgb[p + 1];
                    b += rgb[p + 2];
                    n += 1;
                }
            }
            const q = (y * dw + x) * 3;
            out[q] = @intCast(r / n);
            out[q + 1] = @intCast(g / n);
            out[q + 2] = @intCast(b / n);
        }
    }
    return out;
}

// ── tests ──────────────────────────────────────────────────────────────────

/// 测试夹具：用「存储块」deflate 手搓一张 PNG（不需要压缩器）。其它模块的测试也用。
pub fn makePng(alloc: std.mem.Allocator, w: usize, h: usize, rgb: [3]u8) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    var y: usize = 0;
    while (y < h) : (y += 1) {
        try raw.append(alloc, 0); // filter: none
        var x: usize = 0;
        while (x < w) : (x += 1) try raw.appendSlice(alloc, &rgb);
    }
    var z: std.ArrayList(u8) = .empty;
    defer z.deinit(alloc);
    try z.appendSlice(alloc, &.{ 0x78, 0x01 }); // zlib header, no compression
    var off: usize = 0;
    const n = raw.items.len;
    while (true) {
        const remain = n - off;
        const take: usize = @min(remain, 65535);
        const final: u8 = if (off + take >= n) 1 else 0;
        try z.append(alloc, final); // BFINAL + BTYPE=00
        try z.append(alloc, @intCast(take & 0xff));
        try z.append(alloc, @intCast((take >> 8) & 0xff));
        try z.append(alloc, @intCast(~take & 0xff));
        try z.append(alloc, @intCast((~take >> 8) & 0xff));
        try z.appendSlice(alloc, raw.items[off .. off + take]);
        off += take;
        if (off >= n) break;
    }
    var a: u32 = 1;
    var bsum: u32 = 0;
    for (raw.items) |byte| {
        a = (a + byte) % 65521;
        bsum = (bsum + a) % 65521;
    }
    const adler = (bsum << 16) | a;
    var adler_be: [4]u8 = undefined;
    std.mem.writeInt(u32, &adler_be, adler, .big);
    try z.appendSlice(alloc, &adler_be);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, "\x89PNG\r\n\x1a\n");
    const chunk = struct {
        fn f(o: *std.ArrayList(u8), al: std.mem.Allocator, tag: []const u8, body: []const u8) !void {
            var lenb: [4]u8 = undefined;
            std.mem.writeInt(u32, &lenb, @intCast(body.len), .big);
            try o.appendSlice(al, &lenb);
            try o.appendSlice(al, tag);
            try o.appendSlice(al, body);
            var crc = std.hash.Crc32.init();
            crc.update(tag);
            crc.update(body);
            var crcb: [4]u8 = undefined;
            std.mem.writeInt(u32, &crcb, crc.final(), .big);
            try o.appendSlice(al, &crcb);
        }
    }.f;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, ihdr[4..8], @intCast(h), .big);
    ihdr[8] = 8; // bit depth
    ihdr[9] = 2; // color type: RGB
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    try chunk(&out, alloc, "IHDR", &ihdr);
    try chunk(&out, alloc, "IDAT", z.items);
    try chunk(&out, alloc, "IEND", "");
    return out.toOwnedSlice(alloc);
}

fn decodeDims(data: []const u8, w: *c_int, h: *c_int, px_out: *[3]u8) bool {
    var ch: c_int = 0;
    const px = c.ziv_stbi_load(data.ptr, @intCast(data.len), w, h, &ch, 3) orelse return false;
    defer c.ziv_stbi_free(px);
    const i = (@as(usize, @intCast(h.*)) / 2) * @as(usize, @intCast(w.*)) + @as(usize, @intCast(w.*)) / 2;
    px_out.* = .{ px[i * 3], px[i * 3 + 1], px[i * 3 + 2] };
    return true;
}

test "image_prep: a PNG becomes a JPEG of the same size; a wide PNG is scaled to the 1568 edge (2026-12-16)" {
    const alloc = std.testing.allocator;
    {
        const png = try makePng(alloc, 64, 32, .{ 220, 30, 30 });
        defer alloc.free(png);
        const prep = try prepare(alloc, png);
        defer alloc.free(prep.data);
        try std.testing.expectEqual(@as(u32, 64), prep.width);
        try std.testing.expectEqual(@as(u32, 32), prep.height);
        // 是 JPEG（FFD8 开头）、能再解回来、颜色还是红。
        try std.testing.expectEqual(@as(u8, 0xFF), prep.data[0]);
        try std.testing.expectEqual(@as(u8, 0xD8), prep.data[1]);
        var w: c_int = 0;
        var h: c_int = 0;
        var mid: [3]u8 = undefined;
        try std.testing.expect(decodeDims(prep.data, &w, &h, &mid));
        try std.testing.expectEqual(@as(c_int, 64), w);
        try std.testing.expect(mid[0] > 180 and mid[1] < 70 and mid[2] < 70);
    }
    {
        const png = try makePng(alloc, 3000, 2000, .{ 20, 20, 230 });
        defer alloc.free(png);
        const prep = try prepare(alloc, png);
        defer alloc.free(prep.data);
        try std.testing.expectEqual(@as(u32, 1568), prep.width);
        try std.testing.expectEqual(@as(u32, 1045), prep.height); // 2000×1568/3000 = 1045.3
        var w: c_int = 0;
        var h: c_int = 0;
        var mid: [3]u8 = undefined;
        try std.testing.expect(decodeDims(prep.data, &w, &h, &mid));
        try std.testing.expect(mid[2] > 180 and mid[0] < 60);
    }
    // 不是图片：解码失败如实报。
    try std.testing.expectError(error.NotAnImage, prepare(alloc, "hello, I am text"));
}

test "image_prep: downscale averages the covered area (box filter)" {
    const alloc = std.testing.allocator;
    // 2×2：左红右蓝 → 1×1 应是 (120,20,120) 附近（(230+10)/2）。
    const src = [_]u8{ 230, 10, 10, 10, 10, 230, 230, 10, 10, 10, 10, 230 };
    const out = try downscale(alloc, &src, 2, 2, 1, 1);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(u8, 120), out[0]);
    try std.testing.expectEqual(@as(u8, 10), out[1]);
    try std.testing.expectEqual(@as(u8, 120), out[2]);
}

test "ImageMediaType.fromPath: suffixes, case-insensitive, unknown" {
    try std.testing.expectEqual(@as(?provider.ImageMediaType, .png), provider.ImageMediaType.fromPath("/a/b/shot.PNG"));
    try std.testing.expectEqual(@as(?provider.ImageMediaType, .jpeg), provider.ImageMediaType.fromPath("photo.jpeg"));
    try std.testing.expectEqual(@as(?provider.ImageMediaType, .webp), provider.ImageMediaType.fromPath("x.webp"));
    try std.testing.expectEqual(@as(?provider.ImageMediaType, null), provider.ImageMediaType.fromPath("notes.txt"));
    try std.testing.expectEqual(@as(?provider.ImageMediaType, null), provider.ImageMediaType.fromPath("png"));
}
