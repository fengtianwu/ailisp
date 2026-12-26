;;;; EVAL testset -- deterministic (forms are pure-evaluated, no model).
;;;; runner evaluates :form and compares to :value.
(in-package :ailisp/tests)

(deftestset eval

  ;; {} map constructor evaluates values (keyword keys literal)
  (:name "map-ctor-evaluates-values"
   :form (%map :a (+ 1 1) :b 30)                                  :value (%map :a 2 :b 30))

  ;; settings: :params deep-merge (global temp + per-call top-k both survive)
  (:name "merge-params-deep"
   :form (let ((m (%merge-params '[:temp 0.2] '[:top-k 40]))) (list (getf m :temp) (getf m :top-k)))
   :value [0.2 40])
  (:name "merge-params-unset-keeps-base"
   :form (%merge-params '[:temp 0.5] :unset)                     :value [:temp 0.5])
  (:name "with-settings-overrides"
   :form (with-settings (:max-retries 3) (getf *settings* :max-retries)) :value 3)

  ;; s2b : symbolic value -> prompt text (into LLM), per target register
  (:name "s2b-string"     :form (s2b "hi")                       :value "hi")
  (:name "s2b-number"     :form (s2b 42)                         :value "42")
  (:name "s2b-json"       :form (s2b '(%map :a 1) :as :json)     :value "{\"a\":1}")
  (:name "s2b-sexpr"      :form (s2b '(+ 1 2) :as :sexpr)        :value "(+ 1 2)")

  ;; b2s : model text -> constrained symbolic value (out of LLM); (values value ok reason)
  (:name "b2s-json-ok"
   :form (multiple-value-list (b2s "{\"a\": 1}" :into '{:a int}))    :value [(%map :a 1) t nil])
  (:name "b2s-type-mismatch"
   :form (multiple-value-list (b2s "{\"a\": \"x\"}" :into '{:a int})) :value [nil nil :type-mismatch])
  (:name "b2s-unparseable"
   :form (multiple-value-list (b2s "@@@" :into '{:a int}))            :value [nil nil :unparseable])
  (:name "b2s-json-false-is-nil"   ; JSON false -> NIL so `bool` validates
   :form (multiple-value-list (b2s "{\"f\": false}" :into '{:f bool}))  :value [(%map :f nil) t nil])

  ;; agent patterns = thin compositions of the cell (mock model = no network)
  (:name "majority"            :form (%majority '("x" "y" "x"))                       :value "x")
  (:name "vote-self-consistency"
   :form (vote "q" :model (make-mock-model :responses '("A" "B" "A" "A" "C")) :n 5)   :value "A")
  (:name "reflect-iterates"
   :form (reflect "q" :model (make-mock-model :responses '("draft" "better" "best")) :rounds 2)
   :value "best")
  (:name "llm-tool-calls-sub-llm"
   :form (funcall (tool-fn (llm-tool 'helper :model (make-mock-model :responses '("sub says hi")))) "hi?")
   :value "sub says hi")

  ;; wolfram = a second eval-language target; parse its /wolfram response (pure)
  (:name "wolfram-success"       :form (%wolfram-result {"ran" #t "exit_code" 0 "text" "  Cos[x]  "}) :value "Cos[x]")
  (:name "wolfram-needs-approval" :form (%wolfram-result {"ran" #f "needs_approval" #t})              :value [:needs-approval])
  (:name "wolfram-error"         :form (%wolfram-result {"ran" #t "exit_code" 255 "text" "boom"})     :value [:error "boom"])

  ;; recursive divide & conquer: root splits into B,C; leaves answer; combine (llm->llm)
  (:name "solve-divide-conquer"
   :form (solve "A" :max-depth 2
                :model (make-mock-model :responses
                         '({:split #t :subtasks ["B" "C"] :answer ""}
                           {:split #f :subtasks [] :answer "b"}
                           {:split #f :subtasks [] :answer "c"}
                           {:answer "combined-bc"})))
   :value "combined-bc")

  ;; ---- P0/P1 协议与读表回归测试 ----
  (:name "read-sexpr-safe-blocks-nl-reader"
   :form (multiple-value-list (read-sexpr-safe "#L\"six times seven\""))
   :value [nil nil])

  (:name "json-encode-escapes-tabs-and-controls"
   :form (let* ((orig (format nil "a~Cb~Cc~Cd" #\Tab #\Return (code-char 1)))
                (enc (json-encode orig)))
           (list (null (find #\Tab enc))
                 (null (find #\Return enc))
                 (equal (json-decode enc) orig)))
   :value [t t t])

  (:name "s2b-empty-map-is-json-object"
   :form (s2b '(%map) :as :json)
   :value "{}")

  (:name "mcp-match-response-skips-notifications"
   :form (let ((frames (list '(%map "jsonrpc" "2.0" "method" "notifications/message" "params" (%map))
                             '(%map "jsonrpc" "2.0" "id" 99 "result" "other")
                             '(%map "jsonrpc" "2.0" "id" 2 "result" "hit"))))
           (ailisp::%mget (ailisp::%mcp-match-response (lambda () (pop frames)) 2) "result"))
   :value "hit")

  (:name "sql-guard-allows-comments-and-semicolon-in-string"
   :form (list (%sql-guard "-- leading comment
SELECT 'a;b' AS x")
               (%sql-guard "SELECT 1; DELETE FROM t")
               (%sql-guard "SELECT load_extension('evil')"))
   :value [nil "only a single statement is allowed" "disallowed SQLite function"])

  (:name "strip-think-blocks-in-read-sexpr"
   :form (ailisp::%read-all-sexprs "<think>Let's think (carefully) don't rush</think>(defun sq (x) (* x x)) (done (sq 5))" :ailisp/tests)
   :value [(defun sq (x) (* x x)) (done (sq 5))])

  ;; mlx_lm.server puts HuggingFace cached VL/TTS models before the CLI --model path; %pick-model-id
  ;; must match hiai-core's active chat model (or loaded:true / local path), NEVER data[0] VL/TTS.
  (:name "pick-model-id-matches-hiai-active-over-vl-cache"
   :form (let ((entries (list '(%map "id" "mlx-community/Qwen2.5-VL-3B-Instruct-4bit")
                              '(%map "id" "mlx-community/Qwen3-TTS-12Hz-0.6B-Base-bf16")
                              '(%map "id" "/Users/u/.lmstudio/models/Qwen3-Coder-30B-A3B-Instruct-MLX-4bit")))
               (hiai '(%map "chat_models" ((%map "name" "qwen-4" "label" "MLX-VLM: Qwen4-35B" "current" :false)
                                           (%map "name" "qwen3-coder-30b" "label" "MLX: Qwen3-Coder-30b-A3B 4bit" "current" t))
                            "current" (%map "chat" "qwen3-coder-30b"))))
           (list (ailisp::%pick-model-id entries hiai)
                 (ailisp::%pick-model-id entries nil)))
   :value ["/Users/u/.lmstudio/models/Qwen3-Coder-30B-A3B-Instruct-MLX-4bit"
           "/Users/u/.lmstudio/models/Qwen3-Coder-30B-A3B-Instruct-MLX-4bit"])

  ;; %openai-params: temp=0 stays unseeded, explicit :seed is kept, temp>0 auto-seeds distinctly
  (:name "openai-params-auto-seeds-only-positive-temp"
   :form (let* ((m (make-openai-model))
                (p0 (ailisp::%openai-params '(:temp 0) m))
                (pe (ailisp::%openai-params '(:temp 0.7 :seed 42) m))
                (p1 (ailisp::%openai-params '(:temp 0.7) m))
                (p2 (ailisp::%openai-params '(:temp 0.7) m))
                (s1 (cdr (assoc "seed" p1 :test #'string=)))
                (s2 (cdr (assoc "seed" p2 :test #'string=))))
           (list (null (assoc "seed" p0 :test #'string=))
                 (cdr (assoc "seed" pe :test #'string=))
                 (and (integerp s1) (integerp s2) (/= s1 s2))))
   :value [t 42 t]))
