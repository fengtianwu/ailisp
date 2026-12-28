;;;; ailisp EDA Coding Agent -- two-phase contract-driven coding agent.
;;;;   Phase 1 (Contract Negotiation): multi-turn chat with read-only workspace + KB + SKILL
;;;;           tools to agree on a structured, schema-validated Delivery Contract (inputs,
;;;;           outputs, deliverables, executable acceptance commands, constraints).
;;;;   Phase 2 (Contract Execution): autonomous workspace-sandboxed S-expr coding loop with
;;;;           escape-free fenced content blocks (` ```block:id `), full EDA toolset
;;;;           (file I/O, shell runner, hiai-core KB, Cadence SKILL lint/run), and a hard
;;;;           contract verification gate before `(done ...)` is accepted.
(in-package :ailisp)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require :uiop))

;;; ---- detachable model-compat shims ---------------------------------------------------
;;; These 5 shims compensate for quirks of current local coder models.
;;; Bind *CODER-COMPAT* to NIL (or pass --strict to run-coder.lisp) to disable every shim
;;; and run the pure, strict S-expr + ```block:ID protocol on stronger future models.

(defparameter *coder-compat*
  '(:string-escapes t   ; decode \n/\t and """...""" raw strings in *coder-readtable*
    :loose-fences   t   ; accept python:ID / block ID / unnamed ```python fallback
    :clean-history  t   ; keep malformed/truncated turns out of :history (avoid echo)
    :temp-escalate  t   ; raise temp on tool/parse errors to break temp=0 loops
    :prompt-hints   t)  ; add line-1 '(' recency example & :old-block short-ID hints
  "Detachable compatibility profile for local coder models. NIL = strict protocol mode.")

(defun %compat-p (flag)
  "True when compatibility shim FLAG is enabled in *CODER-COMPAT*."
  (and *coder-compat* (getf *coder-compat* flag)))

;;; ---- workspace path sandbox ----------------------------------------------------------

(defun %string-prefix-p (prefix str)
  (and (<= (length prefix) (length str))
       (string= prefix str :end2 (length prefix))))

(defun %split-path-parts (path)
  "Split PATH on '/' (and '\\') into non-empty path segments."
  (let ((parts '()) (start 0) (n (length path)))
    (loop for i from 0 to n do
      (when (or (= i n) (char= (char path i) #\/) (char= (char path i) #\\))
        (when (> i start)
          (push (subseq path start i) parts))
        (setf start (1+ i))))
    (nreverse parts)))

(defun %ensure-trailing-slash (s)
  (if (and (plusp (length s)) (char= (char s (1- (length s))) #\/))
      s
      (concatenate 'string s "/")))

(defun %ws-root (workspace)
  "Canonicalize WORKSPACE directory into a trailing-slash namestring (creating it if needed)."
  (let* ((dir (uiop:ensure-directory-pathname workspace)))
    (ensure-directories-exist dir)
    (%ensure-trailing-slash (namestring (truename dir)))))

(defun %ws-ancestor-truename (path)
  "Walk upward from PATH until an existing ancestor is found, returning its truename string."
  (let ((cur path))
    (loop
      (let ((tn (ignore-errors (truename cur))))
        (when tn (return (namestring tn))))
      (let* ((s (string-right-trim "/" cur))
             (slash (position #\/ s :from-end t)))
        (unless (and slash (plusp slash))
          (return "/"))
        (setf cur (subseq s 0 (1+ slash)))))))

(defun %ws-resolve (root relpath &key allow-root)
  "Resolve RELPATH strictly inside canonical workspace ROOT (trailing-slash string).
   Rejects NUL bytes, '..' traversal, out-of-workspace absolute paths, and symlink escapes.
   Returns (values full-namestring error-string)."
  (unless (stringp relpath)
    (return-from %ws-resolve (values nil "error: path must be a string")))
  (when (find #\Nul relpath)
    (return-from %ws-resolve (values nil "error: path contains NUL byte")))
  (let* ((root (%ensure-trailing-slash root))
         (trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) relpath)))
    (when (or (string= trimmed "") (string= trimmed "."))
      (return-from %ws-resolve
        (if allow-root
            (values root nil)
            (values nil "error: empty file path"))))
    (when (char= (char trimmed 0) #\~)
      (return-from %ws-resolve (values nil "error: tilde paths are not allowed outside workspace")))
    ;; Strip workspace root prefix if caller supplied an absolute path inside workspace
    (let ((rel (cond
                 ((char= (char trimmed 0) #\/)
                  (let ((with-slash (%ensure-trailing-slash trimmed)))
                    (cond
                      ((string= with-slash root)
                       (return-from %ws-resolve
                         (if allow-root
                             (values root nil)
                             (values nil "error: path refers to workspace root directory"))))
                      ((%string-prefix-p root trimmed)
                       (subseq trimmed (length root)))
                      (t
                       (return-from %ws-resolve
                         (values nil (format nil "error: path ~S escapes workspace" relpath)))))))
                 (t trimmed))))
      ;; Normalize '.' and '..' lexically without ever popping above root
      (let ((stack '()))
        (dolist (seg (%split-path-parts rel))
          (cond
            ((string= seg ".") nil)
            ((string= seg "..")
             (if stack
                 (pop stack)
                 (return-from %ws-resolve
                   (values nil (format nil "error: path ~S escapes workspace" relpath)))))
            (t (push seg stack))))
        (let ((norm-segs (nreverse stack)))
          (when (null norm-segs)
            (return-from %ws-resolve
              (if allow-root
                  (values root nil)
                  (values nil "error: path refers to workspace root directory"))))
          (let* ((candidate (format nil "~A~{~A~^/~}" root norm-segs))
                 (anc (%ensure-trailing-slash (%ws-ancestor-truename candidate)))
                 ;; If candidate itself exists as a file, check its real truename directly
                 (real (ignore-errors (truename candidate))))
            (cond
              ((and real (not (%string-prefix-p root (namestring real)))
                    (not (string= (%ensure-trailing-slash (namestring real)) root)))
               (values nil (format nil "error: symlink ~S escapes workspace" relpath)))
              ((and (null real) (not (%string-prefix-p root anc)))
               (values nil (format nil "error: parent symlink for ~S escapes workspace" relpath)))
              (t (values candidate nil)))))))))

(defun %ws-relpath (root full)
  (let ((r (%ensure-trailing-slash root)))
    (if (%string-prefix-p r full)
        (subseq full (length r))
        full)))

;;; ---- raw file & shell primitives -----------------------------------------------------

(defparameter *ignored-dirs* '(".git" "__pycache__" ".ailisp-cache" "node_modules" ".venv"))

(defun %dir-basename (dir-pathname)
  (let* ((s (string-right-trim "/" (namestring dir-pathname)))
         (p (position #\/ s :from-end t)))
    (if p (subseq s (1+ p)) s)))

(defun %walk-workspace-files (root dir &optional (limit 200))
  "Recursively collect relative file paths under DIR (inside ROOT), sorted, up to LIMIT."
  (let ((acc '()) (count 0) (truncated nil))
    (labels ((visit (d)
               (when (>= count limit) (setf truncated t) (return-from visit))
               (dolist (f (sort (copy-list (or (ignore-errors (uiop:directory-files d)) nil))
                                #'string< :key #'namestring))
                 (when (>= count limit) (setf truncated t) (return-from visit))
                 (push (%ws-relpath root (namestring f)) acc)
                 (incf count))
               (dolist (sub (sort (copy-list (or (ignore-errors (uiop:subdirectories d)) nil))
                                  #'string< :key #'namestring))
                 (unless (member (%dir-basename sub) *ignored-dirs* :test #'string=)
                   (visit sub)))))
      (visit (uiop:ensure-directory-pathname dir)))
    (values (nreverse acc) truncated)))

(defun %truncate-text (s &key (max-chars 8000) (head 4000) (tail 3500))
  (if (<= (length s) max-chars)
      s
      (let* ((h (min head (length s)))
             (tlen (min tail (max 0 (- (length s) h))))
             (omitted (- (length s) h tlen)))
        (format nil "~A~%... [truncated ~D chars] ...~%~A"
                (subseq s 0 h) omitted (subseq s (- (length s) tlen))))))

(defun %read-file-lines (full-path &key (start-line 1) end-line (max-chars 12000))
  (unless (probe-file full-path)
    (return-from %read-file-lines (format nil "error: file not found: ~A" full-path)))
  (let* ((sline (max 1 (if (integerp start-line) start-line 1)))
         (eline (if (integerp end-line) (max sline end-line) (+ sline 249)))
         (total 0)
         (shown 0))
    (handler-case
        (with-open-file (in full-path :direction :input :external-format :utf-8)
          (let ((out (make-string-output-stream))
                (chars 0)
                (capped nil))
            (loop for line = (read-line in nil :eof)
                  until (eq line :eof)
                  do (incf total)
                     (when (and (>= total sline) (<= total eline) (not capped))
                       (let ((entry (format nil "~D: ~A~%" total line)))
                         (if (> (+ chars (length entry)) max-chars)
                             (setf capped t)
                             (progn
                               (write-string entry out)
                               (incf chars (length entry))
                               (incf shown))))))
            (let ((body (get-output-stream-string out)))
              (cond
                ((zerop total) "(empty file)")
                ((or capped (< eline total))
                 (format nil "~A[showing lines ~D-~D of ~D; pass start/end line to read more]"
                         body sline (+ sline (max 0 (1- shown))) total))
                (t body)))))
      (error (e) (format nil "error reading file: ~A" (princ-to-string e))))))

(defun %grep-workspace (root subdir pattern &key (max-hits 80) (max-file-bytes 524288))
  (unless (and (stringp pattern) (plusp (length pattern)))
    (return-from %grep-workspace "error: pattern must be a non-empty string"))
  (multiple-value-bind (dir err) (%ws-resolve root (or subdir "") :allow-root t)
    (when err (return-from %grep-workspace err))
    (let ((files (%walk-workspace-files root dir 500))
          (hits '())
          (n 0))
      (dolist (rel files)
        (when (>= n max-hits) (return))
        (let ((full (concatenate 'string root rel)))
          (ignore-errors
            (with-open-file (in full :direction :input :external-format :utf-8)
              (when (<= (or (file-length in) 0) max-file-bytes)
                (loop for lno from 1
                      for line = (read-line in nil :eof)
                      until (eq line :eof)
                      when (search pattern line)
                        do (push (format nil "~A:~D: ~A"
                                         rel lno
                                         (if (> (length line) 200)
                                             (concatenate 'string (subseq line 0 200) "...")
                                             line))
                                 hits)
                           (incf n)
                           (when (>= n max-hits) (return))))))))
      (if hits
          (format nil "~{~A~%~}~@[... (capped at ~D matches)~]"
                  (nreverse hits) (and (>= n max-hits) max-hits))
          "(no matches)"))))

(defun %count-occurrences (needle haystack)
  (let ((count 0) (pos 0) (step (max 1 (length needle))))
    (loop
      (let ((hit (search needle haystack :start2 pos)))
        (unless hit (return count))
        (incf count)
        (setf pos (+ hit step))))))

(defun %replace-once (needle replacement haystack)
  (let ((hit (search needle haystack)))
    (if hit
        (concatenate 'string
                     (subseq haystack 0 hit)
                     replacement
                     (subseq haystack (+ hit (length needle))))
        haystack)))

(defun %read-entire-file (full-path)
  (with-open-file (in full-path :direction :input :external-format :utf-8)
    (with-output-to-string (out)
      (let ((buf (make-string 4096)))
        (loop for n = (read-sequence buf in)
              while (plusp n)
              do (write-string buf out :end n))))))

(defun %run-shell-raw (root command &key (timeout-sec 30))
  "Execute COMMAND in directory ROOT via /bin/sh with bounded TIMEOUT-SEC.
   Returns (values exit-code output-string timed-out-p)."
  (let* ((tmo (max 1 (min 300 (if (numberp timeout-sec) timeout-sec 30))))
         (proc (sb-ext:run-program
                "/bin/sh"
                (list "-c" "cd \"$1\" && PYTHONDONTWRITEBYTECODE=1 exec /bin/sh -c \"$2\"" "_" root command)
                :wait nil :input nil :output :stream :error :output
                :external-format :utf-8))
         (out (make-string-output-stream))
         (timed-out nil))
    (unwind-protect
         (handler-case
             (sb-ext:with-timeout tmo
               (let ((stream (sb-ext:process-output proc))
                     (buf (make-string 4096)))
                 (loop for n = (read-sequence buf stream)
                       while (plusp n)
                       do (write-string buf out :end n)))
               (sb-ext:process-wait proc))
           (sb-ext:timeout ()
             (setf timed-out t)
             (ignore-errors (sb-ext:process-kill proc 15))
             (sleep 0.1)
             (ignore-errors (sb-ext:process-kill proc 9))
             (ignore-errors (sb-ext:process-wait proc))))
      (ignore-errors (sb-ext:process-close proc)))
    (let ((code (if timed-out -1 (or (sb-ext:process-exit-code proc) -1)))
          (text (%truncate-text (get-output-stream-string out))))
      (values code text timed-out))))

;;; ---- escape-free fenced content blocks + S-expr turn parser --------------------------

(defvar *turn-blocks* nil
  "Dynamic alist of (block-id . raw-string) extracted from ```block:ID fences in the current turn.")

(defvar *turn-unnamed-blocks* nil
  "Dynamic queue (list) of unnamed non-Lisp fenced blocks (e.g. ```python) as fallback for :block.")

(defvar *turn-truncated-blocks* nil
  "Dynamic list of block IDs whose fences were unclosed (truncated by max_tokens) in the current turn.")

(defvar *turn-trace* nil
  "Dynamic list of (tool-label . result-string) recorded during a turn's safe-eval.")

(defun %trim-ws (s)
  (string-trim '(#\Space #\Tab #\Return) s))

(defun %coder-split-lines (s)
  "Split string S into lines (stripping trailing CR), preserving empty lines."
  (let ((lines '()) (start 0) (n (length s)))
    (loop for i from 0 below n do
      (when (char= (char s i) #\Newline)
        (let ((end (if (and (> i start) (char= (char s (1- i)) #\Return)) (1- i) i)))
          (push (subseq s start end) lines))
        (setf start (1+ i))))
    (when (<= start n)
      (let ((tail (subseq s start n)))
        (when (and (plusp (length tail)) (char= (char tail (1- (length tail))) #\Return))
          (setf tail (subseq tail 0 (1- (length tail)))))
        (push tail lines)))
    (nreverse lines)))

(defun %leading-backticks (line)
  "Return (values count rest-after-backticks) if LINE starts with optional spaces + >=3 backticks."
  (let* ((n (length line))
         (i 0))
    (loop while (and (< i n) (member (char line i) '(#\Space #\Tab))) do (incf i))
    (let ((start i))
      (loop while (and (< i n) (char= (char line i) #\`)) do (incf i))
      (let ((cnt (- i start)))
        (if (>= cnt 3)
            (values cnt (subseq line i))
            (values 0 nil))))))

(defun %read-triple-quoted-string (stream)
  "Read raw content until closing triple-quote \"\"\" (no escape processing)."
  (with-output-to-string (out)
    (loop
      (let ((c (read-char stream t nil t)))
        (if (char= c #\")
            (let ((c2 (peek-char nil stream nil nil)))
              (if (and c2 (char= c2 #\"))
                  (progn
                    (read-char stream t nil t)
                    (let ((c3 (peek-char nil stream nil nil)))
                      (if (and c3 (char= c3 #\"))
                          (progn (read-char stream t nil t) (return))
                          (progn (write-char #\" out) (write-char #\" out)))))
                  (write-char #\" out)))
            (write-char c out))))))

(defun %read-coder-string (stream char)
  "Reader macro for '\"' in *CODER-READTABLE*:
   - Supports raw triple-quoted strings \"\"\"...\"\"\" (Python/heredoc style, verbatim).
   - Preserves empty string \"\".
   - In normal \"...\" strings, decodes \\n, \\t, \\r, \\\", \\\\ while preserving regex escapes like \\s."
  (declare (ignore char))
  (let ((c1 (peek-char nil stream nil nil)))
    (when (and c1 (char= c1 #\"))
      (read-char stream t nil t)
      (let ((c2 (peek-char nil stream nil nil)))
        (if (and c2 (char= c2 #\"))
            (progn
              (read-char stream t nil t)
              (return-from %read-coder-string (%read-triple-quoted-string stream)))
            (return-from %read-coder-string "")))))
  (with-output-to-string (out)
    (loop for c = (read-char stream t nil t)
          until (char= c #\")
          do (if (char= c #\\)
                 (let ((next (read-char stream t nil t)))
                   (case next
                     (#\n (write-char #\Newline out))
                     (#\r (write-char #\Return out))
                     (#\t (write-char #\Tab out))
                     (#\" (write-char #\" out))
                     (#\\ (write-char #\\ out))
                     (t   (write-char #\\ out)
                          (write-char next out))))
                 (write-char c out)))))

(defparameter *coder-readtable*
  (let ((rt (copy-readtable *ailisp-data-readtable*)))
    (set-macro-character #\" #'%read-coder-string nil rt)
    rt)
  "Readtable for parsing coder S-expressions: inherits *AILISP-DATA-READTABLE* plus LLM-friendly
   string escapes (\\n/\\t/\\r decoded; regex escapes like \\s preserved).")

(defun %first-token (s)
  (let* ((t1 (%trim-ws s))
         (sp (position-if (lambda (c) (member c '(#\Space #\Tab))) t1)))
    (if sp (subseq t1 0 sp) t1)))

(defun %parse-block-header (after)
  "Parse a fenced block header line after the leading backticks.
   Strict mode accepts `block:ID`. With :LOOSE-FENCES compat enabled, also accepts
   `block: ID`, `block:ID lang`, `block ID`, `lang block:ID`, and `lang:ID`."
  (let ((info (%trim-ws after)))
    (cond
      ((zerop (length info)) nil)
      ((and (>= (length info) 6) (string-equal info "block:" :end1 6))
       (let ((id (if (%compat-p :loose-fences)
                     (%first-token (subseq info 6))
                     (%trim-ws (subseq info 6)))))
         (and (plusp (length id)) (not (find #\Space id)) id)))
      ((not (%compat-p :loose-fences)) nil)
      ((and (>= (length info) 6)
            (string-equal info "block" :end1 5)
            (member (char info 5) '(#\Space #\Tab)))
       (let ((id (%first-token (subseq info 6))))
         (and (plusp (length id)) id)))
      ((search "block:" info :test #'char-equal)
       (let* ((pos (search "block:" info :test #'char-equal))
              (id (%first-token (subseq info (+ pos 6)))))
         (and (plusp (length id)) id)))
      (t
       (let ((colon (position #\: info)))
         (when (and colon (plusp colon) (< (1+ colon) (length info)))
           (let ((prefix (subseq info 0 colon))
                 (id (%first-token (subseq info (1+ colon)))))
             (when (and (plusp (length id))
                        (every (lambda (c) (or (alphanumericp c) (member c '(#\_ #\- #\+)))) prefix))
               id))))))))

(defparameter *sexpr-fence-langs*
  '("" "lisp" "cl" "common-lisp" "commonlisp" "ailisp" "scheme" "sexpr" "sexp" "s-expr"
    "clojure" "elisp" "emacs-lisp" "racket" "sbcl")
  "Fence languages that hold S-expression tool calls rather than raw file content.")

(defun %looks-like-tool-sexpr-p (body)
  (let ((trimmed (string-trim '(#\Space #\Tab #\Newline #\Return) body)))
    (and (plusp (length trimmed))
         (char= (char trimmed 0) #\())))

(defun %extract-blocks (raw)
  "Extract raw fenced blocks (` ```block:ID `, ` ```block ID `, ` ```python:ID `, etc.)
   plus unnamed non-Lisp code fences (e.g. ` ```python `) as positional fallbacks.
   Returns (values remaining-text blocks-alist truncated-ids unnamed-blocks)."
  (let ((lines (%coder-split-lines (%strip-think (or raw ""))))
        (rest-lines '())
        (blocks '())
        (unnamed '())
        (truncated '())
        (in-block nil)
        (in-unnamed nil)
        (fence-len 0)
        (block-id nil)
        (buf '()))
    (dolist (line lines)
      (multiple-value-bind (bt after) (%leading-backticks line)
        (cond
          (in-block
           (if (and (>= bt fence-len) (string= (%trim-ws after) ""))
               (progn
                 (let ((body (format nil "~{~A~%~}" (nreverse buf))))
                   (cond
                     ((not in-unnamed)
                      (push (cons block-id body) blocks))
                     ;; Guard: never swallow an S-expr tool call wrapped in an unusual fence tag
                     ((and (not (member block-id '("skill" "il") :test #'string-equal))
                           (%looks-like-tool-sexpr-p body))
                      (push body rest-lines))
                     (t
                      (push body unnamed))))
                 (setf in-block nil in-unnamed nil fence-len 0 block-id nil buf nil))
               (push line buf)))
          ((>= bt 3)
           (let* ((id (%parse-block-header after))
                  (lang (string-downcase (%trim-ws after))))
             (cond
               (id
                (setf in-block t in-unnamed nil fence-len bt block-id id buf nil))
               ((and (%compat-p :loose-fences)
                     (plusp (length lang))
                     (not (member lang *sexpr-fence-langs* :test #'string=))
                     (every (lambda (c) (or (alphanumericp c) (member c '(#\_ #\- #\+ #\.)))) lang))
                (setf in-block t in-unnamed t fence-len bt block-id lang buf nil))
               (t (push line rest-lines)))))
          (t
           (push line rest-lines)))))
    ;; Reject an unclosed block so max_tokens truncation never writes a corrupted half-file
    (when in-block
      (push block-id truncated))
    (values (format nil "~{~A~%~}" (nreverse rest-lines))
            (nreverse blocks)
            (nreverse truncated)
            (nreverse unnamed))))

(defun %strip-nonblock-fences (s)
  "Remove markdown code-fence marker lines (```lisp, ```, etc.) so S-expr scanning sees the forms."
  (let ((out '()))
    (dolist (line (%coder-split-lines s))
      (multiple-value-bind (bt after) (%leading-backticks line)
        (declare (ignore after))
        (unless (>= bt 3)
          (push line out))))
    (format nil "~{~A~%~}" (nreverse out))))

(defun %triple-quote-at-p (s i n)
  (and (<= (+ i 3) n)
       (char= (char s i) #\")
       (char= (char s (+ i 1)) #\")
       (char= (char s (+ i 2)) #\")))

(defun %scan-top-sexpr-strings (s)
  "Scan top-level balanced (...) substrings from S, skipping prose, strings (both \"...\"
   and raw \"\"\"...\"\"\"), and ; comments. Returns (values substrings unbalanced-error-or-nil)."
  (let ((n (length s)) (pos 0) (chunks '()))
    (loop
      (let ((start nil))
        ;; Find next '(' outside comments/strings
        (loop while (< pos n) do
          (let ((c (char s pos)))
            (cond
              ((char= c #\;)
               (loop while (and (< pos n) (char/= (char s pos) #\Newline)) do (incf pos)))
              ((%triple-quote-at-p s pos n)
               (incf pos 3)
               (loop while (< pos n) do
                 (if (%triple-quote-at-p s pos n)
                     (progn (incf pos 3) (return))
                     (incf pos))))
              ((char= c #\")
               (incf pos)
               (loop while (< pos n) do
                 (let ((sc (char s pos)))
                   (cond ((char= sc #\\) (incf pos 2))
                         ((char= sc #\") (incf pos) (return))
                         (t (incf pos))))))
              ((char= c #\()
               (setf start pos)
               (return))
              (t (incf pos)))))
        (unless start (return (values (nreverse chunks) nil)))
        ;; Scan balanced form from START
        (let ((depth 0) (in-str nil) (in-triple nil) (i start) (closed nil))
          (loop while (< i n) do
            (let ((c (char s i)))
              (cond
                (in-triple
                 (if (%triple-quote-at-p s i n)
                     (progn (setf in-triple nil) (incf i 2))
                     nil))
                (in-str (cond ((char= c #\\) (incf i))
                              ((char= c #\") (setf in-str nil))))
                ((%triple-quote-at-p s i n)
                 (setf in-triple t)
                 (incf i 2))
                ((char= c #\") (setf in-str t))
                ((char= c #\;)
                 (loop while (and (< i n) (char/= (char s i) #\Newline)) do (incf i))
                 (decf i))
                ((char= c #\() (incf depth))
                ((char= c #\))
                 (decf depth)
                 (when (zerop depth)
                   (setf closed i)
                   (return)))))
            (incf i))
          (if closed
              (progn
                (push (subseq s start (1+ closed)) chunks)
                (setf pos (1+ closed)))
              (return (values (nreverse chunks)
                              (if (or in-str in-triple)
                                  "unterminated string literal in S-expression (use :block \"id\" with ```block:id fences for multi-line code)"
                                  "unbalanced parentheses in S-expression")))))))))

(defparameter *coder-control-ops*
  '("DONE" "CALL" "PROGN" "LET" "LET*" "IF" "WHEN" "UNLESS" "COND" "LIST" "MAPCAR"))

(defun %action-form-p (form allowed-names)
  (and (consp form)
       (symbolp (car form))
       (or (member (symbol-name (car form)) *coder-control-ops* :test #'string-equal)
           (member (symbol-name (car form)) allowed-names :test #'string-equal))))

(defun %parse-coder-turn (raw &key (read-package (find-package :ailisp)) allowed-names)
  "Parse a coder model reply RAW into (values forms blocks error-or-nil truncated-ids unnamed-blocks).
   Extracts ```block:id raw blocks first, then parses S-expression forms."
  (multiple-value-bind (rest blocks truncated unnamed) (%extract-blocks raw)
    (let ((cleaned (%strip-nonblock-fences rest)))
      (multiple-value-bind (chunks scan-err) (%scan-top-sexpr-strings cleaned)
        (let ((all-forms '())
              (read-err nil))
          (dolist (ch chunks)
            (let ((*read-eval* nil)
                  (*readtable* (if (%compat-p :string-escapes)
                                   *coder-readtable*
                                   *ailisp-data-readtable*))
                  (*package* (if (packagep read-package)
                                 read-package
                                 (find-package read-package))))
              (handler-case
                  (push (read-from-string ch) all-forms)
                (error (e)
                  (unless read-err (setf read-err (princ-to-string e)))))))
          (setf all-forms (nreverse all-forms))
          (let ((action-forms (if allowed-names
                                  (remove-if-not (lambda (f) (%action-form-p f allowed-names)) all-forms)
                                  all-forms)))
            (cond
              (action-forms (values action-forms blocks nil truncated unnamed))
              (all-forms    (values all-forms blocks nil truncated unnamed))
              (scan-err     (values nil blocks scan-err truncated unnamed))
              (read-err     (values nil blocks read-err truncated unnamed))
              (t            (values nil blocks "no S-expression tool call found" truncated unnamed)))))))))

;;; ---- EDA coding toolset (workspace sandbox + KB + SKILL) -----------------------------

(defun %resolve-block (id)
  (let ((cell (assoc id *turn-blocks* :test #'string=)))
    (cond
      (cell (values (cdr cell) nil))
      ((member id *turn-truncated-blocks* :test #'string=)
       (values nil (format nil "error: block ~S was TRUNCATED (missing closing ``` fence; output hit max_tokens). File NOT written. Write ONE concise file per turn!"
                           id)))
      ((and (%compat-p :loose-fences)
            (consp *turn-unnamed-blocks*) (cdr *turn-unnamed-blocks*))
       (values (pop (cdr *turn-unnamed-blocks*)) nil))
      (t (values nil (format nil "error: unknown block ~S (available: ~{~S~^, ~}). Include the ```block:~A ... ``` fence in the SAME message right after the S-expression!"
                             id (mapcar #'car *turn-blocks*) id))))))

(defun %resolve-content-arg (args)
  "Accept either (\"string\") or (:block \"id\"). Returns (values content error-or-nil)."
  (cond
    ((and (= (length args) 1) (stringp (first args)))
     (values (first args) nil))
    ((and (= (length args) 2) (eq (first args) :block) (stringp (second args)))
     (%resolve-block (second args)))
    (t (values nil "error: expected CONTENT string or :block \"id\""))))

(defun %resolve-edit-block (kw v)
  "Resolve :old-block / :new-block value V against *TURN-BLOCKS*, giving a crisp hint if
   :PROMPT-HINTS compat is on and the model passed literal code text instead of a short ID."
  (multiple-value-bind (txt e) (%resolve-block v)
    (if (null e)
        (values txt nil)
        (if (and (%compat-p :prompt-hints)
                 (stringp v) (or (find #\Space v) (find #\Newline v) (> (length v) 40)))
            (values nil (format nil "error: ~(~A~) expects a SHORT block ID like \"o1\" paired with a ```block:o1 ... ``` fence in the same reply." kw))
            (values nil e)))))

(defun %resolve-edit-args (args)
  "Accept (old new) OR (:old-block \"a\" :new-block \"b\") OR mixed plist (:old ... :new ...)."
  (cond
    ((and (= (length args) 2) (stringp (first args)) (stringp (second args)))
     (values (first args) (second args) nil))
    ((and (evenp (length args)) (keywordp (first args)))
     (let ((old nil) (new nil) (err nil))
       (loop for (k v) on args by #'cddr do
         (case k
           (:old       (setf old v))
           (:new       (setf new v))
           (:old-block (multiple-value-bind (txt e) (%resolve-edit-block :old-block v)
                         (if e (setf err e) (setf old txt))))
           (:new-block (multiple-value-bind (txt e) (%resolve-edit-block :new-block v)
                         (if e (setf err e) (setf new txt))))
           (otherwise  (setf err (format nil "error: unknown edit_file keyword ~S" k)))))
       (cond
         (err (values nil nil err))
         ((not (and (stringp old) (stringp new)))
          (values nil nil "error: edit_file needs both old and new text"))
         (t (values old new nil)))))
    (t (values nil nil "error: edit_file expects (path old new) or (path :old-block \"o1\" :new-block \"n1\")"))))

(defun %resolve-skill-source (root arg1 arg2)
  "Accept (\"src\") or (:block \"id\") or (:file \"path.il\"). Returns (values src err)."
  (cond
    ((and (stringp arg1) (null arg2)) (values arg1 nil))
    ((and (eq arg1 :block) (stringp arg2)) (%resolve-block arg2))
    ((and (eq arg1 :file) (stringp arg2))
     (multiple-value-bind (full err) (%ws-resolve root arg2)
       (cond
         (err (values nil err))
         ((not (probe-file full)) (values nil (format nil "error: file not found: ~A" arg2)))
         (t (handler-case (values (%read-entire-file full) nil)
              (error (e) (values nil (format nil "error reading ~A: ~A" arg2 e))))))))
    (t (values nil "error: expected SKILL source string, :block \"id\", or :file \"path.il\""))))

(defun %record-tool (label result)
  (when *turn-trace*
    (push (cons label result) (cdr *turn-trace*)))
  result)

(defun %confirm-action (confirm kind summary)
  (cond
    ((null confirm) t)
    ((functionp confirm) (funcall confirm kind summary))
    (t (format *query-io* "~&[confirm ~(~A~)] ~A~%Allow? (y/n): " kind summary)
       (force-output *query-io*)
       (let ((ans (string-trim '(#\Space #\Tab #\Newline #\Return)
                               (or (read-line *query-io* nil "") ""))))
         (and (plusp (length ans)) (member (char-downcase (char ans 0)) '(#\y #\1)))))))

(defun coder-tools (workspace &key (readonly nil) (confirm nil) (kb t) (skill t)
                                   (package (find-package :ailisp)))
  "Build the EDA coding TOOL list scoped strictly to WORKSPACE.
   READONLY=T exposes inspection + KB + SKILL lint (for Phase 1 contract negotiation).
   READONLY=NIL adds write_file, edit_file, run_shell, and skill_run (for Phase 2 execution)."
  (let ((root (%ws-root workspace))
        (tools '()))
    (flet ((add (name doc fn)
             (push (make-tool :name (intern name package) :doc doc :fn fn) tools)))
      ;; 1. Workspace inspection
      (add "LIST_FILES"
           "List files in workspace (or optional subdir). Usage: (list_files) or (list_files \"src\")"
           (lambda (&optional (subdir ""))
             (multiple-value-bind (dir err) (%ws-resolve root (or subdir "") :allow-root t)
               (let ((res (if err
                              err
                              (multiple-value-bind (files trunc) (%walk-workspace-files root dir 200)
                                (if files
                                    (format nil "~{~A~%~}~@[... (truncated at 200 files)~]" files trunc)
                                    "(empty workspace)")))))
                 (%record-tool (format nil "list_files(~S)" (or subdir "")) res)))))
      (add "READ_FILE"
           "Read a workspace file with line numbers. Usage: (read_file \"path\" [start-line end-line])"
           (lambda (path &optional (start-line 1) end-line)
             (multiple-value-bind (full err) (%ws-resolve root path)
               (let ((res (or err (%read-file-lines full :start-line start-line :end-line end-line))))
                 (%record-tool (format nil "read_file(~S)" path) res)))))
      (add "GREP_FILES"
           "Search text across workspace files. Usage: (grep_files \"pattern\" [subdir])"
           (lambda (pattern &optional (subdir ""))
             (let ((res (%grep-workspace root subdir pattern)))
               (%record-tool (format nil "grep_files(~S)" pattern) res))))
      ;; 2. hiai-core EDA knowledge base
      (when kb
        (add "KB_SEARCH"
             "Search hiai-core knowledge base for EDA/SKILL/project docs. Usage: (kb_search \"query\" [k])"
             (lambda (query &optional (k 3))
               (let ((res (handler-case
                              (let ((hits (kb-search query :k (if (integerp k) k 3))))
                                (if hits
                                    (format nil "~{~A~%~}"
                                            (mapcar (lambda (h)
                                                      (let* ((body (or (%mget h :body) ""))
                                                             (short (if (> (length body) 600)
                                                                        (concatenate 'string (subseq body 0 600) "...")
                                                                        body)))
                                                        (format nil "[~A | ~A]~%~A"
                                                                (%mget h :id) (%mget h :source) short)))
                                                    hits))
                                    "(no kb hits)"))
                            (error (e) (format nil "(kb unavailable: ~A)" (princ-to-string e))))))
                 (%record-tool (format nil "kb_search(~S)" query) res)))))
      ;; 3. Cadence SKILL sandbox
      (when skill
        (add "SKILL_LINT"
             "Lint Cadence SKILL code. Usage: (skill_lint \"(defun ...)\") or (skill_lint :block \"id\") or (skill_lint :file \"a.il\")"
             (lambda (arg1 &optional arg2)
               (multiple-value-bind (src err) (%resolve-skill-source root arg1 arg2)
                 (let ((res (or err (or (skill-lint src) "ok"))))
                   (%record-tool "skill_lint" res)))))
        (unless readonly
          (add "SKILL_RUN"
               "Run Cadence SKILL code in sandbox. Usage: (skill_run \"(defun ...)\" \"(proc arg)\") or (skill_run :file \"a.il\" \"(proc arg)\") or (skill_run :block \"id\" \"(proc arg)\")"
               (lambda (arg1 arg2 &optional arg3)
                 (multiple-value-bind (src call-spec err)
                     (if (keywordp arg1)
                         (multiple-value-bind (s e) (%resolve-skill-source root arg1 arg2)
                           (values s arg3 e))
                         (values arg1 arg2 nil))
                   (let ((res (cond
                                (err err)
                                ((null call-spec) "error: skill_run requires a call expression like \"(myProc 5)\"")
                                (t (handler-case
                                       (let ((call-form (if (stringp call-spec)
                                                            (first (skill-read-all call-spec))
                                                            call-spec)))
                                         (format nil "~S" (skill-run src :call call-form)))
                                     (error (e) (format nil "error: ~A" (princ-to-string e))))))))
                     (%record-tool "skill_run" res)))))))
      ;; 4. Workspace mutation & shell verification (Phase 2 only)
      (unless readonly
        (add "WRITE_FILE"
             "Create/overwrite a workspace file. Usage: (write_file \"path\" :block \"id\") with a ```block:id fence, or (write_file \"path\" \"text\")"
             (lambda (path &rest args)
               (multiple-value-bind (full perr) (%ws-resolve root path)
                 (let ((res (cond
                              (perr perr)
                              (t (multiple-value-bind (content cerr) (%resolve-content-arg args)
                                   (cond
                                     (cerr cerr)
                                     ((not (%confirm-action confirm :write
                                                            (format nil "write ~A (~D chars)" path (length content))))
                                      "denied by user")
                                     (t (handler-case
                                            (progn
                                              (ensure-directories-exist full)
                                              (with-open-file (out full :direction :output
                                                                        :if-exists :supersede
                                                                        :external-format :utf-8)
                                                (write-string content out))
                                              (format nil "ok: wrote ~D chars to ~A" (length content) path))
                                          (error (e) (format nil "error writing ~A: ~A" path (princ-to-string e)))))))))))
                   (%record-tool (format nil "write_file(~S)" path) res)))))
        (add "EDIT_FILE"
             "Replace one exact occurrence in a workspace file. Usage: (edit_file \"path\" :old-block \"o1\" :new-block \"n1\") where \"o1\"/\"n1\" are SHORT IDs matching ```block:o1 and ```block:n1 fences in the same reply."
             (lambda (path &rest args)
               (multiple-value-bind (full perr) (%ws-resolve root path)
                 (let ((res (cond
                              (perr perr)
                              ((not (probe-file full)) (format nil "error: file not found: ~A" path))
                              (t (multiple-value-bind (old new aerr) (%resolve-edit-args args)
                                   (if aerr
                                       aerr
                                       (handler-case
                                           (let* ((orig (%read-entire-file full))
                                                  (hits (%count-occurrences old orig))
                                                  (old-eff old)
                                                  (new-eff new))
                                             (when (and (zerop hits)
                                                        (plusp (length old))
                                                        (char= (char old (1- (length old))) #\Newline))
                                               (let* ((o2 (subseq old 0 (1- (length old))))
                                                      (n2 (if (and (plusp (length new))
                                                                   (char= (char new (1- (length new))) #\Newline))
                                                              (subseq new 0 (1- (length new)))
                                                              new))
                                                      (h2 (%count-occurrences o2 orig)))
                                                 (when (= h2 1)
                                                   (setf old-eff o2 new-eff n2 hits h2))))
                                             (cond
                                               ((zerop hits)
                                                (format nil "error: old text not found in ~A" path))
                                               ((> hits 1)
                                                (format nil "error: old text matched ~D times in ~A; include more context" hits path))
                                               ((not (%confirm-action confirm :edit
                                                                      (format nil "edit ~A (~D -> ~D chars)"
                                                                              path (length old-eff) (length new-eff))))
                                                "denied by user")
                                               (t (let ((updated (%replace-once old-eff new-eff orig)))
                                                    (with-open-file (out full :direction :output
                                                                              :if-exists :supersede
                                                                              :external-format :utf-8)
                                                      (write-string updated out))
                                                    (format nil "ok: edited ~A (1 replacement)" path)))))
                                         (error (e) (format nil "error editing ~A: ~A" path (princ-to-string e))))))))))
                   (%record-tool (format nil "edit_file(~S)" path) res)))))
        (add "RUN_SHELL"
             "Run a shell command inside workspace with timeout (default 30s). Usage: (run_shell \"python3 -m unittest -v\" [timeout-sec])"
             (lambda (command &optional (timeout-sec 30))
               (let ((res (cond
                            ((not (stringp command)) "error: command must be a string")
                            ((not (%confirm-action confirm :shell command)) "denied by user")
                            (t (multiple-value-bind (code out timed-out)
                                   (%run-shell-raw root command :timeout-sec timeout-sec)
                                 (if timed-out
                                     (format nil "TIMEOUT after ~As~%~A" timeout-sec out)
                                     (format nil "EXIT ~D~%~A" code out)))))))
                 (%record-tool (format nil "run_shell(~S)" command) res))))))
    (nreverse tools)))

;;; ---- Delivery Contract schema, serialization, formatting -----------------------------

(defparameter *contract-schema*
  '(%map
    :title        string
    :goal         string
    :language     string
    :inputs       (string)
    :outputs      (string)
    :deliverables (string)
    :acceptance   (string)
    :constraints  (string))
  "Strict schema for a signed Phase-1 -> Phase-2 Delivery Contract.")

(defun validate-contract (contract)
  "Validate CONTRACT against *CONTRACT-SCHEMA* plus non-empty deliverables/acceptance."
  (multiple-value-bind (ok reason field) (validate *contract-schema* contract)
    (cond
      ((not ok) (values nil reason field))
      ((null (%mget contract :deliverables))
       (values nil :empty-deliverables :deliverables))
      ((null (%mget contract :acceptance))
       (values nil :empty-acceptance :acceptance))
      (t (values t nil nil)))))

(defun format-contract (contract)
  "Render a Contract %map into a readable multi-section summary."
  (with-output-to-string (s)
    (format s "============================================================~%")
    (format s "  交付合同 / DELIVERY CONTRACT: ~A~%" (%mget contract :title))
    (format s "============================================================~%")
    (format s "目标 (Goal):~%  ~A~%~%" (%mget contract :goal))
    (format s "目标语言 (Language): ~A~%~%" (%mget contract :language))
    (format s "输入规范 (Inputs):~%~{  - ~A~%~}~%" (%mget contract :inputs))
    (format s "输出规范 (Outputs):~%~{  - ~A~%~}~%" (%mget contract :outputs))
    (format s "交付文件 (Deliverables):~%~{  - ~A~%~}~%" (%mget contract :deliverables))
    (format s "验收命令 (Acceptance Commands):~%~{  $ ~A~%~}~%" (%mget contract :acceptance))
    (format s "边界约束 (Constraints):~%~{  - ~A~%~}" (%mget contract :constraints))
    (format s "============================================================")))

(defun save-contract (contract path)
  "Persist CONTRACT as a readable homoiconic S-expression data file at PATH."
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
    (let ((*print-pretty* t) (*print-case* :downcase) (*package* (find-package :ailisp)))
      (format out ";;;; ailisp signed delivery contract~%")
      (write contract :stream out :readably nil :escape t)
      (terpri out)))
  path)

(defun load-contract (path)
  "Load and validate a Delivery Contract from PATH. Signals error if invalid."
  (let* ((*read-eval* nil)
         (*readtable* *ailisp-data-readtable*)
         (*package* (find-package :ailisp))
         (form (with-open-file (in path :direction :input :external-format :utf-8)
                 (read in nil nil))))
    (multiple-value-bind (ok reason field) (validate-contract form)
      (unless ok
        (error "invalid contract in ~A: ~A (~A)" path reason field))
      form)))

(defun %extract-contract-json (text)
  "Extract and validate a ```contract ... ``` (or ```json ... ```) block from TEXT.
   Returns (values contract ok reason)."
  (let* ((clean (%strip-think (or text "")))
         (lines (%coder-split-lines clean))
         (in-fence nil) (fence-len 0) (buf nil) (cands '()))
    (dolist (line lines)
      (multiple-value-bind (bt after) (%leading-backticks line)
        (cond
          (in-fence
           (if (and (>= bt fence-len) (string= (%trim-ws after) ""))
               (progn (push (format nil "~{~A~%~}" (nreverse buf)) cands)
                      (setf in-fence nil fence-len 0 buf nil))
               (push line buf)))
          ((and (>= bt 3)
                (member (string-downcase (%trim-ws after)) '("contract" "json") :test #'string=))
           (setf in-fence t fence-len bt buf nil)))))
    (dolist (cand (nreverse cands))
      (let ((decoded (ignore-errors (%kw-keys (json-decode cand)))))
        (when decoded
          (multiple-value-bind (ok reason) (validate-contract decoded)
            (when ok (return-from %extract-contract-json (values decoded t nil)))
            (return-from %extract-contract-json (values nil nil reason))))))
    (values nil nil :no-contract)))

;;; ---- Phase 1: Contract Negotiation ---------------------------------------------------

(defparameter *negotiate-system-prompt*
  "你是资深 EDA 软件架构师，当前处于【阶段 1：合同签订 (Contract Negotiation)】。
你的目标是和用户对齐需求，在进入实现阶段前签下一份清晰、可验证的【交付合同】。

只读探查工具（如需调用，回复里直接输出对应 S-expression，拿到观察结果后再回答用户）：
  (list_files) / (list_files \"subdir\")
  (read_file \"path\" [start end])
  (grep_files \"pattern\" [subdir])
  (kb_search \"query\" [k])
  (skill_lint :file \"path.il\")

工作方式：
1. 聚焦 2~5 个最关键的 EDA / 工程边界问题向用户确认（文件格式、引脚顺序、单位精度、边界条件、目标语言与验收命令）。
2. 本阶段只产出规格讨论与合同草案，把正式编码留到签字后的阶段 2。
3. 当需求明确（或用户要求起草合同）时，简明总结要点，并在末尾附上严格包含以下 8 个字段的 ```contract JSON 代码块：
   - title (string): 任务标题
   - goal (string): 核心目标
   - language (string): 目标语言，如 \"python\"、\"skill\"、\"lisp\" 或 \"python+skill\"
   - inputs (string[]): 输入格式、单位、示例约定
   - outputs (string[]): 输出格式、数值/结构语义
   - deliverables (string[]): 必须交付的相对文件路径列表（含实现文件与测试文件）
   - acceptance (string[]): 可直接在工作目录执行且退出码为 0 的 Shell 验收命令列表
   - constraints (string[]): 必须遵守的约束与边界条件")

(defun draft-contract (request &key workspace history (model *model*))
  "Synthesize a strictly schema-validated Delivery Contract %map from REQUEST and optional
   negotiation HISTORY using ailisp's typed `ai` layer (pillar 3). Works offline with mock models."
  (let* ((ws-summary (when workspace
                       (let* ((root (%ws-root workspace))
                              (files (%walk-workspace-files root root 50)))
                         (if files
                             (format nil "Workspace existing files:~%~{  - ~A~%~}" files)
                             "Workspace is currently empty."))))
         (prompt (format nil "~@[~A~%~%~]基于以上对话和需求，生成最终的【交付合同】JSON。~%~
                              要求：~%~
                              1. deliverables 必须列出所有要生成的相对文件路径（至少包含实现文件和测试文件）。~%~
                              2. acceptance 必须是可在工作目录中直接运行的 Shell 验收命令（如 \"python3 -m unittest test_xxx.py -v\"），退出码 0 才算通过。~%~
                              3. 所有细节（格式、单位、边界条件、约束）要具体、无歧义。~%~
                              ~@[当前需求补充：~A~]"
                         ws-summary request)))
    (let ((contract (ai prompt
                        :model model
                        :history history
                        :system "You are an EDA software architect producing a strict JSON Delivery Contract. Output ONLY valid JSON matching the exact schema."
                        :into *contract-schema*
                        :format :json
                        :params '(:temp 0 :max-tokens 2048)
                        :max-retries 3)))
      (multiple-value-bind (ok reason field) (validate-contract contract)
        (unless ok
          (error 'ai-error :reason (or reason field :invalid-contract)))
        contract))))

(defun %sign-command-p (line)
  (let ((low (string-downcase (%trim-ws line))))
    (member low '("/sign" "/approve" "签字" "同意" "确认签字" "签署") :test #'string=)))

(defun %quit-command-p (line)
  (let ((low (string-downcase (%trim-ws line))))
    (member low '("/quit" "/exit" "退出") :test #'string=)))

(defun %draft-command-p (line)
  (let ((low (string-downcase (%trim-ws line))))
    (member low '("/draft" "出合同" "起草合同") :test #'string=)))

(defun %show-command-p (line)
  (let ((low (string-downcase (%trim-ws line))))
    (member low '("/show" "看合同") :test #'string=)))

(defun %run-readonly-turn (tools user-text history &key (model *model*) (max-tool-hops 4) (out *standard-output*) (verbose t))
  "Send USER-TEXT to the Phase-1 architect, transparently executing up to MAX-TOOL-HOPS
   read-only tool calls before returning (values final-reply updated-history)."
  (let* ((pkg (find-package :ailisp))
         (names (mapcar #'tool-name tools))
         (name-strs (mapcar #'symbol-name names))
         (env (mapcar (lambda (tt) (cons (tool-name tt) (tool-fn tt))) tools))
         (hist (copy-list history))
         (cur-prompt user-text))
    (dotimes (hop (1+ max-tool-hops))
      (let* ((raw (llm cur-prompt :model model :history hist
                       :system *negotiate-system-prompt*
                       :params '(:temp 0.2 :max-tokens 2048)))
             (clean (string-trim '(#\Space #\Newline #\Tab #\Return) (%strip-think (or raw "")))))
        ;; Only treat the reply as a tool hop if it looks purely like a read-only S-expr call
        ;; (starts with '(' and has no ```contract block) and we still have hops left.
        (if (and (< hop max-tool-hops)
                 (plusp (length clean))
                 (char= (char clean 0) #\()
                 (not (search "```contract" clean :test #'char-equal)))
            (multiple-value-bind (forms blocks perr)
                (%parse-coder-turn clean :read-package pkg :allowed-names name-strs)
              (if (and forms (null perr))
                  (let* ((*turn-blocks* blocks)
                         (*turn-trace* (list :trace)))
                    (dolist (f forms)
                      (let ((call-form (if (and (consp f) (sym= (car f) "CALL"))
                                           (if (consp (second f)) (second f) (cdr f))
                                           f)))
                        (multiple-value-bind (status detail msg)
                            (safe-eval call-form :tools names :env env)
                          (unless (eq status :ok)
                            (push (cons (format nil "~S" call-form)
                                        (format nil "~(~A~): ~S~@[ (~A)~]" status detail msg))
                                  (cdr *turn-trace*))))))
                    (let* ((obs-list (nreverse (cdr *turn-trace*)))
                           (obs-text (format nil "Tool observations:~%~{~A => ~A~%~}~%Now continue answering the user."
                                             (loop for (k . v) in obs-list append (list k v)))))
                      (when verbose
                        (dolist (pair obs-list)
                          (format out "~&  [inspect] ~A~%" (car pair))))
                      (setf hist (append hist (list (cons :user cur-prompt)
                                                    (cons :assistant clean))))
                      (setf cur-prompt obs-text)))
                  (return-from %run-readonly-turn
                    (values clean (append hist (list (cons :user cur-prompt)
                                                     (cons :assistant clean)))))))
            (return-from %run-readonly-turn
              (values clean (append hist (list (cons :user cur-prompt)
                                               (cons :assistant clean))))))))))

(defun negotiate-contract (workspace &key initial-request (model *model*)
                                          (in *standard-input*) (out *standard-output*)
                                          (max-tool-hops 4) (verbose t))
  "Phase 1 interactive loop: converse with the user to clarify EDA specs and produce a signed
   Delivery Contract saved to <workspace>/.ailisp-contract.lisp.
   Commands: /draft (generate contract), /show (print draft), /sign (lock & start Phase 2), /quit.
   Returns (values contract status) where status is :signed or :cancelled."
  (let* ((root (%ws-root workspace))
         (tools (coder-tools root :readonly t :kb t :skill t))
         (history nil)
         (draft nil)
         (pending initial-request))
    (format out "~&~%=== 阶段 1：合同签订 (Contract Negotiation) ===~%")
    (format out "工作目录: ~A~%" root)
    (format out "命令: /draft 起草合同 | /show 查看草案 | /sign 签字并开始执行 | /quit 退出~%~%")
    (loop
      (let ((line (if pending
                      (prog1 pending
                        (format out "~&你> ~A~%" pending)
                        (setf pending nil))
                      (progn
                        (format out "~&你> ")
                        (force-output out)
                        (let ((s (read-line in nil :eof)))
                          (when (eq s :eof)
                            (return (values nil :cancelled)))
                          s)))))
        (let ((trimmed (%trim-ws line)))
          (cond
            ((string= trimmed "") nil)
            ((%quit-command-p trimmed)
             (format out "~&[已取消，未修改工作目录]~%")
             (return (values nil :cancelled)))
            ((%show-command-p trimmed)
             (if draft
                 (format out "~&~A~%" (format-contract draft))
                 (format out "~&[当前尚无合同草案，输入 /draft 可立即起草]~%")))
            ((%draft-command-p trimmed)
             (format out "~&[正在根据当前对话起草交付合同...]~%")
             (force-output out)
             (setf draft (draft-contract nil :workspace root :history history :model model))
             (format out "~&~A~%~%输入修改意见继续讨论，或输入 /sign 签字开始执行。~%"
                     (format-contract draft)))
            ((%sign-command-p trimmed)
             (unless draft
               (format out "~&[尚无草案，先为您起草最终合同...]~%")
               (force-output out)
               (setf draft (draft-contract nil :workspace root :history history :model model))
               (format out "~&~A~%" (format-contract draft)))
             (let ((cpath (concatenate 'string root ".ailisp-contract.lisp")))
               (save-contract draft cpath)
               (format out "~&[合同已签署并保存至 ~A，进入阶段 2：履约执行]~%~%" cpath)
               (return (values draft :signed))))
            (t
             (multiple-value-bind (reply new-hist)
                 (%run-readonly-turn tools trimmed history :model model
                                     :max-tool-hops max-tool-hops :out out :verbose verbose)
               (setf history new-hist)
               (format out "~&架构师> ~A~%~%" reply)
               (multiple-value-bind (c ok) (%extract-contract-json reply)
                 (when ok
                   (setf draft c)
                   (format out "~&[已识别有效合同草案 — 输入 /show 查看，继续提修改意见，或输入 /sign 签字执行]~%~%")))))))))))

;;; ---- Phase 2: Contract Verification Gate & Autonomous Execution ----------------------

(defun %ends-with-p (suffix str)
  (and (>= (length str) (length suffix))
       (string-equal suffix str :start2 (- (length str) (length suffix)))))

(defun verify-contract (contract workspace &key (timeout-sec 60))
  "Hard symbolic verification of CONTRACT inside WORKSPACE:
   1. Every file in :deliverables exists inside WORKSPACE.
   2. Any .il deliverable passes SKILL-LINT.
   3. Every command in :acceptance exits with code 0 within TIMEOUT-SEC.
   Returns (values passed-p report-string)."
  (let* ((root (%ws-root workspace))
         (deliverables (%mget contract :deliverables))
         (acceptance (%mget contract :acceptance))
         (ok t)
         (lines '()))
    ;; 1. Deliverables existence
    (dolist (rel deliverables)
      (multiple-value-bind (full err) (%ws-resolve root rel)
        (cond
          (err
           (setf ok nil)
           (push (format nil "[FAIL] deliverable ~A: ~A" rel err) lines))
          ((not (probe-file full))
           (setf ok nil)
           (push (format nil "[FAIL] missing deliverable: ~A" rel) lines))
          (t
           (push (format nil "[PASS] deliverable exists: ~A" rel) lines)
           ;; 2. Auto-lint Cadence SKILL .il deliverables
           (when (%ends-with-p ".il" rel)
             (let ((lint (skill-lint (%read-entire-file full))))
               (if lint
                   (progn (setf ok nil)
                          (push (format nil "[FAIL] skill-lint ~A: ~A" rel lint) lines))
                   (push (format nil "[PASS] skill-lint ~A: ok" rel) lines))))))))
    ;; 3. Executable acceptance commands
    (dolist (cmd acceptance)
      (multiple-value-bind (code out timed-out)
          (%run-shell-raw root cmd :timeout-sec timeout-sec)
        (cond
          (timed-out
           (setf ok nil)
           (push (format nil "[FAIL] acceptance timed out (~As): ~A~%~A" timeout-sec cmd out) lines))
          ((not (zerop code))
           (setf ok nil)
           (push (format nil "[FAIL] acceptance exit=~D: ~A~%~A" code cmd out) lines))
          (t
           (push (format nil "[PASS] acceptance exit=0: ~A~@[~%~A~]"
                         cmd (and (plusp (length (%trim-ws out))) out))
                 lines)))))
    (values ok (format nil "~{~A~%~}" (nreverse lines)))))

(defun %coder-system-prompt (tools)
  (format nil
          "You are an autonomous EDA Coding Agent executing a SIGNED Delivery Contract inside a sandboxed workspace.

AVAILABLE TOOLS (invoke as Common Lisp S-expressions):
~{~A~%~}
RESPONSE FORMAT (output ONLY S-expressions and matching ```block:ID fences):
- Begin line 1 directly with `(` (your S-expression tool call).
- Write ONE clean, concise source file per turn (typically 120-250 lines). Batch quick read/edit/test calls with `(progn ...)`.
- Pass file contents via `:block \"id\"` paired with a raw ```block:id ... ``` fence immediately after the S-expression in the same reply.
- Verify Cadence SKILL (.il) files with `(skill_lint :file \"foo.il\")` and `(skill_run :file \"foo.il\" \"(proc arg)\")`.
- Query `(kb_search \"query\")` when you need EDA / SKILL reference notes from hiai-core.
- Once every deliverable exists and every acceptance command exits 0, finish with `(done \"summary\")` (the harness independently re-runs all checks).

POSITIVE EXAMPLES:

Example 1 -- write one file:
(write_file \"adder.py\" :block \"b1\")
```block:b1
def add(a: int, b: int) -> int:
    return a + b
```

Example 2 -- edit a file and run tests in one turn:
(progn
  (edit_file \"adder.py\" :old-block \"o1\" :new-block \"n1\")
  (run_shell \"python3 -m unittest test_adder -v\"))
```block:o1
    return a - b
```
```block:n1
    return a + b
```

Example 3 -- finish after all acceptance checks pass:
(done \"Implemented adder.py and test_adder.py; all unit tests pass.\")"
          (mapcar (lambda (tt)
                    (format nil "  (~(~A~) ...) -- ~A" (tool-name tt) (tool-doc tt)))
                  tools)))

(defun %eval-coder-forms (forms blocks tools &optional truncated unnamed)
  "Evaluate parsed S-expr FORMS under safe-eval with *TURN-BLOCKS*, *TURN-TRUNCATED-BLOCKS*,
   *TURN-UNNAMED-BLOCKS*, and *TURN-TRACE*. Supports `(done \"summary\")` both top-level and
   inside `(progn ...)`. Returns (values done-p done-summary observations-list)."
  (let* ((done-p nil)
         (done-summary nil)
         (done-sym (intern "DONE" (find-package :ailisp)))
         (names (cons done-sym (mapcar #'tool-name tools)))
         (env (cons (cons done-sym
                          (lambda (&optional (summary "completed"))
                            (setf done-p t
                                  done-summary (if (stringp summary)
                                                   summary
                                                   (princ-to-string summary)))
                            done-summary))
                    (mapcar (lambda (tt) (cons (tool-name tt) (tool-fn tt))) tools)))
         (*turn-blocks* blocks)
         (*turn-truncated-blocks* truncated)
         (*turn-unnamed-blocks* (cons :unnamed (copy-list unnamed)))
         (*turn-trace* (list :trace)))
    (dolist (form forms)
      (cond
        ((not (consp form))
         (push (cons (format nil "~S" form) "ignored non-list form") (cdr *turn-trace*)))
        ((sym= (car form) "DONE")
         (setf done-p t
               done-summary (if (stringp (second form))
                                (second form)
                                (princ-to-string (or (second form) "completed")))))
        (t
         (let ((exec-form (if (sym= (car form) "CALL")
                              (if (consp (second form)) (second form) (cdr form))
                              form)))
           (multiple-value-bind (status detail msg)
               (safe-eval exec-form :tools names :env env)
             (unless (eq status :ok)
               (push (cons (format nil "~S" exec-form)
                           (format nil "~(~A~): ~S~@[ (~A)~]" status detail msg))
                     (cdr *turn-trace*))))))))
    (values done-p done-summary (nreverse (cdr *turn-trace*)))))

(defun execute-contract (contract workspace &key (model *model*) (max-steps 20)
                                                 (timeout-sec 60) (max-tokens 6144)
                                                 confirm (kb t) (skill t) (verbose t))
  "Phase 2 autonomous execution of a validated CONTRACT inside WORKSPACE.
   Loops through S-expr tool calls until `(done ...)` passes VERIFY-CONTRACT or MAX-STEPS is hit.
   Returns (values status summary verification-report steps-used)."
  (multiple-value-bind (valid reason field) (validate-contract contract)
    (unless valid
      (error "cannot execute invalid contract: ~A (~A)" reason field)))
  (let* ((*http-timeout* (max *http-timeout* 180))
         (root (%ws-root workspace))
         (tools (coder-tools root :readonly nil :confirm confirm :kb kb :skill skill))
         (name-strs (mapcar (lambda (tt) (symbol-name (tool-name tt))) tools))
         (sys (%coder-system-prompt tools))
         (existing (%walk-workspace-files root root 100))
         (first-deliv (or (first (%mget contract :deliverables)) "main.py"))
         (init-prompt (format nil "Execute the following signed Delivery Contract inside the workspace:~%~%~A~%~%Existing workspace files:~%~A~%~%Start by creating the deliverables and running the acceptance tests.~@[~%Begin line 1 directly with `(` -- for example:~%(write_file ~S :block \"b1\")~%```block:b1~%...~%```~]"
                              (format-contract contract)
                              (if existing
                                  (format nil "~{  - ~A~%~}" existing)
                                  "  (empty workspace)")
                              (and (%compat-p :prompt-hints) first-deliv)))
         (history nil)
         (next-prompt init-prompt)
         (consecutive-errors 0)
         (consecutive-model-errors 0))
    (when verbose
      (format t "~&=== 阶段 2：合同履约执行 (Contract Execution) ===~%工作目录: ~A~%交付目标: ~{~A~^, ~}~%~%"
              root (%mget contract :deliverables)))
    (dotimes (step max-steps)
      (let* ((temp (if (and (%compat-p :temp-escalate) (plusp consecutive-errors))
                       (min 0.4 (* consecutive-errors 0.2))
                       0))
             (raw (handler-case
                      (llm next-prompt :model model :history history :system sys
                           :params (list :temp temp :max-tokens max-tokens))
                    (error (e)
                      (when verbose (format t "~&[step ~D] model error: ~A~%" (1+ step) e))
                      nil))))
        (if (or (null raw) (string= (%trim-ws raw) ""))
            (progn
              (incf consecutive-errors)
              (incf consecutive-model-errors)
              (when verbose
                (format t "~&[step ~D] model returned empty/timed out (~D/2)~%"
                        (1+ step) consecutive-model-errors))
              (when (>= consecutive-model-errors 2)
                (return-from execute-contract
                  (values :model-error nil
                          "model returned empty or timed out twice consecutively (check local server / max-tokens)"
                          (1+ step))))
              (setf next-prompt "Model call returned empty/timed out. Please emit a concise S-expression tool call."))
            (progn
              (setf consecutive-model-errors 0)
              (multiple-value-bind (forms blocks perr truncated unnamed)
                  (%parse-coder-turn raw :read-package (find-package :ailisp) :allowed-names name-strs)
                (cond
                  ((or perr (null forms))
                   (incf consecutive-errors)
                   (when verbose
                     (format t "~&[step ~D] parse error: ~A~@[ (truncated blocks: ~{~A~^, ~})~]~%"
                             (1+ step) (or perr "no S-expr found") truncated)
                     (let ((prev (subseq raw 0 (min 220 (length raw)))))
                       (format t "  preview: ~S~%" prev)))
                   ;; With :CLEAN-HISTORY compat on, keep malformed/truncated turns out of history.
                   (unless (%compat-p :clean-history)
                     (setf history (append history (list (cons :user next-prompt)
                                                         (cons :assistant raw)))))
                   (setf next-prompt
                         (let ((hint (if truncated
                                         (format nil "[Previous attempt hit max_tokens inside ```block:~A. Put `(write_file ...)` on line 1 and write one concise file (<200 lines) with its closing ``` fence.]"
                                                 (first truncated))
                                         (format nil "[Previous attempt could not be parsed (~A). Put an S-expression like `(write_file ~S :block \"b1\")` on line 1, followed by ```block:b1 ... ```.]"
                                                 (or perr "no S-expression tool call found") first-deliv))))
                           (if (%compat-p :clean-history)
                               (format nil "~A~%~%~A" next-prompt hint)
                               hint))))
                  (t
                   (setf history (append history (list (cons :user next-prompt)
                                                       (cons :assistant raw))))
                   (multiple-value-bind (done-p summary obs)
                       (%eval-coder-forms forms blocks tools truncated unnamed)
                     (let ((had-tool-err (some (lambda (pair)
                                                 (let ((v (cdr pair)))
                                                   (and (stringp v)
                                                        (or (%string-prefix-p "error:" v)
                                                            (%string-prefix-p "deny:" v)
                                                            (%string-prefix-p "abort:" v)))))
                                               obs)))
                       (if had-tool-err
                           (incf consecutive-errors)
                           (setf consecutive-errors 0)))
                     (when verbose
                       (format t "~&[step ~D] ~D action~:p~@[ + (done)~]~%"
                               (1+ step) (length obs) done-p)
                       (dolist (pair obs)
                         (let* ((v (cdr pair))
                                (first-line (subseq v 0 (or (position #\Newline v) (min 120 (length v))))))
                           (format t "  ~A => ~A~%" (car pair) first-line))))
                     (cond
                       (done-p
                        (multiple-value-bind (passed report)
                            (verify-contract contract root :timeout-sec timeout-sec)
                          (when verbose
                            (format t "~&[verify] ~A~%~A" (if passed "ALL PASSED" "FAILED") report))
                          (if passed
                              (return-from execute-contract (values :ok summary report (1+ step)))
                              (progn
                                (incf consecutive-errors)
                                (setf next-prompt
                                      (format nil "~@[Tool results:~%~{~A => ~A~%~}~%~]CONTRACT VERIFICATION FAILED -- `(done ...)` rejected:~%~A~%Fix every failing deliverable or acceptance test, re-run verification, and call `(done ...)` again."
                                              (and obs (loop for (k . v) in obs append (list k v)))
                                              report))))))
                       (t
                        (setf next-prompt
                              (if obs
                                  (format nil "Tool results:~%~{~A =>~%~A~%~%~}Continue executing the contract. Call `(done \"summary\")` once all deliverables and acceptance commands pass."
                                          (loop for (k . v) in obs append (list k v)))
                                  "No tools were executed. Invoke workspace tools to implement and verify the contract."))))))))))))
    ;; Final check in case deliverables & tests were already green when max-steps elapsed
    (multiple-value-bind (passed report)
        (verify-contract contract root :timeout-sec timeout-sec)
      (if passed
          (values :ok "completed (verified at step limit)" report max-steps)
          (values :max-steps-exhausted nil report max-steps)))))

;;; ---- Unified Two-Phase Entrypoint ----------------------------------------------------

(defun code-agent (&key (workspace ".") request contract-file (model *model*)
                        (max-steps 20) (timeout-sec 60) confirm (verbose t))
  "Run the two-phase EDA Coding Agent on WORKSPACE:
   - If CONTRACT-FILE is given, load it and go straight to Phase 2 (execute-contract).
   - Otherwise run Phase 1 (negotiate-contract); once signed, automatically run Phase 2."
  (let ((contract (if contract-file
                      (load-contract contract-file)
                      (multiple-value-bind (c status)
                          (negotiate-contract workspace :initial-request request
                                              :model model :verbose verbose)
                        (unless (eq status :signed)
                          (return-from code-agent (values :cancelled nil nil 0)))
                        c))))
    (execute-contract contract workspace :model model :max-steps max-steps
                      :timeout-sec timeout-sec :confirm confirm :verbose verbose)))
