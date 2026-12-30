/// Agent-dispatch E2E (T6.4 default-on re-validation) — real HTTP against
/// a mock gateway on 127.0.0.1, exercising the exact machinery behind the
/// 2026-10-30 intermittent hang (TODO P38): worker threads, per-worker
/// private providers + Io, watchdog-armed requests, fail-fast retry, and
/// the merge report. Two scenarios:
///
///   1. happy — two tasks fan out concurrently, each subagent completes in
///      one round trip, the merge contains both reports, bounded time;
///   2. stall — the gateway accepts the request and NEVER answers (the P38
///      failure mode). The per-request watchdog — shortened via
///      ZIV_LLM_TIMEOUT_MS for the test, restored afterwards — kills the
///      socket, the subagent fails, the fail-fast retry fails, and the
///      dispatch STILL returns merged output in bounded time. An agent-tool
///      turn can no longer hang the session.
///
/// Dispatch allocations use smp_allocator (production shape): worker /
/// provider plumbing is process-lifetime and never released, which the
/// testing allocator would flag as a leak. (The subagent loop itself frees
/// what it owns when a run finishes — since 2026-12-12.)
const std = @import("std");
const runtime_registry = @import("../tools/runtime_registry.zig");
const registry = @import("../tools/registry.zig");
const agent_dispatch = @import("../tools/agent_dispatch.zig");
const time_mod = @import("../util/time.zig");

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;

// ── mock gateway ─────────────────────────────────────────────────────

const MockMode = enum { happy, stall, fail, happy_ka, truncate_once, truncate_always, slow_ok, gzip_json, not_json, gzip_models, gzip_sse, tool_then_text, write_then_text, bashtouch_then_text };

const MockServer = struct {
    mode: MockMode,
    /// 0 until the accept thread has bound a listener; the test spins on it.
    port: u16 = 0,
    running: std.atomic.Value(bool) = std.atomic.Value(bool).init(true),
    served: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    /// 监听窗口的起点（往上一个端口一个端口试）。前一个测试的 listener 在
    /// `running` 翻转之后还可能活到下一次 accept 返回；macOS 上 SO_REUSEADDR
    /// 允许两个 listener 绑同一个端口，后来的连接会落到**先绑**的那个上——
    /// 不想被前一个测试的残留截胡，就换一个窗口。
    port_base: u16 = 18810,
    /// 最近一次收到的请求（头 + 体）。给"请求里带没带某段内容"的断言用——
    /// 只在**只有一发在飞**的场景里读（同步档提取一发一个连接）。
    last_request: [64 * 1024]u8 = undefined,
    last_request_len: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    /// accept 线程已 deinit listener（2026-12-30）：mockStop 等它，端口在下一个测试
    /// 绑之前一定空闲——Zig 0.17 的 reuse_address 在 POSIX 上同时设 SO_REUSEPORT，
    /// Linux 上残留 listener 会和下一个同窗口的 server **共享端口并分流连接**。
    closed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
};

/// Fixed port window with probing — std.Io.net has no getsockname helper
/// for a bound port, so we walk a small window until one listens.
fn listenOnSomePort(io: std.Io, base: u16) !struct { server: std.Io.net.Server, port: u16 } {
    var port: u16 = base;
    while (port < base + 16) : (port += 1) {
        const addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);
        if (addr.listen(io, .{ .reuse_address = true })) |s| {
            return .{ .server = s, .port = port };
        } else |e| switch (e) {
            error.AddressInUse => continue,
            else => return e,
        }
    }
    return error.AddressInUse;
}

/// Non-streaming chat completion body the ziv openai provider parses.
const happy_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":"MOCK_SUBAGENT_OK"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}
;

/// `{"data":[{"id":"m-gzip"}]}` 的 gzip 压缩体——/models 列表的形态。
const gzip_models_body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\xab\x56\x4a\x49\x2c\x49\x54\xb2\x8a\xae\x56\xca\x4c\x51\xb2\x52\xca\xd5\x4d\xaf\xca\x2c\x50\xaa\x8d\xad\x05\x00\x7c\x53\xe0\x29\x1a\x00\x00\x00";

/// 一段 SSE 流（正文 MOCK_STREAM_OK + 收尾 + [DONE]）的 gzip 压缩体。
const gzip_sse_body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\x8d\x8e\xb1\x0a\xc2\x30\x14\x45\xf7\x7c\x85\xbc\x39\x83\xd5\x2d\x9b\x68\xa7\x52\x0b\xea\x56\x4a\x08\xcd\xd3\x06\xdb\xbc\xd0\x3c\x41\x28\xf9\x77\xe3\x52\x57\xd7\x7b\x2f\xe7\x5c\x6b\xd8\xa8\xcd\x02\xfd\x40\xae\xc7\x08\xaa\x5d\xc0\x79\x8b\x6f\x50\x5b\x09\x16\x47\x36\xa0\x72\x4d\x9e\xd1\x33\x28\xa8\x9b\x63\xa5\xaf\xb7\x4b\x79\xa8\x75\x53\x41\x4a\x5d\x12\xc2\xfe\x45\x49\x12\xee\xce\xbb\x38\xe8\x19\x4d\x24\x9f\x69\x91\x29\x40\xea\x24\xbc\xa2\x79\xe0\xd7\x14\x66\x9a\x02\x6b\xa6\x27\xfa\x0c\x2a\x0a\x99\xe5\x53\x18\x91\x1d\xf9\x35\xde\x49\x60\x62\x33\xfe\x76\xfb\xb4\xfe\x68\x4f\xcd\xb9\xec\x84\xf8\x00\x24\x2e\x25\xb4\xdc\x00\x00\x00";

/// happy_body 的 gzip 压缩体（2026-12-10 RCA 的网关形态：非流式 JSON 响应带
/// `Content-Encoding: gzip`——大模型网关自 2026-11-13 起如此，ziv 的非流式
/// `complete()` 把它当明文解析，记忆提取 / 提炼压缩 / 子代理静默失效）。
const gzip_body = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x13\x45\x8d\x31\x0b\xc2\x30\x14\x84\xff\xcb\xcd\x19\xec\xa4\x64\x53\x11\x87\xa2\x1d\xd4\x49\x24\x84\x36\xda\x60\x93\x17\xfa\x9e\x20\x94\xfc\x77\xd3\x41\x9d\xee\x38\xbe\xbb\x9b\xe0\x3b\x68\x04\x6a\x9f\x50\x68\x7b\xf2\xad\x63\xe8\xeb\x04\x1f\x3b\xf7\x86\x5e\x28\x04\xc7\x6c\x1f\x0e\x7a\xc2\x48\x43\x51\x58\x66\xcf\x62\xa3\xcc\x1d\x8a\xe2\x8a\xd3\x38\x34\xdb\xda\x9c\x2e\x9b\xf5\x7e\x77\x3c\x9b\xa6\x46\x56\xb8\xfb\xe8\xb9\x37\xa3\xb3\x4c\xb1\x30\x2c\x94\x90\x6f\x0a\xaf\xef\x64\x1a\x29\x24\x31\x42\x4f\x17\xcb\x73\x55\xcd\x93\x21\x0d\x4e\x3c\xc5\x5f\xbc\x54\x10\x12\x3b\xfc\xb9\x55\xce\x1f\xd4\xa5\x33\x13\xbd\x00\x00\x00";

