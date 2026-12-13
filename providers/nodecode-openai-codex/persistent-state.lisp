;;;; persistent-state.lisp --- account capabilities and per-turn clock.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defparameter +persistent-key+ "openai-codex.persistent")
(defparameter +clock-key+ "openai-codex.persistent-clock")
(defparameter +sleep-name+ "codex_sleep")
(defvar *wait-generation* nil "Retire sleeping tool bodies when their cell stops.")
(defparameter +persistent-policy+
  "<persistent_mode>
Work through the user's goal and verify the outcome. Investigate failures and
improve weak results when another attempt can materially help. Keep outstanding
work and its next check in view across context changes. Follow running jobs to
completion. Prefer completion events. If only waiting remains, use codex_sleep
when offered. Keep the user informed during long tasks. A final answer ends the
turn. Finish when done or genuinely blocked. Respect user limits, cancellation,
permissions and host budgets. This working deadline grants no extra authority.
</persistent_mode>")

(defun persistent-state (session key)
  (when (and session (nlk:store-open-p))
    (alexandria:when-let (json (nlk:session-state-get session key))
      (let ((value (ignore-errors (nlk:decode-json json))))
        (and (hash-table-p value) (equal session (gethash "session" value)) value)))))

(defun persistent-support (state row)
  "Return only local explanations. Never echo text from a rejected listing."
  (cond ((catalogue-invalidation state) "listing invalidated")
        ((catalogue-failure state) "last refresh failed")
        ((not (catalogue-scope state)) "no account-bound listing")
        ((not row) "model absent from the listing")
        ((not (listed-row-p row)) "model hidden or needs another client version")
        ((not (find "persistent" (nlk:json-value row :array "efforts") :test #'equal))
         "persistent effort not advertised")
        ((not (and (eql 86400 (nlk:json-value row :integer "persistent_budget"))
                   (eql 43200 (nlk:json-value row :integer "persistent_refresh"))))
         "missing or unsupported renewal policy")))

(defun persistent-offer (provider model &optional (owner nil owner-p))
  (unless (and provider model (equal +lane+ (nle::configured-provider-lane provider)))
    (return-from persistent-offer (values nil "select a Codex account and model")))
  (let* ((state (read-catalogue provider))
         (snapshot (catalogue-snapshot state))
         (row (and snapshot (find model (snapshot-rows snapshot)
                                  :key (lambda (item) (gethash "id" item)) :test #'equal)))
         (reason (or (persistent-support state row)
                     (and owner-p (not (and owner (equal owner (catalogue-owner state))))
                          "credential changed"))))
    (values (unless reason (catalogue-scope state)) reason (provenance snapshot))))

(defun capability-text (provider model)
  (multiple-value-bind (scope reason source) (persistent-offer provider model)
    (if scope
        (format nil "Persistent available · ~a/~a · 24h, renewal after 12h · ~a listing"
                provider model source)
        (format nil "Persistent unavailable · ~a. Select a supporting account and refresh /models." reason))))

(defun persistent-match (choice provider model scope)
  (and choice scope (equal scope (gethash "scope" choice))
       (equal provider (gethash "provider" choice)) (equal model (gethash "model" choice))))

(defun persistent-time () (get-universal-time))

(defun persistent-label (session provider model)
  (alexandria:when-let (choice (persistent-state session +persistent-key+))
    (cond ((and (gethash "until" choice) (>= (persistent-time) (gethash "until" choice)))
           "Persistent expired")
          ((persistent-match choice provider model (persistent-offer provider model)) "Persistent")
          (t "Persistent paused"))))

(defun utc-stamp (time)
  (multiple-value-bind (second minute hour day month year) (decode-universal-time time 0)
    (format nil "~4,'0d-~2,'0d-~2,'0d ~2,'0d:~2,'0d:~2,'0d UTC"
            year month day hour minute second)))

(defun live-clock (session turn)
  (let ((clock (persistent-state session +clock-key+)))
    (when (and clock turn (equal turn (gethash "turn" clock))) clock)))

(defun persistent-clock (session turn now)
  ;; Renewal moves the working deadline only. Keep the original start and
  ;; request count even when the session is recovered in another process.
  (let* ((clock (live-clock session turn))
         (start (and clock (nlk:json-value clock :integer "start"))))
    (if (and start (< (- now start) 43200))
        clock
        (let ((fresh (or clock (nlk:json-object "session" session "turn" turn))))
          (setf (gethash "start" fresh) now
                (gethash "origin" fresh) (or (gethash "origin" fresh) start now))
          (nlk:session-state-put session +clock-key+ (nlk:encode-json-object fresh) :history nil)
          fresh))))
