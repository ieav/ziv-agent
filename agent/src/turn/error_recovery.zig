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

pub const RecoveryChoice = enum {
    retry,
    compact_retry,
    switch_model,
    ignore,
};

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

/// Errors where the selector makes no sense: the user cancelled on
/// purpose, or nothing can be retried (nothing sent).
///
/// DEAD CODE NOTICE (2026-11-13): selectorEligible/offerMenu lost their
/// last production caller in 238b204 (the error surface became one red
/// label + Esc takeback). Kept for the day a recovery UI returns — with
/// ONE contract change to respect: if re-wired MID-TURN, menu.select's
/// modalExit no longer re-arms the turn's live region, so regionStatus
/// no-ops for the rest of the turn (status row vanishes). Re-arm
/// explicitly (regionBegin) after a mid-turn menu, the way
/// turn/ask.zig's gates do.
pub fn selectorEligible(err: anyerror) bool {
    return switch (err) {
        // EscCancelled: the user stopped this on purpose; MissingApiKey:
        // a config problem no retry/model choice fixes mid-turn. TTFT
        // give-ups DO offer the selector (2026-11-07): a sustained
        // no-first-byte outage is exactly when 换模型 matters.
        error.EscCancelled, error.MissingApiKey => false,
        else => true,
    };
}

/// Arrow-key selector over the four recovery moves. Esc/q → null (treated
/// as ignore by the caller). Single-key reads — safe under the session-raw
/// terminal (same contract as /resume's picker).
pub fn offerMenu(w: *std.Io.Writer, r: *std.Io.Reader, file_writer: *std.Io.File.Writer) ?RecoveryChoice {
    const items = [_][]const u8{
        "重试本回合",
        "压缩历史后重试（φ 截断 + 工具结果瘦身）",
        "换模型（选择器）",
        "忽略 — 结束本回合，输入区预填「继续」",
    };
    const picked = (menu.select(w, r, file_writer, "如何处理这个错误？", &items, 0) catch null) orelse return null;
    return switch (picked) {
        0 => .retry,
        1 => .compact_retry,
        2 => .switch_model,
        else => .ignore,
    };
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

test "selectorEligible excludes deliberate cancels and config problems" {
    try std.testing.expect(!selectorEligible(error.EscCancelled));
    try std.testing.expect(!selectorEligible(error.MissingApiKey));
    try std.testing.expect(selectorEligible(error.RateLimit));
    try std.testing.expect(selectorEligible(error.NetworkTimeout));
    // TTFT give-up now reaches the selector (sustained-outage 换模型 path).
    try std.testing.expect(selectorEligible(error.FirstByteTimeout));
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
