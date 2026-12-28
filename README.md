# ailisp

中文 | [English](README.en.md)

一门把大语言模型当作**一等公民函数**的 Lisp（嵌入在 Common Lisp / SBCL 上）。

核心赌注：**给 LLM 一门它能流畅书写的语言，让它“写一段程序”而不是“做 N 次往返工具调用”。** 这把 homoiconicity（代码即数据）从一个 Lisp 特性变成 LLM 时代的杠杆。

> 设计全文见 [`DESIGN.md`](DESIGN.md)（[English](DESIGN.en.md)）；测试集规格见 [`tests/README.md`](tests/README.md)（[English](tests/README.en.md)）。

---

## 核心模型：三个原语

确定性的**符号代码** ↔ 概率的 **LLM**，边界由**三个基本函数**中介（其余全是用 Lisp 胶水组合它们）：

| 原语 | 方向 | 做什么 |
|---|---|---|
| **`s2b`**（symbolic→bayesian） | 进 LLM | 把符号值/上下文编码进提示文本（`:as :text/:sexpr/:json`） |
| **`llm`** | 文本→文本 | 采样 `y ~ p(·\|x)` |
| **`b2s`**（bayesian→symbolic） | 出 LLM | 把概率文本投影回**受约束**的符号值（parse + 校验；失败给原因）。代码模式 + `safe-eval` = 执行 |

```
符号 --s2b--> 文本 --llm--> 文本 --b2s--> 符号        ; ai = b2s ∘ llm ∘ s2b + 失败重采样
```

**`b2s` 里天然含“约束 + 重试”**（贝叶斯的投影 + 拒绝采样）；它是系统的**信任边界**——近似的涌现逻辑在这里坍缩成可信的精确符号（`safe-eval` 之于 LLM，如纸笔之于前额叶）。

三个洞见随之而来：**tool-use = `eval`**（模型吐 `(get_weather "北京")`，`b2s` 代码模式 + `safe-eval` 跑它）；**agent = REPL**（Read = `llm` → Eval → Loop）；**llm 是函数 → 可嵌套、可递归**。

## agent 谱 = 同一个细胞的组合

每个有名字的 agent 模式 = 把细胞 `b2s ∘ llm ∘ s2b` 串联 / 迭代 / 扇出 / 递归 / 图搜索。均已实现并经 live 验证：

| 模式 | = 细胞的 | 实现 |
|---|---|---|
| 结构化调用 | 一个细胞 + 重采样 | `ai`（`src/ai.lisp`） |
| 链式 / RAG | 串联（+ context） | 嵌套 `ai` / `rag`（`src/rag.lisp`） |
| 反思 | 迭代（不动点） | `reflect`（`src/patterns.lisp`） |
| 自一致投票 | 扇出 + 符号归约 | `vote`（`src/patterns.lisp`） |
| ReAct（工具 = eval） | 迭代 + 代码模式 `b2s` | `react`（`src/agent.lisp`） |
| plan-execute（代码合成） | 一次代码模式 + `safe-eval` | `bench/compose.lisp` |
| 增量构造 + 验证 | 迭代进持久工作区（`spec → 桩 → verify → defun → done`） | `build-agent`（`src/build.lisp`） |
| 多 agent | 工具 = `llm` 函数 → **llm 调 llm** | `llm-tool`（`src/patterns.lisp`） |
| 递归分治 | **递归**（深度有界） | `solve`（`src/patterns.lisp`） |
| 领域代码自愈 agent | 合成 → lint → 沙箱执行 → 多轮自愈 | `write-skill`（`src/skill-agent.lisp`） |
| 搜索图（Best-First / MCTS） | 轨迹提升为可瞬移搜索树 + 验证器/评委打分 | `tree-search` / `mcts` / `search-skill` / `search-build` / `search-answer`（`src/search.lisp`） |
| 合同驱动 EDA 编程 agent | 两阶段：协商签合同（只读探索）→ 沙箱履约（SLA/行号编辑/验收门禁/邮件回执） | `code-agent` / `negotiate-contract` / `execute-contract`（`src/coder.lisp`） |

> **关键：多 agent / 层级 / 递归分治不需要任何框架**——“子 agent”就是个 `llm` 函数，“多 agent”就是 `llm` 函数互相调，递归刹车就是 `safe-eval` 的预算/深度。AI 框架里约 80% 是在补语言的课（组合/闭包/eval）；ailisp 让这部分免费蒸发，工程集中在 4 根硬柱子上。

