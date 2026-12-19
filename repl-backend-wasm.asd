(defsystem "repl-backend-wasm"
  :version "0.0.1"
  :description "WebAssembly backend for repl-protocol: a live wasm instance as a session, input in annotated WAT"
  :author "Nikolai Matiushev"
  :license "MIT"
  :depends-on ((:version "repl-protocol" "0.14.1")
               (:version "wasm-protocol" "0.5.0")
               (:version "wasm-backend-lisp" "0.2.0"))
  :pathname "src"
  :serial t
  :components ((:file "package")))
