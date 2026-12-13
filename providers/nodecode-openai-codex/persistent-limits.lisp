;;;; persistent-limits.lisp --- per-chat, opt-in limits and status for persistent turns.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defparameter +limits-key+ "openai-codex.persistent-limits")
(defparameter +limit-fields+ '(("seconds" . :seconds) ("tokens" . :tokens) ("requests" . :requests)
                               ("calls" . :calls)))
(defparameter +limit-help+
  "Use /persistent limits seconds=600 requests=16 tokens=100000 calls=30 (any subset replaces the limits), or /persistent limits clear.")

(defun limits-plist (session)
  (let ((data (persistent-state session +limits-key+)))
    (loop for (field . key) in +limit-fields+
          for n = (and data (nlk:json-value data :integer field))
          when (typep n '(integer 1 2147483647)) append (list key n))))

(defun limits-text (limits)
  (if limits
      (format nil "~{~a~^, ~}"
              (loop for (field . key) in +limit-fields+ for n = (getf limits key)
                    when n collect (format nil "~a=~d" field n)))
      "no extra limits"))

(defun parse-limits (args)
  (let ((result (nlk:json-object)))
    (dolist (word (uiop:split-string args :separator '(#\Space #\Tab #\Newline #\Return)))
      (unless (equal word "")
        (let* ((eq (position #\= word))
               (name (and eq (string-downcase (subseq word 0 eq))))
               (value (and eq (subseq word (1+ eq)))))
          (unless (and (assoc name +limit-fields+ :test #'equal) (not (gethash name result))
                       (<= 1 (length value) 10) (every #'digit-char-p value)
                       (<= 1 (parse-integer value) 2147483647))
            (return-from parse-limits nil))
          (setf (gethash name result) (parse-integer value)))))
    (and (plusp (hash-table-count result)) result)))

(defun set-limits (session args)
  (cond ((equal args ""))
        ((nlk:active-turn-p session) (return-from set-limits "Stop the turn before changing its limits."))
        ((string-equal args "clear") (nlk:session-state-delete session +limits-key+))
        (t (let ((data (parse-limits args)))
             (unless data (return-from set-limits +limit-help+))
             (setf (gethash "session" data) session)
             (nlk:session-state-put session +limits-key+ (nlk:encode-json-object data)))))
  (format nil "Persistent per turn · ~a. Host limits still apply.~@[~%~a~]"
          (limits-text (limits-plist session)) (and (equal args "") +limit-help+)))

(defun persisted-usage (session turn)
  "Use the same disjoint token counts as the host. Include billed voided attempts."
  (let ((tokens 0) (known nil) (estimated nil))
    (dolist (row (nlk:events :session-id session :turn-id turn :kind "turn.usage" :as :payloads))
      (when (nlk:json-value row :boolean "estimated") (setf estimated t))
      (dolist (field '("input-tokens" "output-tokens" "reasoning-tokens"))
        (alexandria:when-let (n (nlk:json-value row :integer field))
          (setf known t)
          (incf tokens n))))
    (values (and known tokens) estimated)))

(defun clock-elapsed (clock now)
  (max 0 (- now (or (nlk:json-value clock :integer "origin") (gethash "start" clock) now))))

(defun working-deadline (session clock)
  "Return the earliest bound and the next possible renewal, if it comes first."
  (let* ((start (gethash "start" clock)) (renew (+ start 43200))
         (choice (persistent-state session +persistent-key+))
         (until (and choice (gethash "until" choice)))
         (seconds (getf (limits-plist session) :seconds))
         (end (min (+ start 86400) (or until (+ start 86400))
                   (if seconds (+ (gethash "origin" clock start) seconds) (+ start 86400)))))
    (values end (and (< renew end) renew))))

(defun local-budget (base turn)
  ;; Budget advice is a host-wide hook. Never loosen prior limits, even :CALLS 0.
  (let* ((session (getf turn :session-id))
         (choice (persistent-state session +persistent-key+))
         (until (and choice (gethash "until" choice)))
         (limits (and choice (limits-plist session))))
    (when (or until limits)
      (multiple-value-bind (provider model) (nle::gateway-target session)
        (when (persistent-match choice provider model (persistent-offer provider model))
          (let* ((merged (copy-list base)) (id (getf turn :turn-id))
                 (clock (live-clock session id)))
            (dolist (key '(:seconds :tokens :calls))
              (alexandria:when-let (n (getf limits key))
                (let* ((spent (if (null clock) 0
                                  (case key
                                    (:seconds (clock-elapsed clock (persistent-time)))
                                    (:tokens (or (persisted-usage session id) 0))
                                    (:calls (nlk:events :session-id session :turn-id id
                                                        :kind "turn.tool_call_started" :as :count))
                                    (otherwise 0))))
                       (left (max (if (eq key :calls) 0 1) (- n spent))))
                  (setf (getf merged key) (min left (or (getf merged key) left))))))
            (when until
              (let ((left (max 1 (- until (persistent-time)))))
                (setf (getf merged :seconds) (min left (or (getf merged :seconds) left)))))
            (return-from local-budget merged)))))
    base))

(defun persistent-budget (next turn)
  ;; OPEN-LIVE-TURN drops all limits if advice signals. Preserve the host
  ;; answer even if optional account lookup is temporarily unavailable.
  (let ((base (funcall next turn)))
    (handler-case (local-budget base turn) (error () base))))

(defun reserve-request (session turn)
  "Reserve immediately before streaming. Keep attempts across retries and process loss."
  (let* ((clock (or (live-clock session turn) (error "Persistent turn clock unavailable.")))
         (limits (limits-plist session))
         (count (gethash "requests" clock 0))
         (now (persistent-time)))
    (flet ((stop (why)
             (error 'nlk:turn-cancelled-condition :turn-id turn
                    :reason (format nil "Persistent ~a limit reached." why))))
      (let* ((choice (persistent-state session +persistent-key+))
             (until (and choice (gethash "until" choice))))
        (when (and until (>= now until)) (stop "child time")))
      (alexandria:when-let (limit (getf limits :requests))
        (when (>= count limit) (stop "request")))
      (alexandria:when-let (limit (getf limits :seconds))
        (when (>= (clock-elapsed clock now) limit) (stop "time")))
      (alexandria:when-let (limit (getf limits :tokens))
        (when (>= (or (persisted-usage session turn) 0) limit) (stop "token"))))
    (setf (gethash "requests" clock) (1+ count))
    (nlk:session-state-put session +clock-key+ (nlk:encode-json-object clock) :history nil)))

;; A running wait belongs to this process. Never report a wake from a dead worker.
(defvar *wait-lock* (bt2:make-lock :name "Codex wait status"))
(defvar *waits* nil)

(defun next-wake (session turn)
  (bt2:with-lock-held (*wait-lock*)
    (loop with earliest = nil
          for (owner id until) in *waits*
          when (and (equal owner session) (equal id turn))
            do (setf earliest (min until (or earliest until)))
          finally (return earliest))))

(defun with-wake (seconds fn)
  (let* ((meter (nle:turn))
         (host-limit (getf (getf meter :budget) :seconds))
         (left (if host-limit (min seconds (max 0 (- host-limit (getf meter :seconds)))) seconds))
         (wait (list (getf meter :session-id) (getf meter :turn-id)
                     (+ (persistent-time) (ceiling left)))))
    (unwind-protect
         (progn (bt2:with-lock-held (*wait-lock*) (push wait *waits*)) (funcall fn))
      (bt2:with-lock-held (*wait-lock*) (setf *waits* (delete wait *waits*))))))

(defun progress-text (session clock)
  (let* ((id (gethash "turn" clock)) (now (persistent-time))
         (wake (next-wake session id)))
    (multiple-value-bind (end renew) (working-deadline session clock)
      (multiple-value-bind (tokens estimated) (persisted-usage session id)
        (format nil "~ds elapsed · ~ds left · ~d requests · ~a tokens~@[ · next wake ~a~]~%Deadline ~a~@[ · renew on a request from ~a~]"
                (clock-elapsed clock now) (max 0 (- end now)) (gethash "requests" clock 0)
                (if tokens (format nil "~a~d" (if estimated "~" "") tokens) "unknown")
                (and wake (utc-stamp wake)) (utc-stamp end) (and renew (utc-stamp renew)))))))
