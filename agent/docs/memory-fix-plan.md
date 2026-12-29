# ziv 记忆修复批次（memory-fix）— 计划与落地记录

> 源起：2026-11-27 对 ziv 记忆机制的三轮源码核对（机制梳理 → /triage →
> /rca）。结论：短期记忆的根因是「压缩是原地改写，原文没有取回通道」；
> 长期记忆的根因是「没有使用信号——写进去靠兜底直写、读出来只靠启动
> 注入一次、遗忘只看年龄」。本批次在**不动核心逻辑**的前提下修掉这些。
>
> 基线：`f18d740`（`agent/` 与本地 `main` 的 `0095cb7` 逐字节一致）。
> 单测基线 **456 pass / 5 skip / 0 fail**（461，`zig build test`，47s）。

## 0. 约束

**不动的（核心逻辑）**

- φ / e / π 三件套：注入排序（0.5×e 衰减 + 0.5×余弦）、φ 浓缩比、
  压缩梯子阈值（75% / 92% / 45%）、反思触发节奏。
- 注入预算（`memory_budget_tokens` + 窗口系数）与记忆块的行格式。
- 权限管线 6 步、工具编排、hooks 顺序。
- 延迟提取的两档开关（`ZIV_EXIT_EXTRACT_MS`）与存档/补提的文件交接。
- 洞察质量门（P5）：启发式洞察经 LLM 校验后入库的双态 e2e 原样保留。
- 数据库 schema：不加列、不删表、不改约束——旧库直接可用。

**兼容**

- 无 API key 的用户：退出的关键词兜底照旧（pty 套件就是这条路），
  只是从此只存触发词所在的那一句。
- 已库里的记忆不迁移、不清洗；新的清理规则只影响今后的定时任务。
- 命令面、settings 键、环境变量名都不变；新增的只有两个工具。

## 1. 批次范围

| # | 方向 | 改动 | 主要文件 | 状态 |
|---|---|---|---|---|
| 1 | 写入 | 延迟档下有模型可用时不再跑关键词兜底，只存档转录 | `session/memory_ops.zig` `repl.zig` `commands/dispatch.zig` | ✅ |
| 2 | 写入 | 关键词兜底只存触发词所在的句子；跳过 harness 代注入的帧 | `memory/extraction.zig` | ✅ |
| 3 | 写入 | 模型提取与存档的输入去掉 system 消息与注入帧；工具结果只留头部 | `session/memory_ops.zig` | ✅ |
| 4 | 写入 | 注入上限与写入上限对齐（600 B）；名字是内容前缀时不重复输出 | `memory/injection.zig` | ✅ |
| 5 | 写入 | 没有质量门可用的档位不再把套话洞察直接入库 | `session/memory_ops.zig` | ✅ |
| 6 | 写入 | `/diagnose` 仅因「没注入记忆」得出的根因不入库 | `session/memory_ops.zig` | ✅ |
| 7 | 遗忘 | 注入即续期（接上从未被调用的 `touch`）；清理覆盖全库；`user` 类不自动清；清理只在本会话注入过之后跑 | `memory/episodic.zig` `session/memory_ops.zig` `repl.zig` | ✅ |
| 8 | 读取 | 记忆块推迟到第一条消息之后再建，以这条消息为锚点 | `repl.zig` | ✅ |
| 9 | 读取 | `/clear` 后下一条消息重新注入 | `repl.zig` `commands/dispatch.zig` | ✅ |
| 10 | 读取 | 每回合按当前消息检索相关记忆，走请求尾注；命中即续期 | `memory/injection.zig` `session/memory_ops.zig` `repl.zig` | ✅ |
| 11 | 短期 | 模型摘要式压缩也提炼关键事实（原先只有截断式做） | `turn/history.zig` | ✅ |
| 12 | 短期 | `/clear`、`/skill reload` 重建系统消息时不再丢块 | `commands/dispatch.zig` | ✅ |
| 13 | 短期 | 反思带的是最近 8 条事件（原实现取最早 8 条）；子代理折叠保留头部 | `task/event_bus.zig` `agent/subagent.zig` | ✅ |
| 14 | 原文 | 新增只读工具 `ToolRecall`：按编号取回本会话任意一次工具输出的全文 | `tools/tool_recall.zig` `checkpoint/op_log.zig` `repl.zig` | ✅ |
| 15 | 笔记 | 新增只读工具 `SessionNotes`：模型自写的会话笔记，随请求尾注回显，不进历史、退出时进入提取输入 | `tools/notes_store.zig` `tools/session_notes.zig` `tools/registry.zig` `repl.zig` | ✅ |
| 16 | 其它 | `/context` 口径、`fork` 切片配对修复、技能 `when_to_use` 进清单、`agent` 工具的 `max_turns` 描述 | `commands/history_cmds.zig` `tools/agent_dispatch.zig` `skills/loader.zig` | ✅ |
| 17 | 文档 | USAGE / DESIGN 对账表 / TODO / repo-layout / 本记录 | — | ✅ |

## 2. 落地要点与设计偏差（As-Built）

**#1 退出的两档决策收敛成 `memory_ops.sessionEndExtraction`**（三处调用点
原先各抄一份）。延迟档：`llmExtractionPossible(cfg)` 为真 → 只存档；
否则关键词兜底 + 存档。同步档语义不变。

**#2 一条消息最多一条事实，内容是触发句**。三类触发的优先级不变，所以
每条消息出的事实条数也不变（原先三类内容相同、被去重成一条）。
harness 帧 = user 角色、首文本块以 `<system-reminder>` 或 `[Skill: ` 开头。

**#3 提取专用转录 `renderExtractionTranscript`**：跳过 system 与 harness
帧；工具调用参数、工具结果各留 400 B 并带 `…[truncated]`。副作用是好的：
只敲命令、没有对话的会话转录为空，低于 200 B 存档门槛，不再白存档、白付
一次模型调用（pty S28 ④）。**提取仍只看转录末尾 24K**——工具输出截头后
窗口里能装下多得多的对话，但不是"完整对话"（见 §5）。

**#4** `injection.MAX_CONTENT_BYTES = 600`，解析器（`parseExtractionReply`）
与注入共用。行格式：名字是正文前缀时输出 `- [类型] 正文`，否则
`- [类型] 名字: 正文`。预算效应：默认 1200 token（×窗口系数）下，中文长
事实每条约 150–300 token，能装 4–13 条；兜底不再整条入库后，条数会回来。

**#5 设计偏差**：核对时发现质量门是带双态 e2e 的既定设计
（`tests/agent_e2e.zig` "P5 quality gate"），所以**没有**改成"规则洞察一律
不入库"，只堵了漏口：flash / 本地档与无 provider 原先不经质量门直接入库，
现在不入库。`runReflection` 的 `store_heuristic` 参数随之冗余，已删。

**#6 设计偏差**：学习闭环（§九 step 5）保留，只在"根因是 memory_retrieval
且本会话没注入过记忆"时跳过入库——这种根因来自埋点写死的 0.3 置信度。

**#7 设计偏差（与 /rca 当时的说法不同）**：/rca 时我建议"记访问只加计数、
不动更新时间"。落地时发现清理任务的候选口径就是 `updated_at`（"30 天没
更新"），不刷新时间就得再引入一套"最近使用时间"。最终按原设计本意接线：
`touch()` 同时加访问次数、刷新更新时间（**注入即续期**）。当时担心的
"被注入的记忆永远最新、新记忆排不进来"不成立：排序是 0.5×新鲜度 +
0.5×词面余弦，新旧记忆的新鲜度都饱和在 1，胜负在余弦。
配套三处：清理候选从 `retrieveRecent(200)` 改为全库过期查询
（`retrieveStaleArena`，旧的在前、排除 `user` 类）；`deleteByIds` 按 500
个 id 分批；`MemoryDecayCtx.injected` 闸——cron 在提示符循环顶的首次触发
直接返回，第一次注入之后由 `repl` 补跑一次（先续期、后清理）。
在这套口径下：库小到预算装得下 → 每条每次会话都被注入 → 永不过期；
库大到装不下 → 没被注入/检索到满 30 天的才进候选，按 e 衰减 × 访问次数
从弱到强清。

**#8/#9/#10** `repl.injectMemoryBlock`（取 1000 条 → 排序 → 预算 → 追加到
system 消息末尾 → 入选条目全部 `touch`）。记忆块在末尾而不是原来的第 2 块：
此时本会话还没发过任何请求，前缀缓存无代价。首条消息前先调一次
`collectPendingExtraction`——上次会话的补提若已落盘，赶得上这次注入。
`/clear` 复位 `mem_injected` / `mem_block_rebuilt` / 话题基线 / 去重清单。
按问题检索 `memory_ops.retrieveRelated`：全库 → 与消息的词面余弦 →
≥ 0.20 的最多 4 条 → 尾注文本，接在原有尾注之后（原有三段字节不变）；
命中即 `touch`。`topicVectorOfLastUserTurns` 同步跳过 harness 帧。

**#11** `compactHistoryKeep` 多一个 `facts: *?[]u8` 参数；旧段被摘要替换
**之前**先 `mergeKeyFacts` + `applyFactsUpdate`。提炼失败不拦压缩。

**#12** `/skill reload` 只替换清单块（按指针身份找旧清单，原位换、新清单
为空则去掉、原本没有则追加）；`/clear` 无条件重建 system 消息：提示词重
build、保留技能清单 / 规则 / 计划块、摘掉记忆块（等下一条消息重注入）、
关键事实块释放并清空槽位（原实现从消息里丢了它、槽位却还留着）。

**#13** `getRecentEvents` 按 FIFO 下标取 `count-1-i`；`foldStaleResults`
（子代理）保留 256 B 头 + 标记，已折叠过的不再折。

**#14** `OperationLog.recordTool` 在 `record` 之上多带 `tool_use_id` 并标记
`recallable`；`ToolRecall` 是带 REPL 上下文的动态工具（ctx = 操作日志）。
**实施中发现**：ToolRecall 自己也被记了进去，`n=1` 永远指向上一次取回的
结果（pty S28 第一版就栽在这）——`recordTool` 对 `ToolRecall` 直接返回
不入库。数据源是会话级内存：重启后不可用；子代理不可见（deny 清单）。

**#15** `notes_store`（进程级单例，4 KiB 上限，自旋锁）+ `SessionNotes`
静态工具（内置工具 17 → 18）。只碰内存 → 按只读口径放行（plan 模式可用，
同 ScheduleWakeup）。回显接在尾注末尾，提示符处重建、回合内冻结；提取转录
末尾带笔记段，关键词兜底也扫它；`/clear` 清空。子代理不可见。

**#16** `/context` 改用 `effectiveContextCeiling` + 校准后的估算，阈值行
改成"75% 起压 / 92% 应急"；`forkTail` 两头按配对修边界（`agent` 调用本身
就是父历史末尾那条悬空的 tool_use）；技能清单带 `(when: …)`，截断回退到
UTF-8 边界；`agent` 工具描述里的 `max_turns` 改成 1-16（代码上限 `MAX_TURNS`
自 F4a 起是 16，描述一直写着 1-10）。

**实施环境**：Zig 0.17.0 已无 `**`（数组重复）运算符，测试里改用运行期
填充或 `++`。仓库在基线就不是 `zig fmt` 全干净的（15 个文件有漂移，含本次
改到的 6 个）；本次没有整文件重排（避免无关 diff），新增的 4 个源文件
fmt 干净，改动行里只有 `ReplCtx` 初始化块内与邻近行同样风格的缩进。

## 3. 验收

- **单测**：`zig build test` → **476 pass / 5 skip / 0 fail**（481，基线 461；
  新增 20 条）。
- **pty 端到端**：`python3 scripts/pty_suite.py` → **29/29 ALL GREEN**
  （原 27 条全过；新增 S28、S29）。
- **没有做的**：真实网关下的人工对话验证（会消耗模型额度）。S29 用 mock
  网关在 wire 上验证了注入时机与内容，但"模型实际会不会用 SessionNotes /
  ToolRecall"只有真模型才能回答。

## 4. 防回退锚点

| 锚点 | 锁定的行为 |
|---|---|
| `memory_ops` "session end: with a model only the transcript is archived…" | #1 两档决策；存档里没有系统提示；兜底只存那一句 |
| `memory_ops` "extraction transcript drops system/harness frames…" | #3 转录不含 system / plan 契约 / 技能正文；工具体截头；空会话不存档 |
| `memory_ops` "decay sweep waits for injection…" | #7 未注入不清理；清 38.2%；`user` 类不动；`touch` 续期 |
| `memory_ops` "retrieveRelated returns topical memories…" | #10 命中进尾注并续期；exclude 生效；无关不召回 |
| `memory/extraction` "keyword extraction stores the trigger sentence…" | #2 只存触发句；一类一条；超长按 UTF-8 边界裁 |
| `memory/episodic` "stale query covers the whole store…" | #7 全库候选、排除 user、分批删除 |
| `memory/injection` "injected content keeps the whole fact…" / "tracked build reports…" / "rankRelated…" | #4 600 B 不截；#7 入选 id；#10 排序与阈值 |
| `turn/history` + `tests/agent_e2e` "hybrid compact E2E…" | #11 摘要路径也带出关键事实 |
| `task/event_bus` "getRecentEvents returns the NEWEST n events…" | #13 |
| `agent/subagent` "foldStaleResults keeps a head…" | #13 |
| `tools/tool_recall` / `tools/session_notes` / `tools/notes_store` 的模块测试 | #14 #15（含 ToolRecall 自己不入清单） |
| `tools/agent_dispatch` "forkTail repairs tool pairing…" | #16 |
| `skills/loader` "manifest carries when_to_use…" | #16 |
| pty **S28** | ToolRecall 取回 20 KB 输出的末尾；SessionNotes 追加→回显→`/clear` 清空；`/context` 新口径；只敲命令的会话退出不存档 |
| pty **S29** | 首条消息前零请求；首条消息注入记忆块；块外相关记忆走尾注；笔记回显；`/clear` 后重新注入、旧块与笔记不残留 |

## 5. 明确不做 / 后续

> 2026-11-27 续批（用户："前面的任务做完了么？没做完继续"）：对照最初的
> 问题表，#4 的"事实也查重""用完整对话"与方向 7 当时被推迟、未完成。
> 续批把它们补上，见 §6；本节只保留仍然不做的部分。

- **真正的"换个说法"查重**：续批 #18 做的是词面方法能做的那部分（近乎
  原句 / 改了值 / 否定翻转）。同一件事的两种措辞（「用户希望回复使用中文」
  对「用户希望所有回复都使用中文」）识别不了，仍是新增；短句里改了一个值
  （「偏好中文回复」→「偏好英文回复」）也不合并。要再往前走，得让模型来
  判（提取时把库里相关的旧条目一并给它），或者换语义向量。
- **来源**：`/memory show` 只能答"哪条链路写的"（会话提取 / 反思 / diagnose
  / research / 未记录）。没有"哪个会话、哪条消息"的出处列——加列要动
  schema，另批。
- **提取覆盖的范围**：续批 #19 覆盖最新的 8 × 24K（≈192 KB）；更长的会话
  仍然丢最旧的部分。