## 多语言 eval 目标

`b2s` 的代码端（`{print, read, eval}`）是唯一语言相关的部分；骨架语言无关。换一门语言 = 加一个 eval-工具。已实证**四门、跨范式**：

- **Common Lisp（宿主）** —— 函数式，`safe-eval` 静态 code-walk + 锁环境 + 预算/超时。
- **Wolfram** —— 符号数学，模型写 `(wolfram "Integrate[Sin[x]^2, x]")` → 经 `hiai-core` `/wolfram` → `x/2 - Sin[2*x]/4`。
- **SQL（SQLite）** —— **声明式/关系型**，模型写 `(sql "SELECT name FROM city WHERE pop>20")` → 经 `sqlite3 -json`（注释/字面量感知的单语句只读 `SELECT` 安全门）→ 行解码回 `(%map ...)` 数据。
- **Cadence SKILL（EDA Lisp 方言）** —— **嵌入式领域解释器**，`src/skill.lisp` 在 CL 内实现 SKILL 列表记法（兼容 `fn(a b)` C 风格调用规范化）读取器 + 行级括号诊断 linter + 沙箱求值器，作为真实验证器驱动 `write-skill` 与 `search-skill`。

跨这四门唯一变的只有 `eval_X`/`read_X`（进程内沙箱、子进程或 HTTP），`s2b`/`llm`/`b2s` 骨架不动。MATLAB/Python 同法可接。

## 4 根柱子（真正的工程量）

1. **`safe-eval`（安全底座）** —— 受限执行 LLM 生成的代码：静态 code-walk 拒绝越权（深检 `lambda` `&optional`/`&key`/`&aux` 默认值、`quote`/向量内藏函数指代、环/点对列表防护、禁止读写宿主 special/global/constant、白名单 builtin 严格限定 `:cl` 包）+ Lisp-1 高阶裸函数名自动规整 + 递归环境锁 + 超时与 `:cost-per-call` 预算 + 兜住任意运行时错误；另有隔离的 `*ailisp-data-readtable*` 禁止在模型输出上触发 `#L` 读期合成，并自动剥离 `<think>...</think>` 推理块。
2. **schema 校验** —— 结构化输出 + 严格类型校验 + 失败原因回灌重试。
3. **向量检索（RAG）** —— 经 [hiai-core](../hiai-core) 的知识库检索与带引用作答。
4. **条件恢复（REPeL）** —— LLM 代码运行时出错时，`safe-eval` 把它包成**可重启的 `eval-error` 条件**，外层处理器可调 `retry-with`/`use-value`/`skip` 三个 restart 自愈且不丢已有状态；`repel` 把这条回路接给模型（看到确切 CL 错误 → 给修复 → 重过 `walk-check` → 重跑）。信号（`safe-eval`）/ 策略（处理器）/ 恢复手段（restart）三者分离——正是 CL 条件系统的本职。

## API 分层

```
chat   (model, messages, params) → (values 文本 tokens)           ← 多态裸边界（mock / openai 兼容 / record / replay）
  ↑
llm    (prompt :model :system :params :context :history :skills)  ← 组装消息 → 裸文本
  ↑
ai     (... :into :max-retries :format :read-package)             ← schema / 校验 / 重试 → 受校验的值
  ↑
react / rag / plan-execute / build-agent / write-skill / search   ← agentic 编排与搜索
```

- **模型是值**：`(make-openai-model :url ... :id ...)`；默认全局 `*model*`。`:id :auto` 自动解析活跃模型（优先 `loaded: true` → 匹配 `hiai-core :8100/models` 当前聊天模型 → 本地 `--model` 路径，5 秒 TTL 缓存），跨模型切换无需重启 Lisp 会话。
- **采样参数**：`:params '(:temp 0.7 :top-p 0.9 :top-k 40 :max-tokens 512 :seed 42 ...)`，或 `:auto`（按意图定温度）。当 `temp > 0` 且未显式指定 `:seed` 时，`openai-model` 自动注入递增随机种子，避免本地 MLX 服务固定默认种子导致 `vote`/重试/树搜索产出完全重复的样本。
- **settings**：全局 `*settings*` profile + 单次覆盖，`:params` 深合并；`with-settings` 临时改。
- **`[]`/`{}`** reader 糖：`[a b c]` 字面数据列表、`{:k v}` map 构造（代码位置求值 `v`）。

## 现状

