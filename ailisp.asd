;;;; ailisp -- a homoiconic Lisp that treats LLMs as first-class functions.
(asdf:defsystem "ailisp"
  :description "LLM-as-function Lisp (embedded in Common Lisp / SBCL). See DESIGN.md."
  :serial t
  :components ((:module "src"
                :components ((:file "package")
                             (:file "reader")
                             (:file "schema")
                             (:file "model")
                             (:file "skills")
                             (:file "ai")
                             (:file "safe-eval")
                             (:file "agent")
                             (:file "repel")
                             (:file "rag")
                             (:file "build")
                             (:file "patterns")
                             (:file "wolfram")
                             (:file "sql")
                             (:file "intent")
                             (:file "fallback")
                             (:file "parallel")
                             (:file "nl")
                             (:file "replay")
                             (:file "mcp")
                             (:file "skill")
                             (:file "skill-agent")
                             (:file "search")
                             (:file "coder"))))
  :in-order-to ((asdf:test-op (asdf:test-op "ailisp/tests"))))

(asdf:defsystem "ailisp/bench"
  :description "Benchmarks for ailisp (BFCL v3 & multi-step composability)."
  :depends-on ("ailisp")
  :serial t
  :components ((:module "bench"
                :components ((:file "grade")
                             (:file "harness")
                             (:file "bfcl")
                             (:file "compose")))))

(asdf:defsystem "ailisp/tests"
  :description "Deterministic test suite for ailisp."
  :depends-on ("ailisp" "ailisp/bench")
  :serial t
  :components ((:module "tests"
                :components ((:file "runner"))))
  :perform (asdf:test-op (o c)
             (let ((fails (uiop:symbol-call :ailisp/tests :run-all)))
               (unless (and (integerp fails) (zerop fails))
                 (error "ailisp test suite had ~A failure~:p" fails)))))
