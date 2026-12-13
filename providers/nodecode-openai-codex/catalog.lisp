;;;; catalog.lisp --- the account's own model catalogue, asked of the Codex backend.
;;;;
;;;; SPDX-License-Identifier: MIT
;;;;
;;;; Which models a ChatGPT subscription is served is the backend's word, per
;;;; account and per client release: GET <codex base>/models?client_version=V
;;;; answers {"models": [...]}, each row naming the oldest client release it is
;;;; served to (minimal_client_version). The official client asks the same
;;;; address (codex-rs/codex-api endpoint/models.rs) and oh-my-pi does too
;;;; (packages/catalog/src/discovery/codex.ts).
;;;;
;;;; One catalogue, this cell's, per provider id and account:
;;;;
;;;;   LIST-PROVIDER-MODELS   the host's listing of a Codex provider is this
;;;;                          GET, as the login the provider resolves, only
;;;;                          ever at the backend that login is served at
;;;;   MODELS-CATALOG-TABLE   the provider's row carries the listed models with
;;;;                          what the backend says of each, and says whether
;;;;                          it is the account's answer ("live") or the
;;;;                          bundled fallback ("bundled"), and why
;;;;   a round                names the release its model needs, within
;;;;                          the supported range for this client
;;;;
;;;; The host owns when: its listing cache, its TTL, its picker's background
;;;; refresh and /models refresh ask this cell; the cell starts no thread and
;;;; no timer. What it keeps is the last answer per provider, under a digest of
;;;; the account that was asked, never the account or a token.

