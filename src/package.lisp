(defpackage #:repl-backend-wasm
  (:use #:cl #:repl-protocol)
  (:export #:wasm-backend
           #:make-wasm-backend
           #:wasm-connection
           #:connection-instance
           #:connection-engine
           #:save-session))
