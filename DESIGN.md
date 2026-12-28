# ailisp — 设计文档 (v0.3)

中文 | [English](DESIGN.en.md)

> 一门把大语言模型当作**一等公民函数**的 Lisp。核心赌注：用 homoiconicity 把
> “LLM 写代码 / 代码生成代码”做到极致，同时在语言层面**显式管理 LLM 的不确定性、
> 成本与安全**——这正是现有方案（Pel、DSPy、function-calling）各自缺的一块。

---

## 0. 核心模型：三原语 + agent 综合（v0.3 提炼）

确定性**符号代码** ↔ 概率 **LLM** 的边界，由三个基本函数中介，其余皆为 Lisp 胶水对它们的组合：

- **`s2b`**（symbolic→bayesian）：符号值 → 提示文本（`:as :text/:sexpr/:json`）。
- **`llm`**：文本 → 文本（采样）。
- **`b2s`**（bayesian→symbolic）：文本 → 受约束的符号值（parse + 校验，失败给原因；代码模式 + `safe-eval` = 执行）。

`ai = b2s ∘ llm ∘ s2b + 重采样`。**`b2s` 是信任边界**（约束 + 重试 = 贝叶斯投影 + 拒绝采样）。
**agent 谱 = 把这个细胞串联 / 迭代 / 扇出 / 递归 / 图搜索**：`reflect`（迭代）、`vote`（扇出）、`react`（迭代 + 代码模式）、`build-agent`（迭代进持久工作区）、`llm-tool`（工具 = `llm` 函数 → llm 调 llm = 多 agent）、`solve`（递归分治）、`write-skill`（领域解释器闭环）、`tree-search`/`mcts`（可瞬移搜索图）。
**层级 / 多 agent / 分治无需框架**——子 agent 就是 `llm` 函数，递归刹车就是 `safe-eval` 预算/深度。

**细胞 = `b2s ∘ llm ∘ s2b`**。一个 agent 模式由四个正交维度刻画：**（1）b2s 模式**（数据 / 代码+eval）、**（2）组合形态**（串联 / 迭代 / 扇出 / 递归 / 树搜索）、**（3）控制流位置**（在 Lisp 里 / 让模型写进代码里）、**（4）状态模型**（无状态 / 回灌文本 / 调用栈 / 持久工作区 / 可瞬移搜索节点）。「状态模型」这一维最容易被忽略，但它正是 `react` / `solve` / `build-agent` / `search` 四者的真正分水岭：

| 模式 | b2s | 组合形态 | 状态在哪 | 执行 |
|---|---|---|---|---|
| `ai` | 数据 | 单细胞 + 重采样 | 无 | — |
| `reflect` | 数据/文本 | 迭代（不动点） | 上一稿（`:context`） | — |
| `vote` | 数据/文本 | 扇出 + 符号归约 | 无（各自独立） | — |
| `react` | **代码**，一轮一 form | 迭代 | **回灌的文本 transcript** | `safe-eval`（解释，无副作用） |
| `solve` | 数据（plan/combine） | **递归**（深度有界） | **调用栈**（子任务间不共享） | 不执行代码，纯文本归约 |
| `build-agent` | **代码**，一轮多 form | 迭代 | **会话内真实 fdefinition** | `eval` + `unwind-protect` 还原 |
| `write-skill` | **领域代码** | 迭代（多轮 `:history` 自愈） | 上一轮候选代码 + 错误诊断 | 进程内 SKILL 解释器沙箱 |
| `search-skill` | **领域代码** | **搜索图**（Best-First / MCTS） | **不可变代码串节点**（零成本瞬移） | `skill-score` 确定性验证器打分 |
| `search-build` | **代码** | **搜索图**（Best-First / MCTS） | **可变工作区快照**（checkpoint 瞬移） | `workspace-restore` + 样例打分 |
| `search-answer` | 数据/文本 | **搜索图**（Best-First / MCTS） | 不可变候选文本 + 分数缓存 | `llm-judge` 概率评委打分 |
| `code-agent` | **代码 + 原始块** | **两阶段**（协商签合同 → 迭代履约） | **工作区文件系统** + 合同/账单 | 路径沙箱 + SLA 门禁 + 独立验收 |

