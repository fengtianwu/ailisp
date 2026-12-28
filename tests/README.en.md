# ailisp Test Suite & Verification Specification

[中文](README.md) | English

Goal: **prove the 4 core pillars with deterministic unit tests, offline replay, and cross-model benchmarks** rather than relying on hand-wavy demos. This is a core engineering contrast with Pel — **Pel ships zero benchmarks; ailisp ships reproducible evidence.**

---

## Two Tiers

| Tier | Scope | Pass Criterion | Needs Model / Network? |
|---|---|---|---|
| **Layer A: Deterministic Unit Tests** | `safe-eval` sandbox, schema validation/retry, readtable/JSON/model resolution, `repel` condition recovery, `fallback`/`intent`/`nl`/`parallel`, MCP adapter, SKILL interpreter/linter/self-heal, `tree-search`/`mcts` & graders, contract-driven coding agent (sandbox/SLA/schedule/email/line-range edits) | **100% exact pass** (`246/246`, pure functions / static checks / `mock-model`) | No (plain SBCL) |
| **Layer B: Offline Replay & Live Benchmarks** | Recorded live agent flows via `record`/`replay`, live agent/RAG/SKILL/search scripts, BFCL v3 and composability head-to-head benchmarks | Offline replay **3/3 exact reproduction**; live/benchmarks report accuracy, calls, tokens, and latency | Replay: No; Live/Bench: `hiai-core` |

> Core rule: **anything verifiable mechanically (sandbox, schema, restarts, search graph, protocol codecs, graders) lives in Layer A with zero model dependency.** Live model behavior is frozen into CI via `record/replay` and measured cross-model via benchmarks.

---

## Determinism Strategy (Taming LLM Nondeterminism)

- **Offline CI gate (`make ci`)**: runs `make test` (246 deterministic unit tests) + `make replay` (3 recorded live flows reproduced offline), zero network, completes in seconds.
- **Record / Replay (`src/replay.lisp`)**: intercepts at the polymorphic `chat` boundary; `record-model` saves `(request → response)` pairs keyed by `(messages + params)` into `tests/fixtures/*.lisp`, and `replay-model` replays them in order offline (order-independent across keys, preserves retries).
- **Benchmark fairness standards**:
  - `make bench` (n=16): symmetric format-neutral tool signatures and type placeholders across s-expr and JSON (`temp 0`).
  - `make bfcl` (real BFCL v3 simple, `N=40` or `N=400`): measures completion tokens, normalizes boolean representations, and fairly accepts optional `null` parameters.
  - `make compose` (19 multi-step + control-flow tasks): `plan-execute` vs same-model content-JSON sequential tool-chaining (with boolean `NIL` returned as `"false"`, not `"error"`).

---

## Layout & The 19 Deterministic Testsets (246 Cases Total)

```text
tests/
  README.md                  ← Chinese test suite overview
  README.en.md               ← This file
  runner.lisp                ← Unified test runner (run-all / deftestset)
  unit/                      ← Layer A deterministic unit tests (19 files, 246 cases)
  fixtures/                  ← Layer B record/replay fixtures (3 recorded live flows)
    react-weather.lisp       ← End-to-end ReAct tool-calling flow
    build-ssq.lisp           ← End-to-end incremental build-agent flow (result = 1794)
    solve-tcp-udp.lisp       ← End-to-end recursive divide-and-conquer solve flow
```

### `tests/unit/` Inventory

