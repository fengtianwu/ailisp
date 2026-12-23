;;;; ailisp SQL eval target -- a THIRD eval language, and the first DECLARATIVE /
;;;; relational paradigm (distinct from the functional host Lisp and Wolfram's symbolic
;;;; math). Proves the b2s code-end {print, read, eval} generalizes across PARADIGMS, not
;;;; just syntaxes: here eval_X = the sqlite3 CLI, read_X = parse its -json rows back into
;;;; (%map ...) data. The model writes a SELECT; Lisp seeds a trusted schema, runs the
;;;; query READ-ONLY, and reads the rows back as ordinary symbolic data.
(in-package :ailisp)

(defun %sql-skip-ws-and-comments (s i)
  "Advance index I past whitespace, `-- ...` line comments, and `/* ... */` block comments."
  (let ((n (length s)))
    (loop while (< i n) do
      (let ((c (char s i)))
        (cond
          ((member c '(#\Space #\Newline #\Tab #\Return))
           (incf i))
          ((and (char= c #\-) (< (1+ i) n) (char= (char s (1+ i)) #\-))
           (incf i 2)
           (loop while (and (< i n) (char/= (char s i) #\Newline)) do (incf i)))
          ((and (char= c #\/) (< (1+ i) n) (char= (char s (1+ i)) #\*))
           (let ((end (search "*/" s :start2 (+ i 2))))
             (setf i (if end (+ end 2) n))))
          (t (return)))))
    i))

(defun %sql-strip-strings-and-comments (s)
  "Return two values:
   1. S with single/double-quoted literals replaced by spaces and comments removed (for
      safe keyword/function scanning without false positives inside string literals),
   2. T if a statement-separating semicolon `;` appears (excluding optional trailing `;`)."
  (let ((n (length s))
        (i 0)
        (mid-semi nil))
    (let ((cleaned
            (with-output-to-string (out)
              (loop while (< i n) do
                (let ((c (char s i)))
                  (cond
                    ;; Single-quoted SQL string '...' (with '' escape)
                    ((char= c #\')
                     (write-char #\Space out)
                     (incf i)
                     (loop while (< i n) do
                       (cond ((and (char= (char s i) #\') (< (1+ i) n) (char= (char s (1+ i)) #\'))
                              (incf i 2))
                             ((char= (char s i) #\') (incf i) (return))
                             (t (incf i)))))
                    ;; Double-quoted SQL identifier "..." (with "" escape)
                    ((char= c #\")
                     (write-char #\Space out)
                     (incf i)
                     (loop while (< i n) do
                       (cond ((and (char= (char s i) #\") (< (1+ i) n) (char= (char s (1+ i)) #\"))
                              (incf i 2))
                             ((char= (char s i) #\") (incf i) (return))
                             (t (incf i)))))
                    ;; Line comment -- ...
                    ((and (char= c #\-) (< (1+ i) n) (char= (char s (1+ i)) #\-))
                     (write-char #\Space out)
                     (incf i 2)
                     (loop while (and (< i n) (char/= (char s i) #\Newline)) do (incf i)))
                    ;; Block comment /* ... */
                    ((and (char= c #\/) (< (1+ i) n) (char= (char s (1+ i)) #\*))
                     (write-char #\Space out)
                     (let ((end (search "*/" s :start2 (+ i 2))))
                       (setf i (if end (+ end 2) n))))
                    ;; Semicolon outside strings/comments: legal ONLY if nothing follows
                    ;; except whitespace/comments/semicolons.
                    ((char= c #\;)
                     (let ((rest (%sql-skip-ws-and-comments s (1+ i))))
                       (if (and (< rest n) (char/= (char s rest) #\;))
                           (setf mid-semi t)))
                     (incf i))
                    (t (write-char c out) (incf i))))))))
      (values cleaned mid-semi))))

(defun %sql-starts-with-kw-p (s start kw)
  (let ((klen (length kw)) (n (length s)))
    (and (<= (+ start klen) n)
         (string-equal s kw :start1 start :end1 (+ start klen))
         (or (= (+ start klen) n)
             (not (or (alphanumericp (char s (+ start klen)))
                      (char= (char s (+ start klen)) #\_)))))))

(defun %sql-guard (query)
  "Return a deny-reason string if QUERY isn't a SINGLE READ-ONLY statement, else NIL.
   Respects SQL comments and string literals (so `'a;b'` and leading `--` comments work)."
  (let* ((start (%sql-skip-ws-and-comments query 0)))
    (when (>= start (length query))
      (return-from %sql-guard "empty query"))
    (multiple-value-bind (cleaned mid-semi) (%sql-strip-strings-and-comments query)
      (let ((cstart (%sql-skip-ws-and-comments cleaned 0))
            (up (string-upcase cleaned)))
        (cond
          ((>= cstart (length cleaned)) "empty query")
          (mid-semi "only a single statement is allowed")
          ((not (or (%sql-starts-with-kw-p cleaned cstart "SELECT")
                    (%sql-starts-with-kw-p cleaned cstart "WITH")))
           "only read-only SELECT/WITH queries are allowed")
          ((or (search "LOAD_EXTENSION" up) (search "FTS3_TOKENIZER" up))
           "disallowed SQLite function")
          (t nil))))))

(defun sql-eval (query &key (setup "") (timeout 10))
  "Run a READ-ONLY SQL QUERY against an in-memory SQLite db via the sqlite3 CLI. SETUP
   (trusted DDL/seed SQL) runs first. Returns the decoded rows (a list of (%map ...)),
   '() for no rows, or (:deny reason) for a non-read-only query / (:error text)."
  (let ((reason (%sql-guard query)))
    (if reason
        (list :deny reason)
        (let* ((q (string-right-trim '(#\; #\Space #\Newline #\Tab #\Return)
                                     (string-trim '(#\Space #\Newline #\Tab #\Return) query)))
               (sql (format nil "~A~%~A~%;~%" setup q))
               (out (make-string-output-stream))
               (err (make-string-output-stream)))
          (handler-case
              (let ((proc (sb-ext:with-timeout timeout
                            (sb-ext:run-program "sqlite3" (list "-json" ":memory:")
                                                :search t
                                                :input (make-string-input-stream sql)
                                                :output out :error err))))
                (cond
                  ((null proc) (list :error "sqlite3 not available"))
                  ((not (eql 0 (sb-ext:process-exit-code proc)))
                   (list :error (string-trim '(#\Space #\Newline)
                                             (get-output-stream-string err))))
                  (t (let ((text (string-trim '(#\Space #\Newline) (get-output-stream-string out))))
                       (if (zerop (length text))
                           '()                                  ; query ran, no rows
                           (or (ignore-errors (json-decode text)) (list :error text)))))))
            (sb-ext:timeout () (list :error "timeout"))
            (error (e) (list :error (princ-to-string e))))))))

(defun sql-tool (&key (setup "") doc)
  "A TOOL wrapping read-only SQL eval over a trusted in-memory schema (SETUP seeds it).
   The model writes (sql \"SELECT ...\"); Lisp seeds the schema, runs it read-only, reads
   rows back. A DECLARATIVE eval target alongside the functional host + Wolfram."
  (make-tool :name 'sql
             :fn (lambda (q) (sql-eval q :setup setup))
             :doc (or doc "Run a read-only SQL SELECT, e.g. (sql \"SELECT name FROM city WHERE pop>20\")")))
