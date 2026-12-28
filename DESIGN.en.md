# ailisp — Design Document (v0.3)

[中文](DESIGN.md) | English

> A Lisp that treats Large Language Models as **first-class functions**. Core bet: push
> "LLMs writing code / code generating code" to its logical conclusion via homoiconicity,
> while **explicitly governing LLM uncertainty, cost, and security** at the language level —
> the exact piece missing from prior approaches (Pel, DSPy, JSON function-calling).

---

## 0. Core Model: Three Primitives + Agent Synthesis (v0.3)

The boundary between deterministic **symbolic code** and probabilistic **LLMs** is mediated by three fundamental functions; everything else is plain Lisp glue composing them:

- **`s2b`** (symbolic → bayesian): symbolic value → prompt text (`:as :text/:sexpr/:json`).
- **`llm`**: text → text (sampling).
- **`b2s`** (bayesian → symbolic): text → constrained symbolic value (parse + validate, returning a reason on failure; code mode + `safe-eval` = execution).

`ai = b2s ∘ llm ∘ s2b + resampling`. **`b2s` is the trust boundary** (constrain + retry = Bayesian projection + rejection sampling).
**The agent spectrum = composing this single cell** serially, iteratively, in fan-out, recursively, or as a search graph: `reflect` (iteration), `vote` (fan-out), `react` (iteration + code mode), `build-agent` (iteration into a persistent workspace), `llm-tool` (tool = `llm` function → LLM calls LLM = multi-agent), `solve` (recursive divide-and-conquer), `write-skill` (domain interpreter loop), and `tree-search`/`mcts` (navigable search graphs with teleportation).
**Hierarchical / multi-agent / divide-and-conquer orchestration needs zero frameworks** — a sub-agent is an `llm` function, and recursion brakes are `safe-eval` budgets/depths.

**The cell = `b2s ∘ llm ∘ s2b`**. Every agent pattern is characterized by four orthogonal axes: **(1) `b2s` mode** (data vs code+eval), **(2) composition shape** (serial / iterative / fan-out / recursive / tree search), **(3) control-flow location** (in host Lisp vs synthesized into LLM code), and **(4) state model** (stateless / text transcript / call stack / mutable workspace / teleportable search node). The state-model axis is the real watershed separating `react`, `solve`, `build-agent`, and `search`:

| Pattern | `b2s` | Composition | Where state lives | Execution |
|---|---|---|---|---|
| `ai` | Data | Single cell + resampling | None | — |
| `reflect` | Data/text | Iteration (fixed point) | Previous draft (`:context`) | — |
| `vote` | Data/text | Fan-out + symbolic reduction | None (independent) | — |
| `react` | **Code**, 1 form/turn | Iteration | **Fed-back text transcript** | `safe-eval` (interpreted, side-effect-free) |
| `solve` | Data (plan/combine) | **Recursion** (depth-bounded) | **Call stack** (isolated subtasks) | No code eval, pure text reduction |
| `build-agent` | **Code**, multi-form/turn | Iteration | **Live session `fdefinition`s** | `eval` + `unwind-protect` teardown |
| `write-skill` | **Domain code** | Iteration (multi-turn `:history` repair) | Prior candidate + fault | In-process SKILL interpreter sandbox |
| `search-skill` | **Domain code** | **Search tree** (Best-First / MCTS) | **Immutable source string** (free teleport) | `skill-score` deterministic verifier |
| `search-build` | **Code** | **Search tree** (Best-First / MCTS) | **Mutable workspace checkpoint** (restore teleport) | `workspace-restore` + example scoring |
| `search-answer` | Data/text | **Search tree** (Best-First / MCTS) | Immutable text + memoized score cache | `llm-judge` probabilistic score |
| `code-agent` | **Code + raw fences** | **Two-phase** (negotiate → iterated execution) | **Workspace filesystem** + contract/ledger | Path sandbox + SLA gates + independent verify |

