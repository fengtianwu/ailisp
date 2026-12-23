;;;; Interactive ailisp REPL:  make repl
;;;; (Note: CL:LOAD dynamically unwinds *PACKAGE* and *READTABLE* on return, so Makefile
;;;; switches to :AILISP and *AILISP-READTABLE* via --eval right after loading this file.)
(setf sb-impl::*default-external-format* :utf-8)
(let ((root (or *load-pathname* *default-pathname-defaults*)))
  (dolist (f '("src/package" "src/reader" "src/schema" "src/model" "src/skills"
               "src/ai" "src/safe-eval" "src/agent" "src/repel" "src/rag"
               "src/build" "src/patterns" "src/wolfram" "src/sql" "src/intent"
               "src/fallback" "src/parallel" "src/nl" "src/replay" "src/mcp"
               "src/skill" "src/skill-agent" "src/search"))
    (load (merge-pathnames (concatenate 'string f ".lisp") root))))

(setf ailisp:*model* (ailisp:make-openai-model))

(format t "~&~%ailisp REPL ready (package AILISP, model = hiai-core :8080). Try:~%~%~
  (ai \"抽取姓名年龄:王芳 31 岁\" :into '{:name string :age int})~%~
  (llm \"用一句话总结:...你的文本...\")~%~
  (rag \"What does the SKILL function lessp do?\")        ; needs KB (:8100)~%~
  (kb-search \"lessp\" :k 3)~%~
  (* 100 #L\"the number of days in a non-leap year\")~%~%~
  ; exit REPL: (sb-ext:exit) or Ctrl+D~%~%")
