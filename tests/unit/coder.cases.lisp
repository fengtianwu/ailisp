;;;; Deterministic offline unit tests for the two-phase EDA coding agent (src/coder.lisp).
;;;; Covers: workspace path sandbox, escape-free block + S-expr parsing, contract schema &
;;;; persistence, Phase-1 read-only negotiation, Phase-2 self-healing + hard verification gate,
;;;; SKILL .il deliverable auto-lint, and confirm-mode denial.

(deftestset coder
  ;; 1. Workspace path sandbox
  (:name "sandbox-allows-nested-relpath"
   :kind :sandbox
   :path "sub/dir/file.py"
   :expect :ok)

  (:name "sandbox-rejects-dotdot-escape"
   :kind :sandbox
   :path "../outside.py"
   :expect :deny)

  (:name "sandbox-rejects-nested-dotdot-escape"
   :kind :sandbox
   :path "a/b/../../../etc/passwd"
   :expect :deny)

  (:name "sandbox-rejects-absolute-escape"
   :kind :sandbox
   :path "/etc/passwd"
   :expect :deny)

  (:name "sandbox-rejects-tilde"
   :kind :sandbox
   :path "~/.ssh/id_rsa"
   :expect :deny)

  ;; 2. Block-aware S-expr parser
  (:name "parse-blocks-preserves-raw-python-escapes"
   :kind :parse
   :raw "<think>plan</think>
I will write the script (step 1).
(progn
  (write_file \"a.py\" :block \"code1\")
  (run_shell \"python3 a.py\"))
```block:code1
import re
s = r\"\\s+\" + \"hello\\nworld\"
print(s)
```"
   :expect-forms 1
   :expect-block "code1"
   :expect-contains "r\"\\s+\"")

  (:name "parse-4-backtick-block-allows-inner-triple-backticks"
   :kind :parse
   :raw "(write_file \"doc.md\" :block \"md1\")
````block:md1
```python
print(1)
```
````"
   :expect-forms 1
   :expect-block "md1"
   :expect-contains "```python")

  (:name "parse-lang-colon-block-and-preserves-empty-parens-in-strings"
   :kind :parse
   :raw "(progn
  (write_file \"a.py\" \"x = f.read()\")
  (write_file \"b.py\" :block \"main\"))
```python:main
def main():
    return set()
```"
   :expect-forms 1
   :expect-block "main"
   :expect-contains "def main():")

  (:name "parse-reports-unbalanced-parens"
   :kind :parse-error
   :raw "(write_file \"a.py\" \"hello\"")

  ;; 3. Contract schema + save/load round-trip
  (:name "contract-roundtrip-and-validation"
   :kind :contract-roundtrip)

  ;; 4. Phase 1 draft-contract (mock model: invalid first reply -> retries -> valid contract w/ SLA & delivery)
  (:name "phase1-draft-contract-retries-to-valid"
   :kind :draft
   :script ("not json"
            "{\"title\":\"Test Tool\",\"goal\":\"Add two numbers\",\"language\":\"python\",\"inputs\":[\"two ints\"],\"outputs\":[\"sum\"],\"deliverables\":[\"add.py\",\"test_add.py\"],\"acceptance\":[\"python3 -m unittest test_add.py\"],\"constraints\":[\"stdlib only\"],\"sla\":{\"max_steps\":12,\"max_wall_sec\":180,\"max_tokens\":20000,\"cmd_timeout_sec\":30,\"write_scope\":[\"*\"]},\"delivery\":{\"effective_at\":\"now\",\"deadline\":\"\",\"background\":false,\"email\":\"\",\"notify_cmd\":\"\"}}"))

  ;; 5. Phase 1 interactive negotiate-contract (read-only tool hop + /sign)
  (:name "phase1-negotiate-readonly-hop-and-sign"
   :kind :negotiate
   :input "写个加法脚本
/sign
"
   :script ("(list_files)"
            "工作目录目前为空。这是一个初步合同草案：
```contract
{\"title\":\"Adder\",\"goal\":\"Add integers\",\"language\":\"python\",\"inputs\":[\"ints\"],\"outputs\":[\"int\"],\"deliverables\":[\"add.py\",\"test_add.py\"],\"acceptance\":[\"python3 -m unittest test_add.py\"],\"constraints\":[\"pure python\"]}
```
如无异议请输入 /sign。"))

  ;; 6. Phase 2 execute-contract: premature (done) rejected by verification gate -> edit_file self-heal -> passes!
  (:name "phase2-rejects-premature-done-and-self-heals"
   :kind :execute-heal)

  ;; 7. Phase 2 Cadence SKILL .il deliverable auto-lint + skill_run verification
  (:name "phase2-skill-deliverable-lint-gate"
   :kind :execute-skill)

  ;; 8. Confirm mode blocks unauthorized write
  (:name "confirm-callback-denies-write"
   :kind :confirm-deny)

  ;; 9. Truncated unclosed block is rejected instead of writing a corrupted half-file
  (:name "truncated-unclosed-block-refused"
   :kind :truncated-block)

  ;; 10. Unnamed ```python fence falls back cleanly to :block "id"
  (:name "unnamed-python-fence-fallback-resolves-block"
   :kind :unnamed-block)

  ;; 11. Coder string reader decodes \n/\t and preserves regex \s/\. escapes
  (:name "coder-string-reader-decodes-newlines-preserves-regex"
   :kind :string-escapes)

  ;; 12. Triple-quoted raw strings """...""" and empty string "" work in coder S-exprs
  (:name "coder-triple-quoted-raw-string-and-empty-string"
   :kind :triple-quote)

  ;; 13. Detachable compat layer: *coder-compat* = NIL enforces strict ```block:ID and standard CL readtable
  (:name "strict-mode-detaches-compat-shims-cleanly"
   :kind :strict-compat)

  ;; 14. Contract SLA: write_scope restricts writes to contracted paths/subtrees
  (:name "sla-write-scope-blocks-out-of-scope-file"
   :kind :sla-write-scope)

  ;; 15. Contract SLA: cumulative token budget triggers :budget-exceeded with ledger
  (:name "sla-token-budget-enforces-breach"
   :kind :sla-budget)

  ;; 16. Contract SLA: wall-clock time limit triggers :time-exceeded with ledger
  (:name "sla-wall-time-enforces-breach"
   :kind :sla-wall-time)

  ;; 17. Acceptance guard: rejects hallucinated non-existent `cd /workspace && ...`
  (:name "validate-rejects-fake-cd-workspace"
   :kind :bad-acceptance-path)

  ;; 18. Schedule time parser: now, +Nm/+Nh, HH:MM, YYYY-MM-DD HH:MM, and bad format rejection
  (:name "parse-contract-time-variants"
   :kind :parse-time)

  ;; 19. Delivery report + sendmail hook dispatched on completion
  (:name "delivery-report-and-mailer-hook"
   :kind :delivery-notify)

  ;; 20. Past deadline immediately triggers :time-exceeded and still notifies contact email
  (:name "delivery-past-deadline-breaches-and-notifies"
   :kind :past-deadline)

  ;; 21. Resume pre-check returns :ok in 0 LLM calls when deliverables & tests already pass
  (:name "resume-precheck-short-circuits-zero-steps"
   :kind :resume-precheck)

  ;; 22. read_file accepts both positional and keyword (:start-line / :end-line) args
  (:name "read-file-supports-keyword-and-positional-args"
   :kind :read-file-kwargs)

  ;; 23. edit_file in compat mode accepts literal multi-word code passed to :old-block/:new-block
  (:name "edit-file-accepts-literal-code-in-old-block-compat"
   :kind :edit-literal-block)

  ;; 24. Prose parentheticals like (M1 drain equals M2 source) with no real tool call return parse error
  (:name "parse-rejects-prose-only-parentheticals"
   :kind :prose-parens)

  ;; 25. Explicit ;;; END turn boundary parses cleanly and appears in system prompt
  (:name "turn-boundary-marker-and-parse"
   :kind :turn-boundary)

  ;; 26. edit_file tolerates trailing whitespace on blank lines when match is unique
  (:name "edit-file-trailing-whitespace-unique-match"
   :kind :edit-rtrim)

  ;; 27. edit_file supports line-range replacement and reports line numbers on multi-match
  (:name "edit-file-line-range-and-multimatch-lines"
   :kind :edit-line-range))