> Reading the table: `react` and `build-agent` are isomorphic (iterated cell + code-mode `b2s`), differing only in state model — `react` keeps a text transcript, while `build-agent` mutates live function definitions and cleans up via `unwind-protect`. `solve` delegates state entirely to the call stack: **recursion is decomposition, `max-depth` is the brake**. `src/search.lisp` promotes the linear trajectory into a **teleportable search graph**: immutable states (`search-skill`) teleport for free; mutable workspaces (`search-build`) teleport via `workspace-checkpoint`/`workspace-restore`; non-verifiable open tasks (`search-answer`) fall back to memoized probabilistic `llm-judge` scores.

**Multi-language targets**: Only the code end of `b2s` (`{print, read, eval}`) is language-dependent; switching languages means adding an `eval` tool. **Four cross-paradigm languages** are implemented and verified:
Common Lisp (host, functional), Wolfram (symbolic math via `hiai-core` `/wolfram`), SQL (declarative/relational via `sqlite3 -json` behind a comment- and string-aware read-only `SELECT` guard), and Cadence SKILL (EDA Lisp dialect with an in-CL reader, C-style `fn(a b)` call normalizer, line-pinpointing parenthesis linter, and sandbox evaluator). The `s2b`/`llm`/`b2s` core never changes.

**The `intent` macro (implemented, `src/intent.lisp`): compile-time code synthesis (freezing).** Evaluates `b2s(:sexpr) ∘ llm ∘ s2b` at **macroexpand time** — `(define-intent fib (n) "nth Fibonacci number" :examples (((10) 55)))` synthesizes the body, checks it with `walk-check` and examples (supporting self-recursion via temporary `fbind`), and expands into a plain `(defun ...)`. **Reproducibility comes from a disk cache** keyed by `(name params description examples)` (online once, offline thereafter; committing the cache freezes the program). This is the strongest form of "lowering" — collapsing natural language once into frozen symbolic code.
See [`README.en.md`](README.en.md) for the full overview. Sections §1–§12 below preserve the complete architectural rationale and M0→M9 evolution.

---

## 1. Positioning in One Sentence

**ailisp = a homoiconic Lisp designed for human + LLM collaborative programming, where an LLM is a typed, costed, cacheable, governed special function.**

Boundaries with adjacent work:

| Approach | Goal | What's missing |
|---|---|---|
| **Function/Tool calling** | LLM invokes predefined functions | Control flow, composition, scaling, verifiability |
| **Raw Python generation** | Flexibility & ecosystem | Security (requires sandboxing), weak capability scoping |
| **Pel** (arXiv 2505.13453) | Safe orchestration IR for LLMs | **Macros / schemas / determinism / benchmarks** all missing |
| **DSPy / Mirascope** | LLM = typed function (Python) | No homoiconicity, no metaprogramming |
| **ailisp** | Human + LLM collaboration, LLM = reliable typed function | Built & cross-model benchmarked (see §11) |

---

## 2. Core Thesis: Treating LLMs as "Uncertain Functions"

Benefits: uniform composable building blocks, zero conceptual overhead (just function calls), easy caching and mocking.
Risks that the language must confront head-on rather than hide:

1. **Breaks referential transparency** — identical inputs can produce different outputs, polluting caches, equational reasoning, and debugging.
2. **Probabilistic contracts compound errors** — three 90% stages yield ~73% end-to-end reliability.
3. **Silent failure modes** — instead of crashing, models return plausible hallucinations.
4. **Hidden latency and cost** — one "call" costs hundreds of milliseconds, tokens, and network I/O.
5. **Hidden side effects** — rate limits, timeouts, external dependencies.

> Design principle: **ailisp never pretends an LLM call is `+`.** Uncertain calls are explicitly marked at the syntax, type, and evaluation boundaries so the runtime enforces schemas, retries/restarts, caching, and budgets.

---

## 3. Four-Layer Capability Model (Conservative to Aggressive)

