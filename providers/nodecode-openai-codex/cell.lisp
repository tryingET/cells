;;;; cell.lisp --- the cell: a ChatGPT subscription among the organism's providers.
;;;;
;;;; SPDX-License-Identifier: MIT
;;;;
;;;; A lane and hooks, each declining for every provider and lane but
;;;; this one's, and two slash commands:
;;;;
;;;;   the openai-codex lane    the Responses fold under a name and a family
;;;;                            of its own (provider.lisp MAKE-LANE)
;;;;   MODELS-CATALOG-TABLE     the catalog carries openai-codex: this lane,
;;;;                            the Codex backend's base, the account's models,
;;;;                            so /models lists them and a turn resolves its
;;;;                            lane and address as for any catalog provider
;;;;   :CREDENTIAL              the saved sign-in's access token, refreshed
;;;;                            first when it is about to expire, carrying the
;;;;                            account and residency headers; else
;;;;                            OPENAI_CODEX_OAUTH_TOKEN; else nothing
;;;;   LIST-PROVIDER-MODELS     the account's own catalogue at the official endpoint
;;;;   RESOLVE-PROVIDER-CREDENTIAL and SNAPSHOT-EFFECTIVE-PROVIDER-CONFIG
;;;;                            bind the selected login and its capabilities together
;;;;   RESPONSES-REQUEST-BODY   a round on this lane is the Codex request
;;;;   WALK-PROVIDER-STREAM     ... with the Codex headers, and its stream read
;;;;                            the Codex way
;;;;   NOTE-BODY-WIRE           the response headers' sticky-routing token and
;;;;                            models etag, sent back on the turn's next round
;;;;   /openai-codex            login, code ADDRESS, logout, status
;;;;   /persistent              opt in for a selected chat, account and model
;;;;
;;;; Beside nodecode-codex-auth: that cell answers the :CREDENTIAL point for
;;;; openai-family lanes from whatever oauth_tokens holds. This lane's family
;;;; is :openai-codex, so it never answers for this provider, and this cell
;;;; never answers for any provider but openai-codex: the two serve different
;;;; providers out of one auth.json and never meet.
;;;;
;;;; Beside nodecode-openai-codex-device: both keep the sign-in under
;;;; oauth_tokens.openai-codex, both answer its credential the same way, and
;;;; each registers a lane of its own name and shapes only the rounds on it.
;;;;
;;;; Config, a sibling top-level key:
;;;;   "openai-codex": {"base_url": "https://chatgpt.com/backend-api",
;;;;                    "originator": "codex_cli_rs"}
;;;; A vetoed section ("enabled": false) installs nothing.

