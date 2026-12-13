;;;; persistent-child.lisp --- explicit opt-in for one checked child session.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defun binding-facts (session)
  (when (and *wait-generation* (nlk:store-open-p))
    (multiple-value-bind (provider model) (nle::gateway-target session)
      (let* ((choice (persistent-state session +persistent-key+))
             (scope (persistent-offer provider model)))
        (when (and (persistent-match choice provider model scope)
                   (not (gethash "until" choice)))
          (let ((limits (limits-plist session)))
            (values (nlk::sha256-text
                     (nlk:encode-json-object (vector session provider model scope (limits-text limits))))
                    provider model scope limits)))))))

(defun persistent-binding (session)
  "Return only an opaque digest for child dispatch."
  (values (binding-facts session)))

(defun select-persistent-child (parent child binding deadline)
  "Pin a fresh detached child to the same selection and limits as its parent.
Reject intervening changes before the first goal can start."
  (multiple-value-bind (current provider model scope limits) (binding-facts parent)
    (let ((record (nlk:find-session child)))
      (unless (and current (equal current binding) (integerp deadline) (> deadline (persistent-time))
                   record (equal parent (nlk:durable-session-parent record))
                   (not (nlk:durable-session-anchor-turn-id record))
                   (not (nlk:events :session-id child :kind "turn.started" :as :exists))
                   (not (nlk:events :session-id child :kind "goal.set" :as :exists)))
        (return-from select-persistent-child nil)))
    (let ((settings (nlk:json-object "session" child)))
      (loop for (field . key) in +limit-fields+
            for value = (getf limits key)
            when value do (setf (gethash field settings) value))
      ;; The caller starts work only after a successful return. A crash before
      ;; that point can repeat these writes on the same unused child.
      (nlk:record-session-model-selection child :provider provider :model model)
      (nlk:session-state-put child +limits-key+ (nlk:encode-json-object settings) :history nil)
      (nlk:session-state-put
       child +persistent-key+
       (nlk:encode-json-object (nlk:json-object "session" child "provider" provider "model" model
                                                "scope" scope "until" deadline)) :history nil)
      t)))

(defun require-child-target (choice turn provider model &optional (owner nil owner-p))
  (alexandria:when-let (until (and choice (gethash "until" choice)))
    (unless (and (integerp until) (> until (persistent-time))
                 (persistent-match choice provider model
                                   (if owner-p (persistent-offer provider model owner)
                                       (persistent-offer provider model))))
      (error 'nlk:turn-cancelled-condition :turn-id turn
             :reason "Persistent child deadline or Codex selection changed."))))