> 读法：`react` 与 `build-agent` 同构（迭代细胞 + 代码模式 `b2s`），只差「状态模型」一维——前者状态是回灌进提示的文本执行历史，后者状态是会话里真实存在的函数定义（出门用 `unwind-protect` 干净还原）。`solve` 则把状态完全交给调用栈：**递归即分解，`max-depth` 即刹车**。而 `src/search.lisp` 进一步把单线轨迹升格为**可瞬移的搜索树**：状态不可变时（`search-skill`）节点瞬移零开销；状态可变时（`search-build`）靠 `workspace-checkpoint`/`workspace-restore` 显式瞬移；没有确定性验证器时（`search-answer`）退化为带记忆化的概率 `llm-judge`。

**多语言**：`b2s` 的代码端 `{print, read, eval}` 是唯一语言相关处；换语言 = 加 eval-工具。已实证**四门、跨范式**：
Common Lisp（宿主，函数式）+ Wolfram（符号数学，经 `hiai-core` `/wolfram`）+ SQL（声明式/关系，经 `sqlite3 -json`，注释与字符串感知的单语句只读门）+ Cadence SKILL（EDA Lisp 方言，进程内读取器/C 风格调用规范化/行级括号诊断 linter/沙箱求值器）。骨架 `s2b`/`llm`/`b2s` 不变，只换 `eval_X`/`read_X`。

**`intent` 宏（已实现，`src/intent.lisp`）：编译期代码合成（固化）。** `b2s(:sexpr 代码模式) ∘ llm ∘ s2b` 在**展开期**求值并冻结——`(define-intent fib (n) "第n个斐波那契" :examples (((10) 55)))` 在 macroexpand 时让模型合成函数体，`walk-check` 把关 + 例子验证（支持自递归，验证时临时 fbind 该名），通过后 expand 成普通 `(defun ...)`。**可复现性靠磁盘缓存**：按 `(name params description examples)` 缓存，首次在线合成，之后纯离线命中（提交缓存 = 冻结程序）；`record`/`replay` 在这里自然落地。这是最强的「lower↓」——把自然语言一次性降解为冻结的符号代码。
完整实现总览见 [`README.md`](README.md)。下文 §1–§12 保留完整设计推导与 M0→M9 演进记录。

---

## 1. 定位与一句话

**ailisp = 为“人 + LLM 协作编程”设计的 homoiconic Lisp，LLM 是一种带类型、带成本、可缓存、受治理的特殊函数。**

与相邻工作的分界：

| 方案 | 目标 | 缺的 |
|---|---|---|
| **Function/Tool calling** | LLM 调预定义函数 | 控制流、组合、规模化、可验证性 |
| **直接生成 Python** | 灵活、有生态 | 安全（必须沙箱）、能力限制难 |
| **Pel** (arXiv 2505.13453) | LLM 安全书写的编排中间语言 | **宏 / schema / 确定性 / 评测** 全无 |
| **DSPy / Mirascope** | LLM = typed function (Python) | 没有 homoiconicity，享受不到元编程 |
| **ailisp** | 人+LLM 协作，LLM = 可靠的带类型函数 | 已落地实现 + 跨模型评测（见 §11） |

---

## 2. 核心命题：把 LLM 当“带不确定性的函数”

好处：统一的可组合积木 / 零学习成本（就是调函数）/ 可缓存可 mock。
风险（语言必须正面处理，而不是藏起来）：

