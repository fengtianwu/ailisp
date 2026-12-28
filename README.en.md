# ailisp

[中文](README.md) | English

A Lisp that treats Large Language Models as **first-class functions** (embedded in Common Lisp / SBCL).

Core bet: **give an LLM a language it can write fluently, and let it write a program instead of making N round-trip tool calls.** This turns homoiconicity (code as data) from a classic Lisp curiosity into a practical lever for the LLM era.

> Full design document: [`DESIGN.en.md`](DESIGN.en.md) ([中文](DESIGN.md)); test suite specification: [`tests/README.en.md`](tests/README.en.md) ([中文](tests/README.md)).

---

## Core Model: Three Primitives

The boundary between deterministic **symbolic code** and probabilistic **LLMs** is mediated by **three fundamental functions** (everything else is plain Lisp glue composing them):

| Primitive | Direction | What it does |
|---|---|---|
| **`s2b`** (symbolic → bayesian) | Into the LLM | Encodes symbolic values/context into prompt text (`:as :text/:sexpr/:json`) |
| **`llm`** | Text → Text | Samples `y ~ p(·\|x)` |
| **`b2s`** (bayesian → symbolic) | Out of the LLM | Projects probabilistic text back onto a **constrained** symbolic value (parse + validate, returning a reason on failure). Code mode + `safe-eval` = execution |

```
symbolic --s2b--> text --llm--> text --b2s--> symbolic    ; ai = b2s ∘ llm ∘ s2b + resample on failure
```

**`b2s` inherently carries "constrain + retry"** (Bayesian projection + rejection sampling). It is the system's **trust boundary** — where approximate emergent reasoning collapses into verified symbolic values (`safe-eval` is to an LLM what pencil and paper are to the prefrontal cortex).

Three insights follow immediately: **tool-use = `eval`** (the model emits `(get_weather "Beijing")`, code-mode `b2s` + `safe-eval` runs it); **agent = REPL** (Read = `llm` → Eval → Loop); **an LLM is a function → nestable and recursive**.

## The Agent Spectrum = Composing One Cell

Every named agent pattern is a composition of the same cell `b2s ∘ llm ∘ s2b` — chained, iterated, fanned out, recursed, or searched as a tree. All are implemented and live-verified:

| Pattern | = Cell Composition | Implementation |
|---|---|---|
| Structured call | One cell + resampling | `ai` (`src/ai.lisp`) |
| Chain / RAG | Serial composition (+ context) | Nested `ai` / `rag` (`src/rag.lisp`) |
| Reflection | Iteration (fixed point) | `reflect` (`src/patterns.lisp`) |
| Self-consistency voting | Fan-out + symbolic reduction | `vote` (`src/patterns.lisp`) |
| ReAct (tool-use = eval) | Iteration + code-mode `b2s` | `react` (`src/agent.lisp`) |
| Plan-and-Execute (code synthesis) | Single code-mode cell + `safe-eval` | `bench/compose.lisp` |
| Incremental build + verification | Iteration into a persistent workspace (`spec → stub → verify → defun → done`) | `build-agent` (`src/build.lisp`) |
| Multi-agent | Tool = an `llm` function → **LLM calls LLM** | `llm-tool` (`src/patterns.lisp`) |
| Recursive divide-and-conquer | **Recursion** (depth-bounded) | `solve` (`src/patterns.lisp`) |
| Domain code self-healing agent | Synthesize → lint → sandbox run → multi-turn repair | `write-skill` (`src/skill-agent.lisp`) |
| Search graph (Best-First / MCTS) | Promote trajectory to a navigable search tree + verifier/judge score | `tree-search` / `mcts` / `search-skill` / `search-build` / `search-answer` (`src/search.lisp`) |
| Contract-driven EDA coding agent | Two-phase: interactive read-only negotiation → sandboxed execution (SLA, line-range edits, verify gate, email receipt) | `code-agent` / `negotiate-contract` / `execute-contract` (`src/coder.lisp`) |

