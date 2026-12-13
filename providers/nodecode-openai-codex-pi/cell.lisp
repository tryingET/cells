;;;; cell.lisp --- Pi subscriptions as separate accounts on the Codex lane.
;;;; SPDX-License-Identifier: MIT

(in-package #:nodecode-openai-codex-pi)

(defun inventory (next &rest keys)
  (unless *slots* (return-from inventory (apply next keys)))
  (multiple-value-bind (ids rows) (apply next keys)
    (dolist (pair *slots*)
      (when (reserved-p (car pair)) (pushnew (car pair) ids :test #'string-equal)))
    (values (sort (copy-list ids) #'string<) rows)))

(defun lane (next provider)
  (if (reserved-p provider) oc::+lane+ (funcall next provider)))

(defun base (next provider &rest keys)
  (if (reserved-p provider) oc::+listing-base+ (apply next provider keys)))

(defun catalog (next &aux (prior (funcall next)) (slots *slots*))
  ;; Leave a single-provider capability selection intact on hosts that freeze it.
  (when (or (not slots)
            (and (boundp 'oc::*freeze-catalog*) (symbol-value 'oc::*freeze-catalog*)))
    (return-from catalog prior))
  (let ((merged (if (hash-table-p prior) (alexandria:copy-hash-table prior)
                    (make-hash-table :test 'equal))))
    (dolist (pair slots)
      (let ((id (car pair)))
        (when (reserved-p id)
          (let ((row (oc::catalog-row nil id)))
            (setf (gethash "name" row) id
                  (gethash "api" row) oc::+listing-base+
                  (gethash "env" row) #()
                  (gethash id merged) row)))))
    merged))

(defun request-login (provider source probe)
  ;; The original catalogue records the account header. A provider with
  ;; per-resolution tickets additionally rejects a superseded credential.
  (multiple-value-bind (inventory prior) (snapshot-route provider)
    (let* ((expected (and (not probe) (fboundp 'oc::resolution-owner)
                          (funcall (symbol-function 'oc::resolution-owner) provider)))
           (answer (call-helper source probe)))
      (unless (and (equal source (slot provider)) (equal "oauth" (nlk:json-value answer :text "type")))
        (nle::credential-fail "Pi Codex subscription unavailable"))
      (when probe
        (unless (nlk:json-value answer :boolean "available")
          (nle::credential-fail "Pi Codex subscription unavailable"))
        (return-from request-login (nle:make-credential "present" :oauth (list :pi-codex t))))
      (let* ((key (nlk:json-value answer :text "key"))
             (account (nlk:json-value answer :text "accountId"))
             (claimed (and key (oc::token-profile key))))
        (unless (and key account (plusp (length account)) (plusp (length key))
                     (notany (lambda (ch) (or (< (char-code ch) 33) (= (char-code ch) 127))) account)
                     (or (not claimed) (equal claimed account)))
          (nle::credential-fail "Invalid Pi Codex identity"))
        (let* ((entry (nlk:json-object "access_token" key "account_id" account))
               (login (oc::entry-credential entry :oauth))
               (attributes (nle:credential-attributes login))
               (scope (nlk::sha256-text (format nil "~a/~a" source account)))
               (ticket (issue-ticket provider scope inventory prior))
               (note (symbol-function 'oc::note-account)))
          (if expected
              (setf (getf attributes :catalogue-owner) (funcall note provider scope expected))
              (funcall note provider account))
          (setf (getf attributes :pi-codex) ticket
                (getf attributes :cache-key) scope
                (getf attributes :endpoint) +endpoint+
                (getf login :attributes) attributes)
          login)))))

(defun destination-p (value)
  (or (equal value +endpoint+) (equal value oc::+listing-base+)))

(defun credential (op next)
  (let ((provider (getf op :provider)) (endpoint (getf op :endpoint)))
    (unless (reserved-p provider) (return-from credential (funcall next op)))
    (let ((source (slot provider)))
      (unless (and source (eq (getf op :family) :openai-codex)
                   (or (not endpoint) (destination-p endpoint)))
        (nle::credential-fail "Pi Codex requires a discovered account on the Codex lane"))
      (request-login provider source (not endpoint)))))

(defun resolve (next provider &rest keys &key endpoint probe &allow-other-keys)
  "An absent account, a key from another source or a custom destination cannot substitute."
  (unless (reserved-p provider) (return-from resolve (apply next provider keys)))
  (handler-case
      (progn
        (unless (and (slot provider) (nle::find-lane-by-name oc::+lane+ nil)
                     (not nle::*api-key*) (or (not endpoint) (destination-p endpoint))
                     (or (not nle::*endpoint*) (destination-p nle::*endpoint*)))
          (nle::credential-fail "Pi Codex requires an exact account and the official endpoint"))
        (let ((login (apply next provider keys)))
          (unless (getf (nle:credential-attributes login) :pi-codex)
            (nle::credential-fail "Pi Codex refuses a substitute credential"))
          login))
    (nle:credential-error (condition)
      (if probe (nle:make-credential "public" :public) (error condition)))))

(defun listing (next provider &rest keys &key key (base nil base-p) &allow-other-keys)
  (cond ((not (reserved-p provider)) (apply next provider keys))
        ((or key (not (slot provider))
             (and base-p (not (and (stringp base) (equal (string-right-trim "/" base) oc::+listing-base+)))))
         (values nil "Pi Codex requires the account's own listing"))
        (t (oc::codex-listing provider oc::+listing-base+))))

(nle:define-cell openai-codex-pi
  (:section ("openai-codex-pi")
    (:guide "Opt in to separate Pi Codex accounts. Set package_dir and turn discovery on, then refresh /models.")
    ("discovery" :choice :options '("off" "on") :default "off"
     :doc "allow Pi account discovery and OAuth refresh")
    ("package_dir" :string :default "" :doc "absolute path of pi-coding-agent, else NODECODE_PI_PACKAGE_DIR")
    ("auth_file" :string :default "" :doc "optional absolute auth.json path, else Pi's standard location"))
  (:hook 'nle::configured-provider-inventory #'inventory)
  (:hook 'nle::configured-provider-lane #'lane)
  (:hook 'nle::provider-base-url #'base)
  (:hook 'nle::models-catalog-table #'catalog)
  (:hook :credential #'credential)
  (:hook 'nle::call-responses-streaming #'responses)
  (:hook 'nle::resolve-provider-credential #'resolve)
  (:hook 'nle::list-provider-models #'listing)
  (:command "codex-pi" 'command :description "Check or refresh explicitly enabled Pi accounts"
            :argument-hint "[status | refresh]" :session nil)
  (:start #'start))
