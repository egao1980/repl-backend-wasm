(in-package #:repl-backend-wasm/tests)

;;; save-session (repl-backend-wasm#2): the session as a standard .wasm, and a
;;; backend started from one.

(defun temp-wasm-path ()
  (merge-pathnames (format nil "repl-backend-wasm-~36r.wasm" (random (expt 36 8) (make-random-state t)))
                   (uiop:temporary-directory)))

(defun only-value (result)
  (first (eval-result-values result)))

(deftest save-and-load-back
  (let ((path (temp-wasm-path)))
    (unwind-protect
         (progn
           (with-session (w (printing-backend))
             (repl-eval w ";; running total
(global $total (mut i32) (i32.const 0))")
             (repl-eval w ";; add to the total
(func $add (param $x i32) (result i32)
  (global.set $total (i32.add (global.get $total) (local.get $x)))
  (global.get $total))")
             (repl-eval w "(memory 1)")
             (repl-eval w "(data (i32.const 8) \"hi\")")
             (ok (equal "(i32.const 5)" (only-value (repl-eval w "(call $add (i32.const 5))"))))
             (ok (equal path (save-session w path)) "returns the destination")
             (ok (probe-file path))
             (let ((octets (save-session w nil)))
               (ok (typep octets '(vector (unsigned-byte 8))) "NIL gives the octets")
               (ok (equalp #(0 #x61 #x73 #x6d) (subseq octets 0 4)) "a standard binary"))
             (ok (equal "(i32.const 7)" (only-value (repl-eval w "(call $add (i32.const 2))")))
                 "the session goes on after a save"))
           (testing "a backend started from the saved file"
             (with-session (v (make-wasm-backend :module path
                                                 :imports `(("env" . (("print" . ,(print-host))
                                                                     ("explode" . ,(failing-host)))))))
               (ok (equal "(i32.const 6)" (only-value (repl-eval v "(call $add (i32.const 1))")))
                   "globals keep the value they had at the save")
               (ok (equal "(i32.const 104)" (only-value (repl-eval v "(i32.load8_u (i32.const 8))")))
                   "memory too")
               (ok (search "add to the total" (repl-describe v "$add")) "comments and names come back")
               (ok (equal "(param $x i32) (result i32)" (repl-arglist v "$add")))))
           (testing "octets work as a module too"
             (let ((octets (with-session (w) (repl-eval w "(func $one (result i32) (i32.const 1))")
                             (save-session w nil))))
               (with-session (v (make-wasm-backend :module octets))
                 (ok (equal "(i32.const 1)" (only-value (repl-eval v "(call $one)"))))))))
      (when (probe-file path) (delete-file path)))))

(deftest save-refused-while-stopped
  (with-session (w)
    (repl-eval w "(func $boom (result i32) (unreachable))")
    (ok (typep (repl-eval w "(call $boom)") 'debugger-state))
    (ok (signals (save-session w nil) 'stack-wasm:wasm-call-running)
        "a pending stop: the instance is not idle")
    (abort-all w)
    (ok (typep (save-session w nil) '(vector (unsigned-byte 8))) "idle again: it saves"))
  (let ((w (repl-spawn (make-wasm-backend))))
    (repl-disconnect w :kill t)
    (ok (signals (save-session w nil) 'repl-error) "a closed session")))