/// Serve connections until `running` flips. The request is always READ
/// inline under the accept thread's own Io (never shared cross-thread —
/// see agent_dispatch.ProviderStorage for why); happy responses are also
/// written inline (each subagent blocks on its own response, the kernel
/// backlog holds the rest). Stall connections are handed to a DETACHED
/// parker thread so the accept loop stays free for the retry's second
/// connection (parking inline dead-balls the backlog and the test's
/// served-count).
fn mockServe(server: *MockServer) void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var listener = listenOnSomePort(io, server.port_base) catch return;
    server.port = listener.port; // published before the accept loop starts
    while (server.running.load(.acquire)) {
        const stream = listener.server.accept(io) catch break; // listener closed → exit
        // mockStop 的唤醒连接：不再读、不再答——此前残留 server 会用它**旧 mode** 多答
        // 一发，被同窗口的下一个测试收到（Linux CI 的交叉串线）。
        if (!server.running.load(.acquire)) {
            stream.close(io);
            break;
        }
        if (!readRequest(stream, io, server)) {
            stream.close(io);
            continue;
        }
        _ = server.served.fetchAdd(1, .monotonic);
        // 连接时间线(#9 观测):间隔可判归属(1.5s=watchdog / 1s+1.5s=backoff)
        if (server.mode == .stall) {
            std.debug.print("[stall-mock] conn #{d} t={d}ms\n", .{ server.served.load(.monotonic), time_mod.nowMillis() });
        }
        switch (server.mode) {
            // 200 + 压缩正文 / 200 + 不是补全的正文（2026-12-10 RCA 的两种
            // 「状态码正常、正文没法用」）。
            .gzip_json, .not_json, .gzip_models, .gzip_sse => {
                const gz = server.mode != .not_json;
                const body: []const u8 = switch (server.mode) {
                    .gzip_sse => gzip_sse_body,
                    .gzip_models => gzip_models_body,
                    .gzip_json => gzip_body,
                    else => "<html>upstream routed the request elsewhere</html>",
                };
                var rsp: [320]u8 = undefined;
                const ctype = if (server.mode == .gzip_sse) "text/event-stream" else "application/json";
                const head = std.mem.print(&rsp, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ ctype, if (gz) "Content-Encoding: gzip\r\n" else "", body.len }) catch return;
                writeAll(stream, io, head);
                writeAll(stream, io, body);
                stream.close(io);
            },
            .happy, .truncate_once, .truncate_always, .tool_then_text, .write_then_text, .bashtouch_then_text => {
                writeResponse(stream, io, server.mode, server.served.load(.monotonic));
                stream.close(io);
            },
            // 死线过了才回：同步档已经超时退兜底，线程却还会收尾——被弃提取
            // 的回收路径（第三轮复审 I-1）。
            .slow_ok => {
                time_mod.sleepMs(1500);
                writeResponse(stream, io, server.mode, 0);
                stream.close(io);
            },
            // 2026-11-20 段错误回归：HTTP/1.1 默认 keep-alive（不回
            // Connection: close、不关流）→ 客户端把连接**还进池子**——
            // 池节点持有 `client: *Client` 反向指针，provider 按值拷贝/
            // 搬移即悬垂。退役回归测试依赖这个形态。
            .happy_ka => {
                var rsp: [256]u8 = undefined;
                const head = std.mem.print(&rsp, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{happy_body.len}) catch return;
                writeAll(stream, io, head);
                writeAll(stream, io, happy_body);
                // 不 close：连接保活，客户端还池
            },
            .fail => {
                // T4.1 breaker leg: immediate 500 — the openai provider
                // maps non-2xx to an error, compactHistoryKeep swallows it
                // and reports to the summary breaker.
                writeAll(stream, io, "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                stream.close(io);
            },
            .stall => {
                // spawn 失败曾走 close → 客户端 reset → provider 死池重试
                // 误触 → served=3 间歇失败(#9)。重试三次;仍败才 inline
                // park 兜底(占住 accept,后续连接排队,日志留痕)。
                var t: ?std.Thread = null;
                var attempt: usize = 0;
                while (attempt < 3) : (attempt += 1) {
                    t = std.Thread.spawn(.{}, stallParker, .{ server, stream }) catch null;
                    if (t != null) break;
                    time_mod.sleepMs(10);
                }
                if (t) |th| {
                    th.detach();
                } else {
                    std.debug.print("[stall-mock] parker spawn failed ×3 — parking inline(#9 根因路径,后续连接将排队)\n", .{});
                    stallParker(server, stream);
                }
            },
        }
    }
    listener.server.deinit(io);
    server.closed.store(true, .release);
}

/// 测试收尾（2026-12-30）：置 running → 自连一次唤醒阻塞中的 accept → 等 accept 线程
/// 关掉 listener 再返回。端口在下一个测试绑之前一定空闲；残留 server 不会再答任何请求。
fn mockStop(server: *MockServer) void {
    server.running.store(false, .release);
    if (server.port != 0 and !server.closed.load(.acquire)) {
        // 唤醒连接：连上即关，accept 返回后循环看到 running=false 直接退出。
        var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        defer io_state.deinit();
        const io = io_state.io();
        const addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", server.port) catch return;
        if (addr.connect(io, .{ .mode = .stream })) |st| {
            st.close(io);
        } else |_| {}
    }
    const t0 = time_mod.nowMillis();
    while (!server.closed.load(.acquire)) {
        if (time_mod.nowMillis() - t0 > 2000) {
            std.debug.print("[mock] stop: listener on {d} did not close within 2s\n", .{server.port});
            return;
        }
        time_mod.sleepMs(5);
    }
}

/// P38 shape: the request was consumed, the connection now stays ALIVE but
/// SILENT — never a byte back. The client-side watchdog shutdown(2)s its
/// end; we park on the running flag so the thread exits (and the fd
/// closes) promptly at test teardown, under the parker's OWN Io.
fn stallParker(server: *MockServer, stream: std.Io.net.Stream) void {
    var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
    const io = io_state.io();
    defer {
        stream.close(io);
        io_state.deinit();
    }
    while (server.running.load(.acquire)) {
        time_mod.sleepMs(100);
    }
}

/// Consume headers + Content-Length body (std.http always sends CL for a
/// complete body; chunked would hang this loop — not our client's shape).
fn readRequest(stream: std.Io.net.Stream, io: std.Io, server: ?*MockServer) bool {
    var rbuf: [8192]u8 = undefined;
    var fr = stream.reader(io, &rbuf);
    const r = &fr.interface;
    var buf: [64 * 1024]u8 = undefined;
    var len: usize = 0;
    var header_end: usize = 0;
    while (len < buf.len) {
        const chunk = r.peekGreedy(1) catch return false; // EOF / error
        if (chunk.len == 0) return false;
        const n = @min(chunk.len, buf.len - len);
        @memcpy(buf[len..][0..n], chunk[0..n]);
        len += n;
        r.toss(n);
        if (header_end == 0) {
            if (std.mem.indexOf(u8, buf[0..len], "\r\n\r\n")) |he| {
                header_end = he + 4;
            } else continue;
        }
        // 没有正文的请求（GET / 无体 POST）不带 Content-Length：按 0 算。
        const cl = parseContentLength(buf[0..header_end]) orelse 0;
        if (len >= header_end + cl) {
            if (server) |s| {
                const kept = @min(len, s.last_request.len);
                @memcpy(s.last_request[0..kept], buf[0..kept]);
                s.last_request_len.store(kept, .release);
            }
            return true;
        }
    }
    return false;
}

/// 顶到输出上限的摘要（finish_reason=length）：正文有，但尾句被切。
const truncated_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":"1. Goal: mock summary that got cut off at the very end of its last sec"},"finish_reason":"length"}],"usage":{"prompt_tokens":11,"completion_tokens":1024,"total_tokens":1035}}
;

const extraction_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":"{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用 sqlite WAL 模式并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}"},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":40,"total_tokens":51}}
;

/// 一个工具调用（OpenAI 非流式形态）：子代理两轮——先调工具，再出报告。
const tool_call_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"Bash","arguments":"{\"command\":\"echo hi\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}
;

/// 一轮 Bash（落一个文件，好从测试里看出这次调用到底执行了没有），然后正文。
const bashtouch_call_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"Bash","arguments":"{\"command\":\"echo ran > ziv_subagent_rule_test.txt\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}
;

const filewrite_call_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":null,"tool_calls":[{"id":"call_1","type":"function","function":{"name":"FileWrite","arguments":"{\"path\":\"ziv_subagent_grant_test.txt\",\"content\":\"written by subagent\"}"}}]},"finish_reason":"tool_calls"}],"usage":{"prompt_tokens":11,"completion_tokens":7,"total_tokens":18}}
;

const summary_body =
    \\{"id":"mock","choices":[{"index":0,"message":{"role":"assistant","content":"1. Goal: mock summary of the older segment. 2. Key facts: none. 3. Next steps: continue."},"finish_reason":"stop"}],"usage":{"prompt_tokens":11,"completion_tokens":40,"total_tokens":51}}
;

fn writeResponse(stream: std.Io.net.Stream, io: std.Io, mode: MockMode, served: u32) void {
    // 第三轮复审 I-4：truncate_once 的第一发报 length（1024 的帽顶到了）、第二发
    // （加大上限后的重试）正常收尾；truncate_always 每一发都报 length。
    const body: []const u8 = switch (mode) {
        .truncate_once => if (served <= 1) truncated_body else summary_body,
        .slow_ok => extraction_body,
        .truncate_always => truncated_body,
        // 第一发回一个工具调用，之后回正文（子代理的"读结果 → 出报告"两轮）。
        .tool_then_text => if (served <= 1) tool_call_body else happy_body,
        // 第一发回一个 FileWrite 调用（看它有没有被权限放行），之后回正文。
        .write_then_text => if (served <= 1) filewrite_call_body else happy_body,
        .bashtouch_then_text => if (served <= 1) bashtouch_call_body else happy_body,
        else => happy_body,
    };
    var rsp: [256]u8 = undefined;
    const head = std.mem.print(&rsp, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) catch return;
    writeAll(stream, io, head);
    writeAll(stream, io, body);
}

fn writeAll(stream: std.Io.net.Stream, io: std.Io, bytes: []const u8) void {
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    std.Io.Writer.writeAll(&w.interface, bytes) catch return;
    std.Io.Writer.flush(&w.interface) catch return;
}

fn parseContentLength(headers: []const u8) ?usize {
    const want = "content-length:";
    var it = std.mem.splitSequence(u8, headers, "\r\n");
    while (it.next()) |line| {
        if (line.len <= want.len) continue;
        var match = true;
        for (want, 0..) |c, i| {
            if (std.ascii.toLower(line[i]) != c) {
                match = false;
                break;
            }
        }
        if (match) {
            return std.fmt.parseInt(usize, std.mem.trim(u8, line[want.len..], " \t"), 10) catch null;
        }
    }
    return null;
}

// ── shared dispatch scaffolding ──────────────────────────────────────

fn runDispatch(
    port: u16,
    concurrency: u32,
    tasks: []const []const u8,
) !registry.ToolResult {
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();

    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();

    const base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{port});
    defer alloc.free(base_url);
    var conc = concurrency;
    var ctx = agent_dispatch.DispatchCtx{
        .alloc = alloc,
        .io = io_state.io(),
        .tools = &reg,
        .backend = .openai,
        .model = "mock-model",
        .api_key = "test-key",
        .base_url = base_url,
        .ollama_host = "",
        .concurrency = &conc,
        .bus = null,
    };

    // Input {"tasks":[…]} on an arena — the strings must outlive the call.
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var arr = std.json.Array.init(a); // managed: append takes only the value
    for (tasks) |t| try arr.append(.{ .string = t });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "tasks", .{ .array = arr });

    return agent_dispatch.executeWithCtx(@ptrCast(&ctx), alloc, .{ .object = obj }, io_state.io());
}

