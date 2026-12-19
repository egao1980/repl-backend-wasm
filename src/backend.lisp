(in-package #:repl-backend-wasm)

;;; The backend, the connection and its bookkeeping records.

(defclass wasm-backend (repl-backend)
  ((module :initarg :module :initform nil :reader backend-module
           :documentation "The session's first module: WAT text, a wasm-module or NIL.")
   (imports :initarg :imports :initform nil :reader backend-imports
            :documentation "As INSTANTIATE's :IMPORTS.")
   (fuel :initarg :fuel :initform nil :reader backend-fuel)
   (max-depth :initarg :max-depth :initform nil :reader backend-max-depth))
  (:documentation "A session is one live instance of wasm-backend-lisp, in this Lisp;
input is annotated WAT."))

(defun make-wasm-backend (&key module imports fuel max-depth)
  "A backend whose sessions start from MODULE (WAT text, WAT forms as
STACK-WASM:READ-WAT-FORMS takes them, a wasm-module, a pathname of a .wasm
binary such as SAVE-SESSION writes, its octets, or NIL) instantiated with
IMPORTS; FUEL and MAX-DEPTH bound every call (NIL: the engine's defaults)."
  (make-instance 'wasm-backend :module module :imports imports :fuel fuel :max-depth max-depth))

(defclass wasm-connection (session-connection)
  ((backend :initarg :backend :reader connection-backend)
   (engine :initarg :engine :reader connection-engine
           :documentation "The lisp-engine of the session.")
   (instance :initarg :instance :accessor connection-instance
             :documentation "The live wasm-instance (a new one after a (module ...) input).")
   (wlock :initform (stack-concurrency:make-lock :name "repl-backend-wasm") :reader wlock)
   (wcv :initform (stack-concurrency:make-condition-variable :name "repl-backend-wasm") :reader wcv)
   (next-id :initform 0 :accessor next-id)
   (requests :initform '() :accessor requests
             :documentation "Live requests, newest first.")
   (levels :initform '() :accessor levels
           :documentation "Parked levels, innermost first: the mirror of SESSION-DEBUGGERS.")
   (closing :initform nil :accessor closing-p))
  (:documentation "A wasm REPL session. Each request runs in its own thread; a stop
keeps that thread parked until a restart leaves it."))

(defstruct (job (:constructor make-job ()))
  "A future: the next outcome a caller waits for."
  (done nil)
  (outcome nil)
  (abandoned nil))

(defstruct (request (:constructor make-request (id job)))
  id job thread call (before-calls '())
  (inbox '())
  (capture (make-string-output-stream)))

(defstruct (level (:constructor make-level (request number condition call restarts abort)))
  request number condition call restarts abort state)

(defmacro with-wlock ((conn) &body body)
  `(stack-concurrency:with-lock ((wlock ,conn)) ,@body))

(defun wake (conn)
  (stack-concurrency:condition-broadcast (wcv conn)))

;;; Spawn and connection info

(defun first-module (backend)
  (let ((module (backend-module backend)))
    (etypecase module
      (null (stack-wasm:read-wat "(module)"))
      ((or string cons) (stack-wasm:read-wat module))
      (pathname (stack-wasm:read-wasm module))
      ((vector (unsigned-byte 8)) (stack-wasm:read-wasm module))
      (stack-wasm:wasm-module module))))

(defmethod repl-spawn ((backend wasm-backend) &key command directory env timeout)
  (declare (ignore command directory env timeout))
  (let* ((engine (make-instance 'wasm-backend-lisp:lisp-engine))
         (instance (stack-wasm:instantiate engine (first-module backend)
                                           :imports (backend-imports backend))))
    (make-instance 'wasm-connection :backend backend :engine engine :instance instance)))

(defmethod repl-connect ((backend wasm-backend) &key host port)
  (declare (ignore host port))
  (error 'repl-not-supported :operation 'repl-connect))

(defparameter +capabilities+
  '(:eval :output :interrupt :compile-string :compiler-notes :redefine-function :patch-live-frame
    :break-on-error :backtrace :frame-locals :eval-in-frame :step :restart-arguments
    :restart-frame :return-from-frame :describe :documentation :arglist :completions :apropos
    :macroexpand))

(defmethod repl-capabilities ((conn wasm-connection))
  +capabilities+)

(defmethod repl-capability-gaps ((conn wasm-connection))
  '())

(defmethod repl-concurrent-p ((conn wasm-connection))
  nil)

(defmethod repl-connection-info ((conn wasm-connection))
  (make-instance 'connection-info
                 :pid nil
                 :language :wasm
                 :implementation "wasm-backend-lisp"
                 :version (asdf:component-version (asdf:find-system "wasm-backend-lisp"))
                 :features (mapcar (lambda (c) (string-downcase (symbol-name c)))
                                   (stack-wasm:engine-capabilities (connection-engine conn)))))

(defun check-open (conn)
  "Signal REPL-CONNECTION-ERROR once CONN is closed or closing."
  (when (or (closing-p conn) (not (repl-connected-p conn)))
    (error 'repl-connection-error :message "the wasm session is closed")))
