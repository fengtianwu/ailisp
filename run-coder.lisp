;;;; Two-phase contract-driven EDA Coding Agent CLI (ailisp + hiai-core).
;;;; Usage:
;;;;   sbcl --script run-coder.lisp [--ws DIR] [--task TEXT] [--contract FILE] [--steps N] [--wall SEC] [--budget TOK] [--at TIME] [--deadline TIME] [--email ADDR] [--bg] [--confirm] [--strict]
;;;;   make code WS=./work
;;;;   make code WS=./work TASK="写个脚本合并 CDL 网表里的串并联 MOS" EMAIL=you@example.com
;;;;   make code WS=./work CONTRACT=./work/.ailisp-contract.lisp AT="23:00" EMAIL=you@example.com BG=1
;;;;   make code WS=./work WALL=180 BUDGET=25000  # override contract SLA time/token limits
;;;;   make code WS=./work STRICT=1               # detach local-model compat shims (*coder-compat* = nil)
(setf sb-impl::*default-external-format* :utf-8)

(require :asdf)
(let* ((root (make-pathname :name nil :type nil
                            :defaults (or *load-pathname* *default-pathname-defaults*))))
  (pushnew root asdf:*central-registry* :test #'equal)
  (handler-bind ((warning #'muffle-warning))
    (asdf:load-system "ailisp" :verbose nil)))

(in-package :ailisp)

(defun %parse-cli-args (argv)
  (let ((ws ".") (task nil) (contract nil) (steps nil) (wall nil) (budget nil)
        (at nil) (deadline nil) (email nil) (bg nil) (exec-now nil)
        (confirm nil) (strict nil) (i 0) (n (length argv)))
    (loop while (< i n) do
      (let ((a (nth i argv)))
        (cond
          ((or (string= a "--ws") (string= a "-w"))
           (when (< (1+ i) n) (setf ws (nth (1+ i) argv)) (incf i)))
          ((or (string= a "--task") (string= a "-t"))
           (when (< (1+ i) n) (setf task (nth (1+ i) argv)) (incf i)))
          ((or (string= a "--contract") (string= a "-c"))
           (when (< (1+ i) n) (setf contract (nth (1+ i) argv)) (incf i)))
          ((string= a "--steps")
           (when (< (1+ i) n) (setf steps (parse-integer (nth (1+ i) argv) :junk-allowed t)) (incf i)))
          ((string= a "--wall")
           (when (< (1+ i) n) (setf wall (parse-integer (nth (1+ i) argv) :junk-allowed t)) (incf i)))
          ((string= a "--budget")
           (when (< (1+ i) n) (setf budget (parse-integer (nth (1+ i) argv) :junk-allowed t)) (incf i)))
          ((string= a "--at")
           (when (< (1+ i) n) (setf at (nth (1+ i) argv)) (incf i)))
          ((string= a "--deadline")
           (when (< (1+ i) n) (setf deadline (nth (1+ i) argv)) (incf i)))
          ((string= a "--email")
           (when (< (1+ i) n) (setf email (nth (1+ i) argv)) (incf i)))
          ((string= a "--bg")
           (setf bg t))
          ((string= a "--exec-now")
           (setf exec-now t))
          ((string= a "--confirm")
           (setf confirm t))
          ((string= a "--strict")
           (setf strict t))
          ((or (string= a "--help") (string= a "-h"))
           (format t "~&Usage: sbcl --script run-coder.lisp [--ws DIR] [--task TEXT] [--contract FILE] [--steps N] [--wall SEC] [--budget TOK] [--at TIME] [--deadline TIME] [--email ADDR] [--bg] [--confirm] [--strict]~%")
           (sb-ext:exit :code 0))))
      (incf i))
    (list :ws ws :task task :contract contract :steps steps :wall wall :budget budget
          :at at :deadline deadline :email email :bg bg :exec-now exec-now
          :confirm confirm :strict strict)))

(setf *model* (make-openai-model :max-tokens 6144))

(let* ((opts (%parse-cli-args (cdr sb-ext:*posix-argv*)))
       (ws (getf opts :ws))
       (task (getf opts :task))
       (contract (getf opts :contract))
       (steps (getf opts :steps))
       (wall (getf opts :wall))
       (budget (getf opts :budget))
       (at (getf opts :at))
       (deadline (getf opts :deadline))
       (email (getf opts :email))
       (bg (getf opts :bg))
       (exec-now (getf opts :exec-now))
       (confirm (getf opts :confirm))
       (*coder-compat* (if (getf opts :strict) nil *coder-compat*)))
  (multiple-value-bind (status summary report used)
      (code-agent :workspace ws
                  :request (and task (plusp (length task)) task)
                  :contract-file (and contract (plusp (length contract)) contract)
                  :max-steps steps
                  :max-wall-sec wall
                  :max-tokens-total budget
                  :effective-at at
                  :deadline deadline
                  :email email
                  :background bg
                  :exec-now exec-now
                  :confirm confirm
                  :verbose t)
    (format t "~&~%=== 交付结果: ~A (steps=~D) ===~%" status used)
    (when summary (format t "摘要: ~A~%" summary))
    (when report  (format t "~%~A~%" report))
    (sb-ext:exit :code (if (member status '(:ok :cancelled :scheduled)) 0 1))))