- **图谱与工作记忆层**：仍是只写不读；接入检索还是降级，等有度量数据再定。
  （2026-12-11 更新：三处都接了读路径——工作记忆 = 本会话规矩、图谱有
  `/knowledge` 与 `KnowledgeGraph` 工具、记忆有 `MemorySearch`；见 TODO P55 / P57。）
  2026-12-10 起关键词兜底与 `/research` 不再往图谱写节点（前者写的是事实
  前 48 字节的复制品、后者是孤立节点）——图里只剩模型提取的实体与关系。
- **语义向量**：词面哈希保留；换嵌入模型要先有离线对比基线。2026-12-10
  起有了一份（`scripts/memory-baseline.json` + `memory_baseline.zig`，§9）：
  它量的是词面方法的极限，换语义向量之后拿同一份样本重跑对比。
- **`ziv -p` 与子代理的记忆**：不做注入（无头场景启动优先）。
- **度量基线**（/triage 的"路线 0"）：两批都用单测 + pty 锚点代替了真实
  数据基线——机器上没有可取样的真实记忆库。真实使用一段时间后值得量
  一次：每会话入库条数、查重里"新增 vs 原地更新"的比例、注入命中率、
  清理量、用户层里误入的项目约定。
- **schema 清理**（`conversations` / `messages` / `embeddings` 三张遗留表、
  `embedding_id` 列）：动 schema 需要迁移方案，另批。

## 6. 续批：补完最初问题表里被推迟的三行（2026-11-27）

**范围来源**：最初那张"问题 / 位置 / 改法"表里的三行——方向 4 的
"事实入库不做语义查重 → 事实也查重"、"只提取转录末尾 24,000 字节 →
用完整对话"，以及方向 7 "分层和用户控制 → 分会话、项目、用户三层，
加删除和置顶命令"。

**续批的约束**（在 §0 之上再加三条）

- 数据库 schema 仍然不动：置顶复用现有的 `scope` 列（`'private'` →
  `'pinned'`），不加列、不加表。新增的只是用户层的一个库文件（同一套表
  结构，放在用户数据目录）。
- 用户层不可用（没有 HOME、目录 / 库打不开）时，一切退回"只写项目层"——
  与旧版行为一致。
- 旧库里的记忆不搬家：各项目库里已有的 `user` 类条目留在原地，照旧注入。

| # | 方向 | 改动 | 主要文件 | 状态 |
|---|---|---|---|---|
| 18 | 写入 | 事实入库查重：近乎原句、否定翻转 → 原地更新（id / 置顶 / 访问次数都保留）；其余照旧新增 | `memory/fact_dedup.zig`（新）`session/memory_ops.zig` `memory/episodic.zig` | ✅ |
| 19 | 写入 | 提取覆盖完整对话：转录按 24K 分窗（按消息行对齐），从最新往前逐窗提取，最多 8 窗；模型回复支持多段 JSON 合并 | `session/memory_ops.zig` | ✅ |
| 20 | 用户控制 | `/memory` 子命令 list / search / show / pin / unpin / forget；置顶 = 注入时排最前 + 不进自动清理 | `memory/episodic.zig` `memory/injection.zig` `session/memory_ops.zig` `commands/dispatch.zig` `util/slash_commands.zig` | ✅ |
| 21 | 分层 | 用户层（跨项目）：模型提取的 user_preference 写进用户级库，与项目层一起参与注入和检索；`/memory user\|project <id>` 在两层间移动 | `memory/types.zig` `memory/memory.zig` `memory/episodic.zig` `repl.zig` `session/memory_ops.zig` | ✅ |
| 22 | 多窗口（顺带修复） | 缓存 SELECT 读到第一行就返回、不 reset → 连接的读事务从启动起一直挂着、快照定格：同项目两个 ziv 互相看不到对方存的记忆，对方写过之后本窗口写入失败 | `knowledge/graph.zig` `memory/episodic.zig` | ✅ |

### 6.1 落地要点（As-Built）

**#18 事实查重**

- 判定在 `memory/fact_dedup.zig`（纯函数，自带标定回归）。入库入口是
  `memory_ops.storeFact`，模型提取与关键词兜底两条路径共用。
- 规则（只在同一事实类型之内比；先归一化——去标点空白、全角转半角、大小写）：
  - **近乎原句**：编辑相似度 ≥ 0.85，或短的是长的子串（且 ≥5 个码点）
    → 同一件事。否定标记没变 = 原地更新、正文留归一化后较长的一条；
    否定标记只出现在一边 = 被推翻，以新说法为准。
  - **中间带**（相似度 ≥ 0.60）且否定翻转 → 以新说法为准。
  - 其余 → 新增（原行为）。
- 为什么不直接套词面余弦的 0.35：实测短句上"该合并"与"不该合并"完全
  重叠——只差一个标点 0.83、两个不同函数的参数 0.80、改了一个值 0.57。
  编辑距离分得开（长句改一个词 0.91–0.98，两条只差半句的规则 0.82）。
  词面余弦（≥0.20）只做预筛，不参与判定。
- **删掉的一条规则**："相差 ≤2 个字也算近乎原句"（初稿对 ≥6 个字的句子
  成立，中途想改成 ≥10）。删因：短句上它会并掉「回复用中文」/「注释用
  中文」，长句上会并掉「构建产物在 dist 目录」/「测试产物在 dist 目录」，
  而它能多抓到的只是十来个字、改两个字的"改了值"。取舍是宁漏勿错——漏
  合并多留一条旧说法（有 `/memory forget`），错合并永久丢一条真事实。
  pty S30 的 mock 回的三条"同句式换词"事实把这个撞了出来。
- 原地更新保留 id / 置顶 / 访问次数 / 创建时间，向量索引重算；同一批里
  跨窗口重复的事实对得上（每批一个查重索引）。命中多条历史近似重复时
  只更新最像的一条，不做存量清理。
- 写入语句从 `INSERT OR REPLACE` 改成 upsert：同一 id 再写时其余列照旧
  覆盖，只有 `scope`（置顶状态）保留——REPLACE 是先删后插，会把置顶打回去。

**#19 分窗提取**

- `extractionWindowsInto`：按消息行对齐（名义起点后移到下一个 `"\n["`，
  对齐后不足半窗就不对齐），UTF-8 边界兜底；相邻窗口首尾相接。
  `extractableTranscript` 取最新一头往前最多 8 窗。
- `llmExtractReplyTexts`：最新一窗一定提取；之后每开一窗前，同步档按
  上一窗的耗时估计能否在死线前完成，来不及就停，带着已完成窗口的结果
  收工（原先超时 = 整份作废、退回关键词兜底）。旧窗口中途失败同理。
  延迟档（默认）在后台线程里跑，不设死线。
- `parseExtractionReply` 逐个取顶层 JSON 对象（跳过字符串里的花括号；
  落单的 `{` 跳过继续找），合并去重，上限 48 / 30 / 40。
- 存档（`.ziv/pending_extract/*.txt`）从"末尾 24K"变成"会被提取的那一
  段"；存档与回复的读取上限 64K → 256K。
- 代价：转录 ≤24K 的会话仍是一次调用；更长每 24K 多一次，最多 8 次。
- 提示词补了一句分层口径（见 #21）。**这句没有用真模型验证过**——会
  消耗额度，也没有拿到授权。

**#20 `/memory` 与置顶**

- 子命令 list [N] / search / show / pin / unpin / forget / user / project；
  id 前缀匹配（≥4 位十六进制，两层都找，歧义时列出候选）。
- 置顶复用现有 `scope` 列（`private` ↔ `pinned`），schema 不动。注入时
  `buildMemoryBlockTracked` 在分数排序之后做一次稳定前移——分数与排序
  逻辑不变，只是置顶的先花预算；清理候选加 `scope <> 'pinned'`。
- 命令目录里 `/memory` 的 args 写成 `[list|search|pin|forget|…]`。补全
  弹窗里回车是"采纳补全再提交"，带 args 的命令采纳后是 `"/memory "`
  （多一个空格）——dispatch 两种写法都认，S24（补全弹窗）不受影响。

**#21 用户层**

- `MemorySystem` 多一个可选的 `user_mem`（`~/.local/share/ziv/memory.db`，
  `$XDG_DATA_HOME` 可改），同一套表结构；`repl` 启动时打开，打不开就是
  没有这一层。
- 没有用户层时 `storeOf(.user)` 回落到项目层：所有读写都还是"只写项目
  层"的旧行为，调用方不必到处判空。
- 注入候选 = 项目层最近 1000 条 + 用户层全部（按更新时间归并）；按问题
  检索、续期、清理都按层路由；清理对两个库各跑一遍（搬进用户层的非
  user 类条目同样会过期）。
- **路由口径**：只有模型判成 `user_preference` 的进用户层。关键词兜底
  看见"不要 / 总是"就判偏好，判断不了是否跨项目——一律留在项目层（想
  提升用 `/memory user <id>`）。旧库已有的 `user` 类条目留在原项目库。
- 风险如实记：模型可能把项目内的约定判成 `user_preference`，于是出现在
  所有项目里。用 `/memory list`（`U` 标记）查，`/memory project <id>` 搬回。

**#22 挂起的读事务（顺带修复，存量 bug）**

- 现象：pty S30 在 ziv 运行期间从外部往 `memory.db` 插行，`/memory` 看
  不到。换成**两个 ziv 进程**复现：B 退出时存了一条，空闲的 A 整个会话
  都报 0 条；Python 和新起的进程都读得到。
- 根因：启动路径上图谱扫描的 `nodeCount()`（`SELECT COUNT(*)`）读到第一
  行就返回、从不 reset。停在 `SQLITE_ROW` 的语句让连接的隐式读事务一直
  开着，之后所有读都落在启动那一刻的快照上。同一写法在 `graph.zig` 有
  5 处；本批新写的 `episodic.count()` 照抄了，一并修（`acquire` 的下一行
  `defer x.reset()`）。
- 第二层后果（单测实证）：读事务停在旧快照上的连接，在别的连接提交之后
  再写入，直接报 `database is locked`（`SQLITE_BUSY_SNAPSHOT`，不等
  busy_timeout）。也就是同项目开两个窗口时，先开的那个在对方写过记忆
  之后，自己退出时的记忆提取静默失败。单窗口使用没有第二个写入方，
  所以一直没暴露。
- 一次性语句（`prepare` + `defer finalize`）没有这个问题。

**测试套件本身（顺带修复）**

- pty S15 的"hermetic HOME"一直没生效：它改好了 `env` 字典，却用
  `os.execv` 启动——execv 用的是进程现有环境，改过的字典根本传不进去。
  后果：这个场景历来都是用**真实 HOME** 启动 ziv（会读到用户级的
  settings / keys）。续批加了用户层之后，它开始在每个开发机的
  `~/.local/share/ziv/` 下建 `memory.db`——2026-11-27 在本机被收尾检查
  发现（只有表结构，创建之后没有再写过）。改成 `os.execve`。
- 排查办法留档：把外层 HOME 指到一个空的假目录、逐个场景跑，看哪个场景
  往假目录里写了东西（30 个场景只有 S15 中）。
- 另一条踩过的坑：pty 驱动不能拿提示符 `ziv[` 或占位文字
  "Type your message" 当"命令执行完"的标记——前者每敲一个字母都会出现，
  后者只在空编辑器首次绘制时有。要等命令自己的输出标记。

### 6.2 验收

- 单测 `zig build test` → **492 pass / 5 skip / 0 fail**（497；第一批结束时
  是 476 / 481）。
- pty `python3 scripts/pty_suite.py` → **30/30 ALL GREEN**（新增 S30）。
- **没有做的**：真实网关下的人工对话验证。S30 的 mock 证明了"分窗逐次
  请求、回复合并入库、用户层与置顶进请求体"这条管线；模型是否按新口径
  判 `user_preference`、长会话里 8 次调用的实际耗时与额度，只有真模型能答。

### 6.3 防回退锚点

| 锚点 | 锁定的行为 |
|---|---|
| `memory/fact_dedup` 五个模块测试 | #18 标定矩阵：近乎原句 / 否定翻转 / 不同事实 / 换说法与短句改值不合并 / 归一化与预筛 |
| `memory_ops` "storeFact merges near-verbatim repeats in place…" | #18 原地更新保留 id、访问次数、置顶；同批跨窗口去重；不同类型不比 |
| `memory_ops` "extraction windows are contiguous, newest-first…" | #19 分窗对齐、上限、UTF-8 边界、真实口径 8 × 24K |
| `memory_ops` "parseExtractionReply merges several JSON objects…" | #19 多段合并、去重、落单花括号、坏段跳过 |
| `memory_ops` "LLM facts route user_preference to the user tier…" | #21 路由口径 |
| `memory_ops` "/memory subcommands: list, search, show…" | #20 / #21 子命令全流程 |
| `memory_ops` "decay sweep runs per store; user rows and pinned rows are exempt" | #20 / #21 |
| `memory/episodic` "pin survives re-store; in-place update…" | #18 / #20 upsert 保留 scope、原地更新、置顶不进清理 |
| `memory/memory` "MemorySystem tiers…" | #21 两层合并读取、无用户层回落、按层搬 / 删 / 续期 |
| `memory/memory` "a paused single-row SELECT must not pin the read snapshot" / "why single-row reads must reset…" | #22 |
| `memory/injection` "pinned entries lead the block…" | #20 |
| pty **S30** | 逐窗请求 ×3 且三窗事实全部入库；`/memory` 子命令；用户层注入 + 置顶排第一行（wire）；关键词兜底只进项目层；无模型路径的存档 |

## 7. 修复批：审查发现的问题（2026-11-27，/code-review-skill 后）

四路并行审查（存储/查重、提取管线、REPL 接线、工具层）+ 主线逐条核实。
计划内 21 项修复，分四组；明确不做的在 7.5。

### 7.1 A 组：崩溃与数据丢失（🔴）

| # | 问题 | 修法 | 文件 |
|---|---|---|---|
| A1 | `/skill reload` 越界写 → panic（容量少算 1；pty 无技能场景所以全绿没抓到） | 弃手写循环，复用三个已有原语：换块 `swapMemoryBlockText` / 删块 `removeSystemBlockByText` / 加块 `appendSystemBlock`；四种组合补单测 | `commands/dispatch.zig` `turn/history.zig` |
| A2 | 被截断的提取回复 = "成功、0 条事实"：存档被删、打印"已完成并入库"、绕过重试与兜底 | ① `llmExtractReplyText` 见 `stop_reason == .max_tokens` → 该窗按失败处理；② 解析器对未闭合的外层对象**抢救 facts 段**（找完整的 `"facts":[…]`），抢救不出且最终 0 条 → 报错走重试/兜底；③ 入库 0 条不再打印"已完成"；全部写失败时不删档 | `session/memory_ops.zig` |
| A3 | 查重错合并丢真事实（改值留旧 / 包含+否定 → 丢细节 / "无状态"误判翻转 / 并列事实并一条） | **收紧为只做无损合并**（用户裁定方向"宁漏勿错"）：归一化相等 → 同一件；否定剔除后相等且否定翻转 → 以新为准；子串包含（否定同侧）→ 留长的一条；**其余一律 distinct（两条都留）**。"改了值不再自动合并"——旧值用 /memory forget 清。否定词表去掉"无"（无状态/无符号误伤），补英文缩略否定（can't/won't/isn't + 弯撇号） | `memory/fact_dedup.zig` |