/// Spin until the server thread has bound a port (or bail after 5s).
fn waitReady(server: *MockServer) !u16 {
    const t0 = time_mod.nowMillis();
    while (time_mod.nowMillis() - t0 < 5_000) {
        if (server.port != 0) return server.port;
        time_mod.sleepMs(10);
    }
    return error.MockServerNotReady;
}

/// 2026-11-20 间歇崩溃修复：MockServer 必须堆分配。栈上实例在测试返
/// 回后栈帧回收，而 mockServe 线程常驻阻塞在 accept()（running=false
/// 唤不醒它）——下一次连接到达时它读/写已回收的栈内存（实测 panic
/// "switch on corrupt value"，ABRT 杀掉整个测试进程，间歇报在无辜测
/// 试头上）。堆实例进程生命周期持有，不 destroy——测试进程的微量泄
/// 漏换确定性。固定 smp_allocator（不跟调用方走：testing.allocator 会
/// 把不 destroy 记成泄漏失败）。
fn spawnMock(mode: MockMode) !*MockServer {
    return spawnMockAt(mode, 18810);
}

fn spawnMockAt(mode: MockMode, port_base: u16) !*MockServer {
    const server = try std.heap.smp_allocator.create(MockServer);
    server.* = .{ .mode = mode, .port_base = port_base };
    const th = try std.Thread.spawn(.{}, mockServe, .{server});
    th.detach();
    _ = try waitReady(server);
    return server;
}

// ── tests ────────────────────────────────────────────────────────────

test "agent dispatch E2E happy path: 2 tasks, mock gateway, no hang" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMock(.happy);
    const port = server.port;
    defer mockStop(server);

    const t0 = time_mod.nowMillis();
    const result = try runDispatch(port, 2, &.{ "count the zig files", "check the grep tool" });
    const elapsed = time_mod.nowMillis() - t0;

    try std.testing.expect(!result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "## 子任务 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "## 子任务 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "MOCK_SUBAGENT_OK") != null);
    try std.testing.expectEqual(@as(u32, 2), server.served.load(.monotonic));
    // Bounded: two local round trips are sub-second; generous CI slack.
    try std.testing.expect(elapsed < 30_000);
    alloc.free(result.output);
}

test "agent dispatch E2E stall: watchdog kills, retry fails, dispatch still returns" {
    const alloc = std.heap.smp_allocator;
    // Shorten the request watchdog for this test only. Save/restore so a
    // user-set value survives and no other test sees ours (the watchdog
    // reads env per request, deliberately uncached; tests run sequentially).
    const saved: ?[:0]u8 = if (std.c.getenv("ZIV_LLM_TIMEOUT_MS")) |v| blk: {
        const old = std.mem.sliceTo(v, 0);
        const buf = std.heap.smp_allocator.allocSentinel(u8, old.len, 0) catch break :blk null;
        @memcpy(buf[0..old.len], old);
        break :blk buf;
    } else null;
    _ = setenv("ZIV_LLM_TIMEOUT_MS", "1500", 1);
    defer {
        if (saved) |s| {
            _ = setenv("ZIV_LLM_TIMEOUT_MS", s.ptr, 1);
            std.heap.smp_allocator.free(s);
        } else {
            _ = unsetenv("ZIV_LLM_TIMEOUT_MS");
        }
    }

    const server = try spawnMock(.stall);
    const port = server.port;
    defer mockStop(server);

    const t0 = time_mod.nowMillis();
    const result = try runDispatch(port, 1, &.{"probe the dead gateway"});
    const elapsed = time_mod.nowMillis() - t0;

    // The dispatch RETURNS (this is the P38 regression lock): the job
    // failed, the fail-fast retry failed, the merge reports it — no hang.
    try std.testing.expect(std.mem.indexOf(u8, result.output, "## 子任务 1") != null);
    // 失败时带现场(#9):merge 输出与连接计数,不再盲猜。
    if (std.mem.indexOf(u8, result.output, "(子代理执行失败)") == null) {
        std.debug.print("\n[stall-e2e FAIL] merge output was:\n{s}\n", .{result.output});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(std.mem.indexOf(u8, result.output, "取消") == null); // not a cancel path
    // Two stalls: initial attempt + the one fail-fast retry (~1.5s each,
    // plus the 1s backoff).
    if (server.served.load(.monotonic) != 2) {
        std.debug.print("\n[stall-e2e FAIL] served={d} (expected 2), elapsed={d}ms\n", .{ server.served.load(.monotonic), elapsed });
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(elapsed < 30_000);
    alloc.free(result.output);
}

// ── P2 hybrid compaction E2E ─────────────────────────────────────────

/// 一条会被 T4.2 认出来的"决定"行：含决定类关键词 + 带 .db 后缀的路径。
const DECISION_LINE = "我们决定使用 sqlite WAL 模式，数据库文件是 /data/app.db，不要改成 delete 模式";

test "hybrid compact E2E: mock gateway summarizes, layout is three-tier" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMock(.happy);
    const port = server.port;
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const turn_history = @import("../turn/history.zig");
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const op_log = @import("../checkpoint/op_log.zig");

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e"; // gpt- prefix → openai backend
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    // [system] + 12 × ([user] [assistant] [user tool_result 5 KiB]).
    const llm = @import("../llm/mod.zig");
    var history: std.ArrayList(llm.Message) = .empty;
    {
        const sb = try alloc.alloc(llm.ContentBlock, 1);
        sb[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
        try history.append(alloc, .{ .role = .system, .content = sb, .timestamp = 0 });
        var round: usize = 0;
        while (round < 12) : (round += 1) {
            var ub: [160]u8 = undefined;
            // Round 0 carries a decision line: it sits in the summarized
            // segment, so only the key-facts distillation can carry it across.
            const ut = if (round == 0)
                std.mem.print(&ub, "{s}", .{DECISION_LINE}) catch unreachable
            else
                std.mem.print(&ub, "user question round {d}", .{round}) catch unreachable;
            const ubb = try alloc.alloc(llm.ContentBlock, 1);
            ubb[0] = .{ .text = try alloc.dupe(u8, ut) };
            try history.append(alloc, .{ .role = .user, .content = ubb, .timestamp = 0 });
            const abb = try alloc.alloc(llm.ContentBlock, 1);
            abb[0] = .{ .text = try alloc.dupe(u8, "assistant answer") };
            try history.append(alloc, .{ .role = .assistant, .content = abb, .timestamp = 0 });
            const fat = try alloc.alloc(u8, 5 * 1024);
            @memset(fat, 'x');
            const trb = try alloc.alloc(llm.ContentBlock, 1);
            trb[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, "t0"), .content = fat } };
            try history.append(alloc, .{ .role = .user, .content = trb, .timestamp = 0 });
        }
    }
    defer {
        for (history.items) |m| turn_history.freeMessage(m, alloc);
        history.deinit(alloc);
    }
    const before_tokens = turn_history.estimateHistoryTokens(history.items);

    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const null_file = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(null_file, io, &wbuf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    // 关键事实块挂进了 system 消息（history[0] 的一个块）：文本由下面的 history
    // 清理统一释放，这里不能再 free 一次（初稿 double free，污染了后续测试的堆）。
    var facts: ?[]u8 = null;

    try turn_history.compactHistory(&history, &switcher, &log, alloc, &aw.writer, &fw, &total_in, &total_out, &facts, "");

    // Exactly one summary call hit the mock gateway.
    try std.testing.expectEqual(@as(u32, 1), server.served.load(.monotonic));
    // T4.2 on the hybrid path too (2026-11-27): the decision line from the
    // SUMMARIZED segment (round 0 — mock summaries carry nothing of it)
    // survives in the key-facts block on the system message.
    try std.testing.expect(facts != null);
    var facts_on_system = false;
    for (history.items[0].content) |b| {
        if (b == .text and std.mem.indexOf(u8, b.text, "Key facts kept through compaction:") != null and
            std.mem.indexOf(u8, b.text, DECISION_LINE) != null) facts_on_system = true;
    }
    try std.testing.expect(facts_on_system);
    // Three-tier layout: system kept, summary present, last 5 rounds verbatim.
    try std.testing.expect(history.items[0].role == .system);
    var has_summary = false;
    for (history.items) |m| for (m.content) |b| {
        if (b == .text and std.mem.indexOf(u8, b.text, "Here is a summary") != null) has_summary = true;
    };
    try std.testing.expect(has_summary);
    // 只数 history[1..]：system 消息上的保留块里有被压段用户原话的逐字拷贝
    // （2026-12-10 起），它们同样含 "user question round"。
    var kept_rounds: usize = 0;
    for (history.items[1..]) |m| for (m.content) |b| {
        if (b == .text and std.mem.indexOf(u8, b.text, "user question round") != null) kept_rounds += 1;
    };
    try std.testing.expectEqual(@as(usize, 5), kept_rounds);
    // Tier 3: kept tool results carry the slim marker; tokens dropped hard.
    var slim_markers: usize = 0;
    for (history.items) |m| for (m.content) |b| {
        if (b == .tool_result and std.mem.indexOf(u8, b.tool_result.content, "字节") != null) slim_markers += 1;
    };
    try std.testing.expectEqual(@as(usize, 5), slim_markers);
    const after_tokens = turn_history.estimateHistoryTokens(history.items);
    try std.testing.expect(after_tokens * 10 < before_tokens * 4);
    try std.testing.expect(total_in + total_out > 0); // usage accounted
    alloc.free(settings.api_keys.openai_base_url.?);
}

// ── P2.6 bounded exit extraction E2E ─────────────────────────────────

test "bounded exit extraction: stalled gateway falls back within deadline" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMock(.stall);
    const port = server.port;
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const memory_ops = @import("../session/memory_ops.zig");
    const memory_mod = @import("../memory/mod.zig");
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const llm = @import("../llm/mod.zig");
    const fs_ops = @import("../util/fs_ops.zig");
    const database_mod = @import("../storage/database.zig");
    const time_mod2 = @import("../util/time.zig");

    var pbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&pbuf, "/tmp/ziv_bex_{d}.db", .{time_mod2.nowMillis()});
    defer _ = fs_ops.deleteFile(db_path);
    var db = try database_mod.Database.init(alloc, db_path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    // Keyword-rich history: the heuristic fallback must find the 决定-line.
    var history: std.ArrayList(llm.Message) = .empty;
    defer {
        for (history.items) |m| {
            for (m.content) |b| switch (b) {
                .text => |t| alloc.free(t),
                else => {},
            };
            alloc.free(@constCast(m.content));
        }
        history.deinit(alloc);
    }
    {
        const b = try alloc.alloc(llm.ContentBlock, 1);
        b[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
        try history.append(alloc, .{ .role = .system, .content = b, .timestamp = 0 });
        const b2 = try alloc.alloc(llm.ContentBlock, 1);
        b2[0] = .{ .text = try alloc.dupe(u8, "我们决定使用 sqlite WAL 模式，数据库文件是 /data/app.db，不要改成 delete 模式") };
        try history.append(alloc, .{ .role = .user, .content = b2, .timestamp = 1 });
    }

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const cfg = memory_ops.backgroundLlmConfig(alloc, &switcher);
    const t0 = time_mod2.nowMillis();
    memory_ops.extractSessionMemoriesBounded(&mem, null, &history, null, &aw.writer, null, alloc, cfg, 16384, 1500, "");
    const elapsed = time_mod2.nowMillis() - t0;

    // The whole call must land just past the 1.5s deadline (+heuristic run),
    // nowhere near the stalled gateway's forever.
    try std.testing.expect(elapsed < 5_000);
    try std.testing.expect(elapsed >= 1_400);
    // Heuristic fallback stored the decision fact.
    const ents = try mem.episodic_mem.retrieveRecent(5);
    defer mem.episodic_mem.freeEntries(ents);
    try std.testing.expect(ents.len >= 1);
    try std.testing.expect(std.mem.indexOf(u8, ents[0].content, "WAL") != null or std.mem.indexOf(u8, ents[0].content, "决定") != null);
    // The user-visible notice landed.
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "正在提取本会话记忆") != null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "降级") != null);
    alloc.free(settings.api_keys.openai_base_url.?);
}

