;;;; ailisp safe-eval (pillar 1) -- the security substrate for tool-use = eval.
;;;; Two stages:
;;;;   1. static walk: reject unauthorized / dangerous operators, malformed/dotted forms,
;;;;      special-variable access/rebinding, lambda-init escapes, and quoted/vector function
;;;;      designator smuggling BEFORE running.
;;;;   2. governed run: evaluate in a restricted env, bounded by timeout & budget.
;;;; (safe-eval form &key tools env limits) => (values STATUS DETAIL [ERROR-MSG])
;;;;   STATUS in {:ok :deny :abort}; DETAIL is value (ok) or reason keyword.
(in-package :ailisp)

(define-condition budget-exceeded (error) ())

(define-condition eval-error (error)
  ((form  :initarg :form  :reader eval-error-form)
   (cause :initarg :cause :reader eval-error-cause))
  (:report (lambda (c s)
             (format s "eval-error evaluating ~S: ~A"
                     (eval-error-form c) (eval-error-cause c))))
  (:documentation
   "Signalled (pillar 4 / 条件恢复) when LLM-generated code errors at runtime. It is a
    RESTARTABLE error: an outer handler may invoke RETRY-WITH / USE-VALUE / SKIP to heal
    without discarding state. Unhandled, it is benign -- the run falls back to :abort."))

(defvar *budget-remaining* nil
  "When non-nil, remaining spend budget (USD). CHARGE decrements it. NOTE: pure computation
   does NOT touch the budget (only CHARGE calls do) -- runaway compute is bounded by the
   :timeout-ms guard, not this. The budget bounds SPEND: tool calls (when :cost-per-call is
   set, see RUN-FORM) and any tool that charges its own cost.")

(defvar *cost-per-call* nil
  "When non-nil (from limits :cost-per-call), every tool invocation in the sandbox auto-charges
   this amount, so :budget-usd bounds the NUMBER of tool calls even when tools don't self-charge.")

(defvar *env-lock* (sb-thread:make-mutex :name "ailisp-safe-eval-env")
  "Serializes GLOBAL fdefinition swaps across safe-eval, build-agent, fallback, intent, and
   parallel synthesis. A RECURSIVE lock so nested tool/heal calls on the same thread re-acquire.")

(defun charge (amount)
  "Account AMOUNT against the active budget; signal BUDGET-EXCEEDED if overdrawn."
  (when *budget-remaining*
    (decf *budget-remaining* amount)
    (when (< *budget-remaining* 0) (error 'budget-exceeded)))
  amount)

(defparameter *dangerous*
  '(("HTTP-GET" . :network) ("HTTP-POST" . :network) ("FETCH" . :network) ("DRAKMA" . :network)
    ("READ-FILE" . :file-io) ("WRITE-FILE" . :file-io) ("DELETE-FILE" . :file-io) ("OPEN" . :file-io)
    ("WITH-OPEN-FILE" . :file-io) ("PROBE-FILE" . :file-io) ("RENAME-FILE" . :file-io)
    ("EVAL" . :nested-eval) ("LOAD" . :nested-eval) ("COMPILE" . :nested-eval)))

(defparameter *safe-builtins*
  '("+" "-" "*" "/" "=" "<" ">" "<=" ">=" "1+" "1-" "MIN" "MAX" "MOD" "REM" "ABS" "EXPT" "SQRT"
    "FLOOR" "CEILING" "ROUND" "TRUNCATE" "EVENP" "ODDP" "ZEROP" "PLUSP" "MINUSP"
    "NUMBERP" "INTEGERP" "STRINGP" "CONSP" "LISTP" "NULL" "ATOM" "EQ" "EQL" "EQUAL" "EQUALP"
    "STRING=" "STRING-EQUAL" "CONCATENATE" "SUBSEQ" "SEARCH"
    "IF" "PROGN" "QUOTE" "LET" "LET*" "WHEN" "UNLESS" "NOT" "AND" "OR" "COND"
    "LIST" "CONS" "CAR" "CDR" "CAAR" "CADR" "CDDR" "CADDR"
    "FIRST" "REST" "SECOND" "THIRD" "FOURTH" "NTH" "ELT" "LENGTH" "LAST" "MEMBER" "ASSOC"
    "LOOP" "LAMBDA" "FUNCTION" "FUNCALL" "APPLY"
    "MAPCAR" "MAPCAN" "REDUCE" "REMOVE-IF" "REMOVE-IF-NOT" "COUNT-IF" "COUNT"
    "FIND" "FIND-IF" "POSITION" "POSITION-IF" "EVERY" "SOME" "REVERSE" "SORT" "APPEND" "REMOVE"))

(defparameter *cl-package* (find-package :cl))

(defparameter *hof-fn-arg1*
  '("MAPCAR" "MAPCAN" "REDUCE" "REMOVE-IF" "REMOVE-IF-NOT" "COUNT-IF"
    "FIND-IF" "POSITION-IF" "EVERY" "SOME" "FUNCALL" "APPLY"))

(defparameter *hof-kw-fn-ops*
  '("REDUCE" "COUNT" "COUNT-IF" "FIND" "FIND-IF" "POSITION" "POSITION-IF"
    "REMOVE" "REMOVE-IF" "REMOVE-IF-NOT" "MEMBER" "ASSOC" "SORT"))

(defun %proper-list-p (x)
  "True iff X is NIL or a finite, non-circular, nil-terminated list."
  (loop for slow = x then (cdr slow)
        for fast = x then (cddr fast)
        for step from 0
        do (cond ((null fast) (return t))
                 ((not (consp fast)) (return nil))
                 ((null (cdr fast)) (return t))
                 ((not (consp (cdr fast))) (return nil))
                 ((and (> step 0) (eq slow fast)) (return nil)))))

(defun %callable-designator-p (sym tools bound)
  "True if bare symbol SYM in a higher-order function-designator slot should promote to #'SYM:
   any non-lexically-bound callable/tool/dangerous symbol promotes so authorized ones work
   Lisp-1-style and unauthorized/dangerous ones are statically denied by WALK-CHECK."
  (and (symbolp sym) sym (not (eq sym t)) (not (keywordp sym))
       (not (member sym bound :test #'eq))
       (or (member sym tools :test #'eq)
           (assoc (symbol-name sym) *dangerous* :test #'string-equal)
           (and (fboundp sym)
                (not (macro-function sym))
                (not (special-operator-p sym))))))

(defun %normalize-hof-fns (form tools &optional bound)
  "Promote bare known function/tool names in higher-order function-designator slots to #'FN
   while respecting lexical variable bindings in LAMBDA / LET / LET* and leaving QUOTE intact."
  (if (not (and (consp form) (%proper-list-p form)))
      form
      (let* ((op (car form))
             (opname (and (symbolp op) (symbol-name op))))
        (cond
          ((and opname (eq (symbol-package op) *cl-package*)
                (member opname '("QUOTE" "FUNCTION") :test #'string-equal))
           form)
          ((and opname (eq (symbol-package op) *cl-package*)
                (string-equal opname "LAMBDA") (>= (length form) 2)
                (%proper-list-p (second form)))
           (let ((b2 bound) (new-params '()))
             (dolist (p (second form))
               (cond
                 ((and (symbolp p) p (not (keywordp p))
                       (not (char= (char (symbol-name p) 0) #\&)))
                  (push p new-params) (push p b2))
                 ((and (consp p) (%proper-list-p p))
                  (let* ((vspec (first p))
                         (v (if (consp vspec) (second vspec) vspec))
                         (init (if (>= (length p) 2)
                                   (list (%normalize-hof-fns (second p) tools b2))
                                   nil))
                         (svar (if (= (length p) 3) (list (third p)) nil)))
                    (push (list* vspec (append init svar)) new-params)
                    (when (symbolp v) (push v b2))
                    (when (and svar (symbolp (car svar))) (push (car svar) b2))))
                 (t (push p new-params))))
             (list* op (nreverse new-params)
                    (mapcar (lambda (x) (%normalize-hof-fns x tools b2)) (cddr form)))))
          ((and opname (eq (symbol-package op) *cl-package*)
                (member opname '("LET" "LET*") :test #'string-equal)
                (>= (length form) 2) (%proper-list-p (second form)))
           (let ((seqp (string-equal opname "LET*"))
                 (b2 bound)
                 (new-binds '()))
             (dolist (b (second form))
               (cond
                 ((symbolp b)
                  (push b new-binds)
                  (when seqp (push b b2)))
                 ((and (consp b) (%proper-list-p b) (<= 1 (length b) 2))
                  (push (if (= (length b) 2)
                            (list (first b) (%normalize-hof-fns (second b) tools (if seqp b2 bound)))
                            b)
                        new-binds)
                  (when (and seqp (symbolp (first b))) (push (first b) b2)))
                 (t (push b new-binds))))
             (unless seqp
               (dolist (b (second form))
                 (let ((v (if (consp b) (first b) b)))
                   (when (symbolp v) (push v b2)))))
             (list* op (nreverse new-binds)
                    (mapcar (lambda (x) (%normalize-hof-fns x tools b2)) (cddr form)))))
          (t
           (let* ((norm-op (if (consp op) (%normalize-hof-fns op tools bound) op))
                  (args (mapcar (lambda (x) (%normalize-hof-fns x tools bound)) (cdr form))))
             ;; Position 1 function designator: (mapcar fn ...), (reduce fn ...), (funcall fn ...)
             (when (and opname (member opname *hof-fn-arg1* :test #'string-equal)
                        args (%callable-designator-p (first args) tools bound))
               (setf (first args) (list 'function (first args))))
             ;; Position 2 function designator: (sort seq pred ...)
             (when (and opname (string-equal opname "SORT")
                        (cdr args) (%callable-designator-p (second args) tools bound))
               (setf (second args) (list 'function (second args))))
             ;; Keyword :key / :test / :test-not function designators
             (when (and opname (member opname *hof-kw-fn-ops* :test #'string-equal))
               (loop for cell on args
                     when (and (keywordp (car cell))
                               (member (car cell) '(:key :test :test-not) :test #'eq)
                               (cdr cell)
                               (%callable-designator-p (cadr cell) tools bound))
                       do (setf (cadr cell) (list 'function (cadr cell)))))
             (cons norm-op args)))))))

(defun classify (op tools)
  "Return a deny-reason keyword for operator OP, or NIL if allowed.
   Builtins must genuinely reside in COMMON-LISP (prevents package-spoofed symbols)."
  (let* ((n (symbol-name op))
         (danger (cdr (assoc n *dangerous* :test #'string-equal))))
    (cond ((member op tools) nil)                              ; authorized tool (exact symbol)
          (danger danger)                                      ; known-dangerous category
          ((and (eq (symbol-package op) *cl-package*)
                (member n *safe-builtins* :test #'string-equal))
           nil)                                                ; genuine CL safe builtin
          (t :unauthorized-symbol))))                          ; everything else

(defun classify-dangerous (op tools)
  "Like CLASSIFY but ONLY flags *dangerous* ops; unknown symbols are ALLOWED. Used by symbolic
   fallback, where an unknown call is a future synthesis target (it falls back in turn), not a
   violation -- so a synthesized body may reference helpers that don't exist yet."
  (declare (ignore tools))
  (cdr (assoc (symbol-name op) *dangerous* :test #'string-equal)))

(defvar *classify-fn* 'classify
  "The operator-classifier WALK-CHECK uses. Default CLASSIFY (strict whitelist). Bind to
   CLASSIFY-DANGEROUS to allow unknown symbols (symbolic fallback).")

(defun %special-or-constant-var-p (sym)
  "True if SYM is declared special, global, or constant in the host SBCL image (e.g. *MODEL*,
   *BUDGET-REMAINING*, *PACKAGE*), so sandboxed code cannot read or dynamically rebind host state."
  (member (sb-int:info :variable :kind sym) '(:special :global :constant)))

(defun %lambda-list-keyword-p (x)
  (and (symbolp x)
       (eq (symbol-package x) *cl-package*)
       (member (symbol-name x)
               '("&OPTIONAL" "&REST" "&KEY" "&AUX" "&ALLOW-OTHER-KEYS")
               :test #'string=)))

(defun %var-symbol-p (x)
  "True if X is a legal lexical variable binder (non-nil, non-T, non-keyword, non-special)."
  (and (symbolp x)
       x
       (not (eq x t))
       (not (keywordp x))
       (not (%lambda-list-keyword-p x))
       (not (%special-or-constant-var-p x))))

(defun %designator-symbol-p (x)
  "X is a symbol that could name a callable -- i.e. a latent call when used as a function
   DESIGNATOR (quoted, in data/vectors, or via #'). NIL / T / keywords are self-evaluating
   data, never a dangerous fn name, so they are excluded."
  (and (symbolp x) x (not (eq x t)) (not (keywordp x))))

(declaim (ftype function walk-check))

(defun walk-list (forms tools)
  "Walk a proper list of FORMS; return :MALFORMED-FORM if FORMS is a dotted/circular list."
  (unless (%proper-list-p forms)
    (return-from walk-list :malformed-form))
  (dolist (f forms nil)
    (let ((r (walk-check f tools)))
      (when r (return-from walk-list r)))))

(defun %walk-quoted (datum tools &optional (depth 0))
  "Inspect quoted/literal data (cons trees, dotted pairs, vectors) so no unauthorized function
   designator symbol can be smuggled inside '(+ delete-file), '(1 . open), or #(run-program)
   and extracted at runtime via SECOND/CDR/ELT into FUNCALL/APPLY/MAPCAR."
  (when (> depth 256)
    (return-from %walk-quoted :malformed-form))
  (cond
    ((%designator-symbol-p datum)
     (funcall *classify-fn* datum tools))
    ((consp datum)
     (or (%walk-quoted (car datum) tools (1+ depth))
         (%walk-quoted (cdr datum) tools (1+ depth))))
    ((and (vectorp datum) (not (stringp datum)))
     (loop for el across datum
           for r = (%walk-quoted el tools (1+ depth))
           when r return r))
    (t nil)))

(defun %walk-lambda-list (arglist tools)
  "Validate a LAMBDA parameter list and walk any &optional / &key / &aux init-forms."
  (unless (%proper-list-p arglist)
    (return-from %walk-lambda-list :malformed-form))
  (let ((mode :required))
    (dolist (item arglist nil)
      (cond
        ((%lambda-list-keyword-p item)
         (setf mode (intern (subseq (symbol-name item) 1) :keyword)))
        ((symbolp item)
         (unless (%var-symbol-p item)
           (return-from %walk-lambda-list
             (if (and item (not (eq item t)) (not (keywordp item))
                      (%special-or-constant-var-p item))
                 :unauthorized-symbol
                 :malformed-form))))
        ((consp item)
         ;; Compound param specs (var [init [svar]]) are only valid in &optional / &key / &aux.
         (unless (and (member mode '(:optional :key :aux))
                      (%proper-list-p item)
                      (<= 1 (length item) 3))
           (return-from %walk-lambda-list :malformed-form))
         (let* ((var-spec (first item))
                (var-ok (if (and (eq mode :key) (consp var-spec))
                            (and (%proper-list-p var-spec)
                                 (= (length var-spec) 2)
                                 (symbolp (first var-spec))
                                 (%var-symbol-p (second var-spec)))
                            (%var-symbol-p var-spec)))
                (svar-ok (or (< (length item) 3) (%var-symbol-p (third item)))))
           (unless (and var-ok svar-ok)
             (return-from %walk-lambda-list :malformed-form))
           (when (>= (length item) 2)
             (let ((r (walk-check (second item) tools)))
               (when r (return-from %walk-lambda-list r))))))
        (t (return-from %walk-lambda-list :malformed-form))))))

(defun %walk-let-bindings (bindings tools)
  "Validate LET / LET* bindings and walk every init-form."
  (unless (%proper-list-p bindings)
    (return-from %walk-let-bindings :malformed-form))
  (dolist (b bindings nil)
    (cond
      ((symbolp b)
       (unless (%var-symbol-p b)
         (return-from %walk-let-bindings
           (if (and b (not (eq b t)) (not (keywordp b)) (%special-or-constant-var-p b))
               :unauthorized-symbol
               :malformed-form))))
      ((consp b)
       (unless (and (%proper-list-p b) (<= 1 (length b) 2))
         (return-from %walk-let-bindings :malformed-form))
       (let ((v (first b)))
         (unless (%var-symbol-p v)
           (return-from %walk-let-bindings
             (if (and (symbolp v) v (not (eq v t)) (not (keywordp v))
                      (%special-or-constant-var-p v))
                 :unauthorized-symbol
                 :malformed-form))))
       (when (= (length b) 2)
         (let ((r (walk-check (second b) tools)))
           (when r (return-from %walk-let-bindings r)))))
      (t (return-from %walk-let-bindings :malformed-form)))))

(defun %walk-cond-clauses (clauses tools)
  "Walk COND clauses ((test body...) ...); test is an expression, so (t ...) is legal."
  (unless (%proper-list-p clauses)
    (return-from %walk-cond-clauses :malformed-form))
  (dolist (cl clauses nil)
    (unless (and (consp cl) (%proper-list-p cl))
      (return-from %walk-cond-clauses :malformed-form))
    (let ((r (walk-list cl tools)))
      (when r (return-from %walk-cond-clauses r)))))

(defun walk-check (form tools)
  "Depth-first static check; return the first deny-reason keyword found, or NIL."
  (cond
    ;; Prevent reading host special/global variables (*model*, *budget-remaining*, etc.)
    ((and (symbolp form) form (not (eq form t)) (not (keywordp form)))
     (if (%special-or-constant-var-p form) :unauthorized-symbol nil))
    ;; Prevent vector literals from smuggling unauthorized function designators
    ((and (vectorp form) (not (stringp form)))
     (%walk-quoted form tools))
    ((consp form)
     (unless (%proper-list-p form)
       (return-from walk-check :malformed-form))
     (let ((op (car form)))
       (cond
         ((and (symbolp op) (eq (symbol-package op) *cl-package*)
               (string-equal (symbol-name op) "LAMBDA"))
          (unless (>= (length form) 2)
            (return-from walk-check :malformed-form))
          (or (%walk-lambda-list (cadr form) tools)
              (walk-list (cddr form) tools)))
         ((and (symbolp op) (eq (symbol-package op) *cl-package*)
               (member (symbol-name op) '("LET" "LET*") :test #'string-equal))
          (unless (>= (length form) 2)
            (return-from walk-check :malformed-form))
          (or (%walk-let-bindings (cadr form) tools)
              (walk-list (cddr form) tools)))
         ((and (symbolp op) (eq (symbol-package op) *cl-package*)
               (string-equal (symbol-name op) "COND"))
          (%walk-cond-clauses (cdr form) tools))
         ;; #'X -- a function reference is a latent call: classify X or walk #'(lambda ...).
         ((and (symbolp op) (eq (symbol-package op) *cl-package*)
               (string-equal (symbol-name op) "FUNCTION"))
          (unless (= (length form) 2)
            (return-from walk-check :malformed-form))
          (let ((f (cadr form)))
            (cond ((consp f) (walk-check f tools))
                  ((%designator-symbol-p f) (funcall *classify-fn* f tools))
                  (t :malformed-form))))
         ;; 'X -- inspect ALL symbols inside quoted data (atoms, lists, dotted pairs, vectors)
         ;; so function designators cannot be hidden inside compound quoted structures.
         ((and (symbolp op) (eq (symbol-package op) *cl-package*)
               (string-equal (symbol-name op) "QUOTE"))
          (unless (= (length form) 2)
            (return-from walk-check :malformed-form))
          (%walk-quoted (cadr form) tools))
         ;; ((lambda (...) ...) args...) -- walk both operator lambda and arguments.
         ((and (consp op) (symbolp (car op)) (eq (symbol-package (car op)) *cl-package*)
               (string-equal (symbol-name (car op)) "LAMBDA"))
          (or (walk-check op tools)
              (walk-list (cdr form) tools)))
         ((symbolp op)
          (or (funcall *classify-fn* op tools)
              (walk-list (cdr form) tools)))
         ;; Non-symbol, non-lambda in operator position like (1 2) is not a valid CL form.
         (t :malformed-form))))
    (t nil)))

(defun %maybe-metered (fn)
  "When *COST-PER-CALL* is set, wrap FN so each invocation charges it against the budget
   (so :budget-usd bounds the tool-call count); otherwise FN unchanged."
  (if *cost-per-call*
      (lambda (&rest args) (charge *cost-per-call*) (apply fn args))
      fn))

(defun %install-env (env tools)
  "Bind tool symbols to their fns (stubbing tools not in ENV). Return saved alist."
  (let ((all (copy-alist env)))
    (dolist (tsym tools)
      (unless (assoc tsym all) (push (cons tsym (constantly :stub)) all)))
    (let ((saved nil))
      (dolist (e all)
        (let ((sym (car e)))
          (push (cons sym (if (fboundp sym) (symbol-function sym) :unbound)) saved)
          (setf (symbol-function sym) (%maybe-metered (cdr e)))))
      saved)))

(defun %restore-env (saved)
  (dolist (e saved)
    (if (eq (cdr e) :unbound)
        (fmakunbound (car e))
        (setf (symbol-function (car e)) (cdr e)))))

(defun eval-with-restarts (form tools tmo)
  "Eval FORM (timeout TMO ms). A genuine runtime error is re-signalled as a RESTARTABLE
   EVAL-ERROR, offering three named recovery restarts to any outer handler:
     RETRY-WITH (new-form) -- re-evaluate a corrected form (RE-walk-checked for safety),
     USE-VALUE  (v)        -- substitute V as the result,
     SKIP       ()         -- abandon the form, result NIL.
   With NO handler installed, SIGNAL returns and we fall back to (:abort :eval-error msg)
   -- the historical contract, so plain safe-eval callers (react/build) are unaffected."
  (handler-case
      (values :ok (if tmo (sb-ext:with-timeout (/ tmo 1000.0) (eval form)) (eval form)))
    (budget-exceeded () (values :abort :budget))
    (sb-ext:timeout  () (values :abort :timeout))
    ;; LLM-generated code can error in countless ways; never crash the host.
    (error (e)
      (restart-case
          (progn
            (signal 'eval-error :form form :cause e)        ; offer healing to outer handlers
            ;; 3rd value = the error message (for retry feedback); reason stays :eval-error.
            (values :abort :eval-error (princ-to-string e))) ; unhandled -> historical abort
        (retry-with (new-form)
          :report "Re-evaluate a corrected form (re-checked for safety)."
          (let ((deny (walk-check new-form tools)))
            (if deny (values :deny deny) (eval-with-restarts new-form tools tmo))))
        (use-value (v)
          :report "Use a supplied value as the result."
          (values :ok v))
        (skip ()
          :report "Abandon this form; return NIL."
          (values :ok nil))))))

(defun run-form (form env tools limits)
  (let ((*budget-remaining* (getf limits :budget-usd))
        (*cost-per-call* (getf limits :cost-per-call))
        (tmo (getf limits :timeout-ms))
        (saved nil))
    (sb-thread:with-recursive-lock (*env-lock*)
      (unwind-protect
           (progn
             (setf saved (%install-env env tools))
             (eval-with-restarts form tools tmo))   ; env stays installed across heals/retries
        (%restore-env saved)))))

(defun safe-eval (form &key tools env limits)
  (let* ((form (%normalize-hof-fns form tools))
         (reason (handler-case (walk-check form tools)
                   (error () :malformed-form))))
    (if reason
        (values :deny reason)
        (run-form form env tools limits))))
