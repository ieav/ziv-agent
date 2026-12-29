//! Error recovery — P4's unified auto-fix ladder + the interactive choice
//! menu. The auto ladder runs BEFORE anything user-facing (429/timeout →
//! exponential backoff retry, capped per turn); when the ladder is spent
//! (or the error has no auto fix), the classified report prints and the
//! selector offers [1]重试 [2]压缩后重试 [3]换模型 [4]忽略 — the design
//! §五 "user chooses how to proceed" that previously only displayed
//! numbered suggestions.

const std = @import("std");
const menu = @import("../util/menu.zig");

pub const MAX_AUTO_RETRIES: u8 = 2;

pub const Backoff = struct {
    ms: u32,
    /// Human label for the retry notice (e.g. "429 限流").
    reason: []const u8,
};

/// Pure policy: which transient errors get an automatic backoff retry, and
/// how long to wait. `retries_used` counts THIS turn's auto retries so far
/// (exponential: 1s, 2s). Returns null when auto-fix is off, the budget is
/// spent, or the error is not transient (selector territory).
/// 网关过载 / 重启中（408 / 502 / 503 / 504）的梯子（2026-12-15）：网关重启
/// 通常要几秒到十几秒，1s/2s 的通用梯子等不到它回来——给 2/4/8s 共 3 次。
/// 等待期间 Esc 可取消（与 429 同一条 waitInterruptible）。
pub const GATEWAY_WAITS_MS: [3]u32 = .{ 2_000, 4_000, 8_000 };

pub fn backoffPlan(err: anyerror, auto_fix_on: bool, retries_used: u8) ?Backoff {
    if (!auto_fix_on) return null;
    if (err == error.GatewayOverloaded) {
        if (retries_used >= GATEWAY_WAITS_MS.len) return null;
        return .{ .ms = GATEWAY_WAITS_MS[retries_used], .reason = "网关 5xx" };
    }
    if (retries_used >= MAX_AUTO_RETRIES) return null;
    const reason: []const u8 = switch (err) {
        error.RateLimit => "429 限流",
        error.NetworkTimeout => "网络超时",
        error.ConnectionRefused => "连接被拒",
        error.ConnectionResetByPeer => "连接被重置",
        else => return null,
    };
    const ms: u32 = if (retries_used == 0) 1000 else 2000;
    return .{ .ms = ms, .reason = reason };
}

/// 账户并发占满（网关 429 + 错误码 1302）的专用梯子。它与配额型限流
/// 不是一回事：等的是"同一账户上别的请求跑完"——一次生成几十秒是常态，
/// 1s/2s 的通用梯子必然耗尽，整个回合以 [API Error: RateLimit] 收场
/// （2026-12-06 基准实测：与另一个客户端共用账户时必现）。
pub const ACCOUNT_LIMIT_WAITS_MS: [4]u32 = .{ 5_000, 15_000, 30_000, 60_000 };

/// 网关错误详情是不是"账户并发已达上限"（智谱错误码 1302）。
pub fn isAccountConcurrencyLimit(detail: []const u8) bool {
    return std.mem.indexOf(u8, detail, "1302") != null or std.mem.indexOf(u8, detail, "并发") != null;
}

/// backoffPlan 的并发感知版：`account_limited`（调用方由错误详情判定）
/// 且是 429 时走 ACCOUNT_LIMIT_WAITS_MS，其余与 backoffPlan 完全一致。
pub fn backoffPlanFor(err: anyerror, auto_fix_on: bool, retries_used: u8, account_limited: bool) ?Backoff {
    if (!auto_fix_on) return null;
    if (err == error.RateLimit and account_limited) {
        if (retries_used >= ACCOUNT_LIMIT_WAITS_MS.len) return null;
        return .{ .ms = ACCOUNT_LIMIT_WAITS_MS[retries_used], .reason = "账户并发已满" };
    }
    return backoffPlan(err, auto_fix_on, retries_used);
}

// ── tests ────────────────────────────────────────────────────────────

