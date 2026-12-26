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
(defvar *hiai-url* "http://127.0.0.1:8100"
  "Base URL of the hiai-core service (knowledge base, models, skills, tools).")

(defstruct openai-model
  (url "http://127.0.0.1:8080/v1")
  (id :auto)
  (max-tokens 2048)
  (resolved-id nil)
  (resolved-at 0)
  (lock (sb-thread:make-mutex :name "ailisp-openai-model")))

(defun %tokenize-model-tag (s)
  "Split model name/label/path S into lowercase alphanumeric tokens for fuzzy matching."
  (let ((tokens '()) (buf (make-string-output-stream)))
    (flet ((flush ()
             (let ((tok (get-output-stream-string buf)))
               (when (plusp (length tok)) (push (string-downcase tok) tokens)))))
      (loop for ch across (or s "") do
        (if (alphanumericp ch)
            (write-char ch buf)
            (flush)))
      (flush))
    (nreverse tokens)))

(defun %non-chat-model-id-p (id)
  (let ((low (string-downcase (or id ""))))
    (some (lambda (bad) (search bad low))
          '("-tts" "tts-" "-asr" "asr-" "embed" "whisper" "breeze-tts" "omnivoice" "fishaudio"))))

(defun %pick-model-id (entries &optional hiai-models-resp)
  "Choose the active chat model ID from /v1/models ENTRIES:
   1. Explicit `loaded: true` entry (mlx_vlm.server / LM Studio).
   2. Best token-overlap match against hiai-core (:8100/models) `current: true` chat model.
   3. Last local-path entry (`/...`) appended by mlx_lm.server for its CLI --model.
   4. First non-TTS/ASR/embedding entry, else first entry, else \"default\"."
  (when (null entries) (return-from %pick-model-id "default"))
  ;; 1. Explicit loaded=true
  (let ((loaded (find-if (lambda (e) (eq (%mget e "loaded") t)) entries)))
    (when loaded (return-from %pick-model-id (%mget loaded "id"))))
  ;; 2. Match hiai-core /models current chat model
  (let* ((cmodels (and hiai-models-resp (%mget hiai-models-resp "chat_models")))
         (cur-name (and hiai-models-resp (%dig hiai-models-resp "current" "chat")))
         (cur-entry (or (find-if (lambda (cm) (eq (%mget cm "current") t)) cmodels)
                        (and cur-name
                             (find-if (lambda (cm) (string-equal (%mget cm "name") cur-name))
                                      cmodels))))
         (want-toks (and cur-entry
                         (remove-if (lambda (tok)
                                      (member tok '("mlx" "vlm" "moe" "coder" "chat" "text")
                                              :test #'string=))
                                    (remove-duplicates
                                     (append (%tokenize-model-tag (%mget cur-entry "name"))
                                             (%tokenize-model-tag (%mget cur-entry "label")))
                                     :test #'string=)))))
    (when want-toks
      (let ((best-id nil) (best-score 0))
        (dolist (e entries)
          (let* ((id (%mget e "id"))
                 (id-low (string-downcase (or id "")))
                 (score (count-if (lambda (tok) (search tok id-low)) want-toks)))
            (when (> score best-score)
              (setf best-score score best-id id))))
        (when (and best-id (>= best-score 2))
          (return-from %pick-model-id best-id)))))
  ;; 3. Local filesystem path entry (mlx_lm.server appends CLI --model path at the end)
  (let ((local-paths (remove-if-not (lambda (e)
                                      (let ((id (%mget e "id")))
                                        (and (stringp id) (plusp (length id))
                                             (char= (char id 0) #\/)
                                             (not (%non-chat-model-id-p id)))))
                                    entries)))
    (when local-paths
      (return-from %pick-model-id (%mget (car (last local-paths)) "id"))))
  ;; 4. First non-TTS/ASR/embedding model
  (let ((chat-cand (find-if-not (lambda (e) (%non-chat-model-id-p (%mget e "id"))) entries)))
    (or (and chat-cand (%mget chat-cand "id"))
        (%mget (first entries) "id")
        "default")))

(defun %openai-resolve-id (m)
  "Resolve the model id to send. Explicit string IDs are used directly; :auto queries
   /v1/models (+ hiai-core /models when available) with a 5-second TTL cache so switching
   models in hiai-core takes effect automatically without restarting the Lisp session."
  (sb-thread:with-mutex ((openai-model-lock m))
    (let ((id (openai-model-id m)))
      (if (and (stringp id) (not (string-equal id "default")))
          id
          (let ((now (get-universal-time)))
            (if (and (openai-model-resolved-id m)
                     (< (- now (openai-model-resolved-at m)) 5))
                (openai-model-resolved-id m)
                (let* ((resp (ignore-errors
                               (json-decode (%curl-get (concatenate 'string (openai-model-url m) "/models")))))
                       (entries (and resp (%mget resp "data")))
                       (hiai (and entries
                                  (not (find-if (lambda (e) (eq (%mget e "loaded") t)) entries))
                                  (ignore-errors
                                    (json-decode (%curl-get (concatenate 'string *hiai-url* "/models"))))))
                       (rid (%pick-model-id entries hiai)))
                  (setf (openai-model-resolved-id m) rid
                        (openai-model-resolved-at m) now)
                  rid)))))))

(defvar *param-unset* '#:unset)
(defvar *auto-seed* 0 "Monotonic counter mixed into per-call seeds when temp > 0 and :seed is unset.")
(defvar *auto-seed-lock* (sb-thread:make-mutex :name "ailisp-auto-seed"))
(defparameter *param-map*
  '((:top-p "top_p") (:top-k "top_k") (:min-p "min_p") (:seed "seed") (:stop "stop")
    (:presence-penalty "presence_penalty") (:frequency-penalty "frequency_penalty")
    (:repeat-penalty "repeat_penalty"))
  "Optional sampling params forwarded from :params to the OpenAI request when present.")

(defun %next-auto-seed ()
  "Return a fresh positive 31-bit integer seed so local MLX servers (which reuse a fixed
   default RNG seed when `seed` is omitted) actually sample diversely when temperature > 0."
  (sb-thread:with-mutex (*auto-seed-lock*)
    (incf *auto-seed*)
    (1+ (mod (+ (* *auto-seed* 2654435761) (get-internal-real-time)) 2147483646))))

(defun %openai-params (params m)
  "Build the request param alist: model/temp/max_tokens always, plus any optional
   sampling params (top_p/top_k/min_p/seed/stop/penalties) present in PARAMS.
   When temperature > 0 and :seed is omitted, supply a fresh seed so backends with a fixed
   default seed (e.g. mlx_lm/mlx_vlm) still produce stochastic samples."
  (let* ((temp (or (getf params :temp) 0))
         (acc (list (cons "max_tokens" (or (getf params :max-tokens) (openai-model-max-tokens m)))
                    (cons "temperature" temp))))
    (loop for (key name) in *param-map*
          for v = (getf params key *param-unset*)
          unless (eq v *param-unset*) do (push (cons name v) acc))
    (when (and (numberp temp) (plusp temp)
               (eq (getf params :seed *param-unset*) *param-unset*))
      (push (cons "seed" (%next-auto-seed)) acc))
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
