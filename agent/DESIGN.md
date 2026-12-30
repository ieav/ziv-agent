# Ziv — Zig 自学习 Agent 完整设计文档

## 现状对账表（v4，2026-11-10 v0.9.0+ — 本文档与实现的差异以本表为准）

**v4 新增：超纲兑现登记**（设计之外长出、且已实证的能力——对账基准
从「承诺是否兑现」扩展到「实现领先设计的部分」，防止设计文档滞后失真）：

| 超纲能力 | 实证锚点 |
|---|---|
| Bash 后台任务 + /bg 面板（退出零孤儿） | pty S13 三不变量 |
| 四路审查修复批（2026-12-20，TODO P64）：权限规则匹配识别命令替换（allow fail-closed / deny 剥替换体）、工具参数「完整但非法 JSON」按错误类型与截断分流（malformed 不进预算梯子）、MCP 重连 argv 深拷、多窗口 pending 协议加固（tmp 带 pid / attempt 续租 / stem O_EXCL 占位）、hooks stdin 线程化、/rewind 原子恢复保权限、MemoryForget 审计日志、两层库迁移失败重试 | 单测 728 pass / 735（新增 6 条：替换 smuggling 表驱动、malformed 三形状、Claude settle 四形状、name 防重、stem 并发占位 20 轮）；pty 98/98 ALL GREEN；链路闭环复审 7 条链读写点成对核对 |
| WebFetch 工具（HTML→MD / gzip 透明解压 / UTF-8 净化） | 真网 example.com + 404 报错行 |
| 压缩强度对齐 CC：双侧折叠（tool_use 参数 + tool_result）+ 保留窗 12K 硬上界 + 压后 45% 目标 | 用户真实会话回放 81,845→2,937 tokens（28:1） |
| 前缀缓存观测：cached_tokens 解析进 /stats | 真会话 82% 命中（mock 注入 5/轮→5% 锁定解析链） |
| 子代理深度：tools 白名单 / fork 继承（≤16K）/ max_turns | S14 网络层实证（白名单+暗号随 fork 到达） |
| 退出延迟提取：转录存档 → 下次启动后台补提 → 提示符循环落库 | 慢网关 30s 下 /quit 0.5s；双会话全链（存档→补提→入库 0 残留） |
| 延迟提取的有界重试：回复没用三振 / 网关失败按时间退避（约 15 小时）/ 入库写失败按时间退避（约 8 小时，挤出路径同样认时间）/ 放弃与挤出先过关键词兜底再提示；积压多份按旧 → 新提取，旧存档的改口不覆盖新说法 | 单测（存档管线 29 条，含 2 条走真 spawn 路径）+ pty S32 七段；memory-fix-plan §7.9–§7.12 |
| 延迟提取在 Linux / Windows 上可用：打开存档目录一律带 `.iterate` | std 源码（Linux O_PATH / Windows LIST 权限）+ 三个发布目标交叉编译通过；**未在目标平台实跑**；memory-fix-plan §7.10 B1 |
| 提取回复按窗解析：每窗带结束标记，截断 / 没有 JSON / 先回 `{}` 再截 / 合法 JSON 但形状不对都走重试链或被判"没有可用内容"；没来得及请求的窗如实计数；窗内按对话顺序入库 | 单测（解析 13 条、假 provider 2 条）+ pty S32 ⑥⑦、S34 三段；memory-fix-plan §7.10–§7.12 |
| 事实查重不丢符号：`!=`≠`=`、C#≠C、build.zig≠build.zig.zon、10 Mb/s≠10 MB/s、`3—5`≠`35`（带空格的 `3 — 5` 同）、`10 mW`≠`10 MW`、`→`≠`←`；反引号不是否定；长标识符不会被截断成"翻转"；否定↔否定（不要↔没）不覆盖 | fact_dedup 120 行回归对照表（五轮审查的反例逐行钉住）+ 一条对全表成立的性质测试 |
| 语义去重（sqlite-vec 内嵌 vec0 KNN + hash 嵌入） | ❌ **从未接入生产**：`isSemanticDup`（阈值 0.35 曾实测定标：改写 0.40-0.49 / 无关 0.07-0.10）零消费者，2026-12-29 P65 A5b 删除；入库查重一直是上一行 `fact_dedup` 的词面规则。sqlite-vec 本身仍内嵌，读它的只有 `/memory search` 的"相近"栏（USAGE §2.3 已对账） |
| 宽度判定 Unicode 表（utf8proc 内嵌） | 歧义字符整类根治（—±×÷），真机混排表格全行对齐 |
| 表格实心制表线渲染 | ┌─┬─┐ 全框 + CJK 显示宽对齐 + 窄终端收缩 |
| 配置操作规程 v2.1（唯一事实源文档） | docs/config-ux-design.md：六不变量 + 按键语义总表 |
| 项目根锚定（子目录共享上级 .ziv） | S15：横幅提示 + 根记忆子目录可见；docs/ziv-project-root.md |
| MCP 启动自动连接（mcp_autostart） | 配置即连，ZIV_MCP_AUTOSTART=0 可关 |
| Skill 工具门（tools: 声明强制） | 真机：声明 FileRead 的 skill 请求 Bash 被拒→收敛纯文本 |
| harness 效率批次计划与迭代队列 | docs/harness-efficiency-plan.md（2026-12-09 对账：M7 `-p` 与 M6 Hooks 已于 2026-11-08 完成、M4 后台化明确延期、M5 Workflow 仍是 spike——此前写的「M4-M7 排期」已过时） |
| tree-sitter 战略位 | 里程碑 1（编辑后语法校验，六语法）**已完成**（2026-11-08，`util/treesitter.zig` + `deps/tree-sitter/`）；里程碑 2（符号索引进 FTS5）、3（按需语法加载）未做。2026-12-09 对账：此前写「方案已定待开工」已过时 |
| 记忆修复批次（2026-11-27）：注入即续期 + 首条消息注入 + 按问题检索 + 关键事实全覆盖 + ToolRecall / SessionNotes | docs/memory-fix-plan.md：单测 476 pass / 5 skip，pty 29/29（新增 S28/S29）；schema 未动 |
| 记忆修复续批（2026-11-27）：事实查重+ 分窗提取覆盖完整对话 + `/memory` 子命令与置顶 + 用户层（跨项目）+ 多窗口可见性修复 | docs/memory-fix-plan.md §6：单测 492 pass / 5 skip，pty 30/30（新增 S30）；schema 未动（置顶复用 `scope` 列） |
| 记忆修复批的代码审查与再修（2026-11-27）：审查查出 /skill reload 越界 panic、截断回复丢档、查重丢真事实等；修复后二次复审又查出修复引入的回归并再修 | docs/memory-fix-plan.md §7（含 §7.8 二次复审）：单测 504 pass / 5 skip，pty 33/33（新增 S31-S33）；schema 未动 |
| 记忆修复批的三～五轮复审与再修（2026-11-28）：Linux / Windows 的存档目录 iterate、提取回复按窗解析、查重不丢符号、重试链有界且认时间、积压按旧 → 新入库、旧存档的改口不覆盖新说法、同义否定各留一行、单位首字母大小写保留 | docs/memory-fix-plan.md §7.9–§7.12 + §8（按代码的现状逻辑）：单测 559 pass / 5 skip（564），pty 34/34（新增 S34）；schema 未动；真模型行为与 Linux / Windows 实跑未验证 |
| 效率批 P46（2026-12-06）：推理强度按轮次分配（`/effort` 菜单，auto 默认）+ 思考护栏 + 思考 token 观测 + 账户并发退避 + 断流重试 + 时长显示分级；真模型效率基准入仓 | scripts/bench/（README 含纪律与边界）；强度/护栏判定为请求的纯函数（2026-12-06 结构重做）+ 思考护栏流式截断（重复验证每档 3 次：auto 9/9、max 6/9）；pty S36–S49；TODO P46（基线 / 对照 / n=3 重复验证、闭环复查记录） |
| 效率批 P47（2026-12-08）：工作流 RCA——ziv 自身开销可忽略，慢在轮数 × 首 token 与生成量；第一批 ziv 侧改动：会话环境块（system 末块 + 逐回合 git 尾注，子代理同带）、Bash 目录护栏、读上限 1000 行 / 46 KiB 与工具输出 48 KiB、Grep 上下文行、工作法提示（一轮拿齐 / 验证收敛）、截断阈值 8,000；顺带修单文件 Grep 永远无命中 | util/env_context.zig（仓库可控文本清洗、git 调用带 fsmonitor 关闭——自审后修）；单测 595 pass / 5 skip；pty S49–S54；TODO P47（含 178 s 跑偏的更正：模型自填 working_directory）；真模型 n=3 验证待跑 |
| 显示与活性批 P48（2026-12-09）：工具输出显示档三态（full / brief / **key**，默认 key 关键链路；Ctrl+O 循环切档即写盘，`/config` 同名项，热重载即时生效；错误结果与 `/run` 至少 brief）、状态行 spinner 帧、退避等待走状态行（账户并发 5/15/30/60 s 等待可视可取消；TTFT 重试的裸 sleep 换可中断）、自动提炼压缩期间状态行声明 | turn/tools.zig（`tool_display` 三态）+ turn/stream.zig + repl.zig `waitInterruptible`；单测 598 pass / 5 skip（603）；真二进制 pty 冒烟（Ctrl+O 三连切档落盘、重启读回、`/config` 项、key 档 `/run` 抬升）；spinner / 退避状态行的真模型观感未验；TODO P48 |
| 轮间命令一期 + Ctrl+O 回溯展开（2026-12-09）：回合中排队的命令按 `slash_commands.Midturn` 三级分类——只读类 / 设置类在**下一个轮间安全点**执行（工具批次收尾后、下一次请求前；`repl.zig` 的 `runMidturnCommands`，照 ask.zig 的「取下 region → 执行 → 重挂」路径），动会话的与未知命令仍等回合结束；设置类对本回合生效。Ctrl+O 离开 key 档时把被藏的最近 3 条输出当场补打（`LastTools.markHidden / hiddenRefs` 记账 + `lineinput.on_verbose_expand`） | `util/slash_commands.zig`（Midturn + 18 行打标）、`util/lineinput.zig`（`queued_wait`、`queuedTakeRunnable`）、`repl.zig`；单测 601 pass / 5 skip（606，新增 3）；pty S35 改契约 + 新增 S55（设置类对本回合生效 / 只读类轮间执行 / wait 类不插队 / region 重挂 / 回合中 Ctrl+O 展开）与 S56（提示符下展开且只展开一次）；TODO P48 续 |
| 轮间命令二期（2026-12-10）：`Midturn` 加 **instant** 一级（只读且只碰内存/文件的 11 条命令），工具阶段的按键循环每圈排空即时类——工具在工作线程上跑、主线程执行命令，照「取下 region → 执行 → 重挂」；读数据库的 /knowledge、开菜单的 /bg 仍只到轮间。`midturn_subs` 子命令白名单：/memory（无参 / list / search / show）、/mcp（无参 / list）、/agents（无参）归只读类，其余写法仍等回合结束 | `util/slash_commands.zig`、`util/lineinput.zig`（`queued_instant`、`queuedTakeRunnable(gap)`）、`repl.zig`（`runMidturnCommands(ctx, w, gap)`，工具阶段循环每圈调用）；单测 601 pass / 5 skip；pty S35 / S55 断言随「即时」更新，新增 S57（即时类在工具跑完前执行、只读类在轮间、子命令分类、不插队、工具不受扰）；/code-review-skill 逻辑闭环审查后四处修正 + S58（模型生成中按 Ctrl+O：反馈行与展开块落在流中段、后续内容照常、正常收尾）；TODO P48 续·二期 |
| 退出归还终端（2026-12-10）：`Goodbye!` 之后先弹协议 + 沉降（80ms 持续丢弃在途按键）+ 恢复模式，**再**跑约 30 个资源回收的 defer（此前挂在最后执行的 defer 上，回收期间终端仍是 raw + kitty 协议）；Ctrl-Z 挂起弹协议、resume 推回；SIGINT/SIGTERM 兜底处理器用 O_NONBLOCK 写弹协议 + TCSAFLUSH（此前只恢复模式，协议永远留在终端里） | `repl.zig` `releaseSessionTty`、`termio.zig` `settleInput` / `popProtocolsNonBlocking`、`lineinput.zig` Ctrl-Z、`menu.zig` `restoreFromSignal`；pty S59（带 40ms 延迟的假 kitty 终端：弹协议后窗口内按的键被丢弃——修复前复现泄漏 `ESC[117;5u ESC[119;5u`）、S60（挂起 / resume / 退出协议栈平衡）、S61（信号退出弹协议且保留信号退出码）；TODO P50 |
| 非流式响应解压 + 辅助调用强度（2026-12-10）：Zig 的 HTTP 客户端默认声明 `accept-encoding: gzip, deflate`，`Response.reader()` 交出的是**压缩字节**——非流式 `complete()` 把 gzip 正文当 JSON 解析，上报成不带详情的 InvalidRequest；大模型网关自 2026-11-13 起压缩 JSON 响应，记忆提取 / 提炼压缩 / 子代理 / 权限分类器全部静默失效（聊天是流式、SSE 不压缩，所以主链路正常）。现在非流式读体统一走 `provider.readBodyPlain`（按协商编码解压，解压器本体是 `util/http_body.zig`，`/config` 的模型列表与远程 MCP 的 HTTP 响应同走它——网关对 `/models` 同样回 gzip），200 但正文不是补全时把长度 / 开头字节 / 摘要记进错误详情与 `[ERR]` 行；辅助调用（提取 / 反思 / 质量门 / 分类器）带 `effort.auxEffort`（auto → low）——不带时思考型模型把 2048 的输出上限全烧在推理上，正文只剩 `{"` | `llm/provider.zig` `readBodyPlain` / `noteUnparseableBody`、`llm/openai.zig` `sendRequestImpl` / `complete`、`llm/claude.zig` 同两处、三个后端的流式读体（`Decoder.reader`，pty S63）、`memory_ops.zig` `BackgroundLlmConfig.effort` 与提取链、`tools/classifier.zig` `effort`；单测 5 个（mock `gzip_json` / `not_json` / `gzip_models`）；pty S62（在装机旧二进制上复现失败）；真网关实测卡住 6 天的存档 8.5 秒入库；TODO P51 |
| 配置命令选择器 + 辅助调用强度 + 流式解压 + 线程局部错误详情（2026-12-10）：带参数的配置 / 管理命令**不带参数 = 选择器**（`/mode` 六档取代轮换、`/style` 两档、`/config` 数值项预设值 + 自定义、`/skill` 子菜单、`/skill` `/mcp` `/memory` 的第二级参数从现成列表里选），带参数照旧直切，管道保持原行为；回合中属于「轮间只读显示」的裸形态不做菜单。辅助调用（提取 / 压缩摘要 / 反思 / 质量门 / 分类器）一律 `reasoning_effort=low`——实测 high / 默认档都把输出上限烧在推理上截断，提示语压不住。三个后端的流式读体也走解压器。错误详情从进程级全局 + 自旋锁改为线程局部（泵线程的原因经 `StreamJob.err_detail` 带回调用线程）；**被高优先级层覆盖的设置写回那一层**（`config.zig` `syncOverriddenLayersAt`——`/mode plan` 之后改别的设置不再被项目层盖回去） | `commands/config_menu.zig` `runModePicker` / `pickNumber`、`commands/dispatch.zig` `completeSkillArgs` / `completeMcpArgs` 与 `/mode` `/style` 分支、`memory_ops.zig` `MemoryPicker` / `pickMemoryId`、`llm/effort.zig` `auxEffort`、`llm/provider.zig` `threadlocal` 详情、三个后端的 `stream_decoder`；单测（aux 一律 low、流式 gzip、详情线程隔离）；pty S63（流式 gzip，旧二进制复现卡死）、S64（六组选择器）；TODO P52 |
| **结构体检（2026-12-09，只查不改）**：本表 v3 的三处承诺已与代码不符，详见行内更正——§四 的四选项错误选择器自 `238b204`（2026-11-13）起无生产调用方；§二 的 ThreadPool 已被按批次 `std.Thread.spawn` 取代（二进制零符号）；§五 的「repl ≤ 2000 行」验收达成后回涨到 3340 行，且抽出物 `session/memory_ops.zig` 长到 7088 行。其余结论（单模块无分层约束、下层反向依赖 repl.zig、无 CI）登记在 TODO P49 | 锚点：turn/error_recovery.zig:70（DEAD CODE NOTICE）、tools/orchestration.zig:77、`git log --oneline -60 --name-only`（repl.zig 21/60 笔）、build.zig:58（唯一 root module）、`nm zig-out/bin/ziv` |
| 长链路保真 + 记忆读取 + 止噪（2026-12-10，TODO P53）：压缩保留块收**用户原话**（首条任务消息无条件保留，其余从两端往中间装进 600 token；关键事实只从助手发言提炼）；摘要请求带保留块与会话笔记；hybrid 的回合锚只认真正的提示；记忆行带学习日期；新事实落库后记忆块重排一次；话题向量归一化（漂移重排此前在第 2–3 轮被普通追问误触发）；提取时的推翻（`supersedes` → 软删除，`/memory pin` 恢复）；`MemoryForget` 工具（内置工具 18 → 19）；`/diagnose` `/research` 不再入库、关键词兜底只扫用户发言、质量门 fail-closed；嵌入分词认中文标点；记忆健康信号（最近学习时间、提取积压）；子代理续轮在读到 ≥ 6 KiB 结果后升 high | `turn/history.zig` `buildKeptBlock`、`llm/compaction.zig` `isRoundAnchor`、`memory/injection.zig` `renderLine`、`session/memory_ops.zig` `supersedeOld` / `pendingBacklog`、`tools/memory_forget.zig`、`llm/effort.zig` `SUBAGENT_HEAVY_BATCH_BYTES`；单测 629 pass / 5 skip（634）；TODO P53；词面检索基线 `scripts/memory-baseline.json`（docs/memory-fix-plan.md §9）|
| 思考吃光输出预算的恢复（2026-12-11，TODO P54）：判定 `llm/provider.zig` `reasoningAteBudget`——到输出上限、没有工具调用、正文为空或只剩几个 token（此前只认「0 个内容块」，思考 16,382 + 正文 2 个 token 的响应被当成回答收下）；主循环 auto 档先降 low、预算不变重发一次（带提醒），仍不行再翻倍加预算到 32768，固定档只加预算；子代理与 `-p` 只有降 low 重发一步；全部失败时明说 | pty S48（改契约：同预算 + low）、S67（固定档仍翻倍）、S68（正文只剩「状态」的形状，装机旧二进制上复现失败）；单测 630 pass / 5 skip（635）|
| 第 4 批：反思并入提取 + 知识图谱读路径（2026-12-11，TODO P55）：**反思引擎删除**（`memory/reflection.zig`、后台反思线程、洞察收件箱、质量门连同测试一并删；它只看得到用户提问原文，产出套话），教训改由提取产出——事实类型加 `lesson_learned`（≤3 条，项目层，走同一条入库 / 查重 / 注入路径）；**知识图谱**补读路径（`knowledge/graph.zig` `neighbors` / `searchNodes` / `orphanNodes` / `recentEdges` / `removeNode`），`/knowledge find · search · edges · orphans · forget`，模型侧 `KnowledgeGraph` 工具读提示符处冻结的内存快照（内置工具 19 → 20）。**没动**：按问题检索的通道（真实数据实测以噪声为主，等裁定）、语义向量、工作记忆层 | `memory/extraction.zig` `FactType.lesson_learned` + `session/memory_ops.zig` `EXTRACT_INSTRUCTION`；`knowledge/graph.zig` 读路径、`tools/knowledge_graph.zig`（快照 + 工具）、`repl.zig` `printKnowledge`；删 `memory/reflection.zig` 与 `memory_ops.zig` 的 runReflection / reflectWorker / drainReflectionInbox / insightPassesGate；单测 623 pass / 5 skip（628）；pty 69/69（新增 S69）|
| 按问题检索默认关 + 入库前过滤（2026-12-11，TODO P56 / P57 A）：设置项 `related_memory_retrieval` 默认 `false`（真实库 + 真实提问实测，97% 的提问都会带回东西、几乎全是噪声），S29 显式打开、新增 S70；**入库前过滤** `memory/worth.zig`——一条事实在查重 / 入库 / 向量索引之前过一遍确定性判断（助手在对用户说话、进度旁白、自我介绍、说了一半、几乎全是符号），两条提取路径共用，被拒的不进库、不写向量；真实库 33 行标注样本上噪声拒 15/21、有用留 12/12（`scripts/worth_check.zig`）。同日清理了 `~/temp/chat/.ziv/memory.db` 的存量噪声（33 → 12 条，图谱 27 → 7 节点，用户逐项授权，备份保留） | `config.zig` `related_memory_retrieval`；`repl.zig` 按设置门控；`memory/worth.zig` + `session/memory_ops.zig` `worthStoring`（`storeLlmFact` / `storeCandidates` 两处）、`EXTRACT_INSTRUCTION`；单测 628 pass / 5 skip（633）；pty 70/70 |
| 三处只存不读的接上读 + 运行时监控接上用（2026-12-11，TODO P57 C–F）：**工作记忆**重新定位为"本会话用户立的规矩"——用户发话时取"立规矩"的那一句收进去（不调模型，过 `worth` 的门），读在两处：派子代理时进它的系统提示（此前子代理只拿到任务文本）、压缩后进保留块（只列已被压掉的消息里说的）；落库的行不再回显进去。**按需读记忆**：模型侧 `MemorySearch` 工具（内置 20 → 21，关键词命中优先、其次词面相近，读提示符处冻结的行快照），记忆块装不下时块尾注明还有几条并指路；人侧 `/memory search` 改成按关键词（空格分词、命中多的在前），不含关键词但词面相近的由**向量索引**补上——`vec_memories` 第一次有了读路径（`vec_dedup.knn`）。**事件环**有了读者：退出存档尾部带"会话信号"（只收异常：工具报错、子代理失败、思考吃光预算、用户 Esc 打断、健康检查告警 + 规则名），给教训提取当线索；`emit` 加锁（agent_dispatch 在工具线程上报）；15 种事件全部有了发送方，`reflection_produced` 改名 `lessons_produced`。**监控**：5 条规则喂上真数据（子代理成败、记忆库完整性每 10 分钟、网络类失败），`/context` 如实标出 2 条没有数据源的规则，从未启动的后台线程连同其中编译不过的调用删除 | `memory/working.zig`（规矩 + 发布快照）、`memory/memory.zig` `captureSessionRule` / `changes`、`memory/extraction.zig` `sessionRuleSentence`、`agent/subagent.zig` 规矩段、`turn/history.zig` 保留块规矩段、`tools/memory_search.zig`（快照 + 工具 + 打分）、`memory/injection.zig` 块尾指路、`memory/vec_dedup.zig` `knn`、`task/event_bus.zig`（锁、`clear`、`summarize`、`budget_burned`）、`session/memory_ops.zig` `sessionSignalsText`、`runtime/monitor.zig`（计数 + 未启用标记） |
| 逻辑闭环审查（2026-12-11，TODO P58：五路独立审查 + 真模型核对）：**真模型跑出来的两处**——推翻用的"已有事实"清单在启动时没建（seq 与 landed_batches 同为 0 时直接返回），而且补提起跑早于循环顶那次刷新，主路径上提示词里的清单一直是空的（4 跑都不回抄 `supersedes`）；low 重试得到的回答可能答错（「9.11 和 9.9 哪个大」），现在有一行提示。**两路审查各自独立发现的**——压缩保留块把上一版摘要（user 角色、模型写的）当成"用户原话"；事实段的预算数的是整个块，旧事实每次压缩被整段丢掉。**其余**：规矩取句的全角标点判断拿一个字节去比（永远不成立）、按 150 条真实输入校准（收 6 条全对）；入库门里几个无条件词挡掉正经规矩；过滤挪到 φ 之前；屈折变形恢复命中；子代理本来就是 low / 固定档时预算被吃光直接交回残句；规划轮的重发提醒也催"落地改动"；取消子代理扇出被算失败；任务健康按窗口、监控按事故计数并在 /clear 归零；健康检查读到的上下文水位晚一个提示符；库完整性三态；MemorySearch 英文整词、短提问不靠"相近"、查到的行续期、快照到期重建；向量索引随嵌入算法版本重建；`-p` 也有记忆 / 图谱快照；`MemoryForget` 标成破坏性；一批过时注释与文档 | `turn/history.zig`（`userTextOf` / 事实段预算 / 定界行中和 / 提示）、`llm/compaction.zig` `isSummaryText`、`session/memory_ops.zig`（`existing_prompt_built`、`supersedeOld`、`storeLlmFact`、`storeCandidates`、`healthCheckTask`、`reindexVectorsIfNeeded`、`SUPERSEDE_TAIL`）、`repl.zig`（启动时先建清单、取回作废规矩、快照刷新点、预算梯子）、`memory/worth.zig`（`judgeUserRule` / `stripOpener` / 标记表）、`memory/extraction.zig`（规矩取句重写、屈折后缀）、`memory/working.zig` `dropFrom`、`agent/subagent.zig`（预算翻倍 + 无可用回答、规矩段）、`llm/effort.zig`（规划轮提醒）、`tools/agent_dispatch.zig`（取消不计失败）、`tools/memory_search.zig`（整词 / 单元去重 / 续期队列 / 到期重建）、`memory/vec_dedup.zig`（索引版本）、`storage/database.zig` `integrityStatus`、`runtime/monitor.zig`（`noteFailures` / `resetFailCounts`）、`agent/oneshot.zig`（只读快照）；第二轮（专审修复本身）再修三处：回合中重建记忆快照会释放工具线程正在读的内存（撤掉）、`MemorySearch` 分词的越界下标、否定翻转的"学到的日期"其实没写进库（`updateContentRelearned`）；单测 648 pass / 5 skip（653）；pty 74/74（S48 改契约，新增 S74） |
| 老缺陷 A 组（2026-12-13，TODO P59）：此前体检坐实、不涉及口径的八条——**看门狗在取消 / 超时强杀之后立刻释放 State，而请求线程的读这才失败、栈展开时的 `finish()` 还要写它**（每次 Esc 取消都走），改成两方引用计数、最后放手者释放；**会话存档三处静默丢消息**（先推进 `persisted` 再提交、残留事务让此后每次 `BEGIN` 静默失败、`/clear` 开不出新行时新对话写进旧会话），改成提交成功才推进、`BEGIN` 失败先回滚清场再试、开不出新行就暂停存档并每次补开；`api_keys.ollama_host` 只写不读；后台任务日志的 cwd 相对路径改走 `zivroot`；PreCompact 钩子补齐 `/compact phi` 与溢出应急两条；`/style` 落盘后刷新热重载基线（实测会触发一次假重载并把运行时切过去的模型回卷）；`html_md` 的两块模块级缓冲改到调用方栈上（并行 WebFetch 会串）；**子代理循环的泄漏**——每轮响应的 DOM 从不释放、没被折叠的工具结果正文永久泄漏、折叠产生的新块与标记从不释放，改成 run 结束统一释放。顺带：代码索引的进程级连接改用进程级分配器（原先用调用方的 arena，arena 回收后 `closeGlobal` 释放野指针） | `util/llm_watchdog.zig`（`State.refs` / `finished` / `alloc`、`release`、`watchdogThread`）、`session/session_store.zig`（`begin` / `commit` / `ensureRow`、`needs_new_row`、`rotate`）、`config.zig`（`ollama_host` 解析）、`tools/bg_tasks.zig`、`tools/bash.zig`、`commands/dispatch.zig`（`applyOutputStyle`、`/compact phi`）、`repl.zig`（溢出路径的钩子）、`hooks/hooks.zig`、`util/html_md.zig`（`tagName` / `decodeEntity` 带缓冲参数）、`agent/subagent.zig`（`doms` / `owned`、`foldStaleResults` 的 `ba` + `owned`）、`knowledge/code_index.zig`；单测 657 pass / 5 skip（662）；pty 75/75（新增 S75） |
| 老缺陷 B 组（2026-12-14，TODO P60；用户逐条裁定）：**auto 模式分类器失败不再放行**——`classifier.classify` 把失败上抛，交互的权限门转去问用户，无头路径（`-p`）失败即拒；`auth_mode` 里自己调分类器的重复实现删除。**钩子失败仍放行但不再静默**：PreToolUse 超时 / 起不来 / 非 2 非零退出攒进通知队列，提示符处打一行黄色 `[钩子异常]`。**SQLite 改按 `THREADSAFE=2` 编译**（多线程模式：全局状态线程安全，连接仍不跨线程共用）。**带写权限的子代理派发先问用户**（auto / default）：批准后这一次派发按 accept_edits 走，此前恒被拒；结果第一行提示"子代理的改动没有快照、/rewind 回滚不了"。**配置文件损坏不再静默**：启动时提示 + 挪成 `.broken` + 交互会话按只读启动 | `tools/classifier.zig`（`verdictFromText`、失败上抛）、`tools/auth_mode.zig`（`classifyHeadless`、Step 1b'）、`tools/registry.zig`（`ask.must_ask_user`）、`turn/ask.zig`（失败保持询问、批准标记）、`tools/agent_dispatch.zig`（`write_granted`、结果提示）、`hooks/hooks.zig`（`takeNotices`）、`repl.zig`（通知打印、`forced_readonly`）、`config.zig`（`brokenSettingsFiles` / `quarantineBrokenSettings`）、`agent/oneshot.zig`、`build.zig`；单测 665 pass / 5 skip（670）；pty 78/78（新增 S76–S78，S19 改契约） |
| P59 / P60 的闭环审查（2026-12-14，TODO P60 末）：四路独立只读审查 + 补验。**三个阻断**——批准"让子代理改文件"却把 MCP 工具整体给了子代理（`PermissionContext.edits_only`：批准出来的 accept_edits 只放行文件写 / 编辑）；被迫只读能被"打开 `/mode` 选择器或 `/config` 又按 Esc"静默解除（`ReplCtx.forced_readonly`，只有真的改了模式才解除，菜单显示实际生效的那一档）；会话中途改坏配置时提示说"沿用旧设置"、实际当场换掉（重载遇到损坏文件就这一轮不应用）。**重要**——批准标记改计数、只有"必须由用户答"的那一问才留批准、受保护路径补 `.ziv/settings*` 与相对 `.git/`、`find -exec` / `env <命令>` 不再算只读、分类模型答复只认开头的词（`NOT ALLOWED` 不再被读成放行）、用户的 ask 规则必须由用户答、φ+slim 兜底也触发 PreCompact、损坏配置的隔离加四道护栏（读不出来的不挪、刚改动的不挪、备份带后缀、`-p` 写 stderr）、子代理工具输出原件不再泄漏。**补验**：泄漏锚点（计数分配器，撤掉修复验证过判别力）、取消路径与被占库的两个 e2e / 单测、PreCompact 单测、旧参数下未能复现损坏（如实记） | `tools/registry.zig`（`edits_only`、`bashIsReadOnly`）、`tools/auth_mode.zig`、`tools/classifier.zig`（`verdictFromText`）、`tools/agent_dispatch.zig`（`write_grants` 计数、`write_effective`）、`turn/ask.zig`、`turn/history.zig`（`compactHistoryPhi` 带 `io`、`maybeCompact` 的钩子）、`commands/dispatch.zig` + `config_menu.zig`（`forced_readonly`、`effective`）、`repl.zig`（重载遇损坏不应用）、`config.zig`（隔离护栏）、`util/sanitization.zig`、`agent/subagent.zig`、`agent/oneshot.zig`、`hooks/hooks.zig`、`tools/bg_tasks.zig`；单测 673 pass / 5 skip（678）；pty 78/78 |