1. **L1 Schema-checked LLM functions** `(ai prompt :into schema)` — structured, validated outputs. Implemented (`src/ai.lisp`, `src/schema.lisp`).
2. **L2 Code generation + `eval` / macros** — LLM produces s-expression programs executed in a sandbox; `intent` freezes synthesis at macroexpand time (`src/intent.lisp`). Implemented.
3. **L3 Symbolic fallback** — invoking an undefined function delegates synthesis-by-name to the LLM via CL's condition system. Implemented (`src/fallback.lisp`).
4. **L4 NL reader macro** — translates embedded natural language into s-expressions at read time. **Implemented (`src/nl.lisp`):** `#L"natural language"` synthesizes an expression at read time, checks it with `walk-check`, and caches it on disk; `(* 100 #L"days in a non-leap year")` reads as `(* 100 365)`. 6 deterministic unit tests, `make nl` live.

**Two killer insights (the homoiconicity dividend):**
- **Tool use = `eval`** — the LLM emits `(get-weather "Beijing")` and `(safe-eval it ...)` runs it; the entire JSON function-calling protocol collapses into governed `eval`.
- **Agent / ReAct = REPL** — Thought → Action → Observation is literally Read(LLM)-Eval-Loop.

---

## 4. Syntax & Call Surface

Borrowing machine-writable syntax ergonomics from Pel:

- **`()` for calls vs `[]`/`{}` for literal lists and map sugar** — reduces traditional Lisp `()` overloading: `(+ 1 2)` calls, `[1 "a" #t]` builds a literal list, `{:k v}` constructs a map (evaluating `v` in code position).
- Implemented via **CL reader macros** (`src/reader.lisp`) split across two readtables: `*ailisp-readtable*` (for trusted source code, including `#L`) and `*ailisp-data-readtable*` (for parsing untrusted model output without `#L`).

```lisp
;; L1: full `ai` call -- every knob is a keyword argument, never bound to a specific model
(ai "Extract name and age"
    :model  *model*
    :system "You are a strict information extractor"
    :into   '(%map :name string :age int)
    :params :auto)

;; L2: `intent` macro -- call the LLM once at macroexpand time and freeze into real code
(define-intent fib (n) "the nth Fibonacci number" :examples (((10) 55)))

;; L4: NL reader macro -- translate natural language into a walk-checked form at read time
(* 100 #L"the number of days in a non-leap year")
```

### 4.1 The `ai` Surface & Model-Agnostic Design

**Core primitives never hard-code a model.** All configuration lives in keyword arguments or `*settings*`:

| Keyword | Meaning | Default |
|---|---|---|
| `:model` | Which model to use (a first-class **value**) | `*model*` (dynamic variable) |
| `:system` | System / role prompt | `nil` |
| `:into` | Output schema | free text |
| `:params` | `temp` / `top-p` / `top-k` / `max-tokens` / `seed`… or `:auto` (§5.1) | `:auto` |
| `:context` / `:history` | Grounding context / multi-turn conversation history | `nil` |
| `:skills` | Reusable skill playbooks (§4.2) | `nil` |
| `:max-retries` / `:format` / `:read-package` | Attempts / `:json` or `:sexpr` / intern package | `2` / `:json` / `:ailisp` |

**Models are first-class values** implementing `defmethod chat`: `mock-model`, `openai-model`, `record-model`, and `replay-model`. `openai-model` defaults to `:id :auto`, dynamically resolving the active chat model from `:8080/v1/models` and `hiai-core :8100/models` (`loaded: true` → `current.chat` token match → local `--model` path, cached with a 5s TTL), so switching models works without restarting Lisp.

### 4.2 Tools & Skills (`tool-use = eval` in Practice)

Because **tool-use = `eval`** (§3), exposing tools means passing `tool` structs (`:name`, `:doc`, `:fn`) into the prompt context and the `safe-eval` whitelist:

- **Tool** = a named function with documentation; only explicitly passed tools are visible and callable.
- **Skill** = a reusable playbook fetched via `src/skills.lisp` from `hiai-core /skills` and composed into the system prompt.
- **Pluggable tool sources**: local CL closures, `hiai-core` HTTP endpoints (`/kb/*`, `/wolfram`), SQLite subprocess (`src/sql.lisp`), and **external MCP servers (`src/mcp.lisp`)**. `mcp-connect` spawns a stdio MCP server (newline-delimited JSON-RPC 2.0, skipping server notifications and matching response `id`s) → `tools/list` → wraps each tool from its `inputSchema` parameter order (supporting both positional and out-of-order keyword arguments). Includes zero-dependency `examples/mcp-add-server.lisp` (7 unit tests + `make mcp` live).

