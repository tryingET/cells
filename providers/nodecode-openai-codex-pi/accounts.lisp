;;;; accounts.lisp --- explicit, read-only discovery in a separate namespace.
;;;; SPDX-License-Identifier: MIT

(defpackage #:nodecode-openai-codex-pi
  (:use #:cl)
  (:local-nicknames (#:oc #:nodecode-openai-codex)))

(in-package #:nodecode-openai-codex-pi)
(nlk:define-peripheral openai-codex-pi :not-running t)

(defparameter +key+ "nodecode-openai-codex-pi")
(defparameter +endpoint+ (concatenate 'string oc::+listing-base+ "/responses"))
(defvar *scan-lock* (bt2:make-lock :name "Codex subscription discovery"))
(defvar *enabled* nil)
(defvar *slots* nil "The published (provider . exact-store-key) pairs. Never contains credentials.")

(defun codex-key-p (id)
  (and (stringp id) (<= (length id) 80)
       (cl-ppcre:scan "\\Aopenai-codex(?:-[1-9][0-9]*)?\\z" id)))

(defun reserved-p (provider)
  ;; A separately configured provider always keeps its own name.
  (and *enabled* (stringp provider) (uiop:string-prefix-p "pi-" provider)
       (codex-key-p (subseq provider 3)) (not (nle::configured-provider-entry provider))))

(defun slot (provider)
  (and (reserved-p provider) (cdr (assoc provider *slots* :test #'equal))))

(defstruct route
  scope (ticket (oc::uuid)) (threads (make-hash-table :test 'equal :synchronized t)))

(defvar *routes* (make-hash-table :test 'equal)
  "One route per active alias. Only opaque tickets travel in a frozen configuration.")

(defun snapshot-route (provider)
  (bt2:with-lock-held (*scan-lock*)
    (values *slots* (gethash provider *routes*))))

(defun issue-ticket (provider scope inventory prior)
  "A late resolution cannot take over a refreshed slot or replace a newer login."
  (bt2:with-lock-held (*scan-lock*)
    (let ((current (gethash provider *routes*)))
      (unless (eq inventory *slots*) (nle::credential-fail "Pi inventory changed"))
      (cond ((and current (equal scope (route-scope current))) (route-ticket current))
            ((eq current prior)
             (route-ticket (setf (gethash provider *routes*) (make-route :scope scope))))
            (t (nle::credential-fail "Pi login superseded"))))))

(defun responses (next context &rest keys)
  "The native lane may key threads by chat alone. Keep the whole round,
including the response callbacks, in this Pi login's own thread table."
  (let* ((config (nle::compiled-turn-context-provider-config context))
         (ticket (and config (nle::credential-attribute config :pi-codex))))
    (unless ticket (return-from responses (apply next context keys)))
    (let* ((provider (nle::effective-provider-config-provider config))
           (route (nth-value 1 (snapshot-route provider))))
      (unless (and route (equal ticket (route-ticket route)) (slot provider)
                   (equal +endpoint+ (nle::effective-provider-config-endpoint config)))
        (nle::credential-fail "Pi Codex login changed. Select the account again."))
      (let ((oc::*threads* (route-threads route)))
        (apply next context keys)))))

(defun configured-path (key)
  (let ((text (setting key)))
    (unless (zerop (length text))
      (unless (uiop:absolute-pathname-p text)
        (nle::credential-fail "Pi paths must be absolute"))
      text)))

(defun call-helper (source probe)
  "Use a bounded private pipe. No grant in the argument vector or diagnostics."
  (let ((request (nlk:json-object :opt "packageRoot" (configured-path :package-dir)
                                  :opt "path" (configured-path :auth-file)
                                  :when (eq source :discover) "discover" t
                                  :when (stringp source) "provider" source
                                  :when probe "probe" t)))
    (multiple-value-bind (output errors status)
        (handler-case
            (nlk:run-bounded
             (list "node" (namestring (asdf:system-relative-pathname +key+ "pi-auth.mjs")))
             :input (nlk:encode-json-object request) :seconds (if (eq source :discover) 10 120)
             :error-output nil)
          (error () (nle::credential-fail "Pi helper could not start")))
      (declare (ignore errors))
      (unless (eql status 0)
        (nle::credential-fail "Pi unavailable. Check the package directory and sign-in."))
      (or (ignore-errors (let ((answer (nlk:decode-json output))) (and (hash-table-p answer) answer)))
          (nle::credential-fail "Invalid Pi helper reply")))))

(defun discover ()
  "Only at explicit startup or operator refresh. Nothing writes shared config."
  (let ((keys (nlk:json-value (call-helper :discover t) :array "accounts")))
    (unless keys (nle::credential-fail "Invalid Pi inventory"))
    (loop for key in (remove-duplicates (remove-if-not #'codex-key-p (coerce keys 'list)) :test #'equal)
          for provider = (concatenate 'string "pi-" key)
          unless (nle::configured-provider-entry provider) collect (cons provider key))))

(defun forget (slots)
  ;; Do not take a host lock while holding the scan lock.
  (dolist (pair slots)
    (when (nle::find-lane-by-name oc::+lane+ nil)
      (oc::forget-catalogue (car pair)))))

(defun refresh ()
  (let (prior)
    (bt2:with-lock-held (*scan-lock*)
      (when *enabled*
        (let ((fresh (discover)))
          (setf prior *slots* *slots* fresh)
          (clrhash *routes*))))
    ;; The same slot may have changed login. Re-list after an explicit refresh.
    (forget (union prior *slots* :test #'equal))))

(defun start ()
  (when (equal (setting :discovery) "on")
    (nle:on-stop (lambda ()
                   (let (prior)
                     (bt2:with-lock-held (*scan-lock*)
                       (setf prior *slots* *slots* nil *enabled* nil)
                       (clrhash *routes*))
                     (forget prior))))
    (setf *enabled* t)
    (handler-case (refresh)
      (nle:credential-error ()
        (nle:notice "Pi discovery unavailable. Check the package directory and try /codex-pi refresh."
                    :key +key+ :level :warning)
        (nle:on-stop (lambda () (nle:notice nil :key +key+)))))))

(defun command (args session)
  (declare (ignore session))
  (let ((text (string-trim '(#\Space #\Tab) (or args ""))))
    (cond ((not *enabled*) "Pi discovery is off. Set openai-codex-pi.discovery to on and restart.")
          ((string-equal text "refresh")
           (handler-case
               (progn (refresh) (nle:notice nil :key +key+)
                      (format nil "~d Pi Codex account~:p. Refresh /models." (length *slots*)))
             (nle:credential-error () "Pi discovery unavailable. Previous inventory retained.")))
          ((or (equal text "") (string-equal text "status"))
           (format nil "~d Pi Codex account~:p. Use /codex-pi refresh to rescan." (length *slots*)))
          (t "Use /codex-pi status or /codex-pi refresh."))))
