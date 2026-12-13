;;;; compatibility.lisp --- local Codex Responses/SSE compatibility policy.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defun version-parts (text)
  "Canonical stable x.y.z only. Never copy a suffix, URL or header fragment."
  (and (stringp text) (<= (length text) 15)
       (cl-ppcre:scan "\\A0\\.(?:0|[1-9][0-9]{0,2})\\.(?:0|[1-9][0-9]?)\\z" text)
       (mapcar #'parse-integer (uiop:split-string text :separator "."))))

(defun version< (a b &aux (a (version-parts a)) (b (version-parts b)))
  (and a b (loop for x in a for y in b unless (= x y) return (< x y))))

(defun supported-release-p (version)
  ;; Only the range covered by this client's Responses/SSE checks.
  (and (version-parts version) (not (version< "0.201.0" version))))

(defvar *release* (cons +client-version+ "built-in"))

(defun select-release ()
  "Select once at startup. Never send or display a malformed override."
  (let ((configured (setting :client-version)))
    (setf *release*
          (cond ((zerop (length configured)) (cons +client-version+ "built-in"))
                ((and (supported-release-p configured) (not (version< configured +client-version+)))
                 (cons configured "explicit"))
                (t (cons +client-version+ "override rejected"))))))

(defun client-version () (car *release*))