1. **打破引用透明性** —— 同输入两次不同结果，污染缓存 / 等式推理 / 调试。
2. **契约是概率的，组合放大误差** —— 三层各 90% ⇒ 整体 ~73%。
3. **失败模式阴险** —— 不报错，返回“看起来对”的幻觉值。
4. **抽象隐藏成本** —— 一次“调用”= 几百 ms + 费用 + 网络 IO。
5. **隐形副作用** —— 限流、超时、外部依赖。

> 设计原则：**ailisp 不把 LLM 伪装成 `+`。** 语言在语法/类型/求值层面显式标记“这是个不确定调用”，从而区别对待（强制 schema、强制处理失败、自动缓存、限嵌套）。

---

## 3. 四层能力模型（从保守到激进）

1. **L1 带 schema 的 LLM 函数** `(ai prompt :into schema)` —— 结构化、可校验输出。已落地（`src/ai.lisp`、`src/schema.lisp`）。
2. **L2 代码生成 + eval / 宏** —— LLM 产出 s-表达式程序再求值；`intent` 宏（`src/intent.lisp`）在展开期固化。已落地。
3. **L3 符号 fallback** —— 调用未定义函数时，把“函数名当意图”交给 LLM 推断。已落地（`src/fallback.lisp`）。
4. **L4 NL reader 宏** —— 读入阶段把自然语言翻成 s-表达式。**已落地（`src/nl.lisp`）：** `#L"自然语言"` 在 read 时由模型译成一条表达式、`walk-check` 把关、固化进 intent 缓存并拼回原处；`(* 100 #L"days in a non-leap year")` 读成 `(* 100 365)`。= `intent` 下沉到 reader。6 条确定性单测，`make nl` live（平方和 1..10 ⇒ 385）。

**两个杀手洞见（homoiconicity 红利）：**
- **Tool use = `eval`** —— LLM 直接吐 `(get-weather "北京")`，`(safe-eval it ...)` 即可，整个 JSON function-calling 协议坍缩成一个受限 eval。
- **Agent / ReAct = REPL** —— Thought → Action → Observation 逐字就是 Read(LLM)-Eval-Loop。

---

## 4. 语法与调用面

借 Pel 的设计考量（为“机器书写”优化）：

- **`()` 求值 vs `[]`/`{}` 字面数据与 map 糖** —— 减少传统 Lisp `()` 的歧义。`(+ 1 2)` 调用，`[1 "a" #t]` 字面列表，`{:k v}` map 构造（在代码位置求值 `v`）。
- 均通过 **CL reader 宏**（`src/reader.lisp`）接入，并拆分两套 readtable：`*ailisp-readtable*`（源代码用，含 `#L`）与 `*ailisp-data-readtable*`（解析不可信模型输出用，不含 `#L`）。

```lisp
;; L1: 一次完整的 ai 调用 —— 所有“配置”都是关键字参数，不绑定任何模型
(ai "提取人名和年龄"
    :model  *model*                   ; 指定模型（模型是一个值，见 §4.1）
    :system "你是严谨的信息抽取器"      ; 系统/角色提示词
    :into   '(%map :name string :age int) ; 输出要求（schema）
    :params :auto)                    ; 温度等参数：自动推导（见 §5.1），也可显式给

;; L2: intent 宏 —— 展开期调一次 LLM，固化成真实代码（快/可审计/可缓存）
(define-intent fib (n) "the nth Fibonacci number" :examples (((10) 55)))

;; L4: NL reader 宏 —— 读期把自然语言翻译为受检表达式
(* 100 #L"the number of days in a non-leap year")
```

### 4.1 `ai` 调用面 + “配好的模型 = 闭包”（模型无关）

**绝不把核心绑定到某个模型。** `ai` 的所有“配置”都是关键字参数：