| 功能审查修复批（2026-12-15，TODO P61）：15 项对使用有明显影响的问题——WebFetch 的域名解析（自 SSRF 闸加入起对所有域名失效）、Grep 不再走只含已读文件的代码索引、工具跑完后的 Esc 撤回整回合（此前留下没有结果的工具调用、重发 400）、压缩切点不拆散工具调用、裸 `git` 不崩、子代理派发时现读模型 / Key / 规则、`ScheduleWakeup` 真的等到点、MCP 调用带超时 / Esc 取消 / 自动重连、后台任务大输出不丢日志也不被杀、配置各归各层 + 三层规则 / 钩子合并、权限判定按词 + auto 模式破坏性命令两步口径 + 拒绝原因回给模型、回滚点按批次且文件与对话同步、被截断的工具调用不执行、FileRead 分页流式化、Grep 如实报错、MCP HTTP 按 id 选回复 + mcp.json 的 `args` / `env` / `headers` / `timeout_ms` | TODO P61；单测 691 pass / 5 skip（696）；pty 82/82（S10 改契约、新增 S79–S82） |
| 三档收口批（2026-12-15，TODO P62）：Ollama 后端六处（工具调用 id 进程内唯一——每响应从 0 重编让第二轮起的 `tool_result` 张冠李戴；请求带 `num_ctx` = 有效窗口；非流式解 gzip；`stream` 显式写——Ollama 默认 true，非流式路径此前全部失败；`done` 行上的 `tool_calls` 读得到——流式下的工具调用此前从未执行；首字节 180s 下限），对真服务器（0.40.17）验过两轮工具调用、网关 408/502/503/504 进 2/4/8s 自动重试梯子、按 `a` 对破坏性命令只放行精确的这一条且提示行写明规则、记忆三处边角（`.reply` 被别的窗口收走不计振 / 向量重建整张写完才标记 + 缺行兜底补建 / 被弃提取线程在跑时不刷新清单） | TODO P62；单测 699 pass / 7 skip（706）；pty 89/89（新增 S88、S89） |
| 图片输入（2026-12-16，TODO P63）：`ContentBlock.image` + 三后端线格式（Claude base64 / OpenAI 兼容 image_url data URL / Ollama images[]）、预处理（stb 解码 + 面积平均降采样，长边 1568、JPEG q85、透明底铺白）、三个入口（`@图` / Ctrl+V 剪贴板 / FileRead 读图——图作为提问或工具结果的兄弟块）、模型能力三态 + 网关 400 去图重发、存档往返；摘要与记忆提取不带图 | TODO P63；单测 718 pass / 7 skip（725）；pty 94/94（新增 S90、S92–S95）；真机 GLM-5.4 三入口各验一次 |
| 结构护栏 + 安全语义 + 接线 + CI（2026-12-29，TODO P65）：**目录级 import 图护栏**（`tests/guards.zig`，R1-R5 + 只减不增的基线：R1 下层不得 import repl.zig、R2 util 不上翻、R3 llm 不上翻、R4 底座零上翻、R5 目录环只减）+ 命令目录 ↔ dispatch 一致性测试，都在 `zig build test` 内；**安全语义四件套**——子代理路径的钩子阻断/拒绝结果标 `is_error`、USAGE 对齐 bypass 语义（bypass 跳过保护路径，2026-11-09 裁定）、deny/ask 规则剥包装器与 git 全局选项（`Bash(rm *)` 拦住 `sudo rm`、`Bash(git push*)` 拦住 `git -C … push`；allow 侧仍按字面）、保护路径守卫改词级（`rm -rf /etc/x` 在 allow `Bash(rm *)` 下也问）；**五处接线**——`mem_usage_high` 喂真 RSS（macOS 当前常驻 / Linux 峰值）、MCP `destructiveHint`（显式 true）进破坏性口径 + 两步口径的键改"工具名 + 入参"、DenialTracker 的 auto 回退提示模式落地、`check_permissions_fn` 槽保留、`resumed_from` 列删（adopt 续写同一行，接不上）；**CI**（`.github/workflows/ci.yml`：macOS + Ubuntu 单测、五目标交叉编译、pty 先只 macOS advisory）。顺带纠正 P49 的三处 nm 误判（rules.zig / sqlite_c.zig / constants.zig 都活着）。下一步：拆 repl.run（Phase A 断反向依赖 + 清死码，护栏基线归零） | `src/tests/guards.zig`、`tools/auth_mode.zig` `anyNormalizedSegmentMatches` / `commandTouchesProtectedRoot`、`tools/registry.zig` `effectiveCommand`、`util/rss.zig`、`mcp/session.zig` `toolIsDestructive`、`turn/ask.zig` `destructiveKey` / `classifier_suspended`；单测 735 pass / 7 skip（742）；pty 99/99（S71 改契约、新增 S100 auto 回退提示模式）；判别力验证：注入反向 import 恰报 R1+R5 |
| **拆 repl.run · Phase A**（2026-12-29，TODO P65 Phase A）：**下层对 repl.zig 的反向依赖归零**——13 个符号各归其位（`ModelSwitcher`/`effectiveContextCeiling` → session/model_switcher；settings 热重载基线 → config.zig；`connectMcpServer`/`findMcpSession` → mcp/connect.zig；`printHelp` → commands/help.zig；`printKnowledge` → commands/knowledge_cmds.zig；trace 两行摘要 → runtime/decision_trace；`reloadRulesBlock`/`reapplySystemPromptIfNeeded` → turn/history；`pushToPopup` → skills/loader），repl.zig 4657 → 4145 行，护栏 R1 基线清空；**死码清理 ~2,000 行**：15 个零消费者整文件（util 11 个、thread_pool、storage/vector、runtime/error_handler、mcp/probe_real）+ 文件内局部（错误选择器、规则旧匹配、EventBus 订阅半边、三张死表、回滚初版 API、lineinput 旧实现、math 未落地项、comptime `ToolRegistry` 泛型、`countTokens` 槽）。**保留**：φ 剪枝 `pruneWeakEdges`（函数完整，等边权）、黄金分割 `goldenSectionSearch`（可接阈值调优）、`ropeRotateInto`（RoPE 裁决留档）、`check_permissions_fn` 槽；**π 索引待裁定**。顺带纠正三处叙事：README 的"comptime 注册"、USAGE 的 `countTokens()`、"sqlite-vec 语义去重"（`isSemanticDup` 从未接入生产，查重一直是 `fact_dedup` 的词面规则）。P49 的三处 nm 误判（rules.zig / sqlite_c.zig / constants.zig 都活着）不删 | A1 `7542037`、A2 `091082a`、A3 `c1ac763`、A5a `3bb53de`、A5b `b5d2645`、A5c `5ce2537`、A4 `858901d`、A5d `aaeb720`（π 索引删，用户裁定）；每步 `zig build` + 单测 + pty（A3 / A5b / A4 后各一轮 99/99）；13 个搬运函数体逐一与 HEAD 比对 |
| **拆 repl.run · Phase B / C**（2026-12-30，TODO P65）：**Phase B 消重与抽离**——Esc 撤回 ×4 → `takebackOnInterrupt`（等待的两份此前漏发 `user_concern_raised`，统一都发）、单块入史 ×5 → `appendUserText`、上下文压力梯子 → `turn/pressure.zig`、失败分流 → `error_recovery.classifyFailure`（纯函数 + 表驱动单测）；**Phase C 回合循环 → `turn/loop.zig runTurn`**——1042 行的循环连同回合级局部整体搬出，会话级状态经 `TurnCtx`（38 个借用字段）传入、回合级计数随 `TurnSummary` 交回、轮间命令经回调；撤回 / 粘图一族、可中断等待、请求尾注叠加层随之前置搬到 turn/。**repl.zig 4660 → 2180 行、`run()` 2960 → 1695 行**；每一块搬出都与 HEAD 做归一化比对，差异只有指针写法与改名 | B `692c6c9`、C1+C2 `cf94f0f`、C3（本笔）；每步 `zig build` + 单测 692/699 + pty 99/99；护栏 R1 / R2 基线为空 |
| **黄金分割搜索接上阈值调优**（2026-12-30，用户裁定"新功能"）：`scripts/memory_baseline.zig --tune`——用 `math.goldenSectionSearch` 在 [0.05, 0.80] 上最小化"漏掉的相关 + 混进的噪声"，连同分平台两端与 6 点网格对照一起打出；顺带修掉脚本的双重计数（命中的相关记忆此前同时被计进噪声：0.20 阈值下"噪声 11 条"实为 4 条） | 合成样本 18 提问：最优 ≈0.263（平台 0.221–0.263），与网格最优 0.25 同分；`e877e9f`（计数修复）+ 本笔 |
| **退出时序：MCP 子进程先于 Goodbye 收掉**（2026-12-30，用户发现后台残留后追查）：pty 套件每跑一轮漏一个 S93 的 mock（累积 22 个 + 4 对 filesystem server）。根因是退出顺序——Goodbye 打在 `run()` 返回之前，断连却是最早注册、LIFO 下最晚跑的 defer；Goodbye 一出套件就 SIGTERM、用户关窗口是 SIGHUP，ziv 死在 defer 链中途。修法：`mcp_connect.shutdownSessions`（摘桥 → 断连/组杀 → 销毁，幂等）在三条退出路径上先于 Goodbye 调，defer 退为兜底；套件 `close()` 先等 5 s 自然退出再 SIGTERM；S93 锁定（旧二进制红）。同批登记未解：ziv 偶发卡在退出态 `Es`（22 轮套件 3 次），多路压力未复现，搁置 | TODO P65「退出时序」行 |
| **零引用声明清理**（2026-12-30，P66 T5）：机械扫描 3001 个顶层 fn/const 的全仓引用，34 个零引用的删除（util 一批早期辅助函数、工具系统旧的 `*IsConcurrencySafe` 函数指针残骸、未用类型别名、`rule_parser.isDangerousCommand`）；数学模块再删 `fibonacciHash`（§一 清单里的 Fibonacci 哈希，零生产调用，只有自测引用）与 `e_growth.retryDelay`（重试早已是固定梯子）。保留 `sigmoid` / `expDecay`（自测在用）。两条教训：`main.zig` 的 `llm_mod` / `integration_tests` 名字零引用但是**测试收集 import**，删了整套单测静默空转——已加注释；`memory_ops` 里"图谱只写不读"的旧注释改正（KnowledgeGraph 工具读启动快照） | TODO P66 T5 |
| **多 agent 共享任务表**（2026-12-30，用户裁定，P67）：子代理禁用 Task 工具的设计（"会话级任务跟踪没有 REPL 没有意义"）推翻——TaskList / TaskGet / TaskUpdate 默认可见，TaskCreate 改 opt-in（父代理 dispatch 白名单显式列出才可见）；TaskStore 每个访问者持锁、`find` 返回拷贝、状态只许前进。子代理本来就走 worker 线程并行（默认 4），这次放开的是共享状态的使用。热重载立即释放 provider 只标注不修（重载在回合间，无可达的并发持有者） | TODO P67；pty S101 |

