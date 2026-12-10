//! HTTP 响应体的**明文**读取。
//!
//! Zig 的 HTTP 客户端默认声明 `accept-encoding: gzip, deflate`，服务器照办时
//! `Response.reader()` 交出的是压缩字节（文档原话 "If compressed body has been
//! negotiated this will return compressed bytes"）。整份读的调用点用 `readPlain`，
//! 边读边处理的用 `Decoder.reader`——两者都按响应协商到的 content-encoding
//! 解压，明文响应零开销。2026-12-10 RCA（TODO P51）：大模型网关压缩非流式
//! JSON 响应，`llm` 的非流式 `complete()`、`/config` 的模型列表、远程 MCP 都把
//! gzip 正文当明文解析过。
const std = @import("std");

/// 一次响应的解压状态：解压窗口按编码现配（与 `std.http.Client.fetch` 同一套
/// 写法），只在响应确实压缩时占内存。生命周期要盖住对它产出的 Reader 的全部
/// 读取。
pub const Decoder = struct {
    alloc: std.mem.Allocator,
    window: []u8 = &.{},
    transfer: [4096]u8 = undefined,
    decomp: std.http.Decompress = undefined,

    pub fn init(alloc: std.mem.Allocator, encoding: std.http.ContentEncoding) !Decoder {
        const window: []u8 = switch (encoding) {
            .identity => &.{},
            .zstd => try alloc.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try alloc.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        return .{ .alloc = alloc, .window = window };
    }

    pub fn deinit(self: *Decoder) void {
        if (self.window.len > 0) self.alloc.free(self.window);
        self.window = &.{};
    }

    /// 这份响应的明文 Reader（同 `Response.reader`：每份响应只许取一次）。
    pub fn reader(self: *Decoder, response: anytype) *std.Io.Reader {
        return response.readerDecompressing(&self.transfer, &self.decomp, self.window);
    }

    /// 整份读成明文，调用方释放。`limit` 计的是**解压后**的字节数。
    pub fn readAll(self: *Decoder, response: anytype, limit: std.Io.Limit) ![]u8 {
        return self.reader(response).allocRemaining(self.alloc, limit);
    }
};

/// 整份读成明文（一次性的 Decoder），调用方释放。
pub fn readPlain(alloc: std.mem.Allocator, response: anytype, limit: std.Io.Limit) ![]u8 {
    var dec = try Decoder.init(alloc, response.head.content_encoding);
    defer dec.deinit();
    return dec.readAll(response, limit);
}

// ── tests ───────────────────────────────────────────────────────────────
// 联网的两条（整份读 / 增量读）在 tests/agent_e2e.zig，借那里的 mock 网关。

test "http_body: Decoder allocates no window for identity and frees it for gzip" {
    var plain = try Decoder.init(std.testing.allocator, .identity);
    defer plain.deinit();
    try std.testing.expectEqual(@as(usize, 0), plain.window.len);
    var gz = try Decoder.init(std.testing.allocator, .gzip);
    defer gz.deinit();
    try std.testing.expect(gz.window.len > 0);
    try std.testing.expectError(error.UnsupportedCompressionMethod, Decoder.init(std.testing.allocator, .compress));
}