(in-package #:nodecode-openai-codex)

(defun bundled-row (id)
  (find id +models+ :key (lambda (row) (nlk:json-value row :string "id")) :test #'equal))

(defun live-row (model &aux (id (nlk:json-value model :text "slug")))
  "One row of the backend's answer in models.json's shape, or NIL when it names
no model. What the backend does not say (the output cap, a price) is the
bundled row's when there is one, else left unsaid."
  (when (and id (plusp (length id)) (< (length id) 200)
             (notany (lambda (ch) (or (< (char-code ch) 33) (= (char-code ch) 127))) id))
    (let ((bundled (bundled-row id))
          (minimum (gethash "minimal_client_version" model))
          (efforts (loop for level across (or (nlk:json-value model :array "supported_reasoning_levels") #())
                         for effort = (nlk:json-value level :text "effort")
                         when effort collect effort)))
      (nlk:json-object
       "id" id
       "name" (or (nlk:json-value model :text "display_name") id)
       :opt "context" (nlk:json-value model :integer "context_window")
       :opt "output" (nlk:json-value bundled :integer "output")
       :when efforts "reasoning" t
       "efforts" (coerce efforts 'vector)
       :opt "persistent_budget" (nlk:json-value model :integer "model_messages" "persistent_turn_budget" "budget_seconds")
       :opt "persistent_refresh" (nlk:json-value model :integer "model_messages" "persistent_turn_budget" "refresh_interval_seconds")
       "input" (let ((inputs (remove-if-not #'stringp (or (nlk:json-value model :array "input_modalities") #()))))
                 (if (plusp (length inputs)) inputs #("text")))
       :opt "cost" (nlk:json-value bundled :object "cost")
       "visibility" (or (nlk:json-value model :text "visibility") "list")
       :when (and (nth-value 1 (gethash "minimal_client_version" model))
                  (not (supported-release-p minimum))) "unsupported_minimum" t
       :opt "min_version" (and (supported-release-p minimum) minimum)))))

(defun listed-row-p (row)
  (and (equal "list" (nlk:json-value row :text "visibility"))
       (not (unsupported-minimum-p row))))

(defun parse-catalogue (text)
  (let* ((answer (ignore-errors (nlk:decode-json text)))
         (models (and (hash-table-p answer) (nlk:json-value answer :array "models")))
         (rows (remove nil (map 'list (lambda (model) (and (hash-table-p model) (live-row model)))
                                (or models #())))))
    (values (and (some (lambda (row) (equal "list" (gethash "visibility" row))) rows)
                 (coerce (remove-duplicates rows :key (lambda (row) (nlk:json-value row :text "id"))
                                                 :test #'equal :from-end t)
                         'vector))
            (if models "no accessible models" "invalid catalogue"))))

(defun listing-rows (snapshot)
  (loop for row across (snapshot-rows snapshot)
        when (listed-row-p row)
          collect (list :id (nlk:json-value row :text "id")
                        :display (nlk:json-value row :text "name")
                        :context-window (nlk:json-value row :integer "context")
                        :kind "chat")))

(defun listing-result (provider owner context snapshot reason &key bootstrap)
  "Fence success and failure against both account switches and invalidation."
  (bt2:with-lock-held (*catalogue-lock*)
    (let ((state (owned-state provider owner)))
      (unless (and state (equal context (catalogue-context state)))
        (return-from listing-result (values nil "catalogue context changed")))
      (when snapshot
        (setf (catalogue-snapshot state) snapshot (catalogue-invalidation state) nil))
      (setf (catalogue-failure state) reason (catalogue-failed-at state) (and reason (get-universal-time)))
      ;; A bootstrap bypasses host publication. Revoke its predecessor's key
      ;; with the snapshot swap, even if a refresh is still about to publish.
      (if (and bootstrap snapshot)
          (progn (setf (catalogue-context state) nil) (publish-state provider state))
          (incf *catalogue-generation*))))
  (save-snapshots)
  (when (and bootstrap snapshot) (drop-listing provider))
  (values (and snapshot (listing-rows snapshot)) reason))

(defun listing (next provider &rest keys &key key (base nil base-p) &allow-other-keys)
  "The signed-in provider's own model listing; every other provider stays with NEXT."
  (cond ((not (equal provider +provider+)) (apply next provider keys))
        (key (values nil "openai-codex: listing uses the signed-in account, not an explicit key"))
        (t (codex-listing provider (if base-p base (nle::provider-base-url provider))))))

(defun catalogue-get (url &key headers timeout proxy)
  "The host's generic fetch follows redirects; a subscription bearer must not.
Never return a transport condition or a response body as an error message."
  (handler-case
      (sb-sys:with-deadline (:seconds timeout)
        (multiple-value-bind (body status)
            (dex:get url :headers (nle::with-user-agent headers) :max-redirects 0
                         :connect-timeout timeout :read-timeout timeout :keep-alive nil
                         :use-connection-pool nil :proxy (nlk:proxy-for url proxy))
          (if (eql status 200) (values (body-string body) status)
              (values nil (format nil "HTTP ~d" status)))))
    (dex:http-request-failed (condition) (values nil (format nil "HTTP ~d" (dex:response-status condition))))
    ((or error sb-sys:deadline-timeout) () (values nil "Codex listing unavailable"))))

(defun fetch-catalogue (provider base owner context credential &key bootstrap)
  (let ((version (client-version)))
    (multiple-value-bind (body status)
        (catalogue-get (format nil "~a/models?client_version=~a" base version)
                         :headers `(("authorization" . ,(format nil "Bearer ~a" (nle:credential-key credential)))
                                    ,@(getf (getf credential :attributes) :headers)
                                    ("originator" . ,(setting :originator))
                                    ("version" . ,version) ("accept" . "application/json"))
                         :timeout nle::*provider-models-fetch-timeout-seconds*
                         :proxy (nle::trimmed-config-string (nle::configured-provider-entry provider) "proxy"))
      (if (or (not (stringp body)) (and (integerp status) (/= status 200)))
          (listing-result provider owner context nil
                          (or (safe-reason status) (and (typep status '(integer 400 599))
                                                        (format nil "HTTP ~d" status))
                              "listing unavailable"))
          (multiple-value-bind (rows reason) (parse-catalogue body)
            (if rows
                (listing-result provider owner context
                                (make-snapshot :version version :rows rows :fetched-at (get-universal-time)) nil
                                :bootstrap bootstrap)
                (listing-result provider owner context nil reason)))))))

(defun unresolved-listing (provider prior reason)
  "An unresolved credential is not proof of the previous scope. Don't keep
publishing its rows, or clear a newer credential that raced the failure."
  (let (drop)
    (bt2:with-lock-held (*catalogue-lock*)
      (let ((state (gethash provider *catalogues*)))
        (when (equal prior (and state (catalogue-owner state)))
          (when (and state (equal reason "sign-in unavailable"))
            (setf drop (catalogue-scope state) state nil))
          (unless state (setf state (publish-state provider (make-catalogue))))
          (setf (catalogue-failure state) reason (catalogue-failed-at state) (get-universal-time))
          (incf *catalogue-generation*))))
    (when drop (save-snapshots) (drop-listing provider))
    (values nil reason)))

(defun codex-listing (provider base &key bootstrap-owner)
  "Check the destination before resolving any login. Never rebind an old round."
  (let ((owner nil) (context nil) (prior (catalogue-owner (read-catalogue provider))))
    (handler-case
        (progn
          (unless (and (stringp base) (equal (string-right-trim "/" base) +listing-base+)
                       (equal (trusted-base provider) +listing-base+))
            (return-from codex-listing (unresolved-listing provider prior "untrusted listing address")))
          (let ((credential (nle::resolve-provider-credential provider :endpoint +listing-base+)))
            (setf owner (getf (getf credential :attributes) :catalogue-owner))
            (unless owner
              (return-from codex-listing (unresolved-listing provider prior "sign-in unavailable")))
            (unless (and (or (not bootstrap-owner) (equal owner bootstrap-owner))
                         (equal (string-right-trim "/" base) (trusted-base provider))
                         (bt2:with-lock-held (*catalogue-lock*)
                           (alexandria:when-let (state (owned-state provider owner))
                             (setf context (catalogue-context state)))))
              (return-from codex-listing (values nil "catalogue owner changed")))
            (fetch-catalogue provider +listing-base+ owner context credential
                             :bootstrap (not (null bootstrap-owner)))))
      (error ()
        (if owner (listing-result provider owner context nil "listing unavailable")
            (unresolved-listing provider prior "sign-in unavailable"))))))

(defun provenance (snapshot)
  (cond ((null snapshot) "bundled") ((snapshot-cached snapshot) "cached") (t "network")))

(defun rejected-minima (snapshot)
  (when snapshot
    (let ((count (count-if (lambda (row) (and (equal "list" (gethash "visibility" row))
                                              (gethash "unsupported_minimum" row)))
                           (snapshot-rows snapshot))))
      (and (plusp count) count))))

(defun catalog-row (&optional prior (provider +provider+))
  (let* ((models (make-hash-table :test 'equal)) (state (read-catalogue provider))
         (snapshot (catalogue-snapshot state)))
    (flet ((add (row) (setf (gethash (nlk:json-value row :string "id") models) (catalog-model row))))
      (cond (snapshot
             (loop for row across +models+
                   when (member (nlk:json-value row :string "id") +image-models+ :test #'equal)
                     do (add row))
             (loop for row across (snapshot-rows snapshot) when (listed-row-p row) do (add row)))
            (t
             (alexandria:when-let (published (nlk:json-value prior :object "models"))
               (maphash (lambda (id model) (setf (gethash id models) model)) published))
             (map nil #'add +models+))))
    (nlk:json-object "name" "ChatGPT Plus/Pro (Codex Subscription)"
                     "npm" +key+ "api" (trusted-base provider) "env" (coerce +env+ 'vector) "models" models
                     ;; Legacy contract: live means account-origin, NOT freshness.
                     "catalog_source" (if snapshot "live" "bundled")
                     "catalog_provenance" (provenance snapshot)
                     "catalog_client_version" (client-version) "catalog_client_source" (cdr *release*)
                     "catalog_stale" (if (stale-p state) t :false)
                     :opt "catalog_unsupported_minima" (rejected-minima snapshot)
                     :opt "catalog_age_seconds" (snapshot-age snapshot)
                     :opt "catalog_fetched_at" (and snapshot (snapshot-fetched-at snapshot))
                     :opt "catalog_invalidated" (catalogue-invalidation state)
                     :opt "catalog_failed_at" (catalogue-failed-at state)
                     :opt "catalog_error" (catalogue-failure state))))

(defun catalogue-model (provider model &optional (owner nil owner-p))
  (let* ((state (read-catalogue provider)) (snapshot (catalogue-snapshot state)))
    (and snapshot (or (not owner-p) (and owner (equal owner (catalogue-owner state))))
         (stringp model) (find model (snapshot-rows snapshot)
                               :key (lambda (row) (nlk:json-value row :text "id")) :test #'equal))))

(defun check-minimum (row)
  (when (unsupported-minimum-p row)
    (refuse-catalogue "Unsupported Codex client minimum; check /openai-codex status")))

(defun round-version (config)
  (let* ((client (client-version))
         (row (catalogue-model (nle::effective-provider-config-provider config)
                               (nle::effective-provider-config-model config)
                               (nle::credential-attribute config :catalogue-owner)))
         (minimum (nlk:json-value row :text "min_version")))
    (check-minimum row)
    (if (and (supported-release-p minimum) (version< client minimum)) minimum client)))

(defun bootstrap-catalogue (provider owner model)
  "Only bootstrap an unknown model. A failed or invalidated round is not replayed."
  (when (and owner (stringp model) (not (bundled-row model)) (not (catalogue-model provider model owner))
             (bt2:with-lock-held (*catalogue-lock*)
               (alexandria:when-let (state (owned-state provider owner))
                 (let ((now (get-universal-time)))
                   (when (and (not (catalogue-invalidation state))
                              (> (- now (or (catalogue-bootstrap state) 0)) 60))
                     (setf (catalogue-bootstrap state) now))))))
    (codex-listing provider (trusted-base provider) :bootstrap-owner owner)))

(defun ensure-catalogue (config)
  (bootstrap-catalogue (nle::effective-provider-config-provider config)
                       (nle::credential-attribute config :catalogue-owner)
                       (nle::effective-provider-config-model config)))

(defun invalidate-listing (provider owner reason &optional etag)
  "One host eviction until a successful refresh. Retain the labelled last good."
  (let ((hash (and etag (nlk::sha256-text etag))) changed drop)
    (bt2:with-lock-held (*catalogue-lock*)
      (alexandria:when-let (state (owned-state provider owner))
        (let ((old (catalogue-etag state)))
          (when (and hash (not (equal hash old)))
            (setf changed t (catalogue-etag state) hash)
            (when old (setf reason "etag changed"))))
        ;; Fence another changed ETag even while eviction is coalesced.
        (when (and reason (or changed (not (catalogue-invalidation state))))
          (setf drop (null (catalogue-invalidation state)) changed t (catalogue-invalidation state) reason)
          (setf (catalogue-context state) nil)
          (publish-state provider state))))
    (when changed (save-snapshots))
    (when drop (drop-listing provider))))

(defun catalogue-status ()
  (with-output-to-string (out)
    (format out "catalogue release ~a (~a)" (client-version) (cdr *release*))
    (let ((provider +provider+))
      (let* ((state (read-catalogue provider)) (snapshot (catalogue-snapshot state)))
        (format out "~%~a: ~a~@[; age ~ds~]~:[~; (stale)~]~@[; ~a~]~@[; last refresh failed: ~a~]~@[ (~ds ago)~]"
                provider (provenance snapshot) (snapshot-age snapshot) (stale-p state)
                (catalogue-invalidation state) (catalogue-failure state)
                (and (catalogue-failed-at state) (- (get-universal-time) (catalogue-failed-at state))))
        (format out "~@[; ~d unsupported model minimum(s) refused~]" (rejected-minima snapshot))))))
