;;;; ailisp incremental-construction agent (DESIGN.md / execution-strategy memory).
;;;; Instead of one-shot synthesis, the model builds a solution in a PERSISTENT
;;;; workspace, TOP-DOWN to decompose + BOTTOM-UP to build & verify. Each turn it
;;;; emits ONE s-expr:
;;;;   (spec name (args) ((in...) out) ...)  -- declare a helper BY EXAMPLES; installs a
;;;;                                            testable STUB so top forms run before the
;;;;                                            real impl exists (top-down). The examples
;;;;                                            double as the helper's unit tests.
;;;;   (verify EXPR)                         -- dry-run EXPR through stubs/impls to check
;;;;                                            wiring; reports remaining stubs; no commit.
;;;;   (defun name (args) body)              -- implement a helper; if it has a spec it must
;;;;                                            PASS the spec's examples, else it's rejected
;;;;                                            and the failing case is fed back (bottom-up).
;;;;   (done EXPR)                           -- the final expression -> answer.
;;;; agent = REPL, tool-use = eval. One spec serves both directions (stub up, test down).
(in-package :ailisp)

(defun %unquote-literal (x)
  "Normalize idiomatic Lisp data constructors models often write inside SPEC examples:
   '(1 2 3) -> (1 2 3) and (list 1 2 3) -> (1 2 3), recursively."
  (cond
    ((not (consp x)) x)
    ((and (symbolp (car x)) (string-equal (symbol-name (car x)) "QUOTE") (= (length x) 2))
     (second x))
    ((and (symbolp (car x)) (string-equal (symbol-name (car x)) "LIST"))
     (mapcar #'%unquote-literal (cdr x)))
    (t (mapcar #'%unquote-literal x))))

(defun %literalp (x)
  "T if X is concrete data a spec can actually test against / return -- NOT a bare symbol
   like a parameter name or a type name (LST, NUMBER), which models sometimes emit."
  (typecase x
    (number t) (string t) (character t)
    (null t) (keyword t)
    (symbol (and (eq x t) t))         ; allow T; reject other symbols (param/type names)
    (cons (and (%literalp (car x)) (%literalp (cdr x))))
    (t nil)))

(defun %clean-examples (examples)
  "Keep only well-formed examples (ARGS-LIST EXPECTED) whose inputs AND output are concrete
   literal data (normalizing '(...) / (list ...) wrappers first), so a stray type-signature
   example (e.g. ((lst) number)) can't poison the stub or reject a correct implementation."
  (let ((out '()))
    (dolist (ex examples (nreverse out))
      (when (and (consp ex) (= (length ex) 2) (listp (first ex)))
        (let ((ins (mapcar #'%unquote-literal (first ex)))
              (want (%unquote-literal (second ex))))
          (when (and (every #'%literalp ins) (%literalp want))
            (push (list ins want) out)))))))

(defun %spec-stub (examples)
  "A canned helper built from input->output EXAMPLES (each (ARGS-LIST EXPECTED)).
   Returns the recorded output for matching args, else a type-correct canned value
   (the first example's output) so a top-down form can run before the real impl exists."
  (lambda (&rest args)
    (let ((hit (assoc args examples :test #'equal)))
      (cond (hit (second hit))
            (examples (second (first examples)))
            (t :stub)))))

(defun %spec-test (fn examples)
  "Run EXAMPLES against FN. Return NIL if all pass, else a string describing the first
   failing case (fed back to the model for self-correction). Each example = (ARGS EXPECTED)."
  (dolist (ex examples nil)
    (let* ((args (first ex)) (want (second ex))
           (got (handler-case (sb-ext:with-timeout 3 (apply fn args))
                  (error ()
                    ;; the model may have meant a SINGLE list argument: (f '(1 2 3)), not (f 1 2 3).
                    (handler-case (sb-ext:with-timeout 3 (funcall fn args))
                      (error (e) (return (format nil "(~{~S~^ ~}) errored: ~A"
                                                 args (princ-to-string e)))))))))
      (unless (equal got want)
        (return (format nil "(~{~S~^ ~}) => ~S, expected ~S" args got want))))))

(defun %build-prompt (task tooldocs entries implemented notes)
  (format nil "TASK: ~A~%~%TOOLS (call by name):~%~A~%HELPERS:~%~A~%Output ONE s-expression this turn:~%~
  (spec name (args) ((in...) out) ...)   declare a helper by CONCRETE examples, e.g.~%~
                                         (spec sq (x) ((3) 9) ((4) 16)) -- real values, never type/param names~%~
  (verify EXPR)                          dry-run EXPR through stubs/impls; checks wiring (no commit)~%~
  (defun name (args) body)               implement a helper (if it has a spec, it must pass its examples)~%~
  (done EXPR)                            the final expression that computes the answer~%~
Recommended: spec the helpers you need, (verify ...) the final wiring, implement each (defun), then (done ...).~%~
You may use +,-,*,/,<,>,if,let,lambda,mapcar,reduce,count-if,remove-if-not,length,... No prose.~A"
          task tooldocs
          (if entries
              (format nil "~{~A~%~}"
                      (loop for (name . sig) in (reverse entries)
                            collect (format nil "  ~A   [~A]" sig
                                            (if (member name implemented) "implemented" "spec/stub"))))
              "  (none)")
          (if notes
              (format nil "~%~%FEEDBACK (follow this for your NEXT s-expression -- do NOT repeat completed or rejected specs):~%~{  - ~A~%~}"
                      (reverse (subseq notes 0 (min 3 (length notes)))))
              "")))

(defparameter *hof-fn-arg1*
  '("MAPCAR" "MAPCAN" "REDUCE" "REMOVE-IF" "REMOVE-IF-NOT" "COUNT-IF"
    "FIND-IF" "POSITION-IF" "EVERY" "SOME" "FUNCALL" "APPLY"))

(defun %bare-hof-fn-hint (form allowed)
  "If FORM passes a known function/builtin/tool symbol bare (without #') to a higher-order
   caller (e.g. (reduce + xs) or (mapcar get_population xs)), return a Common Lisp #' hint."
  (when (consp form)
    (let* ((op (car form))
           (opname (and (symbolp op) (symbol-name op)))
           (fn-pos (cond ((and opname (member opname *hof-fn-arg1* :test #'string-equal))
                          (second form))
                         ((and opname (string-equal opname "SORT"))
                          (third form))
                         (t nil))))
      (cond
        ((and (symbolp fn-pos) fn-pos (not (eq fn-pos t)) (not (keywordp fn-pos))
              (or (member fn-pos allowed)
                  (member (symbol-name fn-pos) *safe-builtins* :test #'string-equal)))
         (format nil "in Common Lisp pass functions with #', e.g. (~(~A~) #'~(~A~) ...)"
                 opname fn-pos))
        (t (loop for sub in (cdr form)
                 for h = (%bare-hof-fn-hint sub allowed)
                 when h return h))))))

(defun %mentions-symbol-p (form syms)
  "True if any symbol in SYMS appears anywhere in FORM."
  (cond ((symbolp form) (and (member form syms :test #'eq) t))
        ((consp form) (or (%mentions-symbol-p (car form) syms)
                          (%mentions-symbol-p (cdr form) syms)))
        (t nil)))

(defun %workspace-define (name params body names &optional examples tools)
  "Eval-check and define a helper into the live workspace. Returns (values ok reason
   saved-cell). Refuses to shadow builtins/dangerous; normalizes Lisp-1 HOF args; walk-checks
   the body; if EXAMPLES are given (the helper's spec), the impl must pass them all."
  (let* ((allowed (cons name names))
         (lam (%normalize-hof-fns (list* 'lambda params body) allowed))
         (deny (walk-check lam allowed)))
    (cond
      ((or (member (symbol-name name) *safe-builtins* :test #'string-equal)
           (assoc (symbol-name name) *dangerous* :test #'string-equal))
       (values nil :shadow-refused nil))
      (deny
       (let ((hint (%bare-hof-fn-hint lam allowed)))
         (values nil (if hint (format nil "~(~A~) (~A)" deny hint) deny) nil)))
      (t (let ((fn (ignore-errors (eval lam))))
           (cond
             ((null fn) (values nil :uncompilable nil))
             ((and examples (%spec-test fn examples))
              (let ((fail (%spec-test fn examples))
                    (hint (%bare-hof-fn-hint lam allowed))
                    (uses-tools (and tools (%mentions-symbol-p body tools))))
                (values nil
                        (format nil "spec failed: ~A~@[ (~A)~]~@[ -- NOTE: ~(~A~) calls external tools whose data you cannot guess in a spec; abandon ~(~A~) and call tools directly in (done EXPR)~]"
                                fail hint (and uses-tools name) (and uses-tools name))
                        nil)))
             (t (let ((cell (cons name (if (fboundp name) (symbol-function name) :unbound))))
                  (sb-thread:with-recursive-lock (*env-lock*)
                    (setf (symbol-function name) fn))
                  (values t nil cell)))))))))

;;; ---- the workspace as an explicit, CHECKPOINTABLE value ----------------------------------
;;; build-agent's state is MUTABLE live fdefinitions in the image (side-effectful) plus some
;;; bookkeeping. Extracting it into a struct lets us SNAPSHOT and RESTORE it -- the teleport
;;; primitive for the mutable-state case (the functional/immutable case is teleport-free; here
;;; we must reinstall). `saved` still records pre-SESSION values for cleanup on exit; `defined`
;;; is the set of names this session installed (the checkpointable set); `forms` accumulates the
;;; accepted source forms (the built program).
(defstruct build-ws
  pkg (tools '()) (names '()) (specs '()) (nospec '()) (implemented '()) (entries '()) (notes '())
  (saved '()) (defined '()) (forms '()))

(defun %ws-note (ws fmt &rest args)
  (push (apply #'format nil fmt args) (build-ws-notes ws)))

(defun %ws-entry (ws name params)
  (unless (assoc name (build-ws-entries ws) :test #'eq)
    (push (cons name (format nil "(~(~A~) ~{~(~A~)~^ ~})" name params)) (build-ws-entries ws))))

(defun %build-step (ws step &key verbose)
  "Process ONE s-expr STEP against workspace WS (mutating WS + the live image). Returns:
     (values :done ANSWER)     when STEP is a (done EXPR) that verified and evaluated cleanly,
     (values :rejected REASON) when a spec/defun/done failed (caller stops current batch to heal),
     (values nil nil)          when a spec/verify/defun succeeded normally."
  (cond
    ((not (consp step)) (values nil nil))
    ;; (done EXPR) -- finalize ONLY if all spec'd stubs are implemented and EXPR evaluates cleanly;
    ;; otherwise record feedback and let the agent self-heal on the next turn.
    ((sym= (car step) "DONE")
     (let* ((allowed (build-ws-names ws))
            (expr (%normalize-hof-fns (second step) allowed))
            (reason (walk-check expr allowed))
            (hint (%bare-hof-fn-hint (second step) allowed))
            (all-stubs (set-difference (mapcar #'car (build-ws-specs ws))
                                       (build-ws-implemented ws) :test #'eq))
            ;; Only block (done EXPR) on unimplemented stubs referenced by EXPR or implemented defuns.
            (live-code (cons expr (remove-if-not (lambda (f) (and (consp f) (eq (car f) 'defun)))
                                                 (build-ws-forms ws))))
            (stubs (remove-if-not (lambda (s) (%mentions-symbol-p live-code (list s))) all-stubs)))
       (cond
         (stubs
          (%ws-note ws "cannot (done) yet -- still unimplemented: ~{~(~A~)~^ ~}" stubs)
          (values :rejected (list :unimplemented stubs)))
         (reason
          (%ws-note ws "done denied: ~(~A~)~@[ (~A)~]" reason hint)
          (values :rejected (list :deny reason)))
         (t (multiple-value-bind (ok val)
                (handler-case (values t (sb-ext:with-timeout 3 (eval expr)))
                  (error (e) (values nil (princ-to-string e))))
              (if ok
                  (values :done val)
                  (progn
                    (%ws-note ws "done errored: ~A~@[ (~A)~]" val hint)
                    (values :rejected (list :error val)))))))))
    ;; (spec name (args) ((in...) out) ...) -- declare a contract + install a stub.
    ((and (sym= (car step) "SPEC") (>= (length step) 3))
     (destructuring-bind (name params &rest examples) (cdr step)
       (let ((examples (%clean-examples examples))    ; drop type-signature pseudo-examples
             (existing (assoc name (build-ws-specs ws) :test #'eq)))
         (cond
           ((member name (build-ws-tools ws) :test #'eq)
            (%ws-note ws "~(~A~) is already a provided TOOL -- call it directly, do NOT spec/defun it" name)
            (values :rejected :shadow-refused))
           ((member name (build-ws-nospec ws) :test #'eq)
            (%ws-note ws "do NOT use (spec ~(~A~) ...) -- write (defun ~(~A~) ~(~A~) ...) or (done EXPR) directly"
                      name name params)
            (values :rejected :duplicate-spec))
           ((or (member (symbol-name name) *safe-builtins* :test #'string-equal)
                (assoc (symbol-name name) *dangerous* :test #'string-equal))
            (%ws-note ws "spec ~(~A~) refused (shadows builtin)" name)
            (values :rejected :shadow-refused))
           ((null examples)
            (%ws-note ws "spec ~(~A~) ignored: give CONCRETE examples e.g. ((3) 9)" name)
            (values :rejected :bad-examples))
           (existing
            ;; Re-spec'ing an already-spec'd helper means the model is stuck trying to guess/fix
            ;; spec examples instead of implementing code: drop and lock out the stub spec so it
            ;; proceeds directly with (defun ...) or (done EXPR).
            (setf (build-ws-specs ws) (remove existing (build-ws-specs ws) :test #'eq)
                  (build-ws-entries ws) (remove name (build-ws-entries ws) :key #'car :test #'eq)
                  (build-ws-names ws) (remove name (build-ws-names ws) :test #'eq))
            (pushnew name (build-ws-nospec ws) :test #'eq)
            (when (fboundp name) (fmakunbound name))
            (%ws-note ws "dropped spec for ~(~A~) -- STOP outputting (spec ...); output (defun ~(~A~) ~(~A~) BODY) or (done EXPR) now"
                      name name params)
            (values :rejected :duplicate-spec))
           (t (push (cons name examples) (build-ws-specs ws))
              (push (cons name (if (fboundp name) (symbol-function name) :unbound))
                    (build-ws-saved ws))
              (setf (symbol-function name) (%spec-stub examples))
              (pushnew name (build-ws-names ws))
              (pushnew name (build-ws-defined ws) :test #'eq)
              (push (list* 'spec name params examples) (build-ws-forms ws))
              (%ws-entry ws name params)
              (%ws-note ws "spec'd ~(~A~) (~A example~:p); stub installed -- next write (defun ~(~A~) ~(~A~) ...)"
                        name (length examples) name params)
              (values nil nil))))))
    ;; (verify EXPR) -- dry-run through stubs/impls; report wiring, don't commit.
    ((and (sym= (car step) "VERIFY") (>= (length step) 2))
     (let* ((allowed (build-ws-names ws))
            (vexpr (%normalize-hof-fns (second step) allowed))
            (reason (walk-check vexpr allowed))
            (hint (%bare-hof-fn-hint (second step) allowed)))
       (if reason
           (%ws-note ws "verify denied: ~(~A~)~@[ (~A)~]" reason hint)
           (let ((val (handler-case (sb-ext:with-timeout 3 (eval vexpr))
                        (error (e) (list :error (princ-to-string e)))))
                 (stubs (set-difference (mapcar #'car (build-ws-specs ws))
                                        (build-ws-implemented ws) :test #'eq)))
             (%ws-note ws "verify => ~S~@[  (still stubbed: ~{~(~A~)~^ ~})~]~@[ (~A)~]"
                       val stubs (and (consp val) (eq (car val) :error) hint)))))
     (values nil nil))
    ;; (defun name (args) body) -- implement; must pass its spec if it has one.
    ((and (sym= (car step) "DEFUN") (>= (length step) 3))
     (destructuring-bind (name params &rest body) (cdr step)
       (if (member name (build-ws-tools ws) :test #'eq)
           (progn
             (%ws-note ws "~(~A~) is already a provided TOOL -- call it directly, do NOT redefine it" name)
             (values :rejected :shadow-refused))
           (let ((already (member name (build-ws-implemented ws) :test #'eq)))
             (multiple-value-bind (ok reason cell)
                 (%workspace-define name params body (build-ws-names ws)
                                    (cdr (assoc name (build-ws-specs ws) :test #'eq))
                                    (build-ws-tools ws))
               (cond (ok (push cell (build-ws-saved ws))
                         (pushnew name (build-ws-names ws))
                         (pushnew name (build-ws-implemented ws) :test #'eq)
                         (pushnew name (build-ws-defined ws) :test #'eq)
                         (push (list* 'defun name params body) (build-ws-forms ws))
                         (%ws-entry ws name params)
                         (when verbose (format t "  defined ~(~A~)~%" name))
                         (let ((stubs (set-difference (mapcar #'car (build-ws-specs ws))
                                                      (build-ws-implemented ws) :test #'eq)))
                           (if stubs
                               (%ws-note ws "implemented ~(~A~); next implement: ~{~(~A~)~^ ~}" name stubs)
                               (%ws-note ws "implemented ~(~A~)~:[~; (already defined)~]; now output (done EXPR) to finish"
                                         name already)))
                         (if already (values :noop nil) (values nil nil)))
                     (t (%ws-note ws "rejected ~(~A~): ~A" name reason)
                        (values :rejected reason))))))))
    (t (values nil nil))))

(defun workspace-checkpoint (ws)
  "Capture an immutable snapshot of WS's mutable workspace (the fdefinitions it installed) plus
   its bookkeeping -- a value you later WORKSPACE-RESTORE to teleport back. Function objects are
   immutable, so recording the current symbol-function pointer is a stable snapshot."
  (list :fns (mapcar (lambda (n) (cons n (if (fboundp n) (symbol-function n) :unbound)))
                     (build-ws-defined ws))
        :names (copy-list (build-ws-names ws))
        :specs (copy-alist (build-ws-specs ws))
        :nospec (copy-list (build-ws-nospec ws))
        :implemented (copy-list (build-ws-implemented ws))
        :entries (copy-alist (build-ws-entries ws))
        :notes (copy-list (build-ws-notes ws))
        :defined (copy-list (build-ws-defined ws))
        :forms (copy-list (build-ws-forms ws))))

(defun workspace-restore (ws cp)
  "Teleport WS back to checkpoint CP: unbind any name defined AFTER CP, reinstall CP's
   fdefinitions, and restore the bookkeeping. This is the mutable-state analog of simply
   picking another node when the state is an immutable value. Returns WS."
  (let ((cp-defined (getf cp :defined)))
    (dolist (n (build-ws-defined ws))                 ; drop names installed after the checkpoint
      (unless (member n cp-defined :test #'eq)
        (when (fboundp n) (fmakunbound n))))
    (dolist (cell (getf cp :fns))                     ; reinstall the checkpoint's fdefinitions
      (if (eq (cdr cell) :unbound)
          (when (fboundp (car cell)) (fmakunbound (car cell)))
          (setf (symbol-function (car cell)) (cdr cell)))))
  (setf (build-ws-names ws) (copy-list (getf cp :names))
        (build-ws-specs ws) (copy-alist (getf cp :specs))
        (build-ws-nospec ws) (copy-list (getf cp :nospec))
        (build-ws-implemented ws) (copy-list (getf cp :implemented))
        (build-ws-entries ws) (copy-alist (getf cp :entries))
        (build-ws-notes ws) (copy-list (getf cp :notes))
        (build-ws-defined ws) (copy-list (getf cp :defined))
        (build-ws-forms ws) (copy-list (getf cp :forms)))
  ws)

(defun %build-install-tools (ws env)
  "Install tool fns into the live image for the session, recording prior values in WS's saved."
  (dolist (e env)
    (push (cons (car e) (if (fboundp (car e)) (symbol-function (car e)) :unbound))
          (build-ws-saved ws))
    (setf (symbol-function (car e)) (cdr e))))

(defun %build-teardown (ws)
  "Restore every symbol touched this session to its pre-session value."
  (dolist (e (build-ws-saved ws))
    (if (eq (cdr e) :unbound) (fmakunbound (car e)) (setf (symbol-function (car e)) (cdr e)))))

(defun %build-tooldocs (tools)
  (format nil "~{~A~%~}"
          (mapcar (lambda (tt) (format nil "  ~(~A~) -- ~A" (tool-name tt) (tool-doc tt))) tools)))

(defun build-agent (task tools &key (model *model*) (max-steps 12) verbose)
  "Incrementally construct + eval a solution (spec/verify/defun/done) in a persistent, now
   CHECKPOINTABLE workspace. Returns the answer, or (:error ...) / (:deny reason) / :unfinished."
  (let* ((pkg (if tools (symbol-package (tool-name (first tools))) (find-package :ailisp)))
         (env (mapcar (lambda (tt) (cons (tool-name tt) (tool-fn tt))) tools))
         (tooldocs (%build-tooldocs tools))
         (ws (make-build-ws :pkg pkg :tools (mapcar #'car env) :names (mapcar #'car env)))
         (stalls 0)
         (last-fail nil)
         (result :unfinished))
    (sb-thread:with-recursive-lock (*env-lock*)
      (unwind-protect
           (progn
             (%build-install-tools ws env)
             (block done
               (dotimes (i max-steps)
                 (let* ((temp (if (zerop stalls) 0 (min 0.6 (* stalls 0.2))))
                        (raw (handler-case
                                 (llm (%build-prompt task tooldocs (build-ws-entries ws)
                                                     (build-ws-implemented ws) (build-ws-notes ws))
                                      :model model
                                      :system "You build a Lisp solution incrementally with spec/verify/defun/done. No prose."
                                      :params (list :temp temp))
                               (error () nil)))
                        (steps (and raw (%read-all-sexprs raw pkg)))
                        (progressed nil)
                        (turn-rejected (null steps)))
                   (when verbose (format t "~&[~A] ~{~S ~}~%" i steps) (finish-output))
                   (dolist (step steps)
                     (multiple-value-bind (state payload) (%build-step ws step :verbose verbose)
                       (cond ((eq state :done)
                              (setf result payload)
                              (return-from done))
                             ((eq state :rejected)
                              (setf last-fail payload turn-rejected t)
                              (return))                ; stop remaining forms in this batch so next turn heals
                             ((null state)
                              (setf progressed t)))))
                   (if (or turn-rejected (not progressed)) (incf stalls) (setf stalls 0)))))
             (if (eq result :unfinished) (or last-fail :unfinished) result))
        (%build-teardown ws)))))