| 关键字 | 含义 | 默认 |
|---|---|---|
| `:model` | 用哪个模型（一个**值**，不是硬编码字符串） | `*model*`（动态变量） |
| `:system` | 系统/角色提示词 | `nil` |
| `:into` | 输出要求（schema） | 自由文本 |
| `:params` | 温度 / top-p / top-k / max-tokens / seed… 或 `:auto`（§5.1） | `:auto` |
| `:context` / `:history` | 参考上下文 / 多轮对话历史 | `nil` |
| `:skills` | 可用技能集（§4.2） | `nil` |
| `:max-retries` / `:format` / `:read-package` | 重试次数 / `:json` 或 `:sexpr` / 符号入包 | `2` / `:json` / `:ailisp` |

**模型是一等的值**，由 provider adapter（`defmethod chat`）实现：`mock-model`、`openai-model`、`record-model`、`replay-model`。`openai-model` 默认 `:id :auto`，会自动向 `:8080/v1/models` 与 `hiai-core :8100/models` 解析当前活跃聊天模型（优先 `loaded: true` → 匹配 `current.chat` → 本地 `--model` 路径，5 秒 TTL 缓存），切换模型无需重启会话。

### 4.2 给 LLM 工具集 / 技能集（tool-use = eval 的直接落地）

既然 **tool-use = `eval`**（§3），“给模型工具”就是**把若干 ailisp 闭包包装为 `tool` 暴露给它**，模型吐 s-表达式调用，在**能力受限的环境**里求值（§6）：

- **tool** = 带 `:name` / `:doc` / `:fn` 的值；暴露给模型 = 把签名与文档放进提示词并加入 `safe-eval` 白名单。
- **skill** = 可复用能力束（经 `src/skills.lisp` 从 `hiai-core /skills` 拉取正文拼入 system prompt）。
- 工具授权严格按调用范围隔离：不在 `:tools` 里的能力，模型既看不到也调不到。
- **工具来源可插拔**：本地 CL 闭包、`hiai-core` HTTP 端点（`/kb/*`、`/wolfram`）、SQLite 子进程（`src/sql.lisp`），以及 **MCP 外部服务器（`src/mcp.lisp`）**。`mcp-connect` 起 stdio MCP server（newline-delimited JSON-RPC 2.0，跳过服务端通知并严格按 `id` 匹配响应）→ `tools/list` → 解析 `inputSchema` 参数序并包装为标准 ailisp `tool`（同时支持位置实参与乱序关键字命名实参）。内置零依赖示例 `examples/mcp-add-server.lisp`，7 条确定性单测 + `make mcp` live。

---

## 5. 不确定性治理（ailisp 区别于 Pel 的核心）

- **结构化输出 + 校验 + 自动重试** —— schema 是一等的 s-表达式；输出不合 schema 时把确切校验原因回灌并重试（`src/schema.lisp` + `src/ai.lisp`）。
- **确定性与缓存** —— `:temp 0` + 磁盘缓存（`src/intent.lisp`）+ `record/replay`（`src/replay.lisp`）；在需要随机探索的调用（`temp > 0` 且未显式传 `:seed`）上，`%openai-params` 自动注入线程安全的递增 `seed`，规避本地 MLX 后端复用固定默认种子导致 `vote`/重试/树搜索输出完全重复的陷阱。
- **可观测与成本** —— 记录每次调用的 completion tokens（`*last-usage*`）；`safe-eval` 支持 `:budget` 与 `:cost-per-call` 计量。
- **NL 编译下沉** —— `intent` 宏与 `#L` reader 宏把自然语言一次性合成为冻结的确定性代码。

### 5.1 参数策略：`:auto`（从意图推导，随时可覆盖）

`:params :auto`（`resolve-params`）按调用意图自动推导温度：

- 有 `:into` schema 或 `:tools` ⇒ `temp 0`（确定、可校验、可复现）。
- 创作类提示（含“写 / 创意 / 诗 / 故事 / story / poem / brainstorm / imagine / creative”）⇒ `0.7`。
- 其他自由对话 ⇒ `0.2`。
- 随时可通过 `:params '(:temp ...)` 或 `with-settings` 深合并覆盖。

---

## 6. 安全（运行时治理为主 —— 因选了寄生 (A)+CL）

