;;;; ailisp test runner -- loads .cases.lisp as DATA (via *ailisp-readtable*)
;;;; and asserts. Tier-A deterministic: no live model (mock only).
(in-package :ailisp/tests)

(defparameter *case-files*
  '("tests/unit/safe_eval.cases.lisp"
    "tests/unit/schema.cases.lisp"
    "tests/unit/agent.cases.lisp"
    "tests/unit/rag.cases.lisp"
    "tests/unit/eval.cases.lisp"
    "tests/unit/params.cases.lisp"
    "tests/unit/grade.cases.lisp"
    "tests/unit/bfcl.cases.lisp"
    "tests/unit/build.cases.lisp"
    "tests/unit/intent.cases.lisp"
    "tests/unit/repel.cases.lisp"
    "tests/unit/fallback.cases.lisp"
    "tests/unit/parallel.cases.lisp"
    "tests/unit/nl.cases.lisp"
    "tests/unit/replay.cases.lisp"
    "tests/unit/mcp.cases.lisp"
    "tests/unit/skill.cases.lisp"
    "tests/unit/search.cases.lisp"
    "tests/unit/coder.cases.lisp"))

(defun read-cases-file (path)
  "Return the list of (deftestset NAME case...) forms in PATH, read as data."
  (let ((*readtable* ailisp:*ailisp-data-readtable*)
        (*package* (find-package :ailisp/tests)))
    (with-open-file (in path :external-format :utf-8)
      (loop for form = (read in nil :eof)
            until (eq form :eof)
            when (and (consp form) (ailisp:sym= (car form) "DEFTESTSET"))
              collect form))))

;;; ---- per-testset case runners: each returns (values ok-p message) ----

(defun run-safe-eval-case (c)
  (let* ((tools (getf c :tools))
         (env (loop for (sym . form) in (getf c :env)
                    collect (cons sym (eval form))))
         (limits (getf c :limits))
         (form (getf c :form))
         (expect (getf c :expect)))
    (multiple-value-bind (status detail)
        (ailisp:safe-eval form :tools tools :env env :limits limits)
      (ecase expect
        (:ok (cond ((not (eq status :ok))
                    (values nil (format nil "expected :ok got ~A ~A" status detail)))
                   ((and (member :value c) (not (equal detail (getf c :value))))
                    (values nil (format nil "value ~S != ~S" detail (getf c :value))))
                   (t (values t nil))))
        ((:deny :abort)
         (let ((er (getf c :reason)))
           (cond ((not (eq status expect))
                  (values nil (format nil "expected ~A got ~A ~A" expect status detail)))
                 ((and er (not (eq detail er)))
                  (values nil (format nil "reason ~A != ~A" detail er)))
                 (t (values t nil)))))))))

(defun run-validate-case (c)
  (let ((expect (getf c :expect)))
    (multiple-value-bind (pass reason field)
        (ailisp:validate (getf c :schema) (getf c :value))
      (ecase expect
        (:ok (if pass (values t nil)
                 (values nil (format nil "expected :ok got ~A/~A" reason field))))
        (:fail
         (let ((er (getf c :reason)) (ef (getf c :field)))
           (cond (pass (values nil "expected :fail but passed"))
                 ((and er (not (eq reason er)))
                  (values nil (format nil "reason ~A != ~A" reason er)))
                 ((and ef (not (eq field ef)))
                  (values nil (format nil "field ~A != ~A" field ef)))
                 (t (values t nil)))))))))

(defun run-retry-case (c)
  (let* ((schema (getf c :schema))
         (m (ailisp:make-mock-model :responses (getf c :responses)))
         ;; Omit :max-retries (pass :unset) when the case doesn't set one, so a case can
         ;; exercise ai's DEFAULT retry behavior rather than always forcing a value.
         (maxr (if (member :max-retries c) (getf c :max-retries) :unset))
         (expect (getf c :expect))
         (want-calls (getf c :model-calls)))
    (flet ((calls-ok ()
             (or (null want-calls) (= (ailisp:mock-model-calls m) want-calls))))
      (handler-case
          (let ((val (ailisp:ai "t" :model m :into schema :max-retries maxr)))
            (cond ((not (eq expect :ok))
                   (values nil "expected :error but succeeded"))
                  ((and (member :value c) (not (equal val (getf c :value))))
                   (values nil (format nil "value ~S != ~S" val (getf c :value))))
                  ((not (calls-ok))
                   (values nil (format nil "calls ~A != ~A"
                                       (ailisp:mock-model-calls m) want-calls)))
                  (t (values t nil))))
        (ailisp:ai-error (e)
          (cond ((not (eq expect :error))
                 (values nil (format nil "unexpected ai-error ~A" (ailisp:ai-error-reason e))))
                ((let ((et (getf c :error-type)))
                   (and et (not (eq (ailisp:ai-error-reason e) et))))
                 (values nil (format nil "error-type ~A != ~A"
                                     (ailisp:ai-error-reason e) (getf c :error-type))))
                ((not (calls-ok))
                 (values nil (format nil "calls ~A != ~A"
                                     (ailisp:mock-model-calls m) want-calls)))
                (t (values t nil))))))))

(defun run-react-case (c)
  (let* ((tools (loop for (sym . form) in (getf c :env)
                      collect (ailisp:make-tool :name sym :fn (eval form) :doc "")))
         (m (ailisp:make-mock-model :responses (getf c :script))))
    (multiple-value-bind (answer calls)
        (ailisp:react (getf c :goal) tools :model m :max-steps (or (getf c :max-steps) 6))
      (ecase (getf c :expect)
        (:done
         (cond ((and (member :answer c) (not (equal answer (getf c :answer))))
                (values nil (format nil "answer ~S != ~S" answer (getf c :answer))))
               ((and (member :tool-calls c) (not (eql calls (getf c :tool-calls))))
                (values nil (format nil "tool-calls ~A != ~A" calls (getf c :tool-calls))))
               (t (values t nil))))))))