> **Key takeaway: multi-agent / hierarchical / divide-and-conquer orchestration needs zero frameworks** — a "sub-agent" is just an `llm` function, "multi-agent" is `llm` functions calling each other, and recursion brakes are `safe-eval`'s budget/depth limits. Roughly 80% of typical AI frameworks just reinvent language primitives (composition, closures, `eval`); ailisp evaporates that 80% and focuses engineering effort on the 4 hard pillars.

## Multi-Language `eval` Targets

Only the code-side of `b2s` (`{print, read, eval}`) is language-specific; the `s2b`/`llm`/`b2s` skeleton is language-agnostic. Adding a new target language means plugging in an `eval` tool. **Four languages across paradigms** are implemented and verified:

- **Common Lisp (host)** — functional/imperative, governed by `safe-eval` static code-walking, locked environments, budgets, and timeouts.
- **Wolfram** — symbolic math: the model emits `(wolfram "Integrate[Sin[x]^2, x]")` → `hiai-core` `/wolfram` → `x/2 - Sin[2*x]/4`.
- **SQL (SQLite)** — **declarative/relational**: the model emits `(sql "SELECT name FROM city WHERE pop>20")` → `sqlite3 -json` (comment- and string-literal-aware single-statement read-only `SELECT` guard) → decoded back into `(%map ...)` rows.
- **Cadence SKILL (EDA Lisp dialect)** — **embedded domain interpreter**: `src/skill.lisp` implements a SKILL list-notation reader (with transparent `fn(a b)` C-style call normalization), line-pinpointing parenthesis linter, and sandboxed evaluator in CL, serving as a genuine deterministic verifier for `write-skill` and `search-skill`.

Across all four, only `eval_X`/`read_X` changes (in-process sandbox, subprocess, or HTTP); the `s2b`/`llm`/`b2s` core stays untouched.

## The 4 Hard Pillars (Where Real Engineering Lives)

1. **`safe-eval` (security foundation)** — restricted execution of LLM-generated code: static code-walk denying unauthorized symbols (deep-walking `lambda` `&optional`/`&key`/`&aux` init-forms, quoted/vector function designators, cycle/dotted-list guards, blocking host special/global/constant variables, restricting whitelisted builtins to the `:cl` package) + Lisp-1 bare HOF argument promotion + recursive environment lock + timeout & `:cost-per-call` metering + catching arbitrary runtime errors. Untrusted model text is parsed with an isolated `*ailisp-data-readtable*` (disabling `#L` read-time synthesis) and `<think>...</think>` stripping.
2. **Schema validation** — structured output + strict type checking + error-feedback retries.
3. **Vector retrieval (RAG)** — grounded retrieval + cited answers via [hiai-core](../hiai-core).
4. **Condition recovery (REPeL)** — runtime errors in LLM code are wrapped as **restartable `eval-error` conditions** with `retry-with`, `use-value`, and `skip` restarts so outer handlers self-heal without discarding computed state; `repel` connects that loop to the model (exact CL error → repair → re-checked by `walk-check` → resume). Separating signal (`safe-eval`), policy (handler), and recovery (restart) is Common Lisp's condition system at its best.

## API Layers

```
chat   (model, messages, params) → (values text tokens)           ← polymorphic raw boundary (mock / openai / record / replay)
  ↑
llm    (prompt :model :system :params :context :history :skills)  ← message assembly → raw text
  ↑
ai     (... :into :max-retries :format :read-package)             ← schema / validate / retry → verified value
  ↑
react / rag / plan-execute / build-agent / write-skill / search   ← agentic orchestration & search
```

- **Models are values**: `(make-openai-model :url ... :id ...)`; default global `*model*`. `:id :auto` dynamically resolves the active model (`loaded: true` → matching `hiai-core :8100/models` current chat model → local `--model` path, 5s TTL cache), so switching models takes effect without restarting Lisp.
- **Sampling parameters**: `:params '(:temp 0.7 :top-p 0.9 :top-k 40 :max-tokens 512 :seed 42 ...)`, or `:auto` (intent-derived temperature). When `temp > 0` and `:seed` is omitted, `openai-model` injects a fresh per-call seed so local MLX servers (which otherwise reuse a fixed default seed) actually produce diverse samples for `vote`, retries, and tree search.
- **Settings**: global `*settings*` profile with per-call overrides and deep-merged `:params`; `with-settings` for scoped overrides.
- **`[]`/`{}` reader sugar**: `[a b c]` literal data lists, `{:k v}` map constructors (evaluating `v` in code position).

