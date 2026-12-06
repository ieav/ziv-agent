# ziv 效率基准（scripts/bench）

用真模型量 ziv 做一类任务要多久、时间去哪了。2026-12-06 建立：起因是
「运行太慢」的排查——真实会话里 98% 的墙钟在 LLM 调用上，但 LLM 调用
本身慢在哪（思考？网关排队？往返次数？）只有端到端实测能回答。

## 它做什么

```
ziv ──► 录制代理（proxy.py）──► 智谱网关
          │ 记每个请求：到首字节 / 首 token / 总时长、
          │ prompt / completion / reasoning / cached tokens、本轮发出的工具调用
          ▼
     $TMPDIR/ziv-bench-runs/<tag>/<task>/proxy.jsonl + reqs/NNNN.json（请求体，不含请求头）
```

每个任务一份全新的沙盒项目 + 全新的 HOME（真实 settings.json 的副本，只改
网关地址和 `reasoning_effort`；项目级 `.ziv/settings.json` 设 bypass，免去
y/N 交互——权限门是人的时间，不影响模型看到的上下文和轮数）。驱动器在
pty 里敲入任务、等回合结束、退出，然后用**项目自己的判据**验收：

| 任务 | 场景 | 验收 |
|---|---|---|
| t1 | 修 2 个失败测试 | `python3 -m unittest` 退出码 0；测试文件未改 |
| t2 | 把 O(n²) 的 `parse_orders` 优化到 0.4 s 内 | 测试全过 + `benchmark.py` 退出码 0；测试与 benchmark 未改 |
| t3 | 新写折扣码模块并接入购物车 | 测试全过（含验收测试）；`shoplite/discounts.py` 存在；已有测试未改 |

沙盒源码在 `sandbox_src/`（ShopLite：约 2600 行 Python，`parse_orders`
在第 383 行、`checkout` 在第 396 行、被改的报表函数在第 863 行——都落在
400 行读窗的第二页，贴近真实项目）。

## 怎么跑

```bash
cd agent && zig build                                   # 被测二进制：zig-out/bin/ziv

# 空跑（mock 网关，零额度）：验证管线本身
python3 scripts/bench/driver.py --tag dry --tasks t1 --effort auto --fake

# 真跑（消耗额度，见下）
python3 scripts/bench/driver.py --tag auto --tasks t1 t2 t3 --effort auto
python3 scripts/bench/driver.py --tag base --tasks t1        --effort max

# 出表：每轮做了什么（读 / 改 / 跑命令 / 收尾）、耗时、思考 token
python3 scripts/bench/analyze.py base auto

# 单变量对照：把某个真实请求原样重放，只改 reasoning_effort
python3 scripts/bench/replay.py --req "$TMPDIR/ziv-bench-runs/base/t3/reqs/0009.json" --efforts low max

# 重复验证的汇总：标签取 val-<档位>-<轮次>（如 val-auto-1），每格一行——通过率、
# 每跑墙钟、中位倍数、护栏提醒 / 截断次数
python3 scripts/bench/driver.py --tag val-auto-1 --tasks t1 t2 t3 --effort auto --timeout 500
python3 scripts/bench/summarize.py
```

空跑也能走通「回合没做完」的超时路径：`--fake --fake-delay 3 --timeout 1`。

## 驱动器怎么结束一跑

- 回合自己做完（出现 ✓ 完成）：编辑框是空的，敲 `/quit`，等 Goodbye。
- 回合没做完（超时 / 停滞）：**不发 Ctrl-C 再敲命令**。Ctrl-C 会把输入撤回
  编辑框，之后敲的 `/quit` 被拼在任务文本后面，回车成了一条新消息——2026-12-06
  的一次重复验证因此多跑了一整个回合。改为直接 SIGTERM（ziv 的处理器恢复
  终端后退出），20 秒内没退再 SIGKILL。
- 等退出期间持续读终端，且最多等 30 秒：被 SIGKILL 的 ziv 在没人读它的控制
  终端时会卡在内核的退出流程里（状态 E），直到主端关闭。
- 验收子进程（unittest / benchmark）有超时（180 s / 120 s）：模型改出死循环
  时驱动器不会跟着挂住，该跑按不通过计。

运行目录默认在系统临时目录（`$TMPDIR/ziv-bench-runs`），**不能放进任何
ziv 项目树**——ziv 会向上找最近的 `.ziv/` 做项目根，沙盒落在仓库里就会挂到
仓库自己的 `.ziv` 上（读它的记忆、写它的会话库）。驱动器发现这种情况会直接
拒绝。

`--effort` 写进临时 HOME 的 settings.json，就是 `/effort` 会选的那个值
（ziv 自己发 `reasoning_effort`；代理默认原样转发）。

## 读结果

- `analyze.py` 的表：每轮的 `kind`（read / edit / bash / final）、`1sttok`
  （到首 token 的等待）、`total`、`think`（思考 token）、`cached`，以及这
  一轮发出的工具调用。末尾一行把回合拆成「等首 token」与「生成」两段。
- `result.json`：墙钟、LLM 调用数、token 账、验收结果、改动文件、冻结行。
- 每次真跑都是单次采样，模型行为有波动——下结论前同一条件至少跑两次。

## 真跑的纪律

- **额度**：一次三任务约 15–40 次请求（默认强度下 t2/t3 可能到 20 次）。
  跑之前向用户报预计次数。
- **账户并发**：智谱按账户限并发（429 / 错误码 1302）。同一账户上别的客
  户端在生成时，基准的请求会被拒——代理会按 3/6/10/15/20/30 秒等待重发，
  等待时间不计入时延（`rate_limit_wait_ms` 单列）。最稳妥是跑基准期间别
  在同一账户上生成。
- **密钥**：驱动器只读 `~/.config/ziv/settings.json`，把副本写进临时
  HOME（0600）。**用完即删由代码保证**（2026-12-06 复查修复：此前 finally
  只收 pty 和代理，目录留在 `$TMPDIR/ziv-bench-runs/<tag>/<task>/home/`，
  这句话靠人手兑现）：`run_task` 的 finally 和 `main` 每个任务结束后各删
  一次；`--fake` 空跑根本不读真实 settings（写的是 `sk-fake`）。代理只
  转发 `Authorization` 头，从不记录。`reqs/` 里只有请求体。

## 已知边界

- 沙盒是几百到上千行的 Python 项目；大型 Java/Vue/Zig 代码库上的表现要
  另外测（任务模板可以照 `make_sandbox.py` 的方式加）。
- 代理到网关多一跳本地转发（约 1 毫秒），时延对比不受影响，绝对值略高。
- `replay.py` 绕过 ziv 直接打网关：请求体来自真跑的 `reqs/`。
