//! @文件引用（M7/T7.1，2026-11-19）：输入行里的 `@path[:a[-b]]` token
//! 在 REPL 层展开——文件内容（行域可选；≤200 行/16 KiB 截断）作为随行
//! `<system-reminder>` user 消息注入（与 attachment 通知同语义：不触发
//! 回合）。扫描放 REPL 而非 lineinput——编辑器无 fs 意识，且 auto_submit
//! 排队路径也要覆盖（都在 readLine 返回之后、消息入史之前这一拍）。
//! @ 引用是只读喂料，与 FileRead 同级不设询问（CC 同款）。

const std = @import("std");
const llm = @import("../llm/mod.zig");
const image_prep = @import("image_prep.zig");

pub const MAX_LINES: usize = 200;
pub const MAX_BYTES: usize = 16 * 1024;

pub const AtRef = struct {
    path: []const u8, // owned（alloc）
    start: usize = 1, // 1-based 含端
    end: usize = 0, // 0 = 至文件末尾
};

/// 纯扫描：空白分隔 token，@ 开头（`@@` 整体忽略——邮箱/装饰性）；
/// 语法 `@path`、`@path:10`、`@path:10-50`（end<start 交换；负数/垃圾
/// 后缀 → 降级为整文件）。路径不可为空。
pub fn scan(alloc: std.mem.Allocator, text: []const u8) ![]AtRef {
    var refs = std.ArrayList(AtRef).empty;
    errdefer refs.deinit(alloc);
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |tok| {
        if (tok.len < 2 or tok[0] != '@') continue;
        if (tok[1] == '@') continue;
        const body = tok[1..];
        // 行域：第一个 ':' 之后（Windows 盘符路径在这个工具语境不常见，
        // 取首个冒号——与 CC @file:10-50 语法一致）。
        var path = body;
        var start: usize = 1;
        var end: usize = 0;
        if (std.mem.indexOfScalar(u8, body, ':')) |ci| {
            path = body[0..ci];
            const range = body[ci + 1 ..];
            var rit = std.mem.splitSequence(u8, range, "-");
            const a = rit.next() orelse "";
            const b = rit.next();
            if (std.fmt.parseInt(usize, a, 10)) |n| {
                start = if (n == 0) 1 else n;
            } else |_| {
                // 垃圾行域：降级整文件（path 已切好）
            }
            if (b) |bs| {
                if (bs.len > 0) {
                    if (std.fmt.parseInt(usize, bs, 10)) |n| end = n else |_| {}
                }
            }
            if (end != 0 and end < start) {
                const t = start;
                start = end;
                end = t;
            }
        }
        if (path.len == 0) continue;
        try refs.append(alloc, .{ .path = try alloc.dupe(u8, path), .start = start, .end = end });
    }
    return refs.toOwnedSlice(alloc);
}

/// 一次展开的结果（2026-12-16，TODO P63）：文本帧照旧是一帧 system-reminder；
/// 图片 ref（.png/.jpg/.gif/.webp）不走文本通道——解码压缩成 JPEG 放进
/// `images`，由调用方作为提问消息的兄弟块入史。两者都 alloc 持有。
pub const Rendered = struct {
    text: ?[]u8 = null,
    images: []llm.provider.ImageBlock = &.{},
    /// 给人看的一行一张图（"shot.png 1024×768 → JPEG 120 KB"），alloc 持有。
    notes: [][]const u8 = &.{},

    /// 调用方用：文本 / 说明释放，**图的字节不动**（已移交 history 或由调用方处理）。
    pub fn deinit(self: Rendered, alloc: std.mem.Allocator) void {
        if (self.text) |t| alloc.free(t);
        for (self.notes) |n| alloc.free(n);
        if (self.notes.len > 0) alloc.free(self.notes);
        if (self.images.len > 0) alloc.free(self.images);
    }

    /// 错误路径用：连图的字节一起释放。
    fn deinitAll(self: Rendered, alloc: std.mem.Allocator) void {
        for (self.images) |img| {
            alloc.free(img.data);
            if (img.source.len > 0) alloc.free(img.source);
        }
        self.deinit(alloc);
    }
};

/// 读取并合并渲染全部 ref 为单帧 system-reminder 文本（null = 无 ref）。
/// 读不动的 ref 标注错误行，不中断其余。返回文本 alloc 持有（调用方
/// 随消息入史后移交 history；refs 的 path 由本函数释放）。
pub fn renderRefs(alloc: std.mem.Allocator, io: std.Io, input_text: []const u8) ?[]u8 {
    var r = renderRefsEx(alloc, io, input_text, false) orelse return null;
    defer r.deinit(alloc);
    return alloc.dupe(u8, r.text orelse return null) catch null;
}