---

## 5. Governing Uncertainty (Where ailisp Diverges from Pel)

- **Structured output + validation + automatic retries** — schemas are first-class s-expressions; validation failures feed concrete reasons back into retries (`src/schema.lisp` + `src/ai.lisp`).
- **Determinism, caching, and honest stochasticity** — `:temp 0` + disk cache (`src/intent.lisp`) + `record/replay` (`src/replay.lisp`). Conversely, when `temp > 0` and `:seed` is omitted, `%openai-params` automatically injects a thread-safe per-call seed so local MLX backends (which otherwise reuse a fixed default RNG seed) actually sample diversely for `vote`, retries, and tree search.
- **Observability & cost** — captures completion tokens (`*last-usage*`) and enforces `:budget` / `:cost-per-call` caps in `safe-eval`.
- **NL lowering** — `intent` and `#L` compile natural language once into frozen deterministic code.

### 5.1 Parameter Policy: `:auto`

`:params :auto` (`resolve-params`) derives sensible defaults from intent while remaining fully overridable:

- `:into` schema or `:tools` present ⇒ `temp 0` (deterministic, verifiable, reproducible).
- Creative prompts (matching creative markers in EN/ZH) ⇒ `0.7`.
- General free text ⇒ `0.2`.
- Explicit `:params` or `with-settings` always deep-merges and overrides.

---

## 6. Security (Runtime Governance — Consequence of Host-Embedded CL)

> Architectural choice: **embed inside Common Lisp (see §10)**. Because LLM code executes inside SBCL rather than a tiny closed grammar, security shifts squarely to runtime governance — thoroughly hardened across `src/safe-eval.lisp`, `src/reader.lisp`, and `src/sql.lisp`:

- **Read-time isolation** — untrusted model text is always read with `*read-eval* nil` (blocking `#.` reader execution) and the isolated `*ailisp-data-readtable*` (disabling `#L` read-time LLM synthesis while keeping `[]`/`{}`), after stripping `<think>...</think>` blocks.
- **Static AST code-walk (`walk-check`)** — runs before evaluation:
  - Default-deny whitelist: only explicit `:tools`, `*safe-specials*`, and `*safe-builtins*` verified to reside in the `:cl` package;
  - Deep-walks `lambda` `&optional` / `&key` / `&aux` init-forms (closing lambda-list escape hatches);
  - Deep-walks `quote` lists, dotted pairs, and `#(...)` vectors for smuggled function designators;
  - `%proper-list-p` guards against cyclic/dotted malformed forms (returning `:malformed-form`);
  - Forbids reading or rebinding any host `:special`, `:global`, or `:constant` variable;
  - Lexical-scope-aware `%normalize-hof-fns` promotes Lisp-1 bare HOF arguments (e.g., `(reduce + ...)`, `(mapcar get_population ...)`) to `#'fn` without clobbering lexical locals.
- **Restricted runtime & resource bounds** — recursive `*env-lock*` serializes temporary `fdefinition` installation with `unwind-protect` cleanup; `sb-ext:with-timeout` stops infinite loops; `:budget` + `:cost-per-call` meters tool invocations; arbitrary runtime errors are caught and surfaced as restartable `eval-error` conditions.
- **Cross-language guards** — SQL goes through `%sql-guard` (comment- and string-literal-aware single-statement read-only `SELECT` gate blocking dangerous SQLite functions); Cadence SKILL executes inside an isolated in-CL interpreter that never touches host CL `eval`.

---

## 7. REPL (= Native CL Condition / Restart System)