(in-package #:nodecode-openai-codex)

(defun ours-p (config)
  "Whether the frozen provider CONFIG rides this cell's lane."
  (and config (equal (nle::effective-provider-config-lane config) +lane+)))

(defvar *freeze-catalog* nil "Exact provider row during capability selection only.")
(defvar *freeze-credential* nil "One selected credential for listing and host config freeze.")

(defvar *catalog* nil "One immutable memo: base, account/generation/time key, merged catalog.")

(defun catalog (next &aux (base (unless *freeze-catalog* (funcall next))) (memo *catalog*))
  "Cache the merged native row by generation and the second used to show age."
  (when *freeze-catalog* (return-from catalog *freeze-catalog*))
  (let ((key (list *catalogue-generation* (get-universal-time))))
    (when (and memo (eq (first memo) base) (equal key (second memo)))
      (return-from catalog (third memo)))
    (let ((merged (make-hash-table :test 'equal)))
      (when (hash-table-p base)
        (maphash (lambda (id provider) (setf (gethash id merged) provider)) base))
      (setf (gethash +provider+ merged)
            (catalog-row (and (hash-table-p base) (gethash +provider+ base))))
      (setf *catalog* (list base key merged))
      merged)))

(defun entry-credential (entry source)
  "The credential the access token of ENTRY (a stored entry, or an object
holding only access_token) sends, from SOURCE."
  (let* ((access (nlk:json-value entry :text "access_token"))
         (account (or (token-profile access) (nlk:json-value entry :text "account_id")))
         (residency (token-residency access)))
    (nle:make-credential access source
                         (list :headers (append (when account `(("chatgpt-account-id" . ,account)))
                                                (when residency
                                                  `(("x-openai-internal-codex-residency" . ,residency))))
                               :installation-id (nlk:json-value entry :text "installation_id")))))

(defun native-credential (entry source endpoint expected)
  (let ((credential (entry-credential entry source)))
    (when endpoint
      (setf (getf (getf credential :attributes) :catalogue-owner)
            (note-account +provider+ (native-identity (nle:credential-key credential) entry) expected)))
    credential))

(defun credential (op next)
  "The :CREDENTIAL answer for openai-codex: the saved sign-in, refreshed when
due, else the token OPENAI_CODEX_OAUTH_TOKEN holds; else a probe reads as no
credential and a round is refused with what to do."
  ;; Never NEXT for this provider: the ladder's environment rung knows the
  ;; four core families, not this lane's. A refresh is a round's business: a
  ;; probe (no endpoint) reads the store as it is, without the network.
  (if (equal (getf op :provider) +provider+)
      (let* ((entry (stored-entry (getf op :auth))) (endpoint (getf op :endpoint))
             (expected (and endpoint (resolution-owner +provider+))))
        (cond (entry
               (native-credential (if endpoint (fresh-entry (getf op :auth-path) entry) entry)
                                  :oauth endpoint expected))
              ((some #'nle::credential-env +env+)
               (native-credential (nlk:json-object "access_token" (some #'nle::credential-env +env+))
                                  :env endpoint expected))
              ((getf op :endpoint)
               (error 'nle:credential-error
                      :detail "openai-codex: not signed in; sign in from /openai-codex"))
              (t (nle:make-credential "public" :public))))
      (funcall next op)))

(defun resolve-account (next provider &rest keys &key (auth-path nle::*auth-file-path*) probe &allow-other-keys)
  "Ownership uses the caller's actual store, never an unrelated global store."
  (if (and *freeze-credential* (not probe) (equal provider (first *freeze-credential*))
           (equal auth-path (second *freeze-credential*)))
      (third *freeze-credential*)
      (let ((nle::*auth-file-path* auth-path)) (apply next provider keys))))

(defun freeze-account (next &rest args)
  "Resolve the account before the host freezes its capability, not afterwards."
  (let ((provider (or (first args) nle::*provider*)) (model (or (second args) nle::*model*)))
    (unless (codex-provider-p provider) (return-from freeze-account (apply next args)))
    (let* ((expected (resolution-owner provider))
           (credential (nle::resolve-provider-credential provider))
           (owner (getf (getf credential :attributes) :catalogue-owner))
           (*freeze-credential* (list provider nle::*auth-file-path* credential)))
      ;; A higher-priority key can bypass :CREDENTIAL entirely. It must not
      ;; get capabilities from the previous OAuth identity in the same slot.
      (unless owner (note-account provider nil expected))
      (when owner
        (bootstrap-catalogue provider owner model)
        (check-minimum (catalogue-model provider model owner)))
      ;; MODELS-CATALOG-ENTRY and effort consensus otherwise fall back to
      ;; another provider. Isolate both the table and capability memo.
      (let* ((*freeze-catalog* (let ((table (make-hash-table :test 'equal)))
                                (setf (gethash provider table) (catalog-row nil provider)) table))
             (nle::*model-capability-memo* nil)
             (config (apply next args)))
        (unless (if owner (equal owner (resolution-owner provider))
                    (null (catalogue-scope (read-catalogue provider))))
          (nle::credential-fail "Codex account changed during selection"))
        config))))

(defun body (next context &aux (body (funcall next context))
                                (config (nle::compiled-turn-context-provider-config context)))
  "RESPONSES-REQUEST-BODY advice: a round on this lane is the Codex request."
  (when (and (ours-p config) (hash-table-p body))
    (shape-body body context)
    (persistent-body body context))
  body)

(defun walk (next fold &rest keys &key config headers &allow-other-keys)
  "WALK-PROVIDER-STREAM advice: a round on this lane carries the Codex
headers, and its stream is read the Codex way."
  ;; Count each admitted stream attempt, including retries. Catalogue
  ;; lookups, prompt-cache replays and side calls have no managed request.
  (when (and (getf *persistent-request* :managed) (not nle::*replay-request-json*))
    (reserve-request (getf *persistent-request* :session) (getf *persistent-request* :turn)))
  (if (ours-p config)
      (let ((*account-scope* (nle::credential-attribute config :catalogue-owner))
            (*round-provider* (nle::effective-provider-config-provider config)))
        (ensure-catalogue config)
        (handler-bind ((nle::provider-error
                         (lambda (condition)
                           (unless (typep condition 'nle::provider-refused)
                             (note-rejection nil (nle::provider-error-detail condition)
                                             (let ((kind (find-class 'nle::provider-catalog-refusal nil)))
                                               (and kind (typep condition kind))))))))
          (apply next (codex-fold fold) :headers (append headers (round-headers config))
                 (alexandria:remove-from-plist keys :headers))))
      (apply next fold keys)))

(defun start ()
  "Register the lane; on stop take it out, drop the merged catalog, end a
waiting sign-in and clear what the cell said."
  (setf *catalog* nil)
  (clear-catalogue)
  (select-release)
  (load-snapshots)
  (setf *wait-generation* (gensym))
  (nle:on-stop (lambda () (setf *wait-generation* nil)))
  (when (fboundp 'nle::provider-listing-context)
    (nle:hook 'nle::provider-listing-context +key+ #'listing-context)
    (nle:on-stop (lambda () (nle:unhook 'nle::provider-listing-context +key+))))
  (let ((lane (make-lane)))
    (nle::register-provider-lane lane)
    (nle:on-stop (lambda ()
                   (setf nle::*provider-lanes* (remove lane nle::*provider-lanes*))
                   (setf *catalog* nil)
                   (clear-catalogue)
                   ;; Discard account-bound routing state along with its ticket.
                   (maphash (lambda (key value)
                              (declare (ignore value))
                              (when (consp key) (remhash key *threads*))) *threads*)
                   (cancel-login)
                   (nle:notice nil :key +key+)))))

(nle:define-cell openai-codex
  (:section ("openai-codex")
    (:guide "sign in from /openai-codex (a browser), or paste the address it ends on in /openai-codex; base_url is where the Codex backend is served; originator is the client name every request carries")
    ("base_url" :string :default +base+
     :doc "the Codex backend: its root, its /codex, or its /codex/responses")
    ("originator" :string :default "codex_cli_rs"
     :doc "the client name the sign-in and every request carry")
    ("client_version" :string :default ""
     :doc "Codex release for listings and chat. Empty selects the built-in release. Older or unsupported overrides are ignored."))
  (:start #'start)
  (:hook 'nle::gateway-target-json #'persistent-target-json)
  (:command "persistent" 'persistent-command :description "Toggle Persistent for this Codex chat or start a task"
            :argument-hint "[on | off | status | check | limits | TASK]")
  (:hook 'nle:turn-budget #'persistent-budget)
  (:hook 'nle::call-provider #'persistent-dispatch)
  (:hook 'nle::models-catalog-table #'catalog)
  (:hook :credential #'credential)
  (:hook 'nle::resolve-provider-credential #'resolve-account)
  (:hook 'nle::snapshot-effective-provider-config #'freeze-account)
  (:hook 'nle::list-provider-models #'listing)
  (:hook 'nle::responses-request-body #'body)
  (:hook 'nle::walk-provider-stream #'walk)
  (:hook 'nle::note-body-wire #'note-response)
  (:command "openai-codex" 'run-command
            :description "Sign in to ChatGPT Plus/Pro in the browser, or out"
            :session nil))