## Current Status

- **`make test`: 246/246 passing** (19 unit testsets, pure SBCL, no network, deterministic); **`make ci`** = `test` + `replay` (3 recorded live agent flows reproduced offline, zero network); `ailisp.asd` loads all 24 `src/` modules with **0 compiler warnings**.
- Layout:
  - `src/`: `package` / `reader` / `schema` / `model` / `skills` / `ai` / `safe-eval` / `agent` / `repel` / `rag` / `build` / `patterns` / `wolfram` / `sql` / `intent` / `fallback` / `parallel` / `nl` / `replay` / `mcp` / `skill` / `skill-agent` / `search` / `coder`
  - `bench/`: `grade` / `harness` / `bfcl` / `compose`
  - `tests/`: `runner.lisp` + 19 `unit/*.cases.lisp` + `fixtures/`
  - `examples/`: `mcp-add-server.lisp` (zero-dependency stdio MCP sample server)
  - Entry scripts: `demo.lisp` / `showcase.lisp` / `repl.lisp` / `run-*.lisp`
- Live path connects to `hiai-core`'s local OpenAI-compatible server (`:8080`) and KB/Skills/Wolfram/Models service (`:8100`), piping JSON over `curl --data-binary @-` with timeouts and full RFC 8259 control-character escaping.

## Empirical Findings (Honest, Cross-Model, Reproducible)

The point of benchmarking is **letting data correct design intuition** (unlike Pel, which ships zero benchmarks):

- **In-house single-call tool benchmark (`make bench`, n=16, symmetric fair prompts)**: both s-expr and JSON achieve **16/16 (100%)** on `qwen3-coder-30b` and `qwen-4`, with s-expr using **~35–37% fewer output tokens**.
- **Real single-call tool benchmark (BFCL v3 simple, n=400, cross-model)**: s-expr **≈** JSON — accuracy is nearly at parity (within 1–10pts depending on model, with optional `null` parameters fairly normalized), and output tokens are comparable or slightly lower. **Single-call token savings alone are not the killer argument.**
- **Multi-step + control flow (`make compose`, 19 tasks, coder model)**: `plan-execute` (model synthesizes one s-expr program, `safe-eval` executes it once) scores **17/19** in **1.3 avg calls and 650 total tokens**; sequential JSON tool-chaining on the same model scores **7/19** (**8.3 avg calls, 14,366 total tokens**) — **~6× fewer round-trips** and **>95% fewer tokens**.
- **Highly model-dependent**: the same `plan-execute` suite takes ~366–650 tokens on coder models (`qwen-coder-next` / `qwen3-coder-30b`) vs tens of thousands of reasoning tokens on heavy reasoning models.

> **Conclusion: ailisp's value lies in compositional efficiency with the right model — having the LLM write a verifiable program rather than chasing single-call token micro-savings.** This directly answers Pel's critique that "function-calling cannot express control flow."

## Quick Start

Requires [hiai-core](../hiai-core) running with a chat model loaded (code models such as `qwen-coder-next` / `qwen3-coder-30b` shine on `plan-execute` and SKILL synthesis; `qwen-4` is also cross-model verified).