| Testset File | Cases | Covered Modules & Assertions |
|---|---:|---|
| `safe_eval.cases.lisp` | 34 | **Pillar 1**: whitelisted tools, unauthorized/dangerous denial, `lambda` `&optional`/`&key`/`&aux` init-form escape blocking, `quote`/dotted-pair/vector smuggled-fn blocking, malformed/cyclic list guards, host special-var blocking, `:cl`-only builtins, Lisp-1 bare HOF promotion, timeouts, and `:cost-per-call` budgets |
| `coder.cases.lisp` | 34 | Two-phase contract-driven EDA coding agent: workspace path-escape guards, raw/4-backtick/truncated fence handling, `*coder-readtable*` & detachable `--strict` compat layer, contract roundtrip/validation & fake `cd /workspace` guard, Phase 1 negotiation & Phase 2 self-healing verification, `write_scope`/token/wall-time/deadline SLA enforcement, resume pre-check, `read_file` kwargs, trailing-whitespace & line-range `edit_file`, multi-match line numbers, `;;; END` turn boundary, delivery receipt & mailer hook |
| `eval.cases.lisp` | 28 | `{}` map evaluation, `*settings*` / `with-settings` deep merge, `s2b`/`b2s`, vote/reflect/multi-agent/Wolfram/solve, `*ailisp-data-readtable*` blocking `#L`, RFC 8259 JSON escaping, MCP notification skipping, SQL comment/string guard, `<think>` stripping, `%pick-model-id` active-model resolution, `%openai-params` positive-temp auto-seeding |
| `skill.cases.lisp` | 25 | Cadence SKILL evaluator (recursion/loops/lists/strings/operator aliases), unary `minus` & `sprintf` dest diagnostics, C-style `fn(a b)` normalization, line-pinpointing parenthesis diagnostics (early-closed `let`), skipping prose parens before code, preserving trailing unmatched `)`, mock self-heal loop |
| `search.cases.lisp` | 15 | `tree-search` (best-first / beam), `mcts` (UCT), `search-skill` teleport & partial-score retention, `workspace-checkpoint`/`workspace-restore` mutable-state teleport, `search-build`, `llm-judge` normalization, and `search-answer` |
| `schema.cases.lisp` | 14 | **Pillar 3**: conformant acceptance, missing/wrong-type/extra-field/list-element/`either`-tag rejection, mock retry success & exhaustion error, falsy JSON `false` (`NIL`) accepted as valid |
| `bfcl.cases.lisp` | 13 | BFCL grader: optional omitted/`null`, required `null` rejected, alternative ground truths, boolean equivalence, comma arrays/tuples, Python single-quoted string recovery |
| `grade.cases.lisp` | 11 | In-house benchmark grader (s-expr / JSON correctness, wrong tool/arg, malformed input, Python `foo()`, markdown fences) |
| `build.cases.lisp` | 10 | Incremental build: bottom-up helpers, refusing builtin/tool shadowing, `spec` stub verification, list-literal normalization, multi-form self-heal |
| `repel.cases.lisp` | 9 | **Pillar 4**: restartable `eval-error` from `safe-eval`, `retry-with`/`use-value`/`skip`, re-running `walk-check` on repairs, state preservation, bounded heal |
| `fallback.cases.lisp` | 8 | L3 symbolic fallback: synthesis by name, recursive helper materialization, example-verified retry, dangerous-name refusal, `max-synth` cap |
| `intent.cases.lisp` | 8 | `intent` macro: macroexpand synthesis, recursive `fib`, whitelisted tools, bad-example/disallowed-op/unparseable retry & exhaustion |
| `mcp.cases.lisp` | 7 | MCP adapter: `inputSchema` parameter ordering, positional-to-named mapping, out-of-order keyword args, text block concatenation, `tool` wrapping |
| `parallel.cases.lisp` | 7 | AST dependency extraction, topological layering (chains/diamonds/external deps/cycle detection), parallel vs sequential equivalence |
| `nl.cases.lisp` | 6 | L4 `#L` reader macro: direct expressions, `loop`/`reduce` allowance, unsafe/unparseable retry, whitelisted tools |
| `agent.cases.lisp` | 5 | ReAct loop: single/multi tool calls, immediate `done`, unauthorized call denied while loop survives, empty tool-list guard |
| `params.cases.lisp` | 5 | `:params :auto` policy: `temp 0` for schema/tools, `0.7` for creative EN/ZH prompts, `0.2` default |
| `replay.cases.lisp` | 4 | `record-model` / `replay-model` round-trips (single tool, multi tool, immediate done) and missing-fixture detection |
| `rag.cases.lisp` | 3 | **Pillar 2**: `hiai-core` `/kb/search` JSON hit parsing (ordered multi-hit, empty, single-hit) |
| **Total** | **246** | **100% pure SBCL offline, `make test` passes 246/246** |

---

## Running Tests & Benchmarks

```sh
# Offline CI (no model, no network)
make test            # Run all 19 unit testsets (246/246)
make replay          # Reproduce all 3 recorded live flows in tests/fixtures/ offline
make ci              # test + replay (default CI gate)

# Live verification (requires local hiai-core running)
make test-live       # Free text + schema extraction
make agent           # ReAct tool-calling loop
make rag             # RAG retrieval + citations
make build           # Incremental-construction agent
make sql             # SQLite read-only query agent
make mcp             # MCP stdio subprocess + ReAct
make skill           # Cadence SKILL domain self-healing agent
make search          # write-skill vs best-first vs MCTS/UCT + llm-judge
make code            # Two-phase contract-driven EDA coding agent (WS=/TASK=/CONTRACT=/BG=1/EMAIL= etc.)
make record          # Re-record live flows into tests/fixtures/

# Cross-model benchmarks (requires local hiai-core running)
make bench           # In-house 16-task s-expr vs JSON head-to-head
make bfcl N=40       # Real BFCL v3 simple (pass N=400 for full run)
make compose         # 19-task plan-execute vs JSON tool-chaining
```
