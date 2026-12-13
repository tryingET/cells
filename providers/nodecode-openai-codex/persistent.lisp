;;;; persistent.lisp --- session preference and the Codex subscription turn budget.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defun persistent-status (session provider model)
  (let ((label (persistent-label session provider model))
        (clock (live-clock session (and (nlk:active-turn-p session) (nlk::session-head-turn-id session)))))
    (cond ((null label) "Persistent off")
          ((equal label "Persistent expired") "Persistent expired · child deadline reached.")
          ((equal label "Persistent paused")
           (format nil "Persistent paused · ~a. Check /models."
                   (or (nth-value 1 (persistent-offer provider model)) "selected account or model changed")))
          (t (format nil "Persistent on · ~a · ~a~%~a" model (limits-text (limits-plist session))
                     (if (and clock (nlk:json-value clock :integer "start"))
                         (progress-text session clock)
                         (let* ((choice (persistent-state session +persistent-key+))
                                (until (and choice (gethash "until" choice))))
                           (if until (format nil "Child deadline ~a" (utc-stamp until))
                               "24h per turn, renew after 12h"))))))))

(defun persistent-command (args session)
  (unless (and session (nlk:store-open-p))
    (return-from persistent-command "Open a chat first."))
  (let* ((text (string-trim '(#\Space #\Tab #\Newline #\Return) (or args "")))
         (choice (persistent-state session +persistent-key+))
         (off (or (string-equal text "off") (and choice (equal text ""))))
         (task (unless (or off (equal text "") (string-equal text "on")
                           (string-equal text "status")) text)))
    (multiple-value-bind (provider model) (nle::gateway-target session)
      (when (string-equal text "status")
        (return-from persistent-command (persistent-status session provider model)))
      (when (string-equal text "check")
        (return-from persistent-command (capability-text provider model)))
      (when (and choice (gethash "until" choice))
        (return-from persistent-command "This child is pinned. Stop it through the parent."))
      (when (and (>= (length text) 6) (string-equal text "limits" :end1 6)
                 (or (= (length text) 6) (find (char text 6) '(#\Space #\Tab #\Newline #\Return))))
        (return-from persistent-command
          (set-limits session (string-trim '(#\Space #\Tab #\Newline #\Return) (subseq text 6)))))
      (when (nlk:active-turn-p session)
        (return-from persistent-command "Stop the current turn before changing Persistent."))
      (if off
          (nlk:session-state-delete session +persistent-key+)
          (let ((scope (persistent-offer provider model)))
            (unless scope
              (return-from persistent-command
                (capability-text provider model)))
            (nlk:session-state-put
             session +persistent-key+
             (nlk:encode-json-object (nlk:json-object "session" session "provider" provider
                                                      "model" model "scope" scope)))))
      (nle::broadcast-model-changed session)
      (when task (nle:submit session task :source "persistent"))
      (persistent-status session provider model))))

(defun sleep-schema ()
  (nlk:json-object "type" "function" "name" +sleep-name+
                   "description" "Wait up to 12 hours. A steer or cancellation interrupts the wait."
                   "parameters" (nlk:json-object
                                 "type" "object" "additionalProperties" :false
                                 "required" #("seconds")
                                 "properties" (nlk:json-object
                                               "seconds" (nlk:json-object "type" "integer"
                                                                          "minimum" 1 "maximum" 43200)))))

(defun run-wait (turn generation seconds)
  (let ((end (+ (get-internal-real-time) (* seconds internal-time-units-per-second))))
    (loop
      (nlk:ensure-turn-not-cancelled turn)
      (unless (and generation (eq generation *wait-generation*)) (return "Persistent stopped."))
      (when (nlk:steer-parked-p turn) (return "Wait interrupted by user steering."))
      (let* ((meter (nle:turn)) (limit (getf (getf meter :budget) :seconds))
             (left (- end (get-internal-real-time))))
        (when (and limit (>= (getf meter :seconds) limit)) (return "Turn budget reached."))
        (when (<= left 0) (return "Timer expired."))
        (sleep (min 1 (/ left internal-time-units-per-second)))))))

(defun persistent-sleep (args)
  (let ((seconds (nlk:json-value args :integer "seconds"))
        (turn nle::*current-durable-turn*)
        (generation *wait-generation*))
    (unless (and turn (typep seconds '(integer 1 43200)) (= 1 (hash-table-count args)))
      (error "codex_sleep requires a live turn and integer seconds from 1 to 43200"))
    (with-wake seconds (lambda () (run-wait turn generation seconds)))))

(defvar *persistent-request* nil
  "Bound only around a primary provider call. An offered wait belongs to the winning config.")

(defun config-target (config)
  (list (nle::effective-provider-config-provider config)
        (nle::effective-provider-config-model config)
        (nle::credential-attribute config :catalogue-owner)))

(defun persistent-body (body context)
  (when (and *persistent-request* (not nle::*replay-request-json*))
    (setf (getf *persistent-request* :offer) nil)
    (let* ((config (nle::compiled-turn-context-provider-config context))
           (target (config-target config))
           (session (getf *persistent-request* :session))
           (turn (getf *persistent-request* :turn))
           (choice (getf *persistent-request* :choice)))
      (apply #'require-child-target choice turn target)
      (when (and (equal session (nle::compiled-turn-context-session-id context))
                 (persistent-match choice (first target) (second target)
                                   (apply #'persistent-offer target)))
        (let* ((now (persistent-time)) (clock (persistent-clock session turn now))
               (reasoning (nlk:copy-json-object (or (gethash "reasoning" body) (nlk:json-object))))
               (time (format nil "Persistent working deadline ~a. Current time ~a."
                             (utc-stamp (working-deadline session clock))
                             (utc-stamp now))))
          ;; Each stateless request regenerates the policy and clock, even
          ;; when the host reprojects history. Never edit memoized messages.
          (setf (getf *persistent-request* :managed) t
                (gethash "effort" reasoning) "disabled"
                (gethash "reasoning" body) reasoning
                (gethash "instructions" body)
                (format nil "~a~%~a" (or (gethash "instructions" body) "") +persistent-policy+)
                (gethash "input" body)
                (concatenate 'vector (gethash "input" body)
                             (vector (nlk:json-object "role" "developer" "content" time))))
          (when (and (eq nle::*turn-tools* t) (gethash "tools" body)
                     (not (equal "none" (gethash "tool_choice" body)))
                     (not (find +sleep-name+ (gethash "tools" body)
                                :key (lambda (tool) (gethash "name" tool)) :test #'equal)))
            (setf (gethash "tools" body) (concatenate 'vector (gethash "tools" body)
                                                       (vector (sleep-schema)))
                  (getf *persistent-request* :offer) target))))))
  body)

(defun persistent-dispatch (next context &rest keys)
  ;; COMPLETE and probes pass :ON-PART NIL. Tool-internal calls can inherit
  ;; the live turn, so positive identity and primary bindings are both needed.
  (let* ((session (nle::compiled-turn-context-session-id context))
         (live (and session (null keys) nle::*current-durable-turn*
                    (not nle::*executing-tool-call-id*)
                    (nle:turn)))
         (choice (and live (getf live :turn-id) (equal session (getf live :session-id))
                      (persistent-state session +persistent-key+)))
         (pinned (and choice (gethash "until" choice)))
         (nle::*failover* (and (not pinned) nle::*failover*))
         (*persistent-request* (and choice (list :session session :turn (getf live :turn-id)
                                                 :choice choice :offer nil))))
    (when pinned
      (let ((config (nle::compiled-turn-context-provider-config context)))
        (require-child-target choice (getf live :turn-id)
                              (nle::effective-provider-config-provider config)
                              (nle::effective-provider-config-model config))))
    (if (null choice)
        (apply next context keys)
        (multiple-value-bind (message usage finish metadata active) (apply next context keys)
          ;; Bind the tool only for the round that offered it. Keep the
          ;; pinned prompt, global registry and other sessions untouched.
          (when active
            (let* ((bindings (nle::compiled-turn-context-tool-bindings active))
                   (clean (if (find #'persistent-sleep bindings :key #'third)
                              (remove #'persistent-sleep bindings :key #'third) bindings))
                   (offer (getf *persistent-request* :offer)))
              (when (and offer (equal offer (config-target (nle::compiled-turn-context-provider-config active))))
                (let ((schema (sleep-schema)))
                  (push (list +sleep-name+ (list :description (gethash "description" schema)
                                                 :parameters (gethash "parameters" schema))
                              #'persistent-sleep)
                        clean)))
              (unless (eq clean bindings)
                (setf active (nle::record-with #'nle::make-compiled-turn-context active
                                               :tool-bindings clean)))))
          (values message usage finish metadata active)))))
