/// φ-based knowledge condensation — the golden ratio (~0.618) determines optimal compression.
/// Fibonacci hashing gives the most uniform key distribution possible.
/// Golden section search finds optima with minimal evaluations.
const std = @import("std");
const constants = @import("constants.zig");

/// Golden section search — finds the minimum of a unimodal function in [a, b].
/// Each iteration eliminates φ ≈ 61.8% of the remaining interval.
/// Returns the x value that minimizes f(x).
pub fn goldenSectionSearch(
    comptime F: type,
    f: *const fn (F, f64) f64,
    ctx: F,
    a: f64,
    b: f64,
    tolerance: f64,
) f64 {
    const inv_phi = 1.0 / constants.PHI_INVERSE; // ≈ 0.618
    var lo = a;
    var hi = b;
    var c = hi - inv_phi * (hi - lo);
    var d = lo + inv_phi * (hi - lo);

    var iterations: usize = 0;
    const max_iterations = 100; // safety bound

    while ((hi - lo) > tolerance and iterations < max_iterations) : (iterations += 1) {
        if (f(ctx, c) < f(ctx, d)) {
            hi = d;
        } else {
            lo = c;
        }
        c = hi - inv_phi * (hi - lo);
        d = lo + inv_phi * (hi - lo);
    }
    return (lo + hi) / 2.0;
}

/// Compute condensation target count using golden ratio.
/// Each condensation pass reduces to φ ≈ 61.8% of original.
pub fn condensationTarget(original_count: usize) usize {
    if (original_count == 0) return 0;
    // Floor (truncate): the common denominator of all phi tests (61.8 -> 61).
    const target = @as(f64, @floatFromInt(original_count)) * constants.PHI;
    return @max(1, @as(usize, @intFromFloat(target)));
}

/// Golden ratio pruning threshold: edges with weight < φ × max_weight are pruned.
pub fn pruningThreshold(max_weight: f64) f64 {
    return max_weight * constants.PHI;
}

test "goldenSectionSearch finds minimum" {
    const f = struct {
        fn eval(_: void, x: f64) f64 {
            return (x - 3.0) * (x - 3.0); // minimum at x=3
        }
    }.eval;
    const result = goldenSectionSearch(void, f, {}, 0, 10, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), result, 1e-4);
}

test "condensationTarget" {
    try std.testing.expectEqual(@as(usize, 618), condensationTarget(1000));
    // Floor semantics: 100 x 0.618 = 61.8 -> 61 (matches compaction's test).
    try std.testing.expectEqual(@as(usize, 61), condensationTarget(100));
    try std.testing.expectEqual(@as(usize, 1), condensationTarget(1));
    try std.testing.expectEqual(@as(usize, 0), condensationTarget(0));
}

test "pruningThreshold" {
    const t = pruningThreshold(1.0);
    try std.testing.expectApproxEqAbs(constants.PHI, t, 1e-10);
}