/// `allow_images`：模型支持图片时为 true；否则图片 ref 只在 reminder 里标注
/// 「当前模型不支持图片，已跳过」，不产出 image 块。
pub fn renderRefsEx(alloc: std.mem.Allocator, io: std.Io, input_text: []const u8, allow_images: bool) ?Rendered {
    return renderRefsExImpl(alloc, io, input_text, allow_images) catch null;
}

/// 实现都在错误路径上释放已分配的图 / 说明 / 文本（errdefer）——2026-12-16 审查：
/// 此前图片已 append 进列表后，后面几处 `catch return null` 把它们漏掉了（只在
/// 内存不足时发生）。任何一步失败 → 整份丢弃、返回 null（调用方按"没有 ref"处理）。
fn renderRefsExImpl(alloc: std.mem.Allocator, io: std.Io, input_text: []const u8, allow_images: bool) !?Rendered {
    const refs = scan(alloc, input_text) catch return null;
    defer {
        for (refs) |r| alloc.free(r.path);
        alloc.free(refs);
    }
    if (refs.len == 0) return null;

    var rendered = Rendered{};
    errdefer rendered.deinitAll(alloc);
    var images: std.ArrayList(llm.provider.ImageBlock) = .empty;
    defer images.deinit(alloc);
    var notes: std.ArrayList([]const u8) = .empty;
    defer notes.deinit(alloc);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("<system-reminder>\n");
    for (refs) |r| {
        if (llm.provider.ImageMediaType.fromPath(r.path) != null) {
            renderImage(alloc, io, w, r, allow_images, &images, &notes) catch {
                try w.print("<image {s}: 读取失败，已跳过>\n", .{r.path});
            };
            continue;
        }
        renderOne(alloc, io, w, r) catch |err| {
            // 复审 🟢7：「太大」不是「读不动」——分型标注，模型才知道
            // 该改行域（@path:1-100）而不是放弃这个文件。
            if (err == error.FileTooLarge) {
                try w.print("<file {s}: 文件过大（≥{d} KiB 读取上限），已跳过——可指定行域重试，如 @{s}:1-100>\n", .{ r.path, 4 * MAX_BYTES / 1024, r.path });
            } else if (err == error.NotRegularFile) {
                // F1：管道/设备/目录不 open——open/read 可无限阻塞。
                try w.print("<file {s}: 非常规文件（管道/设备/目录），@ 引用不支持，已跳过>\n", .{r.path});
            } else {
                try w.print("<file {s}: 读取失败，已跳过>\n", .{r.path});
            }
        };
    }
    try w.writeAll("</system-reminder>");
    // 所有权移交：先接住列表（toOwnedSlice 失败时列表仍由 defer 释放内容），
    // 再置空本地变量，让 defer 不碰已移交的内存。
    rendered.images = try images.toOwnedSlice(alloc);
    rendered.notes = try notes.toOwnedSlice(alloc);
    rendered.text = try alloc.dupe(u8, w.buffered());
    return rendered;
}

/// 图片 ref：常规文件 + 源文件上限 + 预处理（解码 / 缩放 / JPEG）→ ImageBlock。
/// reminder 里留一行说明，让模型知道紧接着有图；`notes` 是给人看的。
fn renderImage(alloc: std.mem.Allocator, io: std.Io, w: *std.Io.Writer, r: AtRef, allow_images: bool, images: *std.ArrayList(llm.provider.ImageBlock), notes: *std.ArrayList([]const u8)) !void {
    if (!allow_images) {
        try w.print("<image {s}: 当前模型不支持图片，已跳过>\n", .{r.path});
        return;
    }
    const st = try std.Io.Dir.cwd().statFile(io, r.path, .{});
    if (st.kind != .file) return error.NotRegularFile;
    if (st.size > image_prep.MAX_SOURCE_BYTES) {
        try w.print("<image {s}: 文件过大（{d} MB，上限 {d} MB），已跳过>\n", .{ r.path, st.size / (1024 * 1024), image_prep.MAX_SOURCE_BYTES / (1024 * 1024) });
        return;
    }
    const bytes = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, r.path, alloc, .limited(image_prep.MAX_SOURCE_BYTES)) catch return error.ReadFailed;
    defer alloc.free(bytes);
    const prep = image_prep.prepare(alloc, bytes) catch |err| {
        const why: []const u8 = switch (err) {
            error.NotAnImage => "不是可解码的图片",
            error.TooLargePixels => "像素超过 8000×8000",
            error.EncodeFailed => "转码失败",
            else => "处理失败",
        };
        try w.print("<image {s}: {s}，已跳过>\n", .{ r.path, why });
        return;
    };
    const source = try alloc.dupe(u8, r.path);
    images.append(alloc, .{ .media_type = .jpeg, .data = prep.data, .width = prep.width, .height = prep.height, .source = source }) catch {
        alloc.free(prep.data);
        alloc.free(source);
        return error.OutOfMemory;
    };
    try w.print("<image {s}: 已附带（{d}×{d}，JPEG {d} KB），紧随本帧>\n", .{ r.path, prep.width, prep.height, prep.data.len / 1024 });
    notes.append(alloc, alloc.print("{s} {d}×{d} → JPEG {d} KB", .{ r.path, prep.width, prep.height, prep.data.len / 1024 }) catch return error.OutOfMemory) catch return error.OutOfMemory;
}

