/// e-based growth control — uses sigmoid, exponential decay, and logistic functions
/// to bound all expansion in the system. Nature's growth limit applied to agent resources.
const std = @import("std");
const constants = @import("constants.zig");

/// Sigmoid function: σ(x) = 1 / (1 + e^(-x))
/// Maps any real to (0, 1). Used for resource pressure scoring, confidence bounds.
pub fn sigmoid(x: f64) f64 {
    // Clamp to avoid overflow in @exp
    const clamped = std.math.clamp(x, -500, 500);
    return 1.0 / (1.0 + @exp(-clamped));
}

/// Exponential decay: value(t) = initial × e^(-λ × t)
/// Used for knowledge relevance, memory access frequency, exploration epsilon.
pub fn expDecay(initial: f64, lambda: f64, t: f64) f64 {
    return initial * @exp(-lambda * t);
}

/// Retry delay with exponential backoff using e base:
/// delay = min(base × e^(attempt × ln(2)), max_delay)
/// Equivalent to base × 2^attempt but smoother derivation.
pub fn retryDelay(base_ms: u64, attempt: u32, max_delay_ms: u64) u64 {
    const exponent = @as(f64, @floatFromInt(attempt)) * std.math.ln2;
    const raw = @as(f64, @floatFromInt(base_ms)) * @exp(exponent);
    const capped = std.math.clamp(raw, 0, @as(f64, @floatFromInt(max_delay_ms)));
    return @intFromFloat(@round(capped));
}

/// Compute the effective max concurrent tasks given current queue pressure.
/// Uses logistic growth bounded by hardware limit.
pub fn effectiveConcurrency(current_load: usize, hw_threads: usize) usize {
    if (hw_threads <= 1) return 1;
    // Auto (load=0): half the cores, bounded [1, 8]. The old logisticCap
    // formula returned sigmoid(-6)×hw ≈ 0.002×hw for every machine, so the
    // pool always ran exactly one worker — parallelism in name only. (Safe
    // to raise now that BoundedMPSC.pop is multi-consumer safe.)
    if (current_load == 0) return @min(8, @max(1, hw_threads / 2));
    // Under load: e-shaped hyperbolic decay reserves headroom as the queue
    // fills: workers = hw / (1 + load/hw).
    const load_ratio = @as(f64, @floatFromInt(current_load)) / @as(f64, @floatFromInt(hw_threads));
    const scaled = @as(f64, @floatFromInt(hw_threads)) / (1.0 + load_ratio);
    return @max(1, @as(usize, @intFromFloat(@round(scaled))));
}

test "sigmoid bounds" {
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), sigmoid(0), 1e-10);
    try std.testing.expect(sigmoid(100) > 0.99);
    try std.testing.expect(sigmoid(-100) < 0.01);
    try std.testing.expect(sigmoid(1) > 0.5 and sigmoid(1) < 1.0);
    try std.testing.expect(sigmoid(-1) > 0.0 and sigmoid(-1) < 0.5);
}

test "expDecay" {
    const half_life = expDecay(1.0, std.math.ln2, 1.0);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), half_life, 1e-10);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), expDecay(1.0, 0, 100), 1e-10);
    try std.testing.expect(expDecay(1.0, 1.0, 10) < 0.001);
}

test "retryDelay" {
    try std.testing.expectEqual(@as(u64, 500), retryDelay(500, 0, 60000));
    const d1 = retryDelay(500, 1, 60000);
    try std.testing.expect(d1 >= 900 and d1 <= 1100); // ~1000
    const d5 = retryDelay(500, 10, 60000);
    try std.testing.expect(d5 <= 60000); // capped
}

test "effectiveConcurrency" {
    const c0 = effectiveConcurrency(0, 8);
    try std.testing.expect(c0 >= 1);
    const c_full = effectiveConcurrency(8, 8);
    try std.testing.expect(c_full <= 8);
    const c_over = effectiveConcurrency(16, 8);
    try std.testing.expect(c_over <= 8);
}
