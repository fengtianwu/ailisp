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

(defun %rtrim-line (s)
  (string-right-trim '(#\Space #\Tab #\Return) s))

(defun %line-spans (s)
  "Return a vector of (start end has-nl-p) triples for every line in S."
  (let ((spans '()) (start 0) (n (length s)))
    (loop for i from 0 below n do
      (when (char= (char s i) #\Newline)
        (push (list start i t) spans)
        (setf start (1+ i))))
    (when (< start n)
      (push (list start n nil) spans))
    (coerce (nreverse spans) 'vector)))

(defun %replace-once-rtrim (old new orig)
  "Fallback line-span replacement ignoring trailing spaces/tabs/CR on each line (e.g. blank lines
   with leftover indentation). Succeeds ONLY when there is strictly 1 unique contiguous match.
   Returns (values updated-string-or-nil match-count)."
  (let* ((old-had-nl (and (plusp (length old)) (char= (char old (1- (length old))) #\Newline)))
         (old-body (if old-had-nl (subseq old 0 (1- (length old))) old))
         (new-body (if (and old-had-nl (plusp (length new))
                            (char= (char new (1- (length new))) #\Newline))
                       (subseq new 0 (1- (length new)))
                       new))
         (old-lines (mapcar #'%rtrim-line (%coder-split-lines old-body)))
         (m (length old-lines))
         (spans (%line-spans orig))
         (total (length spans)))
    (when (or (zerop m) (> m total))
      (return-from %replace-once-rtrim (values nil 0)))
    (let ((hits '()))
      (loop for i from 0 to (- total m) do
        (when (loop for j from 0 below m
                    for (st en) = (aref spans (+ i j))
                    always (string= (nth j old-lines) (%rtrim-line (subseq orig st en))))
          (push i hits)))
      (if (= (length hits) 1)
          (let* ((i (first hits))
                 (span-start (first (aref spans i)))
                 (last-span (aref spans (+ i m -1)))
                 (span-end (second last-span)))
            (values (concatenate 'string
                                 (subseq orig 0 span-start)
                                 new-body
                                 (subseq orig span-end))
                    1))
          (values nil (length hits))))))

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
              ((and all-forms (null allowed-names))
               (values all-forms blocks nil truncated unnamed))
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
  "Resolve :old-block / :new-block value V against *TURN-BLOCKS*.
   With :LOOSE-FENCES compat on, if V is not a known block ID and contains whitespace/newlines
   (unambiguously literal code rather than a short ID like \"o1\"), accept it verbatim."
  (multiple-value-bind (txt e) (%resolve-block v)
    (cond
      ((null e) (values txt nil))
      ((and (%compat-p :loose-fences)
            (stringp v) (or (find #\Space v) (find #\Newline v)))
       (values v nil))
      ((and (%compat-p :prompt-hints)
            (stringp v) (or (find #\Space v) (find #\Newline v) (> (length v) 40)))
       (values nil (format nil "error: ~(~A~) expects a SHORT block ID like \"o1\" paired with a ```block:o1 ... ``` fence in the same reply." kw)))
      (t (values nil e)))))

(defun %match-line-numbers (needle haystack &optional (base-line 1))
  "Return 1-indexed line numbers (offset by BASE-LINE) where NEEDLE starts in HAYSTACK."
  (let ((lines '()) (pos 0) (step (max 1 (length needle))))
    (loop
      (let ((hit (search needle haystack :start2 pos)))
        (unless hit (return (nreverse lines)))
        (push (+ base-line (count #\Newline haystack :end hit)) lines)
        (setf pos (+ hit step))))))

(defun %replace-all (needle replacement haystack)
  (with-output-to-string (out)
    (let ((pos 0) (nlen (max 1 (length needle))))
      (loop
        (let ((hit (search needle haystack :start2 pos)))
          (unless hit
            (write-string haystack out :start pos)
            (return))
          (write-string haystack out :start pos :end hit)
          (write-string replacement out)
          (setf pos (+ hit nlen)))))))

(defun %replace-line-range (orig start-line end-line new)
  "Replace 1-indexed inclusive lines START-LINE..END-LINE in ORIG with NEW.
   Returns (values updated-string-or-nil error-or-nil)."
  (let* ((spans (%line-spans orig))
         (total (length spans))
         (s (or start-line 1))
         (e (or end-line s)))
    (cond
      ((zerop total) (values nil "error: file is empty"))
      ((or (< s 1) (> s total) (< e s) (> e total))
       (values nil (format nil "error: invalid line range ~D..~D (file has ~D lines)" s e total)))
      (t
       (let* ((span-start (first (aref spans (1- s))))
              (span-end   (second (aref spans (1- e))))
              (new-eff    (if (and (plusp (length new))
                                   (char= (char new (1- (length new))) #\Newline))
                              (subseq new 0 (1- (length new)))
                              new)))
         (values (concatenate 'string
                              (subseq orig 0 span-start)
                              new-eff
                              (subseq orig span-end))
                 nil))))))

(defun %resolve-edit-args (args)
  "Accept:
   - (old new [:start-line N :end-line M] [:all t])
   - (:old ... :new ... [:start-line N :end-line M] [:all t])
   - (:old-block \"o1\" :new-block \"n1\" ...)
   - (:start-line N :end-line M :new \"...\" / :new-block \"n1\")  [direct line-range edit]
   Returns (values old new start-line end-line replace-all err)."
  (let ((old nil) (new nil) (start-line nil) (end-line nil) (replace-all nil) (err nil) (kw-args nil))
    (cond
      ((and (>= (length args) 2) (stringp (first args)) (stringp (second args)))
       (setf old (first args) new (second args) kw-args (cddr args)))
      ((and (evenp (length args)) (keywordp (first args)))
       (setf kw-args args))
      (t
       (return-from %resolve-edit-args
         (values nil nil nil nil nil
                 "error: edit_file expects (path old new) or (path :start-line N :end-line M :new \"...\") or (path :old-block \"o1\" :new-block \"n1\")"))))
    (unless (evenp (length kw-args))
      (return-from %resolve-edit-args
        (values nil nil nil nil nil "error: edit_file keyword arguments must come in pairs")))
    (loop for (k v) on kw-args by #'cddr do
      (case k
        (:old       (setf old v))
        (:new       (setf new v))
        (:old-block (multiple-value-bind (txt e) (%resolve-edit-block :old-block v)
                      (if e (setf err e) (setf old txt))))
        (:new-block (multiple-value-bind (txt e) (%resolve-edit-block :new-block v)
                      (if e (setf err e) (setf new txt))))
        ((:start-line :start_line :start :from)
         (if (integerp v) (setf start-line v) (setf err "error: :start-line must be an integer")))
        ((:end-line :end_line :end :to)
         (if (integerp v) (setf end-line v) (setf err "error: :end-line must be an integer")))
        (:all       (setf replace-all (not (null v))))
        (otherwise  (setf err (format nil "error: unknown edit_file keyword ~S" k)))))
    (cond
      (err (values nil nil nil nil nil err))
      ((and (null old) start-line (stringp new))
       (values nil new start-line (or end-line start-line) nil nil))
      ((not (and (stringp old) (stringp new)))
       (values nil nil nil nil nil "error: edit_file needs either (old new) or (:start-line N :end-line M :new \"...\")"))
      (t (values old new start-line end-line replace-all nil)))))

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

(defun %edit-mismatch-hint (old orig)
  "When edit_file's OLD text is not found verbatim in ORIG, find the best non-blank anchor line
   of OLD (first line, else longest matching line) and return a 5-line numbered snippet around it."
  (let* ((old-lines (%coder-split-lines old))
         (cands (remove-if-not (lambda (l) (>= (length (%trim-ws l)) 4)) old-lines))
         (orig-lines (%coder-split-lines orig))
         (ordered (when cands
                    (cons (first cands)
                          (sort (copy-list (rest cands)) #'> :key (lambda (l) (length (%trim-ws l)))))))
         (hit (loop for cand in ordered
                    for needle = (%trim-ws cand)
                    for pos = (position-if (lambda (l) (search needle l)) orig-lines)
                    when pos return pos)))
    (when hit
      (let* ((lo (max 0 (- hit 2)))
             (hi (min (1- (length orig-lines)) (+ hit 2))))
        (with-output-to-string (s)
          (format s "~%Closest lines in file (copy exact lines or replace just the 2-4 changing lines):~%")
          (loop for idx from lo to hi do
            (format s "  ~D: ~A~%" (1+ idx) (nth idx orig-lines))))))))

(defun %parse-read-args (args)
  "Accept (), (start), (start end), or plist (:start-line/:start N :end-line/:end M)."
  (cond
    ((null args) (values 1 nil))
    ((integerp (first args))
     (values (first args) (and (integerp (second args)) (second args))))
    ((and (evenp (length args)) (keywordp (first args)))
     (let ((s 1) (e nil))
       (loop for (k v) on args by #'cddr do
         (case k
           ((:start :start-line :start_line :from) (when (integerp v) (setf s v)))
           ((:end :end-line :end_line :to)         (when (integerp v) (setf e v)))))
       (values s e)))
    (t (values 1 nil))))

(defun %parse-opt-str-arg (args keys)
  (cond
    ((null args) "")
    ((stringp (first args)) (first args))
    ((and (evenp (length args)) (keywordp (first args)))
     (loop for (k v) on args by #'cddr
           when (and (member k keys) (stringp v)) return v
           finally (return "")))
    (t "")))

(defun %parse-opt-num-arg (args keys default)
  (cond
    ((null args) default)
    ((numberp (first args)) (first args))
    ((and (evenp (length args)) (keywordp (first args)))
     (loop for (k v) on args by #'cddr
           when (and (member k keys) (numberp v)) return v
           finally (return default)))
    (t default)))

(defun %ws-write-allowed-p (relpath write-scope)
  "True if relative path RELPATH is permitted by contract WRITE-SCOPE list.
   An empty list or an entry \"*\" / \".\" / \"\" allows the entire workspace;
   entries ending with \"/\" allow that directory subtree; other entries match exact relative path."
  (let ((rel (string-left-trim "./" relpath)))
    (or (null write-scope)
        (some (lambda (rule)
                (let ((r (%trim-ws (or rule ""))))
                  (cond
                    ((or (string= r "") (string= r "*") (string= r ".")) t)
                    ((char= (char r (1- (length r))) #\/)
                     (%string-prefix-p (string-left-trim "./" r) rel))
                    (t (string= (string-left-trim "./" r) rel)))))
              write-scope))))

(defun coder-tools (workspace &key (readonly nil) (confirm nil) (kb t) (skill t)
                                   (write-scope nil) (default-timeout 30)
                                   (package (find-package :ailisp)))
  "Build the EDA coding TOOL list scoped strictly to WORKSPACE.
   READONLY=T exposes inspection + KB + SKILL lint (for Phase 1 contract negotiation).
   READONLY=NIL adds write_file, edit_file, run_shell, and skill_run (for Phase 2 execution).
   WRITE-SCOPE (when non-nil) restricts write_file/edit_file to contracted paths/subtrees."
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
           "Read a workspace file with line numbers. Usage: (read_file \"path\" [start-line end-line]) or (read_file \"path\" :start-line 10 :end-line 50)"
           (lambda (path &rest args)
             (multiple-value-bind (start-line end-line) (%parse-read-args args)
               (multiple-value-bind (full err) (%ws-resolve root path)
                 (let ((res (or err (%read-file-lines full :start-line start-line :end-line end-line))))
                   (%record-tool (format nil "read_file(~S)" path) res))))))
      (add "GREP_FILES"
           "Search text across workspace files. Usage: (grep_files \"pattern\" [subdir])"
           (lambda (pattern &rest args)
             (let* ((subdir (%parse-opt-str-arg args '(:subdir :dir :path)))
                    (res (%grep-workspace root subdir pattern)))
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
                 (let* ((rel (and full (%ws-relpath root full)))
                        (res (cond
                               (perr perr)
                               ((not (%ws-write-allowed-p rel write-scope))
                                (format nil "error: write to ~A denied by contract write_scope (~{~A~^, ~})"
                                        rel write-scope))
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
             "Replace exact text or a line range in a workspace file. Usage: (edit_file \"path\" \"old\" \"new\") or (edit_file \"path\" :start-line 10 :end-line 12 :new \"replacement\") or (:old-block \"o1\" :new-block \"n1\")."
             (lambda (path &rest args)
               (multiple-value-bind (full perr) (%ws-resolve root path)
                 (let* ((rel (and full (%ws-relpath root full)))
                        (res (cond
                               (perr perr)
                               ((not (%ws-write-allowed-p rel write-scope))
                                (format nil "error: edit of ~A denied by contract write_scope (~{~A~^, ~})"
                                        rel write-scope))
                               ((not (probe-file full)) (format nil "error: file not found: ~A" path))
                               (t (multiple-value-bind (old new sline eline replace-all aerr)
                                      (%resolve-edit-args args)
                                    (if aerr
                                        aerr
                                        (handler-case
                                            (let ((orig (%read-entire-file full)))
                                              (if (null old)
                                                  ;; Direct line-range replacement (:start-line N :end-line M :new "...")
                                                  (multiple-value-bind (updated rerr)
                                                      (%replace-line-range orig sline eline new)
                                                    (cond
                                                      (rerr rerr)
                                                      ((not (%confirm-action confirm :edit
                                                                             (format nil "edit ~A lines ~D..~D"
                                                                                     path sline eline)))
                                                       "denied by user")
                                                      (t (with-open-file (out full :direction :output
                                                                                :if-exists :supersede
                                                                                :external-format :utf-8)
                                                           (write-string updated out))
                                                         (format nil "ok: edited ~A (replaced lines ~D..~D)"
                                                                 path sline eline))))
                                                  ;; Search-and-replace (whole file or scoped to :start-line..:end-line)
                                                  (let* ((spans (when sline (%line-spans orig)))
                                                         (total (if spans (length spans) 0))
                                                         (sc-s  (when sline (max 1 (min sline total))))
                                                         (sc-e  (when sline (max sc-s (min (or eline total) total))))
                                                         (p-start (if (and spans (plusp total)) (first (aref spans (1- sc-s))) 0))
                                                         (p-end   (if (and spans (plusp total)) (second (aref spans (1- sc-e))) (length orig)))
                                                         (scope   (subseq orig p-start p-end))
                                                         (base-ln (or sc-s 1))
                                                         (hits (%count-occurrences old scope))
                                                         (old-eff old)
                                                         (new-eff new)
                                                         (rtrim-updated nil))
                                                    (when (and (zerop hits)
                                                               (plusp (length old))
                                                               (char= (char old (1- (length old))) #\Newline))
                                                      (let* ((o2 (subseq old 0 (1- (length old))))
                                                             (n2 (if (and (plusp (length new))
                                                                          (char= (char new (1- (length new))) #\Newline))
                                                                     (subseq new 0 (1- (length new)))
                                                                     new))
                                                             (h2 (%count-occurrences o2 scope)))
                                                        (when (or (= h2 1) (and replace-all (plusp h2)))
                                                          (setf old-eff o2 new-eff n2 hits h2))))
                                                    (when (zerop hits)
                                                      (multiple-value-bind (upd rhits) (%replace-once-rtrim old new scope)
                                                        (when (= rhits 1)
                                                          (setf rtrim-updated upd hits 1))))
                                                    (cond
                                                      ((zerop hits)
                                                       (format nil "error: old text not found in ~A~@[~A~]"
                                                               path (%edit-mismatch-hint old orig)))
                                                      ((and (> hits 1) (not replace-all))
                                                       (let ((lns (%match-line-numbers old-eff scope base-ln)))
                                                         (format nil "error: old text matched ~D times in ~A (at lines ~{~D~^, ~}); pass :start-line ~D :end-line ~D :new \"...\" or :all t"
                                                                 hits path lns (first lns)
                                                                 (+ (first lns) (count #\Newline old-eff)))))
                                                      ((not (%confirm-action confirm :edit
                                                                             (format nil "edit ~A (~D -> ~D chars)"
                                                                                     path (length old-eff) (length new-eff))))
                                                       "denied by user")
                                                      (t (let* ((new-scope (cond
                                                                             (rtrim-updated rtrim-updated)
                                                                             (replace-all (%replace-all old-eff new-eff scope))
                                                                             (t (%replace-once old-eff new-eff scope))))
                                                                (updated (concatenate 'string
                                                                                      (subseq orig 0 p-start)
                                                                                      new-scope
                                                                                      (subseq orig p-end))))
                                                           (with-open-file (out full :direction :output
                                                                                     :if-exists :supersede
                                                                                     :external-format :utf-8)
                                                             (write-string updated out))
                                                           (format nil "ok: edited ~A (~D replacement~:p)" path hits)))))))
                                          (error (e) (format nil "error editing ~A: ~A" path (princ-to-string e))))))))))
                   (%record-tool (format nil "edit_file(~S)" path) res)))))
        (add "RUN_SHELL"
             "Run a shell command inside workspace with timeout (default from contract SLA). Usage: (run_shell \"python3 -m unittest -v\" [timeout-sec])"
             (lambda (command &rest args)
               (let* ((tmo (%parse-opt-num-arg args '(:timeout :timeout-sec :timeout_sec) (or default-timeout 30)))
                      (res (cond
                             ((not (stringp command)) "error: command must be a string")
                             ((not (%confirm-action confirm :shell command)) "denied by user")
                             (t (multiple-value-bind (code out timed-out)
                                    (%run-shell-raw root command :timeout-sec tmo)
                                  (if timed-out
                                      (format nil "TIMEOUT after ~As~%~A" tmo out)
                                      (format nil "EXIT ~D~%~A" code out)))))))
                 (%record-tool (format nil "run_shell(~S)" command) res))))))
    (nreverse tools)))

;;; ---- Delivery Contract schema, SLA & Delivery/Contact terms --------------------------

(defparameter *default-contract-sla*
  '(%map
    :max_steps       20
    :max_wall_sec    900
    :max_tokens      40000
    :cmd_timeout_sec 60
    :write_scope     ("*"))
  "Default SLA & governance terms (time, cost/token budget, command timeout, write scope).")

(defparameter *default-contract-delivery*
  '(%map
    :effective_at "now"
    :deadline     ""
    :background   nil
    :email        ""
    :notify_cmd   "")
  "Default schedule & contact delivery terms.")

(defparameter *contract-sla-schema*
  '(%map
    :max_steps       int
    :max_wall_sec    int
    :max_tokens      int
    :cmd_timeout_sec int
    :write_scope     (string))
  "Schema for the Contract SLA & Governance block.")

(defparameter *contract-delivery-schema*
  '(%map
    :effective_at string
    :deadline     string
    :background   bool
    :email        string
    :notify_cmd   string)
  "Schema for the Contract schedule & contact delivery block.")

(defparameter *contract-schema*
  (list '%map
        :title        'string
        :goal         'string
        :language     'string
        :inputs       '(string)
        :outputs      '(string)
        :deliverables '(string)
        :acceptance   '(string)
        :constraints  '(string)
        :sla          *contract-sla-schema*
        :delivery     *contract-delivery-schema*)
  "Strict schema for a signed Phase-1 -> Phase-2 Delivery Contract (Spec + SLA + Delivery).")

(defun %fill-map-defaults (m defaults)
  (if (and (consp m) (sym= (car m) "%MAP"))
      (let ((res (copy-list m)))
        (loop for (k v) on (cdr defaults) by #'cddr
              unless (loop for (ek ev) on (cdr res) by #'cddr
                           when (eq ek k) return t)
                do (setf res (append res (list k v))))
        res)
      (copy-list defaults)))

(defun %normalize-sla (sla)
  "Fill missing SLA keys from *DEFAULT-CONTRACT-SLA*."
  (%fill-map-defaults sla *default-contract-sla*))

(defun %normalize-delivery (deliv)
  "Fill missing Delivery keys from *DEFAULT-CONTRACT-DELIVERY*."
  (%fill-map-defaults deliv *default-contract-delivery*))

(defun normalize-contract (contract)
  "Ensure CONTRACT carries complete :SLA and :DELIVERY blocks (populating defaults for legacy contracts)."
  (if (and (consp contract) (sym= (car contract) "%MAP"))
      (let ((has-sla nil) (has-deliv nil) (acc '()))
        (loop for (k v) on (cdr contract) by #'cddr do
          (cond ((eq k :sla)      (setf has-sla t)   (push k acc) (push (%normalize-sla v) acc))
                ((eq k :delivery) (setf has-deliv t) (push k acc) (push (%normalize-delivery v) acc))
                (t                (push k acc)       (push v acc))))
        (unless has-sla
          (push :sla acc) (push (copy-list *default-contract-sla*) acc))
        (unless has-deliv
          (push :delivery acc) (push (copy-list *default-contract-delivery*) acc))
        ;; Rebuild plist in original order
        (let ((pairs '()))
          (loop for (v k) on acc by #'cddr do (push (cons k v) pairs))
          (cons '%map (loop for (k . v) in pairs append (list k v)))))
      contract))

(defun %update-contract-field (contract section key value)
  "Return a copy of normalized CONTRACT with SECTION (e.g. :SLA or :DELIVERY) KEY set to VALUE."
  (let* ((c (normalize-contract contract))
         (sec (copy-list (%mget c section)))
         (updated-sec (cons '%map
                            (loop for (k v) on (cdr sec) by #'cddr
                                  append (list k (if (eq k key) value v))))))
    (cons '%map (loop for (k v) on (cdr c) by #'cddr
                      append (list k (if (eq k section) updated-sec v))))))

;;; ---- Time parsing & acceptance-command sanity checks ---------------------------------

(defun format-universal-time (ut)
  "Format universal time UT in local time as \"YYYY-MM-DD HH:MM:SS\"."
  (multiple-value-bind (sec min hr day mo yr) (decode-universal-time ut)
    (format nil "~4,'0D-~2,'0D-~2,'0D ~2,'0D:~2,'0D:~2,'0D" yr mo day hr min sec)))

(defun %parse-digits-range (s start end)
  (and (<= 0 start) (<= end (length s)) (< start end)
       (every #'digit-char-p (subseq s start end))
       (parse-integer s :start start :end end)))

(defun parse-contract-time (spec &optional (now (get-universal-time)))
  "Parse a contract time spec into local universal-time:
     \"\" | \"now\"               -> NOW
     \"+30s\" | \"+15m\" | \"+2h\" | \"+1d\" -> NOW + delta
     \"HH:MM\"                    -> next occurrence of local HH:MM
     \"YYYY-MM-DD HH:MM[:SS]\"    -> exact local wall time (also accepts 'T' separator)
   Returns (values universal-time error-or-nil)."
  (unless (stringp spec)
    (return-from parse-contract-time (values nil "time spec must be a string")))
  (let ((s (%trim-ws spec)))
    (cond
      ((or (string= s "") (string-equal s "now"))
       (values now nil))
      ;; Relative offset: +Ns, +Nm, +Nh, +Nd
      ((and (>= (length s) 3) (char= (char s 0) #\+))
       (let* ((unit (char-downcase (char s (1- (length s)))))
              (num (%parse-digits-range s 1 (1- (length s))))
              (mult (case unit (#\s 1) (#\m 60) (#\h 3600) (#\d 86400) (otherwise nil))))
         (if (and num mult (plusp num))
             (values (+ now (* num mult)) nil)
             (values nil (format nil "invalid relative time ~S (expected +15m, +2h, +30s, +1d)" spec)))))
      ;; Time-of-day: HH:MM
      ((and (= (length s) 5) (char= (char s 2) #\:))
       (let ((hh (%parse-digits-range s 0 2))
             (mm (%parse-digits-range s 3 5)))
         (if (and hh mm (<= 0 hh 23) (<= 0 mm 59))
             (multiple-value-bind (csec cmin chr cday cmo cyr) (decode-universal-time now)
               (declare (ignore csec cmin chr))
               (let ((t0 (encode-universal-time 0 mm hh cday cmo cyr)))
                 (values (if (<= t0 now) (+ t0 86400) t0) nil)))
             (values nil (format nil "invalid HH:MM time ~S" spec)))))
      ;; Full local timestamp: YYYY-MM-DD HH:MM or YYYY-MM-DDTHH:MM[:SS]
      ((and (or (= (length s) 16) (= (length s) 19))
            (char= (char s 4) #\-) (char= (char s 7) #\-)
            (member (char s 10) '(#\Space #\T #\t))
            (char= (char s 13) #\:)
            (or (= (length s) 16) (char= (char s 16) #\:)))
       (let ((yr (%parse-digits-range s 0 4))
             (mo (%parse-digits-range s 5 7))
             (dy (%parse-digits-range s 8 10))
             (hh (%parse-digits-range s 11 13))
             (mm (%parse-digits-range s 14 16))
             (ss (if (= (length s) 19) (%parse-digits-range s 17 19) 0)))
         (if (and yr mo dy hh mm ss
                  (<= 1900 yr 2200) (<= 1 mo 12) (<= 1 dy 31)
                  (<= 0 hh 23) (<= 0 mm 59) (<= 0 ss 59))
             (handler-case (values (encode-universal-time ss mm hh dy mo yr) nil)
               (error (e) (values nil (format nil "invalid date ~S: ~A" spec e))))
             (values nil (format nil "invalid timestamp ~S" spec)))))
      (t (values nil (format nil "unrecognized time format ~S (use \"now\", \"+30m\", \"23:00\", or \"YYYY-MM-DD HH:MM\")" spec))))))

(defun %split-shell-segments (cmd)
  "Split shell command CMD on ';', '&', '|' into trimmed command segments."
  (let ((segs '()) (start 0) (n (length cmd)))
    (loop for i from 0 to n do
      (when (or (= i n) (member (char cmd i) '(#\; #\& #\|)))
        (let ((seg (%trim-ws (subseq cmd start i))))
          (when (plusp (length seg)) (push seg segs)))
        (setf start (1+ i))))
    (nreverse segs)))

(defun %bad-acceptance-cd-path (cmd)
  "If acceptance command CMD contains `cd /abs/path` to a non-existent directory (e.g.
   hallucinated Docker `/workspace`), return that bogus path string; else NIL."
  (dolist (seg (%split-shell-segments (or cmd "")) nil)
    (when (and (>= (length seg) 4)
               (string-equal seg "cd" :end1 2)
               (member (char seg 2) '(#\Space #\Tab)))
      (let* ((rest (%trim-ws (subseq seg 3)))
             (tok (%first-token rest))
             (clean (string-trim '(#\" #\') tok)))
        (when (and (plusp (length clean))
                   (char= (char clean 0) #\/)
                   (not (probe-file clean)))
          (return clean))))))

(defun %valid-email-p (s)
  (let ((t1 (%trim-ws (or s ""))))
    (or (string= t1 "")
        (and (position #\@ t1)
             (not (find-if (lambda (c) (member c '(#\Space #\Tab #\Newline #\Return))) t1))))))

(defun validate-contract (contract)
  "Validate CONTRACT against *CONTRACT-SCHEMA* (auto-normalizing missing :SLA/:DELIVERY) plus:
   - non-empty deliverables & acceptance
   - positive numeric SLA bounds
   - no hallucinated non-existent `cd /...` paths in acceptance commands
   - valid effective_at / deadline times and email format."
  (let ((c (normalize-contract contract)))
    (multiple-value-bind (ok reason field) (validate *contract-schema* c)
      (let ((sla (and ok (%mget c :sla)))
            (deliv (and ok (%mget c :delivery))))
        (cond
          ((not ok) (values nil reason field))
          ((null (%mget c :deliverables))
           (values nil :empty-deliverables :deliverables))
          ((null (%mget c :acceptance))
           (values nil :empty-acceptance :acceptance))
          ((some #'%bad-acceptance-cd-path (%mget c :acceptance))
           (values nil :bad-acceptance-path :acceptance))
          ((not (and (plusp (%mget sla :max_steps))
                     (plusp (%mget sla :max_wall_sec))
                     (plusp (%mget sla :max_tokens))
                     (plusp (%mget sla :cmd_timeout_sec))))
           (values nil :invalid-sla :sla))
          ((multiple-value-bind (ut err) (parse-contract-time (%mget deliv :effective_at))
             (declare (ignore ut)) err)
           (values nil :invalid-effective-at :delivery))
          ((and (plusp (length (%trim-ws (%mget deliv :deadline))))
                (multiple-value-bind (ut err) (parse-contract-time (%mget deliv :deadline))
                  (declare (ignore ut)) err))
           (values nil :invalid-deadline :delivery))
          ((not (%valid-email-p (%mget deliv :email)))
           (values nil :invalid-email :delivery))
          (t (values t nil nil)))))))

(defun format-contract (contract)
  "Render a Contract %map (Spec + SLA + Delivery/Contact) into a readable multi-section summary."
  (let* ((c (normalize-contract contract))
         (sla (%mget c :sla))
         (deliv (%mget c :delivery)))
    (with-output-to-string (s)
      (format s "============================================================~%")
      (format s "  交付合同 / DELIVERY CONTRACT: ~A~%" (%mget c :title))
      (format s "============================================================~%")
      (format s "目标 (Goal):~%  ~A~%~%" (%mget c :goal))
      (format s "目标语言 (Language): ~A~%~%" (%mget c :language))
      (format s "输入规范 (Inputs):~%~{  - ~A~%~}~%" (%mget c :inputs))
      (format s "输出规范 (Outputs):~%~{  - ~A~%~}~%" (%mget c :outputs))
      (format s "交付文件 (Deliverables):~%~{  - ~A~%~}~%" (%mget c :deliverables))
      (format s "验收命令 (Acceptance Commands):~%~{  $ ~A~%~}~%" (%mget c :acceptance))
      (format s "边界约束 (Constraints):~%~{  - ~A~%~}~%" (%mget c :constraints))
      (format s "履约条款 (SLA & Governance):~%")
      (format s "  - 最大轮次 (max_steps):       ~D~%" (%mget sla :max_steps))
      (format s "  - 总工期上限 (max_wall_sec):  ~Ds~%" (%mget sla :max_wall_sec))
      (format s "  - 算力预算 (max_tokens):      ~D tokens~%" (%mget sla :max_tokens))
      (format s "  - 单命令超时 (cmd_timeout):   ~Ds~%" (%mget sla :cmd_timeout_sec))
      (format s "  - 写入范围 (write_scope):     ~{~A~^, ~}~%~%" (%mget sla :write_scope))
      (format s "生效与通知 (Schedule & Contact):~%")
      (format s "  - 生效时间 (effective_at):    ~A~%" (%mget deliv :effective_at))
      (format s "  - 截止时间 (deadline):        ~A~%"
              (if (plusp (length (%trim-ws (%mget deliv :deadline)))) (%mget deliv :deadline) "(none)"))
      (format s "  - 后台运行 (background):      ~A~%" (if (%mget deliv :background) "yes" "no"))
      (format s "  - 通知邮箱 (email):           ~A~%"
              (if (plusp (length (%trim-ws (%mget deliv :email)))) (%mget deliv :email) "(none)"))
      (when (plusp (length (%trim-ws (%mget deliv :notify_cmd))))
        (format s "  - 通知命令 (notify_cmd):      ~A~%" (%mget deliv :notify_cmd)))
      (format s "============================================================"))))

(defun format-ledger (ledger)
  "Render a Contract Settlement Ledger %map into a concise billing/SLA summary."
  (with-output-to-string (s)
    (format s "--- 履约账单 / CONTRACT LEDGER ---~%")
    (format s "  状态 (Status):   ~A~%" (%mget ledger :status))
    (format s "  步数 (Steps):    ~D / ~D~%" (%mget ledger :steps) (%mget ledger :max_steps))
    (format s "  算力 (Tokens):   ~D / ~D~%" (%mget ledger :tokens) (%mget ledger :max_tokens))
    (format s "  耗时 (Elapsed):  ~,1Fs / ~Ds~%" (%mget ledger :elapsed_sec) (%mget ledger :max_wall_sec))
    (format s "----------------------------------")))

(defun save-contract (contract path)
  "Persist normalized CONTRACT as a readable homoiconic S-expression data file at PATH."
  (let ((c (normalize-contract contract)))
    (ensure-directories-exist path)
    (with-open-file (out path :direction :output :if-exists :supersede :external-format :utf-8)
      (let ((*print-pretty* t) (*print-case* :downcase) (*package* (find-package :ailisp)))
        (format out ";;;; ailisp signed delivery contract~%")
        (write c :stream out :readably nil :escape t)
        (terpri out)))
    path))

(defun load-contract (path)
  "Load, normalize, and validate a Delivery Contract from PATH. Signals error if invalid."
  (let* ((*read-eval* nil)
         (*readtable* *ailisp-data-readtable*)
         (*package* (find-package :ailisp))
         (raw (with-open-file (in path :direction :input :external-format :utf-8)
                (read in nil nil)))
         (form (normalize-contract raw)))
    (multiple-value-bind (ok reason field) (validate-contract form)
      (unless ok
        (if (eq reason :bad-acceptance-path)
            (let ((bad (some #'%bad-acceptance-cd-path (%mget form :acceptance))))
              (error "invalid contract in ~A: acceptance command has non-existent path ~S (omit `cd ~A && `; commands already run inside workspace)"
                     path bad bad))
            (error "invalid contract in ~A: ~A (~A)" path reason field)))
      form)))

(defun %extract-contract-json (text)
  "Extract, normalize, and validate a ```contract ... ``` (or ```json ... ```) block from TEXT.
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
      (let ((decoded (ignore-errors (normalize-contract (%kw-keys (json-decode cand))))))
        (when decoded
          (multiple-value-bind (ok reason) (validate-contract decoded)
            (when ok (return-from %extract-contract-json (values decoded t nil)))
            (return-from %extract-contract-json (values nil nil reason))))))
    (values nil nil :no-contract)))

;;; ---- Delivery notifications (receipt file + sendmail + optional notify_cmd) ----------

(defun %sanitize-header (s)
  (remove-if (lambda (c) (member c '(#\Return #\Newline))) (or s "")))

(defun %find-sendmail ()
  (or (find-if #'probe-file '("/usr/sbin/sendmail" "/usr/bin/sendmail"))
      "sendmail"))

(defun %send-via-sendmail (to subject body)
  "Send a UTF-8 plain-text email via local sendmail -t (no shell involved).
   Returns (values ok-p detail)."
  (let* ((bin (%find-sendmail))
         (msg (format nil "To: ~A~%Subject: ~A~%MIME-Version: 1.0~%Content-Type: text/plain; charset=UTF-8~%Content-Transfer-Encoding: 8bit~%~%~A~%"
                      (%sanitize-header to) (%sanitize-header subject) body)))
    (handler-case
        (let ((out (make-string-output-stream)))
          (with-input-from-string (in msg)
            (let ((proc (sb-ext:run-program bin (list "-t")
                                            :search t :input in :output out :error :output
                                            :external-format :utf-8)))
              (let ((code (sb-ext:process-exit-code proc))
                    (txt (%trim-ws (get-output-stream-string out))))
                (if (zerop code)
                    (values t (format nil "sent via ~A to ~A" bin to))
                    (values nil (format nil "sendmail exit ~D~@[: ~A~]" code (and (plusp (length txt)) txt))))))))
      (error (e)
        (values nil (format nil "sendmail error: ~A" (princ-to-string e)))))))

(defvar *contract-mailer* #'%send-via-sendmail
  "Function (to subject body) => (values ok-p detail) used to send contract delivery emails.
   Rebindable in deterministic tests without sending real mail.")

(defun deliver-contract-report (contract workspace status summary report ledger &key (verbose t))
  "Persist `<workspace>/.ailisp-delivery-report.txt` and dispatch any configured email
   (via *CONTRACT-MAILER* / sendmail) or notify_cmd. Returns (values report-path notify-status)."
  (declare (ignore ledger))
  (let* ((c (normalize-contract contract))
         (deliv (%mget c :delivery))
         (title (%mget c :title))
         (email (%trim-ws (%mget deliv :email)))
         (ncmd  (%trim-ws (%mget deliv :notify_cmd)))
         (root (%ws-root workspace))
         (rpath (concatenate 'string root ".ailisp-delivery-report.txt"))
         (body (format nil "合同标题: ~A~%工作目录: ~A~%完成时间: ~A~%交付状态: ~A~%~@[交付摘要: ~A~%~]~%~A~%"
                       title root (format-universal-time (get-universal-time))
                       status summary report))
         (notes '()))
    (ignore-errors
      (with-open-file (out rpath :direction :output :if-exists :supersede :external-format :utf-8)
        (write-string body out)))
    (when (plusp (length email))
      (let ((subj (format nil "[ailisp] ~A: ~A" status title)))
        (multiple-value-bind (ok detail) (funcall *contract-mailer* email subj body)
          (push detail notes)
          (when verbose
            (format t "~&[notify] ~A~%" (if ok detail (format nil "email failed (~A)" detail)))))))
    (when (plusp (length ncmd))
      (let ((wrapped (format nil "AILISP_STATUS=~S AILISP_TITLE=~S AILISP_REPORT_FILE=~S ~A"
                             (string status) title rpath ncmd)))
        (multiple-value-bind (code out) (%run-shell-raw root wrapped :timeout-sec 30)
          (let ((msg (format nil "notify_cmd exit=~D~@[ (~A)~]" code (and (plusp (length (%trim-ws out))) (%trim-ws out)))))
            (push msg notes)
            (when verbose (format t "~&[notify] ~A~%" msg))))))
    (values rpath (format nil "~{~A~^; ~}" (nreverse notes)))))

(defun %ailisp-runner-script ()
  "Locate run-coder.lisp relative to the loaded ailisp ASDF system (or current directory)."
  (let* ((sys (and (find-package :asdf)
                   (ignore-errors (uiop:symbol-call :asdf :system-source-directory "ailisp"))))
         (cand (and sys (merge-pathnames "run-coder.lisp" sys))))
    (namestring (if (and cand (probe-file cand))
                    (truename cand)
                    (merge-pathnames "run-coder.lisp" *default-pathname-defaults*)))))

(defun spawn-background-contract (contract workspace &key contract-path strict)
  "Persist CONTRACT and launch a detached background SBCL runner executing Phase 2.
   Logs go to `<workspace>/.ailisp-run.log`. Returns (values pid log-path contract-path)."
  (let* ((root (%ws-root workspace))
         (cpath (or contract-path (concatenate 'string root ".ailisp-contract.lisp")))
         (logpath (concatenate 'string root ".ailisp-run.log"))
         (runner (%ailisp-runner-script))
         (strict-flag (if strict "--strict" ""))
         (cmd (format nil "nohup sbcl --script \"$1\" --ws \"$2\" --contract \"$3\" --exec-now ~A > \"$4\" 2>&1 < /dev/null & echo $!"
                      strict-flag))
         (out (make-string-output-stream)))
    (save-contract contract cpath)
    (sb-ext:run-program "/bin/sh" (list "-c" cmd "_" runner root cpath logpath)
                        :output out :error :output :external-format :utf-8)
    (let ((pid (parse-integer (%trim-ws (get-output-stream-string out)) :junk-allowed t)))
      (values pid logpath cpath))))

;;; ---- Phase 1: Contract Negotiation ---------------------------------------------------

(defparameter *negotiate-system-prompt*
  "你是资深 EDA 软件架构师，当前处于【阶段 1：合同签订 (Contract Negotiation)】。
你的目标是和用户轻松对齐需求，在进入实现阶段前签下一份清晰、可验证的【交付合同】。

只读探查工具（如需调用，回复里直接输出对应 S-expression，拿到观察结果后再回答用户）：
  (list_files) / (list_files \"subdir\")
  (read_file \"path\" [start end])
  (grep_files \"pattern\" [subdir])
  (kb_search \"query\" [k])
  (skill_lint :file \"path.il\")

沟通节奏（减轻用户心智负担）：
1. 每次回复只确认【1 个】最关键的规格问题，使用开放式序号（如 `[确认 #1]`、`[确认 #2]`），根据任务复杂度和用户补充动态决定需要确认几条；给出 2~3 个简短选项并把最合理的默认方案放第 1 项标明 `(推荐)`，让用户回一个数字或直接说出自己的想法就能推进。
2. 当用户提出选项之外的特殊要求时，优先完整吸收进需求；若新要求引入了关键边界歧义，就围绕它动态追问 1 题确认清楚。
3. 所有关键边界都对齐后（或用户说“其余按推荐” / “出合同”），简明总结已确认的全部要点，并在末尾附上严格包含以下 10 个字段的 ```contract JSON 代码块：
   - title (string): 任务标题
   - goal (string): 核心目标
   - language (string): 目标语言，如 \"python\"、\"skill\"、\"lisp\" 或 \"python+skill\"
   - inputs (string[]): 输入格式、单位、示例约定
   - outputs (string[]): 输出格式、数值/结构语义
   - deliverables (string[]): 必须交付的相对文件路径列表（含实现文件与测试文件）
   - acceptance (string[]): 直接在工作目录根目录运行的相对 Shell 验收命令（如 \"python3 -m unittest tests.test_xxx -v\"；运行器已在工作目录内，直接写命令本身即可）
   - constraints (string[]): 必须遵守的约束与边界条件
   - sla (object): 履约与成本条款，默认 {\"max_steps\": 20, \"max_wall_sec\": 300, \"max_tokens\": 40000, \"cmd_timeout_sec\": 60, \"write_scope\": [\"*\"]}
   - delivery (object): 生效时间与通知联系方式，默认 {\"effective_at\": \"now\", \"deadline\": \"\", \"background\": false, \"email\": \"\", \"notify_cmd\": \"\"}（支持如 \"23:00\" / \"+30m\" / \"2026-12-29 23:00\" 定时后台生效及完成后 sendmail 发通知邮件）
4. 本阶段只产出逐条确认与合同草案，把正式编码留到签字后的阶段 2。

正面提问示范（每次只问这一题）：
[确认 #1] 串联 MOS 归并的尺寸条件采用哪种？
  1) 同 model/G/B 且等效宽 W*m 相等，合并后 L = L1 + L2、m = 1 (推荐)
  2) 允许不同 W，按串联等效公式折算
（回复编号或直接补充你的特殊要求；想跳过剩余项直接出合同可输入“其余按推荐”或 /draft）")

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
                              1. deliverables 列出所有要生成的相对文件路径（含实现文件与测试文件）。~%~
                              2. acceptance 直接写可在工作目录根目录执行的相对 Shell 验收命令（如 \"python3 -m unittest tests.test_xxx -v\"；执行环境当前目录就是工作目录根目录，直接写命令本身）。~%~
                              3. 所有细节（格式、单位、边界条件、约束）要具体、无歧义。~%~
                              4. sla 字段填写履约条款（默认 max_steps=20, max_wall_sec=300, max_tokens=40000, cmd_timeout_sec=60, write_scope=[\"*\"]；若对话中有指定工期/预算/写入范围则按对话填写）。~%~
                              5. delivery 字段填写生效与通知条款（默认 effective_at=\"now\", deadline=\"\", background=false, email=\"\", notify_cmd=\"\"；若对话中有指定生效时间、截止时间、后台运行或通知邮箱则按对话填写）。~%~
                              ~@[当前需求补充：~A~]"
                         ws-summary request))
         (extra-hint nil))
    (dotimes (attempt 2)
      (let* ((full-prompt (if extra-hint (format nil "~A~%~%~A" prompt extra-hint) prompt))
             (contract (ai full-prompt
                           :model model
                           :history history
                           :system "You are an EDA software architect producing a strict JSON Delivery Contract. Output ONLY valid JSON matching the exact schema."
                           :into *contract-schema*
                           :format :json
                           :params '(:temp 0 :max-tokens 2048)
                           :max-retries 3)))
        (multiple-value-bind (ok reason field) (validate-contract contract)
          (when ok (return-from draft-contract contract))
          (if (and (eq reason :bad-acceptance-path) (zerop attempt))
              (let ((bad (some #'%bad-acceptance-cd-path (%mget contract :acceptance))))
                (setf extra-hint
                      (format nil "Correction: acceptance command referenced non-existent directory ~S. Commands already run with cwd = workspace root, so write relative commands directly (e.g. \"python3 -m unittest ...\")." bad)))
              (error 'ai-error :reason (or reason field :invalid-contract))))))))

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
    (format out "提示: 逐条确认，直接回选项编号（如 1）即可；输入“其余按推荐”或 /draft 立即起草合同~%")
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
- Pass file contents to `write_file` via `:block \"id\"` paired with a raw ```block:id ... ``` fence immediately after the S-expression in the same reply.
- Verify Cadence SKILL (.il) files with `(skill_lint :file \"foo.il\")` and `(skill_run :file \"foo.il\" \"(proc arg)\")`.
- Query `(kb_search \"query\")` when you need EDA / SKILL reference notes from hiai-core.
- End every reply with a line containing only `;;; END` right after your tool call (and any ```block:id fences used by `write_file`/`edit_file`), then wait for the real tool output in the next turn.
- Once every deliverable exists and every acceptance command exits 0, finish with `(done \"summary\")` (the harness independently re-runs all checks).

POSITIVE EXAMPLES:

Example 1 -- inspect relevant files in one batched turn and wait for real output:
(progn
  (read_file \"tests/test_adder.py\" 1 80)
  (read_file \"src/adder.py\" 1 120))
;;; END

Example 2 -- write one file:
(write_file \"adder.py\" :block \"b1\")
```block:b1
def add(a: int, b: int) -> int:
    return a + b
```
;;; END

Example 3 -- edit a file and run tests in one turn:
(progn
  (edit_file \"adder.py\" \"    return a - b\" \"    return a + b\")
  (run_shell \"python3 -m unittest test_adder -v\"))
;;; END

Example 4 -- finish after all acceptance checks pass:
(done \"Implemented adder.py and test_adder.py; all unit tests pass.\")
;;; END"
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

(defun %make-ledger (status steps max-steps tokens max-tokens elapsed max-wall)
  (list '%map
        :status       status
        :steps        steps
        :max_steps    max-steps
        :tokens       tokens
        :max_tokens   max-tokens
        :elapsed_sec  elapsed
        :max_wall_sec max-wall))

(defun %wait-until-effective (target-ut &key (verbose t))
  "Sleep cleanly in bounded intervals until local universal time reaches TARGET-UT."
  (let ((now (get-universal-time)))
    (when (> target-ut now)
      (when verbose
        (format t "~&[scheduled] 合同将于 ~A 生效（约 ~Ds 后），等待中...~%"
                (format-universal-time target-ut) (- target-ut now))
        (force-output))
      (loop
        (let ((rem (- target-ut (get-universal-time))))
          (when (<= rem 0) (return))
          (sleep (min 10 rem))))
      (when verbose
        (format t "~&[scheduled] 已到生效时间 ~A，开始履约执行！~%"
                (format-universal-time (get-universal-time)))
        (force-output)))))

(defun execute-contract (contract workspace &key (model *model*) max-steps
                                                 timeout-sec max-wall-sec max-tokens-total
                                                 (max-tokens 6144) confirm (kb t) (skill t)
                                                 (notify t) (verbose t))
  "Phase 2 autonomous execution of a validated CONTRACT inside WORKSPACE.
   Respects schedule (:effective_at / :deadline), enforces SLA (:max_steps, :max_wall_sec,
   :max_tokens, :cmd_timeout_sec, :write_scope), verifies all deliverables & acceptance commands,
   and dispatches delivery receipt + sendmail/notify_cmd notifications.
   Returns (values status summary report-with-ledger steps-used ledger)."
  (let ((c (normalize-contract contract)))
    (multiple-value-bind (valid reason field) (validate-contract c)
      (unless valid
        (error "cannot execute invalid contract: ~A (~A)" reason field)))
    (let* ((*http-timeout* (max *http-timeout* 180))
           (sla (%mget c :sla))
           (deliv (%mget c :delivery))
           (eff-ut (parse-contract-time (%mget deliv :effective_at)))
           (dl-str (%trim-ws (%mget deliv :deadline)))
           (dl-ut  (and (plusp (length dl-str)) (parse-contract-time dl-str))))
      ;; Wait for effective_at if scheduled in the future
      (%wait-until-effective eff-ut :verbose verbose)
      (let* ((now-ut (get-universal-time))
             (dl-rem (and dl-ut (- dl-ut now-ut)))
             (eff-max-steps  (or max-steps (%mget sla :max_steps)))
             (raw-max-wall   (or max-wall-sec (%mget sla :max_wall_sec)))
             (eff-max-wall   (if dl-rem (min raw-max-wall (max 0 dl-rem)) raw-max-wall))
             (eff-max-tokens (or max-tokens-total (%mget sla :max_tokens)))
             (eff-cmd-tmo    (or timeout-sec (%mget sla :cmd_timeout_sec)))
             (eff-scope      (%mget sla :write_scope))
             (start-rt       (get-internal-real-time))
             (tokens-used    0)
             (steps-done     0)
             (root (%ws-root workspace))
             (tools (coder-tools root :readonly nil :confirm confirm :kb kb :skill skill
                                 :write-scope eff-scope :default-timeout eff-cmd-tmo))
             (name-strs (mapcar (lambda (tt) (symbol-name (tool-name tt))) tools))
             (sys (%coder-system-prompt tools))
             (existing (%walk-workspace-files root root 100))
             (has-any-deliv (some (lambda (rel)
                                    (multiple-value-bind (full err) (%ws-resolve root rel)
                                      (and (null err) (probe-file full))))
                                  (%mget c :deliverables)))
             (precheck-passed nil)
             (precheck-report nil)
             (first-deliv (or (first (%mget c :deliverables)) "main.py"))
             (init-prompt nil)
             (history nil)
             (next-prompt nil)
             (consecutive-errors 0)
             (consecutive-model-errors 0))
        (labels ((elapsed-sec ()
                   (float (/ (- (get-internal-real-time) start-rt)
                             internal-time-units-per-second)))
                 (finish (status summary verify-report)
                   (let* ((ledger (%make-ledger status steps-done eff-max-steps
                                                tokens-used eff-max-tokens
                                                (elapsed-sec) eff-max-wall))
                          (full-report (format nil "~@[~A~%~]~A" verify-report (format-ledger ledger))))
                     (when notify
                       (deliver-contract-report c root status summary full-report ledger :verbose verbose))
                     (values status summary full-report steps-done ledger))))
          ;; If contract deadline already passed before starting, settle immediately
          (when (and dl-rem (<= dl-rem 0))
            (when verbose
              (format t "~&[SLA breach] contract deadline ~A already passed~%" dl-str))
            (multiple-value-bind (passed report) (verify-contract c root :timeout-sec eff-cmd-tmo)
              (return-from execute-contract
                (if passed
                    (finish :ok "completed (verified at deadline)" report)
                    (finish :time-exceeded nil report)))))
          ;; Resume pre-check: if deliverables already exist, verify once BEFORE burning LLM turns
          (when has-any-deliv
            (multiple-value-setq (precheck-passed precheck-report)
              (verify-contract c root :timeout-sec eff-cmd-tmo))
            (when precheck-passed
              (when verbose
                (format t "~&[precheck] All deliverables and acceptance commands ALREADY PASS!~%"))
              (return-from execute-contract
                (finish :ok "already satisfied (verified on resume pre-check)" precheck-report))))
          (setf init-prompt
                (format nil "Execute the following signed Delivery Contract inside the workspace:~%~%~A~%~%Existing workspace files:~%~A~%~@[CURRENT VERIFICATION STATUS (resuming existing workspace -- fix ONLY the failing items below):~%~A~%~]Start by ~A.~@[~%Begin line 1 directly with `(` -- for example:~%(write_file ~S :block \"b1\")~%```block:b1~%...~%```~]"
                        (format-contract c)
                        (if existing
                            (format nil "~{  - ~A~%~}" existing)
                            "  (empty workspace)")
                        precheck-report
                        (if precheck-report
                            "inspecting and fixing the failing test/deliverable reported above"
                            "creating the deliverables and running the acceptance tests")
                        (and (%compat-p :prompt-hints) (not precheck-report) first-deliv)))
          (setf next-prompt init-prompt)
          (when verbose
            (format t "~&=== 阶段 2：合同履约执行 (Contract Execution) ===~%工作目录: ~A~%交付目标: ~{~A~^, ~}~%履约上限: steps=~D | wall=~Ds | tokens=~D | write_scope=(~{~A~^, ~})~%~%"
                    root (%mget c :deliverables) eff-max-steps eff-max-wall eff-max-tokens eff-scope))
          (dotimes (step eff-max-steps)
            ;; Enforce wall-clock and token-budget SLA terms before starting a new turn
            (when (plusp step)
              (cond
                ((>= (elapsed-sec) eff-max-wall)
                 (when verbose
                   (format t "~&[SLA breach] wall time ~,1Fs >= ~Ds~%" (elapsed-sec) eff-max-wall))
                 (multiple-value-bind (passed report) (verify-contract c root :timeout-sec eff-cmd-tmo)
                   (return-from execute-contract
                     (if passed
                         (finish :ok "completed (verified at wall-time limit)" report)
                         (finish :time-exceeded nil report)))))
                ((>= tokens-used eff-max-tokens)
                 (when verbose
                   (format t "~&[SLA breach] token budget ~D >= ~D~%" tokens-used eff-max-tokens))
                 (multiple-value-bind (passed report) (verify-contract c root :timeout-sec eff-cmd-tmo)
                   (return-from execute-contract
                     (if passed
                         (finish :ok "completed (verified at token budget)" report)
                         (finish :budget-exceeded nil report)))))))
            (incf steps-done)
            (let* ((temp (if (and (%compat-p :temp-escalate) (plusp consecutive-errors))
                             (min 0.4 (* consecutive-errors 0.2))
                             0))
                   (rpen (when (%compat-p :temp-escalate)
                           (if (plusp consecutive-errors) 1.1 1.05)))
                   (stop-seqs (list ";;; END"
                                    (format nil "~%Tool results:")
                                    (format nil "~%Observation:")))
                   (call-params (if rpen
                                    (list :temp temp :max-tokens max-tokens
                                          :repeat-penalty rpen :stop stop-seqs)
                                    (list :temp temp :max-tokens max-tokens
                                          :stop stop-seqs)))
                   (raw nil)
                   (usage nil))
              (handler-case
                  (multiple-value-setq (raw usage)
                    (llm next-prompt :model model :history history :system sys
                         :params call-params))
                (error (e)
                  (when verbose (format t "~&[step ~D] model error: ~A~%" (1+ step) e))
                  (setf raw nil usage nil)))
              ;; Account real completion tokens when reported by model, else deterministic char/4 estimate
              (when (and (stringp raw) (plusp (length raw)))
                (incf tokens-used (if (and (integerp usage) (plusp usage))
                                      usage
                                      (max 1 (ceiling (length raw) 4)))))
              (if (or (null raw) (string= (%trim-ws raw) ""))
                  (progn
                    (incf consecutive-errors)
                    (incf consecutive-model-errors)
                    (when verbose
                      (format t "~&[step ~D] model returned empty/timed out (~D/2)~%"
                              (1+ step) consecutive-model-errors))
                    (when (>= consecutive-model-errors 2)
                      (return-from execute-contract
                        (finish :model-error nil
                                "model returned empty or timed out twice consecutively (check local server / max-tokens)")))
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
                         ;; Re-attach the ;;; END turn boundary stripped by server-side :stop so
                         ;; multi-turn history preserves the exact positive stopping pattern.
                         (let* ((trimmed (%trim-ws raw))
                                (hist-asst (if (search ";;; END" trimmed)
                                               trimmed
                                               (format nil "~A~%;;; END" trimmed))))
                           (setf history (append history (list (cons :user next-prompt)
                                                               (cons :assistant hist-asst)))))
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
                             (format t "~&[step ~D] ~D action~:p~:[~; + (done)~]  (tokens=~D/~D, ~,1Fs/~Ds)~%"
                                     (1+ step) (length obs) done-p
                                     tokens-used eff-max-tokens (elapsed-sec) eff-max-wall)
                             (dolist (pair obs)
                               (let* ((v (cdr pair))
                                      (first-line (subseq v 0 (or (position #\Newline v) (min 120 (length v))))))
                                 (format t "  ~A => ~A~%" (car pair) first-line))))
                           (cond
                             (done-p
                              (multiple-value-bind (passed report)
                                  (verify-contract c root :timeout-sec eff-cmd-tmo)
                                (when verbose
                                  (format t "~&[verify] ~A~%~A" (if passed "ALL PASSED" "FAILED") report))
                                (if passed
                                    (return-from execute-contract (finish :ok summary report))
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
              (verify-contract c root :timeout-sec eff-cmd-tmo)
            (if passed
                (finish :ok "completed (verified at step limit)" report)
                (finish :max-steps-exhausted nil report))))))))

;;; ---- Unified Two-Phase Entrypoint ----------------------------------------------------

(defun code-agent (&key (workspace ".") request contract-file (model *model*)
                        max-steps timeout-sec max-wall-sec max-tokens-total
                        effective-at deadline email background exec-now
                        confirm (verbose t))
  "Run the two-phase EDA Coding Agent on WORKSPACE:
   - If CONTRACT-FILE is given, load it and go straight to Phase 2 (execute-contract).
   - Otherwise run Phase 1 (negotiate-contract); once signed, automatically run Phase 2.
   - If BACKGROUND is true or EFFECTIVE-AT is in the future (and EXEC-NOW is NIL), launches a
     detached background runner (writing `<ws>/.ailisp-run.log`) and returns :SCHEDULED immediately."
  (let ((contract (if contract-file
                      (load-contract contract-file)
                      (multiple-value-bind (c status)
                          (negotiate-contract workspace :initial-request request
                                              :model model :verbose verbose)
                        (unless (eq status :signed)
                          (return-from code-agent (values :cancelled nil nil 0 nil)))
                        c))))
    ;; Apply CLI/caller overrides onto the signed contract so background runners inherit them
    (when max-steps        (setf contract (%update-contract-field contract :sla :max_steps max-steps)))
    (when max-wall-sec     (setf contract (%update-contract-field contract :sla :max_wall_sec max-wall-sec)))
    (when max-tokens-total (setf contract (%update-contract-field contract :sla :max_tokens max-tokens-total)))
    (when timeout-sec      (setf contract (%update-contract-field contract :sla :cmd_timeout_sec timeout-sec)))
    (when (and effective-at (plusp (length effective-at)))
      (setf contract (%update-contract-field contract :delivery :effective_at effective-at)))
    (when (and deadline (plusp (length deadline)))
      (setf contract (%update-contract-field contract :delivery :deadline deadline)))
    (when (and email (plusp (length email)))
      (setf contract (%update-contract-field contract :delivery :email email)))
    (when background
      (setf contract (%update-contract-field contract :delivery :background t)))
    (multiple-value-bind (ok reason field) (validate-contract contract)
      (unless ok
        (error "invalid contract after overrides: ~A (~A)" reason field)))
    (let* ((deliv (%mget contract :delivery))
           (eff-ut (parse-contract-time (%mget deliv :effective_at)))
           (run-bg (and (not exec-now)
                        (or (%mget deliv :background)
                            (> eff-ut (+ (get-universal-time) 2))))))
      (if run-bg
          (multiple-value-bind (pid logpath cpath)
              (spawn-background-contract contract workspace :strict (null *coder-compat*))
            (when verbose
              (format t "~&=== 合同已排期并在后台启动 ===~%")
              (format t "  PID:          ~A~%" pid)
              (format t "  生效时间:     ~A (~A)~%" (%mget deliv :effective_at) (format-universal-time eff-ut))
              (when (plusp (length (%trim-ws (%mget deliv :deadline))))
                (format t "  截止时间:     ~A~%" (%mget deliv :deadline)))
              (when (plusp (length (%trim-ws (%mget deliv :email))))
                (format t "  完成后发信至: ~A~%" (%mget deliv :email)))
              (format t "  合同路径:     ~A~%" cpath)
              (format t "  实时日志:     tail -f ~A~%" logpath))
            (values :scheduled
                    (format nil "scheduled in background (pid ~A, effective ~A)" pid (format-universal-time eff-ut))
                    (format nil "log: ~A" logpath)
                    0 nil))
          (execute-contract contract workspace :model model :confirm confirm :verbose verbose)))))