test "backoffPlan: transient errors back off exponentially, others don't" {
    // Auto-fix off → never.
    try std.testing.expect(backoffPlan(error.RateLimit, false, 0) == null);
    // Transient ladder: 1s then 2s, then budget spent.
    const b1 = backoffPlan(error.RateLimit, true, 0).?;
    try std.testing.expectEqual(@as(u32, 1000), b1.ms);
    const b2 = backoffPlan(error.NetworkTimeout, true, 1).?;
    try std.testing.expectEqual(@as(u32, 2000), b2.ms);
    try std.testing.expect(backoffPlan(error.RateLimit, true, 2) == null);
    // Non-transient errors go straight to the selector.
    try std.testing.expect(backoffPlan(error.ContextOverflow, true, 0) == null);
    try std.testing.expect(backoffPlan(error.EscCancelled, true, 0) == null);
    // Connection-class errors count as transient.
    try std.testing.expect(backoffPlan(error.ConnectionRefused, true, 0) != null);
    // 网关 5xx：自己的 2/4/8s 梯子，3 次后用尽；关掉 auto-fix 不重试。
    try std.testing.expectEqual(@as(u32, 2000), backoffPlan(error.GatewayOverloaded, true, 0).?.ms);
    try std.testing.expectEqual(@as(u32, 4000), backoffPlan(error.GatewayOverloaded, true, 1).?.ms);
    try std.testing.expectEqual(@as(u32, 8000), backoffPlan(error.GatewayOverloaded, true, 2).?.ms);
    try std.testing.expect(backoffPlan(error.GatewayOverloaded, true, 3) == null);
    try std.testing.expect(backoffPlan(error.GatewayOverloaded, false, 0) == null);
    // 500 不是瞬时错误：不重试。
    try std.testing.expect(backoffPlan(error.ServerError, true, 0) == null);
}

test "backoff ladder: quota 429 keeps 1s/2s, account concurrency waits it out" {
    // 通用梯子不变（网络超时/配额型 429）。
    const quick = backoffPlanFor(error.RateLimit, true, 0, false).?;
    try std.testing.expectEqual(@as(u32, 1000), quick.ms);
    try std.testing.expect(backoffPlanFor(error.RateLimit, true, MAX_AUTO_RETRIES, false) == null);
    try std.testing.expect(backoffPlanFor(error.NetworkTimeout, true, 0, true).?.ms == 1000);
    try std.testing.expect(backoffPlanFor(error.RateLimit, false, 0, true) == null);
    // 账户并发：5s → 15s → 30s → 60s，然后才放弃（共等 110s）。
    const waits = [_]u32{ 5_000, 15_000, 30_000, 60_000 };
    for (waits, 0..) |ms, used| {
        const plan = backoffPlanFor(error.RateLimit, true, @intCast(used), true).?;
        try std.testing.expectEqual(ms, plan.ms);
        try std.testing.expectEqualStrings("账户并发已满", plan.reason);
    }
    try std.testing.expect(backoffPlanFor(error.RateLimit, true, 4, true) == null);
}

test "isAccountConcurrencyLimit reads the gateway's own wording" {
    try std.testing.expect(isAccountConcurrencyLimit("OpenAI stream: status=429 {\"error\":{\"code\":\"1302\",\"message\":\"您的账户已达到速率限制，请您控制请求频率\"}}"));
    try std.testing.expect(isAccountConcurrencyLimit("当前模型并发数已达账户上限"));
    try std.testing.expect(!isAccountConcurrencyLimit("OpenAI stream: status=429 {\"error\":{\"code\":\"1113\",\"message\":\"too many requests\"}}"));
    try std.testing.expect(!isAccountConcurrencyLimit(""));
}

/// 回合循环里一次 LLM 失败的处置决定（2026-12-30 P65 Phase B5：分流逻辑从 repl.zig
/// 搬出，判定顺序与 repl 原有代码逐项一致；UI——等待、撤回、红标签——留在 repl）。
pub const FailureAction = union(enum) {
    /// Esc：用户打断——撤回输入、结束回合。
    esc_takeback,
    /// 首字节超时且还有重试：退避 backoff_s 秒（1 / 2）后原样重发。
    retry_ttft: u8,
    /// 上下文溢出第一次：φ 截断 + 工具结果瘦身后重发（每次回合一次）。
    compact_overflow,
    /// 429 / 网络类 / 网关 5xx：按对应梯子退避后重发。
    retry_backoff: struct { plan: Backoff, max_retries: usize, account_limited: bool },
    /// 带图请求被网关 400：去掉图按纯文字重发一次（每会话一次）。
    strip_images,
    /// 其余：一行红标签结束回合，下一步交给用户（Esc 撤回 / 换模型 / 压缩）。
    fatal,
};