> 路线决策：**寄生在 Common Lisp 上（见 §10）**。LLM 生成的是跑在 SBCL 里的真代码，没有可裁剪的封闭小文法，因此安全**整体转向运行时**并已在 `src/safe-eval.lisp`、`src/reader.lisp`、`src/sql.lisp` 扎实加固：

- **读期隔离（防注入）** —— 解析不可信模型文本统一使用 `*read-eval* nil`（阻断 `#.` 读期求值）与独立的 `*ailisp-data-readtable*`（剥离 `#L` 读期 LLM 合成，同时保留 `[]`/`{}`），并预先剥离混合推理模型的 `<think>...</think>` 块。
- **静态 code-walk 预检（主防线，`walk-check`）** —— eval 前递归遍历整棵 AST：
  - 白名单默认拒绝（default-deny）：仅允许显式传入的 `:tools`、`*safe-specials*` 及严格属于 `:cl` 包的 `*safe-builtins*`；
  - 深度校验 `lambda` 形参表中的 `&optional` / `&key` / `&aux` 默认值表达式（堵住借默认参数逃逸）；
  - 深度校验 `quote` 列表、点对与 `#(...)` 向量中的函数指代符号（堵住 `(funcall (car '(run-program)))` 走私）；
  - `%proper-list-p` 防环/点对畸形列表崩溃（返回 `:malformed-form`）；
  - 禁止读取或重绑定任何宿主 `:special` / `:global` / `:constant` 变量；
  - 词法作用域感知的 `%normalize-hof-fns` 自动把 Lisp-1 裸高阶函数参数（如 `(reduce + ...)`、`(mapcar get_population ...)`）安全规整为 `#'fn`（不误伤词法局部变量）。
- **受限运行时与资源治理** —— 共享递归锁 `*env-lock*` 保护临时 `fdefinition` 绑定、`unwind-protect` 保证异常退出也彻底解绑；`sb-ext:with-timeout` 防死循环；`:budget` + `:cost-per-call` 控制工具调用次数上限；任意运行时错误包成可重启 `eval-error` 条件而不崩主机。
- **跨语言安全门** —— SQL 路径经 `%sql-guard`（感知 `--`/`/* */` 注释与单/双引号字面量）严格限制为单条只读 `SELECT` 且拦截危险 SQLite 函数；SKILL 路径在独立词法/动态哈希表沙箱解释器内执行，完全不接触宿主 CL `eval`。

---

## 7. REPL（= CL 原生条件/重启系统，白赚）

- **REPeL 条件恢复（已落地，`src/safe-eval.lisp` + `src/repel.lisp`）**：`safe-eval` 把运行时错误重新 signal 为**可重启的 `eval-error`**，提供 `retry-with`（重写当前表达式并**重过 `walk-check`** 保安全）/ `use-value` / `skip` 三个 restart；无处理器时回落到历史 `:abort`，兼容所有旧调用方。`repair-eval` 是原语，`repel` 把回路接给模型。9 条确定性单测 + `make repel` live。
- **L3 符号 fallback（已落地，`src/fallback.lisp`）**：给 `undefined-function` 挂 handler，取 `cell-error-name` 让模型按名（可选 examples）合成 `(defun ...)`、过 `walk-check`（禁 `*dangerous*`，放行未知名以便递归物化 `sumsq` → `sq`）、安装并 `invoke-restart 'continue` 重试；拒绝危险名、退出经 saved-alist 解绑、`max-synth` 封顶。8 条确定性单测 + `make fallback` live。
- **AST 依赖图自动并行（已落地，`src/parallel.lisp`）**：`defun-deps` 抽取调用关系 → `dep-layers` Kahn 拓扑分层（带环检测）→ `run-graph` / `synth-graph` 每层独立节点经 `sb-thread` 并发执行，重叠独立 helper 的 LLM 往返。7 条确定性单测 + `make parallel` live。