### 7.2 B 组：跨层与状态（🟡）

| # | 问题 | 修法 | 文件 |
|---|---|---|---|
| B1 | 已有偏好再提取 → 两层各一份（id 相同，/memory 无法定位） | `storeFact` 目标层未命中时再到项目层索引里找；命中**原地更新项目层那条**（不新增用户层副本；/memory project 的裁定随之变粘） | `session/memory_ops.zig` |
| B2 | `/memory` 对两层同 id 永远歧义 | id 前可带层字母（`/memory forget U 1075…`）；歧义列表每行标 P/U | `session/memory_ops.zig` |
| B3 | `/resume` 不复位会话级状态（笔记/事实块/话题基线/epoch）；被换走的对话不提取 | 对齐 /clear：先 `sessionEndExtraction`，再 notes.clear、摘事实块、复位注入状态、`log.bumpEpoch()`、ToolRecall 起点前移 | `commands/dispatch.zig` |
| B4 | `/clear`/`/resume` 后 ToolRecall 仍能取到之前对话的输出（含 .env） | 操作日志加 recall 起点：清空/换会话时 `setRecallFloor()`，列表与取回只看起点之后（**产品默认按信任边界处理**，报告中标注可回退） | `checkpoint/op_log.zig` `commands/dispatch.zig` |
| B5 | 技能帧整条跳过，用户 `Task:` 原话进不了提取/话题向量 | `isHarnessFrame`/`skillTaskText` 提到 `llm/message.zig` 共享；`[Skill:` 帧只丢技能正文，保留 Task 段 | `llm/message.zig` `session/memory_ops.zig` `turn/history.zig` |
| B6 | 关键事实提炼不过滤 harness 帧（plan 契约句会被钉进事实块） | `mergeKeyFacts` 用同一个 helper 过滤（技能帧保留 Task 段） | `turn/history.zig` |
| B7 | 清理：/clear 后每次首注都补跑一轮（复利）；补跑排在检索续期之前 | MemoryDecayCtx 加 `catchup_done`（每进程至多补跑一次）；补跑挪到本回合检索之后 | `session/memory_ops.zig` `repl.zig` |
| B8 | 笔记回显整回合冻结——回合内压缩后看不到自己写的笔记 | notes_store 加代次计数；agent 循环每轮迭代按代次重建尾注的笔记段（尾消息本就逐轮变化，无缓存代价） | `tools/notes_store.zig` `repl.zig` |
| B9 | ToolRecall 编号跨回合漂移，续读可能静默取错输出 | 入参加 `id`（稳定的 tool_use_id，列表与头行都带）；`n` 保留并注明会漂移；分页三处边缘（起点 UTF-8 回退、limit 下限、越界说明） | `tools/tool_recall.zig` `checkpoint/op_log.zig` |
| B10 | `/compact phi` 永不可达（空操作，存量） | φ 分支挪到通配分支之前 | `commands/dispatch.zig` |

### 7.3 C 组：资源与管线健壮性（🟡/🟢）

| # | 问题 | 修法 |
|---|---|---|
| C1 | ToolRecall/SessionNotes 每次调用泄漏中间缓冲（smp_allocator，单测用 arena 测不出） | 格式化结果直接作为 output 返回，不再过 dupe；补 std.testing.allocator 泄漏测试 |
| C2 | `moveTier` 删源失败不回滚 → 两层各一份 | 删失败 → 删掉刚写入的目标行并返回 false |
| C3 | `/rewind` 弹出记录漏释放 turn_label/tool_use_id | op_log 加 freeRecord，deinit 与 rollback 共用 |
| C4 | 延迟提取管线的存量洞：无 key 也每轮起线程；早退泄漏 cfg（含 key）；.reply 非原子写；busy 置位晚于 spawn；collect 侧路径缓冲 160B | 调用点用 `llmExtractionPossible` 把关；早退 deinit；`.reply` 改原子写；busy 先置位；collect 路径改堆分配 |
| C5 | 同步档超时不做最后一次 state 检查；死线 <1s 显示"≤0s" | 循环后补查一次；显示改向上取整 |
| C6 | 提示词 300 chars vs 解析 600 B（中文 201-300 字被静默丢） | 提示词改 180 chars |
| C7 | 杂项：存档失败静默；解析死代码；merged 路径索引借用指针；decayStore 首库失败跳过第二库；置顶计数口径；SessionNotes set 报文自相矛盾；foldStaleResults 子串嗅探 + min_bytes；入口截断标记指向 ToolRecall（主会话）；清单加了 when 后预算变紧；相关记忆尾注缺"非新请求"框；`storeAt` 注释 | 各自小修，见 diff |

### 7.4 验收（计划）

- 单测：A1 四组合、A2 抢救/失败矩阵、A3 新查重矩阵（含全部此前错合并样例回归为 distinct/正确合并）、B1 跨层、B5 Task 保留、B6 过滤、C1 泄漏、C2/C3。
- pty：新增 S31（技能装载后 reload 存活 + 清单在 wire 上）、S32（截断回复：抢救入库或保档重试，不打印假成功）；S30 断言随 A3/B2 同步更新。
- 全量 pty + 单测重跑。

### 7.5 明确不做（本轮）

- 事实块并入提取输入（要动三处调用点签名，另批）。
- 子代理继承的父历史里指向 ToolRecall 的折叠标记（子代理被拒）——denial 文案已说明，重写继承块代价大。
- /undo、/rewind 不回退笔记；plan 模式的暂定笔记仍会进提取。
- 用户层全量读取无上限（量小是假设；等度量）。
- cron 触发轮次的清理先于该轮检索（只修了补跑的顺序；cron 81.5 分钟一轮影响小）。
- 真模型行为（截断频率、尾注语义、子代理是否尝试调用）。

### 7.6 As-Built 与验收（修复批）

**A 组**
- A1：dispatch 弃手写块数组重建，改用 swapMemoryBlockText / removeSystemBlockByText /
  appendSystemBlock 三原语的组合；四种组合 + "旧块不在消息里"兜底分支有单测
  （turn/history "manifest-block replacement…"）。pty S31 ① 装技能 reload 存活。
- A2：三层防线——`llmExtractReplyText` 见 `stop_reason == .max_tokens` 返回
  `ExtractTruncated`（该窗失败，走重试/兜底）；`JsonObjectIter` 遇未闭合 `{`
  记起点即停（不再把内部小对象当顶层产出），`parseExtractionReply` 对未闭合段
  做 **facts 数组抢救**（配对完整的 `"facts":[…]`）；最终 0 条且（没解析出
  对象 或 有未闭合段）→ `ExtractNoJson`。`applyLlmExtraction` 返回
  `{stored, merged, write_failed}`：全失败不删档；0 条不再打印"已完成并入库"。
  pty S32 两态：length → 留 .txt 不假成功；stop + 未闭合 → 抢救两条事实入库。
- A3：规则收紧为三条全无损——归一化相等 / 剔除否定后相等（翻转，唯一允许
  覆盖的情形）/ 子串包含（词边界上，留长的一条）；其余 distinct。"改了值"
  不再自动合并。中文否定按"否定字+后一个码点"整体剔除（不要/禁止/避免），
  英文含缩略（can't/won't…，弯撇号同'），do-support 的 do/does/did 随否定词
  回退；「无」不入否定表（无状态/无符号）。词边界包含挡住「上限是 5」⊂
  「…是 50」的数字前缀陷阱。初版错合并的样例（服务A/B、上限 50/5、
  window-fact-MID/OLD、无状态/幂等）全部回归为正确判定。

**B 组**
- B1：storeFact 目标层未命中时到项目层索引找；命中**原地更新项目层那条**
  （`/memory project` 的裁定因此是粘的）。存量两层同 id 的场景由 B2 的
  U|P 前缀兜底。
- B2：`/memory <sub> [U|P] <id>`；歧义列表每行带 `[U]/[P]`。
- B3：/resume 对齐 /clear——先对被换走的对话跑 sessionEndExtraction，再
  notes.clear、按指针身份摘事实块、bumpEpoch、setRecallFloor、复位话题
  基线/重排标志/去重清单。记忆块与计划块（项目状态）保留。
- B4：OperationLog 加 recall_floor；/clear 与 /resume 把起点移到末尾，
  列表/取回只看起点之后。**产品裁定记录**：按"/clear = 信任边界"处理
  （与笔记清空同理）；要回退只需去掉两处 setRecallFloor 调用。
- B5：`llm/frame.zig`（isHarnessFrame + skillTaskText）单一来源；提取转录、
  关键词兜底、话题向量（S31 ② wire + 存档两向验证）、关键事实提炼（B6）
  四处共用。`[Skill:` 帧只丢正文，保留 `\n\nTask: ` 之后的用户原话。
- B7：MemoryDecayCtx.catchup_done——补跑每进程一次；且挪到本回合
  retrieveRelated **之后**（先续期、后清理）。
- B8：笔记不再烘进 overlay_text；agent 循环每轮迭代现取 overlayText 拼出
  尾消息（回合中途写的笔记下一请求可见）。代码上下文/相关记忆仍回合内冻结。
- B9：ToolRecall 入参 `id`（稳定 tool_use_id），列表与头行都带 id；`n`
  保留并注明会漂移；offset 起点也回退 UTF-8 边界、limit 下限 256、越界
  给解释。
- B10：`/compact phi` 分支挪到通配分支之前（旧顺序永不可达）。

**C 组**
- C1：两工具的格式化结果直接作为 output 返回（不再 allocPrint→dupe 双份）；
  各补一条 std.testing.allocator 泄漏测试（此前单测用 arena 测不出）。
- C2：moveTier 删源失败回滚目标层插入并返回 false。
- C3：OperationLog.freeRecord 统一单条释放；/rewind 弹出与 deinit 共用
  （turn_label / tool_use_id 不再漏）。
- C4：两处 spawn 调用点 `llmExtractionPossible` 把关（不可能就不起线程）；
  spawn 内部全部早退路径释放 cfg（含 api key 副本）；busy 在 spawn 前置位；
  `.reply` 改原子写；collect 侧路径 160 B 栈缓冲改堆分配（深项目根）。
- C5：同步档超时循环后补一次 state 检查；死线显示向上取整。
- C6：提取提示词 300 → 180 chars（与 600 B 解析上限对齐）。
- C7：杂项——存档失败打印原因；extractSessionMemories 的死 LLM 分支删除
  （签名随之去掉 prov 参数）；FactIndex merged 路径同样 dupe 进 arena；
  decayStore 双库各自 catch；/memory 置顶计数按层各行；SessionNotes 区分
  "这条太长"与"便签满了"、text 非字符串报错；foldStaleResults 幂等判定
  匹配完整标记（不再 "[已折叠" 子串嗅探）+ FOLD_MIN_BYTES=384；
  capToolOutputForHistory 加 recall_tool_name 参数（主会话的截断标记多一条
  ToolRecall 出路，子代理 null）；清单预算：带 when_to_use 的行描述截到
  240 B；RELATED_HEADER 补 "not a new request" 框；storeAt→storeTo 注释。

**验收（修复批）**
- 单测：`zig build test` → **497 pass / 5 skip / 0 fail**（502；修复前 492）。
- pty：**32/32**（新增 S31、S32）。
- 未做：真模型验证（截断频率、id 句柄的实际使用率、笔记逐迭代回显对行为的
  影响）；用户层并发写的压力路径。

### 7.7 修复批新增防回退锚点

| 锚点 | 锁定 |
|---|---|
| turn/history "manifest-block replacement: swap, remove, append, no-op (A1)" | 四种组合 + 兜底 |
| memory_ops "truncated replies: salvage the facts array…" | A2 抢救/失败矩阵 |
| memory_ops "storeFact merges near-verbatim repeats…"（更新版） | A3：相等/包含合并、改值 distinct、翻转唯一覆盖、跨层命中原地更新 |
| fact_dedup 三个测试（lossless / negation / value changes） | A3 判定矩阵（含初版全部错合并样例的回归） |
| llm/frame 单测 | B5 帧识别 + Task 提取 |
| tool_recall 泄漏测试 + id/n 双通道测试 | C1 / B9 |
| session_notes 泄漏测试 + text 类型/超限报文 | C1 / C7 |
| pty **S31** | A1 reload 存活 + 清单一份在 wire + Task 进存档不进正文 + B4 recall 起点 |
| pty **S32** | A2 截断两态 |

### 7.8 复审（第二次 /code-review-skill）与再修（2026-11-27）

四路复审（A 组 / B 组 / C 组 / 测试与文档）+ 主线实测。**上一轮报的"全部修好"不成立**：
复审在修复批里查出 1 个修复引入的回归、若干"声称修好实际没通"、以及 A1 / B1
两处假锚点。以下按核实结果记录（未核实的来自审查报告、标"读码"）。

**修复引入的回归 / 新发现的问题（已修）**

| # | 问题 | 修法 |
|---|---|---|
| R1 | `/resume` 修了一半：清了话题基线和去重清单，却留着按**旧对话**排的记忆块 → 漂移重排在恢复后永不触发、尾注去重失效；且不清反思窗口 | 抽出 `closeConversation(ctx)`，/clear 与 /resume **共用一份**序列（提取 → 反思 → 清反思窗口 → 清笔记 → 摘事实块与记忆块 → epoch → recall 起点 → 注入状态整体复位）。两份手写序列各自漂移是根因，从结构上消除 |
| R2 | ToolRecall 的 `id` 不是稳定句柄：它取自 provider 的 tool_use_id，而 **Ollama 后端每个回合都从 `ot_0` 重新编号**（`llm/ollama.zig` parseToolCall），隔回合按 id 续读会静默取错 | 句柄改用日志自己的 `op_id`（每条记录随机 16 B）前 12 位；`recallableByHandle` 逐字符匹配；provider 的 id 不再是对外句柄 |
| R3 | A3 的子串包含没有"否定同侧"约束：库里「不要提交 dist，也不要提交 node_modules」⊃ 新的「提交 dist」→ 合并留旧条、新翻转被丢 | `contains` 前比较 `hasNegation`；异侧 → distinct（两条都留，哪条都不丢）。这是规格 §7.1 写了、实现漏了的 |
| R4 | 多窗回复的抢救被"已有 0 条"门控；延迟档旧窗失败后拿部分结果当成功 | 未闭合段无条件抢救；延迟档（无死线）任何一窗失败整份失败留档。（截断窗之后的窗被吞的问题见 §7.9 K-1） |
| R5 | 重试无上限（两条环路）：① 截断/网络失败的存档每轮循环重提一次模型调用；② 库不可写时 `.reply` 每轮重提 | ① worker 失败也计 `.fails`，三振放弃并写 `.gaveup`，主线程给一次可见提示；② `.reply` 已存在的 stem 不再起 worker，写失败单独计 `.wfails`，三振放弃并提示。（①②各自带出新问题，见 §7.9 K-2 / K-3） |
| R6 | `/rewind` 跨过 recall 起点后 `recall_floor > records.len`，之后的新调用全被遮挡 | `rollbackTo` 弹完记录后 `recall_floor = min(floor, len)` |
| R7 | `/memory project U <id>` 在两层同 id 时空转却报成功（`moveTier` 不带源层） | `moveTier` 加 `from: ?Tier`；目标层已有同 id 时只删源行、不 upsert 覆盖 |
| R8 | `skillTaskText` 取**第一个** `\n\nTask: `，技能正文含该词时截错 | 改 `lastIndexOf` |
| R9 | B8 的副作用：笔记不再计入 token 校准分母 | 分母改用本轮实际发出的尾注 `tail_for_request` |
| R10 | 同步档末次检查只认 `s == 1`，worker 失败时误报"超时"且泄漏 slot | `s != 0` 都收尾；`s == 2` 如实报"提取失败" |

