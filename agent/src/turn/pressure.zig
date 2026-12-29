//! 上下文压力梯子——每次模型请求前跑一遍（2026-12-30 P65 Phase B4 从 repl.zig 的
//! 回合循环搬出，纯移动：逻辑一字未改，只是不再住在 4,000 行的 run() 里）。
//!   ≤75%     不动（COMPACT_ONSET；提示符 ≥80% 标红）
//!   >75%     LLM 深压（摘要 + 近 5 轮原文 + 瘦身）——信息以摘要滚动存续
//!   不可用    φ 截断 + 瘦身（maybeCompact 旧路径，有损兜底）
//!   仍 >92%  收窄保留窗（keep=2）再深压；再不行 φ 硬砍
//!   仍 >92%  病态（单条消息 / 系统提示自身超窗）——唯一断点（abort_turn）
//! 收敛性由 turn/history.zig 的滚动压缩不变量测试锁定。
const std = @import("std");
const llm = @import("../llm/mod.zig");
const turn_history = @import("history.zig");
const decision_trace = @import("../runtime/decision_trace.zig");
const op_log = @import("../checkpoint/op_log.zig");
const lineinput = @import("../util/lineinput.zig");
const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher;

/// 梯子要碰的会话状态。全部是指针：回合循环里的局部变量由调用方持有，梯子只改
/// `deep_compacts` / `ctx_warned` 两个计数与历史本身。
pub const Ctx = struct {
    history: *std.ArrayList(llm.Message),
    switcher: *ModelSwitcher,
    log: *op_log.OperationLog,
    alloc: std.mem.Allocator,
    /// 转写写入（经 live region）；`w` 是真实写入（regionStatus 用）。
    ow: *std.Io.Writer,
    w: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    total_input_tokens: *u64,
    total_output_tokens: *u64,
    facts_block: *?[]u8,
    token_calib: f64,
    deep_compacts: *u8,
    ctx_warned: *bool,
    live_trace: ?*decision_trace.DecisionTrace,
};

pub const Outcome = struct {
    /// 压缩后的（或未压的）历史 token 估算——调用方拿它当本轮的 est_ctx。
    est_ctx: u32,
    /// 一切手段用尽仍 >92%：回合到此为止。
    abort_turn: bool,
};

