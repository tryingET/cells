;;;; catalog-state.lisp --- account-bound last good answers and refresh evidence.
;;;; SPDX-License-Identifier: MIT
(in-package #:nodecode-openai-codex)

(defstruct snapshot version fetched-at rows cached)
(defstruct catalogue
  ;; A process-local credential owner and a separately revocable host cache key.
  scope (owner (uuid)) context snapshot failure failed-at invalidation etag bootstrap)

(defvar *catalogue-lock* (bt2:make-lock :name "openai-codex catalogue"))
(defvar *save-lock* (bt2:make-lock :name "openai-codex snapshot writer"))
(defvar *catalogues* (make-hash-table :test 'equal))
(defvar *catalogue-generation* 0)
(defvar *listing-contexts* nil "Immutable alist published under *catalogue-lock*.")

(defun listing-context (next provider)
  ;; Also called INSIDE the host's listing write lock. No discovery, hashing,
  ;; credential probes or lock acquisition here.
  (or (cdr (assoc provider *listing-contexts* :test #'equal)) (funcall next provider)))

(defun publish-state (provider state)
  "Under the catalogue lock. A cold context is unique even before credentials
resolve. It binds once, to the first verified account. Never reuse on switch."
  (let ((key (or (catalogue-context state)
                 (nlk::sha256-text (nlk:encode-json-object
                                    (vector provider (client-version) (catalogue-scope state) (uuid)))))))
    (setf (catalogue-context state) key (gethash provider *catalogues*) state
          *listing-contexts* (acons provider key (remove provider *listing-contexts* :key #'car :test #'equal)))
    (incf *catalogue-generation*)
    state))

(defun register-slot (provider)
  (unless (assoc provider *listing-contexts* :test #'equal)
    (bt2:with-lock-held (*catalogue-lock*)
      (unless (gethash provider *catalogues*) (publish-state provider (make-catalogue))))))

(defun resolution-owner (provider)
  (register-slot provider)
  (bt2:with-lock-held (*catalogue-lock*)
    (catalogue-owner (gethash provider *catalogues*))))

(defparameter +listing-base+ "https://chatgpt.com/backend-api/codex")

(defun codex-provider-p (provider)
  (and (stringp provider) (equal (nle::configured-provider-lane provider) +lane+)))

(defun trusted-base (provider)
  ;; A native chat may use a relay. Catalogue requests have a separate,
  ;; fixed destination checked by CODEX-LISTING before any login is read.
  (if (equal provider +provider+) (codex-base (setting :base-url)) +listing-base+))

(defun scope-digest (provider identity)
  (and identity (nlk::sha256-text
                 (nlk:encode-json-object (vector provider (trusted-base provider) identity)))))

(defun native-identity (access entry)
  "Keep an opaque credential separate when there is no stable account id."
  (when (and (stringp access) (plusp (length access)))
    (let ((account (or (token-profile access) (nlk:json-value entry :text "account_id"))))
      (nlk::sha256-text (if (and account (plusp (length account)))
                            (concatenate 'string "native:" account)
                            (concatenate 'string "opaque:" access))))))

(defun local-scope (provider)
  "A cold cache never authorizes a request or credential refresh."
  (when (and (equal provider +provider+) (equal +listing-base+ (trusted-base provider)))
    (ignore-errors
      (let* ((entry (stored-entry (nle::read-auth-file nle::*auth-file-path*)))
             (access (or (nlk:json-value entry :text "access_token") (some #'nle::credential-env +env+))))
        (scope-digest provider (native-identity access entry))))))

(defun snapshot-file ()
  (and nle::*provider-models-cache-path*
       (merge-pathnames "openai-codex-catalogue.json" nle::*provider-models-cache-path*)))

(defun disk-entry (state &aux (snapshot (catalogue-snapshot state)))
  (nlk:json-object "scope" (catalogue-scope state) "client_version" (client-version)
                   "context" (catalogue-context state)
                   :opt "fetched_at" (and snapshot (snapshot-fetched-at snapshot))
                   :opt "models" (and snapshot (snapshot-rows snapshot))
                   :opt "error" (catalogue-failure state) :opt "failed_at" (catalogue-failed-at state)
                   :opt "invalidated" (catalogue-invalidation state) :opt "etag_hash" (catalogue-etag state)))

(defun save-snapshots (&aux (file (snapshot-file)))
  ;; Serialize capture AND rename so a delayed writer cannot resurrect a slot.
  (when file
    (ignore-errors
      (bt2:with-lock-held (*save-lock*)
        (let ((providers (make-hash-table :test 'equal)))
          (bt2:with-lock-held (*catalogue-lock*)
            (maphash (lambda (provider state)
                       (when (catalogue-scope state) (setf (gethash provider providers) (disk-entry state))))
                     *catalogues*))
          (nlk:write-file-atomically
           file (nlk:encode-json-object (nlk:json-object "version" 2 "providers" providers)) :mode #o600))))))

(defun safe-reason (reason)
  "Both the HTTP adapter and the disk are untrusted diagnostic sources."
  (and (stringp reason)
       (or (member reason '("offline" "listing unavailable" "sign-in unavailable" "untrusted listing address"
                            "no accessible models" "invalid catalogue") :test #'equal)
           (cl-ppcre:scan "\\AHTTP [45][0-9]{2}\\z" reason))
       reason))

(defun unsupported-minimum-p (row)
  (and row (or (gethash "unsupported_minimum" row)
               (multiple-value-bind (minimum present) (gethash "min_version" row)
                 (and present (not (supported-release-p minimum)))))))

(defun restore-catalogue (provider entry)
  (ignore-errors
    (let ((scope (nlk:json-value entry :text "scope"))
          (key (nlk:json-value entry :text "context"))
          (at (nlk:json-value entry :integer "fetched_at"))
          (rows (nlk:json-value entry :array "models"))
          (failure (safe-reason (nlk:json-value entry :text "error")))
          (failed (nlk:json-value entry :integer "failed_at"))
          (invalid (nlk:json-value entry :text "invalidated"))
          (etag (nlk:json-value entry :text "etag_hash")))
      (when (and scope (equal (client-version) (nlk:json-value entry :text "client_version"))
                 (equal scope (local-scope provider)))
        ;; Retain a refusal, not untrusted minimum text. Host rows may have
        ;; been compiled before this policy, so discard their key as well.
        (loop for row across (or rows #())
              when (and (nth-value 1 (gethash "min_version" row)) (unsupported-minimum-p row))
                do (remhash "min_version" row)
                   (setf (gethash "unsupported_minimum" row) t key nil))
        (make-catalogue
         :scope scope
         :context (and key (cl-ppcre:scan "\\Asha256:[0-9a-fA-F]{64}\\z" key) key)
         :failure (and failed (<= 0 failed (get-universal-time)) failure)
         :failed-at (and failure failed (<= 0 failed (get-universal-time)) failed)
         :invalidation (and (member invalid '("etag changed" "model unavailable" "client mismatch") :test #'equal)
                            invalid)
         :etag (and etag (cl-ppcre:scan "\\Asha256:[0-9a-fA-F]{64}\\z" etag) etag)
         :snapshot (and at (<= 0 at (get-universal-time)) rows
                        (every (lambda (row) (and (hash-table-p row) (nlk:json-value row :text "id")
                                                 (catalog-model row))) rows)
                        (some (lambda (row) (equal "list" (gethash "visibility" row))) rows)
                        (make-snapshot :version (client-version) :fetched-at at :rows rows :cached t)))))))

(defun drop-listing (provider)
  ;; Never enter the host while holding the state or writer lock.
  (ignore-errors (nle::drop-provider-models-cache (list provider))))

(defun load-snapshots (&aux (file (snapshot-file)))
  "Only the local sign-in can prove the identity of a saved account on startup."
  (let* ((data (and file (ignore-errors (nlk:decode-json (uiop:read-file-string file)))))
         (providers (and (hash-table-p data) (eql 2 (nlk:json-value data :integer "version"))
                         (nlk:json-value data :object "providers")))
         (entry (and providers (gethash +provider+ providers)))
         (state (and entry (restore-catalogue +provider+ entry)))
         (valid (and state (catalogue-context state) (catalogue-snapshot state)
                     (not (catalogue-invalidation state)))))
    (when (and state (not valid)) (setf (catalogue-context state) nil))
    (bt2:with-lock-held (*catalogue-lock*) (publish-state +provider+ (or state (make-catalogue))))
    (when (and file (not valid)) (drop-listing +provider+))))

(defun clear-catalogue ()
  (bt2:with-lock-held (*catalogue-lock*)
    (setf *listing-contexts* nil)
    (clrhash *catalogues*) (incf *catalogue-generation*)))

(defun forget-catalogue (provider)
  (bt2:with-lock-held (*catalogue-lock*)
    (publish-state provider (make-catalogue)))
  (save-snapshots) (drop-listing provider))

(defun note-account (provider identity expected &aux (scope (scope-digest provider identity)) prior owner)
  "Issue an opaque ticket with the credential. Never adopt an old ticket again."
  (bt2:with-lock-held (*catalogue-lock*)
    (let ((state (gethash provider *catalogues*)))
      (unless (and state (equal expected (catalogue-owner state)))
        (nle::credential-fail "Codex credential resolution superseded"))
      (cond ((null (catalogue-scope state))
             ;; Revoke pending unbound resolutions without changing the host's
             ;; first-listing key. A late different identity cannot take it over.
             (when scope (setf (catalogue-scope state) scope (catalogue-owner state) (uuid))))
            ((not (equal scope (catalogue-scope state)))
             (setf prior t state (publish-state provider (make-catalogue :scope scope)))))
      (setf owner (and scope (catalogue-owner state)))))
  (when prior (save-snapshots) (drop-listing provider))
  owner)

(defun owned-state (provider owner)
  "Under *catalogue-lock*. NIL owner is never authority for a round."
  (let ((state (gethash provider *catalogues*)))
    (and state (equal owner (catalogue-owner state)) state)))

(defun read-catalogue (provider)
  (bt2:with-lock-held (*catalogue-lock*)
    (copy-catalogue (or (gethash provider *catalogues*) (make-catalogue :owner nil)))))

(defun snapshot-age (snapshot)
  (and snapshot (max 0 (- (get-universal-time) (snapshot-fetched-at snapshot)))))

(defun stale-p (state)
  (and (catalogue-snapshot state)
       (or (catalogue-invalidation state) (catalogue-failure state)
           (>= (snapshot-age (catalogue-snapshot state)) 600))))