- **REPeL condition recovery (implemented, `src/safe-eval.lisp` + `src/repel.lisp`)**: `safe-eval` resignals runtime faults as **restartable `eval-error` conditions** offering `retry-with` (re-checked by `walk-check`), `use-value`, and `skip`; without a handler it falls back cleanly to `:abort`. `repair-eval` is the primitive; `repel` wires it to an LLM. 9 deterministic unit tests + `make repel` live.
- **L3 symbolic fallback (implemented, `src/fallback.lisp`)**: attaches a handler to `undefined-function`, synthesizes `(defun ...)` by name (and optional examples), checks it with `walk-check` (forbidding `*dangerous*` while allowing unknown helpers so `sumsq` → `sq` materializes recursively), installs it, and invokes `continue`; cleans up via a saved-alist on exit and caps depth with `max-synth`. 8 unit tests + `make fallback` live.
- **AST dependency-graph auto-parallelism (implemented, `src/parallel.lisp`)**: `defun-deps` extracts call graphs → `dep-layers` computes Kahn topological layers (with cycle detection) → `run-graph` / `synth-graph` executes independent nodes per layer concurrently via `sb-thread`, overlapping independent helper LLM calls. 7 unit tests + `make parallel` live.

---

## 8. Philosophical Split with Pel

> **Pel optimizes for a safe LLM orchestration IR — sacrificing macros, schemas, and determinism.**
> **ailisp optimizes for human + LLM collaboration with LLMs as reliable typed functions — retaining real macros (code synthesis), strict schemas, caching/observability, governed-effect security, and verifier-guided tree search.**

**Adopted from Pel:** `()`/`[]` distinction, condition/restart REPL, AST auto-parallelism.
**Beyond Pel:** real macros + compile-time code synthesis, structured schemas, determinism/caching/costing, runtime capability security, NL reader lowering, tree search / MCTS, and **actually building and benchmarking it across models**.

---

## 9. The 4 Hard Infrastructure Pieces

1. **Model-agnostic inference layer** — polymorphic `chat` boundary (`openai`, `mock`, `record`, `replay`) handling active-model resolution, RFC 8259 escaping, curl stdin piping + timeouts, `<think>` stripping, and positive-temp auto-seeding.
2. **Vector embeddings & retrieval (the R in RAG)** — backed by `hiai-core`'s KB service.
3. **Security sandbox & effect governance** — §6, the primary engineering burden of host-embedded CL.
4. **Reliable schema & domain verification** — §5 plus real target-language verifiers like the Cadence SKILL sandbox.

> Roughly 80% of mainstream AI frameworks re-implement basic language features (composition, closures, macros, `eval`), while ~20% is genuine infrastructure. ailisp evaporates the 80% and concentrates on the 20%.

---

## 10. Host Strategy (Chosen: Embedded (A) in Common Lisp / SBCL)

**(A) Embedded** reuses the host Lisp's reader, macros, and evaluator; **(B) Standalone** builds a custom grammar and runtime from scratch.
**Why Common Lisp (SBCL):** ailisp's hardest features are native CL superpowers — **real reader macros (L4 `#L`), native conditions/restarts (REPeL + L3 fallback), full macros, and fast native compilation**, while `[]`/`{}` takes a dozen lines of reader macros. The entire system has zero Quicklisp dependencies, runs on plain SBCL + `curl`/`sqlite3`, and compiles cleanly via `ailisp.asd` with 0 warnings.

---

## 11. Roadmap & Empirical History (M-1 → M10)

