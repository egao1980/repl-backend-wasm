(in-package #:repl-backend-wasm)

;;; repl-protocol methods: eval, the debugger, interrupt, disconnect.

(defmethod repl-eval ((conn wasm-connection) string &key timeout &allow-other-keys)
  (check-open conn)
  (multiple-value-bind (job request)
      (start-request conn (lambda (request) (run-input conn request string)))
    (await conn job request (or timeout *repl-timeout*))))

;;; The innermost level

(defun innermost-level (conn)
  (let ((state (session-require-debugger conn)))
    (or (with-wlock (conn) (find state (levels conn) :key #'level-state))
        (error 'repl-not-in-debugger))))

(defun level-at (conn number)
  "Level NUMBER of the innermost stop's request (NIL: the innermost level)."
  (let ((innermost (innermost-level conn)))
    (if (or (null number) (eql number (level-number innermost)))
        innermost
        (or (with-wlock (conn)
              (find-if (lambda (level)
                         (and (eq (level-request level) (level-request innermost))
                              (eql (level-number level) number)))
                       (levels conn)))
            (error 'repl-not-in-debugger)))))

(defun level-frame (level index)
  (or (nth index (stack-wasm:call-frames (level-call level)))
      (error 'repl-remote-error :reason (format nil "no frame ~D" index))))

(defun frame-values (frame string)
  "Run the WAT instructions STRING in FRAME. Returns the values and their types."
  (let* ((instance (stack-wasm:frame-instance frame))
         (module (stack-wasm:instance-module instance))
         (instructions (multiple-value-bind (object kind)
                           (stack-wasm:read-wat-input string :module module :func (stack-wasm:frame-func frame))
                         (unless (eq kind :instructions)
                           (error 'repl-remote-error :reason "not instructions"))
                         object))
         (types (stack-wasm:type-instructions instructions :module module
                                                           :locals (stack-wasm:frame-local-types frame))))
    (values (stack-wasm:eval-in-frame frame instructions) types)))

(defun resume (conn level thunk)
  "Post THUNK (it resumes LEVEL's call) to LEVEL's thread. Returns what the call gives
next. A failure before the call resumes is an aborted result; the level stays."
  (let ((outcome (post conn (level-request level) thunk)))
    (if (and (consp outcome) (eq (first outcome) :error))
        (aborted-result (princ-to-string (second outcome)))
        outcome)))

(defun argument-values (level strings)
  (loop with frame = (level-frame level 0)
        for s in strings
        append (values (frame-values frame s))))

(defmethod repl-invoke-restart ((conn wasm-connection) restart &key level arguments &allow-other-keys)
  (check-open conn)
  (let* ((target (level-at conn level))
         (entry (if (and (integerp restart) (< -1 restart (length (level-restarts target))))
                    (nth restart (level-restarts target))
                    (error 'repl-invalid-restart :index restart :count (length (level-restarts target)))))
         (c (level-condition target)))
    (resume conn target
            (lambda ()
              (let ((values (argument-values target arguments))
                    (name (car entry)))
                (cond ((string= name "USE-VALUE") (invoke-restart (cdr entry) values))
                      ((string= name "RETURN-FROM-FRAME")
                       (stack-wasm:return-from-frame (level-frame target 0) values c))
                      ((string= name "RESTART-FRAME")
                       (stack-wasm:restart-frame (level-frame target 0) c))
                      (t (invoke-restart (cdr entry)))))))))

(defmethod repl-restart-frame ((conn wasm-connection) frame)
  (check-open conn)
  (let ((level (innermost-level conn)))
    (resume conn level (lambda () (stack-wasm:restart-frame (level-frame level frame) (level-condition level))))))

(defmethod repl-return-from-frame ((conn wasm-connection) frame string)
  (check-open conn)
  (let ((level (innermost-level conn)))
    (resume conn level
            (lambda ()
              (let ((f (level-frame level frame)))
                (stack-wasm:return-from-frame f (values (frame-values f string)) (level-condition level)))))))

(defparameter +step-restarts+ '((:into . "STEP-INTO") (:next . "STEP-OVER") (:out . "STEP-OUT")))

(defmethod repl-step ((conn wasm-connection) frame &key (mode :into) &allow-other-keys)
  (declare (ignore frame))
  (check-open conn)
  (let* ((level (innermost-level conn))
         (name (or (cdr (assoc mode +step-restarts+))
                   (error 'repl-remote-error :reason (format nil "unknown step mode ~S" mode))))
         (entry (or (assoc name (level-restarts level) :test #'string=)
                    (error 'repl-remote-error :reason (format nil "this stop offers no ~(~A~)" name)))))
    (resume conn level (lambda () (invoke-restart (cdr entry))))))

(defmethod repl-eval-in-frame ((conn wasm-connection) frame string &key &allow-other-keys)
  (check-open conn)
  (let* ((level (innermost-level conn))
         (outcome (post conn (level-request level)
                        (lambda ()
                          (let ((f (level-frame level frame)))
                            (multiple-value-bind (values types) (frame-values f string)
                              (format nil "~{~A~^ ~}"
                                      (print-values values types (stack-wasm:frame-instance f)))))))))
    (if (and (consp outcome) (eq (first outcome) :error))
        (let ((e (second outcome)))
          (if (typep e 'repl-error)
              (error e)
              (error 'repl-remote-error :reason (princ-to-string e))))
        outcome)))

(defmethod repl-backtrace ((conn wasm-connection) &key (start 0) end &allow-other-keys)
  (check-open conn)
  (let* ((level (innermost-level conn))
         (frames (stack-wasm:call-frames (level-call level))))
    (loop for frame in frames
          for i from 0
          when (and (>= i (or start 0)) (or (null end) (< i end)))
            collect (make-instance 'frame-info :index i
                                               :description (stack-wasm:frame-description frame)
                                               :restartable t))))

(defmethod repl-frame-locals ((conn wasm-connection) frame)
  (check-open conn)
  (let* ((f (level-frame (innermost-level conn) frame))
         (instance (stack-wasm:frame-instance f)))
    (loop for name in (stack-wasm:frame-local-names f)
          for value in (stack-wasm:frame-locals f)
          for type in (stack-wasm:frame-local-types f)
          for i from 0
          collect (make-instance 'frame-local
                                 :name (if name (format nil "$~A" name) (format nil "local ~D" i))
                                 :id i
                                 :value (print-value value type instance)))))

;;; Interrupt and disconnect

(defmethod repl-interrupt ((conn wasm-connection) &key thread &allow-other-keys)
  (let* ((request (with-wlock (conn)
                    (if (integerp thread)
                        (find thread (requests conn) :key #'request-id)
                        (first (requests conn)))))
         (call (or (and request (request-running-call conn request))
                   (first (running-calls conn)))))
    (and call (stack-wasm:interrupt-call call) t)))

(defun outermost-level (conn request)
  (car (last (with-wlock (conn) (request-levels conn request)))))

(defmethod repl-disconnect ((conn wasm-connection) &key kill)
  (declare (ignore kill))
  (let ((live (with-wlock (conn)
                (setf (closing-p conn) t)
                (copy-list (requests conn)))))
    (dolist (request live)
      (let ((outermost (outermost-level conn request)))
        (if outermost
            (post conn request (lambda () (invoke-restart (level-abort outermost))) :wait nil)
            (interrupt-request conn request))))
    (dolist (request live)
      (handler-case (stack-concurrency:join-thread (request-thread request) :timeout 5)
        (error () nil)))
    (loop for state = (repl-debugger-state conn)
          while state
          do (session-leave-debugger conn state))
    (session-note-closed conn "disconnected")
    (wake conn)
    t))
