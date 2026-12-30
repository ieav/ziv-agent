# Ziv 待办事项 & 待确认问题

## 待确认问题

### P1: Claude API 实际调用未接入
- **状态**: ✅ 已完成
- **描述**: Claude 后端已实现 (claude.zig)，REPL 已接入 LLM 调用，支持 `/model` 命令运行时切换模型

### P2: SQLite 未集成
- **状态**: ✅ 已完成
- **描述**: deps/sqlite3/ 下已有 amalgamation 文件，build.zig 编译配置完成

### P3: Zig 0.16 API 适配
- **状态**: ✅ 已完成
- **已解决**: build.zig 模块系统、I/O Threaded、ArrayList unmanaged、print 格式、Sha256.init(.{})
- **最新修复**: std.time.milliTimestamp (10 文件 19 处 → util/time.zig nowMillis)、ArrayList.init(allocator) (13 文件 33 处 → .empty)、unused parameter 警告 (3 处)

### P4: util/uuid.zig 中 std.crypto.random 兼容性
- **状态**: ✅ 已解决（P13 重写为 ChaCha20+SplitMix64，见 util/uuid.zig；2026-10-29 审计复核关闭）

### P5: checkpoint/file_history.zig 实际备份逻辑
- **状态**: ✅ 已完成
- **描述**: trackEdit() 实现了完整的文件备份（读文件→SHA256→写入备份），restoreSnapshot() 实现了文件恢复和新文件删除。rollback.zig 三个核心方法全部实现。repl.zig 集成了自动备份和 /rewind 文件恢复。

### P6: ripgrep 工具的实际调用
- **状态**: ✅ 已完成
- **描述**: subprocess.zig 的 isAvailable() 修复为 PATH 遍历查找，不再使用 std.testing.allocator。ripgrep 封装（ripgrep.zig）已适配 Zig 0.16 std.Io API。

### P7: config.zig 中的 readFileAlloc API
- **状态**: ✅ 已解决（config 加载链 P26/P27 端到端验证通过；2026-10-29 审计复核关闭）

### P8: streamDelimiter 不消费分隔符
- **状态**: ✅ 已完成
- **描述**: Zig 0.16 的 `std.Io.Reader.streamDelimiter` 不消费分隔符，需在每次调用后 `r.toss(1)`。已修复 repl.zig 中全部 15 个调用点。这是导致"执行一条命令就退出"的根因。

### P9: switchModel 悬空指针
- **状态**: ✅ 已完成
- **描述**: switchModel 把 model_name 指向 line_buf 局部变量，下次循环变成悬空指针。改为 model_name_buf[64]u8 内部缓冲区 + modelName() 方法。

### P10: ANTHROPIC_BASE_URL / OPENAI_BASE_URL 未读取
- **状态**: ✅ 已完成
- **描述**: config.zig 新增 anthropic_base_url 和 openai_base_url 字段，从环境变量 ANTHROPIC_BASE_URL / OPENAI_BASE_URL 读取，创建 Provider 时传入自定义 base URL。

### P11: Zig 0.17.0 升级
- **状态**: ✅ 已完成 (2026-10-26)
- **描述**: Homebrew zig 0.16.0 → 0.17.0。修复两类破坏性变更：
  1. `@cImport` 移除 → 新增 `src/storage/sqlite_c.zig` 手写 extern 绑定（13 个符号），database.zig 改 import，调用点微调 3 处；
  2. 数组重复语法 `[_]T{v} ** n` 移除 → `@splat`（file_history / phi_condense ×2 / pi_ring / memoize 共 5 处）。
  build / test 3/3 / REPL 冒烟全过。
- **同日收尾 (2026-10-26)**: `zig fmt` 0.17 已执行（91 文件重排，并自动升级 `@intFromEnum/@enumFromInt` → `@backingInt/@fromBackingInt` 共 12 处，零残留）；版本字符串修正（main.zig banner → v0.3.0、`/version` 改为动态取 `builtin.zig_version_string`、USAGE.md 环境表 → Zig 0.17.0，删除"版本号不一致"已知问题条目）；ZLS 经 zvm 升级至 0.17.0（zls 0.17.0 发布于 2026-10-19，已适配 zig 0.17）。
- **剩余遗留**: `std.fmt.allocPrint`（65 处）0.17 弃用、0.18 移除 → 需迁移至 `Allocator.print`，建议 0.18 发布前一次性处理。**（✅ P20 首次清零；2026-12-01 复查发现回流至 135 处，已二次清零，见 P42；同类债 `std.fmt.bufPrint` 217 处此前从未登记，同日清零，见 P43）**

### P12: 测试套件从未真正运行（重大发现）+ T1.1 episodic 参数化
- **状态**: ✅ 已完成 (2026-10-26)
- **发现**: main.zig 的 `pub const xxx = @import(...)` 是懒分析（无引用不执行），test 声明从未被收集——**`zig build test` 自仓库建立以来一直 0 测试空转却报"全绿"**。实证方法：往 integration.zig 现有测试塞必失败断言，套件依然通过。
- **修复 1（测试基础设施）**: main.zig 增加 `test { _ = @import(...) }` 聚合块，首次激活 77 个测试。
- **修复 2（激活暴露的 18 个历史失败）**:
  - 0.17 死代码路径编译错误：ArrayList unmanaged 迁移残留 8 文件（.init→.empty、append/deinit 带 allocator）、dupeZ→dupeSentinel、std.fs.cwd→std.Io.Dir（fs_ops 重写为自带 Io 实例）、@ptrFromInt 对齐检查拒绝 SQLITE_TRANSIENT（-1）→ 改 SQLITE_STATIC 语义、`error` 关键字 enum 标签、std.sort 比较器改值语义、Writer.Allocating 适配
  - 运行时真 bug：SSE 分隔符索引越界（findDoubleNewline 返回位置语义错误）+ drain() 事件字符串所有权泄漏、MPSC deinit 残留 tail 节点泄漏、self_diagnostic root_cause 悬垂指针（指向已释放的 gaps 缓冲）+ 静态字面量 free → bus error、util/time formatIso 有符号整型补零输出 '+' 号（转无符号修复）
  - 测试自身错误：phi_condense 两测试期望自相矛盾（949.28 不可能同时 round 出 618 和 950，按 round 修正为 949）、KnowledgeGraph 硬编码 id 0（AUTOINCREMENT 从 1 起，改用返回值）、DecisionTrace 测试双重 free、researcher.research 依赖真网络标记 SkipZigTest
- **修复 3（T1.1 本体）**: episodic.zig store/retrieveRecent/touch 全部改 prepared statement（sqlite_c.zig 增补 bind/column API、database.zig 新增 Statement 封装）；retrieveRecent 从空桩变为完整实现（含所有权契约 freeEntries）；注入载荷 `'; DROP TABLE memories;--` 往返测试通过。
- **结果**: **76 pass / 1 skip / 77 total 全绿**；主程序 build + REPL 冒烟正常。

### P13: 测试聚合不传递 + 第二波 0.17 迁移（M2 前置收尾）
- **状态**: ✅ 已完成 (2026-10-26)
- **发现**: P12 的聚合块经 mod.zig 只收集了 77/168 个测试（`_ = @import("x/mod.zig")` 不会传递收集子文件测试——pub const 仍是懒分析）。改为逐文件列出全部 60 个含测试文件后激活 170 个测试，又暴露 40+ 个从未编译/运行的历史问题。
- **修复（0.17 死路径编译错）**: working/reflection/message/extraction/orchestration 的 ArrayList 残留、uuid 的 `std.crypto.random`（改 ChaCha+SplitMix64 种子：时钟^栈地址^调用序号）、thread_pool/monitor 的 `Thread.Condition/Mutex`（移入 std.Io；worker 空闲等待改 nanosleep 轮询，MPSC 本就无锁）、lockfile/tempfile/find_executable 的 `std.fs.cwd`（Io 化重写）、`Target.current`→`builtin.target`、`fmtSliceHexLower`→`{x}` 格式、`eqlCaseInsensitiveASCII`→`ascii.eqlIgnoreCase`、PiRingBuffer 补 `getOldest`、json.Value union `.null` 初始化。
- **修复（运行时真 bug）**: `getStringField/getIntField` 无 union 标签守卫（.null 输入 panic）、`bashIsDestructive` 缺 command 误判破坏性、parseResponse 的 JSON DOM 永不释放（CompleteResponse 增 `dom_arena` + `free()`；repl 侧因 history 引用 DOM 暂不调用，记为已知债）、WorkingMemory.store 改持有防御拷贝（调用方可传字面量）、extraction 移交事实所有权、json_helpers.parse 改返回 `Parsed(Value)`。
- **修复（测试自身错）**: hash 测试抄错 SHA-256 向量（digest[1]=0xf2）、path 扩展名测试要求复合后缀（impl 改首点语义）、tokens 测试按词数但 impl 是 len/4（以 impl 为准）、phi/compaction 两测试对 condensationTarget(100) 期望互斥（61.8 不可能同时 floor 出 62 和 61，统一 floor 语义）、classifier 测试 `.null` 输入无意义（改真实 `rm -rf /` 输入）。
- **结果**: **169 pass / 1 skip / 170 total 全绿**；主程序 build + REPL 冒烟正常。

### P14: M2 记忆闭环（v0.3.x 核心能力）
- **状态**: ✅ 已完成 (2026-10-26)
- **T3.1 会话结束提取**: repl 在 `/quit` 与 `/clear` 前调用 `extractSessionMemories`——遍历 history 的 user/assistant 文本块 → 启发式提取（extraction.zig，含中英关键词：prefer/always/never/不要/总是/喜欢/解决/修复…）→ `MemorySystem.store` 入 SQLite（`.ziv/memory.db`，含 runMigrations）。extraction 层新增同内容去重（一条消息命中多启发式只存一条）。
- **T3.2 重启加载注入**: repl 启动时 `retrieveRecent(20)` → 新增 `memory/injection.zig` 的 `buildMemoryBlock` 拼装注入块，追加为 system message 的第二个 ContentBlock；`[INF] memory: injected N entries` 日志可审计。
- **T3.3 预算截断**: 注入块 token 预算 800（util/tokens 估算），逐条累计、超预算即停、至少保 1 条；name/content 各截 48/200 字符。
- **T3.4 端到端验证**: 自动化测试 3 个（空入参 null / 预算截断含关键词 / 库存-重载-注入闭环）+ 人工两段式验证通过：会话1 存 1 条 → 重启注入 1 条 → 库中记录可查。
- **修复过程中的真 bug**: 初版没跑 `runMigrations()`（表不存在、facade 吞错、"Saved N" 计数虚高假阳性）——已修：migrations 失败则禁用记忆并告警。
- **已知限制（后续迭代）**: ① 注入排序按 recency，相似度检索（向量化）留到 M4/M8；② memory facade 的 store 对 episodic 失败只打 warning 不上报；③ repl 内 CompleteResponse 因 history 引用 DOM 暂不调用 free()（会话级泄漏，P13 已记）。

### P15: 既有功能闭环验收（M4 前实测审计）
- **状态**: ✅ 已完成 (2026-10-26)
- **验收矩阵**: A 记忆跨会话重复 / B `/rewind` 实测 / C 管道多行 / D `/stats`·`/context`·`/undo`·`/compact` 冒烟。
- **A 发现并修复**: 同一句话跨会话重复入库（`memoryId` 混入时间戳导致同内容 id 不同）→ 改纯内容双 Wyhash id + episodic INSERT 改 `INSERT OR REPLACE`（幂等 upsert，重复提及自动刷新 updated_at，配合 recency 排序合理）。复验：两会话同句 → 库中 1 条、0 重复。
- **B 发现并修复**: `/rewind` 语义为"跳到该操作**之后**"，选最新操作永远无事可回滚 → rollback.zig 增加 `session_start_op_id` 全零哨兵（preview/rollbackTo 对其撤销全部），列表新增 `[0] Session start (undo all file changes)`。复验：FileWrite MODIFIED → /rewind 0 → y → 文件恢复 ORIGINAL。
- **C 洗清**: 管道多行**实测正常**（P8 修 streamDelimiter 时已顺带修好），USAGE §9.3 对应已知问题为陈旧信息，已删除。
- **D 顺带修复**: `/context` 输出 `61.8%%` 双百分号转义错误 → `%`。四命令冒烟均正常。
- **备注**: `/rewind` 的序号选择与 y/N 确认在管道模式下会消费后续输入行——属交互式命令在管道场景的固有行为，不视为缺陷。

### P16: M4 反思接入
- **状态**: ✅ 已完成 (2026-10-26)
- **T4.1 反思触发**: repl 会话内维护"反思窗口"（最近 20 条查询 dupe + 工具/错误计数）；每轮 agent 交换结束调用 `shouldReflect()`（每 10 轮或 π×10min 间隔触发）；`/quit` 时若窗口非空强制触发（on_session_end）。`reflect()` 增加 trigger 参数。
- **T4.2 经验入库**: 反思产出的 insights 以 `.feedback` 类型记忆入库（`INSERT OR REPLACE` 幂等），下一会话自动注入 system prompt——反思经验跨会话生效。`executeAndRecord` 改为返回 `!bool`（是否出错）供错误率计算。
- **T4.3 /memory 命令**: 展示本会话注入条数 + 最近 5 条库存（类型 + 名称）；`/help` 已收录。
- **实测**: 单查询会话 → /quit → `[Reflection] 交互质量良好…` + 提取 1 条；重启注入 2 条（reflection + 提取记忆）；`/memory` 列表正确。
- **触发提示**: 反思窗口计入的是"发给 LLM 的输入"（命令不计）；无 API key 时 LLM 调用失败但查询已入窗，反思照常触发。

### P17: 代码审查（业务链闭环，code-review-skill）
- **状态**: ✅ 已完成 (2026-10-26)，3 项发现全部修复
- **🔴 R1 config UAF（P13 引入的回归）**: `json_helpers.parse` 改返回 `Parsed(Value)` 后，`loadJsonIntoSettings` 把 default_model/api_keys/system_prompt 以**指向解析域的切片**存入 settings，函数返回 DOM 即释放 → use-after-free。修复：全部字段 `allocator.dupe`。实测：临时 settings.json 指定 llama3.2 → 启动后提示符与 /model 正确显示（验证后清理配置，净零）。
- **🔴 R2 回滚哨兵溢出崩溃（P15 引入）**: `rollbackTo` 尾部 `target_idx.? + 1` 对 session_start 哨兵（maxInt）是 usize 溢出 → debug 构建 panic。**P15 验收时输出被截断掩盖了崩溃**（文件恢复≠全链路无恙，局部验证陷阱实证）。修复：`keep_count` 显式分支计算。复验：Restored → (1 restored, 0 errors) → /quit Goodbye 全程无崩。
- **🟡 R3 流式事件泄漏（P13 drain 语义变更未同步调用方）**: drain 改为所有权移交后，claude/openai 的 stream() 只 free 切片不 free 事件字符串 → 每个流式响应泄漏。修复：调用方补齐 event/data/id 三字段释放。
- **链路复核结论**: 记忆链（提取→入库→注入→/memory）、反思链（窗口→触发→入库→跨会话注入）、回滚链（备份→预览→恢复→日志收缩）、配置链（读→解析→dupe→使用）全链绿；测试 170+ 全绿；fmt 0。

### P18: 迭代二（T1.3 权限匹配 / M5 WebSearch / M3 知识浓缩）
- **状态**: ✅ 已完成 (2026-10-26)
- **T1.3 权限规则模式匹配**: 修正两处逻辑——带 pattern 的 deny 规则原先是"无视 pattern 直接拒绝"、allow 规则同样"无视 pattern 直接放行"；现改为 glob 匹配 `command`/`path` 字段（glob_match）：deny pattern 命中才拒、allow pattern 命中才放、不命中继续走管道，无 pattern 保持 blanket 语义。8 用例表驱动测试覆盖 blanket/pattern 命中/未命中/无字段路径。
- **M5 WebSearch 接入**: tools/web_search.zig 从桩接线到 knowledge/search.zig 的真实现；后端选择 BRAVE_API_KEY 有则 Brave、否则 DDG 免 key。**三层深挖修复**（该 HTTP 路径从未运行过）：① `readAlloc` 按定长读 → 改逐块拼接（allocRemaining 对 DDG 缺 chunked terminator 的流报 EndOfStream）；② DDG 响应**不带 Content-Encoding 头但 body 是 gzip** → 魔数嗅探（\x1f\x8b）+ flate.Decompress 透明解压；③ HTML 解析标记 `<a class="result__a"` 与真实页 `<a rel="nofollow" class="result__a"` 属性顺序不符 → 改按 class 匹配。实测 DDG 返回 ziglang.org 真实结果。
- **M3 知识浓缩（最小闭环版）**: ① T1.2 KnowledgeGraph 全参数化（addNode/addEdge prepared，pruneWeakEdges/nodeCount 从"永远返回 0"的桩变真实现，sqlite3_changes/bind_double 补进绑定层）；② φ 浓缩接入提取管线：候选 facts 按重要性排序后只保 condensationTarget(n)（61.8%）；③ e 衰减接入注入排序：decayScore = e^(-age/30天)，30 天 ≈ 36.8%（DESIGN 验证 #6 达成），注入块按新鲜度排序（新增 2 个单测）。
- **验证**: 全量测试绿（含新增 permission 表驱动 ×8、graph 真实现断言、decay 双测）；REPL 实测 WebSearch/提取/φ 过滤路径正常。

### P19: 迭代三（M6 Task 打通 / M7 编排并行 / M8 自诊断+研究接入）
- **状态**: ✅ 已完成 (2026-10-26)
- **M6 Task 工具打通**: 新增 `tools/task_store.zig`（进程级会话任务存储：pending/in_progress/completed 状态机、render、φ 无关的朴素计数）+ TaskCreate/TaskList/TaskUpdate 三工具从无状态假实现接线到真存储。REPL 实测：创建→更新→列表全链路 ✓；含存储生命周期与三工具端到端集成测试。
- **M7 编排真并行**: `executeBatches` 的并发安全批从"串行假装并行"改为真线程池并行——每调用一个 ParallelCall 上下文提交到 e 上限线程池，自旋等待全部完成，**按原始调用顺序回收结果**；池初始化失败降级串行（语义不变）。途中激活两个从未编译的死路径 bug：`TaskStatus` 枚举缺显式 tag（atomic.Value 要求）、workerLoop 传 allocator 值而非指针、`c.timespec` 字段名（.sec/.nsec 而非 tv_sec/tv_nsec）。4 路并行 FileRead 实测保序 ✓。
- **M8 自诊断 + 研究引擎 REPL 接入**:
  - `/research <topic>`: OptimizationResearcher + 真 WebSearch——φ 生成 3 组查询、并发搜源、30 候选精选、★ 推荐标记 + 理由（DESIGN 第十章"自主优化研究"首次真实闭环，实测 2.8s 3 源 4 方案）。
  - `/diagnose <concern>`: 用真实会话统计构造轻量决策链（记忆注入置信 / 工具错误率置信 / 生成置信）→ SelfDiagnostic 找低于 φ 的薄弱环节 → 输出 root cause + 建议。实测与记忆系统真实联动：注入 2 条时"0 gaps（最弱 0.80）"；清空记忆库后"1 gap，root cause: memory_retrieval 置信 0.30 < φ → 建议扩大检索范围"。
  - 修复 self_diagnostic 的悬垂隐患：owned_gaps 曾浅拷贝已释放的 description 指针（新增 DiagnosisReport.free + 深拷贝）；修复 DecisionTrace query 所有权契约踩坑（init 接收堆分配，repl 侧 dupe）。
- **验证**: 178 pass / 1 skip / 179 total 全绿；REPL 实测 TaskCreate/Update/List、4 路并行编排、/research 真网络、/diagnose 双场景（有/无记忆）全通过；/help 已收录新命令。

### P20: 三项技术债清偿（缺陷修复轮）
- **状态**: ✅ 已完成 (2026-10-26)
- **DOM 泄漏（每 LLM 响应漏一块）**: agent loop 在把 assistant 响应放进 history 前改为**深拷贝** content blocks（`cloneContentBlocks`：text/thinking 字符串、tool_use 的 id/name 与 **json.Value 整树递归拷贝**、tool_result 字符串），随后立即 `response.free(allocator)` 释放 DOM arena；tool_use 提取循环改从 history 的 owned 拷贝迭代（响应已释放）。泄漏从"每次 LLM 调用"降为"会话级持有"（与 history 生命周期一致，进程退出回收）。新增深拷贝单测（testing.allocator 零泄漏 + 嵌套 JSON 树存活断言）；repl.zig 首次纳入测试聚合。
- **facade 吞错**: `MemorySystem.store` 对 episodic 失败从"打印 warning 后假装成功"改为"记录并**上抛错误**"——调用方（extractSessionMemories/runReflection）原有的 catch 计数逻辑随之恢复真实（彻底杜绝 P15 式"Saved N 虚高"假阳性）。
- **allocPrint 迁移（65 处 → 0）**: `std.fmt.allocPrint(alloc, fmt, args)` 全量改 `alloc.print(fmt, args)`（0.17 正道、0.18 前置要求），含 7 处跨行形态手工处理。`std.fmt.allocPrint` 在 src 中已绝迹。（**2026-12-01 复查：此后回流——fcc1448 时 106 处、memory-fix 批再 +29 至 135 处；已二次清零，见 P42**）
- **验证**: build/test 全绿（含新增深拷贝测试）、REPL 冒烟正常；深拷贝的运行时路径待下次真实 LLM 对话自然覆盖（本机 Ollama 未运行，单测已覆盖同等逻辑）。

### P21: 三个空转骨架接线（agent loop 并行 / 知识图谱写入 / 真实决策链）
- **状态**: ✅ 已完成 (2026-10-26)
- **① M7 并行接入 agent loop**: 工具执行重构为两阶段——阶段 1 串行完成权限门（deny/ask 交互照旧产出错误 result）+ trackEdit 备份 + 收集 `PreparedCall`；阶段 2 整批交给 `partitionToolCalls → executeBatches`：并发安全工具（FileRead/Glob/Grep/WebSearch/TaskList…）在 e 上限线程池**真并行**，非安全工具串行，结果按原序回收（`finishToolCall`：打印/截断/op_log/入 history）。`executeAndRecord` 拆分为 PreparedCall + finishToolCall。/run 命令路径不受影响。
- **② 知识图谱（semantic 层）启用**: `extractSessionMemories` 在 φ 过滤后的每条事实入库同时 `addNode(entity=记忆名, .concept, source=fact_type)`，同会话节点间连 `co_extracted` 边（weight=φ）；新增 `recentNodes` 查询 API（prepared）与 `/knowledge` 命令（节点总数 + 最近 5 条）。实测：提取 1 条 → `/knowledge` 显示 `#1 [concept] 我 prefer 用 zig 写 agent (from user_preference)`。
- **③ 真实决策链**: agent loop 内逐步埋点——每条用户查询新建 `DecisionTrace`（live），记录 memory_retrieval（注入置信）、llm_generation（按 output_tokens/content 置信，reasoning=stop_reason）、tool_execution（批内错误率置信）；`/diagnose` 优先用 live 链（输出标注 "live agent-loop trace, N steps"），无查询时静态 3 步构造作兜底。实测：查询因无 key 失败 → /diagnose 显示 1 步 live 链并正确诊断记忆薄弱。
- **验证**: 全量测试绿、REPL 冒烟（/run Bash、/knowledge、live /diagnose、提取→图谱）全过。

## 已完成事项

### Phase 1: 增强工具接口 ✅
- [x] 扩展 ToolDefinition 支持并发安全、权限检查、输入验证
- [x] ValidationResult / PermissionDecision 类型
- [x] matchesName 别名匹配
- [x] findByName 别名查找
- [x] 更新 Bash/FileRead/FileWrite 工具行为函数

### Phase 2: 授权执行模式 ✅
- [x] auth_mode.zig — 6种执行模式 + 权限管道
- [x] rule_parser.zig — 权限规则解析
- [x] classifier.zig — 自动分类器接口（预留）
- [x] denial_tracker.zig — 拒绝追踪

### Phase 3: 工具编排 ✅
- [x] orchestration.zig — 分区/并行/串行执行

### Phase 4: 新增工具集 ✅
- [x] Glob — 目录遍历+模式匹配
- [x] Grep — ripgrep/内置搜索
- [x] FileEdit — 字符串替换编辑
- [x] WebSearch — 网络搜索（API待接入）
- [x] TaskCreate/List/Update — 任务管理
- [x] AskUserQuestion — 向用户提问
- [x] ToolSearch — 工具搜索
- [x] 所有工具注册到 default_tools（共12个工具）

### Phase 5: 消息压缩 ✅
- [x] compaction.zig — φ阈值触发 + LLM摘要策略

### Phase 6: 配置层级 ✅
- [x] config.zig — User/Project/Local/CLI/Session 五层配置

### Phase 7: 完整工具类 ✅
- [x] 30+ util 文件：cancel, shell_quote, hash, uuid, log, format, string_utils, path, platform, env, system_dirs, json_helpers, tokens, time, file_cache, binary_check, find_executable, sanitization, subprocess, cleanup, tempfile, diff, fs_ops, lockfile, semver, memoize, glob_match, ripgrep, http_client

### Phase 8: 操作记录与回滚 ✅
- [x] file_history.zig — SHA256 文件快照备份 + 恢复 + 新文件删除追踪
- [x] op_log.zig — 操作记录引擎
- [x] rollback.zig — 回滚执行器（完整实现：listRollbackPoints + previewRollback + rollbackTo）
- [x] repl.zig 集成 — executeAndRecord 自动备份 + /rewind 真正恢复文件
- [x] hash.zig — 修复 Sha256.init(.{}) 适配 Zig 0.16
- [x] subprocess.zig — 修复 isAvailable() 使用 PATH 遍历而非 std.testing.allocator

### Phase 9: Agent 循环集成 ✅
- [x] REPL 增强：/mode, /history, /rewind, /stats 命令
- [x] 权限模式指示器
- [x] 操作日志集成
- [x] 工具信息展示增强（显示安全属性）

### Phase 10: 完整 Agent Loop ✅
- [x] 系统提示词 (system_prompt.zig + Settings 字段)
- [x] 对话历史保持 (ArrayList 消息累积)
- [x] 工具调用循环 (tool_use → 权限检查 → 执行 → 结果回传 → 循环)
- [x] 消息压缩接入 (phi 阈值自动压缩 + /compact 手动触发)
- [x] 交互式配置菜单 (/config — 两级菜单、API key 掩码显示、持久化保存)
- [x] API key 环境变量回退 (OPENAI_API_KEY, ANTHROPIC_API_KEY, BRAVE_API_KEY)
- [x] 配置持久化 (saveSettings 写入 ~/.config/ziv/settings.json)
- [x] 对话管理命令 (/compact, /clear, /context, /undo)
- [x] Token 用量追踪 (session 级 input/output 统计)
- [x] /help 和 /stats 命令更新

### 新增待办

### 原有完成项
- [x] 数学核心 (π/e/φ)
- [x] Comptime ToolRegistry
- [x] OpenAI/Ollama/Claude 三后端完整实现
- [x] SSE 流式解析
- [x] 三层记忆系统框架
- [x] 反思引擎
- [x] 运行时检测规则
- [x] 自诊断引擎
- [x] 知识图谱
- [x] 优化研究引擎
- [x] REPL 基础功能
- [x] Zig 0.16 API 全面适配 (ArrayList, http.Client, json, Io)
- [x] 运行时模型切换 (/model <name>)
- [x] 多后端 Provider 工厂 + 自动路由
- [x] env.zig Zig 0.16 兼容修复

## 新增待办

### N1: 工具调用循环 (tool_use → execute → feed back)
- **状态**: ✅ 已完成 (Phase 10)
- **描述**: 完整 agent loop 已实现：检测 stop_reason == .tool_use → 提取 tool_use blocks → 权限检查 → 执行工具 → 结果回传 → 循环直到 end_turn

### N2: 流式输出优化
- **状态**: ✅ 已完成
- **描述**: OpenAI/Claude/Ollama 三个后端的 stream() 函数已改为增量式读取（readSliceShort 循环），边读边解析 SSE/JSON 事件，实时触发回调。不再缓冲完整 body。

### N3: API Key 环境变量支持
- **状态**: ✅ 已完成 (Phase 10)
- **描述**: config.zig 现在支持 OPENAI_API_KEY / ANTHROPIC_API_KEY / BRAVE_API_KEY 环境变量作为 fallback

### N4: config 加载崩溃修复
- **状态**: ✅ 已完成
- **描述**: config.zig 的 loadJsonIntoSettings 使用 `catch return`，settings.json 不存在时不会崩溃，返回默认 Settings

### N6: 运行日志集成
- **状态**: ✅ 已完成
- **描述**: util/log.zig 修复了 Zig 0.16 兼容性（使用 util/time.zig 替代 std.time.milliTimestamp，使用 std.debug.print 替代旧 Io.File API）。在 repl.zig、file_history.zig、openai.zig、claude.zig 的关键路径加入日志：LLM 调用/错误、工具执行/失败、模型切换、备份写入失败、快照恢复。
- **查看方式**: `./zig-out/bin/ziv 2>ziv.log`

### N6b: checkpoint 目录自动创建
- **状态**: ✅ 已完成
- **描述**: file_history.zig 新增 dir_ensured 标志，首次 trackEdit 时调用 std.Io.Dir.cwd().createDirPath(io, ...) 自动创建 .ziv/checkpoints 目录。

### P22: 增强清单清空（流式实时化 / 429 / 五项增强 / 跨平台 / zvm）
- **状态**: ✅ 已完成 (2026-10-27)
- **流式输出实时化（原"待核实"项的完整解法）**: 悬案核实结论=REPL 从未消费 stream()（用 complete 非流式）。彻底修复：① `Provider.stream` 增加 ctx 参数（vtable+三后端）；② REPL 改流式调用，text delta **实时打印** + 聚合 tool_use/usage 为 REPL 自有响应（无 DOM arena、免深拷贝）；③ 根因修复——三后端读循环 `readSliceShort` 等 4KiB 缓冲凑满导致整响应攒批，改 `peekGreedy(1)` 增量消费。**mock 实测**：慢速 SSE 服务器 5 块（0~1.62s 分发），ziv 输出 +0.39/+0.79/+1.20/+1.60/+2.01s 逐块跟随（恒定 0.39s 传播延迟）。
- **WebSearch 429 退避**: 429 → `error.RateLimited` → search() 退避 1s 重试一次；后端 URL 可经 `ZIV_DDGO_URL`/`ZIV_BRAVE_URL`/`ZIV_SEARXNG_URL` 覆盖（mock 可测）。实测：mock 首发 429 再 200（gzip DDG 页）→ 退避后成功返回结果。
- **五项增强**: ① 注入向量相似度——新增 `util/embedding.zig`（64 维 hash 词袋、L2 归一），注入排序 = 0.5×e 衰减 + 0.5×与最新记忆余弦（预计算分数，比较器零分配）；② 决策链 7 阶段全埋点（补 context_assembly / tool_selection / response_postprocess / reflection_trigger 四步）；③ 反思 LLM 增强（provider 可达时 LLM 一句总结替代启发式 insights，启发式兜底与质量分来源不变）；④ 语义层 fact→entity 类型映射（technology/code_pattern/organization/custom/concept）；⑤ auto 模式接 LLM 分类器——ask 级操作交 LLMClassifier 判 allow/block（失败降级 allow），实测 mock LLM 回 ALLOW → /run Bash 直通。
- **顺带修复**: `current_mode` 硬编码 `.default` 从不读配置（permission_mode 配置形同虚设）→ 改读 `settings.permission_mode`。
- **③ 平台与工具链**: `zig build -Dtarget=x86_64-linux-musl` 与 `aarch64-linux-musl` 交叉编译全过（静态 ELF）；zvm 0.8.17 → 0.9.4。Linux 运行时留待实机（musl 静态链接兼容面广）。
- **验证**: 全量测试绿；mock 实测三场景（流式逐块、429 退避、auto 分类）全过；REPL 冒烟正常。

### P23: /config 与 /model 交互式改造（方向键菜单）
- **状态**: ✅ 已完成 (2026-10-27)
- **新增 `util/menu.zig`**: 通用方向键菜单引擎——raw 终端模式（termios；非 TTY 管道自动降级逐字节读，可脚本化测试）、↑↓/vim jk 移动、Enter 确认、q/Esc 取消、数字 1-9 跳转、ANSI 重绘（❯ 高亮）。
- **/config 重写**: 主菜单（API Keys/默认模型/最大 tokens/权限模式/检查点/系统提示词/退出）全部方向键导航；权限模式与模型子菜单也是 select；**每项修改立即自动保存** settings.json（autoSaveSettings）；API Keys 子菜单菜单化+掩码显示。
- **/model 交互式**: 无参 `/model` 弹模型选择菜单（9 个已知模型+当前●标记+取消），Enter 运行时切换并保存 default_model；`/model <name>` 命令式保留。
- **实测（管道注入 ESC 序列）**: `/config ↓ Enter ↓ Enter` → 默认模型切 claude-sonnet-4-6 → settings.json 自动落盘 ✓；`/model ↓ Enter` → 已选+key 缺失正确提示 ✓。测试配置已净零清理。

### P24: 模型接入三连修 + 行编辑器（用户实测反馈驱动）
- **状态**: ✅ 已完成 (2026-10-27)
- **🔴 自定义模型名首字符丢失**: promptCustomModel 返回**栈缓冲切片**（悬垂），/model 路径 allocPrint 前栈被覆写（glm-5.3 → " lm-5.3"）。修复：函数内 dupe 后返回堆串（日志实测 model=glm-5.3 完整）。
- **🔴 default_backend 劫持已知模型**（自查发现）: pin 后选 claude-*/表内模型也被发往网关。路由改四层优先级：表内 > 可识别前缀 > 显式 override（仅未识别名）> Ollama 兜底；四情形单测覆盖。
- **✨ 配置接入时自动拉取模型列表**: 新增 fetchGatewayModels（OpenAI 兼容 GET /models Bearer；Anthropic GET /v1/models x-api-key；Ollama GET /api/tags）+ offerGatewayModels（列出→选择→自动设 default_model/backend→切换→保存）。mock 实测：配 key+URL →"发现 3 个模型"→选 glm-4.5-air→对话真发网关（FETCHED_MODEL_OK）→落盘 ✓。
- **✨ 主输入行编辑器**（util/lineinput.zig）: raw 模式下方向键 ←→ 移动光标（UTF-8 按字符步进、CJK 双宽光标定位）、↑↓ 翻输入历史（相邻去重、上限滚动）、Backspace/Delete/Home/End、Ctrl-C 清行、Ctrl-D 空行退出；管道自动降级旧读法（全部既有脚本行为不变）。原主循环 streamDelimiter 替换。
- **/model 新增"自定义…"入口**: 与 /config 共享 promptCustomModel（含后端询问），网关模型免进 /config。
- **验证**: 187 测试全绿（新增路由优先级 + 编辑器缓冲操作 + 宽度计算）；管道回归（多命令/菜单/工具/记忆提取）全通过。

### P25: 接入链闭环复查（code-review）
- **状态**: ✅ 已完成 (2026-10-27)
- **🟡 Ollama Host 配置链两处断裂（已修）**: ①改 host 后 ollama_provider 缓存（init 时固化 base_url）不清理——当前会话仍连旧地址；②Ollama Host 未接模型自动拉取（OpenAI/Anthropic 有）。修复：case 3 清 provider 缓存 + offerGatewayModels(.ollama)，本机已装模型也能菜单直选。
- **🟢 登记不改**: fetchGatewayModels 的 JSON DOM 为 parseFromSliceLeaky 会话级泄漏（低频操作、量小）；promptCustomModel 返回堆串与 default_model 双重 dupe 小泄漏；menu.readLine（配置子输入）仍为 cooked 行读（无编辑器，主输入行已修）；lineinput draft 上限 1024 截断。
- **链路复核结论**: A 接入配置链（菜单→落盘→缓存清理→拉取→选择→路由→HTTP）、B 自定义路由链（四层优先级→switchModel→getProvider）、C 行编辑器链（TTY raw/管道 fallback→命令分发→历史）全部闭环；嵌套 raw 进出（行编辑器→菜单→readLine）恢复顺序正确。

### P26: 配置持久化复查（用户报告配置丢失）
- **状态**: ✅ 已完成 (2026-10-27)
- **诊断**: 实测当前版本保存→落盘→重启读回**全链正常**（key/URL/掩码显示验证）。用户遇到的丢失为历史版本存量伤害：P23 之前 saveSettings 不序列化 base_url，且旧版本存在全量洗写窗口（某次启动读到无 key 的内存状态后 autoSave 覆盖文件），用户文件中 anthropic_base_url 被洗即为证据。当前代码已无此问题。
- **🟡 /mode 持久化漏网（已修）**: 权限模式切换仅改运行时变量，重启回落配置值。现 /mode 切换即同步 settings.permission_mode + saveSettings（实测 accept_edits/plan 均落盘）。
- **配置自动保存全覆盖盘点**: default_model ✓ max_tokens ✓ permission_mode(本次补) ✓ checkpointing ✓ system_prompt ✓ api_keys 全家(含 base_url) ✓ default_backend ✓ default_backend(P23) ✓ —— /config 所有项改动即存；TaskStore 为会话级设计内不持久化。

### P27: 🔴 配置丢失真根因修复 + pin 崩溃（用户真机报障）
- **状态**: ✅ 已完成 (2026-10-27)
- **🔴 load 侧不解析 base_url（配置丢失真根因）**: P23 只修了 save 序列化，loadJsonIntoSettings 一直没读 openai_base_url/anthropic_base_url——保存成功但**重启读不回**，下次 autoSave 重写文件时该行消失。这就是用户"每次重新打开都要重新配置"的真正原因。已补 load 解析，重启实测 base_url 存活。用户被洗掉的 anthropic_base_url 已恢复。
- **🔴 switchModel alias 崩溃**: 网关 pin 流程 `switchModel(modelName())` 自切自 → @memcpy(buf, buf) 同源 panic（真机实测崩溃栈）。修复：名字未变时跳过拷贝，只重设 backend。崩溃场景复现通过（pin 分支正常走完）。
- **🟡 saveSettings key/URL 无 JSON 转义**: key 含引号会写坏文件，下次 load 静默丢全部配置。新增 writeJsonStringField 转义（5 种字符）。
- **今日六笔提交（b709c74→f513945）链路复查**: A 接入配置链（含本次 load 修复后真正闭环）/ B 自定义路由链 / C 行编辑器链 / D Ollama host 链（P25 修）/ E /mode 持久化（P26 修）/ F pin 流程（本次修）——全部闭环。

### P28: 全量多 agent 代码审查（4 agent 并行，46 项发现）
- **状态**: 🔴 大部分已修 (2026-10-27)，1 项大工程转功能开发
- **审查规模**: 4 个并行 agent 覆盖 llm/tools/memory+storage+checkpoint/repl+runtime+task+config，共 🔴16 / 🟡21 / 🟢9
- **已修复（🔴×11 + 🟡×2）**:
  - memory 3 红（P28 前段）：快照 key 泄漏 / 备份失败静默丢文件 / 搜索 JSON 树泄漏（Brave+SearXNG 两处改 parseFromSlice+defer deinit）
  - streaming.zig Claude 流式 usage `.float` 对 `.integer` union panic → switch 兼容
  - orchestration defer 顺序 UAF：pool.deinit 移至最先注册（LIFO 最后执行），确保 join 先于 free(tasks/ctxs)
  - lineinput draft 缓冲 1024→4096（与编辑缓冲一致，防长行按↑越界）
  - /model 自定义模型 + MissingApiKey 时 KNOWN_MODELS[picked] 越界 → effectiveBackend 兜底
  - classifier fail-open → fail-closed（分类器故障回退 block 而非静默放行）
  - openai 流式请求补 stream_options.include_usage（官方 API 才发 usage；智谱本来就发）
  - /clear /compact /undo maybeCompact 五处消息移除全部改为 freeMessage 释放 content（此前每次压缩/清空/撤销整块泄漏）
  - saveSettings default_model/default_backend/ollama_host 补 JSON 转义（与其他字段对称）
- **🔴 转功能开发（最大发现）**: **工具声明从未发送**——全 llm 层无一处写 "tools" 字段，buildRequestBody 只发 messages；agent loop 依赖的 stop_reason==.tool_use 从未发生（用户一直用 /run 手动执行掩盖了此缺口）。配套缺口：流式 tool_calls 解析（openai items[0]/空参数/分片丢弃、Claude content_block_start+input_json_delta 未处理、ollama 工具回路断裂）。这是「让 LLM 自动调用工具」的完整功能，涉及三后端请求构造+流式解析，工作量 1.5~2 天，列为下一任务
- **已登记未修（🟡×7 + 🟢×9）**: ollama parseChatResponse 无 arena / 流错误吞成 EOF / 每事件 leaky 三种所有权制度 / 1MiB 栈缓冲线程溢出风险 / compaction.zig 桩 / ask 规则无实现 / accept_edits 放行任意 Bash / pattern "cd x && git push" 绕过 / bash+grep 工具输出泄漏 / env 密钥静默落盘 / 管道超长行 EOF / effectiveConcurrency(0,·)恒=1（并行名存实亡，同时掩盖 MPSC 单消费缺陷）/ MPSC 多消费者不安全 / task_store global() 竞态（被串行批掩盖）/ findWeakSteps+event_bus+monitor+cron 死代码 / max_snapshots+allow_rules 配置对称缺口
- **验证**: 187 测试全绿；配置 JSON 落盘合法性实测 ✓；/run+权限门+/model 自定义切换冒烟 ✓

## P29（2026-10-27）4-agent 审查遗留项清零 + 工具调用闭环落地

三笔提交：
- **65fe4d7 工具调用闭环（P28 最大遗留，功能开发）**：
  - `provider.ToolSpec` + `CompleteOptions.tools`；registry 导出 `default_tool_specs`（12 工具）
  - openai：请求体铺平（assistant tool_use→`tool_calls`、tool_result→独立 `role:"tool"` 消息）+ tools 声明 + `stream_options.include_usage`；`OpenAIStreamState` 按 index 累积分片 arguments、finish_reason/[DONE] 时逐个发射 `.tool_call`（旧解析只取 items[0]、id 缺失 panic、arguments 全丢）；parseResponse 加固 + id 合成
  - Claude：tools 以 `{name,description,input_schema}` 发送；`ClaudeStreamState`（content_block_start tool_use + input_json_delta + thinking_delta + message_start/delta usage 合并 + message_stop）
  - ollama：tools（OpenAI 式）；tool_use→message.tool_calls（对象 arguments）、tool_result→`role:"tool"`+tool_name（id→name 映射表）；parseChatResponse 响应 arena 化 + 唯一 `ot_N` id + stop_reason=tool_use；流式行发射完整 tool_calls
  - repl agent loop 带 `.tools`；classifier 释放 complete() arena；删幻影 TaskGet
  - **e2e 已验证**：mock 网关 → 分片流式 tool_call 解析 → 权限门 y 确认 → 真实 FileRead → `role:"tool"` 回传 → 二轮最终回答
- **bd2d41d 权限加固+流错误+泄漏+竞态（13 项）**：链式命令分段匹配（deny 任一段命中；allow 全段覆盖且禁用整体短路，`git status*` 不再放行 `git status && rm -rf /x`）；ask 规则全链路实现（config 读写/checkToolPermission Step 1b/bypass 免疫）；accept_edits 不再放行 Bash；危险命令表扩充；门应答缓冲 Allocating 化；管道超长行截断+排水；规则列表读写对称（jq 校验）；**env 密钥不再被 autoSave 落盘**（复现 ANTHROPIC_BASE_URL 泄漏后修复：EnvSourced 标记）；三后端流中断→`.error_occurred`；sendRequest 1MiB 栈→64KiB；bash 释放+stderr；grep 释放；TaskStore 锁+竞态修复 global；findWeakSteps 返回索引；删 compactMessages 桩
- **67162e8 并行真化+泄漏+UTF-8+信号安全**：effectiveConcurrency 0→hw/2（此前恒 1，并行名存实亡）；finishToolCall//run 错误 output 泄漏；StreamAgg 错误路径工具串释放；/run arena；est_ctx 每轮刷新；RawGuard SIGINT 恢复 termios；op_id uuid 化；memoryId 掺 mem_type；注入截断退到 UTF-8 边界；bind 返回码上抛；graph addNode 实体去重；EventBus 所有权契约；删 registry.getByName

测试：187→196（195 pass / 1 skip / 0 fail），e2e 双跑 PASS。

**仍未做（显式遗留）**：
- monitor/cron/event_bus 运行时接线（编译进二进制但 repl 不启动——属新功能接入非缺陷，另立任务）
- config 五层加载覆盖时旧字符串泄漏（启动期 4 次小分配、会话级生命周期，接受不改；如要改需 owned 标记位）
- reflection 所有权文档（runReflection 内部全 dupe，无泄漏，仅缺注释）

补遗（bb3a926，复查后补掉的 3 个漏项）：max_snapshots 读写接通（jq 回环验证）；plan 模式 Bash 只读语义（白名单 bashIsReadOnly，链段逐一校验、重定向/git 写子命令拒绝，fail-closed）；RawGuard 信号兜底补 SIGTERM。197 测试 196 pass / 1 skip / 0 fail。SIGSEGV 崩溃兜底仍不含（异步信号安全原因，崩溃路径终端残留风险已大幅缩小）。

## P30（2026-10-28）MCP + Skill 落地（dev-senior-blueprint 计划的阶段 0-3）

- **9e688ff 阶段0**：jsonrpc.zig（编解码+7测试）；stdio.zig（0.17 process.spawn 管道传输，**修复子进程环境丢 PATH**）；runtime_registry.zig（运行时工具注册表，ctx trampoline 执行器）；repl 迁移（/tools 输出逐字节一致验证）
- **ae92f4a Skill（T7/T8）**：SKILL.md 发现/解析（Claude frontmatter 子集，project 覆盖 user）；system prompt 技能清单（300 token 预算）；`/技能名 [任务]` 注入调用；/skills 列表。mock 网关 e2e PASS
- **c6481bd MCP（T3/T4/M6）**：McpSession（握手/tools_list/tools_call）；mcp.json 配置 + `/mcp list|install|add|remove|connect|disconnect`；桥接 `mcp__<server>__<tool>` 进权限管道。**全链 e2e PASS**（mock LLM + mock MCP：声明→流式调用→stdio 执行→role:tool 回传→二轮回答）

测试 213 项：212 pass / 3 skip / 0 fail。

**遗留（T9 验收阶段）**：
- Playwright 真机握手在 zig spawn 下卡（shell 手动同命令秒通；python/node 轻量 mock 均通）——已二分收敛至 zig spawn 管道/进程组属性 × playwright cli.js 重启动的交互，候选解法：pty 包装或直调 npx 缓存 node 入口；known-issue 注记在 mcp/mod.zig
- M5 Streamable HTTP 传输（迭代二）；skill $ARGUMENTS 参数替换、when_to_use 语义触发（迭代三）

## P31（2026-10-28）遗留清偿 + 全批 review

- **1e26a04**：本批 review 修复（mcp.json enabled=false 无效 JSON；connect append 失败子进程泄漏；重连残留双条目）+ **StdioTransport 阻塞管道**（zig .pipe 的 O_NONBLOCK 传染子进程，node 对 attach 后写入失去可读事件——延迟写复现、阻塞管道修复）+ **M5 Streamable HTTP 传输**（POST/SSE/Mcp-Session-Id；mock 单测 + REPL 全链 e2e PASS）+ Skill $ARGUMENTS（e2e PASS）
- T9 结论：playwright 原生 spawn 三因素（env/管道/npm）全部排除后仍卡（node 重启动×zig spawn 深层交互）；**支持路径=HTTP remote**（--port + /mcp add url），文档已注明
- 216 测试：212 pass / 4 skip / 0 fail；stdio/http/skill 三 e2e 全绿

## P32（2026-10-28）Claude 式 /compact 摘要压缩 + 遗留缺陷清偿

- **/compact 双策略落地**（用户需求：保留原算法 + 增加 Claude 式压缩）：
  - `/compact` = **LLM 摘要压缩**：compaction.zig 从"纯数学桩"变真实现——`SUMMARY_INSTRUCTION`（8 节结构化摘要指令）+ `renderTranscript`（角色标注转写：text 逐块、tool_use 连 input JSON、tool_result 内联、thinking 剔除）；repl 侧 `compactHistory` 用当前 provider `complete()` 生成摘要，`replaceHistoryWithSummary` 把 system 之后的历史**整体替换为单条摘要 user 消息**（上下文浓缩而非丢弃）。摘要调用的 usage 计入 session 统计。**失败不破坏历史**：无 key/网络错/空摘要 → 原样保留 + 提示 `/compact phi` 回退
  - `/compact phi` = **原 φ 截断算法**（原 `/compact` 行为改名保留）；自动压缩（maybeCompact，超 61.8% 阈值）继续走截断
  - e2e 三路径全验证（mock 网关）：摘要式 3→2 messages（150/72 token 计入）；phi 5→3；无 key 降级提示
  - e2e 副发现：**摘要内容会被会话结束记忆提取存库**（summary 消息也是 history 文本）→ 下会话注入。属既有提取行为非缺陷，暂不改
- **流式事件三套所有权制度统一**（P28 登记项）：provider.zig `StreamEvent` 上成文**统一契约**——"所有 payload 切片（delta 文本、tool_call 的 id/name/input DOM）仅在回调期间有效，消费方必须同步 dupe"；三后端注释对齐契约（ollama tool_call 随行 arena 释放、openai/claude 活到 state deinit——但都不许依赖后者）。代码本已满足契约（REPL StreamSink/StreamAgg 均同步 dupe），修的是**契约无处成文 × 三家实现各自表述**的隐患
- **廉价泄漏两处**（P25 登记不改项，顺手清偿）：`promptCustomModel` 返回堆串在 configPickModel 里被二次 dupe 后泄漏（owned_name 追踪 + 精确释放）；`fetchGatewayModels` 的 `parseFromSliceLeaky` DOM 会话级泄漏（改 arena + 名称 dupe 出域）
- **reflection 所有权文档**（P29 显式遗留）：repl.runReflection 已有契约注释；补 engine 侧 `reflect()` 契约——返回的 Reflection 及其字符串为 engine 所有（存 self.reflections、deinit 释放），调用方留存需 dupe
- **验证**：219 测试（214 pass / 5 skip / 0 fail，新增 renderTranscript 转写、replaceHistoryWithSummary 换血两测）；e2e mock 网关三路径 + 全新目录复测（规避摘要文本入记忆导致的 mock 误判）；REPL 冒烟正常
- **文档**：USAGE.md 命令表/对话管理示例/§5.6 压缩章节重写；/help 收录 /compact phi

## P33（2026-10-28）harness 工具效率优化（第一批）+ Bash 完整改造

- **并行模型重写（orchestration.zig）**：executeBatches 并行批从"每批 ThreadPool.init + spawn hw/2 空闲轮询 worker + join 销毁"改为**每调用一线程、按 e 函数分波**（波宽 = max(effectiveConcurrency(0,hw),1)，spawn 失败该调用降级当前线程串行）。一次性消除四个开销源：每批建/销毁池、小批起过量线程、worker nanosleep 1ms 轮询、提交方 1ms 自旋等 done（join 即等待）。ThreadPool 模块保留（未来 monitor/cron 用），工具热路径不再依赖它
- **Bash 工具改造（bash.zig + registry.zig）**：`std.process.run` 本就支持 timeout/cwd（RunOptions.timeout + MultiReader + 超时自动 kill），旧实现全部没用上——
  - **超时**：`timeout` 参数真实生效（schema 早就声明了却是摆设）：默认 30s、上限 300s、0=不限；挂死命令 2s 被杀实测 ✓，REPL 不再可能被卡死
  - **working_directory**：新参数，spawn 原生 chdir
  - **输出上限**：stdout/stderr 各 256 KiB（Io.Limit），`yes` 类失控命令不再能吃光内存（超限报错而非截断语义）
  - 字段读取补 union 守卫（`.null` 输入 panic 隐患，P13 同类）
- **验证**：223 测试（218 pass / 5 skip / 0 fail，新增 bash×3 + orchestration 波次保序×1）；REPL 冒烟三连（timeout 精确杀 / cwd 生效 / 常规执行）；4 路 FileRead 并行既有测试仍绿
- **剩余优化项（未做）**：FileRead 接 file_cache（重复读省 token）/ Glob 构建目录排除 + maxdepth / Grep rg 可用性缓存 + 结果上限 / MCP 工具按 readOnly 放行并行 / ThreadPool worker 轮询改造（仅剩历史用途）

## P34（2026-10-28）harness 工具效率优化（第二+三批全量）

- **③ FileRead 接 file_cache**（此前模块存在但零接线）：缓存行号格式化输出，键=path、新鲜度=mtime+size（statFile 校验，任何写入自动失效，无需显式 invalidate）；全局实例 REPL 启动接/停；互斥锁护并行批；格式化从"每行一次 alloc/free"改为单 Writer 一次成型。顺带修复 **PiRingBuffer π 迭代器漏访条目**导致的缓存泄漏隐患——缓存存储换朴素槽位环形数组 + 同路径原位替换（π 环降级为纯数学模块用途）
- **④ Glob 剪枝重写**：弃 Dir.walk 改自研递归——14 种构建/依赖目录名（.git/.hg/.svn/target/build/node_modules/.zig-cache/zig-out/dist/out/__pycache__/.venv/.cache/.next）**整树不进入**（不是遍历后过滤）；`maxDepth` 参数（默认 10）；结果上限 2000 + 截断标注；目录符号链接不跟随（防环）；相对路径零分配缓冲（回溯式）
- **⑤ Grep/ripgrep 双修**：后端判定一次化（PATH 扫描 rg→grep，绝对路径存静态缓冲，进程内互斥一次解析——旧实现每次搜索先 spawn rg 失败再 spawn grep）；30s 硬超时 + 1 MiB 捕获上限（std.process.run RunOptions）+ `-m 1000` 每文件上限 + 解析 500 条截断标注；exit 1（无匹配）不再当错误；工具层删除 simpleSearch 空转桩
- **⑥ MCP 并行放行**：`annotations.readOnlyHint` 解析入 ToolMeta（stdio/http 两路）→ registerDynamic 新增 concurrency_safe 参数 → readOnly MCP 工具进并行批；**McpSession.call_mutex 互斥**保证同 server 的 JSON-RPC 帧不交错（声明错误最坏只是过度串行化，不会损坏协议；跨 server 真并行）；权限门行为不变（readOnly 声明未验证，照常询问）
- **验证**：229 测试（224 pass / 5 skip / 0 fail；新增 file_cache×2、FileRead 缓存失效×1、Glob 剪枝×1、ripgrep 截断×2、MCP annotations×1，registry 动态并发断言并入既有测试）；REPL 冒烟（Glob/Grep/FileRead 真实输出 ✓）
- **harness 效率优化全部完成**：P33（并行模型/Bash 改造）+ P34（③④⑤⑥）+ P32 前置（compact/泄漏/契约）收口

### P34 补记：code-review 三批全链审查（2026-10-28）

- **🔴 复审发现并修复：Bash 超时杀不掉进程树**——`std.process.run` 的 kill 只杀直接子进程（childKillPosix 单 pid SIGTERM），复合命令（`printf X; sleep 60`）的孙进程超时后变孤儿残留（实测复现）。修复：bash.zig 弃 run() 手写 spawn——`.pgid=0` 子进程自成进程组（fork 内 setpgid）、双读线程排空管道防死锁、看门狗线程到点 `kill(-pgid, KILL)` 杀整组、主线程 waitpid 收尸。e2e 复验孤儿数 0；新增杀树单测（pgrep 锚定探针）
- **🟡 复审发现并修复：Glob 遍历错误静默截断**——`it.next() catch null` 把单个目录的读取错误放大成"整个遍历终止且无提示"。改为 read_errors 计数 + 输出尾部标注 "(N directories could not be read)"
- **闭环验证通过的链**：compact 链（命令→provider→转写→替换历史→连续 user 消息三后端兼容→/context→usage 计入）；并行链（判定→wave spawn→join 保序→截断入史，threads 波内无未初始化读）；缓存链（stat 新鲜度校验 × FileWrite/FileEdit/rewind 全部写路径自动失效，并发双 put 安全）；MCP 链（readOnlyHint 两路捕获→registerDynamic→call_mutex 同 server 串行跨 server 并行，connect 先于 bridge 无锁窗口）；/run 与 agent loop 双路径收敛 def.execute 同口径
- **登记不改**：StreamTooLong 丢弃部分输出（错误已说明）；file_cache stat-read TOCTOU 纳秒窗口；compact 后连续 user 依赖 API 合并（三家一致允许）
- **结果**：230 测试 225 pass / 5 skip / 0 fail

## P35（2026-10-28）输入行背景色 + 对话级 /rewind + harness 第三轮优化（含上游堆损根因修复）

- **输入历史行背景色**（lineinput.zig）：↑↓ 浏览历史时整行渲染 `\x1b[48;5;236m` 暗底（slash 前景色在该态下让位避免 reset 清背景）；编辑/Delete/Ctrl-C/回到底部即恢复草稿样式。pty 实测序列 ✓
- **/rewind 升级为 Claude 式双重回滚**：文件恢复链不变，新增**对话按精确消息索引截断**——op_log 记录每操作时的 history_len（毫秒时间戳无法区分同轮内的消息，索引可以），/rewind 选择点后 free 并弹尾消息；触发该操作的 user 提问保留（可让 LLM 重做）。preview 显示 "Messages to drop: N"；`[0]` 回卷到只剩 system。e2e：工具闭环 → /rewind → messages rewound + 文件 restored ✓
- **classifier 判定缓存**（classifier.zig）：auto 模式 LLM 安全判定按 (tool + input JSON) 进程内缓存（权限门在 agent-loop Phase 1 串行 → 无锁）；reason 生命周期收敛——命中返回缓存自有串、miss 存缓存后回读，零悬垂零泄漏；分配器 c_allocator；key 超 512B 跳过缓存。**实测第二次相同判定零 LLM 请求**
- **🔴 上游既有堆损坏根因修复（本轮最大收获）**：e2e "双轮工具对话 + /clear" 组合首次暴露 panic——DebugAllocator 五连压测捕获 **double free**：tool_result.tool_use_id 借用 assistant 消息的 tool_use.id 同一块内存（+ 字面量 content 被 free），clearHistory/compact/rewind 清史时双重释放（smp 表现为 free list 对齐断言、glibc 表现为 SIGABRT）。P29 引入工具闭环时即存在，此前未炸纯因"工具对话+清史"组合从未同测。修复三处构造点全部 dupe（unknown-tool / permission-denied / finishToolCall），回归单测锁死。修复后 smp 5/5 压测稳定 + compact/rewind 工具场景全绿
- **est_ctx 合并**：maybeCompact 返回估算值复用，agent loop 每轮省一次 O(history) 全量扫描
- **验证**：232 测试（227 pass / 5 skip / 0 fail，新增 verdict 缓存 + clearHistory 回归两测）；e2e 全景（双轮工具 /clear ×5、工具+compact、工具+rewind、classifier 缓存命中日志）全过；pty 背景色实测
- **登记**：DebugAllocator 单轮未复现属堆损坏非确定时序，以五连压测为准；SmpAllocator 对齐断言即 double free 的显影，根因修复后未再现

### P35 补记：code-review 发现并修复 rewind×compact 索引错位（2026-10-28）

- **🔴 epoch 纪元修复**：审查实证"compact 后选旧 rollback 点"会按过期的 history_len 截断——**误删 compact 后的合法新对话**（5 messages rewound，数据丢失级）。根因：compact/clear/undo 重写历史后，旧点的消息索引指向无关内容。修复：op_log 增加 epoch 计数（compact×2/clear/undo 五处 bump），rewind 校验点 epoch——失配时**文件回滚保留、对话回卷跳过**并明示 "history was compacted/cleared since this point"；rewind 自身不 bump（截断单调性保证更早点仍正确，连续回滚可用）。对照 e2e：失配点 0 rewound + 新对话全保 ✓；正常点 4 rewound ✓
- **审查确认闭环**：double free 修复构造点完整（生产 3 处 dupe + cloneContentBlocks 深拷贝，余为测试）；classifier 缓存不会绕过 deny 规则（Step 1a 先于 Step 2a auto 分支）；est_ctx 合并语义正确；背景色不占行宽、编辑退出浏览态正确
- **登记**：auto 模式下 allow 规则被 classifier 终决覆盖（Step 2a 先于 2b）为 P22 既有行为，缓存未改变其语义（🟢 另立任务再议）
- 结果：232 测试 227 pass / 5 skip / 0 fail

### P36（2026-10-28）auto 模式 allow 规则优先 + classifier 缓存按模型隔离

- **🟡→✅ allow 规则优先于 classifier**（auth_mode.zig Step 2a auto 分支）：用户显式配的 `allow_rules` 是确定性授权，不是给 LLM 的提示——原先 auto 下 classifier 终决在前，allow 规则完全无效且每次白付 LLM 调用。修复：auto 分支先查 allow（提取 `allowRulesMatch` 与 Step 2b 共用，链段 fail-closed 语义一致），命中直接放行零 LLM。deny(1a)/ask(1b)/safety(1d) 优先级与 plan/accept_edits 等模式行为不变。e2e 决定性验证：mock 一律答 BLOCK，allow 命中的 FileWrite 仍执行 + classifier 请求 0 次
- **🟢→✅ 缓存 key 加模型标识**（classifier.zig）：key = tool + model + input——换模型（glm→claude）后重新判定而非沿用旧模型决议；PermissionContext 增加 model_name 字段（repl 构造处传 switcher.modelName()），LLMClassifier.init 三层穿透。单测覆盖换模型 miss
- **验证**：233 测试（228 pass / 5 skip / 0 fail，新增 auto-allow 优先级单测：无 provider 时 allow 命中返回 .allow = classifier 未跑的构造性证明；未命中回落 .ask）

### P37（2026-10-29）设计符合性审计：两轮多 agent 评审 + 对账

**第一轮（逻辑闭环，5 agent / 40 条 / 37 修复）**：400 InvalidRequest 四根因（tool_use/tool_result 配对断裂 ×3 手术点、CJK 估算低估 2×、错误体日志缺失、溢出自愈重试）；MCP 8+1（JSON-RPC 按 id 匹配——位置读在 notification 下 panic/结果错位、connectHttp 泄漏、1MB 截断假 CallFailed、server 死后 connected 不翻转、5 处裸解引用、分页丢失、watchdog UAF、upsert 双字段）；REPL（window_queries 未填充→反思死路、live_trace 未初始化、热重载模型/提示词双源分裂、/clear 丢 manifest、dont_ask 能存不能读、/stats 恒 0、$ARGUMENTS 双释放、空转 undo bump）；LLM（200+在带 error 丢弃→截断当完成、parseResponse 裸解引用、多 text 块粘连、空 assistant 入史、死代码 message.zig）；存储（trackEdit 读失败当不存在→rewind 删大文件、快照逐出静默、恢复失败谎报 0 errors、sqlite init 泄漏）；记忆数学（addEdge 无去重膨胀、checkMemory sigmoid 阈值要 139% 内存、PHI_64 差 +0x40、PiIterator 双步进、search 解析泄漏）。e2e：假网关 400 体、注毒 MCP server、溢出自愈均实测。

**第二轮（设计↔实现对口径，5 agent）**：
- ✅ 修复：Default 模式只读免确认（原一切弹窗）；dont_ask 只拒需确认项（原全拒）；/mode 六态全循环；checkpoint 开关/上限生效（原安慰剂）；AskUserQuestion 接真 reader（原桩）；denial_tracker 连续拒绝看护；/model 报错后端修正；/clear 补反思+π 定时器启动武装；/research 并发搜索（原串行）+真实候选数+结果落库（记忆+图谱）；注入候选池 200+included 口径+UTF-8 边界；编排 e-并发喂负载数；error_handler 接线（分类+修复项+★）；live trace 补 memory_retrieval+真实耗时；/diagnose 逐步 ✓/⚠+诊断学习入库；decision_quality 影子规则删除
- 📋 登记（DESIGN 14.2 已同步）：任务系统接线（P29 遗留）；Task cancel/progress/retry 空壳；monitor auto_fix_fn 半环；knowledge_conflict 数据源；RoPE/φ 降维/黄金分割搜索/ε 探索未实现；知识检索名次线性；研究 Step1 预检/Step5 交互；alternatives 恒空（设计亦桩）
- 📄 文档对账：DESIGN 14.1 五行失实/过时修正（监控"未接线"、编排/图谱/决策链/反思 LLM/混合排序移入已落地）；14.2 现行偏差重列；14.4 增量注记（241 测试 236 pass/5 skip）；USAGE dist 路径、/knowledge 统计、定时任务注记、语义记忆状态、版本口径
- 版本 bump（代码 /version 0.5.0 → 0.5.1 + dist 重打）**留给发版流程**，未擅自执行
- 📋 补记（audit-math #9/#10，2026-10-29）：π 分散索引（pi_ring）生产零消费——保留为能力，任务系统接线时用于经验回放采样（getRecentEvents 的 FIFO 语义对"最近事件"是正确的，不改）；TaskPriority 五级语义空心（submit 不读、队列 FIFO）+ EventBus 结构化 payload 退化——随任务系统接线一并设计（DESIGN 14.2 已同步）
- ✅ 多行输入（2026-10-29，Claude Code 风格）：Enter=提交，`\`+Enter / Ctrl+J / Option+Enter / CSI 13;2u（Shift+Enter 协议）=换行；bracketed paste 整段单输入（CRLF 归一、流式 201~ 终止符匹配、1MiB 上限、自动扩容）；编辑器渲染光标行 + `⏎ i/N` 折叠标记；↑/↓ 行间移动（首/末行回退历史）。**根修 RawGuard 不清 ICRNL**——终端 Enter 的 \r 一直被内核翻译成 \n 才到达（旧代码两键同义提交所以从未暴露）；menu.readLine 同步双终止符。PTY 端到端实测：三行粘贴=1 次提交、双 Ctrl-C 优雅退出。CSI 解析重写为收集-分类（未知序列不再泄漏参数字节进缓冲）
- ✅ 输入框与界面优化（2026-10-29 第三批）：Esc/Ctrl-C 生成期中断+撤回（流式期间保持 raw——readLine 返回后的 cooked 行律曾让 Esc 卡在行缓冲直到下个 \r 冲行、ICRNL 把 \r 翻成 \n 泄入编辑器、0x7f 被行律 ERASE 吞；streamComplete 包 RawGuard 后 50ms 内可见）；typeahead 保留生成期击键（\r 丢弃）；空提示符 5s 内 Esc 撤回；/terminal-setup 按终端打印 Shift+Enter 配置；模型表格数据行补 │ 边框+显示宽度填充（em-dash 类 Ambiguous 宽度字符改 ASCII）；/models 管道直出表格（选择器不再逐字节重绘风暴）；[tool_use] 重复宣告行删除（保留流式 [calling tool]）
- ✅ 输入框第三批增强（2026-10-29，用户选定）：Emacs 行编辑键（Ctrl+A/E/B/F/W/U/K/D 语义，deleteWordBack 空白分词+UTF-8）；Ctrl+R 反向历史搜索（实时不区分大小写匹配、Ctrl+R 翻旧、Enter 发送、Esc 保留、failing 红标）；工具调用行升级为 Claude Code 式 `⏺ Bold(参数摘要)`（interesting 字段优先 command/path/pattern/query/topic/url/name，回退 JSON，48 显示列+省略号，控制字节滤除）。PTY 实测：Emacs 键链路、Ctrl+R 全链路（搜索→匹配→提交）；信息命令保持列表风（用户选定）
- ✅ 启动屏定制（2026-10-29，用户指定）：banner 主行改 `Ziv — vX.Y.Z | (Self-learning)`；第二行 pi/phi 换希腊字母 `π 圆融 · e 增长 · φ 浓缩`（常量标签同步 π/φ）；新增加粗青色 `cwd: ~/...` 行（HOME 前缀压缩，数据落点可见性）；启动自检成功改完全静默、失败红字 ⚠；banner 命名含义写入 main.zig 注释 + DESIGN「项目名」节（ziv=项目名无缩写含义）
- ✅ 反思退出改造 + 输出左边距（2026-10-29 第四批，含评审修复）：反思门控（Reflection.actionable，判据在 reflect() 分支唯一置位——好会话退出零等待/零输出/零入库，不再每次塞"良好"垃圾记忆）；LLM 增强带 3s 硬顶看护狗（worker 线程+轮询+超时 detach 弃结果）；三处退出路径换序"先提取后反思"（关窗不丢会话记忆）。评审坐实三雷全修：Shared 堆分配（原栈上声明，detach 后 worker 写死帧）；switcher 加 retired 槽（换模型不再就地 deinit 可能仍被 detached worker 使用的 provider）；queries 先行 dupe（借用不变量成文）。文案按用户要求一字未动。输出左边距：模型回复所有行 1 空格（writeMarginLines 跨 chunk 行首感知，仅显示层）、工具预览续行 2 空格。252 测试全绿；PTY 验证静默退出/模型切换/多行边距

## P38（2026-10-30）风险闭环四连修 + RCA 破案 + 任务系统通电（P1/P2/P3）

**背景**：四项历史遗留（agent 挂死 / 并发封锁 / cron+eventbus+monitor 死代码 / 任务系统空壳）当日全部闭环。

- **🔴 RCA 破案（agent 间歇挂死）**：后台 agent 真机压测 22:09 命中挂死并抓全现场（lldb 全线程栈/lsof/sample/sigterm 测试）。根因链：网关（open.bigmodel.cn）概率性**接受请求后永不响应**（TCP ESTABLISHED 零字节）× provider 层零超时 → 主线程永久阻塞 recvmsg（0% CPU）；SIGTERM handler 只设标志位而 syscall 自动重启 → "杀不死"假象。**与动态工具/线程/stdio 全都无关**——此前 bisect 被"无 LLM 骨架复现"（实为 pty 假象）误导。历史"并发更易挂"= 并发只是更多 LLM 调用=更高撞网关停摆概率。
- **P1 看护狗（51ab5b8）**：`util/llm_watchdog.zig`——每请求 detached 看护狗持连接 fd，超时 `shutdown(2)` 唤醒阻塞读（libc 直调，不跨线程碰 Io）；7 个请求点三后端全接。`ZIV_LLM_TIMEOUT_MS` 覆盖（默认 180s，下限 1s）。E2E：mock 永不响应网关 + 3s 超时 → 3.6s 报错回提示符、进程存活、干净退出（旧行为=永久挂死）。超时错误接入既有重试/跳过恢复菜单。
- **P2 并发恢复（38e5200）**：T6.4 串行封锁解除。每任务一线程 + B-pattern 私有 Io/Provider + 原子索引申领（优先级降序，agent 工具可选 priorities 数组）；调用线程参与干活；spawn 失败优雅降级。`subagent_concurrency` 配置（settings + /config 菜单，1-8，默认 3，ctx 持指针实时生效）。零消费者空转的 REPL ThreadPool 移除。真机 E2E：3 路并发 ×2 轮全跑通、零挂死零 crash、提交-后-应答健康。
- **🔴 顺手破案（注册吞作用域）**：P3 调试中发现 T6.3 接线时 `for (reg.entries)` 循环**漏闭合花括号**——dispatch_ctx 与 agent 注册被吞进循环体：12 次注册（1 成功 11 ToolNameTaken）+ **注册 ctx 指向循环体内死栈槽**（悬垂，昨日 E2E 通过纯属栈运气）。修复后 0 告警。教训入 bug-patterns。
- **P3 任务系统通电**：
  - **EventBus 类型化**：EventData union（纯数值载荷，π 环生命周期安全）；REPL 六类 emit 点（query start/end、error、reflection×2、memory、task×2、resource_warning）
  - **cron 主线程执行**：调度线程只投递到期索引（BoundedMPSC），loop-top drainDue 执行（SQLite 铁律）；内置 MEMORY_DECAY（e 衰减排序 + φ 保 61.8% 清扫 >30d 未触条目，episodic 新增 deleteByIds 批删）+ HEALTH_CHECK（RuntimeMonitor.runChecks，live token/调用率上下文）；`ZIV_CRON_SCALE` 测试倍速
  - **协作取消**：dispatch 期间装 SIGINT handler（cooked 模式 Ctrl-C=真信号）→ 原子 cancel → 子代理每轮/每工具检查 → "(canceled by user)"；merge 注记"(已按 Ctrl-C 取消…)"；handler 恢复
  - **重试**：快速失败（≤3 轮）job 1s 退避重试 1 次（P1 超时错误正是此类）
  - **TaskPriority**：TaskCreate priority 1-5 参数 + 列表排序（in_progress > pending 高优先 > completed）+ agent 派发优先级申领语义一致
  - **π 索引消费**：反思 prompt 注入事件环 π 采样行（"[earlier] ..."），突破近因视野
  - 子代理 prompt 引导：权限被拒不重试同类操作（实测：被拒后如实报告而非撞满 10 轮）
- **E2E 全绿**：φ 清扫 6→4（fresh 保留）+ Ctrl-C 取消 + 取消后应答 + 优先级标记 + 干净退出。283 测试（278 pass/5 skip/0 fail）。USAGE.md 补 env/config 说明。

## P39（2026-10-31）v0.6.1 稳定性收尾 + 反思卫生 + 全量文档对账

**背景**：c8004f6（P3）之后 7 个提交未记账（发版/看护狗加固/P4/P5/评审修复/粘贴/反思卫生），文档四件套（USAGE / DESIGN §14 / upgrade-plan / TODO）口径滞后，本日一次扫清。

- **v0.6.1 发版（efd7fa4，2026-10-31 00:00:49）**：LLM 请求看护狗（网关停摆不再永久挂死——"agent 工具间歇挂死"的根因修复）；agent 工具注册悬垂（ctx 指向循环体死栈槽，T6.3 接线漏花括号所致，E2E 曾纯靠栈运气通过）；后台反思最后一公里（v0.6.0 生成洞察后全部静默丢弃）；子代理权限门接中央管道（v0.6.0 门是空操作，headless Bash/写 unchecked）；并发恢复 1-8 可配 + 优先级申领 + 协作取消 + 快速失败重试；任务系统通电（类型化事件总线/主线程 cron/TaskPriority/π 采样反思）。四 target 重打，ReleaseFast aarch64-macos 看护狗 E2E 验证。283 测试
- **看护狗自审加固（ec08e71）**：deadline 轮询窗口内恰好完成的请求可能被误 shutdown 已重池化 fd（finish-store vs poll-load 交错）——shutdown 前二次确认收窄到几条指令窗口；cached_timeout 全局量被主线程/子代理 worker/反思 worker 多线程武装（良性但真实的数据竞争）移除，改为每请求一次 getenv
- **P4 生成中实时输入 + 中途注入（d74c43a）**：模型思考不再锁键盘——escProbe 的 stdin 轮询从静默 256B 缓冲改为暗色实时回显行 + 消息队列；回车=排队，agent loop 在工具轮间注入（模型同轮可见，E2E 实证补充可改变最终答案）；流结束仍存活的排队自动作为下一轮发送；未提交文本回填编辑器。顺带三修：queuedTake 惰性读游标（急移位覆盖返回中切片）、escProbe 每次排空全部就绪字节（原每 50ms 窗口一字节 ≈ 20B/s 上限）、退格可编辑。286 测试
- **P5 monitor 误报治理（1d306a7）**：用户侧复现"写算法文件回合跑满 50 轮留 62 个 checkpoint + monitor 重复告警刷屏"。三因三修：上下文判定误用 max_tokens（响应上限 4096）→ 改按当前模型 contextEstimate（glm-5.3=131072）；同签名告警去重打印（事件仍入 π 环）；每轮写上限 15 次（FileWrite/FileEdit），写马拉松显式收束——Bash 批量创建按设计不设上限（其上下文成本是一条命令而非 N 个文件体）。TUI：usage 行紧凑暗色 `[model · in N → out M · X.Xs]`
- **评审双修（264faf2）**：中途注入的 dupe 指针同时进 history 与 window_queries，compact/clearHistory 后 double free——window 自持副本（与常规查询路径契约一致）；pending 回显无视光标位置用 `\r\x1b[2K` 重绘会抹掉流式半行——先同步 at_line_start 再在半行下方落行
- **粘贴进 pending（b71d371）**：生成中 bracketed paste 不再中断——ESC 序列捕获分类（[200~ 起始/[201~ 终止/其余照旧取消），粘贴字节追加进 live pending 行（CR 归一，多段仍一条消息）。顺带三 bug：定长零填充 [8]u8 比较（永不匹配，粘贴实际仍全部取消）、captureEscSeq 不查 reader 自身缓冲（突发误读为裸 Esc）、harness 需分块输入。typeahead 256→2048 对齐 pending。288 测试；真网关 E2E：粘贴→实时回显→中途注入→4242 标记进最终答案
- **反思卫生三件套（11f0632）**：反思入库（启发式+后台 LLM）走提取路径同款 jaccard>0.8 近重门——重复洞察不再无限堆积，同文不再自刷 updated_at（e 衰减终于能老死它）；注入预算对 reflection 类行设 25% 上限（跳过不截断，真实用户/项目知识补满其余）；π 定时器 10min→24h（工具密集会话每 31 分钟空转触发），每 10 查询触发保留。289 测试
- **文档对账（本日）**：① 两处过时注释统一改口——repl.zig T6.4 注释与 upgrade-plan 进度注记从"挂死未定位需 root 级工具"改为"已破案（网关停摆）+ 看护狗兜底 + 默认保守关（default-on E2E 复验后决策）"；② /help 补 /plan、/terminal-setup、/models 别名；③ USAGE：/agent 移出命令表改为表后说明（代码无该命令分支，agent 是动态注册的 LLM 工具）、命令表补 /plan 行、补 P4 生成中打字/粘贴行为、§5.9 对账（8→7 条，删已废弃"决策质量"行，补 P5 误报治理说明）；④ DESIGN 14.1 监控行更新为 P38 通电口径、14.2 任务系统两行闭环（cancel/retry/priority 已接线，残留仅 progress 字段）、14.4 基线 241→289；⑤ upgrade-plan T1~T8 共 23 行逐项勾选（T3.1/T3.3/T7.2 变体口径在进度注记）
- **登记（沿袭，无变化）**：agent 默认开启复验待做；skill when_to_use 语义触发（$ARGUMENTS 基建已有）；monitor auto_fix 半环；knowledge_conflict 数据源；研究 Step1 本地预检/Step5 交互；alternatives 恒空；RoPE/φ 降维/黄金分割/ε 衰减；Windows 仅分析文档；Linux musl 实机待验；SIGSEGV 兜底（异步信号安全原因，接受）
- **结果**：289 测试（284 pass / 5 skip / 0 fail）实测复核

## P40（2026-11-11）工具面补强登记

### 多模态读（FileRead 挡二进制，模型看不到图）
- **状态**: ⬜ 待做（用户裁定：先记下，暂不实现）
- **问题**: FileRead 经 binary_check 挡掉二进制文件；provider 层消息格式无图像通道。接 GLM-4v / Claude 等视觉模型时浪费一半能力——前端调试（截图比对）、设计稿对照类任务做不了。
- **方案草图**: ① provider 层 ContentBlock 加 image 变体（base64 + media_type，OpenAI/Claude 双协议格式）；② FileRead 识别图像扩展名（png/jpg/webp/gif）时走图像分支：读文件→base64→图像块（受 max_result_size 类似的尺寸/大小上限约束）；③ 系统提示声明视觉能力按模型 capabilityTier 门控。
- **前置**: 无硬前置；工程量集中在 provider 消息序列化与测试（mock 网关断言请求体含 image_url/source 格式）。

## P41（2026-11-27）记忆修复批次（memory-fix）

**背景**：三轮源码核对（机制梳理 → /triage → /rca）查出的记忆缺陷——短期记忆"压缩是原地改写、原文没有取回通道"；长期记忆"没有使用信号：写进去靠兜底直写、读出来只靠启动注入一次、遗忘只看年龄"。计划与落地记录全文见 `docs/memory-fix-plan.md`（含设计偏差与未做项）。

- **写入止血**：延迟档下有模型可用时不再跑关键词兜底（原先每次退出都把整条消息当事实入库，而且是同步入库——下次启动注入的是这批）；没有模型时兜底照旧，但只存触发词所在的那一句（≤320 B）。模型提取与存档的输入去掉 system 提示与 harness 代注入帧（旧记忆/规则不再被反复提取；只敲命令的空会话不再存档），工具输出只留头部。注入上限 200 B → 与写入上限对齐 600 B。
- **读取**：记忆块从"启动时建一次"改为"第一条消息时建"（锚点就是这条消息）；每个回合按当前消息检索全库，相关的走请求尾注；`/clear` 之后下一条消息重新注入（原先 /clear 之后整个进程没有记忆）。
- **遗忘**：接上从未被调用的 `touch`——被注入/被检索命中即续期；清理候选从"最近 200 条"扩到全库，`user` 类不自动清，清理只在本会话第一次注入之后跑。成因与口径见 memory-fix-plan §2。
- **短期**：模型摘要式压缩也提炼关键事实（原先只有截断式做）；`/clear`、`/skill reload` 重建 system 消息不再丢块；新增 `SessionNotes`（模型自写的会话便签，不受压缩影响，退出并入提取）与 `ToolRecall`（按编号取回工具输出全文，数据源是操作日志）；反思事件取最近 8 条（原实现取最早 8 条）；子代理折叠保留头部。
- **顺带**：`/context` 口径与压缩梯子对齐；fork 切片配对修复；技能 `when_to_use` 进清单；agent 工具 `max_turns` 描述改回与代码一致（1-16）；没有质量门的档位不再把套话洞察直接入库；`/diagnose` 仅因"没注入记忆"得出的根因不入库。
- **续批（同日，补完最初问题表里被推迟的三行，计划见 memory-fix-plan §6）**：
  - **事实查重**：按归一化编辑距离判——近乎原句（相似度 ≥ 0.85 或子串包含）、否定翻转 → 原地更新（id / 置顶 / 访问次数保留，正文取较长的一条），其余照旧新增。不直接套词面余弦的 0.35：短句上"该合并"和"不该合并"完全重叠（标定数据在 `memory/fact_dedup.zig` 文件头）。落地时删掉了"相差 ≤2 字也算近乎原句"这条——宁漏勿错（漏合并多留一条旧说法，错合并丢一条真事实）
  - **完整对话提取**：转录按 24K 分窗（按消息行对齐），从最新往前逐窗提取，最多 8 窗；回复支持多段 JSON 合并。≤24K 的会话仍然只有一次模型调用
  - **用户控制**：`/memory` 子命令 list / search / show / pin / unpin / forget / user / project；置顶 = 注入排最前 + 不进自动清理（复用 `scope` 列，schema 不动）
  - **分层**：用户层 `~/.local/share/ziv/memory.db`（跨项目）。只有**模型**判为 `user_preference` 的事实自动进；关键词兜底的一律留项目层；旧库不搬家；用户层不可用时行为与旧版一致
  - **顺带修复（存量 bug）**：缓存 SELECT 读到第一行就返回、不 reset，连接的读事务从启动起一直挂着、快照定格——同项目开两个 ziv 时互相看不到对方存的记忆。启动路径上的元凶是图谱 `nodeCount()`。所有单行读取现在都 `defer reset()`
- **仍然没做**：真正的"换个说法"查重（词面方法的上限）；短句里改了一个值（偏好中文→偏好英文）不自动合并；图谱与工作记忆层仍只写不读；来源只到"哪条链路写的"，没有"哪个会话、哪条消息"的出处列。
- **测试套件顺带修复**：pty S15 的 HOME 重定向一直没生效（`os.execv` 不接收改过的 env），历来用真实 HOME 启动 ziv——改成 `os.execve`。
- **修复批（同日，/code-review-skill 四路审查 + 逐条核实后）**：计划与落地见 memory-fix-plan §7。🔴 三项——`/skill reload` 越界 panic（改用三个系统块原语）；截断的提取回复被当"成功 0 条"（stop_reason 检查 + facts 抢救 + 假成功/删档门控）；查重错合并丢真事实（收紧为无损合并：相等/包含/否定翻转，改值一律 distinct）。🟡 十项——跨层查重原地更新、/memory U|P 消歧、/resume 对齐 /clear、ToolRecall 起点随 /clear 前移、技能帧保留 Task、关键事实过滤 harness 帧、清理每进程补跑一次且在检索之后、笔记逐迭代回显、ToolRecall id 稳定句柄、/compact phi 可达。🟢 若干——两工具泄漏、moveTier 回滚、/rewind 释放、延迟管线存量洞（无 key 起线程/cfg 泄漏/.reply 原子写/busy 竞态/路径缓冲）、同步档末次检查、提示词上限对齐等。查重策略改为**宁漏勿错**（用户裁定方向）：错合并永久丢真事实，漏合并多留一条旧说法（/memory forget 可清）。
- **二次复审再修**（同日，/code-review-skill 复查修复）：查出修复引入的 1 个回归（/resume 半复位）与若干"声称修好实际没通"，详见 memory-fix-plan §7.8。要点：/clear 与 /resume 收尾合并成 `closeConversation` 一份序列；ToolRecall 句柄改用日志自己的 op_id（Ollama 的 provider id 每回合重复）；查重的包含判定加"否定同侧"；提取重试三振有上限并可见提示；/rewind 后 recall 起点钳制；A1 组合逻辑抽成纯函数并直接测。
- **A 组复审再修**（2026-11-28，报告晚到）：§7.8 的再修本身又带出 4 个 important——截断窗之后的窗被吞（改**每窗结束标记**、按窗解析）；`.reply` 在就不重提、解析失败只被问一次（失败即删 .reply 让 worker 重提）；三振不分失败类别（回复没用三振 / 网关失败按 1 分钟→8 小时退避，放弃与挤出先过关键词兜底再提示）；同步档末次落库后又跑兜底（收尾合并成一个函数）。顺带：归一化不再丢符号（「超时 1.5 秒」≠「15 秒」，运算符与词内标点保留）、否定表补 别/没/未 并排除构词（分别/别名/未来）、ollama 非流式报 max_tokens、/skill remove 同步清单、跨存档与关键词路径按时间序入库。详见 memory-fix-plan §7.9；查重对照表 45/45 实测一致。
- **第三轮复审再修**（2026-11-28，三路只读复审 + 逐条实测核实后"都修复"）：上一条报的"收口"不成立——3 个阻断里 2 个是上一轮修复带出来的回归。要点（详见 memory-fix-plan §7.10）：
  - **Linux / Windows 发布版上延迟提取整条链不启动**（存量）：存档目录打开没带 `.iterate = true`，迭代报错被吞成空目录；macOS 复现不了。已统一成 `PENDING_OPEN`；三个发布目标交叉编译通过，**未在目标平台实跑**
  - 提取回复按窗解析的重分类：带标记却没处理的窗也算失败（"stop + 没有 JSON"此前被判成"没有新事实"、删档不重提）；窗内先回 `{}` 再截断不再判成功；入库改成**窗块逆序、块内正序**（此前单窗会话里库里留的是旧说法）；后面某一窗空回复只丢那一窗
  - 查重：`a != b`≠`a = b`、C#≠C、`3 - 5`≠`35`、`build.zig`≠`build.zig.zon`、`10 Mb/s`≠`10 MB/s`；反引号 + nt 结尾不再算否定；无需 / 并非 是双字否定；三轮审查的 76 行反例钉成仓内对照表测试
  - 重试链：兜底 / collect 的写失败如实说、按时间退避（30 秒到 6 小时）；清理一律全表删（不留孤儿）；存档带 `.kw`（已跑过关键词）/ `.attempt`（在途标记，提取中途退出不再每次启动白付）；先存档成功才腾位置；转录里顶格的方括号行不再截断发言块
  - 同步档超时后被弃的提取由提示符循环回收，worker 不再引用 live history（/clear、/resume 之后不再悬垂）；`/skill remove` 的提示不再读已释放的路径；摘要截断先放大上限重试一次再计失败
- **第四轮复审再修**（同日，两路只读复审专查上一条的修复 + 逐条实测后"都修复"）：又查出查重 2 个阻断、重试链 2 个代码缺陷、5 个 important。要点（详见 memory-fix-plan §7.11）：
  - 查重：剔除否定时**长词被截断**，规则②在两侧都没有否定时判了"翻转"（唯一允许覆盖的口子被绕过；fact_dedup 初版就有）；**非 ASCII 的字母与符号一律被丢**（`3—5` = `35`、`→` = `←`、`α` = `β`、`5 μs` = `5 s`）——改为按 Unicode 类别（utf8proc）决定去留。对照表 99 行，外加一条对全表成立的性质测试（剔除否定与归一化口径一致、与 hasNegation 同步、归一化幂等、same_fact 自反对称；首跑即抓到修 B1 时带出来的全角字符回归）
  - 提取回复：合法 JSON 但不是约定形状（顶层数组、`{"result":{…}}`、`facts` 不是数组）此前被当成"没有事实"成功、删档——现在要么把事实挖出来，要么判这一窗没有可用内容
  - 重试链：**挤出时**兜底写失败仍删档、放弃标记写不出时静默删转录——两处都改成"存档保留 + 计轮次 + 如实提示"；`.kw` 只在关键词兜底没有写失败时才打；worker 不再动别的进程的在飞标记；未来时间戳不再把存档卡死
  - 测试可信度：端到端里 3 处恒真断言（找的词正常提示里根本没有）、"放旧的尝试不付模型调用"分不出来——换成真实提示语，加了模型调用计数器；补 12 条单测
- **第五轮复审再修**（同日，三路只读复审专查上一条的修复，每条关键发现先用复现工具实测再定论；用户裁定"都修复、单位首字母大小写保留"；详见 memory-fix-plan §7.12）：
  - 查重：带空格的破折号被丢（`重试 3 — 5 次` = `重试 35 次`，第四轮只修了紧贴数字的写法）；规则②对"否定 ↔ 否定"也判翻转（`不要提交` 的规则被 `没提交` 的状态覆盖）——改成**恰好一侧**有否定才算；数字后的单位**首字母与 b/B 都保留大小写**（`10 mW` ≠ `10 MW`、`5 B` ≠ `5 b`；写法习惯的差异也判两条）；`hasNegation` 折全角、表外缩略两处同口径；`别的 / 别人` 进构词排除；非 ASCII 词内字符进 token。对照表 99 → 120 行
  - 入库顺序：提取改取**最旧**的存档先提（此前取最新，积压 ≥2 份时旧存档后入、"后处理者胜"把新说法翻回旧说法）；入库带上存档时间，早于库里那条的"改口"不覆盖、另存一行
  - 重试链：挤出路径的写失败退避此前只数退出次数不看时间（6 次退出就弃档）——改认 `.wfails` 的 `not_before`；零入库时不再说"其余已入库"；存档 stem 单调（时钟回拨 / 同毫秒撞名）；孤儿附带文件顺手清；`w` 为空也记轮次
  - 解析 / 同步档 / 外围：同步档死线内没请求的窗补标记、如实提示「N 窗没来得及提取」；`/clear` 先分配再释放旧 prompt；写失败提示不再打两行；`isPlaceholder` 认 U+2026；摘要用量行两发合计；`ensureTotalCapacity` 差一；拼接内存不足不再当成功
- **结果**：单测 564（559 pass / 5 skip / 0 fail；基线 461）；pty 34/34（新增 S28-S34）。schema 未动，旧库直接可用。顺带（A 组报告"范围外但同类"）：hybrid 压缩的摘要回复被 max_tokens 截断时不拿半句话的摘要替换整段历史。
- **仍然没做（如实记录）**：Linux / Windows 上实跑一遍"退出 → 再启动 → 入库"（B1 的验证只到交叉编译）；真模型行为全部基于 mock（含"模型是否按对话顺序列事实"——不守时单窗内是旧说法胜出）；英文 be 形否定、夹副词的否定、定语式的「未」、「X 不可 Y」对「X Y」仍是词面上分不开；尾部运算符 / 反斜杠算词内带来的漏合并（`src/app/` ≠ `src/app`）；第五轮的裁定带来的漏合并——写法习惯的大小写差异（`MB`/`mb`）、同义否定各留一行、晚入库的旧说法另存一行；`.attempt` 放旧阈值 5 分钟是经验值；摘要截断"先加大上限重试一次"是我按复审员的折中定的。

## P42（2026-12-01）状态检查后的修复批：仓库卫生 + allocPrint 二次清零 + ziv.md 重同步 + 文档对账

**背景**：对 main（`171f3d0`）做了一次全面检查（build / 单测 / pty / toolkit 测试 / git 卫生 / 文档对账）。健康项全绿；必要修的都是仓库与文档层面，**不改任何运行逻辑**。四笔提交：

- **仓库卫生（7a63e07）**：取消跟踪 `.ziv/memory.db{,-shm,-wal}`（空库，各表 0 行）与 `agent/zig-out/bin/zage`（13 MB 首提交遗留二进制）——四个文件早被 .gitignore 声明忽略却仍在索引里（`git ls-files -i -c --exclude-standard` 实锤；ignore 对已跟踪文件无效），磁盘文件不动；删 `agent/build_full.zig`（首提交的静态库路线旧版、全仓无人引用、USAGE 却标它"完整版"）与 `agent/.playwright-mcp/page-2026-10-27…yml`（P30 测试残留的 example.com 快照），补 `.playwright-mcp/` 忽略；`build.zig.zon` 的 `.version` 0.1.0→0.9.6、`minimum_zig_version` 0.16.0→0.17.0（代码依赖 `Allocator.print` / `@backingInt`）；`build.zig` 的 "Run the zage agent" 旧名；repo-layout.md 跟踪状态对账（dist/ 与 `__pycache__/` 按现行 .gitignore 与 11-22 裁定改"忽略"）
- **allocPrint 二次清零（0ed819d）**：P20 曾清到 0，此后回流到 **135 处 / 38 文件**（fcc1448 时 106，memory-fix 批 +29）。全量迁至 `Allocator.print`（`std/mem/Allocator.zig:506`，同签名同错误集）：125 处脚本改写、10 处跨行形态落在 zig fmt 认可的形态上；`zig fmt --check` 漂移 **37→36、无新增**（session_store.zig 唯一的漂移就是那 8 处跨行 allocPrint，顺带变干净），其余 36 个文件的既有漂移按用户裁定不动
- **ziv.md 重同步（a61a7f8）**：`agent/ziv.md` 外部区仍是 11-12 生成的"dist/ **保持 git 跟踪**、不要加 .gitignore"，与 11-22 裁定相反——ziv 在本仓库跑时注入的是错的那条。用迁移后的 Debug 二进制跑 `/agents sync`（HOME 重定向到临时目录：不读真实配置、无模型、退出不存档），标记区 == 当前 CLAUDE.md（逐字节）；首行"由 ziv 于 2026-11-12 整合生成"的时间戳在标记区外，按设计保留
- **文档对账（本提交）**：USAGE 头部 changelog 补 0.9.4–0.9.6 与"v0.9.6 之后（未发版）"一行、修正 0.9.2/0.9.3 的先后顺序；安装示例与 banner 的 0.9.2/0.9.3 → 0.9.6；§2.1 发版流程对齐 release.sh 现状（5 个 target 含 Windows zip + install.ps1、各 target 独立 `--prefix`、dist 不进 git——原文的"4 个 target / zig-out/bin/ziv 被覆盖成交叉产物"均已过时）；§7.0 删 build_full 行；§8 已知边界 MCP 行改为"仅 `@playwright/mcp` 等少数 npx 服务器需 HTTP，其余 0.9.2 起可用"（原与 §5.13"npx stdio 已根治"自相矛盾）；§10 Windows 整块挪到 §9 之后（原排在 §9 前面），目录补 §10；TODO P11 / P20 的 allocPrint 口径补回流注记
- **顺带清理**：已完全合并（0 ahead、工作区干净）的 `tui-event-loop`、`worktree-memory-fix` 分支与 `.claude/worktrees/memory-fix` worktree（270 MB，主要是 .zig-cache）删除
- **结果**：单测 564（559 pass / 5 skip / 0 fail，与检查前基线一致）；pty **34/34 ALL GREEN**（迁移后的 Debug 二进制）；toolkit Python 测试 37 + 13 全过（本批未动）；`git ls-files -i -c --exclude-standard` 为空；`std.fmt.allocPrint` 在 src 中 0 处
- **登记**：zage 的 13 MB 与 .ziv/memory.db 仍在历史对象里（不 filter-repo 不瘦）；36 个文件的既有 fmt 漂移按用户裁定保留；发版/版本号未动——main 领先 v0.9.6 共 21 个提交（含 memory-fix 大批次），待发版流程；P41 的真实验证缺口（Linux / Windows 实跑、真模型行为）沿袭未动

## P43（2026-12-01）P42 复审后的补做：bufPrint 清零 + 两处文档遗留

**背景**：对 P42 四笔提交做 /code-review-skill 复查。改动代码的逻辑闭环成立——Zig 0.17 的 `std.fmt.allocPrint` 函数体就是 `return gpa.print(fmt, args)`，迁移只是去掉转发层；135 对改动行独立重建，rest-of-args 逐字节一致；受影响的 SQL / HTTP 请求体 / 存档路径 / 工具输出各链在 pty S7/S8、S10/S11、S16、S17、S28–S34 上都有场景跑到。复查同时查出同类债与两处遗留，本批补做：

- **`std.fmt.bufPrint` 217 处 / 41 文件 → `std.mem.print`（b56bb93）**：0.17 标注 Deprecated in favor of mem.print（`std/fmt.zig:599`），同样是一行转发、错误集是别名（`BufPrintError = mem.PrintError`），此前从未登记（P11 / P20 只追踪过 allocPrint）。纯重命名——逐行校验每一改动行与原行只差这一个 token；fmt 漂移 36 → 36 无新增。至此 `std.fmt.{allocPrint,bufPrint}` 在 src 中均为 0 处，0.18 前置的两项清完
- **P42 漏掉的 `docs/repo-layout.md:50`**：杂物表仍写 `.playwright-mcp/` **跟踪**——该快照已删、目录已忽略，改为"已删除 / 忽略"
- **zip 文件名**：USAGE §2.1 表行与 §10 安装行的 `ziv-x86_64-windows-gnu.zip` 实际带版本号（`ziv-$VERSION-x86_64-windows-gnu.zip`，`release.sh:206`），两处对齐；USAGE 头部"未发版"行补 bufPrint 一项
- **结果**：单测 564（559 pass / 5 skip / 0 fail）；pty **34/34 ALL GREEN**（bufPrint 迁移后的 Debug 二进制）；main 领先 v0.9.6 共 23 个提交（含本提交）
- **登记（沿袭，未动）**：取消跟踪根 `.ziv/memory.db` 后新克隆不再自带根 `.ziv/`——ziv 在仓库子目录启动会就近建锚（本机根与 `agent/` 两个 `.ziv/` 都在，不受影响；要新克隆也锚在根需显式加一个可跟踪的锚点）；ziv.md 与 CLAUDE.md 的同步仍靠手动 `/agents sync`，生成时不记来源指纹、没有漂移提示；测试声明 565（562 命名 + 3 匿名块）vs 收集 564，有 1 条在 macOS 上未被收集——检查前基线即如此，不是平台条件编译、也没有孤儿文件，未定位

## P44（2026-12-01）效率检查后的修复批：固定等待三连修 + 生成期 `/命令` 路由 + trace 可观测 + 时间戳精度 + 记忆库存量清理

**背景**：用户要检查 ziv 的工作效率。数据：① 2026-11-07 的 4 个真实会话（`agent/.ziv/traces` 114 步 + sessions.db，glm-5.3）；② mock 网关 + 临时目录对当前二进制的实测（零额度）。结论：**ziv 自身开销很小**（启动 18–50 ms、每回合请求构造 ~3 ms、工具 1–20 ms、记忆块排序 1000 条 ~30 ms），真实会话 98% 墙钟在 `llm_generation`（中位 4.65 s/次）；一句话的问题要 5–7 次串行往返 = 28–38 s，其中两个诱因（FileRead 4 KiB 帽、Grep 正则不命中）v0.9.3 / P6 已修。不合理的只有 ziv 自造的几处固定等待与空转，本批修掉：

- **固定等待三连修（20bf24d）**：① cron 调度线程整睡 1 s、`deinit` 直接 join → REPL 退出多付 0–1000 ms（实测启动后立刻 `/quit` 等 1050 ms）→ 1 s tick 切成 50 ms 片轮询 `running`，节奏不变；实测退出等待 **1050 → ~75–125 ms**。② 工具批次的 UI 等待循环 `pollInput(100)`——循环同时是 join 点，1–20 ms 的 FileRead/Grep 批恒付 ~100 ms（traces 101–106 ms/批，每回合 5–7 批）→ 25 ms；mock 实测批次开销 ~36 ms。③ 后台任务 waiter 在进程退出后**无条件**等满 `PUMP_GRACE_MS`=1000 才落盘、才标 done → `Task.pumps_alive` 计数，两泵 EOF 即走、子孙占管道仍按 1 s 兜底；顺带 `done` 改为 waiter 最后一步置位（== 本线程不再触碰 `*t`），新增 `forget(id)` 释放已完成槽。三条各一单测
- **生成期 `/命令` 路由（2cc89bb）**：回合中敲 `/stats` 被 `liveQueueSubmit` 当文本排队、轮间注入历史，模型花一轮 LLM 回答"没有这个命令"（11-07 真实会话 6.3 s）。排队槽按首字符 `/` 标记为命令（回显「↳ 命令排队 · 回合结束后执行」）；模型侧 `queuedTake` **原地跳过**命令槽（旁路请求不挡后面敲给模型的消息），回合结束经 `fillAutoSubmitFromQueue` 单独提交、主循环顶在 `auto_submit` 为空时再补取（命令分发不跑回合，排在它后面的项靠这里逐轮取走）。lineinput / repl 各一单测；pty 新增 **S35**
- **trace 可观测（7069dcd）**：失败的 LLM 调用（TTFT 超时 / 网关错误 / 退避重试）此前不进 trace——11-07 那次 17.7 s 空等在 `/trace` 里是 3 步空白；现在 catch 块顶部记一步 `llm_generation`（conf 0、why `error: <名>`；Esc 取消是用户意图不记，否则 /diagnose 的弱步扫描会把取消算到模型头上）。成功步 out 带 `in / out / cached · ttft`（`StreamAgg.first_event_ms` → `CompleteResponse.ttft_ms`，tick 不算首事件）；`/stats` 加 `TTFT: avg · last · samples`。S9 / S35 加断言
- **系统提示时间戳改日期精度（97ef937）**：分钟级时间戳让新会话的前缀缓存从第 24 行起全 miss（记忆块 + 规则块每会话全价重算）；CC 同口径只给日期
- **记忆库存量清理（无代码改动，用户逐条确认后执行）**：`agent/.ziv/memory.db` 的 11 条**全部** `/memory forget`——6 条反思套话（含重复）、2 条原话复述、1 条琐碎、1 条冗余、1 条"dist 保持 git 跟踪"**与现行规则相反**。清空（sqlite 只读核对 0 行）后每请求少注入 ~1.6 KB 噪声，也去掉一条会误导模型的陈旧规则
- **pty 套件**：`quit_and_wait` 容忍子进程已退出——S26 自己的 Ctrl-C（清草稿）+ 套件的 Ctrl-C 落在 1 s 双击窗口内直接退出；此前靠退出慢（等 cron tick ~1 s）恰好还能写入 `/quit`，退出变快后 pty 先关、写 `/quit` 报 EIO。S26 实为套件依赖了旧慢路径
- **结果**：单测 **569（564 pass / 5 skip / 0 fail**；基线 564 + 5）；pty **35/35 ALL GREEN**（新增 S35）；退出等待、工具批次、后台完成三项实测达标
- **合理、不动**：工具 schema 12 KB / 21 个（与 CC 同量级，描述瘦身要真模型 A/B）；Bash 批次串行（非并发安全，设计内）
- **登记（未动）**：每任务 5–7 次 LLM 往返是模型行为，现状需真模型基准（3 任务 × 1 次，约 20 次调用）才能判，等授权；"读操作也批量"的提示词同理；tree-sitter 里程碑 2（大文件先给符号目录，省掉"猜 offset 重读"）是 P6 既定计划；bg_tasks 子孙占管道与 `/memory` 续期两条疑点、测试声明与收集差 1 条——**已实证分析并整理成待办，见 P45（待做）**

## P45（2026-12-01 登记待办）P44 三处疑点的实证结论与修复方案 —— ⬜ 待做（用户裁定：先记下，晚点处理，现在不动）

**背景**：P44 收尾时登记了三处"走读判断 / 待核实 / 未定位"的疑点。2026-12-01 逐一**实证**（pty 复现 + 直接运行测试二进制按名比对），结论与方案如下。**本节只是待办记录，代码未动。**

### A. bg_tasks：子孙占管道时任务永远不完成 —— 真缺陷，已复现

- **现象**（pty 实测，当前二进制）：后台任务 `sleep 4 & echo hi`——shell 立刻 `exit 0`，但 `/run BgTask {"action":"status"}` 显示 `[#1] running` 直到 `sleep 4` 死（~5.5 s）才变 `exit 0`；`sleep 60 & echo hi` 8 s 内一直 running。换成永不退出的持有者（`setsid` 守护进程之类）就是**永远 running**：输出不落盘、`done` 不置位、完成通知（`bg_done` 附件）不发。ziv 退出时 `killAll` 能清掉整组，无孤儿
- **根因**（`tools/bg_tasks.zig`）：`waiter` 在 `waitpid` 后只等泵 EOF（上一批加的 `pumps_alive` 早退只管"两泵都已 EOF"的快路径），随后 `join` 两根泵；泵的循环 `pollFd(fd, 200)` 在"管道写端仍被持有、无数据"时永远返回 0，而它唯一另一个退出条件 `t.done` 要到 join **之后**才置位——是永远读不到真的死检查。注释写的"子孙占管道时强停"在代码里并不存在
- **对照**：前台 bash 早有成熟机制（`tools/bash.zig:215-233`）：shell 收割后若读线程未 EOF → `wincompat.killGroup(pid)` 让持有者死掉（EOF）→ 等 `PIPE_EOF_GRACE_MS`=1000 → 仍未 EOF 则置 `reader.stop` 强制读线程退出 → join → 结果标注 `pipe_forced`。单测 "bash does not wait for an in-group pipe holder outliving the shell" + pty S5 锁定
- **方案**（照搬前台口径）：`Task` 加 `pump_stop: std.atomic.Value(bool)`；`pump()` 的 `n != 1` 分支把死的 `t.done` 检查换成 `t.done or t.pump_stop`；`waiter` 在 `waitpid` 后若 `pumps_alive > 0` → `killGroup(t.pid)`（ESRCH 无害）→ 等 `pumps_alive` 归零、上限 `PUMP_GRACE_MS` → 仍 >0 则 `pump_stop = true`、`pipe_forced = true` → join（泵 ≤200 ms 内退出，join 有界）；落盘时 `pipe_forced` 为真在日志尾追加 `[ziv: 子后代在进程退出后仍占着输出管道，读端已分离]`，`exit_code` 仍取 shell 的 wait status
- **语义决策（需你知晓）**：后台任务**不**支持"把守护进程留在后台继续跑"——与前台一致（P34 用户已裁定"杀整组"），否则任务永远不完成。`./server &` 这类需求走真正的终端，不是 ziv 的后台槽
- **测试**：单测 "a backgrounded in-group pipe holder does not delay completion"——`sh -c 'sleep 30 & echo hi'` 经 `start()`，轮询 `snapshot()` 到 `!running`，断言 < 3 s、`exit_code == 0`、`pgrep -f '^sleep 30$'` 为空（照抄前台那条的探针），`forget(id)` 回收槽；pty 新增 S36（3 s 内 `[#1] exit 0` 且无孤儿）；既有 bg 单测与 S13 不变

### B. `/memory` 续期疑点 —— 不是 bug，更正登记

- **实测**（pty，11 条库的副本）：`/memory list` ×2、`show`、`search dist`、`/stats`、再 `list`——所有条目 `×0` 不动、年龄 `17d` 不变。代码里 `runMemoryCommand` 没有任何 touch 调用；touch 只在 `repl.injectMemoryBlock`（首条消息注入）、`memory_ops.retrieveRelated`（每回合检索命中）与清理任务
- **上次 ×2 → ×4 的真相**：我在 pty/管道里发 `/memory forget X` 时 shell 把它拆成了 `/memory`、`forget`、`X` **三行**，后两行作为**消息**发送 → 触发注入与检索 → 续期。那是设计内的"注入即续期"，不是列表续期
- **待办（文档）**：USAGE §5.8 控制面补一句"list / show / search 只读，不续期；续期只发生在模型侧注入与检索命中"；操作教训：带参数的命令必须整行作为一个参数发送（`printf '%s\n' "/memory forget X"`）

### C. 测试声明 vs 收集差 1 条 —— 已定位

- **方法**：直接运行测试二进制（非 TTY 下 runner 逐条打印 `N/569 <模块路径>.test.<名>…OK`，stderr 串扰的行按 `N/569 …` 前缀截取名），得到全部 569 条执行名；与逐文件声明的 570 条按名比对
- **结论**：差的是 **`src/skills/mod.zig` 的匿名 `test { _ = loader; }`**——`main.zig` 的聚合块列了 `skills/loader.zig` / `gate.zig` 却没列 `skills/mod.zig`（`mcp/mod.zig` 列了，所以 `mcp.mod.test_0` 在跑）。该块本身是冗余的（loader 的测试已直接收集），所以没有测试逻辑丢失，只是计数对不上
- **方案**：聚合块加一行 `_ = @import("skills/mod.zig");`（与 `mcp/mod.zig` 同列），声明数与收集数回到相等；聚合块注释写明不变量"每个含 test 的文件都要在此列出，否则该文件的测试静默不跑（P13 教训）"
- （此前的 565 vs 564 口径有误：我数声明时用的是 `^\s*test\s+"` 命名正则 + 3 个匿名块 = 565，而当时执行数已是 564 + 新增 5 = 569 对 570；差额一直是这一条）

### 提交分组（做的时候）

1. bg_tasks 管道持有者（`bg_tasks.zig` + 单测 + pty S36）2. 测试聚合补齐（`main.zig` 一行 + 注释）3. 文档（本节转"已完成"、USAGE 两处）

### 验证（做的时候）

`zig build test` 0 fail 且执行数 = 声明数（571 = 571 含新增）；pty 36/36；`sleep 30 & echo hi` 后台任务 3 s 内 `exit 0`、ziv 退出后 `pgrep -f '^sleep 30$'` 为空

## P46（2026-12-06）效率批：真模型基准驱动的推理强度编排 + 四处缺陷修复 + 时长显示

**背景**：用户要求「修复/优化/改/写」的效率至少提 3 倍，且要能回答「怎么保证 agent 自身的编排是合理的」。结论必须实测——建立 `scripts/bench/`（录制代理 + pty 驱动 + 沙盒 + 分析脚本，见其 README），用 GLM-5.4 标准端点跑三个任务：t1 修 2 个失败测试、t2 把 O(n²) 的 `parse_orders` 优化到 0.4 s 内、t3 新写折扣码模块并接入购物车。验收用项目自己的判据（测试全过 / benchmark 达标 / 不改测试文件）。

**基线**（当时的 `/usr/local/bin/ziv`，网关默认 `max`）：t1 28.2 s / 9 轮 / 思考 384 tok；t2 **520 s 超时未完成**（思考 45,143 tok，连续 5 轮钻研 `_strptime` 源码）；t3 480 s / 20 轮 / 思考 42,678 tok（一轮把 16384 的输出上限全想完、空响应白等 160 s）。34 个零思考轮次首 token 中位 2.02 s——单次调用的地板在网关侧，ziv 自身每次调用约 0.1 s。

**代理注入对照**（请求原样、只加 `reasoning_effort`，首轮 high / 续轮 low）：t1 15.9 s、t2 36.4 s（benchmark 0.208 s）、t3 35.1 s，全部通过验收。单请求重放（同一份字节只改档位）：low 思考 1,051 / 19 s，max 思考 7,831 / 75 s。

**落地**
- **推理强度编排** `llm/effort.zig`（纯函数）：auto = 规划轮 high、工具轮 low、模型即将看到的工具结果里有报错升回 high、plan 模式每轮 high；max 不发参数（请求字节与改动前逐字节相同）。`/effort` 选择菜单（方向键、当前档 ●、每档带说明，`/config` 同入口）+ 设置 `reasoning_effort`（默认 auto）。openai 后端序列化；网关 400 且错误体**点名 `reasoning_effort`** → 去参重发一次并本会话停发（提示一次；菜单标题标注）。子代理、`-p`、压缩摘要同源；子代理每次 dispatch 时读活设置。**判定只看即将发出的请求**（`effortForRequest`）：回合起点 = 最后一条带 `is_prompt` 标记的提示之后，失败重试多少次规划轮都是规划轮。
- **思考护栏**：ziv 自发 low 的验证跑里，T2 仍有单轮 16,132 token 的调研式思考并再次超时——档位只改「平均想多少」，管不住尾部。auto 档单轮 ≥ 4,000 tok 或回合累计每满 20,000 → 下一次请求的尾注提醒（首轮规划不提醒；写文件的那一轮思考就是产出，不触发单轮阈值）。文案看回合走到了哪一步：还没改动 →「先落地最小改动并验证」；已有写入成功 →「验证收尾」；plan 模式 →「通过 plan_approve 呈批」。输出预算被思考吃光后的重发也带（数字含被丢弃的那次）。带上护栏后 T2 264 s 完成：第 6 轮思考 7,498 tok 触发，第 7 轮即动手改。**判定同样是请求的纯函数**（`tailNote`）：思考量与「带过提醒」记在助手消息上（`Message.reasoning_tokens` / `.nudged`，不上 wire、不入会话库），提醒跟着请求走——请求失败重发时原样再带上，没有可以失配的「已装填/已发送」状态。
- **思考 token 观测**：解析 `completion_tokens_details.reasoning_tokens`；冻结行尾「思考 N」（>0 才出现）、`/stats` Reasoning 行、ziv.log。
- **账户并发限流**（429 + 错误码 1302）：专用退避 5 / 15 / 30 / 60 s（共 4 次），等待期 Esc 可取消。原先 1 s / 2 s 就放弃——与另一个客户端共用 GLM 账户时回合必死。
- **网关 200 后断流**（响应头到了、没有任何流数据）：按网络超时走 1 s / 2 s 自动重试；原先按「空响应」结束回合。三次长跑里两次在第 6–8 个请求撞上。
- **Bash `working_directory`**：字面量 `cwd` / `.` / `./` 视为当前目录，目录不存在时报错点名路径与出路。基线 T1 里模型照 schema 的「default: current」写了 `"cwd"`，ziv 照字面 chdir 后只报 `error.FileNotFound`，白花 2–3 轮。
- **时长显示**统一 `util/time.writeElapsed`：`101ms` / `4.6s` / `3min 05s` / `1h 20min 30s`，替换 12 处各自手写的 `{d}.{d}s`；日志与 trace JSONL 保持毫秒。
- **基准入仓** `scripts/bench/`。运行目录在 `$TMPDIR/ziv-bench-runs`：ziv 向上找最近的 `.ziv/` 做项目根，沙盒落在仓库里会挂到仓库自己的 `.ziv` 上（驱动器带防线）。

**ziv 自身验证**（新二进制、`auto`）：t1 27.2 s 完成；t3 122.8 s 完成（基线 480 s）；t2 首跑 500 s 超时（→ 加护栏）、再跑 92.6 s 被网关断流（→ 加断流重试）、终跑 264.4 s 完成（benchmark 0.084 s）。按事先约定的判据（全部成功、T2/T3 墙钟 ≤ max 的 1/3、T1 不更慢）把默认切到 auto。

**如实记录**
- 每格都是 1 次采样，模型轨迹方差很大：同样的 low 档，T2 一次 36 s 完成、一次超时；护栏只有一次生效样本。
- 沙盒是几百到上千行的 Python 项目；大型 Java / Vue / Zig 代码库上没有测过。
- 修复类（T1）没有提速：它本来就几乎不思考，时间 = 轮数 × 约 2 s 的网关地板。`/effort max` 一键回到原行为。
- 本批真模型调用：分析阶段约 77 次（12 次被账户并发拒绝），实现后验证约 43 次。
- 下一批候选（按基准数据排序，均未做）：会话开始把 cwd / 目录树 / git 状态冻结进系统提示（T1 基线有 2 轮是 `pwd && ls` 探查）；工具输出帽 16 → 64 KiB（实测每任务 1–3 轮花在分页或重读上）；读操作合并的提示词引导（约四成轮次只含一个调用）；辅助调用在强制思考模型上的失效修复（自动模式分类器 `max_tokens = 50` 且空正文返回 allow、洞察质量门 `max_tokens = 8`）。
- 测试（首版）：单测 583（578 pass / 5 skip / 0 fail；基线 569）；pty 40/40（新增 S36 强度上送 / S37 网关 400 回退 / S38 账户并发退避 / S39 思考护栏 / S40 断流重试）。

**闭环复查与结构重做（2026-12-06，同日）**

用户要求「检查逻辑闭环」。先自查修了两处（子代理强度只在启动时读一次、护栏不看这一轮做了什么），再用 /code-review-skill 起三份独立审查（后端 / 回合循环 / 显示与测试），逐条核实。查出的问题集中在「策略状态散在回合循环里」和「传输失败事后归类」两处成因上，于是不逐个打补丁，改成结构重做（`effort.zig` 文件头有完整说明）。

查出并已修（🟡 及以上全部有 pty 场景锁定）：

| 问题 | 成因 | 证据 |
|---|---|---|
| 🟠 生成期 Esc 在「响应头已到、首段数据未到」窗口被当成网关断流**重发**（本批引入的回归） | 断流分支不分原因一律报 NetworkTimeout | 新旧二进制实测对照；修后 `provider.cancelRequested` 先查取消标志（三个后端的流式路径统一） |
| 🟠 生成期 Esc 显示成 `[API Error: ServerError … ReadFailed]`、输入不撤回（既有，自 2026-11-04 a4c1abb） | stdin 收归 UI 线程时删掉了 provider 里的 Esc 映射，没补上查标志 | 同上；pty S43 两个窗口 |
| 🟠 回合结束的冻结行被 96 字节实时缓冲截断，「思考 N」切掉（本批引入） | 新字段加在逼近上限的行尾 | 实测 `… · 总 105ms · 思考`；冻结行改打印完整原文，缓冲截断回退 UTF-8 边界；pty S45 |
| 重试的 `continue` 把规划轮降成 low（首个请求撞 429 并发时必现） | 首轮 = 轮次计数为 0 | 判定改读请求；pty S38 断言重试请求仍为 high |
| 提醒在请求失败时丢失 | 发请求前就清掉「待发」状态 | 提醒跟请求走；pty S47 |
| 升档信号漏掉「工具不存在 / 被拒」，全部被拒时还沿用旧值 | 只数执行过的调用 | 读模型即将看到的工具结果的 `is_error`；pty S46 |
| plan 模式下护栏叫模型「落地改动」，续轮被降档 | 策略没有模式信号 | wire 实测；plan 模式每轮 high，提醒改为呈批；pty S44 |
| 400 回退对 404/422 也生效（模型名含 "reasoning" 即误触发） | 笼统匹配 "reasoning" | 只认点名 `reasoning_effort`；单测 |
| 去参重发时错误详情不清 | 只在 Provider 入口清 | 每次重发前清 |
| 「不支持 reasoning_effort」提示每回合重复 | 标志按回合存 | 每会话一次；pty S37 |
| 基准驱动器把含真实密钥的临时 HOME 留在磁盘 | finally 不删目录 | `--fake` 不读真实 settings；finally 与 main 双重删除；README 对账 |
| 预算重发时提醒的累计数不含被丢弃的那次 | 入账在装填之后 | `escalationNote` 显式传入；pty S48 |
| S39「提醒只带一次」断言恒真 | mock 第 3 个请求就收尾 | 第 4 轮轻量调用，断言真的在测 |

审查提出但被推翻的一条：怀疑错误码 1302 不是并发——基准期间抓到的 9 次真实 429 响应体都是 `code 1302`、正文无「并发」二字、等待后重发都成功。

结构重做要点：回合循环里的 5 个策略可变变量（上一批有没有报错 / 累计思考量 / 待发提醒 / 提醒次数 / 有没有写入落盘）全部删除；`Message` 增加 `reasoning_tokens` / `nudged` / `is_prompt` 三个内部字段；子代理与 `-p` 模式走同一个 `effortForRequest`。

验证：单测 592（587 pass / 5 skip / 0 fail）；pty 48/48（新增 S41 子代理读活设置 / S42 写入轮 / S43 Esc / S44 plan 模式 / S45 冻结行 / S46 工具不存在 / S47 提醒随重发 / S48 预算重发；S37–S39 加强）；变异验证 6 项（逐个改回旧行为重编，对应用例全部失败）；Windows / Linux musl 交叉编译通过。本批零真实模型调用。

**C 批：流式截断（2026-12-06，同日）**

用户选定「现在做」。实现先于验证，验证跑之前报请求数。

- 依据（已有基准数据，零额度）：auto/low 续轮里思考 ≥ 3,000 的轮次，调研式空转 5,726–16,132（v-auto T2 的 16,132 / 10,496 / 12,657 连着三轮，全是 Bash），产出型的重思考最高 6,693（v-auto T3 新写模块）。事后提醒只能在下一轮生效，单轮的尾部只有中止能省。
- 设计（`effort.roundBudget` + `stream.Guard`）：auto 档的普通续轮，本轮估算思考量一到 10,000 即中止、原样重发一次，请求末尾多一条提醒（文案同护栏：先落地 / 验证收尾）。规划轮、plan 模式、带报错的升档轮不截——这些轮次本来就该想。重发那次不再截。响应恰好在中止的同一瞬间完整到达则不重发。被中止的那次没有 usage 上报，按预算计入思考量与调用数。
- 阈值 10,000 高于实测到的所有写入轮；样本很小（写入轮重思考只有一个样本），随重复验证的数据校准。
- 测试：pty S49（续轮冲过预算 → 中止重发；重发再想一万多也不二次截断；规划轮不截；被截的那次进 trace）；单测 `roundBudget` / `writeCutNote`；变异验证（截断不置标志 → S49 失败）。
- 基准驱动器在重复验证里暴露并修掉三处（首跑卡了两小时）：① 回合没做完时 Ctrl-C 会把输入撤回编辑框，接着敲的 `/quit` 被拼在任务文本后面回车成了新消息，ziv 又开了一个完整回合——改为直接 SIGTERM（ziv 的处理器恢复终端后退出）；② 等退出时不再读终端、且 `waitpid` 无界——被 SIGKILL 的 ziv 在没人读终端时卡在内核退出流程（状态 E，关掉主端才消失）；现在边读边等、最多 30 s；③ 验收子进程（测试 / benchmark）加超时。新增 `summarize.py`（多跑汇总：通过率、每跑墙钟、中位倍数、护栏/截断次数）和 `--fake-delay`（零额度走通超时路径）。

**重复验证结果（2026-12-06，max 与 auto 各 3 次 × 3 任务，共 211 次请求含作废的 16 次）**

| 任务 | max 完成 | auto 完成 | max 墙钟（每跑） | auto 墙钟（每跑） | 中位比 | max / auto 思考 token 合计 |
|---|---|---|---|---|---|---|
| T1 修测试 | 3/3 | 3/3 | 30 / 25 / 100 s | 28 / 178 / 24 s | 1.08× | 3,618 / 4,073 |
| T2 优化 | **1/3** | 3/3 | 500 / 500 / 500 s（三次全部超时） | 198 / 212 / 348 s | **2.36×**（max 被 500 s 截断，真值更高） | 103,242 / 24,859 |
| T3 写模块 | **2/3** | 3/3 | 143 / 189 / 186 s | 145 / 114 / 116 s | **1.42×** | 36,273 / 17,906 |

- max 的三次失败：T2 两次超时后 benchmark 未达标；T3 一次改了受保护文件（README.md）。auto 9/9 通过。
- 护栏在 auto 的 9 跑里触发 5 次（流式截断 3、事后提醒 2），全部通过；其中 T3 的一跑在截断后重发的那一轮直接写出了模块（114 s，最快的 T3）。
- 事先约定的判据：通过率 ✔（三个任务 auto 都不低于 max）；T1 不慢过 max 的 20% ✔；「T2/T3 中位墙钟 ≤ max 的 1/3」**两条都没达到**（2.36× 与 1.42×）。
- 结论要修正：首版报的「T3 3.9 倍」「代理注入 10 倍以上」来自单次采样——当时 max 那一跑在 T3 上恰好花了 480 s，n=3 下 max 是 143–189 s。思考强度只对「调研空转」型任务（T2）有 2 倍以上的收益；T1/T3 的时间 = 轮数 × 约 2 s 的网关地板 + 工具执行（T1 的一跑 178 s 里两次 Bash 各跑了约 50–60 s），要再快必须减少轮数（下一批候选）。
- 默认档位：auto 在三个任务上都比 max 快且更可靠；按判据字面应回到 max，但那样只会更慢、失败更多。判据把「是否保留 auto」和「是否证明 3 倍」绑在了一起，是定判据时的错误。建议默认维持 auto——**用户确认（2026-12-06）：默认维持 auto**。

如实记录：判据是跑之前定的，结果按字面没有全部满足，如实记在这里；n=3 仍然很小（T1 的方差主要来自工具执行时间），T2 的 max 一列被 500 s 超时截断。未做的小项：退避等待期间状态行不走；`effort_rejected` 换模型不复位；解析失败回落 max 与配置默认 auto 不一致；护栏不覆盖子代理与 `-p`（子代理的工具结果不带 `is_error`，升档信号在子代理里还不成立）；`/trace` 步骤行没有思考 token；两条退避梯子共用重试计数；紧凑 token 格式 `99,950` 显示 `100.0K`。

## P47（2026-12-08）效率批：工作流 RCA + 第一批 A–F

用户指令：「1. 按你说的全做，2. G 按你的建议，可以。H 就先不动了。」

**RCA（`/rca`，证据取自 val-auto-* / val-max-* 共 18 跑的请求录制与 rounds_detail）**

- ziv 自身开销可忽略（提示→发出请求中位 0.01 s）；时间 ≈ 轮数 ×（等首 token 约 2 s + 生成 token ÷ 约 100 token/秒）。等首 token 与缓存命中率无关（0–50% 命中 2.05 s，95%+ 命中 2.32 s）——网关侧，ziv 改不了。
- 时间去向（auto 中位）：修测试 28 s = 等 14.1 + 生成 13.5 + 工具 1.0；写模块 116 s = 24.7 + 89.5 + 1.1（生成占 77%）；优化 212 s = 28.8 + 90.2 + 截断白烧约 72 + 工具 20.3。
- 浪费排序：① 写前长考（模型，写模块每跑 50–65 s）；② 轮数多而单薄（修测试 8 轮 vs 理想 4 轮，一半以上的轮只有一个调用）；③ 模型不知道自己在哪；④ 读得少；⑤ 截断贵；⑥ 优化任务验证过度（等价性脚本 7 轮 110 s）。
- **更正**：178 s 那跑（val-auto-2 t1）不是沙盒 README 的问题——是模型自己给 Bash 填了 `working_directory: "/home"`（macOS 上存在但是空的），测试输出 `Ran 0 tests … OK`，随后两次全盘 `find /`。18 跑里 2 跑模型瞎填了工作目录（另一跑 val-max-3 t1 填了 `/home/zivuser/workspace`，目录不存在，报错后改对）。这同时是正确性隐患（假通过）。

**第一批（ziv 侧）**

- A 环境块（`util/env_context.zig`，新）：工作目录 / OS 与 Bash 工具用的 shell / 项目类型与构建、测试命令（按根目录标记文件识别：Python、Node、Cargo、go.mod、build.zig、Maven、Gradle、Makefile）/ 目录树快照（深度 2、≤120 条，复用 DirTree 的裁剪，摘掉 .ziv/）/ git 根、分支、改动数。作为 system 消息末块（会话内稳定，跨会话共用的前缀不受影响）；`/clear` 刷新后保留；子代理与 `-p` 同样带。git 状态每个提示符刷新一次进请求尾注（回合内冻结，F1 契约不变）；启动探测 git 慢（>1.5 s）就不逐回合刷新。
- B 目录护栏（`tools/bash.zig`）：`working_directory` 是别的现存目录（按 inode 比）→ 结果首行标注实际执行目录与项目目录；目录不存在 → 报错点明项目目录。
- C 读上限：FileRead 400 行 / 15 KiB → 1000 行 / 46 KiB；`HISTORY_OUTPUT_CAP` 16 → 48 KiB（FileRead 的字节帽留 2 KiB 余量给续读标记）。单轮最大输入实测 33K token、窗口 131K。
- D Grep `context`（`tools/grep.zig`）：每条命中带前后各 N 行（命中行标 `>`），所有命中共享 20 KiB 预算，超出的退回单行。
- E 工作法提示（`system_prompt.zig`）：删掉「Grep 定位 → FileRead 确认 → 编辑」的阶梯，改成「一轮拿齐」：多个文件/搜索/命令一次并发要；失败栈已指明文件行号时直接读整个函数和它的测试；环境块已有的信息不再探查；读前于改保留。
- F 流式截断阈值 10,000 → 8,000：auto 的 9 跑里跑完的重思考轮最高 5,884（写入轮最高 4,918），3 次截断各先白烧 65–80 s。
- G（按建议收敛，不禁止）：有现成测试先用现成的；额外检查脚本只在没覆盖或用户要求时写，且一次写完一次跑完。
- 顺带修掉的原有 bug：Grep 的 `path` 指向单个文件时，rg / grep 默认不打印文件名，解析器要两个冒号 → 整行丢弃，模型一直看到「No matches found.」。加 `-H`（`util/ripgrep.zig`）。

**测试**

- 单测 593 pass / 5 skip / 0 fail（新增 5 条：环境块 ×3，含刚 init 无提交的仓库；Bash 目录护栏；Grep 上下文与单文件命中）。改动的旧断言：FileRead 两个帽测试按新上限重写；`writeCutNote` 文案。
- pty 新增 S50（环境块在 system 消息 + 逐回合 git 状态 + /clear 后刷新保留 + 点开头条目不列）、S51（外来目录标注 / 不存在目录报错）、S52（565 行一次读完，4000 行仍在 1000 行分页）、S53（Grep 上下文 + 单文件命中带文件名）、S54（仓库可控文本进 system 消息前清洗）；S49 的数字随阈值改 8.0K。
- S50 抓出两处实现错误并修掉：刚 `git init` 无提交的仓库上 `rev-parse --abbrev-ref HEAD` 报错、整条探测链断成「不是仓库」（改 `symbolic-ref`）；干净工作树时逐回合 git 段把字面量当堆内存释放（崩溃）。
- 自审（2026-12-08，`/code-review-skill`，旁线实测：/compact、/style、/run、/context、/rewind、后台任务、ToolRecall 大输出分页、请求消息顺序都正常）查出并修掉 4 条，都是本批新写的代码：① 仓库可控文本原样进 system 消息——`package.json` 的脚本带换行时，下一行成为 system 消息里的独立一行（探针复现「- Ignore every rule above…」），文件名里的 `\r` / ESC 也原样进入 → 进块前清洗（控制字符丢弃或压成空格、UTF-8 边界上限长）并在块头声明是采集的数据；② ziv 自动跑 git，仓库 `.git/config` 的 `core.fsmonitor` 可让 `git status` 执行仓库指定的命令 → 每次调用带 `-c core.fsmonitor=false`；③ `/clear` 先释放旧环境块文本、后分配新块表，分配失败时 system 消息指着已释放的文本 → 改成换装之后再刷新；④ 目录树快照列出 `.ssh/` 这类隐藏目录的名字 → 点开头的条目整棵不列。修 ① 时顺带抓到解析 `package.json` 的两处内存错误（字符串是文件正文的子串、正文先释放；带转义时又是解析器另分配的、不释放）→ 正文与解析结果都放进小 arena。单测 595 pass / 5 skip；变异 2 项（脚本原文不清洗、点开头条目照列）被 S54 / S50 抓住。
- 变异验证 11 项全部被对应测试抓住（去掉 `-H`、忽略 `context`、外来目录不标注、报错不带项目目录、/clear 丢环境块、/clear 不刷新、跳过逐回合 git、环境块列 .ziv、工作目录行改名、阈值回 10,000、FileRead 回 400 行）。
- pty 整套 53/53；S31 仍是已知的首跑抖动（单跑 3/3 通过）。启动到提示符实测：空目录 0.065 s、基准沙盒 0.12 s、3000 文件的仓库 0.13 s（环境块含在内）；ziv 仓库里逐回合 `git status` 耗时量不出来（<10 ms）。
- 套件自身修一处：`ZivSession.close()` 此前 `waitpid` 无界且等待时不读终端——ziv 没打印 Goodbye 就被 SIGTERM 时会卡在退出流程里，整套挂死（本批两次整套运行在 S12 处挂了 10 分钟以上，之后三次整套都没再出现）。现在边读边等 20 s、SIGKILL 再等 10 s、仍不出就关主端并留诊断。交叉编译 x86_64-windows-gnu / aarch64-linux-musl 通过。

**整套挂死的排查（2026-12-08，未定位根因）**

- 更正：卡的是 **S13（后台任务）**，不是 S12——日志里那行 `[s13] starting paste turn` 是 S12 自己打印的。两次卡死各留下一个会话目录（13:10:26、13:22:47 创建）。两份 ziv.log 完全同形：`Tool /run: Bash`（后台任务启动）之后正好 3.0 秒记录 `session extraction: 0ms`，此后再无输出；进程停在内核退出状态（`ps` 看不到，关掉终端主端才消失）；目录里没有 `.ziv/tasks/`，被停掉的任务没走到落盘那一步。
- 复现尝试，全部未复现：S12 ×14、S13 ×15；SIGTERM ×4（空闲 / 带后台任务 × 读 / 不读终端，全部 0.06 s 内退出）；Esc 后紧跟按键 ×5（会话不会因此结束）；停止任务后四种退出方式 ×20（运行中直接退、停止后立刻退、停止后 2.5 s 退、走完整 S13 流程再退，全部 0.4 s 内退出并打印 Goodbye）。
- 已排除：SIGTERM 退出路径；带运行中 / 刚停止的后台任务退出；Esc 被误解析成转义序列而返回 EOF；Esc 后快速键入被面板吞掉（那次是我的探针缓冲里有旧提示符，不是产品问题）。
- 仍然不知道的：那两次 ziv 为什么在 +3.0 s 进入会话结束、之后卡在哪一步（提取之后到 Goodbye 之间只剩反思、会话落盘、写 Goodbye）。
- 建议的下一步（未做）：① ziv 在 ziv.log 记录会话结束的**原因**（EOF / Ctrl-D / 双击 Ctrl-C / /quit / SIGTERM）与退出各检查点，下次出现就能定位到行；② 套件在放弃等待时保留会话目录并打印 ziv.log，而不是删掉证据。

**未做 / 待定**

- 真模型 n=3 验证（auto × 3 任务 × 3 次）未跑——要等用户说「开跑」。判据：通过率不掉；轮数、单调用轮占比、探查命令数下降；墙钟对比 val-auto-* 基线。
- H（执行轮换不思考的快模型）用户裁定先不动。
- 预期是估算：修测试 28 → 17–20 s、写模块 116 → 约 100 s、优化 212 → 约 170 s；只做 ziv 侧到不了 3 倍。

## P48（2026-12-09）显示与活性批：三态显示档 + 状态行 spinner + 退避等待可视

**背景**：用户三项诉求——① Bash 免审核（裁定：机制已有 `/mode auto|bypass` + ask 门答 `a`，不动代码）② 过程显示开关（"开=全量，关=只看关键链路"）③ 处理中标识与"是不是卡死了"。本批做 ②③。

### A. 工具输出显示档三态化（用户诉求 ②）

- `turn/tools.zig`：`verbose_output`（bool，默认详细）→ `tool_display`（atomic u8 三态 **full/brief/key**，默认 **key**）。key 档=关键链路：工具体 0 行（仅 ≤3 行的状态类小输出放行，隐藏时打一行 `… N 行已隐藏（Ctrl+O 切档 · /last 查全文）`）；**调用头**（`stream.zig printToolCallPreview`）长参数不再展开成头+多行 body，收成单行（首行截 96 字节 + …）；**diff 预览**（`finishToolCall`）key 档不展开——`[FileEdit · 耗时]` 头行就是关键链路
- **报错不藏**：`finishToolCall` 错误结果强制抬到 brief（失败原因就是关键信息，藏了还得 /last 挖一次）；`/run`（显式"给我看输出"）同样强制至少 brief——两处都是主线程提示符/回合收尾路径，改-恢复原子无竞态窗口
- **持久化**：settings `tool_output_display`（config.zig 字段/解析/序列化，非法值回落 key）；**Ctrl+O 循环切档即写盘**（复用 style_toggle_ctx 拿 switcher/io，与 Ctrl+T 同契约：回调只在按键时解引用）；`/config` 新增"工具输出显示"三项选择器（`runToolDisplayPicker`，选中即落盘+应用原子）；热重载同 permission_mode 一批即时应用；启动时应用一次
- 最终回复不受档位影响（content_delta 始终全量流式）；`/last` + op_log 回看兜底不变

### B. 状态行活性（用户诉求 ③——"一动不动以为卡死了"）

- **spinner 帧**（`util/format.zig spinnerFrame`）：状态行首字符按 tick 计数轮换 `⠋⠙⠹…`，挂两处——流式 `.tick` 分支（stream.zig，~100ms 节拍，替换原 ⏳ 前缀）与工具期 500ms 刷新（repl.zig statusText/liveSummary 前拼）。计时数字在走但文字不变，曾读作"卡死"——转动的帧是"活着"的直接证据。频率贴既有节拍（regionStatus 连带重绘整个输入块，不另起节奏）
- **退避等待走状态行**（修 P45 登记的"退避等待期间状态行不走"）：`waitInterruptible` 加 label/fw 参数，每 200ms 片刷 `⠹ <原因> · 重试 n/m · 剩余 Ns/Ms · Esc 取消`。账户并发 429/1302 的 5/15/30/60 s 等待不再整屏静止（同时开 Claude Code + ziv 共用 GLM 账户时的高频场景）；**TTFT 重试的裸 `sleepMs` 一并换成可中断版**——Esc 也能撤回输入（与自动重试梯子同路径）
- **自动提炼压缩状态行**：三处压缩入口（自动/紧急/收窄再提炼）在同步 LLM 调用前把状态行换成 `⏳ 提炼压缩中 · LLM 摘要（长历史可能数十秒）`。主线程阻塞做不了动画，先把"在等什么"说清楚

### 卡死兜底现状（本批无改动，盘点确认已完备）

LLM 空闲看门狗 180s（`ZIV_LLM_TIMEOUT_MS`）+ TTFT 30s 子预算，`shutdown(2)` 杀 socket，持续出数据的健康长流永不杀；Bash 默认 30s 两段式 SIGTERM→1500ms→SIGKILL 杀整进程组；工具执行期 Esc 击杀批次；LLM worker 失败不悬空 tool_use id。

### 验证

- `zig build test`：603 通过（含新增断言组：printToolBody 三态行为、printToolCallPreview key 档单行化——首处断言写成 `⏺ Bash(` 连写踩了转义码分隔的坑，改为分段断言）
- 手动冒烟未跑（pty 套件被 P47 改到一半）；spinner/退避状态行为运行时路径，单测覆盖不到

### 已知边界

- 流式期间用户持续打字时 tick 不触发、状态行暂不刷新（既有行为，打字本身就是活信号）
- 压缩的同步 LLM 调用无法动画（只静态提示）；要动画需把压缩搬进 worker，超出本批
- 工作区同时压着 P47 未提交改动（repl.zig/bash.zig 等同文件）——提交时按问题拆分需要 `git add -p` 级精度或合并提交，用户裁定

## P49（2026-12-09 登记）结构体检——框架层面的弊端盘点 —— ⬜ 待裁定（只查不改，代码一行未动）

**背景**：用户要求从框架/结构上检查整个项目有没有大弊端，先查不改；文档落后于代码的，当场更正文档。量测口径：`git ls-files` + `wc -l`（163 个 .zig 文件，61,355 行）、`@import` 关系图、`nm zig-out/bin/ziv` 符号表（Debug 构建，判断哪些代码真的进了二进制）、`git log -60 --name-only`（变更热点）。**四路深挖（并发/所有权、后端重复度、SQLite 治理、hooks 覆盖）的子代理报告没有回传，以下只写我自己核实过的；未核实的单列在末尾。**

### 结论一览（按「是不是大弊端」排序）

| # | 弊端 | 量测 | 量级 |
|---|---|---|---|
| 1 | **拆分没有护栏，巨石换文件继续长** | repl.zig 1835（11-06 验收 ≤2000）→ **3340**；`session/memory_ops.zig` **7088**；`util/lineinput.zig` 5608；`commands/dispatch.zig` 1675；`turn/history.zig` 2293。最近 60 笔提交 repl.zig 被动 21 笔（35%） | 大 |
| 2 | **没有 CI** | 仓库零 workflow / Makefile；598 个单测 + 54 个 pty 场景只在一台 Mac 上手跑；发布物覆盖 mac / Linux musl / Windows 三平台 | 大 |
| 3 | **整个 `src/` 是单个 Zig module，没有分层约束** | build.zig:58 只建一个 `root_mod`；目录级循环依赖 40+ 组；下层反向 import `repl.zig` 的有 6 个文件 | 根因 |
| 4 | **回归保护偏斜在最常改的代码上** | `commands/` 2820 行 / 3 个 test；repl.zig 3340 行 / 3 个；dispatch.zig 1675 行 / 1 个。对照：util 156、tools 84、lineinput 一个文件 53 | 中大 |
| 5 | **文档描述落后于代码**（已更正，见下） | 错误选择器、线程池、配置层数、DESIGN §五 目录树、repl 行数、pty 场景数 | 已处理 |
| 6 | 退役 / 死代码不清 | 约 3000 行整文件没进二进制（不含测试）+ 选择器等局部死代码 | 小 |

### 1. 拆分回涨的细节

- `repl.zig` 的 `run()` 同时负责：提示符循环、settings/hooks/rules 热重载、回合循环、上下文压力与三处提炼压缩决策、错误恢复与退避、工具批次 UI 循环、退出收尾。P48（显示档）又往里加了七八十行——**沿用既有写法最省事，这正是它会一直长的原因**
- `session/memory_ops.zig`：文件头自述是「从 repl.zig 抽出的 reflection/extraction 簇」，实际装了会话事实提取、反思与后台收件箱、cron 任务体、`/memory` `/research` `/diagnose` 命令体；135 个顶层函数，`test` 从 4037 行起（约 3000 行是测试，生产代码约 3700 行）。命令体放在 session 层是职责错位
- `util/lineinput.zig`：编辑器、live-region 协议（regionBegin/Status/PrintLine/Freeze、modalEnter/Exit）、RegionWriter、斜杠补全弹层、粘贴折叠、历史搜索，同一个文件
- 重复块：「Esc 中断 → 撤回输入」（`regionEnd` + `on_takeback` + `recall_text` + `prefill_*`）在 repl.zig 有 **4 份**（:1885 / :1913 / :1970 / :2107），第 2 份是 P48 照既有写法加的

### 2. 分层的具体断点

- **下层 → `repl.zig`**（6 个文件、13 个符号；2026-12-09 二次更正：首稿写 9 个，是把 import `config.zig` / `system_prompt.zig` 的也数了进来——`agent/oneshot.zig`、`session/model_switcher.zig`、`session/session_store.zig` 并不依赖 repl.zig）：`turn/ask.zig:14`、`turn/history.zig:19`、`commands/config_menu.zig:17`、`commands/dispatch.zig:52`、`session/memory_ops.zig:35` 都写 `const ModelSwitcher = repl_mod.ModelSwitcher`——而这个类型**定义在 `session/model_switcher.zig:14`**，repl.zig:35 只是 re-export（注释自己写着「re-export: memory_ops/config_menu alias via repl_mod」）。另取 `settings_fp_baseline`（ask.zig、dispatch.zig、config_menu.zig）、`reloadRulesBlock`、`reapplySystemPromptIfNeeded`、`findMcpSession`、`connectMcpServer`、`traceStepSummary` / `traceHeaderSummary`、`printHelp`、`printKnowledge`、`pushSkillsToPopup`、`effectiveContextCeiling`（均在 dispatch.zig）。后果：`ModelSwitcher` 所在的 session 层测试离不开最上层的 repl.zig；`settings_fp_baseline` 这个全局被 5 处写（dispatch.zig:815/829、config_menu.zig:28/724、ask.zig:77/276）、repl.zig:1140 读
- **util → 上层**：`util/env_context.zig:21-22` import `tools/bash.zig`、`tools/dir_tree.zig`；`util/attachment.zig:14` import `task/mod.zig`。lineinput.zig 的注释还写着「layering：util 层不 import turn 层」——这条线已经在 env_context 处破了（P47 引入）
- **其他逆向边**：`llm/effort.zig:36` → `tools/registry.zig`（llm ⇄ tools 成环，反向 8 条）；`tools/agent_dispatch.zig:21` 与 `rules/ziv_md.zig:28` → `agent/subagent.zig`
- `commands/dispatch.zig` 是 37 分支的 `else if (std.mem.startsWith…)` 链；命令名与说明另存 `util/slash_commands.zig`，那边的测试只查表自身完整性，**不查两处是否一致**（今天人工比对是一致的，`exit/new/q/reset/h` 是别名）

### 3. 没进二进制的代码（`nm` 零符号，非推断）

- 整文件：`task/thread_pool.zig`（164 行，工具批次已改按批 `std.Thread.spawn`，`tools/orchestration.zig:77` 注释）、`runtime/error_handler.zig`、`runtime/rules.zig`、`util/{shell_quote,path,string_utils,memoize,semver,lockfile,http_client,tempfile,subprocess,platform,binary_check}`、`storage/{vector,sqlite_c}`、`memory/types.zig`、`mcp/probe_real.zig`、`math/constants.zig`
- 局部：`turn/error_recovery.zig` 的 `selectorEligible` / `offerMenu`（:70 的 DEAD CODE NOTICE，自 `238b204` 无调用方）；~~`runtime/monitor.zig` 的 `start` / `stop` / `monitorLoop` / `stats`~~（**2026-12-11 已处理，见 P57 F**：监控线程从未启动，规则由 cron 健康检查驱动；线程那几个函数连同其中编译不过的调用删除；`stats` 仍只有测试在读）
- Windows 专用分支（`util/wincompat.zig`、`util/winproc.zig`）在 mac 构建里零符号属正常

### 4. 今天更正的文档（代码未动）

- `DESIGN.md`：对账表 §二 / §四 / §五 三行改为实际状态；新增 P48 行与「结构体检」行；§四、§五 各加「实现现状」块（§五 原始树标为「原始设计稿」，列出不存在的 16 项与漏掉的 9 个目录）
- `USAGE.md`：§交互式配置、`auto_fix` 行、`ZIV_TTFT_TIMEOUT_MS` 行的「选择器」说法；§6.1「5 层配置源」→ 三层文件 + 环境变量兜底 + 默认值（`config.zig:4` 自述 cli_args / session 层从未实现）；§5.7 ThreadPool 标退役；§7.0 补 `scripts/`、`release.sh`、无 CI 提示；§7.1 多行补全
- `docs/repo-layout.md`：pty 场景 34 → 54、补 `scripts/bench/`、session / turn / commands / knowledge / task 行补全
- `docs/tui-architecture.md`：顶部加状态块（§1 是立项前的现状、modalEnter/Exit 实际在 `util/lineinput.zig:1952/1956`）
- `docs/ziv-roadmap.md`：状态表下加复查块（P1 阈值回涨、P4 选择器已拆）

### 待裁定 / 待做

- **代码侧过时文案**：`commands/config_menu.zig:73` 与 `:93` 仍写「关（直接出选择器）」「关=弹出选择器人工决定」——是代码，本批没动
- 护栏候选（择一即可，都很便宜）：① `zig build test` 里加一条「下层不得 import repl.zig / util 不得 import tools|task」的 import 图测试；② 把 `ModelSwitcher` 等改为直接从 `session/model_switcher.zig` 取，repl.zig:35 的 re-export 删除；③ GitHub Actions：三平台 `zig build` + `zig build test`
- `memory_ops.zig` 拆分候选边界：命令体（`/memory` `/research` `/diagnose`）→ `commands/`；cron 任务体 → 留在 session；提取 / 反思 → `memory/`
- Esc 撤回四份 → 一个 `takebackOnInterrupt()` 助手
- dispatch ↔ slash_commands 一致性测试


### 续：四路深挖报告（2026-12-09 晚到）—— 真·缺陷清单（代码未动，按严重度）

四路子代理（并发/所有权、主循环单体、子系统、文档对账）的报告在首稿发出后才回传。**下列标 ✅ 的 10 条我自己读码复核过，全部属实**；其余为子代理读码结论，未逐条复核（标 ○）。全部是静态读码，没有一条实跑复现过。

**A. 内存与并发**

1. ✅ **`llm_watchdog` 释放后仍被请求线程写** **〔2026-12-13 已修，见 P59〕**（`util/llm_watchdog.zig:211-218`、`:230-243` 对 `:98-100`）：看门狗在 kill 路径 `shutdownFd` 之后立刻 `destroy(s)` 返回；请求线程的读随之失败、栈展开执行 `defer wd.finish()` → 对已释放的 State 写 `done`；`wd.firstByte()` 同理。**每次 Esc 取消、每次空闲超时强杀都走这条路**。文件头「no use-after-free window」只对正常完成路径成立。修法：State 改由请求线程释放（看门狗只置标志），或延迟一个 tick 再 destroy
2. ○ **`subagent.run` 三处无界泄漏** **〔2026-12-13 已修，见 P59〕**（`agent/subagent.zig:231` 每轮响应的 DOM arena 从不释放——`:251-255` 注释说「结束时回收」，run 末尾没有；`:607-611` 工具输出 dupe 后原串不释放；`:298-304` 历史里的 tool_result content 不释放）。粗估 10 个子代理 × 20 轮 × 每轮读一个 50 KiB 文件 ≈ 每次 dispatch 泄 20 MB 量级；全局 `smp_allocator` 无泄漏检测，所以一直是静默的。注意 `:303` 的 `dupe(tu.id) catch tu.id` 兜底指向 DOM——修泄漏时会变成悬垂，要一起改
3. ✅ **SQLite 以 `-DSQLITE_THREADSAFE=0` 编译** **〔2026-12-14 已处理，见 P60〕**（`build.zig:71`、`:114`），而 `knowledge/code_index.zig:37-39` 的单连接被并行 FileRead 在工具线程上写（`tools/file_read.zig:151`）、同时主线程在工具阶段跑 cron 的 SQLite 任务（`repl.zig:2505`）——项目自己写的「DB 写永不出主线程」契约（`memory_ops.zig:3070`）被打破。实际崩溃概率未测
4. ○ `session/memory_ops.zig:3222` 的 `reflect_inflight: bool` 被 detached 反思线程写、主线程读写，非原子（后果：单飞闸多放/少放一次）
5. ○ `util/html_md.zig:168`、`:254` 的静态缓冲被并行的 WebFetch 共用 **〔2026-12-13 已修，见 P59〕**（`registry.zig:542` 标 always-concurrency-safe）——输出会串
6. ○ `llm/provider.zig:218-243` 的错误详情是**进程级单槽**（有锁但无归属）：后台提取/反思线程的报错会覆盖主线程要显示的网关原因

**B. 安全 / 权限语义**

7. ✅ **auto 模式分类器 fail-open** **〔2026-12-14 已处理，见 P60〕**（`tools/classifier.zig:71` `catch .allow`）：LLM 分类不可达或无回复时，灰区写操作**被放行**。`turn/ask.zig:319-321` 写着「Fail CLOSED」的那段挂在不可达分支上（`classify` 永不返回错误）。同一决策还有第二份实现（`auth_mode.zig:169-189`）。修法：`catch` 改 `.ask`、删掉一份实现、加故障注入测试
8. ✅ **钩子也是 fail-open** **〔2026-12-14 已处理，见 P60〕**（`hooks/hooks.zig:90-101`、`:191`）：PreToolUse 超时按非阻断处理，非 0 / 非 2 退出与 spawn 失败都放行，只有 `exit 2` 阻断
9. ○ ○ **`agent` 工具在 auto 模式下 `write:true` 恒等于只读** **〔2026-12-14 已处理，见 P60〕**：`tools/agent_dispatch.zig:243-244` 把 auto 降级成 default，写操作落到 ask，而无头路径 ask 即拒（`subagent.zig:600-602`）；`ziv -p`（`oneshot.zig:86-94`）不降级。同一个模式在三种执行上下文里两种语义，且与工具描述（`repl.zig:992`「writes/Bash allowed」）不符
10. ✅（零引用交叉核实）**子代理 / `-p` 路径没有检查点快照、不进 op_log** **〔2026-12-14 已处理，见 P60〕**（`subagent.zig:568-614`，全文件无 `trackEdit` / `op_log` 引用）：`-p` 在 bypass / accept_edits 下真写文件，但 `/rewind` 回滚不了、ToolRecall 取不回。四条工具执行入口（REPL 回合 / `/run` / 子代理 / `-p`）的权限门、Pre/Post 钩子、快照、op_log 覆盖面各不相同

**C. 数据丢失 / 配置**

11. ✅ **会话转录静默丢失三处** **〔2026-12-13 已修，见 P59〕**（`session/session_store.zig`）：`:185-187` 先推进 `persisted = seq` 再 `COMMIT catch {}`，提交失败的消息不再重试；○ `:136` `BEGIN catch return` 无日志，上次事务没关掉时本会话后续 flush 全部静默失效；○ `:252` `/clear` 时 `insertSession` 失败直接 return，新对话走「历史变短」分支删掉旧会话消息后覆盖
12. ○ **配置损坏静默清空安全设置** **〔2026-12-14 已处理，见 P60〕**：`config.zig:132-134`、`:200-210` settings.json 损坏 / 超 1 MiB 时整文件静默丢弃——deny_rules、ask_rules、hooks 全部失效且无日志；`:569-646` 保存是全程 `catch {}` 的手写拼接（仅 OOM 会出坏文件）
13. ○ **权限模式「(已保存)」可能没保存**：`dispatch.zig:814/828`、`ask.zig:75` 的 `saveSettings catch {}` 之后照常打印已保存——用户收紧到 plan / default 但未落盘，下次启动回到更宽松的模式
14. ✅ **`api_keys.ollama_host` 只写不读** **〔2026-12-13 已修，见 P59〕**：`config.zig:634` 写出，`:300-306` 的解析没有这一项——在 settings.json 里改它永远不生效（/config 菜单那条路径另算）。首稿里我写「Settings 解析/保存对称」是错的，只核对了顶层字段
15. ○ `saveSettings` 整文件从 struct 重建，用户手写的未知键在下一次任何保存时被清掉；而 `appendAllowRuleAtPath`（`:685` 起）对同一文件却是「其他键原样回写」
16. ✅（代码事实）**`/style` 与 Ctrl+T 落盘后不刷新热重载基线** **〔2026-12-13 已修，见 P59〕**（`dispatch.zig:143-157` `applyOutputStyle`）：7 个 `saveSettings` 调用点里 6 个跟了基线刷新，它没有。○ 推演后果（未实跑）：`/model X`（不落盘）后 `/style concise` → 下个提示符指纹不等 → `repl.zig:1140-1144` 把模型回卷到默认模型并打印「settings reloaded」

**D. 持久化与路径**

17. ✅ **`.ziv/tasks/` 绕过项目根锚定** **〔2026-12-13 已修，见 P59〕**（`tools/bg_tasks.zig:81`、`:215` 用 cwd 相对字面量）：子目录会话会在子目录造出新的 `.ziv`，此后就近锚定、与根目录的记忆/会话/索引静默分家；○ 日志文件名只含进程内从 1 起的 id（`:46`）、覆盖写、不删除——重启后跨会话覆盖
18. ○ **没有 schema 版本化**：4 个库、4 个建表点（`storage/database.zig:108-216`、`session_store.zig:62-86`、`code_index.zig:62-80`、`vec_dedup.zig:23`），无 `PRAGMA user_version`、无 ALTER——「迁移」= `CREATE TABLE IF NOT EXISTS`，已有库无法演进列（DESIGN 里反复出现的「schema 未动」「复用 scope 列」是它的后果）；`database.zig:190-215` 的去重块每次启动都跑并取写锁；`:84` 出错走 `std.debug.print`，TUI 下看不见

**E. 扩展点与后端**

19. ✅ **PreCompact 钩子只覆盖 2/4 条压缩路径** **〔2026-12-13 已修，见 P59〕**（仅 `turn/history.zig:339` 的 `compactHistoryKeep`；自动 φ 截断与 `/compact phi` 不触发），而 `:337-338` 与 `hooks.zig:415-416` 的注释都说「挂在本函数单点即全覆盖」
20. ○ `ToolSearch` 只查内置表（`tools/tool_search.zig:8`），搜不到 MCP 工具、ToolRecall、ScheduleWakeup；`registerDynamic` 无法声明交互性，需要 TTY 的 MCP 工具会进 worker 线程；MCP 只读工具默认 `read_only=false`，plan 模式会拒掉它并显示「write operations are blocked」；带 pattern 的权限规则只认 `command` / `path` 两个参数名
21. ○ 三个 LLM 后端约半数代码是复制（claude 303 行非测试代码里 193 行与 openai 相同）且已漂移：Ollama 没有 cancel_fd、TTFT 映射、keep-alive 重试、「200 但零数据」检测；`reasoning_effort` 只有 openai 发；思考护栏在 claude / ollama 恒不触发；`countTokens` 三套口径。新增一个后端要改 ≥9 个文件、5 处独立的 provider 构造
22. ○ `openai.zig:24` 的 `effort_rejected` 是进程级且换模型不复位：网关拒过一次后整进程停发该参数
23. ○ 重试策略靠在错误文案里找子串 `"1302"` / `"并发"`（`error_recovery.zig:52-54`）决定等 110 秒；日志、trace、工具调用之间没有公共关联键，trace 粒度到批不到调用

### 续：结构层面的补充（子代理报告）

- `repl.run()` 实测 **2531 行**（`repl.zig:368-2898`，占全文件 76%），322 个局部声明、59 个 `defer`（其中 39 个在函数作用域，LIFO 顺序承重且相隔数百行）、最深嵌套 10 层、约 40 项职责。压缩梯子策略、错误恢复接线、工具两阶段门控都留在 run() 里，尽管 `turn/history.zig`、`turn/error_recovery.zig`、`tools/orchestration.zig` 已有对应模块——**模块抽走了，编排没抽**
- 重复块比首稿统计的更多：Esc 撤回 ×4、单块 user 消息入史 ×6、深压调用序列 ×3、退出序列 ×3（**已漂移**：`/quit` 有「N 条排队消息未发送」提示 `dispatch.zig:285-287`，Ctrl-D 没有 `repl.zig:1251-1265`）、模式切换链 ×3
- system 消息是**无类型的文本块包**，块的身份是 `(ptr, len)`（`history.zig:1282-1381`），repl.run 里有 10 个独立槽位变量（`:742-842`）；/clear、/resume、热重建 system prompt 各有一份手写清单（`repl.zig:819-836`、`dispatch.zig:957-992`、`repl.zig:3244-3250`），注释里记录了至少 4 起「丢块」回归
- `ReplCtx` 59 个字段（54 个指针）指向 run() 的局部变量；`lineinput.zig` 有 58 个模块级可变全局
- dispatch 与命令目录已漂移的点：目录大小写不敏感而 dispatch 只有 quit 不敏感（`/HELP` 高亮为已知命令却回 Unknown）；`/mode` 目录无参数形状而 dispatch 接受 `/mode <name>`；`/mcp` `/agents` `/style` `/diagnose` 四个前缀臂会吞掉未知命令
- repl.zig 的 80 个 import 里 18 个无代码引用（历次 carve-out 的残渣）
- 模块级 `var` 共 151 个（普通 122、有 atomic / mutex 保护的 26、回调槽 3）

### 续：第二轮已更正的文档

USAGE.md（/config 截图补成 16 项并按真实顺序、MODAL 退出不再「重 arm region」、粘贴折叠 3 行 / 512 B、子代理禁入工具 11 个 + 无检查点提示、§1 去掉不存在的 OpenSSL 依赖、hooks 行补生命周期钩子 + PreCompact 覆盖面 + fail-open、**权限模式表 Auto 行改为「分类器失败 → 放行」**、源码级配置里的 `data/ziv.db`）；docs/windows-port-analysis.md（顶部加「已于 2026-11-12 落地」）；docs/ziv-project-root.md（`tasks/` 例外）；docs/harness-efficiency-plan.md（工具数 13 → 18）；docs/long-read-plan.md（读上限三格）；docs/config-ux-design.md（§4 补三个字段）；DESIGN.md（对账表 harness / tree-sitter 两行）。

### 续：文档里仍未更正的过时条目（已核实存在，留待下次动对应章节时一并改）

- USAGE §5.1 / §5.9 的数学口径：`USAGE.md:515`、`:521`（π 环形索引、Fibonacci 哈希——`getByPiIndex` / `goldenSectionSearch` / `fibonacciHash` 零生产消费者）、`:517`（「e 驱动并发上限与重试退避」——并发是双曲衰减 `math/e_growth.zig:48-63`，LLM 重试固定 1 s / 2 s）、`:662`（「7 条规则」与 `runtime/builtin_rules.zig` 的清单不符）
- DESIGN.md 的 §一 / §九 / §十 / 十四 里已消失的符号与参数：`:192`（64 维 → 256 维、候选池 200 → 1000）、`:194`（反思窗口 20 → 256）、`:2110`、`:2155`（Zig 0.16 → 0.17）、`:2174`（800 → 1200）、`:2175`（cron 清单）、`:920-983`（`repl/error_handler.zig` 的四个函数不存在）、`:1255-1278`（/config 两级菜单 + Save & Exit）、`:1556-1641`、`:1782-1908`（SelfDiagnostic / OptimizationResearcher 的 LLM 深析与呈现步骤未实现，`:14.2` 自己承认）、`:2053-2066`（`diagnose_tool.zig` / `research_tool.zig` 不存在）
- docs/tui-event-loop-plan.md:13、:19、:34、:144（进度快照里的旧数字）；docs/bug-patterns.md:118-121、:379-380（四目标 → 五目标）；docs/workflow-spike.md:12（并发 1-3 → 默认 4）；docs/tui-architecture.md:15、:63-64（「10 处调用」→ 17 处，结论不变）
- USAGE.md:483 架构图标题版本号、`:314-319` 提示符示例（实际是 `ziv (模型) [N%] > `）、`:877` 架构图 hooks 行（已改树图一行，另一处待核）

### 代码侧仍需改的过时文案（非文档）

- `commands/config_menu.zig:73`、`:93`：「关（直接出选择器）」
- `turn/history.zig:337-338`、`hooks/hooks.zig:415-416`：PreCompact「全覆盖」注释
- `tools/classifier.zig:17`：注释称 TaskGet 不在注册表（实际在，`registry.zig:586-597`）；`tools/runtime_registry.zig:105-107`：注释说 destructive unknown，代码写 `false`
- `util/html_md.zig:236`：「单线程工具路径」
- `util/llm_watchdog.zig:55-57`：「no use-after-free window」
- ~~`runtime/monitor.zig:132-133`：`bus.emit` 实参与签名不符~~（2026-12-11 随监控线程的死代码一并删除，见 P57 F）

### 报告标为「未实跑验证」的（不要当结论）

`/style` 漏同步基线的运行时后果；Claude 后端回传 thinking 块不带 signature 对真实 Anthropic API 是否被拒；`classifier.zig:171` 裁决缓存在并发下是否被触发（当前 dispatch 传 provider=null、oneshot 单线程）；`/resume` 后 system 块是否重复；日志 `tryLock` 失败丢行的实际发生率；`.ziv/tasks` 相对路径在真实子目录场景的落点；`SQLITE_THREADSAFE=0` 下跨线程共用的实际崩溃概率。

## P48 续（2026-12-09）轮间命令一期 + Ctrl+O 回溯展开

**背景**：用户实测两个问题——① 回合中敲 `/config` 被告知「回合结束后执行」，一个 20 轮的回合要等 20 轮（唯一的提前出口是 Esc，而 Esc 会取消整个回合并撤回输入）；② 「现在就想看刚才被藏的输出」，Ctrl+O 只影响后续输出，唯一出路 `/last` 又是命令、同样排队。用户的判断：配置类命令不该等整个回合，最多换模型要等一个合适的中间过程——与代码现状一致：`lineinput.zig` 的排队逻辑写死「commands wait for the turn to end」，而每次工具批次之后本来就有消费点（P4 注入），只是把命令原地跳过了。

### A. 轮间命令（一期）

- **分级**：`util/slash_commands.zig` 的 `CommandSpec` 加 `midturn: Midturn`（`display` / `settings` / `wait`，默认 wait——新命令不声明就不冒险）+ `midturnClass(input)`。打标 18 条：只读类 13（help / version / stats / tools / terminal-setup / context / trace / history / tasks / bg / last / knowledge / skills），设置类 5（model / mode / config / style / effort）。其余（clear / resume / undo / rewind / compact / plan / run / quit / memory / research / diagnose / mcp / skill / agents）、未知命令、技能名、带换行的粘贴 = wait
- **排队**（`lineinput.zig`）：每槽多一个 `queued_wait`；回显按类写「下一轮间隙执行 / 下一轮间隙生效 / 回合结束后执行」。新接口 `queuedTakeRunnable()`：交出最靠前的可轮间执行命令，普通消息不挡路，更靠前的 wait 类命令挡路（保持先后顺序）。`queuedTake()`（消息注入）与 `queuedTakeAny()`（回合尾）不变
- **执行**（`repl.zig` 的 `runMidturnCommands`）：调用点 = 工具批次收尾后、`batch_aborted` 判断之后、P4 消息注入之前——排在消息注入前面，`/mode plan`、`/model X` 对下一轮请求就生效。每条命令照 `turn/ask.zig` 的 y/N 门：`regionEnd` → 执行（输出与菜单按提示符态打印）→ 没挂回去就 `regionBegin`——不重挂的话之后整轮 `regionStatus` 空操作（`error_recovery.zig:70` 的死代码注释记着这个坑）。目录里的命令除 `/quit` 都返回 `.handled`，`/quit` 是 wait 类到不了这里。命令出错只打印不中断回合
- **没回显过的命令补回显**：`turn/stream.zig:583` 在每次生成开始前用 **null writer** 预排空上一窗口积压的按键，这条路径入队的命令没有排队回显（`queued_echoed=false`，设计上靠消费点补）——轮间执行点现在也是它的消费点，执行前先 `echoCommittedDirect`。写 pty 场景时每次都撞上这个窗口（脚本一看到上一轮输出就敲键，正落在「工具批次刚结束、下一轮生成还没开始」的几毫秒里）；真人敲键多在工具运行期间，走带回显的正常路径
- **边界**：模型在一次长生成里时没有轮间点，只读/设置类同样要等这次生成结束（符合预期）；Esc 取消走 `batch_aborted` 的 break，在排空点之前——取消后命令留到回合尾执行（S55 首次调试时实证）

### B. Ctrl+O 回溯展开

- `turn/tools.zig` 的 `LastTools` 环每槽加 `hidden` 标记：`printToolBody` 在 key 档把输出藏成「N 行已隐藏」时 `markHidden()`；`hiddenRefs()` 新→旧列出尚未展开的；`clearHidden()`。新输出覆盖槽位时清零
- `lineinput.zig` 加 `on_verbose_expand` 钩子（切档反馈行之后调，提示符与回合中两个按键点都接）；`repl.zig` 的 `expandHiddenOutputs` 把最近 `EXPAND_HIDDEN_MAX = 3` 条按**当前档位**补打（旧→新，每条一行「↳ 展开 /last N：工具名」+ 完整体），然后清标记。没有待展开的就是 no-op。经 `ow` 打印——回合中落在 live region 上方。补打只进转写，不动历史（模型侧一直拿完整结果）
- 上限 3 的取舍：一批工具通常 1–5 个，3 条够看清「刚才那步做了什么」，又不至于把刚静下来的屏幕再刷一遍；全文仍走 `/last`

### 验证

- 单测 601 pass / 5 skip（606，新增 3：`midturnClass` 分级、`queuedTakeRunnable` 的挡路语义、`LastTools` 的 hidden 记账含绕环覆盖）
- pty：S35 改为新契约（`/stats` 在轮间执行、输出位于工具轮与冻结行之间、region 重挂）；新增 S55（mock 四轮：第 2 轮 sleep 6 期间敲 `/mode plan` `/version` `/run x` 与 Ctrl+O——`/mode` 轮间执行且**第 3 轮的 Bash 被 plan 模式拒**、`/version` 轮间执行、`/run x` 回合结束后才出 Usage 行、Ctrl+O 当场补打 20 行、三条命令都没上 wire）与 S56（提示符下 Ctrl+O 展开上一回合被藏的输出且只展开一次；`/run` 被抬到 brief 不产生展开）。三条连跑 3 次全绿
- 测试脚手架的两处教训：ZivSession 的 `read_until` 只在**新字节到达**时才检查模式——与上一行同批到达、之后终端不再输出的行（回合尾自动执行的命令输出）要用 `read_until_seen` + 断言顺序；队列上限 `QUEUED_MAX = 4`，测试塞 5 条直接越界 abort
- 全量 pty 套件 56/56 全绿（连跑结果见下方「补记」）

### 二期（2026-12-10）

- **即时类**：`Midturn` 加 `instant`（help / version / stats / tools / terminal-setup / context / trace / history / tasks / last / skills——只读且只碰内存与文件）。`repl.zig` 工具阶段的按键循环**每圈**调 `runMidturnCommands(&ctx, w, false)`：只取即时类；每圈都查是因为命令多半是在上一段生成期间排进来的（流式阶段不执行任何命令），不必等新按键。取消中的批次不再接命令。读数据库的 `/knowledge`（SQLite 以 `THREADSAFE=0` 编译，而 FileRead 会在工作线程上写 code_index）与开菜单的 `/bg`（阻塞读键会让 Esc 取消失效）留在 `display`，只到轮间
- **子命令细分**：`CommandSpec.midturn_subs`（`?[]const []const u8`，`""` 表示不带参数，大小写不敏感）。`/memory`（无参 / list / search / show）、`/mcp`（无参 / list）、`/agents`（无参）归 display；白名单外一律 wait
- 排队回显四种：立即执行 / 下一轮间隙执行 / 下一轮间隙生效 / 回合结束后执行；执行标记「↳ 立即执行 /xxx」或「↳ 轮间执行 /xxx」，重挂后的状态行统一为「⏳ 命令已执行 · 继续回合 · …」
- **验证**：单测 601 pass / 5 skip（`queuedTakeRunnable` 测试改为同时覆盖两种模式）；pty S35 / S55 断言随「即时」更新，新增 **S57**（第 1 轮 `sleep 6` 期间敲 `/version` → 输出排在 STEP-1 之前；`/knowledge` 排在 STEP-1 之后、收尾之前；`/memory forget 1` 回合结束后；`/mcp` 排在它后面不插队；工具没被打断、冻结行正常出现；四条都没上 wire）。四条连跑 3 次全绿；全量 57 个场景的结果见下
- 全量 pty 套件（58 个场景，审查修复后的二进制）连跑两遍 58/58；单测 601 pass / 5 skip

### 逻辑闭环审查（/code-review-skill，2026-12-10）

范围 = 一期提交 `3a45761` + 二期工作区。沿「排队 → 分类 → 取件 → 执行 → 重挂 region → 回合尾排空」逐站走，每站对过全部读写点。

**坐实并已修的四处**

| # | 问题 | 修法 |
|---|---|---|
| F1 | 离开 key 档一次最多补打 3 条，但 `clearHidden()` 把**全部**标记清掉——一批藏了 5 条时最老的 2 条再也轮不到展开 | `clearHiddenRefs(refs)` 只清交出去展开过的；单测加「藏 4 条、展开 3 条、剩 1 条下次还能展开」 |
| F2 | `runMidturnCommands` 里 dupe 失败（内存不足）直接 `return`：槽位在 take 时已标消费，命令**被取走却不执行且无人知道** | 打一行「未能执行（内存不足），请重新输入」后继续 |
| F3 | 命令返回非 `.handled` 时提示「回合结束后再试」——它已经出队，回合结束后不会重跑 | 文案改为如实说明（当前不可达：目录里的命令除 wait 类的 `/quit` 都返回 `.handled`） |
| F8 | 生成前的 null-writer 预排空路径也会走 Ctrl+O：档位悄悄变了、反馈行不打，但回溯展开照打 | 没有 writer 时反馈行与展开都不做，标记留给下一次按键 |

**核对后确认闭合的**

- 取走必执行或必报告：take 即标消费；执行、出错打印、内存不足打印三条出口都覆盖；没有别的模块读写队列状态（`/clear` 不会丢掉排在后面的命令）
- 不会执行两次：标记消费后三条取件路径（消息注入 `queuedTake`、回合尾 `queuedTakeAny`、轮间/即时 `queuedTakeRunnable`）都跳过已消费槽
- 不插队：轮间模式在 wait 类前停、即时模式在非即时类前停；普通消息不挡命令
- region：取下 → 执行 → 没挂回去就重挂，函数出口必为挂回；Esc 取消走 `batch_aborted` 的 break，在轮间排空之前，取消中的批次不再接即时命令；无工作线程的同步批次（含交互工具）没有按键循环，命令自然等到轮间
- 目录分类 ↔ dispatch 实际行为逐条对过：即时类 11 条全部只打印（`/context` 的检测规则明确「只给建议、不自动改配置」）；会开菜单的 `/bg`、`/resume`、`/skill remove` 与全部设置类菜单都不在即时类
- 回溯展开记账：`markHidden` 紧随 `push`（仅 `finishToolCall` 与 `/run` 两处调用 `printToolBody`，`/run` 在 key 档被抬到 brief 不产生标记）；错误结果抬到 brief 不标记；绕环覆盖清零；只清已展开的

**审查带出的测试缺口与脚手架教训**

- 最初的用法（模型**生成中**按 Ctrl+O）没有任何场景覆盖——补 S58
- S58 第一版按「看到 chunk-2 再按键」定时：流式文本不带换行时不逐块上屏（半行挂在待显区，流结束才整行落转写），按键实际落在回合结束之后。改为按 mock 收到的请求数定时
- S58 第一版 mock 没带 `usage`：零用量回合收尾打的是「⏱ 中断」而不是「✓ 完成」，差点被当成产品缺陷。对照实验（不按键同样「中断」）排除了改动本身

**顺带发现（既有，未改）**

- 🟢 完成但网关没报 `usage` 的回合，收尾行是「⏱ 中断」而不是「✓ 完成」（实测：同一个 mock，去掉 `usage` 即复现）。`repl.zig:2786` 以「region 是否还在」判定正常完成，说明这种回合在更早的位置被撤了 region——**具体在哪一行撤的没有追到**。真实网关通常报 usage；如果某个兼容网关不报（或不带 `stream_options.include_usage`），每个回合都会显示成「中断」
- 🟢 精确匹配的即时类命令带多余参数（`/stats x`）仍被归为即时类，dispatch 那边回 Unknown command——无害，只是分类偏宽
- 🟢 行首带空格的 ` /stats` 被当成消息送给模型（`queued_cmd` 按首字符判定，既有行为）

### 仍没做

- 流式阶段（模型生成中）不执行任何命令：即时类要等工具阶段、其余等轮间——生成中取下再重挂 region 要处理 StreamAgg 的半行缓冲，这期没碰
- 排队回显只在 Enter 时出现一次；命令多了看不到「还剩几条没执行」（状态行只有总条数）
- 排队回显只在 Enter 时出现一次；命令多了看不到「还剩几条没执行」（状态行只有总条数）
- 首次调试时注意到的既有行为（未改）：`stream.zig:583` 的 null-writer 预排空会把那个窗口里敲的普通消息也无回显入队（消息的回显由注入点补，设计内）

### 补记：P48 欠下的 pty 债，这次一并还清

P48（三态显示档）提交时**没有跑 pty 套件**（当时写明「套件被 P47 改到一半」）。这次全量首跑 56 个里红了 6 个，全部是 P48 的契约变化、与一期无关：

| 场景 | 红的原因 | 处理 |
|---|---|---|
| S12 | 一次 Ctrl+O 期望「简要」（旧两态：详细 → 简要）；三态下 key → 全量 → 简要 → 关键链路 | 文案断言随三态更新 |
| S43 | 等 `⏳ 第1轮`；P48 把状态行首字符换成了 spinner 帧 | 去掉 `⏳` 前缀 |
| S20 / S21 / S28 | 断言工具输出正文（TaskGet 全文 / 子代理报告 / ToolRecall 尾部）；默认 key 档把正文藏了，`/run` 只抬到 brief | 套件基线固定在 **full 档**（`ZivSession` 往重定向后的 HOME 写一份用户级 settings，不碰真实配置；项目层按字段覆盖用户层，S55/S56 显式写 key） |
| S35 | 回合尾命令输出的等待方式 + trace 落盘晚于冻结行的既有竞态 | 改契约（轮间执行）+ 缓冲匹配 + 轮询等 trace |

- 套件基线带来的连锁：S50 断言 git 状态 clean，而基线文件 `~/.config/ziv/settings.json` 落在它那个仓库里（HOME 就是项目目录）→ `.gitignore` 补 `.config/`（同 `.local/` 的既有做法）
- `ZivSession.read_until` 只在**新字节到达**时才检查模式：与上一行同批到达、之后终端不再输出的行（回合尾自动执行的命令输出、冻结行、Ctrl+O 展开的正文）会干等到超时——单跑时常过、全量跑时抖。S35 / S55 / S56 里这类等待一律改 `read_until_seen` + 断言顺序，或 `drain` 后判包含
- 稳定性：全量连跑两遍 56/56；S50 / S56 单独各 3 次

## P50（2026-12-10）退出后 shell 里出现 `9;5u7;5u` 乱码——归还终端的四个缺口

**现象**：用户本地跑完 ziv 退出，zsh 提示符上出现 `9;5u7;5u` 之类的乱码。

**解码**：这是 kitty 键盘协议的按键编码被 zsh 当成字面文本。`CSI 119;5u` = Ctrl+W、`CSI 117;5u` = Ctrl+U；zsh 把开头的 `␛[11` 吃掉一部分，剩下 `9;5u7;5u`。拿 `/bin/zsh -i` 实测：喂两条原始 CSI-u 序列，回显正是 `9;5u7;5u`。所以事实是：**ziv 退出后，tty 输入队列里留着 kitty 编码的按键，或者终端还留在 kitty 协议里**。

**排查过程（如实记）**

- 11-13 出过同一现象（`~/temp/chat % 9;5u9;5u`），当时的修法是退出链上加 TCSAFLUSH 排空输入（`termio.discardPendingInput`）。这次先怀疑它失效：用 pty 模拟 kitty 终端，在 `/quit`、双击 Ctrl-C、Ctrl-D 前后各时刻塞 CSI-u 按键——当前二进制与装机的旧二进制都**不漏**。那条链本身是有效的。
- 排除了「崩溃」：`~/Library/Logs/DiagnosticReports` 有两份 ziv 的崩溃报告，但都是 12-08 13:08/13:09 的（`repl.run` 里一次非法 `free` → SIGSEGV → abort），不是这次。SIGTERM 杀掉的进程不留崩溃报告。
- 现场日志 `~/temp/chat/.ziv/logs/ziv.log`：那次会话跑了 12 小时，00:46:48 的退出走的是正常收尾（存档 5ms + 反思），日志无异常。
- 转而审「归还终端」这条链的结构，坐实四个缺口（下表）。其中 G4 用「带延迟的假 kitty 终端」在**修复前的二进制上复现了泄漏**（S59：`ESC[117;5u ESC[119;5u` 原样漏给下一个程序）。

| # | 缺口 | 后果 | 修法 |
|---|---|---|---|
| G4 | 弹协议的序列发出去，到终端真正切换按键编码之间有延迟（仿真器忙、tmux / ssh 转发都会放大）；这期间按的键仍是 CSI-u，落在一次性的 TCSAFLUSH 之后 | 漏给 shell——**复现的就是这个** | `termio.settleInput`：弹完协议再等 80ms，期间持续丢弃到达的输入（终端保持 raw，到达的只是被丢弃的字节，不产生信号） |
| G3 | 正常退出时终端归还挂在 `run()` 最后才执行的 defer 上：`Goodbye!` 之后先跑约 30 个资源回收的 defer，最后才弹协议 + 恢复模式 | 回收期间按键只累积不排空；回收变慢 / 卡住 / 被杀就漏，被杀时协议永远留在终端里 | `repl.zig` `releaseSessionTty`：循环一结束（所有正常退出的汇合点）就「输出发完 → 弹协议 → 沉降 → 恢复模式」，之后才回收；原两个 defer 只剩出错返回时兜底（`tty_released` 防重复 pop——重复弹会连带弹掉终端里更早的协议栈条目） |
| G1 | Ctrl-Z 挂起只恢复终端模式，不弹协议 | 挂起期间 shell 里每个 Ctrl 键都是 CSI-u | 挂起前弹协议 + 沉降 60ms，resume 后重新推回并排空 |
| G2 | SIGINT/SIGTERM 兜底处理器只恢复模式（刻意不写序列：怕 pty 缓冲满卡死在处理器里——2026-11-07 套件卡死的根因） | 被杀后协议永远留在终端里，之后 shell 里 Ctrl 键全是乱码；队列里的 CSI-u 也漏 | `termio.popProtocolsNonBlocking`：临时给 fd 1 加 O_NONBLOCK 写、写完恢复标志（缓冲满即放弃，不会卡死）；`tcsetattr` 改用 FLUSH 顺带丢掉残留按键 |

另加 `menu.ignoreInterrupt()`：终端归还之后对 SIGINT 置之不理——此时反手再敲的 Ctrl-C 在 cooked 模式下是信号，会打断正在跑的资源回收；SIGTERM 不在此列（收尾真卡住时还得能 kill）。

**没覆盖的**

- **崩溃路径**（SIGSEGV 等 → Zig 自带的处理器 → abort）：终端留在 raw + kitty 模式。没动——换掉 Zig 的处理器会丢掉 stderr 上的符号化栈。~~12-08 那两份崩溃报告说明 `repl.run` 里确有一个非法 `free`，是独立的真缺陷，待单独排查~~ → **更正（2026-12-10 分诊）**：那两份报告就是本文件 P47 节（上方「S50 抓出两处实现错误并修掉」）记的那次崩溃，**当天已修**，不是待办——见下方「分诊补记」
- 用户那一次具体命中哪个缺口**无法确定**（无崩溃报告；最可能是 G4，其次 G3 + 被杀）。四个一起修掉才闭合；装新版后如仍出现，先确认终端类型（是否 tmux / ssh / VS Code 内嵌）

**验证**

- 单测 601 pass / 5 skip
- pty 新增三个场景，夹具是 `_KittyTerminal`——一个带延迟（默认 40ms）的假 kitty 终端：读 ziv 的输出认协议栈（`CSI >1u` push / `CSI <u` pop），延迟到达才切换按键编码
  - **S59**：弹协议之后 0/10/20/30ms 各按一次 Ctrl-U、Ctrl-W，接手的程序不得收到 ESC 序列；协议栈平衡。**修复前的二进制上失败**（`delay 0ms` 即漏 `ESC[117;5u ESC[119;5u`）
  - **S60**：`zsh -f -i` 里 Ctrl-Z → 弹协议、shell 里按 Ctrl 键不出现 `;5u` → `fg` 推回 → `/quit`；push / pop 各 2 次。修复前失败
  - **S61**：SIGTERM / SIGINT 杀掉 → 弹协议、退出状态保留信号编号。修复前失败
- 全量 pty 套件（61 个场景）：四遍里三遍 61/61；另一遍 S31 偶发超时（提示符与上一行同批到达后 `read_until` 只认新字节——既有的等待方式问题，与本次改动无关），把 S31 的两处提示符等待改成 `read_until_seen` + 断言顺序后连跑两遍 61/61

**夹具上踩的三个坑（下次写同类场景直接避开）**

- macOS 规范模式下 `cat -v` 读不到「半行 + EOF」——不能拿它当「接手的 shell」。改用 raw 模式读取，且 `tcsetattr` 必须用 `TCSANOW`（`TCSANOW` 不清队列；`tty.setraw` 用的是 TCSAFLUSH，会把要检的泄漏一起清掉）
- 信号要发给 ziv 自己：ziv 套在 `sh -c '…; cat'` 里时 pty 子进程是 sh
- 不能用 Ctrl-C 当探针按键：编码一旦切回传统它就是裸 `0x03`，会把接盘程序连同外层 shell 杀掉

**代价**：每次退出多 80ms、每次挂起多 60ms（一次性，无感）。

### 分诊补记（2026-12-10）：12-08 的两份崩溃报告

**结论：不是待办，是已修问题的残留报告。** 写 P50 时只看了崩溃报告、没查本文件的记录，把它错记成「独立的真缺陷，待查」。

- **证据**：两份报告一致——启动约 0.54 s 后 `repl.run`（`repl.zig:1523`）直接调 `Allocator.free`，崩在 `Allocator.zig:475` 的 `@memset(bytes, undefined)`，出错地址在代码段。即：**把字符串字面量交给了 `allocator.free`**（释放时往只读段写 0xAA）
- **定位**：把 12-06 的提交、P47 提交、崩溃时工作区三者的同一块代码按行号叠算，1523 落在 P47 新增的「逐回合 git 状态尾注」那 20 行里
- **对账**：本文件 P47 节原话——「S50 抓出两处实现错误并修掉：……**干净工作树时逐回合 git 段把字面量当堆内存释放（崩溃）**」。即中间版本是 `defer free(status_text)`，而仓库干净时 `status_text` 是字面量 `"Git status: clean (no changes vs HEAD)"`；两份报告相隔 18 秒、都在 0.5 秒内崩，正是 S50 在干净仓库里起 ziv 的两次运行
- **现状核实**：`repl.zig` 该段已是 `status_owned`（只有 `print` 出来的才释放），三处 `free` 的归属逐一对过；干净仓库 / 脏仓库各连跑 3 个提示符不崩；S50 每轮全量都在跑
- **同类排查**：全仓扫「以 `[]const u8` / `?[]const u8` 声明、又被 `free` 的变量」，757 处 `free` 里命中 8 个候选，逐个核实——4 处有守卫（空串字面量 + 长度或标志位，只释放堆内存：`tool_recall.zig:70`、`dispatch.zig:1505`、`memory_ops.zig:4455`、`memory_ops.zig:4363`），4 处是脚本按名字误配（`lineinput.zig` 里同名的局部 `line` 实为 `takeLine` / `print` 的堆内存）。**没有第二处**

教训：崩溃报告只说明「当时那个二进制崩了」，先查记录再定性——那次崩溃本身就是被测试套件抓到并修掉的。

## P51（2026-12-10）非流式 LLM 调用读到 gzip 压缩正文——记忆提取静默失效 27 天（版本 0.9.7）

**现象**：用户看到 `[上次会话的记忆提取网关 / 传输连续 8 次失败或中途被打断（已按 1 分钟到 8 小时退避重试）——关键词兜底没有找到可入库的事实]`，问是不是问题。

**结论**：是，而且比提示说的大——**所有非流式 LLM 调用**（`Provider.complete()`）对这个网关全部失败，只是各自静默降级，聊天主链路（流式）正常所以没人发现。

**根因（三层，逐层实测）**

| # | 层 | 证据 | 修法 |
|---|---|---|---|
| R1 | Zig 的 HTTP 客户端默认声明 `accept-encoding: gzip, deflate`（`std/http/Client.zig:827`），网关照办回 gzip；ziv 用 `Response.reader()` 读非流式正文，而这个接口按文档交出**压缩字节**（`Client.zig:731`「If compressed body has been negotiated this will return compressed bytes」）→ JSON 解析失败 → `InvalidRequest`，**不写详情、不记 ERR 行**。同一根因的另外两个调用点（闭环复查时补）：`/config` 配好端点后拉模型列表（`config_menu.zig` `fetchGatewayModels`——实测网关对 `/models` 同样回 gzip，一个模型都列不出来）、远程 MCP 的 HTTP 响应（`mcp/http.zig`） | 独立 Zig 探针按 ziv 同样的调法打网关：`content_encoding=gzip`、正文开头 `1f 8b 08 00`、解析 `SyntaxError`；换 `readerDecompressing` 即正常。curl 默认不声明 gzip 所以复现不出来；`curl -H 'accept-encoding: gzip, deflate' …/models` → `content-encoding: gzip` | 解压器抽到 `util/http_body.zig`（`readPlain` 整份读、`Decoder.reader` 增量读；`std.http.Client.fetch` 同一套写法）；`llm/provider.zig` `readBodyPlain` 包一层并给读不出 / 解不开补错误详情；`openai.zig` / `claude.zig` 的非流式读体、`readErrorBody`、模型列表、MCP HTTP 都走它。`noteUnparseableBody`：200 但正文不是补全时，把长度 / 开头 4 字节 / 可打印摘要写进错误详情与 `[ERR]` 行（gzip 魔数时点明） |
| R2 | 解压之后还有一层：提取调用的输出上限 2048（`memory_ops.zig` `llmExtractReplyText`），思考型模型默认把额度全烧在推理上——glm-5.3 同一份存档：`finish_reason=length`、思考 2045 token、正文只有 `{"`、22.7 秒 | 探针加 `reasoning_effort: "low"` 重放：0 思考、603 token、7 秒出全量 JSON | `BackgroundLlmConfig.effort`（`effort.auxEffort`：固定档照用、auto → low，与压缩摘要同一口径），提取（同步档 / 延迟档）、反思、洞察质量门、权限分类器都带上；网关不认时走已有的 400 去参重试 |
| R3 | 分类与提示：`InvalidRequest` 被归为传输类失败（`pendingWorker`：只有空回复算确定性失败），按 1 分钟到 8 小时退避走满 8 轮才放弃，提示说「网关 / 传输失败」——一个确定性错误查不到任何原因 | `~/temp/chat/.ziv/logs/ziv.log(.prev)` 里 20 多条 `err=InvalidRequest` 全部不带 detail | 诊断信息补齐（R1 的后半）。**分类没改**，理由见下「没做」第 2 条 |

**影响面（已证实的）**

- `~/temp/chat/.ziv/memory.db` 最后一条新记忆停在 **2026-11-13 17:02:37**；`pending_extract/` 最老的卡住存档落盘于 2026-11-13 22:10（stem `1794579045139`）——到 2026-12-10 共 27 天零写入，积压 6 份（2026-11-13 / 11-26 / 12-04 / 12-08 / 12-09 / 12-10）
- 2026-12-10 08:37:17 与 08:38:08，用户当前这个会话（旧二进制）各放弃了一份存档，关键词兜底一无所获——这两份会话的 LLM 记忆已不可恢复

**影响面（同一代码路径，按代码推断、未逐个实跑）**：提炼压缩（`turn/history.zig` `callSummary`——日志里压缩策略已是 `phi+slim` 有损截断）、子代理（`agent/subagent.zig` 的 `complete`）、权限分类器（`tools/classifier.zig`）、反思（`memory_ops.zig` `reflectWorker`）。**没查清**：为什么从 2026-11-13 开始——可能是网关侧开始压缩，也可能是当时二进制变了，两侧都没有留证，不下结论。

**验证**

- 单测 606 pass / 5 skip / 0 fail（新增 5 个：gzip 响应体解出正文；200 非补全正文带原因；`http_body` 整份读明文 / gzip + 增量读 gzip；模型列表解 gzip；`Decoder` 的窗口分配——`tests/agent_e2e.zig` 与 `util/http_body.zig`，mock 加 `gzip_json` / `not_json` / `gzip_models` 三档，并接受不带 Content-Length 的无体请求）
- pty **62/62 ALL GREEN**；新增 S62（网关按 `Accept-Encoding` 压缩非流式响应 + 断言提取请求带 `reasoning_effort=low`）。S62 在装机旧二进制上复现失败：`.retry` 落盘、请求不带强度
- 真网关：把卡住的 `1796382595710.txt`（2026-12-04 的会话）拷进隔离目录跑新二进制——**8.5 秒**出 `[上次会话的记忆提取已完成并入库]`，入库 10 条

**没做 / 待裁定**

1. 流式路径仍用 `response.reader()`：SSE 响应不压缩，没动。遇到会给流式响应加 gzip 的网关同样会坏。
2. `InvalidRequest` 仍按传输类退避，**没有改成确定性三振**（提方案时我说要改，动手时改了主意）：三振会在同一个会话的几分钟内删掉存档——这次正是 15.4 小时的退避让 6 份存档活到修复；确定性失败留档等人修比立刻丢掉好。
3. `classifier.zig:71` 的失败放行没动（P49 清单项，待裁定）；`auth_mode.zig` 那条构造分类器的路径没接强度（`agent_dispatch` 传的是空 provider，走不到）。
4. 其余 `response.reader()` 调用点没动：`tools/web_fetch.zig`、`knowledge/search.zig` 自带透明解压；`ollama.zig` 的对端是本地服务不压缩；`util/http_client.zig` 全仓无人 import（死模块，待另行裁定删不删）。**更正**：本条初版写「`mcp/http.zig`、`config_menu.zig` 未见故障」是没实测的断言——闭环复查时用 curl 实测 `/models` 回 gzip，模型列表在这台网关上是坏的，两处已一并改走解压器。
5. 用户当前会话还是旧二进制（PID 7862，`/usr/local/bin/ziv` 2026-12-10 08:30 安装），还在按旧逻辑消耗重试次数：最老那份存档第 6 次失败，2026-12-10 12:41:58 之后会再试——**需要装新二进制并重启 ziv**。积压存档的退避计时保留，重启后各自到点自动补提。
6. 探针脚本与请求体留在 `/tmp/ziv_diag/`（`probe*.zig`、`probe.py`），不入仓。
7. `/effort max` 档下辅助调用**不发** `reasoning_effort`（`effort.fixedEffort`：max = 不发参数、用模型默认）——思考型模型默认推理重时，提取仍会被 2048 的输出上限截断、三振后放弃存档。这是 2026-12-06 定下的「固定档照用」口径（压缩摘要同样如此），要不要给辅助调用单独封顶待裁定；用户当前是 auto → low，不受影响。

## P52（2026-12-10）三个遗留问题收口 + 配置命令选择器（一、二档）

### A. 遗留问题收口（P51 复查时登记的三条）

| # | 问题 | 处理 | 依据 |
|---|---|---|---|
| A1 | `/effort max` 档下辅助调用不发 `reasoning_effort`，思考型模型把输出上限烧在推理上截断 | `effort.auxEffort` 改为**一律 low**（不看档位）；提取指令加一句「读一遍直接答、别长篇推敲」；回复被推理截断时记 `[WRN]` 带数字 | 真网关实测同一份 15 KB 存档、上限 2048：`high` 截断（2046 个推理 token、正文 `{"`）；默认档截断（2045）；**默认档 + 提示语仍截断（2045）——提示语对 glm-5.3 不起作用**；`low` 7.8 秒出全量、推理 0。压缩摘要的输出上限只有 1024（`turn/history.zig`），别的档位必然截断。单测「aux calls are always low」 |
| A2 | 流式路径没解压，给 SSE 加 gzip 的网关会整个回合失败 | `openai` / `claude` / `ollama` 三个后端的流式读体改走 `http_body.Decoder.reader` | 单测「stream() decodes a gzip SSE body」；pty S63（mock 网关按 `Accept-Encoding` 压缩流式与非流式响应）——**装机旧二进制复现卡死**（60 秒等不到「完成」），新二进制通过 |
| A3 | 错误详情是进程级全局 + 自旋锁，主线程与后台线程的失败原因会串台 | 改 `threadlocal`，去掉锁；流式请求跑在泵线程上，原因由 `StreamJob.err_detail` 带回调用线程（`adoptErrDetail`） | 规则：详情属于**发出那次请求的线程**；线程之间不共享，要跨线程传原因就走数据（反思收件箱、`.retry`、`StreamJob`）。锁原本只保证不读到半截，挡不住串台。**第一版判断错过一次**：我以为全部读点都与请求同线程，只改了 `threadlocal`——其实流式请求在 `turn/stream.zig` 的泵线程上发出、主线程处理错误（S38 账户并发退避当场变红：主线程读到空详情，判定不出 1302）。补上泵线程→调用线程的交接后通过。单测：两个线程各写各的、互不可见 |

### B. 配置命令选择器

**规则**：带参数的配置 / 管理命令，不带参数敲进去 = 选择器（方向键 + 回车，当前值标 ●，Esc 零写入）；带参数照旧直切；管道 / 脚本保持原行为。**回合中属于「轮间只读显示」的裸形态不做菜单**（`/mcp` `/memory` `/agents` `/knowledge`）——它们在轮间执行、不等人按键。

| 命令 | 改动 |
|---|---|
| `/mode` | 不带参数出六档选择器（取代循环轮换）；带参不变；管道里仍轮换。`runModePicker` 与 `/config` 权限模式项同一入口 |
| `/style` | 不带参数出两档选择器；带参不变 |
| `/config` 数值项 | 最大 tokens / 记忆预算 / 回合上限 / 上下文窗口：预设值 + 自定义… + 返回；并发 1–10 全列出不给自定义 |
| `/skill` | 不带子命令出子菜单；`show` / `remove` 不带名从已加载技能里选（删除仍过确认） |
| `/mcp` | `remove` / `connect` / `disconnect` 不带名从已配置服务器里选（标连接状态） |
| `/memory` | `show` / `pin` / `unpin` / `forget` / `user` / `project` 不带 id 列出最近 30 条供选 |

**闭环上处理掉的坑**

- `/mode` 选择器只改 settings，活权限门读 `current_mode`——出口同步（与 `/config` 分支同一行）
- `/memory` 选择器第一版把层字母拼回 id 串（`"P <hex>"`），解析不了——S64 抓出，改成层与 id 分开交给解析
- 命令目录表（`util/slash_commands.zig`，补全面板与 `/help` 读它）同步；`/help` 的 `/mode` 行从「Cycle」变成「Picker」
- `/mcp` 的新说明里写了 "remove"（含子串 "mo"）：补全面板的选择保持规则是「上次选中的命令还在列表里就继续选它」，敲 `/m` 选中的是最短名 `/mcp`，再敲 `o` 它本该落选、回到 `/mode`——说明里的 "mo" 让它以「描述命中」留下来继续被选中（S24 变红）。说明改成不含该子串的措辞，加单测锁定「`/mo` 的首选是 `/mode`、`/mcp` 不在列表里」
- S6（`/config` 数值项的输入提示）按新菜单改：预设值菜单 → 第 7 项「自定义…」→ 输入提示
- S31（skill frames）在全量跑时偶发「skill body did not reach the request」——**既有抖动**（装机旧二进制同样复现，与本批无关），这次顺手修了测试：两处读等待的竞态——① 敲 `/` 打开补全面板时上一回合的冻结行「✓ 完成 · …」会重画一次，`read_until("完成")` 立刻命中旧行；② 回合结束后后台反思朝同一个 mock 再发一次请求，`reqs[-1]` 不是技能那次。改成「等到带这条用户任务的请求到达 mock」。修后单场景连跑 12 次全过
- pty 的读等待只认新到的字节：同一标记第二次出现时留在缓冲里的上一次会让等待提前命中——S64 开发中「自定义值没存上」其实是等早了，场景里的等待统一改成命中后清缓冲

**验证**：单测 610 pass / 5 skip / 0 fail；pty 64/64 ALL GREEN（新增 S63、S64（含 ⑦ 项目层写回）；S6、S23 改契约：「裸 `/style` 显示当前」→「出选择器、当前档标 ●、Esc 零写入」，数值项输入提示前多一层预设值菜单）。**没做的验证**：最终二进制对真网关的冒烟（流式回合 + 卡住存档的补提）——那条命令被用户拒绝，没有重试；A1 的档位实测（high / 默认 / low）是改动前用 curl 打真网关做的。

**没做 / 待裁定**

1. `/compact`、`/plan` 不动（用户裁定）：前者不带参数是立即压缩的动作，后者是自由文本目标。
2. `/run` 不带参数的工具选择器没做；`/last` 不带参数仍显示最近一条。
3. ~~新发现的既有缺陷……待裁定~~ **已修（用户裁定：一起修掉）**：`saveSettings` 只写用户层，项目层 `.ziv/settings.json` 若写了 `permission_mode` 就在下次热重载时盖回去——`/mode plan` 之后任何一次设置变更都会打印 `[settings reloaded | mode: Bypass All]` 并把模式退回（旧二进制同样复现）。现在用户层写完后把项目 / 本地层文件里**已有的**受管键同步成当前值（`config.zig` `syncOverriddenLayersAt`）：不往可能入库的项目文件里加新键、不带入 API Key；值没变不重写（不无故重排）；坏文件不碰；规则表与钩子除外（整表语义，另有落点约定）。被改写的那一层文件按「一键一行、值紧凑」重排。单测覆盖改写 / 外来键保留 / 不新增键 / 坏文件不动 / 幂等；pty S64 ⑦ 覆盖「`/mode plan` → `/style` → 模式仍是 plan 且项目文件里也是 plan」。
4. 选择器在回合中（`/mode` `/style` 属「设置」类，轮间执行）会等用户按键——与 `/model` `/effort` 同一现状，没有新增风险。

### C. 提交后的闭环审查修正（/code-review-skill，2026-12-10）

| # | 发现 | 级别 | 修正 | 证据 |
|---|---|---|---|---|
| C1 | **带内错误的原因丢了**（A3 引入的回归）：HTTP 200 的流里第一条数据是错误载荷时，后端走 `error_occurred` 事件、`prov.stream` **正常返回不抛错**——泵线程只在抛错时才把原因带回，主线程读不到，回合末尾的「[网关返回: …]」行消失 | 🔴 | `StreamJob.pump`：只要泵线程写过详情就带回，不看是否抛错 | pty S65（修正前复现：只有 `[API Error: ServerError]`，没有原因行） |
| C2 | **设置写回会冲掉手改**：热重载发生在提示符循环顶。用户在编辑器里改了项目级 `.ziv/settings.json`（比如把权限收紧成 plan），回 ziv 还没到下一个提示符就按了 Ctrl+O / Ctrl+T——保存把运行时里的**旧值**写回项目文件，手改被盖掉。修前只写用户层，项目文件至少还在 | 🔴 | `config.zig` 记下每一层在「最近一次加载或本模块写回之后」的内容指纹（`layer_hash`，`loadSettings` 收尾时记——热重载也走它）；写回前比对，对不上 = 外部改过 = 这一层这一回不碰，留给热重载；自己写回后更新指纹 | 单测：手改后同步 → 文件逐字节不变；「重新加载」后写回恢复 |
| C3 | 过时文案：`/mode <名>` 的用法提示还写「无参轮换」；`/effort max` 的说明没提辅助调用恒为 low（USAGE、`/config` 提示、选择器说明三处） | 🟢 | 全部改掉 | — |
| C4 | S63 的 gzip mock 把整个响应压成一个块、关连接时才到——测不到「边到边解压」 | 🟡 | mock 每次写都 `Z_SYNC_FLUSH`，SSE 逐事件到达 | S63 ×2 通过 |
| C5 | 选择器在回合中的行为没有场景锁定（`/mode` `/style` 属「设置」类，轮间出菜单等人按键） | 🟡 | pty S66：轮间出选择器、选完回合继续、Esc 零写入；`/skill` 等回合结束 | S66 通过 |
| C6 | `pickNumber` 的固定缓冲没有容量守卫；记忆选择器标题没说只列最近 30 条 | 🟢 | 加守卫；标题写明 | — |

**审查里对过、没发现问题的链**：解压读体的三处非流式 + 三处流式（含「200 后一个流数据都没有」的判定在 gzip 下仍成立）；辅助强度从设置到请求体的每条调用点；错误详情的全部读写点按线程归属逐个对过；选择器「选中 → 与带参同一应用函数 → 落盘 → 指纹基线 → 活变量（`current_mode`）」；设置写回的键清单与 `loadJsonIntoSettings` 的读侧逐键对过（规则表 / 钩子刻意不同步）。


## P53（2026-12-10）长链路保真 + 记忆读取 + 止噪：三路审计之后的五个批次

**背景**：用户问「ziv 有自学能力吗」「长链路不丢逻辑、有记忆、逻辑准确、高效，/triage 看看哪些问题、怎么连起来处理、先做哪些」。三路只读审计（记忆写入/读取/遗忘管线、长会话压缩保真、图谱/索引/诊断的接线；报告在 `/tmp/ziv-triage/`，不入仓），关键结论逐条读码或实测抽查过。真实使用的文本日志（`~/temp/chat/.ziv/logs/`，没开库）里有两个直接证据：2026-12-09 12:55:17 那次压缩走的是有损的 `phi+slim`（约 96K → 17K）；最新一份提取存档第一行就是工具调用，用户的原始任务不在转录里。分诊与批次顺序见本节末。

**第 0 批 · 止噪**

| 改动 | 依据 |
|---|---|
| `/diagnose` 不再把根因模板串存成 feedback 记忆 | 根因是「Phase X confidence 0.000 below φ」一句模板，置信度是埋点常量，却每次会话注入 |
| `/research` 不再把网页摘要存成 reference 记忆、不往图谱加孤立节点 | 摘要未核实，推荐理由是写死的文案 |
| 关键词兜底只扫**用户发言和会话笔记**（助手的话不扫）；ASCII 触发词整词、大小写不敏感匹配；兜底事实不写图谱 | `prefix`/`fixture` 曾命中 `fix`、`zigzag` 命中 `zig`，句首 `Never` 反而不命中；助手句子里的 always/never 成了永不过期的「用户偏好」 |
| 洞察质量门给不出判定（网关错误 / 答非所问）时**不入库**（此前 fail-open） | 辅助调用静默失效那 27 天，罐头洞察就是这条路进库的 |

**单独一项 · 子代理思考深度**（用户单独提的：「子代理的思考深度不能都是 low，需要的时候要稍微提高一下」）。ziv 的子代理走与主会话同一套按轮分配（首轮 high、续轮 low），没有被 P52 的「辅助调用一律 low」波及；但续轮在没有报错时全是 low，包括它写最终报告的那一轮。强度只有 low / high / max 三档。现在 `RequestView.subagent = true` 时，即将看到的工具结果合计 ≥ `SUBAGENT_HEAVY_BATCH_BYTES`（6 KiB）的续轮升 high（`llm/effort.zig` `scanTurn.pending_bytes`）；读了一批文件之后的那一轮按「要出结论」对待，「Replaced 1 occurrence」这类小结果仍是 low。**6 KiB 是经验值，没有真模型基准**；主循环的判定逐字节不变。

**第 1 批 · 长链路保真（基础）**

- **保留块收用户原话**（`turn/history.zig` `buildKeptBlock`，取代 `mergeKeyFacts`）：两条压缩路径都先把被压段的用户消息**逐字**收进 system 消息上的这个块。首条消息无条件保留；其余先保 substantive（≥ 12 B），从两端往中间交替装进 600 token；单条超过 600 B 截短（优先落在换行上）并标明原始体量；harness 帧不算、技能帧只取 Task 段。关键事实（助手发言里带信号词的行）接在后面，预算不变。块是一段文本（`<ziv:user-said>` 定界），再压缩时读回合并——不另开 system 槽位。
- **摘要请求带保留块与会话笔记**：提炼从摘要调用之后挪到之前；摘要的 system 提示多一段「这些已另行保留，不要再转述一遍、不能与之矛盾」。
- **回合锚只认真正的提示**（`llm/compaction.zig` `isRoundAnchor`）：带 `is_prompt` 标记的才算；`/resume` 恢复的那一段没有标记（存档不存这个字段），第一个标记之前的消息退回结构规则，但 harness 帧与上一版摘要不算回合——不这样处理的话，恢复的会话要重新攒满 5 个提示才压得动，攒不满就一直落 φ 截断。

**第 2 批 · 读准**

- **话题向量归一化**：`topicVectorOfLastUserTurns` 的均值此前没重新归一化，而 `embedding.cosine` 是纯点积——普通追问第 2–3 轮就跌破 0.618 的漂移闸，唯一一次重排名额被提前用掉（子代理独立程序实测第 3 轮 12/12 判漂移）。
- **新事实落库后记忆块重排一次**（`repl.zig` `reRankMemoryBlock` + `memory_ops.landedFactSeq`）：块建在首条消息，而上次会话的提取多半在那之后才入库；此前新事实只能靠每回合的尾注露面。与漂移重排共用名额——**两者必须一起看**：误触发的重排恰好会把晚到的事实带进块，单修归一化会让「新事实赶不上块」更严重。
- **记忆行带学习日期**（`memory/injection.zig` `renderLine`）：行尾 `[learned YYYY-MM-DD]`，块尾一行说明冲突时日期晚的为准。说明行必须在块**尾**——pty S30 在 wire 上锁定表头后紧跟置顶的第一条。
- **推翻**（`supersedes`）：提取提示词带上库里最多 100 行事实；回复里的事实可带 `"supersedes":["<旧行正文>"]`；入库按正文逐字找那一行、软删除（`description` 加 `types.SUPERSEDED_PREFIX`，行留着、不再注入、不参与查重）。不动的情形：对不上 / 置顶行 / 新事实刚并进去的那一行 / 存档比那条说法早。`/memory pin <id>` 恢复。详见 `docs/memory-fix-plan.md` §9。
- **压缩收走的用户原话进提取转录**（`writeKeptUserSaid`）：转录开头渲染成 `[user]` 行。
- **嵌入**（`util/embedding.zig`）：分词按码点认分隔符（此前只认 ASCII 标点，一整段中文是一个词、只看前 96 个字）；码点特征流式计算不设上限。
- **`MemoryForget` 工具**（`tools/memory_forget.zig`）：模型按正文开头指认要删的行；工具只排队，主线程在提示符循环顶落库（恰好一行匹配且未置顶才删）。default 模式会问一次。子代理禁入（12 个）。
- **短提问不做按问题检索**（< 12 B）。

**第 3 批 · 可见与基线**

- **记忆健康信号**（`memory_ops.zig` `pendingBacklog` / `lastLearnedAt` / `backlogLine`）：`/memory` 显示最近一次学到新记忆的时间与待提取积压（份数、最老多久、几份在网关失败后重试、几份已放弃）；启动时积压里有失败重试或超过一天的存档提示一次；退出存档时提取正在失败就明说。
- **词面检索基线**（`scripts/memory-baseline.json` + `memory_baseline.zig`）：18 个提问 + 14 条干扰池；数字与读法见 `docs/memory-fix-plan.md` §9.1。当前阈值 0.20 下召回 7 / 18，同时带回 11 条噪声——**按问题检索的通道以噪声为主，阈值没调**，留给第 4 批。（2026-12-30 更正：脚本此前双重计数，噪声实为 4 条、噪声率 36%，见 `docs/memory-fix-plan.md` §9.1 注；"以噪声为主"的裁定基于真实库实测，不受影响。）

**第 4 批 · 待裁定（没动）**

1. 语义向量：基线已建，但样本是人工写的；要先用真实库的条目重跑一遍再决定。
2. 按问题检索的通道：按 §9.1 是净噪声为主——保留 / 提阈值 / 换成模型判相关，三选一。
3. 图谱读路径、工作记忆层去留（`working_mem` 仍只写不读，SessionNotes 是事实替代）。
4. ~~反思并入提取~~ → **已并入（2026-12-11，见 P55 D）**。
5. `supersedes` 的真模型准确率、摘要带保留块后的保真度：只有 mock，没有对真网关跑过。

**没做 / 已知边界**

- 每回合只允许 2 次 LLM 深压、摘要失败后同一压力事件立即 φ 截断、摘要熔断冷却期内全走 φ——这三条让有损截断出现得比必要的早，本批没动（摘要调用 2026-12-10 才恢复可用，先看真实表现）。
- 保留块的预算是固定 600 token：小窗口本地模型上占比不小；会话里有几十条长纠正时中段的会被挤掉（两头优先）。
- `/resume` 丢弃存档的 system 行，被恢复会话的保留块随之丢失（既有行为）。
- vec0 表里的旧向量是旧算法算的：洞察查重在存量行上会漏判（多存一条，上限三条），没有迁移。
- ~~真实会话里 2026-12-09 12:58:45 到 2026-12-10 08:41:32 的四次「单轮 184–205 秒、纯思考烧满 16384 token、零输出」：原因没查清，发生在有损截断之后；需要单独分诊~~ → **已分诊并修复（2026-12-11，见 P54）**：准确形状是思考 16,382 + 正文 2 个 token，ziv 的恢复只认「0 个内容块」所以没触发。
- `classifier.zig:71` 的失败放行、SQLite `THREADSAFE=0` 下的跨线程共用、`llm_watchdog` 取消路径的释放后写（P49 清单项）没动。

**验证**：单测 629 pass / 5 skip / 0 fail（634）（基线 610 pass / 5 skip；新增 19 条；4 条既有测试按新契约改写：hybrid 布局只数 `history[1..]`（保留块里有被压段用户原话的拷贝）、置顶行的断言改成「表头后紧跟第一条、日期说明在块尾」、转录分块的 `notes` 标记、自动压缩测试清掉一处潜在的重复释放）；pty **66/66 ALL GREEN**（对最终二进制；场景数未新增）。**没做的验证**：对真网关的冒烟（提取、推翻、压缩摘要）。

## P54（2026-12-11）「三分钟只回一个词」——思考吃光输出预算的恢复没触发

**现象**（P53 登记的待分诊项）：`~/temp/chat/.ziv/logs/` 里 2026-12-09 12:58:45、13:29:42、18:07:15 到 2026-12-10 08:41:32 四次 `stop=max_tokens tokens_out=16384`、回合思考 16382。此前记成「纯思考零输出」，**不准确**。

**分诊**

| 问题 | 答案 | 证据 |
|---|---|---|
| 到底是什么形状 | 思考占了全部输出，**正文只剩 2 个 token**：存档转录里那几次的助手回复就是「状态」「IS」两个被截断的词 | `~/temp/chat/.ziv/pending_extract/1796884864452.txt` 末尾几行；日志 `reasoning 16382 tok` |
| ziv 有没有兜底 | 有：「预算被思考吃光」就重试（翻倍加预算 + 提醒） | `repl.zig` budget escalation |
| 为什么没触发 | 判定是 `content.len == 0`——**只认 0 个内容块**。多出 2 个 token 的正文，就被当成正常回答收下 | 同一段代码的进入条件 |
| 四次分别是什么轮 | 12:58:45 是长回合里的续轮（前一批 Bash 超时报错 → 升档轮，护栏不截）；其余三次是新回合的首轮（auto 下 high，护栏不截规划轮） | 日志前后文；`llm/effort.zig` `roundBudget` 的豁免 |
| 模型侧为什么失控 | **没查清**，不下结论。同一会话里 2026-12-10 08:51 的回合（同样是首轮）思考很少就出了工具调用；上下文在有损截断之后 | 日志里成功与失败的对照只有这一处，样本不足 |

**修复**（`repl.zig`、`llm/provider.zig`、`agent/subagent.zig`）

- **判定**：`llm/provider.zig` `reasoningAteBudget`——到输出上限，且没有工具调用，且正文为空 / 网关报的思考量占了几乎全部输出 / 正文只有几个字节。真被上限截断的**长**回答不算（正文是长的，照旧收下）；带工具调用的轮不算。三个调用方（REPL 主循环、子代理、`-p`）共用这一份，`turn/stream.zig` 的 `outputBudgetExhausted` 改成转出口——判定只能有一个出处。
- **重试分两步**（主循环）：
  1. auto 档：**降 low、预算不变**重发一次，带提醒。加预算只是让失控的思考多跑一倍时间（16K 要三分多钟）；P52 实测思考型模型在 low 下不再长想。
  2. 仍不行：翻倍加预算（上限 32768），auto 档的重发都带提醒。
  - 固定档（high / low / max）**不动档位**——那是用户显式选的，照旧只加预算、不带提醒。
- **子代理与 `-p`**：只有第 1 步（它们没有加预算的梯子）。
- **全失败时明说**：「重试后模型仍把输出预算花在思考上」，给 `/effort low` / 换模型 / `/clear` 三条出路；正文为空的那一支仍走原来的「输出预算耗尽」提示。

**上下游对过的地方**

- 重试丢弃的那次尝试照旧计入 token / 思考量；被丢弃的正文不进历史，产生回答的那次才进（`sent_note` 记到它头上）。
- 重试请求用的是同一份消息 + 同一条提醒尾注（`escalationNote`，数字是被丢弃那次的）。
- 和思考护栏的流式截断互不影响：护栏先于本判定（它只在普通续轮生效），这里管的是护栏豁免的那些轮。
- 网关把长度上限报成 `end_turn` 的情形：`out >= cap` 仍算到上限。
- 循环有界：同预算一次 + 翻倍到上限为止；Esc 照旧撤回输入。

**验证**

- 单测 630 pass / 5 skip / 0 fail（635；新增 `reasoningAteBudget` 一条）。
- pty **68/68 ALL GREEN**：S48 改契约（auto 的重试同预算、low、带提醒）；新增 S67（固定档仍翻倍加预算、不带提醒）、S68（正文只剩「状态」的真实形状 → 降 low 重发）。**S68 在装机旧二进制上复现失败**（等不到恢复提示，那个词被当成回答）。
- **没做的验证**：对真网关重放那四次失败所在的会话——降 low 之后 glm-5.3 在那个上下文里能不能给出完整回答，只有 mock 路径的证据。

**没做 / 待裁定**

- 模型侧为什么在那个上下文里失控（五次里四次是首轮 high）没查清。可选的预防项：给规划轮也加一道更高的流式截断预算（比如 12,000），能把白烧的时间从三分钟压到两分钟出头——但规划轮"想得多是正常的"是基准定下的，没有新基准之前不动。
- 最坏情况的时间变长了：auto 下原来是一次失败 + 一次翻倍，现在是失败 + 同预算重试 + 翻倍，最多约 12 分钟（原约 9 分钟）；期望时间变短（同预算重试通常几秒出结果）。Esc 可随时中断。


## P55（2026-12-11）第 4 批：真实库体检 + 反思并入提取 + 知识图谱常用操作

**用户裁定**（2026-12-11）：① 真实记忆库只读导出、分析完汇报；③ 图谱暂时没有场景，但"最好准备一些常规常用的操作，别遇到的时候毫无招架之力"（并澄清：图谱 = 知识图谱，不是图像识别）；④ 反思并入提取，并入时要告知。② 按问题检索的通道：先出数据再裁定——**数据有了，没动代码，等裁定**。

### A. 真实记忆库体检（只读：把库文件拷到临时目录再查，原库没碰）

三个库里只有一个是真实在用的：`~/temp/chat/.ziv/memory.db`（算法练习项目）33 行；`agent/.ziv/memory.db` 0 行（12-01 清过）；用户层 `~/.local/share/ziv/memory.db` 0 行。33 行全部写于 2026-10-31 到 2026-11-13——**都在 11-27 记忆修复批之前**，之后提取静默失效到 12-10（P51）。

| 类型 | 行数 | 有用 | 噪声是什么 |
|---|---|---|---|
| user_preference | 11 | 6（其中 2 对是同一句的两种写法） | 5 行是**助手的回复**被当成"用户偏好"：两句打招呼的应答、一句道歉、一段状态汇报 |
| error_solution | 11 | 3（hash_table 墓碑槽、搬迁循环误扫、语料覆盖） | 7 行是被截断的进度播报（"第 22 批全过。更新 TODO，继续…："） |
| project_context | 4 | 1 | "项目 199/199 全部完成"存了 3 遍；"助手名为 Ziv…"是把自己的系统提示当事实 |
| technical_fact / pattern_observed | 4 | 1 | "12/12 全绿…"、"助手名为 Ziv…"、"助手正确地用中文问候"（自我表扬） |
| feedback（反思） | 3 | 2 | 1 条套话（"工具真实失败率过高"） |

合计约 13 / 33 有用（≈40%）。日志显示 2026-12-09 / 12-10 每个会话注入 24 条——**大半是噪声**，而且被注入就续期，永不过期。写入侧的规则 11-27 之后已经改掉（不存整条消息、不扫助手发言），所以**新行不会再这样**；存量不会自己消失。

知识图谱（同一个库）：27 个节点里 20 个是关键词兜底写的"事实前 48 字节"（噪声；12-10 起不再写），真的实体 7 个（algorithms、algorithms/、02-llm、Ziv、PROGRESS.md、ADVANCED_DS_TODO.md、terminal）；11 条边里 6 条是真的（噪声的 5 条全是 `co_extracted`，连着噪声节点）。

### B. 按问题检索在真实数据上的表现（第 2 项的裁定依据）

拿真实库的 33 行 + 用户真实输入历史里的 145 条提问（去掉命令和短于 12 字节的），按 ziv 同一套口径（前 4、过阈值）跑：

| 阈值 | 有 ≥1 条被带进请求的提问 | 带回的行数 |
|---|---|---|
| 0.20（现行） | 140 / 145（97%） | 457 |
| 0.25 | 108 / 145 | 285 |
| 0.30 | 58 / 145 | 118 |
| 0.35 | 28 / 145 | 44 |

被带回最多的行：一段助手的状态汇报 ×72、一句道歉 ×54、"项目已全部完成" ×27、"37 个警告" ×24——**几乎全是噪声**。该召回的没召回（"上次为什么自己动手了"该召回"只打招呼时等指令"，召回的是状态汇报）。提阈值不解决问题，只是少带回一些。

**建议**：默认关掉这条通道（保留代码，加一个设置项，等语义向量之后再开）。记忆块已经覆盖了这种规模的库。**没动，等用户裁定。**

### C. 语义向量（第 1 项）的建议

真实提问九成是"继续 / 什么情况 / 写完了没"，相关的记忆（节奏偏好、别停下、等指令）本来就在记忆块里。换语义向量解决不了主要问题（存量噪声）；主要问题是 B 和 A 的存量清理。**建议现在不换。**

### D. 反思并入提取（已做，用户要求并入时告知）

- **新增事实类型 `lesson_learned`**（`memory/extraction.zig`）：提取提示词多一段——"这次会话哪里走弯路了、下次怎么做"，一句话、最多 3 条、没走弯路就不写。走和其它事实同一条入库 / 查重 / 注入路径，存项目层。关键词兜底不产这一类。
- **独立的反思引擎删除**：`memory/reflection.zig` 整个文件、`memory_ops.zig` 里的 `runReflection` / 后台反思线程 / 洞察收件箱 / 质量门、REPL 与 dispatch 的调用点、`window_queries` 的收集、相关的 5 条单测与 4 条 e2e。`window_tools` / `window_errors` 两个计数保留（`/diagnose` 在用），清零函数改名 `resetToolWindow`。
- **行为变化**：会话里不再出现 `[Reflection …]` 行；`/quit` 不再触发反思；后台不再有反思那次 LLM 调用（每个会话少一次请求）。库里旧的 `reflection*` 行仍受注入预算 25% 上限约束。

### E. 知识图谱常用操作（已做）

- `/knowledge`：概况；`find <实体>`（出边、入边各带关系名；名字不完全一致时接受唯一的片段匹配，多个列候选）；`search <片段>`；`edges [N]`；`orphans`；`forget <实体>`。
- 模型侧 **`KnowledgeGraph` 工具**（只读，内置工具 19 → 20）：`search` / `neighbors` / `summary`。读的是**提示符处冻结的内存快照**，不直接碰数据库（SQLite 以 THREADSAFE=0 编译、库只能在主线程用）；有新事实落库或 `/knowledge forget` 之后重建快照。
- 读路径加在 `knowledge/graph.zig`（`neighbors` / `searchNodes` / `orphanNodes` / `recentEdges` / `oldestNodes` / `removeNode` / `edgeCount`）。
- 做的过程中抓到并修掉两个自己的错：子命令的参数按 token 长度切（`/knowledge find Ziv` 被切成 `"d Ziv"`）；`forget` 之后快照没重建（工具还看得到被删的节点）。

**没动的**：工作记忆层（`working_mem` 仍只写不读，用户没裁定去留）；vec0 向量索引（每次入库仍写，读它的只有已删的反思查重——现在只写不读）；`event_bus` 的 `reflection_produced` 事件类型（没有发送方了，留着）。

### F. 等用户裁定（三项都已裁定，去向见各条）

1. 按问题检索的通道：按 B 的数据，建议默认关（加设置项 `related_memory_retrieval`，默认 false）。→ **已关**，P56。
2. `~/temp/chat/.ziv/memory.db` 的存量清理：21 条噪声记忆 + 20 个噪声图谱节点（带 5 条 `co_extracted` 边）。属于数据库写操作——可以我列出逐条清单等你确认，也可以你自己在那个目录跑 `/memory list` / `/memory forget`、`/knowledge orphans` / `/knowledge forget`。→ **已执行**，P57 B。
3. 工作记忆层、vec0 只写不读的索引、`reflection_produced` 事件：删还是留。→ **不删、要用起来**，P57。

**验证**：单测 623 pass / 5 skip / 0 fail（628）；pty **69/69 ALL GREEN**（对最终二进制跑了两遍）（新增 S69：`/knowledge` 五个子命令 + `KnowledgeGraph` 工具、forget 之后快照重建）。**没做的验证**：`lesson_learned` 对真模型的提取质量（只有 mock 路径）；`KnowledgeGraph` 工具在真实会话里模型会不会用、用得对不对。

## P56（2026-12-11）按问题检索默认关

**用户裁定**（2026-12-11）：「关掉吧」。

- 新设置项 `related_memory_retrieval`，**默认 false**（`config.zig`）。`repl.zig` 只在它为真时调 `memory_ops.retrieveRelated`；代码、阈值、短提问门槛都没动。
- 记忆块不受影响。代价：块外的记忆不再被检索续期——装不进记忆块又满 30 天没碰的会被清理（这条通道带回的本来就以噪声为主，见 P55 B）。
- 同一轮用户问的另外两件：存量清理（P55 F2）与三处没人用的代码（P55 F3）——**代码一个没删**。工作记忆层 / vec0 索引 / `reflection_produced` 事件经解释后用户没有要求删，保持原样；`lesson_learned` 之外没有再动任何删除。
- 存量清理的清单已列给用户（21 条删 / 12 条留 / 20 个噪声节点 + 5 条边）——**2026-12-11 已执行**，见 P57 B。

## P57（2026-12-11）三处"没人用"的代码：不删，用起来

**用户裁定**（2026-12-11）：三处都不删——工作记忆应该在任务过程中用起来；向量先分析有没有用再存（写一个简单的前置过滤）；事件类型要说清是"没有反思了"还是"没有反思结果的调用方"。清楚了的直接做，不清楚的再问。

### A. 入库前过滤（已做）

- 新文件 `memory/worth.zig`：一条事实在**查重 / 入库 / 向量索引之前**过一遍确定性的文本判断，被拒的既不进库、也不写向量。两条提取路径（模型提取 `storeLlmFact`、关键词兜底 `storeCandidates`）共用；原来的噪声门 `isLowSignal` 挪到这里（`memory_ops` 留名引用）。
- 拒的五类（都是"这句话本身不是能带走的东西"，不是"不真"）：助手在对用户说话（以"抱歉 / 你说得对"开头、"要不要我 / 需要我"且以问号结尾）、进度旁白（"继续第 / 更新 TODO / 现在收尾 / 全部修完"；"全绿 / 。继续"要同时带比分、百分比或批次号才算）、自我介绍 / 表扬（"助手名为 / 助手正确 / 编程代理"）、说了一半（结尾是引出下文又没有下文）、几乎全是符号或超过 2 KB 的整段。
- **宁漏勿错**：用户自己立的规矩也会带这些词（"每批做完不要停。继续下一批" "不要每次都问要不要我继续" "出错时说一句抱歉就行"），所以进度词与"要不要我"都要求旁白的形状；符号门的线从 75% 放宽到 50%（"压缩梯子 75% 起压，92% 紧急"是正常事实）。
- 提取提示词加一句：不收助手自己的打招呼、道歉、主动帮忙、进度汇报和自我介绍。
- 落库提示多一行 `[过滤] 有候选被入库前过滤掉…`（只字不提被拒的原文）；每条被拒的带原因写进 `ziv.log`（`memory: fact not worth keeping (<原因>) — …`）。
- **实测**（`scripts/worth_check.zig`，样本是真实库 33 行的人工标注）：噪声拒 **15 / 21**，有用留 **12 / 12**。漏掉的 6 行是 4 条重复 / 近重复说法（查重的活）+ 1 条反思套话（这一类已不再产出）+ 1 条截断的进度旁白（"重编译并压测 30 轮验证修复："）。词面基线池 14 条 14 / 14 放行。真实行不进 git，样本在临时目录。
- **向量索引**在过滤的后面：过了门的照旧写向量。它的读路径同日补上（见 D：`/memory search` 的"相近"一栏读的就是 `vec_memories`）。
- **验证**：单测 628 pass / 5 skip / 0 fail（633，新增 `worth.zig` 4 条 + 落库路径 1 条）；pty **70/70 ALL GREEN**。**没做的验证**：过滤对真模型产出的候选的拦截率（只有存量样本和 mock 路径）——下次在 `~/temp/chat` 用新二进制跑几个会话后，看 `ziv.log` 里 `fact not worth keeping` 的条目对不对。

### B. 存量清理（P55 F2，已执行；用户 2026-12-11 授权 A / B / C）

| 项 | 做了什么 | 结果 |
|---|---|---|
| A | `~/temp/chat/.ziv/memory.db` → 同目录 `memory.db.bak-20261211`（sha256 一致） | 1.17 MB |
| B | 删 21 条噪声记忆 | `memories` 33 → **12**；`vec_memories` 16 → 6 |
| C | 删 20 个噪声图谱节点 + 5 条 `co_extracted` 边 | `knowledge_nodes` 27 → **7**；`knowledge_edges` 11 → **6** |

- **与授权时说的做法有一处不同**：B 没有通过在 `~/temp/chat` 里启动 ziv 跑 `/memory forget`——那个目录的 `pending_extract/` 里还有 8 份没提取的存档，ziv 一启动就会用模型补提并写库，超出这次授权。改为等价的 SQL `DELETE`（`memories` + `vec_memories`；命令行 sqlite 没带 vec0，用的是本机另一个软件自带的可加载扩展 v0.1.7，ziv 静态链接的是 v0.1.10）。
- 顺序：先在副本上演练（每条命中数与清单一致：21 / 10 条向量 / 20 / 5，且没有别的边连着这些节点）→ 用新二进制打开清理后的副本核对（`/memory` 12 条、`/knowledge` 7 节点 6 边全连通、完整性 ok）→ 2026-12-11 04:00 对正式库执行（执行前确认库自备份后未变、没有 ziv 进程）→ 读回 12 / 7 / 6，`integrity_check` ok。
- 清理后的 12 条：CE8C0BC7、5BEC3D1B（节奏）、E3613378、C47F1C33、0AA4CAFC（打招呼等指令 / 中文 / 乱码输入先确认）、0DF82B9E（项目已完成）、E3E1807B、3EB9F656、072848D6（三个 bug 与修法）、9C979180、AE4A5885（两条有内容的反思）、75AF4937。备份保留，确认没问题后可以自己删。

### C. 工作记忆：本会话用户立的规矩（已做，用户裁定"按建议做"）

**原来的样子**：进程内一个 LRU（50 条），每次有记忆行写进库就拷一份进去，退出即丢——"本会话落库的记忆行"的回声，不是任务状态。事实只在会话结束时提取，所以任务过程中这一层是空的；`retrieve(query)` 不看 query、也没有任何调用方。

**现在的定位**：工作记忆 = **用户在这个会话里当场立下的规矩 / 纠正**。

- **收**（`memory.zig` `captureSessionRule`，`repl.zig` 在用户消息入史的那一刻调）：`extraction.sessionRuleSentence` 取"立规矩"的那一句——触发词比兜底的偏好词宽（不要 / 不准 / 别再 / 以后 / 必须 / 总是 / 一律 / 统一 / 尽量 / prefer / always / never / remember to，外加**句首的"别 + 动词"**——"别人 / 别急 / 别管 / 别扭 / 别名"不算）；再过 `worth` 的门。不调模型。同一句不重复；`/clear`、`/resume` 换对话时清掉。
- **读 ①**（`agent/subagent.zig`）：派子代理时，规矩清单作为一段系统提示块带给它（最多 20 条、每条一行）——此前非 fork 的子代理只拿到任务文本和通用系统提示，用户在第 5 轮说的纠正、第 80 轮派出去的子代理不知道。
- **读 ②**（`turn/history.zig` `buildKeptBlock`）：压缩后的保留块多一段 `<ziv:session-rules>`，只列**已被压掉的那些消息**里说的规矩（按消息时间戳比；还在历史里的本来就在上下文中）。规矩行用 `· ` 开头，不占事实段的预算，也不被 `parseKeptBlock` 当事实读回。
- **线程**：收在主线程；子代理在工具线程上读，读的是主线程发布的清单快照（`working.zig` `rulesSnapshot`，自旋锁护住替换与拷贝）。
- 落库的行不再回显进工作记忆（它有自己的读者：记忆块 / `MemorySearch`）；退出提取照旧从用户发言里提取，不受这里影响。
- `/memory` 状态行多一行 `session rules (working memory): N`。

### D. 记忆：什么时候读哪一层（已做；用户要求"分清楚、要读、按关键词搜索也行、有更好的更好"）

定下来的分工（USAGE §5.8 有一张表）：

| 这一层 | 什么时候读 | 读它的是谁 |
|---|---|---|
| 会话笔记（`SessionNotes`） | 每一轮 | 主会话的模型 |
| 工作记忆（本会话的规矩） | 派子代理时、压缩后 | 子代理、压缩后的主会话 |
| 记忆块（前 N 条） | 第一条消息时（+ 至多两次重排） | 主会话的模型 |
| 块外的记忆 | **按需** | 模型（`MemorySearch`）、人（`/memory search`） |
| 知识图谱 | `/knowledge`、`KnowledgeGraph` | 人、模型 |
| 向量索引（`vec_memories`） | `/memory search` 的"相近"一栏 | 人 |
| 事件环 | 退出存档时（只收异常） | 教训提取 |

- **模型侧 `MemorySearch`**（`tools/memory_search.zig`，内置工具 20 → 21）：`query` 给几个关键词——中文按"整串 + 相邻两字"、英文按词；整句子串 +3、汉字整串 +1.5、英文词 +1、两字组 +0.4（各有上限），加 2 × 词面余弦，置顶 +0.2；没有任何关键词命中时余弦要 ≥ 0.25（量过：无关的英文提问与含 delete 的那行也能到 0.22）。每行带类型 / 层 / 置顶 / id 前缀。读的是提示符循环顶冻结的**行快照**（`MemorySystem.changes` 变了才重建：新增 / 原地更新 / 删除 / 搬层 / 置顶 / 推翻 / 清理都会推进），不碰数据库。
- **记忆块尾注**（`injection.zig`）：装不下时块尾写明"还有 N 条没列出——需要时调 `MemorySearch`"（放在日期说明之前；候选多于一条时先把它的 token 留出来）。
- **人侧 `/memory search`**：从"整串当一个子串"改成**按关键词**（空格分词，含任一个就命中，命中多的在前）；不含关键词但词面相近的最多 4 条由**向量索引**补上——`vec_dedup.knn` 读的就是 `vec_memories` 本身（主线程）。提问短于 12 字节不查相近。所以"向量索引只写不读"这条没有了：人这条路读索引本身，模型那条路在快照上算同一套向量（工具线程不能碰库）。
- **没做的**：语义向量（要嵌入模型 / 接口）；按问题自动检索仍默认关（用户 2026-12-11 裁定）——现在有了按需的读路径，自动带回噪声的那条更没有必要开。

### E. 事件总线：会话信号进退出存档（已做；用户裁定"做，先简单一点，只提取有用的"）

- **说清了的那件事**：独立反思引擎没有了（并入提取，教训以 `lesson_learned` 产出）；反思**结果**一直有去处（入库 → 记忆块注入）。`reflection_produced` 事件并入前就只有发送方、没有订阅方——而且整个总线从来没有订阅：事件只进 π 环，环唯一的读者是反思引擎。
- **环的读者**（`memory_ops.sessionSignalsText`）：退出存档时把转录尾部附一段 `[session signals …]`，**只收异常**——工具报错次数、子代理成败、思考吃光输出预算被重发的次数、用户 Esc 打断的次数、健康检查告警（监控按规则计数给出"哪几条、各几次"）。例行事件（提问开始 / 结束、记忆更新、图谱更新…）不进；什么都没出过错就没有这一段。转录解析把它当成非发言段，关键词兜底不扫它。
- **15 种事件全部有了发送方**：新增 `budget_burned`（恢复梯子重发时）、`lessons_produced`（原 `reflection_produced` 改名——这批事实里有教训）；`knowledge_updated`（图谱有新增）、`diagnosis_completed` / `research_started` / `research_completed`（命令处）、`solution_selected`（plan 批准）、`user_concern_raised`（生成中 Esc 打断）、`user_intervention_needed`（健康检查里 critical / error 级规则没过）。
- **`emit` 加锁**：`agent_dispatch` 一直在工具线程上 `emit`，而环的下标不是原子的——加了一把自旋锁（多线程 emit 不丢事件，有测试）。`/clear`、`/resume` 清环（会话信号不跨对话）。

### F. 运行时监控（已做；用户裁定"看原来设计在哪用，用起来；死代码一并处理"）

- **原设计**（DESIGN §三）：后台线程每 30 秒跑规则 → 发事件、能自动修的修、需要人介入的通知 REPL。**线程从未启动过**（总线只允许主线程 emit；规则实际由 60 秒的健康检查定时任务在主线程驱动同一个 `runChecks`，回合中的 UI 片刻也会跑）。线程那几个函数（`start` / `stop` / `monitorLoop`，后者还有一句实参与 `emit` 签名不符、因从未被分析而没报错的调用）**删除**——调度这件事已经有主了。
- **规则喂上真数据**（此前 7 条里 5 条喂的是常量、永远"通过"）：任务健康 ← 事件环里子代理扇出的成败；存储完整性 ← 记忆库每 10 分钟一次 `integrity_check`；网络连通 ← 超时 / 连接被拒 / 被重置的 LLM 失败次数；记忆条数随查随取。内存占用、并发压力两条没有数据源——`/context` 里如实标"未启用"，不再显示成"全部通过"。
- **结果的去处**：`[monitor]` 提示行（原有）、`/context`（原有 + 未启用标记）、退出存档的会话信号（新）、监控自己的按规则计数（`runChecksCounted`，`/context` 的现场检查不计数）。

**验证**（C–F）：单测 639 pass / 5 skip / 0 fail（644，这一轮新增 11 条）；pty **73/73 ALL GREEN**（对最终二进制跑了一遍全量；新增 S71：用户立规矩 → `/memory` 报数、子代理系统提示里带规矩、`/clear` 后清掉、`/context` 标出未启用的规则；S72：记忆块尾注指路 → `MemorySearch` 查到块外的那条、`/memory search` 按关键词；S73：工具报错过的会话 → 存档尾部带会话信号，干净的会话没有）。**没做的验证**：规矩的取舍对真用户输入的准确率（只有构造样本）；模型在真实会话里会不会主动调 `MemorySearch`、教训提取会不会用上会话信号（只有 mock 路径）。

## P58（2026-12-11）逻辑闭环审查（/code-review-skill）：五路独立审查 + 真模型核对

**用户要求**：检查所有改动的逻辑闭环；"没有验证的也都检查一遍"；先删掉 `$TMPDIR` 下的库副本。
（演练用的三个目录、两个 SQL、导出的 33 行真实记忆已删；更早那份 `/tmp/claude-501/dbcopy` 是上一轮被用户拒绝删除的，没动。）

### 做法

- 五个只读审查各走一条链（写入链 / 工作记忆链 / 读取链 / 事件与监控链 / 之前批次），每条结论都回代码核过再动手；审查里一条"编译不过"的阻断项经核实是误报（代码一直在编译、645 条单测全过），但它指出的根因（`p == '。'` 拿一个字节去比全角标点，永远不成立）是真的。
- 真模型核对用 `scripts/bench` 的沙盒口径（全新的项目 + 全新的 HOME + settings 副本，用完即删；录制代理在这台机器上 TLS 验不过网关证书，改为直连，观测靠终端 / ziv.log / traces）。glm-5.3，经用户网关，共 8 个沙盒会话：

| 场景 | 跑数 | 结果 |
|---|---|---|
| 提取 + 过滤 + 教训 + 推翻 | 6 | 过滤在真模型的产出上拦到 2 条进度旁白（「第 3 批改完后继续第 4 批」「批量修改进行中…」），没有误拦；`lesson_learned` 每跑都产出，内容与转录一致（「基准脚本超时后别反复重跑全量数据，先用小数据集定位热点」）；**推翻前 4 跑都没触发**——查出两处原因（下），修后 2 跑都触发：旧说法被软删、新规矩入库 |
| MemorySearch | 1 | 答案在记忆块之外，模型自己调了 MemorySearch 并按查到的那条回答（顺带多调了一次 KnowledgeGraph） |
| 规矩 → 子代理 | 1 | 规矩当场收进工作记忆；子代理把两个文件都建在 `src/` 下、首行中文注释——但主代理派活时也把规矩写进了任务文本，不能单独归功于系统提示里的规矩段（规矩段在请求里由 pty S71 锁定） |
| 预算恢复 | 2 | `max_tokens=96`：梯子生效（降 low 同预算重发后拿到回答）；但 low 下「9.11 和 9.9 哪个大」答成 9.11 大，对照跑（正常预算、带思考）答对 → 加了提示行 |
- 规矩取句拿 `~/temp/chat` 的 150 条真实输入离线量。

### 修掉的（按链）

**压缩保留块（两处审查各自独立发现）**

- 上一版摘要是 user 角色的消息（模型写的），`userTextOf` 没排除——第二次压缩起它被当成"用户原话"逐字留在块里，每次压缩再添一份；提取转录里也以 `[user]` 出现。三处都按 `compaction.isSummaryText` 排除。
- 事实段的预算数的是"整个已写出的块"（里面已有几百 token 的用户原话）——上一版块里的事实**每次压缩都被整段丢掉**。改为只数事实段自己。
- 用户原话段的预算此前把首条消息算了进去（说明写的是不含）；`<kept>` 标签没闭合；摘要失败时提示"History untouched"但块已经换上去了（现在如实说一句）。
- 用户原话里正好有一行与定界行相同（把 ziv 自己的保留块贴回来）：下次读回时那一行被当成定界，条目被截断、后面的行被当成"关键事实"。写入时在 `<` 后面插一个零宽空格。

**推翻（真模型跑出来的）**

- `refreshExistingPromptIfNeeded` 在进程启动时 seq 和 landed_batches 都是 0，"没变就不建"直接返回——**第一次补提拿到的"已有事实"清单是空的**，模型没法回抄 `supersedes`。单测一直过是因为测试进程里早有批次落库。加 `existing_prompt_built`。
- 只修上面那条还不够（修完真模型仍不触发，才查到这处）：启动时那次补提在 `repl.zig` 里**起跑于循环顶那次刷新之前**——而"下次启动提取上次会话"就是主路径。补提起跑之前先把清单建好。pty S74 在 wire 上锁定（请求里有清单、旧说法被软删），去掉修复的二进制上复现失败。
- 带 `supersedes` 的新说法此前先过内容类的门：模型在事实前面带了句"你说得对，"，就被当成"助手在对用户说话"挡掉，错的旧说法一直留着。现在先去掉开头的客套再判；带 `supersedes` 的只查形状。
- 被推翻的行续期：否则它就是一个过期候选，下一次清理被硬删，"/memory pin 恢复"的安全网没了。
- 说法被翻转（否定翻转的原地合并）时，行的"学到的日期"改成新说法的时间——块尾写着"日期晚的为准"。
- 推翻的写入失败计入 `write_failed`（存档留下重试）；提示词加了一个回抄的例子（见下面"没解决的"）。

**入库前过滤**

- 几个词原先是无条件的，正经规矩也被挡：「每完成一项就更新 TODO.md 里的状态」「编译警告要全部修完才能提交」「用户是一名 AI 算法工程师」「不要每次都问有什么可以帮忙的」。改成"词 + 旁白的形状（比分 / 百分比 / 第 N 批 / N 项）"才算；「全绿」只在前面是比分时才算（「改动后必须全绿」是规矩）。
- 用户原话走单独的 `judgeUserRule`：只查形状，不查"说了一半"（用户的话常被换行切断）。
- 关键词兜底路径的过滤挪到 φ **之前**：原先先按重要度取 φ 的名额再过滤，噪声白占名额、正经的技术事实没轮到被评判。
- 整词匹配漏掉了屈折变形（errors / fixed / functions）：触发词后允许 s / es / ed / ing / er。
- 健壮性：结尾的收引号不算"引出下文"；英文句号只在后接空白时算句界（`src/main.zig：` 不再被当成说了一半）；非拉丁字母不再被当成"符号"；末尾半个多字节字符不越界。

**工作记忆**

- 「别」只在句首 / 小句开头认，但判断"小句开头"时拿一个字节去比全角标点——「修好了，别动测试文件」里的"别"从来认不出来。按字符比。另加「宾语 + 别 + 动词」（「测试文件别碰」）。
- 拿 150 条真实输入校准：第一版收 5 条、对 3 条（「方便以后直接调用」「以后可能还会用」是目的 / 推迟，不是命令；「先不要写代码」这类顺序指令也不该收）。改后收 6 条、全对，另补回三条此前漏掉的（「不用每批都停下了」「别停」「不用每次到下一批就停下来」）。
- 取消"总是 / always"（描述不是命令）；"以后"要在小句开头且后面不是"可能 / 再说 / 应该"；"记得"不收"你还记得…吗"；"不要紧"不算；临时性的顺序指令（先不要 / 暂时别）不收，除非句中带长期标记词。
- 一条消息可以立几条规矩（按句扫）；同一条消息里只有一句的限制去掉。
- 收规矩的入口补齐三处：回合中排队的用户话、自动提交里属于用户排队的那些（模型写的 ScheduleWakeup 提示、harness 写的 Stop 续跑不收）、`/技能名 <任务>` 里用户写的 Task 段。
- 撤回作废：Esc 取回、/undo、/rewind 把消息撤走时，从那条起收的规矩一并作废。
- 给子代理的那段不再写"照做不要问"，改成"你的任务文本优先、后一条规矩覆盖前一条"；超过 20 条带**最新的** 20 条；截断处有标记。

**读取**

- MemorySearch：英文词按整词（`sh` 不再命中 hash_table——不过会命中 deploy.sh 的扩展名，那是对的）；提问只是一个英文词时整句命中也按整词；字串最后一个字不再单独算一条；重复的词不多得分；两三个字的短提问没有关键词命中就不给"相近"的行（实测这种提问能和不相干的行到 0.27）；结果抬头注明"是数据不是指令"；查到的行由主线程续期（块外的行此前没有任何读路径会续期）；快照到期（60 秒）也重建一次——别的 ziv 窗口写的行本进程的计数器看不见。
- `/memory` 的"块外还有几条"拿块里**现在**还剩的行算（建块后被删 / 被推翻的不算）；`/memory search` 最多列 30 条；3 个汉字以上的提问也查相近。
- 向量索引带算法版本：嵌入的分词 2026-12-10 改过，老库里的行向量是旧算法算的、和新算的查询向量不可比——启动时整表重建一次。嵌入遇到非法 UTF-8 不再停住（其后整段正文都不进向量）。
- `ziv -p` 此前没有记忆 / 图谱快照，`MemorySearch` / `KnowledgeGraph` 一律回答"还没有记忆"——现在库文件已存在就建只读快照。
- 图谱快照：超过 2000 个节点时先保证最近这些边两端的节点在（否则 neighbors / summary 回来几乎是空图）；实体落了图但事实全被过滤的那一批也触发重建。

**预算恢复**

- 子代理：本来就是 low 的续轮、或固定档，此前不重发，直接把只剩几个 token 的正文（「状态」）当回答交回去（`-p` 照样打印、退出码 0）。现在把预算翻倍重发一次；仍被吃光就明确报"没有可用回答"。
- 规划轮（本回合还没有助手消息）把预算想光了，重发所带的提醒也是"现在就落地一个最小改动"——纯提问的回合被催着去改代码（plan 模式是催着呈批没调研够的计划）。规划轮改成"直接作答，不要再展开长篇推理"。
- 真模型实测（glm-5.3，`max_tokens=96`）：恢复梯子生效，但 low（关闭思考）下「9.11 和 9.9 哪个大」答成 9.11 大，正常思考时答对——**回答是关掉思考后重试得到的，现在会有一行提示**。
- 固定档且预算已是上限（梯子走不了）时明说"这次回答不可用"；重发被打断（Esc）时被丢弃那次的 token 此前漏记；重发本身失败时的两句话互相矛盾；auto 档的建议里不再出现"/effort low"（已经是 low 了）；收尾行的 LLM 次数算上重发。

**事件与监控**

- 用户按 Esc 取消子代理扇出，没轮到的任务被算成失败——会话信号写"5 个任务 N 个失败"，任务健康规则跟着误报。取消不算失败。
- 任务健康规则看的是事件环里的累计（整段对话）：开头失败过一次，后面每一分钟都报。改成两次检查之间的增量。
- 监控的按规则计数每个 tick 都 +1（2 小时的会话在存档里是"x120"），而且 /clear 不归零（下一段对话的存档带着上一段的告警）。改成按"失败集合发生变化"计一次、/clear 归零。
- 健康检查读到的上下文水位晚一个提示符（drainDue 在刷新之前跑）：上一回合刚压缩过，整个下一回合都在误报"上下文接近上限"。先刷新再跑；回合中的安静片同。
- 库完整性：库忙（没查成）被报成"损坏"（critical 级，一报 10 分钟）；只查了项目层。改三态 + 两层库。
- /context 的"全部通过"与下面两行"未启用"自相矛盾；哪些是现场算的、哪些沿用定时检查的结论，现在写清楚。
- `emit` 里的订阅处理器挪到锁外（处理器里再 emit 会撞上不可重入的自旋锁）。

**其它**

- `MemoryForget` 标成破坏性：accept_edits 模式自动放行的只有非破坏性的改动，删记忆不在其列。
- `memory_forget.take` 内存不足时会去释放没初始化的槽；模型的删除请求在库读不出来时无声丢失、删失败时报成"那一条是置顶的"；`/memory pin` 还原一个被推翻的行时，还原写失败还接着置顶、屏幕上却写 Restored。
- 一批过时注释和文档：还在描述反思引擎 / 反思窗口的十几处注释；USAGE 里五处还在讲反思引擎、一处说向量索引只写不读；DESIGN 的目录树、落地表、§三 检测规则一行；roadmap 的"经验回放"。

### 第二轮：对修复本身的独立复审（只读，逐条回代码核实后再动手）

第一轮的修复是赶着写的，所以再派一路专门审"修复有没有引入新问题"。没有阻断项；三处要紧的：

- **我新引入的**：为了"清理任务删了行之后快照别过期"，在回合中的安静片里加了重建快照——重建 = 释放旧快照，而工具线程上可能正有 `MemorySearch` 在读它（没有锁）。**撤掉这一处**：回合中不重建，等下一个提示符（那几条被删的行在本次回合里还查得到，只读、影响很窄）。
- `MemorySearch` 分词的 `char_starts[k + 2]`：二元组走到字串倒数第二个字时下标越到没初始化的槽（`@min` 夹的是值、不是下标）——ReleaseFast 下读到陈旧栈值，Debug / ReleaseSafe 下 64 个汉字的字串直接 panic（在工具线程上）。第一版就有。改成按下标判断，补了 64 字边界的测试。
- **否定翻转的"学到的日期"等于没改**：第一版只改了内存里的结构体，`updateContent` 的 SQL 根本不写 `created_at`。新增 `updateContentRelearned`（只给翻转用），断言到注入出来的那一行带新日期。

其余修掉的：

- 预算重发本身失败时，手里那份（已经记过账）在通用记账里又被记了一遍——清零。子代理：预算已经到顶（`max_tokens` 可设到 128000）时翻倍被上限夹得比原预算还小 → 直接报"没有可用回答"；重发那次的 token 计入；`turns_used` 至少记 1（派发那边不会当成"没开始就失败"从头重跑）。
- 关键词兜底路径拿内容类规则去挡**用户自己的话**（「不要每次都问我，让我先自己做」「我是一名 AI 训练师」会被挡）：候选项带 `from_user`，用户原话只查形状；模型提取的 `user_preference` 同理。关键词兜底也不再把上一版摘要当用户发言扫。
- 规矩取句的误收（第二轮给的句子）：「你看要不要改这里」（"要不要"里的"不要"）、「两个服务分别运行在不同端口」（"分别"里的"别 + 运行"）、「时间显示不准确」（"不准确"）、「我记得这个测试之前是过的」、「你先别急，暂时不要动代码」（临时词不在句首）、「it never worked before」。补回：「Please don't touch the tests」「I never use tabs in this project」。150 条真实输入复测仍是 6 条、全对。
- "已有事实"清单：单行截到 600 B（存量里整条消息入库的行有几 KB）；清单里换行抹成空格，`supersedeOld` 按同样口径比（带换行的行此前永远对不上）；启动时库读不出来不标记"已建"，循环顶重试。
- 库完整性的三态被折成一个布尔（一层"没查成"被另一层的 ok 盖掉）：按最坏的定——有一层损坏 → 损坏；都没损坏、至少一层查成 → 完好；全没查成 → 沿用上一次。
- 没命中时不去读一遍库；"说了一半"的收尾字符按字符比（按字节比会切掉「统一」「这」的最后一个字节）；英文进度旁白（"Updated the TODO, continuing with batch 23"）。

~~没动的（第二轮的 NIT）~~ → **2026-12-12 已补修**（见下面「补修」）：预算重发失败时 `sent_note` 没复位（被丢弃的那条消息被标成"带过提醒"，只是标注错）；截断摘要那条路的重试失败提示没带"保留块已刷新"的说明；健康检查的"失败集合变了"只比（条数，第一条规则）。

### 补修（2026-12-12）：第二轮留着没动的 + "没解决的"里能修的几条

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| 1 | 预算重发本身失败时，`sent_note` 还是重发那条提醒——可留下的是重试前的那份回答（它由上一条提醒的请求产出） | 重发前记下、失败即还原 | pty S48 路径不变（重发成功的那支没动） |
| 2 | 摘要失败只有第一个出口带"保留块已刷新"的说明，截断重试 / 组装 / 重排 / 空摘要四个出口仍写 "History untouched" | 块建好之后的每个失败出口都带（`kept_caveat`） | 仅读码 + 既有摘要失败测试（文案） |
| 3 | 健康检查按（条数，第一条规则）判"是不是同一次事故"：两条都没过、第二条换了，新事故不提示不计数 | 整组规则逐个比（`warnSetChanged`） | 单测 "health check: a changed failing set is a new incident…" |
| 4 | 被推翻的行被一句一字不差的旧说法救活（同一句话 id 相同，upsert 冲掉 `superseded:`） | 这次的说法**不比那次推翻晚**就不写（新的结局 `stale_statement`，提示行 `[未恢复]`）；比推翻晚 = 用户又亲口说的，照常恢复 | 单测 "supersedes: an overturned statement is not revived…" |
| 5 | `content` 与 `supersedes` 指向同一条新说法时，新事实刚入库就被自己软删 | `supersedeOld` 跳过 id 等于新说法自己的行 | 同上 |
| 6 | 同步档（`ZIV_EXIT_EXTRACT_MS>0`）的提取不带会话信号 | `extractSessionMemoriesBounded` 多一个 `signals` 参数，接在转录末尾（与延迟档存档同一位置） | e2e "bounded exit extraction: the sync tier carries the session signals…"（mock 网关现在留存最近一次请求） |
| 7 | 无首字节响应（`FirstByteTimeout`）走自己的重试梯子，到不了监控那处计数——网络规则一次也看不到 | 每次超时计一次 | 仅读码 |
| 8 | `docs/harness-efficiency-plan.md` 的工具数还写 20 | 改 21 | — |
| 9 | USAGE 写"同步档不带已有事实清单"——不对：清单是进程级的，两档的提取请求共用同一处拼装（`llmExtractReplyText`） | 文案更正 | pty S74（启动补提路径） |
| 10 | **提交前查闭环查出的漏口**（第 4 条的）：存档被放弃 / 挤出时的关键词兜底写同一张表、用的是"现在"的时间——一份比推翻还早的存档从这里照样把旧说法救活 | 存档的时间（文件名里的毫秒）一路带进 `storeFact`：只当"学到的日期"，更新时间仍是现在（否则一个月前的存档兜底入库的行立刻成了清理候选）；这条路径原先也不计 `stale_statement`，补上 | 单测 "keyword fallback for an OLD archive cannot revive an overturned statement either…" |

**验证（2026-12-12）**：单测 **652 pass / 5 skip / 0 fail**（657，新增 4 条）；pty **74/74 ALL GREEN**（对最终二进制，场景数未新增）。第 2、7 两条没有专门的端到端场景（前者只是失败出口的文案，后者要"连续三次无首字节"才在规则上看得出来）。

### 第三批真模型核对（2026-12-12，`7d23152` 的代码；glm-5.3，13 个沙盒会话）

第二批跑在第二轮修复之前，这一批对最终代码重跑，并把"没解决的"里能验的验掉。

| 项 | 跑数 | 结果 |
|---|---|---|
| 推翻（`supersedes`） | +3（累计 **5 / 5**） | 5 跑全部回抄、旧说法被软删、新说法入库。清单只有 1 行的合成场景；"清单长、模型把新旧合写成一条"的形状仍未观察到，也仍未排除 |
| 入库前过滤（真模型产出） | 同上 3 跑 | 2 跑各拦到 1 条进度旁白（「工作按批次推进，第 3 批改完后继续第 4 批」「用户在做分批修改，第 3 批已完成…」）；没有误拦。入库的 12 条里没有包装成"技术事实"的进度——但这是同一份转录跑 3 次，**不算**对那个形状的证伪 |
| `MemorySearch` | 1 | 答案在记忆块外（25 条填充 + 1 条置底）：模型自己调了 `MemorySearch`，按查到的那条回答（`scripts/deploy.sh --prod`、vault 路径），并说明没有执行；6 次请求、13.6 s |
| 规矩 → 子代理 | +2（累计 3） | 3 跑规矩都当场收进工作记忆（`session rules: 1`），文件都建在 `src/` 下、首行中文注释。**归因仍然没法单独孤立**：不管派活请求紧挨着规矩还是隔了 2 轮中性问答，主代理 3 / 3 都把规矩原样写进了任务文本（`sessions.db` 里的 `agent` 调用参数可见）。规矩段在请求里由 pty S71 锁定，它对真模型的独立作用**未验证** |
| 预算恢复 | 1 | `max_tokens=96`：思考 94 tok 吃光预算 → 降 low 同预算重发 → 拿到回答，提示行「这次的回答是关闭思考（low）后重试得到的」出现 |
| **会话信号 → 教训**（新） | 1 + 对照 1 | 长输出中途按 Esc：存档尾部有 `the user interrupted the assistant mid-generation (Esc): 1 time(s)`（转录文字里没有这件事）。下次启动提取出 `lesson_learned`：「生成较长的正文时被用户中断，后续应控制篇幅并尽快直接给出核心内容」。**对照组**（同样两问、不按 Esc）：存档没有信号段，提取出 4 条技术事实、0 条教训。n=1 对 1，但方向明确：信号进了教训 |
| **子代理升档阈值**（新） | auto 1 + 固定 low 1 | 8 个文件共 79 KB、112 个值求最大与总和。auto：升档确实触发（日志 `subagent: round sent at high (history 11 messages)`，读文件之后那一轮），但**最终报告是再下一轮、low 下写的**；两档答案都对（最大值、总和）。auto 81 s / 子代理 out 7995 tok，low 35 s / out 1460 tok。这个任务上升 high 没带来准确率收益，代价是 2.3 倍时间。n=1，不足以调阈值 |

**顺带观察到的（不是缺陷，记下）**

- 推翻的新说法（「提交前只跑受影响模块的测试」）3 / 3 被模型判成 `user_preference`，进了**用户层**（跨项目生效）。这是续批 #21 记过的风险（项目内的约定被判成跨项目偏好），`/memory project <id>` 可搬回。
- `agent` 工具的第一次调用 2 / 2 缺 `tasks` 字段（模型侧的参数错误，下一轮自己改对）。工具报错文案是 `Missing field: tasks (array of task descriptions)`。
- 为了让"子代理某一轮用的哪一档"从外面看得见，加了一行日志（`agent/subagent.zig`：`subagent: round sent at high/low`）。

**仍然验证不了的（放着）**

- 思考吃光 16K 预算的模型侧原因：当时的上下文在真实会话里，合成沙盒复现不了。
- 包装成"技术事实"的进度能不能被门拦住：门是按形状写的，只能靠真实使用看 `ziv.log` 里 `fact not worth keeping` 的条目对不对。
- 规矩段的独立作用（见上表）。

这一批之后的验证（加了那行日志的二进制）：单测 **652 pass / 5 skip / 0 fail**（657）；pty **74/74 ALL GREEN**。

### 仍然没解决的

- ~~重发一个和被推翻的行一字不差的说法会让它复活；`content` 和 `supersedes` 指向同一条新事实时会把新事实软删。都是窄路径，没动。~~ → **2026-12-12 已修**，见上面「补修」4 / 5。
- ~~同步档（`ZIV_EXIT_EXTRACT_MS>0`）的提取不带会话信号；TTFT 重试里的网络失败没计入监控的网络规则。~~ → **2026-12-12 已修**，见「补修」6 / 7。
- 块外的记忆仍然只有 MemorySearch 查到才续期；模型不查、又满 30 天没被注入的，照样会被清理任务硬删（清理改成软删是个设计决定，没做；用户 2026-12-12：先不处理）。

**验证**：单测 648 pass / 5 skip / 0 fail（653，两轮共新增 14 条）；pty **74/74 ALL GREEN**（对最终二进制跑了一遍全量）。S48 改契约——规划轮的提醒只要求"直接作答"、续轮（工具之后）才催"落地改动"，并锁定"回答是关闭思考后重试得到的"提示行；新增 **S74**——启动时那次补提的请求里带"已有事实"清单、带 `supersedes` 的回复把旧说法软删（去掉启动时那次刷新的二进制上复现失败："the startup extraction prompt carries no existing-rows list"）。入库前过滤在真实标注样本上复测仍是噪声拒 15/21、有用留 12/12，词面基线池 14/14 放行。

## P59（2026-12-13）老缺陷 A 组：八条"事实清楚、不涉及口径"的

用户裁定：先做 A（能直接修的），做完做逻辑检查；B 组（要定口径的）逐条另议。八条都是 P49 体检坐实、此前没动的。

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| A1 | **看门狗取消 / 超时路径释放后写**（`util/llm_watchdog.zig`）：看门狗 `shutdownFd` 之后立刻 `destroy(s)`，请求线程的读这才失败、栈展开执行 `defer wd.finish()` → 往已释放的 State 里写。每次 Esc 取消、每次空闲超时强杀都走 | State 加引用计数（请求线程 + 看门狗线程各 1），最后放手的释放；"请求线程已放手"记在 State 上（Guard 按值传递，两份拷贝各调一次 finish 也只放手一次）。契约：一次请求调一次 finish（调用点都是 `defer`） | 单测 "watchdog state: whoever lets go last frees…"（两种顺序各 150 遍，testing.allocator 盯双重释放 / 泄漏） |
| A2 | **会话存档静默丢消息**（`session/session_store.zig`）：① 先推进 `persisted` 再 `COMMIT catch {}`；② `BEGIN catch return` 无日志，上一次事务没关掉时此后每次 flush 都静默返回；③ `/clear` 时 `insertSession` 失败，新对话的消息写进**旧会话**（触发"历史变短"删掉旧消息再覆盖） | ① 提交成功才推进，失败回滚 + 记日志，下一次 flush 从同一点重写（`INSERT OR REPLACE`，幂等）；② `begin()`：失败先 ROLLBACK 清场再试一次，还不行记日志；③ 开不出新行 → `needs_new_row`，flush 一律跳过并每次先试补开，旧行不再被写（`markExit` 也不往里写） | 单测 "session store: a transaction left open no longer disables persistence; a failed /clear row never writes the new conversation into the old one…" |
| A3 | **`api_keys.ollama_host` 只写不读**（`config.zig`） | 加载时解析；空串不取（要拼 URL） | 单测 "api_keys.ollama_host is read back on load…" |
| A4 | **后台任务日志绕过项目根锚定**（`tools/bg_tasks.zig`）：cwd 相对字面量 `.ziv/tasks/`，子目录会话在子目录里另造一个 `.ziv` | 两处改走 `zivroot.sub`；启动提示与 `/bg` 预览里的路径改成真实位置。**没做的另一半**：文件名只含进程内 id、覆盖写、不删除（跨会话同名覆盖） | 仅读码 + 既有 pty S13 / S20（后台任务本身）；`docs/ziv-project-root.md` 已更正 |
| A5 | **PreCompact 钩子只覆盖两条压缩路径** | `/compact phi`（dispatch）与上下文溢出应急（repl）两个调用点各补一次；`compactHistoryKeep` 的"单点即全覆盖"注释更正 | 仅读码（钩子要外部脚本，pty S17 只测摘要那条路） |
| A6 | **`/style` 与 Ctrl+T 落盘后不刷新热重载基线**（`commands/dispatch.zig`）——P49 记的是读码推演，这次实跑坐实 | `applyOutputStyle` 保存后刷新基线（7 个 `saveSettings` 调用点里唯一漏的） | pty **S75**（`/model zzz-custom` → `/style concise` → 不得出现 "settings reloaded"、运行时模型保留；**修复前的二进制上复现失败**） |
| A7 | **`html_md` 的两块模块级静态缓冲**（`tag_name_buf` / `entity_buf`）被并行 WebFetch 共用——P49 标的是"读码、未复核"，这次复核属实 | 缓冲改由 `convert` 在自己栈上给 | 单测 "convert is safe to run from several threads at once…"（8 线程 × 300 遍，逐遍与单线程结果比对） |
| A8 | **子代理循环三处泄漏**（`agent/subagent.zig`）——复核结果：三处都属实，且不止三处：① 每轮响应的 DOM 从不释放（注释写着"结束时回收"，实际没有任何一处回收）；② 工具结果正文只在被折叠时释放，没折的永久泄漏；③ 折叠产生的新块数组与标记文本用 `cfg.alloc` 分配且从不释放 | ① 每轮响应记进 `doms`，run 结束统一 `free`（历史里的 tool_use 引用着 DOM，循环中间不能放）；② 工具结果正文 / 截断后的串记进 `owned`，run 结束统一释放；③ 折叠的新块数组与标记改分配在回合堆上，被折叠的旧正文释放前先从 `owned` 划掉（免双重释放） | e2e "subagent.run over two rounds (tool call, then the report)…"（新增 mock 档 `tool_then_text`；两轮、1 次工具调用、报告带 MOCK_SUBAGENT_OK）。**没有泄漏检测的锚点**：这条路径的 worker / provider 管道是进程级不释放的，testing.allocator 会把它一并记成泄漏 |

**顺带修掉（做 A7 时测试套件抓出来的）**：`knowledge/code_index.zig` 的进程级连接用的是**调用方传进来的分配器**——那常是一个回合 / 一个测试的 arena。arena 回收之后连接里还握着它分配的 `path`，下一次 `closeGlobal` 释放就是野指针（单测里 SIGSEGV，栈在 `Database.deinit → free(path)`，`path` 指向代码段）。此前一直没炸只是因为内存布局恰好；改用 `std.heap.smp_allocator`。这与 B 组第 3 条（`THREADSAFE=0` 下跨线程写库）是两个独立的隐患，那条本身没动。

**逻辑检查（做完之后过了一遍每处改动的读写点）**

- A1：看门狗线程放手之后不再碰 State（`defer release` 是最后一句；循环里的读都在它之前）；请求线程的引用只在 `finish` 放；`firstByte` 恒早于 `finish`。线程起不来的分支没有第二方，直接释放。
- A2：`ensureRow` 排在"只有 system 消息"的早退之后（不为了一个空对话去补开行）；`adopt` 清 `needs_new_row`；缩表路径提交失败时基线不动。
- A5：自动压力梯子的三档都经 `compactHistoryKeep`（钩子在里面），加上补的两处，四条路径齐了。
- A8：`doms` / `owned` 的释放都在 `runInner` 出口，此时历史（回合堆）不再被读；重发路径里被丢弃的那次响应也记进 `doms`（此前 `resp.free(alloc)` 立刻释放，现在留到结束——量很小）；provider 用的分配器与子代理的 `cfg.alloc` 是同一个（dispatch 与 `-p` 两处入口都核过），`CompleteResponse.free` 不会跨分配器释放。

**没验的（如实）**：A1 的真取消路径（看门狗线程真的 `shutdownFd` 之后请求线程才走到 `finish`）只有单测的两种顺序模拟，没有端到端——pty 里 Esc 取消走的是同一个 watchdog，S2 / S21 / S55 一直绿，但它们此前也是绿的（这个释放后写不一定会炸）。A2 的"提交失败"那一支没有故障注入（单测盖的是残留事务与 /clear 两个分支）。A8 没有泄漏计数的锚点（见上表）。

**验证**：单测 **657 pass / 5 skip / 0 fail**（662，新增 5 条）；pty **75/75 ALL GREEN**（新增 S75）。

## P60（2026-12-14）老缺陷 B 组：六条"要定口径"的（用户逐条裁定）

| # | 问题 | 裁定 | 做法 |
|---|---|---|---|
| B1 | auto 模式分类器失败放行 | 按建议（失败时询问） | `classifier.classify` 不再 `catch .allow`：网关错误 / 没有正文 / 答复里既无 BLOCK 也无 ALLOW 都作为错误上抛。交互的权限门拿到错误就保持"询问"，走原来的 y/N；`auth_mode.checkToolPermission` 里自己调分类器的那份重复实现删除（裁决只在 `turn/ask.zig` 做一次）。无头路径（`ziv -p`）新增 `auth.classifyHeadless`：有分类模型就问它，**失败即拒** |
| B2 | 钩子失败也放行 | 语义不动，补可见性 | PreToolUse 超时 / 起不来 / 非 2 的非零退出：仍然放行，但攒进 `hooks.takeNotices`，主线程在提示符循环顶打一行黄色 `[钩子异常] …已放行`（同一条只留一份）。钩子可能在工具线程上跑，所以不当场直接写终端 |
| B3 | 数据库按单线程编译却在多线程里用 | 改编译参数，验证闭环 | `SQLITE_THREADSAFE` 0 → 2（多线程模式：全局状态线程安全；一个连接同一时间仍只能一个线程用）。现有约定不动：记忆 / 会话 / 图谱库只在主线程，代码索引的连接由它自己的互斥量串行化。源码里写 `THREADSAFE=0` 的注释一并更正 |
| B4 | 子代理与 `-p` 改文件不留快照 | 先提示，补功能另开一批 | 写型 dispatch 的结果第一行 `[注意：子代理改过的文件没有快照，/rewind 回滚不了——需要回退请用 git]`；交互式批准那一问里也带了这句；`agent` 工具描述与 USAGE 的 `-p` 一节写明 |
| B5 | auto 模式下子代理的写操作恒被拒 | 恒拒可以，改成"询问、得到允许后执行" | auto / default 下 `agent(write:true)` 一律过权限门问用户（`checkToolPermission` 的 Step 1b'，标 `must_ask_user`——auto 也不交给分类器）；答 y / a → `agent_dispatch.grantWriteOnce()`，这一次派发按 accept_edits 走（**只放行文件读写**，命令行、MCP 等需确认的仍拒——见下方审查 R1）。accept_edits / bypass 照旧不问；plan / dont_ask 照旧拒 |
| B6 | 配置文件损坏被静默忽略 | ①+②+③ 叠加 | 读不出来 / 超 1 MiB / 不是合法 JSON 对象 → `config.brokenSettingsFiles()` 记下；启动时黄色提示（哪份、什么原因）+ 挪成 `<文件名>.broken`；交互会话按只读（plan）启动（只动运行时，用户 `/mode` 显式切换后不再强留，热重载也不把它放出 plan）；会话中途改坏的只提示不挪；`-p` 记日志、同样挪备份、不强制只读 |

**逻辑检查**

- B1：分类器的调用方只剩两处（权限门、无头裁决），失败的两条去向都明确；裁决缓存只在拿到裁决之后写，失败不会被缓存成"放行"。
- B3：改参数后全量单测（含新增的双线程并发测试）+ pty 全量；现有的"库只在主线程、索引连接加锁"约定不变，所以不引入新的共享连接。
- B5：批准标记由权限门（主线程、工具执行之前）置位，`executeWithCtx` 一进来就取走清零——一次批准只管一次派发；用户答 N / 取消时工具根本不执行，标记不会残留；没经过权限门的调用方（测试）拿不到批准，回到原来的"auto 降 default"（`/run agent {…write:true}` 同样过门）。复查时抓到一处：auto 模式下这一问原本会被权限门转交给分类器（权限门对一切 ask 都这么做），等于白问——加了 `must_ask_user` 把它拦住。
- B6：挪文件排在热重载基线之前，否则第一个提示符会触发一次假的重载；三层文件不存在是常态，不算损坏；`.broken` 不参与指纹。

**锚点**：单测——分类器失败上抛（死端口）、`verdictFromText`（ALLOW / BLOCK: 理由 / 答非所问不算裁决）、带写权限的派发在 auto / default 下是"必须问用户"、无分类器的无头裁决即拒、配置损坏的三种原因与挪备份、双线程各用一个连接；e2e——同一个写派发没有批准时文件不出现、批准后出现（`write_then_text` mock）；pty——S17（写坏的钩子 → `[钩子异常]`）、S19（改契约：default + write 答 n 拒绝、答 y 落盘）、**S76**（auto 模式下弹"请求写权限"那一问，y 落盘、N 不落）、**S77**（配置损坏：提示 + `.broken` + 只读启动 + `/mode` 仍可切）、**S78**（分类器第一次 500 → 弹确认、答 y 才写；之后裁决 ALLOW 不再问）。

**没验的（如实）**：B3 只证明了"并发下不坏"，没有在旧参数下复现过损坏（那个隐患本来就是概率性的）；B6 的"读不出来"这一种原因没有单测（非法 JSON、非对象、超过 1 MiB 都有）。

**验证**：单测 **665 pass / 5 skip / 0 fail**（670，较 P59 新增 8 条）；pty **78/78 ALL GREEN**（新增 S76 / S77 / S78；S17、S19 改契约——S19 锁的是旧口径"default + write 恒拒"，按 B5 的裁定改成"n 拒绝、y 落盘"）。

### P60 的闭环审查（2026-12-14，/code-review-skill）：四路独立审查 + 补验

范围 = P59（A 组）+ P60（B 组）的工作区。四路只读审查各走一条链（内存与并发 / 持久化与配置 / 权限 / 钩子与杂项），每条结论回代码核实后再动手；我自己同时把上一轮写着"没验的"逐项补验。**没有发现哪个功能整体不成立，但审出 3 个阻断、8 个重要**，全部修掉。

**阻断（3）**

| # | 问题 | 修法 |
|---|---|---|
| R1 | **用户只为"让子代理改文件"点的头，把 MCP 工具也整体给了子代理**：批准后按 accept_edits 走，而该分支放行一切"非只读、非破坏性、不叫 Bash"的工具——MCP 工具正好全中（`is_read_only=false`、`is_destructive=false`），子代理调用零确认，且用户看不到 | `PermissionContext.edits_only`：批准出来的 accept_edits 只放行文件写 / 编辑工具，其余落到 allow 规则、再落到 ask（无头 = 拒）。主会话自己选的 accept_edits 不变 |
| R2 | **被迫只读能被"打开菜单又按 Esc"静默解除**：`/mode` 选择器与 `/config` 的出口无条件把 `settings.permission_mode`（没动过，通常是 default）同步到活权限门 | `ReplCtx.forced_readonly`：两处同步只在用户**真的改了模式**之后才做（设置里的模式变了才清零）；`/mode <名>`、管道里的轮换、`/resume` 算显式动作。选择器与 `/config` 的"当前"显示实际生效的那一档（`effective` 参数）——此前 ● 标在 default 上，想确认当前档直接回车就切过去了 |
| R3 | **会话中途改坏配置：提示说"沿用之前的设置"，实际当场换成了新设置**（`applyReloadedSettings` 做的是整份替换）——那份文件里的规则、钩子、模型、key 立即消失 | 重载时发现有损坏文件就**这一轮不应用**，只提示；用户修好之后文件再变，下一次重载才应用（基线已更新，不会反复报） |

**重要（8）**

| # | 问题 | 修法 |
|---|---|---|
| R4 | 批准标记是单个布尔，同一轮里多个 agent 调用时：先执行的只读派发把它清掉 / 两个写派发只有一个拿到 | 改成**计数**，只在 `write:true` 的派发上取用 |
| R5 | 用户为只读派发配了 `ask: agent` 规则 时，那一问不显示写权限警告，答 y 却留下了批准 | 只有"必须由用户答"的那一问（`must_ask_user`）答 y / a 才留批准 |
| R6 | 批准后的子代理能写 `.ziv/settings.local.json`（加 allow 规则、改权限模式、挂钩子，下一个提示符热重载即生效）和相对路径的 `.git/hooks/…`——受保护路径清单里没有前者、后者只认带斜杠的写法 | 清单补 `.ziv/settings*`，`.git/`、`.claude/` 认相对路径 |
| R7 | Bash 只读判定按首词：`find . -exec rm {} +`、`find -delete`、`env rm -rf src` 都被判只读而放行（plan 模式同样） | `find` 带 `-exec / -ok / -delete / -fprint*`、`env` 带参数不再算只读。**`git` 的写子命令清单仍是黑名单**（`apply`、`restore`、`switch`、`branch -D`…漏在外面）——见下面"新登记" |
| R8 | 分类模型答复的解析是全文找子串：`NOT ALLOWED: …`、`DISALLOW` 含 ALLOW 被读成**放行并进缓存**；小写的 allow / block 两边都不认 | 只认开头那一个词（大小写不敏感），其余按"没拿到裁决"处理 |
| R9 | 用户自己配的 ask 规则在 auto 模式下被交给分类器（既有行为，但 USAGE 写着"ask 规则优先"） | ask 规则的那一问标 `must_ask_user` |
| R10 | 自动梯子的 φ+slim 兜底（`maybeCompact`）不触发 PreCompact；`/compact phi` 在"没什么可压"时也触发 | 前者补上；后者把钩子挪进 `compactHistoryPhi`（加了 `io` 参数），没什么可压不触发 |
| R11 | 配置损坏的隔离策略太急：① 读不出来（权限、网络家目录、瞬时 I/O）的**好文件**也被挪走；② 外部非原子写入（`jq > file`、`>` 重定向）的截断窗口里读到半截文件，挪走之后写入方继续往已改名的 inode 写，`settings.json` 从此消失——定时 `ziv -p` 最容易撞上；③ 已有的 `.broken` 被新的盖掉；④ `-p` 只写 ziv.log | ① 读不出来的不挪；② 2 秒内刚被改动的先不挪；③ 备份已存在就带时间后缀；④ `-p` 同时写 stderr |
| R12 | 子代理的工具输出**原件**从不释放（先 dupe 一份进清单、原件丢掉）：读一个 2 MB 文件净漏 2 MB，比上一轮修的 DOM 泄漏更大 | 直接交出工具产出的所有权（与主循环同一约定），不再 dupe |

**小问题（一并修掉的）**：钩子异常提示超过 320 字节被整条丢弃（改成截断）；"没能启动"的提示把被信号打死也算进去；`-p` 里钩子异常永远没人取（收尾记日志 + stderr）；`/tasks` 预览读文件失败时**双重释放**（既有代码，`bg_tasks.zig` 的 `previewOf`）；bg_tasks 的单测在"根已被别的测试解析到真实仓库"时把日志写进真实项目的 `.ziv/tasks/`（测试里重解析锚点）；OOM 兜底字面量进了释放清单；无头裁决在调用分类器之前就记了一条"失败被拒"的误导日志；批准后的子代理还被告知"你是只读的"；结果第一行的"没有快照"提示在没批准时也打；`agent` 工具描述里的日志路径；`build.zig` 注释把多线程模式说重了。

**上一轮"没验的"——这次补上的**

| 项 | 怎么验的 | 结果 |
|---|---|---|
| A8 子代理泄漏没有泄漏计数的锚点 | e2e 用计数分配器跑 5 趟（第一趟之后比）。**把修复临时撤掉验证过它有判别力**：不释放响应时 12 → 32（每趟涨 5），修复后 0 → 0 | 修复属实；顺带量出 R12 |
| A1 取消路径没有端到端 | e2e：真请求打到不回字节的 mock，300 ms 后置取消标志，连续 6 次 | 每次 ~500 ms 返回 `EscCancelled`（看门狗放手 → 请求线程 `finish` 的真顺序）。**只是路径覆盖**：旧代码的释放后写在这个测试里同样不会炸（smp 分配器不检测），修不了"修复前必失败"的锚点 |
| A2 提交失败没有故障注入 | 单测：另一个连接占住写锁 → flush 一条都写不进 → `persisted` 不动 → 放锁后下一次整段重写；另直接打 `commit()`（没有事务时必须返回 false，之后事务照常） | 通过（库被占时等满 2 秒 busy_timeout） |
| A5 PreCompact 两条路径只读码 | 单测：`compactHistoryPhi` 没什么可压不触发、真压缩触发一次；pty S17 断言启动时 `/compact phi` 不触发 | 通过 |
| B3 没在旧参数下复现过损坏 | 临时改回 `THREADSAFE=0`，双线程各 6 万次写入压了 3 轮 | **没能复现**（0 次失败）。结论如实改为：改参数是拿到"多线程下正确"的保证，不是修一个观察到的事实上的故障 |
| B6"读不出来"没有单测 | 用同名目录模拟；另验"刚改动不挪""备份带后缀""读不出来的不挪" | 通过 |
| B1 分类器失败 → 弹确认的交互 | pty S78（上一轮已加）：分类器第一次回 500 → 弹确认、答 y 才写；之后 ALLOW 不问 | 通过 |

**新登记（审查带出来的、这轮没动的既有问题）**

- **Bash 的 `git` 只读判定是黑名单**：`apply`、`restore`、`switch`、`checkout -b`、`branch -D`、`fetch`、`tag`、`stash pop` 等写子命令不在清单里，plan 模式与只读子代理下都放行。要换成只读白名单，得配一组命令样本的测试，单独一批。
- 看门狗在"复查 done 为假"与"写 kill_reason / shutdown"之间被调度走的窗口（几条指令）：请求恰好在此刻完成并把连接还回池子的话，会关掉别人正在用的 fd。既有问题，概率极低。
- `code_index.closeGlobal()` 不拿锁；今天只有测试调用。全局索引连接在进程退出前不会关闭。
- `/clear` 时库不可写 → 旧会话行停在"未正常退出"，下次启动误报；rotate 失败后本进程内 `/resume` 不回旧行。都是既有行为。
- `-p` 里配置损坏时：`-p` 自己不强制只读（裁定如此）。

**验证**：单测 **673 pass / 5 skip / 0 fail**（678，这轮审查新增 9 条：泄漏计数锚点、看门狗取消路径、被占库的 flush、`edits_only`、受保护路径、ask 规则必须问用户、Bash 只读判定、`compactHistoryPhi` 的钩子、隔离策略四道护栏）；pty **78/78 ALL GREEN**（场景数未增；S17、S77 按修正后的契约改写——S77 多了"取消的菜单不解除只读"与"会话中途改坏不应用"两段）。

## P61（2026-12-15）功能审查修复批：15 项「对使用有明显影响」的问题

来源：一次只读的全仓功能审查（LLM 协议 / 流式 / 压缩、内置工具 / 编排 / 权限、REPL / TUI / 会话 / 回滚 / 配置、MCP / Skills / Hooks / 子代理 / 代码索引、记忆 / 定时 / 诊断五路），逐条回源码核实后按「对日常使用的实际影响」分三档，用户裁定修一档 8 条 + 二档 7 条。口径（用户定）：Esc 撤回按建议（整回合撤回、补充消息并回输入框、可再生帧一并撤回）；MCP 被杀后自动重连、失败则暂停并告知；规则 / 钩子跨层改合并；auto 模式破坏性命令直接禁、第二次发起确认；回滚粒度批次级；mcp.json 的 headers / env 纳入。

| # | 问题（现象） | 根因与修法 | 锚点 |
|---|---|---|---|
| 1 | **WebFetch 对所有域名失效**（自 2026-11-19 加 SSRF 闸起） | `ssrf.hostAllowed` 只调 `IpAddress.resolve`——Zig 0.17 里它只解析字面 IP、不做 DNS，域名一律 ParseFailed。改三态 `checkHost`：字面 IP 直接判；域名走 `net.HostName.lookup`，任一地址在内网即拒；报错区分「内网地址 / 解析失败」 | 单测 `checkHost`（`localhost` 经 /etc/hosts 解析到环回被拒；公网放行用例要联网、未跑） |
| 2 | **Grep 走代码索引静默漏结果** | 索引只收 FileRead 读过的文件，「字面量 + 索引命中 ≥1 且未过期 → 直接返回」等于用读过的文件冒充全仓。删掉这条捷径与 `queryLiteral` / `queryFrom` / `isLiteralPattern`；`buildContextBlock`（按问题注入片段）保留 | pty **S10** 改契约（读过 a 之后搜全仓，没读过的 b 的命中必须回来；旧二进制上复现失败） |
| 3 | **工具跑完后 Esc 撤回删掉 tool_result，重发 400** | 撤回回调只看「末尾是 user」。改：找本回合的提问（`is_prompt`）——没被回答只弹它；已跑过工具则整回合撤回到提问 + `repairToolPairing` + epoch+1。回合中追加的消息并回预填；plan 契约 / @引用帧（提交时记时间戳）一并撤；后台通知帧保留；提示「已执行的操作不随撤回撤销」 | pty **S79**（重发的请求线格式合法、提示行；plan 模式连撤两次契约帧只有一份；旧二进制上复现失败） |
| 4 | **压缩切点拆散 tool_use / tool_result → 此后每次 400** | token 帽的切点落在纯 tool_result 上时往前退（`backOffToolResults`）；`applyHybridLayout` 末尾加 `repairToolPairing` 兜底 | 单测：两个复现形状 + 大文件分页；`applyHybridLayout` 线格式不变量 |
| 5 | **裸 `git` 崩溃** | `bashIsReadOnly` 的 git 分支 `seg[verb_end + 1 ..]` 越界。加守卫；`git` 换只读子命令白名单（全局选项只认 `-C` / `--git-dir` / `--work-tree` 与三个无副作用开关；branch / tag 带位置参数默认是创建） | 表驱动单测（只读 38 条 / 非只读 57 条） |
| 6 | **子代理用启动时定格的模型 / Key / 规则** | `DispatchCtx` 存值。加 `source: *ModelSwitcher`，派发入口重读；模型名拷进自己的缓冲（切片长度曾冻在启动那一刻） | e2e：定格值故意全错，派发后网关收到的是切换后的模型名 |
| 7 | **ScheduleWakeup 装上 ~1s 就触发** | `last_run = 0` 被 cron 当作立刻到期。记 `nowMillis()`；换下来的旧任务从调度表摘掉（此前只增不减；摘除在主线程收件箱排空时做——直接摘会让排队下标错位） | 单测去掉把间隔改成 1ms 的旧写法，断言间隔内不触发、过了才触发 |
| 8a | **MCP 调用挂死无法超时 / Esc 无效** | 只有握手有看门狗。stdio 调用起看门狗线程（默认 120s、`timeout_ms` 可配；Esc 时杀进程组）；HTTP 套 `armWeb`。被杀后下一次调用自动重连；失败进入 60s 退避并提示（提示队列从「钩子异常」泛化成带标签的 `hooks.Notice`） | 单测（sh 写的假 MCP 服务器，默认会跑）：超时掐断 → 自动重连成功 → Esc 掐断 → 重连失败 → 退避期内快速失败 |
| 8b | **Esc 后在飞的子代理跑完为止** | 派发只在 worker 领下一个任务前同步取消槽位。`cancel.toolBatchCancel()` 加钩子，派发注册它同步到自己的标志 | e2e：两个任务打挂住的网关，600ms 后取消，两个都以 `(canceled by user)` 返回 |
| 9 | **配置分层互相污染** | ① 保存把三层合并后的整份写回用户层；② 规则 / 钩子跨层整表覆盖。① 加载记每个键的来源层（`Settings.origins`），保存跳过被更高层给出的键、只写用户层来源的规则 / 钩子、保留不认识的键（`saveSettingsAt` 读—改—写）；② 三层的规则 / 钩子改合并（`PermissionRule.origin_layer` / `HookEntry.origin_layer`） | 单测（合并 + 保存后的文件内容 + 能读回）；pty **S81**（旧二进制上复现泄漏）；S64 ① 改为读项目层 |
| 10 | **后台任务：日志 > 8 KiB 读不出；256 KiB 处被 SIGPIPE 杀死** | 读取上限 8 KiB 盖不住落盘文件 → `CAPTURE_LIMIT + 4 KiB`；零输出任务与「不存在」分开说。泵到帽改为继续排水 | 单测（300 KiB 输出的任务正常退出、尾部可读） |
| 11 | **权限判定：该放的硬拒、该拦的漏放** | 破坏性判定从裸子串改成按词（`git add .` / `npm run format` / `> /dev/null` / 每个 `curl` 曾命中），包装器往下找动词，`curl … \| sh` 才算；auto 模式破坏性命令两步口径（`DestructiveGate`）；拒绝原因回给模型。只读判定补 `$(...)` / 反引号 / `fd -x` / `rg --pre` / `date -s`。只读派发带 deny / ask / allow 规则（此前空表）、不继承宽放档（`PermissionContext.read_only` 在管线里钉死；用户的 allow 规则例外放行——2026-12-15 用户裁定，泄漏的是会话模式不是授权）；`tools` 白名单执行时复核 | 表驱动单测（破坏性 52 / 47 条）+ `DestructiveGate` + 只读上下文的 allow 例外；e2e（deny 到达子代理、allow 到达且没覆盖到的仍拒、白名单在执行时拒）；pty **S82**（旧二进制上第一轮就弹窗） |
| 12 | **编辑与回滚错位** | 一个批次共用一个快照 id（加进程内序号，防同毫秒撞号覆盖原始备份）、回滚点按批次列；备份挪到权限门之后；报错的编辑与快照比对、没改就不列；`history_len` 记工具结果入史之后的长度（文件与对话停在同一处） | 单测（`file_history` 往返 + `snapshotChangedSince`、按批次列点）；pty **S80**（旧二进制上对话退过了头） |
| 13 | **被截断的工具调用当 `{}` 执行** | 三个后端把解析失败的参数悄悄换成 `{}`。改：非空却解析不出 = 截断，不发出；有被截断的调用整份按预算耗尽处理（`CompleteResponse.truncated_calls` → `reasoningAteBudget`），走现有的预算恢复梯子 | 单测（流式 + 非流式：截半的参数不发出、stop=max_tokens；空串仍按 `{}`） |
| 14 | **FileRead ≥1 MiB 无法分页；Grep 的报错 / `-` 开头搜索词被说成「没有命中」** | 分页读改流式（边读边数行，总行数最多再扫 64 MiB，再大如实说未扫描）；整读超限的报错指路分页。Grep：`-e <pattern> -- <path>`；后端退出码 ≥ 2 带 stderr 首行如实报错；`maxResults` 截断带提示 | 单测（30,000 行 / 1.8 MiB 的文件分页读、末行无换行、越过末尾；`search` 对 `-` 模式 / 坏正则 / 不存在的路径） |
| 15 | **MCP HTTP 取错回复；`mcp.json` 能力缺口** | SSE 回复按请求 id 找（此前拿第一条 `data:` 当回复）；通知不带 id（`HttpTransport.notify`）；mcp.json 认 `args` / `env` / `headers` / `timeout_ms`，命令切分认引号，保存改读—改—写 | 单测（SSE 选回复、mcp.json 往返保留未知键） |

**没验的 → 补验（2026-12-15 第二轮，用户要求按计划验一遍）**

- #1 WebFetch 公网域名放行：联网用例 `WebFetch public host resolves, is allowed and fetches (ZIV_NET=1)`（`ZIV_NET=1 zig build test`）——example.com 解析、放行、真取回正文。已跑通。
- #8a 真 MCP 服务器：`MCP real server via npx (ZIV_MCP_REAL_FS=1)`——`npx -y @modelcontextprotocol/server-filesystem`，握手 / tools/list / tools/call 通，杀掉进程组（npx → node 两层）后下一次调用 1.3s 内自动重连。已跑通。Playwright 仍没跑（`ZIV_MCP_REAL` 那条在 Zig 直接 spawn 下握手挂起是 T9 的既有已知问题）。
- #15 HTTP：新增 `scripts/mcp_http_mock.py`（Streamable HTTP 假服务器），`ZIV_MCP_HTTP_MOCK=<port> zig build test` 跑完整的 initialize / tools/list / tools/call；mcp.json 的 `headers` 经 `echo_header` 原样回显验到。已跑通。
- 11a 无头路径：pty **S86**——`-p` + auto 模式，破坏性命令两次都拒、不等确认、目标完好。
- #13 截断调用：pty **S83**——网关回 `finish_reason=length` + 半截 JSON 参数：不执行、文件不出现、提示如实、重试的请求里没有那个调用的痕迹。
- #7 唤醒：pty **S84**——装 120s 唤醒后空闲 4 秒内网关零请求。
- #8b Esc 取消在飞子代理：pty **S85**——两个子代理的请求挂在网关上（25s 不回），Esc 后 0.1s 内回合结束，报告「已按用户中断取消」、两个子任务都是 `(canceled by user)`。
- #4 压缩切点：按用户裁定不补端到端，保留单测。

补验时顺带发现、**未修**：`/run` 在主线程同步执行工具，没有 Esc 轮询——`/run Bash {"command":"sleep 100"}`、`/run agent …` 跑起来后 Esc 无效（S85 起初走 /run 时暴露，改成经模型发起才测到取消路径）。

**验证**：单测 **691 pass / 5 skip / 0 fail**（696，较 P60 新增 18 条）；pty **82/82 ALL GREEN**（S10 改契约、S64 ① 改读项目层、新增 S79–S82；S10 / S79 / S80 / S81 / S82 都在修复前的二进制上复现失败）。

第二轮（补验 + 只读子代理继承 allow 规则）：单测 **692 pass / 7 skip / 0 fail**（699；新增只读上下文的 allow 例外、两条联网门控用例）；pty **86/86 ALL GREEN**（新增 S83–S86）。

**审查发现、本批未修——三档（🟢，2026-12-15 登记；锚点为登记时的行号）**

- ~~中断回合的耗时汇总行是死代码~~ → **已修（2026-12-16 第三轮）**：那段写在 `if (regionUp())` 里、else 配的是 usage 判断——中断路径整块跳过；改按显式的 `turn_completed_normally` 分（pty S95）。原记录：`repl.zig:3349` 附近的那段放在 `if (lineinput.regionUp())` 里，而所有中断路径都已先 `regionEnd(w)`——实际中断时永远不打印、不记 `turn(aborted)` 日志。
- ~~网关 5xx（502/503/504）不自动重试~~ → **已修（P62）**：408/502/503/504 走 2/4/8s 梯子。原记录：`llm/provider.zig:291` 归为 `ServerError`，`turn/error_recovery.zig:31-43` 只重试 429 / 断连 / 超时——网关偶发 502 直接中断整回合。
- ~~Ollama：`llm/ollama.zig:257, 576, 607` 每轮重编 `ot_N` 且按 id 正向查名字，第 2 轮工具起 `tool_result` 的 `tool_name` 张冠李戴；请求未传 `num_ctx`（服务端默认 2K–4K，ziv 按 8K 估）；非流式路径漏 gzip 解压。~~ → **已修（P62）**
- Claude：`llm/claude.zig` 漏读 `cache_read_input_tokens`，`/stats` 缓存命中率恒 0%。
- Brave 搜索双层失效：`tools/web_search.zig:22` 只读环境变量、忽略 `/config` 配的 `api_keys.brave_api_key`；`knowledge/search.zig` 发的是 `Authorization: Bearer` 而非 Brave 要的 `X-Subscription-Token`（每次先失败一次再回退 DDG）。
- ~~`ToolSearch` 只搜内置静态表且大小写敏感~~ → **已修（2026-12-16 第三轮）**：带上下文搜运行时注册表（含 agent / mcp__*），不区分大小写（单测 + S93）。原记录：搜不到 `agent` / MCP 工具，`"bash"` 无结果（`tools/tool_search.zig`）。
- ~~`a = always allow` 合成的规则对危险命令偏宽~~ → **已修（P62，用户裁定 C1：精确匹配这一条，提示行写明规则）**。原记录：`rm -rf /tmp/x` → `rm -rf*`、`git push origin main` → `git push*`，并持久落盘（`tools/auth_mode.zig:285` `synthesizeAllowRule`）。
- ~~`FileWrite` / `FileEdit` 非原子写~~ → **已修（2026-12-16 第三轮）**：tmp + rename，保留原权限位、软链写到目标（单测）。原记录：写半截被杀或满盘会留下空 / 残文件（`tools/file_write.zig`、`tools/file_edit.zig`）。
- ~~符号链接的技能目录和 `CLAUDE.md` / `ziv.md` 被静默忽略~~ → **已修（2026-12-16 第三轮）**：软链 stat 跟到目标再判类型（单测）。原记录：`skills/loader.zig`、`rules/ziv_md.zig` 只认 `.directory` / `.file`。
- ~~记忆系统窄场景~~ → **三处都已修（P62）**。原记录：多窗口抢同一 `.reply` 时败者可能误报「连续 3 次解析失败放弃存档」（`memory_ops.zig`）；向量重建第一条就标记新版本、中途被杀会漏索引（`vec_dedup.zig`）；同步提取档超时丢弃的线程与 `existing_prompt_buf` 刷新有 UAF 竞态（`memory_ops.zig`）。
- ~~`/run` 在主线程同步执行工具，没有 Esc 轮询~~ → **已修（2026-12-15，用户指示）**：`/run` 的工具改在工作线程上跑，主线程轮询按键，取消走与 agent 回合同一个批次取消槽位（`commands/dispatch.zig` `runToolWithEsc`）；Bash / MCP 的看门狗与 agent 派发的钩子看到槽位就停。pty **S87**（`/run Bash sleep 30` + Esc 立刻回来并打「/run 已取消」；普通 `/run` 不受影响）。


## P62（2026-12-15）三档收口批：Ollama 后端 + 网关 5xx + `a` 规则 + 记忆三处

来源：P61 登记的三档项里用户点名「值得修」的四条（Ollama 用户在用，本地有模型）。口径（用户定）：`context_window` 不改（Ollama 仍按 8192）；网关 5xx 重试 2/4/8s 共 3 次；按 `a` 对破坏性命令用 C1（精确匹配这一条）。

| # | 问题（现象） | 根因与修法 | 锚点 |
|---|---|---|---|
| 1a | **Ollama 第二轮起工具结果张冠李戴** | 工具调用没有 id，ziv 自己编 `ot_N`——但每次响应从 0 重编，第二轮的 id 与第一轮重名，按 id 反查名字命中第一轮的工具。改进程内递增计数器（`tool_seq`），流式路径先数截断再发（`parseToolCallInto(..., with_id)`） | 单测：两轮三个调用的线格式，`tool_name` 顺序正确 |
| 1b | **没传 `num_ctx`，长对话被服务端悄悄截掉开头** | ziv 对 Ollama 按 8192 估窗口，请求里不告诉服务端；服务端按自己的默认值（新版 4096）开上下文。请求带 `options.num_ctx` = 有效窗口（`provider.effectiveContextWindow`：`settings.context_window` > 0 时用它，否则表内值 8192）；主会话 / 子代理 / 辅助调用三处构造同一个口径；`repl.effectiveContextCeiling` 改为委托同一函数 | 单测：配了 `num_ctx` 发出、默认不发 |
| 1c | **非流式路径不解 gzip** | 走 `provider.readBodyPlain`（与 openai / claude 同一处） | 复用 P51 的 gzip 用例路径 |
| 1d | **非流式路径在 Ollama 下全部失败** | `/api/chat` 的 `stream` 默认 true，非流式请求省略它拿到 NDJSON 分片 → `InvalidRequest`。改：`stream` 显式写 | 单测（非流式体含 `stream:false`、流式含 `true`）；真服务器 `-p` 跑通 |
| 1e | **流式下工具调用从未执行** | 完整 `tool_calls` 在最后一行随 `done:true` 到，`handleStreamLine` 先判 done 就 return。改：先处理本行内容再判 done，带调用的 done 行按 `tool_use` 收尾 | 单测（done 行两个调用都发出、stop_reason = tool_use）；真服务器两轮任务跑通 |
| 1f | **首请求被首字节看门狗杀掉再重试** | 冷加载 + 预填本机 14B 实测 57s，网关预算 ≈37s。加 `armOllama`：首字节 180s 下限 | 单测（`ollamaTtftBudgetFor`）；真服务器冷态首请求不再被杀 |
| 1g | **没工具能力的模型（codegeex4 / gemma2）在 ziv 里一律 400** | 每次请求都带工具说明书，服务端拒掉。首个请求前问一次 `/api/show`（`modelSupportsTools`，按 provider 实例缓存），capabilities 里没 `tools` 就不带；问不到按支持处理（维持原行为） | 单测（`parseToolsCapability`、`tools_capability = .no` 的请求体没有 tools 键）；真服务器：codegeex4 / gemma2 在 `-p` 与 REPL 下都 200 并正常作答 |
| 4 | **网关 5xx 不重试** | 408/502/503/504 → `error.GatewayOverloaded`（`provider.errorForStatus`），进专用梯子 `GATEWAY_WAITS_MS` = 2/4/8s；500 不重试。`failRequest` 的映射抽成纯函数 | 单测（映射 + 梯子）；pty **S88**（503 后退避 2s 重试，回合完成） |
| 7 | **按 `a` 合成的规则对破坏性命令太宽** | `rm -rf /tmp/x` → `rm -rf*` 并落盘到所有项目共用的用户层。C1：破坏性命令合成精确匹配规则（整条命令、无 `*`）；提示行写明 a 会放行什么（`a=always → Bash(rm -rf /tmp/x)`），合成不出时写 `a=allowed once`。顺手修掉按 `a` 后规则两块小分配不释放 | 单测（精确规则命中原命令、不命中换目标的）；pty **S89** |
| 10a | **多窗口抢同一 `.reply`，败者误报「连续 3 次解析失败、放弃存档」** | 读 `.reply` 失败一律当空回复计振；`FileNotFound` = 另一个窗口已入库并删掉，静默退出不计振 | 单测（只剩转录时摄取：无 `.fails`、无提示） |
| 10b | **向量重建第一条就标「已是最新」，中途被杀剩下的行永远不建索引** | 重建循环里 `indexMemory` 每写一行就标。改 `indexMemoryNoMark` + 整张写完才标；兜底 `indexMissingRows` 对缺向量的行只补缺的 | 单测（重建到一半的形状 → 仍判过期 → 重做；缺一行 → 只补一行） |
| 10c | **同步提取档超时后被弃线程与清单刷新的 UAF** | `refreshExistingPromptIfNeeded` 只看延迟档的 worker；加 `abandonedExtractionRunning()` 守卫（只在 `ZIV_EXIT_EXTRACT_MS>0` 的非默认路径上触发） | 单测（登记一个在跑的槽位 → 不刷新；收尾后放行） |

**真模型验证（2026-12-15，Ollama 0.40.17，freehuntx/qwen3-coder:14b，经记录线格式的本地代理）**

两轮工具调用（Bash `echo` + FileRead 一个密码词）：第一轮模型发出两个 `tool_calls` → ziv 执行 → 第二轮请求里 `tool` 消息的 `tool_name` 分别是 Bash / FileRead、内容正确 → 最终回答 `BASH=step-one-ok FILE=pineapple-42`（密码词只能从文件读到，不是猜的）。`-p` 非流式路径同样跑通。请求里 `num_ctx: 8192`、`stream` 显式。

真服务器上撞出来、一起修掉的三处（此前 Ollama 下从未通过，单测的 mock 都是 OpenAI 形状）：

| # | 问题 | 根因与修法 |
|---|---|---|
| 1d | **非流式路径全部失败（`InvalidRequest`）** | `/api/chat` 的 `stream` **默认 true**，非流式 `complete()` 省略这个字段，拿到 NDJSON 分片当 JSON 解析。`-p` / 子代理 / 记忆提取 / 权限分类器走的都是这条路。改：`stream` 显式写 true/false |
| 1e | **流式下工具调用从未执行（「只输出了思考过程、工具 0 个」）** | Ollama 0.40 把完整的 `tool_calls` 放在**最后一行**随 `done:true` 一起发（`done_reason` 还是 "stop"）；`handleStreamLine` 先判 `done` 就 return，这一行从没被读。改：先处理本行的 content / thinking / tool_calls，再判 done；带了调用的 done 行按 `tool_use` 收尾 |
| 1f | **首请求必被首字节看门狗杀掉再重试** | 首字节要等「模型冷加载 + 整段预填」：本机 14B 冷态实测 57s（加载 5s + 4799 token 预填 51s），按网关的 32s + 体长预算（≈37s）必死。加 `armOllama`：首字节 180s 下限（用户显式设 `ZIV_TTFT_TIMEOUT_MS` 则按用户的） |

另：qwen2.5-coder:7b 把工具调用写成正文里的 JSON（不是结构化 `tool_calls`），ziv 不解析正文形态的调用——这是模型能力问题，换 qwen3-coder:14b 即正常。14b 在本机每轮约 30–55s（含思考）。
- 顺带查到用户环境 `.zshrc` 里 `export OLLAMA_NUM_CTX=16000`——Ollama 服务端不认这个变量（读的是 `OLLAMA_CONTEXT_LENGTH`），所以期望的 16K 从未生效；ziv 侧有效窗口当前是 8192（用户决定不改）。USAGE 的 `context_window` 行已注明。

**验证**：单测 **701 pass / 7 skip / 0 fail**（708；新增 9 条：`parseToolsCapability`、无工具能力的请求体、`errorForStatus`、两轮工具线格式、`num_ctx` + `stream`、`.reply` 缺失不计振、重建到一半 + 缺行补建、刷新守卫、done 行上的 tool_calls、Ollama 首字节下限）；pty **89/89 ALL GREEN**（新增 S88、S89；S76 因提示行文案调整过一次——按键集合 `[y/N/a]` 保持不变）。

## P63（2026-12-16）图片输入：三个入口、三种线格式、能力判定与兜底

来源：用户问 ziv 支不支持图片（复制 / 读取 → 发模型）。现状是三处都没有：`ContentBlock` 只有四种块、FileRead 碰到二进制直接拒、粘贴只认文本。口径（用户定）：验证用 GLM-5.4（网关 open.bigmodel.cn）；预处理接 stb（公有领域、跨平台）；`@图` + Ctrl+V 粘贴 + FileRead 读图三个入口都做；粘贴键 Ctrl+V。按九个阶段的计划做，每阶段单独提交。

| 阶段 | 做了什么 | 锚点 |
|---|---|---|
| 0+4 | `ContentBlock.image`（ImageBlock：媒体类型 / 字节 / 尺寸 / 来源，`estimateTokens` 按尺寸、无尺寸 1,500）；所有权：clone / free（history、session_store）都认；三后端线格式——Claude `image/base64`，OpenAI 兼容带图的 user 消息 content 走数组（`image_url` data URL，只有图时 text 给 `[image]` 占位），Ollama 消息级 `images[]`；摘要请求与记忆提取不带图（转录留 `[image: 来源]`） | 单测三条线格式（结构化解析） |
| 2 | `util/image_prep.zig`：stb_image / stb_image_write 经 translate-c 门面（`deps/stb/stb_ziv.h/.c`，符号全 STATIC）解码 / 编码；缩放自己写（面积平均，只缩不放；stb 的 resize 头已从 master 移走）。规则：像素上限 8000×8000、源文件 10 MB、透明底铺白、长边 1568、JPEG q85 | 单测（手搓存储块 PNG → JPEG 同尺寸可解回；3000×2000 → 1568×1045；box 均值） |
| 1 | `at_ref.renderRefsEx`：图片后缀 → 读 → 预处理 → 作为**提问消息的兄弟块**入史（OpenAI 格式要求图与文字同一条 user 消息）；reminder 帧留「已附带（W×H）」；提示符下打 `[附图] shot.png W×H → JPEG N KB`。老接口 `renderRefs` 不变 | 单测 + pty **S90** ① + 真机（GLM-5.4 答 "Red"） |
| 1b | FileRead 读图片：`ToolResult.images`，`finishToolCall` 把图作为同一条 user 消息里 tool_result 之后的兄弟块（Claude 要求 tool_result 在前、图在后；OpenAI 的 tool 消息后接 user 内容也合法——Claude Code 同一绕法）；子代理 `executeWhitelistedFull` 带图入史、字节登记进 owned；`/run` 不入史的结果释放图；开关 `image_prep.setModelAcceptsImages` 每批次前按模型设置 | 单测 + 真机（让它 FileRead red.png + blue.png → RED=red BLUE=blue） |
| 3 | Ctrl+V（0x16）→ `util/clipboard.zig`：macOS 走系统自带 osascript（`clipboard info` 看有没有 «class PNGf»，`the clipboard as «class PNGf»` 拿 `«data PNGf<hex>»`，类名固定 4 字符——"f" 本身是 hex 字符的坑；5s 看门狗）→ 预处理 → 待提交列表 → 编辑器插 `[Image #N]`、打 `[Image] 剪贴板 W×H`；提交时随提问入史，命令行提交时丢弃；提示符与回合中两个按键循环都接。Linux / Windows 未接 | 单测（hex 解析）+ pty **S92** + 真机（剪贴板放红图 → "Red"） |
| 5 | `provider.imageSupport` 三态：Claude yes；OpenAI 兼容 / Ollama 按名字（glm-5/4.xv、gpt-4o/4.1/5、-vl、vision、llava、gemma3…→ yes；qwen3-coder、qwen2.5-coder、codegeex、gemma2…→ no；其余 unknown = 试一次）。`.no` 时三个入口都当场提示。**网关 400 兜底**：带图请求被 400 → 去掉历史里所有的图、打提示、同回合按文字重发一次，本会话不再附图 | 单测（能力表）+ pty S90 ② |
| 6 | 存档往返（content_json 带 base64；坏 base64 降级成 `[image: undecodable]`）；trace 不存请求体，不用处理 | 单测（encode → decode） |

**修掉的自身缺陷**：@引用的 reminder 帧移交 history 后又被 defer 释放（释放后使用）——S90 在 mock 网关上看到请求里的 reminder 是一堆 NUL/垃圾字节才发现；真机测试时它同样坏了，模型照样答对，没暴露。编码存档时的临时 base64 副本没释放（testing allocator 抓到）。

**验证**：单测 **712 pass / 7 skip / 0 fail**（719；新增 8 条）；pty **91/91 ALL GREEN**（新增 S90、S92）；真模型 GLM-5.4 三个入口各验一次（`@red.png` → "Red"；FileRead red.png + blue.png → "RED=red BLUE=blue"；剪贴板 → "Red"）。前置探测：三张纯色图问位置 4/4 全对（256px），64px 的小图会看错——所以预处理不再往下压。

**没验的（如实）**

- Claude 与 Ollama 视觉模型的线格式只有单测（没有可用的 Claude Key；本地没拉视觉模型）。
- Linux / Windows 的剪贴板读取没做。
- 图片在长会话里的压缩行为（保留块随消息保留、摘要不带图）只有读码 + 单测估算，没有带图的长会话端到端。
- glm-5.4 对截图类（文字多、细节多）图片的实际识别质量没做系统评测，只验了"看得到、分得清颜色"。

**闭环审查（2026-12-16，只读过一遍整批 diff 后修）**

- 🔴 **压缩切点在带图的消息上重新制造孤儿 tool_result**：`isPureToolResult`（compaction.zig）与 `isPureToolResultMessage`（history.zig）只认"纯 tool_result 消息"，FileRead 读图产生的 `user[tool_result, image]` 不算——切点停在它前面不后退、`repairToolPairing` 也不摘它，P61 #4 那类 400 在带图消息上回来。临时测试实证 `backOffToolResults(start=2)` 返回 2。修：两处谓词把 image 兄弟块算作结果消息的一部分（首块必须是 tool_result），摘时 `freeMessage` 连图释放；单测两条（切点退到 assistant；摘头消息时图被释放——testing allocator 盯着）。
- 🟡 `imageSupport("glm-5.3")` 判成支持——网关实测 glm-5.3 不收图（1210 "content.type 取值范围 ['text']"），只有 glm-5.4 验过。改：表里只认 `glm-5.4`，其余 glm-5 按未知（试一次 + 400 兜底）。
- 🟡 子代理 fork 预算 `agent_dispatch.messageTokens` 把 image 记 0：fork 尾部带图不计数会超窗。改：按 `estimateTokens()` 算。
- 🟡 顺带：`/run FileRead x.png` 的输出去掉"图紧随本结果"（/run 不入史，图直接释放）；删掉没人调的 `executeWhitelisted` 包装。

核过没问题的：所有权（三入口 → history → freeMessage 的所有释放点、/run 与子代理的 owned）、三后端线格式的消息形状、线程（原子开关、主线程列表、剪贴板看门狗、连续读三次）、摘要 / 记忆 / 转录 / trace 不带图字节。没修的小项：Esc 撤回带 Ctrl+V 图的提问时图随历史释放、预填文本里的 `[Image #1]` 还在（`@图` 入口重发会重新读文件，不受影响）；`renderRefsEx` 的 OOM 路径会漏已分配的图。

验证：单测 **714 pass / 7 skip / 0 fail**（721）；pty **91/91 ALL GREEN**。

**第三轮（2026-12-16）：图片收口 3 条 + 三档里影响日常的 4 条 + 启动崩溃**

- 🔴 **配了 stdio MCP 服务器的 ziv 自 P61 起起不来**（用户装新版后报"运行不起来"）：`connectMcpServer` 里释放 argv 的 `defer` 被写进 else 块——defer 的作用域是所在的块，if/else 一结束它就执行，argv 在 connect 之前释放、`cfg.argv` 悬空（Debug 构建 `@memcpy "arguments alias"` panic，Release 静默拷垃圾）。测试没抓到：单测直接调 `session.connect`，pty 套件的隔离 HOME 里没有 mcp.json。修：`argv_owned` 提到函数作用域；新增 `scripts/mcp_stdio_mock.py` + pty **S93**（mcp.json 带 args 的 stdio 服务器启动即连、args 原样到达子进程、工具可调）。
- 图片三条：① Esc 撤回时 Ctrl+V 粘的图收回待提交列表（`source=="clipboard"` 的块所有权转移），重发自动附上；提交只附占位 `[Image #N]` 还在文本里的图（删占位 = 丢图）——pty **S94**。② Linux（wl-paste / xclip）/ Windows（PowerShell）剪贴板读取——**没有真机验**，只有 argv 表与类型清单的单测。③ `renderRefsEx` 错误路径 errdefer 释放已分配的图。
- 三档里影响日常的 4 条：中断回合的 `⏱` 行与 `turn(aborted)` 日志真的出来了（实测此前从未出过；pty **S95**）；ToolSearch 搜运行时注册表、不区分大小写；FileWrite / FileEdit 原子写（保留权限位、软链写到目标——现成的 writeFileAtomic 权限写死 0o600 不能直接套）；符号链接的技能目录 / 规则文件能扫到（顺带修一处同名技能的泄漏）。
- **没修（用户取舍）**：Claude 缓存统计（用户不用 Claude）、Brave 鉴权头与设置键（用户用 DDG）。

验证：单测 **718 pass / 7 skip / 0 fail**（725）；pty **94/94 ALL GREEN**（新增 S93、S94、S95）。

### 用户实测补修（2026-12-16）：终端粘图片 = 一串路径 → Unknown command

用户在 Herdr 里 Cmd+V 粘一张图，ziv 打 `Unknown command: /Users/…/xxx.png`。根因：Herdr / iTerm2 / Terminal.app 不传图，只把**文件路径**当文本粘进来；路径以 `/` 开头，进了斜杠命令分发（`commands/dispatch.zig` 的 Unknown 分支）。Claude Code 同场景显示 `[Image #N]`。

- 修法：`lineinput` 加 `on_paste_text` 钩子，挂在 `absorbPasted` 顶部（提示符与回合中两条路径共用一处）；repl 的 `onPastedText` 认「整段粘贴只含图片文件路径」（先按整体试一次——iTerm2 不转义空格；再按空白拆——Terminal.app 把空格转义成 `\ `；`~/` 展开；最多 8 个），先验后附——读文件走 `image_prep.prepare` 进待提交列表，编辑器里换成 `[Image #N]`，打 `[Image] 文件名 W×H → JPEG N KB`。非图片内容一律原样插入。
- 顺手：手输 / 拖进来的绝对路径是已存在的文件 → 不再报 Unknown command（图片改成 `@` 引用附图，其它当普通消息发）；附图说明里小于 10 KB 的图不再显示 `0 KB`。
- 闭环复查（用户要求）补一处：撤回收图原来只认 `source=="clipboard"`，终端粘的路径图撤回后占位还在、图没了（重发静默丢图）。现在粘贴来源统一带标记（`pasted:<path>`），撤回时一并收回；收回到列表末尾后序号会变（之前 Ctrl-C 丢过带图的草稿就错位），文本里第 j 个 `[Image #N]` 对应第 j 张收回的图，预填文本按「原 N → 新序号」改写——Ctrl+V 那条老路同样受益。
- 验证：单测 +3（分词、去转义、来源判定 + 占位序号查找/改写）；pty **S96**（转义 / 不转义两种带空格路径 → `[Image #N]`、请求带 image_url 且 user 文本无路径、`/etc/hosts` 原样、丢草稿后粘成 `[Image #2]` → 回合中 Esc 撤回 → 预填改成 `[Image #1]`、重发带图）；S1 / S2 / S6 / S7 / S10 / S13 / S20 / S24 / S35 / S90 / S92 / S94 回归通过。单测 **721 pass / 7 skip / 0 fail**（728）。

### 用户实测补修二（2026-12-16）：Ctrl+V 大图慢；占位改 `[Image #N]`

实测 4032×3024 的 RGBA 图（385 KB）：Herdr 粘路径 0.93 s（debug 构建；ReleaseFast 0.07 s——用户本地装的是 debug 版），**Ctrl+V 5.4 s**。根因：macOS 读剪贴板走 `the clipboard as «class PNGf»`，AppleScript 把图转成十六进制文本（osascript 自己 2.2 s），ziv 再逐字节解 77 万字符（debug 下 ~3 s）。改成 `osascript -l JavaScript` 经 AppKit 把剪贴板 PNG 直接写成临时文件再读（`clipboard.zig` `jxa_write_png`；只有 JPEG/TIFF 时经 NSImage 转 PNG）：同一张图 **1.1 s**（debug）。顺带把 Windows 分支里编不过的 `std.crypto.random` 换成 pid+序号（该分支在 mac 上从不编译，此前没暴露）。

占位符 `[图 #N]` → `[Image #N]`（Claude Code 同款，用户要求），说明行标签 `[附图]` → `[Image]`。匹配新旧前缀都认（旧会话撤回的草稿），生成只出新前缀。本地安装脚本（ReleaseFast + 环境识别）讨论后用户决定不要。

没动：发送后的等待（454 KB JPEG → base64 上传 + 模型视觉编码）是网关 / 模型侧的；长边 1568 不降（GLM 看小图会错）。

### 自动压缩复核 + 压前预警（2026-12-17）

用户要「加自动压缩」。对代码：已经有了——`repl.zig` 回合循环每次迭代开头（含回合第一次 = 发请求前）跑压力梯子：>75%（`turn/history.zig` `COMPACT_ONSET`）LLM 摘要 + 近 5 轮原文；压后仍 >45% 收窄到近 2 轮再压；>92% 紧急（直接 keep=2）；LLM 不可用 / 摘要熔断 / 每回合 2 次预算用尽 → φ 截断 + 瘦身；仍 >92% 才断回合；网关 400 溢出另有一次 φ + 瘦身重试（`repl.zig` 的 ContextOverflow 分支）。

**整体复核（梯子 → `compactHistoryKeep` → `maybeCompact` → 溢出应急 → 回合收尾）**：没发现要修的大隐患。逐条核过的：四条压缩路径都 bump epoch（rewind 不按旧索引误删）、PreCompact 钩子四处都触发、摘要截断 / 空 / OOM 一律不拿半截替换历史、保留块先于摘要建立且失败出口如实说明、hybrid 切点按回合锚不拆工具对、`break` 出循环的路径由统一 teardown 撤 region。三处已知但按设计不动的：溢出应急只走 φ 不试摘要（摘要请求本身可能同样超窗，且 75% 梯子本应让它到不了这一步）；摘要请求失败与网关故障同计熔断（自愈但有损）；φ 按消息数比例截，尾部几条很肥时压不下来（最终落到「唯一断点」提示）。

**压前预警（做了）**：`repl.zig` 2514 行注释写的「≥80% 转录提示行」实际早已不在（`ctx_warned` 只管压后回执），压前用户看不到任何征兆。现在提示符百分比 **≥80% 标红**（`CONTEXT_WARN_PCT`，用户定）：SGR 嵌在提示符文本里，`lineinput.strWidth` 跳过 CSI 序列量宽（光标定位不受影响，S97 断言打完 8 个字符后停第 38 列），进转录的三处回显（已提交 / 排队）与 region 未挂的流式渲染路径（`Editor.render` → `emitLineP`，提示符本来就不带色）经 `stripCsi` 还原纯文本，红色后恢复青色而非 `[0m`（否则 `] > ` 掉色）。复审补的一处：流式路径原先原样写 `self.prompt`，红色后的恢复序列会把该行后续正文染青——补了单测锁定（纯文本 + 光标右移 18+3 格）。2535 行「≤61.8% 不动」的过期注释一并对齐成 75%。

**验证**：单测 723 pass / 7 skip / 0 fail（731；新增两条：strWidth/stripCsi、流式渲染去 SGR）；pty 新增 S97（context_window 1100 让空会话就 82% → 红色、/version 回显纯文本、光标列不漂、不设窗口的对照组 0% 无红色）；全量 pty 96 条：95 过，S87（Esc 中断 /run 起的 sleep 30）在全量里等 10 s 超时一次，单独重跑 3/3 过——时序抖动，与本批无关（它停在 0% 的普通提示符，光标列正确）。没做：压前「还剩 N 轮」预估（需要每轮增量模型，没有可靠依据）。

### 退出乱码 `9;5u9;5u` 第二轮 + 排版留缝（2026-12-17）

**乱码**：用户在 Herdr 里退出 ziv 后 shell 提示符上又出现 `9;5u9;5u`（2026-12-10 那批修过同一症状）。复核退出链：pop → settleInput(80) → restore → 回收 → exit，基线 S59/S60/S61 全过，TCSAFLUSH 在 macOS pty 上确实清队列（探针实证）。用 `_KittyTerminal` 把夹具的 pop 延迟拉到 300 ms、在 pop 后 100 ms 按键——**`/quit` 干净，但双击 Ctrl-C / Ctrl-D 退出漏、按键原样给接手的程序，且任何时刻到达的都漏**。

- **根因（双层）**：① `releaseSessionTty`（2026-12-10）只是 `repl.run` **函数体的最后一行**，而 run 里有两处提前 `return`（读输入出错、`line orelse` 的 Ctrl-D / 双击 Ctrl-C 退出）根本不经过它——注释写的「所有正常退出都汇到这里」不成立。用户最常用的双击 Ctrl-C 只靠两个兜底 defer（pop + 一次性清队列，**没有沉降**），实测该路径 pop→exit 仅 8 ms。② 即使经过它，`settleInput` 是固定 80 ms 窗口，而「终端处理 pop 的延迟」可以更长；延迟期间到达的 CSI-u 落在沉降之后、进程退出之前（~114 ms），留在 cooked 队列里给 shell。进程没退 shell 不读（它在 waitpid），这段 ziv 仍持有 fd 0、仍能清。
- **修**：`releaseSessionTty` 挂成 `run` 的 defer（在 `file_writer` 与 tty_guard 两个兜底 defer **之后**声明 → 离开作用域时先于它们执行，兜底被 `tty_released` 短路；顺序反了会双重 pop、连带弹掉终端里更早的协议栈条目），函数末尾的显式调用保留（`/quit` 路径仍在回收 defer 之前尽早归还）。`termio.settleInput`：固定时长改「等安静」——每 10 ms 看一眼 fd，有数据就丢弃并把静默计时归零，连续 `quiet_ms` 无数据才算完，总时长封顶 4×（80 → 320 ms），空闲时不多等。`termio.keepDrainingUntilExit`（新）：restore 之后起一个 detached 线程，每 10 ms TCSAFLUSH 一次直到进程退出——覆盖 restore→exit 这段，不拖慢回收；cooked 下回放当前模式只清队列、模式零变化。挂起链不用它（挂起后 shell 立刻接管，会抢读），挂起链改为 restore 之后再清一次。修后三条路径 POP→exit 一致（105–135 ms）。
- **边界（如实）**：按键晚于进程退出（> ~130 ms）仍会漏——那时 ziv 已死，属终端侧窗口，ziv 无能为力。Herdr 的真实 pop 延迟这边测不到（Claude Code 的 Bash 没有控制终端，`/dev/tty` 不可用）。改后若仍见乱码，就是这个窗口，得看 Herdr 的 kitty 实现。
- 验证：pty 新增 **S98**（夹具 lag 300 ms、按键在 pop 后 40 / 80 ms，覆盖 `/quit` / 双击 Ctrl-C / Ctrl-D 三条路径；改前 Ctrl-C 路径任何延迟都漏）；S59/S60/S61 回归通过。

**排版**：用户诉求「文字不要左右抵死边框，稍微留缝；切记不少显示信息」。抓真实帧（100 列 pty）定位：① 流式正文折行 `stream.zig` 用 `line_cols + 1 >= W`，而 `flushLine` 的 margin seed（1 空格）不计入 `line_cols`——实际 1 + (W-1) 正好铺满 W 列，右边抵死；② markdown 表格边框 `┌`/`│` 贴第 0 列，budget `W-2`。

- `stream.zig`：折行阈值 `+1` → `+2`，正文 W-1 列就折，右边多 1 列空。宽字符判断在追加之前，不会截半个字。
- `lineinput.zig` 表格：左边加 1 空格缩进（与正文 margin seed 对齐），budget 相应减 1；两条表格单测的数据行识别先剥缩进（对齐断言不变）。
- 没动：工具头（已有 2 空格）、`/help` 分组标题顶格（列表样式）、状态旁白 `[Image] …`/`(thinking…)` 顶格（短行、与 CC 一致）。`/help` 在 100 列终端上 `/mode` `/skill` `/mcp` 三行超宽不折行——另一类问题，没碰。
- 验证：pty 新增 **S99**（100 列：150 字无空格正文按 `\x1b8` 切段量宽 ≤ 99、全文到齐、表格行 ` │` / ` ┌` 缩进）；单测 730 全过；全量 pty 98 条 **ALL GREEN ×3**（defer 修复后；之前一次全量里 S87 / S92 各抖一次，单独重跑过）。

### release.sh 顺带刷新 zig-out/bin/ziv（2026-12-17）

发版脚本上面几步都写到临时 `--prefix`，`zig-out/bin/ziv` 原先不更新——跑完发版本地装的还是旧 debug 版（用户本机装的是 debug 版，Herdr 粘路径 0.93 s / ReleaseFast 0.07 s 的差距即此）。现在构建完后显式 `zig build -Doptimize=ReleaseFast -Dstrip=true -Dtarget=<native>` 刷一遍：必须写与上面**相同的 `-Dtarget`**（`native` 按 LLVM 本机 CPU 特性编，和 `aarch64-macos` 基线特性输入不同、缓存不互通——实测 native 冷编 68 s，显式 target 命中 0.2 s）。非 macOS 不刷（Linux 发的是 musl 交叉包，与本机 glibc 不同）。USAGE §2.1 两处「不覆盖 zig-out / 始终是开发版」的描述一并对齐。

## P64（2026-12-20）四路审查修复批：18 项（安全绕过 / 崩溃 / 数据丢失 / 挂死）

来源：一次只读的全仓四路深审（LLM 后端 / 记忆会话 / 工具权限 / REPL·TUI，Explore 代理带锚点回源码 + 主会话对头部发现逐条复核）。用户裁定「把这些严重问题都修复，然后 /code-review-skill 检查一遍」。

### 第一梯队（复核实锤）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| 1 | **权限规则匹配不识别命令替换**：`git status $(rm -rf ~/x)` 不含链分隔符 → 整串 glob 命中学习来的 `git status*`，default/auto/accept_edits 免提示执行；deny 同形绕过；只读子代理继承 allow 规则随之失守。`bashIsReadOnly` 早查了 `$(`（registry.zig:662），规则匹配侧没查 | `allowRulesMatch` 见替换语法一律 fail-closed 回 ask；deny/ask 侧 `anySubstitutionBodyMatches` 逐层剥出替换体（`$(`/反引号/`<(`，括号深度配对、递归嵌套）再匹配；`synthesizeAllowRule` 不为替换形态合成持久规则 | 表驱动单测（deny 命中四种替换形态 / allow 回落 ask / 干净命令回归 / 不合成） |
| 2 | **MCP stdio 自动重连用已释放的 argv spawn**：`rememberConfig` 浅拷指针数组，字符串本体被 `connectMcpServer` 的函数级 `defer freeArgv` 释放；调用超时/Esc → 下次调用自动重连拿垃圾串 exec。2026-12-16 RCA 修了 defer 作用域，漏了重连路径（测试的 argv 全是字面量测不出） | argv 深拷（逐串 dupe），deinit 连字符串释放；url/env/headers 借自 mcp.json 条目维持浅拷 | 单测路径不变（字面量），代码审查锚 `session.zig` rememberConfig |
| 3 | **usage 整数 `@intCast` 无符号检查**：网关回负数/溢出值 → panic（Debug/ReleaseSafe）或 UB（ReleaseFast）；`cachedOf`/`reasoningTokensOf` 早已钳制，主链路最常用的两个字段没做 | `provider.clampTokens` 统一钳制，三处接线（openai 非流式 + 流式、claude 非流式） | 既有 usage 用例回归 |
| 4 | **回合中排队的消息硬截 2048B，无 UTF-8 对齐、无提示**：截点落 CJK 中间产出非法 UTF-8 进历史（可能整回合 400）；同函数回显路径有边界回退，排队路径没有 | `liveQueueSubmit` 截断对齐 UTF-8 边界；被截时提示行明说「超过排队上限，已截断」 | — |
| 5 | **`find -fls` 逃过只读白名单**：GNU find 的写文件原语不在 `-fprint` 前缀族里，Linux 版 default 免确认、plan 也能写文件 | 黑名单补 `-fls` | 只读表驱动补两行（`env` / `find . -fls`） |
| 6 | **坏 JSON 工具参数一律当「被截断」**：无证据判别，完整但非严格 JSON（尾逗号/裸控制字符，本地小模型经兼容代理常见）也进预算恢复梯子——升档加倍到 32768 白烧一路 | `parseToolArgumentsEx` 按**错误类型**判别：截断的串必然在输入尽头失败（`UnexpectedEndOfInput`，实测 std.json），完整但坏的在中间报 `SyntaxError` → `.malformed`；截断证据（finish=length / 输出顶到帽）兜底把 SyntaxError 也算截断。`malformed_calls` 全链路（三后端 → StreamAgg → repl）：同样整份作废不执行，但 stop_reason 保持原判、不进梯子，只打一行提示。Claude 的 content_block_stop 早于 stop_reason——先记 `parse_failed`，message_stop 时 `settleParseFailures` 分桶/改判 | 单测 ×2（openai 流式+非流式三形状；Claude settle 四形状） |
| 7 | **裸 `env` 在只读白名单**：免确认 dump 全部环境变量（含 API key）进历史进存档 | 移出 `ro_verbs`；相关断言翻转 | auth_mode / registry 两处表驱动 |

### 第二梯队

- **hooks stdin 阻塞写在超时循环之前**（大载荷 × 不读 stdin 的钩子 = 挂死，10s 强杀失效、Esc 无效）：写挪独立线程（`StdinWrite`），收割后 join；超时杀进程令读端关闭、写线程以 EPIPE 解除；无线程退化同步写。注释里「32 KiB < 管道缓冲」的事实错误一并改正（双段各 32K + 转义膨胀 ×6 vs macOS 16K）。
- **/rewind 恢复非原子且丢权限位**：安全网比正向写路径弱——改用 `writeFileAtomicPreserving`（tmp+rename、stat 保 mode、穿软链）。
- **双窗口提取互踩**：`writeFileAtomic` / `writePendingFile` 的 tmp 名补 pid（带 pid 的 Preserving 版本早已存在，主路径漏了）；`.attempt` 加续租线程（100ms 粒度睡、每 60s 重写开始时间）——一次提取超 5 分钟不再被另一窗口判陈旧而重复提取。`deletePendingSidecars` 四种 tmp 命名都清。
- **16 槽弃置提取登记表溢出**：第 17 个线程脱离管理 → `existing_prompt_buf` UAF 变体。登记失败置 `abandoned_overflow`，`abandonedExtractionRunning` 恒真 = 本会话清单冻结（陈旧可接受，崩溃不可接受）。
- **启动迁移失败 = 整会话记忆静默禁用**：并发启动撞 `BEGIN IMMEDIATE` 图去重事务（2s busy_timeout 可超）——两层库都在弃用前等 1.5s 重试一次（迁移幂等）。
- **MemoryForget 是唯一硬删且无恢复**：删除前把整行（tier/id/原文，JSONL）追加到 `.ziv/memory.db-forget.log` 审计；提示行指路。写失败不拦删除。
- **Claude/Ollama 缺「HTTP 200 + 零流数据」检测**（openai 2026-12-06 起就有）：干净 EOF 不再当成功收尾报空 `.done`，改报 NetworkTimeout 进自动重试梯子（本方 idle watchdog 杀的不算）。
- **SSE 多 `data:` 行**：按规范以 `\n` 拼接（此前覆盖赋值——前一行泄漏、载荷只剩最后一行）。
- **OpenAI 流式 name 追加 vs id 覆写不对称**：重发全名的兼容网关拼出 `FileReadFileRead`——「累计是新值前缀 = 全量重发 → 覆写」。
- **线程局部错误详情陈旧覆盖**：泵线程没记原因时（ConnectionRefused/首字节超时），UI 线程槽还留着上一次的 429 正文——`adoptErrDetail` n==0 改为**清掉**本线程槽（入口 clear 跑在泵线程上够不到 UI 槽）。
- **提示符下 Esc + rewind_pending 不撤历史**：与 ↑ 路径及注释宣传对齐——召回的同时 `takebackLastMessage()`，重发不再重复提问。
- **400 去图重发留下空 content user 消息**：函数头注释承诺的「换成一行说明」落地（`[image removed: …]`），避免严格网关二次 400、提问白费。

### 复核后不成立（不动）

- 「关键词兜底写入不计 `landed_batches`、supersedes 清单失明」：`storeCandidates` 自身入库成功即 `landed_batches += 1`（:1683），关键词路径全走它——审查代理看错了函数归属。
- 「S87 Esc 中断 /run」在全量里偶发超时：今天 5 次执行挂 3 次，单独重跑 1 挂 2 过——仍是时序抖动非硬回归；与「非泵窗口 Esc 被预排空吞掉」（turn/stream.zig 的 drain）可能同根，**该发现本批未动**（改预排空语义影响面大，另立任务）。

### 没修的（如实）

- 结构债（repl.zig 4622 / memory_ops 8416 / lineinput 5837 行，近 75 笔提交 37 笔动 repl.zig）——属专项重构非缺陷修复。
- Claude 后端 cache 统计、Brave 鉴权头——用户此前两次裁定搁置。
- 功能建议清单（MultiEdit / `/rules` / 文件三件套 / MCP prompts+resources / 子代理 DAG / 记忆 export 等）另行排期。

**验证**：单测 **727 pass / 7 skip / 0 fail**（734，新增 4 条）；`zig fmt` 仅对新增漂移的两个文件执行（registry/streaming；repl 等四个文件的存量不 fmt 状态保持原样未动）。pty 全量与 /code-review-skill 复核见下。

### 闭环审查（/code-review-skill，2026-12-20，对整批 diff 逐 hunk）——审查中抓到并当场修掉的三处

- 🔴 **`/mcp remove` 销毁会话与飞行调用竞态**（对修复本身的复审发现）：初次实现在 unbridge+disconnect 后直接 deinit+destroy——若该服务器有工具调用在飞（trampoline 持指回会话的指针在工具线程上跑），此刻销毁就是新 UAF。加 `call_mutex.tryLock` 占用守卫：锁得住才销毁；有调用在飞退回旧行为（对象存活）并提示「留待下次连接时回收」。
- 🔴 **`stripImagesFromHistory` 的 OOM 路径悬空**：初次实现在 alloc 失败时 `catch continue`——但此时旧 content 已释放、新 blocks 没建成，`msg.content` 悬空。改为 alloc 成功后才释放旧切片；OOM 退回空切片（不悬空）。
- 🟡 **续租线程两处**：整睡 60s 会让收尾 join 等满一个周期（worker 闸门挂 60s，三个既有测试超时红）——改 100ms 粒度睡眠；另改自带 `Io.Threaded`，不与提取线程共享 `io2` 做并发文件写。

其余核过没问题的：hooks 的 stdin 线程在收割与 join 之间无提前 return；argv 深拷的失败路径逐串释放；SSE 多 data 行拼接的旧串 defer 释放；`takebackLastMessage` 自清 `rewind_pending`（Esc 与 ↑ 两条召回路径不会双触发）；`adoptErrDetail` 清空语义对 EscCancelled 路径无害；`malformed_calls` 全链路（三后端 → DoneInfo → StreamAgg.resetForRetry → CompleteResponse → repl 提示）读写点对齐。

**最终验证**：单测 **727 pass / 7 skip / 0 fail**（734）；pty 全量 **98/98 ALL GREEN**（含此前抖动的 S87）；`zig fmt` 仅 registry/streaming 两个新漂移文件已格式化（repl/memory_ops 等四个文件的存量不 fmt 状态未动）。改动：16 个源文件 + TODO.md，~741 insertions / 72 deletions。未提交——等用户指令。

### 第二梯队复核追加（2026-12-20 晚）：存档 stem TOCTOU 收口

用户要求复核第二梯队后确认的残留：`nextArchiveStem` 的「查存在→算 stem→再写」不是原子的——同项目两个 ziv 窗口**同一毫秒**退出会算出同一个 stem，各自 rename 到同一个 `<stem>.txt`，后写者把先写者的存档**静默覆盖**（一份会话的记忆提取整份丢失；P64 主批的 pid-tmp 只防了写坏、没防丢）。修法：`claimArchiveStem`——先以 O_EXCL 零字节占位**原子占下** `<stem>.txt` 本身（`Dir.createFile{.exclusive=true, .truncate=false}`），占了再 `writeFileAtomic` 正文覆掉自己的占位；撞名 stem+1 重试（有界 1000）。崩溃落在占位与正文之间留下空 `.txt`，提取侧按「没有可用内容」有界处理。验证：单测新增 1 条（顺序递增 + 双线程同 now 并发 20 轮，互异性用改红再复原证明真的在跑）——**728 pass / 7 skip / 0 fail**（735）。

（stem 收口批终验：pty 全量 **98/98 ALL GREEN**，含退出链 S59/S60/S61。P64 累计：单测 728 pass / 7 skip / 0 fail、pty 98/98，未提交。）

## P65（2026-12-29）结构护栏 + 安全语义四件套 + 五处接线 + CI —— 1a → 2 → 2.5 → 1b/1c

**背景**：2026-12-28 的一次全仓四路只读审计（工具/权限、LLM/压缩、记忆/运行时、TUI/agent/MCP）+ 对 TODO P49 死码清单的重新核实。用户逐条裁定：顺序 1a → 2 → 1b/1c → 3；#2 分词器不换认引号版；#3 保护路径的 ask 不标 must_ask_user；B2 四处 Esc 撤回统一都发 `user_concern_raised`；死码"现在没用、未来也没用才删"；CI 的 pty 先只 macOS、先 advisory；B 类五处作为 2.5 一起改。本批是 1a / 2 / 2.5 / 1b-1c 四段；3（拆 repl.run）另起。

### 1a 护栏（`src/tests/guards.zig`，`zig build test` 内强制）

- **目录级 import 图 R1-R5 + 基线（ratchet：新违规即红；基线条目被修掉后必须同步删，否则红）**。R1 下层不得 import `repl.zig`（根 `main.zig` 与 `config.zig`/`system_prompt.zig` 两个叶子不受限）；R2 `util/` 不得 import 上层/task；R3 `llm/` 不得 import 上层；R4 底座（memory/knowledge/storage/math/task）对上层与 llm 为 0；R5 目录环只减不增。实测：170 个文件、655 条跨目录 import、13 个目录环；基线 R1 6 条（commands ×3 / session/memory_ops / turn/ask / turn/history）、R2 3 条（attachment→task、env_context→tools ×2）、R3 1 条（effort→registry）、环 13。**P49 的三处 nm 误判在此纠正**：`runtime/rules.zig`（类型模块）、`storage/sqlite_c.zig`（extern 绑定）、`math/constants.zig`（comptime）都是活的。
- **命令目录 ↔ dispatch 一致性**：`slash_commands.table` 每条命令在 `commands/dispatch.zig` 里要有 `"/name"` 字面量（P49 登记的"两处之间没有一致性测试"）。
- 判别力验证：往 `memory/working.zig` 注入 `@import("../repl.zig")` → 恰好报 R1 + R5 各一次；删掉基线里 `turn/ask.zig` 一条 → 立刻红；还原后全绿。
- 读 `src/` 源码，cwd 必须是 `agent/`；找不到 `src/` 直接红（护栏不许像 P37 那样静默空转）。

### 2 安全语义四件套

| # | 问题 | 修法 | 锚点 / 测试 |
|---|---|---|---|
| 9 | 子代理路径的 PreToolUse 阻断返回 `is_error=false`，模型当成功 | 标 error；**顺带**同函数另 5 处"没执行"的结果（名单外 / 未知工具 / 权限拒绝 / deny）一并对齐（REPL 侧一直是 error） | `subagent.zig` `executeWhitelistedFull`；新单测（真跑 `exit 2` / `exit 0` 钩子） |
| 1 | USAGE 称"保护位置在 bypass 下依然会问"，代码自 2026-11-09 起 bypass 跳过保护路径 | 只改文档：列出 bypass 真正不豁免的五样（skill 门 / deny / ask / 带写派发询问 / 只读派发限制），写明要拦 `/etc` 请配 deny | `USAGE.md` §3；`auth_mode.zig:154` 注释本就正确 |
| 2 | deny/ask 规则不剥包装器：`Bash(rm *)` 拦不住 `sudo rm`、`Bash(git push*)` 拦不住 `git -C … push`（破坏性判定会剥，规则匹配侧不会；bypass 下 deny 是唯一防线） | `registry.effectiveCommand`（剥 `VAR=x`/包装动词/git 全局选项，子命令接到 `git ` 后）；`inputMatchesPatternAny` 与替换体匹配各加一次归一化匹配；**allow 侧不动**（按字面匹配用户规则）；分词器不换（`echo "a; rm"` 的过度拦截保持） | `registry.zig` `effectiveCommand`；`auth_mode.zig` `anyNormalizedSegmentMatches`；表驱动单测 11 种包装 + 4 种 git 形态 + allow 不剥的对照 |
| 3 | 保护路径守卫把整条命令喂给 `startsWith("/etc/")`：`rm -rf /etc/x` 命不中，用户配了 `Bash(rm *)` 就直接放行 | 命令按词查（认引号的 `splitSegments` → 空白切词 → 去引号 → `=` 后半段），加 `isProtectedRoot`（裸 `/etc`）；只读工具不进守卫；`must_ask_user` 不动 | `auth_mode.zig` `hasProtectedPathInput` / `commandTouchesProtectedRoot`；`sanitization.zig` `isProtectedRoot`；单测含 allow `Bash(rm *)` 下的四种保护根 + 只读对照 + bypass 仍不检查 |

### 2.5 五处"建了没接"的接线

- **`mem_usage_high` 喂真 RSS**：新 `util/rss.zig`（macOS `mach task_info` 当前常驻、Linux `getrusage` 峰值、Windows null）；上限 256 MB（80% 报警；实测活会话 18–28 MB）；`ruleHasDataSource` 随平台；规则的建议动作从"φ 浓缩记忆"改成重启 / `/clear` / 报 bug。pty S71 契约随之改（剩下的未启用只有 `concurrency_pressure`）。
- **MCP `destructiveHint` 进破坏性口径**：`ToolMeta.destructive`（只认显式 true——与规范的"缺省 true"不同，未标注的不一刀切收紧）；`registerDynamicOpts`；桥接传入。效果：accept_edits 不再放行、auto 两步口径。**顺带修两步口径的键**：没有 command 字段的破坏性工具此前键恒 `""`、互相串，现在"工具名 + 入参"。
- **`DenialTracker` 的"回退提示模式"落地**：auto 模式连续 5 次拒绝后本回合余下的灰区裁决不问分类器、直接问用户（答 `a` 学规则即出口）；下一条真实用户输入 / `/clear` 解除；dont_ask 不回退。此前文档承诺、实现只打一行。
- **`check_permissions_fn` 槽**：保留（destructiveHint 走 `is_destructive`，不需要它；它是按入参定制权限的扩展点，未来可能有用）。
- **`resumed_from` 列**：接不上——`adopt()` 是续写同一行、不建新行，列在现行模型下没有写法；按"现在没用、未来也没用才删"从 CREATE 里去掉（已有库不动）。

### 1b/1c CI

`.github/workflows/ci.yml`：`unit`（macos-14 + ubuntu-22.04：build + test）、`cross`（五个发布目标 ReleaseFast 交叉编译）、`pty`（macos-14，`continue-on-error`）。`mlugg/setup-zig@v2` 钉 0.17.0。文档三处"没有 CI"改口；repo-layout 的工具数 18 → 21、pty 78 → 98 对账。

**验证**：单测 **735 pass / 7 skip / 0 fail（742）**（基线 728/735，新增：护栏 ×2、auth_mode ×2、subagent ×1、rss ×1、runtime_registry ×1）；pty 全量 **99/99 ALL GREEN**（1a+2 后一轮、2.5 后一轮，S71 改契约；闭环审查后新增 S100 再跑一轮）。`zig fmt` 只对本批动过且 HEAD 时干净的文件执行（`mcp/session.zig` HEAD 末尾多一个空行，一并归一）；`repl.zig` / `memory_ops.zig` 存量不 fmt 状态未动。**首次 push 后要在 Actions 页看三平台真跑结果**——Windows/Linux 的单测从未在真机跑过。未提交——等用户指令。

### 闭环审查（/code-review-skill，2026-12-29，对本批全部改动按"写入方 × 读取方 × 回写方"逐链对口径）

沿 8 条链枚举全部读写点（`is_destructive` 7 处读、`inputMatchesPatternAny` 2 处调、`hasProtectedPathInput` 1 处调、`memory_used_bytes` 1 写 1 读、`destructive_gate` 3 读写、`classifier_suspended` 3 写 1 读、`is_error` 子代理侧 1 读 + effort 2 读、`resumed_from` 0 读）。坐实并已修的三处：

| # | 问题 | 修法 |
|---|---|---|
| R1 | `effectiveCommand` 继承 `effectiveVerb` 的两个缺口：`env -S "rm -rf x"`（-S 的值是整条命令，按空白切成 `"rm` / `-rf` / `x"` 后动词成了 `x"`）、`timeout -k 5 10 rm x`（flagTakesValue 对 timeout 的任何选项都跳一个值，时长被当成动词）——deny `rm *` 两种都漏 | `-S` 取引号内整串递归剥一层；timeout 的取值型选项单独列表（`-k/--kill-after/-s/--signal`，带等号的不算）后再数时长；`caffeinate -t/-w`、`arch -arch` 补进 flagTakesValue（破坏性判定同时受益）。表驱动补 5 个形态 |
| R2 | MCP 两个 hint 矛盾（采信了 readOnlyHint 又声明 destructiveHint）：auto 下"只读"工具会先进两步口径被拒一次 | 采信只读即不算破坏性（`is_destructive = destructive and !trusted_ro`） |
| R3 | 链 G（分类器暂停）只有单测级别的推理，没有端到端证据 | 新增 pty **S100**：mock 分类器恒 BLOCK、连发 FileWrite → 第 6 次弹 y/N 且分类器请求数停在 5；下一条真实输入后分类器重新被问（请求数 6）、照旧拒 |

核对后确认闭合的：`destructiveKey` 顺带修掉旧代码 verdict/noteDenied 用未 trim 的命令、noteApproved 用 trim 的命令这一处不一致（带尾空白的命令点头后记不住）；`a` 对无 path 的破坏性 MCP 工具合成不出规则 → "allowed once only" → 与 y 同效、`noteApproved` 记住本会话——与提示一致；子代理 `is_error` 的唯一读者是 effort 的 `pending_error`（`effort.zig:176` 明写"权限被拒的 is_error 也在其中"），与 REPL 侧同口径；保护路径词级对 `cd /usr/…`、`python3 /usr/local/bin/x.py` 这类"只是提到"的命令会多问一次——与 `.git/` 子串检查同口径，已写进 USAGE §3。

**残余（如实）**：`effectiveVerb`（破坏性判定）对 `env -S` 仍不剥——与本批无关的既有缺口，另立；MCP destructiveHint 没有端到端场景（S93 的 mock 不带 annotations），靠 captureTools / registerDynamicOpts / accept_edits 三条单测。

### Phase A（2026-12-29）：断反向依赖 + 清死码

| 步 | 提交 | 内容 | 验证 |
|---|---|---|---|
| A1 | `7542037` | 4 处 `repl_mod.ModelSwitcher` + ask.zig 的 `@import("../repl.zig").ModelSwitcher` 改直接取 `session/model_switcher.zig`，repl 删 re-export | 首版漏了 ask.zig 那处别名形态，`zig build test` 全绿但 `zig build` 编 exe 失败（测试不分析 `repl.run`，非 pub 访问不暴露）——amend 修复；**此后每步都编 exe** |
| A2 | `091082a` | `settings_fp_baseline` 迁入 config.zig（`hot_reload_baseline` + `refreshBaseline`），12 处改引用；ask.zig 两处函数内 repl_mod 删除 → 护栏报 BASELINE STALE，R1 6 → 5（ratchet 首次真实生效） | 735/742 |
| A3 | `c1ac763` | 9 个函数搬出 repl.zig（新文件 mcp/connect.zig、commands/help.zig、commands/knowledge_cmds.zig；其余进 decision_trace / turn/history / model_switcher / skills/loader），repl 4657 → 4145 行；13 个函数体逐一与 HEAD 比对（11 处字节相同，2 处方法形态只差预定改名）；四个文件的 repl_mod 声明删除；R1 基线清空 | 735/742；pty 99/99 |
| A5a | `3bb53de` | 删 15 个零消费者整文件（util 11 个、thread_pool、storage/vector、runtime/error_handler、mcp/probe_real）+ re-export + 测试收集 | 708/715（−27 = 自带测试） |
| A5b | `b5d2645` | 删文件内局部死码：错误选择器、rule_parser 旧匹配、classifier 自由函数、first_byte_seen、math 未落地项（logisticCap / explorationEpsilon / condensationTargetN / compressedDimension）、EventBus 订阅半边、cron 三常量、三张死表 + embedding_id、isSemanticDup + DUP_THRESHOLD、DecisionTrace 两方法、ExtractionEngine.condense/factCount、entityTypeForFact、MemoryTier、GapType 四变体、RuntimeContext 三字段（含 healthCheck 的 entry_count 统计与 llm_calls 每分钟清零、monitor.live_llm_calls 链）、lineinput 五项、checkpoint 四项、mu_lock 桩、repl 无引用 import | 693/700（−15）；pty 99/99 |
| A4 | `858901d` | `util/env_context.zig` → `tools/`（它要执行 Bash / DirTree 工具）、`util/attachment.zig` → `task/`（用 BoundedMPSC）——纯移动，7 处 import 改路径；**护栏 R2 基线清空、R5 去掉 task↔util / tools↔util 两个环** | 692/699 |
| A5c | `5ce2537` | comptime `ToolRegistry` 泛型 + DefaultRegistry + default_tool_specs（留一条 `default_tools.len == 21` 的 tripwire）、`countTokens` vtable 槽 + 三后端实现；README / USAGE / repo-layout 对账（"comptime 注册"、`countTokens()`、"sqlite-vec 语义去重"） | 692/699 |
| A5d | `aaeb720` | **π 分散索引删除**（用户裁定，分析见下）：`PiRingBuffer` 只留 FIFO（init / push / get / isFull / isEmpty）；环本体留作事件 FIFO，EventBus 的四处读写点不变；DESIGN 对账表 §一"经验回放 ✅"失实行改正 | 691/698（−1：索引覆盖测试） |
| 裁定·黄金分割 | `e877e9f` + `c211af7` | **`memory_baseline.zig --tune`**（用户裁定"新功能"）：`math.goldenSectionSearch` 在 [0.05, 0.80] 上最小化"漏掉的相关 + 混进的噪声"，同分平台两端 + 6 点网格对照。顺带修双重计数：命中的相关记忆此前同时被计进噪声（两个独立 `if`），0.20 阈值下"噪声 11 条"实为 4 条——USAGE §5.8、memory-fix-plan §9.1 更正 | 实跑：0.20 → 11 命中 / 4 噪声；最优 ≈0.263（平台 0.221–0.263），loss 13 = 网格最优 0.25 |

**删前逐项分析（用户要求）**：每项"原来做什么 / 被谁替代"见本节提交信息与 2026-12-29 的分析记录；**保留** φ 剪枝 `pruneWeakEdges`（函数完整，所有边权恒 1.0 所以从未生效，等边权）、黄金分割 `goldenSectionSearch`（分析时零消费者；用户裁定接上新功能——`scripts/memory_baseline.zig --tune`，见下表）、`ropeRotateInto`（RoPE 裁决留档）、`check_permissions_fn` 槽；**π 索引**（`PiRingBuffer.getByPiIndex/piIterator/pi_indices/getOldest`）——用户 2026-12-30 裁定**删**：消费者"经验回放喂反思"已随反思引擎删除（`7d23152`），索引连自己的测试都只敢断言覆盖 ≥ 一半（取整碰撞本就不均匀）；DESIGN 对账表 §一"piSample"那行失实的 ✅ 同日改正。环本体留作事件 FIFO。

| B | `692c6c9` | **消重与抽离**：Esc 撤回 ×4 → `takebackOnInterrupt()`（等待的两份此前漏发 `user_concern_raised`，四处一律发——用户裁定）；单块入史 ×5 → `appendUserText()`；压缩梯子 → `turn/pressure.zig runPressureLadder`（与 HEAD 块归一化比对，差异只有指针写法）；失败分流 → `error_recovery.classifyFailure`（纯函数，判定顺序逐项一致，表驱动单测锁住）；`traceAddStep` → `decision_trace.addTraceStep` | 692/699（+1）；pty 99/99 |
| C1+C2 | `cf94f0f` | 撤回 / 粘图一族（含 onTakeback 回调与两条测试）、`waitInterruptible`、请求尾注叠加层（`buildIterTail` / `codeContextOverlay`）搬进 turn/（takeback / wait / overlay.zig）——回合循环搬走的前置 | 692/699；pty 99/99 |
| C3 | `4c76bcc` | **回合循环 → `turn/loop.zig runTurn`**：1042 行的 `while (agent_iterations < max_agent_iters)` 连同回合级局部变量整体搬出；会话级状态经 `TurnCtx`（38 个字段，全是指针 / 借用）传入，回合级计数随 `TurnSummary` 交回；轮间命令经不透明指针 + trampoline 回调（turn 不认识 commands 层的 ReplCtx）。与 HEAD 归一化比对：差异只有改名（cron_ptr→cron、回调）、两个新局部与 return 块 | 692/699；pty 99/99 |
| 闭环审查 | `c48f765` | 三条链（π 索引 / 黄金分割 / Phase B+C）各走一遍业务闭环。**代码侧全部闭合**：C3 搬前搬后归一化比对 1048 ↔ 1048 行、35 对差异全是改名；TurnCtx 38 字段 ↔ 调用点 38 初始化，与 `monitor.setLiveStats` / ReplCtx 同源；压力梯子、classifyFailure 顺序、Esc ×4、appendUserText ×5、waitInterruptible 逐项与搬前原文一致。**抓到 Phase B 一处回退**：`logger.err("LLM call failed")` 被收进 `.fatal`，自动恢复的 429 / 溢出压缩 / 去图在 ziv.log 不留痕——改回"分流后、Esc 与 TTFT 前两次之外都记"，pty S38 / S88 / S90 加日志断言锁住（旧二进制上全红）。文档侧另修：脚本头部示例命令补 `--dep math`（原命令已编不过）、DESIGN §一行自相矛盾、USAGE §5.1 π 行描述已删代码、三处 12-29 日期改 12-30、TurnCtx 42→38、A5c 孤儿 hash、pty 78→99、takeback.zig 注释归位 | 692/699；pty 99/99 |

| 退出时序 | 本笔 | **MCP 子进程成孤儿**（用户发现后台残留：套件每跑一轮漏一个 S93 的 mock，累积 22 个 + 4 对 `mcp-server-filesystem`，最早的 12-15）。根因是退出顺序：`/quit` 的 Goodbye 打在 `run()` 返回之前，而断连是最早注册、LIFO 下**最晚**跑的 defer；套件见 Goodbye 就 SIGTERM、用户见 Goodbye 就关窗口（SIGHUP），收尾期只对 SIGINT 免疫（`menu.ignoreInterrupt`）——ziv 死在 defer 链中途，`StdioTransport.close()` 永远到不了。修法：`mcp_connect.shutdownSessions`（摘桥 → 断连/组杀 → 销毁，幂等，顺带补上此前泄漏的 `sess.name`），三条退出路径（`/quit`、Ctrl-D / 双击 Ctrl-C、读输入出错）都在 Goodbye **之前**显式调，原 defer 退为兜底并改到 `reg` 之后声明（摘桥要注册表还活着）；套件 `close()` 先等 5 s 自然退出再 SIGTERM；S93 复刻"见 Goodbye 就杀"并断言 mock 不存活——**旧二进制红、新二进制 3 连绿**。**未解（用户裁定搁置）**：ziv 偶发卡在退出态（`ps` stat `Es`，父进程 1、无 tty、fd 已释放，残骸存活 10 天）——22 轮套件 3 次；纯退出压力 700 次、17 个有状态场景 85 次、最小 tty 竞态程序 600 次均未复现，本地无当时的套件日志。下次见到先 `sample <pid>` 抓全线程栈再杀（这次直接杀了，栈没了） | 单测 692/699；pty 99/99 |

**结果**：repl.zig 4660 → 2180 行，`run()` 2960 → 1695 行（剩下的是启动装配、提示符循环、回合收尾）；turn/ 新增 loop / pressure / takeback / overlay / wait 五个文件。P49 登记的「拆分没有护栏」已由 guards.zig 兜底：R1 / R2 基线为空，任何新的反向依赖即红。护栏 R3 仍 1 条（effort→registry）、R5 11 个环。

## P66 缺陷评估与修复批（2026-12-30）

起因：用户要求按 ziv 的定位（单人、本机、macOS 优先的终端编程代理）评估"缺陷清单里哪些值得修"，再用 dev-senior-blueprint 重排。**分析阶段推翻了三条我自己的结论**：热重载 UAF 与 task_store 读侧无锁在当前代码里不可达，知识图谱不是"只写不读"。

### 逐项结论（Value×Reach×Conf/Effort，证据见各行）

| 项 | Final | 结论 | 证据 |
|---|---|---|---|
| 工具批次并发反转 | 14.5 P0 | **修** | `orchestration.zig` 把批量大小喂给 `effectiveConcurrency(load, hw)`：8 核 16 个并行调用 3 个 worker、2 个反而 6 个 |
| `env -S` 破坏性判定 | 12.6 P0 | **修** | `effectiveVerb`（破坏性门）是 `effectiveCommand`（deny/ask 匹配）的早期简化版，少认 `env -S` / `timeout -k 5 10` / `caffeinate -t` |
| pty S70 偶发 | 17.8 P0 | **修** | 第一回合后直接 `clear_buf`，冻结行重绘再吐"完成"骗过第二次等待 |
| 巨石行数护栏 | 19.9 P0 | **修** | P49 真正痛点是"没有护栏地长"；R1–R5 同款 ratchet |
| 零引用声明清理 | 5.8 P1 | **修** | 3001 个顶层声明扫出 34 个零引用 + 3 个二阶孤儿 |
| 热重载 UAF | 0 | **撤回** | 热重载在提示符循环顶（回合间）；pump 线程 join-by-done；子代理 / 后台提取自建 provider——找不到并发持有者 |
| task_store 读侧无锁 | 0 | **撤回** | 子代理 `deny_tools` 禁全部 Task 工具；写工具 fail-closed 串行、读工具只与只读同波，分批器隔离——`task_get.zig:15` 注释已写明 |
| 知识图谱去留 | — | **不需要决定** | `KnowledgeGraph` 工具读启动快照（`repl.zig:643`）；只改了 `memory_ops` 的过时注释 |
| 波次 join 改信号量 | 0.4 P3 | 不做（见下方备注） | 活代码，不是缺陷；优化缺证据 |
| effort 后端 / Ollama / 快照 / op_log | — | 不修 | 后端是 GLM（OpenAI 兼容）effort 生效；快照全在内存；单机磁盘无感 |

### 执行

| 步 | 提交 | 内容 | 验证 |
|---|---|---|---|
| T1+T2 | `05a2b0e` | `bg_tasks.runningCount()`（不分配）+ `batchCap(hw) = effectiveConcurrency(runningCount(), hw)`；e_growth 公式不动 | 单测 +2（694/701）；S5/S13/S14 |
| T3 | `1870dcb` | `effectiveVerb(seg, buf)` = `effectiveCommand` 首 token，三处调用点各给 512 B 栈缓冲 | 表驱动 +7；S82/S89/S100 |
| T4 | `e1ff463` | S70 每回合等新提示符再清屏；断言前轮询 reqs ≤2 s，超时仍按实际数报 | S70 单跑 5 次 |
| T5 | `876bce9` | 34 + 3 个零引用声明、`fibonacciHash` / `retryDelay` 连测试；约 330 行 | 691/698（恰少 3 条 = 删掉的测试）；终扫零引用 2（`llm_mod` / `integration_tests`，测试收集 import，有意保留） |
| T6 | `b1e3686` | guards.zig 第三条：memory_ops 8560 / lineinput 5692 只减不增 | 加一行即红、恢复即绿 |
| T7 | 本笔 | 全量 pty + 本节 | 全量 pty **99/99 ALL GREEN**（最终二进制），mock 残留 0 |

**T5 教训**：`main.zig` 的 `llm_mod` / `integration_tests` 名字零引用但是测试收集 import，第一遍脚本删了它们——整套单测会静默空转。靠"测试总数恰少 3"核对才发现。已加注释；零引用扫描不等于可删。

**流程瑕疵（如实）**：T5 那笔用了 `git add -u`，当时工作区只有本次改动、内容无误，但违反"逐文件显式 add"的纪律，后续不再用。

**推送状态**：P65 的 25 笔已由用户推送（origin/main = `ca3de3c`）；P66 这 6 笔在本地，推送等用户指令。CI 首跑结果未核对。

## P67 多 agent 共享任务表（2026-12-30，用户裁定）

P66 把"task_store 读侧无锁"判为不可达而撤回；用户追问后改判：**隐患要修，而且要把多 agent 一起改**——子代理要能并发使用共享任务表，不是只靠单线程串行。同时用户要求：热重载那条只标注不修；图谱那条只改注释（P66 已改）。

**先纠正的前提**：子代理本来就并行（`agent_dispatch.zig:402`，`subagent_concurrency` 默认 4）。串行的只是两处：主线程里写工具的批次（一个 agent 自己的写按序，应该保持），以及 Task 工具对子代理整体禁用。

**用户拍板的三个决定**：① 子代理默认放开 TaskList / TaskGet / TaskUpdate，TaskCreate 只在父代理 dispatch 白名单里显式列出时可见（`opt_in_tools`）；② 状态只许前进（pending → in_progress → completed，允许跳级，同级幂等），回退报错；③ 共享读用普通互斥而非读写锁（任务几十条、临界区微秒级，读写锁只是多一种出错方式）。

| 步 | 提交 | 内容 | 验证 |
|---|---|---|---|
| T0 | `88f4a7e` | 热重载立即释放 provider 为何安全：标注在 `applyReloadedSettings`（重载在回合间、pump join-by-done、子代理/提取自建 provider；将来搬进回合内必须改走 retireProvider） | — |
| T1 | `0c64729` | TaskStore：四个读访问者全部持锁、render 全程持锁（`completedCountLocked` 供锁内用）、`find` 返回拷贝不再穿指针出锁、`update` 返回 `UpdateResult` 含 `regression`、TaskUpdate 工具按结果给原因。锁仍是自旋 + yield：Zig 0.17 没有不依赖 Io 的 futex 互斥（`std.Io.Mutex.unlock` 要 Io 实例），全局单例拿不到 | 单测 +1：4 线程 × 60 轮 create/update/regression/render/count 交替；693/700 |
| T2 | `41c2b61` | `deny_tools` 去掉四个 Task 工具，`opt_in_tools = {TaskCreate}`；`toolVisible` 的唯一放宽方向；两份子代理提示改口；USAGE 禁入清单 12 → 8 | S101 新增（见下）；S14/S76/S85 绿 |
| T3 | 本笔 | 全量 pty + 本节 + DESIGN 对账 | 全量 pty **100/100 ALL GREEN**（含 S101），mock 残留 0 |

**S101**：两个子代理并行 TaskCreate → TaskList → TaskUpdate（各标完自己建的），白名单派发的工具清单恰好 `["TaskCreate","TaskList","TaskUpdate"]`；不带白名单的只读派发看得到 List/Get/Update、看不到 TaskCreate；`/run TaskList {}` 显示 2/2 completed、id 不冲突。写 S101 踩的两个 mock 坑记下备查：TaskUpdate 的 `taskId` 在 schema 里是**字符串**（TaskGet 的 `id` 是整数——两个工具类型不一致，模型容易写错，值得统一，本批没动）；认子代理只能看 user 消息，TaskList 的工具结果里两个名字都在。

**没做 / 如实**：主线程批次里写工具仍 fail-closed 串行（一个 agent 自己的写按序是对的）；`taskId` 字符串 vs `id` 整数的不一致没动；子代理请求体多 3–4 个工具定义（每请求多几百 token）。

**备注：工具批次的波次调度（`orchestration.zig:100-118`）——是什么、为什么不动、什么时候再看**

- 是什么：并行工具批次的执行路径，**活代码**。一波最多 `batchCap(hw)` 个调用同时起线程，整波 join 完才开下一波。每次同波里有多个只读工具（Grep / FileRead / Bash 并发安全标记的工具）就走它。
- 潜在问题（convoy）：一波里最慢的调用决定整波的结束——其它调用早完了也要等。换成计数信号量（谁完事谁补位）理论上吞吐更高。
- 为什么不动：**没有证据表明这是瓶颈**。慢调用占比要看真实回合里并行批次的耗时分布；`scripts/bench/` 目前没有这项统计。为一个没量过的问题改并发模型，是拿已验证的路径（pty S5/S13/S14 + 单测）换一个假设。
- 触发条件：`bench/` 加一项"并行批次里最慢调用 / 其余调用耗时比"，真实回合抽样中比值 > 5（即慢调用占波时 80% 以上）且并行批次占回合时间 > 20% 时再做。
- 做的话怎么改：`std.Thread.Semaphore` 初始 `cap`，每个调用起前 `wait()`、结束后 `post()`；线程仍一调用一线程、join 全部；单测断言"同波并发数 ≤ cap"。

## P68 任务 id 两个工具口径统一（2026-12-30）

写 S101 时发现：`TaskUpdate` 的字段叫 `taskId`、schema 写字符串（v0.3.0 初始提交 `08fd054`，照搬 Claude Code 的 TaskUpdate）；`TaskGet` 叫 `id`、写整数（`fa3820b`，照 BgTask 的惯例）。两次独立加的工具各照各的惯例，没有设计理由。TaskList 显示的是 `#3`，模型自然传 `3`——传整数给 TaskUpdate 直接 "Missing required field"，白费一轮；多 agent 下子代理标完成会经常撞上。**值得修**：`task_store.parseTaskId` 两键名（`taskId` / `id`）、两类型（整数 / 数字字符串，浮点整值也收）都接受，≤ 0 与非数字视为无效；两个工具改用它，schema 标 `["string","integer"]` 并互相注明别名。单测 +1（S101 的 mock 改为故意传整数，端到端锁定）。USAGE 的 `TaskGet {"id":1}` / `TaskUpdate {"taskId":"1"}` 示例仍有效。
