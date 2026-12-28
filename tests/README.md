# ailisp 测试集与验证规范

中文 | [English](README.en.md)

目标：**用确定性单测 + 离线回放 + 跨模型基准把 4 根柱子做实**，而不是靠“肉眼看 demo”验收。这也是 ailisp 区别于 Pel 的核心工程原则——**Pel 零评测，我们用可复现的证据说话。**

---

## 两个层级

| 层级 | 内容 | 通过标准 | 是否需要模型 / 网络 |
|---|---|---|---|
| **A 层：确定性单测** | `safe-eval` 安全边界、schema 校验/重试、readtable/JSON/模型解析、`repel` 条件恢复、`fallback`/`intent`/`nl`/`parallel`、MCP 适配器、SKILL 解释器/linter/自愈、`tree-search`/`mcts` 搜索与评分器、合同驱动编程 agent（沙箱/SLA/定时发信/行号编辑） | **100% 精确通过**（`246/246`，纯函数 / 静态检查 / `mock-model`） | 否（纯 SBCL） |
| **B 层：离线回放 & 实盘基准** | `record`/`replay` 录制的 live agent 流、实时 agent/RAG/SKILL/search 验证、BFCL v3 与组合性头对头基准 | 离线回放 **3/3 逐字一致**；实盘/基准汇报准确率、调用次数、token 与延迟 | 回放否；实盘/基准需 `hiai-core` |

> 核心原则：**凡是机制层能精确测的（安全沙箱、schema、条件恢复、搜索图、协议编解码、评分器）全部进入 A 层，绝不依赖外部模型**；真实模型的端到端表现通过 `record/replay` 锁定进 CI，并用实盘基准做跨模型对照。

---

## 确定性策略（对抗 LLM 不确定性）

- **离线 CI 闸（`make ci`）**：`make test`（246 条确定性单测）+ `make replay`（3 条录制 live 流离线复现），零网络、零模型、秒级完成。
- **Record / Replay（`src/replay.lisp`）**：在 `chat` 多态边界拦截；`record-model` 按 `(messages + params)` 为键把每次（请求 → 响应）录进 `tests/fixtures/*.lisp`，`replay-model` 离线按序复现（支持重试/重复键）。
- **基准公平性口径**：
  - `make bench`（n=16）：s-expr 与 JSON 使用完全对称的格式中性工具签名与类型占位符（`temp 0`）。
  - `make bfcl`（真实 BFCL v3 simple，支持 `N=40` / `N=400`）：统计 completion tokens、布尔多写法等价、可选参数 `null` 公平对齐。
  - `make compose`（19 题多步 + 控制流）：`plan-execute` vs 同模型 content-JSON 顺序工具链（布尔 `NIL` 统一回传 `"false"`）。

---

## 目录与 19 个确定性测试集（总计 246 条）

```text
tests/
  README.md                  ← 本文件（测试集总览）
  README.en.md               ← 英文版测试集总览
  runner.lisp                ← 统一测试运行器（run-all / deftestset）
  unit/                      ← A 层确定性单测（19 个文件，246 条用例）
  fixtures/                  ← B 层 record/replay 录制流（3 条 live 流）
    react-weather.lisp       ← ReAct 工具调用完整流
    build-ssq.lisp           ← 增量构造 build-agent 完整流（结果 = 1794）
    solve-tcp-udp.lisp       ← 递归分治 solve 完整流
```

### `tests/unit/` 明细