- **`make test` 246/246**（19 个测试集，纯 SBCL，无网络，确定性）；**`make ci`** = `test` + `replay`（3 条录制 live agent 流离线复现，全程无网络）；`ailisp.asd` 涵盖全部 24 个 `src/` 模块，全量编译 **0 警告**。
- 实现：
  - `src/`：`package` / `reader` / `schema` / `model` / `skills` / `ai` / `safe-eval` / `agent` / `repel` / `rag` / `build` / `patterns` / `wolfram` / `sql` / `intent` / `fallback` / `parallel` / `nl` / `replay` / `mcp` / `skill` / `skill-agent` / `search` / `coder`
  - `bench/`：`grade` / `harness` / `bfcl` / `compose`
  - `tests/`：`runner.lisp` + 19 个 `unit/*.cases.lisp` + `fixtures/`
  - `examples/`：`mcp-add-server.lisp`（零依赖 stdio MCP 示例服务）
  - 入口脚本：`demo.lisp` / `showcase.lisp` / `repl.lisp` / `run-*.lisp`
- live 路径接 `hiai-core` 的本地模型（OpenAI 兼容 `:8080`，KB/Skills/Wolfram/Models `:8100`），通过 `curl --data-binary @-` 管道传输并带超时与 RFC 8259 控制字符完整转义。

## 实证结论（诚实、跨模型、可复现）

这套基准的价值在于**数据反过来纠正设计直觉**（Pel 等同类工作零评测）：

- **自建单次工具调用（`make bench`，n=16，公平对称提示）**：在 `qwen3-coder-30b` 与 `qwen-4` 上，s-expr 与 JSON 均达成 **16/16（100%）** 正确率，s-expr 平均输出 token 省 **~35–37%**。
- **真实单次工具调用（BFCL v3 simple，n=400，跨多模型）**：s-expr **≈** JSON —— 准确率基本持平（跨模型在 1–10pts 内互有胜负，且可选参数 `null` 已公平对齐）；输出 token 相当或略省。**“单次调用靠 s-expr 吊打 JSON”并不总是成立。**
- **多步 + 控制流（`make compose`，19 任务，代码模型）**：`plan-execute`（模型写一段 s-expr 程序、`safe-eval` 一次跑完）达成 **17/19**，平均仅 **1.3 次调用、总计 650 token**；同模型 JSON 顺序工具链仅 **7/19**（平均 **8.3 次调用、总计 14,366 token**），往返减少 **~6×**、token 减少 **>95%**。
- **高度依赖模型类型**：同一段 `plan-execute`，代码模型（`qwen-coder-next` / `qwen3-coder-30b`）约 366–650 token；推理模型在一次性合成复杂控制流时推理 token 可能暴涨至数万。

> **结论：ailisp 的核心价值在「用对模型时的组合性效率」——让 LLM 写一段可验证的程序，而非争单次调用的 token 成本。** 正中 Pel 痛批的 "function-calling 表达不了控制流"。

## 跑起来

需要 [hiai-core](../hiai-core) 在跑并加载了 chat 模型（代码模型如 `qwen-coder-next` / `qwen3-coder-30b` 最适合 `plan-execute` 与 SKILL 合成；`qwen-4` 同样已跨模型验证）。

```sh
make test        # 确定性测试集 246/246（无需模型、无网络）
make ci          # 离线 CI 闸：test + replay（录制的 live agent 流离线复现，无网络）
make showcase    # 全套玩法巡演：三原语 / 各 agent 模式 / 多语言 eval（可编辑各段）
make demo        # 4 个快例：抽取 / 分类 / plan-execute / ReAct
make repl        # 交互式 ailisp REPL（自动切入 :ailisp 包与 *ailisp-readtable*）
make build       # 增量构造 agent（spec→桩 自顶向下验接线，再自底向上搭 helper+验）
make patterns    # reflect / vote / 多 agent（llm-tool）/ 递归分治（solve）
make test-live   # live：自由文本 + schema 化抽取
make agent       # ReAct agent（tool-use = eval）
make rag         # RAG（检索 + 带引用作答）
make bench       # s-expr vs JSON 头对头（自建 16 题）
make bfcl N=40   # 真实 Berkeley FCL v3 simple（可选 N=400 全量）
make compose     # plan-execute vs JSON 工具链（19 题：多步依赖 + 控制流）
make sql         # SQL 作为声明式 eval 语言（离线自检 + live react）
make intent      # intent 宏：展开期 LLM 代码合成，固化到磁盘缓存（跑两次看离线命中）
make repel       # 自愈：运行时错误 → 可重启 condition → 模型修复（离线自检 + live）
make fallback    # 符号 fallback：未定义函数 → 模型按名合成 → continue（离线自检 + live）
make parallel    # AST 依赖图分层 + 独立 helper 并发合成（离线自检 + live 看墙钟加速）
make nl          # NL reader 宏：#L"自然语言" → 读期合成代码并固化（离线自检 + live）
make record      # 录制 live agent 流（react/build/solve）的 chat fixtures（需 hiai-core）
make replay      # 离线复现录制的 live 流并断言一致（CI 用，无需模型）
make mcp         # MCP 外部 tool 源：连 stdio MCP server → 工具包成 ailisp tool → react
make skill       # 真实领域 agent：写 Cadence SKILL（写 → lint → 跑样例 → 自愈）
make search      # 搜索图层：write-skill（线性）vs best-first vs MCTS/UCT 三方对比 + search-answer（llm-judge）
make code        # 两阶段合同驱动 EDA 编程 agent（先逐条协商签合同 → 再后台/定时履约验收并邮件回执）
```