**假锚点（已补成真的）**

- **A1**：原测试打的是三个原语（本来就有单测），没经过 dispatch 的组合逻辑——还原修复不会挂。
  抽成 `replaceSystemBlockByIdentity` 纯函数，dispatch 调它，单测直接打它
  （四组合 + 兜底 + 当初 panic 的实锤形状 `system + 清单`）。
- **B1**：`storeFact` 的测试全程单库、未进跨层分支，§7.7 却记在它名下。见下"仍缺"。
- C3 / R6：`rollbackTo` 此前零测试。现在有一条走**真实回退引擎**的测试（`std.testing.allocator`
  盯住弹出时释放的每个字段；/clear → /rewind → 新调用可见）。
- B6：补「plan 契约帧 / @引用帧不进事实块，技能帧的 Task 进」的测试。
- R2：补「两次调用 provider id 相同，句柄不同、各取各的输出；按 provider id 取报错」的测试。
- R7：补 `moveTier` 带源层的往返 + 两层同 id 测试。
- R3：补有害方向（库里带两个否定、新的推翻其一）→ distinct。
- R4：补「完整段在前、截断段在后也抢救」测试。
- B9 起点 UTF-8 回退：补独立测试（与原正文切片逐字节比）。

**测试套件自身（复审指出）**

- S31 ③ 原断言 `"secret" not in out` 恒真（列表只印工具名和字节数）。改为：/clear 后按
  `list` / `n` / `id` 三条路都取不回**内容**，再验新调用可见（区分"起点在边界"与
  "recall 永久关闭"）。S31 拆成两个会话（技能+存档 / ToolRecall 边界）。
- S32 ① 撞上 R5 的新行为（循环 4 次即三振）。改为验证新语义：首次失败留档并计
  `.fails` → 三振后删档 + 可见提示 → 不再重提。
- 等待标记：`read_until` 只认新到字节，等提示符要用 `read_until_seen`；`/run` 后固定
  时长 `drain` 等不够时下一条输入的回车会落进收尾窗口（bug-patterns 已有条目，这次又踩）。

**文档与代码不一致（已改）**：§7.1 写 `llm/message.zig`（实际 `llm/frame.zig`）；§7.2 B3
写"复位注入状态"而初版落地是"记忆块保留"；§7.2 B8 写"notes_store 加代次计数"
（实际是每迭代现取）；USAGE 的 `/resume`、`/memory`、笔记回显口径、`/compact phi`；
DESIGN 对账表缺修复批的行；repo-layout 的场景数；若干过时注释。

**仍然缺的（如实记录）**

- C2 回滚分支：`moveTier` 删源失败的回滚仍未测（需要占住源库写锁）。
- C4 五处、C5、C7 的大部分小点：仅读码。
- `/clear` 走同步档时超时分支的 slot 泄漏注释不成立（仅 `ZIV_EXIT_EXTRACT_MS>0` 可达）——未改。
- B8 的逐迭代回显：复审时没有端到端锚点——**已补 pty S33**（mock 网关回一个
  SessionNotes 工具调用；断言笔记不在第 1 个请求里、在同回合第 2 个请求的尾注里）。
- B1 跨层查重：复审时没有测试——**已补**（memory_ops "B1 cross-tier dedupe…"：
  项目库存量偏好再提取 → 原地更新那一条、用户层 0 条、id/创建时间不变；
  新偏好才进用户层）。

**复审再修后的验收**：单测 `zig build test` → **504 pass / 5 skip / 0 fail**（509）；
pty → **33/33**（新增 S33；S31、S32 按复审重写）。

### 7.9 A 组复审（截断 / 重试 / 查重三条链）与再修（2026-11-28）

> **本节之后又被第三轮复审推翻了一部分**（见 §7.10）：K-1 的按窗解析漏了"带标记却
> 没处理"的窗（A-1 / A-2）；I-5 的逆序入库把单窗顺序倒错了（A-3）；重试链的
> 写失败 / 挤出 / 在途几处不闭环。"本轮验收"的数字是当时的，不是最终值。

§7.8 报了"全部修好"，但负责复查三处严重修复本身的 A 组报告晚到。报告是读码
手推（未编译未运行），在 §7.8 的再修里查出 4 个 important、测试 3 处会失败——
除 K-4 外都是 R5 / I-1 / I-7 这几处再修带出来的。下表逐项记录；"锚点"一列
是本轮补的测试，没有的写明"仅读码"。

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| K-1 | **截断窗之后的窗被吞**。整份回复一起过迭代器，停在截断窗没闭合的 `{` 上——按括号计数，后面的窗全"嵌在它里面"；抢救又只认第一个 facts 数组。旧窗的事实没了，还打印"已完成并入库"、删掉 `.txt` | 提取侧在**每一窗**回复后面放窗结束标记（完整的窗 `WINDOW_END_MARK`、截断的窗 `TRUNCATED_MARK`，都以控制字符开头），解析侧切着标记一窗一窗解析再合并。带截断标记的窗抢救不出 → 整份 `ExtractTruncated`（不拿其它窗的部分结果冒充完成）；没报截断的窗尾段坏了 → 跳过这一窗，其余照收 | 单测 "multi-window replies…"（六种形状，含"截断窗前有完整窗"） |
| K-2 | **`.reply` 存在就不 spawn，废掉了解析失败后的重提**：同一份字节被解析三轮就删档，模型只被问一次 | 主线程解析失败且没到第三振 → 当场删 `.reply`（留 `.txt`），下一轮 worker 重提 | 单测 "pending collect: an unparseable reply is dropped…"；pty S32 ① |
| K-3 | **三振不分失败类别、之间没有间隔**：启动时网关不通，3 轮循环（几秒）就把存档删了 | 失败分两类。① 模型回了但没法用（空回复 / 主线程解析失败）→ 确定性，计 `.fails`，第 3 次放弃；② 网关 / 传输 / 写盘失败 → 不计振，写 `.retry`（"次数 恢复时间"）按 1 分钟 → 5 分钟 → 15 分钟 → 1 小时 → 2 小时 → 4 小时 → 8 小时退避，7 档走完又失败才放弃（合计约 15.4 小时）。spawn 取"最新的**可重提的**一份"——队头在暂缓 / 等入库 / 已放弃时，其余存档不跟着饿死 | 单测 "pending eligibility…"、"pending worker notes…"、"pending worker on the real spawn path…"；pty S32 ④⑤ |
| K-4 | 同步档末次检查：`s == 1` 落库后还往下跑关键词兜底（循环内的分支有 else，只漏了这一处） | 循环内与末次检查共用 `finishBoundedExtraction`（两份手写序列漂移是根因，与 R1 的 `/resume` 同型）；`s == 1` 落库后到此为止，写失败条数如实打一行（N-e） | 单测 "bounded extraction finish…"（s==1 只入模型事实；s==2 报"提取失败"再退兜底） |
| K-5 | 测试：(a) I-5 把"操作数"当"行数"断言；(b) I-1 第三例的输入不是完整对象；(c) pty S32 ① 仍是旧语义 | (a) 改断言；(b) 未闭合尾段抢救出完整数组（**空数组也算**）即视为该窗已处理；(c) S32 重写为五段 | 见下 |
| N-c | 放弃时的提示写"关键词兜底可在 /memory 查看"，实际没跑过兜底；主线程侧三振没有用户提示 | 放弃统一由主线程 `giveUpPending` 收尾：转录还在 → 关键词兜底入库 → 清掉这份存档的全部文件 → 一次可见提示（写明原因与入库条数）。worker 侧放弃只写 `.gaveup` 标记（内容 = 原因），`.txt` 留给主线程 | 单测 "…third strike falls back to keywords"、"…gave-up marker gets the keyword fallback"、"…three rounds of failed writes…"；pty S32 ① |
| K-3 连带 | 退避让存档留得更久 → 被 `PENDING_KEEP`（8）挤出不再是罕见路径，而挤出是**静默**的 | 新存档入队前 `displacePendingArchives`：要让位的最旧几份先过关键词兜底再删 + 提示；已有 `.reply` 的照常留给入库 | 单测 "an archive displaced by the cap…" |
| N-f | Ollama 非流式 `complete()` 从不报 `max_tokens`，截断的窗没有标记 | 解析 `done_reason: length` → `.max_tokens`（带工具调用仍报 `tool_use`） | ollama 单测（length / stop / 无字段 / tool_call 四态） |
| N-g | 查重的词面缺口：归一化把符号全丢（「超时 1.5 秒」=「超时 15 秒」、「< 200ms」=「> 200ms」、C++ = C、≠ = =）；「不锈钢」被判成「钢」的否定形；否定表缺 别 / 没 / 未 与 aren't 一类；跨存档入库顺序随目录迭代；关键词路径按重要度入库；`mayBeRelated` 注释写"不参与判定"而它是硬门；`loadSlot` 死参数 | 归一化只丢句读：运算符恒留、紧贴两个实词的标点留（小数点 / 冒号 / 路径 / 文件名）、紧跟数字的 `-` 留。否定剔除分两种剔法各比一次：「否定字 + 助动词」（不要 / 禁止 / 避免）两字一起删，「只删否定字」（不缓存 / 禁 push）。否定字表补 别 / 没 / 未，并排除构词（分别 / 区别 / 别名 / 未来 / 出没）。英文缩略否定按"词内撇号 + nt 结尾"认，只用于极性。collect 取**最旧**的 `.reply`；关键词路径"选哪些看重要度、入库顺序看时间"；注释改正；死参数删除。只会让合并更严 | fact_dedup 单测（三组）+ 45 行对照表实测（见下） |
| N-h | `/skill remove` 只重扫、不同步清单块与补全；`/skill reload` 先释放旧清单再改 history、不看替换函数的返回值，失败也打印"已同步" | 抽出 `rescanSkills(ctx)` 两处共用：重扫 → 补全 → **先建新清单、再改 history、最后释放旧清单**；改不成保留旧清单并如实返回 false，提示语跟着变 | pty S31 ④（remove 后清单块消失） |

**这轮自己踩的坑（都被测试抓到、已修，模式记进 `docs/bug-patterns.md`）**

1. 按窗解析的第一版只给**截断的**窗打标记：截断窗前面若有完整窗，两窗落在同一段，
   截断窗丢了事实也报成功。我自己写的测试 (c) 当场挂掉 → 改成每一窗都打标记。
2. `prunePending` 的切片 `names[PENDING_KEEP..n]` 在 `n < PENDING_KEEP` 时越界
   panic（既有单测抓到）。
3. 写失败第三轮删文件：`.wfails` 的文件名和 `.txt` 共用一个缓冲，名字被覆盖、标记
   删不掉（新单测抓到）→ `deletePendingSidecars`，一次只持有一个附带文件名。
4. **worker 的 stem 算成了整条路径**：附带文件名放不进固定小缓冲，暂缓文件静默
   写不出——表现是"网关失败后每个进程仍重试 3 次然后暂停"。新单测传的是裸 stem
   所以全绿，pty S32 ④ 才现形。→ stem 只存文件名；补一条走**真 spawn 路径**的单测；
   `sidecarName` 放不下时记日志，不再静默返回。
5. 归一化第一版把词间空格也当成"词内标点"留下（单测抓到）。
6. 「别」进否定表后，「分别」里的「别」被当成否定：两条都不带真否定的说法被判成
   "同侧"而合并（45 行对照表抓到）→ 构词排除。

**查重对照表**（A 组报告 §4 的 39 行 + 本轮 6 行，用独立的 `zig test` 表驱动脚本
对当前 `classify` 实测）：**45/45 与预期一致**。对照报告里标"否"的行：#1–#4（符号
丢失）→ distinct；#9 不锈钢 → distinct；#18 不丹 → distinct；#23 别提交 / #24 没启用
→ superseded（真翻转）。报告里标"漏判，保守"且**仍然**保守的：#13 #14（英文 be 形
否定）、#16（不要再重试）、#27（不要使用…了）、#32（`0.17 已发布` 的 ASCII 词边界）、
#39（"不同"里的「不」）；#15 禁 push、#25 未启用 两行现在能翻转了。

**仍然缺的 / 已知上限（如实记录）**

- 英文 be 形否定不做翻转（`tokens aren't cached` ↔ `tokens are cached` 两条都留）。
- 「不要再 X」剔掉「不能」还剩一个「再」，对不上「X」；「0.17 已发布」⊂「项目使用
  Zig 0.17 已发布」因 ASCII 词边界规则不合并——都是漏判（保守）。
- 后端不报 `max_tokens` 且正文切在 facts 里：该窗被跳过、不报失败。OpenAI / Claude /
  Ollama 三家现在都报 length；其它 OpenAI 兼容网关没有验证。
- 多窗存档重试时，会把失败窗之前的窗重付一遍（A 组报告 K-3 里提到的成本）。退避之后
  次数有界，没有做逐窗缓存。
- K-4 / N-e 的同步档收尾：已有直接打 `finishBoundedExtraction` 的单测；**没有**分离线程 + 真 provider 的端到端（超时 / 最后 100ms 完成两分支仍仅读码）。N-h 的失败分支（内存不足）仅读码，正常路径有 S31 ④。
- `compactHistoryKeep` 的摘要回复此前不查 max_tokens（A 组报告"范围外但同类"）——
  本轮顺手修了：截断的摘要按失败处理（历史原样保留，指向 `/compact phi`），不再用
  半句话的摘要替换整段旧历史。仅读码验证（该路径要真 provider，无单测 / pty）。
- 真模型行为（截断频率、各家网关是否如实报 length）没有实测；全部验证基于 mock 网关。

**本轮验收**：单测 `zig build test --summary all` → **519 pass / 5 skip / 0 fail**
（524；较 §7.8 的 509 净增 15 条：存档管线 9、K-1 按窗解析矩阵重写、K-4 收尾、
ollama 四态、查重三组重写与扩充）。pty `python3 scripts/pty_suite.py` → **33/33**
（S31 增 ④ /skill remove 清单同步；S32 重写为五段：① 解析失败重提 + 三振放弃 +
关键词兜底 ② 截断但 facts 完整 ③ 未闭合 JSON ④ 网关 503 退避 ⑤ 存档目录只读）。

### 7.10 第三轮复审（三路只读 + 实测核实）与全量再修（2026-11-28）

