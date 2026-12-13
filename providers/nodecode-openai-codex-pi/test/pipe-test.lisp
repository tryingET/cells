;;;; pipe-test.lisp --- opt-in test with installed Pi and synthetic auth files.
;;;; SPDX-License-Identifier: MIT

(in-package #:nodecode.test)

(define-test-slice "openai-codex-pi-pipe" "OPENAI-CODEX-PI-PIPE-")

(deftest openai-codex-pi-pipe-loads-exact-numbered-slot ()
  (let* ((package (uiop:getenv "NODECODE_PI_PACKAGE_DIR"))
         (data (nlk:encode-json-object
                (nlk:json-object
                 "openai-codex-2" (nlk:json-object "type" "oauth" "access" "synthetic-second"
                                                  "refresh" "synthetic-only" "expires" 4102444800000
                                                  "accountId" "synthetic-id")))))
    (unless (and package (uiop:absolute-pathname-p package))
      (error "Set NODECODE_PI_PACKAGE_DIR to the selected Pi package directory"))
    (with-temp-auth (store data)
      (with-temp-auth (auth "{}")
        (let ((nle::*provider-models-cache-path* nil) (nle::*auth-file-path* auth)
              (nle::*api-key* nil) (nle::*endpoint* nil))
          (with-temp-shared-config ("{}" config)
            (with-cell-stop ((nodecode-openai-codex:start-cell (nlk:json-object)))
              (with-cell-stop ((nodecode-openai-codex-pi:start-cell
                                (nlk:json-object "openai-codex-pi"
                                                 (nlk:json-object "discovery" "on" "package_dir" package
                                                                  "auth_file" (namestring store)))))
                (let ((ids (nle::configured-provider-inventory)))
                  (is (member "pi-openai-codex-2" ids :test #'equal))
                  (is (not (member "pi-openai-codex" ids :test #'equal))))
                (let ((probe (nle::resolve-provider-credential "pi-openai-codex-2" :probe t))
                      (login (nle::resolve-provider-credential "pi-openai-codex-2")))
                  (is (equal "present" (nle:credential-key probe)))
                  (is (equal "synthetic-second" (nle:credential-key login))))
                (is (signals-error nle:credential-error (nle::resolve-provider-credential "pi-openai-codex")))))
            (is (equal "{}" (uiop:read-file-string config)))
            (is (equal "{}" (uiop:read-file-string auth)))
            (is (equal data (uiop:read-file-string store)))))))))