---

## 8. 与 Pel 的关键分叉（哲学层）

> **Pel：为“LLM 安全书写的编排中间语言”优化 → 牺牲宏、schema、确定性。**
> **ailisp：为“人 + LLM 协作、LLM = 可靠带类型函数”优化 → 保留真宏（代码合成）、强 schema、缓存/可观测、效应级安全、树搜索与验证器闭环。**

**借 Pel：** `()`/`[]` 二分、条件/重启 REPL、AST 自动并行。
**超 Pel：** 真宏 + LLM 代码合成、schema 化输出、确定性/缓存/成本、效应/能力安全、NL reader 编译下沉、树搜索/MCTS，以及——**真的做出来并跨模型 benchmark**。

---

## 9. 那 4 件硬事（非语言特性能变出来的）

1. **模型推理抽象层** —— 模型无关的 `chat` 多态边界（本地 OpenAI 兼容 / mock / record / replay），统一处理活跃模型解析、RFC 8259 转义、超时、`<think>` 剥离与 `temp > 0` 自动种子。
2. **向量嵌入 + 检索（RAG 的 R）** —— 经 `hiai-core` 知识库接入。
3. **安全沙箱 / 效应治理** —— 见 §6，寄生 (A)+CL 路线下工程权重最高。
4. **可靠 schema 校验与领域验证器** —— 见 §5 及 Cadence SKILL 沙箱验证器。

> 业界 AI 框架 ~80% 是在补语言的课（组合 / 闭包 / 宏 / eval），~20% 是真基础设施。ailisp 让前 80% 蒸发，工程投入集中在后 20%。

---

## 10. 宿主路线（已定：寄生 (A) + Common Lisp / SBCL）

**(A) 寄生** = 复用宿主 Lisp 的 reader / eval / 宏；**(B) 自建** = 独立文法 + reader + 求值器。
选择 **(A) Common Lisp (SBCL)** 的理由：ailisp 的真正难点特性正是 CL 的原生强项——**真 reader 宏（L4 `#L`）、原生条件/重启系统（REPeL + L3 fallback）、完整宏系统与高速本机编译**；而 `[]`/`{}` 在 CL 中只需十几行 reader 宏即可实现。整套系统零外部 Quicklisp 依赖，纯 SBCL + `curl`/`sqlite3` 即可运行并通过 `ailisp.asd` 零警告编译。

---

## 11. 路线图与实证记录（M-1 → M10）

