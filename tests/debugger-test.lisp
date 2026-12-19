(in-package #:repl-backend-wasm/tests)

;;; Stops as debugger states: frames, locals, eval in frame, restarts,
;;; stepping, interrupt, timeout.

(defun avg-stop (w)
  "Define $avg and stop it on a division by zero. â the debugger-state."
  (repl-eval w *avg*)
  (repl-eval w "(call $avg (i32.const 10) (i32.const 2))")
  (repl-eval w "(call $avg (i32.const 10) (i32.const 0))"))

(deftest a-trap-is-a-debugger-state
  (with-session (w)
    (let ((state (avg-stop w)))
      (ok (typep state 'debugger-state))
      (when (typep state 'debugger-state)
        (ok (contains "integer divide by zero" (debugger-state-condition state)))
        (ok (equal (debugger-state-condition-type state) "WASM-INTEGER-DIVIDE-BY-ZERO"))
        (ok (integerp (debugger-state-thread state)))
        (ok (eql (debugger-state-level state) 1))
        (ok (eq state (repl-debugger-state w)))
        (let ((names (restart-names state)))
          (ok (equal (car (last names)) "ABORT") "ABORT is last")
          (dolist (name '("RETRY-INSTRUCTION" "USE-VALUE" "RESTART-FRAME" "RETURN-FROM-FRAME"))
            (ok (member name names :test #'string=) name)))
        (ok (eq (restart-info-arguments (restart-named state "USE-VALUE")) :some))
        (ok (eq (restart-info-arguments (restart-named state "RETURN-FROM-FRAME")) :some))
        (ok (eq (restart-info-arguments (restart-named state "ABORT")) :none))
        (ok (eq (restart-info-arguments (restart-named state "RETRY-INSTRUCTION")) :none))
        (ok (null (restart-info-interactive-p (restart-named state "ABORT"))))
        (testing "backtrace: the trap, then the $repl function"
          (let ((frames (repl-backtrace w)))
            (ok (= (length frames) 2))
            (ok (equal (frame-info-description (first frames)) "func 0 $avg, i32.div_s (body 2)"))
            (ok (contains "$repl:i32" (frame-info-description (second frames))))
            (ok (equal (mapcar #'frame-info-index frames) '(0 1)))
            (ok (every #'frame-info-restartable-p frames))))
        (testing "locals"
          (let ((locals (repl-frame-locals w 0)))
            (ok (equal (mapcar #'frame-local-name locals) '("$sum" "$n")))
            (ok (equal (mapcar #'frame-local-value locals) '("(i32.const 10)" "(i32.const 0)")))
            (ok (equal (mapcar #'frame-local-id locals) '(0 1)))))
        (testing "eval in frame"
          (ok (equal (repl-eval-in-frame w 0 "(local.get $sum)") "(i32.const 10)"))
          (ok (equal (repl-eval-in-frame w 0 "(local.get $sum) (local.get $n)") "(i32.const 10) (i32.const 0)"))
          (ok (equal (repl-eval-in-frame w 0 "(local.set $n (i32.const 5))") ""))
          (ok (equal (repl-eval-in-frame w 0 "(local.get $n)") "(i32.const 5)") "a set local stays set")
          (ok (signals (repl-eval-in-frame w 0 "(local.get $nope)") 'repl-remote-error))
          (ok (signals (repl-eval-in-frame w 0 "(i32.add (i32.const 1) (f32.const 1))") 'repl-remote-error)))
        (ok (signals (repl-invoke-restart w 99) 'repl-invalid-restart))
        (testing "abort"
          (let ((r (repl-invoke-restart w (restart-index state "ABORT"))))
            (ok (typep r 'eval-result))
            (ok (and (typep r 'eval-result) (eval-result-aborted-p r))))
          (ok (null (repl-debugger-state w)))
          (ok (equal (vals (repl-eval w "(call $avg (i32.const 9) (i32.const 3))")) '("(i32.const 3)"))
              "the session works after an abort"))))))

(deftest fix-and-continue
  (with-session (w)
    (let ((state (avg-stop w)))
      (ok (typep state 'debugger-state))
      (testing "a redefinition while the call is stopped"
        (ok (equal (vals (repl-eval w *avg-fixed*)) '("redefined func 0 $avg")))
        (ok (eq state (repl-debugger-state w)) "the stop is still pending"))
      (testing "restart the frame: it runs the new body"
        (let ((r (repl-restart-frame w 0)))
          (ok (equal (vals r) '("(i32.const 0)"))))
        (ok (null (repl-debugger-state w)))))))

(deftest restarts
  (with-session (w)
    (testing "use-value with arguments"
      (let* ((state (avg-stop w))
             (r (repl-invoke-restart w (restart-index state "USE-VALUE") :arguments '("(i32.const 99)"))))
        (ok (equal (vals r) '("(i32.const 99)")))))
    (testing "return-from-frame"
      (repl-eval w "(call $avg (i32.const 1) (i32.const 0))")
      (ok (equal (vals (repl-return-from-frame w 0 "(i32.const 7)")) '("(i32.const 7)")))
      (repl-eval w "(call $avg (i32.const 1) (i32.const 0))")
      (ok (equal (vals (repl-return-from-frame w 1 "(i32.const 8)")) '("(i32.const 8)")) "from the $repl frame"))
    (testing "return-from-frame through the restart and its arguments"
      (let ((state (repl-eval w "(call $avg (i32.const 1) (i32.const 0))")))
        (ok (equal (vals (repl-invoke-restart w (restart-index state "RETURN-FROM-FRAME")
                                              :arguments '("(i32.add (local.get $sum) (i32.const 1))")))
                   '("(i32.const 2)")))))
    (testing "restart-frame through the restart: frame 0, from its original arguments"
      (let ((state (repl-eval w "(call $avg (i32.const 6) (i32.const 0))")))
        (ok (equal (repl-eval-in-frame w 0 "(local.set $n (i32.const 2))") ""))
        (let ((again (repl-invoke-restart w (restart-index state "RESTART-FRAME"))))
          (ok (typep again 'debugger-state) "$n is 0 again, so it stops again")
          (ok (and (typep again 'debugger-state)
                   (contains "integer divide by zero" (debugger-state-condition again))))))
      (abort-all w))
    (testing "retry after a fix"
      (repl-eval w "(memory 0) (func $peek (result i32) (i32.load (i32.const 0)))")
      (let ((state (repl-eval w "(call $peek)")))
        (ok (typep state 'debugger-state))
        (when (typep state 'debugger-state)
          (ok (contains "out of bounds memory access" (debugger-state-condition state)))
          (ok (equal (vals (repl-eval w "(memory.grow (i32.const 1))")) '("(i32.const 0)")))
          (ok (equal (vals (repl-invoke-restart w (restart-index state "RETRY-INSTRUCTION"))) '("(i32.const 0)"))))))
    (ok (null (repl-debugger-states w)))))

(deftest nested-levels
  (with-session (w)
    (let* ((outer (avg-stop w))
           (inner (repl-eval-in-frame w 0 "unreachable")))
      (ok (typep inner 'debugger-state))
      (when (typep inner 'debugger-state)
        (ok (eql (debugger-state-level inner) 2))
        (ok (contains "unreachable" (debugger-state-condition inner)))
        (ok (equal (repl-debugger-states w) (list inner outer)))
        (ok (equal (car (last (restart-names inner))) "ABORT"))
        (let ((r (repl-invoke-restart w (restart-index inner "ABORT"))))
          (ok (and (typep r 'eval-result) (eval-result-aborted-p r))))
        (ok (eq (repl-debugger-state w) outer) "the outer stop stays")
        (ok (equal (repl-eval-in-frame w 0 "(local.get $sum)") "(i32.const 10)") "and works"))
      (testing "a restart of the outer level aborts the inner ones"
        (repl-eval-in-frame w 0 "unreachable")
        (ok (= (length (repl-debugger-states w)) 2))
        (let ((r (repl-invoke-restart w (restart-index outer "USE-VALUE")
                                      :level (debugger-state-level outer)
                                      :arguments '("(i32.const 4)"))))
          (ok (equal (vals r) '("(i32.const 4)"))))
        (ok (null (repl-debugger-states w)))))))

(deftest host-error-stops
  (with-session (w (printing-backend))
    (let ((state (repl-eval w "(i32.add (call $explode) (i32.const 1))")))
      (ok (typep state 'debugger-state))
      (when (typep state 'debugger-state)
        (ok (contains "host exploded" (debugger-state-condition state)))
        (ok (member "USE-VALUE" (restart-names state) :test #'string=))
        (ok (equal (vals (repl-invoke-restart w (restart-index state "USE-VALUE") :arguments '("(i32.const 41)")))
                   '("(i32.const 42)")))))))

(deftest stepping
  (with-session (w)
    (testing ";;@step stops before the first instruction"
      (let ((state (repl-eval w (format nil ";;@step~%(i32.const 1) (i32.const 2) i32.add"))))
        (ok (typep state 'debugger-state))
        (when (typep state 'debugger-state)
          (ok (contains "stepped" (debugger-state-condition state)))
          (dolist (name '("CONTINUE" "STEP-INTO" "STEP-OVER" "STEP-OUT" "ABORT"))
            (ok (member name (restart-names state) :test #'string=) name))
          (let ((next (repl-step w 0 :mode :into)))
            (ok (typep next 'debugger-state))
            (ok (and (typep next 'debugger-state) (contains "stepped" (debugger-state-condition next)))))
          (ok (equal (vals (repl-invoke-restart w (restart-index (repl-debugger-state w) "CONTINUE")))
                     '("(i32.const 3)"))))))
    (testing "into a callee, then out"
      (repl-eval w *avg*)
      (let ((state (repl-eval w (format nil ";;@step~%(call $avg (i32.const 4) (i32.const 2))"))))
        (ok (typep state 'debugger-state))
        (let ((in-avg (loop repeat 10
                            for s = (repl-step w 0 :mode :into)
                            while (typep s 'debugger-state)
                            when (contains "$avg" (first (frame-descriptions w)))
                              return s)))
          (ok in-avg "stepping into reaches $avg")
          (ok (= (length (repl-backtrace w)) 2)))
        (let ((r (loop repeat 20
                       for s = (repl-step w 0 :mode :out)
                       unless (typep s 'debugger-state) return s)))
          (ok (equal (vals r) '("(i32.const 2)")) "stepping out finishes"))))
    (testing "step at a trap is refused"
      (repl-eval w "(call $avg (i32.const 1) (i32.const 0))")
      (ok (signals (repl-step w 0 :mode :into) 'repl-error))
      (abort-all w))))

(defparameter *endless* "(loop $l (br $l))")

(deftest interrupt
  (with-session (w)
    (let* ((result nil)
           (worker (stack-concurrency:make-thread (lambda () (setf result (repl-eval w *endless* :timeout 30)))
                                                  :name "wasm interrupt test")))
      (sleep 0.5)
      (ok (repl-interrupt w))
      (stack-concurrency:join-thread worker)
      (ok (typep result 'debugger-state))
      (when (typep result 'debugger-state)
        (ok (contains "interrupted" (debugger-state-condition result)))
        (ok (member "CONTINUE" (restart-names result) :test #'string=))
        (ok (contains "$repl" (first (frame-descriptions w))))
        (let ((r (repl-invoke-restart w (restart-index result "ABORT"))))
          (ok (and (typep r 'eval-result) (eval-result-aborted-p r)))))
      (ok (equal (vals (repl-eval w "(i32.const 1)")) '("(i32.const 1)")) "the session works again"))))

(deftest timeout
  (with-session (w)
    (testing "repl-timeout, and its interrupt restart returns the stop"
      (let ((r (handler-bind ((repl-timeout (lambda (c) (invoke-restart (find-restart 'interrupt c)))))
                 (repl-eval w *endless* :timeout 0.3))))
        (ok (typep r 'debugger-state))
        (ok (and (typep r 'debugger-state) (contains "interrupted" (debugger-state-condition r)))))
      (abort-all w))
    (testing "keep-waiting waits again"
      (let* ((waited 0)
             (r (handler-bind ((repl-timeout (lambda (c)
                                               (if (< (incf waited) 3)
                                                   (invoke-restart (find-restart 'keep-waiting c))
                                                   (invoke-restart (find-restart 'interrupt c))))))
                  (repl-eval w *endless* :timeout 0.2))))
        (ok (= waited 3))
        (ok (typep r 'debugger-state)))
      (abort-all w))
    (testing "an abandoned request stops later; the stop is recorded"
      (ok (signals (repl-eval w *endless* :timeout 0.3) 'repl-timeout))
      (repl-interrupt w)
      (let ((stop (loop repeat 50
                        for s = (repl-debugger-state w)
                        when s return s
                        do (sleep 0.1))))
        (ok (typep stop 'debugger-state))
        (abort-all w)))
    (ok (equal (vals (repl-eval w "(i32.const 2)")) '("(i32.const 2)")))))

(deftest events
  (with-session (w)
    (let ((seen '()))
      (setf (repl-event-listener w) (lambda (kind data) (declare (ignore data)) (push kind seen)))
      (avg-stop w)
      (ok (member :debug seen))
      (abort-all w)
      (ok (member :debug-return seen)))))

(deftest disconnect
  (let ((w (repl-spawn (make-wasm-backend))))
    (ok (repl-connected-p w))
    (ok (typep (avg-stop w) 'debugger-state))
    (repl-disconnect w)
    (ok (not (repl-connected-p w)))
    (ok (null (repl-debugger-state w)) "pending stops are aborted")
    (ok (signals (repl-eval w "(i32.const 1)") 'repl-error))))