```sh
make test        # Deterministic test suite 246/246 (no model, no network)
make ci          # Offline CI gate: test + replay (reproduces recorded live flows, no network)
make showcase    # Full guided tour: 3 primitives / agent patterns / multi-language eval
make demo        # 4 quick demos: extraction / classification / plan-execute / ReAct
make repl        # Interactive ailisp REPL (auto-enters :ailisp package & *ailisp-readtable*)
make build       # Incremental-construction agent (spec -> stub -> verify -> defun -> done)
make patterns    # reflect / vote / multi-agent (llm-tool) / divide-and-conquer (solve)
make test-live   # Live: free text + schema-validated extraction
make agent       # ReAct agent (tool-use = eval)
make rag         # RAG (retrieve + cited answer)
make bench       # s-expr vs JSON head-to-head (16 tasks)
make bfcl N=40   # Real Berkeley FCL v3 simple (optional N=400 full run)
make compose     # plan-execute vs JSON tool-chaining (19 multi-step + control-flow tasks)
make sql         # SQL as a declarative eval language (offline self-check + live react)
make intent      # intent macro: macroexpand-time LLM synthesis frozen to disk cache
make repel       # Self-heal: runtime error -> restartable condition -> model repair
make fallback    # Symbolic fallback: undefined fn -> synthesize by name -> continue
make parallel    # AST dependency layering + concurrent synthesis of independent helpers
make nl          # NL reader macro: #L"natural language" -> read-time synthesis + cache
make record      # Record live agent flows (react/build/solve) into tests/fixtures/
make replay      # Replay recorded flows offline and assert identical results (CI)
make mcp         # MCP external tool source: stdio MCP server -> ailisp tools -> react
make skill       # Real domain agent: Cadence SKILL authoring (write -> lint -> run -> repair)
make search      # Search graph: write-skill vs best-first vs MCTS/UCT + search-answer (llm-judge)
make code        # Two-phase contract-driven EDA coding agent (negotiate -> scheduled/bg execute & email receipt)
```

### Contract-Driven Coding Agent (`make code`)

Designed for real engineering & EDA scripting tasks (Python, Cadence SKILL `.il`, etc.), split into two phases: **Phase 1** inspects the workspace and `hiai-core` KB read-only, clarifies requirements one question at a time, and persists `<ws>/.ailisp-contract.lisp` on `/sign`; **Phase 2** executes autonomously inside a workspace path sandbox with enforced SLA limits, independent verification gates, and delivery receipts:

```sh
# 1. Interactive contract negotiation followed by immediate execution
make code WS=/tmp/my-eda-1 TASK="Write a Python script to merge series/parallel MOS devices in a CDL netlist"

# 2. Scheduled/background execution with SLA caps + sendmail delivery receipt
make code WS=/tmp/my-eda-1 CONTRACT=/tmp/my-eda-1/.ailisp-contract.lisp \
          STEPS=20 WALL=600 BUDGET=40000 AT="23:00" DEADLINE="08:00" EMAIL=you@example.com BG=1

# 3. Strict mode (detaches the *coder-compat* local-model shim layer)
make code WS=/tmp/my-eda-1 CONTRACT=/tmp/my-eda-1/.ailisp-contract.lisp STRICT=1
```

Try it inside `make repl`:
```lisp
(ai "Extract name and age: Alice, 31" :into '(%map :name string :age int)) ; => (%map :name "Alice" :age 31)
(llm "Tell a one-line joke" :params '(:temp 1.0))                         ; raw text
```

## Relation to Pel & Prior Work