**v3 原表（承诺兑现核对，保持不变）：**

| 设计章节 | 承诺 | 现状 |
|---|---|---|
| §一 π 环形缓冲 / e 并发与衰减 / φ 浓缩与阈值 | 核心算法三件套 | ✅ 全落地（EventBus/file_cache/并发池/压缩/哈希/阈值） |
| §一 向量旋转编码（RoPE 启发） | 嵌入旋转存储 | ✅ 已实现并实证裁决（P5）：全局同构旋转对 cosine 排序零影响（正交变换，逐对断言锁定），不翻存储格式；检索质量实际收益由 stem-lite 屈折归并达成（MRR 对比胜出）。裁决依据留档于 embedding 离线对比测试 |
| §一 知识图谱 π 周期扫描 | π 周期巡检 | ✅ P5：scanHealth（孤立节点/断边）+ cron π 小时 + /knowledge 报告 |
| §一 经验回放采样 | π-均匀回放 | ❌ **已删**：P5 曾接通（`8ee13b1`，piSample 喂反思），2026-12-11 随反思引擎删除（`7d23152`——它只看得到用户提问原文，产出套话；教训改由提取顺带产出）；`PiRingBuffer` 的 π 分散索引 2026-12-30 删除（P65 A5d `aaeb720`，用户裁定：消费者不存在、取整碰撞本就不均匀）。环本体留作事件 FIFO。**此前本行写 ✅ 已失实一个多月** |
| §二 异步任务系统 | MPSC/线程池/事件总线/cron | ✅ 落地，但**线程池已退役**（2026-12-09 对账）：`task/thread_pool.zig` 只剩 `task/mod.zig` 的 re-export 与测试收集，二进制里零符号——工具批次自 P4 起每批 `std.Thread.spawn` + detach（tools/orchestration.zig:77 注释）；MPSC 用于流式事件泵与通知收件箱，cron 由提示符循环与回合空闲片排水 |
| §三 运行时检测 7 规则 | 规则框架 + 监控 | ✅ 落地，速率告警改真实 429 驱动。监控**线程**（`RuntimeMonitor.start/monitorLoop`）从未启动，2026-12-11 删除；规则由 60 s 健康检查 cron 驱动 `runChecks`（session/memory_ops.zig `healthCheckTask`）。7 条规则里 5 条有真数据（429、上下文、子代理成败、库完整性、网络类失败），内存占用 / 并发压力两条没有数据源、`/context` 里标"未启用"（TODO P57 F） |
| §四 错误处理与用户反馈 | 分类分析 + 编号建议 + 用户选择 | ⚠️ **半边已拆**（2026-12-09 对账）：自动修复梯子仍在（429/网络退避、网关 408/502/503/504 的 2/4/8s 退避（2026-12-15 P62）、溢出自压缩、TTFT 重试统一收口 + `/config` 开关）；**四选项交互选择器自 `238b204`（2026-11-13）起没有生产调用方**——错误面改为「一行红标签 + Esc 撤回输入」，`selectorEligible/offerMenu` 保留为死代码（turn/error_recovery.zig:70 的 DEAD CODE NOTICE 写明重新接线时须先 `regionBegin` 重 arm region）。USAGE 与 `/config` 文案里「关掉自动修复会弹选择器」的说法已过时 |
| §五 项目结构 | 目录骨架 | ✅ 且超出，但**一次性验收已回涨**：2026-11-06 拆分时 repl.zig 7103 → 1835 行（验收 ≤ 2000）；2026-12-09 复查为 **3340 行**（最近 60 笔提交里 21 笔动过它），同期抽出的 `session/memory_ops.zig` 长到 **7088 行**（135 个顶层函数，其中约 3000 行是测试）、`util/lineinput.zig` 5608 行。拆分没有护栏，巨石换了个文件继续长 |
| §五 项目结构 | 目录骨架 | ✅ 且超出：mcp/ skills/ turn/ session/ commands/ knowledge/——repl 巨石 7103→2004 行，十模块各安其位 |
| §六 多模型切换 | 三后端运行时切换 | ✅ 且超出：keep-alive 重试、TTFT 三重试、流式全路径 |
| §七 权限系统 | 6 模式 6 步管道 | ✅ 且超出：auto 分类器 + 缓存 |
| §八 Phase 1-8 | 分阶段实施 | ✅ 骨架全部完成 |
| hybrid 压缩（D4） | 设计占位 | ✅ P2：三段式（LLM 摘要 + 最近 5 轮原文 + 工具结果瘦身），/compact 与自动路径双接入 |
| 会话恢复 | 设计外新增 | ✅ P3：sessions.db 无损持久化 + /resume + 崩溃检测提示 |
| 代码索引检索 | 设计外新增 | ✅ P6：FTS5 索引 + Grep 双路 + 按问题相关性代码注入 |
| （设计外长出） | — | 事件循环 TUI/会话级 raw 终端/进程治理/checkpoint-rewind/MCP/Skill/子代理/压缩/trace——详见 USAGE 与 docs/ziv-roadmap.md |

> 设计承诺已全部兑现或实证裁决（RoPE 条）；P7 生态被实战改道为 harness
> 效率优先（记录于 docs/harness-efficiency-plan.md §5，非悄悄漂移）：
> MCP 命令面+自动连接已落地，Skill 工具门已强制；子代理 DAG 评估砍、
> 多模态按需另议。
> 本文档其余章节保持设计原文，作为愿景参照；与本表冲突处以本表为准。

## 项目名

**ziv** 是项目名，仅此而已——不是缩写、没有隐藏含义（作者命名）。实现语言为 Zig；"自学习"指本设计的核心闭环：会话提取记忆 → φ 浓缩入库 → e 衰减注入 → 提取顺带产出教训（原"反思引擎"2026-12-11 并入提取，§一/§六）。启动 banner `Ziv — vX.Y.Z | (Self-learning)` 与 `π 圆融 · e 增长 · φ 浓缩` 均为同一语义的展示层。

## Context

用 Zig 构建一个支持多 LLM 后端、具备自动学习能力（记忆+反思+知识库自动更新）的 CLI Agent 工具。新增要求：
- **异步后台并发任务处理**
- **严谨的运行时检测规则**，错误/异常时分析原因并提供解决方案，用户选择如何处理
- **数学常数驱动的核心算法**：π 圆融信息、e 控制增长、φ 浓缩知识

---

## 一、数学常数驱动的核心设计

### 1. π (≈3.14159265358979323846) — 圆融信息

**核心思想：信息循环、轮转、全覆盖**

```
应用场景：
├── 环形记忆缓冲区 (Ring Buffer)
│   └── 用 π 分数旋转索引，确保记忆均匀覆盖
│       index = (base + π_sequence[i]) % capacity
│
├── 向量旋转编码 (RoPE 启发)
│   └── 嵌入向量在存储时做 π/分维度 旋转，增加信息密度
│       rotated[d] = vec[d] * cos(π*d/D) - vec[d+1] * sin(π*d/D)
│
├── 知识图谱周期扫描
│   └── 以 π 为周期定期遍历知识图谱，发现断裂/孤立节点
│       扫描周期 = π × base_interval ≈ 3.14 × 基础间隔
│
└── 经验回放 (Experience Replay)
    └── 按 π-均匀分布采样历史经验用于反思训练
```

**Zig 实现：**
```zig
// src/math/pi_ring.zig
pub fn PiRingBuffer(comptime T: type, comptime capacity: usize) type {
    return struct {
        buffer: [capacity]T,
        head: usize,
        count: usize,
        // π 分数序列用于分散索引，避免聚集
        pi_fracs: [capacity]usize, // 预计算：(π * i / capacity) 的小数部分 × capacity

        const Self = @This();

        pub fn init() Self {
            var buf = Self{
                .buffer = undefined,
                .head = 0,
                .count = 0,
                .pi_fracs = undefined,
            };
            // 用 π 分数生成分散索引
            for (0..capacity) |i| {
                const pi_fraction = @floor(PI * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(capacity)));
                buf.pi_fracs[i] = @intFromFloat(pi_fraction) % capacity;
            }
            return buf;
        }

        pub fn push(self: *Self, item: T) void {
            self.buffer[self.head] = item;
            self.head = (self.head + 1) % capacity;
            if (self.count < capacity) self.count += 1;
        }

        /// 按 π 分散顺序遍历，覆盖更均匀
        pub fn getByPiIndex(self: *Self, logical_index: usize) ?T {
            if (logical_index >= self.count) return null;
            const physical = self.pi_fracs[logical_index];
            return self.buffer[physical];
        }
    };
}
```