> **本节的修复随后又过了第四轮独立复审，查出 2 个阻断 + 5 个 important**（见
> §7.11）：查重的"剔除否定"会截断长词、非 ASCII 字母与符号全丢；放弃 / 挤出
> 的写失败分支仍会丢档。"本轮验收"的数字是当时的，不是最终值。

§7.9 报了"全部收口"之后又做了一轮三路复审（重试链 / 解析与查重 / 外围五处，只读、
不编译不运行）。每条关键发现我都用真实二进制或真实的 `classify` 重新实测过再定论：
**不闭环**——3 个阻断里 2 个是 §7.9 的修复直接带出来的回归，1 个是存量的平台问题。
用户指示"都修复"，下面逐项记录修法与锚点。

#### 对 §7.9 的更正（第三轮复审指出）

- §7.9"仍然缺的"写同步档超时分支"没有分离线程 + 真 provider 的端到端"——**不实**：
  `src/tests/agent_e2e.zig` 的 "bounded exit extraction: stalled gateway falls back
  within deadline" 一直是真线程、真 provider、1500ms 死线。没测的只有"最后 100ms
  才完成"那一支。
- "摘要截断保护没法测（要真 provider）"——**理由不成立**：同一个文件的 mock 网关
  早就在驱动 `compactHistoryKeep`，加一个报 `length` 的 mock 态就行（现在加了）。
- §7.8 记的"同步档超时注释不成立——未改"没有带进 §7.9（见下 I-1）。
- "45 行对照表实测"的脚本不在仓库里，不是可复现的锚点 → 现在是 `fact_dedup.zig`
  里的一个测试（三轮审查的反例 76 行逐行钉住，改规则必须整表重跑）。
- "后端不报 max_tokens 且正文切在 facts 里：该窗被跳过、不报失败"被写成已知上限——
  实际是个更大的洞（A-1），连**如实报了**截断、带窗结束标记的回复都能漏过去。

#### 阻断（3 条）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| A-1 | **带窗结束标记、却没有任何可用内容的窗，既不报错也不计入 skipped**——新 worker 写的每份回复都以标记结尾，所以新格式永远走不到 `ExtractNoJson`。网关回"stop + 没有 JSON"→ 打印"没有新事实"、删档、不重提、不兜底。K-2 的整条重试链对新格式失效（pty 实测：一轮之后存档目录就空了） | 没报截断、没有可用内容的窗（不论有没有窗结束标记）计入 `skipped_windows`；0 条事实且有未处理窗 → `ExtractNoJson`。带截断标记却没有可用内容的窗是"切断"（`ExtractTruncated`），不计数 | 单测 "a window with no usable content is a parse failure…"；pty S32 ⑥ |
| A-2 | **"这一窗处理过"在窗内是粘性的**：解析过一个完整对象，后面被切的就不再报截断。模型先回 `{}`、正式 JSON 被切 → "成功 0 条"（pty 实测） | 每窗的结局分三种：已处理 / **切断**（→ `ExtractTruncated`）/ 没有可用内容。切断 = 带截断标记却处理不了，或——不论哪种标记——尾段是一个没闭合、带引号的 JSON（后端没报 length 时它就是截断）。不看这一窗前面有没有解析出对象 | 单测 "a cut object fails the window even when an earlier object in it parsed"；pty S32 ⑦（报了 length / 没报各一段） |
| B1 | **Linux / Windows 发布版上延迟提取整条链不启动**（存量，§7.9 重构沿用了同样的写法）：存档目录打开时没带 `.iterate = true`——Linux 上拿到的是 `O_PATH` 句柄、Windows 上没有 LIST 权限，迭代报错被 `catch null` 吞成"空目录"。退出照常存档并提示"转入下次启动"，此后 worker 永不起、永不入库、目录无界增长。macOS 的 `O` 没有 PATH 位，本机永远复现不了；测试夹具自己带了 iterate | 打开存档目录一律走 `PENDING_OPEN = .{ .iterate = true }`（主线程四处 + worker 一处 + 测试夹具） | std 源码佐证（`Io/Threaded.zig` 的 `flags.PATH = true`、Windows 的 `.LIST = options.iterate`）；三个发布目标交叉编译通过。**未在 Linux / Windows 上实跑**（本机没有可用的容器运行时） |

#### 解析链（important / nit）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| A-3 | 逆序入库只恢复了**窗间**时间序，窗内是模型自定的——单窗会话（绝大多数）里模型按对话顺序列出新旧说法，逆序让旧说法后处理，库里留的是旧的（pty 实测：库里最后是「提交前跑单元测试」） | 提示词要求按对话出现顺序、从旧到新列；入库按**窗块逆序、块内正序**（`LlmExtraction.windows` 记每窗的事实范围） | 单测 "facts are stored in conversation order…"（单窗 / 多窗 / 无窗信息 / 模型不守顺序时的现状）；pty S34 ① |
| A-4 | 延迟档多窗时任一窗空回复让整份三振放弃，其余每次都完整的窗跟着丢 | 最新一窗空仍是失败；**后面的窗**空只丢那一窗（补一个空窗标记继续），计入 `skipped_windows` | 单测 "an empty reply for a later window only drops that window…"（假 provider，两窗）；pty S34 ② |
| A-5 | 模型正文里的 0x1F 能伪造窗结束标记（网关只是把它转义成 `\u001f` 透传） | 拼接前把正文里的 0x1F 换成空格 | 同上单测；pty S34 ③ |
| A-7 | 主线程把任何解析错误（含内存不足）都计振；最旧那份 `.reply` 读不出时每轮直接返回、卡住后面的队列 | 只有 `ExtractTruncated / ExtractNoJson / ExtractEmptyReply` 计振；读不出按解析失败处理 | 单测 "pending order and housekeeping…"（孤儿 .reply） |
| A-9 | 合并上限截断时静默丢最旧一端 | 记一条日志 | 读码 |
| n-7 / n-8 | 截断只看 `stop_reason`；多文本块拼接时内存不足会把半截当成功 | 网关没报时看输出 token 数是否顶到上限；拼接失败标记为不可用 | 单测 "replyTruncated…"；e2e "summary truncation…" ×2 |

入库提示如实带上"没有可用内容的窗"（`；N 窗没有可用内容，那部分对话的事实未提取`）。

#### 查重（important / nit）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| B-1 | 归一化仍把不同的值折成相等：`a != b` = `a = b`、`C#` = `C`、`3 - 5` = `35`、`1–2` = `12`、`2 * 1024` = `21024`、`a -> b` = `a > b`（实测 16 行错合并，比复审报的还多） | `!`（后面紧跟 `=` 或 ASCII 字母数字时）、`#`、`-` `*` `/` 进"恒保留"运算符；en dash 统一成 `-` | fact_dedup "symbols survive normalization…"；对照表第三轮各行 |
| B-2 | 子串包含的词边界只认 ASCII 字母数字：`build.zig` ⊂ `build.zig.zon`、`config.yaml` ⊂ `config.yaml.bak`、`src/app` ⊂ `src/app/core`（复审员给的方向是反的——那一半本来就是 distinct；换个方向实测成立） | 词边界把会留在词内的符号（`. _ / : -` 与运算符）算进同一个词 | "the word boundary counts symbols that stay inside a word" |
| B-3 | 词内任意位置有撇号 / 反引号、且词以 nt 结尾就算否定：`` `client` ``、`'current'` 被判成否定句 → 极性判错 → 包含判定把新的肯定说法并进旧的否定条目 | 撇号必须紧挨在词尾 `nt` 之前；反引号、引号是词边界 | "polarity: contractions need n't at the word end…" |
| B-4 | 表外否定（无需 / 并非）与构词排除误伤（「输出没有」里的没被当成「出没」）→ 两条都被判成肯定句 → 新的肯定说法被旧的否定条目吞掉 | 无需 / 无须 / 并非 作为双字否定（剔除时连同前一个字一起删，是真翻转）；去掉「没」的构词排除（它的构词远少于真否定，排除的代价是有害方向） | "polarity: negations the table misses…" |
| B-6 | 汉字之间的逗号 / 句号被当成"词内标点"留下：同一句话的三种写法归一化后各不相同，规则①对中文句中标点失效 | 词内标点只认夹在两个 **ASCII 系**字母数字之间的 | "CJK clause punctuation is sentence punctuation…" |
| B-8 | 大小写折叠对单位不成立：`10 Mb/s` = `10 MB/s` | 数字后面 1–3 个字母是单位，第二个字母起不折叠（首字母是写法习惯） | 同 B-1 测试 |
| B-9 | 同一条新事实对 A 行是 same_fact、对 B 行是 superseded 时，可能因为与 B 更像而并进 B，被推翻的 A 原样留在库里 | 翻转命中优先 | 读码 |
| B-10 | do-support 的回退按字符数，中间夹了保留符号就错位 | 结算时记录助动词的实际长度；夹了符号就不再回退 | "normalize, hasNegation, stripNegation…" |
| B-11 | 一条恒真断言（limit 为 0 时 limit+1 与真实距离都是 1）、两行重复；对照表脚本不在仓库 | 改断言、去重、对照表进仓库 | fact_dedup 尾部 |

仍然只做保守漏判（两条都留，不是错合并）：英文 be 形否定不翻转；「不能再 X」夹了
副词；表外否定（莫 / 甭 / 非、停止 / 防止）；「X 不可 Y」（约束）对「X Y」（状态）
词面上分不开，会判翻转——对照表里如实钉住现状这一行。

#### 重试链（important / nit）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| I1 | 关键词兜底的提示不看 `write_failed`：库写不进时说"没找到可入库的事实"然后删档；collect 的部分写失败不出声、照常打印"已完成并入库" | 三处口径统一（`writeFailureNote` / `fallbackOutcome`）；放弃时兜底有写失败**不删**，按 `.wfails` 轮次退避，走完才放弃并如实说 | 单测 "giving up keeps the archive while the store is unwritable…"、"fallbackOutcome names unwritten facts…"、"an archive displaced by the cap…"（末段） |
| I2 | 没有模型时挤出不做兜底，理由（"当次已跑过关键词"）对"有 key 时积压、之后删 key"的存档是假话 | 存档时落 `.kw` 标记；是否兜底看标记，不看当下的配置 | 单测 "an archived session that already had the keyword fallback is marked .kw" |
| I3 | collect 侧写失败不计入任何上限：库和存档目录同时写不进时每轮重做、无提示；`.fails` 写不进则存档冻结 | 计数写不进记本地写失败（连续 3 次暂停并提示）；入库写失败按轮次 + 时间退避（30 秒 → 6 小时，5 轮）；暂停期间主线程不再处理 | 单测 "collect: when the archive dir cannot record a strike…"、"pending collect: write failures back off…"、"local write failures suspend…" |
| I4 | 两条终态清不干净，其中一条是静默丢弃 | 清理一律按 `PENDING_SIDECARS` 全表删（含 `.tmp`）；已有 `.reply` / `.gaveup` / 在飞的存档不参与挤出；孤儿 `.reply` 解析不了直接收尾并提示 | "pending order and housekeeping…" |
| I5 | 在途 worker 被退出打断不留痕迹：慢网关 + 短会话，每次启动白付一整份提取，无上限 | `.attempt` 标记：新鲜 = 在飞（不重提）；放旧（5 分钟）= 上次没完成，按传输失败计一次、走退避 | 单测 "pending worker: an attempt left behind by a process that quit mid-extraction…"（真 spawn 路径） |
| I6 | 转录解析把正文里顶格的 `[...]` 行当工具行、截断发言块（用户贴的清单、顶格 JSON 之后的偏好整段丢） | 只认渲染器真会产出的五种标签 | "transcript blocks: bracketed lines inside a message do not cut it short" |
| I7 | S32 ① 的"恰好 2 次调用"对启动时序敏感 | 每个会话的第一次提取请求压到提示符出来之后再放行 | pty S32 `cycle()` |
| N1 / N3 / N4 / N5 / N6 / N7 / N10 | 列目录满了丢的不是最旧的；`.reply` 写不出但 `.retry` 写得出时被记成本地写成功；状态文件非原子写；`.gaveup` 一律先于 `.reply`；关键词路径不报写失败；存档失败只提示不兜底、先挤后写；一段过时注释 | 有界插入保留最新的；回复落不了盘一律记本地写失败；状态文件先写 `.tmp` 再 rename；两类待处理按 stem 取最旧；如实报写失败；**先存档成功才腾位置**，存不了盘当场跑关键词兜底；删注释 | 单测 "pending order and housekeeping…"、"pending collect: an unparseable reply…" | 

状态文件从 6 种变成 7 种（多了 `.kw` 与 `.attempt`，`.wfails` 改为"轮次 + 下次可试时间"），
全部写在 `memory_ops.zig`"延迟提取的失败处理"块顶部的文件约定里。

#### 外围

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| I-1 | 同步档超时分支在 `/clear`、`/resume` 之后没有收尾：注释写"进程即将退出"，但这两个命令之后进程继续——泄漏按次累积（cfg 副本带 key）；被弃线程还在读 `history` 的消息，而 `/clear` 紧接着逐条释放它们 | 转录在**主线程**上渲染好再交给线程（worker 不再引用 history）；被弃的登记进表，提示符循环顶由 `reapAbandonedExtractions` 回收（线程还在跑的不碰） | 单测 "abandoned sync extractions are reaped…"；e2e "bounded exit extraction: a worker that finishes after the deadline is reaped…" |
| I-2 | `/skill remove` 的成功提示读已释放的内存（`dir_of` 是 `skill.path` 的子切片，重扫第一步就把它释放了——§7.9 重写这三行时留下的） | 提示前拷一份 | 读码（S31 ④ 不打印路径文本） |
| I-3 | 写失败提示三种口径 | 见 I1 | 同 I1 |
| I-4 | 摘要截断保护遇上熔断器：截断与网关失败同计，连败三次之后每次压力事件直落有损的 φ；"收窄再提炼"那一发不看熔断器 | **取舍**：截断时先把上限放大到 2048 重试一次，还截断才计失败；收窄那一发加熔断门 | e2e "summary truncation…" ×2（重试成功 / 一直截断） |
| n-1 / n-2 | 新旧清单都空但建清单失败时仍报"已同步" | `buildManifest` 报错即失败；返回 null 才是"没有可列的" | 读码 |
| n-3 | 同一模式的两处残留：不看 `removeSystemBlockByText` 的返回值就释放文本（仅内存不足时有害，`/resume` 与规则重载会留悬空块） | `dropSystemBlock`：摘不掉且块还在就不释放、保留槽位 | 读码 |
| n-4 / n-5 / n-6 | ollama 注释引用了不存在的函数名、流式映射没测试；熔断器注释与代码不符；"落库中止"文案不可能因写库触发、模型 0 条时同步档没有任何输出 | 两条路径共用 `stopReasonFromDoneReason`（有单测）；改注释；去掉误导文案、0 条时打一行 | ollama 单测 |
| N-h | `/skill remove` 不同步清单（§7.9 已修，但端到端只断言了"剩 0 个技能"） | — | S31 ④ 现在断言下一个请求里没有已删除的技能 |

#### 这轮修复过程中自己踩的坑（都被测试或复核抓到）