ailisp shares roots with [Pel](https://arxiv.org/abs/2505.13453) (homoiconic LLM orchestration language) and DSPy / Mirascope ("LLM as typed function" in Python). What sets ailisp apart: **real macros + code synthesis (Pel drops macros), strict schemas, caching/observability, `eval` as a governed effect, verifier-driven tree search**, and **actually building and benchmarking it across models**.

## Landed Capabilities & Roadmap

- **Still ahead**: additional remote providers and benchmark categories (BFCL parallel/multiple); HTTP/SSE transport for MCP (currently stdio) and richer content types.

> **Landed: `intent` macro (`src/intent.lisp`)** — compile-time LLM code synthesis ("freezing" natural language into code). `(define-intent fib (n) "nth Fibonacci number" :examples (((10) 55)))` synthesizes the body at macroexpand time, verifies it via `walk-check` and examples, and caches it to disk keyed by intent (online once, offline thereafter; committing the cache freezes the program). 8 unit tests, `make intent`.

> **Landed: Condition recovery / Self-healing REPeL (Pillar 4, `src/repel.lisp`)** — `safe-eval` wraps runtime errors as **restartable `eval-error` conditions** offering `retry-with`, `use-value`, and `skip`. `repair-eval` is the primitive; `repel` wires the loop to an LLM (exact CL error → repair → re-checked by `walk-check` → resume without losing state). 9 unit tests, `make repel`.

> **Landed: Symbolic fallback (DESIGN §7 L3, `src/fallback.lisp`)** — calling an undefined function triggers an `undefined-function` handler that synthesizes the function by name (and optional examples), checks it with `walk-check`, installs it, and invokes `continue`. Supports recursive materialization (`sumsq` → `sq`), refuses dangerous names, cleans up on exit, and caps recursion with `max-synth`. 8 unit tests, `make fallback`.

> **Landed: AST dependency-graph auto-parallelism (DESIGN §7, `src/parallel.lisp`)** — walks `defun` ASTs to extract call dependencies → topological layering (`dep-layers` with cycle detection) → executes independent nodes in each layer concurrently via `sb-thread` (`run-graph` / `synth-graph`), overlapping LLM round-trips across independent helpers. 7 unit tests, `make parallel`.

> **Landed: NL reader macro `#L` (DESIGN §3 L4, `src/nl.lisp`)** — embeds natural language directly in source code; translated at **read time** into a single `walk-check`-verified, disk-cached Lisp expression: `(* 100 #L"the number of days in a non-leap year")` reads as `(* 100 365)` → `36500`. Untrusted model text is always read with `*ailisp-data-readtable*` to prevent `#L` injection. 6 unit tests, `make nl`.

> **Landed: Record/Replay for offline CI (`src/replay.lisp`)** — intercepts at the `chat` boundary: `record-model` saves every `(request → response)` pair into `tests/fixtures/`; `replay-model` replays offline keyed by `(messages + params)` (order-independent, preserves retries). Ships 3 recorded live flows (`react-weather`, `build-ssq`, `solve-tcp-udp`); `make ci` = `test` + `replay` completely offline. 4 unit tests, `make replay`.

> **Landed: MCP external tool adapter (`src/mcp.lisp`)** — `mcp-connect` spawns a stdio MCP server (newline-delimited JSON-RPC 2.0, skipping server notifications and strictly matching response `id`s) → `tools/list` → extracts ordered parameter names from `inputSchema` and wraps each tool as a standard ailisp `tool` (supporting both positional and out-of-order keyword arguments) for `react`/`build`/`plan-execute`. Includes zero-dependency `examples/mcp-add-server.lisp`. 7 unit tests, `make mcp`.

> **Landed: Cadence SKILL domain agent (`src/skill.lisp` + `src/skill-agent.lisp`)** — implements a Cadence SKILL list-notation reader (transparently normalizing C-style `fn(a b)` calls), line-pinpointing parenthesis linter, and sandboxed evaluator in CL. `write-skill` runs a synthesize → lint → sandbox test → multi-turn `:history` repair loop with targeted diagnostics for `for`, `sprintf`, unary `minus`, integer `quotient`, and early-closed `let` scopes. 25 unit tests, `make skill`.

> **Landed: Search-graph layer (`src/search.lisp`)** — promotes linear retry trajectories into navigable search trees: `tree-search` (best-first / beam) and `mcts` (UCT explore/exploit). Immutable states (`search-skill`) teleport for free; mutable workspaces (`search-build`) teleport via `workspace-checkpoint` / `workspace-restore`; non-verifiable open tasks (`search-answer`) use memoized `llm-judge` scores. 15 unit tests, `make search`.

> **Landed: Two-phase contract-driven EDA coding agent (`src/coder.lisp` + `run-coder.lisp`)** — turns conversational coding into a governed, auditable delivery workflow. **Phase 1** (`negotiate-contract`) inspects the workspace, `hiai-core` KB, and `skill-lint` read-only, clarifies requirements one open-ended question at a time, and signs `.ailisp-contract.lisp` (deliverables, acceptance commands, SLA budgets, schedule, and contact email). **Phase 2** (`execute-contract`) runs autonomously inside a workspace path sandbox via S-expr tools featuring resume pre-checks, trailing-whitespace-tolerant & line-range `edit_file`, explicit `;;; END` + server-side `:stop` turn boundaries, hard-enforced SLA caps (`max_steps`/`max_wall_sec`/`max_tokens`/`write_scope`), independent verification gates, detached scheduled/background execution (`BG=1`), and `/usr/sbin/sendmail` settlement ledgers. Local-model workarounds live in a detachable compatibility layer `*coder-compat*` (disabled with `STRICT=1`). 34 unit tests, `make code`.