### 2. e (≈2.71828182845904523536) — 控制增长极限

**核心思想：自然增长有上限，用 sigmoid/logistic 函数约束一切扩张**

```
应用场景：
├── 资源增长限制
│   └── sigmoid(pressure) = 1/(1 + e^(-pressure)) ∈ (0,1)
│       memory_cap = max_memory × sigmoid(usage_pressure)
│       防止记忆无限膨胀
│
├── 探索-利用衰减
│   └── ε(t) = ε_min + (ε_0 - ε_min) × e^(-k×t)
│       随使用次数增加，探索概率自然衰减
│       新知识获取 vs 已有知识利用的平衡
│
├── 重试退避
│   └── delay = min(base × e^(attempt × ln2), max_delay)
│       等价于指数退避，但以 e 为底更平滑
│
├── 知识衰减
│   └── relevance(t) = initial × e^(-λ × age)
│       知识重要性随时间自然衰减
│       λ 由访问频率动态调整
│
└── 并发任务扩展
    └── max_concurrent = sigmoid(queue_pressure) × hardware_limit
        任务并发数随压力增长但有硬上限
```

**Zig 实现：**
```zig
// src/math/e_growth.zig
pub const E = 2.71828182845904523536;

pub fn sigmoid(x: f64) f64 {
    return 1.0 / (1.0 + @exp(-x));
}

pub fn expDecay(initial: f64, lambda: f64, t: f64) f64 {
    return initial * @exp(-lambda * t);
}

pub fn logisticCap(current: f64, max: f64, growth_rate: f64) f64 {
    // 当 current 接近 max 时，增长自然趋近 0
    const pressure = growth_rate * (current / max - 0.5) * 6.0;
    return max * sigmoid(pressure);
}

pub fn explorationEpsilon(eps_min: f64, eps_0: f64, decay_rate: f64, step: u64) f64 {
    return eps_min + (eps_0 - eps_min) * @exp(-decay_rate * @as(f64, @floatFromInt(step)));
}
```

### 3. φ (≈0.6180339887) — 浓缩知识

**核心思想：用最小信息保留最大价值**

```
应用场景：
├── 知识浓缩比
│   └── 压缩目标 = 原始知识 × φ ≈ 61.8%
│       每次反思循环将知识压缩到原来的 61.8%
│       多次迭代后保留最精华部分
│
├── Fibonacci 哈希
│   └── hash = (key × φ_64) >> (64 - log2(table_size))
│       φ_64 = 11400714819323198549 (64位黄金比)
│       最均匀的哈希分布，用于记忆索引
│
├── 黄金分割搜索
│   └── 用于超参优化（反思频率、记忆容量等）
│       每次排除 φ 比例的搜索空间
│
├── 嵌入维度选择
│   └── 压缩后维度 = 原始维度 × φ
│       例：1536 → 950 维，保留 61.8% 信息量
│
└── 知识图谱剪枝
    └── 边权重 < φ × max_weight 的弱连接被剪除
        保留核心知识结构
```

**Zig 实现：**
```zig
// src/math/phi_condense.zig
pub const PHI: f64 = 0.61803398874989484820;
pub const PHI_64: u64 = 11400714819323198549; // φ × 2^64

/// Fibonacci 哈希 — 最均匀分布
pub fn fibonacciHash(key: u64, table_size_log2: u6) usize {
    return @intCast((key *% PHI_64) >> (64 - table_size_log2));
}

/// 黄金分割搜索 — 找最优值
pub fn goldenSectionSearch(
    f: *const fn (f64) f64,
    a: f64,
    b: f64,
    tolerance: f64,
) f64 {
    const inv_phi = 1.0 / 1.6180339887;
    var lo = a;
    var hi = b;
    var c = hi - inv_phi * (hi - lo);
    var d = lo + inv_phi * (hi - lo);
    while ((hi - lo) > tolerance) {
        if (f(c) < f(d)) {
            hi = d;
        } else {
            lo = c;
        }
        c = hi - inv_phi * (hi - lo);
        d = lo + inv_phi * (hi - lo);
    }
    return (lo + hi) / 2.0;
}

/// 知识浓缩 — 按黄金比压缩
pub fn condensationTarget(original_count: usize) usize {
    return @intFromFloat(@round(@as(f64, @floatFromInt(original_count)) * PHI));
}
```

---

## 二、异步后台并发任务系统

参考 Claude Code 的 Task/BackgroundTask 架构，用 Zig 的 `std.Thread` 实现。

### 架构设计

```
                     ┌─────────────────────┐
                     │    TaskScheduler     │
                     │  (调度器主循环)       │
                     └──────┬──────────────┘
                            │
              ┌─────────────┼─────────────┐
              │             │             │
        ┌─────▼─────┐ ┌───▼──────┐ ┌────▼──────┐
        │ ThreadPool │ │ CronTab  │ │ EventBus  │
        │ (工作线程池)│ │(定时任务) │ │ (事件总线) │
        └─────┬─────┘ └───┬──────┘ └────┬──────┘
              │            │             │
     ┌────────┼────────┐   │     ┌──────┼──────┐
     │        │        │   │     │      │      │
  ┌──▼──┐ ┌──▼──┐ ┌──▼──┐ │  ┌──▼──┐ ┌─▼──┐ ┌▼─────┐
  │Ref- │ │Mem  │ │Know-│ │  │Mem- │ │Ref-│ │Error │
  │lect│ │Ext- │ │ledge│ │  │ory  │ │let │ │Diag- │
  │Task│ │ract │ │Fetch│ │  │Store│ │ion │ │nostic│
  └─────┘ └─────┘ └─────┘ │  └─────┘ └────┘ └──────┘
                           │
                     ┌─────▼──────┐
                     │  TaskQueue │
                     │ (MPSC 队列) │
                     └────────────┘
```

### 核心类型定义

```zig
// src/task/scheduler.zig

pub const TaskPriority = enum(u8) {
    critical = 0,   // 用户查询处理
    high = 1,       // 工具执行
    normal = 2,     // 记忆提取
    low = 3,        // 反思、知识更新
    background = 4, // 维护、清理
};

pub const TaskStatus = enum {
    pending,
    running,
    completed,
    failed,
    cancelled,
};

pub const Task = struct {
    id: [16]u8,              // UUID
    name: []const u8,
    priority: TaskPriority,
    status: std.atomic.Value(TaskStatus),
    progress: std.atomic.Value(f64),  // 0.0 - 1.0
    result: ?TaskResult,
    error_info: ?TaskError,
    created_at: i64,
    started_at: ?i64,
    completed_at: ?i64,
    cancel_token: std.atomic.Value(bool),
    retry_count: u32,
    max_retries: u32,
    execute_fn: *const fn (*Task, *TaskContext) anyerror!TaskResult,
    cleanup_fn: ?*const fn (*Task) void,
};

pub const TaskResult = union(enum) {
    memory_extracted: []const MemoryEntry,
    reflection: Reflection,
    knowledge_updated: UpdateSummary,
    web_search: SearchResult,
    void_result: void,
    error_result: TaskError,
};

pub const TaskError = struct {
    code: ErrorCode,
    message: []const u8,
    cause: ?*const TaskError,
    recoverable: bool,
    suggested_actions: []const SuggestedAction,

    pub const ErrorCode = enum {
        network_timeout,
        api_rate_limit,
        api_auth_error,
        llm_context_overflow,
        storage_full,
        storage_corrupt,
        embedding_failed,
        memory_overflow,
        knowledge_conflict,
        tool_execution_failed,
        internal_error,
    };

    pub const SuggestedAction = struct {
        action_type: enum { retry, reconfigure, clear_cache, reduce_scope, ask_user, auto_fix },
        description: []const u8,
        params: ?std.json.Value,
    };
};

pub const TaskContext = struct {
    allocator: std.mem.Allocator,
    db: *storage.Database,
    provider: llm.Provider,
    memory: *memory.MemorySystem,
    knowledge: *knowledge.KnowledgeGraph,
    event_bus: *EventBus,
};
```

### 线程池实现

```zig
// src/task/thread_pool.zig
pub const ThreadPool = struct {
    allocator: std.mem.Allocator,
    threads: []std.Thread,
    task_queue: MPSCQueue(*Task),  // 多生产者单消费者
    active_count: std.atomic.Value(usize),
    max_concurrent: usize,
    shutdown: std.atomic.Value(bool),
    // e-控制的并发上限
    // max_concurrent = @intFromFloat(logisticCap(current_load, hw_threads, 2.0))

    pub fn init(allocator: std.mem.Allocator, max_threads: usize) !ThreadPool {
        // 读取硬件线程数
        const hw_threads = std.Thread.getCpuCount() catch 4;
        const effective = @min(max_threads, hw_threads);
        // ...
    }

    pub fn submit(self: *ThreadPool, task: *Task) !void {
        try self.task_queue.push(task);
        // 通知工作线程
    }

    pub fn cancel(self: *ThreadPool, task_id: [16]u8) bool {
        // 设置 cancel_token，工作线程在检查点检查
    }

    fn workerLoop(self: *ThreadPool) void {
        while (!self.shutdown.load(.monotonic)) {
            if (self.task_queue.pop()) |task| {
                _ = self.active_count.fetchAdd(1, .monotonic);
                defer _ = self.active_count.fetchSub(1, .monotonic);
                self.executeTask(task) catch |err| {
                    self.handleTaskError(task, err);
                };
            } else {
                // 等待通知或超时
                std.time.sleep(1 * std.time.ns_per_ms);
            }
        }
    }

    fn executeTask(self: *ThreadPool, task: *Task) !void {
        // 1. 检查取消
        if (task.cancel_token.load(.monotonic)) {
            task.status.store(.cancelled, .release);
            return;
        }
        // 2. 执行
        task.status.store(.running, .release);
        task.started_at = std.time.milliTimestamp();
        const result = task.execute_fn(task, self.context) catch |err| {
            task.error_info = TaskError.from(err);
            task.status.store(.failed, .release);
            return err;
        };
        task.result = result;
        task.status.store(.completed, .release);
        task.completed_at = std.time.milliTimestamp();
        // 3. 发送事件
        self.context.event_bus.emit(.task_completed, .{ .task_id = task.id });
    }
};
```

### MPSC 无锁队列

```zig
// src/task/mpsc_queue.zig
pub fn MPSCQueue(comptime T: type) type {
    return struct {
        head: std.atomic.Value(?*Node),
        stub: Node,

        const Node = struct {
            data: T,
            next: std.atomic.Value(?*Node),
        };

        const Self = @This();

        pub fn push(self: *Self, item: T) !void {
            const node = try allocator.create(Node);
            node.* = .{ .data = item, .next = null };
            const prev = self.head.swap(node, .acq_rel);
            prev.?.next.store(node, .release);
        }

        pub fn pop(self: *Self) ?T {
            const tail = &self.stub;
            var next = tail.next.load(.acquire);
            if (next == null) return null;
            const data = next.?.data;
            tail.next = next.?.next.load(.acquire);
            // ... 回收 node
            return data;
        }
    };
}
```

### 事件总线

```zig
// src/task/event_bus.zig
pub const EventType = enum {
    task_completed,
    task_failed,
    memory_updated,
    knowledge_updated,
    reflection_produced,
    error_detected,
    resource_warning,
    user_query_start,
    user_query_end,
};

pub const Event = struct {
    event_type: EventType,
    timestamp: i64,
    payload: union(EventType) {
        task_completed: struct { task_id: [16]u8, duration_ms: i64 },
        task_failed: struct { task_id: [16]u8, error: TaskError },
        memory_updated: struct { count: usize },
        knowledge_updated: struct { nodes_added: usize, edges_added: usize },
        reflection_produced: struct { insights_count: usize },
        error_detected: TaskError,
        resource_warning: struct { resource: []const u8, usage_pct: f64 },
        user_query_start: void,
        user_query_end: struct { duration_ms: i64, tool_calls: u32 },
    },
};

pub const EventHandler = *const fn (Event) anyerror!void;

pub const EventBus = struct {
    handlers: std.HashMap(EventType, std.ArrayList(EventHandler), ...),
    event_log: PiRingBuffer(Event, 1024),  // π 环形缓冲存储最近事件

    pub fn subscribe(self: *EventBus, event_type: EventType, handler: EventHandler) !void;
    pub fn emit(self: *EventBus, event_type: EventType, payload: anytype) void;
    pub fn getRecentEvents(self: *EventBus, count: usize) []const Event;
};
```

> 现状（2026-12-29 P65 A5b）：上面的 `handlers` / `subscribe`（pub/sub 半边）从未有过消费者，已删。`EventBus` 现在只有 `emit` + `summarize`（退出存档的会话信号：工具报错 / 子代理成败 / 用户打断…），事件环 `PiRingBuffer(Event, 1024)` 按 FIFO 读——它自己的 π 分散索引同日删除（见顶部对账表 §一 行）。原始设计保留在此仅作对照。

### 定时任务 (Cron)

```zig
// src/task/cron.zig
pub const CronScheduler = struct {
    allocator: std.mem.Allocator,
    tasks: std.ArrayList(ScheduledTask),
    thread: ?std.Thread,
    running: std.atomic.Value(bool),

    const ScheduledTask = struct {
        name: []const u8,
        interval_ms: u64,
        jitter_pct: f64,          // 防止 :00 峰值
        last_run: std.atomic.Value(i64),
        task_fn: *const fn (*TaskContext) anyerror!void,
        enabled: std.atomic.Value(bool),
    };

    // 内置定时任务：
    // 1. 反思任务：每 π × 10 分钟 ≈ 31.4 分钟
    // 2. 知识更新：每 φ × 60 分钟 ≈ 37.1 分钟
    // 3. 记忆衰减：每 e × 30 分钟 ≈ 81.5 分钟
    // 4. 健康检查：每 60 秒
    // 5. 资源监控：每 30 秒
};
```

---

## 三、运行时检测规则

### 检测规则系统

```zig
// src/runtime/rules.zig

pub const RuleSeverity = enum {
    info,
    warning,
    error,
    critical,
};

pub const RuntimeRule = struct {
    id: []const u8,
    name: []const u8,
    description: []const u8,
    severity: RuleSeverity,
    check_fn: *const fn (*RuntimeContext) CheckResult,
    auto_fix_fn: ?*const fn (*RuntimeContext) anyerror!FixResult,
};

pub const CheckResult = union(enum) {
    pass: void,
    fail: struct {
        message: []const u8,
        metric_current: f64,
        metric_threshold: f64,
        suggested_fixes: []const SuggestedFix,
    },
};

pub const SuggestedFix = struct {
    description: []const u8,
    action_type: enum {
        adjust_parameter,
        clear_data,
        restart_service,
        upgrade_dependency,
        user_input_needed,
        auto_fixable,
    },
    auto_fixable: bool,
    fix_params: ?std.json.Value,
};
```

### 内置检测规则