- [x] **M-1 测试集前置** —— `tests/` 按 A 层确定性单测 + B 层录制回放/live 分层，详见 [`tests/README.md`](tests/README.md)。
- [x] **M0 CL/SBCL 核心包 + OpenAI 兼容适配器 + 结构化校验/重试** —— `ailisp.asd` 涵盖全部 24 个 `src/` 模块（0 警告），`make repl` 自动切入 `:ailisp` 包与 `*ailisp-readtable*`。
- [x] **M1 `ai`/`llm`/`chat` 三层 API + `*settings*` / `with-settings` + 活跃模型自动解析与 `temp > 0` 自动种子**。
- [x] **M1.5 `:tools` / `:skills` + ReAct（tool-use = eval）** —— `src/agent.lisp`、`src/skills.lisp`，含空工具列表防呆与完整错误信息回灌。
- [x] **M1.6 RAG（柱子②）** —— `src/rag.lisp` 接入 `hiai-core` `/kb/search` 与 `/kb/context`。
- [x] **M2 语法糖**：`:params :auto` + `{}`/`[]` 语义厘清（`%map` 构造函数求值 value）；早期实验的 `~>` 管道因基准未见收益而保持精简移除。
- [x] **M3 L2 代码生成 + `intent` 编译期固化宏** —— `src/intent.lisp` + `src/build.lisp`（含工具防遮蔽、`spec` 示例字面量规整、死锁 stub 驱逐与尾置反馈）。
- [x] **M4 L4 NL reader 宏 `#L`** —— `src/nl.lisp`（读期合成 + 磁盘缓存 + `*ailisp-data-readtable*` 隔离）。
- [x] **M5 REPeL 条件恢复 + L3 符号 fallback + AST 自动并行** —— `src/repel.lisp`、`src/fallback.lisp`、`src/parallel.lisp`。
- [x] **M6 运行时安全沙箱加固** —— `src/safe-eval.lisp`（深检 `lambda` init-form / `quote` / 向量 / 环 / 宿主特殊变量 / `:cl`-only builtins / `:cost-per-call` / 超时 / 递归锁）、`src/sql.lisp` 词法感知只读门、RFC 8259 JSON 转义与 stdin-piped curl。
- [x] **M7 单次工具调用基准（`bench/harness.lisp`、`bench/bfcl.lisp`）与 `record`/`replay` 离线 CI（`src/replay.lisp`）**：
  - 早期 gemma-12b/26b 全量 BFCL v3 simple（n=400）揭示：修正 token 口径为 completion tokens 并加入逗号=空白与单引号兜底后，s-expr 73–78% vs JSON 74–79%，证明单次调用上 s-expr ≈ JSON，破除“单次调用 s-expr 必省”的直觉偏见。
  - 后续公平性修复（`harness.lisp` 对称中性工具签名与类型占位符、`bfcl.lisp` 可选参数 `null` 公平对齐）：`make bench`（n=16）在 `qwen3-coder-30b` 与 `qwen-4` 上均达 s-expr 16/16 vs JSON 16/16（s-expr 省 ~35–37% token）；`make bfcl N=400` 保持跨模型可复现对比。
  - `make ci` = 246/246 确定性单测 + 3/3 录制 live 流离线回放。
- [x] **M8 组合性基准（`bench/compose.lisp`、`make compose`）**：
  - 19 题多步依赖 + 控制流任务（修复 JSON 侧布尔 `NIL` 返回 `"false"` 的公平性 bug 后）：代码模型 `plan-execute` 达 **17/19、平均 1.3 次调用、总计 650 token**；同模型 JSON 工具链仅 **7/19、平均 8.3 次调用、总计 14,366 token**。
  - 结论：代码合成的价值在多步组合与控制流上极其显著，但强依赖代码模型（推理模型在一次性合成复杂控制流时推理 token 易暴涨）。
- [x] **M9 领域语言 agent + 搜索图层 + MCP 适配器**：
  - MCP stdio 适配器（`src/mcp.lisp` + `examples/mcp-add-server.lisp`，7 条单测）；
  - Cadence SKILL 解释器/linter/自愈 agent（`src/skill.lisp` + `src/skill-agent.lisp`，支持 `fn(a b)` C 风格调用规范化、行级括号诊断、多轮 `:history` 自愈，25 条单测）；
  - 搜索图层（`src/search.lisp`：`tree-search`、`mcts`、`search-skill`、`search-build` checkpoint 瞬移、`search-answer` `llm-judge`，15 条单测）。
- [x] **M10 两阶段合同驱动 EDA 编程 Agent（`src/coder.lisp`、`run-coder.lisp`、`make code`）**：
  - 阶段 1（`negotiate-contract`）：只读工作区/`hiai-core` KB/SKILL lint 探索 + 逐条开放式需求确认 + 签署 `.ailisp-contract.lisp`（含路径防呆校验）；
  - 阶段 2（`execute-contract`）：工作区路径沙箱、断点预检、行尾空白容错与按行号区间 `edit_file`、`;;; END` + 服务端 `:stop` 回合边界、硬执行 SLA（`max_steps`/`max_wall_sec`/`max_tokens`/`write_scope`）与履约账单、定时/后台守护（`BG=1`）与 `sendmail` 交付回执；
  - 面向本地小模型的适配垫片隔离在可拆卸兼容层 `*coder-compat*`（`STRICT=1` 一键卸载），34 条确定性单测；已在本地 `qwen3-coder-next` 实盘完成 CDL 串并联 MOS 合并脚本（7 项交付物 + 9/9 单测 + 邮件回执，15 步 / 1,960 tokens / 44.7s）。
