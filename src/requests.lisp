(in-package #:repl-backend-wasm)

;;; Requests and stops. Each request runs in its own thread. A stop parks that
;;; thread inside the stop's handler (PARK): the level exists exactly while
;;; PARK is on the thread's stack. Debugger calls post closures to the parked
;;; thread (SERVE), which runs them in the call's dynamic environment, so the
;;; engine's restarts and EVAL-IN-FRAME run in the call's thread. Every caller
;;; waits in AWAIT. Invariant: the request's JOB is the future that gets its next
;;; outcome (a stop or the final result).

(defparameter +wasm-restarts+
  '(stack-wasm:retry-instruction use-value stack-wasm:restart-frame stack-wasm:return-from-frame
    continue stack-wasm:step-into stack-wasm:step-over stack-wasm:step-out)
  "The engine's restarts, in the order a debugger-state lists them.")

(defun complete (conn job outcome)
  (with-wlock (conn)
    (setf (job-outcome job) outcome
          (job-done job) t))
  (wake conn))

(defun aborted-result (reason &optional (output ""))
  (make-instance 'eval-result :aborted t :reason reason :output output))

(defun take-capture (request)
  (get-output-stream-string (request-capture request)))

(defun flush-capture (conn request)
  (session-note-output conn (take-capture request)))

;;; Waiting

(defun deadline-after (seconds)
  (and seconds (+ (get-internal-real-time) (round (* seconds internal-time-units-per-second)))))

(defun seconds-left (deadline)
  (if deadline
      (max 0.01 (min 1 (/ (- deadline (get-internal-real-time)) internal-time-units-per-second)))
      1))

(defun interrupt-request (conn request)
  "Interrupt REQUEST's running call. Returns true when a call was interrupted."
  (let ((call (request-running-call conn request)))
    (and call (stack-wasm:interrupt-call call) t)))

(defun await (conn job request timeout)
  "JOB's outcome, waiting at most TIMEOUT seconds (NIL: no limit) at a time.
Timeout: REPL-TIMEOUT with KEEP-WAITING and INTERRUPT. A caller that unwinds
abandons JOB; the request runs on."
  (let ((deadline (deadline-after timeout))
        (done nil))
    (unwind-protect
         (loop
           (let ((status (with-wlock (conn)
                           (loop (cond ((job-done job) (return :done))
                                       ((session-closed-p conn) (return :closed))
                                       ((and deadline (>= (get-internal-real-time) deadline))
                                        (return :timeout))
                                       (t (stack-concurrency:condition-wait
                                           (wcv conn) (wlock conn) :timeout (seconds-left deadline))))))))
             (ecase status
               (:done (setf done t)
                (return (job-outcome job)))
               (:closed (error 'repl-connection-error :message "the wasm session was closed"))
               (:timeout
                (restart-case (error 'repl-timeout :seconds timeout
                                                   :request (format nil "wasm request ~D" (request-id request)))
                  (keep-waiting ()
                    :report "Wait as long again."
                    (setf deadline (deadline-after timeout)))
                  (interrupt ()
                    :report "Interrupt the call and return what it gives."
                    (interrupt-request conn request)
                    (setf deadline (deadline-after timeout))))))))
      (unless done
        (with-wlock (conn) (setf (job-abandoned job) t))))))

;;; The worker

(defmacro with-stop-handler ((conn request) &body body)
  ;; Re-established in every SERVE thunk: while PARK runs as a handler, the
  ;; HANDLER-BIND that called it is not active (CLHS 9.1.4.1).
  `(handler-bind ((stack-wasm:wasm-stop (lambda (c) (park ,conn ,request c))))
     ,@body))

(defun start-request (conn thunk)
  "Run THUNK in a new request thread. THUNK returns the printed values, or a
second value: the reason of a refusal. Returns the job and the request."
  (let* ((job (make-job))
         (request (with-wlock (conn)
                    (let ((r (make-request (incf (next-id conn)) job)))
                      (push r (requests conn))
                      r))))
    (setf (request-thread request)
          (stack-concurrency:make-thread (lambda () (run-request conn request thunk))
                                         :name (format nil "wasm repl request ~D" (request-id request))))
    (values job request)))

(defun run-request (conn request thunk)
  (let ((outcome
          (let ((*standard-output* (request-capture request)))
            (handler-case
                (restart-case
                    (with-stop-handler (conn request)
                      (multiple-value-bind (values refusal) (funcall thunk request)
                        (if refusal
                            (list :aborted refusal)
                            (list :values values))))
                  (abort ()
                    :report "Leave this request."
                    (list :aborted "aborted")))
              (error (e) (list :aborted (princ-to-string e)))))))
    (finish-request conn request outcome)))

(defun finish-request (conn request outcome)
  (let* ((job (with-wlock (conn)
                (setf (requests conn) (remove request (requests conn)))
                (request-job request)))
         (output (take-capture request)))
    (when (job-abandoned job)
      (session-note-output conn output)
      (setf output ""))
    (complete conn job
              (ecase (first outcome)
                (:values (make-instance 'eval-result :values (second outcome) :output output))
                (:aborted (aborted-result (second outcome) output))))))

;;; Stops

(defun request-levels (conn request)
  (remove request (levels conn) :key #'level-request :test-not #'eq))

(defun stop-restarts (c)
  "((NAME . RESTART) ...) of the wasm restarts C offers, in order, then our ABORT."
  (append (loop for name in +wasm-restarts+
                for restart = (find-restart name c)
                when restart collect (cons (symbol-name name) restart))
          (list (cons "ABORT" (find-restart 'abort)))))

(defun stop-state (request level c)
  (make-instance 'debugger-state
                 :thread (request-id request)
                 :level (level-number level)
                 :condition (princ-to-string c)
                 :condition-type (symbol-name (class-name (class-of c)))
                 :restarts (loop for (name . restart) in (level-restarts level)
                                 for i from 0
                                 collect (make-instance 'restart-info
                                                        :index i :name name
                                                        :description (princ-to-string restart)
                                                        :arguments (if (member name '("USE-VALUE" "RETURN-FROM-FRAME")
                                                                               :test #'string=)
                                                                       :some :none)
                                                        :interactive nil))))

(defun park (conn request c)
  "The handler of a stop: record it as a debugger level and serve the debugger
calls in this (the call's) thread until a restart leaves it. Declines a stop
without a call (it becomes an aborted result)."
  (let ((call (stack-wasm:wasm-stop-call c)))
    (unless call
      (return-from park nil))
    (setf (request-call request) call)
    (when (closing-p conn)
      (invoke-restart (find-restart 'abort)))
    (let* ((restarts (stop-restarts c))
           (level (make-level request
                              (1+ (length (with-wlock (conn) (request-levels conn request))))
                              c call restarts (cdr (car (last restarts)))))
           (state (stop-state request level c)))
      (setf (level-state level) state)
      (flush-capture conn request)
      (unwind-protect
           (progn
             (with-wlock (conn) (push level (levels conn)))
             (session-enter-debugger conn state)
             (complete conn (request-job request) state)
             (serve conn request))
        (with-wlock (conn) (setf (levels conn) (remove level (levels conn))))
        (session-leave-debugger conn state)))))

(defun take-inbox (conn request)
  (with-wlock (conn)
    (loop (let ((item (pop (request-inbox request))))
            (when item (return item)))
          (stack-concurrency:condition-wait (wcv conn) (wlock conn) :timeout 1))))

(defun serve (conn request)
  "Run the closures posted to REQUEST, each with its job as the request's job.
A closure that resumes the call never comes back here. The ABORT around each
closure is the ABORT of a stop inside it (the next level)."
  (loop
    (destructuring-bind (job . thunk) (take-inbox conn request)
      (with-wlock (conn) (setf (request-job request) job))
      (let ((outcome (handler-case
                         (restart-case (with-stop-handler (conn request) (funcall thunk))
                           (abort ()
                             :report "Leave this debugger level."
                             (aborted-result "aborted" (take-capture request))))
                       (error (e) (list :error e)))))
        (flush-capture conn request)
        (complete conn (with-wlock (conn) (request-job request)) outcome)))))

(defun post (conn request thunk &key (wait t))
  "Run THUNK in REQUEST's parked thread. Returns its outcome: a string, an
eval-result, a debugger-state or (:ERROR condition)."
  (let ((job (make-job)))
    (with-wlock (conn)
      (setf (request-inbox request) (append (request-inbox request) (list (cons job thunk)))))
    (wake conn)
    (when wait
      (await conn job request *repl-timeout*))))

;;; Interrupt selection

(defun parked-calls (conn)
  (with-wlock (conn) (mapcar #'level-call (levels conn))))

(defun running-calls (conn)
  "The engine's calls that are not parked at a stop."
  (set-difference (stack-wasm:engine-calls (connection-engine conn)) (parked-calls conn)))

(defun request-running-call (conn request)
  "REQUEST's call when it runs, else NIL. Before its first stop the call is the
running call the engine did not have when the request invoked it."
  (let ((running (running-calls conn)))
    (if (request-call request)
        (find (request-call request) running)
        (first (set-difference running (request-before-calls request))))))