```zig
// src/runtime/builtin_rules.zig

pub const builtin_rules = [_]RuntimeRule{
    // ===== 资源检测 =====
    .{
        .id = "mem_usage_high",
        .name = "内存使用过高",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const usage = ctx.memory_stats.used_bytes;
                const limit = ctx.memory_stats.limit_bytes;
                const ratio = @as(f64, @floatFromInt(usage)) / @as(f64, @floatFromInt(limit));
                // e 控制阈值：sigmoid(2*(ratio-0.7)) 快速报警
                const pressure = sigmoid(2.0 * (ratio - 0.7));
                if (pressure > 0.8) {
                    const target = condensationTarget(ctx.memory_stats.entry_count);
                    return .{
                        .fail = .{
                            .message = "内存使用率超过阈值",
                            .metric_current = ratio,
                            .metric_threshold = 0.8,
                            .suggested_fixes = &.{
                                .{ .description = "浓缩记忆（φ 压缩）", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "清理过期记忆", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "用户手动选择保留/删除", .action_type = .user_input_needed, .auto_fixable = false },
                            },
                        },
                    };
                }
                return .pass;
            }
        }.check,
    },

    // ===== API 检测 =====
    .{
        .id = "api_rate_limit",
        .name = "API 速率限制",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const recent_calls = ctx.api_stats.calls_last_minute;
                const limit = ctx.api_stats.rate_limit;
                if (recent_calls > limit * 0.8) {
                    return .{
                        .fail = .{
                            .message = "API 调用接近速率限制",
                            .metric_current = @floatFromInt(recent_calls),
                            .metric_threshold = @floatFromInt(limit) * 0.8,
                            .suggested_fixes = &.{
                                .{ .description = "降低后台任务频率", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "切换到本地模型", .action_type = .adjust_parameter, .auto_fixable = false },
                                .{ .description = "暂停非关键后台任务", .action_type = .auto_fixable, .auto_fixable = true },
                            },
                        },
                    };
                }
                return .pass;
            }
        }.check,
    },

    // ===== 存储检测 =====
    .{
        .id = "storage_corruption",
        .name = "存储完整性",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const integrity = ctx.db.checkIntegrity() catch {
                    return .{
                        .fail = .{
                            .message = "SQLite 完整性检查失败",
                            .metric_current = 0,
                            .metric_threshold = 1,
                            .suggested_fixes = &.{
                                .{ .description = "自动修复数据库", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "从备份恢复", .action_type = .user_input_needed, .auto_fixable = false },
                                .{ .description = "重建数据库（丢失历史）", .action_type = .user_input_needed, .auto_fixable = false },
                            },
                        },
                    };
                };
                if (!integrity) return .{ .fail = .{ ... } };
                return .pass;
            }
        }.check,
    },

    // ===== 上下文窗口检测 =====
    .{
        .id = "context_overflow",
        .name = "上下文窗口溢出",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const token_usage = ctx.session_stats.current_tokens;
                const max_tokens = ctx.session_stats.max_tokens;
                const ratio = @as(f64, @floatFromInt(token_usage)) / @as(f64, @floatFromInt(max_tokens));
                if (ratio > PHI) { // φ 阈值：使用超过 61.8% 时预警
                    return .{
                        .fail = .{
                            .message = "上下文窗口接近上限",
                            .metric_current = ratio,
                            .metric_threshold = PHI,
                            .suggested_fixes = &.{
                                .{ .description = "自动摘要压缩对话", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "φ 浓缩：保留 61.8% 最重要内容", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "开始新会话（保留记忆）", .action_type = .user_input_needed, .auto_fixable = false },
                            },
                        },
                    };
                }
                return .pass;
            }
        }.check,
    },

    // ===== 知识一致性 =====
    .{
        .id = "knowledge_conflict",
        .name = "知识冲突检测",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const conflicts = ctx.knowledge_stats.recent_conflicts;
                if (conflicts > 0) {
                    return .{
                        .fail = .{
                            .message = "发现知识冲突",
                            .metric_current = @floatFromInt(conflicts),
                            .metric_threshold = 0,
                            .suggested_fixes = &.{
                                .{ .description = "展示冲突详情，用户选择保留哪个", .action_type = .user_input_needed, .auto_fixable = false },
                                .{ .description = "自动合并（保留两者，标注来源）", .action_type = .auto_fixable, .auto_fixable = true },
                                .{ .description = "搜索网络验证最新信息", .action_type = .auto_fixable, .auto_fixable = true },
                            },
                        },
                    };
                }
                return .pass;
            }
        }.check,
    },

    // ===== 后台任务健康 =====
    .{
        .id = "task_health",
        .name = "后台任务健康",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const failed = ctx.task_stats.failed_count;
                const total = ctx.task_stats.total_count;
                if (total > 0) {
                    const fail_rate = @as(f64, @floatFromInt(failed)) / @as(f64, @floatFromInt(total));
                    if (fail_rate > 1.0 - PHI) { // 失败率 > 38.2%
                        return .{
                            .fail = .{
                                .message = "后台任务失败率过高",
                                .metric_current = fail_rate,
                                .metric_threshold = 1.0 - PHI,
                                .suggested_fixes = &.{
                                    .{ .description = "查看失败任务详情", .action_type = .user_input_needed, .auto_fixable = false },
                                    .{ .description = "降低并发数（e 限制）", .action_type = .auto_fixable, .auto_fixable = true },
                                    .{ .description = "增加重试次数", .action_type = .adjust_parameter, .auto_fixable = false },
                                },
                            },
                        };
                    }
                }
                return .pass;
            }
        }.check,
    },

    // ===== 网络连通性 =====
    .{
        .id = "network_connectivity",
        .name = "网络连通性",
        .check_fn = struct {
            fn check(ctx: *RuntimeContext) CheckResult {
                const latency = ctx.network_stats.last_latency_ms;
                const timeout_count = ctx.network_stats.recent_timeouts;
                if (timeout_count > 3) {
                    return .{
                        .fail = .{
                            .message = "网络不稳定，多次超时",
                            .metric_current = @floatFromInt(timeout_count),
                            .metric_threshold = 3,
                            .suggested_fixes = &.{
                                .{ .description = "切换到本地模型（Ollama）", .action_type = .adjust_parameter, .auto_fixable = false },
                                .{ .description = "增加超时时间", .action_type = .adjust_parameter, .auto_fixable = false },
                                .{ .description = "启用离线模式（仅使用缓存记忆）", .action_type = .auto_fixable, .auto_fixable = true },
                            },
                        },
                    };
                }
                return .pass;
            }
        }.check,
    },
};
```

### 运行时监控器

```zig
// src/runtime/monitor.zig
pub const RuntimeMonitor = struct {
    allocator: std.mem.Allocator,
    rules: []const RuntimeRule,
    context: RuntimeContext,
    event_bus: *EventBus,
    check_interval_ms: u64,
    thread: ?std.Thread,
    running: std.atomic.Value(bool),

    pub fn start(self: *RuntimeMonitor) !void {
        self.running.store(true, .release);
        self.thread = try std.Thread.spawn(.{}, monitorLoop, .{self});
    }

    fn monitorLoop(self: *RuntimeMonitor) void {
        while (self.running.load(.monotonic)) {
            var failures = std.ArrayList(CheckResult.Fail).init(self.allocator);
            defer failures.deinit();

            for (self.rules) |rule| {
                const result = rule.check_fn(&self.context);
                switch (result) {
                    .pass => {},
                    .fail => |info| {
                        // 1. 发送事件
                        self.event_bus.emit(.error_detected, .{
                            .rule_id = rule.id,
                            .severity = rule.severity,
                            .message = info.message,
                        });

                        // 2. 尝试自动修复
                        if (rule.auto_fix_fn) |fix_fn| {
                            if (info.suggested_fixes.len > 0) {
                                for (info.suggested_fixes) |fix| {
                                    if (fix.auto_fixable) {
                                        const fix_result = fix_fn(&self.context) catch continue;
                                        self.event_bus.emit(.resource_warning, .{
                                            .resource = rule.name,
                                            .usage_pct = 0,
                                        });
                                        break;
                                    }
                                }
                            }
                        }

                        // 3. 需要用户介入的 → 通过 EventBus 通知 REPL
                        try failures.append(info);
                    },
                }
            }

            // 如果有需要用户介入的问题，通过 event_bus 发给 REPL
            if (failures.items.len > 0) {
                self.event_bus.emit(.user_intervention_needed, .{
                    .issues = failures.items,
                });
            }

            std.time.sleep(self.check_interval_ms * std.time.ns_per_ms);
        }
    }
};
```

---

## 四、错误处理与用户反馈

> **实现现状（2026-12-09 对账，优先于本节原文）**：本节是原始设计稿。实际错误面分两层——
> - **自动层（在用）**：`turn/error_recovery.zig` 的退避策略（429/网络类 1 s/2 s × 2；账户并发 429+1302 走 5/15/30/60 s 专用梯子）+ TTFT 首字节三重试 + 溢出先压缩再重试；`auto_fix` 关掉则不重试。
> - **交互层（已拆）**：下图的「搜索知识库 / 联网分析根因 / 生成 1–4 个方案 / 用户选择」从未按此实现；曾经有过的四选项选择器自 `238b204`（2026-11-13）起无生产调用方，现状是回合以一行红标签 `[API Error: … — 当前模型: …]` 结束，下一步（Esc 撤回重发、`/model` 换模型、`/compact`）由用户自己发起。死代码保留位置与重新接线的注意事项见 `error_recovery.zig:70`。

### 错误反馈流程

```
错误发生
  │
  ├── 分类（ErrorCode）
  │     ├── 可恢复（网络超时、速率限制）→ 自动重试（e 指数退避）
  │     ├── 可自修复（内存过高、上下文溢出）→ 自动修复（φ 浓缩）
  │     └── 需用户介入 → 进入反馈流程
  │
  ├── 分析原因
  │     ├── 搜索本地知识库
  │     └── 搜索网络（可选）
  │
  ├── 生成报告
  │     ├── 错误描述（用户可理解的语言）
  │     ├── 根因分析
  │     └── 解决方案列表（1-4个选项）
  │
  └── 用户选择
        ├── 选项1（推荐）→ 执行
        ├── 选项2 → 执行
        ├── 选项3 → 执行
        └── 自定义输入 → 灵活处理
```

### REPL 中的错误反馈交互

```zig
// src/repl/error_handler.zig

pub fn handleTaskError(repl: *Repl, task: *Task, err: TaskError) !void {
    // 1. 打印错误信息（带颜色）
    repl.printErrorBanner(err.code, err.message);

    // 2. 分析原因
    const analysis = analyzeError(repl, &err);

    // 3. 展示分析结果
    repl.printAnalysis(analysis);

    // 4. 展示解决方案选项
    const options = mergeOptions(err.suggested_actions, analysis.suggested_actions);

    // 5. 让用户选择
    const choice = repl.promptChoice(
        "如何处理？",
        options,
        .{ .allow_custom = true, .allow_skip = true },
    );

    // 6. 执行用户选择
    switch (choice) {
        .option_0 => try repl.executeAutoFix(options[0]),
        .option_1 => try repl.executeAutoFix(options[1]),
        .custom => |input| try repl.executeCustomFix(input),
        .skip => {}, // 用户跳过
    }
}

fn analyzeError(repl: *Repl, err: *const TaskError) ErrorAnalysis {
    var analysis = ErrorAnalysis{
        .root_cause = "未知",
        .similar_past = &.{},
        .suggested_actions = &.{},
    };

    // 搜索历史记忆中相似错误
    const similar = repl.memory.retrieve(err.message, 3) catch &.{};
    analysis.similar_past = similar;

    // 如果有历史记录，参考之前的解决方案
    if (similar.len > 0) {
        analysis.root_cause = "之前遇到过类似问题";
        analysis.suggested_actions = extractPreviousFixes(similar);
    }

    // 对常见错误给出具体分析
    switch (err.code) {
        .api_rate_limit => {
            analysis.root_cause = "API 调用频率超过限制";
        },
        .llm_context_overflow => {
            analysis.root_cause = "对话内容超过模型上下文窗口";
        },
        .network_timeout => {
            analysis.root_cause = "网络连接超时，可能是网络不稳定或服务端过载";
        },
        else => {},
    }

    return analysis;
}
```

### 错误输出示例

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 ⚠  错误：API 速率限制
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 Claude API 调用已达速率上限（60次/分钟）

 📊 分析：
   · 当前调用：52次/分钟
   · 限制：60次/分钟
   · 后台任务占用：38次/分钟

 💡 历史经验：
   · 上次遇到此问题时，暂停后台任务解决了

 🔧 如何处理？
   [1] 暂停非关键后台任务（推荐）
       → 自动暂停反思和知识更新任务
   [2] 切换到本地模型 (Ollama)
       → 需要已安装 Ollama
   [3] 降低后台任务频率
       → 当前 30s/次 → 调整为 60s/次
   [4] 自定义...

 输入选择 (1-4): _
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

---

## 五、更新后的项目结构

> **实现现状（2026-12-09 对账，优先于下方原始树）**：下面的目录树是立项时的设计稿，与实际出入很大——
> **树里不存在**的：`memory/semantic.zig`、`knowledge/extractor.zig`、`knowledge/updater.zig`、`embedding/`、`task/scheduler.zig`、`task/task_types.zig`、`runtime/diagnostics.zig`、`runtime/fix_engine.zig`、`repl/`（error_handler / progress_reporter / choice_prompt）、`storage/migrations.zig`、`storage/json_store.zig`、`http/`、`cli/`、`util/arena.zig`、`data/migrations/*.sql`、`data/prompts/*`；工程名也早已不是 `zage`。
> **实际有而树里没有**的：`turn/`（stream / tools / history / ask / error_recovery）、`session/`（session_store / model_switcher / input_history / **memory_ops**）、`commands/`（dispatch / config_menu / history_cmds）、`mcp/`、`skills/`、`hooks/`、`rules/`、`research/`、`llm/effort.zig`；工具是 18 个内置（`tools/registry.zig` 的 `default_tools`）+ MCP 动态注册，不是「12 工具」。
> **真实目录与每个文件的职责**以 `docs/repo-layout.md` 与 USAGE §7.1 为准。下表是 2026-12-09 的量测（`git ls-files` + `wc -l`）：
>
> | 目录 | 行数 | 备注 |
> |---|---|---|
> | `util/` | 13,170（50 文件） | 其中 `lineinput.zig` 5608 行：编辑器 + live-region 协议 + RegionWriter + 补全弹层 + 粘贴折叠 + 历史搜索 |
> | `tools/` | 7,736（32 文件） | 权限管道 `auth_mode.zig`、编排 `orchestration.zig`、子代理派发 `agent_dispatch.zig` |
> | `session/` | 8,353（4 文件） | **`memory_ops.zig` 7088 行**：提取 / 反思 / cron 任务体 / `/memory` `/research` `/diagnose` 命令体 |
> | `llm/` | 5,043（10 文件） | 三后端 + 流式 + 压缩 + 推理强度 |
> | `turn/` | 4,308（5 文件） | `history.zig` 2293 行：折叠 / 压缩梯子 / 事实块 / 计划块 |
> | 根（`repl.zig` 等 4 文件） | 4,985 | **`repl.zig` 3340 行**：提示符循环 + 回合循环 + 压缩决策 + 错误恢复 + 工具批次 UI 循环 |
> | `commands/` | 2,820（3 文件） | `dispatch.zig` 1675 行：37 分支的 `else if` 命令链 |
| `memory/` `mcp/` `knowledge/` `runtime/` `agent/` `checkpoint/` `task/` `storage/` `hooks/` `skills/` `rules/` `research/` `math/` | 合计约 13,800（53 文件） | — |
| `tests/` | 1,562（2 文件） | e2e + 集成 |
>
> **结构层面的三个事实**（决定上面这些数字为什么会长回来，详见 TODO P49）：① 整个 `src/` 是**单个 Zig module**（build.zig:58），目录之间随便 `../` 互引都合法，量出 40 多组目录级循环依赖；② 下层反向依赖 `repl.zig`——`turn/ask.zig`、`turn/history.zig`、`commands/*`、`session/memory_ops.zig` 经 `repl_mod` 取 `ModelSwitcher`（其实定义在 `session/model_switcher.zig`）、`settings_fp_baseline`、`reloadRulesBlock` 等 13 个符号；③ 仓库**没有 CI**，598 个单测 + 54 个 pty 场景只在本地手跑。

### 原始设计稿（2026 年初，仅作愿景参照）

