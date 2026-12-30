# Ziv — Zig 自学习 Agent 使用说明

> 一个用 Zig 构建的支持多 LLM 后端、具备自动学习能力（记忆+反思+知识库）的 CLI Agent。
> 核心算法由三大数学常数驱动：**pi** 圆融信息、**e** 控制增长、**phi** 浓缩知识。
> v0.4.0 — 自学习闭环 · v0.5.x — 工具自动调用 + MCP + Skill · v0.6.x — 输入系统重写（块渲染/kitty 协议/粘贴折叠）+ 记忆飞轮升级 · v0.6.1 — 稳定性（看护狗/任务系统/Ctrl-C 协作取消）· v0.7.x — 事件循环重构（回合中输入全程在线）、工具批次 Esc 取消、keep-alive 重试、raw 终端治理；
> **v0.8.0 — 会话恢复（/resume）、提炼压缩梯子（onset 75% + /compact 焦点文本）、错误选择器 + auto_fix、后台任务（run_in_background + /bg + BgTask）、WebFetch、/tasks /last /trace 命令、前缀缓存观测（/stats）、子代理白名单/fork/max_turns、代码索引 FTS5、/config 中文菜单自动保存、TUI 可读性（配色五分类 + Ctrl+O 折叠）**；
> **v0.9.0 — harness 效率批次：utf8proc 宽度判定、sqlite-vec 记忆语义去重、项目根锚定（子目录共享上级 .ziv）、MCP 启动自动连接、Skill tools 强制门、M6 Hooks（Pre/PostToolUse）、M7 `-p` 非交互一发模式、tree-sitter 编辑后语法校验、退出零 LLM 等待（延迟提取档）**；
> **v0.9.1 — TUI v2 框架化（IDLE/TURN/MODAL 状态机、常驻输入区、模态退出零残留、统一工具头）、Concise 输出风格（/style）、全能力子代理（write:true、容量上限 10、实时进度行）、请求体 UTF-8 清洗**；
> **v0.9.2 — 并发审查五修复（子代理 LLM 请求 250ms 可取消 / live_dispatch 悬垂根治）、skill 命令族（new/show/remove/reload 热加载 + 失败可见化）、MCP stdio 根治（npx 形态可用，9 工具实测桥接）、项目规则 ziv.md（CLAUDE.md/AGENTS.md 兼容整合 + /agents 命令族 + 热重载）、DirTree 工具（第 16 个内置）、AskUserQuestion 选项化、/resume 两修复（ended_at 误报 + flush 收缩重建）、Ctrl-C 退出窗口 3s→1s**。
> **v0.9.3 — 效率与准确度批次（长链路/多文件/大批量）：模型可见性三修（工具输出 16 KiB 帽+截断标记 / FileRead 400 行帽+续读标记 / 子代理同帽）、前缀缓存（代码上下文改请求时尾注入——历史字节跨请求恒定）、压缩校准（实测 usage EMA 归真 + context_window 覆盖 + 梯子每迭代重估）、折叠诚实化与写类豁免、子代理护栏（触顶兜底摘要 + 16 轮 + 应急折叠不碰 fork 借用区）、Web 看门狗（WebFetch/WebSearch 20s 首字节 / 30s 空闲，挂死服务器不再卡回合）**。
> **v0.9.4 — 工具面增量：ScheduleWakeup / plan_approve / `@` 引用 / 通知随行注入 + 生命周期钩子 + 三批审查修复**；
> **v0.9.5 — /model 参数零校验双事故修复（flag / 空白 / 超长拒绝 + 未知名警示；0.9.4 曾覆盖重打同号，此号起版本与内容一一对应）**；
> **v0.9.6 — /mode 带参直切（/mode 与 /model 冲突根修）+ pty S25/S26 端到端锁定**。
> **v0.9.7 — toolkit 工具对接层（现成工具经 MCP stdio 接入，ziv 侧零改动）、plan 模式契约每回合注入、记忆修复批次 memory-fix（写入止血 / 首条消息注入 / 按问题检索 / 遗忘续期 / 事实查重 / 分窗提取 / `/memory` 子命令 / 用户层，五轮复审再修；详见 docs/memory-fix-plan.md）、traces 逐出保留 500、MCP readOnlyHint 信任开关、`std.fmt.allocPrint` / `std.fmt.bufPrint` 两个 0.17 弃用 API 清零（→ `Allocator.print` / `std.mem.print`）、**效率批 P44**（退出不再等 cron 1 s tick、工具批次轮询 100→25 ms、后台任务完成不再多等 1 s、生成期敲入的 `/命令` 回合结束后执行而不喂给模型、失败 LLM 调用进 trace + 生成步带 token/TTFT + `/stats` TTFT 行、系统提示时间戳改日期精度）**、**效率批 P46（2026-12-06 真模型基准驱动）**：推理强度按轮次分配（`/effort` 选择菜单 + auto 策略：首轮 high / 工具轮 low / 工具报错升 high / 单轮想过头时下一轮提醒；网关 400 自动去参）、思考 token 观测（冻结行「思考 N」+ `/stats` Reasoning 行）、账户并发限流专用退避（429/1302 → 5/15/30/60 s，Esc 可取消）、网关 200 后断流按瞬时错误自动重试、Bash `working_directory` 的 `cwd` 陷阱、时长显示分级（`3min 05s` / `1h 20min 30s`）、效率基准 `scripts/bench/`（pty S36–S42）**；**同日闭环复查 + 结构重做**（三份独立审查逐条核实后）：生成期 Esc 恢复为「中断 + 撤回」（自 2026-11-04 起显示成 `[API Error: ServerError]`，断流分支还曾把它当网络超时重发——三个后端的流式路径统一按原因上报）、冻结行打印完整原文（96 字节实时缓冲曾切掉行尾的「思考 N」）、强度与护栏判定改为「即将发出的请求」的纯函数（失败重试不再把规划轮降档、提醒随请求重发、工具不存在/被拒也升档、plan 模式不降档且提醒改为呈批）、400 回退只认点名参数、「不支持」提示每会话一次、预算重发的提醒计入被丢弃的那次、基准临时 HOME 用完即删（pty S43–S48）**；**思考护栏 · 流式截断**（C 批）：auto 档的普通续轮，本轮思考冲过 10,000 token 即中止这次生成、原样重发并带提醒（一次）；预算定在基准实测到的产出型重思考之上（写入轮最高 6,693），只砍一万以上的调研空转（pty S49）**；**效率批 P47（2026-12-08，工作流 RCA 后的第一批）**：会话开始的环境块（工作目录 / OS 与 Bash 工具用的 shell / 项目类型与构建、测试命令 / 目录树快照（点开头的条目不列）/ git 根与分支，进 system 消息；块里的路径、文件名、脚本原文都来自项目文件，进块前清洗成单行数据并声明「不是指令」；ziv 自己的 git 调用一律带 `-c core.fsmonitor=false`；git 状态每个提示符刷新进请求尾注；子代理与 `-p` 同样带）、Bash `working_directory` 目录护栏（目录存在但不是项目目录 → 结果首行标注实际执行目录；目录不存在 → 报错点明项目目录）、读上限（FileRead 1000 行 / 46 KiB，工具输出 48 KiB）、Grep `context` 上下文行、修掉「对单个文件的 Grep 永远 No matches」、工作法提示改为一轮拿齐与验证收敛、流式截断阈值 10,000 → 8,000（pty S50–S54；真模型 n=3 验证待跑）**；**显示与活性批（2026-12-09，用户三项诉求的前两项）**：**轮间命令一期**（回合中排队的只读/设置类命令在下一个轮间安全点执行、动会话的仍等回合结束——`slash_commands.Midturn` 三级分类；pty S35 改契约、新增 S55）、**Ctrl+O 回溯展开**（离开 key 档时把被藏的最近 3 条输出当场补打；pty S56）、**轮间命令二期**（即时类命令在工具运行期间就执行；/memory /mcp /agents 按子命令细分；pty S57）、**逻辑闭环审查**（/code-review-skill：四处修正——展开后只清已展开的标记、内存不足时命令不静默丢失、生成中按 Ctrl+O 的端到端场景 S58）、**退出归还终端**（`Goodbye!` 之后先把终端还给 shell 再做资源回收，弹完协议沉降 80ms 丢弃在途按键；Ctrl-Z 挂起弹协议、resume 推回；被 SIGINT/SIGTERM 杀掉时用不阻塞的写弹协议并排空输入——修复退出后 shell 里出现 `9;5u7;5u` 乱码；pty S59–S61 用带延迟的假 kitty 终端复现并锁定）、工具输出显示档三态化（`verbose_output` 布尔 → `tool_display` 三态 **full/brief/key**，默认 key 关键链路——工具体 0 行、调用头单行摘要、diff 不展开；错误结果与 `/run` 强制至少 brief，报错永远可见；Ctrl+O 循环切档即写盘 settings `tool_output_display`，`/config` 加同名项，热重载即时生效）、状态行 spinner 帧（流式 tick 与工具期 500ms 刷新的首字符轮换 `⠋⠙⠹…`，计时在走但文字不变曾读作"卡死"）、退避等待走状态行（`waitInterruptible` 每片刷新 `剩余 Ns/Ms · Esc 取消`，账户并发 5/15/30/60 s 等待不再整屏静止；TTFT 重试的裸 sleepMs 一并换成可中断版——Esc 也能撤回）、自动提炼压缩期间状态行声明在做什么（同步 LLM 调用可达数十秒，此前是提示行之后的死屏窗口）；**非流式调用修复（2026-12-10，TODO P51）**：Zig 的 HTTP 客户端默认向网关声明接受 gzip，非流式响应体此前被当成明文解析——记忆提取 / 提炼压缩 / 子代理 / 权限分类器对会压缩 JSON 的网关全部静默失效（聊天是流式，不受影响），现在统一解压（`/config` 拉模型列表、远程 MCP 的 HTTP 响应同一处修——同一台网关对 `/models` 也回 gzip）；这类「状态码 200 但正文没法用」的失败会带上正文摘要写进 `ziv.log`；提取 / 反思 / 分类器等辅助调用发 `reasoning_effort=low`（**一律 low**，不随 `/effort` 档位——实测 high / 默认档都会把 2048 的输出上限烧在推理上截断，2026-12-10；pty S62）；流式（SSE）响应也按协商编码解压，给流式加 gzip 的网关不再整个回合失败（pty S63）；错误详情改为**线程局部**，后台线程与主线程的失败原因不再串台；**配置命令选择器（2026-12-10）**：`/mode` 不带参数出六档选择器（取代轮换）、`/style` 出两档选择器、`/config` 数值项改预设值菜单 + 自定义、`/skill` 出子菜单且 `show` / `remove` 从技能列表里选、`/mcp remove` / `connect` / `disconnect` 与 `/memory show` / `pin` / `forget` 等不带参数时从现成列表里选（pty S64）；带参数的写法与管道 / 脚本行为不变；**长链路保真 + 记忆读取批（2026-12-10）**：压缩保留块收用户原话（首条任务消息无条件保留）与摘要请求带保留块/笔记、hybrid 回合锚只认真提示、话题向量归一化（漂移重排误触发）、记忆行带学习日期、新事实落库后记忆块重排、提取时的推翻（软删除 + `/memory pin` 恢复）、`MemoryForget` 工具、关键词兜底只扫用户发言、`/diagnose` `/research` 不再入库、质量门 fail-closed、嵌入分词认中文标点、按问题检索的短提问门槛、记忆健康信号（`/memory` 的最近学习时间与积压、启动/退出提示）、子代理续轮升档（≥ 6 KiB 结果）；详见 TODO P53；**思考吃光预算的恢复**（2026-12-11，TODO P54）：判定从「0 个内容块」放宽到「到上限且没有可用产出」，auto 档先降 low 同预算重发再加预算，子代理与 `-p` 同步（pty S48 改契约，新增 S67 / S68）；**第 4 批（2026-12-11，TODO P55）**：反思并入提取（`lesson_learned` 一类事实，独立的反思引擎与质量门删除）、知识图谱常用操作（`/knowledge find / search / edges / orphans / forget` + 模型侧 `KnowledgeGraph` 工具，内置工具 19 → 20）、真实记忆库的只读体检与按问题检索的实测（见 TODO P55）；**按问题检索默认关**（2026-12-11，设置项 `related_memory_retrieval`，pty S29 显式打开、新增 S70）；**逻辑闭环审查**（2026-12-11，五路独立审查 + 真模型核对，TODO P58）：保留块不再把上一版摘要当"用户原话"、旧事实段不再每次压缩被整段丢掉、推翻清单在启动时的第一次补提里是空的（真模型跑出来的）、子代理取消不计失败、任务健康规则按窗口算、监控按事故计数并在 /clear 归零、健康检查读到的上下文水位晚一个提示符、MemorySearch 的短提问与英文整词、向量索引随嵌入算法重建、规矩取句按 150 条真实输入校准（收 6 条全对）、`-p` 也有记忆 / 图谱快照；第二轮专审修复本身：回合中不再重建记忆快照（会释放工具线程正在读的内存）、`MemorySearch` 分词的越界下标、否定翻转的"学到的日期"真的写进库、重发失败不重复记账、关键词兜底对用户原话只查形状；**入库前过滤**（2026-12-11，`memory/worth.zig`：助手套话 / 进度旁白 / 说了一半的不进库、不建向量，TODO P57）；**三处只存不读的接上读**（2026-12-11，TODO P58）：工作记忆 = 本会话用户立的规矩（派子代理时进系统提示、压缩后进保留块；pty S71）、模型侧 `MemorySearch` 工具 + 人侧 `/memory search` 按关键词查块外记忆（向量索引有了读路径；pty S72）、事件环 → 退出存档尾部的会话信号（只收异常计数，给教训提取当线索；pty S73）；**运行时监控接上用**（5 条规则喂上真数据，/context 如实标未启用的规则，后台线程的死代码删除）；**功能审查修复批（2026-12-15，15 项，TODO P61）**：WebFetch 的域名解析修好（自 2026-11-19 加 SSRF 闸起对所有正常域名都不可用）、Grep 不再走代码索引（只索引过读过的文件、其余命中静默漏掉）、工具跑完后 Esc 撤回整回合（此前删掉的是工具结果、留下悬空调用，重发即 400）、压缩切点不拆散工具调用与结果、裸 `git` 不再崩溃、子代理每次派发现读模型 / Key / 规则、`ScheduleWakeup` 真的等到点、MCP 调用带超时与 Esc 取消并自动重连、配置分层各归各层（项目配置不再被写进全局文件；三层规则与钩子合并）、后台任务大输出不丢日志也不被 SIGPIPE 杀死、权限判定按词不按子串（`git add` / `npm run format` / `> /dev/null` 不再被当破坏性）、auto 模式破坏性命令两步确认、`/rewind` 按批次列点且文件与对话同步、被截断的工具调用不再当空参数执行、FileRead 分页读不受 1 MiB 上限约束、Grep 的 `-` 开头搜索词与报错如实、mcp.json 支持 `args` / `env` / `headers` / `timeout_ms`、`/run` 起的工具 Esc 可中断（此前主线程同步执行、不读键盘）
> **v0.9.8（main 领先，未发版）— 三档收口批（2026-12-15，TODO P62）**：Ollama 工具调用的 id 进程内唯一（第二轮起工具结果不再张冠李戴）、请求带 `num_ctx`、非流式路径解 gzip、`stream` 显式写（此前 `-p` / 子代理 / 提取 / 分类器在 Ollama 下从未通过）、`done` 行上的 `tool_calls` 读得到（此前流式下工具调用从未执行）、首字节 180s 下限、没工具能力的模型不带 tools（此前 400）；网关 408/502/503/504 走 2/4/8s 自动重试；按 `a` 对破坏性命令只放行精确的这一条且提示行写明规则；记忆：别的窗口已入库的 `.reply` 不再计振、向量重建整张写完才标记并对缺向量的行兜底补建、同步提取档被弃线程在跑时不刷新已有事实清单；**图片输入（2026-12-16，TODO P63）**：`@图片` / Ctrl+V 粘贴剪贴板 / 终端粘图片文件路径（Herdr、拖拽；此前报 Unknown command）/ FileRead 读图四个入口；占位 `[Image #N]`；macOS 读剪贴板改 JXA 写文件（大图 5 s → 1 s 内），预处理成长边 1568 的 JPEG，Claude / OpenAI 兼容 / Ollama 三种线格式，模型能力三态判定 + 网关 400 去图重发，存档往返；对 GLM-5.4 真机验过三个入口；**启动崩溃修复 + 第三轮收口（2026-12-16）**：配了 stdio MCP 服务器的 ziv 自 0.9.7 起起不来（defer 写在 else 块里，argv 提前释放）；Esc 撤回收回 Ctrl+V 的图、占位删了图就不附、Linux/Windows 剪贴板（未真机验）；中断回合的耗时汇总行与 turn(aborted) 日志真的出来；ToolSearch 搜运行时注册表（含 mcp__*）不区分大小写；FileWrite / FileEdit 原子写且保留权限位；符号链接的技能目录 / 规则文件能扫到**；**压前预警（2026-12-17）**：提示符占用百分比 ≥80% 标红（压缩梯子 75% 起压，此前压前没有界面征兆；pty S97）；自动压缩路径整体复核无大隐患，三处过期注释对齐；**退出乱码第二轮 + 排版留缝（2026-12-17）**：双击 Ctrl-C / Ctrl-D 退出此前不经过「退出归还终端」那一步（它只是 `repl.run` 的最后一行，两处提前 `return` 绕过了它，只靠无沉降的兜底 defer）——现在挂成 defer，三条退出路径同一套流程；沉降改「等安静」、restore 之后起线程清队列到进程退出，终端处理弹协议慢于沉降窗口时到达的 CSI-u 按键不再漏给 shell（Herdr 里退出后提示符上的 `9;5u9;5u`；pty S98；按键晚于进程退出仍属终端侧窗口）；流式正文折行右边留 1 列、markdown 表格左边留 1 列缩进，不再抵死边框（pty S99）；**四路审查修复批（2026-12-20，TODO P64）**：权限规则匹配认命令替换——`git status $(rm …)` 不再被学习来的 `git status*` 放行（allow 一律回落确认），deny / ask 对 `$(…)` / 反引号 / `<(…)` 的替换体再匹配一层（deny `rm *` 命中 `echo $(rm -rf ~/x)`），`a` 不为替换形态合成规则；裸 `env` 移出 Bash 只读白名单（免确认 dump 环境含密钥）、`find` 黑名单补 `-fls`（GNU 的写文件原语，Linux 上此前 plan 模式也能写）；MCP stdio 掉线自动重连不再用已释放的 argv 起进程（深拷）；网关 usage 报负数 / 溢出值不再 panic（统一钳制）；工具调用参数是**完整但非法 JSON**（尾逗号等，非截断）时不再误入预算恢复梯子白烧 token——按错误类型判别（截断必在输入尽头失败），作废并打一行提示；回合中排队的超长消息截断对齐 UTF-8 边界并明示「已截断」（此前可能切在汉字中间把非法 UTF-8 发给网关）；`/rewind` 恢复改原子写且保留权限位；MemoryForget 删除前把整行记进 `.ziv/memory.db-forget.log`（误删可按 id 手工恢复）；多窗口：pending 落盘的 tmp 名带 pid、提取尝试标记每 60s 续租（慢提取不再被另一窗口判过期而重复提取 / 互踩）、存档 stem 先 O_EXCL 原子占位再写（同毫秒双窗口退出不再互相覆盖存档）；hooks 的 stdin 大载荷写不再卡死工具线程（挪独立线程，超时强杀恢复生效）；Claude / Ollama 流式补「HTTP 200 + 零数据 = 网关丢弃」判定（与 openai 同入自动重试）；SSE 多 `data:` 行按规范拼接（此前泄漏且只剩最后一行）；兼容网关重发完整工具名不再拼成 `FileReadFileRead`；API 错误后提示符下 Esc 撤回连历史一起撤（重发不再重复提问）；带图请求 400 去图重发不再留空 content 消息；两层记忆库迁移失败先重试一次再弃用（并发启动不再整会话静默禁用记忆）；