// 同步档（ZIV_EXIT_EXTRACT_MS>0）的提取请求也带会话信号，位置在转录之后——
// 与延迟档的存档同一位置（2026-12-11 审查：此前只有延迟档带）。
test "bounded exit extraction: the sync tier carries the session signals after the transcript" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMockAt(.slow_ok, 18880); // 死线过了才回 → 这次给足死线
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const memory_ops = @import("../session/memory_ops.zig");
    const memory_mod = @import("../memory/mod.zig");
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const fs_ops = @import("../util/fs_ops.zig");
    const database_mod = @import("../storage/database.zig");
    const llm = @import("../llm/mod.zig");

    var pbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&pbuf, "/tmp/ziv_bexsig_{d}.db", .{time_mod.nowMillis()});
    defer _ = fs_ops.deleteFile(db_path);
    var db = try database_mod.Database.init(alloc, db_path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    var history: std.ArrayList(llm.Message) = .empty;
    {
        const b = try alloc.alloc(llm.ContentBlock, 1);
        b[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
        try history.append(alloc, .{ .role = .system, .content = b, .timestamp = 0 });
        const b2 = try alloc.alloc(llm.ContentBlock, 1);
        b2[0] = .{ .text = try alloc.dupe(u8, "we decided to use sqlite WAL mode for the app database") };
        try history.append(alloc, .{ .role = .user, .content = b2, .timestamp = 1 });
    }
    defer {
        for (history.items) |m| {
            for (m.content) |blk| switch (blk) {
                .text => |t| alloc.free(t),
                else => {},
            };
            alloc.free(@constCast(m.content));
        }
        history.deinit(alloc);
    }

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const cfg = memory_ops.backgroundLlmConfig(alloc, &switcher);
    const signals = memory_ops.SIGNALS_HEAD ++ "- tool errors: 3\n";
    memory_ops.extractSessionMemoriesBounded(&mem, null, &history, null, &aw.writer, null, alloc, cfg, 16384, 8_000, signals);

    // 模型结果落库（不是超时退兜底）。
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "LLM extraction") != null);
    // 请求里：转录在前，会话信号紧随其后。
    const n = server.last_request_len.load(.acquire);
    try std.testing.expect(n > 0);
    const req = server.last_request[0..n];
    const tr_at = std.mem.indexOf(u8, req, "[user] we decided") orelse return error.TestUnexpectedResult;
    const sig_at = std.mem.indexOf(u8, req, "automatic counts of what went wrong") orelse return error.TestUnexpectedResult;
    try std.testing.expect(sig_at > tr_at);
    try std.testing.expect(std.mem.indexOf(u8, req, "tool errors: 3") != null);
    alloc.free(settings.api_keys.openai_base_url.?);
}

test "agent dispatch reads model / backend / credentials live at dispatch time (2026-12-15)" {
    // DispatchCtx 此前在 REPL 启动时按值拷贝 backend / model / key / base_url，
    // 此后不再更新：会话中途 /model 换模型，子代理仍打旧后端，模型名切片的
    // 长度还冻在启动那一刻（长名 → 短名，发出去的名字拖着旧尾巴）。
    const alloc = std.heap.smp_allocator;
    // 19030：原与 stall 同用 18980，同上。
    const server = try spawnMockAt(.happy, 19030);
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();
    const config_mod = @import("../config.zig");
    const model_switcher = @import("../session/model_switcher.zig");

    var settings = config_mod.Settings{};
    settings.default_backend = "openai";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    defer alloc.free(settings.api_keys.openai_base_url.?);
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();
    var conc: u32 = 1;
    var ctx = agent_dispatch.DispatchCtx{
        .alloc = alloc,
        .io = io,
        .tools = &reg,
        .source = &switcher,
        // 启动时的定格值故意全错——派发入口必须从 switcher 重读。
        .backend = .claude,
        .model = "stale",
        .api_key = null,
        .base_url = null,
        .ollama_host = "stale",
        .concurrency = &conc,
        .bus = null,
    };
    // 启动之后换了一个更长的模型名。
    try switcher.switchModel("deepseek-chat-v3-with-a-long-name");
    switcher.settings.max_tokens = 4321;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks = std.json.Array.init(a);
    try tasks.append(.{ .string = "just report" });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "tasks", .{ .array = tasks });
    const res = try agent_dispatch.executeWithCtx(@ptrCast(&ctx), alloc, .{ .object = obj }, io);
    defer alloc.free(res.output);

    const n = server.last_request_len.load(.acquire);
    const req = server.last_request[0..n];
    if (std.mem.indexOf(u8, req, "\"model\":\"deepseek-chat-v3-with-a-long-name\"") == null) {
        std.debug.print("model on the wire: {s}\n", .{req[0..@min(n, 300)]});
        return error.TestUnexpectedResult;
    }
    try std.testing.expect(ctx.backend == .openai);
    try std.testing.expect(ctx.api_key != null);
    try std.testing.expectEqual(@as(u32, 4321), ctx.response_budget);
}

test "Esc during a dispatch cancels the subagents that are already in flight (2026-12-15)" {
    // 两个任务打一个「接受请求、永不回答」的网关，600ms 后置位工具批次的取消
    // 槽位（Esc 在工具阶段的效果）。旧实现只在工作线程领下一个任务前才把
    // 槽位同步到派发自己的标志：在飞的两个子代理要等 180s 空闲看门狗。
    const alloc = std.heap.smp_allocator;
    const server = try spawnMockAt(.stall, 18985);
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const cancel_mod = @import("../util/cancel.zig");
    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();
    const base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    defer alloc.free(base_url);
    var conc: u32 = 2;
    var ctx = agent_dispatch.DispatchCtx{
        .alloc = alloc,
        .io = io,
        .tools = &reg,
        .backend = .openai,
        .model = "mock-model",
        .api_key = "test-key",
        .base_url = base_url,
        .ollama_host = "",
        .concurrency = &conc,
        .bus = null,
    };
    defer cancel_mod.toolBatchReset();
    const Canceller = struct {
        fn run() void {
            time_mod.sleepMs(600);
            cancel_mod.toolBatchCancel();
        }
    };
    const t = try std.Thread.spawn(.{}, Canceller.run, .{});
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var tasks = std.json.Array.init(a);
    try tasks.append(.{ .string = "task one" });
    try tasks.append(.{ .string = "task two" });
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "tasks", .{ .array = tasks });
    const t0 = time_mod.nowMillis();
    const res = try agent_dispatch.executeWithCtx(@ptrCast(&ctx), alloc, .{ .object = obj }, io);
    const elapsed = time_mod.nowMillis() - t0;
    defer alloc.free(res.output);
    t.join();
    cancel_mod.toolBatchReset();
    if (elapsed > 8000) std.debug.print("dispatch returned after {d}ms\n", .{elapsed});
    try std.testing.expect(elapsed < 8000);
    var canceled: usize = 0;
    var it = std.mem.splitScalar(u8, res.output, '\n');
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "(canceled by user)") != null) canceled += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), canceled);
}

