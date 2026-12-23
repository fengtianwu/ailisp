;;;; ailisp demos -- edit the prompts and re-run: `make demo` (or sbcl --script demo.lisp)
;;;; Needs hiai-core running with a chat model loaded.
(setf sb-impl::*default-external-format* :utf-8)
(let ((root (or *load-pathname* *default-pathname-defaults*)))
  (dolist (f '("src/package" "src/reader" "src/schema" "src/model" "src/skills"
               "src/ai" "src/safe-eval" "src/agent" "src/repel" "src/rag"
               "src/build" "src/patterns" "src/wolfram"))
    (load (merge-pathnames (concatenate 'string f ".lisp") root))))
(in-package :ailisp)
(setf *model* (make-openai-model))            ; -> hiai-core chat server :8080
;; NOTE: schemas here are written as '(%map :k type ...) -- the {...} reader sugar
;; can't be used in source files loaded with the standard CL readtable (where comma
;; is backquote-unquote). {...} is active in `make repl` and model output / data.

(defmacro demo (label &body body)
  `(progn (format t "~&~%========== ~A ==========~%" ,label) ,@body (finish-output)))

;;; 1) Structured extraction (schema-constrained + validated)  -- change the text/schema
(demo "1. 结构化抽取"
  (let ((r (ai "从这句话抽取信息:李雷今年28岁,是一名机械工程师, 住在上海, 是安徽人。"
               :into '(%map :name string :age int :job string :city string))))
    (format t "=> ~S~%" r)))

;;; 2) Classify / judge into a schema  -- change the comment + categories
(demo "2. 情绪分类"
  (let ((r (ai "判断这条评论的情绪(positive / negative / neutral 之一):这手机真便宜了。"
               :into '(%map :sentiment string :reason string))))
    (format t "=> ~S~%" r)))

;;; 3) plan-execute: NL -> ONE Common Lisp s-expr program -> safe-eval (with self-heal)
(let ((tools (list (make-tool :name 'get_cities
                              :fn (lambda () (list "北京" "上海" "广州" "深圳"))
                              :doc "无参调用 (get_cities)，返回城市名列表")
                   (make-tool :name 'get_population
                              :fn (lambda (c)
                                    (cond ((search "北京" c) 22) ((search "上海" c) 25)
                                          ((search "广州" c) 19) ((search "深圳" c) 18) (t 0)))
                              :doc "传入城市名字符串，如 (get_population \"北京\")，返回人口(百万)"))))
  (demo "3. plan-execute(模型写程序,我们求值)"
    (let ((q "人口不超过 20 的城市是那几个?"))                    ; <- 改这里
      (multiple-value-bind (val repairs)
          (repel q tools :max-repairs 2 :verbose t)
        (format t "问题: ~A~%求值结果 => ~S   (自愈重试 ~A 次)~%" q val repairs)))))

;;; 4) ReAct agent (tool-use = eval, agent = REPL)  -- change goal/tools
(demo "4. ReAct agent"
  (let ((tools (list (make-tool :name 'get_weather
                                :fn (lambda (c) (if (search "北京" c) "晴 26C" "多云 22C"))
                                :doc "查某城市今天天气，参数为双引号城市名字符串，如 (get_weather \"北京\")"))))
    (multiple-value-bind (ans calls transcript) (react "北京今天适合穿毛衣吗?" tools :max-steps 4)
      (format t "=> ~A   (~A 次工具调用)~%transcript:~%~A~%" ans calls transcript))))

(format t "~&~%(改 demo.lisp 里的提示词/问题再跑 `make demo`;或 `make repl` 进交互。)~%")