- [ ] **后续规划**：远程 provider 适配器、BFCL parallel/multiple 类目、MCP HTTP/SSE 传输。

---

## 12. 经典 agent 场景 → ailisp 实现

验证“AI 黑话 = 组合 / 闭包 / eval”的论点：经典 agent 模式在 ailisp 里几乎免费，真正的工程量反复落在同样 4 根柱子上。

**① ReAct 工具循环 = agent 即 REPL**（Read 换成 LLM）

```lisp
(defun react (goal tools)
  (let ((ctx goal))
    (loop
      (let ((step (ai ctx :system "ReAct。给出工具调用 s-表达式，或 (done 答案)。"
                      :format :sexpr :into '(either (call form) (done string)) :params '(:temp 0))))
        (if (done? step)
            (return (answer step))
            (let ((obs (safe-eval (form step) :tools tools))) ; tool-use = eval（受限）
              (setf ctx (format nil "~A~%did ~S -> ~S" ctx (form step) obs))))))))
```

**② RAG = 检索 → 注入 → 带引用抽取**

```lisp
(rag "SKILL 中 lessp 的用法是什么？") ; kb-search -> kb-context -> (ai ... :into '(%map :answer string :cites (string)))
```

**③ 反思 / 投票 / 多 agent / 分治**（`src/patterns.lisp`，无需任何框架）

```lisp
(reflect "写一首关于秋天的俳句" :rounds 2)
(vote "17 * 23 等于多少？只答数字" :n 5 :into 'int)
(solve "比较 TCP 和 UDP 的核心区别" :max-depth 2)
```

**④ Plan-and-Execute = 计划即代码**（ailisp 甩开 JSON function-calling 的地方）

```lisp
;; 模型一次性写出可审计、可 diff、可复用的 s-expr 程序，safe-eval 一次求值完成全部控制流
(safe-eval (ai-code task :tools tools) :tools tools)
```

**⑤ 错误恢复 = 原生 CL 条件系统**（`src/repel.lisp`）

```lisp
(repair-eval '(+ 1 (/ 10 0)) :heal (lambda (e form) (declare (ignore e form)) '(+ 1 (/ 10 2))))
```

### 12.1 核心交付物 = 4 根柱子

| 场景 | agent 逻辑（几乎免费） | 真正的工程量（= 核心交付物） |
|---|---|---|
| ReAct | `loop` + `ai` + `eval` | **`safe-eval`、schema** |
| RAG | 函数组合 | **向量检索（`hiai-core` KB）** |
| 反思 / 投票 / 多 agent / 分治 | 迭代 / 扇出 / 闭包 / 递归 | **自动采样种子 / 预算刹车** |
| Plan-execute / 领域合成 / 树搜索 | `ai` + `eval` + `tree-search` | **`safe-eval`、确定性验证器（如 SKILL 解释器）** |

> agent 模式 90% 坍缩成 `loop`/`compose`/`closure`/`eval`/`tree-search`，ailisp 让这 90% 蒸发。
> **反复出现的硬骨头只有 4 根柱子：① 受限 `safe-eval`（安全）② 向量检索 ③ schema 校验 ④ 条件恢复。**

---

## 参考

- Pel: A Programming Language for Orchestrating AI Agents — arXiv 2505.13453
- From Tool Calling to Symbolic Thinking: LLMs in a Persistent Lisp Metaprogramming Loop — arXiv 2506.10021
- Governed Metaprogramming: Reclassifying Eval as a Governed Effect — arXiv 2605.05248
- Oracular Programming — arXiv 2502.05310
- DSPy — Khattab et al. 2023 · Mirascope (Python "LLM as typed function")