pub const FailureState = struct {
    ttft_retries: u8,
    auto_fix_retries: u8,
    auto_fix: bool,
    overflow_compacted: bool,
    images_rejected: bool,
    has_images: bool,
};

/// 纯函数：错误 + 当前重试状态 → 处置。`detail` 是 provider 的错误详情
/// （账户并发 1302 的判定要看它）。
pub fn classifyFailure(err: anyerror, detail: []const u8, st: FailureState) FailureAction {
    if (err == error.EscCancelled) return .esc_takeback;
    if (err == error.FirstByteTimeout and st.ttft_retries < 2) return .{ .retry_ttft = @intCast(st.ttft_retries + 1) };
    if (err == error.ContextOverflow and !st.overflow_compacted) return .compact_overflow;
    const account_limited = err == error.RateLimit and isAccountConcurrencyLimit(detail);
    if (backoffPlanFor(err, st.auto_fix, st.auto_fix_retries, account_limited)) |plan| {
        const max_retries: usize = if (account_limited)
            ACCOUNT_LIMIT_WAITS_MS.len
        else if (err == error.GatewayOverloaded)
            GATEWAY_WAITS_MS.len
        else
            MAX_AUTO_RETRIES;
        return .{ .retry_backoff = .{ .plan = plan, .max_retries = max_retries, .account_limited = account_limited } };
    }
    if (err == error.InvalidRequest and !st.images_rejected and st.has_images) return .strip_images;
    return .fatal;
}

test "classifyFailure: order of the ladder — esc, ttft, overflow, backoff, images, fatal" {
    const mk = struct {
        fn f(ttft: u8, overflow: bool, img_rej: bool, has_img: bool, fix: bool) FailureState {
            return .{ .ttft_retries = ttft, .auto_fix_retries = 0, .auto_fix = fix, .overflow_compacted = overflow, .images_rejected = img_rej, .has_images = has_img };
        }
    }.f;
    const st = mk(0, false, false, false, true);
    try std.testing.expect(classifyFailure(error.EscCancelled, "", st) == .esc_takeback);
    try std.testing.expectEqual(FailureAction{ .retry_ttft = 1 }, classifyFailure(error.FirstByteTimeout, "", st));
    try std.testing.expect(classifyFailure(error.FirstByteTimeout, "", mk(2, false, false, false, true)) == .fatal);
    try std.testing.expect(classifyFailure(error.ContextOverflow, "", st) == .compact_overflow);
    try std.testing.expect(classifyFailure(error.ContextOverflow, "", mk(0, true, false, false, true)) == .fatal);
    try std.testing.expect(classifyFailure(error.RateLimit, "", st) == .retry_backoff);
    // 账户并发 1302 → 长梯子
    const acc = classifyFailure(error.RateLimit, "code 1302", st);
    try std.testing.expect(acc == .retry_backoff and acc.retry_backoff.account_limited and acc.retry_backoff.max_retries == ACCOUNT_LIMIT_WAITS_MS.len);
    try std.testing.expect(classifyFailure(error.GatewayOverloaded, "", st).retry_backoff.max_retries == GATEWAY_WAITS_MS.len);
    // auto_fix 关 → 不重试
    try std.testing.expect(classifyFailure(error.RateLimit, "", mk(0, false, false, false, false)) == .fatal);
    try std.testing.expect(classifyFailure(error.InvalidRequest, "", mk(0, false, false, true, true)) == .strip_images);
    try std.testing.expect(classifyFailure(error.InvalidRequest, "", mk(0, false, true, true, true)) == .fatal);
    try std.testing.expect(classifyFailure(error.ServerError, "", st) == .fatal);
}
