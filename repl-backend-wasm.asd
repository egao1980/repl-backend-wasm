(defsystem "repl-backend-wasm"
  :version "0.2.1"
  :description "WebAssembly backend for repl-protocol: a live wasm instance as a session, input in annotated WAT"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.14.1")
               (:version "wasm-protocol" "0.10.0")
               (:version "wasm-backend-lisp" "0.3.0")
               (:version "concurrency-protocol" "0.2.0"))
  :pathname "src"
  :serial t
  :components ((:file "package")
               (:file "values")
               (:file "backend")
               (:file "requests")
               (:file "input")
               (:file "debugger")
               (:file "lookup")
               (:file "save"))
  :in-order-to ((test-op (test-op "repl-backend-wasm/tests"))))

(defsystem "repl-backend-wasm/tests"
  :depends-on ("repl-backend-wasm" "repl-protocol/conformance" "rove")
  :pathname "tests"
  :serial t
  :components ((:file "package")
               (:file "support")
               (:file "input-test")
               (:file "debugger-test")
               (:file "session-test")
               (:file "save-test")
               (:file "values-test"))
  :perform (test-op (o c)
                    (unless (symbol-call :rove :run c)
                      (error "tests failed for ~A" (component-name c)))))