(defun %map-get (m k)
  (loop for (kk v) on (cdr m) by #'cddr when (eq kk k) return v))

(defun run-kb-parse-case (c)
  (let* ((hits (ailisp:kb-parse-hits (ailisp:json-decode (getf c :response))))
         (ids (mapcar (lambda (h) (%map-get h :id)) hits)))
    (cond ((not (equal ids (getf c :expect-ids)))
           (values nil (format nil "ids ~S != ~S" ids (getf c :expect-ids))))
          ((and (member :expect-first-score c)
                (not (eql (%map-get (first hits) :score) (getf c :expect-first-score))))
           (values nil (format nil "first score ~S != ~S"
                               (%map-get (first hits) :score) (getf c :expect-first-score))))
          (t (values t nil)))))

(defun run-eval-case (c)
  (let ((v (eval (getf c :form))))
    (if (equal v (getf c :value))
        (values t nil)
        (values nil (format nil "~S => ~S != ~S" (getf c :form) v (getf c :value))))))

(defun run-build-case (c)
  (let* ((tools (loop for (sym . form) in (getf c :tools)
                      collect (ailisp:make-tool :name sym :fn (eval form) :doc "")))
         (m (ailisp:make-mock-model :responses (getf c :script)))
         (result (ailisp:build-agent (getf c :goal) tools :model m :max-steps 8)))
    (if (equal result (getf c :expect))
        (values t nil)
        (values nil (format nil "result ~S != ~S" result (getf c :expect))))))

(defun run-intent-case (c)
  "Drive synth-fn-form with a mock model (scripted candidate bodies). Deterministic, no
   network: asserts the synthesizer parses/safety-walks/example-verifies + retries."
  (let* ((m (ailisp:make-mock-model :responses (getf c :script))))
    (multiple-value-bind (body ok reason)
        (ailisp:synth-fn-form (getf c :desc) (getf c :params)
                              :examples (getf c :examples) :tools (getf c :tools)
                              :self (getf c :self) :model m :max-tries 4
                              :read-package (find-package :ailisp/tests))
      (declare (ignore reason))
      (ecase (getf c :expect)
        (:ok (cond ((not ok) (values nil "expected synthesis to succeed"))
                   ((not (equal body (getf c :body)))
                    (values nil (format nil "body ~S != ~S" body (getf c :body))))
                   (t (values t nil))))
        (:fail (if ok (values nil (format nil "expected failure but got ~S" body))
                   (values t nil)))))))

(defun run-repel-case (c)
  "Drive repair-eval with a scripted :strategy standing in for the model's repair. Asserts
   the restartable eval-error heals (or aborts) deterministically -- no network."
  (let* ((tools (getf c :tools))
         (env (loop for (sym . form) in (getf c :env) collect (cons sym (eval form))))
         (strategy (getf c :strategy))
         (kind (first strategy))
         (rest (cdr strategy))
         (repair (lambda (failing cause n)
                   (declare (ignore failing cause n))
                   (ecase kind
                     (:retry (if rest (values :retry (pop rest)) nil))
                     (:use-value (values :use-value (first rest)))
                     (:skip (values :skip))
                     (:give-up nil)))))
    (multiple-value-bind (status detail n)
        (ailisp:repair-eval (getf c :form) :tools tools :env env
                            :repair repair :max-repairs (or (getf c :max-repairs) 2))
      (flet ((repairs-ok ()
               (or (not (member :repairs c)) (eql n (getf c :repairs)))))
        (ecase (getf c :expect)
          (:ok (cond ((not (eq status :ok))
                      (values nil (format nil "expected :ok got ~A ~A" status detail)))
                     ((and (member :value c) (not (equal detail (getf c :value))))
                      (values nil (format nil "value ~S != ~S" detail (getf c :value))))
                     ((not (repairs-ok))
                      (values nil (format nil "repairs ~A != ~A" n (getf c :repairs))))
                     (t (values t nil))))
          ((:deny :abort)
           (cond ((not (eq status (getf c :expect)))
                  (values nil (format nil "expected ~A got ~A ~A" (getf c :expect) status detail)))
                 ((and (getf c :reason) (not (eq detail (getf c :reason))))
                  (values nil (format nil "reason ~A != ~A" detail (getf c :reason))))
                 ((not (repairs-ok))
                  (values nil (format nil "repairs ~A != ~A" n (getf c :repairs))))
                 (t (values t nil)))))))))

(defun run-fallback-case (c)
  "Drive call-with-symbol-fallback with a mock model (scripted defuns). Asserts an undefined
   call is synthesized + installed + CONTINUE'd, in call order, with no global leak."
  (let* ((m (ailisp:make-mock-model :responses (getf c :script)))
         (ailisp:*fallback-descriptions* (getf c :descriptions))
         (names (getf c :names)))
    (flet ((no-leak () (or (null names) (notany #'fboundp names))))
      (handler-case
          (multiple-value-bind (val built)
              (ailisp:call-with-symbol-fallback
                (lambda () (eval (getf c :form)))
                :model m :tools (getf c :tools)
                :read-package (find-package :ailisp/tests)
                :max-synth (or (getf c :max-synth) 5))
            (ecase (getf c :expect)
              (:ok (cond ((and (member :value c) (not (equal val (getf c :value))))
                          (values nil (format nil "value ~S != ~S" val (getf c :value))))
                         ((and (member :built c)
                               (not (equal (mapcar #'car built) (getf c :built))))
                          (values nil (format nil "built ~S != ~S" (mapcar #'car built) (getf c :built))))
                         ((not (no-leak)) (values nil "a synthesized fn leaked (still fbound)"))
                         (t (values t nil))))
              (:error (values nil "expected error but synthesis succeeded"))))
        (error (e)
          (cond ((not (eq (getf c :expect) :error))
                 (values nil (format nil "unexpected error ~A" e)))
                ((not (no-leak)) (values nil "a synthesized fn leaked after error"))
                (t (values t nil))))))))

(defun run-parallel-case (c)
  "Assert the pure dependency machinery + the layer executor's parallel==sequential property."
  (cond
    ((member :forms c)                                    ; layers inferred from defun ASTs
     (let ((got (ailisp:defun-layers (getf c :forms))))
       (if (equal got (getf c :expect-layers)) (values t nil)
           (values nil (format nil "layers ~S != ~S" got (getf c :expect-layers))))))
    ((eq (getf c :expect) :cycle)
     (handler-case (progn (ailisp:dep-layers (getf c :names) (getf c :deps))
                          (values nil "expected a cycle error"))
       (error () (values t nil))))
    ((member :expect-layers c)                            ; explicit names/deps layering
     (let ((got (ailisp:dep-layers (getf c :names) (getf c :deps))))
       (if (equal got (getf c :expect-layers)) (values t nil)
           (values nil (format nil "layers ~S != ~S" got (getf c :expect-layers))))))
    (t                                                    ; run-graph: parallel must equal sequential
     (flet ((work (n) (list :did n)))                     ; pure, deterministic
       (let ((seq (mapcar #'car (ailisp:run-graph (getf c :names) (getf c :deps) #'work :parallel nil)))
             (par (mapcar #'car (ailisp:run-graph (getf c :names) (getf c :deps) #'work :parallel t))))
         (cond ((not (equal seq par))
                (values nil (format nil "parallel ~S != sequential ~S" par seq)))
               ((and (member :expect-order c) (not (equal seq (getf c :expect-order))))
                (values nil (format nil "order ~S != ~S" seq (getf c :expect-order))))
               (t (values t nil))))))))

(defun run-mcp-case (c)
  "Assert the pure MCP adapter logic (param-name order / positional->named args / result-text
   extraction / spec->tool wrapping) on canned JSON-RPC payloads -- no subprocess."
  (ecase (getf c :kind)
    (:param-names
     (let ((got (ailisp::%mcp-param-names (first (ailisp:json-decode (getf c :json))))))
       (if (equal got (getf c :expect)) (values t nil)
           (values nil (format nil "param-names ~S != ~S" got (getf c :expect))))))
    (:args
     (let ((got (ailisp::%mcp-args (getf c :params) (getf c :positional))))
       (if (equal got (getf c :expect)) (values t nil)
           (values nil (format nil "args ~S != ~S" got (getf c :expect))))))
    (:result
     (let ((got (ailisp::%mcp-result-value (ailisp:json-decode (getf c :json)))))
       (if (equal got (getf c :expect)) (values t nil)
           (values nil (format nil "result ~S != ~S" got (getf c :expect))))))
    (:wrap
     (let ((tool (ailisp::mcp-tool nil (first (ailisp:json-decode (getf c :json))))))
       (cond ((not (string-equal (symbol-name (ailisp:tool-name tool)) (getf c :expect-name)))
              (values nil (format nil "name ~A != ~A" (symbol-name (ailisp:tool-name tool)) (getf c :expect-name))))
             ((not (equal (ailisp:tool-doc tool) (getf c :expect-doc)))
              (values nil (format nil "doc ~S != ~S" (ailisp:tool-doc tool) (getf c :expect-doc))))
             (t (values t nil)))))))

(defun run-replay-case (c)
  "Record a react flow (mock inner), then replay it from the captured request->response fixtures
   and assert it reproduces the answer with zero fixture misses. :drop t asserts a dropped
   fixture is detected instead."
  (let* ((tools (loop for (sym . form) in (getf c :env)
                      collect (ailisp:make-tool :name sym :fn (eval form) :doc "")))
         (steps (or (getf c :max-steps) 6))
         (rec (ailisp:make-record-model :inner (ailisp:make-mock-model :responses (getf c :script))))
         (ans1 (ailisp:react (getf c :goal) tools :model rec :max-steps steps))
         (fixtures (if (getf c :drop) '() (ailisp:record-model-fixtures rec)))
         (rep (ailisp:make-replay-from-fixtures fixtures :strict nil))
         (ans2 (ailisp:react (getf c :goal) tools :model rep :max-steps steps)))
    (if (getf c :drop)
        (if (> (ailisp:replay-model-misses rep) 0) (values t nil)
            (values nil "expected a fixture miss when fixtures were dropped"))
        (cond ((not (equal ans1 (getf c :answer)))
               (values nil (format nil "record answer ~S != ~S" ans1 (getf c :answer))))
              ((not (equal ans2 ans1))
               (values nil (format nil "replay ~S != record ~S" ans2 ans1)))
              ((> (ailisp:replay-model-misses rep) 0)
               (values nil (format nil "replay had ~A fixture miss(es)" (ailisp:replay-model-misses rep))))
              (t (values t nil))))))

(defun run-nl-case (c)
  "Drive synth-nl-form with a mock model (scripted candidate expressions). Deterministic: asserts
   the read-time NL synthesizer parses / safety-walks / retries, yielding the expected form."
  (let* ((m (ailisp:make-mock-model :responses (getf c :script)))
         (form (ailisp:synth-nl-form (getf c :text) :model m :tools (getf c :tools)
                                     :read-package (find-package :ailisp/tests) :max-tries 4)))
    (ecase (getf c :expect)
      (:ok (cond ((null form) (values nil "expected a form, got nil"))
                 ((not (equal form (getf c :form)))
                  (values nil (format nil "form ~S != ~S" form (getf c :form))))
                 (t (values t nil))))
      (:fail (if form (values nil (format nil "expected failure, got ~S" form)) (values t nil))))))

(defun run-params-case (c)
  (let ((p (ailisp:resolve-params :auto :into (getf c :into)
                                        :tools (getf c :tools)
                                        :prompt (getf c :prompt))))
    (if (eql (getf p :temp) (getf c :expect-temp))
        (values t nil)
        (values nil (format nil "temp ~S != ~S" (getf p :temp) (getf c :expect-temp))))))

(defun run-grade-case (c)
  (multiple-value-bind (tool args ok)
      (if (string-equal (symbol-name (getf c :format)) "SEXPR")
          (ailisp:parse-call-sexpr (getf c :output))
          (ailisp:parse-call-json (getf c :output)))
    (declare (ignore ok))
    (let ((got (and (ailisp:grade-call tool args (getf c :expect-tool) (getf c :expect-args)) t))
          (want (and (getf c :expect) t)))
      (if (eq got want) (values t nil)
          (values nil (format nil "graded ~A, expected ~A (tool=~S args=~S)" got want tool args))))))

(defun run-bfcl-grade-case (c)
  (multiple-value-bind (name args)
      (if (string-equal (symbol-name (getf c :format)) "SEXPR")
          (ailisp:parse-named-sexpr (getf c :output))
          (ailisp:parse-named-json (getf c :output)))
    (let ((got (and name (ailisp:grade-bfcl name args (getf c :gt)) t))
          (want (and (getf c :expect) t)))
      (if (eq got want) (values t nil)
          (values nil (format nil "graded ~A, expected ~A (name=~S args=~S)" got want name args))))))

(defun run-skill-case (c)
  "Assert the Cadence SKILL sublanguage + SKILL-writing agent. :run evaluates a SKILL source
   and calls a procedure; :lint gates syntax/unknown-ops; :write drives write-skill with a mock
   model (scripted SKILL replies) and checks the self-heal loop -- all deterministic, no network."
  (ecase (getf c :kind)
    (:run
     (if (eq (getf c :expect) :error)
         (handler-case
             (progn (ailisp:skill-run (getf c :source) :call (cons (getf c :proc) (getf c :args)))
                    (values nil "expected an error"))
           (error () (values t nil)))
         (let ((got (ailisp:skill-run (getf c :source) :call (cons (getf c :proc) (getf c :args)))))
           (if (equal got (getf c :value)) (values t nil)
               (values nil (format nil "=> ~S != ~S" got (getf c :value)))))))
    (:lint
     (let ((lint (ailisp:skill-lint (getf c :source))))
       (ecase (getf c :expect)
         (:ok (if (null lint) (values t nil)
                  (values nil (format nil "expected ok, got ~S" lint))))
         (:bad (cond ((null lint) (values nil "expected a lint error"))
                     ((and (getf c :contains) (not (search (getf c :contains) lint)))
                      (values nil (format nil "~S lacks ~S" lint (getf c :contains))))
                     (t (values t nil)))))))
    (:write
     (let ((m (ailisp:make-mock-model :responses (getf c :script))))
       (multiple-value-bind (src ok)
           (ailisp:write-skill (getf c :desc) :name (getf c :proc) :params (getf c :params)
                               :examples (getf c :examples) :model m
                               :max-tries (or (getf c :max-tries) 4))
         (cond
           ((not (eq (and ok t) (and (getf c :expect-ok) t)))
            (values nil (format nil "ok ~S != ~S" (and ok t) (and (getf c :expect-ok) t))))
           ((and (member :calls c) (not (eql (ailisp:mock-model-calls m) (getf c :calls))))
            (values nil (format nil "calls ~A != ~A" (ailisp:mock-model-calls m) (getf c :calls))))
           ((and ok (getf c :examples)
                 (ailisp:skill-verify src (ailisp:skill-intern (getf c :proc)) (getf c :examples)))
            (values nil "returned source fails its own examples"))
           (t (values t nil))))))))

(defun run-search-case (c)
  "Assert the search-graph layer. :toy drives the pure combinator over integers (no model) --
   :policy :mcts uses UCT, else best-first climbs -(|x-target|) to the goal, visited-prunes,
   returns best on give-up. :skill drives SEARCH-SKILL with a mock model (scripted SKILL) using
   the interpreter as the graded score, under :policy :best-first|:mcts. :checkpoint asserts the
   mutable-state teleport primitive (workspace-checkpoint/restore round-trips the live image).
   :build drives SEARCH-BUILD (mock model), which teleports between build-agent workspaces.
   :judge asserts LLM-JUDGE grounds+normalizes a model rating; :answer drives SEARCH-ANSWER
   (best-first over free text scored by the judge) -- all deterministic, no network."
  (ecase (getf c :kind)
    (:toy
     (let* ((target (getf c :target)) (lo (getf c :lo)) (hi (getf c :hi))
            (expand (lambda (x) (remove-if-not (lambda (y) (and (>= y lo) (<= y hi)))
                                               (list (1- x) (1+ x) (* 2 x)))))
            (score (lambda (x) (- (abs (- x target)))))
            (goalp (lambda (x) (= x target))))
       (multiple-value-bind (node goal)
           (if (eq (getf c :policy) :mcts)
               (ailisp:mcts (getf c :start) :expand expand :score score :goalp goalp :branch 3
                            :budget (or (getf c :budget) 60) :max-depth (or (getf c :max-depth) 40)
                            :test 'eql)
               (ailisp:tree-search
                 (getf c :start) :expand expand :score score :goalp goalp
                 :beam (getf c :beam) :branch 3
                 :budget (or (getf c :budget) 100) :max-depth (or (getf c :max-depth) 40)
                 :test 'eql))
         (cond ((not (eq (and goal t) (and (getf c :expect-goal) t)))
                (values nil (format nil "goal ~S != ~S" (and goal t) (getf c :expect-goal))))
               ((and (member :expect-state c)
                     (not (eql (ailisp:snode-state node) (getf c :expect-state))))
                (values nil (format nil "state ~S != ~S"
                                    (ailisp:snode-state node) (getf c :expect-state))))
               (t (values t nil))))))
    (:skill
     (let ((m (ailisp:make-mock-model :responses (getf c :script))))
       (multiple-value-bind (src ok score)
           (ailisp:search-skill (getf c :desc) :name (getf c :proc) :params (getf c :params)
                                :examples (getf c :examples) :model m
                                :policy (or (getf c :policy) :best-first)
                                :branch (or (getf c :branch) 2) :beam (or (getf c :beam) 2)
                                :budget (or (getf c :budget) 6) :max-depth (or (getf c :max-depth) 3))
         (cond
           ((not (eq (and ok t) (and (getf c :expect-ok) t)))
            (values nil (format nil "ok ~S != ~S" (and ok t) (and (getf c :expect-ok) t))))
           ((and (member :calls c) (not (eql (ailisp:mock-model-calls m) (getf c :calls))))
            (values nil (format nil "calls ~A != ~A" (ailisp:mock-model-calls m) (getf c :calls))))
           ((and ok (< score 1.0))
            (values nil (format nil "ok but score ~,2F < 1.0" score)))
           ((and ok (getf c :examples)
                 (ailisp:skill-verify src (ailisp:skill-intern (getf c :proc)) (getf c :examples)))
            (values nil "returned source fails its own examples"))
           (t (values t nil))))))
    ;; mutable-state teleport: checkpoint the live workspace, mutate it, restore, assert it's back.
    (:checkpoint
     (let ((ws (ailisp:make-build-ws :pkg (find-package :ailisp/tests))))
       (ailisp::%build-step ws '(defun cpfoo (x) (+ x 1)))
       (let ((cp (ailisp:workspace-checkpoint ws)) (midok nil) (afterok nil))
         (ailisp::%build-step ws '(defun cpfoo (x) (+ x 100)))   ; redefine an existing name
         (ailisp::%build-step ws '(defun cpbar (x) x))           ; add a new name
         (setf midok (and (eql (funcall (symbol-function 'cpfoo) 1) 101) (and (fboundp 'cpbar) t)))
         (ailisp:workspace-restore ws cp)                        ; TELEPORT back
         (setf afterok (and (eql (funcall (symbol-function 'cpfoo) 1) 2) (not (fboundp 'cpbar))))
         (when (fboundp 'cpfoo) (fmakunbound 'cpfoo))            ; cleanup
         (cond ((not midok) (values nil "pre-restore mutation not visible"))
               ((not afterok) (values nil "teleport (restore) did not reconstruct the workspace"))
               (t (values t nil))))))
    ;; search over build-agent workspaces: branches share the live image, so teleport is REQUIRED.
    (:build
     (let* ((tools (loop for (sym . form) in (getf c :tools)
                         collect (ailisp:make-tool :name sym :fn (eval form) :doc "")))
            (m (ailisp:make-mock-model :responses (getf c :script))))
       (multiple-value-bind (ok score)
           (ailisp:search-build nil tools (getf c :proc) (getf c :examples) :model m
                                :policy (or (getf c :policy) :best-first)
                                :branch (or (getf c :branch) 2) :beam (or (getf c :beam) 2)
                                :budget (or (getf c :budget) 6) :max-depth (or (getf c :max-depth) 4))
         (cond
           ((not (eq (and ok t) (and (getf c :expect-ok) t)))
            (values nil (format nil "ok ~S != ~S" (and ok t) (and (getf c :expect-ok) t))))
           ((and (member :calls c) (not (eql (ailisp:mock-model-calls m) (getf c :calls))))
            (values nil (format nil "calls ~A != ~A" (ailisp:mock-model-calls m) (getf c :calls))))
           ((and ok (< score 1.0)) (values nil (format nil "ok but score ~,2F < 1.0" score)))
           (t (values t nil))))))
    ;; llm-judge: the PROBABILISTIC score -- assert the model rating is grounded + normalized.
    (:judge
     (let* ((m (ailisp:make-mock-model :responses (getf c :script)))
            (got (ailisp:llm-judge (getf c :task) (getf c :answer)
                                   :model m :scale (or (getf c :scale) 10))))
       (if (< (abs (- got (getf c :expect-score))) 0.01) (values t nil)
           (values nil (format nil "score ~,3F != ~,3F" got (getf c :expect-score))))))
    ;; search-answer: NON-verifiable search -- best-first over free text, llm-judge as the score.
    (:answer
     (let ((m (ailisp:make-mock-model :responses (getf c :script))))
       (multiple-value-bind (ans ok score)
           (ailisp:search-answer (getf c :task) :model m
                                 :branch (or (getf c :branch) 2) :beam (or (getf c :beam) 2)
                                 :budget (or (getf c :budget) 4) :max-depth (or (getf c :max-depth) 2)
                                 :threshold (or (getf c :threshold) 0.9))
         (declare (ignorable score))
         (cond ((not (equal ans (getf c :expect-answer)))
                (values nil (format nil "answer ~S != ~S" ans (getf c :expect-answer))))
               ((and (member :calls c) (not (eql (ailisp:mock-model-calls m) (getf c :calls))))
                (values nil (format nil "calls ~A != ~A" (ailisp:mock-model-calls m) (getf c :calls))))
               ((and (member :expect-ok c) (not (eq (and ok t) (and (getf c :expect-ok) t))))
                (values nil (format nil "ok ~S != ~S" (and ok t) (getf c :expect-ok))))
               (t (values t nil))))))))

(defun %make-temp-ws (tag)
  (let ((dir (format nil "/tmp/ailisp-coder-test-~A-~D-~D/"
                     tag (get-universal-time) (random 1000000))))
    (ensure-directories-exist dir)
    dir))

(defun %cleanup-temp-ws (dir)
  (ignore-errors (uiop:delete-directory-tree (uiop:ensure-directory-pathname dir)
                                             :validate t :if-does-not-exist :ignore)))

(defun run-coder-case (c)
  (ecase (getf c :kind)
    (:sandbox
     (let* ((dir (%make-temp-ws "sb"))
            (root (ailisp::%ws-root dir)))
       (unwind-protect
            (multiple-value-bind (full err) (ailisp::%ws-resolve root (getf c :path))
              (ecase (getf c :expect)
                (:ok   (if (and full (null err)) (values t nil)
                           (values nil (format nil "expected :ok got err=~S" err))))
                (:deny (if (and (null full) err) (values t nil)
                           (values nil (format nil "expected :deny got full=~S" full))))))
         (%cleanup-temp-ws dir))))
    (:parse
     (multiple-value-bind (forms blocks err)
         (ailisp::%parse-coder-turn (getf c :raw)
                                    :read-package (find-package :ailisp)
                                    :allowed-names '("WRITE_FILE" "RUN_SHELL" "EDIT_FILE"))
       (let* ((bid (getf c :expect-block))
              (bval (and bid (cdr (assoc bid blocks :test #'string=)))))
         (cond (err (values nil (format nil "unexpected parse error: ~A" err)))
               ((not (= (length forms) (getf c :expect-forms)))
                (values nil (format nil "forms ~D != ~D (~S)" (length forms) (getf c :expect-forms) forms)))
               ((and bid (null bval))
                (values nil (format nil "missing block ~S" bid)))
               ((and (getf c :expect-contains) (not (search (getf c :expect-contains) bval)))
                (values nil (format nil "block ~S lacks ~S (got ~S)" bid (getf c :expect-contains) bval)))
               (t (values t nil))))))
    (:parse-error
     (multiple-value-bind (forms blocks err)
         (ailisp::%parse-coder-turn (getf c :raw) :read-package (find-package :ailisp))
       (declare (ignore blocks))
       (if (and (null forms) err)
           (values t nil)
           (values nil (format nil "expected parse error, got forms=~S err=~S" forms err)))))
    (:contract-roundtrip
     (let* ((dir (%make-temp-ws "rt"))
            (path (concatenate 'string dir ".ailisp-contract.lisp"))
            (orig (list 'ailisp:%map
                        :title "CDL Merger" :goal "Merge series/parallel MOS"
                        :language "python" :inputs '("CDL file") :outputs '("reduced CDL")
                        :deliverables '("cdl.py" "test_cdl.py")
                        :acceptance '("python3 -m unittest test_cdl.py")
                        :constraints '("preserve comments"))))
       (unwind-protect
            (progn
              (ailisp:save-contract orig path)
              (let ((loaded (ailisp:load-contract path))
                    (want (ailisp:normalize-contract orig)))
                (if (equal loaded want)
                    (values t nil)
                    (values nil (format nil "roundtrip mismatch: ~S != ~S" loaded want)))))
         (%cleanup-temp-ws dir))))
    (:draft
     (let* ((dir (%make-temp-ws "draft"))
            (m (ailisp:make-mock-model :responses (getf c :script))))
       (unwind-protect
            (let ((contract (ailisp:draft-contract "make an adder" :workspace dir :model m)))
              (multiple-value-bind (ok reason) (ailisp:validate-contract contract)
                (cond ((not ok) (values nil (format nil "invalid contract: ~A" reason)))
                      ((not (= (ailisp:mock-model-calls m) 2))
                       (values nil (format nil "expected 2 model calls (1 retry), got ~D" (ailisp:mock-model-calls m))))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:negotiate
     (let* ((dir (%make-temp-ws "neg"))
            (m (ailisp:make-mock-model :responses (getf c :script))))
       (unwind-protect
            (with-input-from-string (in (getf c :input))
              (with-output-to-string (out)
                (multiple-value-bind (contract status)
                    (ailisp:negotiate-contract dir :model m :in in :out out :verbose nil)
                  (let ((saved (concatenate 'string (ailisp::%ws-root dir) ".ailisp-contract.lisp")))
                    (cond ((not (eq status :signed))
                           (values nil (format nil "expected :signed got ~S" status)))
                          ((not (probe-file saved))
                           (values nil "contract file not persisted on /sign"))
                          ((not (ailisp:validate-contract contract))
                           (values nil "signed contract failed validation"))
                          (t (values t nil)))))))
         (%cleanup-temp-ws dir))))
    (:execute-heal
     (let* ((dir (%make-temp-ws "heal"))
            (contract (list 'ailisp:%map
                            :title "Adder" :goal "Return a+b" :language "python"
                            :inputs '("two ints") :outputs '("int sum")
                            :deliverables '("add.py" "test_add.py")
                            :acceptance '("python3 -m unittest test_add.py")
                            :constraints '("pure python")))
            (m (ailisp:make-mock-model
                :responses
                (list
                 ;; Turn 1: writes BUGGY add.py (a - b) and test_add.py, and prematurely claims (done)!
                 "(progn
  (write_file \"add.py\" :block \"impl\")
  (write_file \"test_add.py\" :block \"tests\")
  (done \"wrote adder\"))
```block:impl
def add(a, b):
    return a - b
```
```block:tests
import unittest
from add import add
class T(unittest.TestCase):
    def test_add(self):
        self.assertEqual(add(2, 3), 5)
```"
                 ;; Turn 2: after verification gate rejects (done), repairs via edit_file and calls (done)
                 "(progn
  (edit_file \"add.py\" :old-block \"o1\" :new-block \"n1\")
  (done \"fixed bug and verified\"))
```block:o1
    return a - b
```
```block:n1
    return a + b
```"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps)
                (ailisp:execute-contract contract dir :model m :max-steps 5 :kb nil :verbose nil)
              (declare (ignore summary))
              (cond ((not (eq status :ok))
                     (values nil (format nil "expected :ok got ~S (~A)" status report)))
                    ((not (= steps 2))
                     (values nil (format nil "expected 2 steps (reject + heal), got ~D" steps)))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:execute-skill
     (let* ((dir (%make-temp-ws "skill"))
            (contract (list 'ailisp:%map
                            :title "SKILL Inc" :goal "Increment integer in SKILL" :language "skill"
                            :inputs '("int x") :outputs '("x+1")
                            :deliverables '("inc.il")
                            :acceptance '("test -s inc.il")
                            :constraints '("valid SKILL syntax")))
            (m (ailisp:make-mock-model
                :responses
                (list
                 ;; Turn 1: writes invalid SKILL (unmatched paren) + premature (done) -> rejected by auto-lint!
                 "(progn
  (write_file \"inc.il\" :block \"s1\")
  (done \"wrote inc.il\"))
```block:s1
(defun incOne (x) (plus x 1)))
```"
                 ;; Turn 2: fixes inc.il, verifies with skill_run, calls (done) -> passes!
                 "(progn
  (write_file \"inc.il\" :block \"s2\")
  (skill_run :file \"inc.il\" \"(incOne 41)\")
  (done \"fixed and verified inc.il\"))
```block:s2
(defun incOne (x) (plus x 1))
```"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps)
                (ailisp:execute-contract contract dir :model m :max-steps 5 :kb nil :verbose nil)
              (declare (ignore summary))
              (cond ((not (eq status :ok))
                     (values nil (format nil "expected :ok got ~S (~A)" status report)))
                    ((not (= steps 2))
                     (values nil (format nil "expected 2 steps (lint reject + fix), got ~D" steps)))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:confirm-deny
     (let* ((dir (%make-temp-ws "cfm"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil
                                       :confirm (lambda (kind summary)
                                                  (declare (ignore kind summary))
                                                  nil)))
            (wf (find "WRITE_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                         :test #'string-equal))
            (res (funcall (ailisp:tool-fn wf) "blocked.txt" "secret")))
       (unwind-protect
            (cond ((not (search "denied" res))
                   (values nil (format nil "expected denied, got ~S" res)))
                  ((probe-file (concatenate 'string dir "blocked.txt"))
                   (values nil "file was created despite confirm returning nil"))
                  (t (values t nil)))
         (%cleanup-temp-ws dir))))
    (:truncated-block
     (let* ((dir (%make-temp-ws "trunc"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (raw "(write_file \"half.py\" :block \"b1\")
```block:b1
def incomplete():
    x = \"unterminated"))
       (unwind-protect
            (multiple-value-bind (forms blocks err truncated unnamed)
                (ailisp::%parse-coder-turn raw :read-package (find-package :ailisp)
                                           :allowed-names '("WRITE_FILE"))
              (declare (ignore err))
              (multiple-value-bind (done-p summary obs)
                  (ailisp::%eval-coder-forms forms blocks tools truncated unnamed)
                (declare (ignore done-p summary))
                (let ((msg (cdar obs)))
                  (cond ((not (member "b1" truncated :test #'string=))
                         (values nil (format nil "expected b1 in truncated, got ~S" truncated)))
                        ((not (and msg (search "TRUNCATED" msg)))
                         (values nil (format nil "expected TRUNCATED error, got ~S" obs)))
                        ((probe-file (concatenate 'string dir "half.py"))
                         (values nil "truncated half-file should not have been written"))
                        (t (values t nil))))))
         (%cleanup-temp-ws dir))))
    (:unnamed-block
     (let* ((dir (%make-temp-ws "unm"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (raw "(write_file \"ok.py\" :block \"impl\")
```python
def f():
    return 42
```"))
       (unwind-protect
            (multiple-value-bind (forms blocks err truncated unnamed)
                (ailisp::%parse-coder-turn raw :read-package (find-package :ailisp)
                                           :allowed-names '("WRITE_FILE"))
              (declare (ignore err))
              (multiple-value-bind (done-p summary obs)
                  (ailisp::%eval-coder-forms forms blocks tools truncated unnamed)
                (declare (ignore done-p summary obs))
                (let ((full (concatenate 'string dir "ok.py")))
                  (cond ((not (probe-file full))
                         (values nil "unnamed python fence was not written to ok.py"))
                        ((not (search "return 42" (ailisp::%read-entire-file full)))
                         (values nil "ok.py missing expected content"))
                        (t (values t nil))))))
         (%cleanup-temp-ws dir))))
    (:string-escapes
     (let* ((raw "(write_file \"re.py\" \"import re\\nprint(re.findall(r'\\s+', 'a b'))\\n\")")
            (forms (ailisp::%parse-coder-turn raw :read-package (find-package :ailisp)
                                              :allowed-names '("WRITE_FILE")))
            (str (third (first forms)))
            (want (format nil "import re~%print(re.findall(r'\\s+', 'a b'))~%")))
       (if (string= str want)
           (values t nil)
           (values nil (format nil "got ~S != ~S" str want)))))
    (:triple-quote
     (let* ((raw "(progn (list_files \"\") (write_file \"a.py\" \"\"\"#!/usr/bin/env python3
print(\"hi\", r'\\s+')
\"\"\"))")
            (forms (ailisp::%parse-coder-turn raw :read-package (find-package :ailisp)
                                              :allowed-names '("LIST_FILES" "WRITE_FILE")))
            (f1 (second (first forms)))
            (f2 (third (first forms))))
       (cond ((not (string= (second f1) ""))
              (values nil (format nil "empty string broken: ~S" f1)))
             ((not (and (stringp (third f2))
                        (search "#!/usr/bin/env python3" (third f2))
                        (search "print(\"hi\", r'\\s+')" (third f2))))
              (values nil (format nil "triple quote broken: ~S" f2)))
             (t (values t nil)))))
    (:strict-compat
     (let ((ailisp:*coder-compat* nil))
       ;; Strict mode still accepts canonical ```block:b1 ... ```
       (multiple-value-bind (f1 b1 e1)
           (ailisp::%parse-coder-turn "(write_file \"a.py\" :block \"b1\")
```block:b1
print(1)
```"
                                      :read-package (find-package :ailisp)
                                      :allowed-names '("WRITE_FILE"))
         ;; Strict mode detaches :loose-fences (python:b1 is NOT parsed as a block)
         (multiple-value-bind (f2 b2 e2)
             (ailisp::%parse-coder-turn "(write_file \"a.py\" :block \"b1\")
```python:b1
print(1)
```"
                                        :read-package (find-package :ailisp)
                                        :allowed-names '("WRITE_FILE"))
           (declare (ignore f2 e2))
           ;; Strict mode detaches :string-escapes (\n stays literal 'n' under standard CL reader)
           (let* ((f3 (ailisp::%parse-coder-turn "(write_file \"a.py\" \"a\\nb\")"
                                                 :read-package (find-package :ailisp)
                                                 :allowed-names '("WRITE_FILE")))
                  (s3 (third (first f3))))
             (cond ((or e1 (null f1) (null (assoc "b1" b1 :test #'string=)))
                    (values nil "strict mode broke canonical ```block:b1"))
                   ((not (null b2))
                    (values nil (format nil "strict mode should ignore python:b1, got ~S" b2)))
                   ((not (string= s3 "anb"))
                    (values nil (format nil "strict mode should use standard CL readtable, got ~S" s3)))
                   (t (values t nil))))))))
    (:sla-write-scope
     (let* ((dir (%make-temp-ws "scope"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil
                                       :write-scope '("allowed.py" "src/")))
            (wf (find "WRITE_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                         :test #'string-equal)))
       (unwind-protect
            (let ((r1 (funcall (ailisp:tool-fn wf) "allowed.py" "ok = 1"))
                  (r2 (funcall (ailisp:tool-fn wf) "src/mod.py" "ok = 2"))
                  (r3 (funcall (ailisp:tool-fn wf) "other.py" "nope")))
              (cond ((not (search "ok:" r1)) (values nil (format nil "allowed.py blocked: ~S" r1)))
                    ((not (search "ok:" r2)) (values nil (format nil "src/mod.py blocked: ~S" r2)))
                    ((not (search "denied by contract write_scope" r3))
                     (values nil (format nil "other.py should be denied, got ~S" r3)))
                    ((probe-file (concatenate 'string dir "other.py"))
                     (values nil "out-of-scope file was created"))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:sla-budget
     (let* ((dir (%make-temp-ws "bgt"))
            (contract (list 'ailisp:%map
                            :title "Budget Test" :goal "Test token cap" :language "python"
                            :inputs '("none") :outputs '("file")
                            :deliverables '("a.py") :acceptance '("test -s a.py")
                            :constraints '("none")
                            :sla (list 'ailisp:%map :max_steps 5 :max_wall_sec 60
                                                    :max_tokens 10 :cmd_timeout_sec 10
                                                    :write_scope '("*"))))
            ;; Turn 1 emits ~60 chars (~15 tokens) >= max_tokens 10, so Turn 2 breaches budget!
            (m (ailisp:make-mock-model
                :responses (list "(list_files) ; padding comment to consume more than 10 tokens easily"
                                 "(write_file \"a.py\" \"x=1\")"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps ledger)
                (ailisp:execute-contract contract dir :model m :kb nil :verbose nil)
              (declare (ignore summary))
              (cond ((not (eq status :budget-exceeded))
                     (values nil (format nil "expected :budget-exceeded got ~S (~A)" status report)))
                    ((not (= steps 1))
                     (values nil (format nil "expected 1 step before breach, got ~D" steps)))
                    ((not (and ledger (search "CONTRACT LEDGER" report)))
                     (values nil "missing settlement ledger in report"))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:sla-wall-time
     (let* ((dir (%make-temp-ws "wall"))
            (contract (list 'ailisp:%map
                            :title "Wall Test" :goal "Test wall time cap" :language "python"
                            :inputs '("none") :outputs '("file")
                            :deliverables '("a.py") :acceptance '("test -s a.py")
                            :constraints '("none")
                            :sla (list 'ailisp:%map :max_steps 5 :max_wall_sec 1
                                                    :max_tokens 10000 :cmd_timeout_sec 10
                                                    :write_scope '("*"))))
            (m (ailisp:make-mock-model
                :responses (list "(run_shell \"sleep 1.2\")"
                                 "(write_file \"a.py\" \"x=1\")"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps ledger)
                (ailisp:execute-contract contract dir :model m :kb nil :verbose nil)
              (declare (ignore summary))
              (cond ((not (eq status :time-exceeded))
                     (values nil (format nil "expected :time-exceeded got ~S (~A)" status report)))
                    ((not (= steps 1))
                     (values nil (format nil "expected 1 step before wall breach, got ~D" steps)))
                    ((not (and ledger (search "CONTRACT LEDGER" report)))
                     (values nil "missing settlement ledger in report"))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:bad-acceptance-path
     (let ((bad (list 'ailisp:%map
                      :title "Fake CD" :goal "G" :language "python"
                      :inputs '("in") :outputs '("out")
                      :deliverables '("a.py")
                      :acceptance '("cd /no-such-fake-workspace-xyz && python3 a.py")
                      :constraints '("none")))
           (good (list 'ailisp:%map
                       :title "Good" :goal "G" :language "python"
                       :inputs '("in") :outputs '("out")
                       :deliverables '("a.py")
                       :acceptance '("python3 a.py")
                       :constraints '("none"))))
       (multiple-value-bind (ok1 r1) (ailisp:validate-contract bad)
         (multiple-value-bind (ok2 r2) (ailisp:validate-contract good)
           (cond (ok1 (values nil "expected fake cd /... to be rejected"))
                 ((not (eq r1 :bad-acceptance-path))
                  (values nil (format nil "expected :bad-acceptance-path got ~S" r1)))
                 ((not ok2) (values nil (format nil "good contract rejected: ~S" r2)))
                 (t (values t nil)))))))
    (:parse-time
     (let ((base (encode-universal-time 0 0 12 29 12 2026)))
       (multiple-value-bind (t-now e1) (ailisp:parse-contract-time "now" base)
         (multiple-value-bind (t-rel e2) (ailisp:parse-contract-time "+30m" base)
           (multiple-value-bind (t-hm e3) (ailisp:parse-contract-time "23:15" base)
             (multiple-value-bind (t-full e4) (ailisp:parse-contract-time "2026-12-30 08:30" base)
               (multiple-value-bind (t-bad e5) (ailisp:parse-contract-time "someday" base)
                 (cond ((or e1 (not (= t-now base))) (values nil "now parse failed"))
                       ((or e2 (not (= t-rel (+ base 1800)))) (values nil "+30m parse failed"))
                       ((or e3 (<= t-hm base)) (values nil "HH:MM parse failed"))
                       ((or e4 (<= t-full base)) (values nil "YYYY-MM-DD HH:MM parse failed"))
                       ((or t-bad (null e5)) (values nil "bad time should return error"))
                       (t (values t nil))))))))))
    (:delivery-notify
     (let* ((dir (%make-temp-ws "mail"))
            (sent nil)
            (ailisp:*contract-mailer* (lambda (to subj body)
                                        (setf sent (list to subj body))
                                        (values t "mock-sent")))
            (contract (list 'ailisp:%map
                            :title "Notify Task" :goal "Write ok.py" :language "python"
                            :inputs '("none") :outputs '("file")
                            :deliverables '("ok.py") :acceptance '("test -s ok.py")
                            :constraints '("none")
                            :delivery (list 'ailisp:%map
                                            :effective_at "now" :deadline ""
                                            :background nil :email "user@example.com"
                                            :notify_cmd "")))
            (m (ailisp:make-mock-model
                :responses (list "(progn (write_file \"ok.py\" \"x = 1\") (done \"all set\"))"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps)
                (ailisp:execute-contract contract dir :model m :kb nil :verbose nil)
              (declare (ignore summary report steps))
              (let ((rfile (concatenate 'string dir ".ailisp-delivery-report.txt")))
                (cond ((not (eq status :ok)) (values nil (format nil "expected :ok got ~S" status)))
                      ((not (probe-file rfile)) (values nil "delivery report file missing"))
                      ((null sent) (values nil "mailer was not invoked"))
                      ((not (string= (first sent) "user@example.com"))
                       (values nil (format nil "wrong email recipient ~S" (first sent))))
                      ((not (search "OK" (second sent)))
                       (values nil (format nil "subject missing OK: ~S" (second sent))))
                      ((not (search "CONTRACT LEDGER" (third sent)))
                       (values nil "email body missing ledger"))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:past-deadline
     (let* ((dir (%make-temp-ws "dl"))
            (sent nil)
            (ailisp:*contract-mailer* (lambda (to subj body)
                                        (setf sent (list to subj body))
                                        (values t "mock-sent")))
            (contract (list 'ailisp:%map
                            :title "Expired Task" :goal "G" :language "python"
                            :inputs '("none") :outputs '("file")
                            :deliverables '("a.py") :acceptance '("test -s a.py")
                            :constraints '("none")
                            :delivery (list 'ailisp:%map
                                            :effective_at "now" :deadline "2020-01-01 00:00"
                                            :background nil :email "ops@example.com"
                                            :notify_cmd "")))
            (m (ailisp:make-mock-model :responses (list "(write_file \"a.py\" \"x=1\")"))))
       (unwind-protect
            (multiple-value-bind (status summary report steps)
                (ailisp:execute-contract contract dir :model m :kb nil :verbose nil)
              (declare (ignore summary report))
              (cond ((not (eq status :time-exceeded))
                     (values nil (format nil "expected :time-exceeded got ~S" status)))
                    ((not (= steps 0))
                     (values nil (format nil "expected 0 steps for expired deadline, got ~D" steps)))
                    ((not (and sent (search "TIME-EXCEEDED" (second sent))))
                     (values nil (format nil "expected breach email, got ~S" sent)))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:resume-precheck
     (let* ((dir (%make-temp-ws "pre"))
            (contract (list 'ailisp:%map
                            :title "Precheck" :goal "G" :language "python"
                            :inputs '("none") :outputs '("file")
                            :deliverables '("ok.py") :acceptance '("python3 ok.py")
                            :constraints '("none")))
            (m (ailisp:make-mock-model :responses '())))
       (unwind-protect
            (progn
              (with-open-file (out (concatenate 'string dir "ok.py")
                                   :direction :output :if-exists :supersede)
                (format out "print('ready')~%"))
              (multiple-value-bind (status summary report steps)
                  (ailisp:execute-contract contract dir :model m :kb nil :notify nil :verbose nil)
                (declare (ignore summary report))
                (cond ((not (eq status :ok))
                       (values nil (format nil "expected :ok got ~S" status)))
                      ((not (and (= steps 0) (= (ailisp:mock-model-calls m) 0)))
                       (values nil (format nil "expected 0 steps & 0 LLM calls, got steps=~D calls=~D"
                                           steps (ailisp:mock-model-calls m))))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:read-file-kwargs
     (let* ((dir (%make-temp-ws "rfkw"))
            (tools (ailisp:coder-tools dir :readonly t :kb nil :skill nil))
            (rf (find "READ_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                        :test #'string-equal)))
       (unwind-protect
            (progn
              (with-open-file (out (concatenate 'string dir "lines.txt")
                                   :direction :output :if-exists :supersede)
                (dotimes (i 10) (format out "L~D~%" (1+ i))))
              (let ((r1 (funcall (ailisp:tool-fn rf) "lines.txt" 3 4))
                    (r2 (funcall (ailisp:tool-fn rf) "lines.txt" :start-line 3 :end-line 4)))
                (cond ((not (and (search "3: L3" r1) (search "4: L4" r1)))
                       (values nil (format nil "positional read_file failed: ~S" r1)))
                      ((not (string= r1 r2))
                       (values nil (format nil "keyword read_file mismatch: ~S != ~S" r2 r1)))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:edit-literal-block
     (let* ((dir (%make-temp-ws "elb"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (ef (find "EDIT_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                        :test #'string-equal)))
       (unwind-protect
            (progn
              (with-open-file (out (concatenate 'string dir "w.py")
                                   :direction :output :if-exists :supersede)
                (format out "def init(self):~%    pass~%"))
              (let ((res (funcall (ailisp:tool-fn ef) "w.py"
                                  :old-block "def init(self):"
                                  :new-block "def init(self, parser=None):")))
                (cond ((not (search "ok: edited" res))
                       (values nil (format nil "expected ok edit, got ~S" res)))
                      ((not (search "parser=None" (ailisp::%read-entire-file (concatenate 'string dir "w.py"))))
                       (values nil "edit did not update file"))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:prose-parens
     (multiple-value-bind (forms blocks err)
         (ailisp::%parse-coder-turn "Let me think (M1 drain equals M2 source) and (model must match)."
                                    :read-package (find-package :ailisp)
                                    :allowed-names '("READ_FILE" "EDIT_FILE" "WRITE_FILE" "RUN_SHELL"))
       (declare (ignore blocks))
       (if (and (null forms) err)
           (values t nil)
           (values nil (format nil "prose parens should fail parse, got forms=~S err=~S" forms err)))))
    (:turn-boundary
     (let* ((dir (%make-temp-ws "tb"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (sys (ailisp::%coder-system-prompt tools)))
       (unwind-protect
            (multiple-value-bind (forms blocks err)
                (ailisp::%parse-coder-turn
                 (format nil "(read_file \"tests/test_adder.py\" 1 80)~%;;; END~%")
                 :read-package (find-package :ailisp)
                 :allowed-names '("READ_FILE"))
              (declare (ignore blocks))
              (cond ((or err (/= (length forms) 1))
                     (values nil (format nil "failed to parse ;;; END turn: forms=~S err=~S" forms err)))
                    ((not (and (search ";;; END" sys) (search "(read_file" sys)))
                     (values nil "system prompt missing ;;; END or read_file positive example"))
                    (t (values t nil))))
         (%cleanup-temp-ws dir))))
    (:edit-rtrim
     (let* ((dir (%make-temp-ws "ertrim"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (ef (find "EDIT_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                        :test #'string-equal)))
       (unwind-protect
            (progn
              ;; File contains 8 trailing spaces on blank line (common in generated Python)
              (with-open-file (out (concatenate 'string dir "t.py")
                                   :direction :output :if-exists :supersede)
                (format out "def f():~%    a = 1~%        ~%    return a~%"))
              (let ((res (funcall (ailisp:tool-fn ef) "t.py"
                                  (format nil "    a = 1~%~%    return a")
                                  (format nil "    a = 2~%~%    return a"))))
                (cond ((not (search "ok: edited" res))
                       (values nil (format nil "expected rtrim edit ok, got ~S" res)))
                      ((not (search "a = 2" (ailisp::%read-entire-file (concatenate 'string dir "t.py"))))
                       (values nil "file not updated by rtrim edit"))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))
    (:edit-line-range
     (let* ((dir (%make-temp-ws "elr"))
            (tools (ailisp:coder-tools dir :readonly nil :kb nil :skill nil))
            (ef (find "EDIT_FILE" tools :key (lambda (tt) (symbol-name (ailisp:tool-name tt)))
                                        :test #'string-equal)))
       (unwind-protect
            (progn
              (with-open-file (out (concatenate 'string dir "dup.py")
                                   :direction :output :if-exists :supersede)
                (format out "x = 1~%y = 2~%x = 1~%z = 3~%"))
              (let* ((r-dup (funcall (ailisp:tool-fn ef) "dup.py" "x = 1" "x = 9"))
                     (r-rng (funcall (ailisp:tool-fn ef) "dup.py" :start-line 3 :end-line 3 :new "x = 9"))
                     (body  (ailisp::%read-entire-file (concatenate 'string dir "dup.py"))))
                (cond ((not (and (search "matched 2 times" r-dup) (search "lines 1, 3" r-dup)))
                       (values nil (format nil "expected line numbers on multi-match, got ~S" r-dup)))
                      ((not (search "replaced lines 3..3" r-rng))
                       (values nil (format nil "expected line-range ok, got ~S" r-rng)))
                      ((not (string= body (format nil "x = 1~%y = 2~%x = 9~%z = 3~%")))
                       (values nil (format nil "unexpected file body: ~S" body)))
                      (t (values t nil)))))
         (%cleanup-temp-ws dir))))))

(defun run-case (testset-name c)
  (cond ((string-equal testset-name "GRADE")           (run-grade-case c))
        ((string-equal testset-name "BFCL-GRADE")      (run-bfcl-grade-case c))
        ((string-equal testset-name "SAFE-EVAL")       (run-safe-eval-case c))
        ((string-equal testset-name "SCHEMA-VALIDATE") (run-validate-case c))
        ((string-equal testset-name "SCHEMA-RETRY")    (run-retry-case c))
        ((string-equal testset-name "REACT")           (run-react-case c))
        ((string-equal testset-name "KB-PARSE")        (run-kb-parse-case c))
        ((string-equal testset-name "EVAL")            (run-eval-case c))
        ((string-equal testset-name "PARAMS")          (run-params-case c))
        ((string-equal testset-name "BUILD")           (run-build-case c))
        ((string-equal testset-name "INTENT")          (run-intent-case c))
        ((string-equal testset-name "REPEL")           (run-repel-case c))
        ((string-equal testset-name "FALLBACK")        (run-fallback-case c))
        ((string-equal testset-name "PARALLEL")        (run-parallel-case c))
        ((string-equal testset-name "NL")              (run-nl-case c))
        ((string-equal testset-name "REPLAY")          (run-replay-case c))
        ((string-equal testset-name "MCP")             (run-mcp-case c))
        ((string-equal testset-name "SKILL")           (run-skill-case c))
        ((string-equal testset-name "SEARCH")          (run-search-case c))
        ((string-equal testset-name "CODER")           (run-coder-case c))
        (t (values nil (format nil "unknown testset ~A" testset-name)))))

(defun run-all ()
  (let ((total 0) (pass 0))
    (dolist (file *case-files*)
      (dolist (ts (read-cases-file file))
        (let ((name (symbol-name (second ts))) (cases (cddr ts)))
          (format t "~&[~A]~%" name)
          (dolist (c cases)
            (incf total)
            (multiple-value-bind (ok msg) (run-case name c)
              (cond (ok (incf pass) (format t "  ok    ~A~%" (getf c :name)))
                    (t (format t "  FAIL  ~A  -- ~A~%" (getf c :name) msg))))))))
    (format t "~&~%~A/~A passed~%" pass total)
    (- total pass)))
