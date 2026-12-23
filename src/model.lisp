;;;; ailisp model layer -- model-agnostic provider abstraction.
;;;; A model is a value; CHAT is the raw boundary: (chat model messages &key params)
;;;; -> (values content tokens). Adapters (defmethod CHAT):
;;;;   - mock-model   : scripted responses (deterministic tests; no network)
;;;;   - openai-model : OpenAI-compatible HTTP (hiai-core's local server on :8080)
;;;; CALL-MODEL is a thin prompt+system shim over CHAT (for bench code). Message
;;;; assembly (prompt/system/context/history/skills -> messages) lives in ai.lisp.
(in-package :ailisp)

(defvar *model* nil "Default model used by AI when :model is omitted.")
(defvar *last-usage* nil "Completion tokens reported by the most recent model call, or NIL.")
(defvar *http-timeout* 120 "Maximum seconds for curl HTTP requests.")

;;; ---- minimal RFC 8259 JSON encoder / decoder + map helpers ----

(defun %mget (map key)
  "Get KEY (string or keyword) from a (%map ...) form produced by json-decode."
  (when (and (consp map) (sym= (car map) "%MAP"))
    (loop for (k v) on (cdr map) by #'cddr
          when (equal k key) return v)))

(defun %dig (map &rest keys)
  "Walk a json-decoded structure: %map by string key, list by 0-based index."
  (dolist (k keys map)
    (setf map (cond ((integerp k) (nth k map))
                    (t (%mget map k))))))

(defun %jenc-str (str s)
  "Write STR as an RFC 8259 JSON string, escaping quotes, backslashes, and all <0x20 controls."
  (write-char #\" s)
  (loop for ch across str
        for code = (char-code ch) do
    (case ch
      (#\" (write-string "\\\"" s))
      (#\\ (write-string "\\\\" s))
      (#\Newline (write-string "\\n" s))
      (#\Return  (write-string "\\r" s))
      (#\Tab     (write-string "\\t" s))
      (#\Backspace (write-string "\\b" s))
      (#\Page    (write-string "\\f" s))
      (t (if (< code #x20)
             (format s "\\u~4,'0X" code)
             (write-char ch s)))))
  (write-char #\" s))

(defun %jenc (x s)
  (cond
    ((eq x :false) (write-string "false" s))
    ((eq x :true)  (write-string "true" s))
    ((eq x :null)  (write-string "null" s))
    ((eq x :emptyobj) (write-string "{}" s))
    ((eq x :emptyarr) (write-string "[]" s))
    ((null x) (write-string "[]" s))
    ((stringp x) (%jenc-str x s))
    ((integerp x) (format s "~D" x))
    ((numberp x) (format s "~F" x))
    ((and (consp x) (consp (car x)) (stringp (caar x)))   ; alist object
     (write-char #\{ s)
     (loop for (k . v) in x for first = t then nil
           do (unless first (write-char #\, s))
              (%jenc-str k s) (write-char #\: s) (%jenc v s))
     (write-char #\} s))
    ((listp x)                                            ; array
     (write-char #\[ s)
     (loop for e in x for first = t then nil
           do (unless first (write-char #\, s)) (%jenc e s))
     (write-char #\] s))
    (t (%jenc-str (princ-to-string x) s))))

(defun json-encode (x)
  (with-output-to-string (s) (%jenc x s)))

(defun json-decode (string)
  (let ((i 0) (n (length string)))
    (labels ((peek () (when (< i n) (char string i)))
             (next () (prog1 (char string i) (incf i)))
             (ws () (loop while (and (< i n) (member (peek) '(#\Space #\Tab #\Newline #\Return)))
                          do (incf i)))
             (val ()
               (ws)
               (let ((c (peek)))
                 (cond ((null c) (error "json: unexpected EOF"))
                       ((char= c #\{) (obj))
                       ((char= c #\[) (arr))
                       ((char= c #\") (str))
                       ((or (digit-char-p c) (char= c #\-)) (num))
                       ((char= c #\t) (incf i 4) t)
                       ((char= c #\f) (incf i 5) :false)
                       ((char= c #\n) (incf i 4) :null)
                       (t (error "json: bad char ~A" c)))))
             (obj ()
               (next) (ws)
               (let ((acc nil))
                 (unless (char= (peek) #\})
                   (loop
                     (ws) (let ((k (str))) (ws) (next) ; key then ':'
                            (push k acc) (push (val) acc))
                     (ws) (if (char= (peek) #\,) (next) (return))))
                 (ws) (next)                            ; consume }
                 (cons '%map (nreverse acc))))
             (arr ()
               (next) (ws)
               (let ((acc nil))
                 (unless (char= (peek) #\])
                   (loop (push (val) acc) (ws)
                         (if (char= (peek) #\,) (next) (return))))
                 (ws) (next)
                 (nreverse acc)))
             (hex4 () (prog1 (parse-integer string :start i :end (+ i 4) :radix 16)
                        (incf i 4)))
             (str ()
               (next)
               (with-output-to-string (o)
                 (loop for c = (next) until (char= c #\")
                       do (if (char= c #\\)
                              (let ((e (next)))
                                (case e
                                  (#\n (write-char #\Newline o))
                                  (#\t (write-char #\Tab o))
                                  (#\r (write-char #\Return o))
                                  (#\b (write-char (code-char 8) o))
                                  (#\f (write-char (code-char 12) o))
                                  (#\u (let ((cp (hex4)))
                                         (when (<= #xD800 cp #xDBFF)        ; surrogate pair
                                           (incf i 2)                        ; skip "\u"
                                           (setf cp (+ #x10000 (ash (- cp #xD800) 10)
                                                       (- (hex4) #xDC00))))
                                         (write-char (code-char cp) o)))
                                  (t (write-char e o))))
                              (write-char c o)))))
             (num ()
               (let ((start i))
                 (loop while (and (< i n) (or (digit-char-p (peek))
                                              (member (peek) '(#\- #\+ #\. #\e #\E))))
                       do (incf i))
                 (let ((tok (subseq string start i)))
                   (if (or (find #\. tok) (find #\e tok) (find #\E tok))
                       (let ((*read-eval* nil)) (read-from-string tok))
                       (parse-integer tok))))))
      (prog1 (val) (ws)))))

;;; ---- HTTP transport via curl (stdin-piped body + bounded timeouts) ----

(defun %curl-json (url body)
  "POST BODY (a JSON string) to URL via curl stdin (@-); avoids ARG_MAX limits and
   process-table argument exposure, with connection and request timeouts."
  (with-output-to-string (out)
    (with-input-from-string (in body)
      (sb-ext:run-program
       "curl" (list "-s" "--connect-timeout" "5"
                    "--max-time" (princ-to-string *http-timeout*)
                    "-X" "POST" url
                    "-H" "Content-Type: application/json"
                    "--data-binary" "@-")
       :search t :input in :output out :error nil :external-format :utf-8))))

(defun %curl-get (url)
  "GET URL via curl with timeout; return response body string."
  (with-output-to-string (out)
    (sb-ext:run-program
     "curl" (list "-s" "--connect-timeout" "5"
                  "--max-time" (princ-to-string *http-timeout*) url)
     :search t :output out :error nil :external-format :utf-8)))

(defun %curl-get-q (url &rest params)
  "GET URL with query PARAMS (plist of name value), url-encoded by curl -G."
  (with-output-to-string (out)
    (sb-ext:run-program
     "curl" (append (list "-s" "--connect-timeout" "5"
                          "--max-time" (princ-to-string *http-timeout*) "-G" url)
                    (loop for (k v) on params by #'cddr
                          append (list "--data-urlencode" (format nil "~A=~A" k v))))
     :search t :output out :error nil :external-format :utf-8)))

;;; ---- polymorphic CHAT boundary ----

(defgeneric chat (model messages &key params))

(defun %msg (role content) (list (cons "role" role) (cons "content" content)))

;;; ---- mock (scripted; deterministic tests, thread-safe, no network) ----
(defstruct mock-model
  (responses nil)
  (idx 0)
  (calls 0)
  (lock (sb-thread:make-mutex :name "ailisp-mock-model")))

(defmethod chat ((m mock-model) messages &key params)
  (declare (ignore messages params))
  (sb-thread:with-mutex ((mock-model-lock m))
    (incf (mock-model-calls m))
    (prog1 (nth (mock-model-idx m) (mock-model-responses m))
      (incf (mock-model-idx m)))))

;;; ---- call-model: thin back-compat shim (prompt+system -> 2 messages -> chat) ----
(defun call-model (model prompt &key system params into)
  (declare (ignore into))
  (chat model (append (when system (list (%msg "system" system))) (list (%msg "user" prompt)))
        :params params))

;;; ---- OpenAI-compatible chat (hiai-core's local MLX/llama server on :8080) ----
(defstruct openai-model
  (url "http://127.0.0.1:8080/v1")
  (id :auto)
  (max-tokens 2048)
  (lock (sb-thread:make-mutex :name "ailisp-openai-model")))

(defun %openai-resolve-id (m)
  "Resolve the model id to send. :auto queries /v1/models once and caches thread-safely."
  (sb-thread:with-mutex ((openai-model-lock m))
    (let ((id (openai-model-id m)))
      (if (and (stringp id) (not (string-equal id "default")))
          id
          (let* ((resp (ignore-errors
                         (json-decode (%curl-get (concatenate 'string (openai-model-url m) "/models")))))
                 (rid (and resp (%dig resp "data" 0 "id"))))
            (setf (openai-model-id m) (or rid "default")))))))

(defvar *param-unset* '#:unset)
(defparameter *param-map*
  '((:top-p "top_p") (:top-k "top_k") (:min-p "min_p") (:seed "seed") (:stop "stop")
    (:presence-penalty "presence_penalty") (:frequency-penalty "frequency_penalty")
    (:repeat-penalty "repeat_penalty"))
  "Optional sampling params forwarded from :params to the OpenAI request when present.")

(defun %openai-params (params m)
  "Build the request param alist: model/temp/max_tokens always, plus any optional
   sampling params (top_p/top_k/min_p/seed/stop/penalties) present in PARAMS."
  (let ((acc (list (cons "max_tokens" (or (getf params :max-tokens) (openai-model-max-tokens m)))
                   (cons "temperature" (or (getf params :temp) 0)))))
    (loop for (key name) in *param-map*
          for v = (getf params key *param-unset*)
          unless (eq v *param-unset*) do (push (cons name v) acc))
    acc))

(defmethod chat ((m openai-model) messages &key params)
  (let* ((req (json-encode (list* (cons "model" (%openai-resolve-id m))
                                  (cons "messages" messages)
                                  (cons "stream" :false)
                                  (%openai-params params m))))
         (resp (%curl-json (concatenate 'string (openai-model-url m) "/chat/completions") req))
         (parsed (ignore-errors (json-decode resp)))
         (usage (and parsed (or (%dig parsed "usage" "completion_tokens")
                                (%dig parsed "usage" "total_tokens")))))
    (setf *last-usage* usage)
    (values (and parsed (%dig parsed "choices" 0 "message" "content")) usage)))