```
zage/
├── build.zig / build.zig.zon
├── src/
│   ├── main.zig
│   ├── repl.zig
│   ├── config.zig
│   │
│   ├── math/                          # 数学常数模块
│   │   ├── constants.zig              # π, e, φ 常量定义
│   │   ├── pi_ring.zig                # π 环形缓冲区
│   │   ├── e_growth.zig               # e 增长控制 (sigmoid, decay)
│   │   └── phi_condense.zig           # φ 知识浓缩 (Fibonacci hash, golden search)
│   │
│   ├── llm/                           # LLM 多模型层
│   │   ├── mod.zig                    # 模块导出 + 模型工厂 + 后端检测 + 模型目录
│   │   ├── provider.zig              # 统一 vtable 接口 (complete/stream；countTokens 槽零调用，2026-12-29 删)
│   │   ├── message.zig              # 消息序列化 + JSON 转义
│   │   ├── streaming.zig            # SSE 解析器 (通用 + Claude 特化)
│   │   ├── claude.zig               # Anthropic Claude 后端 (Messages API)
│   │   ├── openai.zig               # OpenAI 后端 (Chat Completions API)
│   │   ├── ollama.zig               # Ollama 本地后端 (/api/chat)
│   │   └── compaction.zig           # 消息压缩 (phi 阈值触发)
│   │
│   │
│   ├── memory/                        # 三层记忆系统
│   │   ├── memory.zig / working.zig / episodic.zig / semantic.zig
│   │   ├── extraction.zig / worth.zig / types.zig
│   │
│   ├── knowledge/                     # 知识库
│   │   ├── graph.zig / search.zig / extractor.zig / updater.zig
│   │
│   ├── embedding/                     # 向量嵌入
│   │   ├── embedder.zig / api_embedder.zig / local_embedder.zig / store.zig
│   │
│   ├── tools/                         # 工具系统：21 内置的编译期静态表 + 运行时注册表（2026-12-29 对账：原写"comptime 工具系统 (12 工具)"，comptime 泛型从未实例化、已删）
│   │   ├── mod.zig                    # 模块导出
│   │   ├── registry.zig              # ToolDefinition + 权限规则/模式 + default_tools 静态表；运行时注册在 runtime_registry.zig（agent / ScheduleWakeup / ToolRecall / mcp__*）
│   │   ├── orchestration.zig          # 工具编排 (并行安全/串行不安全分组)
│   │   ├── auth_mode.zig             # 6 种授权模式 + 权限管道
│   │   ├── rule_parser.zig           # 权限规则解析 (Bash(git status) 语法)
│   │   ├── classifier.zig            # 自动模式分类器 (预留 LLM 集成)
│   │   ├── denial_tracker.zig        # 拒绝追踪 (防自动拒绝循环)
│   │   ├── bash.zig / file_read.zig / file_write.zig
│   │   ├── glob.zig / grep.zig / file_edit.zig
│   │   ├── web_search.zig / task_create.zig / task_list.zig / task_update.zig
│   │   ├── ask_user.zig / tool_search.zig
│   │
│   ├── task/                          # 异步任务系统 [新增]
│   │   ├── scheduler.zig              # 任务调度器
│   │   ├── thread_pool.zig            # 线程池
│   │   ├── mpsc_queue.zig             # 无锁 MPSC 队列
│   │   ├── event_bus.zig              # 事件总线
│   │   ├── cron.zig                   # 定时任务
│   │   └── task_types.zig             # 任务类型定义
│   │
│   ├── runtime/                       # 运行时检测 [新增]
│   │   ├── monitor.zig                # 运行时监控器
│   │   ├── rules.zig                  # 检测规则接口
│   │   ├── builtin_rules.zig          # 内置检测规则
│   │   ├── diagnostics.zig            # 诊断信息收集
│   │   └── fix_engine.zig             # 自动修复引擎
│   │
│   ├── repl/                          # REPL 增强 [新增]
│   │   ├── error_handler.zig          # 错误反馈交互
│   │   ├── progress_reporter.zig      # 后台任务进度展示
│   │   └── choice_prompt.zig          # 用户选择提示器
│   │
│   ├── checkpoint/                    # 操作记录与回滚
│   │   ├── mod.zig                    # 模块导出
│   │   ├── file_history.zig          # SHA256 文件快照备份
│   │   ├── op_log.zig               # 操作记录引擎
│   │   └── rollback.zig             # 回滚执行器
│   │
│   ├── storage/
│   │   ├── database.zig / vector.zig / migrations.zig / json_store.zig
│   │
│   ├── http/
│   │   ├── client.zig / sse.zig / tls.zig
│   │
│   ├── cli/
│   │   ├── args.zig / terminal.zig / prompt.zig / output.zig / spinner.zig
│   │
│   └── util/
│       ├── arena.zig / json_helpers.zig / hash.zig / time.zig / uuid.zig
│
├── data/
│   ├── migrations/                    # SQL 迁移
│   │   ├── 001_init.sql
│   │   ├── 002_vectors.sql
│   │   ├── 003_knowledge.sql
│   │   ├── 004_memories.sql
│   │   └── 005_runtime_rules.sql      # 运行时规则存储
│   └── prompts/
│       ├── system.md
│       ├── reflection.md
│       ├── extraction.md
│       └── error_analysis.md          # 错误分析提示词
│
└── deps/
    └── sqlite3/
```

---

## 六、多模型切换架构

### 设计目标

运行时无需重启即可在 Claude/OpenAI/Ollama 之间自由切换模型，用户通过 `/model` 命令操作。

### 架构

```
用户输入: /model claude-sonnet-4-6
     │
     ▼
┌──────────────────────────────┐
│  ModelSwitcher (repl.zig)    │
│  ├── model_name              │
│  ├── backend (BackendType)   │
│  ├── settings (Config)       │
│  ├── io (std.Io)             │
│  │                           │
│  │  Provider 缓存:           │
│  ├── openai_provider?        │
│  ├── claude_provider?        │
│  └── ollama_provider?        │
└──────────────────────────────┘
     │
     │  detectBackend(model_name)
     ▼
┌──────────────────────────────┐
│  BackendType (llm/mod.zig)   │
│  ├── .claude  ← claude-*    │
│  ├── .openai  ← gpt-*/o1-*  │
│  └── .ollama  ← 其他         │
└──────────────────────────────┘
     │
     │  getProvider()
     ▼
┌──────────────────────────────┐
│  Provider (统一 vtable)      │
│  ├── complete()              │
│  ├── stream()                │
│  ├── countTokens()           │
│  ├── supportsToolUse()       │
│  └── supportsStreaming()     │
└──────────────────────────────┘
```

### 后端检测规则

| 模型名前缀 | 路由到 | 认证 |
|-----------|--------|------|
| `claude-` | ClaudeProvider | Anthropic API Key (`x-api-key`) |
| `gpt-`, `o1-`, `o3-`, `chatgpt-` | OpenAIProvider | Bearer Token |
| 其他 | OllamaProvider | 无 (本地) |

### 模型目录

`llm/mod.zig` 中预置了 9 个已知模型：

| 后端 | 模型 | 说明 |
|------|------|------|
| Claude | claude-opus-4-6 | 最强 |
| Claude | claude-sonnet-4-6 | 均衡 |
| Claude | claude-haiku-4-5 | 快速 |
| OpenAI | gpt-4o | 旗舰 |
| OpenAI | gpt-4o-mini | 轻量 |
| OpenAI | o3-mini | 推理 |
| Ollama | llama3.2 | 本地 |
| Ollama | qwen2.5 | 本地 |
| Ollama | deepseek-r1 | 本地 |

也支持自定义模型名，自动路由到对应后端。

### REPL 命令

```
ziv (gpt-4o) [0%] > /model                    # 显示当前模型 + 可用模型表格
ziv (gpt-4o) [0%] > /model claude-sonnet-4-6  # 切换到 Claude
ziv (claude-sonnet-4-6) [12%] > /model llama3.2  # 切换到本地 Ollama
ziv (gpt-4o) [5%] > /config                   # 交互式配置菜单
ziv (gpt-4o) [45%] > /compact                 # 压缩对话历史
ziv (gpt-4o) [45%] > /clear                   # 清空对话
ziv (gpt-4o) [12%] > /context                 # 查看上下文用量
ziv (gpt-4o) [12%] > /undo                    # 撤销上一轮
```

提示符格式：`{mode_indicator} ({model_name}) [{ctx_usage}%] > `

其中 `ctx_usage` 是当前对话历史占 128K 上下文窗口的估算百分比（每轮实时更新），类似 Claude HUD 的上下文使用率显示。

### Agent Loop 架构

v0.3.0 实现了完整的 Agent 循环：

```
用户输入
  │
  ├── append user message → history
  │
  └── Agent Loop (max 50 iterations):
        │
        ├── 1. maybeCompact(history)     ← φ 阈值自动压缩
        │
        ├── 2. prov.complete(history)    ← 发送完整历史（含系统提示词）
        │
        ├── 3. 打印响应内容 (text/thinking/tool_use)
        │
        ├── 4. append assistant message → history
        │
        ├── 5. stop_reason == .tool_use ?
        │     ├── NO → break（结束循环）
        │     └── YES → 提取 tool_use blocks:
        │           │
        │           ├── 查找工具定义 (DefaultRegistry.findByName)
        │           ├── 权限检查 (checkToolPermission → allow/deny/ask)
        │           │     └── ask → 提示用户确认 [y/N]
        │           ├── 执行工具 (DefaultRegistry.execute)
        │           └── 构建 tool_result → append 到 history
        │
        └── 继续循环（LLM 收到工具结果后继续推理）
```

### 对话管理命令

| 命令 | 功能 |
|------|------|
| `/compact` | 手动压缩历史（保留系统提示词 + 最近 61.8% 消息） |
| `/clear` (`/reset`, `/new`) | 清空历史，只保留系统提示词 |
| `/context` | 显示 token 用量、消息数、压缩阈值 |
| `/undo` | 撤销上一轮（移除 assistant + tool_result + user） |
| `/rewind` | 回滚到检查点（选择 rollback point） |

### 交互式配置菜单 (/config)

两级菜单结构：

```
Level 1 — 主菜单:
  1. API Keys → 子菜单
  2. Default model       输入新值
  3. Max tokens           输入新值
  4. Permission mode      数字选择
  5. Checkpointing        toggle on/off
  6. System prompt        输入/重置
  7. Save & Exit          → saveSettings()
  8. Exit without saving

Level 2 — API Keys 子菜单:
  1. OpenAI API Key       (掩码显示 sk-...xyz)
  2. Anthropic API Key    (掩码显示)
  3. Brave API Key        (掩码显示)
  4. Ollama Host URL
  5. Back → 返回主菜单
```

`saveSettings()` 将配置序列化为 JSON 写入 `~/.config/ziv/settings.json`，目录不存在则自动创建。

### 配置支持

`config.zig` 的 `Settings` 结构（v0.3.0 更新）：

```zig
pub const Settings = struct {
    permission_mode: PermissionMode = .default,
    allow_rules: []const PermissionRule = &.{},
    deny_rules: []const PermissionRule = &.{},
    api_keys: ApiKeys = .{},
    default_model: []const u8 = "gpt-4o",
    max_tokens: u32 = 4096,
    max_snapshots: u32 = 100,
    checkpointing_enabled: bool = true,
    system_prompt: ?[]const u8 = null,  // v0.3.0 新增：自定义系统提示词
};
```

配置文件 `~/.config/ziv/settings.json`：
```json
{
  "default_model": "claude-sonnet-4-6",
  "system_prompt": "You are a helpful coding assistant...",
  "api_keys": {
    "openai": "sk-...",
    "anthropic": "sk-ant-...",
  }
}
```

**环境变量回退**（v0.3.0 新增）：
- `OPENAI_API_KEY` → `api_keys.openai`
- `ANTHROPIC_API_KEY` → `api_keys.anthropic`
- `BRAVE_API_KEY` → `api_keys.brave_api_key`
- 仅在 settings.json 中未配置时生效

**配置持久化**（v0.3.0 新增）：
- `saveSettings()` 通过 `/config` 菜单触发
- 自动创建 `~/.config/ziv/` 目录
- JSON 序列化所有配置项

### 切换时 API Key 校验

切换模型前先检查对应后端的 API Key 是否已配置：
- 缺少 key → 友好提示 "Error: API key not configured for Claude backend"
- Ollama → 无需 key

---

### 图片输入（多模态，2026-12-16）

**数据模型**：`ContentBlock` 多一种 `image`（`ImageBlock`：媒体类型 / 字节 / 尺寸 / 来源说明）。图只出现在 **user 消息**里，永远是某个兄弟块的附属：提问的兄弟块（`@图`、Ctrl+V）或 tool_result 的兄弟块（FileRead 读图）。token 估算按尺寸（w×h/750，无尺寸按 1,500）——压缩梯子和子代理预算用同一个数。

**所有权**：字节由预处理产出、alloc 持有；入史后随消息归 history（`freeMessage` 认 image）；子代理把字节登记进 `owned` 随 run 释放；`/run` 不入史的结果立刻释放。存档把 base64 放进 `content_json`，`/resume` 读回，坏 base64 降级成一行占位。

**线格式**（三个后端各自手写）：Claude `{type:"image", source:{type:"base64"}}`；OpenAI 兼容 `image_url` 的 data URL——带图的 user 消息 content 必须是数组（text + image_url），只有图没有文字时 text 给 `[image]` 占位；Ollama 消息级 `images[]`。Claude 要求 tool_result 在 user 消息最前、图在后；OpenAI 的 tool 消息后接带图 user 消息——"tool_result + 兄弟图"这一个形状对两家都合法。

**预处理**（`util/image_prep.zig`）：stb 解码（像素上限 8000×8000、源文件 10 MB）→ 透明底铺白 → 长边压到 1568（自己的面积平均降采样，只缩不放）→ JPEG q85。不再往小压：GLM-5.4 实测 64px 的图会看错、256px 以上稳定。

**能力判定与兜底**：`provider.imageSupport` 三态——Claude 全系 yes；OpenAI 兼容 / Ollama 按模型名（glm-5.4、glm-4.xv、gpt-4o/4.1/5、`-vl`、vision、llava、gemma3…→ yes；qwen3-coder、qwen2.5-coder、codegeex、gemma2…→ no；其余 unknown = 试一次）。`.no` 时三个入口都当场提示。unknown 的模型带着图请求被网关 400 → 去掉历史里所有的图、同回合按文字重发一次、本会话此后不再附图（`images_rejected`）。

**不带图的地方**：压缩摘要请求、记忆提取、转录、trace 都不带图字节（留 `[image: 来源]` 一行）；保留块里的图随消息保留。压缩切点与配对修复把 `tool_result + image` 当作一条结果消息（否则带图的消息会重新制造孤儿 tool_result——2026-12-16 审查修）。

**入口**：`@图`（`at_ref.renderRefsEx`，与 `@文件` 同一语法）· Ctrl+V（`util/clipboard.zig`，macOS 走 osascript 读 `«data PNGf…»` 的 hex，5s 看门狗）· FileRead（`ToolResult.images` → `finishToolCall` 追加兄弟块，子代理同样）。

## 七、权限系统架构

### 6 种授权模式

| 模式 | 提示符 | 行为 |
|------|--------|------|
| Default | `ziv` | 危险操作需要确认 |
| Accept Edits | `ziv[edit]` | 自动接受文件编辑，破坏性仍需确认 |
| Plan | `ziv[plan]` | 只读，阻止所有写操作 |
| Bypass | `ziv[bypass]` | 跳过所有权限检查 |
| Don't Ask | `ziv[dontask]` | 自动拒绝需要确认的操作 |
| Auto | `ziv[auto]` | 分类器自动决定 |

### 权限管道（6 步检查）

```
工具调用请求
  ├── Step 1: Deny rules      → 直接拒绝
  ├── Step 2: Ask rules       → 必须确认 (bypass-immune)
  ├── Step 3: Tool check      → 工具自身权限函数
  ├── Step 4: Safety paths    → 保护路径 (.git/, /etc/)
  ├── Step 5: Mode behavior   → 按当前模式决定
  └── Step 6: Allow rules     → 放行
```

### 工具编排

`orchestration.zig` 智能分组：
- **并发安全工具并行执行**：FileRead, Glob, Grep, ToolSearch, TaskList
- **不安全工具串行执行**：Bash, FileWrite, FileEdit, TaskCreate, TaskUpdate

---

## 八、更新后的分阶段实施

### Phase 1: 基础 + 数学核心（1-2 周）
- 项目骨架、build.zig、SQLite
- **数学模块**：`constants.zig`, `pi_ring.zig`, `e_growth.zig`, `phi_condense.zig`
- Claude API 流式调用 + SSE
- 基础 REPL

### Phase 2: 工具系统（1 周）
- comptime ToolRegistry
- Bash、FileRead、FileWrite

### Phase 3: 异步任务系统（1-2 周）[新增]
- MPSC 无锁队列
- 线程池（e 控制并发上限）
- 事件总线（π 环形缓冲）
- 定时任务（π/φ/e 周期）

### Phase 4: 持久化 + 记忆（1-2 周）
- SQLite 存储对话历史
- 三层记忆系统
- 向量存储 + 余弦相似度

### Phase 5: 运行时检测 + 错误反馈（1-2 周）[新增]
- 检测规则框架
- 内置规则（7条）
- 错误分析 + 用户选择交互
- 自动修复引擎

### Phase 6: 反思 + 知识浓缩（1-2 周）
- 反思引擎（π 周期触发）
- 经验提取
- φ 知识浓缩算法
- e 控制知识衰减

### Phase 7: 多模型 + 网络搜索（1 周）
- OpenAI / Ollama 后端
- 网络搜索 + 知识图谱

### Phase 8: 打磨（1-2 周）
- 高级 REPL、更多工具
- 跨平台测试
- 性能优化

---

## 九、自诊断引擎 — 用户质疑时排查自身逻辑

### 核心思想

当用户说"为什么这样做"、"这个结果不对"、"你漏了什么"时，agent 不是简单重新执行，而是**回溯自身决策链**，逐步排查哪一步有欠缺，然后把分析结果反馈给用户。

### 决策链记录 (Decision Trace)

每次用户查询的处理过程中，agent 记录完整的决策链：

