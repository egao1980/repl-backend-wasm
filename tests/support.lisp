(in-package #:repl-backend-wasm/tests)

;;; Helpers shared by the test files. Public interface only.

(defun print-host ()
  "A host function [i32] -> [] that writes its argument in decimal to *STANDARD-OUTPUT*."
  (stack-wasm:make-host-function '((:i32) ())
                                 (lambda (x) (format t "~D" x) (values))
                                 :name "print"))

(defun failing-host ()
  "A host function [] -> [i32] that signals a Lisp error."
  (stack-wasm:make-host-function '(() (:i32))
                                 (lambda () (error "host exploded"))
                                 :name "explode"))

(defun printing-backend (&rest initargs)
  "A backend whose first module imports env.print and env.explode."
  (apply #'make-wasm-backend
         :module "(module
  (import \"env\" \"print\" (func $print (param i32)))
  (import \"env\" \"explode\" (func $explode (result i32))))"
         :imports `(("env" . (("print" . ,(print-host))
                             ("explode" . ,(failing-host)))))
         initargs))

(defun abort-all (conn)
  "Leave every pending debugger level of CONN."
  (loop repeat 20
        for state = (repl-debugger-state conn)
        while state
        do (handler-case (repl-invoke-restart conn (restart-index state "ABORT"))
             (repl-not-in-debugger () (return)))))

(defmacro with-session ((var &optional (backend '(make-wasm-backend))) &body body)
  "Run BODY with VAR a fresh session of BACKEND; disconnect it afterwards."
  `(let ((,var (repl-spawn ,backend)))
     (unwind-protect (progn ,@body)
       (ignore-errors (abort-all ,var))
       (ignore-errors (repl-disconnect ,var :kill t)))))

(defun restart-names (state)
  (mapcar (lambda (r) (string-upcase (string (restart-info-name r))))
          (debugger-state-restarts state)))

(defun restart-index (state name)
  "Index of the restart of STATE whose name is NAME (case ignored), or NIL."
  (let ((r (find name (debugger-state-restarts state)
                 :key (lambda (r) (string (restart-info-name r)))
                 :test #'string-equal)))
    (and r (restart-info-index r))))

(defun restart-named (state name)
  (find name (debugger-state-restarts state)
        :key (lambda (r) (string (restart-info-name r)))
        :test #'string-equal))

(defun vals (result)
  "The printed values of RESULT when it is a successful eval-result, else :FAILED."
  (if (and (typep result 'eval-result) (not (eval-result-aborted-p result)))
      (eval-result-values result)
      (list :failed result)))

(defun aborted-with (result text)
  "True when RESULT is an aborted eval-result whose reason contains TEXT."
  (and (typep result 'eval-result)
       (eval-result-aborted-p result)
       (stringp (eval-result-reason result))
       (search text (eval-result-reason result) :test #'char-equal)
       t))

(defun contains (text string)
  (and (stringp string) (search text string :test #'char-equal) t))

(defun frame-descriptions (conn)
  (mapcar #'frame-info-description (repl-backtrace conn :start 0 :end 50)))

(defparameter *avg*
  ";; mean of two numbers
(func $avg (param $sum i32) (param $n i32) (result i32)
  (i32.div_s (local.get $sum) (local.get $n)))")

(defparameter *avg-fixed*
  "(func $avg (param $sum i32) (param $n i32) (result i32)
  (if (result i32) (i32.eqz (local.get $n)) (then (i32.const 0))
    (else (i32.div_s (local.get $sum) (local.get $n)))))")