1. **拼接脚本删掉了 4 个测试**：用"测试名"当锚点替换时，`index` 命中了刚插进去的同名
   新测试，把中间的选档 / worker 计数 / 真 spawn 路径 / 最旧优先四个测试一并删了。
   从会话记录里找回。教训：大段替换之前先备份，锚点必须是唯一的、或者从后往前找。
2. `deletePendingSidecars` 里往同一个缓冲写临时文件名，而文件名是它的切片 →
   `@memcpy arguments alias` panic（单测抓到）。
3. `.kw` 标记写成了 `<stem>.txt.kw`（单测抓到）。
4. S34 的 mock 按全局请求序号取回复，第二段起点不是 0，把空回复发给了第一窗——
   场景自己的 bug，产品代码是对的（用独立探针对照之后才定位）。
5. e2e 的 mock 网关在 macOS 上允许两个 listener 绑同一个端口，后来的连接落到**先绑**
   的那个上——前一个测试的残留 listener 会截胡（给新测试单独的端口窗口）。

#### 仍然缺的 / 已知上限（如实记录）

- **B1 没有在 Linux / Windows 上实跑**：只有 std 源码佐证与交叉编译通过。本机没有
  可用的容器运行时。发布前应在目标平台跑一次"退出 → 再启动 → 入库"。
- 真模型行为没有实测（全部基于 mock 与手写反例）：模型是否守"按对话顺序列事实"的
  提示词（不守时单窗内是旧说法胜出，已钉住现状）；截断频率；各家网关是否如实报
  length；Ollama 各版本的 `done_reason`。
- 窗内顺序只能靠提示词约定；多窗存档重试时会把失败窗之前的窗重付一遍（A-4 之后
  空回复不再触发；没有做逐窗缓存）；旧版本写下的 `.reply` 含截断窗时仍按旧症状被吞
  （只影响升级时在途的文件）。
- `.attempt` 的"放旧"是 5 分钟的经验值；两个 ziv 进程同时跑时计数文件可能丢更新
  （上限放大到进程数倍，无文件损坏）。
- 摘要截断的取舍（先加大上限重试一次再计失败）是我按复审员的折中定的，用户没有在
  两个选项里单独选过。
- 只读码验证的失败分支（都是内存不足才可达）：`rescanSkills` 的失败返回、
  `dropSystemBlock` 摘不掉时的保留、`/skill remove` 提示路径拷贝失败时的退路。

#### 本轮验收

- 单测 `zig build test --summary all` → **539 pass / 5 skip / 0 fail**（544；较 §7.9 净增
  20 条：解析链 5、查重 5 组重写 + 76 行对照表、重试链 8、同步档 2、e2e 3）。
- pty `python3 scripts/pty_suite.py` → **34/34**。S32 重写为七段（① 截断切在 facts 里
  ② 截断但 facts 完整 ③ 未闭合 JSON ④ 网关 503 退避 ⑤ 存档目录只读 ⑥ stop + 没有
  JSON ⑦ 先回 `{}` 再截断——报了 length / 没报各一段），每个会话的第一次提取请求
  压到提示符出来之后才放行（断言不再依赖线程时序）；新增 **S34**（单窗内改口 →
  库里是新说法；后面一窗空回复只丢它自己；伪造的截断标记不成立）。
- 交叉编译：`x86_64-linux-musl` / `aarch64-linux-musl` / `x86_64-windows-gnu` 三个
  发布目标构建通过（未在目标平台运行）。

### 7.11 第四轮复审（对本轮修复的独立复查）与再修（2026-11-28）

§7.10 改完之后，没有直接下结论——前三次"修好了"都是被复审推翻的。开了两路
只读复审专门查 §7.10 自己的修复（重试链 / 解析·查重·外围），每条关键发现先用
真实的 `classify` 或真实二进制复现再定论。**又是不闭环**：查重 2 个阻断、3 个
important；重试链 2 个代码缺陷 + 1 组测试可信度问题。用户指示"都修复"，逐项
记录如下。

#### 查重（阻断 2 条，均先实测复现）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| B1 | **剔除否定时超过 16 字符的词被截断**：匹配缓冲只留前 16 个字节，而输出也拿它当整词——`extractSessionMemoriesBounded` 与 `extractSessionMemories` "剔除后相等"，规则②在**两侧都没有否定**时判了 superseded。唯一允许覆盖的口子被绕过（存量，fact_dedup 初版就有） | 匹配仍只看前 16 个字节（否定词都短），输出永远是整词；剔除函数带"是否真的剔掉过否定"的出参，规则②要求至少一侧为真 | 单测 "negation stripping keeps whole words…"；对照表 2 行 |
| B2 | **非 ASCII、非汉字的字母和符号一律被丢**：`重试 3—5 次` = `重试 35 次`（U+2014 一字线、U+301C 浪纹线、U+2012 短划线同）；`dev → main` = `dev ← main`；`A ⇒ B` = `A ⇔ B`；`α 版本` = `β 版本`；`5 μs` = `5 s`；`naïve` = `nave`。上一轮只补了 U+2013，换个码位就不成立 | 按 Unicode 类别决定去留（utf8proc，仓库已有的依赖）：字母（转小写）、数字、组合标记、符号 → 保留；标点、空白、控制 → 丢；夹在两个 ASCII 系字母数字之间的破折号类折成 `-`；U+2212 折成 `-` | 单测 "non-ASCII letters and symbols survive normalization…"；对照表 11 行 |

实测：复审员给的 16 行反例，修前 **14 行是错合并**（另 1 行是单位大小写的反向
误判），修后全部符合预期。

