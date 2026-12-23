;;;; ailisp reader macros
;;;;   [a b c]   -> literal list   (a b c)        ; data-level list (JSON-style arrays / cases)
;;;;   {:k v ..} -> (%map :k v ..)                ; tagged map constructor / literal
;;;;   #t #f     -> T NIL
;;;;
;;;; Two readtables:
;;;;   *ailisp-data-readtable* : pure data sugar ([] {} #t #f ,=whitespace), NO active code-gen
;;;;                             dispatchers. Used by READ-SEXPR-SAFE when parsing untrusted model
;;;;                             outputs or test data files.
;;;;   *ailisp-readtable*      : user/REPL readtable; inherits data sugar and also hosts #L"..."
;;;;                             (registered in src/nl.lisp) for inline read-time NL synthesis.
(in-package :ailisp)

(defun sym= (s name)
  "True if S is a symbol whose name STRING-EQUALs NAME (package-insensitive)."
  (and (symbolp s) (string-equal (symbol-name s) name)))

(defun %map (&rest kvs)
  "Map constructor: in CODE position {:k v ...} => (%map :k v ...) builds the map
   value (keyword keys literal, values evaluated). Schemas use bare type-name
   symbols, so a schema literal is data -- quote it: '{:name string :age int}."
  (cons '%map kvs))

(defun %install-data-reader-macros (rt)
  (let ((*readtable* rt))
    (set-macro-character #\[
      (lambda (s c) (declare (ignore c)) (read-delimited-list #\] s t)))
    (set-macro-character #\] (get-macro-character #\)))
    (set-macro-character #\{
      (lambda (s c) (declare (ignore c)) (cons '%map (read-delimited-list #\} s t))))
    (set-macro-character #\} (get-macro-character #\)))
    (set-dispatch-macro-character #\# #\t
      (lambda (s c n) (declare (ignore s c n)) t))
    (set-dispatch-macro-character #\# #\f
      (lambda (s c n) (declare (ignore s c n)) nil))
    ;; Comma = whitespace (Clojure-style). LLMs write list/tuple args JSON-style
    ;; ([1, 2], (a, b)); without this they fail to read. `'` (quote) stays as-is.
    (set-syntax-from-char #\, #\Space))
  rt)

(defvar *ailisp-data-readtable* (%install-data-reader-macros (copy-readtable nil))
  "Safe data readtable ([] {} #t #f ,=space) without #L read-time synthesis.")

(defvar *ailisp-readtable* (copy-readtable *ailisp-data-readtable*)
  "Interactive / source readtable: data sugar plus #L (installed by src/nl.lisp).")
