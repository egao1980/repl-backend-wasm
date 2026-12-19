(in-package #:repl-backend-wasm)

;;; Saving a session as a standard .wasm (repl-backend-wasm#2). The module is
;;; wasm-protocol's SNAPSHOT-INSTANCE of the live instance; the $repl...
;;; functions stay in it (they are not exported).

(defun save-session (conn destination)
  "Write CONN's live instance as a standard .wasm binary: globals at their
current values, memory as data segments, tables as element segments, $names
in the name section, comments in the cl-stack.comments section. DESTINATION:
a pathname or namestring (created or superseded; returned), a binary output
stream (returned), or NIL (the octets are returned). A pending stop or a
running call signals STACK-WASM:WASM-CALL-RUNNING; a value with no constant
form STACK-WASM:WASM-SNAPSHOT-VALUE-ERROR (restart USE-NULL); a closed session
REPL-CONNECTION-ERROR. Start a session from the file with MAKE-WASM-BACKEND
:MODULE and the same :IMPORTS."
  (check-open conn)
  (let ((module (stack-wasm:snapshot-instance (connection-instance conn))))
    (etypecase destination
      (null (stack-wasm:write-wasm module))
      ((or pathname string)
       (let ((path (pathname destination)))
         (ensure-directories-exist path)
         (stack-wasm:write-wasm module :stream path)
         destination))
      (stream (stack-wasm:write-wasm module :stream destination)
       destination))))