#### 查重与解析（important 3 条）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| I1 | 同步档模型路径的写失败提示有两处不成立：整批没写进去（stored = merged = 0）时一行输出都没有；"Updated…"那一支的缓冲 48 字节装不下提示（最短 53） | 三种结果各有一行；缓冲 96 | 单测 "the sync tier reports write failures even when nothing was stored" |
| I2 | **合法 JSON 但不是约定的形状**（顶层数组 `[{type,content}]`、`{"result":{"facts":[…]}}`、`facts` 不是数组、`{"status":"ok"}`）被当成"合法空回复"成功、删档——A-1 要堵的洞换了个入口 | `mergeShapedObject`：只有带顶层 `facts` 数组的对象、空对象、裸的事实对象、一层包装才算处理过；其余计入 `skipped_windows`（0 条 → `ExtractNoJson`） | 单测 "valid JSON that is not the agreed shape is never an empty success" |
| I3 | `\` 和 `,` 被 `keepSymbol` 留下，却不算词内字符：`C:\Users\ieav` ⊃ `C:\Users`、`1` ⊂ `1,000` 判 same_fact | 加进词内字符集 | 对照表 2 行 |

#### 重试链（代码缺陷 2 条 + 测试可信度）

| # | 问题 | 修法 | 锚点 |
|---|---|---|---|
| I-1 | **挤出时兜底写失败仍然删档**：积压超过上限、库又写不进——关键词兜底一条没写进去，存档照删，事实永久丢（提示是如实的，但丢了） | 存档不挤；每次退出记一轮 `.wfails`，轮次走完（库一直写不进）才放弃并如实提示 | 单测 "displacement keeps the archive while the store is unwritable…" |
| I-2 | **放弃标记写不出 → 静默删转录 + 留孤儿**：磁盘满恰逢第三振，`.gaveup` 写失败时直接删 `.txt`——没有兜底、没有提示，计数文件留成没有存档做锚的孤儿 | 什么都不删：存档留着，本地写失败计数 +1，连续三次暂停并提示 | 单测 "when the give-up marker cannot be written nothing is deleted" |
| I-3 | 测试可信度：reap 的 e2e 标题两句都测不到（"晚到结果不入库"的断言两条都过；对账式断言恒真）；pty 里三处 `"已放弃" in out` 恒真（正常提示里没这三个字）；"放旧的尝试不付模型调用"与"照常提取 → 网关拒连"落盘相同，单测分不出来；`.kw` 的消费端、存档失败 → 当场兜底、`.gaveup` + `.reply` 合并、reap 的 cfg 释放都没有测试 | 重写断言（`ents.len == 1`、按真实提示语找、先清空登记表）；加 `pending_llm_calls` 计数器让"有没有付调用"可直接断言；补 7 个单测 + 端到端的请求顺序断言 | 见下表 |
| N1 / N2 / N4 / N5 / N6 / N7 | 见到"新鲜"的尝试标记也先删（删了别人的在飞标记 → 重复提取）；未来时间戳没有上界（时钟拨过后存档既不可提也不可挤）；同一 stem 既有 `.gaveup` 又有 `.reply` 时丢了质量高的模型回复；`fs_ops.writeFileAtomic` 那种 `<name>.tmp` 残片不清；入库全失败且轮次也记不了时一声不响；孤儿 `.reply` 计振后留孤儿 `.fails` | 新鲜标记不动；在飞 / 退避只认 24 小时以内；模型回复优先；两种 `.tmp` 都清；补一行提示；没有转录的 `.reply` 直接收尾 | 单测 "pending order and housekeeping…"、"markers with future timestamps…"、"a stem with both a model reply and a gave-up marker…"、"a successful ingest also removes leftover temp files…" |
| N10 / N11 / N12 / N13 / N14 | 没有模型时也说"LLM 提取转入下次启动"；`.kw` 只表示"跑过兜底"不表示成功；同步档 worker 先置位再收尾 provider / io（主线程那时已释放 slot，哪天 deinit 引用 config 就是 UAF）；被弃表满了不登记不日志；放弃时不清旧 `.wfails`（新的 `.gaveup` 被旧的退避期压住）；被打断的尝试最终放弃时提示说成"网关 / 传输失败" | 文案分三种；关键词兜底没有写失败才打 `.kw`（`ArchiveNote`）；provider / io 收尾之后才置位；登记前先回收、满了记日志；放弃时清 `.wfails`；提示带上"或中途被打断" | 单测 ".kw means the keyword fallback really stored everything"、"abandoned sync extractions are reaped…"（槽位带 cfg） |

没改、如实记着的（重试链）：`.attempt` 放旧阈值 5 分钟对"8 窗 × 慢网关"偏短——
单进程有 busy 闸；两个进程时后起的那个只会多记一次退避、不会重复提取（N1 修
之后）；超过 16 份待处理时按目录迭代序取（每一轮循环处理一份，会收敛）；
本地写失败计数只在 worker 成功时清零（偏保守：三次不相邻的失败也会暂停到
重启）；两个进程同时写同一个状态文件时后者的 rename 可能 ENOENT（微秒级窗口，
记一次本地写失败）。

#### 外围（nit，一并修了）

- `keepCase` 收窄到单位里的 b / B（2–4 个字母）：此前对任意字母保留大小写，
  `x2 API` 被折成 `x2aPI`，与它的小写写法判成两条。
- `不须` 进助动词表；合并上限触顶、窗范围没记全（内存不足）时不再静默。
- 模型回显 schema 时的占位实体（`...`、`entity name`、`technology|person`）不进
  实体表。
- `callSummary` 内存不足时 response 的 arena 也释放；`applyHybridLayout` /
  `replaceHistoryWithSummary` 改成"先分配、再清空"——此前清空旧段之后再分配，
  失败时旧对话已经没了，调用方却报"历史未动"。
- `/clear` 重建 system 消息之后，把没摘掉的事实块 / 记忆块槽位放掉（内存不足
  路径下，被清掉的对话的事实会被下一次压缩并回来）；`/skill remove` 的确认框
  之前把要删的完整路径打出来。
- pty：S32 里的 `"已放弃"` 恒真断言换成真实提示语；S32 / S34 等 worker 落盘
  不再用固定睡眠；S34 ② 加"最新一窗先请求"的顺序断言。
- 单测里三处 `openDir(…, .{})` 之后又迭代 → `PENDING_OPEN`；chmod 类测试在
  root 下跳过（权限位对 root 不生效）。

#### 自查补上的一个格子

把"窗内容 × 标记"的全集过了一遍，找到一个会误判失败的格子：facts 完整、后面
跟了一句**既带引号又带花括号**的客套话（`Note: "use { carefully"`），在截断标记下
被当成"被切断的 JSON"而整份失败。切断的判定收紧成"尾段看起来是 JSON 的开头"
（`{"` 起，或截断标记下光秃秃的一个 `{`）。单测 "a stray brace in trailing prose…"。

#### 复审报告里不成立或夸大的

- "displacePendingArchives / pendingDisplacable 没有任何测试"——有：§7.10 的
  "an archive displaced by the cap…"，这一轮又加了写失败的那条。
- "5 分钟阈值偏短 → 双进程重复提取"——N1 修之后，后起的进程见到放旧的标记只
  记一次退避就返回，不提取。

#### 这轮修复过程中自己踩的坑

1. 行号锚点连续三次差一行（Python 脚本的断言拦住了，没写坏文件）；改成"脚本
   落盘 + 先打印行号核对"之后才对。
2. 给对照表的旧行补注释时少了一个逗号、多了一个花括号（编译报错）。
3. 新写的测试里有 4 行是错的：`try` 用在非 error-union 上、拿**含否定词**的
   句子去验"剔除结果 = 归一化结果"、拿没有否定的话去验 `stripped`。都是编译
   或首跑时抓到的。
4. **修 B1 时带出来一个回归，性质测试首跑即红**：B1 把"剔除否定"的输出改成
   按原文范围取整词，输出循环却按**字节**走——全角字母是 3 字节，
   `项目使用 Ｚｉｇ ０．１７` 剔除后只剩「项目使用」，与归一化的结果
   （`项目使用zig0.17`）不一致。99 行对照表全绿：规则①（相等）用的是归一化，
   剔除否定只在规则②（一侧有否定）里参与比较，两侧都没有否定的全角句子根本
   走不到这条路径。于是补了一条对整张表成立的性质测试——每行的每个句子：
   ① `stripped` 与 `hasNegation` 必须一致；② 没有否定时剔除结果 = 归一化结果；
   ③ 归一化幂等；④ same_fact 自反、对称。改完之后 99 行 × 2 个句子全过。

#### 仍然缺的 / 已知上限（在 §7.10 的清单之上追加）

- 词面上仍分不开：定语式的「未」（`未完成的重试要清理` ↔ `完成的重试要清理`
  判翻转）；英文 be 形否定；表外否定（停止 / 防止 / 无法 / 非 / 莫）；模型用一
  句话回"没有值得记的事实"会走三振 → 关键词兜底（落点是污染方向，取决于真
  模型）。
- 保守的漏合并（两条都留，不是错合并）：尾部运算符 / 反斜杠算词内
  （`src/app/` ≠ `src/app`）；`utf-8` ≠ `utf8`、`1,000` ≠ `1000`；全角字母不走
  单位大小写；英文多词事实的"多了细节"基本判不出。
- 只读码验证的：压缩在"先分配、再清空"之后是否真的没有失败点（内存不足
  不可测）；`/clear` 槽位清理的内存不足路径。

#### 本轮验收（最终源码）

- 单测 `zig build test --summary all` → **552 pass / 5 skip / 0 fail**（557；较 §7.10
  净增 13 条：查重 3、解析 2、同步档提示 1、重试链 7）；直接跑测试二进制又
  两遍，结果相同。查重对照表现共 **99 行**，另有一条性质测试对这 99 行的每个
  句子断言上面四条不变量（首跑抓到全角回归，见"自己踩的坑"第 4 条）。
- pty `python3 scripts/pty_suite.py` → **34/34**（S32 / S34 的恒真断言已换成真实
  提示语，等待 worker 落盘不再用固定睡眠，S34 加了请求顺序断言）。
- 交叉编译：三个发布目标构建通过（未在目标平台运行；探针见 §7.10 的 B1）。

### 7.12 第五轮复审（对 §7.11 修复的独立复查；2026-11-28）

§7.11 的修复同样没有直接下结论：三路只读复审（查重 / 延迟提取重试链 /
解析·同步档·外围）专查 §7.11 自己的修复；每条关键发现先用复现工具实测或
对码核实再定论（复现工具把 `fact_dedup.zig` 原样拷出、按仓库 `build.zig` 的
方式接 utf8proc，编成只读命令行；99 行对照表基线 99/99 一致后再跑反例）。
**不闭环**：1 个 🔴、5 个 🟡、约 25 个 🟢。🔴 / 🟡 里 4 个是存量（同步档死线、
`/clear` 的 OOM 悬空、规则②的否定↔否定、跨会话入库顺序），2 个是第四轮修复
只修了一半（带空格的破折号、挤出路径的写失败退避）。下面的行号是修复前的。

#### 查重（🔴 1 条、🟡 2 条，均先用复现工具实测）

| # | 问题 | 实测 | 锚点 |
|---|---|---|---|
| R-1 | **破折号两侧带空格时被整个丢掉**（B2 残留：第四轮只修了紧贴数字的写法） | `重试 3 — 5 次`｜`重试 35 次` → same_fact；`范围是 1 – 2 天`｜`范围是 12 天`、`端口 8000 — 8080`｜`端口 80008080`、`2024 — 2025 年`｜`20242025 年` 同。与"超时 1.5 秒 = 15 秒"同一类错合并 | `fact_dedup.zig:243`（`betweenAlnum` 看原文直接邻居，空格不是字母数字） |
| I-1 | 规则②对"否定 ↔ 否定"也判翻转覆盖：`不要提交 dist 目录`（规则）被 `没提交 dist 目录`（状态）替换；`never commit dist` 被 `did not commit dist` 替换。文件头"两条不可能同时成立"对这个组合不成立 | 两个方向都 superseded | `fact_dedup.zig:754-763`（只看剔除后相等 + 至少一侧剔过否定，不看两侧极性是否不同） |
| I-2 | **存档补提的事实晚于新会话的事实入库，"后处理者胜"把新说法翻回旧说法**。复审员给的触发是切档位；实际更近——提取取**最新**的存档先提，入库却按最旧的回复先入：积压 ≥2 份时（网关故障、连续快速开关）新存档先提先入，旧存档后入，库里留的是旧说法 | `不再使用 WAL 模式`｜`使用 WAL 模式` → superseded；入库不看时间 | `memory_ops.zig:2323-2335`（pickPendingArchive 取最新）、`:887-949`（storeFact 不看时间） |

🟢（实测到，现实命中率低）：`hasNegation` 不折全角——`ＮＯＴ run tests` 的
`stripped` 与 `hasNegation` 不一致，表外缩略（oughtn't）两处口径也不同；
`别的 / 别人 / 别处` 没做构词排除（`不要改别的文件，只改 src` ⊃ `改别的文件`
判 same_fact）；单位大小写——单字母 `5 B` = `5 b`、首字母 `10 mW` = `10 MW`、
全角单位 `10 Mb` = `10ＭＢ`（后者是错合并方向，§7.11 记成了漏合并）；非 ASCII
的词内字符（`²`）不算 token（`5 m²` = `5 m`）；全角字母前的 `！` 被丢
（`！ｆｌａｇ 时跳过` = `flag 时跳过`）；`µ` ≠ `μ`、无 NFC。

#### 重试链（🟡 2 条）

| # | 问题 | 核实 | 锚点 |
|---|---|---|---|
| 🟡-1 | **挤出路径的写失败退避只计数、不看时间**：每次退出记一轮，连续 6 次退出就弃档（可以不到 1 分钟），USAGE 写的是 30 秒到 6 小时共 5 轮。单测连调 6 次不拨时钟、断言第 6 次弃档——把行为钉成了预期 | `not_before` 写了从不读；兄弟路径 collect → `pendingWriteHeld` 是认时间的 | `memory_ops.zig:2044-2057`、`:2075-2081`；单测 `:6197` |
| 🟡-2 | 入库终局提示在零入库时说"其余已入库" / "已入库的保留" | `stored + merged` 可为 0；放弃 / 挤出两条路径用的是 `fallbackOutcome`（如实），只有入库这条不是 | `memory_ops.zig:2720`、`:2725` |

🟢：`w orelse return` 排在记 `.wfails` 之前（`w` 为 null 时永远到不了终局，
生产调用恒非空）；兜底 OOM 时提示说"转录已读不出"；`.fails` 由空回复与解析失败
共用，放弃原因按最后一振的入口说；存档按 `nowMillis` 命名——时钟回拨后刚存的
档被同一次调用挤掉（关键词兜底顶替 LLM），两进程同毫秒退出同名覆盖；超过 16
份时更旧的不可见（会收敛，无模型时不收敛）；`ingestPendingReply` 里
`applyLlmExtraction(...) catch return`——终端写失败时 `.reply` 留着、每轮重复
入库且无提示；日志 "unparseable ×3 — dropped" 在存档因写失败保留时也打。

#### 解析链 / 同步档 / 外围（🟡 2 条）

| # | 问题 | 核实 | 锚点 |
|---|---|---|---|
| Y-1 | 同步档死线 / 出错**没请求的窗不留标记、不报**：用户看到正常的 `Saved N memories`，会话开头那段的事实永久丢（同步档没有存档）。同一函数里空回复是补标记、如实报的 | 只在 `ZIV_EXIT_EXTRACT_MS>0` 的 opt-in 路径；存量 | `memory_ops.zig:326`、`:351`（对比 `:339-345`） |
| Y-2 | `/clear` 重建 system 消息：先释放旧 prompt 再 `try alloc`，失败时 `history[0].content[0].text` 悬空。这一轮给压缩定的"先分配、再清空"，这个兄弟路径没跟 | 仅内存不足可达；存量 | `dispatch.zig:918-925`；`clearHistory` 保留第 0 条（`history.zig:986-991`） |

🟢：写失败提示打两行（I1 之后 `applyAndReport` 那行成了重复）；`isPlaceholder`
不认 U+2026「…」、任何含 `|` 的名字都当占位；`markPendingGaveUp` 的 docstring
仍写"直接删 .txt"；`replaceHistoryWithSummary` 的 `ensureTotalCapacity(alloc, 1)`
差一（实际不可达）；`llmExtractReplyText` 拼接内存不足仍把半截当完整回复；
`windows_broken` 回退整批正序、置位处没有日志；摘要重试后的用量行只显示第二发；
LLM 路径没有空白门（≥8 字节全空白的 content 会入库）。

#### 复审报告里不成立的

- `未来得及跑测试就退去了` 被判成与 `跑测试就退出了` 同侧合并——实测 distinct
  （包含关系本来就不成立）。
- "reap 的 e2e `ents.len == 1` 可能分辨不出晚到结果"——那两条（兜底存的转录句
  与模型事实）实测两个方向都 distinct，且事实类型不同；晚到结果若入库会是 2 行。
- "库只读时 `write_failed` 计数未实测"——单测 `:6197` 就是用 `PRAGMA query_only`
  跑的，断言里有"没写进记忆库"。

#### 文档与代码不一致

- `fact_dedup.zig` 文件头 `:34-35`"数字后面 1–3 个字母是单位，第二个字母起大小写
  不折叠"——代码已是 2–4 个字母、只认 b / B；`:46-47`"表外缩略只用于极性"——
  表内的缩略规则②会剔，说反了一半。
- §7.11 "窗范围没记全时不再静默"——只做到了"不丢"，置位处没有日志。
- §7.11 重试链表最后一行把 N12（同步档置位顺序）、N13（登记表满了）归进了重试链。
- §7.11 I3 说 `C:\Users\ieav` ⊃ `C:\Users` 是靠 `\` 被留下——实际第一个 `:` 与
  第一个 `\` 都被丢（互相不是字母数字），该行 distinct 靠的是第二个 `\`。
- USAGE "入库写失败同样按时间退避（30 秒到 6 小时）"对挤出路径不成立（🟡-1）。
- 两处注释与 I1 / I2 之后的代码相反（`memory_ops.zig:1059`、`:2190-2193`）。

#### 修复（用户裁定："都修复"，单位首字母大小写保留；2026-11-28）

| # | 修法 | 锚点 |
|---|---|---|
| R-1 | `betweenAlnum` 两侧跳过空白再找邻居：都是 ASCII 系字母数字才折成 `-`；另一侧是汉字仍是句读 | `fact_dedup.zig` `betweenAlnum`；对照表 7 行 |
| I-1 | 规则②要求**恰好一侧**剔掉过否定（`sa.stripped != sb.stripped`，两种剔法各比一次）；两侧都否定的落到规则③④ | `classify`；对照表 3 行（含改判的「不要 / 禁止」） |
| I-2 | ① `pickPendingArchive` 改取**最旧**的可提存档——回复按会话先后产生，与入库同序；② `LlmExtraction.origin_ms`（存档 stem）带进入库，`findFactInSlot` 对翻转加一条：来的事实比库里那条早就不是改口——不覆盖、另存一行 | `memory_ops.zig` `pickPendingArchive` / `findFactInSlot` / `ingestPendingReply`；单测 "a stale flip…"、"ingesting an older archive's reply…" |
| 单位大小写 | 数字后 1–4 个字母：首字母与 b / B 保留大小写，全角单位同一口径；不在数字后面的字母照常折叠（`Web` = `web`） | `keepCase`；对照表 6 行；改判 3 行（`x2 API`、`GPT4 Pro`、`10 MB/s`/`10 mB/s`） |
| 🟡-1 | 挤出路径先看 `.wfails` 的 `not_before`：最旧的一份还在退避期就本轮不挤（库写不进时后面的让位者也一样，按顺序各走各的退避）；`w` 为空也记轮次 | `displacePendingArchives`；单测 `:6439` 改成每轮拨时间 + 退避期内不动的断言 |
| 🟡-2 | 入库终局 / 每轮提示按 `stored + merged` 分两种说法，零入库时不再说"其余已入库" | `ingestPendingReply`；单测 "pending collect: write failures back off…" 补断言 |
| Y-1 | 没来得及请求的窗（死线 / 出错）补一个 `UNATTEMPTED_MARK`，解析层计入 `unattempted_windows`（与 skipped 分开），四处提示带「N 窗没来得及提取」 | `llmExtractReplyTexts` / `nextWindowMark` / `parseExtractionReply`；单测 "windows not requested before the sync deadline…" |
| Y-2 | `/clear` 先建新 prompt、先分配新块数组，最后才释放旧 prompt | `dispatch.zig` `/clear` 分支 |
| N-1 | `hasNegation` 折全角、认全角撇号；`flushWord` 改用 `settleNegWord`——表外缩略两处同口径 | `hasNegation` / `WordScan.apostrophe_at` |
| N-2 | `别的 / 别人` 进构词排除；`有 / 之 / 派 / 各 / 具` 进前字集合 | `isCompoundNeg` |
| N-4 | 归一化保留的非 ASCII 字母 / 数字 / 符号算词内字符（汉字、假名仍是边界） | `isTokenChar` |
| N-5 | `!` 后面认全角字母数字 | `keepSymbol` |
| nit | 写失败提示不再打两行；`isPlaceholder` 认 U+2026、带空格的 `\|` 不当占位；`markPendingGaveUp` docstring；`ensureTotalCapacity(alloc, 2)`；`llmExtractReplyText` 拼接内存不足整份当作没拿到；`windows_broken` 置位记日志；LLM 路径 trim + 空白门；摘要用量行两发合计；存档 stem 单调（时钟回拨 / 同毫秒撞名）；孤儿附带文件由 collect 顺手清；ingest 的提示行写不出来不再中断入库；放弃原因措辞对空回复 / 解析失败都成立；兜底 OOM 的提示不再说"转录读不出" | 见各函数 |
| 文档 | `fact_dedup.zig` 文件头（单位规则、缩略否定的口径、R-1）；§7.11 的 N12 / N13 归类勘误见上；USAGE / DESIGN 同步 | — |

没改、如实记着的：`µ` ≠ `μ`、无 NFC（漏合并）；超过 16 份时更旧的暂时不可见（会收敛）；
`.fails` 仍由两类失败共用（措辞已改成对两种都成立）。

#### 这轮修复过程中自己踩的坑（都被测试抓到）

1. 给"No memories stored"那一行加窗提示时，把写失败那一段顺手替掉了——I1 的
   单测立刻红（断言的正是那句"2 条没写进记忆库"）。
2. `if (cond) anchored = true;` 在 Zig 里不是合法语句（赋值不能当 if 的单语句体）
   ——编译错误；改成块。
3. 新测试里留了两行草稿变量，编译前自己看出来了。
4. 复现工具第一次编译：0.17 没有 `std.process.argsAlloc`，要用
   `std.process.Args.Iterator.initAllocator(init.minimal.args, …)`，`main` 的签名是
   `fn main(init: std.process.Init)`；读文件是 `std.Io.Dir.readFileAlloc(std.Io.Dir.cwd(), io, …)`。

#### 仍然缺的 / 已知上限（在 §7.10 / §7.11 的清单之上追加）

- 这轮的裁定带来的漏合并（两条都留，不是错合并）：写法习惯的大小写差异
  （`MB` / `mb`、`kW` / `KW`、`x2 API` / `x2 api`）；同义否定（`不要 X` / `禁止 X`、
  `不` / `没`）各留一行；晚入库的旧说法另存一行（库里会同时有「用 WAL」和
  「不要用 WAL」两条，新的更新时间晚、排前面）。
- 挤出路径"最旧的在退避期就本轮不挤"：库长时间写不进时积压可以暂时超过 8 份
  （每份各自按退避表走完才弃），不是按退出次数收敛。
- `别的 / 别人` 的构词排除会把「别人工处理」这类祈使句里的「别」也排除（该翻转
  的不翻转，两条都留）；`处 / 家 / 国` 没加——「别处理」是真否定。
- 真模型行为仍然没有实测；B1 仍然没有在 Linux / Windows 上实跑（探针见 §7.10）。

#### 本轮验收（最终源码）

- 单测 `zig build test --summary all` → **559 pass / 5 skip / 0 fail**（564；较 §7.11
  净增 7 条：解析 1（Y-1）、重试链 5（孤儿清理、stem 单调、退出文案、轮次记不了
  的提示、旧存档的改口不覆盖）、入库顺序 1）；直接跑测试二进制又两遍，结果相同。
  查重对照表现共 **120 行**（+21：R-1 七行、I-1 三行、单位六行、极性 / 构词 /
  全角 / 非 ASCII 五行；改判 3 行），基线 99 行先在复现工具上跑成 99/99 才开始改。
- 复现工具（`fact_dedup.zig` 原样拷出 + 仓库同款 utf8proc 接法）：三路复审给的
  全部反例修后逐条复核——R-1 的 6 个"带空格破折号 vs 并成一个数"变体全部
  distinct，`3 — 5` 与 `3-5` same；
  I-1 的 4 对全部 distinct；`10 mW` / `5 B` / `10 Mb`/`10ＭＢ` distinct、
  `10 ＭＢ缓存` = `10 MB 缓存`；`ＮＯＴ`、`oughtn't` 照旧 superseded；`！ｆｌａｇ`、
  `5 m²` distinct。
- pty `python3 scripts/pty_suite.py` → **34/34**（S32 的放弃提示断言换成新措辞
  「连续 3 次拿到没法用的回复」）。
- 交叉编译：三个发布目标构建通过（未在目标平台运行）。

## 8. 现在的逻辑（按代码，2026-11-28，对应提交 a6a1f1f）

> §1–§7 是按批次累积的记录；这一节把五轮之后**实际在跑的逻辑**按一次会话的
> 时间顺序收成一份，函数名都是当前源码里的。用户层的说明见 USAGE.md §5.8。

### 8.1 一次会话里（主线程）

1. **启动**（`repl.run`）：打开项目层 `.ziv/memory.db` 与用户层
   `~/.local/share/ziv/memory.db`（用户层不可用就只用项目层）。模型可用时
   `spawnPendingExtraction` 起后台线程补提上次存档（见 8.3）。
2. **提示符循环顶**（每轮）：`reapAbandonedExtractions`（同步档被弃提取的
   回收）→ `collectPendingExtraction`（一次收一份，见 8.3）→ worker 空闲且
   模型可用 → `spawnPendingExtraction` 补位。
3. **第一条真实消息**（`repl.zig` `injectMemoryBlock` 调用点）：先
   `collectPendingExtraction` 一次（上次会话的回复可能刚落盘），再建记忆块——
   取项目层最近 1000 条 + 用户层全部，按 `0.5 × e 衰减（τ = 30 天）+ 0.5 × 与
   锚点的词面余弦` 排序（锚点 = 本条消息的话题向量），置顶的整体排最前，预算
   `memory_budget_tokens × 窗口系数`（200–8000 token）内拼成一块追加到 system
   消息末尾；入选的每条 `touchAmong`（访问次数 +1、更新时间刷新）。只敲命令
   不发言的会话不注入；`/clear` / `/resume` 之后复位，下一条消息重新注入。
4. **每个回合**：`retrieveRelated` 用当前消息再查一遍两层库，词面余弦 ≥ 0.20
   的最多 4 条、且不在记忆块里的，拼成请求尾注（不进历史，前缀缓存不受影响）；
   命中的 `touchAt`。回合结束后拿最近 3 条用户消息的话题向量与首条消息的基线
   比，余弦 < 0.618 且本会话还没重排过 → 重排一次记忆块（同排序、同预算、同步
   续期）。
5. **清理**：cron 每 e×30 分钟（≈81.5 分钟）跑 `memoryDecayTask`，本会话第一次
   注入之后才生效（首次注入后另补跑一次，每进程一次）：两个库各自取"30 天没
   更新、非 `user` 类、未置顶"的条目，按 `e^(-天数/30) × (访问次数+1)` 从弱到强
   清掉 38.2%（候选不足 4 条不清）。
6. **对话边界**（`/quit`、Ctrl-D、`/clear`、`/resume`）：`closeConversation` →
   `sessionEndExtraction`（8.2）；`/clear` 再清历史（保留 system 消息，重建
   提示词、摘掉记忆块 / 关键事实块并释放槽位，ToolRecall 起点前移到 /clear）。

### 8.2 退出时的提取（`sessionEndExtraction`）

- `ZIV_EXIT_EXTRACT_MS>0`（同步档）：`extractSessionMemoriesBounded` 有界等
  模型，结果主线程 `applyAndReport` 落库；超时 → 关键词兜底，被弃 worker 的
  晚到结果只清理不入库。死线内没来得及请求的窗计入 `unattempted_windows`，
  提示写明「N 窗没来得及提取」。
- 默认（延迟档）：
  1. 没有模型 → 先跑关键词兜底 `extractSessionMemoriesCounted`：触发词
     `prefer / always / never / 不要 / 总是 / 喜欢` → `user_preference` 类但
     **留在项目层**；`error / fix / 解决 / 修复` → `error_solution`；
     `function / struct / const / zig` → `technical_fact`。只存触发词所在的
     那一句（≤320 B），`isLowSignal` 挡符号噪声，近似去重；全部写成功才给
     存档打 `.kw`。
  2. `renderExtractionTranscript`：不含 system、不含 harness 帧（技能帧只留
     用户写的 Task 段）、工具参数与结果只留头部、末尾并入会话笔记；不足
     200 B 不存档。
  3. `deferSessionExtraction`：写 `<stem>.txt`，stem = max(now, 最新存档 + 1)
     （毫秒时间戳，撞名继续 +1——存档的先后处处按 stem 比），只存会被提取
     的那一段（最新一头往前，最多 8 × 24 KB）。存档失败且有模型 → 当场跑
     关键词兜底。
  4. `displacePendingArchives`：积压超过 8 份时从最旧的请出——带 `.kw` 的
     直接删；否则先对转录跑关键词兜底再删并提示。兜底写失败 → **不挤**，记
     一轮 `.wfails`（各轮间隔 30 秒 → 6 小时，共 5 轮；退避期内不碰），轮次
     走完才弃并提示"最终没能写入记忆库，已放弃"。

### 8.3 下次启动的补提（后台线程提取，主线程落库）

- `spawnPendingExtraction`：有 worker 在飞（busy 闸）、或存档目录连续 3 次写
  失败已暂停 → 不起。否则 `pickPendingArchive` 取**最旧**的一份可提存档
  （`.reply` 未入库、`.gaveup` 待收尾、`.retry` 退避期内、`.attempt` 5 分钟内
  还新鲜的都跳过）。
- `pendingWorker`：写 `.attempt`（开始时间）→ 读转录 → `llmExtractReplyTexts`：
  按 24 KB 分窗（按消息行对齐），最新一窗一定提，再逐窗往前，最多 8 窗；每窗
  一次 `complete`（`max_tokens` 2048、temperature 0.2），正文里的 0x1F 换成空格，
  每窗后面跟一个窗结束标记——完整 `<window/>`、截断 `<truncated/>`、空回复
  `<window/>`、没请求 `<skipped/>`；回复原文原子写到 `.reply`，删 `.attempt`。
  失败分类：空回复 → `.fails` +1（第 3 次写 `.gaveup`）；其它错误（网关 /
  传输 / 内存）→ `.retry` 记退避（1 分钟、5 分钟、15 分钟、1、2、4、8 小时，第
  8 次 `.gaveup`）；`.reply` 写不出 → 记退避 + 本地写失败计数（连续 3 次暂停
  到重启）。
- `collectPendingExtraction`（每轮一份，stem 最旧优先，`.wfails` 退避期内的
  跳过）：
  - 只有 `.gaveup` → `giveUpPending`：没 `.kw` 的先跑关键词兜底；兜底写失败 →
    存档保留、记 `.wfails` 轮次；轮次走完 → 删全部文件、提示"已放弃"；否则删
    全部文件、提示兜底结果。
  - 有 `.reply` → `ingestPendingReply`：`parseExtractionReply` 按窗标记切窗，
    每窗的结局三种——已处理 / 切断（→ `ExtractTruncated`）/ 没有可用内容（计
    `skipped_windows`）。解析失败（Truncated / NoJson / EmptyReply）记 `.fails`：
    不到第 3 次当场删 `.reply` 让 worker 重提，第 3 次 → `giveUpPending`。成功
    → `applyLlmExtraction` 落库（带上存档时间）；有写失败 → `.reply` 留着、记
    `.wfails` 轮次并提示；全部成功 → 删全部文件，提示"已完成并入库"（0 条时
    如实说"没有需要入库的新事实"）。
  - 顺手清掉没有存档做锚的附带文件（两进程竞态留下的）。

### 8.4 落库与查重（`applyLlmExtraction` → `storeFact`）

- **入库顺序**：窗块逆序（回复里最新一窗在前）、块内正序（提示词要求按对话
  出现顺序、从旧到新列）——"后处理者胜"，改口时库里留最新说法。
- **每条事实**：类型 → 层（模型判 `user_preference` 且用户层可用 → 用户层，
  其余项目层；关键词兜底一律项目层）；`findFactInSlot` 在同类型事实里找
  "同一件事"（先过词面余弦 0.20 预筛，再 `classify`）：
  - `same_fact` → 原地更新：旧正文归一化更长（≤400 码点）就留旧正文，否则取
    新；id、置顶、访问次数、创建时间保留。
  - `superseded` → 以新说法覆盖；但来的事实比库里那条**早**（存档时间 <
    创建时间）时不覆盖、另存一行。翻转命中优先于包含命中。
  - `distinct` → 新增。
- **`classify` 四条规则**（`memory/fact_dedup.zig`）：① 归一化相等 → same_fact；
  ② 剔否定后相等、且**恰好一侧**剔掉过否定（"否定 + 助动词"与"只删否定字"两种
  剔法各比一次）→ superseded；③ 否定同侧 + 子串包含（≥5 码点、两端在词边界）
  → same_fact；④ 其余 distinct。归一化只丢句读：字母数字、汉字、运算符、词内
  标点、非 ASCII 的字母 / 数字 / 符号都保留；全角折半角；破折号夹在字母数字
  之间（可隔空白）折 `-`；数字后面单位的首字母与 b/B 保留大小写。
- id = 内容 + 事实类型的双 Wyhash；写入是 upsert（`scope` 置顶状态保留）；
  实体 / 关系写知识图谱（写时没有读路径；2026-12-11 起有 `/knowledge` 与
  `KnowledgeGraph` 工具，见 TODO P55）。

### 8.5 控制面

`/memory`（统计 + 最近 5 条）、`list / search / show / pin / unpin / forget /
user / project`；`/context` 看注入条数；`SessionNotes`（模型自写的会话便签，
随每个请求的尾注回显，退出并入提取）；`ToolRecall`（按 id 取回工具输出全文，
`/clear`、`/resume` 换掉对话后之前的不再可取）。

## 9. 续：读取与纠正（2026-12-10，对应 TODO P53 第 2、3 批）

三路只读审计（记忆管线 / 长会话压缩 / 图谱与接线）之后做的一批，改动集中在
读取侧与纠正通道；写入侧只做了止噪（TODO P53 第 0 批）。**schema 未动。**

- **行带日期**：注入行以 `[learned YYYY-MM-DD]` 结尾（`memory/injection.zig`
  `renderLine`，取 `created_at`），块尾一行说明「冲突时日期晚的为准」。说明行
  放在块尾：表头后面紧跟的必须是置顶的第一条（pty S30）。
- **推翻**：提取提示词在库里有事实行时多带一段——最多 100 行已有事实 +
  `SUPERSEDE_TAIL`（`memory_ops.zig`）；回复里的事实可带
  `"supersedes":["<旧行正文>"]`。入库时 `supersedeOld` 按正文**逐字**找那一行、
  `description` 改写成 `types.SUPERSEDED_PREFIX` + 原事实类型（软删除）；注入
  与按问题检索跳过这类行，查重不再拿它们比。不动的四种情形：对不上 / 置顶行 /
  新事实刚并进去的那一行 / 存档比库里那条说法早。清单是进程级的快照，落库后
  由 `refreshExistingPromptIfNeeded` 重建；worker 在飞时不重建（它正在读）。
  同步档不带清单。
- **块重排**：`landedFactSeq` 记"第几批落库"；提示符循环顶发现序号变了就
  `reRankMemoryBlock` 一次（与漂移重排共用 `mem_block_rebuilt`）。
- **漂移判定**：`topicVectorOfLastUserTurns` 的均值重新归一化。
- **`MemoryForget`**：`tools/memory_forget.zig` 的有界队列 + 主线程
  `applyForgetRequests`（恰好一行以前缀匹配且未置顶才删）。
- **嵌入**：分词按码点认分隔符（中文标点、全角标点、弯引号），码点特征流式
  计算不设上限。vec0 表里**旧向量是旧算法算的**，与之后的查询向量不同空间——
  洞察查重在存量行上会漏判（只是多存一条同义洞察，上限三条），不迁移。
- **检索门槛**：短于 `RELATED_MIN_QUERY_BYTES`（12）的提问不查；`RELATED_MIN_COS`
  仍是 0.20（§9.1 的数字不支持现在改）。

### 9.1 词面检索基线（2026-12-10，`zig run` 一次的输出）

`scripts/memory-baseline.json`：18 个提问、14 条全局干扰池。按问题检索的口径
（前 4、过阈值）。改前 = 本批之前的 `util/embedding.zig`。

| 阈值 | 改前：前 4 命中 / 其中噪声 | 改后：前 4 命中 / 其中噪声 |
|---|---|---|
| 0.15 | 51 / 41 | 52 / 41 |
| 0.20 | 24 / 16 | 18 / 11 |
| 0.25 | 16 / 9 | 16 / 9 |
| 0.30 | 4 / 2 | 4 / 2 |
| 0.35 | 2 / 1 | 4 / 2 |
| 0.40 | 0 / 0 | 0 / 0 |

读法：当前阈值 0.20 下，18 个样本召回 7 条该召回的，同时带回 11 条不相干的。

> 2026-12-30 更正：脚本（`memory_baseline.zig`）此前把每条**命中的相关记忆**也计进了噪声列（两个独立 `if`，而每条 relevant 都也在 pool 里）——同一份数据的真实数字是召回 7 条、噪声 4 条（噪声率 36%，不是 61%）。本文后续引用 11 条的地方按此读；按问题检索默认关的裁定基于**真实库**的实测（97% 的提问带回噪声），不受影响。
同义改写（「怎么跑测试」对「提交前运行 zig build test」）在哪个阈值都召不回——
这是词面方法的上限。样本是人工写的，不代表真实库分布。

### 9.2 没做

- 真模型行为：`supersedes` 的判断准确率、压缩摘要带上保留块后的实际保真度，
  都只有 mock 路径的测试，没有对真网关跑过。
- 按问题检索的通道按 9.1 的数字是净噪声为主，留着没动（阈值没调）。
  → **2026-12-11 已默认关**（设置项 `related_memory_retrieval`，TODO P56）。
- 语义向量、图谱读路径、工作记忆层的去留：等 9.1 的基线换成真实库的样本
  之后再裁。→ 图谱读路径已补（TODO P55）；用户裁定工作记忆层与向量索引
  **不删、要用起来**：入库前过滤已做（`memory/worth.zig`，TODO P57 A）；
  工作记忆 = 本会话用户立的规矩、向量索引经 `/memory search` 与
  `MemorySearch` 有了读路径、事件环 → 退出存档的会话信号（TODO P57 C–E）。
- `healthCheckTask` 喂给监控的记忆条数 / 库完整性仍是写死的 0 / true：
  没有规则读这两个字段，健康信号改走 `/memory` 与启动 / 退出提示。