test "read-only subagents honor deny rules and explicit allow rules, never inherit permissive modes; the tools whitelist is enforced at execution (2026-12-15)" {
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const target = "ziv_subagent_rule_test.txt";
    const rules_mod = @import("../tools/rule_parser.zig");

    const run = struct {
        /// 一次只读派发：mock 让子代理跑一条落文件的 Bash。`rule` = 用户规则
        /// （null = 没有规则）。返回文件有没有出现。
        fn f(port: u16, rule: ?registry.PermissionRule, whitelist_grep_only: bool, job_io: std.Io) !bool {
            var reg = runtime_registry.RuntimeRegistry.init(std.heap.smp_allocator);
            defer reg.deinit();
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const base_url = try a.print("http://127.0.0.1:{d}/v1", .{port});
            // 会话在 bypass：只读派发不得继承它。
            var mode: registry.PermissionMode = .bypass;
            var conc: u32 = 1;
            const one: [1]registry.PermissionRule = if (rule) |r| .{r} else undefined;
            var ctx = agent_dispatch.DispatchCtx{
                .alloc = std.heap.smp_allocator,
                .io = job_io,
                .tools = &reg,
                .backend = .openai,
                .model = "mock-model",
                .api_key = "test-key",
                .base_url = base_url,
                .ollama_host = "",
                .concurrency = &conc,
                .bus = null,
                .perm_mode = &mode,
                .allow_rules = if (rule != null and rule.?.behavior == .allow) &one else &.{},
                .deny_rules = if (rule != null and rule.?.behavior == .deny) &one else &.{},
            };
            var tasks = std.json.Array.init(a);
            try tasks.append(.{ .string = "run the probe and report" });
            var obj: std.json.ObjectMap = .empty;
            try obj.put(a, "tasks", .{ .array = tasks });
            if (whitelist_grep_only) {
                var tools = std.json.Array.init(a);
                try tools.append(.{ .string = "Grep" });
                try obj.put(a, "tools", .{ .array = tools });
            }
            const res = try agent_dispatch.executeWithCtx(@ptrCast(&ctx), std.heap.smp_allocator, .{ .object = obj }, job_io);
            defer std.heap.smp_allocator.free(res.output);
            const body = std.Io.Dir.cwd().readFileAlloc(job_io, target, std.heap.smp_allocator, .limited(4096)) catch return false;
            defer std.heap.smp_allocator.free(body);
            return std.mem.indexOf(u8, body, "ran") != null;
        }
    }.f;
    const mkRule = struct {
        fn f(behavior: registry.RuleBehavior, text: []const u8) registry.PermissionRule {
            const p = rules_mod.parse(text).?;
            return .{ .source = .user_settings, .origin_layer = .user_settings, .behavior = behavior, .tool_name = p.tool_name, .content_pattern = p.pattern };
        }
    }.f;
    const lastReq = struct {
        fn f(s: *MockServer) []const u8 {
            return s.last_request[0..s.last_request_len.load(.acquire)];
        }
    }.f;

    // ① 没有规则、会话在 bypass：只读子代理的 Bash 落到 ask = 无头拒绝——文件不出现。
    //    （此前也是；这一条防的是「带上会话模式」把 bypass 传给只读子代理。）
    {
        std.Io.Dir.cwd().deleteFile(io, target) catch {};
        const server = try spawnMockAt(.bashtouch_then_text, 18990);
        defer mockStop(server);
        try std.testing.expect(!try run(server.port, null, false, io));
    }
    // ② 用户的 deny 规则：拒绝原因进工具结果、随子代理的历史上了线。
    {
        std.Io.Dir.cwd().deleteFile(io, target) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, target) catch {};
        const server = try spawnMockAt(.bashtouch_then_text, 18991);
        defer mockStop(server);
        try std.testing.expect(!try run(server.port, mkRule(.deny, "Bash"), false, io));
        const req = lastReq(server);
        if (std.mem.indexOf(u8, req, "denied by rule") == null) {
            std.debug.print("deny rule did not reach the subagent's tool result:\n{s}\n", .{req[0..@min(req.len, 1200)]});
            return error.TestUnexpectedResult;
        }
    }
    // ③ 用户的 allow 规则（Bash(echo*)）：显式授权照常到达只读派发——文件出现
    //    （2026-12-15 用户裁定：泄漏的是会话模式，不是 allow；不砍 allow）。
    //    没覆盖到的操作（allow 的是 npm test）照旧拒绝。
    {
        std.Io.Dir.cwd().deleteFile(io, target) catch {};
        defer std.Io.Dir.cwd().deleteFile(io, target) catch {};
        const server = try spawnMockAt(.bashtouch_then_text, 18992);
        defer mockStop(server);
        try std.testing.expect(try run(server.port, mkRule(.allow, "Bash(echo*)"), false, io));
        // 新起一个 mock：同一个只发一次工具调用，第二次会直接给正文。
        const server2 = try spawnMockAt(.bashtouch_then_text, 18994);
        defer mockStop(server2);
        std.Io.Dir.cwd().deleteFile(io, target) catch {};
        try std.testing.expect(!try run(server2.port, mkRule(.allow, "Bash(npm test*)"), false, io));
    }
    // ④ 派发只给了 `tools: ["Grep"]`：模型报出来的 Bash 在执行时被拒（此前白名单
    //    只过滤了发给模型的声明，执行时不看）。
    {
        std.Io.Dir.cwd().deleteFile(io, target) catch {};
        const server = try spawnMockAt(.bashtouch_then_text, 18993);
        defer mockStop(server);
        try std.testing.expect(!try run(server.port, null, true, io));
        const req = lastReq(server);
        if (std.mem.indexOf(u8, req, "not in this subagent's allowed tools") == null) {
            std.debug.print("whitelist denial did not reach the subagent's tool result:\n{s}\n", .{req[0..@min(req.len, 1200)]});
            return error.TestUnexpectedResult;
        }
    }
}

test "subagent.run over two rounds (tool call, then the report): the tool path still works after ownership tracking (2026-12-12)" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMockAt(.tool_then_text, 18900);
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const subagent = @import("../agent/subagent.zig");
    var reg = runtime_registry.RuntimeRegistry.init(alloc);
    defer reg.deinit();
    const base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    defer alloc.free(base_url);
    var storage: agent_dispatch.ProviderStorage = .{ .openai = @import("../llm/openai.zig").OpenAIProvider.init(alloc, io_state.io(), .{
        .api_key = "test-key",
        .model = "mock-model",
        .base_url = base_url,
    }) };
    const res = subagent.run(.{
        .task = "run echo and report",
        .alloc = alloc,
        .io = io_state.io(),
        .provider = storage.provider(),
        .tools = &reg,
        .max_turns = 3,
        .allowed_tools = &.{"Bash"},
    });
    defer alloc.free(res.summary);
    try std.testing.expect(!res.err);
    try std.testing.expectEqual(@as(usize, 2), res.turns_used);
    try std.testing.expectEqual(@as(usize, 1), res.tool_calls);
    try std.testing.expect(std.mem.indexOf(u8, res.summary, "MOCK_SUBAGENT_OK") != null);
}

test "a write dispatch edits files only when the user granted it at the permission gate (2026-12-14)" {
    const alloc = std.heap.smp_allocator;
    const target = "ziv_subagent_grant_test.txt";
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    std.Io.Dir.cwd().deleteFile(io, target) catch {};
    defer std.Io.Dir.cwd().deleteFile(io, target) catch {};

    const once = struct {
        // 返回 true = 子代理真的写出了文件。
        fn f(port: u16, mode_in: registry.PermissionMode, grant: bool, job_io: std.Io) !bool {
            var reg = runtime_registry.RuntimeRegistry.init(std.heap.smp_allocator);
            defer reg.deinit();
            var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const base_url = try a.print("http://127.0.0.1:{d}/v1", .{port});
            var mode = mode_in;
            var conc: u32 = 1;
            var ctx = agent_dispatch.DispatchCtx{
                .alloc = std.heap.smp_allocator,
                .io = job_io,
                .tools = &reg,
                .backend = .openai,
                .model = "mock-model",
                .api_key = "test-key",
                .base_url = base_url,
                .ollama_host = "",
                .concurrency = &conc,
                .bus = null,
                .perm_mode = &mode,
            };
            var tasks = std.json.Array.init(a);
            try tasks.append(.{ .string = "write the file and report" });
            var obj: std.json.ObjectMap = .empty;
            try obj.put(a, "tasks", .{ .array = tasks });
            try obj.put(a, "write", .{ .bool = true });
            if (grant) agent_dispatch.grantWriteOnce();
            const res = try agent_dispatch.executeWithCtx(@ptrCast(&ctx), std.heap.smp_allocator, .{ .object = obj }, job_io);
            defer std.heap.smp_allocator.free(res.output);
            // "改动无法 /rewind"的提示只在子代理真的能改文件时出现。
            const has_hint = std.mem.indexOf(u8, res.output, "/rewind") != null;
            try std.testing.expectEqual(grant, has_hint);
            const body = std.Io.Dir.cwd().readFileAlloc(job_io, target, std.heap.smp_allocator, .limited(4096)) catch return false;
            defer std.heap.smp_allocator.free(body);
            return std.mem.indexOf(u8, body, "written by subagent") != null;
        }
    }.f;

    // ① 没有用户批准（default：写操作落到 ask = 无头拒绝）：文件不该出现。
    {
        const server = try spawnMockAt(.write_then_text, 18920);
        defer mockStop(server);
        try std.testing.expect(!try once(server.port, .default, false, io));
    }
    // ② 用户在权限门里批准（grantWriteOnce = 权限门里 y 的效果）：同一个
    //    调用，文件写出来了。
    {
        const server = try spawnMockAt(.write_then_text, 18940);
        defer mockStop(server);
        try std.testing.expect(try once(server.port, .default, true, io));
    }
}