| 测试集文件 | 用例数 | 覆盖模块与验收重点 |
|---|---:|---|
| `safe_eval.cases.lisp` | 34 | **柱子①**：白名单放行、越权/危险符号拒绝、`lambda` `&optional`/`&key`/`&aux` init-form 逃逸拦截、`quote`/点对/向量藏函数走私拦截、畸形列表防崩溃、禁止读写宿主 special 变量、`:cl`-only builtins、Lisp-1 裸高阶函数名规整、超时与 `:cost-per-call` 预算 |
| `coder.cases.lisp` | 34 | 两阶段合同驱动 EDA 编程 agent：工作区路径逃逸拦截、原始代码块/四反引号/截断拒写、`*coder-readtable*` 与 `--strict` 可拆卸兼容层、合同存取/校验/`cd /workspace` 拦截、Phase 1 协商与 Phase 2 自愈验收、`write_scope`/算力/墙钟/截止时间 SLA、断点预检、`read_file` 关键字参数、`edit_file` 尾随空白与行号区间替换、多命中行号、`;;; END` 回合边界、交付报告与邮件钩子 |
| `eval.cases.lisp` | 28 | `{}` map 求值、`*settings*` / `with-settings` 深合并、`s2b`/`b2s`、投票/反思/多 agent/Wolfram/分治、`*ailisp-data-readtable*` 阻断 `#L`、RFC 8259 JSON 转义、MCP 跳过通知、SQL 注释/字符串安全门、`<think>` 剥离、`%pick-model-id` 活跃模型解析、`%openai-params` 正温自动种子 |
| `skill.cases.lisp` | 25 | Cadence SKILL 求值器（递归/循环/列表/字符串/算子别名）、一元 `minus` 与 `sprintf` 首参报错、C 风格 `fn(a b)` 规范化、行级括号诊断（精准定位提前闭合的 `let` 行）、正文括号公式跳过、末尾悬空 `)` 防截断、mock 自愈闭环 |
| `search.cases.lisp` | 15 | `tree-search`（best-first / beam）、`mcts`（UCT）、`search-skill` 瞬移与部分分保留、`workspace-checkpoint`/`workspace-restore` 可变状态瞬移、`search-build`、`llm-judge` 分数归一化与 `search-answer` |
| `schema.cases.lisp` | 14 | **柱子③**：合规 accept、缺字段/类型错/多余字段/列表元素/either 标签 reject、mock 重试成功/耗尽报错、JSON `false`（`NIL`）合法值不误判解析失败 |
| `bfcl.cases.lisp` | 13 | BFCL 评分器：可选参数省略/`null`、必填 `null` 拒绝、多候选值、布尔等价、逗号数组/元组、Python 单引号字符串恢复 |
| `grade.cases.lisp` | 11 | 自建基准评分器（s-expr / JSON 正确、错误工具/参数、畸形输入、Python 无参 `foo()`、markdown 围栏） |
| `build.cases.lisp` | 10 | 增量构造：helper 自底向上、拒绝遮蔽 builtin 与外部工具、`spec` 桩验证、列表字面量规整、多 form 失败自愈 |
| `repel.cases.lisp` | 9 | **柱子④**：`safe-eval` 可重启 `eval-error` 条件、`retry-with`/`use-value`/`skip`、修复后重过 `walk-check`、不丢状态与最大重试上限 |
| `fallback.cases.lisp` | 8 | L3 符号 fallback：按名合成、嵌套递归物化、样例验证重试、拒绝危险名、`max-synth` 封顶 |
| `intent.cases.lisp` | 8 | `intent` 宏：展开期合成、递归 `fib`、白名单工具、坏例子/禁用算子/不可解析重试与耗尽报错 |
| `mcp.cases.lisp` | 7 | MCP 适配器：`inputSchema` 参数序、位置实参映射、乱序关键字实参、文本块拼接、包装为 `tool` |
| `parallel.cases.lisp` | 7 | AST 依赖提取、拓扑分层（链/菱形/忽略外部依赖/环检测）、并发与顺序结果等价 |
| `nl.cases.lisp` | 6 | L4 `#L` reader 宏：直接表达式、`loop`/`reduce` 放行、不安全/不可解析重试、白名单工具 |
| `agent.cases.lisp` | 5 | ReAct 循环：单步/多步工具调用、立即 `done`、越权调用被拒但循环存活、空工具列表保护 |
| `params.cases.lisp` | 5 | `:params :auto` 策略：schema/tools 强制 `temp 0`、中英文创作提示 `0.7`、默认 `0.2` |
| `replay.cases.lisp` | 4 | `record-model` / `replay-model` 单工具/多工具/直接结束往返一致性与缺失 fixture 检测 |
| `rag.cases.lisp` | 3 | **柱子②**：`hiai-core` `/kb/search` JSON 命中解析（多条有序/空结果/单条） |
| **合计** | **246** | **全部纯 SBCL 离线运行，`make test` 246/246 通过** |

---

## 常用运行命令

```sh
# 离线 CI（无需模型、无网络）
make test            # 运行全部 19 个单元测试集（246/246）
make replay          # 离线回放 tests/fixtures/ 中的 3 条录制 live 流
make ci              # test + replay（CI 默认闸门）

# 实盘验证（需本地 hiai-core 在线）
make test-live       # 基础文本 + schema 抽取
make agent           # ReAct 工具循环
make rag             # RAG 检索与引用
make build           # 增量构造 agent
make sql             # SQLite 只读查询 agent
make mcp             # MCP stdio 子进程 + ReAct
make skill           # Cadence SKILL 领域自愈 agent
make search          # write-skill vs best-first vs MCTS/UCT + llm-judge
make code            # 两阶段合同驱动 EDA 编程 agent（支持 WS=/TASK=/CONTRACT=/BG=1/EMAIL= 等）
make record          # 重新录制 live 流到 tests/fixtures/

# 跨模型基准（需本地 hiai-core 在线）
make bench           # 自建 16 题 s-expr vs JSON
make bfcl N=40       # 真实 BFCL v3 simple（全量可传 N=400）
make compose         # 19 题 plan-execute vs JSON 工具链
```