- [x] **M-1 Test-driven foundation** — `tests/` split into Layer A deterministic unit tests and Layer B replay/live evaluations (see [`tests/README.en.md`](tests/README.en.md)).
- [x] **M0 CL/SBCL core package + OpenAI-compatible adapter + schema validate/retry** — `ailisp.asd` covers all 24 `src/` modules (0 warnings); `make repl` enters `:ailisp` with `*ailisp-readtable*`.
- [x] **M1 `ai`/`llm`/`chat` API + `*settings*` / `with-settings` + active-model auto-resolution & positive-temp auto-seeding**.
- [x] **M1.5 `:tools` / `:skills` + ReAct (`tool-use = eval`)** — `src/agent.lisp`, `src/skills.lisp`, with empty-tool guards and full error surfacing.
- [x] **M1.6 RAG (Pillar 2)** — `src/rag.lisp` via `hiai-core` `/kb/search` and `/kb/context`.
- [x] **M2 Syntax sugar**: `:params :auto` + `{}`/`[]` semantics (`%map` evaluates values in code position); an early `~>` pipe macro was removed after benchmarks showed models handle nested s-exprs cleanly without it.
- [x] **M3 L2 Code generation + `intent` compile-time freezing macro** — `src/intent.lisp` + `src/build.lisp` (tool-shadowing protection, normalized spec examples, stalled-stub eviction, tail-placed repair feedback).
- [x] **M4 L4 NL reader macro `#L`** — `src/nl.lisp` (read-time synthesis + disk cache + `*ailisp-data-readtable*` isolation).
- [x] **M5 REPeL condition recovery + L3 symbolic fallback + AST auto-parallelism** — `src/repel.lisp`, `src/fallback.lisp`, `src/parallel.lisp`.
- [x] **M6 Runtime security hardening** — `src/safe-eval.lisp` (deep walk of `lambda` init-forms / `quote` / vectors / cycles / host special vars / `:cl`-only builtins / `:cost-per-call` / timeout / recursive lock), `src/sql.lisp` comment/string-aware guard, RFC 8259 JSON escaping, stdin-piped curl.
- [x] **M7 Single-call tool benchmarks (`bench/harness.lisp`, `bench/bfcl.lisp`) & offline `record`/`replay` CI (`src/replay.lisp`)**:
  - Full BFCL v3 simple (n=400) on Gemma-12B/26B (measuring completion tokens after adding comma-as-whitespace and single-quote string fallback) showed s-expr 73–78% vs JSON 74–79% — honestly refuting the naive "s-expr always wins on single calls" intuition.
  - After fairness fixes (`harness.lisp` symmetric neutral signatures & type placeholders, `bfcl.lisp` optional `null` handling): `make bench` (n=16) hits **16/16 vs 16/16** on both `qwen3-coder-30b` and `qwen-4` (s-expr saving ~35–37% tokens), and `make bfcl N=400` provides reproducible cross-model comparisons.
  - `make ci` = 246/246 deterministic unit tests + 3/3 offline replay flows.
- [x] **M8 Composability benchmark (`bench/compose.lisp`, `make compose`)**:
  - 19 multi-step + control-flow tasks (after fixing JSON-chain boolean `NIL` → `"false"` fairness): on coder models, `plan-execute` achieves **17/19 in 1.3 avg calls and 650 total tokens** vs JSON-chain's **7/19 in 8.3 avg calls and 14,366 total tokens**.
  - Takeaway: compositional code synthesis wins decisively on multi-step control flow when paired with a fluent code model, whereas heavy reasoning models burn excessive reasoning tokens on one-shot synthesis.
- [x] **M9 Domain-language agent + Search-graph layer + MCP adapter**:
  - MCP stdio adapter (`src/mcp.lisp` + `examples/mcp-add-server.lisp`, 7 unit tests);
  - Cadence SKILL interpreter/linter/agent (`src/skill.lisp` + `src/skill-agent.lisp`, C-style `fn(a b)` normalization, line-pinpointing parenthesis diagnostics, multi-turn `:history` repair, 25 unit tests);
  - Search-graph layer (`src/search.lisp`: `tree-search`, `mcts`, `search-skill`, `search-build` checkpoint teleport, `search-answer` `llm-judge`, 15 unit tests).