/// 计数分配器（2026-12-14，TODO P59 A8 的泄漏锚点）：包一层别的分配器，统计
/// "还活着的分配次数"。只在单线程里用（计数不是原子的）。
const CountingAllocator = struct {
    inner: std.mem.Allocator,
    live: usize = 0,

    const vtable = std.mem.Allocator.VTable{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn allocator(self: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    fn cast(ctx: *anyopaque) *CountingAllocator {
        return @ptrCast(@alignCast(ctx));
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const s = cast(ctx);
        const p = s.inner.vtable.alloc(s.inner.ptr, len, alignment, ret_addr) orelse return null;
        s.live += 1;
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const s = cast(ctx);
        return s.inner.vtable.resize(s.inner.ptr, memory, alignment, new_len, ret_addr);
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const s = cast(ctx);
        return s.inner.vtable.remap(s.inner.ptr, memory, alignment, new_len, ret_addr);
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const s = cast(ctx);
        s.live -= 1;
        s.inner.vtable.free(s.inner.ptr, memory, alignment, ret_addr);
    }
};

test "subagent.run leaves nothing behind from run to run: the heap does not grow (2026-12-14)" {
    // 此前每趟子代理都留下：每轮响应的 DOM、没被折叠的工具结果正文。全局
    // 分配器没有泄漏检测，所以一直是静默的。这里用计数分配器量"第一趟之后
    // 再跑几趟，活着的分配数不增长"（第一趟里的一次性分配——连接池之类——
    // 算进基数）。
    const server = try spawnMockAt(.tool_then_text, 18960);
    defer mockStop(server);
    var ca = CountingAllocator{ .inner = std.heap.smp_allocator };
    const alloc = ca.allocator();
    const once = struct {
        fn f(a: std.mem.Allocator, port: u16) !void {
            var io_state = std.Io.Threaded.init(a, .{});
            defer io_state.deinit();
            var reg = runtime_registry.RuntimeRegistry.init(a);
            defer reg.deinit();
            const base_url = try a.print("http://127.0.0.1:{d}/v1", .{port});
            defer a.free(base_url);
            var storage: agent_dispatch.ProviderStorage = .{ .openai = @import("../llm/openai.zig").OpenAIProvider.init(a, io_state.io(), .{
                .api_key = "test-key",
                .model = "mock-model",
                .base_url = base_url,
            }) };
            const res = subagent_mod().run(.{
                .task = "run echo and report",
                .alloc = a,
                .io = io_state.io(),
                .provider = storage.provider(),
                .tools = &reg,
                .max_turns = 3,
                .allowed_tools = &.{"Bash"},
            });
            defer a.free(res.summary);
            try std.testing.expect(!res.err);
        }
        fn subagent_mod() type {
            return @import("../agent/subagent.zig");
        }
    }.f;
    try once(alloc, server.port);
    const after_first = ca.live;
    for (0..4) |_| try once(alloc, server.port);
    std.debug.print("[leak-anchor] live allocations after run 1: {d}, after run 5: {d}\n", .{ after_first, ca.live });
    try std.testing.expect(ca.live <= after_first);
}

test "watchdog cancel path: the request thread unwinds and finishes after the watchdog let go (2026-12-14)" {
    // 真路径（TODO P59 A1）：看门狗线程看到 cancel 标志 → shutdownFd → 放手；
    // 请求线程的读这才失败、栈展开执行 defer finish() → 再放手并释放。.stall
    // mock：连接建立后永不回字节。以前这条路是看门狗先释放、请求线程后写。
    const alloc = std.heap.smp_allocator;
    const server = try spawnMockAt(.stall, 18980);
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    defer alloc.free(base_url);
    var storage: agent_dispatch.ProviderStorage = .{ .openai = @import("../llm/openai.zig").OpenAIProvider.init(alloc, io_state.io(), .{
        .api_key = "test-key",
        .model = "mock-model",
        .base_url = base_url,
    }) };
    const SetLater = struct {
        fn run(c: *std.atomic.Value(bool)) void {
            time_mod.sleepMs(300);
            c.store(true, .release);
        }
    };
    const msgs = [_]@import("../llm/mod.zig").Message{.{ .role = .user, .content = &.{.{ .text = "hello" }}, .timestamp = 0 }};
    for (0..6) |i| {
        var cancel = std.atomic.Value(bool).init(false);
        const th = try std.Thread.spawn(.{}, SetLater.run, .{&cancel});
        defer th.join();
        const t0 = time_mod.nowMillis();
        const result = storage.provider().complete(&msgs, .{ .max_tokens = 32, .cancel_flag = &cancel });
        const elapsed = time_mod.nowMillis() - t0;
        try std.testing.expectError(error.EscCancelled, result);
        try std.testing.expect(elapsed < 10_000);
        if (i == 0) std.debug.print("[watchdog-cancel] canceled request returned in {d}ms\n", .{elapsed});
    }
}

// ── T4.1 summary breaker E2E ─────────────────────────────────────────

// Three consecutive summary failures against a 500-ing gateway trip the
// breaker (the ladder's deep_ok then short-circuits to phi); after the
// cooldown tick a succeeding summary resets it. History stays untouched
// on every failed leg.
test "summary breaker E2E: 3 failed summaries trip, success after cooldown resets" {
    const alloc = std.heap.smp_allocator;
    const turn_history = @import("../turn/history.zig");

    // Reset the session-level breaker state before driving it.
    turn_history.noteSummaryOutcome(true);

    const fail_server = try spawnMock(.fail);
    const fail_port = fail_server.port;
    defer mockStop(fail_server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const op_log = @import("../checkpoint/op_log.zig");
    const llm = @import("../llm/mod.zig");

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{fail_port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    // [system] + 10 × ([user] [assistant] [user tool_result]) — enough for
    // hybridSplit to carve an older segment to summarize.
    var history: std.ArrayList(llm.Message) = .empty;
    {
        const sb = try alloc.alloc(llm.ContentBlock, 1);
        sb[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
        try history.append(alloc, .{ .role = .system, .content = sb, .timestamp = 0 });
        var round: usize = 0;
        while (round < 10) : (round += 1) {
            var ub: [64]u8 = undefined;
            const ut = try std.mem.print(&ub, "user question round {d}", .{round});
            const ubb = try alloc.alloc(llm.ContentBlock, 1);
            ubb[0] = .{ .text = try alloc.dupe(u8, ut) };
            try history.append(alloc, .{ .role = .user, .content = ubb, .timestamp = 0 });
            const abb = try alloc.alloc(llm.ContentBlock, 1);
            abb[0] = .{ .text = try alloc.dupe(u8, "assistant answer") };
            try history.append(alloc, .{ .role = .assistant, .content = abb, .timestamp = 0 });
            const fat = try alloc.alloc(u8, 1024);
            @memset(fat, 'x');
            const trb = try alloc.alloc(llm.ContentBlock, 1);
            trb[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, "t0"), .content = fat } };
            try history.append(alloc, .{ .role = .user, .content = trb, .timestamp = 0 });
        }
    }
    const msgs_before = history.items.len;
    defer {
        for (history.items) |m| turn_history.freeMessage(m, alloc);
        history.deinit(alloc);
    }

    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const null_file = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(null_file, io, &wbuf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    var facts: ?[]u8 = null; // 成功的那一腿会把它挂进 history[0]，随 history 清理释放

    // Three failed summary rounds: history untouched each time, breaker
    // closes on the third.
    var leg: usize = 0;
    while (leg < 3) : (leg += 1) {
        turn_history.compactHistoryKeep(&history, &switcher, &log, alloc, &aw.writer, &fw, &total_in, &total_out, &facts, "", turn_history.HYBRID_KEEP) catch {};
        try std.testing.expectEqual(msgs_before, history.items.len);
    }
    // 请求数只设下界：provider 内部可能重试一次（served=3 或 4），
    // 语义断言是「三轮压缩全部失败 + 熔断打开」而非精确命中数。
    try std.testing.expect(fail_server.served.load(.monotonic) >= 3);
    try std.testing.expect(turn_history.summaryBreakerOpen());

    // Cooldown tick → half-open (retry allowed next turn).
    turn_history.summaryBreakerTurnTick();
    try std.testing.expect(!turn_history.summaryBreakerOpen());

    // Success leg against a happy gateway resets the breaker completely.
    const ok_server = try spawnMock(.happy);
    const ok_port = ok_server.port;
    defer mockStop(ok_server);

    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{ok_port});
    var ok_switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer ok_switcher.deinit();

    turn_history.compactHistoryKeep(&history, &ok_switcher, &log, alloc, &aw.writer, &fw, &total_in, &total_out, &facts, "", turn_history.HYBRID_KEEP) catch {};
    try std.testing.expect(ok_server.served.load(.monotonic) >= 1);
    try std.testing.expect(!turn_history.summaryBreakerOpen());
    try std.testing.expect(history.items.len < msgs_before); // actually compacted
}

// ── 被弃提取的回收 E2E（第三轮复审 I-1）────────────────────────────────

// 说明这个测试**能**验什么、不能验什么（第四轮复审 I-3a）：worker 手里只有
// 它自己的转录拷贝、不再引用 history，这是结构保证的（ExitExtractSlot 没有
// history 字段），内存分配器是 smp_allocator，测不出 use-after-free；这里
// 验的是"超时后被登记 → 线程收尾后被回收"和"晚到的模型结果不会入库"。
test "bounded exit extraction: a worker that finishes after the deadline is reaped, and its late result is not applied" {
    const alloc = std.heap.smp_allocator;
    const server = try spawnMockAt(.slow_ok, 18870); // 独立端口窗口，见 MockServer.port_base
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const memory_ops = @import("../session/memory_ops.zig");
    const memory_mod = @import("../memory/mod.zig");
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const llm = @import("../llm/mod.zig");
    const fs_ops = @import("../util/fs_ops.zig");
    const database_mod = @import("../storage/database.zig");
    const time_mod2 = @import("../util/time.zig");

    var pbuf: [128]u8 = undefined;
    const db_path = try std.mem.print(&pbuf, "/tmp/ziv_reap_{d}.db", .{time_mod2.nowMillis()});
    defer _ = fs_ops.deleteFile(db_path);
    var db = try database_mod.Database.init(alloc, db_path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    var history: std.ArrayList(llm.Message) = .empty;
    {
        const b = try alloc.alloc(llm.ContentBlock, 1);
        b[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
        try history.append(alloc, .{ .role = .system, .content = b, .timestamp = 0 });
        const b2 = try alloc.alloc(llm.ContentBlock, 1);
        b2[0] = .{ .text = try alloc.dupe(u8, "我们决定使用 sqlite WAL 模式，数据库文件是 /data/app.db，不要改成 delete 模式") };
        try history.append(alloc, .{ .role = .user, .content = b2, .timestamp = 1 });
    }
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const cfg = memory_ops.backgroundLlmConfig(alloc, &switcher);

    // 先把登记表清空：别的测试留下的槽位在各自的 mock 停掉后几秒内收尾。
    var drained: usize = 0;
    while (memory_ops.abandonedExtractionCount() > 0 and drained < 400) : (drained += 1) {
        memory_ops.reapAbandonedExtractions(alloc);
        time_mod2.sleepMs(25);
    }
    try std.testing.expectEqual(@as(usize, 0), memory_ops.abandonedExtractionCount());

    // 死线 300ms，网关 1.5s 后才回 → 超时、退关键词兜底、登记为被弃。
    memory_ops.extractSessionMemoriesBounded(&mem, null, &history, null, &aw.writer, null, alloc, cfg, 16384, 300, "");
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "提取超时") != null);
    try std.testing.expectEqual(@as(usize, 1), memory_ops.abandonedExtractionCount());

    // /clear 的形状：超时分支一返回就逐条释放 history。
    for (history.items) |m| {
        for (m.content) |b| switch (b) {
            .text => |t| alloc.free(t),
            else => {},
        };
        alloc.free(@constCast(m.content));
    }
    history.deinit(alloc);

    // 线程还没收尾（网关 1.5s 后才回）：不回收。
    const reaped0 = memory_ops.abandoned_reaped;
    memory_ops.reapAbandonedExtractions(alloc);
    try std.testing.expectEqual(@as(usize, 1), memory_ops.abandonedExtractionCount());
    try std.testing.expectEqual(reaped0, memory_ops.abandoned_reaped);
    // 收尾之后（最多等 10 秒）：回收，登记表清空。
    var waited: usize = 0;
    while (memory_ops.abandonedExtractionCount() > 0 and waited < 400) : (waited += 1) {
        time_mod2.sleepMs(25);
        memory_ops.reapAbandonedExtractions(alloc);
    }
    try std.testing.expectEqual(@as(usize, 0), memory_ops.abandonedExtractionCount());
    try std.testing.expect(memory_ops.abandoned_reaped > reaped0);
    // 库里只有兜底存下的那一条关键词事实：晚到的模型结果（"决定采用 sqlite WAL
    // 模式并缓存全部编译产物"，与它不是同一句）没有人接手，不会再入库。
    const ents = try mem.episodic_mem.retrieveRecent(5);
    defer mem.episodic_mem.freeEntries(ents);
    try std.testing.expectEqual(@as(usize, 1), ents.len);
    try std.testing.expect(std.mem.indexOf(u8, ents[0].content, "WAL") != null);
    alloc.free(settings.api_keys.openai_base_url.?);
}

// ── 摘要截断保护 E2E（第三轮复审 I-4）─────────────────────────────────

const llm_e2e = @import("../llm/mod.zig");

fn summaryHistory(alloc: std.mem.Allocator, history: *std.ArrayList(llm_e2e.Message)) !void {
    const sb = try alloc.alloc(llm_e2e.ContentBlock, 1);
    sb[0] = .{ .text = try alloc.dupe(u8, "SYSTEM") };
    try history.append(alloc, .{ .role = .system, .content = sb, .timestamp = 0 });
    var round: usize = 0;
    while (round < 10) : (round += 1) {
        var ub: [64]u8 = undefined;
        const ut = try std.mem.print(&ub, "user question round {d}", .{round});
        const ubb = try alloc.alloc(llm_e2e.ContentBlock, 1);
        ubb[0] = .{ .text = try alloc.dupe(u8, ut) };
        try history.append(alloc, .{ .role = .user, .content = ubb, .timestamp = 0 });
        const abb = try alloc.alloc(llm_e2e.ContentBlock, 1);
        abb[0] = .{ .text = try alloc.dupe(u8, "assistant answer") };
        try history.append(alloc, .{ .role = .assistant, .content = abb, .timestamp = 0 });
        const fat = try alloc.alloc(u8, 1024);
        @memset(fat, 'x');
        const trb = try alloc.alloc(llm_e2e.ContentBlock, 1);
        trb[0] = .{ .tool_result = .{ .tool_use_id = try alloc.dupe(u8, "t0"), .content = fat } };
        try history.append(alloc, .{ .role = .user, .content = trb, .timestamp = 0 });
    }
}

test "summary truncation E2E: a length-capped summary is retried with a larger cap before it counts as a failure" {
    const alloc = std.heap.smp_allocator;
    const turn_history = @import("../turn/history.zig");
    turn_history.noteSummaryOutcome(true);

    const server = try spawnMock(.truncate_once);
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const op_log = @import("../checkpoint/op_log.zig");
    const llm = @import("../llm/mod.zig");
    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    var history: std.ArrayList(llm.Message) = .empty;
    try summaryHistory(alloc, &history);
    const msgs_before = history.items.len;
    defer {
        for (history.items) |m| turn_history.freeMessage(m, alloc);
        history.deinit(alloc);
    }
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const null_file = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(null_file, io, &wbuf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    var facts: ?[]u8 = null; // 成功后挂进 history[0]，随 history 清理释放

    turn_history.compactHistoryKeep(&history, &switcher, &log, alloc, &aw.writer, &fw, &total_in, &total_out, &facts, "", turn_history.HYBRID_KEEP) catch {};
    // 第一发报 length（1024 的帽）、加大上限后的重试正常收尾：两次调用，压缩成功。
    // 只设下界：连接池里的死连接会被 provider 原样重试一次（见上面的熔断测试）。
    try std.testing.expect(server.served.load(.monotonic) >= 2);
    try std.testing.expect(history.items.len < msgs_before); // actually compacted
    // 重试成功不算失败：熔断器没有被打上一次。
    try std.testing.expect(!turn_history.summaryBreakerOpen());
    try std.testing.expectEqual(@as(u8, 0), turn_history.summary_fails);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "output cap") == null);
}

test "summary truncation E2E: a summary that stays cut never replaces the history and trips the breaker" {
    const alloc = std.heap.smp_allocator;
    const turn_history = @import("../turn/history.zig");
    turn_history.noteSummaryOutcome(true);

    const server = try spawnMock(.truncate_always);
    defer mockStop(server);
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const op_log = @import("../checkpoint/op_log.zig");
    const llm = @import("../llm/mod.zig");
    var settings = config_mod.Settings{};
    settings.default_model = "gpt-mock-e2e";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    var history: std.ArrayList(llm.Message) = .empty;
    try summaryHistory(alloc, &history);
    const msgs_before = history.items.len;
    defer {
        for (history.items) |m| turn_history.freeMessage(m, alloc);
        history.deinit(alloc);
    }
    var log = op_log.OperationLog.init(alloc);
    defer log.deinit();
    const null_file = try std.Io.Dir.cwd().openFile(io, "/dev/null", .{ .mode = .write_only });
    defer null_file.close(io);
    var wbuf: [4096]u8 = undefined;
    var fw = std.Io.File.Writer.initStreaming(null_file, io, &wbuf);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var total_in: u64 = 0;
    var total_out: u64 = 0;
    var facts: ?[]u8 = null;

    // 三轮：每轮两发都报 length，历史原样保留；第三轮把熔断器打满。
    var leg: usize = 0;
    while (leg < 3) : (leg += 1) {
        aw.writer.end = 0;
        turn_history.compactHistoryKeep(&history, &switcher, &log, alloc, &aw.writer, &fw, &total_in, &total_out, &facts, "", turn_history.HYBRID_KEEP) catch {};
        try std.testing.expectEqual(msgs_before, history.items.len);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "output cap twice") != null);
    }
    try std.testing.expect(server.served.load(.monotonic) >= 6); // 每轮两发
    try std.testing.expect(turn_history.summaryBreakerOpen());
    turn_history.noteSummaryOutcome(true);
}