fn renderOne(alloc: std.mem.Allocator, io: std.Io, w: *std.Io.Writer, r: AtRef) !void {
    // F1（2026-11-20 RCA）：stat 先行——FIFO 无写者时 openFile 阻塞等写
    // 端、字符设备（/dev/stdin 等）read 等输入，主线程假死在消息派发
    // 前。非常规文件一律不 open，标注跳过。symlink 经 statFile 跟随后
    // 按目标判（指向管道的链接同样拦下）。
    const st = try std.Io.Dir.cwd().statFile(io, r.path, .{});
    if (st.kind != .file) return error.NotRegularFile;
    const text = std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, r.path, alloc, .limited(4 * MAX_BYTES)) catch |read_err| {
        // StreamTooLong 单列（.limited 语义：达到/超过上限即抛）——
        // 上层据此标注「文件过大」而非误导性的「读取失败」。
        if (read_err == error.StreamTooLong) return error.FileTooLarge;
        return read_err;
    };
    defer alloc.free(text);

    // 行切分 + 行域过滤 + 双帽截断（行数与字节，先截后写——头部标注
    // 反映最终展示量）。
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(alloc);
    var truncated = false;
    {
        var it = std.mem.splitScalar(u8, text, '\n');
        var idx: usize = 0;
        var total: usize = 0;
        while (it.next()) |line| {
            idx += 1;
            if (idx < r.start) continue;
            if (r.end != 0 and idx > r.end) break;
            if (lines.items.len >= MAX_LINES or total + line.len > MAX_BYTES) {
                truncated = true;
                break;
            }
            total += line.len;
            try lines.append(alloc, line);
        }
    }

    try w.print("<file {s}", .{r.path});
    if (r.start > 1 or r.end != 0) {
        try w.print(" lines {d}", .{r.start});
        if (r.end != 0) try w.print("-{d}", .{r.end}) else try w.print("-", .{});
    }
    try w.print(" ({d} lines shown", .{lines.items.len});
    if (truncated) try w.print(", truncated at {d} lines/{d} KiB cap", .{ lines.items.len, MAX_BYTES / 1024 });
    try w.writeAll("):\n");
    for (lines.items) |l| try w.print("{s}\n", .{l});
}