### 合同驱动编程 Agent（`make code`）速览

面向真实工程与 EDA 脚本任务（Python / Cadence SKILL `.il` 等），拆成两阶段：**阶段 1** 以只读工具探索工作区与 `hiai-core` 知识库，逐条确认需求与交付条款，输入 `/sign` 落盘 `<ws>/.ailisp-contract.lisp`；**阶段 2** 在工作区沙箱内自主编写/行号编辑/测试，强制执行 SLA 预算，通过独立验收门禁后生成回执并自动发信：

```sh
# 1. 交互式协商合同并立即履约
make code WS=/tmp/my-eda-1 TASK="写一个 Python 脚本合并 CDL 网表里的串并联 MOS 器件"

# 2. 定时/后台履约 + 预算上限 + 完成后 sendmail 邮件通知
make code WS=/tmp/my-eda-1 CONTRACT=/tmp/my-eda-1/.ailisp-contract.lisp \
          STEPS=20 WALL=600 BUDGET=40000 AT="23:00" DEADLINE="08:00" EMAIL=you@example.com BG=1

# 3. 严格模式（卸载面向本地小模型的可拆卸兼容层 *coder-compat*）
make code WS=/tmp/my-eda-1 CONTRACT=/tmp/my-eda-1/.ailisp-contract.lisp STRICT=1
```

小试（`make repl` 里）：
```lisp
(ai "抽取姓名年龄:王芳 31 岁" :into '(%map :name string :age int))   ; => (%map :name "王芳" :age 31)
(llm "讲个一句话笑话" :params '(:temp 1.0))                          ; 裸文本
```

## 与 Pel / 既有工作

