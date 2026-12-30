# agent/ 仓库目录导览（2026-11-13 建立）

> 一页看懂 agent/ 下每个目录是什么、git 是否跟踪。定位：新人（或隔了
> 几周的自己）打开仓库的第一跳。架构设计见 DESIGN.md，用户用法见
> USAGE.md，各专题见 docs/ 同级文档——本文只讲「东西放在哪」。

## 顶层目录

### 构建与代码

| 路径 | 说明 | git |
|---|---|---|
| `src/` | Zig 源码主体（子模块见下表） | 跟踪 |
| `deps/` | vendored C 依赖源码：`sqlite3`（存储底座）、`sqlite_vec`（向量检索，语义去重/KNN）、`tree-sitter`（语法解析）、`utf8proc`（Unicode 显示宽表）、`stb`（图片解码 / JPEG 编码，2026-12-16；`stb_ziv.h/.c` 是 ziv 的最小门面，Zig 侧走 translate-c，见其 README） | 跟踪 |
| `build.zig` / `build.zig.zon` | 构建脚本 + 依赖清单（`minimum_zig_version` 与 USAGE §1 的 Zig 版本同口径） | 跟踪 |
| `zig-out/` | `zig build` 输出：`bin/ziv`（本地开发/pty 测试用的二进制）、`ziv.exe`+`ziv.pdb`（Windows 交叉产物） | 忽略（2026-12-01 起无例外：首提交遗留的 `bin/zage` 已取消跟踪） |
| `.zig-cache/` | Zig 构建缓存，可随时删（代价是全量重建） | 忽略 |

### 发布

| 路径 | 说明 | git |
|---|---|---|
| `release.sh` | 出包脚本：5 目标交叉编译 → tar.gz/zip/pkg → SHA256SUMS + install.sh/ps1 | 跟踪 |
| `dist/` | release.sh 产物（`ziv-v<版本>/`：5 平台二进制 + 校验和 + 安装脚本）。**不跟踪**（2026-11-22 用户裁定，见 agent/CLAUDE.md；分发走 GitHub Releases） | 忽略 |
| `scripts/` | 开发脚本：`pty_suite.py`（100 个场景 pty 端到端测试，TUI 行为改动的验收标准；用法 `python3 scripts/pty_suite.py zig-out/bin/ziv`，全量约 7.5 分钟）；同目录 `bench/` 是真模型效率基准（2026-12-06 入仓：录制代理 / pty 驱动 / 沙盒 / 分析，见其 README）；`memory_baseline.zig` + `memory-baseline.json` 是记忆检索的词面基线（2026-12-10）；`worth_check.zig` 把入库前过滤跑在一份标注样本上（样本不进 git，2026-12-11）。**CI**（2026-12-29 起）：仓库根 `.github/workflows/ci.yml`——macOS + Ubuntu 跑 `zig build test`，五目标交叉编译，pty 套件先只在 macOS 上 advisory 跑；`bench` 同样跟踪；`__pycache__/` 是 Python 字节码缓存（pty_suite 被 import 时生成，可删可重建） | pty_suite 跟踪；__pycache 忽略 |

### 运行时数据

| 路径 | 说明 | git |
|---|---|---|
| `.ziv/` | ziv 吃自己狗粮：本项目作为「项目」的存储锚点（见下方内部结构）。机制设计见 docs/ziv-project-root.md | 忽略 |

`.ziv/` 内部（锚定方案的约定布局）：`memory.db`（记忆）/ `sessions.db`（会话）/ `index.db`（代码索引）/ `checkpoints/`（文件历史备份）/ `logs/` / `traces/`（每回合 JSONL）/ `tasks/`（后台任务输出）/ `pending_extract/`（退出延迟提取存档）/ `plan.md` / `input_history/` / `skills/`（项目级）。

### 文档

| 路径 | 说明 |
|---|---|
| `DESIGN.md` | 完整设计文档（含现状对账表：设计承诺 vs 实现、超纲兑现登记） |
| `USAGE.md` | 使用手册（命令 / 工具 / 场景用法） |
| `TODO.md` | 任务清单与路线 |
| `ziv.md` | 项目级 AI 规则块——repl.zig 热加载（每提示符刷新）注入 system prompt |
| `CLAUDE.md` | 本仓给 Claude Code 的规则（dist 产物纪律） |
| `docs/` | 专题文档：`tui-architecture`（TUI 不变量，改动须同步）、`tui-event-loop-plan`、`ziv-roadmap`、`ziv-project-root`（.ziv 锚定）、`windows-port-analysis`、`upgrade-plan`、`bug-patterns`、`config-ux-design`（配置操作规程 v2.1）、`harness-efficiency-plan`、`long-read-plan`（长链路阅读）、`memory-fix-plan`（记忆修复批次：计划 + 落地记录）、`workflow-spike`、`repo-layout`（本文） |

### 杂物（事实记录，非清理建议）

| 路径 | 说明 | git |
|---|---|---|
| ~~`.playwright-mcp/`~~ | Playwright MCP 插件的一次页面快照（2026-10-27 的 yml）——2026-12-01 已删除（P42），目录已加忽略规则 | 忽略 |
| `data/` | 空目录 | 未跟踪（git 不收空目录） |
| `ziv_stderr.log` | 一次 `ziv -p` 因 MissingApiKey 失败的 stderr 残留 | 忽略 |
| `.DS_Store` | macOS Finder 元数据 | 忽略 |

## src/ 子模块

