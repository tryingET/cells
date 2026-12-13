;;;; persistent-badge.lisp --- expose the current selection to gateway clients.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defun persistent-target-json (next &rest keys &key session-id &allow-other-keys)
  (let* ((target (apply next keys)) (provider (nlk:json-value target :text "provider")))
    (when (and session-id provider)
      (alexandria:when-let (label (persistent-label session-id provider (nlk:json-value target :text "model")))
        (setf (gethash "codex_persistent" target) label)))
    target))