```zig
// src/runtime/decision_trace.zig

pub const DecisionStep = struct {
    step_id: u32,
    phase: DecisionPhase,
    timestamp: i64,
    input: []const u8,           // 这一步的输入
    output: []const u8,          // 这一步的输出
    reasoning: []const u8,       // 为什么做这个决定
    confidence: f64,             // 置信度 0-1
    duration_ms: i64,
    alternatives: []const Alternative,  // 被排除的其他选项
    dependencies: []const u32,   // 依赖的上游步骤 ID
};

pub const DecisionPhase = enum {
    memory_retrieval,    // 记忆检索阶段
    context_assembly,    // 上下文组装阶段
    tool_selection,      // 工具选择阶段
    tool_execution,      // 工具执行阶段
    llm_generation,      // LLM 生成阶段
    response_postprocess,// 响应后处理阶段
    reflection_trigger,  // 反思触发阶段
};

pub const Alternative = struct {
    description: []const u8,
    why_excluded: []const u8,
};

pub const DecisionTrace = struct {
    allocator: std.mem.Allocator,
    query: []const u8,
    steps: std.ArrayList(DecisionStep),
    started_at: i64,
    completed_at: ?i64,

    pub fn addStep(self: *DecisionTrace, step: DecisionStep) !void;
    pub fn getFullChain(self: *DecisionTrace) []const DecisionStep;
    pub fn getStepByPhase(self: *DecisionTrace, phase: DecisionPhase) ?*DecisionStep;

    /// 回溯分析：从最终结果逆向检查每个环节
    pub fn diagnose(self: *DecisionTrace, user_concern: []const u8) !DiagnosisReport;
};
```

### 诊断流程

```
用户提出质疑："为什么没考虑到 X？"
  │
  ├── 1. 接收质疑，记录到 DecisionTrace
  │
  ├── 2. 回溯决策链
  │     ├── Phase: memory_retrieval
  │     │   └── "检索到的记忆是否包含 X 相关信息？"
  │     │       ├── 是 → 为什么没用到？→ 检查 context_assembly
  │     │       └── 否 → 为什么没检索到？
  │     │           ├── 嵌入向量偏差？→ 检查 embedding
  │     │           ├── 知识库缺失？→ 检查 knowledge
  │     │           └── 查询理解偏差？→ 检查 llm_generation
  │     │
  │     ├── Phase: context_assembly
  │     │   └── "system prompt 中是否注入了相关信息？"
  │     │
  │     ├── Phase: tool_selection
  │     │   └── "是否选择了正确的工具？"
  │     │
  │     ├── Phase: tool_execution
  │     │   └── "工具执行结果是否正确？"
  │     │
  │     └── Phase: llm_generation
  │         └── "LLM 回答是否利用了所有上下文？"
  │
  ├── 3. 定位薄弱环节
  │     ├── 找到 confidence 最低的步骤
  │     ├── 找到被排除但可能更优的 Alternative
  │     └── 检查每一步的 input/output 是否有信息丢失
  │
  ├── 4. 生成诊断报告
  │     ├── 问题定位（哪一步出了问题）
  │     ├── 原因分析（为什么出错）
  │     ├── 影响范围（后续哪些步骤受影响）
  │     └── 改进建议（下次如何避免）
  │
  └── 5. 反馈用户 + 学习
        ├── 展示诊断报告
        ├── 将此案例存入反思记忆
        └── 更新后续行为的策略权重
```

### Zig 实现

```zig
// src/runtime/self_diagnostic.zig

pub const DiagnosisReport = struct {
    user_concern: []const u8,
    identified_gaps: []const LogicGap,
    root_cause: ?*const LogicGap,
    improvement_suggestions: []const ImprovementSuggestion,
    trace_summary: TraceSummary,
};

pub const LogicGap = struct {
    step_id: u32,
    phase: DecisionPhase,
    gap_type: GapType,
    description: []const u8,        // 用户可理解的语言
    technical_detail: []const u8,   // 技术细节
    severity: f64,                  // 0-1, φ 阈值过滤

    pub const GapType = enum {
        missing_information,   // 缺少关键信息
        wrong_decision,        // 做了错误的选择
        skipped_step,          // 跳过了必要步骤
        insufficient_depth,    // 分析不够深入
        context_lost,          // 上下文信息丢失
        tool_misuse,           // 工具使用不当
        memory_miss,           // 记忆检索遗漏
    };
};

pub const ImprovementSuggestion = struct {
    for_phase: DecisionPhase,
    suggestion: []const u8,
    auto_applicable: bool,          // 能否自动应用
    impact_score: f64,              // 预计影响程度
};

pub const SelfDiagnostic = struct {
    allocator: std.mem.Allocator,
    provider: llm.Provider,
    memory: *memory.MemorySystem,
    knowledge: *knowledge.KnowledgeGraph,

    /// 核心方法：用户质疑 → 诊断 → 反馈
    pub fn diagnose(
        self: *SelfDiagnostic,
        trace: *DecisionTrace,
        user_concern: []const u8,
    ) !DiagnosisReport {
        var gaps = std.ArrayList(LogicGap).init(self.allocator);

        // Step 1: 逐步回溯，检查每个阶段
        for (trace.steps.items) |step| {
            const gap = self.analyzeStep(step, user_concern) catch |err| {
                // 单步分析失败不影响整体诊断
                _ = err;
                continue;
            };
            if (gap) |g| {
                try gaps.append(g);
            }
        }

        // Step 2: 找到根因（severity 最高的 gap）
        var root_cause: ?*const LogicGap = null;
        var max_severity: f64 = 0;
        for (gaps.items) |*g| {
            if (g.severity > max_severity) {
                max_severity = g.severity;
                root_cause = g;
            }
        }

        // Step 3: 用 LLM 做深度分析（如果自动分析不够）
        var suggestions = std.ArrayList(ImprovementSuggestion).init(self.allocator);
        if (gaps.items.len > 0) {
            const llm_analysis = try self.deepAnalyzeWithLLM(trace, gaps.items, user_concern);
            defer self.allocator.free(llm_analysis);
            // 解析 LLM 返回的改进建议...
            try suggestions.append(.{
                .for_phase = root_cause.?.phase,
                .suggestion = llm_analysis,
                .auto_applicable = false,
                .impact_score = 0.8,
            });
        }

        // Step 4: 构建报告
        return DiagnosisReport{
            .user_concern = user_concern,
            .identified_gaps = gaps.items,
            .root_cause = root_cause,
            .improvement_suggestions = suggestions.items,
            .trace_summary = self.summarizeTrace(trace),
        };
    }

    fn analyzeStep(self: *SelfDiagnostic, step: DecisionStep, concern: []const u8) !?LogicGap {
        _ = self;
        // 检查标准：
        // 1. 置信度低于 φ 阈值 → 可能有遗漏
        if (step.confidence < PHI) {
            return LogicGap{
                .step_id = step.step_id,
                .phase = step.phase,
                .gap_type = .insufficient_depth,
                .description = "此步骤置信度偏低",
                .technical_detail = step.reasoning,
                .severity = 1.0 - step.confidence,
            };
        }
        // 2. 输出中缺少用户关注的关键信息
        // 3. 被排除的替代方案可能更优
        // ... 更多检查规则
        return null;
    }

    /// 将诊断结果存入反思记忆，改善未来行为
    pub fn learnFromDiagnosis(
        self: *SelfDiagnostic,
        report: *const DiagnosisReport,
    ) !void {
        // 存入反思记忆
        try self.memory.store(.{
            .mem_type = .feedback,
            .name = "self_diagnostic",
            .content = try self.formatDiagnosisForMemory(report),
        });
    }
};
```

### REPL 中的诊断交互示例

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 🔍 自诊断报告
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 您的疑问："为什么没有考虑到并发安全性？"

 📋 决策链回溯（6步）：
   [1] memory_retrieval  ✓ 检索到 3 条相关记忆
   [2] context_assembly  ⚠ 置信度 0.52（低于 φ=0.618）
       → 原因：检索到的记忆未包含并发相关内容
       → 被排除的选项："搜索项目中的锁/互斥使用模式"
   [3] tool_selection    ✓ 选择了 Bash 工具
   [4] tool_execution    ✓ 执行成功
   [5] llm_generation    ⚠ LLM 未提及并发安全
       → 原因：上下文中缺少并发相关信息
   [6] post_process      ✓ 正常完成

 🎯 根因定位：
   Phase 2 (context_assembly) — 信息不完整
   · 检索记忆时遗漏了并发安全相关条目
   · 排除了本应执行的代码搜索步骤

 💡 改进建议：
   [1] 下次遇到类似问题时，自动执行代码模式搜索（自动应用）
   [2] 在记忆中加入并发安全相关知识（需要您确认）
   [3] 增加工具调用前的自动检查（自动应用）

 选择操作：
   [A] 接受所有改进建议
   [B] 选择性应用
   [C] 让我说明更多细节
   [D] 跳过

 输入选择: _
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

---

## 十、自主优化研究 — 上网学习最优方案

### 核心思想

当用户说"优化一下"、"添加 XX 功能"、"有没有更好的方案"时，agent 不是仅凭自身知识回答，而是**主动上网搜索当前世界的最优解**，然后和用户沟通确认。

### 优化研究工作流

```
用户提出优化/添加需求
  │
  ├── 1. 理解需求
  │     ├── 解析用户意图（优化什么？添加什么？）
  │     ├── 检查本地知识库是否有相关方案
  │     └── 评估自身现有能力的差距
  │
  ├── 2. 制定研究计划
  │     ├── 生成搜索关键词
  │     ├── 确定搜索范围（论文、GitHub、博客、文档）
  │     └── 使用 φ 分配搜索优先级（先搜最重要的方向）
  │
  ├── 3. 执行网络搜索（后台并发）
  │     ├── 并行搜索多个关键词
  │     ├── 抓取相关页面内容
  │     ├── 提取关键信息和方案
  │     └── e 控制搜索深度（防止无限扩展）
  │
  ├── 4. 整合分析
  │     ├── 比较各方案的优劣
  │     ├── φ 浓缩：筛选出 top-φ 比例的最优方案
  │     ├── 评估与现有系统的兼容性
  │     └── 生成方案对比报告
  │
  ├── 5. 与用户沟通
  │     ├── 展示当前世界最优方案
  │     ├── 说明每个方案的优缺点
  │     ├── 给出推荐（附理由）
  │     └── 用户选择 → 执行
  │
  └── 6. 学习存储
        ├── 将选中的方案存入知识图谱
        ├── 被拒绝的方案也记录（避免重复搜索）
        └── 更新相关记忆权重
```

### Zig 实现

```zig
// src/research/optimization_researcher.zig

pub const ResearchRequest = struct {
    user_query: []const u8,           // 原始用户请求
    intent: ResearchIntent,
    scope: ResearchScope,
    max_search_depth: u32,            // e 控制的搜索深度上限
    time_budget_ms: u64,              // 搜索时间预算

    pub const ResearchIntent = enum {
        optimize_existing,             // 优化现有功能
        add_new_feature,              // 添加新功能
        find_best_practice,           // 寻找最佳实践
        compare_approaches,           // 比较不同方案
        solve_problem,                // 解决特定问题
    };

    pub const ResearchScope = enum {
        academic_papers,               // 论文 (arXiv, etc.)
        open_source_projects,          // 开源项目 (GitHub)
        technical_blogs,               // 技术博客
        documentation,                 // 官方文档
        all,                           // 全部
    };
};

pub const ResearchResult = struct {
    query: []const u8,
    sources_searched: u32,
    candidates_found: u32,
    top_solutions: []const Solution,
    recommendation: *const Solution,
    reasoning: []const u8,
    search_duration_ms: i64,
};

pub const Solution = struct {
    id: u32,
    name: []const u8,
    source_url: []const u8,
    source_type: enum { paper, github, blog, docs, community },
    description: []const u8,
    pros: []const []const u8,
    cons: []const []const u8,
    compatibility_score: f64,         // 与现有系统的兼容性 0-1
    complexity: enum { low, medium, high },
    references: []const []const u8,
};

pub const OptimizationResearcher = struct {
    allocator: std.mem.Allocator,
    provider: llm.Provider,
    memory: *memory.MemorySystem,
    knowledge: *knowledge.KnowledgeGraph,
    web_search: *knowledge.WebSearch,
    thread_pool: *task.ThreadPool,

    /// 核心入口：用户需求 → 网络研究 → 方案推荐
    pub fn research(
        self: *OptimizationResearcher,
        request: ResearchRequest,
    ) !ResearchResult {
        // 1. 先检查本地知识库
        const local_knowledge = try self.knowledge.search(request.user_query, 5);
        defer self.allocator.free(local_knowledge);

        // 2. 用 LLM 生成搜索关键词
        const search_queries = try self.generateSearchQueries(request, local_knowledge);
        defer {
            for (search_queries) |q| self.allocator.free(q);
            self.allocator.free(search_queries);
        }

        // 3. 并发搜索（后台线程池）
        var search_tasks = std.ArrayList(*task.Task).init(self.allocator);
        for (search_queries) |query| {
            const search_task = try self.createSearchTask(query, request.scope);
            try self.thread_pool.submit(search_task);
            try search_tasks.append(search_task);
        }

        // 4. 等待所有搜索完成（e 控制超时）
        const deadline = std.time.milliTimestamp() + @as(i64, @intCast(request.time_budget_ms));
        for (search_tasks.items) |t| {
            while (t.status.load(.monotonic) == .running) {
                if (std.time.milliTimestamp() > deadline) {
                    t.cancel_token.store(true, .release);
                    break;
                }
                std.time.sleep(10 * std.time.ns_per_ms);
            }
        }

        // 5. 收集搜索结果
        var all_results = std.ArrayList(SearchResult).init(self.allocator);
        for (search_tasks.items) |t| {
            if (t.result) |r| {
                if (r == .web_search) {
                    try all_results.appendSlice(r.web_search);
                }
            }
        }

        // 6. φ 浓缩：筛选 top 方案
        const candidates = all_results.items;
        const top_count = condensationTarget(candidates.len);
        const top_solutions = try self.rankAndSelect(candidates, top_count);

        // 7. 用 LLM 生成对比分析和推荐
        const analysis = try self.analyzeSolutions(request, top_solutions);

        // 8. 构建结果
        return ResearchResult{
            .query = request.user_query,
            .sources_searched = @intCast(search_queries.len),
            .candidates_found = @intCast(candidates.len),
            .top_solutions = top_solutions,
            .recommendation = &top_solutions[0],
            .reasoning = analysis,
            .search_duration_ms = std.time.milliTimestamp() - deadline + @as(i64, @intCast(request.time_budget_ms)),
        };
    }

    /// 展示研究结果并与用户沟通
    pub fn presentToUser(
        self: *OptimizationResearcher,
        result: *const ResearchResult,
        repl: *Repl,
    ) !void {
        // 1. 展示概要
        try repl.printResearchSummary(result);

        // 2. 展示每个方案的优缺点
        for (result.top_solutions, 0..) |solution, i| {
            try repl.printSolution(@intCast(i + 1), &solution);
        }

        // 3. 展示推荐及理由
        try repl.printRecommendation(result.recommendation, result.reasoning);

        // 4. 让用户选择
        const choice = try repl.promptChoice(
            "选择要采用的方案",
            self.buildChoiceOptions(result.top_solutions),
            .{ .allow_custom = true, .allow_skip = true },
        );

        // 5. 根据选择行动
        switch (choice) {
            .option_0 => |i| {
                const chosen = result.top_solutions[i];
                // 存入知识图谱
                try self.knowledge.addFromResearch(chosen);
                // 存入记忆
                try self.memory.store(.{
                    .mem_type = .project,
                    .name = "optimization_choice",
                    .content = chosen.description,
                });
                try repl.printInfo("已记录选择，将按此方案执行");
            },
            .custom => |input| {
                // 用户自定义方案
                try self.knowledge.addCustomSolution(input);
            },
            .skip => {
                // 用户不满意，记录被拒方案避免重复
                try self.memory.store(.{
                    .mem_type = .feedback,
                    .name = "rejected_solutions",
                    .content = "用户拒绝了这些方案",
                });
            },
        }
    }
};
```

### REPL 中的研究交互示例

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 🔬 优化研究：向量搜索性能
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
 用户需求："向量搜索太慢了，优化一下"

 📊 研究概况：
   · 搜索关键词：3 个（并行搜索）
   · 找到候选方案：12 个
   · φ 精选：展示 top 8 个（≈ 12 × 0.618）

 🏆 当前世界最优方案：

 ── 方案 1 [推荐] ──────────────────────────
  HNSW (Hierarchical Navigable Small World)
  来源：arXiv 1603.09320 / FAISS / hnswlib

  优点：
   · 查询复杂度 O(log n)，比暴力搜索快 100x+
   · 支持增量插入，适合动态知识库
   · C 库可用，Zig 通过 C FFI 集成简单

  缺点：
   · 内存占用比 IVF 高约 2x
   · 构建索引较慢

  兼容性：★★★★★ (95%)
  复杂度：中等

 ── 方案 2 ──────────────────────────────────
  Product Quantization (PQ) 向量压缩
  来源：FAISS / Pinecone

  优点：
   · 压缩比 4-100x，减少内存占用
   · 适合大规模（>1M 向量）

  缺点：
   · 有损压缩，精度下降 5-15%
   · 实现复杂度高

  兼容性：★★★★☆ (80%)
  复杂度：高

 ── 方案 3 ──────────────────────────────────
  改进现有暴力搜索 + SIMD 优化

  优点：
   · 改动最小，风险最低
   · 利用 Zig 的 SIMD 可以提升 4-8x

  缺点：
   · 仍然是 O(n)，规模大了还是慢

  兼容性：★★★★★★ (100%)
  复杂度：低

 💡 推荐方案 1 (HNSW)：
   在 1 万向量规模下，查询从 ~50ms 降到 ~1ms
   通过 hnswlib C 库集成，预计改动 ~5 个文件

 🔧 选择操作：
   [1] 采用方案 1 — HNSW（推荐）
   [2] 采用方案 2 — PQ 压缩
   [3] 采用方案 3 — SIMD 优化（最安全）
   [4] 方案 1+3 组合（先 SIMD 过渡，后续 HNSW）
   [5] 我有其他想法...

 输入选择: _
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