| 模块 | 职责 |
|---|---|
| `main.zig` / `repl.zig` | 入口（Windows 控制台初始化、VT gate、cleanup 注册、把各模块测试收进 test 构建）+ REPL（启动装配、提示符循环、回合收尾、ziv.md 热加载）。**2026-12-30 P65 Phase A–C 后 repl.zig 2180 行、`run()` 1695 行；下层对它的反向依赖为零（护栏 R1 基线为空）**；回合循环在 `turn/loop.zig` |
| `commands/` | 斜杠命令分发 `dispatch.zig`（37 分支的 `else if` 链；命令名与说明另存一份在 `util/slash_commands.zig`，**一致性由 `tests/guards.zig` 守着**）+ /config 菜单 `config_menu.zig` + 历史命令 + `/help`（`help.zig`）+ `/knowledge`（`knowledge_cmds.zig`）——后两者 2026-12-29 从 repl.zig 搬来 |
| `tools/` | 给 LLM 的工具层（21 个内置（2026-12-29 对账，`registry.zig` 的 `default_tools`）：bash、文件三件套、Glob/Grep/DirTree、WebSearch/WebFetch、Task 四件、BgTask、ask_user、plan_approve、ToolSearch、SessionNotes、MemoryForget、KnowledgeGraph、MemorySearch；另有 agent / ScheduleWakeup / ToolRecall 三个动态注册）+ 注册器 `registry` + 权限管道 `auth_mode` + 编排 `orchestration` + MCP 动态工具 `runtime_registry` |
| `turn/` | 单回合执行：**回合循环 `loop`（runTurn，2026-12-30 从 repl.run 搬出）**、压力梯子 `pressure`、失败分流 `error_recovery.classifyFailure`、撤回 / 粘图一族 `takeback`、可中断等待 `wait`、请求尾注叠加层 `overlay`、流式输出 `stream`、工具执行与显示档 `tools`、历史压缩/折叠 `history`、ask 门 `ask` |
| `agent/` | oneshot（`-p` 打印模式）+ subagent 子代理 |
| `llm/` | 后端适配（openai / claude / ollama）+ 历史 compaction + 推理强度 `effort` + 消息模型 |
| `session/` | 会话存储 `session_store`、输入历史、模型切换器 `model_switcher`、**`memory_ops`（全仓最大文件：会话事实提取（含教训）、cron 任务体、`/memory` `/research` `/diagnose` 命令体；其中约 3000 行是测试）** |
| `memory/` | 记忆系统：提取 extraction、入库前过滤 worth（助手套话 / 进度旁白 / 说了一半的不进库、不建向量，2026-12-11）、注入 injection（记忆块 + 按问题检索，后者默认关）、情景 episodic（项目层 / 用户层两份库）、事实查重 fact_dedup、工作记忆 working（本会话用户立的规矩：派子代理时进系统提示、压缩后进保留块，2026-12-11）、向量索引 vec_dedup（写入 + `/memory search` 的近邻读）（reflection.zig 已于 2026-12-11 删除——反思并入提取） |
| `tools/` 下的会话记忆 | `notes_store.zig`（会话笔记存储）+ `session_notes.zig`（工具）+ `tool_recall.zig`（工具输出全文取回，数据源是 checkpoint/op_log.zig） |
| `knowledge/` | 知识图 graph + Web 搜索 search + 代码索引 code_index（FTS5，`.ziv/index.db`） |
| `research/` | optimization_researcher：并发搜方案、排序、兼容性打分（消费 math/） |
| `storage/` | SQLite + 向量底座（`sqlite_c` 绑定、`vector.zig`） |
| `mcp/` | MCP 客户端（config / jsonrpc / http / session / probe） |
| `hooks/` | hooks 系统（pre-block / post-side-effect / matcher） |
| `skills/` | skill 加载 loader + 工具门 gate（`tools:` 声明强制） |
| `rules/` | ziv.md 项目规则块的解析与热加载 |
| `runtime/` | 运行时自诊断：健康检测规则（每条产 CheckResult + 修复建议）、监控 monitor、决策追踪、`/diagnose`（`error_handler.zig` 2026-12-29 已删——错误面是退避梯子 + 红标签） |
| `checkpoint/` | 文件历史 file_history、操作日志 op_log、回滚 rollback |
| `task/` | 并发基建：BoundedMPSC 队列、事件环 event_bus（emit + summarize，pub/sub 半边 2026-12-29 已删）、cron；`thread_pool.zig` 2026-12-29 已删（工具批次按批 `std.Thread.spawn`，子代理自带 worker 池） |
| `math/` | 数学原语：π 环形缓冲、e 增长/sigmoid、φ 浓缩（Fibonacci 哈希 / 黄金分割搜索）——设计三件套的落点 |
| `util/` | 基础设施：termio（终端模式）、lineinput（输入区/region）、menu、cleanup、zivroot（锚点）、env、http_body（HTTP 响应体按协商编码解压后读取——`llm` 非流式、`/config` 模型列表、远程 MCP 共用）、`image_prep`（图片预处理：stb 解码 → 铺白 → 长边 1568 → JPEG，2026-12-16）、`clipboard`（Ctrl+V 读系统剪贴板里的图，macOS osascript）、diff… |
| `tests/` | e2e（`agent_e2e.zig`，进程内 mock 网关）+ 集成测试 + **结构护栏 `guards.zig`**（2026-12-29：目录级 import 图 R1-R5 带只减不增的基线；命令目录 ↔ dispatch 一致性） |
| `config.zig` / `system_prompt.zig` | 配置三层加载/保存（用户 → 项目 → 本地）+ 系统提示词与输出风格 |
