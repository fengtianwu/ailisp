;;;; A real agent built from ailisp's parts: it AUTHORS Cadence SKILL programs.
;;;; The model writes a SKILL procedure (list notation); we LINT it (src/skill.lisp) and RUN
;;;; it against the caller's examples in the CL SKILL sandbox; on a lint error or a failing
;;;; example we feed the concrete fault back and let the model self-correct (bounded). This is
;;;; the same closed loop as `intent`/`build`/`repel` -- synthesize -> verify -> heal -- but
;;;; the target language is SKILL and the verifier is a genuine interpreter, not the CL eval.
;;;;
;;;; Two entry points: WRITE-SKILL (single procedure, verified) and SKILL tools (skill_lint /
;;;; skill_run) so a plain `react` agent can also lint/run SKILL by tool-use = eval.
(in-package :ailisp)

(defun %skill-def-form-p (f)
  "True if form text F starts with `(defun` or `(procedure` (case-insensitive)."
  (let ((n (length f)) (i 1))
    (loop while (and (< i n) (member (char f i) '(#\Space #\Tab #\Newline #\Return)))
          do (incf i))
    (or (and (<= (+ i 5) n)
             (string-equal f "defun" :start1 i :end1 (+ i 5))
             (or (= (+ i 5) n)
                 (member (char f (+ i 5)) '(#\Space #\Tab #\Newline #\Return #\())))
        (and (<= (+ i 9) n)
             (string-equal f "procedure" :start1 i :end1 (+ i 9))
             (or (= (+ i 9) n)
                 (member (char f (+ i 9)) '(#\Space #\Tab #\Newline #\Return #\()))))))

(defun %extract-fenced-chunks (s)
  "Return code chunks inside ```...``` markdown fences in S (if any)."
  (let ((chunks '()) (pos 0) (n (length s)))
    (loop
      (let ((open (search "```" s :start2 pos)))
        (unless open (return (nreverse chunks)))
        (let* ((after (+ open 3))
               (nl (position #\Newline s :start after))
               (lp (position #\( s :start after))
               (body-start (if (and nl (or (null lp) (< nl lp)))
                               (1+ nl)
                               (let ((k after))
                                 (loop while (and (< k n) (or (alphanumericp (char s k))
                                                              (char= (char s k) #\_)
                                                              (char= (char s k) #\-)))
                                       do (incf k))
                                 k)))
               (close (and (< body-start n) (search "```" s :start2 body-start))))
          (cond (close
                 (push (subseq s body-start close) chunks)
                 (setf pos (+ close 3)))
                (t
                 (push (subseq s body-start) chunks)
                 (return (nreverse chunks)))))))))

(defun %scan-sexprs-in-chunk (chunk)
  "Scan balanced top-level parenthesized forms in CHUNK (after normalizing C-style `fn(x)`
   calls), preferring the first `(defun ...)` / `(procedure ...)` form over incidental
   parenthesized math/prose like `(n+1)`. Preserves trailing unmatched `)`s for skill-lint."
  (let* ((s (%skill-normalize-c-calls chunk))
         (n (length s))
         (pos 0)
         (first-any nil))
    (loop
      (let ((start (position #\( s :start pos)))
        (unless start (return first-any))
        (let ((depth 0) (in-str nil) (i start) (closed nil))
          (loop while (< i n) do
            (let ((c (char s i)))
              (cond
                (in-str (cond ((char= c #\\) (incf i))
                              ((char= c #\") (setf in-str nil))))
                ((char= c #\") (setf in-str t))
                ((char= c #\;)
                 (loop while (and (< i n) (char/= (char s i) #\Newline)) do (incf i))
                 (decf i))
                ((char= c #\() (incf depth))
                ((char= c #\))
                 (decf depth)
                 (when (zerop depth)
                   ;; Absorb any trailing unmatched ')'s (even across whitespace/newlines)
                   ;; so skill-lint surfaces the real paren error instead of truncating.
                   (loop
                     (let ((j (1+ i)))
                       (loop while (and (< j n)
                                        (member (char s j) '(#\Space #\Tab #\Newline #\Return)))
                             do (incf j))
                       (if (and (< j n) (char= (char s j) #\)))
                           (setf i j)
                           (return))))
                   (setf closed i)
                   (return)))))
            (incf i))
          (if closed
              (let ((cand (subseq s start (1+ closed))))
                (when (%skill-def-form-p cand)
                  (return cand))
                (unless first-any (setf first-any cand))
                (setf pos (1+ closed)))
              (return first-any)))))))

(defun %first-sexpr-text (s)
  "Extract the target SKILL procedure form from S (ignoring <think>...</think> blocks,
   markdown fences, and parenthesized prose like `(n+1)` before the code block), or NIL."
  (let* ((clean (%strip-think s))
         (fenced (%extract-fenced-chunks clean)))
    (or (loop for ch in fenced
              for hit = (%scan-sexprs-in-chunk ch)
              when (and hit (%skill-def-form-p hit)) return hit)
        (let ((hit (%scan-sexprs-in-chunk clean)))
          (and hit (%skill-def-form-p hit) hit))
        (loop for ch in fenced
              for hit = (%scan-sexprs-in-chunk ch)
              when hit return hit)
        (%scan-sexprs-in-chunk clean))))

(defun %skill-equalish (a b)
  (or (equal a b) (and (numberp a) (numberp b) (= a b))))

(defun skill-verify (source name examples)
  "Return NIL if SOURCE's procedure NAME satisfies every (ARGS EXPECTED) in EXAMPLES, else a
   string describing the first failing/erroring case (fed back to the model for repair)."
  (dolist (ex examples nil)
    (let* ((args (first ex)) (want (second ex))
           (got (handler-case (skill-run source :call (cons name args))
                  (error (e) (return (format nil "(~(~A~) ~{~S~^ ~}) errored: ~A"
                                             name args (princ-to-string e)))))))
      (unless (%skill-equalish got want)
        (let ((qhint (and (eql got 0) (numberp want) (not (zerop want))
                          (search "quotient" source :test #'char-equal)
                          " (note: quotient is integer division, e.g. (quotient 1 2) => 0; multiply before dividing or use a loop)")))
          (return (format nil "(~(~A~) ~{~S~^ ~}) => ~S, expected ~S~@[~A~]"
                          name args got want qhint)))))))

(defparameter *skill-system-prompt*
  "You write Cadence SKILL in pure prefix list notation: every call is (op arg1 arg2 ...), NEVER op(arg1 arg2). Output ONE (defun ...) form only, no prose.")

(defun %skill-prompt (name params description examples &optional feedback)
  (let ((exs (and examples
                  (format nil "EXAMPLES (each: call => result):~%~{  ~A~%~}"
                          (mapcar (lambda (ex)
                                    (format nil "(~(~A~) ~{~S~^ ~}) => ~S"
                                            name (first ex) (second ex)))
                                  examples)))))
    (format nil
            "Write a Cadence SKILL procedure in LIST (prefix, parenthesized) notation.
Define exactly:  (defun ~(~A~) (~{~(~A~)~^ ~}) BODY...)
DESCRIPTION: ~A
~@[~A~]Allowed operators only:
  arithmetic: plus difference times quotient modulo add1 sub1 minus abs expt max min
  compare:    greaterp lessp geqp leqp equal nequal zerop onep evenp oddp
  logic:      and or not null
  control:    if cond when unless for foreach while let setq progn
  lists:      list cons car cdr nth nthelem length append reverse member
  strings:    strcat sprintf substring upperCase lowerCase strlen
Loop & builtin notes (IMPORTANT):
  (for i 1 n BODY..)           counts i = 1,2,..,n inclusive   [BARE var/bounds, NOT (for (i 1 n) ..)]
  (foreach x lst BODY..)       binds x to each element of lst
  (difference a b) / (sub1 x)  subtraction; (minus x) is UNARY negation (-x) only
  (quotient a b)               integer division on integers (e.g. (quotient 1 2) => 0)
  (sprintf nil \"%s<%d>\" b i)   1st arg of sprintf is ALWAYS dest (nil or symbol), 2nd is format string
  Every call wraps the operator inside parens: write (sub1 w), NEVER sub1(w).
Example:
  (defun sumTo (n)
    (let ((s 0))
      (for i 1 n (setq s (plus s i)))
      s))
nth is 0-based, nthelem is 1-based.
Output ONLY the (defun ...) form -- no prose, no markdown, no C-style/algebraic syntax.~A"
            name params description exs (or feedback ""))))

(defun %skill-repair-turn (base-prompt name params prev-src fault)
  "Build (values user-prompt history) placing PREV-SRC in the assistant turn so chat/coder
   models repair their own prior message instead of copy-echoing broken code from a user prompt."
  (if prev-src
      (values (format nil "Your procedure above failed (~A).~%~
                           Fix the bug and output ONLY the corrected (defun ~(~A~) (~{~(~A~)~^ ~}) ...) ~
                           form in prefix list notation -- do NOT repeat the broken code."
                      fault name params)
              (list (cons :user base-prompt) (cons :assistant prev-src)))
      (values (format nil "~A~%~%(Your previous reply contained no valid (defun ~(~A~) ...) form; ~
                           output ONLY one (defun ~(~A~) (~{~(~A~)~^ ~}) ...) form, no prose.)"
                      base-prompt name name params)
              nil)))

(defun write-skill (description &key (name "myProc") params examples
                                     (model *model*) (max-tries 4) verbose)
  "Have the model AUTHOR a Cadence SKILL procedure named NAME realizing DESCRIPTION, then LINT
   it and RUN it against EXAMPLES (each (ARGS EXPECTED)) in the SKILL sandbox, feeding faults
   back for self-correction up to MAX-TRIES. Returns (values SKILL-SOURCE ok report)."
  (let* ((namesym (skill-intern name))
         (examples (%clean-examples examples))
         (base-prompt (%skill-prompt name params description examples))
         (prev-src nil)
         (fault nil))
    (dotimes (i max-tries (values nil nil "synthesis failed"))
      (multiple-value-bind (prompt history)
          (if (zerop i)
              (values base-prompt nil)
              (%skill-repair-turn base-prompt name params prev-src fault))
        (let* (;; try 0 is deterministic (temp 0 = the model's best shot); retries RAISE the
               ;; temperature so error-feedback actually explores instead of re-deriving the same
               ;; wrong answer (the temp-0 retry trap -- see api-todo #8).
               (temp (if (zerop i) 0 (min 0.8 (* i 0.35))))
               (raw (handler-case
                        (llm prompt :model model :history history :params (list :temp temp)
                             :system *skill-system-prompt*)
                      (error () nil)))
               (src (and raw (%first-sexpr-text raw))))
          (when verbose (format t "~&[try ~A]~%~A~%" i (or src "(no form produced)")))
          (setf prev-src src)
          (cond
            ((null src) (setf fault "you produced no SKILL form"))
            (t (let ((lint (skill-lint src)))
                 (cond
                   (lint (setf fault (format nil "it failed to lint: ~A" lint)))
                   ((not (member namesym (skill-defs src)))
                    (setf fault (format nil "you must define a procedure named ~A" name)))
                   (t (let ((fail (skill-verify src namesym examples)))
                        (if fail
                            (setf fault (format nil "it failed a test: ~A" fail))
                            (return-from write-skill (values src t "ok"))))))))))))))

;;; ---- SKILL as tools for a plain `react` agent (tool-use = eval on SKILL) -------------

(defun skill-lint-tool (&key (package (find-package :ailisp)))
  (make-tool :name (intern "SKILL_LINT" package)
             :doc "Lint a SKILL source string; returns \"ok\" or an error message. Arg: the SKILL code as a string."
             :fn (lambda (source) (or (skill-lint source) "ok"))))

(defun skill-run-tool (&key (package (find-package :ailisp)))
  (make-tool :name (intern "SKILL_RUN" package)
             :doc "Run SKILL source and call a procedure. Args: source-string and a call-list like (procName arg..)."
             :fn (lambda (source call)
                   (handler-case (skill-run source :call call)
                     (error (e) (format nil "error: ~A" (princ-to-string e)))))))