- [x] **M10 Two-phase contract-driven EDA coding agent (`src/coder.lisp`, `run-coder.lisp`, `make code`)**:
  - Phase 1 (`negotiate-contract`): read-only workspace / `hiai-core` KB / SKILL lint inspection, open-ended one-question-at-a-time clarification, and signed `.ailisp-contract.lisp` (with acceptance path validation);
  - Phase 2 (`execute-contract`): workspace path sandbox, resume pre-check, trailing-whitespace-tolerant & line-range `edit_file`, explicit `;;; END` + server-side `:stop` turn boundaries, hard-enforced SLA (`max_steps`/`max_wall_sec`/`max_tokens`/`write_scope`) with settlement ledger, scheduled/background runner (`BG=1`), and `sendmail` delivery receipts;
  - Local-model workarounds isolated in a detachable `*coder-compat*` layer (`STRICT=1`), 34 deterministic unit tests; live-verified on local `qwen3-coder-next` (CDL series/parallel MOS merger: 7 deliverables + 9/9 unit tests + email receipt in 15 steps / 1,960 tokens / 44.7s).
- [ ] **Next**: remote provider adapters, BFCL parallel/multiple categories, MCP HTTP/SSE transport.

---

## 12. Classic Agent Patterns → ailisp Implementations

Demonstrating that "AI buzzwords = composition / closures / `eval`": classic agent patterns become tiny functions while real engineering concentrates on the same 4 pillars.

**1. ReAct tool loop = Agent as REPL** (Read replaced by LLM)

```lisp
(defun react (goal tools)
  (let ((ctx goal))
    (loop
      (let ((step (ai ctx :system "ReAct. Emit a tool-call s-expr, or (done answer)."
                      :format :sexpr :into '(either (call form) (done string)) :params '(:temp 0))))
        (if (done? step)
            (return (answer step))
            (let ((obs (safe-eval (form step) :tools tools))) ; governed tool-use = eval
              (setf ctx (format nil "~A~%did ~S -> ~S" ctx (form step) obs))))))))
```

**2. RAG = Retrieve → Ground → Extract with Citations**

```lisp
(rag "How does lessp work in SKILL?") ; kb-search -> kb-context -> (ai ... :into '(%map :answer string :cites (string)))
```

**3. Reflection / Voting / Multi-Agent / Divide-and-Conquer** (`src/patterns.lisp`, zero frameworks)

```lisp
(reflect "Write a haiku about autumn" :rounds 2)
(vote "What is 17 * 23? Answer with just the number." :n 5 :into 'int)
(solve "Compare TCP and UDP" :max-depth 2)
```

**4. Plan-and-Execute = Plan as Code** (where ailisp leaves JSON function-calling behind)

```lisp
;; The model writes one auditable, diffable, cacheable s-expr program; safe-eval runs all control flow in 1 shot.
(safe-eval (ai-code task :tools tools) :tools tools)
```

**5. Error Recovery = Native CL Condition System** (`src/repel.lisp`)

```lisp
(repair-eval '(+ 1 (/ 10 0)) :heal (lambda (e form) (declare (ignore e form)) '(+ 1 (/ 10 2))))
```

### 12.1 Core Deliverables = The 4 Pillars

| Pattern | Agent glue (nearly free) | Real engineering (= core deliverables) |
|---|---|---|
| ReAct | `loop` + `ai` + `eval` | **`safe-eval`, schema validation** |
| RAG | Function composition | **Vector retrieval (`hiai-core` KB)** |
| Reflect / Vote / Multi-agent / Solve | Iteration / fan-out / closures / recursion | **Auto-seeding / budget brakes** |
| Plan-execute / Domain synthesis / Tree search | `ai` + `eval` + `tree-search` | **`safe-eval`, deterministic verifiers (e.g., SKILL interpreter)** |

> 90% of agent orchestration collapses into `loop`, `compose`, closures, `eval`, and `tree-search`.
> **The recurring hard engineering is just 4 pillars: (1) governed `safe-eval`, (2) vector retrieval, (3) schema validation, and (4) condition recovery.**

---

## References

- Pel: A Programming Language for Orchestrating AI Agents — arXiv 2505.13453
- From Tool Calling to Symbolic Thinking: LLMs in a Persistent Lisp Metaprogramming Loop — arXiv 2506.10021
- Governed Metaprogramming: Reclassifying Eval as a Governed Effect — arXiv 2605.05248
- Oracular Programming — arXiv 2502.05310
- DSPy — Khattab et al. 2023 · Mirascope (Python "LLM as typed function")