---

## 十一、整合到已有架构的映射

新增的两个模块直接融入已有架构，不引入新的子系统：

```
已有模块                     新增能力融入位置
─────────────────────────────────────────────────────────
记忆系统 (memory/)     ←──  自诊断结果存入反思记忆
                           优化研究记录存入知识记忆
                           用户拒绝的方案也记录

知识图谱 (knowledge/)  ←──  优化方案存入知识节点
                           方案对比关系存入知识边
                           搜索到的外部资源存入 reference

反思引擎 (reflection/) ←──  自诊断触发反思
                           用户反馈驱动反思改进
                           方案采纳/拒绝更新策略权重

运行时检测 (runtime/)  ←──  新增规则：decision_quality
                           检测决策链中 confidence < φ 的步骤
                           检测长时间未优化的模块

事件总线 (event_bus)   ←──  新增事件类型：
                           .user_concern_raised
                           .diagnosis_completed
                           .research_started
                           .research_completed
                           .solution_selected
                           .solution_rejected

定时任务 (cron/)       ←──  新增定时任务：
                           自诊断回顾（每 π×60 分钟）
                           模块优化检查（每 φ×120 分钟）

工具系统 (tools/)      ←──  新增工具：
                           diagnose_tool（用户主动触发诊断）
                           research_tool（用户主动触发研究）

权限系统 (tools/auth_mode) ←── 6 种授权模式
                           规则解析器 (rule_parser.zig)
                           自动分类器 (classifier.zig)
                           拒绝追踪 (denial_tracker.zig)

工具编排 (tools/orchestration) ←── 并行/串行分组执行

多模型切换 (llm/mod.zig) ←── 后端自动检测
                           Provider 工厂 (getProvider)
                           模型目录 (KNOWN_MODELS)

REPL (repl.zig)       ←── /model 命令 + ModelSwitcher
                           提示符显示当前模型 + 上下文使用率 [N%]
                           Agent Loop: tool_use → 执行 → 结果回传
                           对话历史保持 + 自动/手动压缩
                           API key 缺失友好提示
                           /config 交互式配置 + saveSettings
                           /compact, /clear, /context, /undo 对话管理

操作记录 (checkpoint/) ←── 文件快照 + 操作日志 + 完整回滚引擎
                           trackEdit: 执行前备份 → SHA256 校验 → 写入 .ziv/checkpoints/
                           rollbackTo: 反向遍历日志 → restoreSnapshot → 文件恢复/新文件删除

错误处理 (error/)      ←──  自诊断融入错误分析流程
                           错误发生后自动触发决策链回溯
```

### 新增文件清单

```
src/
├── runtime/
│   ├── decision_trace.zig       # 决策链记录（新增）
│   └── self_diagnostic.zig      # 自诊断引擎（新增）
├── research/
│   └── optimization_researcher.zig  # 优化研究引擎（新增）
├── tools/
│   ├── diagnose_tool.zig        # 诊断工具（新增）
│   └── research_tool.zig        # 研究工具（新增）
└── system_prompt.zig            # 默认系统提示词（v0.3.0 新增）
```

---

## 十二、更新后的完整分阶段实施

### Phase 1: 基础 + 数学核心（1-2 周）
- 项目骨架、build.zig、SQLite
- 数学模块：constants, pi_ring, e_growth, phi_condense
- Claude API 流式调用 + SSE
- 基础 REPL + **DecisionTrace 记录框架**

### Phase 2: 工具系统（1 周）
- comptime ToolRegistry
- Bash、FileRead、FileWrite、**DiagnoseTool、ResearchTool**

### Phase 3: 异步任务系统（1-2 周）
- MPSC 无锁队列
- 线程池（e 控制并发上限）
- 事件总线（π 环形缓冲）+ 新增事件类型
- 定时任务（π/φ/e 周期）

### Phase 4: 持久化 + 记忆（1-2 周）
- SQLite 存储对话历史 + 决策链
- 三层记忆系统
- 向量存储 + 余弦相似度

### Phase 5: 运行时检测 + 自诊断 + 错误反馈（1-2 周）
- 检测规则框架 + 内置规则（7+1 条，含 decision_quality）
- **SelfDiagnostic 自诊断引擎**
- **DecisionTrace 回溯分析**
- 错误分析 + 用户选择交互
- 自动修复引擎

### Phase 6: 反思 + 知识浓缩（1-2 周）
- 反思引擎（π 周期触发）
- 经验提取（含自诊断结果提取）
- φ 知识浓缩算法
- e 控制知识衰减

### Phase 7: 多模型 + 网络搜索 + 优化研究（1-2 周）✅ 已完成
- OpenAI / Ollama / **Claude 三后端完整实现**
- **运行时模型切换 (/model 命令)**
- **后端自动检测 + Provider 工厂**
- **Zig 0.16 API 全面适配 (ArrayList, http.Client, json, Io)**
- **Anthropic API Key 配置支持**
- 网络搜索 API
- **OptimizationResearcher 优化研究引擎**
- **并发网络搜索 + φ 精选 + 方案对比**
- 知识图谱

### Phase 8: 权限系统 + 工具编排 ✅ 已完成
- 6 种授权模式 + 权限管道
- 规则解析器 + 自动分类器 + 拒绝追踪器
- 工具编排 (并行安全/串行不安全分组)
- 操作记录引擎 + 文件快照 + 完整回滚逻辑（trackEdit/restoreSnapshot/rollbackTo）

### Phase 9: 打磨（1-2 周）
- 高级 REPL、更多工具
- 完善自诊断交互展示
- 完善优化研究交互展示
- 跨平台测试

### Phase 10: 完整 Agent Loop ✅ 已完成 (v0.3.0)
- **系统提示词** — `system_prompt.zig` 默认提示词 + Settings.system_prompt 自定义字段
- **对话历史保持** — ArrayList 消息累积，多轮上下文随对话增长
- **工具调用循环** — 检测 `stop_reason == .tool_use` → 提取 tool_use blocks → 权限检查 → 执行 → tool_result 回传 → 循环直到 `end_turn`
- **压缩接入** — 每次 LLM 调用前自动检查 φ 阈值；`/compact` 手动触发
- **交互式配置菜单** — `/config` 两级菜单，API key 掩码显示，保存到 settings.json
- **API key 环境变量回退** — OPENAI_API_KEY / ANTHROPIC_API_KEY / BRAVE_API_KEY
- **配置持久化** — `saveSettings()` 序列化 JSON 写入文件
- **对话管理命令** — `/compact`、`/clear`、`/context`、`/undo`
- **上下文使用率显示** — 提示符 `[N%]` 实时显示上下文占比（类 Claude HUD）
- **Token 用量追踪** — session 级 input/output token 累计

---

## 十三、验证方式

1. **数学模块**：单元测试 π 环形缓冲的均匀覆盖、sigmoid 输出 ∈(0,1)、Fibonacci 哈希分布
2. **异步任务**：提交 10 个后台任务，确认并发执行且不超过 e 控制的上限
3. **运行时检测**：模拟 API 超时，确认监控器检测到并提示用户选择
4. **错误反馈**：触发上下文溢出，确认展示分析 + 3+ 解决方案选项
5. **φ 浓缩**：1000 条记忆经过 3 次浓缩后 ≈ 1000 × 0.618³ ≈ 236 条
6. **e 衰减**：30 天未访问的知识重要性应衰减到 initial × e^(-1) ≈ 36.8%
7. **自诊断**：故意让 agent 遗漏一步，用户质疑后确认能回溯定位到薄弱环节
8. **优化研究**：说"优化向量搜索"，确认 agent 并发搜索 3+ 关键词，展示 φ 精选方案对比
9. **多模型切换**：`/model claude-sonnet-4-6` 切换到 Claude，`/model gpt-4o` 切换到 OpenAI，`/model llama3.2` 切换到 Ollama，确认提示符和 stats 显示正确
10. **权限系统**：在 plan 模式下尝试文件写入，确认被阻止；切换到 bypass 模式，确认跳过检查
11. **Zig 0.16 构建**：`zig build` 零错误通过
12. **Agent Loop (v0.3.0)**：发送消息，确认 LLM 返回 tool_use 时自动执行工具并反馈结果，循环直到 end_turn
13. **对话历史 (v0.3.0)**：连续多轮对话，验证上下文保持；`/context` 显示正确的 token 估算
14. **上下文使用率 (v0.3.0)**：提示符 `[N%]` 随对话增长而递增，`/compact` 后回降
15. **配置菜单 (v0.3.0)**：`/config` 设置 API key → 保存 → 退出重启 → 确认配置生效
16. **环境变量 (v0.3.0)**：设置 `OPENAI_API_KEY` 环境变量，确认不配 settings.json 也能使用
17. **对话管理 (v0.3.0)**：`/undo` 撤销一轮、`/clear` 清空、`/compact` 压缩，各自正确修改历史

---

## 十四、实施状态增补（2026-10-26，v0.3.x 实装记录）

> 本章记录设计蓝图与实际落地的对应关系与偏差。逐日工作明细见 TODO.md P4-P19。

### 14.1 已按设计落地（全链路有数据流）

| 设计章节 | 落地情况 |
|---------|---------|
| 六、Agent Loop | v0.3.0 完整实现；工具结果经权限管道执行 |
| 记忆（三层之情景层） | 完整闭环：`/quit`/`/clear` 启发式提取（中英关键词）→ φ 浓缩（保 61.8%）→ 内容 hash 幂等入库（`INSERT OR REPLACE`）→ 重启加载 → **e 衰减排序**（30 天时间常数，衰减至 36.8%）→ 800 token 预算截断注入 system prompt。`/memory` 查看 |
| 反思引擎 | ~~查询窗口（≤20 条 + 工具/错误计数）；每 10 轮或 **π×10min** 触发；insights 以 `.feedback` 记忆入库~~ **2026-12-11 删除**：只看得到用户提问原文、产出套话——教训改由提取顺带产出（事实类型 `lesson_learned`，TODO P55 D） |
| 十、自主优化研究 | `/research <topic>`：φ 生成 3 组查询 → **并发搜索**（每查询一线程）→ φ 精选 → ★ 推荐 + 理由（真实候选数）；结果**只报告、不入库**（2026-12-10 止噪批：此前把未经核实的网页摘要存成一条记忆） |
| 九、自诊断 | `/diagnose <concern>`：优先读 live 决策链（每查询 7 类埋点：memory_retrieval / context_assembly / llm_generation / response_postprocess / tool_selection / tool_execution / reflection_trigger，含真实耗时）→ 逐步 ✓/⚠ 走查 → confidence < φ 定位 root cause；诊断结论**只报告、不入库**（2026-12-10 止噪批） |
| 八、权限系统 | 6 模式 + 6 步管道；**规则模式匹配已实现**（glob 匹配 command/path，带 pattern 的规则精确命中才生效）；Default 模式只读免确认、dont_ask 只拒"需确认项"；连续拒绝看护（denial_tracker 接线） |
| 三、运行时检测/监控 | P38 通电：cron 主线程执行（MEMORY_DECAY φ 清扫 + HEALTH_CHECK runChecks，上下文口径按当前模型 `contextEstimate`）；EventBus 类型化 + REPL 六类 emit 点；monitor 告警去重（P5） |
| 操作记录与回滚 | `/rewind` 支持 `[0] 会话初始态` 哨兵（撤销全部文件改动），preview→confirm→restore→日志收缩全链实测 |

### 14.2 与设计的偏差

> 2026-10-29 设计符合性审计后对账：下列前五行为此前登记、现已闭环（移入 14.1）；
> 2026-10-31 再对账：任务系统两行随 P38 通电闭环（明细 TODO P39），其后为**现行**偏差清单。

| 设计 | 实际 | 原因/计划 |
|------|------|----------|
| ~~语义记忆无写入方~~ | ✅ 已接入：提取建节点 + co_extracted 边（含去重），`/knowledge` 检索 | — |
| ~~决策链 3 步静态构造~~ | ✅ live trace 每查询 7 类埋点（含真实耗时），/diagnose live 优先 + 学习入库；alternatives 仍恒空（设计该字段亦为桩） | alternatives 填充列待办 |
| ~~编排 REPL 未接入~~ | ✅ agent 循环 phase1 串行预检 + phase2 `executeBatches` 真并行（e 上限随负载数自适应） | — |
| ~~注入按 e 衰减非相似度~~ | ✅ 0.5×e 衰减 + 0.5×余弦混合排序（64 维 hash 词袋），候选池 200 | — |
| ~~反思不调 LLM~~ | ✅ provider 可达且窗口 ≥3 条时 LLM 增强总结，启发式兜底 | — |
| ~~二、任务系统运行时接线~~ | ✅ P38 通电：cron 主线程执行（BoundedMPSC 投递到期索引，SQLite 铁律）、EventBus 类型化（EventData union）+ REPL 六类 emit 点、π 采样事件环注入反思；ThreadPool 按需消费（编排/任务工具），REPL 零消费者池移除 | — |
| ~~Task 生命周期（cancel/progress/retry）~~ | ✅ cancel=子代理协作取消（SIGINT→原子标志→每轮/每工具检查）、retry=快速失败 job 1s 退避重试 1 次、priority=TaskCreate 1-5 + 列表排序 + 派发优先级申领；Event payload 已类型化。残留：用户侧 Task 无 progress 字段 | progress 展示随任务 UI 另议 |
| monitor 自动修复半环 | RuntimeRule 无 auto_fix_fn 字段，runChecks 无修复尝试 | 待 monitor 接线时补 |
| 检测规则集与设计差异 | knowledge_conflict 未实现（缺 recent_conflicts 数据源）；decision_quality 因与 context_overflow 同指标且阈值更高（永不可达）已删除 | knowledge_conflict 需先定义冲突数据源 |
| 第一章数学场景部分未落地 | RoPE π-旋转、φ 嵌入降维、ε 探索衰减未实现（RoPE 实证否决留档）；π 分散索引（pi_ring getByPiIndex/piIterator）2026-12-30 删除——消费者"经验回放喂反思"已随反思引擎删除，EventBus 读路径一直走 FIFO（见上表 §一 行）；**黄金分割搜索 2026-12-30 接上**——`scripts/memory_baseline.zig --tune` 用它在 [0.05, 0.80] 上找词面检索阈值的最优（DESIGN §一 给它的定位就是超参优化）；知识检索相关度为名次线性（非 e-时间衰减） | 已补登记（TODO P37） |
| 十章研究工作流首尾 | Step1 本地库预检、Step5 用户选择交互未实现（Step6 学习存储 2026-10-29 补最小版：推荐入记忆+图谱） | 交互环列待办 |

### 14.3 基础设施重大修复（设计文档未预见）

- **测试套件曾长期空转**：`pub const` import 懒分析导致 168 个测试声明从未被收集；修复后（逐文件聚合）激活出 40+ 死路径编译错误与 18 个历史失败，全部修复。现状 178 pass / 1 skip / 179 total
- **Zig 0.16 → 0.17 迁移**（2026-10-26）：`@cImport` 移除（手写 sqlite extern 绑定层 `sqlite_c.zig`）、数组重复语法、`std.fs.cwd` → `std.Io.Dir` 全家、同步原语入 `std.Io`、`dupeZ`→`dupeSentinel`、有符号整型补零格式化变化等
- **WebSearch 三层坑**：DDG 缺 chunked terminator（逐块读）、响应不带 Content-Encoding 但 body 是 gzip（魔数嗅探解压）、HTML 属性顺序（按 class 匹配）

### 14.4 版本基线

- v0.4.0：Zig 0.17.0 / 179 测试全绿 / 记忆-反思飞轮运转。已知债已清偿（allocPrint、DOM 泄漏、facade 吞错，P20）；剩余低优先项见 USAGE §8
- 2026-10-29 增量：**241 测试（236 pass / 5 skip / 0 fail）**；两轮多 agent 审计（逻辑闭环 + 设计符合性）修复 40+ 项并完成 14.1/14.2 对账（明细 TODO P37）
- 2026-10-31 增量：**289 测试（284 pass / 5 skip / 0 fail）**；v0.6.1 稳定性发版（看护狗/注册悬垂/反思落库/子代理权限门）、P38 任务系统通电后 14.1/14.2 再对账、P4 生成中实时输入、P5 monitor 误报治理、反思卫生三件套（明细 TODO P39）