ailisp 与 [Pel](https://arxiv.org/abs/2505.13453)（homoiconic LLM 编排语言）、DSPy / Mirascope（Python 里“LLM = 带类型函数”）同源。差异化：**保留真宏 + 代码合成（Pel 砍了宏）、强 schema、缓存/可观测、把 `eval` 当受治理的 effect、树搜索/验证器闭环**，以及——**真的做出来并跨模型 benchmark**。

## 已落地特性与还在路上

- **还在路上**：更多远程 provider / 任务类目（BFCL parallel/multiple）；MCP 的 HTTP/SSE 传输（目前是 stdio）与更复杂的内容类型。

> **已落地：`intent` 宏（`src/intent.lisp`）** —— 展开期调 LLM 把自然语言**固化**成代码。`(define-intent fib (n) "第 n 个斐波那契数" :examples (((10) 55)))` 在 macroexpand 时让模型合成函数体、`walk-check` 把关、例子验证后冻结，并按 intent 键缓存到磁盘（首次在线合成，之后纯离线命中，提交缓存即固化整个程序）。8 条单测，`make intent`。

> **已落地：条件恢复 / 自愈 REPeL（柱子 4，`src/repel.lisp`）** —— `safe-eval` 把运行时错误包成**可重启的 `eval-error`**，带 `retry-with`/`use-value`/`skip` 三个 restart；`repair-eval` 是原语，`repel` 把回路接给模型（看到确切 CL 错误 → 给修复 → 重过 `walk-check` → 重跑，中间状态不丢）。9 条单测，`make repel`。

> **已落地：符号 fallback（DESIGN §7 L3，`src/fallback.lisp`）** —— 调用未定义函数不报死，`undefined-function` handler 让模型按名（可选 examples）合成函数体、`walk-check` 把关、装上、`invoke-restart 'continue` 重试；支持递归物化（`sumsq` → `sq`）、拒绝危险名、退出自动解绑、`max-synth` 封顶。8 条单测，`make fallback`。

> **已落地：AST 依赖图自动并行（DESIGN §7，`src/parallel.lisp`）** —— walk 一批 `defun` 的 AST 取出调用依赖 → 拓扑分层（`dep-layers`，含环检测）→ 同层独立节点经 `sb-thread` 并发执行（`run-graph` / `synth-graph`），互不依赖的 helper 同层并发合成以重叠 LLM 往返。7 条单测，`make parallel`。

> **已落地：NL reader 宏 `#L`（DESIGN §3 L4，`src/nl.lisp`）** —— 把自然语言直接写进代码，**读期**由模型译成一条 Lisp 表达式、`walk-check` 把关并固化进缓存：`(* 100 #L"the number of days in a non-leap year")` 读成 `(* 100 365)` → `36500`；不可信模型输出统一走 `*ailisp-data-readtable*` 以防 `#L` 注入。6 条单测，`make nl`。

> **已落地：record/replay 离线 CI（`src/replay.lisp`）** —— 在 `chat` 边界拦截：`record-model` 将每次（请求 → 响应）录进 `tests/fixtures/`；`replay-model` 按请求键离线复现（顺序无关、支持重试）。已录 `react-weather` / `build-ssq` / `solve-tcp-udp` 三条 live 流，`make ci` = `test` + `replay` 全离线。4 条单测，`make replay`。

> **已落地：MCP 外部 tool 源（`src/mcp.lisp`）** —— `mcp-connect` 启动 stdio MCP server 子进程（newline-delimited JSON-RPC 2.0，自动跳过服务端通知并按 `id` 严格匹配响应）→ `tools/list` → 解析 `inputSchema` 参数序并包装成标准 ailisp `tool`（同时支持位置实参与乱序关键字命名实参）→ `react`/`build`/`plan-execute` 无缝复用。内置零依赖 `examples/mcp-add-server.lisp`。7 条单测，`make mcp`。

> **已落地：Cadence SKILL 领域 agent（`src/skill.lisp` + `src/skill-agent.lisp`）** —— 在 CL 内实现了 Cadence SKILL 列表记法（自动规范化 `fn(a b)` C 风格调用）的读取器 + 行级括号诊断 linter + 沙箱解释器；`write-skill` 构成“合成 → lint → 样例执行 → 多轮 `:history` 精准诊断自愈”闭环，覆盖 `for`/`sprintf`/一元 `minus`/`quotient` 整除/提前闭合 `let` 等真实跨模型坑点。25 条单测，`make skill`。

> **已落地：搜索图层（`src/search.lisp`）** —— 把线性重试轨迹提升为可导航的搜索树：`tree-search`（best-first / beam）与 `mcts`（UCT 探索-利用权衡）。不可变状态（`search-skill`）实现零成本瞬移；可变工作区状态（`search-build`）通过 `workspace-checkpoint` / `workspace-restore` 实现快照瞬移；无确定性验证器的开放任务（`search-answer`）通过 `llm-judge` + 记忆化分数驱动搜索。15 条单测，`make search`。

> **已落地：两阶段合同驱动 EDA 编程 Agent（`src/coder.lisp` + `run-coder.lisp`）** —— 将“对话写代码”工程化为可签字、可治理、可异步交付的合同履约流：**阶段 1**（`negotiate-contract`）只读探索工作区 / `hiai-core` KB / `skill-lint`，逐条开放式确认并签署 `.ailisp-contract.lisp`（含交付物、验收命令、SLA 预算、生效/截止时间与联系邮箱）；**阶段 2**（`execute-contract`）在工作区路径沙箱内以 S-expr 工具集自主履约（支持断点预检、行尾空白容错与按行号区间编辑 `edit_file`、`;;; END` + `:stop` 回合边界、硬执行 `max_steps`/`max_wall_sec`/`max_tokens`/`write_scope`、独立验收门禁、后台定时守护 `BG=1` 与 `/usr/sbin/sendmail` 交付账单回执）。本地小模型适配垫片全部隔离于可拆卸兼容层 `*coder-compat*`（`STRICT=1` 一键卸载）。34 条单测，`make code`。