test "T7.1 scan: plain, line ranges, swap, degrade, ignores @@ and bare @" {
    const alloc = std.testing.allocator;
    const refs = try scan(alloc, "look at @src/a.zig and @b.md:10 plus @c.txt:50-20");
    defer {
        for (refs) |r| alloc.free(r.path);
        alloc.free(refs);
    }
    try std.testing.expectEqual(@as(usize, 3), refs.len);
    try std.testing.expectEqualStrings("src/a.zig", refs[0].path);
    try std.testing.expectEqual(@as(usize, 1), refs[0].start);
    try std.testing.expectEqual(@as(usize, 0), refs[0].end);
    try std.testing.expectEqualStrings("b.md", refs[1].path);
    try std.testing.expectEqual(@as(usize, 10), refs[1].start);
    try std.testing.expectEqual(@as(usize, 0), refs[1].end); // 开区间 → 至末尾
    try std.testing.expectEqualStrings("c.txt", refs[2].path);
    try std.testing.expectEqual(@as(usize, 20), refs[2].start); // 交换
    try std.testing.expectEqual(@as(usize, 50), refs[2].end);

    const none = try scan(alloc, "no refs here @@decorative @");
    defer {
        for (none) |r| alloc.free(r.path);
        alloc.free(none);
    }
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "T7.1 renderRefs: missing file degrades to note, no refs → null" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    try std.testing.expect(renderRefs(alloc, io, "plain text") == null);
    const frame = renderRefs(alloc, io, "see @/definitely/not/a/file.zig") orelse return error.NoFrame;
    defer alloc.free(frame);
    try std.testing.expect(std.mem.indexOf(u8, frame, "<system-reminder>") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame, "读取失败") != null);

    // 复审 🟢7：≥64 KiB 的文件标注「文件过大」（StreamTooLong 分型），
    // 不再误报「读取失败」；并给出行域重试提示。
    const big_path = ".zig-cache/t71-scratch/big.txt";
    const big = try alloc.alloc(u8, 4 * MAX_BYTES + 1);
    defer alloc.free(big);
    @memset(big, 'x');
    // 先建目录：CI 上构建缓存不在 agent/.zig-cache（在仓库根），此前对不存在的目录写文件
    // 直接 FileNotFound → TestSetup（Linux 首跑 2026-12-30）。
    std.Io.Dir.cwd().createDirPath(io, ".zig-cache/t71-scratch") catch return error.TestSetup;
    defer std.Io.Dir.cwd().deleteTree(io, ".zig-cache/t71-scratch") catch {};
    std.Io.Dir.writeFile(std.Io.Dir.cwd(), io, .{ .sub_path = big_path, .data = big }) catch return error.TestSetup;
    const big_ref = try alloc.print("see @{s}", .{big_path});
    defer alloc.free(big_ref);
    const frame2 = renderRefs(alloc, io, big_ref) orelse return error.NoFrame;
    defer alloc.free(frame2);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "文件过大") != null);
    try std.testing.expect(std.mem.indexOf(u8, frame2, "读取失败") == null);

    // F1：非常规文件（字符设备/FIFO/目录）stat 先行拦截，不 open——
    // open/read 会无限阻塞。/dev/null 是现成的 character_device。
    const frame3 = renderRefs(alloc, io, "see @/dev/null") orelse return error.NoFrame;
    defer alloc.free(frame3);
    try std.testing.expect(std.mem.indexOf(u8, frame3, "非常规文件") != null);
    // 目录同样拦下（不依赖 openFile 的 IsDir 错误路径）
    const frame4 = renderRefs(alloc, io, "see @/tmp") orelse return error.NoFrame;
    defer alloc.free(frame4);
    try std.testing.expect(std.mem.indexOf(u8, frame4, "非常规文件") != null);
}

test "at_ref: an image ref becomes an image block (or a skip line when the model can't see images) (2026-12-16)" {
    const alloc = std.testing.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const path = "/tmp/ziv_atref_image_test.png";
    const png = try image_prep.makePng(alloc, 100, 50, .{ 200, 40, 40 });
    defer alloc.free(png);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = png });
    defer std.Io.Dir.cwd().deleteFile(io, path) catch {};

    var r = (renderRefsEx(alloc, io, "look at @" ++ path ++ " please", true)) orelse return error.NoRender;
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r.images.len);
    try std.testing.expectEqual(@as(u32, 100), r.images[0].width);
    try std.testing.expectEqual(@as(u32, 50), r.images[0].height);
    try std.testing.expectEqual(llm.provider.ImageMediaType.jpeg, r.images[0].media_type);
    try std.testing.expect(std.mem.indexOf(u8, r.text.?, "已附带（100×50") != null);
    try std.testing.expectEqual(@as(usize, 1), r.notes.len);
    for (r.images) |img| {
        alloc.free(img.data);
        alloc.free(img.source);
    }
    // 模型不支持图片：不产 image，reminder 里说明。
    var r2 = (renderRefsEx(alloc, io, "look at @" ++ path, false)) orelse return error.NoRender;
    defer r2.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), r2.images.len);
    try std.testing.expect(std.mem.indexOf(u8, r2.text.?, "当前模型不支持图片") != null);
    // 后缀是图片、内容不是：如实说。
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "definitely not an image" });
    var r3 = (renderRefsEx(alloc, io, "@" ++ path, true)) orelse return error.NoRender;
    defer r3.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), r3.images.len);
    try std.testing.expect(std.mem.indexOf(u8, r3.text.?, "不是可解码的图片") != null);
    // 老接口：只要文本帧，行为不变。
    try std.testing.expect(renderRefs(alloc, io, "no refs here") == null);
}