---

**目录**：[1 环境要求](#1-环境要求) · [2 构建与运行](#2-构建与运行) · [3 CLI 使用](#3-cli-使用) · [4 架构总览](#4-架构总览) · [5 核心能力](#5-核心能力) · [6 配置说明](#6-配置说明) · [7 项目结构](#7-项目结构) · [8 当前状态](#8-当前状态与待完成项) · [9 使用前须知](#9-使用前须知) · [10 Windows 支持](#10-windows-支持2026-11-12beta)

## 1. 环境要求

| 依赖 | 版本 | 说明 |
|------|------|------|
| Zig | 0.17.0 | 编译器 |
| SQLite3 | amalgamation | 已内置于 `deps/sqlite3/`（含 sqlite-vec） |
| C 编译器 | clang/gcc | SQLite / sqlite-vec / tree-sitter C 编译 |
| ripgrep (可选) | 系统 | Grep 工具优先使用 rg，不可用时回退到内置搜索 |

（2026-12-09 对账：此前本表还有一行「OpenSSL | 系统 | HTTPS 请求」——源码与 build.zig 里没有 openssl 或 Security.framework 的引用，HTTPS 走 Zig 标准库的 `std.http.Client`，不需要系统 OpenSSL。）

## 2. 构建与运行

```bash
cd agent/

# 构建
zig build

# 运行
zig build run

# 运行测试
zig build test

# 安装到 zig-out/bin/
zig build install
```

### 2.1 打包发布（release.sh）

**日常发布 SOP（三步）**：

```bash
# ① 改版本号 —— 只改一处：版本单一事实源
#    （启动 banner、/version、--version、MCP clientInfo、release.sh 全部读它）
vim src/util/version.zig   # pub const version = "0.9.6";

# ② 构建 + 安装包打包（唯一入口，产物见下方表格）
./release.sh

# ③ 安装升级（本机）或分发（别的机器）
./dist/ziv-vX.Y.Z/install.sh                    # 本机升级，原子覆盖
scp -r dist/ziv-vX.Y.Z user@server:             # 分发后在目标机 ./install.sh
```

也可以显式传版本号 `./release.sh 0.9.6`，但**传参不构成 bump**——必须先改 `src/util/version.zig`，传参与源码不符会被拒绝。

**版本防呆**：脚本从 `src/util/version.zig` 抽取版本；显式传参必须与源码一致，否则拒绝构建：

```
✗ version mismatch: src/util/version.zig='0.9.0' arg='0.9.1'
  bump src/util/version.zig, then rerun (or omit the argument)
```

脚本流程：
1. `rm -rf dist` —— 先清空整个 dist/（旧版本目录会被删除；dist/ 不进 git，对 git 状态无影响）
2. 并行交叉编译 5 个 target（`zig build -Doptimize=ReleaseFast -Dstrip=true -Dtarget=...`，各 target 独立 `--prefix`）→ 裸二进制；macOS 上顺带把 `zig-out/bin/ziv` 刷成本机 ReleaseFast 版（2026-12-17：此前发版后本地装的还是旧 debug 版；非 macOS 不刷——Linux 发的是 musl 交叉包）
3. 4 个 posix target 各打 `tar.gz`（CLI 工具标准发布形态）；Windows 打 `.zip`（内含 `install.ps1`，资源管理器原生形态）
4. `lipo` 合并 arm64+x86_64 → `pkgbuild` 出 macOS 安装包；构建机有 `dpkg-deb` 则再出 2 个 `.deb`
5. 生成离线安装器 `install.sh`（posix）/ `install.ps1`（Windows）+ 覆盖全部产物的 `SHA256SUMS.txt`

| 产物 | 形态 | 说明 |
|------|------|------|
| `ziv-<target>` ×5 | 裸二进制 | aarch64/x86_64 × macOS/linux-musl + x86_64-windows-gnu（`ziv.exe`）（Linux 版为静态 ELF，无运行时依赖），scp + chmod 直接执行 |
| `ziv-$V-<target>.tar.gz` ×4 | tar.gz | 解压即用，等同裸二进制（Windows 不打 tar.gz） |
| `ziv-$V-x86_64-windows-gnu.zip` | zip | `ziv.exe` + `install.ps1`（用户级装到 `%LOCALAPPDATA%\Programs\ziv`，见 §10） |
| `ziv-$V-macos.pkg` | **macOS 安装包** | universal（arm64+x86_64 合一），安装到 `/usr/local/bin/ziv`，收据入 `/var/db/receipts`，可用 `pkgutil` 卸载 |
| `ziv_$V-1_amd64.deb` / `ziv_$V-1_arm64.deb` | **Linux 安装包** | 静态无依赖；需构建机装有 `dpkg-deb`（`brew install dpkg`），缺失时自动跳过 |
| `install.sh` | 离线安装器 | 自动识别平台，从本目录选对应二进制装到 `<prefix>/bin`（默认 /usr/local，无写权限自动回退 ~/.local）；`uninstall` 子命令可卸载；tmp+mv 原子替换，旧版运行中也可安全覆盖升级 |
| `SHA256SUMS.txt` | 校验和 | 覆盖目录内全部产物（`shasum -c SHA256SUMS.txt` 验证） |

注意：
- 脚本每次运行先 `rm -rf dist`，只保留**最新一个版本**的产物目录；要保留历史版本需自行归档（如 `mv dist/ziv-vX.Y.Z ~/releases/`）
- 各 target 用独立 `--prefix` 安装，交叉产物不会互相覆盖；macOS 上发版会把 `zig-out/bin/ziv` 刷成本机 ReleaseFast 版（不是交叉产物），本地 `zig build` 一下即回到开发版——分发请用 dist/ 内对应平台的文件
- 脚本依赖 `rg`（提取版本号）、`shasum`；`lipo`/`pkgbuild` 为 macOS 原生自带；`dpkg-deb` 可选
- `.pkg` 未签名公证（需 Apple 开发者账号）：首次安装如被 Gatekeeper 拦，右键→打开，或 `xattr -d com.apple.quarantine ziv-*.pkg`

### 2.2 命令行用法

产物为单文件可执行，免安装；配置读取与开发版完全一致（`~/.config/ziv/settings.json` + 项目锚点 `.ziv/`，见 2.3）。

```bash
ziv                 # 交互式 REPL（默认）
ziv -p "prompt"     # 非交互一发模式（M7）：跑一个完整 agent 回合，
                    #   打印结果退出——CI/脚本的门票
echo "hi" | ziv -p  # prompt 省略或为空 → 读 stdin 到 EOF（上限 4 MiB）
ziv --version       # 或 -V：打印版本退出
ziv --help          # 或 -h：打印用法退出
```

`-p` 模式的输出纪律：**回答走 stdout，诊断走 stderr**——`ziv -p "..." | jq` 永远不会把错误碎语混进管道流。子代理、hooks、权限规则在 `-p` 下同样生效（无头纪律：ask 级操作直接拒绝，不会卡在交互确认上）。非零退出码表示回合失败，脚本可用 `$?` 判定。

版本号唯一来源是 `src/util/version.zig`（启动 banner、REPL `/version`、`--version`、release.sh 同读一处）。

四种安装方式按需选：

```bash
cd agent/dist/ziv-v0.9.6

# 方式一：离线安装脚本（自动识别平台；默认 /usr/local，无写权限自动回退 ~/.local）
./install.sh
./install.sh uninstall     # 卸载二进制（配置与 .ziv/ 数据保留，按需手动删）

# 方式二：macOS 安装包（universal，装到 /usr/local/bin/ziv）
sudo installer -pkg ziv-0.9.6-macos.pkg -target /        # 或双击安装
sudo pkgutil --forget com.ziv.ziv                        # 卸载登记（另需 sudo rm /usr/local/bin/ziv）

# 方式三：Linux .deb（卸载：sudo dpkg -r ziv）
sudo dpkg -i ziv_0.9.6-1_amd64.deb

# 方式四：tar.gz / 裸二进制，解压即用
tar xzf ziv-0.9.6-aarch64-macos.tar.gz && ./ziv-aarch64-macos
```

- 传输后确认执行位（`chmod +x`）；Linux musl 版为静态链接，目标机无需安装任何运行时
- macOS：经浏览器/聊天工具下载的文件带 quarantine 属性会被 Gatekeeper 拦截，执行 `xattr -d com.apple.quarantine ziv-aarch64-macos` 解除；scp/rsync 传输一般不触发
- **升级二进制后需退出并重启 ziv 会话**（运行中的旧会话仍执行旧二进制）

### 2.3 运行时数据落点（项目根锚定）

**v0.9.0 起锚定规则**：从启动目录（cwd）**逐级向上**（含自身）找第一个已存在的 `.ziv/` 目录作为存储锚点——在项目子目录里启动 ziv，记忆/会话/索引/检查点与项目根**共享同一份**；子目录自建 `.ziv/` 则就近锚定（本地覆盖）；到根都没有则锚在 cwd（历史行为）。锚点继承了上级目录时启动有提示。符号链接经 realpath 归一，不分裂。

| 路径（相对锚点根） | 内容 |
|------|------|
| `.ziv/memory.db` | SQLite 情景记忆库（含 -shm/-wal，跨会话；v0.9.0 起内嵌 sqlite-vec 做向量索引——读它的只有 `/memory search` 的"相近"栏，**查重是 `fact_dedup` 的词面规则**；此前文档写"语义去重"对应的是从未接入生产路径的 `isSemanticDup`，2026-12-29 已删）。**项目层**：只在本项目注入 |
| `~/.local/share/ziv/memory.db` | **用户层**记忆库（2026-11-27 续批，不在锚点下）：模型判为 `user_preference` 的事实写在这里，所有项目一起注入。位置随 `$XDG_DATA_HOME`；没有 HOME 或目录不可写时自动没有这一层，一切照旧只写项目层 |
| `.ziv/sessions.db` | 会话库（v0.8.0 起，/resume 恢复用，含未正常退出标记） |
| `.ziv/index.db` | 代码索引（FTS5，v0.8.0 起；/stats 的 Code context 指标来自此） |
| `.ziv/checkpoints/` | 文件快照（/rewind 回滚用，首次文件编辑时创建） |
| `.ziv/traces/*.jsonl` | 回合决策链遥测（默认开，`ZIV_TRACE=0` 关闭，`/trace` 直读；**保留最近 500 份**≈1-2MB，启动与每回合写入后自动逐出最老——T1 无界增长收口） |
| `.ziv/tasks/<id>.log` | 后台任务输出全文（Bash `run_in_background:true` 启动的命令；挂在**项目根锚点**下——子目录会话的日志也落在根目录的 `.ziv/`，2026-12-13 起） |
| `.ziv/skills/<名>/SKILL.md` | 项目级 Skill（覆盖同名全局 Skill） |
| `.ziv/plan.md` | /plan 计划文件 |
| `.ziv/input_history` | 输入历史（最近 500 条，跨会话 ↑ 召回） |
| `.ziv/settings.json` / `settings.local.json` | 项目级配置（优先级高于用户级） |
| stderr | 结构化运行日志（`./ziv 2>ziv.log` 落盘） |

## 3. CLI 使用

启动后进入交互式 REPL：

```
╔══════════════════════════════════════╗
║  Ziv - v0.9.6 | (Self-learning)      ║
║  π 圆融 · e 增长 · φ 浓缩             ║
╚══════════════════════════════════════╝
  π   = 3.1415926536
  e   = 2.7182818285
  φ   = 0.6180339887

  cwd: ~/projects/xxx        ← 当前工作目录（~ 压缩，数据锚点见 2.3）
```

启动自检（编译进二进制的全量单元测试）**成功时静默**，失败才红字提示。启动时自动执行：上次会话存档的记忆转录转后台 LLM 提取（有存档时，落盘后在提示符循环入库）、MCP 自动连接（配置过的服务器握手 + 工具桥接，`mcp_autostart` 可关）、崩溃会话检测（上次未正常退出时提示 /resume）。**记忆注入不在启动时做**——推迟到第一条消息，以这条消息为排序锚点（2026-11-27，见 5.8）。

### 多行输入（Claude Code 风格）

**Enter 提交；以下按键插入换行**：

| 按键 | 说明 |
|------|------|
| Shift+Enter / Ctrl+Enter | **开箱即用**（kitty 键盘终端）：ziv 启动时自动启用 kitty 键盘协议（`CSI >1u`），终端把修饰回车编码为 `CSI 13;2u`/`13;5u`，退出时自动恢复；Esc 编码为 `CSI 27u`、**Ctrl+字母** 编码为 `CSI <码点>;5u`——ziv 均映射回传统控制码，所有 Ctrl 快捷键在协议终端下行为不变 |
| `\` + Enter | 行尾反斜杠续行（回车前删掉 `\` 并换行）——所有终端可用 |
| Ctrl+J | 字面换行符 |
| Option/Alt + Enter | 发送 `ESC+CR` 的终端（macOS Terminal 等） |
| **粘贴多行文本** | 自动走 bracketed paste：整段作为**一条**输入（不会被逐行执行），CRLF/CR 归一为 LF；**超过 3 行或 512 字节的大段自动折叠**（2026-12-09 对账更正：此前写作 8 行 / 1 KiB；`util/lineinput.zig:361-362` 的 `PASTE_FOLD_LINES=3` / `PASTE_FOLD_BYTES=512`）为一枚青色 pill（`[📄 粘贴 · N 行 · B]`），pill 前后可继续打字，退格一次整枚删除，回车提交时自动展开，模型收到完整原文（同一提示下最多 4 枚 pill，超出按原文粘贴） |

多行缓冲的编辑体验：**整个缓冲区全文可见**——每条逻辑行都渲染出来，超宽行按显示宽度**软折行**（宽字符不跨行拆分，utf8proc 判宽，歧义宽度字符整类 bug 已根治）；内容超出 16 行的窗口预算时，显示以光标为中心的窗口，上下边缘灰色 `↟ +N 行` / `↡ +N 行` 提示被折叠的行数。↑/↓ 在多行缓冲的行间移动（首行↑/末行↓仍走历史）；超过 4 KiB 的粘贴自动扩容（上限 1 MiB）。多行输入一律作为消息发给模型（不会被当作斜杠命令）；多行内容仅本会话内 ↑ 召回，不写入跨会话历史文件。

**行编辑快捷键（Emacs 系）**：`Ctrl+A`/`Ctrl+E` 行首/行尾 · `Ctrl+B`/`Ctrl+F` 左/右一字符 · `Ctrl+W` 删前一个词 · `Ctrl+U` 删到行首 · `Ctrl+K` 删到行尾 · `Ctrl+H` 退格 · `Ctrl+D` 空行=退出、非空=向后删。

**Ctrl+R 历史搜索**：按 `Ctrl+R` 进入反向搜索，输入关键词实时匹配（不区分大小写，覆盖会话内全部历史含多行）；再按 `Ctrl+R` 翻更早匹配；`Enter` 选中并发送；`Esc` 保留当前内容退出搜索；无匹配显示红色 `(failing)`。

**Ctrl+V 粘贴图片**（2026-12-16）：截图后在提示符下按 `Ctrl+V`（回合中也行），读系统剪贴板里的图——编辑器里插一个 `[Image #1]` 占位，随下一条消息发给模型；提示符下打一行 `[Image] 剪贴板 W×H → JPEG N KB`。剪贴板里没有图 / 当前模型不支持图片时打一行说明、什么都不插。终端的粘贴事件只传文本，所以图要靠这个键主动读：macOS 走系统自带的 osascript；Linux 按会话选 `wl-paste`（Wayland）或 `xclip`（X11，两者都要自己装），没装 / 没有图形会话会分开提示；Windows 走 PowerShell 的 `Get-Clipboard`。**Linux / Windows 的分支没有真机验过**（只有 macOS 实跑）。Herdr / iTerm2 / Terminal.app 里直接 Cmd+V、或把图片文件拖进终端，终端粘进来的是文件路径——ziv 认出来同样换成 `[Image #N]`（2026-12-16）。Esc 撤回带图的提问时，Ctrl+V 粘的图和终端粘进来的图片文件都会收回来、重发自动重新附上；把 `[Image #N]` 占位删掉再发就不附那张图。详见下文「图片输入」。

**Shift+Enter 一键配置**：`/terminal-setup` 按当前终端（iTerm2 / VS Code / WezTerm / 其他）打印对应配置步骤。

**发送的消息**以粗体品红定格在对话记录中；↑↓ 翻输入历史时回溯行同样品红。历史**跨会话持久化**于 `.ziv/input_history`。**Ctrl-C**：单击清行（防误触），**1 秒内快速连按两次**优雅退出；**Ctrl-Z** 挂起照常可用（挂起前弹掉键盘协议、恢复终端，`fg` 回来后重新推上——2026-12-10 起；此前协议留在终端里，挂起期间 shell 里按 Ctrl 键是一串 `9;5u` 乱码）。

### TUI v2：常驻输入区与模态（v0.9.1）

屏幕由三态状态机统一仲裁（`docs/tui-architecture.md`）：

- **IDLE**：region 武装，**输入区常驻屏幕底部**（不再与输出混流），上方一行 hint（当前模式/模型提示）
- **TURN**：回合进行中，同一输入块保持 pinned 底部、全程可编辑（见下节），meta 行变为状态行（当前工具/子代理进度）。**状态行首字符是 spinner 帧**（2026-12-09，流式 ~100ms/工具期 500ms 随既有节拍轮换）——计时数字在走但文字不动，视觉上像卡死；转动的帧是"活着"的直接证据。**退避等待也走状态行**（2026-12-09）：429/超时自动重试与 TTFT 重试的等待期显示 `⠹ <原因> · 剩余 Ns/Ms · Esc 取消`，此前最长 60s 的账户并发等待整屏静止；自动提炼压缩期间状态行声明 `⏳ 提炼压缩中（长历史可能数十秒）`。**时长显示统一分级**（2026-12-06）：< 1 s 报毫秒 `101ms`，< 1 分钟 `4.6s`，之上 `3min 05s`，≥ 1 小时 `1h 20min 30s`；回合结束的冻结行 `✓ 完成 · in … → out … · LLM N次 … · 工具 N个 … · 总 … · 思考 N`（思考 token 为 0 时省略；`/trace`、`/stats`、`/bg`、反思行同口径）
- **MODAL**：菜单/面板（/config、/resume、/bg、模型选择器…）打开时 region 解除、菜单流内自绘；**退出必经统一收口**——清残留（流位置以下 `\x1b[J`），region **维持解除**、由下一次 readLine 进入时重建并规范重画输入块（2026-12-09 对账更正：此前写作「退出时重 arm region」，自 2026-11-13 起不再如此——重 arm 会把调用方随后的业务写打进输入区，见 docs/tui-architecture.md）。菜单退出后不再有字符残留/输入被吞

工具调用在对话记录中呈现**统一工具头** `⏺ Name(args)`（/run 与 agent 回合同一格式）；工具输出暗色显示，**Ctrl+O 循环切换显示档**（2026-12-09 起三态，**默认 key**）：**key** 关键链路（工具体 0 行只留隐藏标记、长参数调用头收成单行摘要、diff 不展开；≤3 行的状态类小输出与报错结果照常显示）→ **brief** 前 3 行 + `… +N 行` 折叠提示 → **full** 完整过程（≤50 行 + 8 KiB，超出打截断标记）。切档即写盘（settings `tool_output_display`，重启不回落；热重载即时生效；`/config` 有同名项），提示符下与回合中都可按；**离开 key 档时会回溯展开**（2026-12-09 一期）：key 档期间被藏起来、还没展开过的输出，按新档位当场补打最近 3 条（每条一行「↳ 展开 /last N：工具名」+ 完整体；回合中按或回合结束后在提示符下按都行，每条只展开一次）——不必再绕 `/last`；错误结果与 `/run` 不受 key 档压制（至少 brief，报错永远可见）。**Ctrl+T 互切输出风格** default/concise（同 `/style`，同样两处可按，切换反馈行即时打印）。完整输出用 `/last` 回看。表格渲染用实心制表线（`┌─┬─┐` 全框），歧义宽度字符（em dash 等）按窄列对齐不劈叉。

**语法高亮**（2026-11-11）：代码区域按 token 着色——diff 预览的 +/- 行内容、FileRead 的源码输出走 **One Dark 色板**（关键字紫 / 字符串绿 / 注释灰 / 数字橙 / 函数名蓝 / 类型黄），token 化复用编辑校验的 tree-sitter 六语法（py/js/ts/tsx/java/zig，零新依赖）。diff 的 +/- 前缀保留语义红绿。非 TTY（管道）与 `NO_COLOR` 自动降级纯文本；`/last` 回看暂不高亮。

### Esc / Ctrl-C 中断与撤回

- **生成期间按 Esc（或 Ctrl-C）**：立刻中断当前回复流，刚发出的消息**自动回到输入框**（可编辑后回车重发），期间你提前打的字也会接在后面（响应头已到、首段内容未到的窗口里同样生效——2026-12-06 修复：此前一个月这里显示成 `[API Error: ServerError]`，输入不撤回）
- **工具执行期间按 Esc（或 Ctrl-C）**：取消当前工具批次——正在跑的 Bash 由其看门狗**击杀整个进程组**（`timeout: 0` 无限命令也能解绑），尚未开始的调用直接短路跳过。取消后回合结束，取消/部分结果已按规范写入历史
- **生成期间 / 工具执行期间直接打字**：输入框**全程在线、全功能**——方向键、Home/End/Delete、Ctrl 编辑键、↑↓ 翻历史、Shift+Enter 换行，与提示符下完全同一套编辑器。**回车 = 排队**：排队的补充在下一个工具轮注入**本轮**对话，流结束后仍未消费的排队内容自动作为下一轮发送；多行粘贴仍算**一条**消息。**以 `/` 开头的排队行是命令，不进对话**，按类决定何时执行（2026-12-09 一期 + 2026-12-10 二期，此前一律等回合结束）。**即时类**（/help /version /stats /tools /context /trace /history /tasks /last /skills /terminal-setup——只读且只碰内存与文件）：工具还在跑就**立即执行**（工具在别的工作线程上，主线程空闲），回显标「↳ 命令排队 · 立即执行」。**只读类**（/knowledge /bg，以及 /memory 的无参 / list / search / show、/mcp 的无参 / list、/agents 的无参——读数据库或开菜单）与**设置类**（/config /mode /model /style /effort）在**下一个轮间安全点**执行——工具批次收尾后、下一次模型请求之前，回显分别标「↳ 命令排队 · 下一轮间隙执行 / 生效」；设置类对**本回合**就生效（`/mode plan` 之后的工具调用立刻按 plan 模式过权限门，`/model` 换的模型从下一轮请求起用）。**动会话的**（/clear /resume /undo /rewind /compact /plan /run /quit /skill 等）、白名单之外的子命令（/memory pin / forget / user / project、/mcp add / connect / install…、/agents init / sync / reload）与未知命令、技能名仍等**回合结束后**按敲入顺序执行；队列里排在前面的这类命令会挡住后面的命令（保持先后顺序），但普通消息照旧轮间注入。每条执行的命令在转写里留一行「↳ 立即执行 /xxx」或「↳ 轮间执行 /xxx」。模型正在生成时（流式阶段）不执行任何命令——即时类要等工具阶段，其余等轮间。分级表在 `util/slash_commands.zig` 的 `Midturn`（新命令默认 wait；`midturn_subs` 是子命令白名单）。**编辑键永远不会取消生成**——只有 Esc / Ctrl-C 会
- **工具跑完之后才按 Esc**（2026-12-15）：撤回的是**整个回合**——提问、这一回合的工具调用与结果、模型已经写出的内容一并离开对话，提问回到输入框；此前弹掉的是最后一条工具结果，留下没有结果的工具调用，重发会被严格的网关 400。回合中你追加过的消息（生成期排队注入的那些）会并回输入框（原提问在前）；已经执行过的操作不随撤回撤销——改过的文件用 `/rewind` 回滚，提示行会说明。排在提问前面、重发会再生成的随行帧（plan 模式契约、`@文件` 引用）一并撤掉，不会每重发一次多一份；后台任务通知保留
- **提交后 5 秒内在空输入框按 Esc**：同样把刚发的消息撤回到输入框（回答已飞快完成时兜底）
- 中断是干净的：已收到的部分不会写入对话历史

### 内置命令

| 命令 | 说明 |
|------|------|
| `/help`, `/h` | 显示帮助信息 |
| `/quit`, `/q`, `/exit` | 退出 Ziv（**大小写不敏感**）；等价退出：空行 Ctrl-D、提示符下 **1 秒内快速连按两次 Ctrl-C**——三者都走完整收尾（记忆收尾 + Goodbye；默认**零 LLM 等待**档：有模型可用时只把会话转录存档、下次启动后台做 LLM 提取；没有模型时走毫秒级的关键词提取（只存触发词所在的那一句）。实测退出 ~0.5s） |
| `/version` | 显示版本号 |
| `/terminal-setup` | Shift+Enter 换行的终端配置指引（kitty 协议终端已自动支持） |
| `/stats` | 会话统计：消息数/token 估算/操作数、代码上下文片段数、压缩次数与回收量、**前缀缓存命中率**（cached_tokens，网关支持时显示）、**TTFT**（首字节时间：均值 / 最近值 / 样本数，流式成功响应才计）、**Reasoning**（思考 token 与占输出的比例 + 当前强度档，网关报 reasoning_tokens 时显示）、模式/模型/能力档、总 token |
| `/tools` | 列出所有已注册工具（含安全属性） |
| `/run <ToolName> <json>` | 直接执行工具（走同一权限门 + hooks，不再绕过 Plan 模式）；工具在别的工作线程上跑，**Esc 可中断**（2026-12-15；此前只能等它自己结束） |
| `/style` | **输出风格开关**（v0.9.1）：`/style` 打开两档选择器（方向键 + Enter，当前档标 ●，Esc 取消——2026-12-10；管道里仍显示当前风格）；`/style concise` 切换简洁模式（结果优先：省略开场白/过程叙述/结尾复述）；`/style default` 切回。**Ctrl+T 快捷键两态互切**（提示符与回合中都可按）。写入 settings 并立即重建 system prompt，下一回合生效；也可在 `/config` 菜单选择 |
| **模型 & 配置** | |
| `/effort` | **推理强度选择菜单**（2026-12-06）：方向键选档，光标落在当前档（●），每档下方一行说明——不必记有哪些值。`/config` 里有同一入口 |
| `/effort <档位>` | 直设：`auto`（默认：首轮规划 high、工具轮 low、模型即将看到的工具结果里有报错时下一轮升回 high、plan 模式每轮都 high；子代理的续轮在即将看到的工具结果合计 ≥ 6 KiB 时也升 high——它的续轮里混着最终报告；每一轮实际发的档位记在 `ziv.log`（`subagent: round sent at high/low`）。2026-12-12 真模型实测一例（8 个文件 79 KB、求最大与总和）：升档触发，但最终报告落在再下一轮的 low 上，准确率与固定 low 相同、耗时 2.3 倍——阈值暂不调，样本 1 个（TODO P58）；主循环不受影响；思考过头时下一次请求带提醒——本回合还没改动时提醒先落地，已有改动落盘后提醒验证收尾，plan 模式提醒呈批计划；写文件的那一轮不算空转；普通续轮的单轮思考冲过 8,000 token 则当场中止这次生成、带提醒重发一次，规划轮不截）/ `max`（= 原行为，不发参数）/ `high` / `low`。写入 settings（`reasoning_effort`），下一回合生效；子代理在下一次 dispatch 时读当前档（会话中途换档即可生效），压缩摘要同源。判定只看即将发出的请求：失败重试不会把规划轮降成续轮，提醒跟着请求走。仅对支持 `reasoning_effort` 的模型起作用（GLM-5.2+），网关拒绝时自动去掉该参数重发并在本会话停用（提示一次；菜单标题会标注） |
| `/model`、`/models` | **交互式模型选择器**（方向键 + Enter；q 显示纯文本列表） |
| `/model <name>` | 切换到指定模型（如 `claude-sonnet-4-6`、`gpt-4o`、`llama3.2`，自定义名如 `glm-4.6` 可选后端接入） |
| `/mode [name]` | 权限模式切换（**已持久化**到 settings，重启不再回落）。v0.9.6 起支持带参直切：`/mode plan`、`/mode default`、`/mode auto`、`/mode accept_edits`、`/mode dont_ask`、`/mode bypass`（下划线/连字符等价、大小写不敏感；非法名列出合法值）；无参 `/mode` 打开**选择器**（六档、光标落在当前档、每档一行说明，Esc 取消零写入——2026-12-10，取代循环轮换：轮换要求恰好停在目标档，多按一次滑进 bypass）；管道 / 脚本里没有方向键，仍为循环轮换 |
| `/config` | 打开交互式配置菜单（中文，方向键导航，**改动自动保存**即时生效）。数值项（最大 tokens / 记忆预算 / 子代理并发 / 回合上限 / 上下文窗口）是**预设值菜单**——当前值标 ●，表外值选「自定义…」再输入（2026-12-10） |
| **对话管理** | |
| `/compact` | LLM 提炼压缩：摘要替换较早历史、**最近消息原样保留**（双侧保护）；压缩前先把旧段里的**用户原话逐字**收进保留块、再把助手发言里的决定/约束/路径提炼进关键事实段（都挂在 system 消息上，不随压缩走）；可带自由文本引导重点——`/compact 重点保留数据库迁移的决策` |
| `/compact phi` | φ 截断压缩：保留 system + 最近 61.8% 消息，无 LLM 调用 |
| `/clear` | 清空对话，重新开始（别名: `/reset`, `/new`；旧会话保留可 /resume 恢复）。保留规则/技能清单/计划块；记忆块摘掉、**下一条消息按新话题重新注入**；关键事实块与会话笔记清空 |
| `/context` | 上下文/token 用量（按当前模型窗口、与提示符百分比同口径）+ 自动压缩阈值 + **检测规则现场检查**（规则失败逐条列出并给建议动作，按「可自动/需确认」分级） |
| `/trace` | **上一回合逐步耗时**（直读 `.ziv/traces/*.jsonl`：流式/工具各阶段时长，超 80 步截断；LLM 步带 `in/out/cached` token 与 **ttft**，失败的调用——TTFT 超时、网关错误、退避重试——也各记一步 `error: …`） |
| `/undo` | 撤销上一轮对话 |
| `/history` | 显示操作历史记录 |
| `/rewind` | **双重回滚**：恢复文件 + 对话按精确索引截断回该时刻（`[0]` 回卷全部）；每个回滚点标注所属轮次的输入摘要，便于识别业务节点。**回滚点按工具批次列**（2026-12-15：同一轮里连续改的几个文件是一个点，回到那个点 = 这一批之前的文件状态 + 这一批之后的对话）；被拒绝的、报错没改成东西的编辑不列 |
| `/plan <目标>` | 计划文件：向 `.ziv/plan.md` 写入目标/步骤模板并**锚定到 system prompt**（勾选 `[x]` 后注入摘要自动同步）；`/plan` 查看当前计划，`/plan off` 停用 |
| `/resume [编号]` | **会话恢复**（v0.8.0）：交互选择最近 9 个会话（编号·时间·轮数·首句·未正常退出标记）或直接 `/resume 42`；恢复消息 + 模型 + 权限模式，继续对话即可。换会话前先对当前对话做记忆提取、清空会话笔记与关键事实块；之前对话的工具输出不再可被 ToolRecall 取回；下一条消息按恢复后的对话重新注入记忆 |
| **任务 & 后台** | |
| `/tasks` | 任务面板：模型用 TaskCreate 建的任务在此查看进度 |
| `/bg` | **后台任务面板**（v0.8.0）：`run_in_background:true` 启动的命令在此查看状态/耗时/输出预览（30 行帽，全文见 `.ziv/tasks/<id>.log`）与停止（杀整组）；非 TTY 环境降级纯文本列表 |
| `/last [N]` | **工具输出全文回看**（v0.8.0）：`/last` = 最近一条，`/last 3` = 第 3 近（对话流里的预览刻意截断，这是展开阀；环容量 8 条） |
| **记忆 & 自学习** | |
| `/memory` | 查看本会话注入的记忆条数与最近存储的记忆。子命令：`list [N]` / `search <text>` / `show <id>` / `pin <id>` / `unpin <id>` / `forget <id>` / `user <id>`（提到用户层，跨项目生效）/ `project <id>`（搬回项目层）。id 写前几位十六进制即可（至少 4 位）；两层有同 id 时在 id 前加层字母 `U` / `P`。交互终端里 `show` / `pin` / `unpin` / `forget` / `user` / `project` **不带 id** 时列出最近 30 条供方向键选择（2026-12-10） |
| `/research <topic>` | 网络自主研究：φ 生成多组查询并发搜索、精选方案并给出 ★ 推荐 |
| `/diagnose <concern>` | 自诊断：对薄弱回答建立决策链（live 埋点优先），定位低于 φ 置信度的环节并给建议 |
| `/knowledge` | 知识图谱：概况（实体 / 关系数、体检、最近实体）；子命令 `find <实体>`（它连着什么）· `search <片段>` · `edges [N]` · `orphans` · `forget <实体>`（删节点，见 §5.8） |
| **MCP & Skill** | |
| `/skills` | 列出已安装 Skill + 未加载原因（详见 5.14） |
| `/skill <sub>` | Skill 管理：new / show / remove / **reload 热重扫**（详见 5.14） |
| `/agents <sub>` | **项目规则管理**（ziv.md 单一源）：状态 / init（整合 AGENTS.md、CLAUDE.md 生成）/ sync（刷新外来内容区，专属节不动）/ reload（重读注入）——详见下文「项目规则」节 |
| `/mcp <sub>` | MCP 服务器管理：install / add / connect / disconnect / list / remove（详见 5.13）。交互终端里 `remove` / `connect` / `disconnect` 不带服务器名时从已配置的服务器里选（标明连接状态，2026-12-10）；不带参数仍是列表 |

输入框中斜杠命令实时着色：已知命令青色、未知暗灰；打错命令给出 Did-you-mean 提示。

**命令补全面板**（2026-11-13，Claude Code 契约）：输入 `/` 即在输入行下方弹出过滤面板（命令 + 参数形状 + 一行说明，含动态 skill）。继续打字实时过滤（精确名 > 别名 > 前缀 > 描述子串）；**↑↓ 移动选中**（环绕，多项时接管历史键）、**Tab 采纳不发送**（无参命令填 `/name`，带参命令填 `/name ` 并在状态行显示参数提示）、**Enter 选中即执行**、**Esc 关闭**（同输入不重弹，Tab 可重新唤起）。命令目录单一源在 `src/util/slash_commands.zig`（`/help` 的命令清单也由它渲染）。

### 非交互一发模式（`ziv -p`）

CI/脚本的门票（v0.9.0 M7）：

```bash
# 单发提问，答案打印到 stdout
ziv -p "总结 src/main.zig 的入口逻辑"

# 管道输入
git diff | ziv -p "审查这个 diff，只报正确性问题"

# 退出码判定
ziv -p "..." || echo "回合失败"
```

- 完整 agent 回合（工具调用、压缩、hooks 全部生效），跑完即退
- 无头纪律：需要人工确认（ask 级）的操作直接拒绝而不是挂死
- 子代理可用（同 REPL 的 agent 工具语义）
- stdout 只有回答；诊断/警告全走 stderr

> **`-p` 改文件不留快照**：`ziv -p` 走的是子代理的执行路径，它改过的文件没有检查点，交互会话里的 `/rewind` 回滚不了，也不进操作日志（`ToolRecall` 取不回）。脚本里用 `-p` 做写操作时请靠 git 兜底。

### `agent` 并行子代理

子代理派发是注册给模型的动态工具，**默认开启**（`ZIV_AGENT_TOOL=0` 关闭），由 LLM 在对话中自主调用，也可 `/run agent {...}` 手动触发：

```json
{
  "tasks": ["审查 src/llm 的错误处理", "列出未加锁的全局变量"],
  "tools": ["FileRead", "Grep"],          // 可选：工具白名单（只收窄）
  "fork": true,                            // 可选：继承最近对话尾部 ~16K tokens
  "write": true,                           // 可选：全能力模式（默认 false 只读）
  "max_turns": 16                          // 可选：每个子代理回合上限 1-16（默认上限 2026-11-15 由 10 提至 16——委派编码任务在 10 轮内经常做不完）
}
```

- **容量**：1-10 个子代理并行（`subagent_concurrency` 控制并发 worker，默认 4，clamp 1..10；`/config` 菜单可改）；dispatch 超过 10 条任务**可见化报错**而非静默丢弃
- **只读默认 / 全能力**：默认只读（研究/验证 fan-out）；`write:true`：auto / default 模式下**先问你一次**（2026-12-14 起；此前是恒被拒），批准后这一次派发**只放行文件读写**——命令行、MCP 等其它需要确认的操作仍然拒绝（用户只为"改文件"点的头，不顺带放大到别的工具）；accept_edits / bypass 直接放行。**子代理改过的文件不留快照，`/rewind` 回滚不了**——写型 dispatch 的结果第一行会提示，需要回退请用 git。写型 dispatch 恒串行
- **进度可见**（v0.9.1）：dispatch 期间状态行实时显示各 agent 状态
- **每次派发现读配置**（2026-12-15）：模型、后端、API Key、网关地址、权限规则、输出预算都在派发那一刻从当前设置读——会话中途 `/model` 换模型、`/config` 改 Key、按 `a` 学到的规则、调大的 `max_tokens`，下一次派发就生效（此前是启动时定格的一份副本：换过模型后子代理仍打旧后端、模型名还被截短）
- **只读子代理遵守你的 deny / ask 规则**（2026-12-15）：此前它用的是一张空规则表，你禁止读 `.env`、禁止 WebFetch 的 deny 规则对它一概不生效。**会话的宽放档不继承**（bypass / accept_edits / auto 会话里，只读派发仍按 default 走）；你的 allow 规则照常生效（显式授权跟档位是两回事）——没被 allow 覆盖的非只读操作直接拒绝（子代理没有人可问）。**`tools` 白名单在执行时也校验**：模型报出名单外的工具一律拒绝
- **Esc / Ctrl-C 取消**：未开始的 job 直接跳过，**进行中的子代理每一轮、每个工具调用前都看取消标志，在飞的 LLM 请求由看护狗在 250ms 内击杀 socket**（2026-12-15 起对已开跑的子代理同样生效——此前只有没轮到的会停）；取消结果折叠为 `(canceled by user)` 不计失败
- **输出预算与主会话同源**：子代理每轮输出预算跟随 `settings.max_tokens`（默认 16384）——思考型模型的思考 token 计入输出预算，固定小值会"想完就没字"
- **预算被思考吃光时的恢复**（2026-12-11）：一轮输出顶到上限、又没有可用的产出（没有工具调用，正文为空或只剩几个 token）时——
  - 主循环：auto 档先**降 low、预算不变**重发一次（带提醒；思考型模型在 low 下通常不再长想），仍不行再一级级加预算（每级翻倍，上限 32768）；固定档不动档位（那是你显式选的），只加预算、不带提醒。重试都失败会明说「模型仍把输出预算花在思考上」并给出出路；固定档且预算已是上限（梯子走不了）也会明说「这次回答不可用」，不再一声不吭。
  - **回答是关掉思考后重试得到的，会有一行提示**（2026-12-11 真模型实测：「9.11 和 9.9 哪个大」在 low 下答成 9.11 大，正常思考时答对）——需要推理的问题可能答错，可以 `/effort high` 重问或调大 `max_tokens`。
  - 重发所带的提醒分两种：续轮是「别再调研、落地 / 验证 / 呈批」那几句；**规划轮**（本回合还没有助手消息，比如一个纯提问）只要求「直接作答，不要再展开长篇推理」——此前规划轮也套「现在就落地一个最小改动」，纯提问的回合被催着去改代码。
  - 子代理与 `-p`：auto 档降 low 同预算重发一次；**本来就是 low 的续轮、或固定档**，把预算翻倍重发一次（上限 32768）；重发后仍被吃光就明确报「没有可用回答」（`-p` 退出码 1），不再把只剩几个 token 的正文（「状态」）当成回答交回去。
  - 此前的判定只认「0 个内容块」：真实会话里思考 16,382 + 正文 2 个 token（「状态」）的响应被当成正常回答收下——等三分钟只看到一个词。
- **禁入工具**（8 个，`agent/subagent.zig` 的 `deny_tools`）：AskUserQuestion（交互提问）、BgTask（全局后台任务管理）、agent（防递归 fan-out）、plan_approve（出环门只属于主会话）、ScheduleWakeup（定时唤醒只属于主会话）、ToolRecall（读的是主会话操作日志）、SessionNotes（主会话便签，并发写会互相覆盖）、MemoryForget（子代理既不注入记忆、也看不到用户说过什么，让它删记忆等于蒙着眼删）。**任务表对子代理开放**（2026-12-30，P67）：TaskList / TaskGet / TaskUpdate 默认可见——子代理看的是父代理的共享任务表，TaskUpdate 把分到的子任务标完成（它是写操作：只读派发里照旧被权限门拒；状态只许前进 pending → in_progress → completed）；TaskCreate 会让子代理往父代理的计划里加条目，**只在父代理于 dispatch 的 `tools` 白名单里显式列出时可见**（`opt_in_tools`）。表本身每个访问者持锁，多个子代理并发读写安全（pty S101）。**注意子代理路径没有检查点快照、不进 op_log**（`subagent.zig:568-614`）——`-p` 模式在 bypass / accept_edits 下真写文件，但这些改动 `/rewind` 回滚不了、ToolRecall 也取不回
- 每个 LLM 请求由看护狗保护（默认 180s 空闲超时，持续出数据的长流不杀，`ZIV_LLM_TIMEOUT_MS` 可调）

### 权限模式 (Permission Modes)

Ziv 内置 6 种授权执行模式，通过 `/mode` 命令切换：带参直切（`/mode plan`，v0.9.6）或不带参数打开选择器（2026-12-10，取代循环轮换；选择持久化；无快捷键，管道 / 脚本里仍为轮换）。**注意 `/mode`（权限）与 `/model`（LLM 模型）一字母之差、语义完全不同**——`/model <name>` 切的是对话模型，未知名会黄字警示后放行：

| 模式 | 提示符 | 说明 |
|------|--------|------|
| **Default** | `ziv>` | 默认模式，危险操作需要用户确认 |
| **Accept Edits** | `ziv[edit]>` | 自动接受文件编辑操作，破坏性操作仍需确认 |
| **Plan** | `ziv[plan]>` | 只读模式，所有写操作被阻止 |
| **Bypass** | `ziv[bypass]>` | 跳过所有权限检查 |
| **Don't Ask** | `ziv[dontask]>` | 自动拒绝所有需要确认的操作 |
| **Auto** | `ziv[auto]>` | 分类器自动决定：只读自动允许、**破坏性命令两步口径**（2026-12-15：第一次直接拒，不问分类器也不弹窗，回给模型的话说明「用户明确要的话原样重发一次」；模型把**同一条命令原样**再发 → 弹确认由你点头才执行；点头过的这一条本会话内不再问，`/clear` 归零；换个写法算新的第一次。无头场景没有第二步，恒拒）、**非破坏性写操作交 LLM 分类**，判定按 (工具+入参) 缓存。**分类器调用失败时转去问你**（网关出错、回复没有正文、答非所问——交互会话弹确认；`ziv -p` 这类无头场景没有分类器可用或分类器失败即拒绝；2026-12-14 起，此前是静默放行，`turn/ask.zig` 里那句「失败就问」挂在不可达分支上）。deny / ask 规则仍然优先（ask 规则的那一问必须由你来答，auto 模式也不交给分类器）。分类模型的答复必须以 `ALLOW` 或 `BLOCK: 理由` 开头，其余（包括 `NOT ALLOWED` 这种否定句、答非所问）一律按"分类器失败"处理。**连续 5 次拒绝后本回合不再问分类器**（2026-12-29）：需要确认的操作直接弹给你——答 `a` 学一条规则正是绕出循环的出口；下一条你真实输入的消息时解除。破坏性口径的键对非 Bash 工具是"工具名 + 入参"（此前所有没有 command 字段的破坏性工具共用一个槽，MCP 工具点头后记不住） |

权限管道 6 步检查：
1. **Deny rules** — 全局拒绝规则（2026-12-29 起对包装形态也生效：`Bash(rm *)` 拦得住 `sudo rm`、`env FOO=1 rm`、`xargs rm`、`env -S "rm …"`；`Bash(git push*)` 拦得住 `git -C … push`；替换体 `$(sudo rm …)` 同样；**allow 规则仍按字面匹配**，不剥包装器）
2. **Ask rules** — 必须确认的规则（bypass-immune；包装形态的剥法与 deny 同）
3. **Tool check** — 工具自身权限检查
4. **Safety paths** — 保护路径检测（`.git/`、`.claude/`、ziv 自己的 `.ziv/settings*.json`、系统文件；相对路径 `.git/hooks/x` 也算——2026-12-14 补齐）。**Bash 命令按词查**（2026-12-29）：`rm -rf /etc/x`、`cp a /usr/local/bin/b`、`--prefix=/usr`、`> /etc/passwd` 都算，allow 规则罩不住；只读命令（`ls /etc`、`echo /etc/hosts`）不进这一步。代价：`cd /usr/local/src && make`、`python3 /usr/local/bin/x.py` 这类只是**提到**保护路径的命令在 default / accept_edits 下也会问一次（与 `.git/` 的子串检查同一口径——分不清读写就偏安全）
5. **Mode behavior** — 当前模式行为
6. **Allow rules** — 全局允许规则

**bypass 不是免死金牌，但也不是万能拦网**：在 bypass 之前执行、且不受其豁免的是——skill 工具门、`deny_rules`、`ask_rules`（必须由你答）、带写权限的子代理派发询问、只读派发的限制。**保护路径（`/etc/`、`/usr/`、`.git/`、ziv 自己的 `settings*.json` 等）在 bypass 下不检查**（2026-11-09 裁定：bypass 的语义是用户显式放弃审批，硬编码守卫不越权）——要在 bypass 会话里拦住这些位置，请配 deny 规则。（2026-12-29 对账更正：此前这里写的是「保护位置在 bypass 下依然会问」，与 `auth_mode.zig` 自 2026-11-09 起的实现不符。）

### 图片输入（2026-12-16，TODO P63）

前提：**当前模型得多模态**（Claude 全系；OpenAI 兼容网关上的 glm-5 / glm-4.xv、gpt-4o / 4.1 / 5、`-vl` 系列等；本地 Ollama 要视觉模型——gemma3、llava、qwen2.5-vl 一类，`qwen3-coder` / `qwen2.5-coder` / `codegeex4` / `gemma2` 这些纯文本模型看不了图）。ziv 按模型名判（`provider.imageSupport`）：判出**明确不支持**的，附图时当场提示「当前模型不支持图片，未附图」；判不出的先试一次，网关对带图请求回 400 就去掉图按文字重发一次，并提示本会话不再附图。

三种入口，殊途同归——图都作为**提问消息的兄弟块**送给模型：

| 入口 | 怎么用 | 说明 |
|---|---|---|
| **`@图片`** | `这张报错截图是哪一行出问题了 @shot.png` | 和 `@文件` 同一套引用语法，按后缀（.png/.jpg/.jpeg/.gif/.webp）识别 |
| **终端直接粘贴 / 拖拽** | Cmd+V（Herdr / iTerm2 / Terminal.app）、把图片文件拖进终端 | 这些终端不传图、只把**文件路径**当文本粘进来：ziv 在落编辑器时认出整段粘贴就是图片文件路径（一个或多个、带空格的路径转义不转义都行），换成 `[Image #1]` 占位并打 `[Image] 文件名 W×H`（2026-12-16；此前路径以 `/` 开头被当成命令，报 Unknown command）。占位符当天从 `[图 #N]` 改成 `[Image #N]`（Claude Code 同款）；旧会话撤回的草稿里还是 `[图 #N]` 的照样认。手输一个图片文件的绝对路径再回车也按附图处理；其它已存在的文件路径当普通消息发，不报 Unknown command |
| **Ctrl+V** | 截图后在提示符下按 Ctrl+V（回合中也行） | 读系统剪贴板里的图（macOS 走系统自带的 osascript（JXA 直接把剪贴板的图写成临时文件再读，不用装东西；2026-12-16 改——此前让 AppleScript 吐十六进制文本，一张 400 KB 的图要 5 s 多，现在 1 s 内），Linux 走 wl-paste / xclip，Windows 走 PowerShell，后两者未真机验），编辑器里插 `[Image #1]`，随下一条消息发送；剪贴板没图 / 模型不支持会打一行说明 |
| **FileRead** | 模型自己调 `FileRead {"path":"shot.png"}` | 图作为工具结果的兄弟块附上（模型看到 `[image attached: shot.png — 1024×768, JPEG 120 KB]` + 图）；子代理里同样有效 |

预处理（`util/image_prep.zig`，stb 解码 + 自己的面积平均降采样）：解码像素上限 8000×8000、源文件上限 10 MB；透明底铺白；**长边压到 1568**、转 JPEG q85——按 token 计费的模型一张大图很贵，很多网关对 base64 体积也有上限；别压得更小：GLM-5.4 实测 64px 的图会看错、256px 以上稳定。

代价与边界：一张 1568px 边长的图 Claude 约 1,600 token、OpenAI 约 1,100 token（ziv 的压缩梯子与子代理预算按尺寸估算）；**摘要请求与记忆提取不带图**（转录里留 `[image: 来源]` 一行），保留块里的图随消息保留；会话存档带图（`/resume` 读回；存档里的图坏了降级成一行占位）。线格式：Claude `image/base64`、OpenAI 兼容 `image_url` data URL（带图的 user 消息 content 走数组）、Ollama 消息级 `images[]`。

### 工具执行示例

```bash
# 执行 shell 命令
ziv> /run Bash {"command":"ls -la"}

# 后台命令（v0.8.0）：立即返回任务 id，/bg 或 BgTask 查看/停止
ziv> /run Bash {"command":"npm run watch","run_in_background":true}

# 读取文件
ziv> /run FileRead {"path":"/tmp/test.txt"}

# 写入 / 编辑文件
ziv> /run FileWrite {"path":"/tmp/hello.txt","content":"Hello, Ziv!"}
ziv> /run FileEdit {"path":"test.txt","old_string":"hello","new_string":"world","replaceAll":true}

# 文件 / 内容搜索
ziv> /run Glob {"pattern":"src/**/*.ts"}
ziv> /run Grep {"pattern":"TODO","maxResults":10}

# 网络搜索（免 key 用 DuckDuckGo；设 BRAVE_API_KEY 自动切 Brave）
ziv> /run WebSearch {"query":"zig programming language","maxResults":3}
# 网页抓取（v0.8.0）：URL → Markdown
ziv> /run WebFetch {"url":"https://ziglang.org/learn/"}

# 任务管理（taskId 为数字；TaskGet 给全文详情）
ziv> /run TaskCreate {"subject":"修复 bug #42","description":"修复登录验证问题"}
ziv> /run TaskUpdate {"taskId":"1","status":"in_progress"}   # pending | in_progress | completed
ziv> /run TaskList {}
ziv> /run TaskGet {"id":1}

# 后台任务自管理（v0.8.0）：模型侧的 /bg
ziv> /run BgTask {"action":"status"}
ziv> /run BgTask {"action":"output","id":1}
ziv> /run BgTask {"action":"stop","id":1}

# 向用户提问
ziv> /run AskUserQuestion {"question":"要使用哪个配置？"}

# 搜索工具
ziv> /run ToolSearch {"query":"file read"}

# 取回本会话某次工具输出的全文（历史里只有截断副本；2026-11-27）
ziv> /run ToolRecall {"list":true}          # 每行带稳定 id
ziv> /run ToolRecall {"id":"call_abc123"}   # 按稳定句柄读取（推荐）
ziv> /run ToolRecall {"n":2,"offset":12000} # 或按位置编号（会随新调用后移）

# 会话笔记：模型自写，每个请求随尾注回显，不受压缩影响（2026-11-27）
ziv> /run SessionNotes {"action":"append","text":"决定：启用 WAL 模式"}
```

### 操作历史与回滚

```bash
# 查看操作历史
ziv[edit]> /history
  Operation history (5 operations):
    [1] Bash
    [2] FileEdit
    ...

# 回滚到检查点（文件快照 + 对话截断，双重）
ziv[edit]> /rewind
```

### 普通对话 (Agent Loop)

输入非 `/` 开头的文本即为对话消息：

- **系统提示词已注入当前本地日期时间**——问"今天几号/几点"直接回答；跨午夜长会话记得 /clear 刷新
- 推理模型（GLM reasoning_content / Claude thinking）思考期间显示暗色 `(thinking…)` 指示
- 每次请求携带**系统提示词 + 完整对话历史**；LLM 返回 `tool_use` 时自动执行工具并回传结果，循环直到完成
- 权限检查集成在工具执行中（`default` 模式下破坏性操作需确认）
- 上下文压力梯子（v0.8.0 P2.5）：**≤75% 不动**（前缀缓存稳定优先）→ 超限先 **LLM 提炼压缩**（摘要 + 最近轮原文保留，`auto_deep_compact`）→ 仍超才 φ 截断（有损兜底）
- 压前预警（2026-12-17）：提示符里的占用百分比 **≥80% 标红**（`ziv (glm) [82%] >`，红色只属于活输入行，转录里的回显仍是纯文本）——压缩在下次发消息时触发，压完打一行 `[上下文已压缩至 X% — 继续本回合]`
- 回合工具轮上限 `agent_loop_limit`（默认 50，clamp 1..200）；到限不再硬停——预填「继续」一键接续
- 每轮 FileWrite/FileEdit 上限 15 次（写马拉松回合显式收束）
- 编辑后自动 tree-sitter 语法校验（py/js/ts/tsx/java/zig，见 5.15）

提示符中的 `[N%]` 显示当前上下文使用百分比。

### 模型切换

```
ziv> /model                 # 交互选择器（方向键+Enter；q 纯文本列表）
ziv> /model claude-sonnet-4-6
  Switched to claude-sonnet-4-6 (Claude)
ziv> /model glm-4.6         # 识别不了的自定义名 + 已配网关 → 询问走哪个后端
```

模型名自动识别后端：`claude-*` → Anthropic，`gpt-*`/`o1-*`/`o3-*` → OpenAI，其他 → Ollama。**`default_backend` 显式覆盖**：settings.json 设 `"default_backend": "openai"` 后，任意自定义模型名（glm/deepseek 等）都路由到 OpenAI 兼容网关——名字检测不再挡路。

### 交互式配置 (/config)

`/config` 打开中文交互菜单（方向键导航，**改动自动保存并即时生效**，Esc 逐层退出零副作用）：

```
=== Ziv 配置 ===
  API Keys
  默认模型: gpt-4o
  最大 tokens: 16384
  记忆注入预算: 1200 tokens
  子代理并发: 4
  权限模式: Default
  检查点: 开
  系统提示词: (默认)
  输出风格: default
  自动错误修复: 开（429/超时退避重试）
  回合工具轮上限: 50
  上下文窗口: 自动（按模型名估）
  上下文提炼压缩: 开（LLM 摘要优先，截断兜底）
  推理强度: auto
  工具输出显示: key
  退出
```

保存目标 `~/.config/ziv/settings.json`。自动错误修复关掉后，429/超时/溢出等错误**不再自动重试**，回合直接以一行红色 `[API Error: … — 当前模型: …]` 结束（2026-12-09 对账更正：早期版本的四选项「错误选择器」自 2026-11-13 起已无生产调用方，`/config` 菜单里「关（直接出选择器）」的文案同样过时）；下一步由你发起——Esc 撤回重发、`/model` 换模型、`/compact` 压缩。

两类瞬时故障的退避（2026-12-06，开关同为 `auto_fix`）：
- **账户并发占满**（网关 429 + 错误码 1302）：等的是「同一账户上别的请求跑完」，通用梯子 1 s/2 s 必然耗尽——改走 5 / 15 / 30 / 60 s 专用梯子（共 4 次，状态行写明「账户并发已满」），等待期间 **Esc 可取消**。同时开着 Claude Code 与 ziv 且共用一个 GLM 账户时最常见。
- **网关 200 后断流**（响应头到了、一个字节的流数据都没有）：按网络超时处理，走 1 s / 2 s 自动重试，不再按「空响应」结束回合。
- **网关 5xx**（408 / 502 / 503 / 504——过载或重启中，2026-12-15）：走专用梯子 2 s / 4 s / 8 s 自动重试 3 次（等待期 Esc 可取消），此前一次 503 就把整回合打断。500 不重试（Ollama 的 500 多是模型本身的问题：找不到模型、显存不够）。

### 对话管理命令

```bash
# 查看上下文用量 + 检测规则现场
ziv (gpt-4o) [12%] > /context
  Context: 2450 / 128000 tokens (1.9%)
  ...
  检测规则: 全部通过

# LLM 提炼压缩（默认；带焦点文本引导摘要）
ziv (gpt-4o) [78%] > /compact
  Compacting: summarizing 14 messages (~52000 tokens)…
  Compacted: 15 → 2 messages (~52000 → ~2400 tokens)
# 失败时历史保持原样并提示改用截断：
#   Summary model unavailable (error.MissingApiKey).
#   History untouched — try /compact phi for plain truncation.

# φ 截断压缩（无 LLM 调用）
ziv (gpt-4o) [78%] > /compact phi

# 恢复上一个会话
ziv> /resume
  恢复会话（当前对话将被替换；q 取消）:
    #41 · 2026-11-10 14:02 · 12 轮 · 修复登录验证问题
    #40 · 2026-11-09 18:44 · 3 轮 · (无消息) · 未正常退出
ziv> 已恢复会话 #41：24 条消息（~8100 tokens · 模型 gpt-4o · 模式 default）。继续对话即可。
```

---

## 4. 架构总览

```
Ziv Agent v0.9.3
├── math/           数学常数核心 (pi, e, phi)
├── llm/            多 LLM 后端 (Claude, OpenAI, Ollama) + 流式 + 消息压缩
├── tools/          工具系统（21 内置的编译期静态表 + RuntimeRegistry 运行时注册表：agent / ScheduleWakeup / ToolRecall / mcp__* 动态注册）+ 权限 + 编排
├── agent/          子代理执行器 (subagent) + 非交互一发 (oneshot)
├── turn/           回合子系统 (流式/工具/历史压缩/ask)
├── commands/       斜杠命令分发 (dispatch/config_menu/history_cmds)
├── session/        会话存储/模型切换/记忆操作/输入历史
├── hooks/          Pre/PostToolUse + Stop/PreCompact/SessionStart 生命周期钩子
├── mcp/            MCP 客户端 (stdio + Streamable HTTP)
├── skills/         SKILL.md 加载器 (tools 门)
├── task/           异步任务系统 (线程池, MPSC队列, 事件总线, 定时任务)
├── storage/        持久化层 (SQLite, 向量存储)
├── memory/         三层记忆 (工作记忆, 情景记忆, 反思, 经验提取)
├── knowledge/      知识图谱 + 网络搜索
├── runtime/        运行时检测 + 自诊断 + 错误处理
├── research/       自主优化研究引擎
├── checkpoint/     操作记录 + 文件快照 + 回滚引擎
├── util/           工具库 (40+ 文件: lineinput, menu, zivroot, treesitter, uwidth, turn_clock...)
├── config.zig      五层配置层级
├── repl.zig        交互式 REPL + TUI v2 状态机
└── system_prompt.zig 系统提示词（含输出风格/工具清单动态生成）
```

---

## 5. 核心能力

### 5.1 数学常数驱动算法

| 常数 | 应用 | 说明 |
|------|------|------|
| **pi** | 事件历史 | EventBus 用 PiRingBuffer（定长 FIFO）存最近 1024 个事件；名字里的 π 是历史——π 分散索引 2026-12-30 删除（它服务的"经验回放"消费者已先删，取整碰撞本就不均匀） |
| **e** | 工具批次并发上限 | `effectiveConcurrency = hw/(1+load/hw)`，压力 = 在飞后台任务数（2026-12-30 对账：重试退避是固定梯子 1s/2s、5/15/30/60s、2/4/8s，不是 e；`sigmoid` 无消费者） |
| **e** | 知识衰减 | `relevance(t) = initial * e^(-lambda * t)` |
| **e** | 记忆注入排序 | 0.5×e 衰减 + 0.5×与最新记忆的向量余弦混合 |
| **phi** | 候选浓缩 | `condensationTarget = ⌊n×0.618⌋`：关键词兜底入库只留前 61.8% 候选、网络搜索词浓缩只留前 61.8%（2026-12-30 对账：反思引擎 2026-12-11 已删，"每次反思压缩"不再存在） |
| **phi** | 黄金分割搜索 | `scripts/memory_baseline.zig --tune` 用它在 [0.05, 0.80] 上找词面检索阈值的最优（开发脚本，2026-12-30 接上；运行时路径无消费者） |
| **phi** | 上下文溢出检测 | φ 是**兜底路径的触发门槛**：估算 token > 61.8%×窗口才进 φ+slim 有损截断（提炼不可用时）；主梯子 75% 起压 / 92% 紧急不是 φ；提示符 ≥80% 标红 |
| **phi** | 任务失败率检测 | 失败率超过 38.2% (1-phi) 时告警 |

### 5.2 多 LLM 后端

| 后端 | 配置 | 状态 |
|------|------|------|
| **Claude** (Anthropic) | 需要 API Key | 完整实现 (claude-opus-4-6, claude-sonnet-4-6, claude-haiku-4-5) |
| **OpenAI** | 需要 API Key | 完整实现 (GPT-4o 等)；`openai_base_url` 指向兼容网关可接 glm/deepseek 等 |
| **Ollama** (本地) | 需要 Ollama 运行 | 完整实现 (llama3.2 等)，2026-12-15 对真服务器（0.40）验过两轮工具调用：请求带 `num_ctx` = ziv 的有效上下文窗口（见 `context_window`）、`stream` 显式写（Ollama 默认 true，非流式路径此前拿到的是分片）、最后一行随 `done` 一起到的 `tool_calls` 能读到（此前流式下的工具调用从未执行）、首字节等待给 180s 下限（冷加载 + 预填本机 14B 实测 57s，按网关的 32s 预算会被杀掉再重试）；**没有工具能力的模型**（`/api/show` 的 capabilities 里没有 `tools`，如 codegeex4、gemma2）请求里不带工具说明书——此前这类模型在 ziv 里一律 400，现在可以当纯聊天模型用（2026-12-16） |

统一接口（手写 vtable）：`complete()` 同步 · `stream()` SSE 流式（REPL 默认）。模型名自动路由（`claude-*`/`gpt-*`/其他），`default_backend` 显式覆盖。

**请求体 UTF-8 清洗**（v0.9.1）：非法 UTF-8 字节在出网前被清洗净化——网关对脏字节的 400 InvalidRequest 不再发生。

### 5.3 工具系统（21 内置 + 动态）

内置工具是编译期静态表（`registry.default_tools`），注册表在运行时（`tools/runtime_registry.zig` 的 `RuntimeRegistry`：内置 + agent / ScheduleWakeup / ToolRecall / mcp__\* 动态注册；2026-12-29 起不再有 comptime 泛型注册器——它只剩自己的测试在用）。每个工具支持并发安全检查（输入级）、破坏性检测（输入级）、权限检查、别名匹配。

| 工具 | 别名 | 类型 | 并发安全 | 说明 |
|------|------|------|----------|------|
| **Bash** | Shell, sh | 读写/破坏性 | 不安全 | 执行 shell 命令。`timeout`（秒，默认 30、上限 300、0=不限）；`run_in_background`（v0.8.0：脱离执行立即返回任务 id，watch/dev-server/长构建用，输出落 `.ziv/tasks/<id>.log`，`/bg` 或 BgTask 管理；2026-12-15 起输出超过 256 KiB 只截断不再把任务打死——此前到帽即关管道，`npm run build` 这种长日志被 SIGPIPE 中途杀掉还报成 killed）；`working_directory`；stdout/stderr 各限 256 KiB。**破坏性 / 只读判定按词不按子串**（2026-12-15）：此前 `git add .`（命中 `dd `）、`git log --format=`（命中 `format`）、任何 `> /dev/null`、每个 `curl` 都算破坏性，在 auto 模式下被直接拒；现在认动词与子命令（`rm` / `dd` / `mkfs*` / `git push --force` / `git reset --hard` / `find -delete` …，`sudo` / `env` / `xargs` / `sh -c` 往下找真正的命令，`curl … \| sh` 这种管道才算），只读判定里含 `$(...)`、反引号、`fd -x`、`rg --pre`、`date -s` 的一律不算只读，裸 `env` 也不算（2026-12-20：免确认 dump 整个环境——含 API key——进上下文），`git` 换成只读子命令白名单（`status` / `log` / `diff` / `show` / `rev-parse` / `ls-files` …；`branch` / `tag` 只认列表情态，`stash` 只认 `list` / `show`，`config` 只认查询）；`find` 的写原语黑名单含 `-exec` / `-ok` / `-delete` / `-fprint*` / `-fls*`（2026-12-20 补 `-fls`：GNU 的独立拼写，Linux 上此前 default 免确认、plan 也能写文件） |
| **FileRead** | Read, cat | 只读 | 安全 | 读取文件（带行号、分页）；全量读上限 1000 行 / 46 KiB（2026-12-08 起；此前 400 行 / 15 KiB），尾部带真实总行数与续读 offset 的标记（2026-11-15：此前超限输出被历史层静默砍半，模型不知道文件还有后半段）；重复读取未变更文件走 FileStateCache。**带 `offset` / `limit` 的分页读是流式的**（2026-12-15）：边读边数行、只把要的那一段收进内存，文件多大都能翻页——此前先整文件读进来（上限 1 MiB），大日志 / 生成代码给了 offset 也读不出来；整读超限时报错会直接指路分页读；**图片文件**（.png/.jpg/.gif/.webp）不当二进制拒读——解码压缩成 JPEG 作为工具结果的兄弟块附上，模型不支持图片时说明原因（2026-12-16，见「图片输入」） |
| **FileWrite** | Write | 读写 | 不安全 | 写入文件 |
| **FileEdit** | Edit, sed | 读写 | 不安全 | 字符串查找替换编辑 |
| **Glob** | find | 只读 | 安全 | 目录遍历 + 模式匹配；构建/依赖目录整树剪枝，`maxDepth` 默认 10，结果上限 2000 |
| **Grep** | search | 只读 | 安全 | 正则内容搜索（**一律交给 ripgrep**，没有则回退内置 grep——2026-12-15 起不再走代码索引：索引只收得到经 FileRead 读过的文件，读过 `a.zig` 之后搜全仓永远只返回 `a.zig`；后端一次判定，进程内缓存）；30s 超时、500 条截断，命中被 `maxResults` 截掉时也带截断提示（2026-12-15）；以 `-` 开头的搜索词按搜索词处理、不再被当成选项；rg / grep 自己报错（正则写错、路径不存在）如实返回 `Error: search failed: …`，不再冒充「No matches found.」（2026-12-15）；`context` 参数给每条命中带上前后各 N 行（命中行标 `>`，2026-12-08）——定位后不必再读一轮；目标为单个文件时结果同样带文件名（2026-12-08 修复：此前单文件的命中被整行丢弃，模型看到的是「No matches found.」） |
| **DirTree** | Tree, tree | 只读 | 安全 | **目录结构概览**（v0.9.2）：缩进树形渲染，目录优先字母序；与 Glob 共享剪枝表（node_modules/.git 等整树不进）；`maxDepth` 默认 3、`maxEntries` 默认 400（截断可见）。摸陌生项目的第一步，补 Glob 只会模式匹配的短板 |
| **WebSearch** | — | 只读 | 安全 | 网络搜索（DuckDuckGo 免 key；设 BRAVE_API_KEY 自动切 Brave；SearXNG 可配） |
| **WebFetch** | Fetch | 只读 | 安全 | **v0.8.0**：抓取 URL 转 Markdown（搜索的下一步）；结果上限 30K 字符、下载帽 512 KiB；**2026-11-15**：请求级看门狗（20s 首字节 / 30s 块间空闲）——挂死的服务器不再卡住整个回合。**2026-12-15 修复**：SSRF 闸的域名解析此前根本没有做 DNS（只认字面 IP），自 2026-11-19 加闸起抓任何正常域名都被拒——现在域名走解析、任一地址落在内网才拒，解析失败与内网地址分开报 |
| **TaskCreate** | — | 读写 | 不安全 | 创建任务（`priority` 1-5，默认 3） |
| **TaskList** | — | 只读 | 安全 | 列出所有任务 |
| **TaskUpdate** | — | 读写 | 不安全 | 更新任务状态；状态只许前进（pending → in_progress → completed，允许跳级），回退报错 |
| **TaskGet** | — | 只读 | 安全 | **v0.8.0**：按 id 查单条全文详情（列表截断描述，Get 给全文） |
| **BgTask** | — | 只读* | 安全 | **v0.8.0**：后台任务自管理——`action`: status（全部或按 `id` 单条）/ output（输出尾部；2026-12-15 起日志超过 8 KiB 也能读——此前一律答「No such background task」，没有输出的任务如实说没有输出）/ stop（杀进程组，default 模式走审批） |
| **AskUserQuestion** | — | 只读 | 不安全 | 向用户提问（阻塞式，Esc 取消）。带 `options`（2-8 项）时渲染编号列表、按数字选择——选项原文回传模型；无 options 为自由文本行 |
| **ToolSearch** | — | 只读 | 安全 | 按关键词搜索可用工具（2026-12-16：搜的是**运行时注册表**——含 `agent` 与 `mcp__<server>__<tool>`，此前只搜内置静态表；匹配不区分大小写） |
| **SessionNotes** | — | 只读 | 安全 | **会话笔记**（2026-11-27）：模型自写的会话级便签（决定 / 已确认事实 / 已排除原因 / 下一步），上限 4 KiB。**每个请求**随尾注回显（回合中途写的笔记下一个请求即可见——2026-11-27 修复批），**不进历史、不受压缩影响**；退出时并入记忆提取；`/clear`、`/resume` 换掉对话时清空。`action`: append（带 text 时的默认）/ set / read（不带 text 时的默认）/ clear。只碰内存，所以按只读口径放行（plan 模式可用）。子代理不可见 |
| **MemoryForget** | — | 写 | 不安全 | **删一条长期记忆**（2026-12-10）：模型看到记忆块 / 相关记忆尾注里有一行与自己在本会话里看到的用户原话相矛盾、又不是"改口"（改口由提取时的推翻处理），可以指认删掉它——`text` 是那一行正文的开头（≥ 8 B，照抄）。工具只把请求排进队列，提示符循环顶由主线程落库并逐条打印结果（SQLite 只在主线程写）；恰好一行匹配且没置顶才删，多行 / 只有置顶行 / 没匹配都如实提示不删。default 模式会问一次；子代理不可见。**删除前整行（tier / id / 原文）追加进 `.ziv/memory.db-forget.log`（2026-12-20）**——这是记忆库里唯一不可逆的删除，模型误解意图误删时可按 id 手工恢复 |
| **KnowledgeGraph** | — | 只读 | 安全 | **查知识图谱**（2026-12-11）：`action=search`（按名字片段找实体）/ `neighbors`（某个实体连着什么、怎么连）/ `summary`（规模与连接最多的实体）。读的是提示符处冻结的内存快照，不碰数据库；反映本回合开始时的图。详见 §5.8 |
| **MemorySearch** | — | 只读 | 安全 | **按关键词查长期记忆**（2026-12-11）：记忆块只在会话开头建一次，装不进块的、或需要精确回想的时候（"上次我为什么让你别自己动手"），模型自己来查——`query` 给几个关键词（中文按字组、英文按词），命中多的在前，其次词面相近；`n` 返回几条（默认 5，最多 10），每行带类型 / 层 / id 前缀。读的是提示符处冻结的内存快照（行变过才重建），不碰数据库。详见 §5.8 |
| **plan_approve** | — | 只读 | 不安全 | plan 模式出环门：呈批计划，批准后自动切出 plan 模式 |
| **ToolRecall**（动态） | — | 只读 | 安全 | **取回工具输出全文**（2026-11-27）：历史里只有截到 48 KiB 的副本（2026-12-08 前 16 KiB）、压缩后只剩 512 B 的头，全文一直在操作日志里留到会话结束。`list:true`（或无参）列出最近的工具调用（每行带稳定 `id`）；按 `id`（稳定句柄，**推荐**）或 `n`（1 = 最近一次；**位置编号**，新调用会使其后移）读取；`offset` / `limit` 分页（默认 12000 B，上限 15000，下限 256）。`/clear`、`/resume` 换掉整段对话后，之前对话的输出不再可取回（信任边界）；重启后不可用，子代理不可见 |
| **agent**（动态） | — | 读写* | — | 并行子代理派发（默认开启，详见 3 节 agent 小节） |
| **mcp__\<服务器\>__\<工具\>**（动态） | — | 视工具 | — | MCP 桥接工具（连接后自动注册） |

\* BgTask 的 stop 按操作分级走审批；agent 默认只读、`write:true` 全能力。

系统提示词中的**工具清单由注册表动态生成**（v0.9.1 根治漂移）——MCP 桥接/agent 工具上下线，模型看到的清单自动同步，不再与实际注册集脱节。

### 5.4 工具编排与 Hooks

`orchestration.zig` 智能分组：
- `partitionToolCalls()` — 并发安全调用分组；**安全工具真并行**（e 上限线程池，结果按原始调用顺序回收，池故障自动降级串行）
- **不安全工具串行执行**（Bash、FileWrite、FileEdit 等）
- **auto 模式分类器缓存**：LLM 安全判定按 (工具+入参) 进程内缓存，重复 ask 级操作零额外请求

**v0.9.4 工具面增量**：
- `ScheduleWakeup`（模型工具）——自定时唤醒：`{delay_seconds: 60-3600, prompt}`，到点以 prompt 自动续跑（轮询 CI/部署/长构建的替代）。会话级不落盘；一次一个（新调用覆盖，换下来的旧任务从调度表里摘掉）。**2026-12-15 修复**：此前装上就被当作「立刻到期」，说好 5 分钟后唤醒、下一个 tick 就触发——现在真的等到点。**空闲提示符期最长等到下一次终端活动（任意键）才触发**——readLine 阻塞的架构约束
- `plan_approve`（模型工具，仅 plan 模式）——计划呈批三选一：批准 → 自动切出 plan 模式（落盘）立即可执行；继续完善 / 放弃 → 决议回传
- **ask 门「总是允许」**：权限确认 `[y/N/a]` 答 `a` → 合成最窄 allow 规则（Bash 取前两词+`*`，如 `git push*`；文件工具取精确路径；**破坏性命令只放行这一条**——精确匹配整条命令、不带 `*`，`rm -rf /tmp/x` 不会变成 `rm -rf*`，换个目标照样问，2026-12-15）。提示行先写明 a 会放行什么：`Allow? [y/N/a] (a=always → Bash(rm -rf /tmp/x))`**合并追加**进 user 层 settings.json 的 allow_rules（与手写规则共存去重；上限 200 条；链式命令其余段不被覆盖——fail-closed 不变）
- **@文件引用**（输入前缀）：消息里 `@path` / `@path:10` / `@path:10-50` → 文件内容（≤200 行/16 KiB 截断）随行注入为 `<system-reminder>` 帧；读不动的文件标注跳过。与后台任务完成通知同一随行通道——**通知类注入不触发自主回合**
- **后台任务完成通知**：`run_in_background` 的命令结束后，完成摘要（含退出码与日志路径）随下一次查询自动注入——模型不再轮询 BgTask status

**M6 Hooks**（v0.9.0）——工具调用前后的外部脚本钩子，三个执行口全走（REPL 回合 / 子代理 / /run 直达），顺序恒定：**权限判定 → PreToolUse → 执行 → PostToolUse**：

```json
// settings.json
"hooks": {
  "PreToolUse":  [{"matcher": "Bash",     "command": "./guard.sh"}],
  "PostToolUse": [{"matcher": "FileEdit", "command": "make lint"}],
  "Stop":        [{"command": "./check_done.sh"}],
  "PreCompact":  [{"command": "./snapshot.sh"}],
  "SessionStart":[{"command": "./boot_notice.sh"}]
}
```

- `matcher` 精确匹配工具名；空/省略 = 全部工具
- `command` 经 `/bin/sh -c` 执行，cwd = 当前目录，10s 超时强杀
- stdin 喂 JSON：`{"tool": 名, "input": 原参数}`（Post 另带 `"output"`；载荷超 32K 截尾标记）
- **PreToolUse 退出码**：0 = 放行；**2 = 阻断**（stderr 摘要回给模型，可改道重试）；其他非零 = 非阻断记日志
- PostToolUse 退出码忽略（钩子不许破坏回合）
- **生命周期事件（v0.9.4）**：`Stop`（回合收尾；**exit 2 = 阻止收工**——续跑指令自动发送，连续上限 2 次防死循环，用户真实输入重置计数）、`PreCompact`（压缩前，best-effort）、`SessionStart`（启动完成后，best-effort）。生命周期事件无工具名可匹配，`matcher` 留空；payload 的 `"tool"` 字段填事件名（`"Stop"`/`"PreCompact"`/`"SessionStart"`），`"input"`/`"output"` 为 null——钩子脚本可用统一 schema 解析

### 5.5 权限系统

6 种权限模式 + 6 步权限管道（见 3 节）。规则解析器支持 `"Bash(git status)"` 风格：

- `"Bash"` — 匹配所有 Bash 调用；`"Bash(git status)"` — glob 匹配命令；`"Bash(*)"` — 通配
- **链式命令分段匹配**：`cd x && git push --force` 会被 deny `git push*` 命中（任一段命中即拒绝）；allow 则要求**每一段**都被覆盖
- **命令替换同样分段（2026-12-20）**：`git status $(rm -rf ~/x)` 不含链分隔符、但替换体先于外层命令执行——allow 规则对含 `$(…)` / 反引号 / `<(…)` 的命令一律不放行（回落确认），deny / ask 对替换体内部再匹配一层（deny `rm *` 能命中 `echo $(rm -rf ~/x)`）；按 `a` 学规则时不为替换形态合成（退化为一次性放行）
- auto 模式分类器：安全白名单（FileRead/Glob/Grep/ToolSearch/TaskList）始终允许，只读自动允许，破坏性自动阻止，灰区交 LLM 分类（缓存）；**LLM 分类失败 → 问用户**（2026-12-14 起，此前放行）。裁决只在交互的权限门（`turn/ask.zig`）里做一次——`auth_mode.zig` 里那份重复实现已删；无头路径（`ziv -p`）需要裁决而没有分类器、或分类器失败时一律拒绝
- **破坏性命令的判定**（2026-12-15 按词重写，见 §5.3 Bash 行）决定两件事：auto 模式的两步口径、无头裁决的直接阻止；default 模式下破坏性命令照旧走 y/N
- **拒绝的原因回给模型**（2026-12-15）：被规则或模式拒掉的调用，工具结果里带具体原因（此前一律是 `denied by permission gate`，模型不知道为什么被拒、该换什么做法）
- 拒绝追踪器：连续自动拒绝超过阈值自动回退提示模式，防死循环

### 5.6 消息压缩（提炼梯子）

上下文压力按**梯子**响应（v0.8.0 对齐 Claude Code 水位）：

| 层级 | 触发 | 行为 |
|------|------|------|
| **不动** | ≤75%（COMPACT_ONSET） | 前缀缓存稳定优先——不折腾 |
| **提炼压缩** | >75%（自动，`auto_deep_compact`）或 `/compact` 手动 | LLM 将较早历史摘要为结构化摘要 + **最近轮原文保留**（双侧折叠）；可带焦点文本引导重点；token 回收量可见（/stats） |
| **φ 截断** | 提炼后仍超 / `auto_deep_compact` 关 / `/compact phi` | 保留 system + 最近 61.8% 消息，最旧丢弃（有损兜底） |
| **摘要被截断** | 摘要顶到输出上限（网关报 `length`，或输出 token 数顶到上限） | 先把上限放大到 2048 重试一次；还截断就**不**替换历史（半截摘要比臃肿摘要更糟），按一次摘要失败计入熔断器 |

两种压缩（提炼、φ 截断）都先把即将被压掉的旧段收进 system 消息上的**保留块**，压缩后仍然可见（2026-12-10 长链路保真批；此前只有关键事实一种、用户消息没有任何逐字保护）：

  - **用户原话逐字**（新）：首条任务消息无条件保留；其余从两端往中间交替装进约 600 token 的预算（开头是任务的展开与初始约束，结尾是最新的方向），「继续」「好的」这类一句话应答先让路；单条超过 600 B 截短并标明原始体量；harness 代注入帧（计划契约 / @引用 / 通知）不算，技能帧只取用户写的 Task 段。
  - **关键事实**：助手发言里含"决定/改用/必须/不要…"或带文件路径的行，≤200 token，接在用户原话后面。

  摘要请求也看得到这个块和会话笔记（不必再转述一遍、不能与之矛盾）。提炼压缩的保留窗**不会把一次工具调用和它的结果拆开**（2026-12-15）：token 帽的切点落在工具结果上时往前退到对应的调用——此前保留窗可能以一条没有对应调用的结果开头，压缩后的每一次请求都被严格的网关 400，直到 `/clear`。hybrid 的保留窗按**真正的提示**数回合（带 `is_prompt` 标记的；`/resume` 恢复的那一段没有标记，退回结构规则），harness 帧与上一版摘要不再各算一回合——此前 plan 模式下说好保留 5 回合实际只剩约 2.5 个。被折叠/瘦身的工具结果保留头部 + 体量标记，全文可用 `ToolRecall` 取回——压缩不再等于只能重跑。任何压缩失败历史保持原样（可观测、可回退）。压缩触发越少，网关前缀缓存越稳——/stats 的 Cache 行是直接指标。

### 5.7 异步任务系统

| 组件 | 说明 |
|------|------|
| **ThreadPool** | **已退役**（2026-12-09 对账）：`task/thread_pool.zig` 只剩 re-export 与测试收集，二进制里零符号；工具批次改为每批 `std.Thread.spawn` + detach（`tools/orchestration.zig`） |
| **BoundedMPSC** | 无锁多生产者单消费者队列 (容量 256) |
| **EventBus** | 事件发布/订阅，pi ring buffer 存储 |
| **CronScheduler** | 定时任务；`cron.drainDue()` 在提示符循环顶 + 回合 UI 空闲片排水（马拉松回合不饿死） |

实际接线的定时任务：记忆清理 e×30min ≈ 81.5min（另在本会话第一次注入记忆之后补跑一次；之前不跑——先续期、后清理）、健康检查 60s、知识图谱扫描 π 小时 ≈ 3.14h。（独立的反思环节 2026-12-11 起没有了：教训由提取顺带产出。）

### 5.8 三层记忆系统

| 层 | 存储 | 用途 |
|----|------|------|
| **工作记忆** | 内存 LRU | 当前会话上下文 |
| **情景记忆** | SQLite（项目层 `.ziv/memory.db` + 用户层 `~/.local/share/ziv/memory.db`） | 跨会话记忆。**事实**（含教训）入库前查重，只做**无损合并**（2026-11-27 修复批收紧，宁漏勿错）：归一化相等（只差句读/全半角/大小写/运算符两侧空格；运算符——含 `!` `#` 和隔空格的 `-` `*` `/`、箭头与数学符号——与词内标点算值的一部分，「超时 1.5 秒」≠「超时 15 秒」、「a != b」≠「a = b」、「build.zig」≠「build.zig.zon」、数字后面的单位保留首字母与 b/B 的大小写（「10 mW」≠「10 MW」、「5 B」≠「5 b」；写法习惯的差异如 `MB`/`mb` 也判两条）、「重试 3—5 次」≠「重试 35 次」、带空格的「3 — 5」同）或否定同侧的子串包含（词边界上）→ 原地更新（id、置顶、访问次数保留，正文取长的一条）；否定翻转（剔否定后相等、且**恰好一侧**有否定：「不要提交」↔「提交」、「不缓存」↔「缓存」；两侧都否定的「不要提交」↔「没提交」不是翻转，两条都留）→ 以新说法为准——唯一允许覆盖的情形；**其余一律新增**（包括"改了一个值"：新旧两条都在，旧的用 `/memory forget` 清）。换说法/词形变化识别不了、英文 be 形否定（aren't cached ↔ are cached）不翻转，是已知上限（`memory/fact_dedup.zig` 文件头） |
| **语义记忆** | 知识图谱 | 提取的结构化知识（节点 + co_extracted 边，含去重） |

**情景记忆闭环**（2026-11-27 记忆修复批次重排，设计与落地记录见 `docs/memory-fix-plan.md`）：
- **提取**（`/quit`、`/clear` 时）：默认**延迟档**，退出零 LLM 等待。有模型可用时**只把会话转录存档**（最新的一头往前，最多 8 × 24 KB），下次启动后台按 24 KB 一窗**逐窗**做 LLM 提取（每窗事实 ≤12 条，多窗合并去重后 ≤48 条 + 实体/关系图；转录 ≤24 KB 的会话仍然只有一次调用）；没有模型时才走毫秒级的关键词提取，且只存**触发词所在的那一句**（≤320 B），不再把整条消息入库。关键词兜底**只扫用户的发言和会话笔记**（助手的话不扫），ASCII 触发词按整词、大小写不敏感匹配（`prefix` 不算 `fix`、句首 `Never` 算），兜底事实不写知识图谱（2026-12-10 止噪批）。`ZIV_EXIT_EXTRACT_MS>0` 回到同步等待档（有死线帽，失败/超时才落关键词兜底）。**存档的重试有界且分类**：模型回复没法用（空回复 / 解析失败 / 截断得一条事实都救不出）最多问 3 次；网关 / 传输失败不计次，按 1 分钟到 8 小时退避重试，约 15 小时内走完。入库有写失败（库只读 / 被占用）同样按时间退避（30 秒到 6 小时，共 5 轮），走完才放弃这几条并如实说明；放弃（或存档被 8 份上限挤出）时对转录跑一遍关键词兜底并提示一次，不再静默丢。多窗提取里**后面某一窗**空回复只丢那一窗（提示里会写「N 窗没有可用内容」），不再让整份失败；同步档死线内没来得及请求的窗也会写明（「N 窗没来得及提取」）。积压多份存档时按旧 → 新依次提取，回复按会话先后入库；存档晚于新会话的说法入库时不算改口，不覆盖新说法
- **提取的输入只有对话**：不含 system 提示（身份、上次注入的记忆、规则文件——混进去等于让模型把旧记忆和规则再提取一遍），不含 harness 代注入的帧（plan 契约、通知、@引用、技能正文）；工具输出只留头部。只敲命令、没有对话的会话不存档。模型的**会话笔记**（`SessionNotes`）并入提取
- **入库前过滤**（2026-12-11，`memory/worth.zig`）：一条事实在查重 / 入库 / 建向量**之前**先判断值不值得长记，模型提取和关键词兜底共用，被拒的不进库、不写向量。拒的是：助手在对用户说话（"抱歉…""要不要我先看看…？"）、进度旁白（"第 22 批全过，继续第 23 批""12/12 全绿"）、自我介绍 / 表扬（"助手名为 Ziv""助手正确地…"）、说了一半（结尾是"修复正式文件："这种引出下文又没有下文的）、几乎全是符号或超过 2 KB 的整段。**宁漏勿错**：用户自己立的规矩也带这些词（"每批做完不要停。继续下一批"），所以进度词要同时有比分 / 百分比 / 批次号才算旁白。有候选被拒时落库提示多一行 `[过滤] …`，每条的原因写进 `ziv.log`（`memory: fact not worth keeping`）。实测（真实库 33 行的人工标注）：噪声拒 15/21，有用留 12/12；漏掉的是重复说法和一条截断的旁白
- **幂等与查重**：id = 内容 + 事实类型双 Wyhash；写入是 upsert——同一 id 再写时其余列照旧覆盖，只有 `scope`（置顶状态）保留。事实入库前查重（规则见上表，`memory/fact_dedup.zig`）。（vec0 向量索引在每次入库时写、入库前先过 `worth.zig`；读它的是 `/memory search` 的"相近"一栏——嵌入算法变了会自动整表重建。）正文写入与注入的上限同为 600 B（此前注入截到 200 B，中文只够 66 个字）
- **注入**：**第一条消息时**才建记忆块（此前在启动时）——锚点就是这条消息；取**项目层最近 1000 条 + 用户层全部**，按 0.5×e 衰减 + 0.5×词面余弦混合排序，预算 `memory_budget_tokens`（默认 1200 × 模型窗口系数，/config 可调 200-8000）截断后拼入 system 消息。会话中途话题漂移（余弦 < 0.618）最多重排一次；`/clear` 之后下一条消息重新注入
- **按问题检索**（`related_memory_retrieval`，**默认关**，2026-12-11）：打开时每个回合再用当前消息查一遍全库，词面余弦 ≥ 0.20 的最多 4 条走**请求尾注**（不进历史，前缀缓存不受影响）；已在记忆块里的不重复；命中的续期。关着的原因：真实库 + 真实提问实测，97% 的提问都会带回东西、几乎全是噪声（`TODO.md` P55 B）；记忆块照常注入。代价：块外的记忆不再被检索续期——装不进记忆块又满 30 天没碰的，会被清理
- **续期与清理**：被注入、被检索命中的记忆立刻续期（访问次数 +1、更新时间刷新）。清理只看**全库**里 30 天没被用到的记忆，每次清掉其中 38.2%（越久没用越先清）；用户偏好（`user` 类）不自动清。库小到预算装得下时，每条记忆每次会话都会被注入，也就永不过期；清理在本会话第一次注入之后才跑
- **分层**（2026-11-27 续批）：会话层 = `SessionNotes`（只活在本次会话）；项目层 = `.ziv/memory.db`（只在本项目注入）；用户层 = `~/.local/share/ziv/memory.db`（所有项目一起注入）。**只有模型判为 `user_preference` 的事实**自动进用户层——提示词里要求它只收"换个项目也成立"的偏好（回复语言、沟通风格、通用流程），项目内的约定归 `project_context`。关键词兜底看见"不要 / 总是"就判偏好，判断不了是否跨项目，**一律留在项目层**。旧库里已有的偏好不搬家。用户层不可用（没有 HOME、目录不可写）时退回只写项目层
- **用户控制**：`/memory list` / `search` / `show`（层、类型、来源、创建与更新时间、访问次数）；`/memory pin <id>` 置顶（注入时排最前、不进自动清理），`unpin` 取消；`/memory forget <id>` 删除；`/memory user|project <id>` 在两层之间搬。id 写前几位十六进制即可；两层出现同 id 的旧数据时可在 id 前加层字母（`U` / `P`）消歧。置顶状态复用现有的 `scope` 列（`private` ↔ `pinned`），schema 不动
- **多窗口**：同一项目开两个 ziv 时，彼此都能看到对方存的记忆（此前连接的读事务从启动起一直挂着、快照定格——对方写过之后本窗口退出时的记忆提取会静默失败；2026-11-27 续批修复）
- **查看**：`/memory`（本会话注入条数 + 两层条数 + 本会话规矩条数 + 块外还有多少条 + 最近 5 条）

**什么时候读哪一层记忆**（2026-12-11 定清楚——此前有三处只存不读：工作记忆、向量索引、装不进记忆块的记忆）：

| 这一层存什么 | 谁写 | 什么时候读 | 读它的是谁 |
|---|---|---|---|
| 会话笔记（`SessionNotes`，≤ 4 KB） | 模型 | **每一轮**，随请求尾注回显 | 主会话的模型 |
| 工作记忆：本会话用户立的规矩 / 纠正 | 用户发话时自动收（取"立规矩"的那一句，不调模型，过入库前同一道过滤） | **派子代理时**进它的系统提示（此前子代理只拿到任务文本）；**压缩后**进保留块（只列已被压掉的那些消息里说的，还在上下文里的不重复） | 子代理、压缩后的主会话 |
| 记忆块：项目层 + 用户层，按"近期 + 与话题相关"排的前 N 条 | 会话结束时提取 | **第一条消息时**建块注入；新事实落库、话题漂移各至多重排一次 | 主会话的模型 |
| 块外的记忆 | 同上 | **按需**：块尾注明还有多少条、指向 `MemorySearch`；模型调它来查（英文词按整词匹配；两三个字的短提问只认关键词命中，不靠"相近"；查到的行由主线程续期）；人用 `/memory search <词1 词2>`（空格分开的每个词都是关键字，命中多的在前，最多列 30 条；不含关键字但词面相近的由**向量索引**补上） | 模型、人 |
| 知识图谱 | 提取时的实体 / 关系 | `/knowledge` 各子命令；模型调 `KnowledgeGraph`（读快照） | 人、模型 |
| 向量索引（`vec_memories`） | 每次入库 | `/memory search` 的"相近"一栏读的就是它；模型侧在内存快照上算同一套向量（工具线程不能碰库）。索引带算法版本：嵌入的分词改过之后，老库启动时自动整表重建一次（否则新查询向量和旧行向量不可比） | 人 |
| 事件环：本会话的运行事件 | 各处 `emit`（每种事件都有发送方了） | **退出存档时**：只把出过问题的计数（工具报错、子代理失败、思考吃光预算、用户 Esc 打断、健康检查告警及规则名）写进转录尾部，给教训提取当线索（同步档 `ZIV_EXIT_EXTRACT_MS>0` 的提取请求同样带）；没出过错就没有这一段；`/clear` 清环 | 教训提取（下次启动） |

**会话内记忆（短期）**：`SessionNotes` 是模型自写的便签——不进历史、不受压缩影响，每个请求随尾注回显，退出时并入提取；被折叠/瘦身的工具输出全文留在操作日志里，`ToolRecall` 按 id 取回（`list` 里每行都带；位置编号 `n` 会随新调用后移），`/clear`、`/resume` 换掉对话后，之前对话的输出不再可取回。

**教训（原"反思引擎"，2026-12-11 并入提取）**：不再有独立的反思环节——它只看得到用户的提问原文、看不到工具和报错，产出的是套话，不到 10 轮的会话什么都不留。现在由**提取**顺带回答"这次走弯路了吗"：提示词多一类事实 `lesson_learned`（哪里白花了时间、怎么绕出来的、下次怎么做；一句话、最多 3 条、没走弯路就不写），走和其它事实同一条入库 / 查重 / 注入路径，存项目层。库里旧的 `reflection*` 行仍受注入预算 25% 的上限约束，可用 `/memory forget` 删。`/quit` 不再触发反思。

**知识图谱**（不是图像识别——ziv 不能读图）：会话提取时顺手建的实体关系网，实体是对话里出现过的文件、模块、技术、命令、人，边是它们之间的短关系（`PROGRESS.md --[records progress of]--> algorithms/`）。
- `/knowledge`：概况；`find <实体>` 看它连着什么（名字不完全一致时接受**唯一**的片段匹配，多个就列候选）；`search <片段>`；`edges [N]`；`orphans`；`forget <实体>` 删节点（名字要完全一致）。
- 模型侧 `KnowledgeGraph` 工具（只读）：`search` / `neighbors` / `summary`。它读的是**提示符处冻结的内存快照**，不直接碰数据库（库只能在主线程用）；有新事实落库或 `/knowledge forget` 之后快照重建，所以工具看到的是本回合开始时的图。
- 2026-12-10 之前关键词兜底会往图里写"事实前 48 字节"当节点——那些是噪声，`/knowledge orphans` 能看到，可以逐个 `forget`。
**读取、纠正与健康**（2026-12-10 记忆读取批）：

- **记忆块里的行带日期**：每行以 `[learned YYYY-MM-DD]` 结尾（事实学到的时间 = 会话存档时间），块尾有一行说明「两条冲突时日期晚的为准」——改口只有"否定翻转"一种写法会覆盖旧事实，其余新旧并存，没有日期模型分不清哪条新。
- **新事实落库后块会重排一次**：块建在首条消息，而上次会话的后台提取多半在那之后才入库；落库后下一个提示符处按新库重排（每会话至多一次，与话题漂移重排共用名额）。话题漂移的判定修了一处错：话题向量是均值但没归一化、余弦实际是点积，普通追问在第 2–3 轮就被判漂移，唯一一次重排名额被提前用掉。
- **推翻（`supersedes`）**：提取时把库里已有的事实行一并列给模型（最多 100 行），新事实若推翻其中某一条，回抄那一行的正文；入库时按正文逐字找到那一行、**软删除**——`description` 加 `superseded:` 前缀，行留在库里但不再注入、不参与查重。回抄对不上、指向置顶行、或这份存档比库里那条说法还早的，一律不动（宁漏勿错）。入库时打印 `[记忆更新] N 条旧说法被新说法推翻`；`/memory list` 里那些行的类型列显示 `superseded`，`/memory show` 标明状态，`/memory pin <id>` 恢复并置顶。两条护栏：一份**比那次推翻还早**的存档把旧说法原样再提一遍，不会把它救活（落库提示 `[未恢复]`）——比推翻晚的才算用户又亲口说了、照常恢复；新说法的 `supersedes` 指向它自己时不删。
- **压缩收走的用户原话进提取转录**：转录开头把保留块里的用户消息渲染成 `[user]` 行——此前压缩之后原始任务在转录里根本不出现。
- **关键词兜底只扫用户发言和会话笔记**，ASCII 触发词按整词、大小写不敏感匹配，兜底事实不写图谱；`/diagnose` 与 `/research` 的结果只报告、不入库。
- **按问题检索的门槛**（通道打开时才生效）：提问短于 12 字节不查（「继续」「好的」的向量只由几个通用二元组构成，召回的是噪声）；嵌入分词认中文标点（此前一整段中文是一个词，只看前 96 个字）、不再截断长词。词面检索的实测：合成样本（`scripts/memory-baseline.json`，18 个提问）在 0.20 阈值下召回 7 条、带回噪声 4 条——2026-12-30 更正：脚本此前把命中的相关记忆重复计进噪声，写作 11 条；真实样本见 `TODO.md` P55 B。同义改写召不回是词面方法本身的上限
- **模型可删记忆**：`MemoryForget` 工具（见 §5.3）。
- **健康信号**：`/memory` 显示「最近一次学到新记忆」的时间与待提取积压（份数、最老多久、几份在网关失败后重试、几份已放弃）；启动时积压里有失败重试或超过一天的存档提示一次；退出存档时如果提取正在失败，不再只说「转入下次启动后台执行」。

### 5.9 运行时检测

7 条规则（内存占用、API 限速、SQLite 完整性、上下文溢出 φ 阈值、任务健康 1-φ、网络连通、并发压力）。上下文规则按**当前模型真实上下文窗口**判定；同签名告警去重打印。`/context` 现场跑全部规则并给分级建议（可自动/需确认）；`/diagnose` 用 live 决策链（agent loop 7 阶段真实埋点）定位弱环节。

**2026-12-11 接上用起来**：原设计是一个后台线程每 30 秒跑规则——线程从未启动过（总线只允许主线程 emit），规则一直由 60 秒的健康检查在主线程驱动，但其中 5 条喂的是常量、永远"通过"。现在：

- 有真数据的规则：API 限速（真实 429）、上下文溢出（当前模型窗口）、**任务健康**（子代理扇出的成败，从事件环汇总）、**存储完整性**（记忆库每 10 分钟 `integrity_check` 一次）、**网络连通**（超时 / 连接被拒 / 被重置的次数）。
- 没有数据源的规则在 `/context` 里如实标"未启用"，不再显示成"全部通过"。**内存占用自 2026-12-29 起喂真 RSS**（macOS 当前常驻、Linux 峰值；Windows 仍无）：实测活会话 18–28 MB，上限 256 MB、80% 报警——一次 dispatch 泄 20 MB 的量级十几次才到。剩下的只有并发压力（在飞任务数没有便宜的读法）。
- 结果的去处：`[monitor]` 提示行、`/context` 的检测规则栏、退出存档的会话信号（哪些规则没过、各几次）、监控自己的计数。都按**事故**计：同一件事故的后续检查不重复提示、不重复计数、不重复发事件；`/clear`、`/resume` 归零。
- 口径（2026-12-11 审查修正）：任务健康看**两次检查之间**的子代理成败（用户按 Esc 取消的不算失败），不是整段对话的累计；健康检查跑之前先刷新上下文水位（此前读到的是上一个提示符的估值，上一回合刚压缩过就误报）；库完整性是三态（没查成——库忙——沿用上一次的结论，不报成"损坏"），两层库都查；`/context` 里写明哪些规则是现场算的、哪些沿用定时检查的结论、哪些没有数据源。
- 后台监控线程的几个函数删除（`start` / `stop` / `monitorLoop`——循环体里还有一句实参与 `emit` 签名不符、因从未被分析而没报错的调用）。

### 5.10 自诊断引擎

`/diagnose <你的质疑>`：live trace 优先（无查询时静态兜底），SelfDiagnostic 找 confidence < phi 的弱步骤，输出 root cause + 改进建议；喂实测指标（LLM 调用/429/工具错误/压缩次数/缓存命中/上下文水位）。 诊断结果**只报告、不入库**（2026-12-10 止噪批：此前把根因模板串存成一条 feedback 记忆，每次注入却没有指导意义）。

### 5.11 自主优化研究

`/research <topic>`：φ 生成 3 组查询并发搜索（Brave/DuckDuckGo）→ φ 浓缩筛选 → 兼容性×0.4 + 相关性×0.3 + 复杂度×0.3 加权 → ★ 推荐 + 理由。结果**只报告、不入库**（2026-12-10 止噪批：此前把未经核实的网页摘要存成一条 reference 记忆）。

### 5.12 操作记录与回滚 (Checkpoint)

- FileWrite/FileEdit 前 `trackEdit()` 自动备份原始文件到 `.ziv/checkpoints/`（SHA256 校验；新文件记"新文件"，回滚时删除）
- `/history` 查操作记录 → `/rewind` 列回滚点 → 预览影响 → 确认恢复（文件 + 对话双重回滚）
- **回滚点 = 一个工具批次**（2026-12-15）：同一轮里连续的几次编辑共用一份「这一批之前」的快照、在列表里是一个点。备份只在权限门放行之后才做（被拒的编辑不占快照）；报错的编辑如果什么都没改，不列为回滚点（此前对不存在的文件 `FileEdit` 失败会被记成「新建文件」，之后你在 ziv 之外建了这个文件，`/rewind` 到更早的点会把它删掉）。回到第 k 个点时文件与对话停在同一处（此前对话会多退一批）

### 5.13 MCP（stdio + Streamable HTTP 双传输）

```
/mcp install playwright        # 内置 registry：playwright/filesystem/memory/fetch/sequential-thinking
/mcp add <名> <command...>     # 自定义 stdio 服务器
/mcp add <名> http(s)://…      # HTTP 服务器（自动识别）
/mcp connect <名> / disconnect # 握手 + 工具桥接为 mcp__<名>__<工具>（走同一权限门，默认 ask）
/mcp list / remove
```

- 配置持久化于 `~/.config/ziv/mcp.json`（2026-12-15 起保存是读—改—写：`/mcp add` / `remove` 只动自己认识的字段，文件里别的键原样保留——此前整份从内存重建，不认识的字段每次都被冲掉）；子进程 env 全量继承，另可按服务器覆盖（见下）
- **mcp.json 的每个服务器条目**（2026-12-15 扩充，兼容 Claude / Codex 写法）：

  ```json
  {
    "mcpServers": {
      "fs":     {"command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"],
                 "env": {"TOK": "x"}, "timeout_ms": 120000},
      "remote": {"url": "https://example.test/mcp", "headers": {"Authorization": "Bearer …"}}
    }
  }
  ```
  `command` 是单个可执行（`args` 另给）或一整行命令（没写 `args` 时按空格切分，认引号）；`env` 覆盖继承来的同名变量；`headers` 是 HTTP 服务器的请求头（鉴权 Token）；`timeout_ms` 是这个服务器单次工具调用的上限（默认 120000）
- **调用超时 / Esc 取消 / 自动重连**（2026-12-15）：此前只有握手有看门狗——服务器在一次调用里挂住（等页面、慢查询、远端卡死），这批工具永远等不回来，Esc 停在「正在取消工具批次…」。现在：单次调用超过上限（默认 120s，`timeout_ms` 可调）或你按 Esc，服务器进程被终止、调用带着明确的错误返回，提示符处打一行黄色 `[MCP] …`；**下一次调用自动重连**（按需发生，用完整的握手预算）。重连失败：提示「已暂停」，60 秒内的调用快速失败并指路 `/mcp connect <名>`，之后隔 60 秒才再自动试一次。重连后工具清单变了会提示——新工具要 `/mcp connect` 重新桥接。HTTP 服务器同样带 20s 首字节 / 30s 空闲看门狗
- **启动自动连接**（v0.9.0）：配置过的服务器冷启动即握手桥接（短预算 3s，`ZIV_MCP_AUTOSTART_TIMEOUT_MS` 可调；`mcp_autostart: false` 或 `ZIV_MCP_AUTOSTART=0` 关闭）——不用再手敲 `/mcp connect`
- **readOnlyHint 权限**（2026-11-22 开关化）：MCP 工具的自宣 `readOnlyHint` **默认不采信**——所有 MCP 工具在 default 模式走 ask 门（hint 不可审计，防 fail-open）。`settings.json` 里 `"mcp_trust_readonly_hint": true` 可采信：RO-hint 工具按只读放行（default 免询、plan 模式可用）。**改动需重连 MCP 会话生效**（`/mcp connect` 或重启）
- **destructiveHint 进破坏性口径**（2026-12-29）：服务器**显式**声明 `annotations.destructiveHint: true` 的工具按破坏性处理——accept_edits 不再自动放行、auto 走两步口径（第一次拒、原样重发问你）、plan 照旧拒；此前所有 MCP 工具的破坏性标志恒为 false。**未标注的按非破坏性**（与 MCP 规范写的"缺省 true"不同——ziv 此前一直这么处理，不把没写 annotations 的工具一刀切收紧；要收紧请配 ask 规则）。两步口径对这类工具的键是"工具名 + 入参"
- **npx stdio 形态已可用**（2026-11-10 根治）：`/mcp add <名> npx -y <包名>` 直接拉起。旧版两个根因已修——读循环丢弃 peek 残余（>4KB 的 tools/list 响应尾部丢失 → 握手卡死至看门狗超时）+ 深层 spawn 孤儿（SIGKILL 杀不到 npx 的 node 子进程，现按进程组治理）。实测 `@modelcontextprotocol/server-memory` 9 工具全桥接
- **Streamable HTTP 的两处修正**（2026-12-15）：服务端先发通知（进度、日志）再发结果时，现在按请求 id 找那一条（此前拿第一条 JSON 当回复 → 调用失败）；`notifications/initialized` 作为通知发送、不带请求 id（此前带了，严格的服务端回 400）
- **Playwright 接入**（真机已验收）：终端起服务 `npx -y @playwright/mcp@latest --port 18931`，`/mcp add playwright http://localhost:18931/mcp`（注意 `localhost`——服务默认监听 IPv6）

### 5.14 Skill（Claude SKILL.md 兼容）

- 目录：`~/.config/ziv/skills/<名>/SKILL.md`（全局）+ `.ziv/skills/<名>/`（项目级，同名覆盖）
- frontmatter：name / description / when_to_use / **tools**（v0.9.0 起为**强制门**：声明后本回合只许清单内工具；空声明 = 不设限，老 skill 兼容）
- 调用：`/<技能名> [任务参数]`——触发时先打印预览（步数 + 声明工具），正文注入对话，`$ARGUMENTS` 占位替换；`/skills` 列出
- **管理命令族**（`/skill`）——不带子命令时出子菜单；`show` / `remove` 不带技能名时从已加载的技能里选（2026-12-10，交互终端；管道里仍打印用法）：
  - `/skill new <名>`——生成模板到项目级 `.ziv/skills/<名>/SKILL.md`（frontmatter 骨架 + 步骤示例）
  - `/skill show <名>`——查看全文
  - `/skill remove <名>`——确认后删除整个技能目录
  - `/skill reload`——**热重扫**：新增/删除/编辑技能即时生效（重建 system 提示清单并重注入会话，无需重启）
- **失败可见**：SKILL.md 读取失败、frontmatter 无效、缺 description 的目录不再静默跳过——`/skills` 列表带 `⚠ 未加载` 段逐条给出原因

### 5.15 tree-sitter 编辑后语法校验（v0.9.0）

FileEdit/FileWrite 之后自动对产物做语法校验（语言集：**Python / JavaScript / TypeScript / TSX / Java / Zig**，`util/treesitter.zig`）——编辑引入的语法错误当场暴露给模型自愈，不用等编译。不认识的语言静默跳过。语法依赖以源码形式内嵌 `deps/tree-sitter/`，musl 交叉编译恒定 `-O2`。

### 5.16 项目规则 ziv.md（2026-11-11）

ziv 的项目规则 = **`ziv.md` 单一事实源**（锚定根，ziv 可读写）；`AGENTS.md` / `CLAUDE.md` 为外来文件**只读识别**——仅作生成素材。三者**全大小写不敏感**（ziv.md/ZIV.md、agents.md、claude.md 都认）。

| 层 | 路径 | 说明 |
|----|------|------|
| 全局 | `~/.config/ziv/ziv.md` | 个人偏好，纯手写不自动生成，注入在前 |
| 项目 | `<锚定根>/ziv.md` | 项目规则，注入在后（更具体者靠后） |

**行为**：

- ziv.md 存在 → 注入之（独立 ContentBlock，system 块内），忽略外来文件
- ziv.md 缺 + 外来存在 → **自动生成**：外来内容整篇拼接进 `<!-- ziv:external -->` 标记区 + 专属节模板，明示一行（整篇拼接，确定性零丢失，不做 LLM 提炼）
- `/clear` 后规则块保留（规则不是会话状态；`/skill reload` 只换技能清单块，规则/计划/记忆/关键事实块原样保留）；**热重载**：编辑 ziv.md 后下一提示符按 mtime+size 检对自动重注入（`[ziv.md 已重载 · ~N tokens]`）
- 每层独立 4000 tokens 预算，超限 UTF-8 边界截断 + 可见尾注
- `ziv -p`（oneshot）同样注入（尾拼 system 字符串）但**不自动生成**（无头不在用户项目写文件）

**`/agents` 命令族**：`/agents`（状态）/ `init`（手动生成整合）/ `sync`（只刷新标记区内外来内容，**标记区外的专属规则永不被动**；无标记的旧文件备份 ziv.md.bak 后重生）/ `reload`（立即重读注入）。

规则文件进不进 git 自便：团队共享规则建议维护在 AGENTS.md（其他 agent 也认），个人/项目补充写 ziv.md 专属节——sync 标记区保证两边不打架。

---

## 6. 配置说明

### 6.1 配置文件层级

配置来自三层文件，后者覆盖前者（2026-12-09 对账更正：此前写作「5 层」，其中 `cli_args → 命令行参数` 与 `session` 两层从未实现——`config.zig` 文件头写明；命令行只有 `--version` / `--help` / `-p` / `--print`，不改任何设置）：

```
user_settings    → ~/.config/ziv/settings.json
project_settings → <项目根>/.ziv/settings.json
local_settings   → <项目根>/.ziv/settings.local.json
```

另外两类非文件来源：API Key 与网关地址在三层文件都没给时才回落环境变量（`OPENAI_API_KEY` / `OPENAI_BASE_URL` / `ANTHROPIC_API_KEY` / `ANTHROPIC_BASE_URL` / `BRAVE_API_KEY`；取自环境的字段不会写回文件）；其余字段取内置默认值。

**配置文件损坏时**（2026-12-14 起）：三层里哪一份读不出来、超过 1 MiB、或不是合法的 JSON 对象，启动时会打一行黄色提示（哪份文件、什么原因），并把它挪成 `<原文件名>.broken` 备份——里面的权限规则、钩子、模型设置这次全都没有生效，此前是静默忽略。交互会话另按**只读（plan）启动**（打开 `/mode` 选择器或 `/config` 看一眼就按 Esc 不会解除它——只有真的选了一档才解除），修好配置、改回原名后重启即恢复；等不及可以 `/mode` 显式切换。不挪的两种：读不出来的（内容可能完好，只是此刻读不到）、2 秒内刚被改动的（可能正被别的工具写到一半）；已有的 `.broken` 不被盖掉，新备份带时间后缀。会话中途改坏的文件只提示、**不重新加载**（沿用之前的设置）、不挪。`-p` 没有界面：写 stderr 与 `ziv.log`，同样挪备份，不强制只读。

**保存写回哪一层**（2026-12-10）：运行时改设置（`/mode` `/style` `/effort` `/model` `/config`…）照旧写用户层 `settings.json`；如果项目层或本地层文件里**已经写了**这个键，再把它同步写成当前值——否则下一次热重载会被那一层盖回去，菜单却已经说了「已保存」。只动那一层里已有的键（不往可能入库的 `.ziv/settings.json` 里加新键、更不会带进 API Key）；值没变不重写；JSON 坏的文件不碰。

**各归各层**（2026-12-15）：

- **保存只写归用户层的键**。被项目层 / 本地层给出的键不写进 `~/.config/ziv/settings.json`——它们归那一层管，运行时的改动由上面那条写回去。此前是把三层合并后的整份设置写回用户层：在带 `.ziv/settings.json` 的仓库里按一次 Ctrl+O，项目层的 `hooks` / 规则 / `permission_mode` / `system_prompt` 就被永久写进全局配置、带到所有项目。
- **规则表与钩子跨层合并**（此前是整表覆盖）：三层文件里的 `allow_rules` / `deny_rules` / `ask_rules` 与 `hooks` 全部生效，不是「项目层写了 `deny_rules`，用户层的就消失」。项目层想收紧，用 `deny` / `ask` 规则（它们在管线里优先于 allow）；想放宽某个被上层拒绝的操作，只能改那一层的规则。保存用户层时只写来自用户层的条目（`a` 学到的规则落在用户层）。
- **文件里不认识的键原样保留**（顶层与 `api_keys` 里的未知键、未知子键）——此前任何一次保存都会把它们冲掉。

（项目级两层的「项目根」= 2.3 节的锚定根——子目录启动共享上级项目的配置。）

**热重载（即时生效）**：每个提示符处校对 settings 文件内容指纹，外部编辑即整包重载并打印 `[settings reloaded | mode: …]`。即时应用：`permission_mode`、`allow/deny/ask_rules`、`api_keys`（provider 缓存失效重建）、`max_tokens`。`system_prompt` 烘焙进会话历史，重载后需 `/clear` 或重启。

### 6.2 配置文件格式

`~/.config/ziv/settings.json`：

```json
{
  "permission_mode": "default",
  "default_model": "gpt-4o",
  "default_backend": null,
  "max_tokens": 16384,
  "output_style": "default",
  "tool_output_display": "key",
  "reasoning_effort": "auto",
  "mcp_autostart": true,
  "auto_fix": true,
  "auto_deep_compact": true,
  "agent_loop_limit": 50,
  "context_window": 0,
  "memory_budget_tokens": 1200,
  "subagent_concurrency": 4,
  "checkpointing_enabled": true,
  "system_prompt": null,
  "api_keys": {
    "openai": "sk-...",
    "openai_base_url": null,
    "anthropic": "sk-ant-...",
    "anthropic_base_url": null,
    "brave": "BSA-...",
    "ollama_host": "http://localhost:11434"
  },
  "hooks": {
    "PreToolUse":  [{"matcher": "Bash", "command": "./guard.sh"}],
    "PostToolUse": [{"matcher": "FileEdit", "command": "make lint"}]
  },
  "allow_rules": ["Bash(git status)", "Bash(git log)", "FileRead"],
  "deny_rules":  ["Bash(rm -rf /)", "Bash(dd if=/dev/zero)"],
  "ask_rules":   ["Bash(curl *)"]
}
```

#### 配置项说明

| 配置项 | 类型 | 默认值 | 说明 |
|--------|------|--------|------|
| `permission_mode` | string | `"default"` | 权限模式: default/accept_edits/plan/bypass/dont_ask/auto |
| `default_model` | string | `"gpt-4o"` | 默认 LLM 模型 |
| `default_backend` | string | null | 显式后端覆盖（"openai"/"claude"/"ollama"）——自定义模型名（glm-4.6 等）路由到已配网关，压过名字检测 |
| `max_tokens` | integer | `16384` | 单次响应输出上限 (1-128000)。思考型模型的思考 token 计入此预算；耗尽时自动翻倍重试（上限 32768） |
| `output_style` | string | `"default"` | 输出风格：default / **concise**（结果优先：省略开场白/过程叙述/结尾复述）；`/style` 命令或 **Ctrl+T** 快捷键切换，`/config` 菜单可选；非法值回落 default |
| `tool_output_display` | string | `"key"` | 工具过程输出显示档（2026-12-09 三态）：**full** 完整过程（≤50 行 + 8 KiB，超出打截断标记）/ **brief** 前 3 行 + 折叠标记 / **key** 关键链路（工具体 0 行、调用头单行摘要、diff 不展开——只留 `⏺ 头行 + 耗时`、状态行与最终回复；错误结果与 `/run` 强制至少 brief，报错永远可见）。**Ctrl+O** 循环切档即写盘（提示符与回合中都可按），`/config` 有同名项，热重载即时生效；非法值回落 key。完整输出始终可 `/last` 回看 |
| `reasoning_effort` | string | `"auto"` | 推理强度（2026-12-06）：**auto**（首轮 high / 工具轮 low / 工具结果有报错后升 high / plan 模式每轮 high / 子代理续轮在读到 ≥ 6 KiB 的工具结果后升 high（2026-12-10，经验值、没有真模型基准）/ 思考过头时提醒，写文件的那一轮不算；普通续轮单轮思考超过 8,000 token 当场中止并带提醒重发——2026-12-08 起，此前 10,000）/ `max`（不发参数，= 原行为）/ `high` / `low`；`/effort` 选择菜单或 `/config` 切换；非法值回落 auto。**记忆提取 / 压缩摘要 / 反思 / 权限分类器等辅助调用恒为 `low`，不看档位**（2026-12-10：实测 `high` 与默认档都把 2048 的输出上限烧在推理上截断，提示语压不住）。主循环每回合读、子代理每次 dispatch 读——会话中途换档即刻生效。仅对认 `reasoning_effort` 的模型生效（GLM-5.2+；其它网关 400 后本会话自动停用）。真模型基准（每档 3 次，2026-12-06）：auto 9/9 完成、max 6/9；中位墙钟 auto/max——修测试 28 s/30 s、优化 212 s/500 s（max 三次全部超时）、写模块 116 s/186 s。思考强度只在「调研空转」型任务上带来 2 倍以上，修 / 写类要再快得靠减少轮数——见 `scripts/bench/README.md` 与 TODO P46 |
| `mcp_autostart` | boolean | `true` | 启动自动连接已配置的 MCP 服务器 |
| `auto_fix` | boolean | `true` | 自动错误恢复（429/超时退避重试、溢出自动压缩）；关 → 不重试，回合以一行红标签结束（**没有选择器**——它自 2026-11-13 起是死代码，`/config` 里「关（直接出选择器）」的文案过时） |
| `auto_deep_compact` | boolean | `true` | 上下文压力下自动 LLM 提炼压缩（摘要+最近轮原文）；关 → 压力直落 φ 截断 |
| `related_memory_retrieval` | boolean | `false` | 按问题检索：每回合拿当前消息再查一遍记忆库，字面相近的走请求尾注。默认关（2026-12-11，真实数据上带回的几乎全是噪声，TODO P55 B）；记忆块不受影响 |
| `agent_loop_limit` | integer | `50` | 每回合 LLM 迭代上限（clamp 1..200）；到限预填「继续」 |
| `context_window` | integer | `0` | 模型上下文窗口覆盖（tokens，0=按内置表估；Ollama 表内值 8192）。**Ollama 请求带 `num_ctx` = 这个有效窗口**（2026-12-15）：此前不传，服务端按自己的默认值（新版 4096）开上下文，对话过了服务端上限开头被悄悄截掉、ziv 这边还没到压缩线；注意 Ollama 服务端读的环境变量是 `OLLAMA_CONTEXT_LENGTH`，不是 `OLLAMA_NUM_CTX`。表外模型一律被按 32K 算（真窗口更大 → 会话被过早压缩）；表内但实际窗口更小的变体会撞 400——显式配置最准。提示符 % 与压缩梯子共用此口径（2026-11-15） |
| `memory_budget_tokens` | integer | `1200` | 跨会话记忆注入预算（200-8000，/config 可调） |
| `subagent_concurrency` | number | `4` | agent 工具并发 worker（clamp 1..10，1=串行）；写型 dispatch 恒串行不受此值影响 |
| `max_snapshots` | integer | `100` | 最大快照数量 |
| `checkpointing_enabled` | boolean | `true` | 操作记录与检查点 |
| `system_prompt` | string | null | 自定义系统提示词（null 用内置默认） |
| `api_keys.openai` / `openai_base_url` | string | null | OpenAI Key / 兼容网关地址（env：OPENAI_API_KEY / OPENAI_BASE_URL） |
| `api_keys.anthropic` / `anthropic_base_url` | string | null | Anthropic Key / 兼容网关地址（env：ANTHROPIC_API_KEY / ANTHROPIC_BASE_URL） |
| `api_keys.brave` | string | null | Brave Search Key（env：BRAVE_API_KEY） |
| `api_keys.ollama_host` | string | `"http://localhost:11434"` | Ollama 服务地址 |
| `hooks` | object | null | M6 外部钩子（见 5.4；env 来源的 secret 永不落盘） |
| `allow_rules` / `deny_rules` / `ask_rules` | string[] | [] | 权限规则（ask 强制确认，bypass 不豁免；链式命令分段匹配） |

#### 环境变量

| 变量 | 默认 | 说明 |
|------|------|------|
| `OPENAI_API_KEY` / `OPENAI_BASE_URL` | — | OpenAI 后端凭据/网关 |
| `ANTHROPIC_API_KEY` / `ANTHROPIC_BASE_URL` | — | Anthropic 后端凭据/网关 |
| `BRAVE_API_KEY` | — | Brave 搜索 |
| `ZIV_LLM_TIMEOUT_MS` | 180000 | LLM 请求**空闲**看护狗（距上一字节无数据才算超时；下限 1000） |
| `ZIV_TTFT_TIMEOUT_MS` | 30000 | 首字节预算（预算随请求体伸缩；连败三次回合以红标签结束——不弹选择器；下限 5000） |
| `ZIV_AGENT_TOOL` | 1 | `0`/`false` 关闭 agent 子代理工具 |
| `ZIV_MCP_AUTOSTART` | 1 | `0` 关闭 MCP 启动自动连接 |
| `ZIV_MCP_AUTOSTART_TIMEOUT_MS` | 3000 | 自动连接握手短预算 |
| `ZIV_EXIT_EXTRACT_MS` | 0 | 退出记忆提取档：0 = 延迟档（默认，零 LLM 等待；有模型时只存档转录、下次启动后台 LLM 提取，没有模型时走关键词提取）；>0 = 同步等待死线（ms） |
| `ZIV_TRACE` | 1 | 回合决策链落盘 `.ziv/traces/*.jsonl`；`0` 关闭 |
| `ZIV_LOG` | notice | 日志级别 debug/info/warning（`2>ziv.log` 查看） |
| `ZIV_CRON_SCALE` | 1 | 定时任务时间线压缩倍数（仅测试） |
| `ZIV_DDGO_URL` / `ZIV_BRAVE_URL` / `ZIV_SEARXNG_URL` | — | 搜索后端 URL 覆盖（测试/代理） |

### 6.3 代码中配置

```zig
// OpenAI
const openai_cfg = llm.OpenAIConfig{ .api_key = "sk-...", .model = "gpt-4o" };
var openai = llm.OpenAIProvider.init(allocator, openai_cfg);
const provider = openai.toProvider();

// Ollama (本地)
// .num_ctx 可选（0 = 不发）；ziv 自己的三处构造都填有效窗口
const ollama_cfg = llm.OllamaConfig{ .model = "llama3.2", .base_url = "http://localhost:11434" };
var ollama = llm.OllamaProvider.init(allocator, ollama_cfg);
const provider = ollama.toProvider();
```

数据库路径（经项目根锚定落在 `.ziv/memory.db` / `sessions.db` / `index.db`，见 §2.3；2026-12-09 对账更正：此前写作 `data/ziv.db`，该路径在源码里不存在）、定时任务间隔（`task/cron.zig`）、工作记忆容量（`memory/working.zig` max_entries）均为源码级配置。（同句曾列「线程池并发」——线程池已退役，见 §5.7。）

---

## 7. 项目结构

### 7.0 目录概览

| 文件/目录 | 说明 |
|---|---|
| `build.zig` | Zig 构建配置（SQLite / sqlite-vec / utf8proc / tree-sitter 全部编进模块） |
| `build.zig.zon` | 包声明：版本号与 `src/util/version.zig` 同口径、`minimum_zig_version` 与 §1 环境要求同口径 |
| `DESIGN.md` | 设计文档（含对账表 v4） |
| `USAGE.md` | 本文件 |
| `TODO.md` | 待办事项 |
| `docs/` | 专题文档（tui-architecture / ziv-project-root / harness-efficiency-plan / config-ux-design / bug-patterns / ziv-roadmap 等） |
| `scripts/` | 开发脚本：`pty_suite.py`（100 个场景的 pty 端到端测试，TUI 行为改动的验收标准）、`bench/`（真模型效率基准：录制代理 / pty 驱动 / 沙盒 / 分析）、`memory_baseline.zig` + `memory-baseline.json`（记忆检索的词面基线：`zig run --dep emb --dep math -Mroot=scripts/memory_baseline.zig -Memb=src/util/embedding.zig -Mmath=src/math/mod.zig`；加 `-- --tune` 用黄金分割搜索直接找最优阈值（2026-12-30，DESIGN §一 的黄金分割第一次有了消费者：在 [0.05, 0.80] 上最小化"漏掉的相关 + 混进的噪声"，连同分平台两端一起打出；合成样本上得 ≈0.263，与 6 点网格的 0.25 同分））、`worth_check.zig`（入库前过滤在标注样本上的成绩：`zig run --dep worth -Mroot=scripts/worth_check.zig -Mworth=src/memory/worth.zig -- <样本.json>`；样本是 `{"content","label":"keep|junk"}` 数组，真实记忆行不进 git） |
| `release.sh` / `deps/` | 出包脚本（多目标交叉编译）与 vendored C 依赖（sqlite3 / sqlite-vec / tree-sitter / utf8proc） |

完整目录导览（含 git 跟踪状态、`.ziv/` 内部布局）见 `docs/repo-layout.md`。**CI**（2026-12-29 起，`.github/workflows/ci.yml`）：macOS(arm64) + Ubuntu 上 `zig build` + `zig build test`、五个发布目标交叉编译；pty 套件先只在 macOS runner 上跑、且为 advisory（`continue-on-error`，S1 用 BSD 语法 `stty -f`、S87 已知偶发超时），稳定后转硬门。`zig build test` 里带两条结构护栏（`tests/guards.zig`）：目录级 import 图（R1-R5，带只减不增的基线）与命令目录 ↔ dispatch 一致性。

### 7.1 源码结构（`src/`）

| 子目录 | 用途 |
|---|---|
| `llm/` | LLM 后端（Claude/OpenAI/Ollama、流式、压缩） |
| `tools/` | 21 内置工具 + 注册器 + 权限 + 编排 + agent 派发（+ 会话笔记存储 notes_store、记忆行快照 memory_search） |
| `agent/` | 子代理执行器（subagent）+ -p 一发模式（oneshot） |
| `turn/` | 回合子系统：**loop（回合循环 runTurn，2026-12-30 从 repl.run 搬出）** / pressure（上下文压力梯子）/ error_recovery（退避梯子 + classifyFailure 失败分流）/ takeback（Esc / ↑ 撤回、粘图收回）/ wait（可中断退避等待）/ overlay（请求尾注 / 临时叠加层）/ stream（流式+工具头）/ tools（执行+LastTools+显示档）/ history（压缩、折叠、事实块、保留块、plan 块、环境块）/ ask（权限门） |
| `commands/` | 斜杠命令：dispatch（1675 行、37 分支的 `else if` 分发链）/ config_menu / history_cmds |
| `session/` | session_store（sessions.db）/ model_switcher / input_history / **memory_ops**（提取、cron 任务体、`/memory` `/research` `/diagnose` 命令体） |
| `hooks/` | 外部钩子：PreToolUse / PostToolUse（三个工具执行口齐全）+ Stop / PreCompact / SessionStart 生命周期钩子（仅 REPL）。PreCompact 所有压缩路径都触发（摘要式的三条经 `compactHistoryKeep`；`/compact phi` 在 `compactHistoryPhi` 里；自动梯子的 φ+slim 兜底在 `maybeCompact` 里；上下文溢出应急在 repl 的调用点——2026-12-12 / 14 分两次补齐）；没什么可压的时候不触发。**钩子失败语义是 fail-open**：PreToolUse 超时、非 0/非 2 退出、启动失败都放行，只有 `exit 2` 阻断——不要把它当安全边界（2026-12-14 起不再静默：这几种情况会在下一个提示符打一行黄色 `[钩子异常] …已放行`，同一条只提示一次；`ziv -p` 里写 stderr 与 `ziv.log`） |
| `mcp/` | MCP 客户端（stdio + HTTP） |
| `skills/` | SKILL.md 加载器 + 工具门 |
| `task/` | MPSC / 事件总线 / cron（线程池已退役，见 §5.7） |
| `storage/` | SQLite / 向量存储 |
| `memory/` | 三层记忆 + 反思 + 提取 + 事实查重（fact_dedup） |
| `knowledge/` | 知识图谱 graph + Web 搜索 search + 代码索引 code_index（FTS5） |
| `runtime/` | 检测规则 / 监控 / 自诊断 / 决策链 |
| `research/` | 优化研究引擎 |
| `checkpoint/` | 文件快照 / 操作日志 / 回滚引擎 |
| `math/` | pi/e/phi 算法 |
| `util/` | 50 个文件（lineinput 多行编辑器 + live-region 协议，5608 行、menu、zivroot 锚定、uwidth utf8proc 宽度、treesitter、turn_clock 遥测、llm_watchdog、env_context 会话环境块（2026-12-29 搬到 tools/——它要执行 Bash/DirTree；attachment 收件箱搬到 task/）） |
| `tests/` | E2E（agent_e2e）+ 集成测试 |
| `config.zig` | 设置加载/保存（三层文件 + 环境变量兜底 + 默认值；见 §6.1） |
| `repl.zig` | REPL：启动装配 + 提示符循环 + 回合收尾 + TUI v2 状态机；2180 行（2026-12-30 P65 Phase A–C 后；此前 4660 行、`run()` 一个函数 2960 行）。回合循环在 `turn/loop.zig`，下层对它的反向依赖为零（护栏 R1 基线为空） |
| `system_prompt.zig` | 系统提示词（输出风格/工具清单动态生成） |

---

## 8. 当前状态与待完成项

### 已完成（关键里程碑）
- 数学核心 / comptime 工具系统 / 多 LLM 后端 / SSE 流式 / SQLite+向量 / 三层记忆 / 反思+提取 / 异步任务 / 运行时检测 / 自诊断 / 6 种权限模式 / 消息压缩 / 五层配置 / checkpoint 回滚（v0.3-v0.5）
- 完整 Agent Loop、工具自动调用、记忆闭环（v0.5-v0.6）
- 事件循环重构、稳定性批次（看护狗/TTFT/Bash 治理/raw 终端）（v0.7）
- 会话恢复、提炼压缩梯子、错误选择器+auto_fix、后台任务、WebFetch、/tasks /last /trace、前缀缓存观测、子代理白名单/fork/max_turns、代码索引 FTS5、/config 重设计、TUI 可读性批次（v0.8.0）
- utf8proc 宽度、sqlite-vec 语义去重、项目根锚定、MCP autostart、Skill 工具门、Hooks、-p 模式、tree-sitter 校验、退出零等待（v0.9.0）
- TUI v2 框架、Concise 风格、全能力子代理、UTF-8 清洗、工具清单动态生成（v0.9.1）

### 已知边界
- `/rewind` 序号/y-N 在管道模式消费后续行——交互模式使用（设计内）
- 规则表跨层合并后，项目层**不能**再靠「写一张自己的 allow 表」去掉用户层的 allow 规则（要收紧用 deny / ask）——2026-12-15 起的口径
- MCP 自动重连只恢复连接与工具清单；服务器的工具列表变了，新工具要 `/mcp connect` 重新桥接
- MCP：`@playwright/mcp` 等少数 npx 服务器在 ziv 原生 spawn 下握手卡住——用 HTTP 接入（终端起服务 `npx -y @playwright/mcp@latest --port <端口>`，再 `/mcp add <名> http://localhost:<端口>/mcp`）；其余 npx 形态 v0.9.2 起已可用（见 §5.13）
- Workflow 编排（M5）目前为语法 spike（docs/workflow-spike.md），未产品化

---

## 9. 使用前须知

### 9.1 能用吗？

**能用。** 编译、启动、工具执行、模型切换均正常。不配任何东西也能启动——config 加载对文件不存在做了容错处理。

### 9.2 使用前需要配置什么

什么都不配也能启动。要和 LLM 对话需要至少配一个后端：

| 后端 | 配置方式 | 说明 |
|------|----------|------|
| **Ollama**（最简单） | 本地安装 Ollama，`ollama serve`，`ollama pull llama3.2` | 免费、离线、模型质量一般 |
| **OpenAI** | `export OPENAI_API_KEY=sk-...` 或 `/config` 设置 | 需要 API Key；`OPENAI_BASE_URL` 可指向兼容网关 |
| **Anthropic** | `export ANTHROPIC_API_KEY=sk-ant-...` 或 `/config` 设置 | 需要 API Key；`ANTHROPIC_BASE_URL` 同上 |

自定义网关模型（glm/deepseek 等）：配好对应 base_url + key，`/model glm-4.6` 时选后端，或 settings.json 直接设 `default_backend`。

**不配 API Key 也能用**：`/run` 直接执行工具不需要 LLM，文件读写、搜索、Bash、后台任务等工具都能正常工作。

## 10. Windows 支持（2026-11-12，beta）

**平台决策**：PowerShell（Bash 工具的 shell）· 仅 Windows Terminal · windows-gnu（mingw 交叉编译，无需 Windows 机构建机）。

| 主题 | 行为 |
|------|------|
| 安装 | `ziv-v<版本>-x86_64-windows-gnu.zip` 解压后运行 `install.ps1`（用户级装到 `%LOCALAPPDATA%\Programs\ziv` 并加 PATH，免管理员；`-Uninstall` 卸载）。**默认执行策略会拦脚本**：`powershell -ExecutionPolicy Bypass -File .\install.ps1` |
| 目录 | 全局配置 `%APPDATA%\ziv\`（settings.json / mcp.json / skills / ziv.md）；项目数据仍在工作目录 `.ziv\` |
| Shell 工具 | PowerShell（`-NoProfile -NonInteractive`）；进程治理 = Job Object（杀树语义等价 posix kill(-pgid)）；PowerShell 转义（`'`→`''`） |
| 终端 | UTF-8 代码页自动设置（CP65001）；kitty 键盘协议/粘贴折叠/CSI 与 macOS/Linux 同一套字节流逻辑；Ctrl-C 双击退出（1 秒窗口）同 |
| 输入法/中文 | 控制台输入输出均 UTF-8 |
| MCP | stdio 形态暂未支持（M3 批次）；HTTP 形态可用 |
| 已知边界 | Ctrl-Z 挂起无（Windows 无作业控制）；老 conhost 不保证（VT 处理已尽力启用） |

**移植架构**：`util/wincompat.zig`（平台缝：sleep/poll/kill/管道/锁/pid）+ `util/termio.zig`（终端原语：raw/poll/尺寸/VT init）+ `util/winproc.zig`（Job Object 树杀）。posix 侧逐字平移原行为，双平台共用同一调用方代码。
