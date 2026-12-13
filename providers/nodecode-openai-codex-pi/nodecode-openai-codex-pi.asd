;;;; SPDX-License-Identifier: MIT

(defsystem "nodecode-openai-codex-pi"
  :description "Optional Pi Codex accounts on the native Codex lane"
  :license "MIT"
  :version "0.1.0"
  :depends-on ("nodecode" "nodecode-openai-codex")
  :serial t
  :components ((:file "accounts")
               (:file "cell"))
  :in-order-to ((test-op (test-op "nodecode-openai-codex-pi/test"))))

(defsystem "nodecode-openai-codex-pi/test"
  :license "MIT"
  :depends-on ("nodecode-openai-codex-pi" "nodecode/test")
  :pathname "test/"
  :components ((:file "cell-test"))
  :perform (test-op (operation component)
                    (uiop:symbol-call '#:nodecode.test '#:run-openai-codex-pi-tests)))

(defsystem "nodecode-openai-codex-pi/pipe-test"
  :description "Test an installed Pi with synthetic accounts"
  :license "MIT"
  :depends-on ("nodecode-openai-codex-pi" "nodecode/test")
  :components ((:file "test/pipe-test"))
  :perform (test-op (operation component)
                    (uiop:symbol-call '#:nodecode.test '#:run-openai-codex-pi-pipe-tests)))