// ── model switcher retirement regression（2026-11-20 /model 段错误）──

// 事故链：provider 曾按值内联在 ModelSwitcher 里，retireProvider 用
// `retired = .{ .openai = p }` 整体 memcpy 退役。std.http.Client 的连接
// 池节点持 `client: *Client` 反向指针（std 0.17 Client.zig:230），TLS
// destroy 经它读 allocator 与 free 长度——拷贝后反向指针指向原槽位，
// 该槽位随后被置 null / 被重建的新 provider 覆写 / 被并发请求改写。
// 第二次 /model 触发 freeRetired → 经陈旧指针读垃圾 allocator →
// 0x18 段错误（2026-11-19 用户实测）。修复 = provider 堆分配、地址终
// 流式路径的 gzip（2026-12-10 续）：给 SSE 响应加压缩的网关此前直接读出乱码——
// 一条 SSE 事件都解析不出来。三个后端的流式读体现在都走解压器。
test "stream() decodes a gzip SSE body" {
    const alloc = std.heap.smp_allocator;
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const provider_mod = @import("../llm/provider.zig");

    const server = try spawnMockAt(.gzip_sse, 19010); // 独立端口窗口，见 MockServer.port_base
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-gzip-sse";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    const Sink = struct {
        text: std.ArrayList(u8) = .empty,
        done: bool = false,
        fn cb(opaque_ptr: ?*anyopaque, ev: provider_mod.StreamEvent) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(opaque_ptr.?));
            switch (ev) {
                .content_delta => |d| try self.text.appendSlice(alloc, d),
                .done => self.done = true,
                else => {},
            }
        }
    };
    var sink: Sink = .{};
    defer sink.text.deinit(alloc);
    const msgs = [_]provider_mod.Message{
        .{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 },
    };
    const prov = try switcher.getProvider();
    try prov.stream(&msgs, .{}, @ptrCast(&sink), &Sink.cb);
    try std.testing.expectEqualStrings("MOCK_STREAM_OK", sink.text.items);
    try std.testing.expect(sink.done);
}

