//! Session memory operations — the extraction cluster carved out of
//! repl.zig (P1 step 5, pure move): session-fact extraction (LLM primary +
//! keyword fallback; "lessons learned" ride along since 2026-12-11, when
//! the separate reflection engine was folded into extraction), memory
//! decay / health cron tasks, /memory /research /diagnose command bodies.
//! Turn-loop wiring stays in repl.zig.

const std = @import("std");
const llm = @import("../llm/mod.zig");
const compaction = @import("../llm/compaction.zig");
const embedding_mod = @import("../util/embedding.zig");
const memory_mod = @import("../memory/mod.zig");
const vec_dedup = @import("../memory/vec_dedup.zig");
const injection_mod = @import("../memory/injection.zig");
const extraction_mod = @import("../memory/extraction.zig");
const worth = @import("../memory/worth.zig");
const knowledge_graph = @import("../knowledge/graph.zig");
const task_mod = @import("../task/mod.zig");
const util_time = @import("../util/time.zig");
const rss_mod = @import("../util/rss.zig");
const logger = @import("../util/log.zig");
const effort_mod = @import("../llm/effort.zig");
const menu = @import("../util/menu.zig");
const math_mod = @import("../math/mod.zig");
const env = @import("../util/env.zig");
const system_dirs = @import("../util/system_dirs.zig");
const self_diagnostic = @import("../runtime/self_diagnostic.zig");
const decision_trace = @import("../runtime/decision_trace.zig");
const runtime_monitor = @import("../runtime/monitor.zig");
const runtime_rules = @import("../runtime/rules.zig");
const agent_dispatch = @import("../tools/agent_dispatch.zig");
const knowledge_search = @import("../knowledge/search.zig");
const researcher_mod = @import("../research/optimization_researcher.zig");
const database_mod = @import("../storage/database.zig");
const session_notes = @import("../tools/notes_store.zig");
const memory_forget = @import("../tools/memory_forget.zig");
const memory_search = @import("../tools/memory_search.zig");
const fs_ops = @import("../util/fs_ops.zig");
const repl_mod = @import("../repl.zig");

const ModelSwitcher = @import("../session/model_switcher.zig").ModelSwitcher; // 直接取定义处（2026-12-29，P65 Phase A1：不再经 repl.zig 转手）
const allocator = std.heap.smp_allocator; // test-path only; same stateless global as repl.zig

/// T2.3 noise gate: mostly punctuation/symbols carries no signal but
/// scores like real content in the hash-wordbag ranking and φ condensation.
/// 2026-12-11 挪进 memory/worth.zig（入库前过滤的一部分），这里留名引用。
pub const isLowSignal = worth.isLowSignal;

fn splitTokens(text: []const u8, out: *[16][]const u8) usize {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r,.;:!?()[]{}\"'`");
    while (it.next()) |t| {
        if (n >= out.len) break;
        out[n] = t;
        n += 1;
    }
    return n;
}

/// Bag-Jaccard over whitespace tokens (approximation, allocation-free).
fn jaccardTokens(a: []const u8, b: []const u8) f64 {
    var ta: [16][]const u8 = undefined;
    var tb: [16][]const u8 = undefined;
    const na = splitTokens(a, &ta);
    const nb = splitTokens(b, &tb);
    if (na == 0 or nb == 0) return if (na == nb) 1.0 else 0.0;
    var inter: usize = 0;
    for (ta[0..na]) |x| {
        for (tb[0..nb]) |y| {
            if (std.mem.eql(u8, x, y)) {
                inter += 1;
                break;
            }
        }
    }
    const union_n: usize = na + nb - inter;
    return @as(f64, @floatFromInt(inter)) / @as(f64, @floatFromInt(union_n));
}

/// T2.3 near-duplicate: the store's content-hash only catches EXACT
/// repeats — re-extracted variants (same words, one changed) used to all
/// enter φ condensation and crowd out distinct facts.
fn isNearDuplicate(accepted: []const extraction_mod.ExtractedFact, content: []const u8) bool {
    for (accepted) |a| {
        if (jaccardTokens(a.content, content) > 0.8) return true;
    }
    return false;
}

/// harness 代注入的 user 帧：plan 模式契约、后台通知合并帧、@引用展开（都以
/// `<system-reminder>` 开头）和技能正文（`[Skill: ` 开头）。它们不是用户说过
/// 的话——提取与关键词兜底都要跳过（2026-11-27 记忆修复批次 #3）：旧实现
/// 把技能正文和 @进来的文件内容当用户发言扫关键词。
/// 2026-11-27 修复批 B5：判定与「技能帧保留 Task 段」统一收进 llm/frame.zig，
/// 话题向量与关键事实提炼共用同一份。
pub const isHarnessFrame = llm.frame.isHarnessFrame;
pub const skillTaskText = llm.frame.skillTaskText;

/// 提取专用的转录（2026-11-27 记忆修复批次 #3）。与 compaction.renderTranscript
/// 的差别：
///   · 不含 system 消息——系统提示 = 身份 + 上次注入的记忆 + 规则文件。混进
///     提取输入，等于让模型把旧记忆和规则再"提取"一遍；空会话也是因为它
///     本身就超过 200 B 的存档门槛而被存档、白付一次模型调用。
///   · 不含 harness 代注入帧（isHarnessFrame）；技能帧只保留用户写的
///     Task 段（B5——旧实现整条跳过，`/bug-fix 登录接口报 500` 里的用户
///     原话进不了提取）。
///   · 工具调用参数与工具结果只留头部：转录只取末尾 24K，两条大结果就能把
///     整段对话挤出窗口。
/// 保留块里用户原话条的定界（与 turn/history.zig 的 buildKeptBlock 同一份
/// 字面；那边是唯一事实源，这里只读）。
const kept_user_open = "<ziv:user-said>\n";
const kept_user_close = "\n</ziv:user-said>";

/// system 消息上的保留块里，被压缩收走的用户原话——渲染成转录开头的
/// `[user]` 行（2026-12-10）。提取输入不含 system，而压缩之后用户的任务与
/// 途中的纠正只剩摘要里的一句转述：2026-12-10 的一份真实存档第一行就是
/// 工具调用，原始任务在转录里根本不出现。
fn writeKeptUserSaid(pw: *std.Io.Writer, messages: []const llm.Message) !void {
    if (messages.len == 0) return;
    var found = false;
    for (messages[0].content) |block| {
        if (block != .text) continue;
        var rest = block.text;
        while (std.mem.indexOf(u8, rest, kept_user_open)) |at| {
            const body_start = at + kept_user_open.len;
            const end = std.mem.indexOfPos(u8, rest, body_start, kept_user_close) orelse break;
            if (!found) {
                try pw.writeAll(KEPT_USER_HEADER);
                found = true;
            }
            try pw.print("[user] {s}\n", .{std.mem.trim(u8, rest[body_start..end], "\r")});
            rest = rest[end + kept_user_close.len ..];
        }
    }
}

pub const KEPT_USER_HEADER = "— user messages from before the compacted part of this session (verbatim, oldest first) —\n";

fn renderExtractionTranscript(alloc: std.mem.Allocator, messages: []const llm.Message) ![]u8 {
    const tool_head: usize = 400;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const pw = &aw.writer;
    try writeKeptUserSaid(pw, messages);
    for (messages) |msg| {
        if (msg.role == .system) continue;
        if (isHarnessFrame(msg)) {
            // 技能帧里用户真正写的 Task 保留（B5）；其余 harness 帧整条跳过。
            if (skillTaskText(msg)) |task| try pw.print("[user] {s}\n", .{task});
            continue;
        }
        const label = switch (msg.role) {
            .user => "user",
            .assistant => "assistant",
            .tool => "tool",
            .system => "system",
        };
        for (msg.content) |block| {
            switch (block) {
                // 上一版摘要（user 角色、模型写的）不进转录：以 [user] 的身份
                // 出现，提取会把它当成用户说过的话。
                .text => |t| if (msg.role == .user and compaction.isSummaryText(t)) continue else try pw.print("[{s}] {s}\n", .{ label, t }),
                .thinking => {},
                // 图片不进提取转录：只留一行说明（提取模型不看图）。
                .image => |img| try pw.print("[{s}] [image{s}{s}]\n", .{ label, if (img.source.len > 0) ": " else "", img.source }),
                .tool_use => |tu| {
                    const input_json = std.json.Stringify.valueAlloc(alloc, tu.input, .{}) catch "{}";
                    defer alloc.free(input_json);
                    try pw.print("[{s}] calls tool {s} {s}{s}\n", .{ label, tu.name, headOf(input_json, tool_head), cutMark(input_json, tool_head) });
                },
                .tool_result => |tr| {
                    const tag: []const u8 = if (tr.is_error) "tool error" else "tool result";
                    try pw.print("[{s}] {s}{s}\n", .{ tag, headOf(tr.content, tool_head), cutMark(tr.content, tool_head) });
                },
            }
        }
    }
    // 会话笔记段放最后：提取只看转录末尾 24K，末尾一定在窗口里（#15）。
    if (sessionNotesForExtraction(alloc)) |notes_part| {
        defer alloc.free(notes_part);
        try pw.writeAll(notes_part);
    }
    var list = aw.toArrayList();
    return list.toOwnedSlice(alloc);
}

/// 前 `limit` 字节，切口回退到 UTF-8 边界。
fn headOf(text: []const u8, limit: usize) []const u8 {
    if (text.len <= limit) return text;
    var cut = limit;
    while (cut > 0 and (text[cut] & 0xC0) == 0x80) cut -= 1;
    return text[0..cut];
}

/// 被截短时给模型看的标记（没截短就是空串）。
fn cutMark(text: []const u8, limit: usize) []const u8 {
    return if (text.len > limit) " …[truncated]" else "";
}

/// LLM-extracted session payload (facts + real entity/relation graph).
/// All strings owned by the list allocator; deinit frees everything.
const LlmExtraction = struct {
    facts: std.ArrayList(extraction_mod.ExtractedFact) = .empty,
    entities: std.ArrayList(ExtractedEntity) = .empty,
    relations: std.ArrayList(ExtractedRelation) = .empty,
    /// 各窗的事实在 facts 里的下标范围，**按回复里的窗序**（最新在前）。入库
    /// 时逆序遍历窗块、块内正序——见 applyLlmExtraction（第三轮复审 A-3）。
    windows: std.ArrayList(FactSpan) = .empty,
    /// 窗范围没记全（内存不足）：入库时退回"整批正序"，不让任何事实漏在所有
    /// 窗范围之外。
    windows_broken: bool = false,
    /// 回复里没有任何可用内容（没有 JSON、也没有可抢救的 facts）的窗数。
    /// 这些窗对应的那段对话，事实没有提出来——入库提示要如实带上。
    skipped_windows: usize = 0,
    /// 根本没来得及请求的窗数（同步档死线 / 中途出错，第五轮复审 Y-1）。与
    /// skipped_windows 分开说：一个是"模型没给"，一个是"没问"。
    unattempted_windows: usize = 0,
    /// 这批事实来自哪次会话（存档的 stem，毫秒时间戳）：比库里那条**早**的
    /// "改口"不覆盖（第五轮复审 I-2——存档补提可以晚于新会话的事实入库）。
    /// null = 现在（同步档）。
    origin_ms: ?i64 = null,

    fn deinit(self: *LlmExtraction, alloc: std.mem.Allocator) void {
        for (self.facts.items) |f| {
            alloc.free(f.content);
            for (f.supersedes) |old| alloc.free(old);
            // 解析路径的切片来自 alloc.alloc / toOwnedSlice；别处构造的空切片
            // 长度为 0，释放是空操作。
            if (f.supersedes.len > 0) alloc.free(f.supersedes);
        }
        self.facts.deinit(alloc);
        for (self.entities.items) |e| alloc.free(e.name);
        self.entities.deinit(alloc);
        for (self.relations.items) |r| {
            alloc.free(r.from);
            alloc.free(r.to);
            alloc.free(r.relation);
        }
        self.relations.deinit(alloc);
        self.windows.deinit(alloc);
    }
};

const FactSpan = struct { start: usize, end: usize };

const ExtractedEntity = struct {
    name: []u8,
    etype: knowledge_graph.EntityType,
};

const ExtractedRelation = struct {
    from: []u8,
    to: []u8,
    relation: []u8,
};

/// The LLM extraction path — aux calls distilling a session into structured
/// knowledge (llmExtractSession: one call per transcript window). The keyword
/// heuristics in extractSessionMemories remain as the fallback (gateway down
/// at exit, unparseable reply, no provider).
///
/// 教训（lesson_learned）也从这里产出（2026-12-11）：独立的反思引擎此前只
/// 看得到用户的提问原文、看不到工具与报错，产出的是套话，且不到 10 轮的会话
/// 什么都不留；提取本来就看得到完整对话，由它顺带回答"这次走弯路了吗"。

/// 提取指令（同步路径与延迟补提共用同一提示词——同一事实源）。
/// 分窗之后每个窗口各发一次（续批 #19）——"at most 12 facts" 是每个窗口的上限。
const EXTRACT_INSTRUCTION =
    \\Extract durable knowledge from this coding-agent conversation for long-term memory.
    \\Respond with ONLY a JSON object (no markdown fences, no commentary), exactly this schema:
    \\{"facts":[{"type":"user_preference|project_context|technical_fact|error_solution|pattern_observed|lesson_learned","content":"..."}],"entities":[{"name":"...","type":"technology|person|concept|organization|code_pattern|api_endpoint"}],"relations":[{"from":"entity name","to":"entity name","relation":"short verb phrase"}]}
    \\Rules: each fact is ONE standalone statement, max 180 chars, in the conversation's dominant language; skip small talk, raw code dumps and transient state; at most 12 facts. Never record the assistant's own greetings, apologies, offers to help, progress reports or self-description. user_preference is ONLY for preferences that hold in any project (reply language, communication style, general workflow); conventions of this one project are project_context. lesson_learned is for what went wrong in THIS session and what to do differently: a dead end that cost time, a misread of what the user wanted, an approach that failed and the one that worked — state the lesson itself in one sentence (imperative, usable next time), not the story; at most 3; leave them out when nothing went wrong. Entities are the concrete technologies, files, tools, commands and projects involved (max 15). Relations (max 20) only between listed entities.
    \\List the facts in the order they first appear in the conversation, oldest first. If a statement was later reversed (a decision changed, a rule dropped), still list the earlier one first and the newer one after it.
    \\Work from a single read of the transcript and answer directly; do not deliberate at length — the output budget is small and reasoning counts against it.
    \\
;

/// 一条事实最多推翻几条旧记忆。
pub const SUPERSEDE_MAX: usize = 4;

/// "改口"的识别（2026-12-10）。查重只认得出"同句加/去否定词"这一种改口，
/// 其余新旧并存、都注入、模型分不清哪条新。提取时把库里已有的事实行给模型
/// 看，由它判断新事实是不是推翻了其中某一条——回抄那一行的正文，入库时在
/// 库里按正文**逐字**找那一行、软删除（见 types.SUPERSEDED_PREFIX）。
/// 回抄对不上、指向置顶行、或这份存档比库里那条说法还早的，一律不动。
pub const SUPERSEDE_HEAD =
    \\Existing memory rows from earlier sessions (one per line, numbered):
    \\
;
pub const SUPERSEDE_TAIL =
    \\For each fact that CONTRADICTS or REPLACES one of these rows — the user changed their mind, a rule was dropped, a value was restated differently — that fact MUST carry an optional field "supersedes": an array with that row's content copied exactly from the list above (not from the conversation's wording). Only a genuine change of the same rule counts; related or compatible facts carry no "supersedes". A fact that merely restates a row is not a change either — leave it to normal handling.
    \\Example: row 3. says "提交前都要先跑一遍完整测试。" and the conversation has the user saying full runs are too slow and only the affected modules' tests should run from now on. The fact "提交前只跑受影响模块的测试" then gets "supersedes":["提交前都要先跑一遍完整测试。"]. State the NEW rule as the fact; do not write a fact that retells both the old and the new rule.
    \\
;

/// 进这份清单的行数上限：清单每个提取窗口都要带一遍。
const EXISTING_ROWS_MAX: usize = 100;
/// 清单里单行的字节上限（与注入的正文上限同源）。
const EXISTING_ROW_BYTES: usize = injection_mod.MAX_CONTENT_BYTES;

/// 当前库里的"已有事实"清单文本（给提取提示词用）。主线程在提示符循环顶
/// 刷新（refreshExistingPromptIfNeeded）；worker 线程只读。
var existing_prompt_buf: []const u8 = "";
var existing_prompt_seq: u64 = 0;
/// 清单建过没有。2026-12-11 真模型核对发现：进程刚启动时 seq 和 landed_batches
/// 都是 0，原先的"seq 没变就不建"直接返回——**第一次补提（下次启动提取上次
/// 会话的主路径）拿到的清单是空的**，模型没法回抄 supersedes，"推翻"在这条
/// 主路径上从来没生效过。
var existing_prompt_built: bool = false;
var existing_prompt_alloc: ?std.mem.Allocator = null;

/// 有新事实落库之后重建清单（主线程；worker 在飞时不动它正在读的那份）。
pub fn refreshExistingPromptIfNeeded(alloc: std.mem.Allocator, ms: *memory_mod.MemorySystem) void {
    if (existing_prompt_built and existing_prompt_seq == landed_batches) return;
    if (pending_worker_busy.load(.acquire)) return;
    // 同步提取档（ZIV_EXIT_EXTRACT_MS>0）超时后被弃的线程也读这份清单（拼提示词的
    // 那几十微秒）：它不在 pending_worker_busy 的闸门里——还在跑就先不刷新，
    // 等它收尾（state != 0）、被 reapAbandonedExtractions 回收后再说（2026-12-15）。
    if (abandonedExtractionRunning()) return;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = ms.retrieveTiersArena(arena.allocator(), 1000) catch {
        // 这次没读出来（库忙）：不标记"已建"，循环顶下一次再试——否则这一轮
        // 补提的清单是空的，而且要到下一批落库才会重建（第二轮审查）。
        return;
    };
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    var got: usize = 0;
    for (entries) |e| {
        if (got >= EXISTING_ROWS_MAX) break;
        // 只要模型提取的事实行：反思 / 诊断 / 研究那些不是"说法"。
        if (std.meta.stringToEnum(extraction_mod.FactType, e.description) == null) continue;
        got += 1;
        aw.writer.print("{d}. ", .{got}) catch break;
        // 单行截到清单行的上限（存量里整条消息入库的行有几 KB，不该每个窗口
        // 都带一遍）；换行抹成空格，supersedeOld 那头按同样口径比。
        const shown = e.content[0..injection_mod.utf8Boundary(e.content, EXISTING_ROW_BYTES)];
        for (shown) |c| aw.writer.writeByte(if (c == '\n') ' ' else c) catch break;
        aw.writer.writeByte('\n') catch break;
    }
    var list = aw.toArrayList();
    const text = list.toOwnedSlice(alloc) catch return;
    if (existing_prompt_alloc) |a| a.free(@constCast(existing_prompt_buf));
    existing_prompt_alloc = alloc;
    existing_prompt_buf = text;
    existing_prompt_seq = landed_batches;
    existing_prompt_built = true;
}

/// 取走模型排进来的删记忆请求（MemoryForget 工具），在主线程逐条落库。
/// 一条请求 = 记忆行正文的开头：两层里恰好一行以它开头、且没置顶 → 删；
/// 匹配到多行 / 只有置顶行 / 没有匹配 → 不删，如实提示。提示符循环顶调用
/// （此时没有请求在飞）。本会话提示里已经注入的那一份要等 /clear 或下次
/// 会话才消失——与 /memory forget 相同。
pub fn applyForgetRequests(ms: *memory_mod.MemorySystem, w: *std.Io.Writer) void {
    const alloc = ms.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const batch = memory_forget.take(a) catch return;
    if (batch.len == 0) return;
    const entries = ms.retrieveTiersArena(a, 1000) catch {
        // 队列已经被取空：不说话的话这几条请求就无声无息地没了。
        logger.warning("memory: forget requests dropped — the memory store could not be read", .{});
        std.Io.Writer.print(w, "  \x1b[2m[记忆删除未执行：记忆库暂时读不出来——本回合的 {d} 条删除请求没有处理，可以再提一次]\x1b[0m\n", .{batch.len}) catch {};
        return;
    };
    for (batch) |prefix| {
        var hit: ?memory_mod.MemoryEntry = null;
        var matches: usize = 0;
        for (entries) |e| {
            if (!std.mem.startsWith(u8, e.content, prefix)) continue;
            matches += 1;
            hit = e;
        }
        if (matches == 1 and hit != null and !hit.?.pinned) {
            const e = hit.?;
            if (ms.forget(e.tier, e.id)) {
                appendForgetAudit(ms, e);
                logger.info("memory: forgotten on the model's request — {s}", .{e.content});
                std.Io.Writer.print(w, "  \x1b[2m[记忆删除（模型请求）· {s} · {s} · 原文见 .ziv/memory.db-forget.log]\x1b[0m\n", .{ tierLabel(e.tier), singleLine(e.content, 100) }) catch {};
                continue;
            }
            // 删失败（库只读 / 被占用）：不是"置顶不删"，如实说。
            logger.warning("memory: forget request not applied (库暂时不可写) — {s}", .{prefix});
            std.Io.Writer.print(w, "  \x1b[2m[记忆删除未执行：记忆库暂时不可写（只读或被占用） — {s}]\x1b[0m\n", .{singleLine(prefix, 60)}) catch {};
            continue;
        }
        const why: []const u8 = if (matches == 0)
            "没有以这段文字开头的记忆"
        else if (matches > 1)
            "有多条记忆以这段文字开头，分不清是哪一条"
        else
            "那一条是置顶的，不删";
        logger.warning("memory: forget request not applied ({s}) — {s}", .{ why, prefix });
        std.Io.Writer.print(w, "  \x1b[2m[记忆删除未执行：{s} — {s}]\x1b[0m\n", .{ why, singleLine(prefix, 60) }) catch {};
    }
}

/// 模型请求的硬删留审计（2026-12-20）：forget 是记忆库里唯一不可逆的删除
/// （supersede 是软删、pin 可恢复），模型误解意图时会误删。删掉的整行以
/// JSONL 追加到项目库旁边的 `memory.db-forget.log`——需要时按 id 手工
/// 恢复。读-拼-整写：forget 只在主线程且低频，不值得为追加语义折腾句柄；
/// 用户层的删除也记在这里（单一审计线索）。写失败不拦删除，只记日志。
fn appendForgetAudit(ms: *memory_mod.MemorySystem, e: memory_mod.MemoryEntry) void {
    const alloc = ms.allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.mem.print(&pb, "{s}-forget.log", .{ms.db.path}) catch return;
    const old: []const u8 = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch "";
    defer if (old.len > 0) alloc.free(@constCast(old));
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    std.Io.Writer.print(&aw.writer, "{{\"t\":{d},\"tier\":\"{s}\",\"id\":{x},\"content\":", .{ util_time.nowMillis(), tierLabel(e.tier), e.id }) catch return;
    std.json.Stringify.value(std.json.Value{ .string = e.content }, .{}, &aw.writer) catch return;
    std.Io.Writer.writeAll(&aw.writer, "}\n") catch return;
    const whole = std.mem.concat(alloc, u8, &.{ old, aw.written() }) catch return;
    defer alloc.free(whole);
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = whole }) catch {
        logger.warning("memory: forget audit line could not be written next to the store", .{});
    };
}

/// 测试用：清掉进程级的清单状态。
pub fn resetExistingPromptForTest() void {
    if (existing_prompt_alloc) |a| a.free(@constCast(existing_prompt_buf));
    existing_prompt_alloc = null;
    existing_prompt_buf = "";
    existing_prompt_seq = 0;
    existing_prompt_built = false;
}

// ─── 分窗提取（2026-11-27 续批 #19）────────────────────────────────────
// 原实现：转录只取末尾 24K，一次模型调用。马拉松会话的前半段从未进入
// 提取——用户在会话开头交代的背景、中途做的决定，长会话里全部丢掉。
// 现在把转录按 24K 切成窗口（按消息行对齐），从最新一段往前逐窗提取，
// 最多 EXTRACT_MAX_WINDOWS 窗；各窗口的回复拼在一起交给
// parseExtractionReply（支持多段 JSON，见那里的合并规则）。
//
// 为什么从最新往前：2026-11-10 的裁定是"最近的对话才是本会话学到的"，
// 超出窗口上限时丢的是最旧的部分——与原实现"取尾部"同一取向。
// 代价：转录 ≤ 24K 时仍然只有一次调用（绝大多数会话如此）；每多 24K
// 多一次，最多 8 次。延迟档（默认）在下次启动的后台线程里跑，不挡界面。

/// 单窗字节数（与原实现的"取末尾 24K"一致）。
pub const EXTRACT_WINDOW_BYTES: usize = 24_000;
/// 每个会话最多提取多少窗（覆盖最新的 8 × 24K ≈ 192K 字节转录）。
pub const EXTRACT_MAX_WINDOWS: usize = 8;

pub const Window = struct { start: usize, end: usize };

/// 把转录切成窗口：out[0] 是最新的一段，往前依次是更旧的；相邻窗口首尾
/// 相接，合起来覆盖 [out[n-1].start, text.len)。返回窗口数。
///   · 不超过一窗 → 整份就是一个窗口；
///   · 名义起点落在一条消息中间时，后移到下一条消息行的开头（"\n["）；
///     一条消息自己就超过一窗时没法对齐，退到 UTF-8 边界。
pub fn extractionWindowsInto(text: []const u8, window: usize, out: []Window) usize {
    if (window == 0 or out.len == 0 or text.len == 0) return 0;
    if (text.len <= window) {
        out[0] = .{ .start = 0, .end = text.len };
        return 1;
    }
    var n: usize = 0;
    var end: usize = text.len;
    while (n < out.len) {
        var start: usize = 0;
        if (end > window) {
            start = end - window;
            if (std.mem.indexOfPos(u8, text, start, "\n[")) |nl| {
                // 对齐之后窗口至少还剩一半，否则宁可从半行开始（一条消息
                // 自己就占满一窗时，下一条消息行可能紧贴窗口末尾）。
                if (nl + 1 < end and end - (nl + 1) >= window / 2) start = nl + 1;
            }
            while (start > 0 and start < end and (text[start] & 0xC0) == 0x80) start -= 1;
        }
        out[n] = .{ .start = start, .end = end };
        n += 1;
        if (start == 0) break;
        end = start;
    }
    return n;
}

/// 转录里会被提取 / 存档的那一段（最新的一头往前，最多 EXTRACT_MAX_WINDOWS 窗）。
pub fn extractableTranscript(transcript: []const u8) []const u8 {
    var wins: [EXTRACT_MAX_WINDOWS]Window = undefined;
    const n = extractionWindowsInto(transcript, EXTRACT_WINDOW_BYTES, &wins);
    if (n == 0) return transcript;
    return transcript[wins[n - 1].start..];
}

fn llmExtractSession(alloc: std.mem.Allocator, prov: llm.Provider, messages: []const llm.Message, aux_cap: u32, stop_at: ?i64, effort: ?llm.provider.ReasoningEffort) !LlmExtraction {
    const transcript = renderExtractionTranscript(alloc, messages) catch return error.ExtractTranscriptFailed;
    defer alloc.free(transcript);
    if (transcript.len == 0) return error.ExtractEmptyTranscript;
    return llmExtractTranscript(alloc, prov, extractableTranscript(transcript), aux_cap, stop_at, effort);
}

/// 逐窗提取，把各窗口的模型回复按"最新在前"拼成一份文本（窗口之间以换行
/// 分隔；每窗后面跟一个窗结束标记——完整的窗 WINDOW_END_MARK、截断的窗
/// TRUNCATED_MARK——解析层据此切窗），调用方释放。`stop_at`（毫秒时间戳）
/// 不为空时是同步档的死线：
/// 最新的一窗一定提取；之后每开一窗之前，按上一窗的耗时估计这一窗能不能
/// 在死线前完成，来不及就停——拿着已完成窗口的结果收工，而不是超时后
/// 整份作废、退回关键词兜底。
/// 窗口中途**失败**的口径两档不同（复审 I-7(c)）：延迟档（stop_at ==
/// null，后台线程、没有死线）任何一窗失败都整份失败——留 .txt 重试，不拿
/// 部分结果当成功（那会把存档删掉，丢的是整窗的事实）；同步档有死线，
/// 失败与"来不及"同样处理：带着已完成窗口的结果收工。
fn llmExtractReplyTexts(alloc: std.mem.Allocator, prov: llm.Provider, text: []const u8, aux_cap: u32, stop_at: ?i64, effort: ?llm.provider.ReasoningEffort) ![]u8 {
    var wins: [EXTRACT_MAX_WINDOWS]Window = undefined;
    const n = extractionWindowsInto(text, EXTRACT_WINDOW_BYTES, &wins);
    if (n == 0) return error.ExtractEmptyTranscript;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    var last_ms: i64 = 0;
    for (wins[0..n], 0..) |win, k| {
        if (k > 0) {
            if (stop_at) |s| {
                const est: i64 = @intFromFloat(@as(f64, @floatFromInt(last_ms)) * 1.25);
                if (util_time.nowMillis() + est >= s) {
                    // 没来得及请求的窗（第五轮复审 Y-1）：留一个"没来得及"的窗
                    // 标记，解析层计数、入库提示如实带上。此前它们不留任何痕迹
                    // ——用户看到的是正常的 "Saved N memories"，会话开头那一段的
                    // 事实悄悄没了（同步档没有存档，不会补提）。
                    try appendUnattempted(alloc, &out, n - k);
                    logger.warning("extraction: {d}/{d} windows were not requested before the deadline — their facts are not in this extraction", .{ n - k, n });
                    break;
                }
            }
        }
        const t0 = util_time.nowMillis();
        var wr: WindowReply = undefined;
        if (llmExtractReplyText(alloc, prov, text[win.start..win.end], aux_cap, effort)) |v| {
            wr = v;
        } else |err| {
            // 空回复（第三轮复审 A-4）：**后面的窗**空了只丢这一窗。它们多半是
            // 内容过滤 / 推理烧光了输出预算，换一次还是空；整份失败三振会把
            // 其余每次都完整的窗的事实一起丢掉。补一个空窗标记继续，解析层把
            // 它计进"没有可用内容的窗"，入库提示如实带上。最新的一窗空了仍
            // 是失败（那说明这次提取没有产出）。
            if (err == error.ExtractEmptyReply and k > 0) {
                logger.warning("extraction: window {d}/{d} returned no text — its facts are lost, continuing with the other windows", .{ k + 1, n });
                if (out.items.len > 0) try out.append(alloc, '\n');
                try out.appendSlice(alloc, WINDOW_END_MARK);
                last_ms = util_time.nowMillis() - t0;
                continue;
            }
            // 复审 I-7(c)：延迟档（stop_at == null，后台线程、没有死线）没有
            // "必须现在收工"的理由——任何一窗失败都整份失败、留 .txt 重试，不拿
            // 部分结果当成功（那会把存档删掉，丢的是整窗的事实）。同步档才带着
            // 已完成窗口的结果收工（有死线）：失败的这一窗和它后面的都留"没来
            // 得及"的标记（第五轮复审 Y-1）。
            if (stop_at == null or k == 0) return err;
            try appendUnattempted(alloc, &out, n - k);
            logger.warning("extraction: window {d}/{d} failed ({}) — it and the {d} window(s) after it are not in this extraction", .{ k + 1, n, err, n - k - 1 });
            break;
        }
        const reply = wr.text;
        defer alloc.free(reply);
        last_ms = util_time.nowMillis() - t0;
        if (out.items.len > 0) try out.append(alloc, '\n');
        // 正文里的 0x1F 换成空格：窗结束标记以它开头，模型正文不能伪造标记
        // （第三轮复审 A-5——网关会把它转义成 \u001f 透传过来）。
        for (reply) |b| try out.append(alloc, if (b == 0x1F) ' ' else b);
        // 每一窗后面都放窗结束标记（复审 K-1）：解析层据此切窗。完整的窗与
        // 截断的窗用不同的标记——截断窗处理不了时整份失败，见 parseExtractionReply。
        try out.appendSlice(alloc, if (wr.truncated) TRUNCATED_MARK else WINDOW_END_MARK);
    }
    if (out.items.len == 0) return error.ExtractEmptyReply;
    return out.toOwnedSlice(alloc);
}

/// 从「已是转录文本」的输入拿到模型的原始回复（调用方释放）——
/// 同步路径与延迟补提共用。
/// 窗结束标记（复审 I-1 / K-1）：每窗回复的末尾放一个。被 max_tokens 截断的
/// 窗是 TRUNCATED_MARK——解析层据此区分"没抢救出事实是因为截断"（→ 这窗
/// 失败，留档重试）和"模型合法地没回事实"；其余窗是 WINDOW_END_MARK，只
/// 用来切窗。两者都以控制字符开头，模型正文产生不了。
pub const TRUNCATED_MARK = "\x1f<truncated/>\n";
pub const WINDOW_END_MARK = "\x1f<window/>\n";
/// 没来得及请求的窗（同步档死线 / 中途出错，第五轮复审 Y-1）。解析层把它
/// 计进 unattempted_windows，提示与"没有可用内容"分开说——那几段对话的事实
/// 没提出来，用户得知道。
pub const UNATTEMPTED_MARK = "\x1f<skipped/>\n";

fn appendUnattempted(alloc: std.mem.Allocator, out: *std.ArrayList(u8), count: usize) !void {
    for (0..count) |_| {
        if (out.items.len > 0) try out.append(alloc, '\n');
        try out.appendSlice(alloc, UNATTEMPTED_MARK);
    }
}

const WindowReply = struct { text: []u8, truncated: bool };

/// 回复是不是被输出上限切断了。首选网关自己报的 stop_reason；它没报的网关
/// （老版本 ollama、一些 OpenAI 兼容网关把 content_filter 一类一律报成
/// end_turn）退一步看用量：输出 token 数顶到了上限就是切断了。
fn replyTruncated(stop_reason: llm.provider.CompleteResponse.StopReason, usage: llm.provider.Usage, cap: u32) bool {
    if (stop_reason == .max_tokens) return true;
    return cap > 0 and usage.output_tokens >= cap;
}

fn llmExtractReplyText(alloc: std.mem.Allocator, prov: llm.Provider, tr: []const u8, aux_cap: u32, effort: ?llm.provider.ReasoningEffort) !WindowReply {
    var prompt: std.ArrayList(u8) = .empty;
    defer prompt.deinit(alloc);
    try prompt.appendSlice(alloc, EXTRACT_INSTRUCTION);
    // 库里已有的事实行（2026-12-10）：让模型认得出"这条新事实是改口"。
    // 清单为空（库空 / 没刷新过 / 测试）时提示词与此前逐字节相同。
    const existing = existing_prompt_buf;
    if (existing.len > 0) {
        try prompt.appendSlice(alloc, SUPERSEDE_HEAD);
        try prompt.appendSlice(alloc, existing);
        try prompt.appendSlice(alloc, SUPERSEDE_TAIL);
    }
    try prompt.appendSlice(alloc, tr);

    var blocks = try alloc.alloc(llm.ContentBlock, 1);
    defer alloc.free(blocks);
    blocks[0] = .{ .text = try alloc.dupe(u8, prompt.items) };
    defer alloc.free(blocks[0].text);
    const msgs = [_]llm.Message{
        .{ .role = .user, .content = blocks, .timestamp = util_time.nowMillis() },
    };
    var resp = try prov.complete(&msgs, .{
        .max_tokens = @min(aux_cap, 2048),
        .temperature = 0.2,
        // 提取是结构化输出，不需要深推理：按设置的辅助档发（auto → low）。
        // 不带时思考型模型把输出预算全烧在推理上，正文截断成一两个字符。
        .reasoning_effort = effort,
    });
    // 修复批 A2（二次复审 I-1 修正）：回复被 max_tokens 截断时**不在这里丢弃**。
    // 初版一见 stop_reason == .max_tokens 就返回错误，正文根本进不了解析器——
    // 而解析层的抢救（parseExtractionReply / salvageFacts）正是为这种"facts 段
    // 完整、后面的 entities/relations 被切"的回复准备的：facts 在 JSON 最前面，
    // 截断时它通常完好。同一份正文，网关报 stop 能救回事实、报 length 却一条
    // 不入库，没有道理。现在的分工：响应层只负责把（可能不完整的）正文交出去
    // 并如实标注截断；解析层抢救，抢救不出才返回 ExtractTruncated。
    // Pull the text out before the response DOM arena is freed.
    const cap = @min(aux_cap, 2048);
    const truncated = replyTruncated(resp.stop_reason, resp.usage, cap);
    // 截断且大头是推理：模型把输出预算花在思考上、没来得及答。提示语压不住
    // 这种模型（2026-12-10 实测），管用的是 reasoning_effort=low；网关不认
    // 这个参数时这条路就是终点——记下数字，三振后的放弃提示才有据可查。
    if (truncated and resp.usage.reasoning_tokens * 2 >= cap) {
        logger.warning("extraction: the model spent the output cap on reasoning ({d} of {d} tokens) and never answered — this window's facts are lost", .{ resp.usage.reasoning_tokens, cap });
    }
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(alloc);
    for (resp.content) |b| {
        // 拼接内存不足：整份当作没拿到（延迟档留档重试），不把半截正文当完整
        // 回复交出去（第五轮复审 nit：此前 catch break 之后半截也标成"未截断"）。
        if (b == .text) text.appendSlice(alloc, b.text) catch |e| {
            resp.free(alloc);
            return e;
        };
    }
    resp.free(alloc);
    if (text.items.len == 0) return error.ExtractEmptyReply;
    return .{ .text = try text.toOwnedSlice(alloc), .truncated = truncated };
}

fn llmExtractTranscript(alloc: std.mem.Allocator, prov: llm.Provider, tr: []const u8, aux_cap: u32, stop_at: ?i64, effort: ?llm.provider.ReasoningEffort) !LlmExtraction {
    const reply = try llmExtractReplyTexts(alloc, prov, tr, aux_cap, stop_at, effort);
    defer alloc.free(reply);
    return parseExtractionReply(alloc, reply);
}

/// 一段文本里的顶层 JSON 对象，逐个产出（跳过字符串里的花括号）。分窗
/// 提取的回复是好几段 JSON 首尾相接——原来"从第一个 { 到最后一个 }"
/// 的切法会把它们当成一个对象去解析。
/// 遇到没有配对右括号的 `{`：它之后的一切都嵌在它里面（不存在"之后的
/// 顶层对象"），记录起点并停止——调用方对这段做 facts 抢救（修复批 A2：
/// 旧实现跳过这个 `{` 继续产出内部小对象，截断回复被当成"成功、0 条"）。
const JsonObjectIter = struct {
    s: []const u8,
    i: usize = 0,
    /// 第一个未闭合 `{` 的下标；null = 全部闭合。
    unclosed_from: ?usize = null,

    fn next(self: *JsonObjectIter) ?[]const u8 {
        while (self.i < self.s.len) {
            const open = std.mem.indexOfScalarPos(u8, self.s, self.i, '{') orelse {
                self.i = self.s.len;
                return null;
            };
            var depth: usize = 0;
            var in_str = false;
            var esc = false;
            var j = open;
            while (j < self.s.len) : (j += 1) {
                const ch = self.s[j];
                if (in_str) {
                    if (esc) {
                        esc = false;
                    } else if (ch == '\\') {
                        esc = true;
                    } else if (ch == '"') {
                        in_str = false;
                    }
                    continue;
                }
                switch (ch) {
                    '"' => in_str = true,
                    '{' => depth += 1,
                    '}' => {
                        depth -= 1;
                        if (depth == 0) {
                            self.i = j + 1;
                            return self.s[open .. j + 1];
                        }
                    },
                    else => {},
                }
            }
            // 这个 { 没有配对：从它到文末不存在任何"之后的顶层对象"。
            // 记下起点并停止；调用方对这段做 facts 抢救（截断的回复 facts
            // 段多半是完整的，丢的只是后面的 entities/relations）。
            self.unclosed_from = open;
            self.i = self.s.len;
        }
        return null;
    }
};

/// 一个解析成功的段里有没有**可用的事实来源**；有就并入，返回 true。
///   · 对象带顶层 `facts` 数组 → 并入（实体 / 关系一并）；
///   · 空对象 `{}` → 合法的"没有事实"；
///   · 裸的事实对象 `{"type":…,"content":…}` → 当一条事实（模型回了顶层数组
///     `[{type,content},…]` 时迭代器会把内层对象一个个产出）；
///   · 一层包装 `{"result":{"facts":[…]}}` / `{"data":{…}}` → 用内层的。
/// 其余（`facts` 不是数组、只有别名的键、裸字符串）→ false：这个窗**不算
/// 处理过**。此前任何解析成对象的段都算——合法 JSON 但不是约定的形状时
/// 判成功 0 条、删档、不重提、不兜底，正是 A-1 要堵的那个洞，入口从"没有
/// JSON"换成了"JSON 形状不对"（第四轮复审 I2）。
fn mergeShapedObject(alloc: std.mem.Allocator, out: *LlmExtraction, parsed: std.json.Value) !bool {
    if (parsed != .object) return false;
    if (parsed.object.get("facts")) |fv| {
        if (fv != .array) return false;
        try mergeExtractionObject(alloc, out, parsed);
        return true;
    }
    if (parsed.object.count() == 0) return true;
    if (parsed.object.get("type")) |tv| {
        if (parsed.object.get("content")) |cv| {
            if (tv == .string and cv == .string) {
                try mergeFactItem(alloc, out, parsed);
                return true;
            }
        }
    }
    var it = parsed.object.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.* != .object) continue;
        const inner = kv.value_ptr.*;
        if (inner.object.get("facts")) |fv| {
            if (fv != .array) continue;
            try mergeExtractionObject(alloc, out, inner);
            return true;
        }
    }
    return false;
}

/// 多段回复合并后的上限（每段各有 12 / 15 / 20 的提示词上限）。
const MERGE_MAX_FACTS: usize = 48;
const MERGE_MAX_ENTITIES: usize = 30;
const MERGE_MAX_RELATIONS: usize = 40;

/// Lenient JSON recovery + field extraction from a model's extraction
/// reply. Models fence or preface despite instructions — every top-level
/// JSON object in a window is parsed（分窗提取的回复有好几窗，续批 #19）,
/// 解析不动的段落跳过；同内容的 fact / 同名 entity / 同三元组 relation
/// 只留一份。All strings duped onto `alloc`; parse scratch lives in a
/// per-call arena.
///
/// **按窗解析（复审 K-1）。** 多窗回复是各窗文本首尾相接的。整份文本一起
/// 过迭代器时，迭代器停在某个没闭合的 `{` 上（被 max_tokens 截断的窗必然
/// 如此）：按括号计数，后面的窗全都"嵌在它里面"，一个都产不出来；抢救又
/// 只认第一个 `"facts":[…]`。结果是那个窗**之后**的窗被静默吞掉——旧窗的
/// 事实没了，还打印"已完成并入库"、删掉 .txt，无法重试。所以提取侧在
/// **每一窗**回复后面都放一个窗结束标记（完整的窗 WINDOW_END_MARK、截断
/// 的窗 TRUNCATED_MARK——两者都以控制字符开头，正文里的 0x1F 已被替换），
/// 解析侧切着标记一窗一窗解析，再合并。每一窗的结局只有三种：
///   · **已处理**：有完整对象（含"没有事实"的合法空对象），或未闭合尾段
///     里抢救出完整的 facts 数组（空数组也算）；
///   · **切断**（→ 整份失败 ExtractTruncated，留档重提 / 退兜底）：尾段是一个
///     **没闭合、但看得出是 JSON 对象开头的段**（`{"` 起、抢救不出；带截断
///     标记时光秃秃的一个 `{` 也算）——不论哪种标记，后端没如实报 length 时
///     它就是截断；或者带截断标记却连一个对象都没回（截在正文里，这一窗的
///     事实全丢）。落单的花括号（"用 { 开头"的客套话，哪怕带引号）不算——
///     facts 完整、截断发生在后面的客套话里，是已处理。注意不能因为这一窗前面
///     已经解析出过对象就放行（第三轮复审 A-2：模型先回一个 `{}`，正式
///     JSON 被切，曾判成功 0 条）；
///   · **没有可用内容**（→ 计进 skipped_windows）：没报截断、也没有可抢救
///     的 JSON——模型只回了一句客套话之类。全部窗都这样且 0 条事实 →
///     ExtractNoJson（修复批 A2：此前截断回复被当成"成功、0 条"）。带
///     窗结束标记的窗同样计入（第三轮复审 A-1：此前只认"没有标记"的段，
///     新格式的回复永远走不到这里，"stop + 没有 JSON"被判成功、存档删除）。
/// 没有任何标记的回复（旧版本写下的 .reply）整份当成一窗。
fn parseExtractionReply(alloc: std.mem.Allocator, reply: []const u8) !LlmExtraction {
    var out = LlmExtraction{};
    errdefer out.deinit(alloc);
    var rest = reply;
    var saw_window = false;
    var skipped: usize = 0;
    var unattempted: usize = 0;
    while (rest.len > 0) {
        const mark = nextWindowMark(rest);
        const win: []const u8 = if (mark) |m| rest[0..m.at] else rest;
        rest = if (mark) |m| rest[m.at + m.len ..] else rest[rest.len..];
        saw_window = true;
        // 没来得及请求的窗：前面没有正文（只有分隔的换行）。入库顺序里给它
        // 占一个空的窗位；计入 unattempted_windows，提示里单独说。
        if (mark) |m| {
            if (m.unattempted and std.mem.trim(u8, win, " \t\r\n").len == 0) {
                out.windows.append(alloc, .{ .start = out.facts.items.len, .end = out.facts.items.len }) catch {
                    out.windows_broken = true;
                };
                unattempted += 1;
                continue;
            }
        }
        const wp = try parseWindowReply(alloc, &out, win, if (mark) |m| m.truncated else false);
        if (wp.cut) return error.ExtractTruncated;
        if (!wp.handled) skipped += 1;
    }
    if (!saw_window) return error.ExtractEmptyReply;
    out.skipped_windows = skipped;
    out.unattempted_windows = unattempted;
    if (out.facts.items.len == 0 and skipped > 0) return error.ExtractNoJson;
    return out;
}

const WindowMark = struct { at: usize, len: usize, truncated: bool, unattempted: bool = false };

/// `text` 里离得最近的一个窗结束标记（三种里最靠前的那个）。
fn nextWindowMark(text: []const u8) ?WindowMark {
    var best: ?WindowMark = null;
    if (std.mem.indexOf(u8, text, WINDOW_END_MARK)) |d| {
        best = .{ .at = d, .len = WINDOW_END_MARK.len, .truncated = false };
    }
    if (std.mem.indexOf(u8, text, TRUNCATED_MARK)) |c| {
        if (best == null or c < best.?.at) best = .{ .at = c, .len = TRUNCATED_MARK.len, .truncated = true };
    }
    if (std.mem.indexOf(u8, text, UNATTEMPTED_MARK)) |s| {
        if (best == null or s < best.?.at) best = .{ .at = s, .len = UNATTEMPTED_MARK.len, .truncated = false, .unattempted = true };
    }
    return best;
}

/// 一窗回复的解析结果。
const WindowParse = struct {
    /// 解析出过完整对象，或未闭合尾段里抢救出了完整的 facts 数组。
    handled: bool,
    /// 这一窗的事实确定丢了：被切断的 JSON（见 parseExtractionReply 的"切断"）。
    cut: bool,
};

fn parseWindowReply(alloc: std.mem.Allocator, out: *LlmExtraction, win: []const u8, truncated: bool) !WindowParse {
    const span_start = out.facts.items.len;
    defer {
        // 窗范围总要记（包括空窗）：入库按窗块逆序，见 applyLlmExtraction。
        out.windows.append(alloc, .{ .start = span_start, .end = out.facts.items.len }) catch {
            out.windows_broken = true;
            logger.warning("extraction reply: window span could not be recorded (out of memory) — the whole batch will be stored in listed order", .{});
        };
    }
    var obj = false;
    var it = JsonObjectIter{ .s = win };
    while (it.next()) |obj_text| {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), obj_text, .{}) catch continue;
        if (!try mergeShapedObject(alloc, out, parsed)) continue;
        obj = true;
        if (out.facts.items.len >= MERGE_MAX_FACTS and out.entities.items.len >= MERGE_MAX_ENTITIES and out.relations.items.len >= MERGE_MAX_RELATIONS) {
            logger.info("extraction reply: merge limits reached (facts {d} / entities {d} / relations {d}) — the oldest remainder is dropped", .{ MERGE_MAX_FACTS, MERGE_MAX_ENTITIES, MERGE_MAX_RELATIONS });
            break;
        }
    }
    // 未闭合的尾段：抢救其中完整的 facts 数组。抢救**不**被"已有事实"门控
    // （复审 I-7）——抢救成功（哪怕是空数组）= 这一段已处理。
    if (it.unclosed_from) |open| {
        const tail = win[open..];
        if (try salvageFacts(alloc, out, tail)) return .{ .handled = true, .cut = false };
        // 抢救不出。尾段是一个**被切断的 JSON 对象**（看起来像 JSON 的开头）
        // 才算切断；落单的花括号——模型正文里"用 { 开头"、带引号的客套话——
        // 是可以跳过的坏段，哪怕这段话里恰好有引号。
        if (tailStartsJson(tail, truncated)) return .{ .handled = obj, .cut = true };
    }
    if (truncated and !obj) return .{ .handled = false, .cut = true };
    return .{ .handled = obj, .cut = false };
}
/// 一个未闭合的尾段（从那个 `{` 起）看起来是不是 JSON 对象的开头：`{` 之后
/// （可隔空白）紧跟一个 `"`（键的引号）。`{"facts":[{"type":"pro` 是；
/// `{ to open objects`、`{ carefully"` 不是。截断标记下光秃秃的一个 `{` 也算
/// （切在第一个字符之后）。
fn tailStartsJson(tail: []const u8, truncated: bool) bool {
    if (tail.len == 0 or tail[0] != '{') return false;
    var i: usize = 1;
    while (i < tail.len and (tail[i] == ' ' or tail[i] == '\n' or tail[i] == '\r' or tail[i] == '\t')) i += 1;
    if (i >= tail.len) return truncated;
    return tail[i] == '"';
}

/// 从一段**未闭合**的对象文本里抢救完整的 `"facts":[ … ]` 数组：找 `"facts"`
/// 键，配对它的 `[ … ]`（跳过字符串），数组完整就解析并入 `out`。截断的
/// 回复丢的通常是 relations/entities 段，facts 段是完整的。返回是否找到。
fn salvageFacts(alloc: std.mem.Allocator, out: *LlmExtraction, segment: []const u8) !bool {
    const key = std.mem.indexOf(u8, segment, "\"facts\"") orelse return false;
    var i = key + "\"facts\"".len;
    while (i < segment.len and (segment[i] == ' ' or segment[i] == '\t' or segment[i] == '\n' or segment[i] == '\r')) i += 1;
    if (i >= segment.len or segment[i] != ':') return false;
    i += 1;
    while (i < segment.len and (segment[i] == ' ' or segment[i] == '\t' or segment[i] == '\n' or segment[i] == '\r')) i += 1;
    if (i >= segment.len or segment[i] != '[') return false;
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var j = i;
    while (j < segment.len) : (j += 1) {
        const ch = segment[j];
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (ch == '\\') {
                esc = true;
            } else if (ch == '"') {
                in_str = false;
            }
            continue;
        }
        switch (ch) {
            '"' => in_str = true,
            '[', '{' => depth += 1,
            ']', '}' => {
                if (depth == 0) return false; // 结构坏得比想象的多
                depth -= 1;
                if (depth == 0 and ch == ']') {
                    var arena = std.heap.ArenaAllocator.init(alloc);
                    defer arena.deinit();
                    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), segment[i .. j + 1], .{}) catch return false;
                    if (parsed != .array) return false;
                    try mergeFactItems(alloc, out, parsed);
                    return true;
                }
            },
            else => {},
        }
    }
    return false; // 数组本身也被截断了
}

/// facts 数组（std.json Value）→ LlmExtraction.facts；mergeExtractionObject
/// 的 facts 段与抢救路径共用。
fn mergeFactItems(alloc: std.mem.Allocator, out: *LlmExtraction, array: std.json.Value) !void {
    for (array.array.items[0..@min(array.array.items.len, 12)]) |item| {
        if (out.facts.items.len >= MERGE_MAX_FACTS) {
            logger.info("extraction reply: fact limit {d} reached — the oldest remainder is dropped", .{MERGE_MAX_FACTS});
            break;
        }
        try mergeFactItem(alloc, out, item);
    }
}

/// 一条 `{"type":…,"content":…}` → LlmExtraction.facts（不够长的、类型或正文
/// 不是字符串的、与本批已有事实逐字相同的跳过）。
fn mergeFactItem(alloc: std.mem.Allocator, out: *LlmExtraction, item: std.json.Value) !void {
    if (item != .object) return;
    const content_v = item.object.get("content") orelse return;
    const type_v = item.object.get("type") orelse return;
    if (content_v != .string or type_v != .string) return;
    // 去掉首尾空白再量长度：与关键词路径的噪声门同一口径——全空白 / 两头
    // 带一大段空白的 content 不入库（第五轮复审 nit）。
    const content = std.mem.trim(u8, content_v.string, " \t\r\n\u{3000}");
    if (content.len < 8 or content.len > injection_mod.MAX_CONTENT_BYTES) return;
    if (hasFact(out.facts.items, content)) return;
    const ftype = std.meta.stringToEnum(extraction_mod.FactType, type_v.string) orelse .pattern_observed;
    var supersedes: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (supersedes.items) |old| alloc.free(old);
        supersedes.deinit(alloc);
    }
    if (item.object.get("supersedes")) |sv| {
        // 被这条事实推翻的旧记忆行（正文逐字回抄，见 SUPERSEDE_TAIL）。
        // 认不出的形状、超长的、重复的都不要——宁漏勿错。
        if (sv == .array) {
            for (sv.array.items[0..@min(sv.array.items.len, SUPERSEDE_MAX)]) |ov| {
                if (ov != .string) continue;
                const old = std.mem.trim(u8, ov.string, " \t\r\n");
                if (old.len < 8 or old.len > injection_mod.MAX_CONTENT_BYTES) continue;
                var dup = false;
                for (supersedes.items) |have| {
                    if (std.mem.eql(u8, have, old)) dup = true;
                }
                if (dup) continue;
                try supersedes.append(alloc, try alloc.dupe(u8, old));
            }
        }
    }
    // 没有 supersedes 时不分配（零长切片的分配在测试分配器下是一笔泄漏）。
    const owned_supersedes: []const []const u8 = if (supersedes.items.len == 0) &.{} else try supersedes.toOwnedSlice(alloc);
    errdefer if (owned_supersedes.len > 0) alloc.free(owned_supersedes);
    const content_copy = try alloc.dupe(u8, content);
    errdefer alloc.free(content_copy);
    try out.facts.append(alloc, .{
        .content = content_copy,
        .fact_type = ftype,
        .importance = 0.85,
        .supersedes = owned_supersedes,
    });
}

fn mergeExtractionObject(alloc: std.mem.Allocator, out: *LlmExtraction, parsed: std.json.Value) !void {
    if (parsed.object.get("facts")) |fv| {
        if (fv == .array) try mergeFactItems(alloc, out, fv);
    }
    if (parsed.object.get("entities")) |ev| {
        if (ev == .array) {
            for (ev.array.items[0..@min(ev.array.items.len, 15)]) |item| {
                if (out.entities.items.len >= MERGE_MAX_ENTITIES) break;
                if (item != .object) continue;
                const name_v = item.object.get("name") orelse continue;
                const type_v = item.object.get("type") orelse continue;
                if (name_v != .string or type_v != .string) continue;
                // 模型回显 schema 时的占位（"..."、"entity name"、"technology|person|…"）
                // 不是实体（第四轮复审 nit）。
                if (isPlaceholder(name_v.string) or isPlaceholder(type_v.string)) continue;
                if (name_v.string.len < 1 or name_v.string.len > 96) continue;
                if (hasEntity(out.entities.items, name_v.string)) continue;
                try out.entities.append(alloc, .{
                    .name = try alloc.dupe(u8, name_v.string),
                    .etype = std.meta.stringToEnum(knowledge_graph.EntityType, type_v.string) orelse .concept,
                });
            }
        }
    }
    if (parsed.object.get("relations")) |rv| {
        if (rv == .array) {
            for (rv.array.items[0..@min(rv.array.items.len, 20)]) |item| {
                if (out.relations.items.len >= MERGE_MAX_RELATIONS) break;
                if (item != .object) continue;
                const from_v = item.object.get("from") orelse continue;
                const to_v = item.object.get("to") orelse continue;
                const rel_v = item.object.get("relation") orelse continue;
                if (from_v != .string or to_v != .string or rel_v != .string) continue;
                if (hasRelation(out.relations.items, from_v.string, to_v.string, rel_v.string)) continue;
                try out.relations.append(alloc, .{
                    .from = try alloc.dupe(u8, from_v.string),
                    .to = try alloc.dupe(u8, to_v.string),
                    .relation = try alloc.dupe(u8, rel_v.string),
                });
            }
        }
    }
}

/// 占位文本：全由点 / 省略号（`.` 与 U+2026「…」）组成、是 schema 里的枚举
/// 写法（带 `|` 且没有空格：technology|person），或就是 schema 里的字面示例。
/// 带空格的竖线是命令一类的真实名字（`ps aux | grep`），不算（第五轮复审 nit）。
fn isPlaceholder(s: []const u8) bool {
    if (s.len == 0) return true;
    if (std.mem.indexOfScalar(u8, s, '|') != null and std.mem.indexOfScalar(u8, s, ' ') == null) return true;
    var all_dots = true;
    var i: usize = 0;
    while (i < s.len) {
        const len = std.unicode.utf8ByteSequenceLength(s[i]) catch {
            all_dots = false;
            break;
        };
        if (i + len > s.len) {
            all_dots = false;
            break;
        }
        const cp = std.unicode.utf8Decode(s[i .. i + len]) catch {
            all_dots = false;
            break;
        };
        if (cp != '.' and cp != 0x2026) {
            all_dots = false;
            break;
        }
        i += len;
    }
    if (all_dots) return true;
    return std.mem.eql(u8, s, "entity name") or std.mem.eql(u8, s, "short verb phrase");
}

fn hasFact(facts: []const extraction_mod.ExtractedFact, content: []const u8) bool {
    for (facts) |f| {
        if (std.mem.eql(u8, f.content, content)) return true;
    }
    return false;
}

fn hasEntity(entities: []const ExtractedEntity, name: []const u8) bool {
    for (entities) |e| {
        if (std.mem.eql(u8, e.name, name)) return true;
    }
    return false;
}

fn hasRelation(relations: []const ExtractedRelation, from: []const u8, to: []const u8, relation: []const u8) bool {
    for (relations) |r| {
        if (std.mem.eql(u8, r.from, from) and std.mem.eql(u8, r.to, to) and std.mem.eql(u8, r.relation, relation)) return true;
    }
    return false;
}

// ─── 事实入库：查重 + 分层（2026-11-27 续批 #18 / #21）─────────────────

pub const FactOutcome = enum { inserted, merged, stale_statement };

/// 一批事实入库期间的查重索引：每个层的现有条目各加载一次（arena），本批
/// 新增 / 更新的条目同步进来——同一批里跨窗口重复的事实也对得上。
pub const FactIndex = struct {
    arena: std.mem.Allocator,
    rows: [2]std.ArrayList(memory_mod.MemoryEntry) = .{ .empty, .empty },
    loaded: [2]bool = .{ false, false },
    /// 最近一次 storeFact 命中并原地更新的那一行（没命中 = null）。新事实
    /// 刚并进去的那一行不能又被同一条事实的 supersedes 推翻。
    last_hit: ?[16]u8 = null,
};

fn factEntry(f: extraction_mod.ExtractedFact, now: i64) memory_mod.MemoryEntry {
    return .{
        .id = injection_mod.memoryId(f.content, @tagName(f.fact_type)),
        .mem_type = switch (f.fact_type) {
            .user_preference => .user,
            .project_context, .technical_fact, .error_solution, .pattern_observed, .lesson_learned => .project,
        },
        .name = f.content[0..injection_mod.utf8Boundary(f.content, 48)],
        .description = @tagName(f.fact_type),
        .content = f.content,
        .access_count = 0,
        .created_at = now,
        .updated_at = now,
    };
}

/// 一条事实该进哪一层。只有**模型**判成 user_preference 的才进用户层：它
/// 判断的是"这条偏好换个项目还成立吗"。关键词兜底看见"不要 / 总是"就判
/// 偏好，做不了这个判断——一律留在项目层（想提升用 /memory user <id>）。
/// 用户层没接入时也回落到项目层。
pub fn factTier(ms: *const memory_mod.MemorySystem, fact_type: extraction_mod.FactType, from_llm: bool) memory_mod.Tier {
    if (from_llm and fact_type == .user_preference and ms.hasUserStore()) return .user;
    return .project;
}

/// 一条提取出来的事实进库（两条提取路径共用）。先在目标层里找"同一件事"
/// （同类型事实 + memory/fact_dedup.zig 的判定）：
///   · 找到 → 原地更新：id、置顶、访问次数、创建时间都保留；正文取
///     same_fact 里较长的一条（信息多），superseded 时以新说法为准。
///     向量索引同步重算。
///   · 没找到 → 新增。
/// "留长的一条"的护栏（修复批 C7/F8）：旧正文超过这个码点数就不会是
/// 句子级提取的产物，而是存量关键词路径整条消息入库的污染行——不再让它
/// 续命，以新说法为准。
const LEGACY_ROW_MAX_RUNES: usize = 400;

/// 在 idx 的一个槽位里找"同一件事"（同类型 + 非distinct），返回最像的一行。
fn findFactInSlot(idx: *FactIndex, slot_i: usize, entry: memory_mod.MemoryEntry, inc_vec: *const [embedding_mod.DIMS]f32) ?usize {
    const dedup = memory_mod.fact_dedup;
    const rows = idx.rows[slot_i].items;
    var best: ?usize = null;
    var best_sim: f32 = -1.0;
    var best_flips = false;
    for (rows, 0..) |r, i| {
        if (!std.mem.eql(u8, r.description, entry.description)) continue; // 只跟同一类事实比
        if (!dedup.mayBeRelated(r.content, inc_vec)) continue;
        const verdict = dedup.classify(r.content, entry.content);
        if (verdict == .distinct) continue;
        // 来的说法比库里那条**早**（存档补提晚于新会话的事实入库）：这不是改口，
        // 是旧说法——不覆盖，另存一行（宁漏勿错；第五轮复审 I-2）。
        if (verdict == .superseded and entry.created_at < r.created_at) continue;
        const sim = dedup.editSimilarity(r.content, entry.content);
        // 翻转命中优先（第三轮复审 B-9）：新说法推翻的是 A，却因为与 B 更像
        // 而并进 B（same_fact）——被推翻的 A 原样留在库里，和它的反面并存。
        const flips = verdict == .superseded;
        if ((flips and !best_flips) or (flips == best_flips and sim > best_sim)) {
            best_flips = flips;
            best_sim = sim;
            best = i;
        }
    }
    return best;
}

fn loadSlot(idx: *FactIndex, slot_i: usize, st: *memory_mod.episodic.EpisodicStore) void {
    if (idx.loaded[slot_i]) return;
    idx.loaded[slot_i] = true;
    // 行与行内字符串都由 arena 持有，索引活到这一批结束。
    const rows = st.retrieveAllArena(idx.arena) catch @as([]const memory_mod.MemoryEntry, &.{});
    for (rows) |r| idx.rows[slot_i].append(idx.arena, r) catch break;
}

/// 库里有没有"这句话、且已被推翻"的行（同一句话的 id 相同）。
fn supersededRowIn(idx: *FactIndex, slot_i: usize, id: [16]u8) ?memory_mod.MemoryEntry {
    for (idx.rows[slot_i].items) |r| {
        if (r.superseded() and std.mem.eql(u8, &r.id, &id)) return r;
    }
    return null;
}

fn storeFact(ms: *memory_mod.MemorySystem, tier: memory_mod.Tier, entry: memory_mod.MemoryEntry, idx: *FactIndex) !FactOutcome {
    // 用户层没接入时 .user 回落到项目层的库——索引也要跟着用同一份。
    const effective_user = tier == .user and ms.hasUserStore();
    const slot_i: usize = if (effective_user) 1 else 0;
    const st = if (effective_user) &ms.user_mem.? else &ms.episodic_mem;
    loadSlot(idx, slot_i, st);
    var inc_vec: [embedding_mod.DIMS]f32 = undefined;
    embedding_mod.embedInto(&inc_vec, entry.content);
    var hit_slot = slot_i;
    var best = findFactInSlot(idx, slot_i, entry, &inc_vec);
    // 修复批 B1：目标层是用户层时，查重范围包含项目层——升级前偏好全在
    // 项目库里，只在目标层找会让同一条偏好两层各一份（id 相同、注入出现
    // 两遍、/memory 用完整 id 也歧义）。命中项目层 → **原地更新那一条**
    // （尊重既有位置；/memory project 的裁定因此是粘的，想提升用
    // /memory user <id> 显式搬）。
    if (best == null and effective_user) {
        loadSlot(idx, 0, &ms.episodic_mem);
        best = findFactInSlot(idx, 0, entry, &inc_vec);
        hit_slot = 0;
    }
    idx.last_hit = null;
    if (best) |bi| {
        const old = idx.rows[hit_slot].items[bi];
        idx.last_hit = old.id;
        const st_hit = if (hit_slot == 0) &ms.episodic_mem else st;
        var updated = entry;
        updated.id = old.id;
        // same_fact 且旧正文信息更多（归一化后更长——标点不算、且是句子级
        // 的产物）→ 正文留旧的，只刷新更新时间。superseded（否定翻转）与
        // 一样长 → 以新说法为准。
        const verdict = memory_mod.fact_dedup.classify(old.content, entry.content);
        // 学到的日期：重申 / 补充（same_fact）还是第一次学到的那天；说法被翻转
        // （「提交前跑测试」→「提交前不要跑测试」）才是新说法的时间——块尾写着
        // "两条冲突时日期晚的为准"，留着旧日期模型就会选回旧规矩。（第二轮审查：
        // 第一版只改了内存里的结构体，updateContent 的 SQL 根本不写 created_at，
        // 等于没改——现在翻转走 updateContentRelearned。）
        updated.created_at = if (verdict == .superseded) entry.created_at else old.created_at;
        if (verdict == .same_fact and
            memory_mod.fact_dedup.normalizedLen(old.content) > memory_mod.fact_dedup.normalizedLen(entry.content) and
            memory_mod.fact_dedup.normalizedLen(old.content) <= LEGACY_ROW_MAX_RUNES)
        {
            updated.content = old.content;
            updated.name = old.name;
        }
        if (verdict == .superseded) {
            try st_hit.updateContentRelearned(updated);
        } else {
            try st_hit.updateContent(updated);
        }
        vec_dedup.indexMemory(st_hit.db, updated.id, updated.content);
        ms.changes += 1; // 原地更新的那一行：只读快照（tools/memory_search.zig）要重建
        // 索引同步：字符串拷进 arena（调用方缓冲会回收——两个路径同一口径，
        // 修复批 C7）。
        const slot = &idx.rows[hit_slot].items[bi];
        slot.name = idx.arena.dupe(u8, updated.name) catch updated.name;
        slot.description = idx.arena.dupe(u8, updated.description) catch updated.description;
        slot.content = idx.arena.dupe(u8, updated.content) catch updated.content;
        slot.updated_at = updated.updated_at;
        return .merged;
    }
    // 已被推翻的行不被一字不差的旧说法救活（2026-12-11 审查）：同一句话的 id
    // 相同，upsert 会把 "superseded:" 前缀冲掉。这次的说法不比那次推翻晚
    // （多半是补提一份旧存档）→ 不写；比推翻晚 = 用户在推翻之后又亲口说的
    // → 照常写回去（恢复）。被推翻的行的 updated_at 就是推翻它的那天。
    if (effective_user) loadSlot(idx, 0, &ms.episodic_mem);
    const slots: usize = if (effective_user) 2 else 1;
    for (0..slots) |si| {
        if (supersededRowIn(idx, si, entry.id)) |row| {
            if (entry.created_at <= row.updated_at) {
                logger.info("memory: an overturned statement was repeated verbatim by something older than the overturn — left overturned: {s}", .{row.content});
                return .stale_statement;
            }
            break;
        }
    }
    try ms.storeTo(tier, entry);
    // 进索引，供本批后面的事实比对（字符串拷到 arena，调用方的缓冲会回收）。
    const copied = memory_mod.MemoryEntry{
        .id = entry.id,
        .mem_type = entry.mem_type,
        .name = idx.arena.dupe(u8, entry.name) catch return .inserted,
        .description = idx.arena.dupe(u8, entry.description) catch return .inserted,
        .content = idx.arena.dupe(u8, entry.content) catch return .inserted,
        .access_count = entry.access_count,
        .created_at = entry.created_at,
        .updated_at = entry.updated_at,
        .tier = entry.tier,
        .pinned = entry.pinned,
    };
    idx.rows[slot_i].append(idx.arena, copied) catch {};
    return .inserted;
}

/// 本进程里"有新事实落库"的批次数（只在主线程读写——DB 写不出主线程）。
/// 记忆块建好之后这个数变了，块里就没有刚落库的那批事实；调用方据此重排
/// （repl 的 reRankMemoryBlock，2026-12-10）。
var landed_batches: u64 = 0;

pub fn landedFactSeq() u64 {
    return landed_batches;
}

/// 图谱变过几次（提取写进了节点 / 边）。图谱快照的持有方拿它判断要不要重建——
/// 只看 landedFactSeq 的话，"事实全被过滤、但实体落了图"的那一批就看不到。
var graph_batches: u64 = 0;

pub fn graphSeq() u64 {
    return landed_batches + graph_batches;
}

/// applyLlmExtraction 的结果计数（修复批 A2）：collect 侧据此决定删不删档、
/// 打不打"已完成"。write_failed > 0 且一条都没写进去 = 库暂时不可写，
/// 存档必须留下重试，不能当成功。
pub const ApplyCounts = struct { stored: usize = 0, merged: usize = 0, write_failed: usize = 0, skipped_windows: usize = 0, unattempted_windows: usize = 0, superseded: usize = 0, filtered: usize = 0, stale_statements: usize = 0 };

/// Store an LLM extraction (facts + graph). Split out so the bounded
/// exit path can run the LLM call off-thread and apply on the main thread
/// (sqlite is THREADSAFE=2 — DB writes never leave main).
fn applyLlmExtraction(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, bus: ?*task_mod.EventBus, w: *std.Io.Writer, out_in: LlmExtraction) !ApplyCounts {
    var out = out_in; // mutable copy: deinit needs *Self
    defer out.deinit(mem.allocator);
    logger.info("llm extraction parsed: {d} facts, {d} entities, {d} relations", .{ out.facts.items.len, out.entities.items.len, out.relations.items.len });
    var arena = std.heap.ArenaAllocator.init(mem.allocator);
    defer arena.deinit();
    var idx = FactIndex{ .arena = arena.allocator() };
    var counts = ApplyCounts{};
    // 复审 I-5 / 第三轮 A-3：按**时间顺序**入库。superseded 是"后处理者胜"：
    // 用户先说「提交前跑测试」后改口「不要跑」，必须让新的说法后处理。
    // 多窗回复是"最新在前"拼的 → 窗块逆序；块内按模型列出的顺序（提示词要求
    // 按对话出现顺序、从旧到新）→ 正序。此前的逆序遍历把块内也倒了过来：
    // 单窗会话（绝大多数）里旧的「跑测试」后处理，库里留的是旧说法。
    if (out.windows.items.len > 0 and !out.windows_broken) {
        var wi = out.windows.items.len;
        while (wi > 0) {
            wi -= 1;
            const span = out.windows.items[wi];
            var fi = span.start;
            while (fi < span.end) : (fi += 1) storeLlmFact(mem, &idx, out.facts.items[fi], &counts, out.origin_ms);
        }
    } else {
        for (out.facts.items) |f| storeLlmFact(mem, &idx, f, &counts, out.origin_ms);
    }
    var graph_added: usize = 0;
    if (kg) |g| {
        const nodes_before = g.nodeCount() catch 0;
        const edges_before = g.edgeCount() catch 0;
        for (out.entities.items) |e| {
            _ = g.addNode(e.name, e.etype, "llm") catch {};
        }
        for (out.relations.items) |r| {
            const fid = g.findNodeId(r.from) orelse continue;
            const tid = g.findNodeId(r.to) orelse continue;
            g.addEdge(fid, tid, r.relation, 1.0) catch {};
        }
        // 图谱有新增 → 发事件（例行事件；环的读者是退出存档的会话信号，只收异常）。
        const added = (g.nodeCount() catch nodes_before) -| nodes_before + ((g.edgeCount() catch edges_before) -| edges_before);
        graph_added = added;
        if (added > 0) {
            if (bus) |b| b.emit(.{ .knowledge_updated = .{ .added = @intCast(@min(added, 255)) } });
        }
    }
    // 这批事实里有教训（原"反思"并入提取后的产出）→ 发事件。
    {
        var lessons: usize = 0;
        for (out.facts.items) |f| {
            if (f.fact_type == .lesson_learned) lessons += 1;
        }
        if (lessons > 0) {
            if (bus) |b| b.emit(.{ .lessons_produced = .{ .count = @intCast(@min(lessons, 255)), .background = out.origin_ms != null } });
        }
    }
    counts.skipped_windows = out.skipped_windows;
    counts.unattempted_windows = out.unattempted_windows;
    if (counts.stored + counts.merged > 0) landed_batches += 1;
    // 图谱有新增（哪怕一条事实都没入库）：图谱快照的持有方（repl.zig）要重建。
    if (graph_added > 0) graph_batches += 1;
    if (counts.stored > 0) {
        var note_buf: [48]u8 = undefined;
        const note = if (counts.merged > 0) std.mem.print(&note_buf, "; {d} updated in place", .{counts.merged}) catch "" else "";
        var skip_buf: [96]u8 = undefined;
        var left_buf: [96]u8 = undefined;
        var fail_buf: [64]u8 = undefined;
        // 提示行写不出来（终端 I/O 错误）不中断入库：入库结果已经落库，返回错误
        // 只会让调用方以为整份没处理（第五轮复审 nit：ingest 的 catch return 留下
        // .reply、每轮重复入库）。
        w.print("  Saved {d} memories (LLM extraction; {d} entities, {d} relations{s}{s}{s}{s}).\n", .{
            counts.stored,          out.entities.items.len,
            out.relations.items.len, note,
            skippedWindowsNote(counts.skipped_windows, &skip_buf),
            unattemptedWindowsNote(counts.unattempted_windows, &left_buf),
            writeFailureNote(counts.write_failed, &fail_buf),
        }) catch {};
        if (bus) |b| b.emit(.{ .memory_updated = .{ .stored = @intCast(@min(counts.stored, 255)) } });
    } else if (counts.merged > 0) {
        var buf: [96]u8 = undefined;
        var buf2: [96]u8 = undefined; // writeFailureNote 最短 53 字节，48 装不下（第四轮 I1）
        var buf3: [96]u8 = undefined;
        w.print("  Updated {d} memories in place (LLM extraction; {d} entities, {d} relations{s}{s}{s}).\n", .{
            counts.merged,          out.entities.items.len,
            out.relations.items.len,
            skippedWindowsNote(counts.skipped_windows, &buf),
            unattemptedWindowsNote(counts.unattempted_windows, &buf3),
            writeFailureNote(counts.write_failed, &buf2),
        }) catch {};
    } else if (counts.write_failed > 0) {
        var buf: [96]u8 = undefined;
        var left_buf: [96]u8 = undefined;
        var fail_buf: [64]u8 = undefined;
        w.print("  No memories stored (LLM extraction){s}{s}{s}.\n", .{ skippedWindowsNote(counts.skipped_windows, &buf), unattemptedWindowsNote(counts.unattempted_windows, &left_buf), writeFailureNote(counts.write_failed, &fail_buf) }) catch {};
    }
    // 入库前过滤（memory/worth.zig）：单独一行，不然"模型给了 8 条、入库 5 条"
    // 对不上账。
    w.writeAll(filteredNote(counts.filtered)) catch {};
    w.writeAll(staleNote(counts.stale_statements)) catch {};
    if (counts.superseded > 0) {
        w.print("  [记忆更新] {d} 条旧说法被新说法推翻——留在库里但不再注入（/memory list 可见，/memory pin <id> 恢复）。\n", .{counts.superseded}) catch {};
    }
    return counts;
}

/// 入库前过滤掉的条数怎么说（memory/worth.zig：套话 / 进度旁白 / 说了一半）。
fn filteredNote(n: usize) []const u8 {
    if (n == 0) return "";
    return "  [过滤] 有候选被入库前过滤掉（套话 / 进度旁白 / 说了一半），未入库、未建向量。\n";
}

/// 被推翻过的旧说法又被原样提出来、而这次的说法不比那次推翻晚（多半是补提
/// 一份旧存档）：没有写回，那条旧说法仍是作废状态。条数对不上账时靠这行解释。
fn staleNote(n: usize) []const u8 {
    if (n == 0) return "";
    return "  [未恢复] 有候选是被推翻过的旧说法的原句，而这次的说法不比那次推翻晚——未写回，旧说法仍作废。\n";
}

/// 关键词兜底路径的入库前过滤（memory/worth.zig）：不值长记的不进库、不写
/// 向量，只计数。返回 true = 可以入库。`shape_only`：这条取自用户自己的话
/// （`ExtractedFact.from_user`）——只查形状，"助手口吻 / 进度旁白 / 自我介绍"
/// 那几类内容规则不适用于用户说的话（第二轮审查发现）。
fn worthStoringAs(content: []const u8, shape_only: bool, counts: *ApplyCounts) bool {
    const verdict = if (shape_only) worth.judgeShape(content) else worth.judge(content);
    if (verdict == .keep) return true;
    counts.filtered += 1;
    logger.info("memory: fact not worth keeping ({s}) — {s}", .{ worth.label(verdict), content });
    return false;
}

/// 一条模型事实入库（applyLlmExtraction 的循环体；写失败只计数，不中断）。
///
/// 2026-12-11 审查修正两处：
///   · 开头的客套先去掉再判、再入库（"你说得对，构建统一用 zig build"——原样
///     会被当成"助手在对用户说话"挡掉，库里那条错的旧说法就一直留着）；
///   · 带 `supersedes` 的新说法只查形状：它推翻的是一行旧说法，内容类规则
///     （套话 / 旁白 / 自我介绍）不该拦它。
fn storeLlmFact(mem: *memory_mod.MemorySystem, idx: *FactIndex, f_in: extraction_mod.ExtractedFact, counts: *ApplyCounts, origin_ms: ?i64) void {
    var f = f_in;
    // 切片仍指进 out.facts 里那一份（释放的是原指针，这里不动所有权）。
    f.content = worth.stripOpener(f.content);
    // 只查形状的三种：带 supersedes 的新说法、用户偏好（它本来就是用户的
    // 规矩，模型可能照用户的原话抄：「不要每次都问有什么可以帮忙的」）。
    const shape_only = f.supersedes.len > 0 or f.fact_type == .user_preference;
    const verdict = if (shape_only) worth.judgeShape(f.content) else worth.judge(f.content);
    if (verdict != .keep) {
        counts.filtered += 1;
        logger.info("memory: fact not worth keeping ({s}) — {s}", .{ worth.label(verdict), f.content });
        return;
    }
    const learned_at = origin_ms orelse util_time.nowMillis();
    const outcome = storeFact(mem, factTier(mem, f.fact_type, true), factEntry(f, learned_at), idx) catch {
        counts.write_failed += 1;
        return;
    };
    switch (outcome) {
        .inserted => counts.stored += 1,
        .merged => counts.merged += 1,
        .stale_statement => counts.stale_statements += 1,
    }
    if (f.supersedes.len > 0) counts.superseded += supersedeOld(mem, idx, f, learned_at, counts);
}

/// 库里那一行（换行抹成空格、截到清单上限之后）是不是清单里回抄的那一条。
fn sameFlattened(content: []const u8, want: []const u8, arena: std.mem.Allocator) bool {
    const shown = content[0..injection_mod.utf8Boundary(content, EXISTING_ROW_BYTES)];
    if (std.mem.indexOfScalar(u8, shown, '\n') == null) return std.mem.eql(u8, shown, want);
    const buf = arena.alloc(u8, shown.len) catch return false;
    for (shown, 0..) |c, i| buf[i] = if (c == '\n') ' ' else c;
    return std.mem.eql(u8, buf, want);
}

/// 把模型判定被 `f` 推翻的旧说法软删除（description 加 types.SUPERSEDED_PREFIX
/// 前缀：行留着，不再注入）。对不上 / 指向置顶行 / 指向这条新事实刚并进去的
/// 那一行 / 这份存档比库里那条说法还早——都不动（宁漏勿错）。返回推翻了几行。
fn supersedeOld(mem: *memory_mod.MemorySystem, idx: *FactIndex, f: extraction_mod.ExtractedFact, learned_at: i64, counts: *ApplyCounts) usize {
    loadSlot(idx, 0, &mem.episodic_mem);
    if (mem.hasUserStore()) loadSlot(idx, 1, &mem.user_mem.?);
    var n: usize = 0;
    // 这条新说法自己的 id：supersedes 指向它自己时（模型把新旧写成同一句）
    // 不能软删——否则新事实刚入库就被它自己作废（2026-12-11 审查）。
    const new_id = injection_mod.memoryId(f.content, @tagName(f.fact_type));
    for (f.supersedes) |old_text| {
        const want = std.mem.trim(u8, old_text, " \t\r\n");
        if (want.len < 8) continue;
        const slots: usize = if (mem.hasUserStore()) 2 else 1;
        for (0..slots) |slot_i| {
            const st = if (slot_i == 0) &mem.episodic_mem else &mem.user_mem.?;
            for (idx.rows[slot_i].items) |*row| {
                if (std.mem.eql(u8, &row.id, &new_id)) continue;
                // 逐字对：清单里的每一行就是库里的正文原样（换行抹成空格之后）。
                if (!sameFlattened(row.content, want, idx.arena)) continue;
                if (row.pinned or row.superseded()) continue;
                if (idx.last_hit) |lh| {
                    if (std.mem.eql(u8, &lh, &row.id)) continue;
                }
                // 来的说法比库里那条早：不是改口，是旧说法（与查重同一条规矩）。
                if (learned_at < row.created_at) continue;
                const desc = idx.arena.print("superseded:{s}", .{row.description}) catch continue;
                var updated = row.*;
                updated.description = desc;
                // 续期：被推翻的行要留出"发现推翻错了、/memory pin 恢复"的窗口——
                // 不续期的话它就是一个过期候选，下一次清理（至多 81.5 分钟后）
                // 就被硬删，恢复的安全网也就没了。
                updated.updated_at = learned_at;
                // 写不进去要计数：库暂时不可写时存档得留下重试，不能当成功
                // 删掉（否则新旧两个说法都留在库里、都注入）。
                st.updateContent(updated) catch {
                    counts.write_failed += 1;
                    continue;
                };
                mem.changes += 1;
                row.description = desc;
                n += 1;
                logger.info("memory: superseded by a newer statement — {s}", .{row.content});
            }
        }
    }
    return n;
}

/// 入库结果里"没写进去的那几条"怎么说——模型路径、关键词路径、放弃 / 挤出
/// 时的兜底共用一句（第三轮复审 I1 / I-3：此前三种口径，collect 与兜底在
/// 库写不进时说成"没有找到可入库的事实"）。
fn writeFailureNote(n: usize, buf: []u8) []const u8 {
    if (n == 0) return "";
    return std.mem.print(buf, "；{d} 条没写进记忆库（库只读或被占用）", .{n}) catch "";
}

/// 回复里"没有可用内容"的窗数——那几段对话的事实没提出来，如实带上。
fn skippedWindowsNote(n: usize, buf: []u8) []const u8 {
    if (n == 0) return "";
    return std.mem.print(buf, "；{d} 窗没有可用内容，那部分对话的事实未提取", .{n}) catch "";
}

/// 没来得及请求的窗数（同步档死线 / 中途出错）——那几段对话的事实没提出来。
/// 与"没有可用内容"分开说：一个是模型没给，一个是没问（第五轮复审 Y-1）。
fn unattemptedWindowsNote(n: usize, buf: []u8) []const u8 {
    if (n == 0) return "";
    return std.mem.print(buf, "；{d} 窗没来得及提取（死线 / 出错），那部分对话的事实未提取", .{n}) catch "";
}

/// 同步档落库（extractSessionMemoriesBounded 的两处共用）。同步档没有存档
/// 可以留待重试，所以三种结果都要有一行：入库了几条（applyLlmExtraction
/// 自己打，写失败的条数一并带上——第四轮 I1）、整批没写进去（同上）、0 条
/// （这里打）。
fn applyAndReport(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, bus: ?*task_mod.EventBus, w: *std.Io.Writer, out_in: LlmExtraction) void {
    const counts = applyLlmExtraction(mem, kg, bus, w, out_in) catch return;
    if (counts.stored + counts.merged + counts.write_failed == 0) {
        // 0 条也要开口：此前同步档"模型回了、但没有事实"时一行输出都没有。
        // 写失败的那行 applyLlmExtraction 已经打过（I1 之后），这里不再重复
        // （第五轮复审 nit：曾打两行）。
        var skip_buf: [96]u8 = undefined;
        var left_buf: [96]u8 = undefined;
        std.Io.Writer.print(w, "  [本次会话的模型提取没有需要入库的新事实{s}{s}]\n", .{
            skippedWindowsNote(counts.skipped_windows, &skip_buf),
            unattemptedWindowsNote(counts.unattempted_windows, &left_buf),
        }) catch {};
    }
}

pub fn extractSessionMemories(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, history: *std.ArrayList(llm.Message), bus: ?*task_mod.EventBus, w: *std.Io.Writer) !void {
    _ = try extractSessionMemoriesCounted(mem, kg, history, bus, w);
}

/// 同 extractSessionMemories，返回入库结果（退出存档时据此决定要不要给存档
/// 打 .kw 标记：标记的意思是"这次退出的关键词兜底已经把事实收下了"，有写
/// 失败就不能打——日后被挤出 / 放弃时还得再跑一遍）。`kg` 保留在签名里
/// 与调用方对齐，不再使用：兜底事实不写图谱（见 storeCandidates）。
fn extractSessionMemoriesCounted(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, history: *std.ArrayList(llm.Message), bus: ?*task_mod.EventBus, w: *std.Io.Writer) !ApplyCounts {
    _ = kg;
    // ── Keyword heuristics（无 provider 的兜底路径；LLM 主路径在
    //    llmExtractSession / extractSessionMemoriesBounded，修复批 C7 删掉了
    //    这里从不可达的 prov 分支）。──
    var candidates: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
    defer freeCandidates(mem.allocator, &candidates);
    try collectHistoryCandidates(mem.allocator, history, &candidates);
    return storeCandidates(mem, bus, w, candidates.items, null);
}

/// 候选列表的释放：每条 content 是提取引擎按同一分配器分配的堆字符串。
fn freeCandidates(alloc: std.mem.Allocator, candidates: *std.ArrayList(extraction_mod.ExtractedFact)) void {
    for (candidates.items) |f| alloc.free(f.content);
    candidates.deinit(alloc);
}

/// 关键词兜底的候选，按时间顺序：整段会话的**用户**发言，外加会话笔记。
/// 助手的发言不扫（2026-12-10 止噪批，此前用户 / 助手都扫）：助手的技术
/// 说明里 always / never / fix 极常见，一句「The cache is never invalidated
/// here」会被当成永不过期的用户偏好入库；没有模型可用时，用户自己说过的话
/// 才是这个库唯一可靠的来源。
fn collectHistoryCandidates(
    alloc: std.mem.Allocator,
    history: *std.ArrayList(llm.Message),
    candidates: *std.ArrayList(extraction_mod.ExtractedFact),
) !void {
    var engine = extraction_mod.ExtractionEngine.init(alloc);
    defer engine.deinit();
    // Collect candidates across the whole session first.
    for (history.items) |msg| {
        if (msg.role != .user) continue;
        if (isHarnessFrame(msg)) {
            // 技能帧只扫用户写的 Task 段（B5）。
            if (skillTaskText(msg)) |task| try collectCandidates(&engine, candidates, "user", task, alloc);
            continue;
        }
        for (msg.content) |block| {
            if (block != .text) continue;
            // 上一版摘要（user 角色、模型写的）不是用户说的话（第二轮审查发现）。
            if (compaction.isSummaryText(block.text)) continue;
            try collectCandidates(&engine, candidates, @tagName(msg.role), block.text, alloc);
        }
    }
    // 会话笔记（#15）：模型自己记下的决定/已确认事实/下一步，当作 assistant
    // 发言一起扫——不依赖这些内容恰好还在对话里（压缩后多半已经不在）。
    if (session_notes.snapshot(alloc)) |notes| {
        defer alloc.free(notes);
        try collectCandidates(&engine, candidates, "assistant", notes, alloc);
    }
}

/// 关键词兜底入库。选哪些看重要度（φ：留前 condensationTarget(n) 条），**入库
/// 顺序看时间**（复审 N-g）：此前按重要度排完直接入库，而 superseded 是"后
/// 处理者胜"——同一会话里先说的「提交前跑测试」可能排在后说的「不要跑
/// 测试」之后处理，把新说法翻回去。候选按出现顺序收集，这里先按重要度
/// 选出前 target 条，再按出现顺序排回去。
/// 不写知识图谱（2026-12-10 止噪批）：原先把每条兜底事实的**前 48 字节**
/// 当一个节点、相邻事实连 co_extracted 边——节点内容是记忆行的截断复制品，
/// 而图谱只写不读，这部分只贡献孤立节点。
fn storeCandidates(mem: *memory_mod.MemorySystem, bus: ?*task_mod.EventBus, w: *std.Io.Writer, candidates: []const extraction_mod.ExtractedFact, origin_ms: ?i64) !ApplyCounts {
    const alloc = mem.allocator;
    var counts = ApplyCounts{};
    if (candidates.len == 0) return counts;
    // 入库前过滤放在 φ **之前**（2026-12-11 审查修正）：先筛掉不值长记的，再按
    // 重要度取前 target 条。放在后面的话，噪声会先占掉 φ 的名额，正经的技术
    // 事实还没轮到被评判就被挤掉了。
    var kept: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
    defer kept.deinit(alloc);
    for (candidates) |f| {
        if (!worthStoringAs(f.content, f.from_user, &counts)) continue;
        kept.append(alloc, f) catch break;
    }
    const live = kept.items;
    if (live.len == 0) {
        w.writeAll(filteredNote(counts.filtered)) catch {};
        return counts;
    }
    const target = @min(math_mod.condensationTarget(live.len), live.len);
    const order = try alloc.alloc(usize, live.len);
    defer alloc.free(order);
    for (order, 0..) |*v, i| v.* = i;
    const ByImportance = struct {
        c: []const extraction_mod.ExtractedFact,
        fn lessThan(self: @This(), a: usize, b: usize) bool {
            if (self.c[a].importance != self.c[b].importance) return self.c[a].importance > self.c[b].importance;
            return a < b; // 重要度相同：先出现的在前（结果确定）
        }
    };
    std.sort.pdq(usize, order, ByImportance{ .c = live }, ByImportance.lessThan);
    const picked = order[0..target];
    std.sort.pdq(usize, picked, {}, comptime std.sort.asc(usize));

    // 入库走 storeFact（续批 #18）：兜底事实一律留项目层（见 factTier）。
    var arena = std.heap.ArenaAllocator.init(mem.allocator);
    defer arena.deinit();
    var idx = FactIndex{ .arena = arena.allocator() };
    var stored: usize = 0;
    var merged: usize = 0;
    for (picked) |i| {
        const f = live[i];
        var entry = factEntry(f, origin_ms orelse util_time.nowMillis());
        // 对一份存档跑兜底时（放弃 / 挤出）：这份存档的时间只当"学到的日期"
        // ——它决定这条说法比不比得上后来的一次推翻（见 storeFact）；更新时间
        // 仍是现在，否则一个月前的存档兜底入库的行立刻成了清理候选。
        if (origin_ms != null) entry.updated_at = util_time.nowMillis();
        const outcome = storeFact(mem, factTier(mem, f.fact_type, false), entry, &idx) catch {
            counts.write_failed += 1;
            continue;
        };
        switch (outcome) {
            .inserted => stored += 1,
            .merged => merged += 1,
            .stale_statement => counts.stale_statements += 1, // 被推翻过的旧说法原句、又不比推翻晚：不恢复
        }
    }
    counts.stored = stored;
    counts.merged = merged;
    if (stored + merged > 0) landed_batches += 1;
    if (stored > 0) {
        var note_buf: [48]u8 = undefined;
        var fail_buf: [64]u8 = undefined;
        const note = if (merged > 0) std.mem.print(&note_buf, " ({d} updated in place)", .{merged}) catch "" else "";
        try w.print("  Saved {d} memories for future sessions.{s}{s}\n", .{ stored, note, writeFailureNote(counts.write_failed, &fail_buf) });
        if (bus) |b| b.emit(.{ .memory_updated = .{ .stored = @intCast(@min(stored, 255)) } });
    } else if (merged > 0) {
        var fail_buf: [64]u8 = undefined;
        try w.print("  Updated {d} memories in place (already known, re-confirmed){s}.\n", .{ merged, writeFailureNote(counts.write_failed, &fail_buf) });
    } else if (counts.write_failed > 0) {
        var fail_buf: [64]u8 = undefined;
        try w.print("  Keyword extraction found {d} candidate(s){s}.\n", .{ counts.write_failed, writeFailureNote(counts.write_failed, &fail_buf) });
    }
    w.writeAll(filteredNote(counts.filtered)) catch {};
    w.writeAll(staleNote(counts.stale_statements)) catch {};
    return counts;
}

// ─── 关键词兜底的另一个文本源：存档转录（放弃模型提取时用，复审 N-c）────

/// `notes`：这一块是会话笔记（模型自写的决定 / 已确认事实 / 下一步），不是
/// 助手的发言——关键词兜底扫用户发言和笔记，不扫助手发言。
const TranscriptBlock = struct { role: []const u8, text: []const u8, notes: bool = false };

const TranscriptLine = enum { user, assistant, notes, tool, signals, continuation };

/// 转录一行的类别。行首标签见 renderExtractionTranscript：`[user] …`、
/// `[assistant] …` 是发言；`[… ] calls tool …`、`[tool result] …`、
/// `[tool error] …` 不是；其余都是多行正文的后续行。
/// **只认渲染器真会产出的那几种标签**（第三轮复审 I-6）：此前"不是发言的
/// 方括号行"一律当工具行、结束当前发言块——用户贴的清单（`[ ] 登录报错`）、
/// 顶格的 JSON（`[{"a":1}]`）会把发言截断，其后的偏好整段丢失。
fn transcriptLineKind(line: []const u8) TranscriptLine {
    if (line.len < 2 or line[0] != '[') return .continuation;
    const close = std.mem.indexOfScalar(u8, line, ']') orelse return .continuation;
    const label = line[1..close];
    const rest = line[close + 1 ..];
    if (std.mem.eql(u8, label, "user")) {
        return if (std.mem.startsWith(u8, rest, " calls tool ")) .tool else .user;
    }
    if (std.mem.eql(u8, label, "assistant")) {
        return if (std.mem.startsWith(u8, rest, " calls tool ")) .tool else .assistant;
    }
    // 笔记段的段头："[assistant notes — the decisions, …]"。
    if (std.mem.startsWith(u8, label, "assistant notes")) return .notes;
    if (std.mem.startsWith(u8, label, "session signals")) return .signals;
    if (std.mem.eql(u8, label, "tool result") or std.mem.eql(u8, label, "tool error")) return .tool;
    return .continuation;
}

/// 从提取转录里取出下一个发言块（`from.*` 推进到它的后面）。存档是按窗口
/// 起点切的，开头可能是一条消息的半截行——没有标签，跳过。
fn nextTranscriptBlock(text: []const u8, from: *usize) ?TranscriptBlock {
    var i = from.*;
    var role: ?[]const u8 = null;
    var in_notes: bool = false;
    var start: usize = 0;
    while (i < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        const line = text[i..nl];
        const kind = transcriptLineKind(line);
        switch (kind) {
            .continuation => {
                // 多行正文的后续行：属于当前块；当前没有块就是开头的半截行。
            },
            .user, .assistant, .notes => {
                if (role) |r| {
                    // 新的一条发言：上一块到此为止（不含行尾的换行）。
                    from.* = i;
                    return .{ .role = r, .text = text[start .. i - 1], .notes = in_notes };
                }
                role = if (kind == .user) "user" else "assistant";
                in_notes = kind == .notes;
                const label_end = std.mem.indexOfScalar(u8, line, ']').? + 2; // "] " 之后
                start = i + @min(label_end, line.len);
            },
            .tool => {
                if (role) |r| {
                    from.* = i;
                    return .{ .role = r, .text = text[start .. i - 1], .notes = in_notes };
                }
            },
            // 会话信号段（退出时附在转录尾部的计数）：不是谁的发言——结束当前
            // 块；它后面的行都是没有块头的 continuation，自然被跳过。
            .signals => {
                if (role) |r| {
                    from.* = i;
                    return .{ .role = r, .text = text[start .. i - 1], .notes = in_notes };
                }
            },
        }
        i = nl + 1;
    }
    from.* = text.len;
    const r = role orelse return null;
    var end = text.len;
    while (end > start and text[end - 1] == '\n') end -= 1;
    var body = text[start..end];
    while (body.len > 0 and (body[0] == '\n' or body[0] == ' ')) body = body[1..];
    return .{ .role = r, .text = body, .notes = in_notes };
}

/// 对一份存档转录跑关键词兜底（不需要模型）。模型提取被放弃时用——与同步档
/// "LLM 失败 → 关键词"同一口径；此前延迟档放弃后这份会话什么都不会留下，
/// 提示里却写着"关键词兜底"。返回入库结果；写不出提示行也照常入库。
fn keywordFallbackFromTranscript(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, bus: ?*task_mod.EventBus, w: ?*std.Io.Writer, transcript: []const u8, origin_ms: ?i64) ?ApplyCounts {
    _ = kg; // 兜底事实不写图谱（见 storeCandidates）
    const alloc = mem.allocator;
    var candidates: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
    defer freeCandidates(alloc, &candidates);
    var engine = extraction_mod.ExtractionEngine.init(alloc);
    defer engine.deinit();
    var pos: usize = 0;
    while (nextTranscriptBlock(transcript, &pos)) |blk| {
        // 只扫用户发言和会话笔记；助手的发言跳过（同 collectHistoryCandidates）。
        if (std.mem.eql(u8, blk.role, "assistant") and !blk.notes) continue;
        collectCandidates(&engine, &candidates, blk.role, blk.text, alloc) catch break;
    }
    var sink: [512]u8 = undefined;
    var sink_writer = std.Io.Writer.fixed(&sink);
    const ww: *std.Io.Writer = w orelse &sink_writer;
    return storeCandidates(mem, bus, ww, candidates.items, origin_ms) catch null;
}

/// Write text with a left margin: `indent` before every line. `at_line_start`
/// carries the line position ACROSS calls (streaming deltas split lines
/// mid-chunk) — display only, the stored text stays raw.
pub fn writeMarginLines(w: *std.Io.Writer, s: []const u8, indent: []const u8, at_line_start: *bool) !void {
    var i: usize = 0;
    while (i < s.len) {
        if (at_line_start.*) {
            try w.writeAll(indent);
            at_line_start.* = false;
        }
        const nl = std.mem.indexOfScalar(u8, s[i..], '\n') orelse {
            try w.writeAll(s[i..]);
            return;
        };
        try w.writeAll(s[i .. i + nl + 1]);
        at_line_start.* = true;
        i += nl + 1;
    }
}

/// 对话边界收尾（closeConversation）：清掉被换走那段对话的工具 / 报错
/// 计数——留着旧数字会污染 /diagnose 对下一段对话的判断。（原
/// resetReflectionWindow：反思引擎 2026-12-11 并入提取后只剩这两个计数。）
pub fn resetToolWindow(window_tools: *u32, window_errors: *u32) void {
    window_tools.* = 0;
    window_errors.* = 0;
}

/// Snapshot of everything a background LLM worker needs to build its OWN
/// provider — values copied at dispatch time so settings hot-reloads and
/// model switches cannot dangle under a running worker.
const BackgroundLlmConfig = struct {
    backend: llm.BackendType,
    model: []u8, // alloc-owned copy
    api_key: ?[]u8 = null,
    base_url: ?[]u8 = null,
    ollama_host: []u8,
    /// 辅助调用的推理强度（effort.auxEffort：一律 low；null = 不发参数）。
    /// 提取这类结构化小调用不带它时，思考型模型会把整份
    /// 输出预算烧在推理上——2026-12-10 实测 glm-5.3：2048 的上限回来 2045
    /// 个思考 token、正文只有 `{"`（high 档同样截断）；带 low 后 0 思考、
    /// 7 秒出全量。
    effort: ?llm.provider.ReasoningEffort = null,

    /// pub（修复批 C4）：repl 的两处 spawn 调用点在不可能的配置上也要
    /// 释放快照（含 api key 副本）。
    pub fn deinit(self: BackgroundLlmConfig, alloc: std.mem.Allocator) void {
        alloc.free(self.model);
        if (self.api_key) |k| alloc.free(k);
        if (self.base_url) |b| alloc.free(b);
        alloc.free(self.ollama_host);
    }
};

/// Snapshot the current provider config for a background worker.
pub fn backgroundLlmConfig(alloc: std.mem.Allocator, switcher: *ModelSwitcher) ?BackgroundLlmConfig {
    const model = alloc.dupe(u8, switcher.modelName()) catch return null;
    errdefer alloc.free(model);
    const oh = alloc.dupe(u8, switcher.settings.api_keys.ollama_host) catch {
        alloc.free(model);
        return null;
    };
    const aux_effort = effort_mod.auxEffort(effort_mod.parseSetting(switcher.settings.reasoning_effort) orelse .max);
    return switch (switcher.backend) {
        .openai => BackgroundLlmConfig{
            .backend = .openai,
            .model = model,
            .api_key = if (switcher.settings.api_keys.openai) |k| (alloc.dupe(u8, k) catch null) else null,
            .base_url = if (switcher.settings.api_keys.openai_base_url) |b| (alloc.dupe(u8, b) catch null) else null,
            .ollama_host = oh,
            .effort = aux_effort,
        },
        .claude => BackgroundLlmConfig{
            .backend = .claude,
            .model = model,
            .api_key = if (switcher.settings.api_keys.anthropic) |k| (alloc.dupe(u8, k) catch null) else null,
            .base_url = if (switcher.settings.api_keys.anthropic_base_url) |b| (alloc.dupe(u8, b) catch null) else null,
            .ollama_host = oh,
            .effort = aux_effort,
        },
        .ollama => BackgroundLlmConfig{
            .backend = .ollama,
            .model = model,
            .ollama_host = oh,
        },
    };
}

pub const MemoryDecayCtx = struct {
    mem: ?*memory_mod.MemorySystem,
    /// 本会话是否已经注入过记忆。清理以"30 天没更新"为候选、靠注入续期
    /// （touch）把在用的记忆留在候选之外——所以必须先注入再清理。记忆块
    /// 推迟到第一条消息才建（#8），而 cron 在提示符循环顶就会跑第一次：
    /// 不设这道闸，隔了一个月没用的用户刚启动、还没打字，就先被清掉 38.2%。
    injected: bool = false,
    /// 首注后的补跑是否已执行（修复批 B7）：/clear 复位 mem_injected 会让
    /// 下一条消息重新进首注分支——不设这道闸，一个会话里 /clear 十次就
    /// 补跑十轮，"每轮清剩余候选的 38.2%"复利清盘。cron 的周期触发不受
    /// 此闸约束。
    catchup_done: bool = false,
};

/// P3 cron task: e-decay + φ condensation sweep. Ranks the STALE set
/// (entries untouched for 30+ days) by e^(-age/30d) × (access+1) and prunes
/// the bottom 38.2%. Runs on the MAIN thread via cron.drainDue (SQLite rule).
///
/// 2026-11-27 记忆修复批次 #7——"滚动清盘"的两个成因，这里修其一：
///   · 候选只取"最近更新的 200 条"里过期的 → 排在 200 名之外的永远不清，
///     而小库的全部条目都在这 200 条里，每次任务（每次启动 + 每 81.5 分钟）
///     都少 38.2%，十来次后只剩 3 条。现在候选 = 全库的过期条目。
///   · 另一个成因是 `touch` 从来没人调（注入不续期）——由调用方在注入后
///     续期修掉；本任务的 `injected` 闸保证"先续期、后清理"的顺序。
/// 在这套口径下：库小到预算装得下 → 每条每次会话都被注入 → 永不过期；
/// 库大到装不下 → 没被注入满 30 天的才进候选，按 e 衰减 × 访问次数
/// 从弱到强清理。`user` 类（用户偏好）不进候选，只能手删。
pub fn memoryDecayTask(opaque_ctx: ?*anyopaque) anyerror!void {
    const dc: *MemoryDecayCtx = @ptrCast(@alignCast(opaque_ctx orelse return));
    const ms = dc.mem orelse return;
    if (!dc.injected) return;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const now = util_time.nowMillis();
    const month_ms: i64 = 30 * 24 * 3600 * 1000;
    // 两个层各清各的（续批 #21）。用户层搬进去的非 user 类条目同样会过期。
    // 修复批 C7：一个库出错不再跳过另一个库（此前 try 在循环里）。
    var si: usize = 0;
    while (ms.nthStore(si)) |st| : (si += 1) {
        decayStore(st, a, now - month_ms, now) catch |e| {
            logger.warning("memory decay in the {s} store failed: {}", .{ @tagName(st.tier), e });
        };
    }
    // 清理可能删了行：只读快照（tools/memory_search.zig）下次在提示符处重建。
    ms.changes += 1;
}

/// 一个库的清理：候选 = 30 天没更新、非 user 类、没置顶的条目，按
/// e^(-age/30d) × (access+1) 从弱到强清掉 38.2%。
fn decayStore(st: *memory_mod.episodic.EpisodicStore, a: std.mem.Allocator, before_ms: i64, now: i64) !void {
    const stale = try st.retrieveStaleArena(a, before_ms);
    const n_cand = stale.len;
    if (n_cand < 4) return; // nothing meaningful to condense
    const scores = try a.alloc(f64, n_cand);
    for (stale, 0..) |row, i| {
        const age_days = @as(f64, @floatFromInt(now - row.updated_at)) / 86_400_000.0;
        scores[i] = std.math.exp(-age_days / 30.0) * @as(f64, @floatFromInt(row.access_count + 1));
    }
    const prune_n = @min(n_cand - 1, n_cand * 382 / 1000); // keep φ ≈ 61.8%
    if (prune_n == 0) return;
    // lowest-score selection（每 81.5 分钟一次，朴素选择即可）
    const used = try a.alloc(bool, n_cand);
    @memset(used, false);
    const prune = try a.alloc([16]u8, prune_n);
    var prune_len: usize = 0;
    while (prune_len < prune_n) : (prune_len += 1) {
        var lowest: ?usize = null;
        for (scores, 0..) |s, i| {
            if (used[i]) continue;
            if (lowest == null or s < scores[lowest.?]) lowest = i;
        }
        used[lowest.?] = true;
        prune[prune_len] = stale[lowest.?].id;
    }
    const deleted = st.deleteByIds(prune);
    if (deleted > 0) {
        // 向量索引同删（②审查发现：忘删会留幽灵向量——被清扫的记忆
        // 仍参与语义查重，误杀后续新记忆且表无界增长）。
        for (prune) |pid_hex| {
            vec_dedup.forgetMemory(st.db, pid_hex);
        }
        logger.info("memory: φ sweep pruned {d}/{d} stale entries in the {s} store (>30d untouched, user rows and pinned exempt)", .{ deleted, n_cand, @tagName(st.tier) });
        // NOTE: deliberately no memory_updated emit — that event marks
        // additions; a sweep log line is enough signal.
    }
}

/// P5 π 图谱扫描：孤立节点/断边检测，结果缓存给 /knowledge。跑在
/// cron 主线程契约下（与衰减/健康任务同）。
pub var last_graph_scan: ?knowledge_graph.KnowledgeGraph.GraphHealth = null;
pub var last_graph_scan_at: i64 = 0;

/// 向量索引对版（2026-12-11 审查）：库里的向量不是按现在的嵌入算法算的，就把
/// 两层库的行向量整张重建（启动时、主线程调用一次；≤1000 行，很快）。返回
/// 重建了几条。
pub fn reindexVectorsIfNeeded(ms: *memory_mod.MemorySystem) usize {
    var n: usize = 0;
    var si: usize = 0;
    while (ms.nthStore(si)) |st| : (si += 1) {
        if (vec_dedup.indexIsCurrent(st.db)) continue;
        vec_dedup.clearIndex(st.db);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const rows = st.retrieveAllArena(arena.allocator()) catch continue;
        for (rows) |r| vec_dedup.indexMemoryNoMark(st.db, r.id, r.content);
        // 整张写完才标「已是最新」（2026-12-15）：此前每写一行就顺手标，重建到一半
        // 被杀（关机 / 强退）→ 标记已是最新、剩下的行永远不再建索引，还不报错。
        // 现在中途被杀标记仍是旧值，下次启动重做。
        vec_dedup.markIndexCurrent(st.db);
        logger.info("memory: vector index rebuilt for the {s} store ({d} rows) — embedding algorithm changed", .{ @tagName(st.tier), rows.len });
        n += rows.len;
    }
    // 兜底：行在、向量不在（历史上任何原因漏建的）只补缺的，不走整张重建。
    var bi: usize = 0;
    while (ms.nthStore(bi)) |st| : (bi += 1) {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const rows = st.retrieveAllArena(arena.allocator()) catch continue;
        const filled = vec_dedup.indexMissingRows(st.db, rows);
        if (filled > 0) {
            logger.info("memory: vector index backfilled {d} row(s) in the {s} store", .{ filled, @tagName(st.tier) });
            n += filled;
        }
    }
    return n;
}

pub fn runGraphScan(kg: ?*knowledge_graph.KnowledgeGraph) void {
    const g = kg orelse return;
    if (last_graph_scan) |*h| h.deinit(allocator);
    last_graph_scan = g.scanHealth(allocator);
    last_graph_scan_at = util_time.nowMillis();
    const h = last_graph_scan.?;
    logger.info("graph scan: {d} nodes / {d} edges / {d} orphans / {d} broken", .{
        h.total_nodes, h.total_edges, h.orphan_nodes, h.broken_edges,
    });
}

pub const GraphScanCtx = struct { kg: ?*knowledge_graph.KnowledgeGraph };

pub fn graphScanTask(opaque_ctx: ?*anyopaque) anyerror!void {
    const c: *GraphScanCtx = @ptrCast(@alignCast(opaque_ctx orelse return));
    runGraphScan(c.kg);
}

pub const HealthCtx = struct {
    monitor: *runtime_monitor.RuntimeMonitor,
    bus: *task_mod.EventBus,
    w: *std.Io.Writer,
    /// Region-aware transcript writer + the flushable File.Writer: the
    /// monitor line must print ABOVE the live region when the check
    /// drains mid-turn (2026-11-06 — cron now drains in the turn's UI
    /// slices too, so the old bare-`w` print would smear the input row).
    ow: *std.Io.Writer,
    file_writer: *std.Io.File.Writer,
    /// Live model context (window re-estimated at check time — the model
    /// can switch mid-session). The first wiring compared against
    /// settings.max_tokens — the RESPONSE cap (4096!) — so every active
    /// session read "context window near limit" as a false positive.
    switcher: *ModelSwitcher,
    llm_calls: *std.atomic.Value(u32),
    llm_429s: *std.atomic.Value(u32),
    est_tokens: *std.atomic.Value(u32),
    /// Dedup: print only when the failing-rule signature CHANGES — the
    /// same warning every 60s used to stack into noise walls.
    /// 上一次检查没过的规则（规则表顺序；前 last_warn_n 个）。规则表是编译期的，
    /// 不会超过 MAX_RULES。`warn_seen` = 上一次检查有规则没过。
    /// 2026-12-11 审查：原先只比"条数 + 第一条"——两条都没过、换成另一条时
    /// 条数与第一条都没变，新的事故不提示、不计数。
    last_warn_ids: [runtime_monitor.MAX_RULES][]const u8 = @splat(""),
    last_warn_n: usize = 0,
    warn_seen: bool = false,
    /// 记忆系统（2026-12-11 给监控喂真数据）：条数随查随取；库完整性每
    /// INTEGRITY_INTERVAL_MS 查一次——integrity_check 不是白拿的。null = 记忆
    /// 不可用，存储完整性规则照旧喂 true。
    mem: ?*memory_mod.MemorySystem = null,
    last_integrity_at: i64 = 0,
    last_integrity_ok: bool = true,
    /// 上一次检查时事件环里的子代理成败累计：任务健康规则看的是**两次检查
    /// 之间**的成败（一次事故只在那一次检查里没过），不是整段对话的累计——
    /// 否则开头失败过一次，后面每一分钟都报"任务失败率过高"。
    last_sub_ok: u32 = 0,
    last_sub_failed: u32 = 0,
    /// 网络类 LLM 失败（超时 / 连接被拒 / 被重置）的计数，每次检查 swap 清零。
    llm_neterrs: ?*std.atomic.Value(u32) = null,
};

pub const INTEGRITY_INTERVAL_MS: i64 = 10 * 60 * 1000;

/// 这次没过的规则与上一次记下的是不是同一组。规则按表顺序产出，顺序确定，
/// 按序逐个比即可。
pub fn warnSetChanged(prev: []const []const u8, failures: []const runtime_rules.FailedCheck) bool {
    if (prev.len != failures.len) return true;
    for (prev, failures) |p, f| {
        if (!std.mem.eql(u8, p, f.rule_id)) return true;
    }
    return false;
}

/// P3 cron task: runtime monitor checks on the main thread. The api-rate
/// signal is the LLM-call delta since the previous check (~1/min at the
/// default 60s interval). Failures print one compact line + a
/// resource_warning event; suggested fixes stay in the report below it.
pub fn healthCheckTask(opaque_ctx: ?*anyopaque) anyerror!void {
    const hc: *HealthCtx = @ptrCast(@alignCast(opaque_ctx orelse return));
    const calls = hc.llm_calls.swap(0, .monotonic);
    // 真数据（2026-12-11，监控此前在这几项上喂的是常量、规则永远"通过"）：
    //   · 子代理扇出的成败——事件环里的累计，取**自上一次检查以来**的增量
    //     （agent_dispatch 每次扇出发 task_completed / task_failed；用户取消
    //     不算失败；/clear 清环后累计回落，增量按 0 算）；
    //   · 记忆条数、库完整性——记忆系统（两层库；完整性 10 分钟一次，查不
    //     成——库忙——就沿用上一次的结论，不把"忙"报成"坏了"）。
    var sig: task_mod.EventBus.Signals = .{};
    hc.bus.summarize(&sig);
    const sub_ok_total = sig.subagent_ok;
    const sub_failed_total = sig.subagent_failed;
    const sub_failed = sub_failed_total -| hc.last_sub_failed;
    const sub_total = (sub_ok_total + sub_failed_total) -| (hc.last_sub_ok + hc.last_sub_failed);
    hc.last_sub_ok = sub_ok_total;
    hc.last_sub_failed = sub_failed_total;
    var entry_count: usize = 0;
    if (hc.mem) |ms| {
        entry_count = ms.episodic_mem.count();
        if (ms.user_mem) |*um| entry_count += um.count();
        const now = util_time.nowMillis();
        if (now - hc.last_integrity_at >= INTEGRITY_INTERVAL_MS) {
            hc.last_integrity_at = now;
            // 两层库各查各的，结论按最坏的定：有一层损坏 → 损坏；都没损坏、
            // 至少一层查成了 → 完好；全都没查成（库忙）→ 沿用上一次的结论。
            // （第二轮审查：原先一个布尔把"这层没查成"盖掉了——用户层报了损坏，
            // 10 分钟后它只是忙，就被项目层的 ok 覆盖成"完好"。）
            var corrupt = false;
            var checked: usize = 0;
            for ([_]?*database_mod.Database{ ms.db, if (ms.user_mem) |*um| um.db else null }) |maybe_db| {
                const db = maybe_db orelse continue;
                switch (db.integrityStatus() catch database_mod.Database.Integrity.unknown) {
                    .ok => checked += 1,
                    .corrupt => {
                        checked += 1;
                        corrupt = true;
                    },
                    .unknown => {}, // 这次没查成：不动结论
                }
            }
            if (checked > 0) hc.last_integrity_ok = !corrupt;
        }
    }
    hc.monitor.updateContext(.{
        // RSS（2026-12-29，P65 2.5）：此前恒为 0，规则永远"通过"。实测 pty 套件
        // 里的活会话 18–28 MB；上限 256 MB（规则在 80% ≈ 205 MB 报警）——一次
        // dispatch 泄 20 MB 的量级十几次才到，正常会话（含几张 1568px 的图）
        // 远够不到。读不到（Windows）= 0 → 规则照旧 pass、/context 标未启用。
        .memory_used_bytes = rss_mod.residentBytes() orelse 0,
        .memory_limit_bytes = 256 * 1024 * 1024,
        .memory_entry_count = entry_count,
        .api_calls_last_minute = calls,
        .api_rate_limit = 60,
        .api_rate_limited_count = hc.llm_429s.swap(0, .monotonic),
        .db_integrity_ok = hc.last_integrity_ok,
        .current_tokens = hc.est_tokens.load(.monotonic),
        // The real context WINDOW for the live model (e.g. glm-5.3 →
        // 131072), not the response cap.
        .max_tokens = llm.provider.contextEstimate(hc.switcher.modelName(), hc.switcher.backend),
        .task_failed_count = sub_failed,
        .task_total_count = sub_total,
        .network_timeout_count = if (hc.llm_neterrs) |n| n.swap(0, .monotonic) else 0,
        .active_tasks = 0, // 在飞任务数没有便宜的读法；规则未启用
        .max_concurrent_tasks = 4,
    });
    hc.monitor.noteCheck();
    var failures: std.ArrayList(runtime_rules.FailedCheck) = .empty;
    defer failures.deinit(allocator);
    try hc.monitor.runChecks(&failures);
    if (failures.items.len == 0) {
        hc.warn_seen = false;
        hc.last_warn_n = 0;
        return;
    }
    if (hc.warn_seen and !warnSetChanged(hc.last_warn_ids[0..hc.last_warn_n], failures.items)) return; // 同一件事故的后续 tick：不重复提示、不重复计数、不重复发事件
    hc.warn_seen = true;
    hc.last_warn_n = @min(failures.items.len, runtime_monitor.MAX_RULES);
    for (hc.last_warn_ids[0..hc.last_warn_n], failures.items[0..hc.last_warn_n]) |*dst, f| dst.* = f.rule_id;
    const needs_user = hc.monitor.noteFailures(&failures);
    // Through the RegionWriter: lands ABOVE the live region when
    // the check drains mid-turn (line-atomic), verbatim at the
    // prompt — a bare write here smeared the persistent input
    // row whenever the drain raced an active turn.
    std.Io.Writer.print(hc.ow, "\x1b[2m  [monitor] {d} runtime warning(s) — {s}\x1b[0m\n", .{ failures.items.len, failures.items[0].message }) catch {};
    std.Io.File.Writer.flush(hc.file_writer) catch {};
    // 环的读者是退出存档的会话信号（sessionSignalsText）：按**事故**计——告警
    // 几次（每次带没过的规则）、其中几次是要人介入的（critical / error 级）。
    hc.bus.emit(.{ .resource_warning = .{ .failed_checks = @intCast(@min(failures.items.len, 255)) } });
    if (needs_user) hc.bus.emit(.user_intervention_needed);
}

/// 退出期提取（2026-11-10 定纲重设计）：默认 **0 = 延迟档**——退出只做
/// 毫秒级动作（关键词启发式 + 转录落盘），LLM 提取移交下次启动的后台
/// 线程（推理模型对 JSON 提取常 >8s，同步等超时后拿到的还是启发式，
/// 等待纯浪费）。ZIV_EXIT_EXTRACT_MS>0 = 选择回到同步等待档（旧行为，
/// 上限即该值）；显式 0 = 维持延迟档。
pub const EXIT_EXTRACT_DEADLINE_MS: i64 = 0;

pub fn exitExtractDeadlineMs() i64 {
    if (env.get("ZIV_EXIT_EXTRACT_MS")) |v| {
        const n = std.fmt.parseInt(i64, v, 10) catch return EXIT_EXTRACT_DEADLINE_MS;
        return @max(0, n);
    }
    return EXIT_EXTRACT_DEADLINE_MS;
}

/// 这份配置快照能不能真的跑模型提取——与 extractSessionMemoriesBounded 的
/// "没有 key 就直落启发式"同一口径（makeBackgroundProviderInto 对
/// openai/claude 没有 key 会返回 null）。
pub fn llmExtractionPossible(cfg: ?BackgroundLlmConfig) bool {
    const c = cfg orelse return false;
    return c.api_key != null or c.backend == .ollama;
}

/// 会话信号段的段头（见 sessionSignalsText）。
pub const SIGNALS_HEAD = "[session signals — automatic counts of what went wrong in this session; use them only as hints for lesson_learned]\n";

/// 事件环的读者（2026-12-11）：退出存档时把这一会儿**出过的问题**写进转录
/// 尾部——教训提取只看对话，看不到"工具报错了 40 次""思考三次吃光预算"
/// "用户打断了两次"这些计数。只收异常：什么都没出过错就不写这一段（"提取
/// 有用的，不是什么都提取"）。例行事件（提问开始 / 结束、记忆更新…）不进。
pub fn sessionSignalsText(alloc: std.mem.Allocator, bus: ?*task_mod.EventBus, monitor: ?*runtime_monitor.RuntimeMonitor) ?[]u8 {
    const b = bus orelse return null;
    var sig: task_mod.EventBus.Signals = .{};
    b.summarize(&sig);
    if (!sig.any()) return null;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const w = &aw.writer;
    w.writeAll(SIGNALS_HEAD) catch return null;
    if (sig.tool_errors > 0) w.print("- tool errors: {d}\n", .{sig.tool_errors}) catch return null;
    if (sig.subagent_failed > 0) w.print("- subagent jobs: {d} of {d} failed\n", .{ sig.subagent_failed, sig.subagent_ok + sig.subagent_failed }) catch return null;
    if (sig.budget_burned > 0) w.print("- reasoning exhausted the output budget and the request had to be resent: {d} time(s)\n", .{sig.budget_burned}) catch return null;
    if (sig.user_concerns > 0) w.print("- the user interrupted the assistant mid-generation (Esc): {d} time(s)\n", .{sig.user_concerns}) catch return null;
    if (sig.health_warnings > 0) {
        w.print("- runtime warnings from the periodic health checks: {d} (", .{sig.health_warnings}) catch return null;
        if (monitor) |m| {
            if ((m.warnSummary(w, 4) catch 0) == 0) w.writeAll("rule names unavailable") catch return null;
        } else w.writeAll("rule names unavailable") catch return null;
        w.writeAll(")") catch return null;
        if (sig.intervention_needed > 0) w.print("; in {d} of them a critical/error-level rule failed and the user's attention was needed", .{sig.intervention_needed}) catch return null;
        w.writeAll("\n") catch return null;
    }
    var list = aw.toArrayList();
    return list.toOwnedSlice(alloc) catch null;
}

/// 会话结束的记忆收尾——/quit、Ctrl-D、/clear、/resume 的调用点共用一份决策
/// （2026-11-27 记忆修复批次 #1；此前各处各抄一份）。
///
///   同步档（ZIV_EXIT_EXTRACT_MS>0）：有界等模型；失败/超时 → 关键词兜底。
///   延迟档（默认）：
///     有模型可用 → **只存档转录**，LLM 提取下次启动后台补。
///     没有模型   → 关键词兜底照旧 + 存档（以后配了 key 还能补提）。
///
/// 延迟档原先无条件先跑关键词兜底。兜底本是"无模型"的降级方案，在这里却
/// 成了必经步骤：整条消息入库的污染每次退出都发生；而且它是同步入库的
/// ——下次启动注入的是这批，模型提取的高质量事实反而要隔一个会话才到。
pub fn sessionEndExtraction(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    history: *std.ArrayList(llm.Message),
    bus: ?*task_mod.EventBus,
    w: *std.Io.Writer,
    file_writer: ?*std.Io.File.Writer,
    alloc: std.mem.Allocator,
    io: std.Io,
    cfg: ?BackgroundLlmConfig,
    aux_cap: u32,
    monitor: ?*runtime_monitor.RuntimeMonitor,
) void {
    const t0 = util_time.nowMillis();
    const deadline = exitExtractDeadlineMs();
    // 会话信号（事件环的读者）两档都带：同步档接在提取用的转录末尾。
    const signals = sessionSignalsText(alloc, bus, monitor);
    defer if (signals) |sg| alloc.free(sg);
    if (deadline > 0) {
        extractSessionMemoriesBounded(mem, kg, history, bus, w, file_writer, alloc, cfg, aux_cap, deadline, signals orelse "");
        return;
    }
    const possible = llmExtractionPossible(cfg);
    // 延迟档用不到快照里的 key 副本——同步档由 Bounded 接手释放。
    if (cfg) |c| c.deinit(alloc);
    // 没有模型：先跑关键词兜底。它把事实**全部**收下了才给存档打 .kw 标记
    // （第四轮复审 N10：有写失败也打的话，日后被挤出 / 放弃时会跳过兜底、
    // 还说"已在当次退出时用关键词提取过"——那句是假的）。
    var note: ArchiveNote = .for_model;
    if (!possible) {
        note = if (extractSessionMemoriesCounted(mem, kg, history, bus, w)) |kc|
            (if (kc.write_failed == 0) ArchiveNote.keyword_done else ArchiveNote.keyword_failed)
        else |_|
            ArchiveNote.keyword_failed;
    }
    // 先存档、**成功之后**才给新存档腾位置（第三轮复审 N7：此前先挤后写，
    // 落盘失败时等于白挤一份）。存档尾部带会话信号（事件环的读者，2026-12-11）：
    // 这一段对话里出过的问题的计数——只收异常，没出过错就没有这一段。
    const result = deferSessionExtraction(alloc, io, history.items, w, note, signals orelse "");
    if (result == .archived) {
        displacePendingArchives(mem, kg, bus, w, alloc, io);
    } else if (result == .failed and possible) {
        // 转录够格却存不了盘：有模型时这份会话的 LLM 记忆不会发生——当场
        // 用关键词兜底收下，不让它整个丢掉（此前只提示）。没有模型时上面
        // 已经跑过兜底。
        extractSessionMemories(mem, kg, history, bus, w) catch {};
    }
    logger.info("session extraction: {d}ms", .{util_time.nowMillis() - t0});
}

/// 关键词兜底：把一段文本里的事实收进候选（噪声门 + 近似去重）。history
/// 的消息和会话笔记走同一个入口。
fn collectCandidates(
    engine: *extraction_mod.ExtractionEngine,
    candidates: *std.ArrayList(extraction_mod.ExtractedFact),
    role: []const u8,
    text: []const u8,
    a: std.mem.Allocator,
) !void {
    const facts = engine.extractFromMessage(role, text) catch return;
    defer if (facts.len > 0) a.free(@constCast(facts));
    for (facts) |f| {
        if (f.content.len < 8 or isLowSignal(f.content) or isNearDuplicate(candidates.items, f.content)) {
            a.free(f.content);
            continue; // echoes, symbol noise, re-extracted variants
        }
        try candidates.append(a, f);
    }
}

/// 提取转录末尾的会话笔记段（tools/notes_store.zig，#15）。转录只取末尾
/// 24K，笔记放最后就一定在窗口里——模型自己记下的决定、已确认事实、下一步
/// 不依赖"恰好落在窗口中"。空笔记 → null。
pub fn sessionNotesForExtraction(alloc: std.mem.Allocator) ?[]u8 {
    const notes = session_notes.snapshot(alloc) orelse return null;
    defer alloc.free(notes);
    return alloc.print("[assistant notes — the decisions, confirmed facts and next steps the assistant kept for this session]\n{s}\n", .{notes}) catch null;
}

/// 每回合的按问题检索（2026-11-27 记忆修复批次 #10）：全库 → 与当前消息的
/// 词面余弦 → 过阈值的最多 4 条 → 尾注文本。`alloc` 拥有返回的文本，
/// `arena` 承担检索过程的临时分配。命中即续期（touch）——被检索到也是
/// "被用到"。无命中 → null。
pub fn retrieveRelated(
    ms: *memory_mod.MemorySystem,
    alloc: std.mem.Allocator,
    arena: std.mem.Allocator,
    query: []const u8,
    exclude: []const [16]u8,
) ?[]u8 {
    // 太短的提问不检索（2026-12-10）：「好的」「继续」「看一下」这类一句话应答
    // 的向量只由几个通用二元组构成，跟库里不相干的条目也能过 0.20 的线——
    // 召回的是噪声，命中的还会计入续期。4 个汉字 / 约两个英文词以下不查。
    if (std.mem.trim(u8, query, " \t\r\n").len < injection_mod.RELATED_MIN_QUERY_BYTES) return null;
    // 两层一起查（续批 #21）：跨项目的偏好和本项目的记忆同一个口径召回。
    const entries = ms.retrieveTiersArena(arena, 1000) catch return null;
    if (entries.len == 0) return null;
    const query_vec = embedding_mod.embed(arena, query) catch return null;
    var hits: std.ArrayList(injection_mod.RelatedHit) = .empty;
    injection_mod.rankRelated(arena, entries, query_vec, exclude, &hits) catch return null;
    if (hits.items.len == 0) return null;
    for (hits.items) |hit| ms.touchAt(entries[hit.idx].tier, entries[hit.idx].id);
    return injection_mod.formatRelated(alloc, entries, hits.items) catch null;
}

// ─── 延迟提取（2026-11-10 定纲：退出零 LLM 等待） ─────────────────────
// 旧同步路径的两个实证问题：①glm 推理模型对 JSON 提取任务常想 >8s，
//   超时烧满死线后拿到的还是启发式（纯浪费）；②退出时网关慢 → 当时那套
//   反思的质量门（需要 LLM）也被跳过 → 罐头洞察未过门入库（污染）。
// 新架构：退出只做毫秒级动作（启发式 + 转录落盘）；LLM 提取移交下次
//   启动的分离线程；结果经文件交接（*.reply），主线程在提示符循环收
//   回并落库（sqlite THREADSAFE=2，DB 写永不出主线程）。

/// 锚点下的 pending_extract 目录（zivroot 迁移：原为模块常量字符串，
/// 4 处使用点改经此函数以继承项目根）。
const zivroot = @import("../util/zivroot.zig");
fn pendingDir(buf: []u8) []const u8 {
    return zivroot.sub(buf, "pending_extract");
}
/// 存档上限（2026-11-22 RCA 2→8）：纯文本几 KB/份——曾只留 2 份且启动
/// 只提 1 份，连续开关会话 3+ 次必然挤掉未提取的转录（LLM 深度记忆丢）。
const PENDING_KEEP: usize = 8;
/// 存档 / 回复文件的读取上限：8 窗 × 24K 的转录，加上各窗回复的余量。
const PENDING_FILE_LIMIT: usize = 256 * 1024;
/// 存档文件名的上限：13 位毫秒时间戳 + 后缀。
const PENDING_NAME_MAX: usize = 64;
/// 列目录时最多看这么多份（PENDING_KEEP 之外只多几份在途的）。
const PENDING_SCAN: usize = 16;

// 打开存档目录一律带 `.iterate = true`（第三轮复审 B1）。Linux 上不带它
// 打开的是 O_PATH 句柄、Windows 上不带 LIST 权限：迭代直接报错，而调用点
// 都是 `catch null`——错误被吞成"空目录"。macOS 的 O 没有 PATH 位，本机
// 永远复现不了；发布版里表现为退出照常存档、此后永远无人提取。
const PENDING_OPEN: std.Io.Dir.OpenOptions = .{ .iterate = true };

/// 一份存档（stem = 落盘时的毫秒时间戳）在存档目录里的文件：
///
///   <stem>.txt     转录存档——重提的原料。落库成功或放弃时才删。
///   <stem>.reply   模型的原始回复（worker 写、主线程读）。主线程解析失败且
///                  没到第三振 → 当场删掉：spawn 见 .reply 就不重提，留着它
///                  模型只会被问一次（复审 K-2）。
///   <stem>.fails   确定性失败的次数：worker 侧"模型回了、回复没法用"（空
///                  回复）与主线程侧解析失败（没有 JSON / 截断得一条事实都
///                  救不出）共用。第 3 次 → 放弃。
///   <stem>.retry   "<次数> <恢复时间 ms>"。网关 / 传输类失败**不计振**，按
///                  时间退避；退避表走完又失败 → 放弃（复审 K-3：此前不分
///                  失败类别，启动时网关不通 3 轮循环就删了存档）。
///   <stem>.wfails  "<轮次> <下次可试时间 ms>"。入库有写失败的轮次（库只读 /
///                  被占用）——同样按时间退避、有上限；.reply 留着重试入库
///                  （已写进去的那几条再来一遍是原地合并）。
///   <stem>.gaveup  worker 侧放弃时留的标记，内容是放弃原因的标签名。主
///                  线程据此跑关键词兜底、清理、提示；.txt 留给主线程用。
///   <stem>.kw      这份会话在它自己退出时已经跑过关键词兜底（当时没有
///                  模型）。日后被挤出 / 放弃时不必重跑，提示也不说假话
///                  （第三轮复审 I2）。
///   <stem>.attempt "<开始时间 ms>"。worker 开始一次尝试时写、结束时删。
///                  还新鲜 = 有 worker 在飞（两个 ziv 进程时不重复提取；
///                  上一个进程提取到一半退了的，也要等它放旧）；放了超过
///                  ATTEMPT_STALE_MS 还在 = 那次没完成——算一次失败，走退避
///                  （第三轮复审 I5：否则"启动、问一句、退出"的用法每次
///                  启动都白付一整份提取）。
///
///   清理一律按 PENDING_SIDECARS **全表**删（连 .txt 和各自的 .tmp）——此前
///   各处删各自的，终态留孤儿（第三轮复审 I-4）。状态文件全部先写 .tmp
///   再 rename：主线程与 worker、两个 ziv 之间不会读到半截（N4）。
///
/// 放弃 ≠ 静默丢弃：转录还在、且没跑过关键词兜底的，放弃 / 挤出前先过一遍
/// 关键词兜底（不需要模型——与同步档"LLM 失败 → 关键词"同一口径），并给
/// 用户一次可见提示；兜底本身写不进库时存档保留、按 .wfails 退避重试。
const PENDING_SIDECARS = [_][]const u8{ ".reply", ".fails", ".retry", ".wfails", ".gaveup", ".kw", ".attempt" };

/// 确定性失败第几次放弃。
const PENDING_MAX_TRIES: u64 = 3;
/// 传输类失败的退避表：第 n 次失败后等这么久再试。合计约 15.4 小时——
/// 网关短暂不可用、限流、重启窗口都罩得住；永久性的环境问题（密钥失效、
/// 模型下线）一天内收敛到放弃 + 关键词兜底，不会无限重试。
const RETRY_DELAYS_MS = [_]i64{ 60_000, 300_000, 900_000, 3_600_000, 7_200_000, 14_400_000, 28_800_000 };
/// 入库写失败各轮之间的间隔（合计约 7.8 小时）。库被别的进程占着、只读、
/// 磁盘满——每一轮都要逐条等满 busy_timeout，没有间隔就是主线程反复卡住
/// （第三轮复审 I3）。
const WRITE_RETRY_DELAYS_MS = [_]i64{ 30_000, 120_000, 600_000, 3_600_000, 21_600_000 };
/// worker 的尝试标记放这么久还没删，算上一次进程中途退出了。正常提取几十秒
/// 就完成并清掉标记；放这么久是留给"8 窗 × 慢网关"的余量——短于一次提取
/// 的话，两个 ziv 进程同时跑时后起的那个会把它误判成放旧、重复提取。
const ATTEMPT_STALE_MS: i64 = 5 * 60_000;

/// 这次存档是给谁留的——决定退出时那句话怎么说，以及日后被挤出 / 放弃时要不要
/// 再跑一遍关键词兜底（.kw 标记只在 keyword_done 时打）。
pub const ArchiveNote = enum {
    /// 有模型：LLM 提取下次启动后台补。
    for_model,
    /// 没有模型，这次退出的关键词兜底已经把事实**全部**收下了。
    keyword_done,
    /// 没有模型，关键词兜底有写失败——日后还得再跑，不能打 .kw。
    keyword_failed,
};

pub const ArchiveResult = enum {
    /// 转录不够存档门槛（只敲命令、没有对话的会话）。
    skipped,
    archived,
    /// 够格但落盘失败（目录建不出 / 磁盘满 / 路径过长）。
    failed,
};

/// 退出路径：转录落盘排队（毫秒级）。`keyword_done` = 这次退出已经跑过
/// 关键词兜底（没有模型时）——存档上留个 .kw 标记。
/// 修复批 C7：转录够格但落盘失败不再静默——这条会话的 LLM 记忆会丢，
/// 用户得知道。
/// `signals`：附在存档末尾的会话信号段（sessionSignalsText；没有就传 ""）。
/// 放在最后——提取按窗口从最新一头往前取，末尾一定在第一个窗口里。
pub fn deferSessionExtraction(alloc: std.mem.Allocator, io: std.Io, history: []const llm.Message, w: ?*std.Io.Writer, note: ArchiveNote, signals: []const u8) ArchiveResult {
    const transcript = renderExtractionTranscript(alloc, history) catch return .failed;
    defer alloc.free(transcript);
    if (transcript.len < 200) return .skipped; // 空会话不值得排队
    // 存档的就是会被提取的那一段：最新的一头往前、最多 8 窗（续批 #19；
    // 原先只存末尾 24K，长会话的前半段在存档这一步就丢了）。
    const tr = extractableTranscript(transcript);

    var pd_buf: [std.fs.max_path_bytes]u8 = undefined;
    system_dirs.ensureDir(pendingDir(&pd_buf), io) catch {
        if (w) |ww| std.Io.Writer.print(ww, "  [会话转录存档失败（目录不可写）——本会话的 LLM 记忆提取不会发生]\n", .{}) catch {};
        return .failed;
    };
    var name_buf: [std.fs.max_path_bytes]u8 = undefined;
    // stem 先占后写（2026-12-20，claimArchiveStem）：查存在→算→写的 TOCTOU
    // 让同毫秒退出的两个窗口互相覆盖存档。占位失败与写失败同路（如实说）。
    const claimed = claimArchiveStem(io, pendingDir(&pd_buf), util_time.nowMillis()) orelse {
        if (w) |ww| std.Io.Writer.print(ww, "  [会话转录存档失败（目录不可写）——本会话的 LLM 记忆提取不会发生]\n", .{}) catch {};
        return .failed;
    };
    const path = std.mem.print(&name_buf, "{s}/{d}.txt", .{ pendingDir(&pd_buf), claimed }) catch return .failed;
    const body = alloc.print("{s}{s}", .{ tr, signals }) catch return .failed;
    defer alloc.free(body);
    // 原子落盘(2026-11-22 RCA 场景 6 收尾):退出瞬间崩溃在 truncate+写
    // 中间会留下半截转录,补提解析失败白占 fails 重试配额。（占位与正文
    // 之间的崩溃留下的是空 .txt，见 claimArchiveStem 注释。）
    @import("../util/fs_ops.zig").writeFileAtomic(io, path, body, alloc) catch {
        if (w) |ww| std.Io.Writer.print(ww, "  [会话转录存档失败（磁盘/路径问题）——本会话的 LLM 记忆提取不会发生]\n", .{}) catch {};
        return .failed;
    };
    if (note == .keyword_done) {
        var kw_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.mem.print(&kw_buf, "{s}.kw", .{path[0 .. path.len - ".txt".len]})) |kw| {
            std.Io.Dir.cwd().writeFile(io, .{ .sub_path = kw, .data = "1" }) catch {};
        } else |_| {}
    }
    if (w) |ww| {
        // 没有模型时说"转入下次启动后台执行"是空话——那要等用户配上模型。
        const msg: []const u8 = switch (note) {
            .for_model => "  [会话转录已存档——LLM 提取转入下次启动后台执行，退出不再等待]\n",
            .keyword_done => "  [会话转录已存档——以后配置了模型，可在下次启动时后台补提]\n",
            .keyword_failed => "  [会话转录已存档——以后配置了模型，可在下次启动时后台补提]\n",
        };
        std.Io.Writer.print(ww, "{s}", .{msg}) catch {};
        // 健康信号（2026-12-10）：存档在攒、提取却一直在失败时，上面那句
        // "转入下次启动后台执行"是空话——把积压里的失败情况一并说出来。
        if (note == .for_model) {
            const bl = pendingBacklog(alloc, io);
            if (bl.retrying > 0 or bl.gave_up > 0) {
                std.Io.Writer.print(ww, "  \x1b[2m[注意：待提取的存档里 {d} 份在网关失败后重试、{d} 份已放弃——记忆提取没有在正常工作，/memory 看积压详情]\x1b[0m\n", .{ bl.retrying, bl.gave_up }) catch {};
            }
        }
    }
    return .archived;
}

/// 新存档的 stem（毫秒时间戳）。存档的先后处处按 stem 比较（取档提取、挤出、
/// 入库都假设"stem 小 = 存得早"），所以它必须单调：时钟回拨之后 nowMillis
/// 可能比已有存档还小——刚存的这份会被当成最旧的，同一次退出就被挤掉
/// （关键词兜底顶替 LLM），入库也排到最后（第五轮复审 nit）。取
/// max(now, 最新存档 + 1)；两个进程同一毫秒退出撞名的，继续 +1 直到名字没被占。
fn nextArchiveStem(io: std.Io, dir_path: []const u8, now: i64) i64 {
    var stem = now;
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, PENDING_OPEN) catch return stem;
    defer dir.close(io);
    var names: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
    var lens: [PENDING_SCAN]usize = undefined;
    const n = listPendingArchives(dir, io, &names, &lens);
    if (n > 0) {
        const newest = names[0][0 .. lens[0] - ".txt".len];
        const top = std.fmt.parseInt(i64, newest, 10) catch 0;
        if (top >= stem) stem = top + 1;
    }
    var nb: [PENDING_NAME_MAX + 16]u8 = undefined;
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        const name = std.mem.print(&nb, "{d}.txt", .{stem}) catch break;
        if (!pendingFileExists(dir, io, name)) break;
        stem += 1;
    }
    return stem;
}

/// 占下 nextArchiveStem 算出的 stem（2026-12-20）：那边的「查存在→算→
/// 写」之间是 TOCTOU——两个窗口同一毫秒退出会算出同一个 stem，后写者把
/// 先写者的存档**静默覆盖**（一份会话的记忆提取整份丢失；pid-tmp 只防了
/// 写坏，防不了丢）。这里用 O_EXCL 零字节占位**原子占下** `<stem>.txt`
/// 本身，占了之后调用方再 writeFileAtomic 正文（rename 覆掉自己的占位）；
/// 撞上（另一窗口刚占走同一名字）就 stem+1 重试，有界。崩溃落在占位与
/// 正文之间会留下一个空 .txt——提取侧按「没有可用内容」有界处理，不再
/// 波及别人的存档。返回 null = 占不下来（目录打不开 / 名字写不出）。
fn claimArchiveStem(io: std.Io, dir_path: []const u8, now: i64) ?i64 {
    var stem = nextArchiveStem(io, dir_path, now);
    var dir = std.Io.Dir.cwd().openDir(io, dir_path, PENDING_OPEN) catch return null;
    defer dir.close(io);
    var nb: [PENDING_NAME_MAX + 16]u8 = undefined;
    var tries: usize = 0;
    while (tries < 1000) : (tries += 1) {
        const name = std.mem.print(&nb, "{d}.txt", .{stem}) catch return null;
        const f = dir.createFile(io, name, .{ .truncate = false, .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => {
                stem += 1;
                continue;
            },
            else => return null,
        };
        f.close(io);
        return stem;
    }
    return null;
}

/// 存档目录里的 .txt 存档名，按"最新在前"（文件名 = 落盘时的毫秒时间戳）
/// 写进 out / lens；返回份数（最多 PENDING_SCAN）。满了以后只收比已收录的
/// 最旧一份更新的——丢的是最旧的，不是"迭代顺序靠后的"（第三轮复审 N1）。
fn listPendingArchives(dir: std.Io.Dir, io: std.Io, out: *[PENDING_SCAN][PENDING_NAME_MAX]u8, lens: *[PENDING_SCAN]usize) usize {
    var n: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (!std.mem.endsWith(u8, e.name, ".txt")) continue;
        if (e.name.len > PENDING_NAME_MAX) continue;
        if (n == out.len) {
            if (std.mem.order(u8, e.name, out[n - 1][0..lens[n - 1]]) != .gt) continue;
            n -= 1;
        }
        var k = n;
        while (k > 0 and std.mem.order(u8, e.name, out[k - 1][0..lens[k - 1]]) == .gt) : (k -= 1) {
            out[k] = out[k - 1];
            lens[k] = lens[k - 1];
        }
        @memcpy(out[k][0..e.name.len], e.name);
        lens[k] = e.name.len;
        n += 1;
    }
    return n;
}

/// 新存档入队后，把超出 PENDING_KEEP 的最旧几份请出去——先过一遍关键词
/// 兜底再删（"放弃 ≠ 静默丢弃"对挤出同样成立；退避重试让存档留得更久，
/// 挤出不再是罕见路径，而它此前是静默的）。
/// 不动三种存档：模型回复已就绪的（照常留给 collect 入库）、已放弃的
/// （等主线程收尾）、有 worker 在飞的。带 .kw 的（当次退出没有模型、已经
/// 跑过关键词兜底）不重跑。
fn displacePendingArchives(mem: *memory_mod.MemorySystem, kg: ?*knowledge_graph.KnowledgeGraph, bus: ?*task_mod.EventBus, w: ?*std.Io.Writer, alloc: std.mem.Allocator, io: std.Io) void {
    var pdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = std.Io.Dir.cwd().openDir(io, pendingDir(&pdir_buf), PENDING_OPEN) catch return;
    defer dir.close(io);
    var names: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
    var lens: [PENDING_SCAN]usize = undefined;
    const n = listPendingArchives(dir, io, &names, &lens);
    if (n <= PENDING_KEEP) return;
    // 最旧的先处理：它们的事实先入库，新的说法照时间顺序后到。
    var k = n;
    while (k > PENDING_KEEP) {
        k -= 1;
        const stem = names[k][0 .. lens[k] - ".txt".len];
        if (!pendingDisplacable(dir, io, alloc, stem)) continue;
        var b: [PENDING_NAME_MAX + 16]u8 = undefined;
        // 最旧的一份上次挤出时库写不进、还在写失败的退避期里（第五轮复审 🟡-1：
        // 此前只数轮次不看时间，连续 6 次退出——可以不到一分钟——就弃档，而
        // 退避表写的是 30 秒到 6 小时）：这一轮不挤。库写不进时后面的让位者
        // 也一样，按顺序各走各的退避（与 collect 同一口径）。
        if (pendingWriteHeld(dir, io, alloc, stem, &b, util_time.nowMillis())) return;
        var fallback: ?ApplyCounts = null;
        var kw_done = false;
        if (sidecarName(&b, stem, ".kw")) |kn| kw_done = pendingFileExists(dir, io, kn);
        if (!kw_done) {
            if (sidecarName(&b, stem, ".txt")) |tn| {
                if (dir.readFileAlloc(io, tn, alloc, .limited(PENDING_FILE_LIMIT))) |body| {
                    defer alloc.free(body);
                    fallback = keywordFallbackFromTranscript(mem, kg, bus, w, body, std.fmt.parseInt(i64, stem, 10) catch null);
                } else |_| {}
            }
        }
        var outcome_buf: [160]u8 = undefined;
        var msg: [360]u8 = undefined;
        if (fallback) |f| {
            if (f.write_failed > 0) {
                // 兜底写不进库（第四轮复审 I-1）：这份存档**不挤**——事实还没进库，
                // 删了就永久丢。记一轮 .wfails（各轮之间按时间退避）；轮次走完
                // （库一直写不进）才真的放弃。后面的让位者同样写不进，这一轮到此
                // 为止。轮次与清理不依赖有没有输出流（第五轮复审 nit：`w` 为空
                // 时此前连轮次都不记）。
                const wf_name = sidecarName(&b, stem, ".wfails") orelse return;
                const st = readPendingRetry(dir, io, alloc, wf_name);
                if (st.count >= WRITE_RETRY_DELAYS_MS.len) {
                    deletePendingSidecars(dir, io, stem, &.{ ".txt" });
                    deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
                    const line = std.mem.print(&msg, "  \x1b[2m[较早会话的转录存档已被挤出上限——{s}；这几条最终没能写入记忆库，已放弃]\x1b[0m\n", .{fallbackOutcome(f, &outcome_buf)}) catch return;
                    if (w) |ww| std.Io.Writer.writeAll(ww, line) catch {};
                    return;
                }
                if (!writePendingRetry(dir, io, wf_name, st.count + 1, &WRITE_RETRY_DELAYS_MS)) notePendingLocalWrite(false);
                const line = std.mem.print(&msg, "  \x1b[2m[较早会话的转录存档超出上限，但记忆库暂时写不进——{s}；存档保留，下次退出再试]\x1b[0m\n", .{fallbackOutcome(f, &outcome_buf)}) catch return;
                if (w) |ww| std.Io.Writer.writeAll(ww, line) catch {};
                return;
            }
        }
        deletePendingSidecars(dir, io, stem, &.{ ".txt" });
        deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
        const ww = w orelse continue;
        const outcome: []const u8 = if (kw_done)
            "它的记忆已在当次退出时用关键词提取过"
        else if (fallback) |f|
            fallbackOutcome(f, &outcome_buf)
        else
            "转录读不出或兜底没能完成，没法兜底";
        const line = std.mem.print(&msg, "  \x1b[2m[较早会话的转录存档已被挤出上限——{s}]\x1b[0m\n", .{outcome}) catch continue;
        std.Io.Writer.writeAll(ww, line) catch {};
    }
}

/// 这份存档能不能被挤出去（没有在等入库 / 收尾 / 在飞的）。
fn pendingDisplacable(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8) bool {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    for ([_][]const u8{ ".reply", ".gaveup" }) |ext| {
        if (sidecarName(&b, stem, ext)) |n| if (pendingFileExists(dir, io, n)) return false;
    }
    return pendingAttemptStart(dir, io, alloc, stem, &b) == null;
}

// ─── 延迟提取的失败处理（复审 I-9 / K-2 / K-3 / N-c；第三轮复审）────────

/// `<stem>` + 后缀 → 存档目录里的文件名。stem 必须是不带目录的文件名主干
/// （见 spawnPendingExtraction）；放不进缓冲时记一条日志再返回 null——这条
/// 路径静默失败过一次（暂缓文件写不出，表现为"每个进程重试 3 次后暂停"）。
fn sidecarName(buf: []u8, stem: []const u8, ext: []const u8) ?[]const u8 {
    return std.mem.print(buf, "{s}{s}", .{ stem, ext }) catch {
        logger.warning("pending extraction: archive stem too long to record its state ({d} bytes): {s}", .{ stem.len, stem });
        return null;
    };
}

/// 原子写：先写 tmp 再 rename。主线程与 worker 之间、两个 ziv 之间要么
/// 读到旧的全部、要么读到新的全部（第三轮复审 N4）。tmp 名带 pid
/// （2026-12-20）：两个进程同时写同一 sidecar 时不再互相 rename 走对方
/// 写到一半的文件（fs_ops.writeFileAtomic 同修）。返回是否写成。
fn writePendingFile(dir: std.Io.Dir, io: std.Io, name: []const u8, data: []const u8) bool {
    var tb: [PENDING_NAME_MAX + 48]u8 = undefined;
    const tmp = std.mem.print(&tb, ".{s}.ziv-{d}.tmp", .{ name, @import("../util/wincompat.zig").pid() }) catch return false;
    dir.writeFile(io, .{ .sub_path = tmp, .data = data }) catch return false;
    dir.rename(tmp, dir, name, io) catch {
        dir.deleteFile(io, tmp) catch {};
        return false;
    };
    return true;
}

/// 删掉一份存档的若干附带文件（没有就算了），连它们可能残留的 .tmp。
/// 每次调用 sidecarName 的结果只在当下有效——它写的是调用方的缓冲，两次
/// 调用的结果不能同时拿着用（写失败第三轮曾因此把 .wfails 的名字冲成
/// .txt，标记文件删不掉）。
fn deletePendingSidecars(dir: std.Io.Dir, io: std.Io, stem: []const u8, exts: []const []const u8) void {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    var tb: [PENDING_NAME_MAX + 48]u8 = undefined;
    for (exts) |ext| {
        const n = sidecarName(&b, stem, ext) orelse continue;
        dir.deleteFile(io, n) catch {};
        // 临时文件名另用一个缓冲：n 是 b 的切片，往 b 里写会让它变味。四种
        // 命名都清：两处原子写的 2026-12-20 前后形态（带不带 pid）——崩溃
        // 留下的残片一并带走。
        const tmp = std.mem.print(&tb, ".{s}.tmp", .{n}) catch continue;
        dir.deleteFile(io, tmp) catch {};
        const tmp2 = std.mem.print(&tb, ".{s}.ziv-{d}.tmp", .{ n, @import("../util/wincompat.zig").pid() }) catch continue;
        dir.deleteFile(io, tmp2) catch {};
        const tmp3 = std.mem.print(&tb, "{s}.tmp", .{n}) catch continue;
        dir.deleteFile(io, tmp3) catch {};
        const tmp4 = std.mem.print(&tb, "{s}.ziv-{d}.tmp", .{ n, @import("../util/wincompat.zig").pid() }) catch continue;
        dir.deleteFile(io, tmp4) catch {};
    }
}

fn pendingFileExists(dir: std.Io.Dir, io: std.Io, name: []const u8) bool {
    _ = dir.statFile(io, name, .{}) catch return false;
    return true;
}

/// 读一个计数文件（内容是一个整数）。没有 / 读不出 / 不是数 → 0。
fn readPendingCounter(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, name: []const u8) u64 {
    const fc = dir.readFileAlloc(io, name, alloc, .limited(64)) catch return 0;
    defer alloc.free(fc);
    return std.fmt.parseInt(u64, std.mem.trim(u8, fc, " \n\r\t"), 10) catch 0;
}

/// 写一个计数文件。返回是否写成功——调用方要把失败记成本地写失败。
fn writePendingCounter(dir: std.Io.Dir, io: std.Io, name: []const u8, n: u64) bool {
    var buf: [24]u8 = undefined;
    const s = std.mem.print(&buf, "{d}", .{n}) catch return false;
    return writePendingFile(dir, io, name, s);
}

const RetryState = struct { count: u64, not_before: i64 };

/// `.retry` / `.wfails` 的内容："<次数> <下次可试的时间 ms>"。解析不动 → null。
fn parseRetryState(text: []const u8) ?RetryState {
    const t = std.mem.trim(u8, text, " \n\r\t");
    const sp = std.mem.indexOfScalar(u8, t, ' ') orelse return null;
    return .{
        .count = std.fmt.parseInt(u64, t[0..sp], 10) catch return null,
        .not_before = std.fmt.parseInt(i64, std.mem.trim(u8, t[sp + 1 ..], " \n\r\t"), 10) catch return null,
    };
}

/// 读 `.retry` / `.wfails`；没有 / 解析不动 → 全零。
fn readPendingRetry(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, name: []const u8) RetryState {
    const fc = dir.readFileAlloc(io, name, alloc, .limited(64)) catch return .{ .count = 0, .not_before = 0 };
    defer alloc.free(fc);
    return parseRetryState(fc) orelse .{ .count = 0, .not_before = 0 };
}

/// 写 `.retry` / `.wfails`：次数 +1，下次可试时间 = 现在 + 退避表里第 count 档。
fn writePendingRetry(dir: std.Io.Dir, io: std.Io, name: []const u8, count: u64, delays: []const i64) bool {
    if (count == 0 or count > delays.len) return false;
    var buf: [48]u8 = undefined;
    const s = std.mem.print(&buf, "{d} {d}", .{ count, util_time.nowMillis() + delays[count - 1] }) catch return false;
    return writePendingFile(dir, io, name, s);
}

// 存档目录写不进（目录被删 / 磁盘满 / 只读）：上面的计数与暂缓都要落盘才管
// 用，落不了盘就是每轮循环白付一次完整的模型调用。进程内记连续写失败的
// 次数，到上限就暂停这份存档的全部处理（重启 ziv 后重试），主线程提示一次。
const PENDING_LOCAL_FAIL_MAX: u32 = 3;
var pending_local_fails = std.atomic.Value(u32).init(0);
var pending_suspended = std.atomic.Value(bool).init(false);
var pending_suspension_noticed = false; // 仅主线程读写

fn notePendingLocalWrite(ok: bool) void {
    if (ok) {
        pending_local_fails.store(0, .release);
        return;
    }
    if (pending_local_fails.fetchAdd(1, .acq_rel) + 1 >= PENDING_LOCAL_FAIL_MAX) pending_suspended.store(true, .release);
}

/// worker 侧放弃：写 `<stem>.gaveup` 给主线程收尾（内容是放弃原因的标签
/// 名，决定提示怎么说），清掉计数 / 暂缓；**.txt 留下**——主线程见到标记后
/// 先对它跑关键词兜底再删。标记写不进去（磁盘满 / 目录没了）→ **什么都不
/// 删**：存档留着、记一次本地写失败（连续几次暂停并提示），目录恢复后下次
/// 重提走到这里就写得出来了（第四轮复审 I-2）。返回标记是否写成。
fn markPendingGaveUp(dir: std.Io.Dir, io: std.Io, stem: []const u8, reason: GiveUpReason) bool {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    const name = sidecarName(&b, stem, ".gaveup") orelse return false;
    if (!writePendingFile(dir, io, name, @tagName(reason))) {
        // 标记写不进去（磁盘满 / 目录没了）：**什么都不删**。此前直接删 .txt——
        // 没有兜底、没有提示，事实静默丢失，还留下一堆没有存档做锚的孤儿计数
        // （第四轮复审 I-2）。存档留着：本地写失败计数 +1，连续三次暂停并提示；
        // 目录恢复后下一次重提走到这里就写得出来了。
        return false;
    }
    // 放弃后的关键词兜底从第 1 轮重新数——旧计数还在退避期里的话，新的 .gaveup
    // 会被白白压住（第四轮复审 N13）。
    deletePendingSidecars(dir, io, stem, &.{ ".fails", ".retry", ".wfails" });
    return true;
}

/// 失败归类（复审 K-3）。worker 侧只有"模型回了、回复没法用"是确定性失败。
/// llmExtractReplyTexts 不做解析（解析在主线程），所以截断 / 没有 JSON 不在
/// 这里——它们在 collect 侧记 .fails，与本函数同一口径。
fn isUnusableReply(err: anyerror) bool {
    return switch (err) {
        error.ExtractEmptyReply, error.ExtractEmptyTranscript => true,
        else => false,
    };
}

/// 主线程解析失败的分类（第三轮复审 A-7）：只有这三种是"回复本身没法用"
/// 的确定性失败，才计振；内存不足之类的环境错误不计——下轮再说。
fn isParseFailure(err: anyerror) bool {
    return switch (err) {
        error.ExtractTruncated, error.ExtractNoJson, error.ExtractEmptyReply => true,
        else => false,
    };
}

/// worker 侧：模型回了、回复没法用——确定性失败，记一次 `<stem>.fails`，
/// 第 PENDING_MAX_TRIES 次放弃。返回计数 / 标记是否落了盘。
fn notePendingUnusableReply(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8) bool {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    const name = sidecarName(&b, stem, ".fails") orelse return false;
    const fails = readPendingCounter(dir, io, alloc, name);
    if (fails + 1 >= PENDING_MAX_TRIES) {
        logger.warning("pending extraction: unusable reply {d} times — giving up", .{fails + 1});
        return markPendingGaveUp(dir, io, stem, .unusable_reply);
    }
    if (!writePendingCounter(dir, io, name, fails + 1)) return false;
    logger.info("pending extraction: unusable reply (attempt {d}/{d}, kept .txt for retry)", .{ fails + 1, PENDING_MAX_TRIES });
    return true;
}

/// worker 侧：网关 / 传输类失败（连不上、429、5xx、超时……），回复落不了盘，
/// 或上一次尝试中途被打断。**不计振**——环境问题时间可能治得好，按退避表
/// 排下一次可试的时间（`<stem>.retry`）；退避表走完又失败 → 放弃。返回是否
/// 落了盘。
fn notePendingDeferred(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8, reason: []const u8, detail: []const u8) bool {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    const name = sidecarName(&b, stem, ".retry") orelse return false;
    const st = readPendingRetry(dir, io, alloc, name);
    const next = st.count + 1;
    if (next > RETRY_DELAYS_MS.len) {
        if (detail.len > 0) {
            logger.warning("pending extraction: gateway/transport failed {d} times across the backoff schedule (err={s}, detail={s}) — giving up", .{ next, reason, detail });
        } else {
            logger.warning("pending extraction: gateway/transport failed {d} times across the backoff schedule (err={s}) — giving up", .{ next, reason });
        }
        return markPendingGaveUp(dir, io, stem, .transport);
    }
    if (!writePendingRetry(dir, io, name, next, &RETRY_DELAYS_MS)) {
        logger.warning("pending extraction: could not record the backoff ({s}) — archive will be retried next loop", .{name});
        return false;
    }
    if (detail.len > 0) {
        logger.info("pending extraction: gateway/transport failure (attempt {d}/{d}, err={s}, detail={s}) — retry in {d}s", .{ next, RETRY_DELAYS_MS.len, reason, detail, @divTrunc(RETRY_DELAYS_MS[next - 1], 1000) });
    } else {
        logger.info("pending extraction: gateway/transport failure (attempt {d}/{d}, err={s}) — retry in {d}s", .{ next, RETRY_DELAYS_MS.len, reason, @divTrunc(RETRY_DELAYS_MS[next - 1], 1000) });
    }
    return true;
}

/// 退避 / 写失败排的"下次可试时间"最多认这么多（最大的退避档是 8 小时）。
/// 再远的只能是时钟被拨过——不设上界的话，那份存档永远"还在退避期里"。
const MAX_BACKOFF_AHEAD_MS: i64 = 24 * 60 * 60_000;

/// 排在未来的"下次可试时间"现在还压不压得住：只认 24 小时以内的。
fn pendingHeldUntil(not_before: i64, now: i64) bool {
    return not_before > now and not_before - now <= MAX_BACKOFF_AHEAD_MS;
}

/// `.attempt` 的开始时间算不算"有 worker 在飞"：只认 [0, ATTEMPT_STALE_MS)。
/// 开始时间在未来（时钟被拨回去过）不算——否则那份存档既不可提也不可挤，
/// 没有任何提示（第四轮复审 N2）。
fn attemptIsFresh(start: i64, now: i64) bool {
    const age = now -% start;
    return age >= 0 and age < ATTEMPT_STALE_MS;
}

/// `.attempt` 里记的开始时间；没有 / 读不出 → null。
fn pendingAttemptStart(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8, buf: []u8) ?i64 {
    const name = sidecarName(buf, stem, ".attempt") orelse return null;
    const fc = dir.readFileAlloc(io, name, alloc, .limited(32)) catch return null;
    defer alloc.free(fc);
    return std.fmt.parseInt(i64, std.mem.trim(u8, fc, " \n\r\t"), 10) catch null;
}

/// 这份存档现在该不该起 worker。不该的情况：.reply 还没入库（等主线程
/// collect，不重提）；已经放弃（.gaveup，等主线程收尾）；在传输退避期内；
/// 有 worker 在飞（.attempt 还新鲜）。
fn pendingEligible(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8, now: i64) bool {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    if (sidecarName(&b, stem, ".reply")) |n| if (pendingFileExists(dir, io, n)) return false;
    if (sidecarName(&b, stem, ".gaveup")) |n| if (pendingFileExists(dir, io, n)) return false;
    if (pendingAttemptStart(dir, io, alloc, stem, &b)) |start| {
        if (attemptIsFresh(start, now)) return false;
    }
    const name = sidecarName(&b, stem, ".retry") orelse return true;
    const fc = dir.readFileAlloc(io, name, alloc, .limited(64)) catch return true;
    defer alloc.free(fc);
    // 暂缓文件读得出但解析不动（空 / 半截）：当作不在暂缓期——多试一次的
    // 代价是一次模型调用，卡死不试的代价是这份存档永远不提。
    const st = parseRetryState(fc) orelse return true;
    return !pendingHeldUntil(st.not_before, now);
}

const PendingWorkerCtx = struct {
    cfg: BackgroundLlmConfig,
    alloc: std.mem.Allocator,
    /// `<存档目录>/<stem>`（alloc 所有）；下面两个都是它的切片。
    base: []const u8,
    /// 存档目录（绝对路径）。
    dir_path: []const u8,
    /// 存档的文件名主干——不带目录、不含 .txt。附带文件名 = stem + 后缀。
    stem: []const u8,
};

/// 取**最旧的一份可以重提的**存档文件名，写进 `out`；没有 → null。
/// 按旧 → 新提（第五轮复审 I-2）：入库是"后处理者胜"，回复必须按会话先后
/// 产生——此前取最新的一份，积压 ≥2 份时新存档先提先入、旧存档后入，库里
/// 留的是旧说法。最旧的那份在等入库 / 已放弃 / 暂缓期里 / 有 worker 在飞时，
/// 往新的方向找下一份（其余存档不该跟着饿死）。
fn pickPendingArchive(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, out: *[PENDING_NAME_MAX]u8) ?[]const u8 {
    var names: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
    var lens: [PENDING_SCAN]usize = undefined;
    const n = listPendingArchives(dir, io, &names, &lens); // 最新在前
    const now = util_time.nowMillis();
    var k = n;
    while (k > 0) {
        k -= 1;
        const ln = lens[k];
        const stem = names[k][0 .. ln - ".txt".len];
        if (!pendingEligible(dir, io, alloc, stem, now)) continue;
        @memcpy(out[0..ln], names[k][0..ln]);
        return out[0..ln];
    }
    return null;
}

/// 启动路径与提示符循环：有可重提的存档则分离线程补提（own io/provider，
/// B-pattern）。
/// 成功 → 模型原始回复写 `<stem>.reply`、留给主线程入库；失败分两类：
/// 确定性失败计振（三次放弃），网关 / 传输失败按时间退避——都留 .txt。
/// 存档目录里的积压是有界的（PENDING_KEEP），放弃时主线程给一次可见提示。
/// B2（2026-11-22 RCA）：busy 原子闸——worker 在飞时新调用直接返回；
/// repl 提示符循环每轮补位 spawn（老设计启动只提 1 份,吞吐追不上连续
/// 退出,积压被 prune 挤掉 = LLM 记忆丢）。仅主线程调用。
var pending_worker_busy = std.atomic.Value(bool).init(false);
/// worker 真正发出模型调用的次数（进程级）。日志 / 测试用：判断某条路径有没有
/// 付过模型调用——落盘结果分不出来的时候（"放旧的尝试标记 → 记一次退避、
/// 不提取"与"删标记 → 照常提取 → 网关拒连 → 记一次退避"落盘完全相同）。
pub var pending_llm_calls = std.atomic.Value(u64).init(0);

pub fn spawnPendingExtraction(cfg: BackgroundLlmConfig, alloc: std.mem.Allocator, io: std.Io) void {
    // 修复批 C4 的三处（存量）：
    //   · 早退路径统一释放 cfg——此前 busy / 目录打不开 / 没有 .txt 的返回
    //     都直接走人，每轮提示符循环泄漏一份配置字符串副本（含 api key）；
    //   · busy 闸门在 spawn **之前**置位——worker 抢先收尾会把后置的 true
    //     永久留在闸上，此后再无补提（无 key 的快速失败路径是唯一现实触发）；
    //   · 失败路径各自释放干净。
    const deinit_cfg = struct {
        fn f(c: BackgroundLlmConfig, a: std.mem.Allocator) void {
            var c2 = c;
            c2.deinit(a);
        }
    }.f;
    if (pending_worker_busy.load(.acquire) or pending_suspended.load(.acquire)) {
        deinit_cfg(cfg, alloc);
        return;
    }
    var pdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = std.Io.Dir.cwd().openDir(io, pendingDir(&pdir_buf), PENDING_OPEN) catch {
        deinit_cfg(cfg, alloc);
        return;
    };
    var name_buf: [PENDING_NAME_MAX]u8 = undefined;
    const picked = pickPendingArchive(dir, io, alloc, &name_buf);
    dir.close(io);
    const nw = picked orelse {
        deinit_cfg(cfg, alloc);
        return;
    };
    // 一份堆字符串 `<存档目录>/<stem>`，目录与 stem 都是它的切片。stem 必须是
    // **不带目录的文件名主干**：worker 侧的附带文件名（.fails / .retry /
    // .gaveup）写进固定大小的小缓冲，带上目录就放不下（复审 K-3 落地时踩过：
    // 暂缓文件静默写不出，单测传的是裸 stem 没发现，端到端才现形）。
    const base = alloc.print("{s}/{s}", .{ pendingDir(&pdir_buf), nw[0 .. nw.len - ".txt".len] }) catch {
        deinit_cfg(cfg, alloc);
        return;
    };
    const dir_len = pendingDir(&pdir_buf).len;
    const ctx = alloc.create(PendingWorkerCtx) catch {
        alloc.free(base);
        deinit_cfg(cfg, alloc);
        return;
    };
    ctx.* = .{ .cfg = cfg, .alloc = alloc, .base = base, .dir_path = base[0..dir_len], .stem = base[dir_len + 1 ..] };
    pending_worker_busy.store(true, .release); // spawn 前置位（见上）
    const th = std.Thread.spawn(.{}, pendingWorker, .{ctx}) catch {
        alloc.free(base);
        deinit_cfg(cfg, alloc);
        alloc.destroy(ctx);
        pending_worker_busy.store(false, .release);
        return;
    };
    th.detach();
}

/// pendingWorker 的 `.attempt` 续租线程（2026-12-20）：提取期间每 60s
/// 重写一次开始时间，让 attemptIsFresh 对长时间提取也成立。写失败（目录
/// 没了）就安静退出——标记续不上与提取失败是同一归宿。**自带 Io**：不与
/// 提取线程共享它的 io2 做并发文件写。
const AttemptRenewal = struct {
    dir: std.Io.Dir,
    name: []const u8,
    stop: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn run(self: *@This()) void {
        var io_state = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        defer io_state.deinit();
        var buf: [24]u8 = undefined;
        var elapsed: u64 = 0;
        while (!self.stop.load(.acquire)) {
            // 100ms 粒度睡：收尾的 join 不必等满一个续租周期（整睡 60s 会
            // 把 worker 的收尾闸门挂住——测试与退出路径都有界等待）。
            util_time.sleepMs(100);
            if (self.stop.load(.acquire)) return;
            elapsed += 100;
            if (elapsed < 60_000) continue;
            elapsed = 0;
            const content = std.mem.print(&buf, "{d}", .{util_time.nowMillis()}) catch return;
            if (!writePendingFile(self.dir, io_state.io(), self.name, content)) return;
        }
    }
};

fn pendingWorker(ctx: *PendingWorkerCtx) void {
    const alloc = ctx.alloc;
    defer {
        alloc.free(@constCast(ctx.base));
        alloc.destroy(ctx);
        pending_worker_busy.store(false, .release); // B2:闸门放行下一份
    }
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    var storage: BgProviderStorage = undefined;
    const c = ctx.cfg;
    const prov = makeBackgroundProviderInto(alloc, io_state.io(), c.backend, c.model, c.api_key, c.base_url, c.ollama_host, &storage) orelse {
        ctx.cfg.deinit(alloc);
        return; // 留 .txt 下次重试
    };
    defer prov.deinit();
    defer ctx.cfg.deinit(alloc);
    const io2 = io_state.io();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const body = std.Io.Dir.cwd().readFileAlloc(io2, std.mem.print(&path_buf, "{s}.txt", .{ctx.base}) catch return, alloc, .limited(PENDING_FILE_LIMIT)) catch {
        // 读不出存档本身（被挤出 / 磁盘问题）：不必计数，留待主线程
        // 下轮发现没有 .txt 自然结束。
        return;
    };
    defer alloc.free(body);
    // 存档目录的句柄只在本线程用：计数 / 暂缓 / 放弃标记都写在它里面。
    // 目录没了 = 存档也不在了：记一次本地写失败，连续几次就暂停（重启后重试）。
    var dir = std.Io.Dir.cwd().openDir(io2, ctx.dir_path, PENDING_OPEN) catch {
        notePendingLocalWrite(false);
        return;
    };
    defer dir.close(io2);

    // 上一次尝试的标记还在（第三轮复审 I5）：放旧了 = 上一个进程提取到一半
    // 退出，这一次没完成——按传输失败计一次、走退避，不白付一整份提取；
    // 还新鲜 = 另一个进程的 worker 在飞（选档时已经挡了，这里是保险）。
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    if (pendingAttemptStart(dir, io2, alloc, ctx.stem, &b)) |start| {
        if (attemptIsFresh(start, util_time.nowMillis())) {
            // 还新鲜：另一个进程的 worker 正拿着这份存档在跑（同进程有 busy 闸）。
            // 标记不是我们的，**不动它**——删了，下一轮循环顶这份存档会被重复
            // 提取（第四轮复审 N1）。
            return;
        }
        deletePendingSidecars(dir, io2, ctx.stem, &.{".attempt"});
        const recorded = notePendingDeferred(dir, io2, alloc, ctx.stem, "stale_attempt", "");
        notePendingLocalWrite(recorded);
        return;
    }
    const attempt_name = sidecarName(&b, ctx.stem, ".attempt") orelse "";
    var start_buf: [24]u8 = undefined;
    const attempt_written = attempt_name.len > 0 and writePendingFile(dir, io2, attempt_name, std.mem.print(&start_buf, "{d}", .{util_time.nowMillis()}) catch "");
    defer if (attempt_written) deletePendingSidecars(dir, io2, ctx.stem, &.{".attempt"});
    // 续租（2026-12-20）：一次提取可以超过 ATTEMPT_STALE_MS（8 窗 × 慢网关
    // / 思考模型，每窗 40s+ 就超 5 分钟），另一窗口的 pendingWorker 会把过期
    // 标记当「上个进程中途退出」删掉并重复提取、两边互踩 .reply。提取期间
    // 每 60s 重写一次开始时间。defer 顺序（LIFO）：先停续租、再删标记。
    var renew_state: AttemptRenewal = .{ .dir = dir, .name = attempt_name };
    const renew_t: ?std.Thread = if (attempt_written) (std.Thread.spawn(.{}, AttemptRenewal.run, .{&renew_state}) catch null) else null;
    defer if (renew_t) |t| {
        renew_state.stop.store(true, .release);
        t.join();
    };

    // 逐窗提取（续批 #19）：后台线程，不等界面，所以不设死线。
    _ = pending_llm_calls.fetchAdd(1, .monotonic);
    const reply_text = llmExtractReplyTexts(alloc, prov, body, 2048, null, c.effort) catch |err| {
        // 失败分两类（复审 K-3）：模型回了但没法用（空回复）是确定性的——
        // 记一次 .fails，三次放弃；其余是网关 / 传输问题——不计振，按时间
        // 退避。此前不分类别一律计振：启动时网关不通，三轮循环就把存档删了。
        const recorded = if (isUnusableReply(err))
            notePendingUnusableReply(dir, io2, alloc, ctx.stem)
        else
            notePendingDeferred(dir, io2, alloc, ctx.stem, @errorName(err), llm.provider.lastErrorDetail());
        notePendingLocalWrite(recorded);
        return;
    };
    defer alloc.free(reply_text);
    // 修复批 C4：.reply 也原子写——主线程在写入窗口内读到空/半截文件会
    // 误记一次 fails（.txt 从一开始就是原子的，这里对齐）。
    // 回复落不了盘（目录被删 / 磁盘满）：与传输失败同样暂缓——否则每轮
    // 循环都重付一次完整的模型调用。这本身就是一次本地写失败（第三轮复审
    // N3：暂缓文件写得出来也照样计，"每进程最多白付 3 次"才成立）。
    @import("../util/fs_ops.zig").writeFileAtomic(io2, std.mem.print(&path_buf, "{s}.reply", .{ctx.base}) catch return, reply_text, alloc) catch |werr| {
        _ = notePendingDeferred(dir, io2, alloc, ctx.stem, @errorName(werr), "");
        notePendingLocalWrite(false);
        return;
    };
    notePendingLocalWrite(true);
    // B3（2026-11-22）：.txt 不在此删——留作解析失败时的重提原料；主
    // 线程 collect 落库成功才删（.reply 覆盖写,重复提取幂等无害）。
    logger.info("pending extraction: reply archived ({d}B), main thread will ingest", .{reply_text.len});
}

/// 放弃一份存档的原因（决定提示怎么说）。
const GiveUpReason = enum {
    /// worker 侧：回复没法用，三振。
    unusable_reply,
    /// worker 侧：网关 / 传输失败，退避表走完。
    transport,
    /// 主线程侧：解析失败，三振。
    unparseable,
};

/// 关键词兜底入库结果的说法（放弃 / 挤出的提示共用）。写失败如实说——
/// 库写不进时说"没有找到可入库的事实"是把丢了的事实说成没有（第三轮
/// 复审 I1）。
fn fallbackOutcome(f: ApplyCounts, buf: []u8) []const u8 {
    if (f.stored > 0) {
        if (f.write_failed > 0) return std.mem.print(buf, "已改用关键词兜底入库 {d} 条，另 {d} 条没写进记忆库（库只读或被占用）", .{ f.stored, f.write_failed }) catch "已改用关键词兜底";
        return std.mem.print(buf, "已改用关键词兜底入库 {d} 条", .{f.stored}) catch "已改用关键词兜底";
    }
    if (f.merged > 0) {
        if (f.write_failed > 0) return std.mem.print(buf, "关键词兜底没有发现新事实（{d} 条已在库里），另 {d} 条没写进记忆库", .{ f.merged, f.write_failed }) catch "关键词兜底没有发现新事实";
        return std.mem.print(buf, "关键词兜底没有发现新事实（{d} 条已在库里）", .{f.merged}) catch "关键词兜底没有发现新事实";
    }
    if (f.write_failed > 0) return std.mem.print(buf, "关键词兜底找到 {d} 条，但都没写进记忆库（库只读或被占用）", .{f.write_failed}) catch "关键词兜底的结果没写进记忆库";
    return "关键词兜底没有找到可入库的事实";
}

/// 放弃一份存档（主线程）：没跑过关键词兜底的先跑一遍，然后清掉这份存档
/// 的全部文件，给一次可见提示。兜底有写失败时**不删**——存档留到库恢复
/// 再试，按 .wfails 的轮次 / 退避走（第三轮复审 I1）；退避表走完才放弃。
/// 清理不依赖有没有输出流。
fn giveUpPending(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    bus: ?*task_mod.EventBus,
    w: ?*std.Io.Writer,
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    stem: []const u8,
    reason: GiveUpReason,
) void {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    var fallback: ?ApplyCounts = null;
    var kw_done = false;
    if (sidecarName(&b, stem, ".kw")) |kn| kw_done = pendingFileExists(dir, io, kn);
    if (!kw_done) {
        if (sidecarName(&b, stem, ".txt")) |tn| {
            if (dir.readFileAlloc(io, tn, alloc, .limited(PENDING_FILE_LIMIT))) |body| {
                defer alloc.free(body);
                fallback = keywordFallbackFromTranscript(mem, kg, bus, w, body, std.fmt.parseInt(i64, stem, 10) catch null);
            } else |_| {}
        }
    }
    var why_buf: [128]u8 = undefined;
    const why: []const u8 = switch (reason) {
        // .fails 由 worker 侧的空回复与主线程侧的解析失败共用，放弃原因只记得
        // 最后一振是从哪个入口记的——所以措辞对两种都成立（第五轮复审 nit）。
        .unusable_reply => "连续 3 次拿到没法用的回复（空回复）",
        .transport => std.mem.print(&why_buf, "网关 / 传输连续 {d} 次失败或中途被打断（已按 1 分钟到 8 小时退避重试）", .{RETRY_DELAYS_MS.len + 1}) catch "网关 / 传输反复失败",
        .unparseable => "连续 3 次拿到没法用的回复（解析失败 / 空回复）",
    };
    var outcome_buf: [160]u8 = undefined;
    var msg: [360]u8 = undefined;
    if (fallback) |f| {
        if (f.write_failed > 0) {
            // 库写不进：存档保留，按写失败的轮次退避重试；走完才真的放弃。
            const wf_name = sidecarName(&b, stem, ".wfails") orelse return;
            const st = readPendingRetry(dir, io, alloc, wf_name);
            if (st.count >= WRITE_RETRY_DELAYS_MS.len) {
                deletePendingSidecars(dir, io, stem, &.{".txt"});
                deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
                const line = std.mem.print(&msg, "  \x1b[2m[上次会话的记忆提取{s}——{s}；这几条最终没能写入记忆库，已放弃]\x1b[0m\n", .{ why, fallbackOutcome(f, &outcome_buf) }) catch return;
                if (w) |ww| std.Io.Writer.writeAll(ww, line) catch {};
                return;
            }
            if (!writePendingRetry(dir, io, wf_name, st.count + 1, &WRITE_RETRY_DELAYS_MS)) notePendingLocalWrite(false);
            const line = std.mem.print(&msg, "  \x1b[2m[上次会话的记忆提取{s}——{s}；存档保留，记忆库恢复后重试]\x1b[0m\n", .{ why, fallbackOutcome(f, &outcome_buf) }) catch return;
            if (w) |ww| std.Io.Writer.writeAll(ww, line) catch {};
            return;
        }
    }
    deletePendingSidecars(dir, io, stem, &.{".txt"});
    deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
    const outcome: []const u8 = if (kw_done)
        "它的记忆已在当次退出时用关键词提取过"
    else if (fallback) |f|
        fallbackOutcome(f, &outcome_buf)
    else
        "转录读不出或兜底没能完成，存档已放弃";
    const line = std.mem.print(&msg, "  \x1b[2m[上次会话的记忆提取{s}——{s}]\x1b[0m\n", .{ why, outcome }) catch return;
    if (w) |ww| std.Io.Writer.writeAll(ww, line) catch {};
}

// ─── 记忆健康信号（2026-12-10 第 3 批）─────────────────────────────────
// 此前完全没有：后台提取在网关 / 传输失败后只写 .retry，积压多少份、卡了
// 多久、重试了几次都不可见，退出时却照常提示"转入下次启动后台执行"——
// 2026-11-13 到 12-10 那 27 天零写入就是这样没人发现的。

/// 待提取积压的体检（/memory、启动提示、退出提示共用）。
pub const PendingBacklog = struct {
    /// 存档份数（.txt）。
    archives: usize = 0,
    /// 最旧一份的存档时间（stem，毫秒时间戳）；没有 → null。
    oldest_ms: ?i64 = null,
    /// 在网关 / 传输失败后退避的份数，与其中最大的已重试次数。
    retrying: usize = 0,
    max_retries: u64 = 0,
    /// 入库写失败后退避中的份数。
    write_held: usize = 0,
    /// worker 已放弃、等主线程收尾的份数。
    gave_up: usize = 0,
};

pub fn pendingBacklog(alloc: std.mem.Allocator, io: std.Io) PendingBacklog {
    var b = PendingBacklog{};
    var pdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = std.Io.Dir.cwd().openDir(io, pendingDir(&pdir_buf), PENDING_OPEN) catch return b;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind != .file) continue;
        if (std.mem.endsWith(u8, e.name, ".txt")) {
            b.archives += 1;
            if (std.fmt.parseInt(i64, e.name[0 .. e.name.len - ".txt".len], 10) catch null) |ms| {
                if (b.oldest_ms == null or ms < b.oldest_ms.?) b.oldest_ms = ms;
            }
        } else if (std.mem.endsWith(u8, e.name, ".retry")) {
            const st = readPendingRetry(dir, io, alloc, e.name);
            b.retrying += 1;
            b.max_retries = @max(b.max_retries, st.count);
        } else if (std.mem.endsWith(u8, e.name, ".wfails")) {
            b.write_held += 1;
        } else if (std.mem.endsWith(u8, e.name, ".gaveup")) {
            b.gave_up += 1;
        }
    }
    return b;
}

/// 积压情况的一行说明（英文，与 /memory 其余行一致）；没有积压 → null。
pub fn backlogLine(buf: []u8, b: PendingBacklog, now: i64) ?[]const u8 {
    if (b.archives == 0 and b.gave_up == 0) return null;
    var age_buf: [24]u8 = undefined;
    const oldest: []const u8 = if (b.oldest_ms) |ms| ageLabel(&age_buf, now - ms) else "?";
    var rbuf: [96]u8 = undefined;
    const retry: []const u8 = if (b.retrying > 0)
        std.mem.print(&rbuf, " · {d} stuck retrying after gateway failures (up to {d} retries)", .{ b.retrying, b.max_retries }) catch ""
    else
        "";
    var wbuf: [48]u8 = undefined;
    const held: []const u8 = if (b.write_held > 0)
        std.mem.print(&wbuf, " · {d} held after write failures", .{b.write_held}) catch ""
    else
        "";
    var gbuf: [48]u8 = undefined;
    const gave: []const u8 = if (b.gave_up > 0)
        std.mem.print(&gbuf, " · {d} given up", .{b.gave_up}) catch ""
    else
        "";
    return std.mem.print(buf, "extraction backlog: {d} archive(s) waiting for the LLM, oldest {s} ago{s}{s}{s}", .{ b.archives, oldest, retry, held, gave }) catch null;
}

/// 库里最近一次学到新事实的时间（模型提取的事实行按 created_at 取最大；
/// 关键词兜底的行 description 也是事实类型，一并算）。空库 → null。
pub fn lastLearnedAt(ms: *memory_mod.MemorySystem, alloc: std.mem.Allocator) ?i64 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = ms.retrieveTiersArena(arena.allocator(), 1000) catch return null;
    var latest: ?i64 = null;
    for (entries) |e| {
        if (std.meta.stringToEnum(extraction_mod.FactType, e.description) == null) continue;
        if (latest == null or e.created_at > latest.?) latest = e.created_at;
    }
    return latest;
}

/// 这份存档的入库 / 收尾是否还在写失败的退避期里。
fn pendingWriteHeld(dir: std.Io.Dir, io: std.Io, alloc: std.mem.Allocator, stem: []const u8, buf: []u8, now: i64) bool {
    const name = sidecarName(buf, stem, ".wfails") orelse return false;
    const st = readPendingRetry(dir, io, alloc, name);
    return pendingHeldUntil(st.not_before, now);
}

/// 提示符循环（主线程），一次收一份（落库事务小步走）：
///   ① worker 侧放弃的存档 → 收尾（关键词兜底 + 清理 + 提示）；
///   ② 最旧的一份 *.reply → 解析 → applyLlmExtraction 落库 → 清掉这份存档。
/// 两类按 stem（= 存档时间）取**最旧**的一份处理：superseded 是"后处理者
/// 胜"，旧会话的事实要先入库（复审 N-g；第三轮复审 N5：此前 .gaveup 一律
/// 先于 .reply，较新存档的兜底事实会先于较旧存档的模型事实入库）。
pub fn collectPendingExtraction(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    bus: ?*task_mod.EventBus,
    w: ?*std.Io.Writer,
    alloc: std.mem.Allocator,
    io: std.Io,
) void {
    var pdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = std.Io.Dir.cwd().openDir(io, pendingDir(&pdir_buf), PENDING_OPEN) catch return;
    defer dir.close(io);

    // 存档目录连续写不进（见 notePendingLocalWrite）：提示一次。计数落不了
    // 盘，下面的处理只会原地打转（每轮重做、不计数、不放弃）——索性停手，
    // 重启后重试（第三轮复审 I3）。
    if (pending_suspended.load(.acquire)) {
        if (!pending_suspension_noticed) {
            pending_suspension_noticed = true;
            if (w) |ww| std.Io.Writer.print(ww, "  \x1b[2m[会话记忆的后台提取已暂停：存档目录连续 {d} 次写入失败（磁盘满 / 目录不可写）——重启 ziv 后重试]\x1b[0m\n", .{PENDING_LOCAL_FAIL_MAX}) catch {};
        }
        return;
    }

    // 待处理的 stem：.gaveup（worker 已放弃）与 .reply（待入库）。先把名字
    // 记下来，迭代结束再读文件。
    const Action = struct { len: usize, reply: bool, gaveup: bool };
    var stems: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
    var acts: [PENDING_SCAN]Action = undefined;
    var n: usize = 0;
    {
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            if (e.kind != .file) continue;
            const is_gaveup = std.mem.endsWith(u8, e.name, ".gaveup");
            const ext_len: usize = if (is_gaveup) ".gaveup".len else if (std.mem.endsWith(u8, e.name, ".reply")) ".reply".len else {
                // 没有存档做锚的附带文件（两个进程竞态留下的 .retry / .fails…）：
                // 没人会再读，只占字节——顺手清掉（第五轮复审 nit）。有 .txt 做锚、
                // 或本轮已经见到它的 .reply / .gaveup 的不动（那两样自己会收尾）。
                for ([_][]const u8{ ".fails", ".retry", ".wfails", ".kw", ".attempt" }) |ext| {
                    if (!std.mem.endsWith(u8, e.name, ext)) continue;
                    const sl = e.name.len - ext.len;
                    if (sl == 0 or sl > PENDING_NAME_MAX) break;
                    const stem = e.name[0..sl];
                    var anchored = false;
                    for (stems[0..n], acts[0..n]) |*sb, a| {
                        if (a.len == sl and std.mem.eql(u8, sb[0..sl], stem)) anchored = true;
                    }
                    if (!anchored) {
                        var tb: [PENDING_NAME_MAX + 16]u8 = undefined;
                        if (sidecarName(&tb, stem, ".txt")) |tn| {
                            if (pendingFileExists(dir, io, tn)) anchored = true;
                        }
                    }
                    if (!anchored) dir.deleteFile(io, e.name) catch {};
                    break;
                }
                continue;
            };
            const stem_len = e.name.len - ext_len;
            if (stem_len == 0 or stem_len > PENDING_NAME_MAX or n >= stems.len) continue;
            // 同一个 stem 既有 .gaveup 又有 .reply（只在两个进程同时跑时出现）：
            // 两样都记着，处理时**模型回复优先**——它比关键词兜底质量高，入库
            // 成功后的全表清理会连 .gaveup 一起带走（第四轮复审 N4）。
            var found = false;
            for (stems[0..n], acts[0..n]) |*sb, *a| {
                if (a.len == stem_len and std.mem.eql(u8, sb[0..stem_len], e.name[0..stem_len])) {
                    found = true;
                    if (is_gaveup) a.gaveup = true else a.reply = true;
                }
            }
            if (found) continue;
            @memcpy(stems[n][0..stem_len], e.name[0..stem_len]);
            acts[n] = .{ .len = stem_len, .reply = !is_gaveup, .gaveup = is_gaveup };
            n += 1;
        }
    }
    // 最旧的一份；还在写失败退避期里的这一轮不碰，看下一份。
    var pick: ?usize = null;
    const now = util_time.nowMillis();
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    for (stems[0..n], acts[0..n], 0..) |*sb, a, i| {
        if (pick) |p| {
            if (std.mem.order(u8, sb[0..a.len], stems[p][0..acts[p].len]) != .lt) continue;
        }
        if (pendingWriteHeld(dir, io, alloc, sb[0..a.len], &b, now)) continue;
        pick = i;
    }
    const idx = pick orelse return;
    const stem = stems[idx][0..acts[idx].len];
    if (acts[idx].gaveup and !acts[idx].reply) {
        // 标记里记着 worker 放弃的原因（标签名）；读不出按"回复没法用"说。
        var reason: GiveUpReason = .unusable_reply;
        if (sidecarName(&b, stem, ".gaveup")) |gn| {
            if (dir.readFileAlloc(io, gn, alloc, .limited(32))) |code| {
                defer alloc.free(code);
                if (std.mem.eql(u8, std.mem.trim(u8, code, " \n\r\t"), @tagName(GiveUpReason.transport))) reason = .transport;
            } else |_| {}
        }
        giveUpPending(mem, kg, bus, w, alloc, io, dir, stem, reason);
        return;
    }
    ingestPendingReply(mem, kg, bus, w, alloc, io, dir, stem);
}

/// 主线程解析一份 .reply 并入库；解析失败计振（第 3 次放弃）、入库有写
/// 失败按轮次退避（走完放弃）。`stem` 是存档的主干，.reply 一定存在。
fn ingestPendingReply(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    bus: ?*task_mod.EventBus,
    w: ?*std.Io.Writer,
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    stem: []const u8,
) void {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    const reply_name = sidecarName(&b, stem, ".reply") orelse return;
    // 读不出（损坏 / 超过读取上限）：这份回复没法用，等同解析失败。
    // 例外（2026-12-15）：**文件不存在**——另一个 ziv 窗口刚把这份存档入库并删掉了
    // .reply。此前也当空回复计一振，败者三振后打「连续 3 次拿到没法用的回复、放弃
    // 存档」，其实事实早就入库了。别人收尾了就静默退出，不计振、不提示。
    const reply: []u8 = read_reply: {
        break :read_reply dir.readFileAlloc(io, reply_name, alloc, .limited(PENDING_FILE_LIMIT)) catch |e| {
            if (e == error.FileNotFound) return;
            break :read_reply @constCast("");
        };
    };
    defer if (reply.len > 0) alloc.free(reply);
    const parsed = parseExtractionReply(alloc, reply) catch |err| {
        // 内存不足一类的环境错误：不计振，下轮再说。
        if (!isParseFailure(err)) return;
        notePendingParseFailure(mem, kg, bus, w, alloc, io, dir, stem, reply_name);
        return;
    };
    // OWNERSHIP HANDOFF, like the :320 / :1099 callers: applyLlmExtraction
    // deinits `out` itself. A `defer out.deinit(alloc)` here double-frees
    // every string — the second free segfaults inside the allocator's
    // poison-memset at startup whenever a .reply is ingested (2026-11-13
    // crash report), and since the crash lands BEFORE deleteFile below,
    // the file stays and EVERY launch crashes on the same spot.
    const out = parsed;
    var out2 = out;
    // 事实的"发生时间" = 存档时间（stem 是毫秒时间戳）：比它晚入库的新说法
    // 不被它覆盖（第五轮复审 I-2）。stem 不是数字（测试夹具）→ 当作现在。
    out2.origin_ms = std.fmt.parseInt(i64, stem, 10) catch null;
    var sink: [512]u8 = undefined;
    var sink_writer = std.Io.Writer.fixed(&sink);
    const ww: *std.Io.Writer = w orelse &sink_writer;
    const counts = applyLlmExtraction(mem, kg, bus, ww, out2) catch return;
    if (counts.write_failed > 0) {
        // 有写失败（库只读 / 被占用 / 磁盘满）：.reply 留着重试入库——已写
        // 进去的那几条再来一遍是原地合并，无害。各轮之间按时间退避、有上限
        // （修复批 A2 + 复审 I-9：库永久不可写时此前每轮都重来一遍；第三轮
        // 复审 I3：计数写不进时同样没上限，I-1：部分失败此前不出声、照常
        // 打印"已完成并入库"）。
        const wf_name = sidecarName(&b, stem, ".wfails") orelse return;
        const st = readPendingRetry(dir, io, alloc, wf_name);
        // 已入库的有几条——零入库时不能说"其余已入库"（第五轮复审 🟡-2）。
        const kept = counts.stored + counts.merged;
        if (st.count >= WRITE_RETRY_DELAYS_MS.len) {
            deletePendingSidecars(dir, io, stem, &.{".txt"});
            deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
            if (w) |wx| {
                if (kept > 0)
                    std.Io.Writer.print(wx, "  \x1b[2m[上次会话的提取结果有 {d} 条始终没能写入记忆库——这几条已放弃，另 {d} 条已入库]\x1b[0m\n", .{ counts.write_failed, kept }) catch {}
                else
                    std.Io.Writer.print(wx, "  \x1b[2m[上次会话的提取结果有 {d} 条始终没能写入记忆库——这几条已放弃，本次没有事实入库]\x1b[0m\n", .{counts.write_failed}) catch {};
            }
            logger.warning("pending extraction: {d} rounds of failed writes — {d} fact(s) dropped", .{ st.count, counts.write_failed });
            return;
        }
        if (writePendingRetry(dir, io, wf_name, st.count + 1, &WRITE_RETRY_DELAYS_MS)) {
            if (w) |wx| {
                if (kept > 0)
                    std.Io.Writer.print(wx, "  \x1b[2m[上次会话的提取结果有 {d} 条没写进记忆库（库只读或被占用）——已入库的 {d} 条保留，其余稍后重试（第 {d}/{d} 轮）]\x1b[0m\n", .{ counts.write_failed, kept, st.count + 1, WRITE_RETRY_DELAYS_MS.len }) catch {}
                else
                    std.Io.Writer.print(wx, "  \x1b[2m[上次会话的提取结果有 {d} 条没写进记忆库（库只读或被占用）——稍后重试（第 {d}/{d} 轮）]\x1b[0m\n", .{ counts.write_failed, st.count + 1, WRITE_RETRY_DELAYS_MS.len }) catch {};
            }
        } else {
            notePendingLocalWrite(false);
            if (w) |wx| std.Io.Writer.print(wx, "  \x1b[2m[上次会话的提取结果有 {d} 条没写进记忆库，存档目录也记不了轮次——稍后重试（连续失败会暂停并提示）]\x1b[0m\n", .{counts.write_failed}) catch {};
        }
        return;
    }
    // 入库成功：这份存档的全部文件清掉。
    deletePendingSidecars(dir, io, stem, &.{".txt"});
    deletePendingSidecars(dir, io, stem, &PENDING_SIDECARS);
    if (w) |ww2| {
        // 修复批 A2：0 条入库不再打印"已完成并入库"——解析出的事实条数与
        // 入库结果如实分开说。有窗没有可用内容时一并说明（第三轮 A-1 / A-4）。
        var skip_buf: [96]u8 = undefined;
        var left_buf: [96]u8 = undefined;
        var msg: [320]u8 = undefined;
        const stored = counts.stored + counts.merged > 0;
        const line = std.mem.print(&msg, "  \x1b[2m[上次会话的记忆提取{s}{s}{s}]\x1b[0m\n", .{
            if (stored) "已完成并入库" else "完成——本次没有需要入库的新事实",
            skippedWindowsNote(counts.skipped_windows, &skip_buf),
            unattemptedWindowsNote(counts.unattempted_windows, &left_buf),
        }) catch return;
        std.Io.Writer.writeAll(ww2, line) catch {};
    }
}

/// 主线程侧解析失败（B3 2026-11-22 RCA：解析失败的回复要重提——模型可能
/// 换格式回）。<stem>.fails 计数，第 3 次才真放弃。没到第三振 → 当场删掉
/// .reply（复审 K-2：spawn 见 .reply 就不重提；留着它，下两轮解析的是同一
/// 份字节，模型总共只被问一次）。
fn notePendingParseFailure(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    bus: ?*task_mod.EventBus,
    w: ?*std.Io.Writer,
    alloc: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    stem: []const u8,
    reply_name: []const u8,
) void {
    var b: [PENDING_NAME_MAX + 16]u8 = undefined;
    // 没有转录（存档已被挤掉 / 删掉，只剩这份回复）：没有重提的原料，计振也
    // 没有意义——直接收尾，不留孤儿计数（第四轮复审 N7）。
    if (sidecarName(&b, stem, ".txt")) |tn| {
        if (!pendingFileExists(dir, io, tn)) {
            giveUpPending(mem, kg, bus, w, alloc, io, dir, stem, .unparseable);
            return;
        }
    }
    const fname = sidecarName(&b, stem, ".fails") orelse return;
    const fails = readPendingCounter(dir, io, alloc, fname);
    // 计数写不进（存档目录写不进）：不能删 .reply——那等于不计数的无限重提。
    // 留着 .reply 冻结到环境恢复，并记一次本地写失败（连续几次就暂停并提示）。
    if (fails + 1 < PENDING_MAX_TRIES and !writePendingCounter(dir, io, fname, fails + 1)) {
        notePendingLocalWrite(false);
        return;
    }
    if (fails + 1 >= PENDING_MAX_TRIES) {
        logger.info("pending extraction: unparseable ×{d} — giving up (keyword fallback next)", .{fails + 1});
        giveUpPending(mem, kg, bus, w, alloc, io, dir, stem, .unparseable);
        return;
    }
    dir.deleteFile(io, reply_name) catch {
        notePendingLocalWrite(false);
        return;
    };
    logger.info("pending extraction: unparseable reply (attempt {d}/{d}, kept .txt for re-extraction)", .{ fails + 1, PENDING_MAX_TRIES });
}

/// 测试夹具用：这几个量是进程级的，测试之间要复位。
fn resetPendingGlobalsForTest() void {
    pending_local_fails.store(0, .release);
    pending_suspended.store(false, .release);
    pending_suspension_noticed = false;
    pending_worker_busy.store(false, .release);
}

const ExitExtractSlot = struct {
    state: std.atomic.Value(u8) = std.atomic.Value(u8).init(0), // 0=running 1=done 2=failed
    cfg: ?BackgroundLlmConfig = null,
    out: ?LlmExtraction = null,
    alloc: std.mem.Allocator,
    aux_cap: u32 = 0,
    /// 同步档的死线（毫秒时间戳）：分窗提取据此决定还开不开下一窗（续批 #19）。
    deadline_at: i64 = 0,
    /// 提取转录（alloc 所有）：在**主线程**上渲染好再交给线程，worker 不引用
    /// live history。/clear、/resume 在超时分支之后会逐条释放 history 的消息
    /// （第三轮复审 I-1：此前被弃的线程还在读它们）。
    transcript: []u8,
};

/// LLM 提取跑在分离线程：自建 io + 自建 provider（被放弃的线程绝不碰
/// 活对象），结果字符串由 slot.alloc
/// 单独持有，与 provider/io 生命周期无关，主线程可安全接手。
fn exitExtractWorker(slot: *ExitExtractSlot) void {
    // 先把活干完、把自己的 provider / io 收尾，**最后**才置位：主线程看到
    // state != 0 就会释放 slot 和 cfg，此后线程不能再碰它们（第四轮复审 N11：
    // 此前先置位再跑 defer，provider.deinit 与 slot 的释放是并发的——现在
    // 无害，但哪天 deinit 引用到 config 就是 use-after-free）。
    const Outcome = union(enum) { none, ok: LlmExtraction, failed };
    var outcome: Outcome = .failed;
    {
        var io_state = std.Io.Threaded.init(slot.alloc, .{});
        defer io_state.deinit();
        var storage: BgProviderStorage = undefined;
        const c = slot.cfg.?;
        if (makeBackgroundProviderInto(slot.alloc, io_state.io(), c.backend, c.model, c.api_key, c.base_url, c.ollama_host, &storage)) |prov| {
            defer prov.deinit();
            if (llmExtractTranscript(slot.alloc, prov, extractableTranscript(slot.transcript), slot.aux_cap, if (slot.deadline_at > 0) slot.deadline_at else null, c.effort)) |out| {
                outcome = .{ .ok = out };
            } else |_| {}
        }
    }
    switch (outcome) {
        .ok => |out| {
            slot.out = out;
            slot.state.store(1, .release);
        },
        .none, .failed => slot.state.store(2, .release),
    }
}

/// 超时后被放弃的提取（第三轮复审 I-1）。同步档只在 ZIV_EXIT_EXTRACT_MS>0
/// 时可达；注释曾写"进程即将退出、释放反而悬垂"，但 /clear、/resume 走的
/// 也是这条路，之后进程继续——泄漏按次累积，槽位里的 cfg 副本还带着 key。
/// 现在登记在这里，提示符循环顶由 reapAbandonedExtractions 回收：线程还在
/// 跑的不碰，收尾了的（成功 / 失败）释放干净。满了（16 个都在跑）就只好
/// 随进程走。
var abandoned_extractions: [16]?*ExitExtractSlot = @splat(null);
/// 登记表满后置位（2026-12-20）：第 17 个被弃线程对登记表不可见，但仍在读
/// 全局 existing_prompt_buf——清单一刷新就是 UAF（同族缺陷 P62 10c 修过
/// 登记机制本身，没修溢出）。置位后 abandonedExtractionRunning 恒真 =
/// 本会话内清单冻结（supersedes 清单变陈旧，可接受；崩溃不可接受）。
var abandoned_overflow = false;
/// 已经回收掉的被弃提取个数（端到端测试据此断言"线程收尾后确实回收了"）。
pub var abandoned_reaped: usize = 0;

/// 登记表里是否还有**仍在跑**的被弃提取（state == 0）。主线程刷新「已有事实
/// 清单」前要问：那些线程正在读旧清单。
pub fn abandonedExtractionRunning() bool {
    if (abandoned_overflow) return true;
    for (&abandoned_extractions) |*slot| {
        const s = slot.* orelse continue;
        if (s.state.load(.acquire) == 0) return true;
    }
    return false;
}

/// 登记表里还有多少个被弃提取（含仍在跑的）。测试用。
pub fn abandonedExtractionCount() usize {
    var n: usize = 0;
    for (abandoned_extractions) |s| {
        if (s != null) n += 1;
    }
    return n;
}

/// 提示符循环顶：回收已经收尾的被弃提取。只碰 state != 0 的——worker 把
/// 结果写进 slot 之后才置位（release），之后不再碰 slot。
pub fn reapAbandonedExtractions(alloc: std.mem.Allocator) void {
    for (&abandoned_extractions) |*slot| {
        const s = slot.* orelse continue;
        if (s.state.load(.acquire) == 0) continue; // 还在跑
        if (s.out != null) s.out.?.deinit(alloc);
        if (s.cfg) |cc| {
            var c2 = cc;
            c2.deinit(alloc);
        }
        alloc.free(s.transcript);
        alloc.destroy(s);
        slot.* = null;
        abandoned_reaped += 1;
    }
}

/// 有界退出提取：主线程等 ≤ deadline——LLM 完成 → 主线程落库（sqlite
/// THREADSAFE=2，DB 写永不出主线程）；超时/失败 → 关键词启发式兜底。
/// cfg 所有权移入 slot：成功/失败由主线程 deinit，超时的登记后被弃表、
/// 线程收尾后由提示符循环回收。
/// `signals`：会话信号段（sessionSignalsText；没有就传 ""），接在转录末尾——
/// 提取从最新一头往前取窗，末尾一定在第一窗里（与延迟档的存档同一位置）。
pub fn extractSessionMemoriesBounded(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    history: *std.ArrayList(llm.Message),
    bus: ?*task_mod.EventBus,
    w: *std.Io.Writer,
    file_writer: ?*std.Io.File.Writer,
    alloc: std.mem.Allocator,
    cfg: ?BackgroundLlmConfig,
    aux_cap: u32,
    deadline_ms: i64,
    signals: []const u8,
) void {
    const c = cfg orelse {
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    };
    // No api key in the snapshot → the LLM attempt is doomed to a network
    // timeout (hermetic suites, unconfigured backends). Skip straight to
    // heuristics: exit stays fast where LLM extraction cannot succeed.
    if (c.api_key == null and c.backend != .ollama) {
        var cc = c;
        cc.deinit(alloc);
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    }
    // 显示向上取整（C5）：死线 500ms 此前显示"≤0s"。
    std.Io.Writer.print(w, "  [正在提取本会话记忆…（≤{d}s，网关慢时自动降级为关键词提取）]\n", .{@divTrunc(deadline_ms + 999, 1000)}) catch {};
    if (file_writer) |fw| std.Io.File.Writer.flush(fw) catch {};

    // 转录在主线程上渲染：之后 worker 只读这份拷贝，不再引用 history。
    var transcript = renderExtractionTranscript(alloc, history.items) catch {
        var cc = c;
        cc.deinit(alloc);
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    };
    if (transcript.len == 0) {
        alloc.free(transcript);
        var cc = c;
        cc.deinit(alloc);
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    }
    // 会话信号接在转录末尾（拼不出来就不带——信号只是线索，不拦提取）。
    if (signals.len > 0) {
        if (alloc.print("{s}{s}", .{ transcript, signals })) |joined| {
            alloc.free(transcript);
            transcript = joined;
        } else |_| {}
    }
    const t0 = util_time.nowMillis();
    const slot = alloc.create(ExitExtractSlot) catch {
        alloc.free(transcript);
        var cc = c;
        cc.deinit(alloc);
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    };
    slot.* = .{ .cfg = c, .alloc = alloc, .aux_cap = aux_cap, .deadline_at = t0 + deadline_ms, .transcript = transcript };
    const th = std.Thread.spawn(.{}, exitExtractWorker, .{slot}) catch {
        // 罕见（OOM）：不等了，启发式兜底；slot.cfg 由本线程收尾。
        if (slot.cfg) |cc| {
            var c2 = cc;
            c2.deinit(alloc);
        }
        alloc.free(slot.transcript);
        alloc.destroy(slot);
        extractSessionMemories(mem, kg, history, bus, w) catch {};
        return;
    };
    th.detach();

    // ZIV_EXIT_EXTRACT_MS=0：完全不等（LLM 线程照跑但随进程放弃），
    // 立即启发式兜底——退出零等待档。
    while (deadline_ms > 0 and util_time.nowMillis() - t0 < deadline_ms) {
        const s = slot.state.load(.acquire);
        if (s != 0) {
            // 线程已收尾自己的 provider/io；结果字符串独立可接手。
            finishBoundedExtraction(mem, kg, history, bus, w, file_writer, alloc, slot, s);
            return;
        }
        util_time.sleepMs(100);
    }
    // 修复批 C5：最后一次 state 检查——worker 在最后 100 ms 的 sleep 里
    // 收尾的话，已完成的结果此前会被超时分支丢掉、白退回关键词兜底。
    // s != 0 都算收尾（复审 N-2）：s == 2 是 worker 失败——此前落到下面的
    // 超时分支打印"提取超时"（其实是失败），slot/cfg 本可释放却随进程泄漏。
    {
        const s = slot.state.load(.acquire);
        if (s != 0) {
            finishBoundedExtraction(mem, kg, history, bus, w, file_writer, alloc, slot, s);
            return;
        }
    }
    // 超时：登记为被弃，线程自己跑完后由提示符循环回收（见
    // reapAbandonedExtractions）；这里不释放——线程还在用这个 slot。
    // 登记之前先回收一轮：表里往往躺着早已收尾、只是还没人收的槽位。
    reapAbandonedExtractions(alloc);
    var registered = false;
    for (&abandoned_extractions) |*empty| {
        if (empty.* == null) {
            empty.* = slot;
            registered = true;
            break;
        }
    }
    if (!registered) {
        // 16 个都还在跑（几乎不可能）：这一个只能随进程走——记下来，别静默。
        // 它对登记表不可见但仍在读 existing_prompt_buf：冻结本会话的清单
        // 刷新（abandonedExtractionRunning 恒真），不能等刷新把它脚下抽走。
        abandoned_overflow = true;
        logger.warning("sync extraction abandoned: 16 slots still in flight, this one leaks until exit (supersedes-list refresh frozen for this session)", .{});
    }
    std.Io.Writer.print(w, "  [提取超时 — 已降级为关键词启发式，慢网关的部分放弃]\n", .{}) catch {};
    if (file_writer) |fw| std.Io.File.Writer.flush(fw) catch {};
    extractSessionMemories(mem, kg, history, bus, w) catch {};
}

/// 有界提取的收尾——循环内与末次检查**共用这一份**（复审 K-4：此前两处各写
/// 一份序列，末次检查那份在落库之后还往下跑了关键词兜底——同一会话的事实
/// 两条路径各入库一遍，正是记忆修复批次要消除的污染源）。worker 状态 `s`：
/// 1 = 模型结果落库，**到此为止**；2 = 如实报"提取失败"，再退关键词兜底。
/// 调用后 slot 与 cfg 已释放。
fn finishBoundedExtraction(
    mem: *memory_mod.MemorySystem,
    kg: ?*knowledge_graph.KnowledgeGraph,
    history: *std.ArrayList(llm.Message),
    bus: ?*task_mod.EventBus,
    w: *std.Io.Writer,
    file_writer: ?*std.Io.File.Writer,
    alloc: std.mem.Allocator,
    slot: *ExitExtractSlot,
    s: u8,
) void {
    if (s == 1) {
        applyAndReport(mem, kg, bus, w, slot.out.?);
    } else {
        std.Io.Writer.print(w, "  [提取失败 — 已降级为关键词启发式]\n", .{}) catch {};
        if (file_writer) |fw| std.Io.File.Writer.flush(fw) catch {};
        extractSessionMemories(mem, kg, history, bus, w) catch {};
    }
    if (slot.cfg) |cc| {
        var c2 = cc;
        c2.deinit(alloc);
    }
    alloc.free(slot.transcript);
    alloc.destroy(slot);
}

/// Provider storage for the background extraction worker (see
/// agent_dispatch.ProviderStorage — providers must outlive their maker's
/// frame or toProvider() dangles).
const BgProviderStorage = union(llm.BackendType) {
    openai: llm.OpenAIProvider,
    claude: llm.ClaudeProvider,
    ollama: llm.OllamaProvider,

    fn provider(self: *BgProviderStorage) llm.Provider {
        return switch (self.*) {
            inline else => |*p| p.toProvider(),
        };
    }
};

fn makeBackgroundProviderInto(alloc: std.mem.Allocator, io: std.Io, backend: llm.BackendType, model: []const u8, api_key: ?[]const u8, base_url: ?[]const u8, ollama_host: []const u8, storage: *BgProviderStorage) ?llm.Provider {
    switch (backend) {
        .openai => storage.* = .{ .openai = llm.OpenAIProvider.init(alloc, io, .{
            .api_key = api_key orelse return null,
            .model = model,
            .base_url = base_url orelse "https://api.openai.com/v1",
        }) },
        .claude => storage.* = .{ .claude = llm.ClaudeProvider.init(alloc, io, .{
            .api_key = api_key orelse return null,
            .model = model,
            .base_url = base_url orelse "https://api.anthropic.com",
        }) },
        .ollama => storage.* = .{ .ollama = llm.OllamaProvider.init(alloc, io, .{
            .model = model,
            .base_url = ollama_host,
            // 辅助调用（提取 / 分类）的提示词远小于窗口：按默认窗口带 num_ctx。
            .num_ctx = llm.provider.effectiveContextWindow(model, .ollama, 0),
        }) },
    }
    return storage.provider();
}

/// M4: /memory —— 不带参数：本会话注入了多少、库里有什么。2026-11-27 续批
/// #20/#21 起带子命令，两层（项目 / 用户）都能管：
///   /memory list [N]        最新在前列出（默认 20 条）
///   /memory search <text>   正文 / 名字 / 类型里含该子串的条目
///   /memory show <id>       一条的完整信息：层、类型、来源、创建与更新时间、访问次数
///   /memory pin <id>        置顶：注入时排最前，不进自动清理
///   /memory unpin <id>
///   /memory forget <id>     删除
///   /memory user <id>       搬到用户层（所有项目生效）
///   /memory project <id>    搬回项目层
/// id 写前几位十六进制即可（至少 4 位，前缀匹配，两层都找）。
/// `/memory` 选择器要用的两样东西（2026-12-10）：show / pin / unpin / forget /
/// user / project 不带 id 时，交互终端下列出最近几条让用户选，选中即等价于
/// 手输了 `U|P <id>`。非交互调用方（单测）传 null——行为与改动前逐字相同。
pub const MemoryPicker = struct {
    r: *std.Io.Reader,
    file_writer: *std.Io.File.Writer,
};

/// 选择器里最多列这么多条（最近的在前——与 `/memory list` 同序）。
const MEMORY_PICK_MAX: usize = 30;

fn pickMemoryId(a: std.mem.Allocator, picker: MemoryPicker, w: *std.Io.Writer, entries: []const memory_mod.MemoryEntry) !?memory_mod.MemoryEntry {
    var labels: std.ArrayList([]const u8) = .empty;
    defer labels.deinit(a);
    var shown: std.ArrayList(memory_mod.MemoryEntry) = .empty;
    defer shown.deinit(a);
    for (entries) |e| {
        if (labels.items.len == MEMORY_PICK_MAX) break;
        var hex: [32]u8 = undefined;
        labels.append(a, a.print("[{s}] {s} {s}{s}", .{
            if (e.tier == .user) @as([]const u8, "U") else "P",
            hexId(e.id, &hex)[0..8],
            if (e.pinned) "★ " else "",
            singleLine(e.content, 64),
        }) catch return null) catch return null;
        shown.append(a, e) catch return null;
    }
    if (labels.items.len == 0) {
        try std.Io.Writer.writeAll(w, "  没有可选的记忆（/memory list 查看）\n\n");
        return null;
    }
    const idx = (menu.select(w, picker.r, picker.file_writer, "选择一条记忆（最近 30 条；要更早的请直接写 id；Esc 取消）:", labels.items, 0) catch null) orelse return null;
    return shown.items[idx];
}

/// `io` 用于看一眼存档目录（积压情况）；传 null 就不看那一行。
pub fn runMemoryCommand(alloc: std.mem.Allocator, mem_sys: ?*memory_mod.MemorySystem, injected_count: usize, block_ids: []const [16]u8, args: []const u8, w: *std.Io.Writer, picker: ?MemoryPicker, io: ?std.Io) !void {
    const ms = mem_sys orelse {
        try std.Io.Writer.writeAll(w, "  Memory disabled (database unavailable).\n\n");
        return;
    };
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = ms.retrieveTiersArena(a, 1000) catch {
        try std.Io.Writer.writeAll(w, "  (failed to read memory store)\n\n");
        return;
    };

    var it = std.mem.tokenizeAny(u8, args, " \t");
    const sub = it.next() orelse "";
    if (sub.len == 0) {
        var pinned_n: usize = 0;
        for (entries) |e| {
            // 修复批 C7：口径修正——这个数此前把两层的置顶都算在 project
            // 那一行里。按层分开数，各归各行。
            if (e.pinned and e.tier == .project) pinned_n += 1;
        }
        var pinned_user: usize = 0;
        if (ms.user_mem) |*um| {
            const urows = um.retrieveAllArena(a) catch &.{};
            for (urows) |e| {
                if (e.pinned) pinned_user += 1;
            }
        }
        const notes_bytes: usize = if (session_notes.snapshot(a)) |n| n.len else 0;
        try std.Io.Writer.print(w, "  Memory: injected {d} entries into this session's system prompt\n", .{injected_count});
        try std.Io.Writer.print(w, "          project store: {d} entries · pinned: {d} · session notes: {d} B\n", .{ ms.episodic_mem.count(), pinned_n, notes_bytes });
        if (ms.user_mem) |*um| {
            try std.Io.Writer.print(w, "          user store (shared by all projects): {d} entries · pinned: {d}\n", .{ um.count(), pinned_user });
        } else {
            try std.Io.Writer.writeAll(w, "          user store (shared by all projects): not available\n");
        }
        // 哪一层在哪里读（2026-12-11）：工作记忆 = 本会话用户立的规矩（派子
        // 代理时带上、压缩后留在保留块里）；块外的记忆靠 MemorySearch /
        // /memory search 按需去查。
        try std.Io.Writer.print(w, "          session rules (working memory): {d} — quoted to subagents, kept through compaction\n", .{ms.working_mem.count()});
        if (injected_count > 0) {
            var eligible: usize = 0;
            for (entries) |e| {
                if (!e.superseded()) eligible += 1;
            }
            // 块里**现在**还剩几条：块建成之后被 /memory forget、模型删除、清理
            // 任务删掉或被推翻的不算（拿建块时的条数减，会多报）。
            var live: usize = 0;
            for (block_ids) |id| {
                if (findById(entries, id)) |e| {
                    if (!e.superseded()) live += 1;
                }
            }
            if (eligible > live) {
                try std.Io.Writer.print(w, "          outside the memory block: {d} of {d} memories — reach them with /memory search <keywords> (the model: MemorySearch)\n", .{ eligible - live, eligible });
            }
        }
        // 健康信号（2026-12-10）：最近学到新记忆是什么时候、有没有积压。
        try std.Io.Writer.print(w, "          last new memory learned: {s}\n", .{blk: {
            const at = lastLearnedAt(ms, a) orelse break :blk "never";
            const dt = util_time.localDateTime(at);
            var lb: [80]u8 = undefined;
            var ab: [24]u8 = undefined;
            break :blk std.mem.print(&lb, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} ({s} ago)", .{ dt.year, dt.month, dt.day, dt.hour, dt.minute, ageLabel(&ab, util_time.nowMillis() - at) }) catch "never";
        }});
        if (io) |the_io| {
            var buf: [320]u8 = undefined;
            if (backlogLine(&buf, pendingBacklog(a, the_io), util_time.nowMillis())) |line| {
                try std.Io.Writer.print(w, "          {s}\n", .{line});
            } else {
                try std.Io.Writer.writeAll(w, "          extraction backlog: none\n");
            }
        }
        if (entries.len == 0) {
            try std.Io.Writer.writeAll(w, "  Store is empty — memories are extracted when you /quit or /clear.\n");
        } else {
            try writeMemoryList(w, entries, @min(entries.len, 5), entries.len, "Most recent — newest first");
        }
        try std.Io.Writer.writeAll(w, "  Subcommands: list [N] · search <text> · show <id> · pin|unpin <id> · forget <id> · user|project <id>   (id = first hex digits)\n\n");
        return;
    }

    if (std.ascii.eqlIgnoreCase(sub, "list")) {
        const n = if (it.next()) |n_s| (std.fmt.parseInt(usize, n_s, 10) catch 20) else 20;
        try writeMemoryList(w, entries, @min(n, entries.len), entries.len, "Memories — newest first");
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    if (std.ascii.eqlIgnoreCase(sub, "search")) {
        const needle = memoryRest(args, sub);
        if (needle.len == 0) {
            try std.Io.Writer.writeAll(w, "  Usage: /memory search <text>\n\n");
            return;
        }
        // 按关键词搜（2026-12-11）：空格分开的每个词都是一个关键字，含任一个
        // 就算命中，命中多的排前面（此前把整串当一个子串，"search WAL 模式"
        // 这种两词的写法反而搜不到）。
        var toks: [16][]const u8 = undefined;
        var ntok: usize = 0;
        var tit = std.mem.tokenizeAny(u8, needle, " \t");
        while (tit.next()) |t| {
            if (ntok == toks.len) break;
            toks[ntok] = t;
            ntok += 1;
        }
        var hits: std.ArrayList(memory_mod.MemoryEntry) = .empty;
        {
            const Scored = struct { e: memory_mod.MemoryEntry, s: usize };
            var scored: std.ArrayList(Scored) = .empty;
            for (entries) |e| {
                var sc: usize = 0;
                for (toks[0..ntok]) |t| {
                    if (ciContains(e.content, t) or ciContains(e.name, t) or ciContains(e.description, t)) sc += 1;
                }
                if (sc > 0) scored.append(a, .{ .e = e, .s = sc }) catch break;
            }
            // 按命中数降序（稳定：同分保持库序——新的在前）。
            var i: usize = 1;
            while (i < scored.items.len) : (i += 1) {
                var j = i;
                while (j > 0 and scored.items[j - 1].s < scored.items[j].s) : (j -= 1) {
                    const tmp = scored.items[j - 1];
                    scored.items[j - 1] = scored.items[j];
                    scored.items[j] = tmp;
                }
            }
            for (scored.items) |sc| hits.append(a, sc.e) catch break;
        }
        // 相近（向量索引的读路径，2026-12-11——此前只写不读）：不含关键字、
        // 但词面相近的几条（「打招呼」带出「只打招呼时等指令」）。提问太短的
        // 不查（向量只由几个通用二元组构成，召回的是噪声——与按问题检索同
        // 一道门槛）。
        var near: std.ArrayList(memory_mod.MemoryEntry) = .empty;
        if (cjkChars(needle) >= 3 or needle.len >= injection_mod.RELATED_MIN_QUERY_BYTES) {
            var kbuf: [6]vec_dedup.Hit = undefined;
            var si: usize = 0;
            while (ms.nthStore(si)) |st| : (si += 1) {
                const n = vec_dedup.knn(st.db, needle, &kbuf);
                for (kbuf[0..n]) |h| {
                    // 门槛与模型侧 MemorySearch 同一条（0.25）：无关的英文词与
                    // 含 delete 的那行也能到 0.22。
                    if (h.cosine < memory_search.MIN_COS) continue;
                    const e = findById(entries, h.id) orelse continue;
                    if (e.superseded()) continue;
                    if (alreadyListed(hits.items, e.id) or alreadyListed(near.items, e.id)) continue;
                    try near.append(a, e);
                    if (near.items.len == 4) break;
                }
                if (near.items.len == 4) break;
            }
        }
        if (hits.items.len == 0 and near.items.len == 0) {
            try std.Io.Writer.print(w, "  No memory contains \"{s}\" or is close to it in wording.\n\n", .{needle});
            return;
        }
        if (hits.items.len > 0) {
            const shown = @min(hits.items.len, MEMORY_SEARCH_MAX);
            try writeMemoryList(w, hits.items, shown, hits.items.len, "Matching memories — most keyword hits first");
            if (hits.items.len > shown) try std.Io.Writer.print(w, "    … 还有 {d} 条没列出，多给几个关键词可以缩小范围\n", .{hits.items.len - shown});
            try std.Io.Writer.writeAll(w, "\n");
        }
        if (near.items.len > 0) {
            try writeMemoryList(w, near.items, near.items.len, near.items.len, if (hits.items.len > 0) "Close in wording (vector index, no keyword)" else "No keyword match; close in wording (vector index)");
            try std.Io.Writer.writeAll(w, "\n");
        }
        return;
    }

    // 其余子命令都要一个 id。id 前可带层字母（修复批 B2）：两层同 id 的
    // 旧库场景下（跨层查重修复前的存量），给满 32 位十六进制也解不开，
    // `/memory forget U 1075…` / `P 1075…` 才能定位。
    const tok1 = it.next() orelse "";
    var tier_filter: ?memory_mod.Tier = null;
    var id_arg: []const u8 = tok1;
    if (std.ascii.eqlIgnoreCase(tok1, "U") or std.ascii.eqlIgnoreCase(tok1, "P")) {
        if (it.next()) |tok2| {
            tier_filter = if (std.ascii.eqlIgnoreCase(tok1, "U")) .user else .project;
            id_arg = tok2;
        } else {
            id_arg = ""; // 只给了层字母没给 id → 走用法提示
        }
    }
    const want = MemorySub.fromSub(sub) orelse {
        try std.Io.Writer.print(w, "  Unknown subcommand \"{s}\". Usage: /memory list [N] · search <text> · show <id> · pin|unpin <id> · forget <id> · user|project <id>   (id 可带层前缀 U|P)\n\n", .{sub});
        return;
    };
    if (want == .move_user and !ms.hasUserStore()) {
        try std.Io.Writer.writeAll(w, "  The user store is not available (no user data directory) — the memory stays in the project store.\n\n");
        return;
    }
    if (id_arg.len == 0) {
        // 不带 id（2026-12-10）：交互终端下列出最近几条让用户选——id 是十六
        // 进制前缀，没人记得得住。选中后与手输 `U|P <id>` 走同一段。
        if (picker) |pk| {
            if (menu.isTty()) {
                const picked = (try pickMemoryId(a, pk, w, entries)) orelse return;
                // 选中的那一条：层与 id 分开交给下面的解析（与手输 `U|P <id>`
                // 同一组变量），不把层字母拼回 id 串。
                tier_filter = picked.tier;
                var hex: [32]u8 = undefined;
                id_arg = a.dupe(u8, hexId(picked.id, &hex)) catch return;
            }
        }
        if (id_arg.len == 0) {
            try std.Io.Writer.print(w, "  Usage: /memory {s} [U|P] <id>   (see /memory list)\n\n", .{sub});
            return;
        }
    }
    const found = resolveMemory(entries, id_arg, tier_filter) orelse {
        try std.Io.Writer.print(w, "  No memory id starts with \"{s}\" — ids are hex, at least 4 digits (/memory list).\n\n", .{id_arg});
        return;
    };
    if (found.ambiguous) {
        try std.Io.Writer.print(w, "  \"{s}\" matches more than one memory — use more digits, or a tier letter (U|P) before the id:\n", .{id_arg});
        var hex: [32]u8 = undefined;
        for (entries) |e| {
            if (tier_filter != null and e.tier != tier_filter.?) continue;
            if (ciContains(hexId(e.id, &hex), id_arg)) try std.Io.Writer.print(w, "    {s} [{s}]  {s}\n", .{ hexId(e.id, &hex)[0..12], if (e.tier == .user) @as([]const u8, "U") else "P", singleLine(e.content, 60) });
        }
        try std.Io.Writer.writeAll(w, "\n");
        return;
    }
    const e = found.entry;
    switch (want) {
        .show => {
            const created = util_time.localDateTime(e.created_at);
            const updated = util_time.localDateTime(e.updated_at);
            var hex: [32]u8 = undefined;
            try std.Io.Writer.print(w, "  Memory {s}:\n", .{hexId(e.id, &hex)});
            try std.Io.Writer.print(w, "    tier:    {s}\n    type:    {s}\n", .{ tierLabel(e.tier), @tagName(e.mem_type) });
            // 事实类型（user_preference / technical_fact / …）或写入方留的标记。
            if (e.description.len > 0) try std.Io.Writer.print(w, "    kind:    {s}\n", .{singleLine(e.description, 80)});
            if (e.superseded()) {
                try std.Io.Writer.print(w, "    status:  superseded — a later statement replaced it; not injected. /memory pin {s} restores it.\n", .{hexId(e.id, &hex)[0..8]});
            }
            try std.Io.Writer.print(w, "    origin:  {s}\n    pinned:  {s}\n", .{ originLabel(e), if (e.pinned) "yes" else "no" });
            try std.Io.Writer.print(w, "    created: {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2} (local) · updated: {d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}\n    access:  {d} times (injected or retrieved)\n    content: {s}\n\n", .{
                created.year, created.month, created.day, created.hour, created.minute,
                updated.year, updated.month, updated.day, updated.hour, updated.minute,
                e.access_count, singleLine(e.content, 400),
            });
        },
        .pin, .unpin => {
            const pin = want == .pin;
            // 置顶一条已被推翻的记忆 = 恢复它（事实类型还原），再置顶。
            const restoring = pin and e.superseded();
            if (restoring) {
                var restored = e;
                restored.description = if (e.description.len > memory_mod.types.SUPERSEDED_PREFIX.len)
                    e.description[memory_mod.types.SUPERSEDED_PREFIX.len..]
                else
                    "project_context";
                // 还原写不进去就停在这里：否则接着置顶，库里那行"置顶 + 仍是
                // 被推翻的"，屏幕上却写着 Restored。
                ms.storeOf(e.tier).updateContent(restored) catch {
                    try std.Io.Writer.writeAll(w, "  Could not restore it (the memory store is read-only or busy right now). Nothing was changed.\n\n");
                    return;
                };
                ms.changes += 1;
            }
            if (!ms.setPinned(e.tier, e.id, pin)) {
                try std.Io.Writer.writeAll(w, "  That memory is no longer in the store.\n\n");
                return;
            }
            if (restoring) {
                try std.Io.Writer.print(w, "  Restored (it had been superseded) and pinned: {s}\n  → injected first in every session of {s}; never auto-pruned.\n\n", .{ singleLine(e.content, 80), scopeLabel(e.tier) });
                return;
            }
            try std.Io.Writer.print(w, "  {s}: {s}\n", .{ if (pin) "Pinned" else "Unpinned", singleLine(e.content, 80) });
            if (pin) {
                try std.Io.Writer.print(w, "  → injected first in every session of {s}; never auto-pruned.\n\n", .{scopeLabel(e.tier)});
            } else {
                try std.Io.Writer.writeAll(w, "\n");
            }
        },
        .forget => {
            if (!ms.forget(e.tier, e.id)) {
                try std.Io.Writer.writeAll(w, "  That memory is no longer in the store.\n\n");
                return;
            }
            try std.Io.Writer.print(w, "  Forgot ({s}): {s}\n  The current session's prompt keeps its copy until /clear or the next session.\n\n", .{ @tagName(e.mem_type), singleLine(e.content, 120) });
        },
        .move_user, .move_project => {
            const to: memory_mod.Tier = if (want == .move_user) .user else .project;
            if (e.tier == to) {
                try std.Io.Writer.print(w, "  Already in the {s} store.\n\n", .{if (to == .user) "user" else "project"});
                return;
            }
            if (!ms.moveTier(a, e.id, to, tier_filter)) {
                try std.Io.Writer.writeAll(w, "  That memory is no longer in the store.\n\n");
                return;
            }
            try std.Io.Writer.print(w, "  Moved to the {s} store ({s}): {s}\n\n", .{ if (to == .user) "user" else "project", if (to == .user) "shared by all projects" else "this project only", singleLine(e.content, 80) });
        },
    }
}

/// `args` 里 `sub` 之后的部分（去掉首尾空白）——search 的关键字、第二个参数。
fn memoryRest(args: []const u8, sub: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, args, sub) orelse return "";
    return std.mem.trim(u8, args[at + sub.len ..], " \t");
}

/// `/memory search` 最多列多少条命中。
const MEMORY_SEARCH_MAX: usize = 30;

fn cjkChars(text: []const u8) usize {
    var n: usize = 0;
    for (text) |b| {
        if (b >= 0xE4 and b <= 0xE9) n += 1;
    }
    return n;
}

fn findById(entries: []const memory_mod.MemoryEntry, id: [16]u8) ?memory_mod.MemoryEntry {
    for (entries) |e| {
        if (std.mem.eql(u8, &e.id, &id)) return e;
    }
    return null;
}

fn alreadyListed(list: []const memory_mod.MemoryEntry, id: [16]u8) bool {
    for (list) |e| {
        if (std.mem.eql(u8, &e.id, &id)) return true;
    }
    return false;
}

fn ciContains(hay: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (hay.len < needle.len) return false;
    var i: usize = 0;
    while (i + needle.len <= hay.len) : (i += 1) {
        var j: usize = 0;
        while (j < needle.len and std.ascii.toLower(hay[i + j]) == std.ascii.toLower(needle[j])) j += 1;
        if (j == needle.len) return true;
    }
    return false;
}

fn hexId(id: [16]u8, out: *[32]u8) []const u8 {
    const hex = "0123456789abcdef";
    for (id, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0xF];
    }
    return out[0..32];
}

fn ageLabel(buf: []u8, ms: i64) []const u8 {
    if (ms < 60_000) return "now";
    const mins = @divTrunc(ms, 60_000);
    if (mins < 60) return std.mem.print(buf, "{d}m", .{mins}) catch "?";
    const hours = @divTrunc(mins, 60);
    if (hours < 24) return std.mem.print(buf, "{d}h", .{hours}) catch "?";
    const days = @divTrunc(hours, 24);
    if (days < 30) return std.mem.print(buf, "{d}d", .{days}) catch "?";
    return std.mem.print(buf, "{d}mo", .{@divTrunc(days, 30)}) catch "?";
}

/// 单行、最多 `max_bytes` 字节（UTF-8 边界回退）——列表里一眼能扫完。
fn singleLine(text: []const u8, max_bytes: usize) []const u8 {
    var s = text;
    if (std.mem.indexOfScalar(u8, s, '\n')) |nl| s = s[0..nl];
    return s[0..injection_mod.utf8Boundary(s, max_bytes)];
}

fn tierLabel(tier: memory_mod.Tier) []const u8 {
    return switch (tier) {
        .project => "project store (this project only)",
        .user => "user store (shared by all projects)",
    };
}

fn scopeLabel(tier: memory_mod.Tier) []const u8 {
    return switch (tier) {
        .project => "this project",
        .user => "every project",
    };
}

/// 来源。schema 里没有"哪个会话、哪条消息"的出处列——这里只能按写入方的
/// 命名惯例反推；对不上的如实写"未记录"。
fn originLabel(e: memory_mod.MemoryEntry) []const u8 {
    if (std.meta.stringToEnum(extraction_mod.FactType, e.description) != null) return "session extraction";
    if (std.mem.startsWith(u8, e.name, "reflection")) return "reflection";
    if (std.mem.eql(u8, e.name, "diagnosis learning")) return "/diagnose";
    if (std.mem.eql(u8, e.name, "research result")) return "/research";
    return "not recorded (older entry)";
}

/// 列表行：短 id、置顶标记、层、类型、访问次数、多久前更新、正文。
/// `entries` 必须已是"最新在前"（retrieveTiersArena 的顺序）。
fn writeMemoryList(w: *std.Io.Writer, entries: []const memory_mod.MemoryEntry, shown: usize, total: usize, title: []const u8) !void {
    try std.Io.Writer.print(w, "  {s} ({d} of {d}); * = pinned, P = project store, U = user store:\n", .{ title, shown, total });
    const now = util_time.nowMillis();
    for (entries[0..shown]) |e| {
        var hex: [32]u8 = undefined;
        var age: [24]u8 = undefined;
        const desc = e.description[0..injection_mod.utf8Boundary(e.description, 17)];
        try w.print("    {s} {s} {s} {s:<17} ×{d:<4} {s:<4} {s}\n", .{
            hexId(e.id, &hex)[0..8],
            if (e.pinned) "*" else " ",
            if (e.tier == .user) "U" else "P",
            desc,
            e.access_count,
            ageLabel(&age, now - e.updated_at),
            singleLine(e.content, 72),
        });
    }
}

const MemorySub = enum {
    show,
    pin,
    unpin,
    forget,
    move_user,
    move_project,

    fn fromSub(sub: []const u8) ?MemorySub {
        if (std.ascii.eqlIgnoreCase(sub, "show")) return .show;
        if (std.ascii.eqlIgnoreCase(sub, "pin")) return .pin;
        if (std.ascii.eqlIgnoreCase(sub, "unpin")) return .unpin;
        if (std.ascii.eqlIgnoreCase(sub, "forget")) return .forget;
        if (std.ascii.eqlIgnoreCase(sub, "user")) return .move_user;
        if (std.ascii.eqlIgnoreCase(sub, "project")) return .move_project;
        return null;
    }
};

const Resolved = struct { entry: memory_mod.MemoryEntry, ambiguous: bool };

/// 十六进制前缀 → 条目，可按层过滤（B2：两层同 id 的存量下，U/P 前缀
/// 是唯一能定位的方式）。至少 4 位；过滤后多于一条命中 = 有歧义。
fn resolveMemory(entries: []const memory_mod.MemoryEntry, prefix_in: []const u8, tier_filter: ?memory_mod.Tier) ?Resolved {
    if (prefix_in.len < 4 or prefix_in.len > 32) return null;
    var prefix: [32]u8 = undefined;
    for (prefix_in, 0..) |c, i| {
        if (!std.ascii.isHex(c)) return null;
        prefix[i] = std.ascii.toLower(c);
    }
    var found: ?Resolved = null;
    var hex: [32]u8 = undefined;
    for (entries) |e| {
        if (tier_filter != null and e.tier != tier_filter.?) continue;
        if (!std.mem.startsWith(u8, hexId(e.id, &hex), prefix[0..prefix_in.len])) continue;
        if (found != null) return .{ .entry = found.?.entry, .ambiguous = true };
        found = .{ .entry = e, .ambiguous = false };
    }
    return found;
}

/// M8: /research — run the φ-curated optimization researcher over the web
/// (same backend selection as the WebSearch tool) and print its report.
/// `configured_brave_key` is the /config-stored key — the env var wins,
/// but without this fallback a key entered in the menu was write-only and
/// /research silently stayed on DuckDuckGo.
pub fn runResearch(topic: []const u8, alloc: std.mem.Allocator, io: std.Io, w: *std.Io.Writer, configured_brave_key: ?[]const u8) !void {
    try std.Io.Writer.writeAll(w, "  Researching (φ-optimized queries, ~30s budget)…\n");

    const brave_key = env.get("BRAVE_API_KEY") orelse configured_brave_key;
    const backend: knowledge_search.SearchBackend = if (brave_key != null) .brave else .duckduckgo;
    var ws = knowledge_search.WebSearch.init(alloc, io, backend, if (brave_key) |k| try alloc.dupe(u8, k) else null);
    defer ws.deinit();

    var researcher = researcher_mod.OptimizationResearcher.init(alloc, &ws);
    var result = researcher.research(topic, .solve_problem) catch |err| {
        try std.Io.Writer.print(w, "  Research failed: {s}\n\n", .{@errorName(err)});
        return;
    };
    defer researcher.deinit(&result);

    var sd_tb: [24]u8 = undefined;
    try std.Io.Writer.print(w, "  Sources: {d} | candidates: {d} | {s}\n", .{ result.sources_searched, result.candidates_found, util_time.writeElapsed(&sd_tb, result.search_duration_ms, .precise) });
    for (result.top_solutions, 0..) |sol, i| {
        const marker: []const u8 = if (i == result.recommendation_index) " ★ recommended" else "";
        try std.Io.Writer.print(w, "\n  [{d}] {s}{s}\n      {s}\n      source: {s}\n", .{ i + 1, sol.name, marker, sol.description, sol.source });
    }
    if (result.reasoning.len > 0) {
        try std.Io.Writer.print(w, "\n  {s}\n", .{result.reasoning});
    }
    try std.Io.Writer.writeAll(w, "\n");

    // 研究结果只报告，不入库（2026-12-10 止噪批）。原先把 ★ 推荐项的网页
    // 摘要写成一条 .reference 记忆并往图谱加一个孤立节点——摘要未经核实
    // （推荐理由是按 intent 写死的文案、兼容度打分来自 URL 类别），却从此
    // 每个会话都注入。要留存请自行 /memory … 或写进 ziv.md。
}

/// M8: /diagnose — build a lightweight decision trace from real session
/// stats and run the self-diagnostic engine against the user's concern.
/// 实测指标包（2026-11-10 诊断喂真实数据）：/stats 同源数字直接进
/// 诊断报告——从「猜」变「测」。零值字段省略渲染。
pub const LiveMetrics = struct {
    llm_calls: u32 = 0,
    llm_429s: u32 = 0,
    tool_calls: u32 = 0,
    tool_errors: u32 = 0,
    compacts_done: u64 = 0,
    tokens_reclaimed: u64 = 0,
    cache_hit_tokens: u64 = 0,
    cache_total_tokens: u64 = 0,
    est_ctx_tokens: u32 = 0,
    ctx_ceiling: u32 = 0,
};

pub fn runDiagnose(
    live: ?*decision_trace.DecisionTrace,
    concern: []const u8,
    injected_count: usize,
    window_tools: u32,
    window_errors: u32,
    alloc: std.mem.Allocator,
    w: *std.Io.Writer,
    metrics: ?LiveMetrics,
) !void {
    var fallback_trace: ?decision_trace.DecisionTrace = null;
    defer if (fallback_trace) |*t| t.deinit();

    // Prefer the live trace recorded by the agent loop; fall back to a
    // static 3-step construction when no query has run yet.
    const trace: *decision_trace.DecisionTrace = blk: {
        if (live) |t| break :blk t;
        fallback_trace = decision_trace.DecisionTrace.init(alloc, try alloc.dupe(u8, concern));
        const t: *decision_trace.DecisionTrace = &fallback_trace.?;

        const mem_conf: f64 = if (injected_count > 0) 0.8 else 0.3;
        try t.addStep(.{
            .step_id = 1,
            .phase = .memory_retrieval,
            .timestamp = util_time.nowMillis(),
            .input = try alloc.dupe(u8, concern),
            .output = try alloc.print("injected={d}", .{injected_count}),
            .reasoning = try alloc.dupe(u8, "recency-ranked e-decay injection"),
            .confidence = mem_conf,
            .duration_ms = 0,
            .alternatives = &.{},
            .dependencies = &.{},
        });
        const tool_conf: f64 = if (window_tools == 0)
            0.9
        else
            1.0 - @as(f64, @floatFromInt(window_errors)) / @as(f64, @floatFromInt(window_tools));
        try t.addStep(.{
            .step_id = 2,
            .phase = .tool_execution,
            .timestamp = util_time.nowMillis(),
            .input = try alloc.dupe(u8, "session tool window"),
            .output = try alloc.print("tools={d} errors={d}", .{ window_tools, window_errors }),
            .reasoning = try alloc.dupe(u8, "permission pipeline + thread pool"),
            .confidence = tool_conf,
            .duration_ms = 0,
            .alternatives = &.{},
            .dependencies = &.{},
        });
        try t.addStep(.{
            .step_id = 3,
            .phase = .llm_generation,
            .timestamp = util_time.nowMillis(),
            .input = try alloc.dupe(u8, "history + system prompt"),
            .output = try alloc.dupe(u8, "assistant message"),
            .reasoning = try alloc.dupe(u8, "provider stream + tool_use loop"),
            .confidence = 0.9,
            .duration_ms = 0,
            .alternatives = &.{},
            .dependencies = &.{},
        });
        break :blk t;
    };
    trace.complete();

    const source: []const u8 = if (live != null) "live agent-loop trace" else "static fallback";
    try std.Io.Writer.print(w, "  Diagnosing ({s}, {d} steps)…\n", .{ source, trace.getSteps().len });

    // 实测指标先行（2026-11-10）：诊断的输入从启发式猜测定锚到
    // /stats 同源数字——下面每条 gap 判断都能对回这里的数据。
    if (metrics) |m| {
        try std.Io.Writer.writeAll(w, "  [实测] ");
        var first = true;
        if (m.llm_calls > 0) {
            try std.Io.Writer.print(w, "{s}LLM {d} 次", .{ if (first) "" else " · ", m.llm_calls });
            first = false;
        }
        if (m.llm_429s > 0) {
            try std.Io.Writer.print(w, "{s}429 ×{d}", .{ if (first) "" else " · ", m.llm_429s });
            first = false;
        }
        if (m.tool_calls > 0) {
            const rate = @as(f64, @floatFromInt(m.tool_errors)) / @as(f64, @floatFromInt(m.tool_calls));
            try std.Io.Writer.print(w, "{s}工具 {d}/{d}（失败率 {d:.0}%）", .{ if (first) "" else " · ", m.tool_calls - @min(m.tool_errors, m.tool_calls), m.tool_calls, rate * 100 });
            first = false;
        }
        if (m.cache_total_tokens > 0) {
            const hit = m.cache_hit_tokens * 100 / m.cache_total_tokens;
            try std.Io.Writer.print(w, "{s}缓存命中 {d}%", .{ if (first) "" else " · ", hit });
            first = false;
        }
        if (m.compacts_done > 0) {
            try std.Io.Writer.print(w, "{s}压缩 {d} 次（回收 ~{d} tok）", .{ if (first) "" else " · ", m.compacts_done, m.tokens_reclaimed });
            first = false;
        }
        if (m.ctx_ceiling > 0) {
            const pct = m.est_ctx_tokens * 100 / m.ctx_ceiling;
            try std.Io.Writer.print(w, "{s}上下文 {d}%", .{ if (first) "" else " · ", pct });
        }
        try std.Io.Writer.writeAll(w, "\n");
    }

    // Designed step-by-step review (§九): walk the chain with ✓/⚠ per step
    // (conf ≥ φ passes) before the gap summary.
    for (trace.getSteps()) |step| {
        const mark: []const u8 = if (step.confidence >= math_mod.constants.PHI) "✓" else "⚠";
        var d_tb: [24]u8 = undefined;
        try std.Io.Writer.print(w, "  {s} {s} (conf {d:.2}, {s})\n", .{ mark, @tagName(step.phase), step.confidence, util_time.writeElapsed(&d_tb, step.duration_ms, .precise) });
    }

    var diag = self_diagnostic.SelfDiagnostic.init(alloc);
    const report = diag.diagnose(trace, concern) catch {
        try std.Io.Writer.writeAll(w, "  Diagnosis failed.\n\n");
        return;
    };
    defer report.free(alloc);

    try std.Io.Writer.print(w, "  Diagnosis ({d} gaps, weakest confidence {d:.2}):\n", .{ report.identified_gaps.len, report.trace_summary.weakest_confidence });
    if (report.root_cause) |rc| {
        try std.Io.Writer.print(w, "  Root cause (step {d}): {s}\n", .{ rc.step_id, rc.description });
    }
    for (report.suggestions) |s| {
        try std.Io.Writer.print(w, "  → {s}\n", .{s.suggestion});
    }
    try std.Io.Writer.writeAll(w, "\n");

    // 诊断结果只报告，不入库（2026-12-10 止噪批）。原先把根因写成一条
    // .feedback 记忆（§九 step 5 的"学习闭环"），而根因是一句模板串
    // 「Phase X (step N) confidence 0.000 below φ」——步骤置信度是埋点写死的
    // 常量、质疑内容不参与判断，这行对后续会话没有指导意义，却每次注入。
    // 这里不再写记忆；库里已有的旧行可用 /memory forget 删除。
}

/// Map an extracted fact type to a knowledge-graph entity type.
fn entityTypeForFact(f: extraction_mod.FactType) knowledge_graph.EntityType {
    return switch (f) {
        .user_preference => .concept,
        .technical_fact => .technology,
        .pattern_observed => .code_pattern,
        .lesson_learned => .concept,
        .error_solution => .custom,
        .project_context => .organization,
    };
}

test "writeMarginLines keeps the margin across chunk splits" {
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    const w = &aw.writer;

    // Response-style: first line indented too (at_line_start starts true).
    var ls = true;
    try writeMarginLines(w, "hello\nwor", " ", &ls);
    try writeMarginLines(w, "ld\nlast", " ", &ls);
    try std.testing.expectEqualStrings(" hello\n world\n last", aw.written());

    // Preview-style: first line already positioned, only continuations.
    aw.writer.end = 0;
    var ls2 = false;
    try writeMarginLines(w, "file_a\nfile_b\n", "  ", &ls2);
    try std.testing.expectEqualStrings("file_a\n  file_b\n", aw.written());

    // Trailing newline does not leave a dangling indent.
    aw.writer.end = 0;
    var ls3 = false;
    try writeMarginLines(w, "x\n", "  ", &ls3);
    try std.testing.expectEqualStrings("x\n", aw.written());
}

test "parseExtractionReply recovers fenced JSON from a prosy reply" {
    const alloc = std.testing.allocator;
    const reply =
        \\Here is the requested knowledge extraction:
        \\
        \\```json
        \\{"facts":[
        \\  {"type":"user_preference","content":"用户偏好使用中文交流，代码注释保持中文"},
        \\  {"type":"project_context","content":"ziv 的记忆提取已改为 LLM 主路径，关键词启发式仅作回退"},
        \\  {"type":"technical_fact","content":"E2E 验证通过 mock 网关在 8792 端口完成"}
        \\],
        \\ "entities":[
        \\  {"name":"ziv","type":"technology"},
        \\  {"name":"memory-extraction","type":"concept"}
        \\ ],
        \\ "relations":[
        \\  {"from":"ziv","to":"memory-extraction","relation":"implements"}
        \\ ]}
        \\```
        \\
        \\Hope this helps!
    ;
    var out = try parseExtractionReply(alloc, reply);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 3), out.facts.items.len);
    try std.testing.expectEqual(@as(usize, 2), out.entities.items.len);
    try std.testing.expectEqual(@as(usize, 1), out.relations.items.len);
    try std.testing.expectEqual(extraction_mod.FactType.user_preference, out.facts.items[0].fact_type);
    try std.testing.expectEqual(knowledge_graph.EntityType.technology, out.entities.items[0].etype);
}

test "isLowSignal and near-duplicate gates (T2.3)" {
    try std.testing.expect(isLowSignal("。。。！！！？？"));
    try std.testing.expect(isLowSignal(""));
    try std.testing.expect(!isLowSignal("user prefers zig for agents"));
    try std.testing.expect(!isLowSignal("用户偏好中文回复")); // CJK is signal
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), jaccardTokens("deploy with docker compose", "deploy with docker compose"), 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), jaccardTokens("alpha beta", "xray yankee"), 1e-9);
    var accepted = [_]extraction_mod.ExtractedFact{.{ .content = "deploy the service with docker compose up", .fact_type = .project_context, .importance = 1 }};
    // One filler word apart (>0.8 overlap) = re-extracted variant → dup.
    try std.testing.expect(isNearDuplicate(&accepted, "please deploy the service with docker compose up"));
    // A changed MEANINGFUL word (0.71 overlap) stays a distinct fact.
    try std.testing.expect(!isNearDuplicate(&accepted, "deploy the service with docker compose down"));
    try std.testing.expect(!isNearDuplicate(&accepted, "user prefers zig language for builds"));
}

// ─── 2026-11-27 记忆修复批次：回归锚点 ────────────────────────────────

fn mkText(alloc: std.mem.Allocator, history: *std.ArrayList(llm.Message), role: llm.MessageRole, text: []const u8) !void {
    const blocks = try alloc.alloc(llm.ContentBlock, 1);
    blocks[0] = .{ .text = try alloc.dupe(u8, text) };
    try history.append(alloc, .{ .role = role, .content = blocks, .timestamp = 0 });
}

/// 释放一条只含 text 块的消息 history。
fn freeTextHistory(alloc: std.mem.Allocator, history: *std.ArrayList(llm.Message)) void {
    for (history.items) |m| {
        for (m.content) |b| switch (b) {
            .text => |t| alloc.free(t),
            else => {},
        };
        alloc.free(@constCast(m.content));
    }
    history.deinit(alloc);
}

fn countMemories(m: *memory_mod.MemorySystem) usize {
    const ents = m.episodic_mem.retrieveRecent(50) catch return 0;
    defer m.episodic_mem.freeEntries(ents);
    return ents.len;
}

test "extraction transcript drops system/harness frames and truncates tool bodies (2026-11-27 #3)" {
    const alloc = std.testing.allocator;
    // 先登记 big 的释放：defer 后进先出，history 清理（下面登记）先跑，正文最后放。
    const big = try alloc.alloc(u8, 5000);
    defer alloc.free(big);
    @memset(big, 'x');

    var history: std.ArrayList(llm.Message) = .empty;
    // system：身份 + 上次注入的记忆 + 规则——不该进入提取输入。
    try mkText(alloc, &history, .system, "You are Ziv. Relevant memories from previous sessions:\n- [user] OLD_MEMORY_MARKER rules: NEVER commit dist");
    // harness 帧：plan 契约、技能正文——都不是用户说的话。
    try mkText(alloc, &history, .user, "<system-reminder>\nYou are in PLAN MODE. Contract: NEVER attempt writes</system-reminder>");
    try mkText(alloc, &history, .user, "[Skill: code-review]\nNEVER skip the review SKILL_BODY_MARKER");
    try mkText(alloc, &history, .assistant, "assistant answer mentioning an error and its fix");
    // 一条大工具结果（5 KiB）：只留头部。正文是 big，只释放块数组。
    {
        const rb = try alloc.alloc(llm.ContentBlock, 1);
        rb[0] = .{ .tool_result = .{ .tool_use_id = "t1", .content = big } };
        try history.append(alloc, .{ .role = .user, .content = rb, .timestamp = 0 });
    }
    try mkText(alloc, &history, .user, "real user text about a decision");
    defer {
        alloc.free(@constCast(history.items[4].content));
        _ = history.orderedRemove(4);
        freeTextHistory(alloc, &history);
    }

    const transcript = try renderExtractionTranscript(alloc, history.items);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "OLD_MEMORY_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "<system-reminder>") == null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "SKILL_BODY_MARKER") == null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[user] real user text about a decision") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[assistant] assistant answer mentioning an error and its fix") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "…[truncated]") != null);
    try std.testing.expect(transcript.len < 1500); // 5 KiB 的结果没有把对话挤出窗口

    // isHarnessFrame：只认 user 角色、首文本块的前缀。
    try std.testing.expect(isHarnessFrame(history.items[1]));
    try std.testing.expect(isHarnessFrame(history.items[2]));
    try std.testing.expect(!isHarnessFrame(history.items[5]));
    try std.testing.expect(!isHarnessFrame(history.items[0])); // system 不是"帧"
    try std.testing.expect(!isHarnessFrame(history.items[4])); // 纯 tool_result 的反馈消息不是"帧"

    // 只有 system 的会话：转录为空——低于 200 B 的存档门槛，不再白存档、白付模型调用。
    var only_system: std.ArrayList(llm.Message) = .empty;
    try mkText(alloc, &only_system, .system, "You are Ziv. A long system prompt full of rules and injected memories and skills.");
    defer freeTextHistory(alloc, &only_system);
    const empty = try renderExtractionTranscript(alloc, only_system.items);
    defer alloc.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    try std.testing.expectEqual(ArchiveResult.skipped, deferSessionExtraction(alloc, undefined, only_system.items, null, .for_model, ""));
}

test "decay sweep waits for injection, prunes 38.2% of stale non-user rows, touch renews (2026-11-27 #7)" {
    const alloc = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const path = try std.mem.print(&pbuf, "{s}/ziv_decay_{d}.db", .{ util_time.tmpRoot(), util_time.nowMillis() });
    defer _ = fs_ops.deleteFile(path);
    var db = try database_mod.Database.init(alloc, path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    const now = util_time.nowMillis();
    const old = now - 60 * 24 * 3600 * 1000;
    const stale = memory_mod.MemoryEntry{ .id = @splat(0), .mem_type = .project, .name = "old", .description = "", .content = "a stale project fact", .access_count = 0, .created_at = old, .updated_at = old };
    for (0..10) |i| {
        var row = stale;
        row.id[15] = @intCast(i + 1);
        try mem.store(row);
    }
    var user_row = stale;
    user_row.id[15] = 50;
    user_row.mem_type = .user;
    user_row.content = "a durable user preference";
    try mem.store(user_row);
    var fresh = stale;
    fresh.id[15] = 60;
    fresh.content = "a fresh project fact";
    fresh.created_at = now;
    fresh.updated_at = now;
    try mem.store(fresh);

    var dc = MemoryDecayCtx{ .mem = &mem };

    // 本会话还没注入过：一条都不动（先续期、后清理）。
    dc.injected = false;
    try memoryDecayTask(@ptrCast(&dc));
    try std.testing.expectEqual(@as(usize, 12), countMemories(&mem));

    // 注入之后：10 条过期 project 清掉 floor(10×0.382)=3 条；user 类与新鲜的不动。
    dc.injected = true;
    try memoryDecayTask(@ptrCast(&dc));
    try std.testing.expectEqual(@as(usize, 9), countMemories(&mem));

    // 注入即续期：挑一条还在候选里的过期条目 touch（模拟它被注入）→ 它退出候选。
    var renewed: [16]u8 = @splat(0);
    {
        const ents = try mem.episodic_mem.retrieveRecent(50);
        defer mem.episodic_mem.freeEntries(ents);
        var found = false;
        for (ents) |e| {
            if (e.mem_type == .project and e.updated_at == old) {
                renewed = e.id;
                found = true;
                break;
            }
        }
        try std.testing.expect(found);
    }
    try mem.store(stale); // 过期池：剩下的 6 条 + 这条新的
    mem.episodic_mem.touch(renewed);
    // 下一轮只清 floor(7×0.382)=2 条：10 → 8；被续期的那条还在，访问次数 +1。
    try memoryDecayTask(@ptrCast(&dc));
    try std.testing.expectEqual(@as(usize, 8), countMemories(&mem));
    {
        const ents = try mem.episodic_mem.retrieveRecent(50);
        defer mem.episodic_mem.freeEntries(ents);
        var users: usize = 0;
        var hit = false;
        for (ents) |e| {
            if (e.mem_type == .user) users += 1;
            if (std.mem.eql(u8, &e.id, &renewed)) {
                hit = true;
                try std.testing.expectEqual(@as(u32, 1), e.access_count);
            }
        }
        try std.testing.expectEqual(@as(usize, 1), users);
        try std.testing.expect(hit);
    }
}

test "retrieveRelated returns topical memories as tail text and renews the hits (2026-11-27 #10)" {
    const alloc = std.testing.allocator;
    var pbuf: [256]u8 = undefined;
    const path = try std.mem.print(&pbuf, "{s}/ziv_related_{d}.db", .{ util_time.tmpRoot(), util_time.nowMillis() });
    defer _ = fs_ops.deleteFile(path);
    var db = try database_mod.Database.init(alloc, path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    const old = util_time.nowMillis() - 40 * 24 * 3600 * 1000;
    var ids: [3][16]u8 = @splat(@splat(0));
    const contents = [3][]const u8{
        "pasta carbonara recipe with pecorino cheese and cream",
        "zig compiler emits a segfault when building in debug mode",
        "the zig build cache is not invalidated after switching compilers",
    };
    for (contents, 0..) |content, i| {
        ids[i][15] = @intCast(i + 1);
        try mem.store(.{ .id = ids[i], .mem_type = .project, .name = content[0..24], .description = "", .content = content, .access_count = 0, .created_at = old, .updated_at = old });
    }

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const text = retrieveRelated(&mem, alloc, arena.allocator(), "why does the zig compiler crash", &.{}) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, injection_mod.RELATED_HEADER));
    try std.testing.expect(std.mem.indexOf(u8, text, "segfault") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "pasta") == null);

    // 命中即续期：两条 zig 记忆 access_count+1、updated_at 变新；pasta 不动。
    {
        const ents = try mem.episodic_mem.retrieveRecent(10);
        defer mem.episodic_mem.freeEntries(ents);
        for (ents) |e| {
            const is_zig = std.mem.indexOf(u8, e.content, "zig ") != null;
            try std.testing.expectEqual(@as(u32, if (is_zig) 1 else 0), e.access_count);
            try std.testing.expectEqual(is_zig, e.updated_at > old + 1000);
        }
    }
    // 已在记忆块里的（exclude）不再重复；全排除 → null。
    try std.testing.expect(retrieveRelated(&mem, alloc, arena.allocator(), "why does the zig compiler crash", &.{ ids[1], ids[2] }) == null);
    // 无关问题不召回。
    try std.testing.expect(retrieveRelated(&mem, alloc, arena.allocator(), "quicksort 的最坏复杂度是多少", &.{}) == null);
}

test "session end: with a model only the transcript is archived; without one the keyword fallback runs (2026-11-27 #1)" {
    const alloc = std.heap.smp_allocator;
    var io_state = std.Io.Threaded.init(alloc, .{});
    defer io_state.deinit();
    const io = io_state.io();

    // 存档目录是锚点相对路径：挪到临时目录里跑，跑完还原 cwd 与锚点。
    var saved_buf: [std.fs.max_path_bytes]u8 = undefined;
    const saved_len = try std.process.currentPath(io, &saved_buf);
    const saved = try alloc.dupe(u8, saved_buf[0..saved_len]);
    defer alloc.free(saved);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const scratch = try std.mem.print(&dir_buf, "{s}/ziv_sessend_{d}", .{ util_time.tmpRoot(), util_time.nowMillis() });
    try std.Io.Dir.cwd().createDirPath(io, scratch);
    defer {
        std.process.setCurrentPath(io, saved) catch {};
        zivroot.init(io);
        std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    }
    try std.process.setCurrentPath(io, scratch);
    zivroot.init(io);

    var pbuf: [256]u8 = undefined;
    const path = try std.mem.print(&pbuf, "{s}/mem.db", .{scratch});
    var db = try database_mod.Database.init(alloc, path);
    defer db.deinit();
    try db.runMigrations();
    var mem = memory_mod.MemorySystem.init(alloc, &db);
    defer mem.deinit();

    var history: std.ArrayList(llm.Message) = .empty;
    try mkText(alloc, &history, .system, "SYSTEM PROMPT (identity + injected memories + rules) — must not reach the extractor");
    // 决定行 + 足够的正文：转录 ≥ 200 B，会真的存档。
    try mkText(alloc, &history, .user, "我们决定使用 sqlite WAL 模式，数据库文件是 /data/app.db，不要改成 delete 模式。" ++
        " 另外聊了一些不构成记忆的细节，比如今天的天气、午饭吃了什么、测试跑了几遍、终端的字体颜色，这些都不需要记住。" ++
        " 再补一句让转录超过存档门槛的闲话，确保延迟提取的存档路径被真实走到。");
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    const countArchives = struct {
        fn f(i_o: std.Io) usize {
            var d_buf: [std.fs.max_path_bytes]u8 = undefined;
            var dir = std.Io.Dir.cwd().openDir(i_o, pendingDir(&d_buf), PENDING_OPEN) catch return 0;
            defer dir.close(i_o);
            var it = dir.iterate();
            var n: usize = 0;
            while (it.next(i_o) catch null) |e| {
                if (e.kind == .file and std.mem.endsWith(u8, e.name, ".txt")) n += 1;
            }
            return n;
        }
    }.f;

    // 有模型可用（延迟档）：不跑关键词兜底，一条都不入库；转录存档，等下次启动模型提取。
    const cfg = BackgroundLlmConfig{
        .backend = .openai,
        .model = try alloc.dupe(u8, "gpt-test"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .base_url = null,
        .ollama_host = try alloc.dupe(u8, "http://localhost:11434"),
    };
    try std.testing.expect(llmExtractionPossible(cfg));
    sessionEndExtraction(&mem, null, &history, null, &aw.writer, null, alloc, io, cfg, 2048, null);
    try std.testing.expectEqual(@as(usize, 0), countMemories(&mem));
    try std.testing.expectEqual(@as(usize, 1), countArchives(io));
    // 存档的是对话，不是系统提示。
    {
        var d_buf: [std.fs.max_path_bytes]u8 = undefined;
        var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&d_buf), PENDING_OPEN);
        defer dir.close(io);
        var it = dir.iterate();
        var name: []const u8 = "";
        while (try it.next(io)) |e| {
            if (e.kind == .file) name = try alloc.dupe(u8, e.name);
        }
        defer if (name.len > 0) alloc.free(name);
        const body = try dir.readFileAlloc(io, name, alloc, .limited(64 * 1024));
        defer alloc.free(body);
        try std.testing.expect(std.mem.indexOf(u8, body, "SYSTEM PROMPT") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "WAL") != null);
    }

    // 没有模型：关键词兜底照旧（句子级，一条），并且同样存档。存档文件名是毫秒
    // 时间戳——两次调用隔开，免得同名覆盖。
    util_time.sleepMs(5);
    try std.testing.expect(!llmExtractionPossible(null));
    sessionEndExtraction(&mem, null, &history, null, &aw.writer, null, alloc, io, null, 2048, null);
    try std.testing.expectEqual(@as(usize, 1), countMemories(&mem));
    {
        const ents = try mem.episodic_mem.retrieveRecent(10);
        defer mem.episodic_mem.freeEntries(ents);
        try std.testing.expect(std.mem.indexOf(u8, ents[0].content, "WAL") != null);
        // 句子级：只是那一句决定，不是整条消息。
        try std.testing.expect(std.mem.indexOf(u8, ents[0].content, "天气") == null);
    }
    try std.testing.expectEqual(@as(usize, 2), countArchives(io));
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "Saved 1 memories") != null);

    freeTextHistory(alloc, &history);
}

// ─── 2026-11-27 续批：回归锚点（#18 #19 #20 #21）────────────────────────

pub const TestDb = struct {
    db: database_mod.Database,
    path: []u8,

    pub fn open(alloc: std.mem.Allocator, tag: []const u8) !@This() {
        const path = try alloc.print("{s}/ziv_memops_{s}_{d}.db", .{ util_time.tmpRoot(), tag, util_time.nowMillis() });
        errdefer alloc.free(path);
        var db = try database_mod.Database.init(alloc, path);
        errdefer db.deinit();
        try db.runMigrations();
        return .{ .db = db, .path = path };
    }

    pub fn close(self: *@This(), alloc: std.mem.Allocator) void {
        self.db.deinit();
        _ = fs_ops.deleteFile(self.path);
        alloc.free(self.path);
    }
};

fn fact(content: []const u8, fact_type: extraction_mod.FactType, at: i64) memory_mod.MemoryEntry {
    return factEntry(.{ .content = content, .fact_type = fact_type, .importance = 0.85 }, at);
}

test "extraction windows are contiguous, newest-first, line-aligned and capped (2026-11-27 #19)" {
    const alloc = std.testing.allocator;
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    for (0..40) |i| try aw.writer.print("[user] line-{d:0>2} about topic number {d} in this transcript\n", .{ i, i });
    const text = aw.written();
    try std.testing.expect(text.len > 1000);

    var wins: [16]Window = undefined;
    // 一窗装得下 → 整份一窗。
    try std.testing.expectEqual(@as(usize, 1), extractionWindowsInto(text, text.len, &wins));
    try std.testing.expectEqual(Window{ .start = 0, .end = text.len }, wins[0]);

    // 200 B 一窗：最新的一段排在最前；每窗从一条消息行的开头起、不超过
    // 一窗；首尾相接，合起来是整份转录。
    const n = extractionWindowsInto(text, 200, &wins);
    try std.testing.expect(n > 8 and n < 16);
    try std.testing.expectEqual(text.len, wins[0].end);
    for (wins[0..n], 0..) |win, i| {
        try std.testing.expect(win.end > win.start and win.end - win.start <= 200);
        try std.testing.expectEqual(@as(u8, '['), text[win.start]);
        if (i > 0) try std.testing.expectEqual(wins[i - 1].start, win.end);
    }
    try std.testing.expectEqual(@as(usize, 0), wins[n - 1].start);

    // 缓冲只有 3 格 → 只取最新 3 窗（与上面的前 3 窗逐个相同），更旧的不要。
    var small: [3]Window = undefined;
    try std.testing.expectEqual(@as(usize, 3), extractionWindowsInto(text, 200, &small));
    for (small, 0..) |win, i| try std.testing.expectEqual(wins[i].start, win.start);

    // 一条消息自己就超过一窗：没法按行对齐，起点退到 UTF-8 边界。
    var one: std.Io.Writer.Allocating = .init(alloc);
    defer one.deinit();
    for (0..200) |_| try one.writer.writeAll("汉字内容");
    const giant = one.written();
    const n_one = extractionWindowsInto(giant, 100, &wins);
    try std.testing.expectEqual(@as(usize, 16), n_one); // 2400 B / 100 B，装满缓冲
    for (wins[0..n_one]) |win| try std.testing.expect((giant[win.start] & 0xC0) != 0x80);
    try std.testing.expectEqual(@as(usize, 0), extractionWindowsInto("", 100, &wins));

    // 真实口径：超过 8 窗（≈192K）的长会话只留最新的 8 窗，末尾对齐转录末尾。
    var big: std.Io.Writer.Allocating = .init(alloc);
    defer big.deinit();
    for (0..5000) |i| try big.writer.print("[user] line-{d:0>4} about topic number {d} in this marathon transcript\n", .{ i, i });
    const all = big.written();
    try std.testing.expect(all.len > 3 * EXTRACT_MAX_WINDOWS * EXTRACT_WINDOW_BYTES / 2);
    const kept = extractableTranscript(all);
    try std.testing.expect(kept.len <= EXTRACT_MAX_WINDOWS * EXTRACT_WINDOW_BYTES);
    try std.testing.expect(kept.len >= EXTRACT_MAX_WINDOWS * (EXTRACT_WINDOW_BYTES - 80)); // 每窗按行对齐最多让掉一行
    try std.testing.expectEqual(@as(u8, '['), kept[0]);
    try std.testing.expect(kept.ptr + kept.len == all.ptr + all.len);
    // 短转录整份都在。
    try std.testing.expectEqualStrings("[user] short\n", extractableTranscript("[user] short\n"));
}

test "parseExtractionReply merges several JSON objects, dedupes and survives a stray brace (2026-11-27 #19)" {
    const alloc = std.testing.allocator;
    const reply =
        "{\"facts\":[{\"type\":\"user_preference\",\"content\":\"回复使用中文并且保持简洁\"}," ++
        "{\"type\":\"technical_fact\",\"content\":\"项目使用 Zig 0.17 构建\"}],\"entities\":[{\"name\":\"Zig\",\"type\":\"technology\"}]}\n" ++
        // 第二窗前面带了一句含落单花括号的说明。
        "Here is the next part {see above}\n" ++
        "{\"facts\":[{\"type\":\"technical_fact\",\"content\":\"项目使用 Zig 0.17 构建\"}," ++
        "{\"type\":\"error_solution\",\"content\":\"遇到 database is locked 时把 busy_timeout 调大\"}]," ++
        "\"entities\":[{\"name\":\"Zig\",\"type\":\"technology\"},{\"name\":\"SQLite\",\"type\":\"technology\"}]," ++
        "\"relations\":[{\"from\":\"Zig\",\"to\":\"SQLite\",\"relation\":\"builds with\"},{\"from\":\"Zig\",\"to\":\"SQLite\",\"relation\":\"builds with\"}]}\n" ++
        // 解析不动的段落跳过；字符串里的花括号不影响切分。
        "{\"facts\":[oops]}\n" ++
        "{\"facts\":[{\"type\":\"technical_fact\",\"content\":\"use { } braces\"}]}" ++
        "\n{\"facts\":[{\"type\":\"technical_fact\",\"content\":\"模板里写 {name} 占位符\"}]}";
    var out = try parseExtractionReply(alloc, reply);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 5), out.facts.items.len);
    try std.testing.expectEqualStrings("use { } braces", out.facts.items[3].content);
    try std.testing.expectEqualStrings("模板里写 {name} 占位符", out.facts.items[4].content);
    try std.testing.expectEqual(extraction_mod.FactType.error_solution, out.facts.items[2].fact_type);
    try std.testing.expectEqual(@as(usize, 2), out.entities.items.len);
    try std.testing.expectEqual(@as(usize, 1), out.relations.items.len);

    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "no json at all, sorry"));
    // 没闭合、带引号——那是一个被切断的 JSON，按截断失败（第三轮复审 A-1）。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, "{\"facts\": ["));
}

test "storeFact merges near-verbatim repeats in place and keeps distinct facts apart (2026-11-27 #18)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "dedup");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var idx = FactIndex{ .arena = a };
    const t0 = util_time.nowMillis() - 100_000;
    const t1 = t0 + 100_000;

    // 新增。
    const first = fact("提交前先跑单元测试", .project_context, t0);
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .project, first, &idx));
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    const id = first.id;
    mem.episodic_mem.touch(id);

    // 原句重复（只多一个句号）→ 原地更新：条数不变、id 不变、访问次数保留、
    // 更新时间刷新；正文留归一化后更长的——一样长就取新说法（标点不算信息）。
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .project, fact("提交前先跑单元测试。", .project_context, t1), &idx));
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    var row = mem.findArena(a, id).?;
    try std.testing.expectEqual(@as(u32, 1), row.access_count);
    try std.testing.expectEqual(t1, row.updated_at);
    try std.testing.expectEqual(t0, row.created_at);
    try std.testing.expectEqualStrings("提交前先跑单元测试。", row.content);

    // 同一件事多了细节 → 换成更长的一条。
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .project, fact("提交前先跑单元测试和静态检查", .project_context, t1 + 1), &idx));
    row = mem.findArena(a, id).?;
    try std.testing.expectEqualStrings("提交前先跑单元测试和静态检查", row.content);

    // 否定翻转（只差「不要」）：以新说法为准，仍然只有一条。
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .project, fact("提交前先不要跑单元测试和静态检查", .project_context, t1 + 2), &idx));
    row = mem.findArena(a, id).?;
    try std.testing.expectEqualStrings("提交前先不要跑单元测试和静态检查", row.content);
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    // 翻转之后"学到的日期"是新说法的时间（第二轮审查：此前只改了内存里的
    // 结构体，SQL 不写这一列——行里还是旧日期，"日期晚的为准"就选回旧规矩）。
    try std.testing.expectEqual(t1 + 2, row.created_at);
    {
        // 注入出来的那一行也带新日期。
        const entries = try mem.retrieveTiersArena(a, 1000);
        const block = (try injection_mod.buildMemoryBlock(alloc, entries, 4000)).?;
        defer alloc.free(block.text);
        const dt = util_time.localDateTime(t1 + 2);
        var want: [40]u8 = undefined;
        const tag = try std.mem.print(&want, "[learned {d:0>4}-{d:0>2}-{d:0>2}]", .{ dt.year, dt.month, dt.day });
        try std.testing.expect(std.mem.indexOf(u8, block.text, tag) != null);
    }

    // 改了一个值：不再自动合并（A3 宁漏勿错）——两条都在。
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .project, fact("提交前先跑完整的单元测试和静态检查", .project_context, t1 + 3), &idx));
    try std.testing.expectEqual(@as(usize, 2), mem.episodic_mem.count());

    // 不同事实照旧新增；同一批里跨窗口重复的也能对上（索引跟着本批走）。
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .project, fact("函数 foo 的参数是 bar", .technical_fact, t1), &idx));
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .project, fact("部署脚本统一用 deploy.sh", .technical_fact, t1), &idx));
    // 否定同侧的"多了细节" → 同一件事，留长的一条（否定异侧的包含不合并，
    // 见 fact_dedup 的 I-6 用例）。
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .project, fact("部署脚本统一用 deploy.sh，并写进 Makefile", .technical_fact, t1), &idx));
    try std.testing.expectEqual(@as(usize, 4), mem.episodic_mem.count());
    // 同一句话、不同的事实类型：不是重复。
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .project, fact("部署脚本统一用 deploy.sh，并写进 Makefile", .project_context, t1), &idx));
    try std.testing.expectEqual(@as(usize, 5), mem.episodic_mem.count());

    // 置顶的条目被再次提取出来：还是置顶。
    try std.testing.expect(mem.setPinned(.project, id, true));
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .project, fact("提交前先不要跑单元测试和静态检查!", .project_context, t1 + 4), &idx));
    try std.testing.expect(mem.findArena(a, id).?.pinned);
    try std.testing.expect(try tdb.db.checkIntegrity());
}

test "LLM facts route user_preference to the user tier; keyword fallback stays in the project store (2026-11-27 #21)" {
    const alloc = std.testing.allocator;
    var pdb = try TestDb.open(alloc, "tier_p");
    defer pdb.close(alloc);
    var udb = try TestDb.open(alloc, "tier_u");
    defer udb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer mem.deinit();
    mem.attachUserStore(&udb.db);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // 分层口径。
    try std.testing.expectEqual(memory_mod.Tier.user, factTier(&mem, .user_preference, true));
    try std.testing.expectEqual(memory_mod.Tier.project, factTier(&mem, .technical_fact, true));
    try std.testing.expectEqual(memory_mod.Tier.project, factTier(&mem, .user_preference, false)); // 关键词兜底

    // 模型提取：偏好进用户层，其余进项目层。
    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "回复使用中文，这是跨项目的偏好"), .fact_type = .user_preference, .importance = 0.85 });
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "项目使用 Zig 0.17 构建"), .fact_type = .technical_fact, .importance = 0.85 });
    const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out); // 接管 out 的释放
    try std.testing.expect(counts.stored == 2 and counts.merged == 0 and counts.write_failed == 0);
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    {
        const user_rows = try mem.user_mem.?.retrieveAllArena(a);
        try std.testing.expectEqualStrings("回复使用中文，这是跨项目的偏好", user_rows[0].content);
        const proj_rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqualStrings("项目使用 Zig 0.17 构建", proj_rows[0].content);
    }
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "Saved 2 memories (LLM extraction") != null);

    // 关键词兜底：即使接着了用户层，"不要 / 总是"判出来的偏好也留在项目层。
    var history: std.ArrayList(llm.Message) = .empty;
    try mkText(alloc, &history, .user, "提交时不要带上 dist 目录，这是本项目的约定，换一个项目就不适用了");
    try extractSessionMemories(&mem, null, &history, null, &aw.writer);
    defer freeTextHistory(alloc, &history);
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expectEqual(@as(usize, 2), mem.episodic_mem.count());

    // 没有用户层可去：模型判的偏好也落项目层（旧行为）。
    var solo = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer solo.deinit();
    try std.testing.expectEqual(memory_mod.Tier.project, factTier(&solo, .user_preference, true));
}

test "/memory subcommands: list, search, show, pin, unpin, forget, move between stores (2026-11-27 #20/#21)" {
    const alloc = std.testing.allocator;
    var pdb = try TestDb.open(alloc, "mcmd_p");
    defer pdb.close(alloc);
    var udb = try TestDb.open(alloc, "mcmd_u");
    defer udb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer mem.deinit();
    mem.attachUserStore(&udb.db);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const now = util_time.nowMillis();
    // 前两条 id 的前 4 位十六进制相同（ab01）——前缀 "ab01" 有歧义。
    const id_a: [16]u8 = .{ 0xab, 0x01, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_b: [16]u8 = .{ 0xab, 0x01, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    const id_c: [16]u8 = @splat(0x0c);
    try mem.storeTo(.project, .{ .id = id_a, .mem_type = .user, .name = "回复使用中文", .description = "user_preference", .content = "回复使用中文", .access_count = 2, .created_at = now, .updated_at = now });
    try mem.storeTo(.project, .{ .id = id_b, .mem_type = .project, .name = "数据库用 WAL 模式", .description = "project_context", .content = "数据库用 WAL 模式", .access_count = 0, .created_at = now - 5000, .updated_at = now - 5000 });
    try mem.storeTo(.user, .{ .id = id_c, .mem_type = .project, .name = "部署脚本统一用 deploy.sh", .description = "technical_fact", .content = "部署脚本统一用 deploy.sh", .access_count = 0, .created_at = now - 1000, .updated_at = now - 1000 });

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const run = struct {
        fn f(al: std.mem.Allocator, m: *memory_mod.MemorySystem, w: *std.Io.Writer.Allocating, args: []const u8) ![]const u8 {
            w.writer.end = 0;
            try runMemoryCommand(al, m, 3, &.{}, args, &w.writer, null, null);
            return w.written();
        }
    }.f;

    // 不带参数：状态 + 最近几条 + 子命令提示。
    var out = try run(alloc, &mem, &aw, "");
    for ([_][]const u8{ "injected 3 entries", "project store: 2 entries", "pinned: 0", "user store (shared by all projects): 1 entries", "Subcommands:" }) |s| {
        try std.testing.expect(std.mem.indexOf(u8, out, s) != null);
    }
    // list：最新在前、短 id、层标记；list 1 只出一条。
    out = try run(alloc, &mem, &aw, "list");
    try std.testing.expect(std.mem.indexOf(u8, out, "Memories — newest first (3 of 3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ab011000   P user_preference") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "0c0c0c0c   U technical_fact") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ab012000   P project_context") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ab011000").? < std.mem.indexOf(u8, out, "0c0c0c0c").?);
    try std.testing.expect(std.mem.indexOf(u8, out, "0c0c0c0c").? < std.mem.indexOf(u8, out, "ab012000").?);
    out = try run(alloc, &mem, &aw, "list 1");
    try std.testing.expect(std.mem.indexOf(u8, out, "(1 of 3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "ab012000") == null);
    // search：子串、不分大小写；没命中有提示。
    out = try run(alloc, &mem, &aw, "search wal");
    try std.testing.expect(std.mem.indexOf(u8, out, "ab012000") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "0c0c0c0c") == null);
    out = try run(alloc, &mem, &aw, "search nothing-matches-this");
    try std.testing.expect(std.mem.indexOf(u8, out, "No memory contains") != null);
    out = try run(alloc, &mem, &aw, "search");
    try std.testing.expect(std.mem.indexOf(u8, out, "Usage: /memory search") != null);
    // show：层、类型、来源、带完整日期的创建/更新时间、访问次数。
    out = try run(alloc, &mem, &aw, "show 0C0C");
    for ([_][]const u8{ "user store (shared by all projects)", "type:    project", "origin:  session extraction", "created: 20", "(local)", "access:  0 times", "部署脚本统一用 deploy.sh" }) |s| {
        try std.testing.expect(std.mem.indexOf(u8, out, s) != null);
    }
    // pin / unpin。
    out = try run(alloc, &mem, &aw, "pin ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "Pinned: 回复使用中文") != null);
    try std.testing.expect(mem.findArena(a, id_a).?.pinned);
    try std.testing.expect(!mem.findArena(a, id_b).?.pinned);
    out = try run(alloc, &mem, &aw, "list");
    try std.testing.expect(std.mem.indexOf(u8, out, "ab011000 * P") != null);
    out = try run(alloc, &mem, &aw, "unpin ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "Unpinned: 回复使用中文") != null);
    try std.testing.expect(!mem.findArena(a, id_a).?.pinned);
    // id 解析：歧义、找不到、不是十六进制、缺参数、未知子命令。
    out = try run(alloc, &mem, &aw, "pin ab01");
    try std.testing.expect(std.mem.indexOf(u8, out, "matches more than one") != null);
    try std.testing.expect(!mem.findArena(a, id_a).?.pinned);
    out = try run(alloc, &mem, &aw, "pin ffff");
    try std.testing.expect(std.mem.indexOf(u8, out, "No memory id starts with \"ffff\"") != null);
    out = try run(alloc, &mem, &aw, "pin zzzz");
    try std.testing.expect(std.mem.indexOf(u8, out, "No memory id starts with") != null);
    out = try run(alloc, &mem, &aw, "pin ab");
    try std.testing.expect(std.mem.indexOf(u8, out, "No memory id starts with") != null); // 至少 4 位
    out = try run(alloc, &mem, &aw, "pin");
    try std.testing.expect(std.mem.indexOf(u8, out, "Usage: /memory pin [U|P] <id>") != null);
    out = try run(alloc, &mem, &aw, "frobnicate");
    try std.testing.expect(std.mem.indexOf(u8, out, "Unknown subcommand \"frobnicate\"") != null);
    // 两层之间搬：置顶与访问次数跟着走；已在目标层 / 没有用户层的提示。
    try std.testing.expect(mem.setPinned(.project, id_a, true));
    out = try run(alloc, &mem, &aw, "user ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "Moved to the user store") != null);
    try std.testing.expectEqual(@as(usize, 2), mem.user_mem.?.count());
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    try std.testing.expectEqual(memory_mod.Tier.user, mem.findArena(a, id_a).?.tier);
    try std.testing.expect(mem.findArena(a, id_a).?.pinned);
    try std.testing.expectEqual(@as(u32, 2), mem.findArena(a, id_a).?.access_count);
    out = try run(alloc, &mem, &aw, "user 0c0c");
    try std.testing.expect(std.mem.indexOf(u8, out, "Already in the user store") != null);
    out = try run(alloc, &mem, &aw, "project ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "Moved to the project store") != null);
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expectEqual(memory_mod.Tier.project, mem.findArena(a, id_a).?.tier);
    // forget：删掉、带回显；再删 → 不在了。
    out = try run(alloc, &mem, &aw, "forget ab0120");
    try std.testing.expect(std.mem.indexOf(u8, out, "Forgot (project): 数据库用 WAL 模式") != null);
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
    out = try run(alloc, &mem, &aw, "forget ab0120");
    try std.testing.expect(std.mem.indexOf(u8, out, "No memory id starts with") != null);
    // 两层同 id（跨层查重修复前的存量形状）：完整 id 也歧义，U/P 前缀解得开（B2）。
    try mem.storeTo(.user, .{ .id = id_a, .mem_type = .project, .name = "dup", .description = "project_context", .content = "用户层里与项目层同 id 的一条", .access_count = 0, .created_at = now, .updated_at = now });
    out = try run(alloc, &mem, &aw, "show ab011000000000000000000000000000");
    try std.testing.expect(std.mem.indexOf(u8, out, "matches more than one") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "[U]") != null and std.mem.indexOf(u8, out, "[P]") != null);
    out = try run(alloc, &mem, &aw, "show U ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "matches more than one") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "用户层里与项目层同 id 的一条") != null);
    out = try run(alloc, &mem, &aw, "show P ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "回复使用中文") != null or std.mem.indexOf(u8, out, "Moved") != null);
    // 只给层字母不给 id → 用法提示。
    out = try run(alloc, &mem, &aw, "show U");
    try std.testing.expect(std.mem.indexOf(u8, out, "Usage: /memory show") != null);
    // 清理：把测试用的重复行删掉，后续断言口径回到两层各一条。
    try std.testing.expect(mem.forget(.user, id_a));
    // 没有用户层时 /memory user 给出明确提示，不搬。
    var solo = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer solo.deinit();
    out = try run(alloc, &solo, &aw, "user ab0110");
    try std.testing.expect(std.mem.indexOf(u8, out, "user store is not available") != null);
    out = try run(alloc, &solo, &aw, "");
    try std.testing.expect(std.mem.indexOf(u8, out, "not available") != null);
}

test "decay sweep runs per store; user rows and pinned rows are exempt (2026-11-27 #20/#21)" {
    const alloc = std.testing.allocator;
    var pdb = try TestDb.open(alloc, "decay2_p");
    defer pdb.close(alloc);
    var udb = try TestDb.open(alloc, "decay2_u");
    defer udb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer mem.deinit();
    mem.attachUserStore(&udb.db);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();

    const old = util_time.nowMillis() - 60 * 24 * 3600 * 1000;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var id: [16]u8 = @splat(0);
        id[15] = @intCast(i + 1);
        try mem.storeTo(.project, .{ .id = id, .mem_type = .project, .name = "stale", .description = "", .content = "a stale project fact", .access_count = 0, .created_at = old, .updated_at = old });
    }
    // 用户层：6 条过期的非 user 类（搬过去的技术事实）、2 条过期的 user 类、1 条过期的置顶。
    while (i < 16) : (i += 1) {
        var id: [16]u8 = @splat(0);
        id[15] = @intCast(i + 1);
        try mem.storeTo(.user, .{ .id = id, .mem_type = .project, .name = "stale", .description = "technical_fact", .content = "a stale technical fact in the user store", .access_count = 0, .created_at = old, .updated_at = old });
    }
    while (i < 18) : (i += 1) {
        var id: [16]u8 = @splat(0);
        id[15] = @intCast(i + 1);
        try mem.storeTo(.user, .{ .id = id, .mem_type = .user, .name = "pref", .description = "user_preference", .content = "a durable preference in the user store", .access_count = 0, .created_at = old, .updated_at = old });
    }
    const pin_id: [16]u8 = @splat(0);
    var pinned_id = pin_id;
    pinned_id[15] = 40;
    try mem.storeTo(.user, .{ .id = pinned_id, .mem_type = .project, .name = "pinned", .description = "technical_fact", .content = "a pinned technical fact that must never decay", .access_count = 0, .created_at = old, .updated_at = old, .pinned = true });

    var dc = MemoryDecayCtx{ .mem = &mem };
    dc.injected = true;
    try memoryDecayTask(@ptrCast(&dc));
    // 项目层 10 → 7；用户层 6 条候选清 2 → 4 + 2 条 user + 1 条置顶 = 7。
    try std.testing.expectEqual(@as(usize, 7), mem.episodic_mem.count());
    try std.testing.expectEqual(@as(usize, 7), mem.user_mem.?.count());
    try std.testing.expect(mem.findArena(a, pinned_id) != null);
    try std.testing.expect(mem.findArena(a, pinned_id).?.pinned);
    try std.testing.expect(try pdb.db.checkIntegrity());
    try std.testing.expect(try udb.db.checkIntegrity());
}

test "truncated replies: salvage the facts array, or fail — never a silent empty success (2026-11-27 A2)" {
    const alloc = std.testing.allocator;
    // ① facts 段完整、relations 被截断：抢救出 facts，成功（部分结果）。
    const cut_relations =
        "Here is the extraction:\n" ++
        "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}," ++
        "{\"type\":\"technical_fact\",\"content\":\"缓存目录放在 .ziv-cache 下且已加入忽略清单\"}]," ++
        "\"entities\":[{\"name\":\"Zig\",\"type\":\"technology\"}],\"relations\":[{\"from\":\"Zig\",\"to\":\"cach";
    var out = try parseExtractionReply(alloc, cut_relations);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.facts.items.len);
    try std.testing.expectEqualStrings("决定采用增量构建方案并缓存全部编译产物", out.facts.items[0].content);
    try std.testing.expectEqual(@as(usize, 0), out.relations.items.len);

    // ② facts 数组本身被截断：一个事实都拼不出来 → 报错（留档重提 / 退兜底），
    //    而不是"成功、0 条"。尾段是带引号的没闭合 JSON——即便没有截断标记
    //    （后端没报 length），也按截断失败（第三轮复审 A-1：让"截断被当成功"
    //    复活的那条路）。
    const cut_facts =
        "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产";
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, cut_facts));

    // ③ 正文里落单的花括号 + 后面真正的对象：从落单处起做抢救——对象里的
    //    facts 仍能拿到。
    const stray =
        "Use { for objects\n" ++
        "{\"facts\":[{\"type\":\"user_preference\",\"content\":\"回复统一使用中文并且代码注释也用中文\"}]}";
    var out3 = try parseExtractionReply(alloc, stray);
    defer out3.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), out3.facts.items.len);

    // ④ 模型合法地回"没有值得记的事实"：成功、0 条（不是错误）。
    var out4 = try parseExtractionReply(alloc, "{\"facts\":[],\"entities\":[],\"relations\":[]}");
    defer out4.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), out4.facts.items.len);
}

test "multi-window replies: a truncated window never swallows the windows after it (复审 I-7 / K-1)" {
    const alloc = std.testing.allocator;
    const w_old = "{\"facts\":[{\"type\":\"technical_fact\",\"content\":\"I7-OLD 缓存目录放在 .ziv-cache 下且已加入忽略清单\"}],\"entities\":[],\"relations\":[]}\n";
    const w_new_cut = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"I7-NEW-CUT 决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[{\"name\":\"Zig\",\"type\":\"technology\"}],\"relatio";
    // 截断切在 facts 数组**里面**：一个事实都拼不出来。
    const w_new_facts_cut = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"I7-GONE 决定采用增量构建方案并缓存全部编译";
    const w_new_ok = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"I7-NEW-OK 决定改用静态链接以缩小二进制体积\"}],\"entities\":[],\"relations\":[]}\n";

    const has = struct {
        fn f(r: LlmExtraction, tag: []const u8) bool {
            for (r.facts.items) |fact_| if (std.mem.indexOf(u8, fact_.content, tag) != null) return true;
            return false;
        }
    }.f;

    // (a) 最新窗被截断（facts 完整）+ 旧窗完整：**两窗**的事实都在。拼接顺序
    //     是"最新在前"，所以截断窗在旧窗**之前**。修复前整份文本一起过迭代器：
    //     停在截断窗没闭合的 `{` 上，抢救只认第一个 facts 数组（截断窗自己
    //     的），其后的旧窗全被吞掉——还打印"已完成并入库"。
    {
        const reply = w_new_cut ++ TRUNCATED_MARK ++ w_old ++ WINDOW_END_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), r.facts.items.len);
        try std.testing.expect(has(r, "I7-NEW-CUT"));
        try std.testing.expect(has(r, "I7-OLD"));
    }
    // (b) 三窗：最新完整、中间截断、最旧完整——截断窗前后的窗都不少。
    {
        const reply = w_new_ok ++ WINDOW_END_MARK ++ w_new_cut ++ TRUNCATED_MARK ++ w_old ++ WINDOW_END_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 3), r.facts.items.len);
        try std.testing.expect(has(r, "I7-NEW-OK") and has(r, "I7-NEW-CUT") and has(r, "I7-OLD"));
    }
    // (c) 截断切在 facts 数组里、抢救不出：**整份失败** ExtractTruncated——
    //     这一窗的事实确定丢了，不拿其它窗的部分结果冒充"已完成"（存档留着
    //     重提 / 退兜底，与延迟档"任一窗失败整份失败"同一口径）。截断窗在
    //     最前、在中间、在最后都一样；它前面有完整窗也一样（两窗不挨着标记
    //     分不清的写法我第一版就是这么错的——完整的窗被算进"已处理"）。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_new_facts_cut ++ TRUNCATED_MARK ++ w_old ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_new_ok ++ WINDOW_END_MARK ++ w_new_facts_cut ++ TRUNCATED_MARK ++ w_old ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_new_ok ++ WINDOW_END_MARK ++ w_new_facts_cut ++ TRUNCATED_MARK));
    // (d) 完整窗在前、截断窗在最后（facts 完整）：抢救不被"已有事实"门控，
    //     截断窗的 facts 也并入（修复前 out.facts.len > 0 就跳过抢救）。
    {
        const reply = w_new_ok ++ WINDOW_END_MARK ++ w_new_cut ++ TRUNCATED_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), r.facts.items.len);
        try std.testing.expect(has(r, "I7-NEW-OK") and has(r, "I7-NEW-CUT"));
    }
    // (e) 后端没报 max_tokens（所以是 WINDOW_END_MARK）但正文其实切在 facts
    //     里：尾段是没闭合的 JSON → 同样整份失败（ExtractTruncated），不能当
    //     "这一窗没有内容"放过去。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_new_facts_cut ++ WINDOW_END_MARK ++ w_old ++ WINDOW_END_MARK));
    // (e2) 坏段是落单的花括号（没有引号、不是 JSON）：这一窗跳过，**后面的窗
    //     不再被它吞掉**——窗边界是显式标记，不依赖后端如实报截断。
    {
        const reply = "Use { for objects" ++ WINDOW_END_MARK ++ w_old ++ WINDOW_END_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
        try std.testing.expect(has(r, "I7-OLD"));
        try std.testing.expectEqual(@as(usize, 1), r.skipped_windows);
    }
    // (f) 旧版本写下的 .reply（没有任何标记）：整份当一窗，照旧逐段合并。
    {
        var r = try parseExtractionReply(alloc, w_new_ok ++ w_old);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 2), r.facts.items.len);
    }
}

test "B1 cross-tier dedupe: a preference already in the project store is updated there, not duplicated into the user tier" {
    const alloc = std.testing.allocator;
    var pdb = try TestDb.open(alloc, "x1_p");
    defer pdb.close(alloc);
    var udb = try TestDb.open(alloc, "x1_u");
    defer udb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &pdb.db);
    defer mem.deinit();
    mem.attachUserStore(&udb.db);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const now = util_time.nowMillis();
    // 升级前的存量形状：偏好全在项目库（type=user, description=user_preference）。
    const legacy_id = injection_mod.memoryId("提交之前总是要先运行完整的测试套件", "user_preference");
    try mem.storeTo(.project, .{ .id = legacy_id, .mem_type = .user, .name = "提交之前总是要先运行完整的测试套件", .description = "user_preference", .content = "提交之前总是要先运行完整的测试套件", .access_count = 0, .created_at = now - 5000, .updated_at = now - 5000 });
    const old_id = legacy_id;
    const old_created = now - 5000;

    // 模型再提取出同一句 → 路由到用户层 → 用户层没有 → 回项目层找到 → 原地更新那一条。
    var idx = FactIndex{ .arena = a };
    const outcome = try storeFact(&mem, .user, fact("提交之前总是要先运行完整的测试套件", .user_preference, now), &idx);
    try std.testing.expectEqual(FactOutcome.merged, outcome);
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count()); // 没有在用户层多出一份
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count()); // 项目层仍是那一条
    const row = mem.findArena(a, old_id).?;
    try std.testing.expectEqual(old_id, row.id);           // id 不变
    try std.testing.expectEqual(old_created, row.created_at); // 创建时间不变
    try std.testing.expectEqual(now, row.updated_at);       // 更新时间刷新

    // 裁定是粘的：这条一直在项目层，再次提取（标点不同）仍命中项目层那一条。
    var idx2 = FactIndex{ .arena = a };
    try std.testing.expectEqual(FactOutcome.merged, try storeFact(&mem, .user, fact("提交之前总是要先运行完整的测试套件。", .user_preference, now + 1), &idx2));
    try std.testing.expectEqual(@as(usize, 0), mem.user_mem.?.count());
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());

    // 对照：用户层确实没有、项目层也没有的新偏好 → 进用户层。
    var idx3 = FactIndex{ .arena = a };
    try std.testing.expectEqual(FactOutcome.inserted, try storeFact(&mem, .user, fact("回复统一使用英文方便粘贴到工单里", .user_preference, now), &idx3));
    try std.testing.expectEqual(@as(usize, 1), mem.user_mem.?.count());
    try std.testing.expectEqual(@as(usize, 1), mem.episodic_mem.count());
}

test "a truncated reply keeps its complete facts; only an unsalvageable truncation fails (复审 I-1)" {
    const alloc = std.testing.allocator;
    // 网关如实报了 max_tokens（文本末尾带截断标记）、facts 段完整。
    const facts_ok_cut_tail = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"I1-FACT 决定采用增量构建并缓存全部编译产物\"}]," ++
        "\"entities\":[],\"relations\":[{\"from\":\"Zig\",\"to\":\"cac";
    var r = try parseExtractionReply(alloc, facts_ok_cut_tail ++ TRUNCATED_MARK);
    defer r.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    try std.testing.expectEqualStrings("I1-FACT 决定采用增量构建并缓存全部编译产物", r.facts.items[0].content);

    // facts 数组自己被切、救不出来 + 截断标记 → ExtractTruncated（不是 ExtractNoJson）。
    const facts_cut = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"I1-FACT 决定采用增量";
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, facts_cut ++ TRUNCATED_MARK));

    // 模型合法地回了空 facts，后面的 entities 段被切（带标记）：未闭合尾段里
    // 抢救出的是**完整的空数组**——这一窗已处理，0 条事实不是失败（模型在说
    // "没有值得记的"）。哪怕同一份回复里别的窗有事实，这一窗也不拖垮整份。
    var r3 = try parseExtractionReply(alloc, "{\"facts\":[],\"entities\":[{\"name\":\"Z" ++ TRUNCATED_MARK);
    defer r3.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), r3.facts.items.len);
    var r4 = try parseExtractionReply(alloc, facts_ok_cut_tail ++ TRUNCATED_MARK ++ "{\"facts\":[],\"entities\":[{\"name\":\"Z" ++ TRUNCATED_MARK);
    defer r4.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), r4.facts.items.len);

    // 标记前一个对象都没有（只有一句开场白就被切了）→ 这窗的事实全丢，失败。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, "Here is the extraction:\n" ++ TRUNCATED_MARK));
}

test "facts are stored in conversation order: windows oldest-first, in-window as listed (复审 I-5 / 第三轮 A-3)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    const add = struct {
        fn f(al: std.mem.Allocator, out: *LlmExtraction, text: []const u8) !void {
            try out.facts.append(al, .{ .content = try al.dupe(u8, text), .fact_type = .project_context, .importance = 0.85 });
        }
    }.f;
    const rowsText = struct {
        fn f(al: std.mem.Allocator, mem: *memory_mod.MemorySystem, needle: []const u8) !bool {
            const rows = try mem.episodic_mem.retrieveAllArena(al);
            for (rows) |r| if (std.mem.indexOf(u8, r.content, needle) != null) return true;
            return false;
        }
    }.f;

    // ① 单窗（绝大多数会话）：模型按对话顺序列出——先「跑测试」、后改口「不要
    //    跑」。块内正序入库 → 新说法后处理、翻转旧的。
    //    此前的逆序遍历把块内也倒了过来：旧的「跑测试」后处理，库里留的是旧
    //    说法（pty 实测：模型在一窗里列出新旧两条，库里最后是「提交前跑单元测试」）。
    {
        var tdb = try TestDb.open(alloc, "ord1");
        defer tdb.close(alloc);
        var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
        defer mem.deinit();
        var out = LlmExtraction{};
        try add(alloc, &out, "提交前跑单元测试");
        try add(alloc, &out, "提交前不要跑单元测试");
        try out.windows.append(alloc, .{ .start = 0, .end = 2 });
        const c = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), c.stored); // 旧说法先入库
        try std.testing.expectEqual(@as(usize, 1), c.merged); // 新说法命中它、翻转
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("提交前不要跑单元测试", rows[0].content);
    }
    // ② 多窗：拼接是"最新在前"——窗 0 一条，窗 1（旧）含新旧两条。窗块逆序、
    //    块内正序：时间顺序恢复。
    {
        var tdb = try TestDb.open(alloc, "ord2");
        defer tdb.close(alloc);
        var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
        defer mem.deinit();
        var out = LlmExtraction{};
        try add(alloc, &out, "决定改用静态链接以缩小二进制体积"); // 窗 0（最新）
        try add(alloc, &out, "提交前跑单元测试"); // 窗 1（旧）
        try add(alloc, &out, "提交前不要跑单元测试");
        try out.windows.append(alloc, .{ .start = 0, .end = 1 });
        try out.windows.append(alloc, .{ .start = 1, .end = 3 });
        _ = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        try std.testing.expect(try rowsText(a, &mem, "决定改用静态链接"));
        try std.testing.expect(try rowsText(a, &mem, "提交前不要跑单元测试"));
    }
    // ③ 不带窗信息的批：整批当一窗、正序。
    {
        var tdb = try TestDb.open(alloc, "ord3");
        defer tdb.close(alloc);
        var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
        defer mem.deinit();
        var out = LlmExtraction{};
        try add(alloc, &out, "提交前跑单元测试");
        try add(alloc, &out, "提交前不要跑单元测试");
        _ = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("提交前不要跑单元测试", rows[0].content);
    }
    // ④ 已知上限（钉住现状）：模型不听提示词、把新的列在前面 → 后处理的旧说法
    //    胜出。词面上管不了模型列出的顺序；提示词要求按对话顺序列。
    {
        var tdb = try TestDb.open(alloc, "ord4");
        defer tdb.close(alloc);
        var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
        defer mem.deinit();
        var out = LlmExtraction{};
        try add(alloc, &out, "提交前不要跑单元测试");
        try add(alloc, &out, "提交前跑单元测试");
        _ = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("提交前跑单元测试", rows[0].content);
    }
}

// ─── 复审 K / N（2026-11-28）：延迟提取的重试链 + 关键词兜底 ────────────

/// 延迟提取的测试夹具：把 cwd 与锚点挪进临时目录（存档目录是锚点相对路径），
/// 开一个记忆库；close() 还原并清理。
const PendingFixture = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    saved: []u8,
    scratch: []u8,
    tdb: TestDb,
    mem: memory_mod.MemorySystem,
    aw: std.Io.Writer.Allocating,

    /// 原地初始化（`self` 之后不能再按值搬动：mem 持有 &self.tdb.db）。
    /// 用法：`var fx: PendingFixture = undefined; try fx.open(...); defer fx.close();`
    fn open(self: *@This(), alloc: std.mem.Allocator, io: std.Io, tag: []const u8) !void {
        resetPendingGlobalsForTest(); // 进程级的闸 / 计数 / 暂停：测试之间复位
        var saved_buf: [std.fs.max_path_bytes]u8 = undefined;
        const saved_len = try std.process.currentPath(io, &saved_buf);
        const saved = try alloc.dupe(u8, saved_buf[0..saved_len]);
        errdefer alloc.free(saved);
        const scratch = try alloc.print("{s}/ziv_pending_{s}_{d}", .{ util_time.tmpRoot(), tag, util_time.nowMillis() });
        errdefer alloc.free(scratch);
        try std.Io.Dir.cwd().createDirPath(io, scratch);
        errdefer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
        try std.process.setCurrentPath(io, scratch);
        zivroot.init(io);
        var restored = false;
        errdefer {
            if (!restored) {
                std.process.setCurrentPath(io, saved) catch {};
                zivroot.init(io);
            }
        }
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        try std.Io.Dir.cwd().createDirPath(io, pendingDir(&buf));
        const tdb = try TestDb.open(alloc, tag);
        self.* = .{ .alloc = alloc, .io = io, .saved = saved, .scratch = scratch, .tdb = tdb, .mem = undefined, .aw = .init(alloc) };
        self.mem = memory_mod.MemorySystem.init(alloc, &self.tdb.db);
        restored = true;
    }

    fn close(self: *@This()) void {
        self.aw.deinit();
        self.mem.deinit();
        self.tdb.close(self.alloc);
        std.process.setCurrentPath(self.io, self.saved) catch {};
        zivroot.init(self.io);
        std.Io.Dir.cwd().deleteTree(self.io, self.scratch) catch {};
        self.alloc.free(self.scratch);
        self.alloc.free(self.saved);
    }

    /// 屏幕上出现过的文字（去掉 ANSI 序列）。
    fn seen(self: *@This(), alloc: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(alloc);
        const raw = self.aw.written();
        var i: usize = 0;
        while (i < raw.len) {
            if (raw[i] == 0x1b) {
                while (i < raw.len and !std.ascii.isAlphabetic(raw[i])) i += 1;
                i += 1;
                continue;
            }
            try out.append(alloc, raw[i]);
            i += 1;
        }
        return out.toOwnedSlice(alloc);
    }
};

const PENDING_TRANSCRIPT = "[user] 我们决定使用 sqlite WAL 模式，数据库文件是 /data/app.db，不要改成 delete 模式。" ++
    " 另外聊了一些不构成记忆的细节，比如今天的天气、午饭吃了什么、测试跑了几遍、终端的字体颜色，这些都不需要记住。\n";
const PENDING_OLD_STEM = "1700000000000";
const PENDING_NEW_STEM = "1700000000001";

fn pendingPut(io: std.Io, name: []const u8, data: []const u8) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/{s}", .{ pendingDir(&dir_buf), name });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
}

fn pendingRead(alloc: std.mem.Allocator, io: std.Io, name: []const u8) ![]u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/{s}", .{ pendingDir(&dir_buf), name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(4096));
}

/// 存档目录里的文件名，排序后用空格连起来（断言用）。
fn pendingListing(alloc: std.mem.Allocator, io: std.Io) ![]u8 {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&dir_buf), PENDING_OPEN);
    defer dir.close(io);
    var names: std.ArrayList([]u8) = .empty;
    defer {
        for (names.items) |n| alloc.free(n);
        names.deinit(alloc);
    }
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        try names.append(alloc, try alloc.dupe(u8, e.name));
    }
    const ByName = struct {
        fn lessThan(_: void, a: []u8, b: []u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    };
    std.sort.pdq([]u8, names.items, {}, ByName.lessThan);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    for (names.items, 0..) |n, i| {
        if (i > 0) try out.append(alloc, ' ');
        try out.appendSlice(alloc, n);
    }
    return out.toOwnedSlice(alloc);
}

fn pendingStemName(stem: []const u8, ext: []const u8, buf: []u8) []const u8 {
    return std.mem.print(buf, "{s}{s}", .{ stem, ext }) catch unreachable;
}

test "pending collect: an unparseable reply is dropped so the model is asked again; the third strike falls back to keywords (复审 K-2 / N-c)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "k2");
    defer fx.close();
    var b: [64]u8 = undefined;
    const garbage = "I would rather not produce JSON today, sorry.\n";

    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", garbage);

    // 第 1 次：解析失败 → .fails = 1，**.reply 当场删掉**（spawn 见 .reply 就不
    // 重提——留着它，模型总共只会被问一次），.txt 留着。
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".fails " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    const fails1 = try pendingRead(alloc, io, pendingStemName(PENDING_OLD_STEM, ".fails", &b));
    defer alloc.free(fails1);
    try std.testing.expectEqualStrings("1", fails1);
    try std.testing.expectEqual(@as(usize, 0), countMemories(&fx.mem));

    // 第 2 次：模型重提，又是一份解析不了的 → .fails = 2，同样删 .reply。
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", garbage);
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    const fails2 = try pendingRead(alloc, io, pendingStemName(PENDING_OLD_STEM, ".fails", &b));
    defer alloc.free(fails2);
    try std.testing.expectEqualStrings("2", fails2);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".fails " ++ PENDING_OLD_STEM ++ ".txt", files);
    }

    // 第 3 次：放弃。转录还在 → 关键词兜底入库（不需要模型），这份存档的
    // 文件全清，给一次可见提示。
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", garbage);
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
    const ents = try fx.mem.episodic_mem.retrieveRecent(10);
    defer fx.mem.episodic_mem.freeEntries(ents);
    try std.testing.expect(std.mem.indexOf(u8, ents[0].content, "WAL") != null);
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "连续 3 次拿到没法用的回复（解析失败 / 空回复）") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "关键词兜底入库 1 条") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "已完成并入库") == null);
    try std.testing.expect(try fx.tdb.db.checkIntegrity());
}

test "pending collect: a .reply that another window already ingested is not a strike (2026-12-15)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "nf");
    defer fx.close();

    // 另一个窗口刚入库并删掉了 .reply：这里只剩转录。直接走摄取（列出之后、
    // 读之前文件没了的那个窗口）。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    var pdir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdir_buf), PENDING_OPEN);
    defer dir.close(io);
    ingestPendingReply(&fx.mem, null, null, &fx.aw.writer, alloc, io, dir, PENDING_OLD_STEM);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        // 没有 .fails（不计振）、转录留着（下次照常处理）。
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".txt", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    if (std.mem.indexOf(u8, out, "没法用的回复") != null) {
        std.debug.print("a missing .reply was reported as an unparseable reply:\n{s}\n", .{out});
        return error.TestUnexpectedResult;
    }
    try std.testing.expectEqual(@as(usize, 0), countMemories(&fx.mem));
}

test "pending collect: a worker gave-up marker gets the keyword fallback; the notice names the cause (复审 N-c)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "gaveup");
    defer fx.close();

    // worker 走完退避表放弃：标记里记着原因。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".gaveup", "transport");
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "网关 / 传输连续 8 次失败") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "关键词兜底入库 1 条") != null);

    // 同一句话再放弃一次（标记写的是回复没法用）：兜底跑到的是"已在库里"。
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".gaveup", "unusable_reply");
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    const out2 = try fx.seen(alloc);
    defer alloc.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "连续 3 次拿到没法用的回复（空回复）") != null);
    try std.testing.expect(std.mem.indexOf(u8, out2, "没有发现新事实（1 条已在库里）") != null);
    try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
}

test "pending collect: write failures back off, stay bounded and end with an honest notice (复审 N-d / 第三轮 I-1、I-3)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "wfails");
    defer fx.close();
    var b: [64]u8 = undefined;
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);
    const wf = PENDING_OLD_STEM ++ ".wfails";
    // 库只读：每条事实都写不进。
    try fx.tdb.db.exec("PRAGMA query_only = ON");
    defer fx.tdb.db.exec("PRAGMA query_only = OFF") catch {};

    // 每一轮：.reply 留着重试入库（不重提模型），计一轮 .wfails 并排好下一次
    // 可试的时间。上一轮到下一轮之间隔着退避表里的时间——这里每轮之前把
    // "下次可试"拨到过去。
    var round: usize = 1;
    while (round <= WRITE_RETRY_DELAYS_MS.len) : (round += 1) {
        if (round > 1) try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{round - 1}));
        fx.aw.writer.end = 0;
        collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
        {
            const files = try pendingListing(alloc, io);
            defer alloc.free(files);
            try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".reply " ++ PENDING_OLD_STEM ++ ".txt " ++ PENDING_OLD_STEM ++ ".wfails", files);
        }
        const fc = try pendingRead(alloc, io, wf);
        defer alloc.free(fc);
        const want: []const u8 = try std.mem.print(&b, "{d} ", .{round});
        try std.testing.expect(std.mem.startsWith(u8, fc, want));
        const out = try fx.seen(alloc);
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "已完成并入库") == null); // 写了一半不能报完成
        try std.testing.expect(std.mem.indexOf(u8, out, "没写进记忆库") != null); // 如实说有几条没进去
    }
    // 退避期内不碰这一份：计数不变、不再重复写库。
    try pendingPut(io, wf, try std.mem.print(&b, "{d} {d}", .{ WRITE_RETRY_DELAYS_MS.len, util_time.nowMillis() + 3_600_000 }));
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const fc = try pendingRead(alloc, io, wf);
        defer alloc.free(fc);
        // 文件还在、内容没变（仍是上面写进去的"<轮次> <未来时间>"）。
        try std.testing.expect(std.mem.startsWith(u8, fc, try std.mem.print(&b, "{d} ", .{WRITE_RETRY_DELAYS_MS.len})));
    }
    // 走完退避表：放弃这几条，已入库的保留（这里一条都没入库），如实提示。
    try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{WRITE_RETRY_DELAYS_MS.len}));
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "始终没能写入记忆库") != null);
    // 零入库时提示不能说"其余已入库"（第五轮复审 🟡-2）。
    try std.testing.expect(std.mem.indexOf(u8, out, "本次没有事实入库") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "其余已入库") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "已入库的") == null);
    try std.testing.expect(!pending_suspended.load(.acquire)); // 计数都落了盘
}

test "pending eligibility: a reply awaiting ingest, a gave-up marker and an unexpired backoff all hold the archive (复审 K-3)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "elig");
    defer fx.close();
    var b: [64]u8 = undefined;
    for ([_][]const u8{ "1700000000001", "1700000000002", "1700000000003", "1700000000004" }) |stem| {
        try pendingPut(io, pendingStemName(stem, ".txt", &b), PENDING_TRANSCRIPT);
    }
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&dir_buf), PENDING_OPEN);
    defer dir.close(io);
    var pick_buf: [PENDING_NAME_MAX]u8 = undefined;

    // 按旧 → 新提（第五轮复审 I-2：回复按会话先后产生，入库"后处理者胜"才对）。
    try std.testing.expectEqualStrings("1700000000001.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
    // 最旧的 …001 在暂缓期（上次网关失败后排到了 60 秒后）→ 往新的方向选 …002。
    try pendingPut(io, "1700000000001.retry", try std.mem.print(&b, "1 {d}", .{util_time.nowMillis() + 60_000}));
    try std.testing.expectEqualStrings("1700000000002.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
    // …002 的 .reply 还没入库（不重提）→ 选 …003。
    try pendingPut(io, "1700000000002.reply", "{}");
    try std.testing.expectEqualStrings("1700000000003.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
    // …003 已放弃（等主线程收尾）→ 选 …004。
    try pendingPut(io, "1700000000003.gaveup", "unusable_reply");
    try std.testing.expectEqualStrings("1700000000004.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
    // 暂缓到期 → …001 重新可提（它最旧，排第一）。
    try pendingPut(io, "1700000000001.retry", "1 0");
    try std.testing.expectEqualStrings("1700000000001.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
    // 暂缓文件读不出 / 解析不动 → 当作不在暂缓期（多试一次好过永远不提）。
    try pendingPut(io, "1700000000001.retry", "");
    try std.testing.expectEqualStrings("1700000000001.txt", pickPendingArchive(dir, io, alloc, &pick_buf).?);
}

test "pending worker notes: transport failures back off without striking and give up only after the schedule (复审 K-3)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "notes");
    defer fx.close();
    var b: [64]u8 = undefined;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&dir_buf), PENDING_OPEN);
    defer dir.close(io);

    // 网关不通：不计振（没有 .fails），排 60 秒后再试。
    const t0 = util_time.nowMillis();
    try std.testing.expect(notePendingDeferred(dir, io, alloc, PENDING_OLD_STEM, "ConnectionRefused", ""));
    {
        const fc = try pendingRead(alloc, io, pendingStemName(PENDING_OLD_STEM, ".retry", &b));
        defer alloc.free(fc);
        const st = parseRetryState(fc) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(u64, 1), st.count);
        try std.testing.expect(st.not_before >= t0 + RETRY_DELAYS_MS[0] and st.not_before <= util_time.nowMillis() + RETRY_DELAYS_MS[0]);
    }
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expect(std.mem.indexOf(u8, files, ".fails") == null);
        try std.testing.expect(std.mem.indexOf(u8, files, PENDING_OLD_STEM ++ ".retry") != null);
    }
    // 退避表走到头又失败 → 放弃：写标记（记原因）、清暂缓、.txt 留给主线程兜底。
    try pendingPut(io, PENDING_OLD_STEM ++ ".retry", try std.mem.print(&b, "{d} 0", .{RETRY_DELAYS_MS.len}));
    try std.testing.expect(notePendingDeferred(dir, io, alloc, PENDING_OLD_STEM, "RateLimit", "openai: status=429"));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".gaveup " ++ PENDING_OLD_STEM ++ ".txt " ++ PENDING_NEW_STEM ++ ".txt", files);
    }
    const code = try pendingRead(alloc, io, pendingStemName(PENDING_OLD_STEM, ".gaveup", &b));
    defer alloc.free(code);
    try std.testing.expectEqualStrings("transport", code);

    // 回复没法用是确定性失败：计振，第 3 次放弃。
    try std.testing.expect(notePendingUnusableReply(dir, io, alloc, PENDING_NEW_STEM));
    try std.testing.expect(notePendingUnusableReply(dir, io, alloc, PENDING_NEW_STEM));
    const fc = try pendingRead(alloc, io, pendingStemName(PENDING_NEW_STEM, ".fails", &b));
    defer alloc.free(fc);
    try std.testing.expectEqualStrings("2", fc);
    try std.testing.expect(notePendingUnusableReply(dir, io, alloc, PENDING_NEW_STEM));
    const code2 = try pendingRead(alloc, io, pendingStemName(PENDING_NEW_STEM, ".gaveup", &b));
    defer alloc.free(code2);
    try std.testing.expectEqualStrings("unusable_reply", code2);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".gaveup " ++ PENDING_OLD_STEM ++ ".txt " ++ PENDING_NEW_STEM ++ ".gaveup " ++ PENDING_NEW_STEM ++ ".txt", files);
    }

    // 分类口径：只有"模型回了、回复没法用"计振；网关 / 超时 / 写盘都不计。
    try std.testing.expect(isUnusableReply(error.ExtractEmptyReply));
    try std.testing.expect(!isUnusableReply(error.ExtractTruncated));
    try std.testing.expect(!isUnusableReply(error.ServerError));
    try std.testing.expect(!isUnusableReply(error.RateLimit));
    try std.testing.expect(!isUnusableReply(error.ConnectionRefused));
    // .retry 的内容格式。
    try std.testing.expectEqual(@as(?RetryState, .{ .count = 3, .not_before = 42 }), parseRetryState("3 42\n"));
    try std.testing.expect(parseRetryState("") == null);
    try std.testing.expect(parseRetryState("abc") == null);
}

test "pending collect ingests the oldest reply first and clears every sidecar on success (复审 N-g)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "order");
    defer fx.close();
    var b: [64]u8 = undefined;
    const older = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"提交 dist 目录\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    const newer = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"不要提交 dist 目录\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    for ([_][]const u8{ PENDING_OLD_STEM, PENDING_NEW_STEM }) |stem| try pendingPut(io, pendingStemName(stem, ".txt", &b), PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".reply", newer);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", older);
    try pendingPut(io, PENDING_OLD_STEM ++ ".fails", "2");
    try pendingPut(io, PENDING_NEW_STEM ++ ".retry", "3 0");

    // 一次收一份，最旧的先入库。
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_NEW_STEM ++ ".reply " ++ PENDING_NEW_STEM ++ ".retry " ++ PENDING_NEW_STEM ++ ".txt", files);
    }
    {
        const a = arena.allocator();
        const rows = try fx.mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("提交 dist 目录", rows[0].content);
    }
    // 新会话的说法后入库 → 推翻旧说法。目录迭代的顺序与此无关。
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    {
        const a = arena.allocator();
        const rows = try fx.mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("不要提交 dist 目录", rows[0].content);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "已完成并入库") != null);
}

test "pending worker on the real spawn path: a transport failure is recorded as backoff, not a strike (复审 K-3)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "worker");
    defer fx.close();

    // 上面的测试直接调 notePendingDeferred，传的是裸 stem。真路径上 stem 由
    // spawnPendingExtraction 算出来交给 worker——那里曾算成整条路径，附带
    // 文件名放不进小缓冲，暂缓文件静默写不出（单测全绿、端到端才现形）。
    // 这个测试走真的 spawn → 分离线程 → worker → 落盘。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    const walloc = std.heap.smp_allocator; // worker 线程与主线程共用，要线程安全
    const cfg = BackgroundLlmConfig{
        .backend = .openai,
        .model = try walloc.dupe(u8, "gpt-test"),
        .api_key = try walloc.dupe(u8, "test-key"),
        .base_url = try walloc.dupe(u8, "http://127.0.0.1:1/v1"), // 没有监听：连接被拒
        .ollama_host = try walloc.dupe(u8, "http://localhost:11434"),
    };
    try std.testing.expect(!pending_worker_busy.load(.acquire));
    const calls0 = pending_llm_calls.load(.monotonic);
    spawnPendingExtraction(cfg, walloc, io); // 接管 cfg
    var waited: usize = 0;
    while (pending_worker_busy.load(.acquire) and waited < 400) : (waited += 1) util_time.sleepMs(25);
    try std.testing.expect(!pending_worker_busy.load(.acquire)); // worker 收尾，闸门放行
    try std.testing.expectEqual(calls0 + 1, pending_llm_calls.load(.monotonic)); // 付了一次模型调用

    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".retry " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    var b: [64]u8 = undefined;
    const fc = try pendingRead(alloc, io, pendingStemName(PENDING_OLD_STEM, ".retry", &b));
    defer alloc.free(fc);
    const st = parseRetryState(fc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), st.count);
    try std.testing.expect(st.not_before > util_time.nowMillis());
    try std.testing.expect(!pending_suspended.load(.acquire)); // 落盘成功：不算本地写失败
}

test "transcript blocks: speech only — tool lines and a half-cut leading line are skipped" {
    const text = "alf of a message cut by the window start\n" ++
        "[user] first line of a question\nsecond line of the same message\n" ++
        "[assistant] let me check\n" ++
        "[assistant] calls tool Bash {\"command\":\"ls\"}\n" ++
        "[tool result] file-a file-b\n" ++
        "[tool error] boom\n" ++
        "[assistant notes — the decisions, confirmed facts and next steps the assistant kept for this session]\n" ++
        "decided to use WAL mode\n";
    const want = [_]TranscriptBlock{
        .{ .role = "user", .text = "first line of a question\nsecond line of the same message" },
        .{ .role = "assistant", .text = "let me check" },
        .{ .role = "assistant", .text = "decided to use WAL mode", .notes = true },
    };
    var pos: usize = 0;
    for (want) |wb| {
        const blk = nextTranscriptBlock(text, &pos) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(wb.role, blk.role);
        try std.testing.expectEqualStrings(wb.text, blk.text);
        try std.testing.expectEqual(wb.notes, blk.notes);
    }
    try std.testing.expect(nextTranscriptBlock(text, &pos) == null);
    // 没有换行结尾的最后一块 / 空文本 / 只有工具行。
    var p2: usize = 0;
    const last = nextTranscriptBlock("[user] tail without newline", &p2).?;
    try std.testing.expectEqualStrings("tail without newline", last.text);
    var p3: usize = 0;
    try std.testing.expect(nextTranscriptBlock("", &p3) == null);
    try std.testing.expect(nextTranscriptBlock("[tool result] only\n", &p3) == null);
}

test "keyword fallback keeps chronological order within the chosen candidates (复审 N-g)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "kworder");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // 5 条按**出现顺序**：甲(0.1)、旧说法「提交 dist」(0.7)、新说法「不要提交
    // dist」(0.9)、丁(0.2)、戊(0.8)。选哪些看重要度——留 floor(5×0.618)=3 条：
    // 旧说法、新说法、戊；入库顺序看时间。修复前按重要度排完直接入库：新说法
    // (0.9) 先入、戊(0.8)、旧说法(0.7) 最后——旧说法把新说法翻回去
    // （superseded = 后处理者胜）。
    var cands: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
    defer freeCandidates(alloc, &cands);
    const items = [_]struct { text: []const u8, imp: f32 }{
        .{ .text = "决定采用甲方案并写进文档", .imp = 0.1 },
        .{ .text = "提交 dist 目录", .imp = 0.7 },
        .{ .text = "不要提交 dist 目录", .imp = 0.9 },
        .{ .text = "决定采用丁方案并写进文档", .imp = 0.2 },
        .{ .text = "决定采用戊方案并写进文档", .imp = 0.8 },
    };
    for (items) |it| try cands.append(alloc, .{ .content = try alloc.dupe(u8, it.text), .fact_type = .project_context, .importance = it.imp });
    const c = try storeCandidates(&mem, null, &aw.writer, cands.items, null);
    try std.testing.expectEqual(@as(usize, 2), c.stored); // 旧说法、戊
    try std.testing.expectEqual(@as(usize, 1), c.merged); // 新说法命中旧说法、翻转
    {
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        var has_new = false;
        var has_wu = false;
        for (rows) |r| {
            try std.testing.expect(!std.mem.eql(u8, r.content, "提交 dist 目录"));
            try std.testing.expect(std.mem.indexOf(u8, r.content, "甲方案") == null and std.mem.indexOf(u8, r.content, "丁方案") == null);
            has_new = has_new or std.mem.eql(u8, r.content, "不要提交 dist 目录");
            has_wu = has_wu or std.mem.indexOf(u8, r.content, "戊方案") != null;
        }
        try std.testing.expect(has_new and has_wu);
    }
}

test "bounded extraction finish: a finished model result is stored and stops there — no keyword fallback on top (复审 K-4)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "bounded");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // 会话里有一句关键词兜底认得出的话（「总是」）——两条路径各入库一遍的
    // 话，库里会是模型事实 + 关键词事实。
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, "用户总是偏好使用中文回复，代码注释保持中文。");

    // worker 在最后 100 ms 的轮询间隔里完成（s == 1）：落库模型结果，到此为止。
    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "决定采用增量构建方案并缓存全部编译产物"), .fact_type = .project_context, .importance = 0.85 });
    const slot = try alloc.create(ExitExtractSlot);
    slot.* = .{ .alloc = alloc, .out = out, .transcript = try alloc.dupe(u8, "transcript") };
    finishBoundedExtraction(&mem, null, &history, null, &aw.writer, null, alloc, slot, 1);
    {
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        try std.testing.expectEqualStrings("决定采用增量构建方案并缓存全部编译产物", rows[0].content);
    }
    {
        const written = aw.written();
        try std.testing.expect(std.mem.indexOf(u8, written, "LLM extraction") != null);
        try std.testing.expect(std.mem.indexOf(u8, written, "for future sessions") == null);
        try std.testing.expect(std.mem.indexOf(u8, written, "提取失败") == null);
    }

    // worker 失败（s == 2）：如实报"提取失败"，再退关键词兜底。
    const slot2 = try alloc.create(ExitExtractSlot);
    slot2.* = .{ .alloc = alloc, .transcript = try alloc.dupe(u8, "transcript") };
    aw.writer.end = 0;
    finishBoundedExtraction(&mem, null, &history, null, &aw.writer, null, alloc, slot2, 2);
    {
        const rows = try mem.episodic_mem.retrieveAllArena(a);
        try std.testing.expectEqual(@as(usize, 2), rows.len);
        var has_kw = false;
        for (rows) |r| has_kw = has_kw or std.mem.indexOf(u8, r.content, "总是偏好") != null;
        try std.testing.expect(has_kw);
    }
    const written2 = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, written2, "提取失败 — 已降级为关键词启发式") != null);
    try std.testing.expect(std.mem.indexOf(u8, written2, "for future sessions") != null);
}

// ─── 第三轮复审（2026-11-28）：解析链 / 重试链 / 同步档的回归锚点 ─────────────

test "a window with no usable content is a parse failure, never an empty success (第三轮 A-1)" {
    const alloc = std.testing.allocator;
    // 新格式的回复每一窗都带窗结束标记。此前只有"没有标记"的段才计入 skipped——
    // 新格式永远走不到 ExtractNoJson：网关回"stop + 没有 JSON"被判成"模型没有回
    // 事实"、存档删除、不重提（pty 实测：一轮之后存档目录就空了）。
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "I would rather not produce JSON today, sorry." ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "sure, here you go" ++ WINDOW_END_MARK ++ "one moment" ++ WINDOW_END_MARK));
    // 旧格式（没有标记）照旧。
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "no json at all, sorry"));
    // 有一窗回了事实、另一窗没有：成功，但"没有可用内容的窗"如实计数——入库
    // 提示据此说明那一段对话的事实没提出来。
    {
        const w_ok = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"A1-FACT 决定改用静态链接以缩小二进制体积\"}],\"entities\":[],\"relations\":[]}";
        var r = try parseExtractionReply(alloc, w_ok ++ WINDOW_END_MARK ++ "nothing to report for this part" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.skipped_windows);
        try std.testing.expectEqual(@as(usize, 2), r.windows.items.len);
    }
    // 模型合法地回"没有事实"（空对象）不是"没有可用内容"。
    {
        var r = try parseExtractionReply(alloc, "{\"facts\":[],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), r.skipped_windows);
    }
}

test "a cut object fails the window even when an earlier object in it parsed (第三轮 A-2)" {
    const alloc = std.testing.allocator;
    const empty_obj = "{}\n";
    const cut = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"A2-FACT 决定采用增量构建";
    const w_ok = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"A2-OK 决定改用静态链接以缩小二进制体积\"}],\"entities\":[],\"relations\":[]}";
    // 模型先回一个空对象 / 回显 schema，正式 JSON 被切。此前"这一窗处理过"是粘性
    // 的——解析过一个完整对象，后面的截断就不再报错，判成功 0 条（pty 实测）。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, empty_obj ++ cut ++ TRUNCATED_MARK));
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, empty_obj ++ cut ++ WINDOW_END_MARK)); // 后端没报 length
    // 一窗两个对象、第二个被切：不能拿第一个对象的事实冒充完成。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_ok ++ "\n" ++ cut ++ TRUNCATED_MARK));
    // 坏段只是落单的花括号（没有引号、不是 JSON）：可以跳过，前面的对象照常收下。
    {
        var r = try parseExtractionReply(alloc, w_ok ++ "\nNote: use { to open objects" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
        try std.testing.expectEqual(@as(usize, 0), r.skipped_windows); // 这一窗有可用内容
    }
    // 截断在正文里、一个对象都没回（连引号都没有）：带截断标记 → 这一窗的事实全丢。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, "Here is the extraction:\n" ++ TRUNCATED_MARK));
}

fn replyTruncatedCases() !void {
    // 网关如实报了。
    try std.testing.expect(replyTruncated(.max_tokens, .{ .input_tokens = 1, .output_tokens = 3 }, 2048));
    // 网关没报、但输出顶到了上限。
    try std.testing.expect(replyTruncated(.end_turn, .{ .input_tokens = 1, .output_tokens = 2048 }, 2048));
    // 正常收尾。
    try std.testing.expect(!replyTruncated(.end_turn, .{ .input_tokens = 1, .output_tokens = 100 }, 2048));
    // 没有用量、上限为 0：不猜。
    try std.testing.expect(!replyTruncated(.end_turn, .{ .input_tokens = 1, .output_tokens = 0 }, 0));
}

test "replyTruncated: the wire's verdict first, the token count as the fallback (第三轮 n-7)" {
    try replyTruncatedCases();
}

/// 测试用的假 provider：按调用顺序回给定的正文（每窗一次调用）。
const FakeProvider = struct {
    alloc: std.mem.Allocator,
    replies: []const []const u8,
    calls: usize = 0,
    /// 第几次调用起失败（网关出错）；默认从不。
    fail_from: usize = std.math.maxInt(usize),

    fn complete(ptr: *anyopaque, messages: []const llm.Message, opts: llm.provider.CompleteOptions) anyerror!llm.provider.CompleteResponse {
        _ = messages;
        _ = opts;
        const self: *FakeProvider = @ptrCast(@alignCast(ptr));
        const i = @min(self.calls, self.replies.len - 1);
        self.calls += 1;
        if (self.calls - 1 >= self.fail_from) return error.GatewayError;
        // 正文放进 response 自己的 arena（resp.free 会释放它）；块数组用调用方的
        // 分配器（resp.free 也用它释放）——与真 provider 同一口径。
        const arena = try self.alloc.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(self.alloc);
        errdefer {
            arena.deinit();
            self.alloc.destroy(arena);
        }
        const blocks = try self.alloc.alloc(llm.ContentBlock, 1);
        errdefer self.alloc.free(blocks);
        blocks[0] = .{ .text = try arena.allocator().dupe(u8, self.replies[i]) };
        return .{ .content = blocks, .usage = .{ .input_tokens = 0, .output_tokens = 0 }, .stop_reason = .end_turn, .dom_arena = arena };
    }
    fn stream(ptr: *anyopaque, messages: []const llm.Message, opts: llm.provider.CompleteOptions, ctx: ?*anyopaque, cb: *const llm.provider.StreamCallback) anyerror!void {
        _ = ptr;
        _ = messages;
        _ = opts;
        _ = ctx;
        _ = cb;
        return error.Unsupported;
    }
    fn noToolUse(_: *anyopaque) bool {
        return false;
    }
    fn noDeinit(_: *anyopaque) void {}
    const vtable = llm.provider.ProviderVTable{
        .complete_fn = complete,
        .stream_fn = stream,
        .count_tokens_fn = null,
        .supports_tool_use_fn = noToolUse,
        .supports_streaming_fn = noToolUse,
        .deinit_fn = noDeinit,
    };
    fn provider(self: *FakeProvider) llm.Provider {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "an empty reply for a later window only drops that window; a forged mark cannot fake truncation (第三轮 A-4 / A-5)" {
    const alloc = std.testing.allocator;
    // 超过一窗的转录 → 两窗（最新的一窗先提）。
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var k: usize = 0;
    while (aw.written().len <= EXTRACT_WINDOW_BYTES + 2000) : (k += 1) {
        try aw.writer.print("[user] line-{d} about topic number {d} in this transcript\n", .{ k, k });
    }
    const text = aw.written();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"A4-FACT 决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}";

    // 最新一窗完整、旧一窗空：旧窗只丢它自己，整份成功，"没有可用内容的窗"计 1。
    // 此前任一窗空回复都让整份失败——三振之后连完整的窗也一起退成关键词兜底。
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{ good, "" } };
        const out = try llmExtractReplyTexts(alloc, fp.provider(), text, 2048, null, null);
        defer alloc.free(out);
        var parsed = try parseExtractionReply(alloc, out);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), parsed.facts.items.len);
        try std.testing.expectEqual(@as(usize, 1), parsed.skipped_windows);
        try std.testing.expectEqual(@as(usize, 2), parsed.windows.items.len);
    }
    // 最新一窗空：这次提取没有产出，照旧是失败。
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{ "", good } };
        try std.testing.expectError(error.ExtractEmptyReply, llmExtractReplyTexts(alloc, fp.provider(), text, 2048, null, null));
    }
    // 正文里的 0x1F 被换掉：模型"伪造"的截断标记不成立，真正的窗结束标记仍在。
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{"\x1f<truncated/>\n" ++ good} };
        const out = try llmExtractReplyTexts(alloc, fp.provider(), text, 2048, null, null);
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, TRUNCATED_MARK) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, WINDOW_END_MARK) != null);
        var parsed = try parseExtractionReply(alloc, out);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), parsed.facts.items.len);
        try std.testing.expectEqual(@as(usize, 0), parsed.skipped_windows);
    }
}

test "windows not requested before the sync deadline are counted and reported, never silently dropped (第五轮 Y-1)" {
    const alloc = std.testing.allocator;
    // 三窗的转录（最新的一窗先提）。
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var k: usize = 0;
    while (aw.written().len <= 2 * EXTRACT_WINDOW_BYTES + 2000) : (k += 1) {
        try aw.writer.print("[user] line-{d} about topic number {d} in this transcript\n", .{ k, k });
    }
    const text = aw.written();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"Y1-FACT 决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}";

    // 死线已经过了：最新一窗一定提，后面的来不及——留"没来得及"的标记，解析层
    // 计数（与"没有可用内容"分开），提示如实带上。此前不留任何痕迹。
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{good} };
        const out = try llmExtractReplyTexts(alloc, fp.provider(), text, 2048, util_time.nowMillis() - 1, null);
        defer alloc.free(out);
        try std.testing.expectEqual(@as(usize, 1), fp.calls);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, out, UNATTEMPTED_MARK));
        var parsed = try parseExtractionReply(alloc, out);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), parsed.facts.items.len);
        try std.testing.expectEqual(@as(usize, 2), parsed.unattempted_windows);
        try std.testing.expectEqual(@as(usize, 0), parsed.skipped_windows);
        try std.testing.expectEqual(@as(usize, 3), parsed.windows.items.len);
        var buf: [96]u8 = undefined;
        const note = unattemptedWindowsNote(parsed.unattempted_windows, &buf);
        try std.testing.expect(std.mem.indexOf(u8, note, "2 窗没来得及提取") != null);
        var buf2: [96]u8 = undefined;
        try std.testing.expectEqualStrings("", unattemptedWindowsNote(0, &buf2));
    }
    // 同步档里第二窗出错：它和它后面的窗同样留标记；延迟档照旧整份失败。
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{good}, .fail_from = 1 };
        const out = try llmExtractReplyTexts(alloc, fp.provider(), text, 2048, util_time.nowMillis() + 3_600_000, null);
        defer alloc.free(out);
        var parsed = try parseExtractionReply(alloc, out);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), parsed.facts.items.len);
        try std.testing.expectEqual(@as(usize, 2), parsed.unattempted_windows);
    }
    {
        var fp = FakeProvider{ .alloc = alloc, .replies = &.{good}, .fail_from = 1 };
        try std.testing.expectError(error.GatewayError, llmExtractReplyTexts(alloc, fp.provider(), text, 2048, null, null));
    }
    // 没来及的标记前面夹着正文（不应该出现）：正文照常当一窗解析。
    {
        const out = good ++ WINDOW_END_MARK ++ good ++ UNATTEMPTED_MARK;
        var parsed = try parseExtractionReply(alloc, out);
        defer parsed.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), parsed.facts.items.len); // 同一条事实只留一份
        try std.testing.expectEqual(@as(usize, 2), parsed.windows.items.len);
        try std.testing.expectEqual(@as(usize, 0), parsed.unattempted_windows);
    }
}

/// 存档目录改权限（测试"目录写不进"的路径）。Windows 上没有这套权限位。
fn pendingChmod(io: std.Io, mode: u32) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&buf), PENDING_OPEN);
    defer dir.close(io);
    try dir.setPermissions(io, @enumFromInt(mode));
}

test "the existing-rows list is not rebuilt while an abandoned sync extraction still runs (2026-12-15)" {
    const alloc = std.testing.allocator;
    for (&abandoned_extractions) |*s| s.* = null;
    defer {
        for (&abandoned_extractions) |*s| s.* = null;
    }
    resetExistingPromptForTest();
    defer resetExistingPromptForTest();
    var tdb = try TestDb.open(alloc, "refreshguard");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();

    // 一个被弃、仍在跑的提取线程：它正在读旧清单（或者马上要读）。
    const running = try alloc.create(ExitExtractSlot);
    defer alloc.destroy(running);
    running.* = .{ .alloc = alloc, .transcript = try alloc.dupe(u8, "[user] transcript") };
    defer alloc.free(running.transcript);
    abandoned_extractions[9] = running;
    existing_prompt_built = false;
    refreshExistingPromptIfNeeded(alloc, &mem);
    try std.testing.expect(abandonedExtractionRunning());
    try std.testing.expect(!existing_prompt_built); // 没刷新

    // 线程收尾（state != 0）：刷新放行。
    running.state.store(1, .release);
    try std.testing.expect(!abandonedExtractionRunning());
    refreshExistingPromptIfNeeded(alloc, &mem);
    try std.testing.expect(existing_prompt_built);
}

test "abandoned sync extractions are reaped once their thread is done (第三轮 I-1)" {
    const alloc = std.testing.allocator;
    for (&abandoned_extractions) |*s| s.* = null;
    // 已收尾的：结果、cfg 副本、转录都要释放（testing allocator 盯着）。
    const done = try alloc.create(ExitExtractSlot);
    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "决定采用甲方案并写进文档"), .fact_type = .project_context, .importance = 0.85 });
    const mkCfg = struct {
        fn f(al: std.mem.Allocator) BackgroundLlmConfig {
            return .{
                .backend = .openai,
                .model = al.dupe(u8, "gpt-test") catch unreachable,
                .api_key = al.dupe(u8, "test-key") catch unreachable,
                .base_url = null,
                .ollama_host = al.dupe(u8, "http://localhost:11434") catch unreachable,
            };
        }
    }.f;
    done.* = .{ .alloc = alloc, .transcript = try alloc.dupe(u8, "[user] transcript"), .out = out, .cfg = mkCfg(alloc) };
    done.state.store(1, .release);
    const failed = try alloc.create(ExitExtractSlot);
    failed.* = .{ .alloc = alloc, .transcript = try alloc.dupe(u8, "[user] transcript 2"), .cfg = mkCfg(alloc) };
    failed.state.store(2, .release);
    // 还在跑的：不碰。
    const running = try alloc.create(ExitExtractSlot);
    running.* = .{ .alloc = alloc, .transcript = try alloc.dupe(u8, "[user] transcript 3") };
    abandoned_extractions[0] = done;
    abandoned_extractions[1] = failed;
    abandoned_extractions[5] = running;

    reapAbandonedExtractions(alloc);
    try std.testing.expect(abandoned_extractions[0] == null);
    try std.testing.expect(abandoned_extractions[1] == null);
    try std.testing.expect(abandoned_extractions[5] == running);

    // 线程随后收尾（失败）：下一轮回收。
    running.state.store(2, .release);
    reapAbandonedExtractions(alloc);
    try std.testing.expect(abandoned_extractions[5] == null);
}

test "local write failures suspend pending processing after a few tries, with one visible notice (第三轮 I-3 / N8)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "suspend");
    defer fx.close();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);

    // 两次失败：还没到上限；一次成功清零。
    notePendingLocalWrite(false);
    notePendingLocalWrite(false);
    try std.testing.expect(!pending_suspended.load(.acquire));
    notePendingLocalWrite(true);
    try std.testing.expectEqual(@as(u32, 0), pending_local_fails.load(.acquire));
    // 连续三次：暂停。
    notePendingLocalWrite(false);
    notePendingLocalWrite(false);
    notePendingLocalWrite(false);
    try std.testing.expect(pending_suspended.load(.acquire));

    // 暂停期间主线程不处理任何存档（计数落不了盘，处理只会原地打转），提示一次。
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".reply " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    try std.testing.expectEqual(@as(usize, 0), countMemories(&fx.mem));
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "后台提取已暂停"));
}

test "giving up keeps the archive while the store is unwritable, and says so (第三轮 I-1)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "guwf");
    defer fx.close();
    var b: [64]u8 = undefined;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".gaveup", "unusable_reply");
    try fx.tdb.db.exec("PRAGMA query_only = ON");
    defer fx.tdb.db.exec("PRAGMA query_only = OFF") catch {};

    // 关键词兜底找到了 1 条、一条没写进：不能删档，也不能说成"没有找到"。
    const wf = PENDING_OLD_STEM ++ ".wfails";
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".gaveup " ++ PENDING_OLD_STEM ++ ".txt " ++ PENDING_OLD_STEM ++ ".wfails", files);
        const fc = try pendingRead(alloc, io, wf);
        defer alloc.free(fc);
        try std.testing.expect(std.mem.startsWith(u8, fc, "1 "));
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "关键词兜底找到 1 条，但都没写进记忆库") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "没有找到可入库的事实") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "存档保留") != null);

    // 退避期内不再碰；走完退避表才真的放弃。
    var round: usize = 2;
    while (round <= WRITE_RETRY_DELAYS_MS.len) : (round += 1) {
        try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{round - 1}));
        fx.aw.writer.end = 0;
        collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    }
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expect(std.mem.indexOf(u8, files, PENDING_OLD_STEM ++ ".txt") != null);
    }
    try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{WRITE_RETRY_DELAYS_MS.len}));
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out2 = try fx.seen(alloc);
    defer alloc.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "最终没能写入记忆库") != null);
}

test "collect: when the archive dir cannot record a strike, the reply stays and processing suspends (第三轮 I-3)" {
    // 没有 POSIX 权限位的平台、以及 root（权限位对它不生效）都跑不了。
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "cw");
    defer fx.close();
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", "no json here" ++ WINDOW_END_MARK);

    // 存档目录只读：解析失败想记一振、删 .reply 都做不到。此前 .fails 写不进就
    // 直接返回——.reply 留着、不重提、不放弃、不提示，存档冻结；这里改成记本地
    // 写失败，连续几次暂停并提示（.reply 不删——那等于不计数的无限重提）。
    try pendingChmod(io, 0o555);
    defer pendingChmod(io, 0o755) catch {};
    var i: usize = 0;
    while (i < PENDING_LOCAL_FAIL_MAX) : (i += 1) {
        fx.aw.writer.end = 0;
        collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    }
    try std.testing.expect(pending_suspended.load(.acquire));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".reply " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    // 暂停是在上一轮处理中途置位的；提示在下一轮循环顶打出来，只打一次。
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "后台提取已暂停"));
    pendingChmod(io, 0o755) catch {};
    // 目录恢复 + 重启（计数复位）之后照常走：记一振、删 .reply、重提。
    resetPendingGlobalsForTest();
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".fails " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
}

test "pending order and housekeeping: oldest actionable first, no orphan left, attempt marker, bounded listing (第三轮 I-4 / I-5 / N-1 / N-5)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "misc");
    defer fx.close();
    var b: [64]u8 = undefined;
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;

    // N5：较新存档的 .gaveup 与较旧存档的 .reply 同时待处理——按 stem 取最旧的
    // （.reply 先入库），不是 .gaveup 一律先。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".gaveup", "unusable_reply");
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_NEW_STEM ++ ".gaveup " ++ PENDING_NEW_STEM ++ ".txt", files);
    }
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }

    // I-4：孤儿 .reply（存档已被挤掉 / 删掉）解析不了——没有重提原料，直接收尾，
    // 提示如实说转录读不出，不留文件。旧计数文件一并清掉。
    try pendingPut(io, "1700000000002.reply", "still no json" ++ WINDOW_END_MARK);
    try pendingPut(io, "1700000000002.fails", "2");
    try pendingPut(io, "1700000000002.retry", "3 0");
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "转录读不出") != null);

    // 入库成功后提示带上"没有可用内容的窗"。
    try pendingPut(io, "1700000000003.txt", PENDING_TRANSCRIPT);
    try pendingPut(io, "1700000000003.reply", good ++ "nothing to report here" ++ WINDOW_END_MARK);
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    const out2 = try fx.seen(alloc);
    defer alloc.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "已完成并入库；1 窗没有可用内容") != null);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }

    // I-5：.attempt 还新鲜 = 有 worker 在飞，不重提；放旧了才算被打断。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".attempt", try std.mem.print(&b, "{d}", .{util_time.nowMillis()}));
    {
        var pdb: [std.fs.max_path_bytes]u8 = undefined;
        var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdb), PENDING_OPEN);
        var name_buf: [PENDING_NAME_MAX]u8 = undefined;
        try std.testing.expect(pickPendingArchive(dir, io, alloc, &name_buf) == null);
        try pendingPut(io, PENDING_OLD_STEM ++ ".attempt", try std.mem.print(&b, "{d}", .{util_time.nowMillis() - ATTEMPT_STALE_MS - 1000}));
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".txt", pickPendingArchive(dir, io, alloc, &name_buf).?);
        dir.close(io);
    }

    // N1：超过 PENDING_SCAN 份时留下的是最新的那些，不是"迭代顺序靠前的"。
    {
        var i: usize = 4;
        while (i < 4 + PENDING_SCAN + 6) : (i += 1) {
            try pendingPut(io, try std.mem.print(&b, "17000000000{d:0>2}.txt", .{i}), PENDING_TRANSCRIPT);
        }
        var pdb2: [std.fs.max_path_bytes]u8 = undefined;
        var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdb2), PENDING_OPEN);
        defer dir.close(io);
        var names: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
        var lens: [PENDING_SCAN]usize = undefined;
        const n = listPendingArchives(dir, io, &names, &lens);
        try std.testing.expectEqual(PENDING_SCAN, n);
        try std.testing.expectEqualStrings("1700000000025.txt", names[0][0..lens[0]]);
        try std.testing.expectEqualStrings("1700000000010.txt", names[n - 1][0..lens[n - 1]]);
    }
}

test "an archived session that already had the keyword fallback is marked .kw (第三轮 I-2)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "kwmark");
    defer fx.close();
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, PENDING_TRANSCRIPT);
    try std.testing.expectEqual(ArchiveResult.archived, deferSessionExtraction(alloc, io, history.items, null, .keyword_done, ""));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expect(std.mem.indexOf(u8, files, ".kw") != null);
        try std.testing.expect(std.mem.indexOf(u8, files, ".txt") != null);
    }
    // 有模型的退出不留标记：日后被挤出 / 放弃时要跑兜底。存档名是毫秒时间戳，
    // 两次落盘隔开 2ms，免得同名覆盖。
    util_time.sleepMs(2);
    try std.testing.expectEqual(ArchiveResult.archived, deferSessionExtraction(alloc, io, history.items, null, .for_model, ""));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, files, ".kw"));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, files, ".txt"));
    }
}

test "fallbackOutcome names unwritten facts instead of calling them not found (第三轮 I-1)" {
    var buf: [160]u8 = undefined;
    try std.testing.expectEqualStrings("关键词兜底没有找到可入库的事实", fallbackOutcome(.{}, &buf));
    try std.testing.expectEqualStrings("已改用关键词兜底入库 2 条", fallbackOutcome(.{ .stored = 2 }, &buf));
    try std.testing.expectEqualStrings("关键词兜底没有发现新事实（1 条已在库里）", fallbackOutcome(.{ .merged = 1 }, &buf));
    try std.testing.expectEqualStrings("关键词兜底找到 3 条，但都没写进记忆库（库只读或被占用）", fallbackOutcome(.{ .write_failed = 3 }, &buf));
    const partial = fallbackOutcome(.{ .stored = 1, .write_failed = 2 }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, partial, "入库 1 条") != null and std.mem.indexOf(u8, partial, "2 条没写进记忆库") != null);
}

test "transcript blocks: bracketed lines inside a message do not cut it short (第三轮 I-6)" {
    // 用户贴的清单、顶格的 JSON——渲染器不会在行首产出的方括号标签。此前
    // "不是发言的方括号行"一律当工具行、结束当前发言块：只剩第一句，后面
    // 的偏好（「不要缓存 token」）整段丢失。
    const checklist = "[user] 帮我看这几个：\n[ ] 登录报错\n[x] 不要缓存 token\n[assistant] 好，先看第一个\n";
    var pos: usize = 0;
    const u = nextTranscriptBlock(checklist, &pos).?;
    try std.testing.expectEqualStrings("user", u.role);
    try std.testing.expectEqualStrings("帮我看这几个：\n[ ] 登录报错\n[x] 不要缓存 token", u.text);
    const a = nextTranscriptBlock(checklist, &pos).?;
    try std.testing.expectEqualStrings("assistant", a.role);
    try std.testing.expectEqualStrings("好，先看第一个", a.text);
    try std.testing.expect(nextTranscriptBlock(checklist, &pos) == null);

    const json_line = "[assistant] 结果是：\n[{\"a\":1}]\n结论是不要在主分支上直接提交\n";
    var pos2: usize = 0;
    const j = nextTranscriptBlock(json_line, &pos2).?;
    try std.testing.expectEqualStrings("assistant", j.role);
    try std.testing.expectEqualStrings("结果是：\n[{\"a\":1}]\n结论是不要在主分支上直接提交", j.text);
    try std.testing.expect(nextTranscriptBlock(json_line, &pos2) == null);
}

/// 删掉存档目录里的一个文件（测试用；没有就算了）。
fn pendingDelete(io: std.Io, name: []const u8) !void {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&path_buf, "{s}/{s}", .{ pendingDir(&dir_buf), name });
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
}

test "pending worker: an attempt left behind by a process that quit mid-extraction counts as a failed try (第三轮 I-5)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "stale");
    defer fx.close();
    var b: [64]u8 = undefined;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    const walloc = std.heap.smp_allocator; // worker 线程与主线程共用，要线程安全
    const mkCfg = struct {
        fn f(al: std.mem.Allocator) BackgroundLlmConfig {
            return .{
                .backend = .openai,
                .model = al.dupe(u8, "gpt-test") catch unreachable,
                .api_key = al.dupe(u8, "test-key") catch unreachable,
                .base_url = al.dupe(u8, "http://127.0.0.1:1/v1") catch unreachable, // 没有监听
                .ollama_host = al.dupe(u8, "http://localhost:11434") catch unreachable,
            };
        }
    }.f;

    // 情形："启动、问一句、退出"配慢网关——每次进程都在提取中途退出，.attempt
    // 留在目录里。此前不留任何痕迹，每次启动都白付一整份提取，跨进程无上限。
    // 走真的 spawn → 分离线程 → worker：标记已经放旧 → 算一次没完成的尝试，按
    // 传输失败退避；这一次不再付模型调用。
    try pendingPut(io, PENDING_OLD_STEM ++ ".attempt", try std.mem.print(&b, "{d}", .{util_time.nowMillis() - ATTEMPT_STALE_MS - 1000}));
    try std.testing.expect(!pending_worker_busy.load(.acquire));
    const calls0 = pending_llm_calls.load(.monotonic);
    spawnPendingExtraction(mkCfg(walloc), walloc, io); // 接管 cfg
    var waited: usize = 0;
    while (pending_worker_busy.load(.acquire) and waited < 400) : (waited += 1) util_time.sleepMs(25);
    try std.testing.expect(!pending_worker_busy.load(.acquire));
    // 这一次**没有**付模型调用（落盘结果与"照常提取 → 网关拒连 → 记退避"相同，
    // 只有调用次数分得出来——第四轮复审 I-3d）。
    try std.testing.expectEqual(calls0, pending_llm_calls.load(.monotonic));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".retry " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    const fc = try pendingRead(alloc, io, PENDING_OLD_STEM ++ ".retry");
    defer alloc.free(fc);
    const st = parseRetryState(fc) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u64, 1), st.count);
    try std.testing.expect(st.not_before > util_time.nowMillis());

    // 标记还新鲜（另一个进程的 worker 在飞）：选档时直接跳过，不起 worker。
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".attempt", try std.mem.print(&b, "{d}", .{util_time.nowMillis()}));
    try pendingDelete(io, PENDING_OLD_STEM ++ ".retry"); // 让 OLD 恢复可提，证明挡住 NEW 的只是 .attempt
    spawnPendingExtraction(mkCfg(walloc), walloc, io); // 两份：OLD 可提 → 起 worker
    waited = 0;
    while (pending_worker_busy.load(.acquire) and waited < 400) : (waited += 1) util_time.sleepMs(25);
    try std.testing.expectEqual(calls0 + 1, pending_llm_calls.load(.monotonic)); // 这一次真的提取了
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        // OLD 被提（失败 → .retry）；NEW 的 .attempt 原样留着——没被当成"放旧的"。
        try std.testing.expect(std.mem.indexOf(u8, files, PENDING_OLD_STEM ++ ".retry") != null);
        try std.testing.expect(std.mem.indexOf(u8, files, PENDING_NEW_STEM ++ ".attempt " ++ PENDING_NEW_STEM ++ ".txt") != null);
    }
    // 只剩 NEW（在飞）：没有可提的 → 不起 worker。
    try pendingDelete(io, PENDING_OLD_STEM ++ ".retry");
    try pendingDelete(io, PENDING_OLD_STEM ++ ".txt");
    spawnPendingExtraction(mkCfg(walloc), walloc, io);
    try std.testing.expect(!pending_worker_busy.load(.acquire));
    try std.testing.expectEqual(calls0 + 1, pending_llm_calls.load(.monotonic)); // 没有新的调用
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        // NEW 的标记原样留着——没人删别人的在飞标记。
        try std.testing.expectEqualStrings(PENDING_NEW_STEM ++ ".attempt " ++ PENDING_NEW_STEM ++ ".txt", files);
    }
}

// ─── 第四轮复审（2026-11-28）：放弃 / 挤出的写失败分支、标记语义 ──────────────

test "displacement keeps the archive while the store is unwritable and gives up only after the schedule (第四轮 I-1)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "dispwf");
    defer fx.close();
    var b: [64]u8 = undefined;
    for (0..9) |i| {
        try pendingPut(io, try std.mem.print(&b, "170000000000{d}.txt", .{i}), PENDING_TRANSCRIPT);
    }
    try fx.tdb.db.exec("PRAGMA query_only = ON");
    defer fx.tdb.db.exec("PRAGMA query_only = OFF") catch {};

    // 积压超过上限、库又写不进：关键词兜底找到了事实却一条没写进去——存档
    // **不能**挤（挤了事实就永久丢）。记一轮、排好下一次可试的时间，提示如实说。
    const wf = "1700000000000.wfails";
    // 上一轮到这一轮之间隔着退避表里的时间：每轮之前把"下次可试"拨到过去。
    var round: usize = 1;
    while (round <= WRITE_RETRY_DELAYS_MS.len) : (round += 1) {
        if (round > 1) try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{round - 1}));
        fx.aw.writer.end = 0;
        displacePendingArchives(&fx.mem, null, null, &fx.aw.writer, alloc, io);
        {
            const files = try pendingListing(alloc, io);
            defer alloc.free(files);
            try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, files, ".txt")); // 一份都没挤
            try std.testing.expect(std.mem.indexOf(u8, files, wf) != null);
        }
        const fc = try pendingRead(alloc, io, wf);
        defer alloc.free(fc);
        try std.testing.expect(std.mem.startsWith(u8, fc, try std.mem.print(&b, "{d} ", .{round})));
        const st = parseRetryState(fc) orelse return error.TestUnexpectedResult;
        try std.testing.expect(st.not_before > util_time.nowMillis()); // 下一次可试排在了未来
        const out = try fx.seen(alloc);
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "记忆库暂时写不进") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "没写进记忆库") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "已被挤出上限") == null);
        // 退避期内紧接着再退出一次（第五轮复审 🟡-1：此前只数退出次数，连续 6 次
        // 退出——可以不到一分钟——就弃档）：这一份不碰——轮次不变、存档都在、
        // 没有提示（也没有再付一次写不进的兜底）。
        fx.aw.writer.end = 0;
        displacePendingArchives(&fx.mem, null, null, &fx.aw.writer, alloc, io);
        {
            const files = try pendingListing(alloc, io);
            defer alloc.free(files);
            try std.testing.expectEqual(@as(usize, 9), std.mem.count(u8, files, ".txt"));
        }
        const fc2 = try pendingRead(alloc, io, wf);
        defer alloc.free(fc2);
        try std.testing.expectEqualStrings(fc, fc2);
        const again = try fx.seen(alloc);
        defer alloc.free(again);
        try std.testing.expectEqual(@as(usize, 0), again.len);
    }
    // 库一直没恢复：退避表走完（时间上也走完）才真的放弃，提示说清楚。
    try pendingPut(io, wf, try std.mem.print(&b, "{d} 0", .{WRITE_RETRY_DELAYS_MS.len}));
    fx.aw.writer.end = 0;
    displacePendingArchives(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, files, ".txt"));
        try std.testing.expect(std.mem.indexOf(u8, files, "1700000000000") == null);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "最终没能写入记忆库，已放弃") != null);
    // 库恢复之后：下一轮照常挤出（兜底入库），不再卡着。
    try fx.tdb.db.exec("PRAGMA query_only = OFF");
    try pendingPut(io, "1700000000009.txt", PENDING_TRANSCRIPT);
    fx.aw.writer.end = 0;
    displacePendingArchives(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqual(@as(usize, 8), std.mem.count(u8, files, ".txt"));
        try std.testing.expect(std.mem.indexOf(u8, files, "1700000000001.txt") == null); // 这回挤掉的是它
    }
    const out2 = try fx.seen(alloc);
    defer alloc.free(out2);
    try std.testing.expect(std.mem.indexOf(u8, out2, "已被挤出上限——已改用关键词兜底入库 1 条") != null);
}

test "when the give-up marker cannot be written nothing is deleted (第四轮 I-2)" {
    // 没有 POSIX 权限位的平台、以及 root（权限位对它不生效）都跑不了。
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "gumark");
    defer fx.close();
    var pdb: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdb), PENDING_OPEN);
    defer dir.close(io);
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".fails", "2");

    // 第三振恰好赶上磁盘满：放弃标记写不出来。此前直接删 .txt——没有兜底、
    // 没有提示，事实静默丢失，还留下一堆没有存档做锚的孤儿计数。
    try pendingChmod(io, 0o555);
    defer pendingChmod(io, 0o755) catch {};
    try std.testing.expect(!notePendingUnusableReply(dir, io, alloc, PENDING_OLD_STEM));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".fails " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    pendingChmod(io, 0o755) catch {};
    // 目录恢复：下一次走到这里就写得出来，标记带上、计数清掉。
    try std.testing.expect(notePendingUnusableReply(dir, io, alloc, PENDING_OLD_STEM));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".gaveup " ++ PENDING_OLD_STEM ++ ".txt", files);
    }
    // 放弃时旧的写失败轮次一并清掉：新的关键词兜底从第 1 轮重新数（N13）——
    // 否则新的 .gaveup 会被一个还在退避期里的旧 .wfails 白白压住。
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".wfails", try std.mem.print(&pdb, "4 {d}", .{util_time.nowMillis() + 3_600_000}));
    try std.testing.expect(markPendingGaveUp(dir, io, PENDING_NEW_STEM, .transport));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".gaveup " ++ PENDING_OLD_STEM ++ ".txt " ++ PENDING_NEW_STEM ++ ".gaveup " ++ PENDING_NEW_STEM ++ ".txt", files);
    }
}

test "a stem with both a model reply and a gave-up marker ingests the model reply (第四轮 N4)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "both");
    defer fx.close();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);
    try pendingPut(io, PENDING_OLD_STEM ++ ".gaveup", "unusable_reply");
    // 模型回复优先（质量高）；入库成功后的全表清理把 .gaveup 一起带走。
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
        const ents = try fx.mem.episodic_mem.retrieveRecent(10);
        defer fx.mem.episodic_mem.freeEntries(ents);
        try std.testing.expectEqual(@as(usize, 1), ents.len);
        try std.testing.expectEqualStrings("决定采用增量构建方案并缓存全部编译产物", ents[0].content);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "已完成并入库") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "连续 3 次") == null); // 没有走放弃那条路
}

test "when the transcript cannot be archived the keyword fallback runs at once (第三轮 N7)" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "archfail");
    defer fx.close();
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, PENDING_TRANSCRIPT);
    const cfg = BackgroundLlmConfig{
        .backend = .openai,
        .model = try alloc.dupe(u8, "gpt-test"),
        .api_key = try alloc.dupe(u8, "test-key"),
        .base_url = null,
        .ollama_host = try alloc.dupe(u8, "http://localhost:11434"),
    };
    // 有模型、但存档目录写不进：这份会话的 LLM 记忆不会发生——当场用关键词
    // 兜底收下（此前只提示，整个会话丢掉）。
    try pendingChmod(io, 0o555);
    defer pendingChmod(io, 0o755) catch {};
    sessionEndExtraction(&fx.mem, null, &history, null, &fx.aw.writer, null, alloc, io, cfg, 2048, null);
    pendingChmod(io, 0o755) catch {};
    try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "会话转录存档失败") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Saved 1 memories") != null);
}

test ".kw means the keyword fallback really stored everything (第三轮 I-2 / 第四轮 N10)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "kwuse");
    defer fx.close();
    // 带标记的存档被放弃：不再跑关键词兜底，提示说"当次已提取过"。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".kw", "1");
    try pendingPut(io, PENDING_OLD_STEM ++ ".gaveup", "unusable_reply");
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
        try std.testing.expectEqual(@as(usize, 0), countMemories(&fx.mem));
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "已在当次退出时用关键词提取过") != null);

    // 没有模型、关键词兜底有写失败：不打 .kw——日后还得再跑一遍，不能说"已提取过"。
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, PENDING_TRANSCRIPT);
    try fx.tdb.db.exec("PRAGMA query_only = ON");
    sessionEndExtraction(&fx.mem, null, &history, null, &fx.aw.writer, null, alloc, io, null, 2048, null);
    try fx.tdb.db.exec("PRAGMA query_only = OFF");
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expect(std.mem.indexOf(u8, files, ".kw") == null);
        try std.testing.expect(std.mem.indexOf(u8, files, ".txt") != null);
    }
    // 库恢复后这份存档被放弃：没有 .kw 可依，兜底照跑。
    {
        var pdb: [std.fs.max_path_bytes]u8 = undefined;
        var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdb), PENDING_OPEN);
        defer dir.close(io);
        var names: [PENDING_SCAN][PENDING_NAME_MAX]u8 = undefined;
        var lens: [PENDING_SCAN]usize = undefined;
        try std.testing.expectEqual(@as(usize, 1), listPendingArchives(dir, io, &names, &lens));
        var sb: [PENDING_NAME_MAX]u8 = undefined;
        const stem = sb[0 .. lens[0] - ".txt".len];
        @memcpy(stem, names[0][0..stem.len]);
        try std.testing.expect(markPendingGaveUp(dir, io, stem, .unusable_reply));
    }
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
}

test "orphan sidecars without an archive are swept by collect; anchored ones stay (第五轮复审 nit)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "orphans");
    defer fx.close();
    // 两个进程竞态留下的：没有 .txt 做锚的附带文件，没人会再读。
    for ([_][]const u8{ ".retry", ".fails", ".wfails", ".attempt", ".kw" }) |ext| {
        var b: [64]u8 = undefined;
        try pendingPut(io, try std.mem.print(&b, "1700000000005{s}", .{ext}), "1 0");
    }
    // 有存档做锚的不动。
    try pendingPut(io, "1700000000006.txt", PENDING_TRANSCRIPT);
    try pendingPut(io, "1700000000006.retry", "1 0");
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("1700000000006.retry 1700000000006.txt", files);
    }
}

test "a new archive's stem stays monotonic after a clock rollback and never collides (第五轮复审 nit)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "stem");
    defer fx.close();
    var b: [64]u8 = undefined;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const now = util_time.nowMillis();
    try std.testing.expectEqual(now, nextArchiveStem(io, pendingDir(&dir_buf), now));
    // 时钟回拨：已有存档的 stem 比 now 还大——新存档必须排在它之后，否则它
    // 会被当成最旧的，同一次退出就被挤掉、入库也排到最后。
    const future = try std.mem.print(&b, "{d}.txt", .{now + 3_600_000});
    try pendingPut(io, future, PENDING_TRANSCRIPT);
    try std.testing.expectEqual(now + 3_600_001, nextArchiveStem(io, pendingDir(&dir_buf), now));
    // 正常情况下撞名（两个进程同一毫秒退出）：往后挪一位。
    {
        var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&dir_buf), PENDING_OPEN);
        defer dir.close(io);
        try dir.deleteFile(io, future);
        try pendingPut(io, try std.mem.print(&b, "{d}.txt", .{now}), PENDING_TRANSCRIPT);
    }
    try std.testing.expectEqual(now + 1, nextArchiveStem(io, pendingDir(&dir_buf), now));
}

test "claiming an archive stem is atomic under a same-millisecond race (2026-12-20)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "claim");
    defer fx.close();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const now = util_time.nowMillis();

    // 顺序两次：第二个看得到第一个的零字节占位 → stem 严格递增。
    const s1 = claimArchiveStem(io, pendingDir(&dir_buf), now) orelse return error.TestUnexpectedResult;
    const s2 = claimArchiveStem(io, pendingDir(&dir_buf), now) orelse return error.TestUnexpectedResult;
    try std.testing.expect(s2 > s1);

    // 并发两线程、同一 now（跨窗口同毫秒退出的形状）：O_EXCL 保证同一个
    // 名字恰有一方占下、另一方重试换位——两个 stem 都占住且互不相同。
    // 跑 20 轮给竞态制造者机会；哪怕全部串行化，互异性断言仍然成立。
    const RaceCtx = struct {
        dir_path: []const u8,
        now: i64,
        got: ?i64 = null,
        fn run(self: *@This()) void {
            var io2 = std.Io.Threaded.init(std.heap.smp_allocator, .{});
            defer io2.deinit();
            self.got = claimArchiveStem(io2.io(), self.dir_path, self.now);
        }
    };
    var rounds: usize = 0;
    while (rounds < 20) : (rounds += 1) {
        var a: RaceCtx = .{ .dir_path = pendingDir(&dir_buf), .now = util_time.nowMillis() };
        var b: RaceCtx = .{ .dir_path = a.dir_path, .now = a.now };
        const ta = try std.Thread.spawn(.{}, RaceCtx.run, .{&a});
        const tb = try std.Thread.spawn(.{}, RaceCtx.run, .{&b});
        ta.join();
        tb.join();
        try std.testing.expect(a.got != null and b.got != null);
        try std.testing.expect(a.got.? != b.got.?);
    }
}

test "without a model the exit notice never promises an LLM extraction next launch (第五轮复审 N10)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "exitnote");
    defer fx.close();
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, PENDING_TRANSCRIPT);
    var w: std.Io.Writer.Allocating = .init(alloc);
    defer w.deinit();
    try std.testing.expectEqual(ArchiveResult.archived, deferSessionExtraction(alloc, io, history.items, &w.writer, .keyword_failed, ""));
    try std.testing.expectEqual(ArchiveResult.archived, deferSessionExtraction(alloc, io, history.items, &w.writer, .keyword_done, ""));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, w.written(), "以后配置了模型"));
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, w.written(), "LLM 提取转入下次启动"));
    try std.testing.expectEqual(ArchiveResult.archived, deferSessionExtraction(alloc, io, history.items, &w.writer, .for_model, ""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w.written(), "LLM 提取转入下次启动后台执行"));
}

test "when the round counter cannot be written the reply stays and the notice says so (第五轮复审 N6)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "n6");
    defer fx.close();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);
    // .wfails 的位置被一个目录占着：写不进去（rename 到目录上失败）、也读不出。
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.Io.Dir.cwd().createDirPath(io, try std.mem.print(&path_buf, "{s}/{s}.wfails", .{ pendingDir(&dir_buf), PENDING_OLD_STEM }));
    // 库只读：每条事实都写不进。
    try fx.tdb.db.exec("PRAGMA query_only = ON");
    defer fx.tdb.db.exec("PRAGMA query_only = OFF") catch {};
    const fails0 = pending_local_fails.load(.acquire);
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "存档目录也记不了轮次") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "没写进记忆库") != null);
    try std.testing.expectEqual(fails0 + 1, pending_local_fails.load(.acquire)); // 记了一次本地写失败
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings(PENDING_OLD_STEM ++ ".reply " ++ PENDING_OLD_STEM ++ ".txt", files); // .reply 留着重试
    }
}

test "ingesting an older archive's reply never overrides a newer statement (第五轮复审 I-2)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "oldflip");
    defer fx.close();
    // 新会话的说法已经入库（时间 = 现在）。
    {
        var out = LlmExtraction{};
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "使用 WAL 模式"), .fact_type = .project_context, .importance = 0.85 });
        _ = try applyLlmExtraction(&fx.mem, null, null, &fx.aw.writer, out);
    }
    // 更早的存档（stem = 2023 年）现在才入库，说法相反：入库带上存档时间，
    // 比库里那条早 → 不覆盖，另存一行。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", "{\"facts\":[{\"type\":\"project_context\",\"content\":\"不要用 WAL 模式\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK);
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    try std.testing.expectEqual(@as(usize, 2), countMemories(&fx.mem));
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "已完成并入库") != null);
}

test "markers with future timestamps never wedge an archive (第四轮 N2)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "future");
    defer fx.close();
    var b: [64]u8 = undefined;
    var pdb: [std.fs.max_path_bytes]u8 = undefined;
    var dir = try std.Io.Dir.cwd().openDir(io, pendingDir(&pdb), PENDING_OPEN);
    defer dir.close(io);
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    var name_buf: [PENDING_NAME_MAX]u8 = undefined;
    const now = util_time.nowMillis();

    // 尝试标记来自未来（时钟被拨回去过）：不算在飞——否则这份存档既不可提也不可挤。
    try pendingPut(io, PENDING_OLD_STEM ++ ".attempt", try std.mem.print(&b, "{d}", .{now + 3_600_000}));
    try std.testing.expect(pickPendingArchive(dir, io, alloc, &name_buf) != null);
    // 退避时间在 24 小时以内：压得住；更远的只能是时钟错了，不压。
    try pendingPut(io, PENDING_OLD_STEM ++ ".retry", try std.mem.print(&b, "1 {d}", .{now + 3_600_000}));
    try std.testing.expect(pickPendingArchive(dir, io, alloc, &name_buf) == null);
    try pendingPut(io, PENDING_OLD_STEM ++ ".retry", try std.mem.print(&b, "1 {d}", .{now + 48 * 3_600_000}));
    try std.testing.expect(pickPendingArchive(dir, io, alloc, &name_buf) != null);

    try std.testing.expect(attemptIsFresh(now, now));
    try std.testing.expect(attemptIsFresh(now - ATTEMPT_STALE_MS + 1_000, now));
    try std.testing.expect(!attemptIsFresh(now - ATTEMPT_STALE_MS, now));
    try std.testing.expect(!attemptIsFresh(now + 1, now));
    try std.testing.expect(pendingHeldUntil(now + 1, now));
    try std.testing.expect(!pendingHeldUntil(now, now));
    try std.testing.expect(!pendingHeldUntil(now - 1, now));
    try std.testing.expect(pendingHeldUntil(now + MAX_BACKOFF_AHEAD_MS, now));
    try std.testing.expect(!pendingHeldUntil(now + MAX_BACKOFF_AHEAD_MS + 1, now));
}

test "a successful ingest also removes leftover temp files of both naming styles (第四轮 N5)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "tmpclean");
    defer fx.close();
    const good = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"决定采用增量构建方案并缓存全部编译产物\"}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt.tmp", "half of a transcript");
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply.tmp", "half of a reply");
    try pendingPut(io, "." ++ PENDING_OLD_STEM ++ ".fails.tmp", "ha");
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", good);
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        try std.testing.expectEqualStrings("", files);
    }
}

test "a stray brace in trailing prose is not a cut object, even when the prose has quotes (第四轮自查)" {
    const alloc = std.testing.allocator;
    const w_ok = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"T-OK 决定改用静态链接以缩小二进制体积\"}],\"entities\":[],\"relations\":[]}";
    // facts 完整、后面一句带引号又带花括号的客套话：不是被切断的 JSON，照常入库。
    {
        const reply = w_ok ++ "\nNote: \"use { carefully\" here" ++ WINDOW_END_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
    {
        const reply = w_ok ++ "\nNote: \"use { carefully\" here" ++ TRUNCATED_MARK;
        var r = try parseExtractionReply(alloc, reply);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
    // 真正被切断的第二个对象：`{"` 起（可隔空白）——不论有没有截断标记都失败。
    const cut2 = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"T-GONE 决定采用增量";
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_ok ++ "\n" ++ cut2 ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_ok ++ "\n{  \"facts\": [{" ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, w_ok ++ "\n{" ++ TRUNCATED_MARK)); // 切在第一个字符之后
    // 截断切在字符串里、字符串里又有花括号：迭代器不会被它带偏。
    const in_str = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"use { here";
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, in_str ++ TRUNCATED_MARK));
    // 顶层数组：内层各对象照常产出。
    {
        var r = try parseExtractionReply(alloc, "[" ++ w_ok ++ "," ++ w_ok ++ "]" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len); // 同一条事实只留一份
    }
    // 模型先回显 schema 再回正式对象：schema 里的占 content 太短，不入库。
    {
        const schema_echo = "{\"facts\":[{\"type\":\"user_preference|project_context\",\"content\":\"...\"}],\"entities\":[{\"name\":\"...\",\"type\":\"technology\"}],\"relations\":[{\"from\":\"entity name\",\"to\":\"entity name\",\"relation\":\"short verb phrase\"}]}\n";
        var r = try parseExtractionReply(alloc, schema_echo ++ w_ok ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
}

test "valid JSON that is not the agreed shape is never an empty success (第四轮 I2)" {
    const alloc = std.testing.allocator;
    const fact_a = "{\"type\":\"project_context\",\"content\":\"S-FACT 决定改用静态链接以缩小二进制体积\"}";
    // 顶层数组、裸的事实对象、一层包装：事实照样入库。
    {
        var r = try parseExtractionReply(alloc, "[" ++ fact_a ++ "," ++ fact_a ++ "]" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
    {
        var r = try parseExtractionReply(alloc, fact_a ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
    {
        var r = try parseExtractionReply(alloc, "{\"result\":{\"facts\":[" ++ fact_a ++ "],\"entities\":[],\"relations\":[]}}" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
    }
    // 形状不对的合法 JSON：不算"模型没有回事实"，是这一窗没有可用内容。
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "{\"facts\":\"none\"}" ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "{\"status\":\"ok\"}" ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "{\"error\":\"rate limited, try later\"}" ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "{\"memories\":[" ++ fact_a ++ "]}" ++ WINDOW_END_MARK));
    try std.testing.expectError(error.ExtractNoJson, parseExtractionReply(alloc, "\"nothing to report\"" ++ WINDOW_END_MARK));
    // 带截断标记、一个可用对象都没有：切断。
    try std.testing.expectError(error.ExtractTruncated, parseExtractionReply(alloc, "{\"status\":\"ok\"}" ++ TRUNCATED_MARK));
    // 别的窗有事实：这一窗计进 skipped_windows，提示如实带上。
    {
        var r = try parseExtractionReply(alloc, "{\"status\":\"ok\"}" ++ WINDOW_END_MARK ++ fact_a ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.facts.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.skipped_windows);
    }
    // 合法的空对象仍是"没有事实"，不是形状错误。
    {
        var r = try parseExtractionReply(alloc, "{}" ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), r.facts.items.len);
        try std.testing.expectEqual(@as(usize, 0), r.skipped_windows);
    }
    // 模型先回显 schema：占位实体不进实体表。
    {
        const schema_echo = "{\"facts\":[],\"entities\":[{\"name\":\"...\",\"type\":\"technology|person\"},{\"name\":\"entity name\",\"type\":\"concept\"}],\"relations\":[]}";
        var r = try parseExtractionReply(alloc, schema_echo ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 0), r.facts.items.len);
        try std.testing.expectEqual(@as(usize, 0), r.entities.items.len);
        try std.testing.expectEqual(@as(usize, 0), r.skipped_windows);
    }
    // 占位的省略号是 U+2026 也算；带空格的竖线是真实名字（命令），不是枚举写法
    // （第五轮复审 nit）。
    {
        const echo = "{\"facts\":[],\"entities\":[{\"name\":\"…\",\"type\":\"technology\"},{\"name\":\"ps aux | grep\",\"type\":\"command\"},{\"name\":\"type|value\",\"type\":\"concept\"}],\"relations\":[]}";
        var r = try parseExtractionReply(alloc, echo ++ WINDOW_END_MARK);
        defer r.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), r.entities.items.len);
        try std.testing.expectEqualStrings("ps aux | grep", r.entities.items[0].name);
    }
}

test "the sync tier reports write failures even when nothing was stored (第四轮 I1)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "syncwf");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "决定采用增量构建方案并缓存全部编译产物"), .fact_type = .project_context, .importance = 0.85 });
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "缓存目录放在 .ziv-cache 下且已加入忽略清单"), .fact_type = .technical_fact, .importance = 0.85 });
    try tdb.db.exec("PRAGMA query_only = ON");
    defer tdb.db.exec("PRAGMA query_only = OFF") catch {};
    // 整批没写进去：此前一行输出都没有（applyLlmExtraction 只在 stored / merged
    // > 0 时开口，applyAndReport 只在三者全 0 时开口）。现在恰好一行（第五轮
    // 复审 nit：I1 之后 applyAndReport 那行成了重复）。
    applyAndReport(&mem, null, null, &aw.writer, out);
    const written = aw.written();
    try std.testing.expect(std.mem.indexOf(u8, written, "No memories stored (LLM extraction)；2 条没写进记忆库") != null);
    try std.testing.expect(std.mem.indexOf(u8, written, "[2 条记忆没写进记忆库") == null); // 不再重复打一行
    try std.testing.expect(std.mem.indexOf(u8, written, "没有需要入库的新事实") == null);
}

test "a stale flip from an older archive never overrides a newer statement; a real change of mind still does (第五轮 I-2)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "staleflip");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const now = util_time.nowMillis();
    // 新会话的说法先入库（关键词兜底当场入库 / 同步档）。
    {
        var out = LlmExtraction{};
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "使用 WAL 模式"), .fact_type = .project_context, .importance = 0.85 });
        _ = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
    }
    // 更早的存档晚入库、说法相反：那不是改口，是旧说法——另存一行，新的不被覆盖。
    {
        var out = LlmExtraction{};
        out.origin_ms = now - 3_600_000;
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "不要用 WAL 模式"), .fact_type = .project_context, .importance = 0.85 });
        const c = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), c.stored);
        try std.testing.expectEqual(@as(usize, 0), c.merged);
    }
    {
        const ents = try mem.episodic_mem.retrieveRecent(10);
        defer mem.episodic_mem.freeEntries(ents);
        try std.testing.expectEqual(@as(usize, 2), ents.len);
    }
    // 真正的改口（来的说法更新）：照旧覆盖，库里还是两行。
    {
        var out = LlmExtraction{};
        out.origin_ms = now + 3_600_000;
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "不要用 WAL 模式"), .fact_type = .project_context, .importance = 0.85 });
        const c = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), c.merged);
    }
    try std.testing.expectEqual(@as(usize, 2), countMemories(&mem));
}

// ─── 2026-12-10 记忆读取批：回归锚点 ────────────────────────────────────

test "supersedes: a newer statement soft-deletes the row it replaces; pinned / earlier / invented targets stay (2026-12-10)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "supersede");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const t0 = util_time.nowMillis() - 100_000;
    const old = fact("提交前先跑单元测试，全过再提交", .project_context, t0);
    try mem.store(old);
    const pinned = fact("构建统一用 zig build -Doptimize=ReleaseFast", .technical_fact, t0);
    try mem.store(pinned);
    try std.testing.expect(mem.setPinned(.project, pinned.id, true));
    const seq0 = landedFactSeq();

    // 回复里的新说法带 supersedes：一条指向旧说法，一条指向置顶行，一条是
    // 库里没有的——只有第一条生效。
    var out = LlmExtraction{};
    const olds = try alloc.alloc([]const u8, 3);
    olds[0] = try alloc.dupe(u8, "提交前先跑单元测试，全过再提交");
    olds[1] = try alloc.dupe(u8, "构建统一用 zig build -Doptimize=ReleaseFast");
    olds[2] = try alloc.dupe(u8, "库里没有这一行，是模型编出来的目标");
    try out.facts.append(alloc, .{
        .content = try alloc.dupe(u8, "以后提交前不用跑单元测试了，交给 CI 把关"),
        .fact_type = .project_context,
        .importance = 0.85,
        .supersedes = olds,
    });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
    try std.testing.expectEqual(@as(usize, 1), counts.stored);
    try std.testing.expectEqual(@as(usize, 1), counts.superseded);
    try std.testing.expectEqual(seq0 + 1, landedFactSeq());
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "1 条旧说法被新说法推翻") != null);

    const row = mem.findArena(a, old.id).?;
    try std.testing.expect(row.superseded());
    try std.testing.expectEqualStrings("superseded:project_context", row.description);
    try std.testing.expectEqualStrings("提交前先跑单元测试，全过再提交", row.content); // 行还在，正文没动
    try std.testing.expectEqual(t0, row.created_at);
    try std.testing.expect(!mem.findArena(a, pinned.id).?.superseded());
    try std.testing.expectEqual(@as(usize, 3), countMemories(&mem));

    // 注入：旧说法不在块里；新说法、置顶行在。
    {
        const entries = try mem.retrieveTiersArena(a, 1000);
        const block = (try injection_mod.buildMemoryBlock(alloc, entries, 4000)).?;
        defer alloc.free(block.text);
        try std.testing.expect(std.mem.indexOf(u8, block.text, "全过再提交") == null);
        try std.testing.expect(std.mem.indexOf(u8, block.text, "交给 CI 把关") != null);
        try std.testing.expect(std.mem.indexOf(u8, block.text, "ReleaseFast") != null);
        try std.testing.expectEqual(@as(usize, 2), block.included);
    }

    // 恢复：置顶一条已被推翻的记忆 = 事实类型还原 + 置顶。
    var hex: [32]u8 = undefined;
    var aw2: std.Io.Writer.Allocating = .init(alloc);
    defer aw2.deinit();
    const pin_args = try alloc.print("pin {s}", .{hexId(old.id, &hex)[0..8]});
    defer alloc.free(pin_args);
    try runMemoryCommand(alloc, &mem, 0, &.{}, pin_args, &aw2.writer, null, null);
    const restored = mem.findArena(a, old.id).?;
    try std.testing.expect(!restored.superseded());
    try std.testing.expectEqualStrings("project_context", restored.description);
    try std.testing.expect(restored.pinned);
    try std.testing.expect(std.mem.indexOf(u8, aw2.written(), "Restored") != null);
    try std.testing.expect(try tdb.db.checkIntegrity());
}

test "supersedes from an OLDER archive never touches a newer statement (2026-12-10)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "oldsup");
    defer fx.close();
    // 新会话的说法（时间 = 现在）。
    {
        var out = LlmExtraction{};
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "以后提交前不用跑单元测试了"), .fact_type = .project_context, .importance = 0.85 });
        _ = try applyLlmExtraction(&fx.mem, null, null, &fx.aw.writer, out);
    }
    // 更早的存档（stem = 2023 年）说自己推翻它：来得比它早，不算改口。
    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".reply", "{\"facts\":[{\"type\":\"project_context\",\"content\":\"提交前先跑单元测试\",\"supersedes\":[\"以后提交前不用跑单元测试了\"]}],\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK);
    fx.aw.writer.end = 0;
    collectPendingExtraction(&fx.mem, null, null, &fx.aw.writer, alloc, io);
    try std.testing.expectEqual(@as(usize, 2), countMemories(&fx.mem));
    const ents = try fx.mem.episodic_mem.retrieveRecent(10);
    defer fx.mem.episodic_mem.freeEntries(ents);
    for (ents) |e| try std.testing.expect(!e.superseded());
    const out = try fx.seen(alloc);
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "推翻") == null);
}

test "supersedes: an overturned statement is not revived by something older than the overturn, and a fact never soft-deletes itself (2026-12-11)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "supersede-revive");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const t0 = util_time.nowMillis() - 100_000;
    const old = fact("提交前先跑单元测试，全过再提交", .project_context, t0);
    try mem.store(old);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();

    // 新说法推翻旧说法。
    {
        var out = LlmExtraction{};
        const olds = try alloc.alloc([]const u8, 1);
        olds[0] = try alloc.dupe(u8, "提交前先跑单元测试，全过再提交");
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "以后提交前不用跑单元测试了，交给 CI 把关"), .fact_type = .project_context, .importance = 0.85, .supersedes = olds });
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), counts.superseded);
    }
    const overturned_at = mem.findArena(a, old.id).?.updated_at;
    try std.testing.expect(mem.findArena(a, old.id).?.superseded());

    // 一份比推翻还早的存档把旧说法原样又提了一遍（同一句话 = 同一个 id）：
    // 不能把 "superseded:" 冲掉。
    {
        var out = LlmExtraction{};
        out.origin_ms = overturned_at - 50_000;
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "提交前先跑单元测试，全过再提交"), .fact_type = .project_context, .importance = 0.8 });
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), counts.stale_statements);
        try std.testing.expectEqual(@as(usize, 0), counts.stored + counts.merged);
        const row = mem.findArena(a, old.id).?;
        try std.testing.expect(row.superseded());
        try std.testing.expectEqualStrings("superseded:project_context", row.description);
        try std.testing.expectEqual(@as(usize, 2), countMemories(&mem));
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "[未恢复]") != null);
    }
    // 比推翻晚（用户在推翻之后又亲口说的）：照常写回 = 恢复。
    {
        var out = LlmExtraction{};
        out.origin_ms = overturned_at + 50_000;
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "提交前先跑单元测试，全过再提交"), .fact_type = .project_context, .importance = 0.8 });
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), counts.stored);
        try std.testing.expectEqual(@as(usize, 0), counts.stale_statements);
        const row = mem.findArena(a, old.id).?;
        try std.testing.expect(!row.superseded());
        try std.testing.expectEqualStrings("project_context", row.description);
    }

    // 新说法的 supersedes 指向它自己（模型把新旧写成同一句）：不能把自己软删。
    {
        var out = LlmExtraction{};
        const olds = try alloc.alloc([]const u8, 1);
        olds[0] = try alloc.dupe(u8, "构建产物统一放到 dist 目录下");
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "构建产物统一放到 dist 目录下"), .fact_type = .technical_fact, .importance = 0.8, .supersedes = olds });
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), counts.stored);
        try std.testing.expectEqual(@as(usize, 0), counts.superseded);
        const ents = try mem.episodic_mem.retrieveRecent(10);
        defer mem.episodic_mem.freeEntries(ents);
        var found = false;
        for (ents) |e| {
            if (std.mem.indexOf(u8, e.content, "dist") == null) continue;
            found = true;
            try std.testing.expect(!e.superseded());
        }
        try std.testing.expect(found);
    }
    try std.testing.expect(try tdb.db.checkIntegrity());
}

test "keyword fallback for an OLD archive cannot revive an overturned statement either (2026-12-12)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "supersede-kw");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const t0 = util_time.nowMillis() - 200_000;
    const text = "用户总是偏好使用中文回复，代码注释保持中文。";
    const old = fact(text, .user_preference, t0);
    try mem.store(old);
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    {
        var out = LlmExtraction{};
        const olds = try alloc.alloc([]const u8, 1);
        olds[0] = try alloc.dupe(u8, text);
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "回复和注释一律用英文，方便贴进工单"), .fact_type = .user_preference, .importance = 0.85, .supersedes = olds });
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
        try std.testing.expectEqual(@as(usize, 1), counts.superseded);
    }
    const overturned_at = mem.findArena(a, old.id).?.updated_at;
    const transcript = "[user] " ++ text ++ "\n";

    // 存档被放弃 / 挤出时的关键词兜底：带着存档的时间进去，旧说法救不活。
    {
        var sink: [512]u8 = undefined;
        var sink_writer = std.Io.Writer.fixed(&sink);
        const counts = keywordFallbackFromTranscript(&mem, null, null, &sink_writer, transcript, overturned_at - 50_000) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), counts.stale_statements);
        try std.testing.expectEqual(@as(usize, 0), counts.stored + counts.merged);
        const row = mem.findArena(a, old.id).?;
        try std.testing.expect(row.superseded());
        try std.testing.expectEqual(overturned_at, row.updated_at);
        try std.testing.expectEqual(@as(usize, 2), countMemories(&mem));
    }
    // 比推翻晚的（之后又亲口说了——当前会话退出时的兜底，或更晚的存档）：
    // 照常恢复。时间显式给：与推翻同一毫秒内的"现在"按不晚于推翻处理。
    {
        var sink: [512]u8 = undefined;
        var sink_writer = std.Io.Writer.fixed(&sink);
        const counts = keywordFallbackFromTranscript(&mem, null, null, &sink_writer, transcript, overturned_at + 50_000) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), counts.stored);
        try std.testing.expect(!mem.findArena(a, old.id).?.superseded());
    }
}

test "health check: a changed failing set is a new incident even when the count and the first rule are unchanged (2026-12-11)" {
    const alloc = std.testing.allocator;
    var monitor = runtime_monitor.RuntimeMonitor.init(alloc);
    var failures: std.ArrayList(runtime_rules.FailedCheck) = .empty;
    defer failures.deinit(alloc);

    // 429 + 上下文过线。
    monitor.context.api_rate_limited_count = 2;
    monitor.context.current_tokens = 90_000;
    monitor.context.max_tokens = 100_000;
    try monitor.runChecks(&failures);
    try std.testing.expectEqual(@as(usize, 2), failures.items.len);
    var prev: [2][]const u8 = undefined;
    for (failures.items, 0..) |f, i| prev[i] = f.rule_id;
    try std.testing.expect(!warnSetChanged(&prev, failures.items));

    // 还是两条、第一条（429）没变，第二条从上下文换成库损坏。
    monitor.context.current_tokens = 0;
    monitor.context.db_integrity_ok = false;
    var again: std.ArrayList(runtime_rules.FailedCheck) = .empty;
    defer again.deinit(alloc);
    try monitor.runChecks(&again);
    try std.testing.expectEqual(@as(usize, 2), again.items.len);
    try std.testing.expectEqualStrings(prev[0], again.items[0].rule_id);
    try std.testing.expect(warnSetChanged(&prev, again.items));
    // 条数变了、同一组换了顺序，都算变了；一模一样不算。
    try std.testing.expect(warnSetChanged(prev[0..1], again.items));
    var swapped = [2][]const u8{ prev[1], prev[0] };
    try std.testing.expect(warnSetChanged(&swapped, failures.items));
}

test "supersedes parsing ignores malformed shapes, short strings and repeats (2026-12-10)" {
    const alloc = std.testing.allocator;
    const reply = "{\"facts\":[{\"type\":\"project_context\",\"content\":\"提交前不用跑测试了，交给 CI\",\"supersedes\":\"not an array\"}," ++
        "{\"type\":\"project_context\",\"content\":\"构建统一走 release fast 档\",\"supersedes\":[42,\"ab\",{\"a\":1},\"提交前先跑单元测试，全过再提交\",\"提交前先跑单元测试，全过再提交\"]}]," ++
        "\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK;
    var out = try parseExtractionReply(alloc, reply);
    defer out.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), out.facts.items.len);
    try std.testing.expectEqual(@as(usize, 0), out.facts.items[0].supersedes.len);
    try std.testing.expectEqual(@as(usize, 1), out.facts.items[1].supersedes.len);
    try std.testing.expectEqualStrings("提交前先跑单元测试，全过再提交", out.facts.items[1].supersedes[0]);
}

test "existing-facts prompt lists fact rows only and refreshes after new facts land (2026-12-10)" {
    const alloc = std.testing.allocator;
    resetExistingPromptForTest();
    defer resetExistingPromptForTest();
    var tdb = try TestDb.open(alloc, "existing");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    try mem.store(fact("提交前先跑单元测试\n换行要抹掉", .project_context, util_time.nowMillis()));
    // 不是"说法"的行：反思（名字 reflection*）、已被推翻的行。
    try mem.store(.{
        .id = injection_mod.memoryId("工具调用频繁。", "feedback"),
        .mem_type = .feedback,
        .name = "reflection q=1 tools=7",
        .description = "on_query_complete",
        .content = "工具调用频繁。",
        .access_count = 0,
        .created_at = util_time.nowMillis(),
        .updated_at = util_time.nowMillis(),
    });
    var gone = fact("旧的说法已经被推翻了", .technical_fact, util_time.nowMillis());
    gone.description = "superseded:technical_fact";
    try mem.store(gone);

    // 进程刚启动的形状：seq == landed_batches（都是 0）。2026-12-11 真模型核对
    // 发现这个形状下清单根本不建——第一次补提拿不到"已有事实"，supersedes 在
    // 主路径上从不生效。
    existing_prompt_seq = landed_batches;
    refreshExistingPromptIfNeeded(alloc, &mem);
    try std.testing.expectEqualStrings("1. 提交前先跑单元测试 换行要抹掉\n", existing_prompt_buf);
    // 没有新事实落库：不重建。
    const before = existing_prompt_buf.ptr;
    refreshExistingPromptIfNeeded(alloc, &mem);
    try std.testing.expect(existing_prompt_buf.ptr == before);

    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "部署脚本统一用 deploy.sh"), .fact_type = .technical_fact, .importance = 0.85 });
    var sink: [512]u8 = undefined;
    var sink_writer = std.Io.Writer.fixed(&sink);
    _ = try applyLlmExtraction(&mem, null, null, &sink_writer, out);
    refreshExistingPromptIfNeeded(alloc, &mem);
    // 清单顺序 = 候选池顺序（最新更新在前）：刚落库的排第一。
    try std.testing.expectEqualStrings("1. 部署脚本统一用 deploy.sh\n2. 提交前先跑单元测试 换行要抹掉\n", existing_prompt_buf);
}

test "per-question retrieval skips one-word prompts and never returns superseded rows (2026-12-10)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "shortq");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    const now = util_time.nowMillis();
    const target = "继续之前先把 lint 跑一遍再提交代码";
    var ids: [2][16]u8 = @splat(@splat(0));
    ids[0][15] = 1;
    ids[1][15] = 2;
    try mem.store(.{ .id = ids[0], .mem_type = .project, .name = target[0..24], .description = "project_context", .content = target, .access_count = 0, .created_at = now, .updated_at = now });
    const beaten = "继续之前先把单元测试跑一遍再提交代码";
    try mem.store(.{ .id = ids[1], .mem_type = .project, .name = beaten[0..24], .description = "superseded:project_context", .content = beaten, .access_count = 0, .created_at = now, .updated_at = now });
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    // 「继续」这类一句话应答：不查（查出来的是靠通用二元组过线的噪声）。
    try std.testing.expect(retrieveRelated(&mem, alloc, arena.allocator(), "继续", &.{}) == null);
    try std.testing.expect(retrieveRelated(&mem, alloc, arena.allocator(), "  好的  ", &.{}) == null);
    const text = retrieveRelated(&mem, alloc, arena.allocator(), "继续之前先把 lint 跑一遍", &.{}) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "lint") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "单元测试跑一遍") == null);
}

test "extraction transcript starts with the user messages compaction took away (2026-12-10)" {
    const alloc = std.testing.allocator;
    var history: std.ArrayList(llm.Message) = .empty;
    defer {
        for (history.items) |m| {
            for (m.content) |b| {
                if (b == .text) alloc.free(@constCast(b.text));
            }
            alloc.free(@constCast(m.content));
        }
        history.deinit(alloc);
    }
    const kept = "What the user wrote earlier in this session (verbatim, oldest first; a later message supersedes an earlier one):\n" ++
        "<ziv:user-said>\n实现订单导入，验收是 1000 行 1 秒内导完\n</ziv:user-said>\n" ++
        "<ziv:user-said>\n测试文件别碰\n</ziv:user-said>\n\nKey facts kept through compaction:\n- 决定用 WAL 模式\n";
    try mkText(alloc, &history, .system, kept);
    try mkText(alloc, &history, .assistant, "[assistant] calls tool Bash");
    const tr = try renderExtractionTranscript(alloc, history.items);
    defer alloc.free(tr);
    // 用户原话在最前，各自成一条 [user] 行；保留块本身（system）不进转录。
    try std.testing.expect(std.mem.startsWith(u8, tr, KEPT_USER_HEADER ++ "[user] 实现订单导入，验收是 1000 行 1 秒内导完\n[user] 测试文件别碰\n"));
    try std.testing.expect(std.mem.indexOf(u8, tr, "Key facts kept") == null);
    try std.testing.expect(std.mem.indexOf(u8, tr, "<ziv:user-said>") == null);
}

test "MemoryForget requests are applied on the main thread: unique prefix deletes, ambiguous / pinned / missing do not (2026-12-10)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "forgetq");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    const now = util_time.nowMillis();
    const a1 = fact("构建统一用 zig build，不要用 make", .technical_fact, now);
    const a2 = fact("构建统一用 zig build，开 ReleaseFast", .technical_fact, now);
    const pinned = fact("提交前先跑单元测试，全过再提交", .project_context, now);
    try mem.store(a1);
    try mem.store(a2);
    try mem.store(pinned);
    try std.testing.expect(mem.setPinned(.project, pinned.id, true));

    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    // 队列里没有东西：什么都不做。
    applyForgetRequests(&mem, &aw.writer);
    try std.testing.expectEqual(@as(usize, 0), aw.written().len);

    try std.testing.expect(memory_forget.request("构建统一用 zig build")); // 两条同名开头：分不清
    try std.testing.expect(memory_forget.request("构建统一用 zig build，开 ReleaseFast")); // 恰好一条
    try std.testing.expect(memory_forget.request("提交前先跑单元测试，全过再提交")); // 置顶：不删
    try std.testing.expect(memory_forget.request("库里没有这一行，模型记错了"));
    applyForgetRequests(&mem, &aw.writer);
    try std.testing.expectEqual(@as(usize, 2), countMemories(&mem));
    const out = try alloc.dupe(u8, aw.written());
    defer alloc.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "记忆删除（模型请求）") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "分不清是哪一条") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "置顶的，不删") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "没有以这段文字开头的记忆") != null);
    // 取走了：再跑一次没有新输出。
    const n = aw.written().len;
    applyForgetRequests(&mem, &aw.writer);
    try std.testing.expectEqual(n, aw.written().len);
}

test "memory health: backlog probe counts archives, retries and give-ups; /memory shows both signals (2026-12-10)" {
    const alloc = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "backlog");
    defer fx.close();

    // 空目录：没有积压，backlogLine 为 null。
    const none = pendingBacklog(alloc, io);
    try std.testing.expectEqual(@as(usize, 0), none.archives);
    var buf: [320]u8 = undefined;
    try std.testing.expect(backlogLine(&buf, none, util_time.nowMillis()) == null);

    try pendingPut(io, PENDING_OLD_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_NEW_STEM ++ ".txt", PENDING_TRANSCRIPT);
    try pendingPut(io, PENDING_OLD_STEM ++ ".retry", "3 1799999999999");
    try pendingPut(io, PENDING_NEW_STEM ++ ".gaveup", "transport");
    const bl = pendingBacklog(alloc, io);
    try std.testing.expectEqual(@as(usize, 2), bl.archives);
    try std.testing.expectEqual(@as(?i64, try std.fmt.parseInt(i64, PENDING_OLD_STEM, 10)), bl.oldest_ms);
    try std.testing.expectEqual(@as(usize, 1), bl.retrying);
    try std.testing.expectEqual(@as(u64, 3), bl.max_retries);
    try std.testing.expectEqual(@as(usize, 1), bl.gave_up);
    const line = backlogLine(&buf, bl, try std.fmt.parseInt(i64, PENDING_OLD_STEM, 10) + 3 * 24 * 3600 * 1000) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.indexOf(u8, line, "2 archive(s) waiting for the LLM, oldest 3d ago") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "1 stuck retrying after gateway failures (up to 3 retries)") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "1 given up") != null);

    // /memory：最近学到新记忆的时间 + 积压行。
    _ = try applyLlmExtraction(&fx.mem, null, null, &fx.aw.writer, blk: {
        var out = LlmExtraction{};
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "构建统一用 zig build -Doptimize=ReleaseFast"), .fact_type = .technical_fact, .importance = 0.85 });
        break :blk out;
    });
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    try runMemoryCommand(alloc, &fx.mem, 0, &.{}, "", &aw.writer, null, io);
    const out = try alloc.dupe(u8, aw.written());
    defer alloc.free(out);
    const now = util_time.localDateTime(util_time.nowMillis());
    var today: [64]u8 = undefined;
    const date = try std.mem.print(&today, "last new memory learned: {d:0>4}-{d:0>2}-{d:0>2}", .{ now.year, now.month, now.day });
    try std.testing.expect(std.mem.indexOf(u8, out, date) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "extraction backlog: 2 archive(s)") != null);
    // 传 null 的 io：不看积压那一行。
    aw.writer.end = 0;
    try runMemoryCommand(alloc, &fx.mem, 0, &.{}, "", &aw.writer, null, null);
    try std.testing.expect(std.mem.indexOf(u8, aw.written(), "extraction backlog") == null);
    // 空库：never。
    var empty = TestDb.open(alloc, "backlog-empty") catch return error.TestUnexpectedResult;
    var emem = memory_mod.MemorySystem.init(alloc, &empty.db);
    try std.testing.expect(lastLearnedAt(&emem, alloc) == null);
    emem.deinit();
    empty.close(alloc);
}

test "lesson_learned rides the normal extraction path: project layer, typed, injected; keyword fallback never yields it (2026-12-11)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "lesson");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    const out = try parseExtractionReply(
        alloc,
        "{\"facts\":[{\"type\":\"lesson_learned\",\"content\":\"Bash 输出很长时要先接 tail 再跑，否则整个输出预算都花在刷屏上\"}," ++
            "{\"type\":\"lesson_learned\",\"content\":\"用户只打招呼时不要接着上一批继续写，先问要做什么\"}]," ++
            "\"entities\":[],\"relations\":[]}" ++ WINDOW_END_MARK,
    );
    var aw: std.Io.Writer.Allocating = .init(alloc);
    defer aw.deinit();
    const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out);
    try std.testing.expectEqual(@as(usize, 2), counts.stored);
    {
        const ents = try mem.episodic_mem.retrieveRecent(10);
        defer mem.episodic_mem.freeEntries(ents);
        try std.testing.expectEqual(@as(usize, 2), ents.len);
        for (ents) |e| {
            try std.testing.expectEqualStrings("lesson_learned", e.description);
            try std.testing.expect(e.mem_type == .project); // 教训是项目层的，不是跨项目的用户偏好
        }
    }
    // 提取提示词确实在问这一类。
    try std.testing.expect(std.mem.indexOf(u8, EXTRACT_INSTRUCTION, "lesson_learned is for what went wrong in THIS session") != null);
    // 注入照常。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const entries = try mem.retrieveTiersArena(arena.allocator(), 1000);
    const block = (try injection_mod.buildMemoryBlock(alloc, entries, 4000)).?;
    defer alloc.free(block.text);
    try std.testing.expect(std.mem.indexOf(u8, block.text, "先接 tail 再跑") != null);
    // 关键词兜底：任何触发词都不产出这一类。
    var engine = extraction_mod.ExtractionEngine.init(alloc);
    defer engine.deinit();
    const facts = try engine.extractFromMessage("user", "以后总是先看日志再决定怎么修复");
    defer {
        for (facts) |f| alloc.free(f.content);
        if (facts.len > 0) alloc.free(@constCast(facts));
    }
    for (facts) |f| try std.testing.expect(f.fact_type != .lesson_learned);
}

test "worth gate: greetings, progress reports and cut-off sentences never reach the store (2026-12-11)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "worthgate");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    const keep = "用户只是打招呼时先问要做什么，不要凭历史记忆接着写项目";
    const junk = [_][]const u8{
        "你好！要不要我先看看 PROGRESS.md，确认进度然后继续写？",
        "12/12 全绿。批次 19（持久化板块收尾）：memtable、fractal_tree 全部完成。",
        "确认根因：回代必须按主元列降序。修复正式文件：",
        "助手名为 Ziv，是在用户终端工作的 AI 编程代理。",
    };

    // 模型提取：一条值得留 + 四条噪声 → 只有那条进库，其余计数。
    {
        var out = LlmExtraction{};
        try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, keep), .fact_type = .user_preference, .importance = 0.85 });
        for (junk) |j| try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, j), .fact_type = .project_context, .importance = 0.85 });
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        const counts = try applyLlmExtraction(&mem, null, null, &aw.writer, out); // 接管 out 的释放
        try std.testing.expectEqual(@as(usize, 1), counts.stored);
        try std.testing.expectEqual(@as(usize, 4), counts.filtered);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "[过滤]") != null);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "助手名为") == null); // 被拒的原文不进提示
    }
    try std.testing.expectEqual(@as(usize, 1), countMemories(&mem));

    // 关键词兜底走同一个门：全是旁白就一条不入库，也没有"已保存"。
    // （storeCandidates 先按 φ 选前 target 条再入库，所以被拒的条数是 target。）
    {
        var candidates: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
        defer freeCandidates(alloc, &candidates);
        for (0..2) |_| {
            for (junk[0..4]) |j| try candidates.append(alloc, .{ .content = try alloc.dupe(u8, j), .fact_type = .technical_fact, .importance = 0.7 });
        }
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        const counts = try storeCandidates(&mem, null, &aw.writer, candidates.items, null);
        try std.testing.expectEqual(@as(usize, 0), counts.stored);
        // 过滤在 φ 之前：8 条全被判掉，一条都没轮到 φ 的名额（审查修正前是
        // 先取 φ 的 4 条再过滤，另外 4 条噪声白白占着名额）。
        try std.testing.expectEqual(candidates.items.len, counts.filtered);
        try std.testing.expect(std.mem.indexOf(u8, aw.written(), "Saved") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), countMemories(&mem));
    // 提取提示词也交代了这一类不要提。
    try std.testing.expect(std.mem.indexOf(u8, EXTRACT_INSTRUCTION, "progress reports or self-description") != null);
}

test "extraction transcript: the previous summary (user role, model-written) is not rendered as user speech (2026-12-11 审查)" {
    const alloc = std.testing.allocator;
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .system, "You are Ziv");
    try mkText(alloc, &history, .user, compaction.SUMMARY_PREFIX ++ "\n\n1. Primary Request: build the parser\n2. Key Technical Concepts: recursive descent");
    try mkText(alloc, &history, .assistant, "收到");
    try mkText(alloc, &history, .user, "以后注释一律写中文");
    const transcript = try renderExtractionTranscript(alloc, history.items);
    defer alloc.free(transcript);
    try std.testing.expect(std.mem.indexOf(u8, transcript, compaction.SUMMARY_PREFIX) == null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "Primary Request") == null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[user] 以后注释一律写中文") != null);
    try std.testing.expect(std.mem.indexOf(u8, transcript, "[assistant] 收到") != null);
}

test "session signals: only what went wrong is written, as counts, after the transcript; keyword fallback ignores the section (2026-12-11)" {
    const alloc = std.testing.allocator;
    var bus = task_mod.EventBus.init(alloc);
    defer bus.deinit();

    // 没出过错：没有这一段（例行事件不算）。
    try std.testing.expect(sessionSignalsText(alloc, &bus, null) == null);
    bus.emit(.{ .user_query_start = {} });
    bus.emit(.{ .memory_updated = .{ .stored = 2 } });
    bus.emit(.{ .knowledge_updated = .{ .added = 1 } });
    bus.emit(.{ .lessons_produced = .{ .count = 1, .background = false } });
    try std.testing.expect(sessionSignalsText(alloc, &bus, null) == null);
    try std.testing.expect(sessionSignalsText(alloc, null, null) == null);

    bus.emit(.{ .error_detected = .{ .errors = 1 } });
    bus.emit(.{ .error_detected = .{ .errors = 1 } });
    bus.emit(.{ .task_completed = .{ .jobs = 6 } });
    bus.emit(.{ .task_failed = .{ .ok = 0, .failed = 3 } });
    bus.emit(.{ .budget_burned = {} });
    bus.emit(.{ .user_concern_raised = {} });
    // 健康检查告警：规则名来自监控自己的计数（环里只有个数）。
    var monitor = runtime_monitor.RuntimeMonitor.init(alloc);
    monitor.context.current_tokens = 90_000;
    monitor.context.max_tokens = 100_000;
    var failures: std.ArrayList(runtime_rules.FailedCheck) = .empty;
    defer failures.deinit(alloc);
    _ = try monitor.runChecksCounted(&failures);
    bus.emit(.{ .resource_warning = .{ .failed_checks = 1 } });

    const text = sessionSignalsText(alloc, &bus, &monitor) orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, SIGNALS_HEAD));
    try std.testing.expect(std.mem.indexOf(u8, text, "- tool errors: 2\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- subagent jobs: 3 of 9 failed\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- reasoning exhausted the output budget and the request had to be resent: 1 time(s)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- the user interrupted the assistant mid-generation (Esc): 1 time(s)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "- runtime warnings from the periodic health checks: 1 (context_overflow x1)\n") != null);
    // 例行事件不出现。
    try std.testing.expect(std.mem.indexOf(u8, text, "user query") == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "memories stored") == null);
    // 没有监控可问：如实说规则名拿不到。
    const no_mon = sessionSignalsText(alloc, &bus, null).?;
    defer alloc.free(no_mon);
    try std.testing.expect(std.mem.indexOf(u8, no_mon, "rule names unavailable") != null);

    // 进存档：在转录之后；关键词兜底不把这一段当成发言来扫。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var io_state = std.Io.Threaded.init(arena.allocator(), .{});
    defer io_state.deinit();
    const io = io_state.io();
    var fx: PendingFixture = undefined;
    try fx.open(alloc, io, "signals");
    defer fx.close();
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    try mkText(alloc, &history, .user, PENDING_TRANSCRIPT);
    // 没有模型：先跑关键词兜底（转录里的那一条偏好入库），再存档。
    sessionEndExtraction(&fx.mem, null, &history, &bus, &fx.aw.writer, null, alloc, io, null, 2048, &monitor);
    {
        const files = try pendingListing(alloc, io);
        defer alloc.free(files);
        const txt_at = std.mem.indexOf(u8, files, ".txt") orelse return error.TestUnexpectedResult;
        var name_start = txt_at;
        while (name_start > 0 and files[name_start - 1] != ' ') name_start -= 1;
        const body = try pendingRead(alloc, io, files[name_start .. txt_at + 4]);
        defer alloc.free(body);
        const tr_at = std.mem.indexOf(u8, body, PENDING_TRANSCRIPT).?;
        const sig_at = std.mem.indexOf(u8, body, SIGNALS_HEAD).?;
        try std.testing.expect(tr_at < sig_at);
        try std.testing.expect(std.mem.indexOf(u8, body, "- tool errors: 2\n") != null);
        // 拿这份带信号的存档跑兜底：信号段不出事实（还是转录里那一条）。
        var sink: [512]u8 = undefined;
        var sink_writer = std.Io.Writer.fixed(&sink);
        const counts = keywordFallbackFromTranscript(&fx.mem, null, null, &sink_writer, body, null) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 1), counts.stored + counts.merged);
        try std.testing.expectEqual(@as(usize, 1), countMemories(&fx.mem));
        const ents = fx.mem.episodic_mem.retrieveRecent(10) catch return error.TestUnexpectedResult;
        defer fx.mem.episodic_mem.freeEntries(ents);
        for (ents) |e| {
            try std.testing.expect(std.mem.indexOf(u8, e.content, "tool errors") == null);
        }
    }
}

test "second-round review: user speech keeps its shape on the keyword path; the old summary is not scanned; supersede matches flattened rows (2026-12-11)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "round2");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();

    // (a) 关键词兜底：用户原话里带"让我先"「我是一名 AI 训练师」——内容类的规则
    // 不适用，只查形状。没有模型时这条路是唯一来源，此前这两句会被挡掉。
    var history: std.ArrayList(llm.Message) = .empty;
    defer freeTextHistory(alloc, &history);
    // 上一版摘要（user 角色、模型写的）夹在中间：不当用户发言扫。
    try mkText(alloc, &history, .system, "You are Ziv");
    try mkText(alloc, &history, .user, compaction.SUMMARY_PREFIX ++ "\n\n1. Primary Request: always use tabs\n2. never commit to main");
    try mkText(alloc, &history, .assistant, "好的");
    try mkText(alloc, &history, .user, "以后提交前让我先看一遍 diff，不要直接推。");
    {
        var candidates: std.ArrayList(extraction_mod.ExtractedFact) = .empty;
        defer freeCandidates(alloc, &candidates);
        try collectHistoryCandidates(alloc, &history, &candidates);
        // 摘要里的 always / never 不产候选；用户那句产一条，带 from_user。
        try std.testing.expectEqual(@as(usize, 1), candidates.items.len);
        try std.testing.expect(candidates.items[0].from_user);
        try std.testing.expect(std.mem.indexOf(u8, candidates.items[0].content, "让我先看一遍") != null);
        var aw: std.Io.Writer.Allocating = .init(alloc);
        defer aw.deinit();
        const counts = try storeCandidates(&mem, null, &aw.writer, candidates.items, null);
        try std.testing.expectEqual(@as(usize, 1), counts.stored);
        try std.testing.expectEqual(@as(usize, 0), counts.filtered);
    }

    // (b) 库里那一行带换行：清单里抹成空格，模型照清单回抄，照样对得上。
    const now = util_time.nowMillis();
    try mem.store(.{ .id = @splat(5), .mem_type = .project, .name = "r", .description = "project_context", .content = "部署步骤：\n先跑迁移，再重启服务", .access_count = 0, .created_at = now, .updated_at = now });
    resetExistingPromptForTest();
    defer resetExistingPromptForTest();
    refreshExistingPromptIfNeeded(alloc, &mem);
    try std.testing.expect(std.mem.indexOf(u8, existing_prompt_buf_for_test(), "部署步骤： 先跑迁移，再重启服务") != null);
    try std.testing.expect(std.mem.indexOf(u8, existing_prompt_buf_for_test(), "\n先跑迁移") == null); // 换行不在清单里
    var out = LlmExtraction{};
    try out.facts.append(alloc, .{ .content = try alloc.dupe(u8, "部署改为蓝绿发布，不再重启服务"), .fact_type = .project_context, .importance = 0.85 });
    const olds = try alloc.alloc([]const u8, 1);
    olds[0] = try alloc.dupe(u8, "部署步骤： 先跑迁移，再重启服务");
    out.facts.items[0].supersedes = olds;
    var aw2: std.Io.Writer.Allocating = .init(alloc);
    defer aw2.deinit();
    const c2 = try applyLlmExtraction(&mem, null, null, &aw2.writer, out); // 接管 out 的释放
    try std.testing.expectEqual(@as(usize, 1), c2.superseded);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const row = mem.findArena(arena.allocator(), @splat(5)).?;
    try std.testing.expect(row.superseded());
}

/// 测试用：当前的"已有事实"清单（给上面的断言看）。
fn existing_prompt_buf_for_test() []const u8 {
    return existing_prompt_buf;
}

test "vector index is rebuilt when the rows were embedded by an older algorithm (2026-12-11 审查)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "vecreindex");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    try std.testing.expect(tdb.db.vec_ready);
    const now = util_time.nowMillis();
    try mem.store(.{ .id = @splat(4), .mem_type = .project, .name = "w", .description = "project_context", .content = "数据库统一用 WAL 模式，不要改成 delete 模式", .access_count = 0, .created_at = now, .updated_at = now });
    // 入库时按现在的算法建了索引、打了版本标记：不用重建。
    try std.testing.expect(vec_dedup.indexIsCurrent(&tdb.db));
    try std.testing.expectEqual(@as(usize, 0), reindexVectorsIfNeeded(&mem));
    var hits: [2]vec_dedup.Hit = undefined;
    try std.testing.expectEqual(@as(usize, 1), vec_dedup.knn(&tdb.db, "sqlite 用什么 journal 模式", &hits));

    // 老库的形状：有向量、版本标记是旧算法。
    try tdb.db.exec("UPDATE vec_meta SET value = 'old-algo'");
    try std.testing.expect(!vec_dedup.indexIsCurrent(&tdb.db));
    try std.testing.expectEqual(@as(usize, 1), reindexVectorsIfNeeded(&mem));
    try std.testing.expect(vec_dedup.indexIsCurrent(&tdb.db));
    // 重建之后索引里还是那一行（没有丢、没有多）。
    try std.testing.expectEqual(@as(usize, 1), vec_dedup.knn(&tdb.db, "sqlite 用什么 journal 模式", &hits));
    const want_id: [16]u8 = @splat(4);
    try std.testing.expectEqual(want_id, hits[0].id);
    try std.testing.expectEqual(@as(usize, 0), reindexVectorsIfNeeded(&mem)); // 再跑一次：无事可做

    // 重建到一半被杀的形状（2026-12-15）：标记是旧的、表清过、只写回了一部分行。
    // indexMemoryNoMark 不动标记 → indexIsCurrent 仍为假 → 下次启动重做。
    try tdb.db.exec("UPDATE vec_meta SET value = 'old-algo'");
    vec_dedup.clearIndex(&tdb.db);
    vec_dedup.indexMemoryNoMark(&tdb.db, @splat(4), "数据库统一用 WAL 模式，不要改成 delete 模式");
    try std.testing.expect(!vec_dedup.indexIsCurrent(&tdb.db));
    try std.testing.expectEqual(@as(usize, 1), reindexVectorsIfNeeded(&mem));
    try std.testing.expect(vec_dedup.indexIsCurrent(&tdb.db));

    // 兜底：标记是新的、但有一行没有向量（任何原因漏建的）→ 只补缺的那一行。
    try tdb.db.exec("DELETE FROM vec_memories");
    try std.testing.expect(!vec_dedup.isIndexed(&tdb.db, @splat(4)));
    try std.testing.expectEqual(@as(usize, 1), reindexVectorsIfNeeded(&mem));
    try std.testing.expect(vec_dedup.isIndexed(&tdb.db, @splat(4)));
    try std.testing.expectEqual(@as(usize, 1), vec_dedup.knn(&tdb.db, "sqlite 用什么 journal 模式", &hits));
    try std.testing.expectEqual(@as(usize, 0), reindexVectorsIfNeeded(&mem));
}

test "/memory search: keyword hits first, then close-in-wording rows read back from the vector index (2026-12-11)" {
    const alloc = std.testing.allocator;
    var tdb = try TestDb.open(alloc, "memsearch_cmd");
    defer tdb.close(alloc);
    var mem = memory_mod.MemorySystem.init(alloc, &tdb.db);
    defer mem.deinit();
    const now = util_time.nowMillis();
    try mem.store(.{ .id = @splat(1), .mem_type = .project, .name = "w", .description = "project_context", .content = "数据库统一用 WAL 模式，不要改成 delete 模式", .access_count = 0, .created_at = now, .updated_at = now });
    // 第二条更新得更晚：库序（新的在前）里它排在第一条前面。
    try mem.store(.{ .id = @splat(2), .mem_type = .project, .name = "g", .description = "user_preference", .content = "用户只是打招呼时不要接着写项目，必须等待明确的任务指令", .access_count = 0, .created_at = now, .updated_at = now + 1000 });
    try std.testing.expect(tdb.db.vec_ready);

    const run = struct {
        fn cmd(al: std.mem.Allocator, m: *memory_mod.MemorySystem, injected: usize, ids: []const [16]u8, args: []const u8) ![]u8 {
            var aw: std.Io.Writer.Allocating = .init(al);
            defer aw.deinit();
            try runMemoryCommand(al, m, injected, ids, args, &aw.writer, null, null);
            return al.dupe(u8, aw.written());
        }
    }.cmd;

    // 关键词命中；太短的词不查相近（向量只由几个通用二元组构成）。
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search WAL");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Matching memories") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "WAL 模式") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "close in wording") == null);
    }
    // 空格分开的多个关键词：含任一个就命中，命中多的排前面。
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search 模式 打招呼");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Matching memories — most keyword hits first (2 of 2)") != null);
        // 两条各命中一个关键词：保持库序（新的在前）。
        try std.testing.expect(std.mem.indexOf(u8, out, "打招呼时不要接着写项目").? < std.mem.indexOf(u8, out, "WAL 模式").?);
    }
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search delete 模式");
        defer alloc.free(out);
        // 只有第一条含这两个词；11 字节不到相近的门槛，不补相近。
        try std.testing.expect(std.mem.indexOf(u8, out, "Matching memories — most keyword hits first (1 of 1)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "WAL 模式") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "打招呼时不要接着写项目") == null);
    }
    // 没有关键词命中，但词面相近——读的是向量索引。
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search 用户打招呼的时候希望怎么做");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Matching memories") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, "close in wording (vector index)") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "打招呼时不要接着写项目") != null);
    }
    // 关键词命中之外再补相近的（不重复）。
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search delete 用户打招呼的时候希望怎么做");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "Matching memories") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "Close in wording (vector index, no keyword)") != null);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, out, "WAL 模式"));
    }
    // 都没有：如实说。
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "search kubernetes ingress controller");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "No memory contains") != null);
    }
    // 状态行：哪一层在哪里读。
    {
        // 块建成时有两条（id 1、2）；之后 id 1 被删、又落了一条新的（id 3，在块外）：
        // 块外 = 2 − 1 = 1。拿建块时的条数（injected = 2）去减会算成 0、把这一行吞掉。
        try std.testing.expect(mem.forget(.project, @splat(1)));
        try mem.store(.{ .id = @splat(3), .mem_type = .project, .name = "n", .description = "technical_fact", .content = "新建的索引文件要加进 .gitignore", .access_count = 0, .created_at = now + 2000, .updated_at = now + 2000 });
        const out = try run(alloc, &mem, 2, &.{ @splat(1), @splat(2) }, "");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "session rules (working memory): 0") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "outside the memory block: 1 of 2 memories") != null);
    }
    _ = mem.captureSessionRule("以后注释一律写中文。", now);
    {
        const out = try run(alloc, &mem, 2, &.{ @splat(2), @splat(3) }, "");
        defer alloc.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "session rules (working memory): 1") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, "outside the memory block") == null); // 两条都在块里
    }
    mem.clearSessionRules();
    memory_mod.working.clearPublished();
}