pub fn runPressureLadder(c: Ctx) !Outcome {
    // Compaction check + context estimate in one pass. (v0.7.6:
    // the old per-turn WRITE cap (15) is gone — the Claude-Code/
    // Codex model gates on CONTEXT PRESSURE, not write counts:
    // compaction runs first, and only when the estimate stays
    // above the guard AFTER compacting does the turn end. Long
    // multi-file tasks now run to completion inside one turn.)
    // P2.5 提炼优先压力梯子（2026-11-07 定纲：信息先提炼存续，
    // 截断只兜底，回合尽量不断——"任务能一直往下执行，信息能一直
    // 压缩"）。收敛性由 turn/history.zig 的滚动压缩不变量测试锁定。
    //   ≤75%     不动（COMPACT_ONSET；提示符 ≥80% 标红）
    //   >75%     LLM 深压（摘要+近5轮原文+瘦身）——信息以摘要滚动存续
    //   不可用    φ 截断 + 瘦身（maybeCompact 旧路径，有损兜底）
    //   仍 >92%  收窄保留窗（keep=2）再深压；再不行 φ 硬砍
    //   仍 >92%  病态（单条消息/系统提示自身超窗）——唯一断点
    var est_ctx: u32 = 0;
    // fix #3（2026-11-15 长链路效率）：每轮迭代重估。est_ctx 原先
    // 只在回合开始算一次、压缩分支内更新——回合内工具轮追加的
    // 消息对梯子全盲，长链路一路"ok"到撞网关 400，再走有损
    // phi 应急。现在增长可见，梯子按设计走 hybrid 提炼。O(n)
    // 扫描在历史有界的前提下可忽略（≤50 轮 × 有界消息数）。
    est_ctx = turn_history.estimateHistoryTokens(c.history.items);
    const ceiling = c.switcher.effectiveContextCeiling();
    // F2：梯子读校准刻度——字符估算 × 会话系数（首响应后归真）。
    var est_eff = turn_history.applyCalibration(est_ctx, c.token_calib);
    const level = turn_history.pressureLadder(est_eff, ceiling);

    // 提炼可用性：开关开 + provider 可达 + full 档（flash/本地
    // 档不付摘要往返）+ 预算未尽 + 历史够长（hybrid 无从下刀
    // 的短史走 φ）。
    const prov_ok = c.switcher.getProvider() catch null;
    const deep_ok = c.switcher.settings.auto_deep_compact and prov_ok != null and
        llm.provider.capabilityTier(c.switcher.modelName(), c.switcher.backend) == .full and
        c.deep_compacts.* < 2 and c.history.items.len > 8 and
        !turn_history.summaryBreakerOpen();

    if (level != .ok) {
        if (deep_ok and level == .extract) {
            c.deep_compacts.* += 1;
            const before_pct = est_eff * 100 / ceiling;
            std.Io.Writer.print(c.ow, "\x1b[2m  [上下文 {d}% — 自动提炼压缩（LLM 摘要 + 近5轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
            // 压缩是主线程上的同步 LLM 调用（长历史可达数十秒）
            // ——状态行先声明在做什么，否则这块是"死屏"窗口
            // （2026-12-09；动画做不了，先把"在等"说清楚）。
            lineinput.regionStatus(c.w, "⏳ 提炼压缩中 · LLM 摘要（长历史可能数十秒）· Esc 稍后可中断生成");
            std.Io.File.Writer.flush(c.file_writer) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
            turn_history.compactHistoryKeep(c.history, c.switcher, c.log, c.alloc, c.ow, c.file_writer, c.total_input_tokens, c.total_output_tokens, c.facts_block, "", turn_history.HYBRID_KEEP) catch {};
            est_ctx = turn_history.estimateHistoryTokens(c.history.items);
            est_eff = turn_history.applyCalibration(est_ctx, c.token_calib);
            if (c.live_trace) |t| {
                var tb: [96]u8 = undefined;
                const desc = std.mem.print(&tb, "deep ~{d}% -> ~{d}%", .{ before_pct, est_eff * 100 / ceiling }) catch "deep compact";
                decision_trace.addTraceStep(t, .context_assembly, 0.85, "context pressure", desc, "llm extraction", 0, c.alloc) catch {};
            }
        } else if (deep_ok and level == .emergency) {
            // 收窄保留窗再提炼：keep=2 是信息保全的最后一级。
            c.deep_compacts.* += 1;
            const before_pct = est_eff * 100 / ceiling;
            std.Io.Writer.print(c.ow, "\x1b[2m  [上下文 {d}% — 紧急提炼（摘要 + 近2轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
            lineinput.regionStatus(c.w, "⏳ 紧急提炼中 · LLM 摘要（长历史可能数十秒）");
            std.Io.File.Writer.flush(c.file_writer) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
            turn_history.compactHistoryKeep(c.history, c.switcher, c.log, c.alloc, c.ow, c.file_writer, c.total_input_tokens, c.total_output_tokens, c.facts_block, "", 2) catch {};
            est_ctx = turn_history.estimateHistoryTokens(c.history.items);
            est_eff = turn_history.applyCalibration(est_ctx, c.token_calib);
            if (c.live_trace) |t| {
                var tb: [96]u8 = undefined;
                const desc = std.mem.print(&tb, "emergency keep=2 ~{d}% -> ~{d}%", .{ before_pct, est_eff * 100 / ceiling }) catch "emergency compact";
                decision_trace.addTraceStep(t, .context_assembly, 0.9, "context pressure", desc, "llm extraction (narrow)", 0, c.alloc) catch {};
            }
        }

        // 压后目标（2026-11-08）：压完要真的小——首轮深压后仍
        // >45% 且预算未尽，收窄保留窗再压一轮（回合内工具结果
        // 折叠由 applyHybridLayout 统一处理）。原先 <75% 即停。
        if (c.deep_compacts.* == 1 and level == .extract) {
            const pct_now = @as(f64, @floatFromInt(est_eff)) / @as(f64, @floatFromInt(ceiling));
            const prov2 = c.switcher.getProvider() catch null;
            // 熔断器开着就不发（第三轮复审 I-4）：首轮深压刚把熔断器打满时，
            // 这第二发温度 0、同一份转录，多半再失败一次——白付。
            if (pct_now > turn_history.POST_COMPACT_TARGET and prov2 != null and
                !turn_history.summaryBreakerOpen() and
                c.switcher.settings.auto_deep_compact and
                llm.provider.capabilityTier(c.switcher.modelName(), c.switcher.backend) == .full and
                c.history.items.len > 8)
            {
                c.deep_compacts.* += 1;
                const before_pct = est_eff * 100 / ceiling;
                std.Io.Writer.print(c.ow, "\x1b[2m  [压后仍 {d}%（目标 ≤45%）— 收窄再提炼（摘要 + 近2轮原文）…]\x1b[0m\n", .{before_pct}) catch {};
                lineinput.regionStatus(c.w, "⏳ 收窄再提炼中 · LLM 摘要（长历史可能数十秒）");
                std.Io.File.Writer.flush(c.file_writer) catch {};
                try std.Io.File.Writer.flush(c.file_writer);
                turn_history.compactHistoryKeep(c.history, c.switcher, c.log, c.alloc, c.ow, c.file_writer, c.total_input_tokens, c.total_output_tokens, c.facts_block, "", 2) catch {};
                est_ctx = turn_history.estimateHistoryTokens(c.history.items);
                est_eff = turn_history.applyCalibration(est_ctx, c.token_calib);
            }
        }

        // 提炼不可用/没压够 → φ 截断 + 瘦身（有损兜底）。ceiling
        // 透传：用户配置的窗口（effectiveContextCeiling）优先于
        // 静态表，否则 override 下 phi 的内部门槛永远不满足。
        // 闭环修复 ②（2026-11-15 审计）：maybeCompact 内部用【裸
        // 估算】对 61.8%×ceiling 的门槛，而梯子用【校准值】——
        // calib>1.22 时会「梯子说必须压、phi 按兵不动」，随后被
        // 误诊为『提炼与截断均已用尽』。把 ceiling÷calib 传入：
        // 裸估算对 ceiling/calib ⟺ 校准估算对 ceiling，两把尺
        // 子归一（token_calib 夹逼 [0.5,3.0]，除法无溢出）。
        if (turn_history.pressureLadder(est_eff, ceiling) != .ok) {
            const phi_ceiling: u32 = @max(1, @as(u32, @intFromFloat(@as(f64, @floatFromInt(ceiling)) / c.token_calib)));
            const cmp_ev = turn_history.maybeCompact(c.history, c.alloc, c.ow, c.file_writer, c.log, c.facts_block, c.switcher.modelName(), c.switcher.backend, phi_ceiling);
            est_ctx = cmp_ev.tokens;
            est_eff = turn_history.applyCalibration(est_ctx, c.token_calib);
            if (cmp_ev.compacted) {
                if (c.live_trace) |t| {
                    var tb: [96]u8 = undefined;
                    const desc = std.mem.print(&tb, "phi+slim ~{d} -> ~{d} tok", .{ cmp_ev.before_tokens, cmp_ev.tokens }) catch "phi+slim";
                    decision_trace.addTraceStep(t, .context_assembly, 0.8, "context pressure", desc, "auto-compaction", 0, c.alloc) catch {};
                }
            }
        }

        // 唯一断点：一切手段后仍 >92% —— 病态情形（单条消息或
        // 系统提示自身超窗，压缩无从下手）。
        const pct_final = @as(f64, @floatFromInt(est_eff)) / @as(f64, @floatFromInt(ceiling));
        if (pct_final > 0.92) {
            const pct100: u32 = @intFromFloat(pct_final * 100.0);
            std.Io.Writer.print(c.ow, "\x1b[2m  [上下文 {d}% — 提炼与截断均已用尽仍超窗（单条消息/系统提示过大？）。本回合到此为止，发送新消息继续；/clear 可立即释放]\x1b[0m\n", .{pct100}) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
            return .{ .est_ctx = est_ctx, .abort_turn = true };
        }
        if (!c.ctx_warned.*) {
            c.ctx_warned.* = true;
            std.Io.Writer.print(c.ow, "\x1b[2m  [上下文已压缩至 {d}% — 继续本回合]\x1b[0m\n", .{est_eff * 100 / ceiling}) catch {};
            try std.Io.File.Writer.flush(c.file_writer);
        }
    }
    return .{ .est_ctx = est_ctx, .abort_turn = false };
}