// 同一份 RCA 的两个旁支调用点（同一个解压器 util/http_body）：整份读——明文与
// 压缩体读出来都是正文；增量读——远程 MCP 那条 readSliceShort 累积的路径。
test "http_body reads plain and gzip bodies as plain bytes (whole read and incremental)" {
    const alloc = std.heap.smp_allocator;
    const http_body = @import("../util/http_body.zig");

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // ① 整份读：明文 / gzip 各一份。
    const plain_srv = try spawnMockAt(.happy, 18930); // 独立端口窗口，见 MockServer.port_base
    defer mockStop(plain_srv);
    const gzip_srv = try spawnMockAt(.gzip_json, 18950);
    defer mockStop(gzip_srv);
    for ([_]*MockServer{ plain_srv, gzip_srv }) |srv| {
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const url = try alloc.print("http://127.0.0.1:{d}/v1/models", .{srv.port});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);
        var req = try client.request(.GET, uri, .{});
        defer req.deinit();
        try req.sendBodiless();
        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        const body = try http_body.readPlain(alloc, &response, .limited(64 * 1024));
        defer alloc.free(body);
        try std.testing.expectEqualStrings(happy_body, body);
    }

    // ② 增量读：窗口远小于正文，验证的是流式解压而不是一次读全。
    const stream_srv = try spawnMockAt(.gzip_json, 18970);
    defer mockStop(stream_srv);
    {
        var client: std.http.Client = .{ .allocator = alloc, .io = io };
        defer client.deinit();
        const url = try alloc.print("http://127.0.0.1:{d}/mcp", .{stream_srv.port});
        defer alloc.free(url);
        const uri = try std.Uri.parse(url);
        var req = try client.request(.POST, uri, .{});
        defer req.deinit();
        try req.sendBodyComplete(@constCast("{}"));
        var redirect_buf: [4096]u8 = undefined;
        var response = try req.receiveHead(&redirect_buf);
        var dec = try http_body.Decoder.init(alloc, response.head.content_encoding);
        defer dec.deinit();
        const reader = dec.reader(&response);
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(alloc);
        var chunk: [8]u8 = undefined;
        while (true) {
            const n = reader.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            try got.appendSlice(alloc, chunk[0..n]);
        }
        try std.testing.expectEqualStrings(happy_body, got.items);
    }
}

// /config 配好端点后列模型：同一个网关对 /models 也回 gzip——修复前读到压缩
// 字节，BadJSON，一个模型都列不出来。
test "config model list decompresses a gzip /models body" {
    const alloc = std.heap.smp_allocator;
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const config_menu = @import("../commands/config_menu.zig");

    // 19020：原与 bashtouch 同用 18990——Linux 上 REUSEPORT 让残留 listener 分流连接（2026-12-30）。
    const server = try spawnMockAt(.gzip_models, 19020);
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-models";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    const names = try config_menu.fetchGatewayModels(alloc, io, &switcher, .openai);
    defer {
        for (names) |n| alloc.free(n);
        alloc.free(names);
    }
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("m-gzip", names[0]);
}

// 2026-12-10 RCA：网关对非流式 JSON 响应启用 gzip，`Response.reader()` 交出
// 的是压缩字节——修复前这里拿到 InvalidRequest（JSON 解析失败，且不带任何
// 详情），记忆提取 / 提炼压缩 / 子代理 / 权限分类器全部静默失效近一个月。
test "non-stream complete() decompresses a gzip response body" {
    const alloc = std.heap.smp_allocator;
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const provider_mod = @import("../llm/provider.zig");

    const server = try spawnMockAt(.gzip_json, 18890); // 独立端口窗口，见 MockServer.port_base
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-gzip";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    const msgs = [_]provider_mod.Message{
        .{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 },
    };
    const prov = try switcher.getProvider();
    var resp = try prov.complete(&msgs, .{});
    defer resp.free(alloc);
    try std.testing.expectEqual(@as(usize, 1), resp.content.len);
    try std.testing.expectEqualStrings("MOCK_SUBAGENT_OK", resp.content[0].text);
    try std.testing.expectEqual(@as(u32, 11), resp.usage.input_tokens);
}

// 同一份 RCA 的另一半：200 但正文不是补全时，InvalidRequest 必须带上原因
// （长度 / 开头字节 / 摘要）——修复前错误详情为空、日志里一行都没有。
test "non-stream complete() records why a 200 body is not a completion" {
    const alloc = std.heap.smp_allocator;
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const provider_mod = @import("../llm/provider.zig");

    const server = try spawnMockAt(.not_json, 18910); // 独立端口窗口，见 MockServer.port_base
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-notjson";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{server.port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    const msgs = [_]provider_mod.Message{
        .{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 },
    };
    provider_mod.clearErrorDetail();
    const prov = try switcher.getProvider();
    try std.testing.expectError(error.InvalidRequest, prov.complete(&msgs, .{}));
    const detail = provider_mod.lastErrorDetail();
    try std.testing.expect(std.mem.indexOf(u8, detail, "not a completion") != null);
    try std.testing.expect(std.mem.indexOf(u8, detail, "3c 68 74 6d") != null); // "<htm"
    try std.testing.expect(std.mem.indexOf(u8, detail, "<html>upstream") != null);
}

// 身不变、retire 只做零拷贝指针转移。本测试驱动用户原始序列：请求 →
// 切换（停放）→ 重建+请求 → 再切换（释放上一位退役者），keep-alive
// mock 保证连接真的还池（反向指针真实存在）。
test "model switcher: retire/park cycle over pooled connections doesn't crash" {
    const alloc = std.heap.smp_allocator;
    const model_switcher = @import("../session/model_switcher.zig");
    const config_mod = @import("../config.zig");
    const provider_mod = @import("../llm/provider.zig");

    const server = try spawnMock(.happy_ka);
    const port = server.port;
    defer mockStop(server);

    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    var settings = config_mod.Settings{};
    settings.default_model = "gpt-switch-a";
    settings.api_keys.openai = "test-key";
    settings.api_keys.openai_base_url = try alloc.print("http://127.0.0.1:{d}/v1", .{port});
    var switcher = model_switcher.ModelSwitcher.init(settings, io);
    defer switcher.deinit();

    const msgs = [_]provider_mod.Message{
        .{ .role = .user, .content = &.{.{ .text = "hi" }}, .timestamp = 0 },
    };

    // Provider #1 + keep-alive 请求 → 连接还池，节点反向指针指向 #1。
    {
        const prov = try switcher.getProvider();
        _ = prov.complete(&msgs, .{}) catch {};
    }
    // 切换 #1：停放 #1（修复前是 memcpy 拷贝，槽位被 null）。
    try switcher.switchModel("gpt-switch-b");
    // 重建 #2 + 请求（修复前 #2 复用 #1 的原槽位——悬垂制造现场）。
    {
        const prov = try switcher.getProvider();
        _ = prov.complete(&msgs, .{}) catch {};
    }
    // 切换 #2：freeRetired(#1)——用户 2026-11-19 `/model plan` 的崩帧。
    try switcher.switchModel("gpt-switch-a");
    try std.testing.expect(server.served.load(.monotonic) >= 2);
}
