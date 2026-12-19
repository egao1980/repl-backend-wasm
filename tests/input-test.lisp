(in-package #:repl-backend-wasm/tests)

;;; Input rules: fields, (module ...), instructions, comments, refusals.

(deftest fields-add-and-redefine
  (with-session (w)
    (ok (equal (vals (repl-eval w *avg*)) '("added func 0 $avg")))
    (ok (equal (vals (repl-eval w "(call $avg (i32.const 10) (i32.const 2))")) '("(i32.const 5)")))
    (testing "a func with an inline export is two fields"
      (ok (equal (vals (repl-eval w "(func $add (export \"add\") (param i32 i32) (result i32)
  (i32.add (local.get 0) (local.get 1)))"))
                 '("added func 2 $add" "added export \"add\""))))
    (testing "other kinds; a field without a name"
      (ok (equal (vals (repl-eval w "(memory 1) (global $g (mut i32) (i32.const 7))"))
                 '("added memory 0" "added global 0 $g"))))
    (testing "a redefinition takes the old index"
      (ok (equal (vals (repl-eval w *avg-fixed*)) '("redefined func 0 $avg")))
      (ok (equal (vals (repl-eval w "(call $avg (i32.const 10) (i32.const 0))")) '("(i32.const 0)"))))
    (testing "callers see the redefinition"
      (repl-eval w "(func $one (result i32) (i32.const 1))")
      (repl-eval w "(func $calls-one (result i32) (call $one))")
      (ok (equal (vals (repl-eval w "(call $calls-one)")) '("(i32.const 1)")))
      (ok (equal (vals (repl-eval w "(func $one (result i32) (i32.const 2))")) '("redefined func 3 $one")))
      (ok (equal (vals (repl-eval w "(call $calls-one)")) '("(i32.const 2)"))))
    (testing "state lives in the instance"
      (repl-eval w "(global.set $g (i32.const 41))")
      (ok (equal (vals (repl-eval w "(i32.add (global.get $g) (i32.const 1))")) '("(i32.const 42)")))
      (repl-eval w "(i32.store (i32.const 8) (i32.const 1234))")
      (ok (equal (vals (repl-eval w "(i32.load (i32.const 8))")) '("(i32.const 1234)"))))))

(deftest module-input-replaces-the-instance
  (with-session (w)
    (repl-eval w "(func $old (result i32) (i32.const 1))")
    (let ((before (connection-instance w)))
      (ok (typep before 'stack-wasm:wasm-instance))
      (ok (equal (vals (repl-eval w "(module (func $m (export \"m\") (result i32) (i32.const 5)))"))
                 '("added func 0 $m" "added export \"m\"")))
      (ok (not (eq before (connection-instance w))) "a new instance")
      (ok (typep (connection-engine w) 'wasm-backend-lisp:lisp-engine))
      (ok (equal (vals (repl-eval w "(call $m)")) '("(i32.const 5)")))
      (ok (aborted-with (repl-eval w "(call $old)") "") "the old module is gone"))))

(deftest instructions-run-as-a-function
  (with-session (w)
    (ok (equal (vals (repl-eval w "(i32.add (i32.const 1) (i32.const 2))")) '("(i32.const 3)")))
    (testing "flat instructions"
      (ok (equal (vals (repl-eval w "i32.const 6 i32.const 7 i32.mul")) '("(i32.const 42)"))))
    (testing "several results, in order"
      (ok (equal (vals (repl-eval w "(i32.const 1) (i64.const -1)")) '("(i32.const 1)" "(i64.const -1)"))))
    (testing "no results"
      (ok (equal (vals (repl-eval w "(nop)")) '())))
    (testing "i32 wraps and prints signed"
      (ok (equal (vals (repl-eval w "(i32.add (i32.const 0x7fffffff) (i32.const 1))")) '("(i32.const -2147483648)"))))
    (testing "floats print as WAT that reads back to the same bits"
      (destructuring-bind (&optional printed &rest more) (vals (repl-eval w "(f32.const 1.5)"))
        (ok (null more))
        (ok (stringp printed))
        (when (stringp printed)
          (let ((node (first (stack-wasm:read-wat-input printed))))
            (ok (eq (stack-wasm:instruction-op node) :f32.const))
            (ok (eql (first (stack-wasm:instruction-args node)) #x3FC00000)))))
      (let ((printed (first (vals (repl-eval w "(f64.const nan:0x4)")))))
        (ok (stringp printed))
        (when (stringp printed)
          (let ((node (first (stack-wasm:read-wat-input printed))))
            (ok (eq (stack-wasm:instruction-op node) :f64.const))
            (ok (eql (first (stack-wasm:instruction-args node)) #x7FF0000000000004) "a NaN payload kept")))))
    (testing "references"
      (ok (equal (vals (repl-eval w "(ref.null func)")) '("(ref.null func)")))
      (ok (equal (vals (repl-eval w "(ref.null extern)")) '("(ref.null extern)")))
      (repl-eval w "(func $f) (elem declare func $f)")
      (ok (equal (vals (repl-eval w "(ref.func $f)")) '("(ref.func $f)")))
      (ok (find-if (lambda (name) (and name (eql 0 (search "repl:ref." name))))
                   (mapcar #'stack-wasm:func-name
                           (stack-wasm:module-funcs (stack-wasm:instance-module (connection-instance w)))))
          "a typed (ref N) result names the function $repl:ref.N")
      (ok (stack-wasm:read-wat (stack-wasm:write-wat (stack-wasm:instance-module (connection-instance w))))
          "the session prints as WAT that reads back"))
    (testing "the function is $repl and the result types"
      (let ((described (repl-describe w "$repl:i32")))
        (ok (contains "(func $repl:i32" described))
        (ok (contains "(result i32)" described)))
      (ok (contains "(func $repl:i32:i64" (repl-describe w "$repl:i32:i64")))
      (ok (contains "(func $repl" (repl-describe w "$repl"))))
    (testing "comments only: nothing runs"
      (ok (equal (vals (repl-eval w ";;@think 1")) '()))
      (ok (equal (vals (repl-eval w "")) '())))))

(deftest comments-are-kept
  (with-session (w)
    (repl-eval w (format nil ";;@think 1~%;; doc line~%(func $c (result i32) (i32.const 3))"))
    (ok (contains ";;@think 1" (repl-describe w "$c")))
    (ok (equal (repl-documentation w "$c") (format nil "@think 1~%doc line")))
    (testing "in instructions: the comment goes with the instruction into $repl..."
      (ok (equal (vals (repl-eval w (format nil ";;@think 2~%(i32.const 7)"))) '("(i32.const 7)")))
      (ok (contains ";;@think 2" (repl-describe w "$repl:i32"))))
    (testing "block comments"
      (ok (equal (vals (repl-eval w "(; why ;) (i32.const 8)")) '("(i32.const 8)"))))))

(deftest refusals-are-aborted-results
  (with-session (w)
    (repl-eval w "(func $f (result i32) (i32.const 1))")
    (flet ((refused (input text)
             (let ((r (repl-eval w input)))
               (ok (aborted-with r text) (format nil "~S refused with ~S: ~A" input text r))
               (ok (null (repl-debugger-state w)) "no debugger level"))))
      (refused "(i32.add (i32.const 1)" "")
      (refused "(call $nope)" "nope")
      (refused "(func $g (result i32) (i32.const 1)) (i32.const 2)" "")
      (refused "(i32.add (i32.const 1) (f32.const 2))" "type mismatch")
      (refused "(func $bad (result i32) (f32.const 2))" "type mismatch")
      (refused "(import \"env\" \"g\" (func))" "cannot add an import")
      (refused "(start $f)" "start")
      (refused "(func $f (result i64) (i64.const 1))" "type of a live field cannot change")
      (refused "i32.add" "instructions take operands: [i32 i32]")
      (refused "(i32.eqz)" "instructions take operands: [i32]"))
    (testing "the session still works"
      (ok (equal (vals (repl-eval w "(call $f)")) '("(i32.const 1)"))))))

(deftest output
  (with-session (w (printing-backend))
    (let ((r (repl-eval w "(call $print (i32.const 42))")))
      (ok (equal (vals r) '()))
      (ok (equal (eval-result-output r) "42")))
    (testing "output before a stop goes to repl-output"
      (repl-output w :clear t)
      (let ((state (repl-eval w "(call $print (i32.const 7)) unreachable")))
        (ok (typep state 'debugger-state))
        (ok (contains "7" (repl-output w)))))))

(deftest first-module-and-bounds
  (testing "a first module as text with a start"
    (with-session (w (make-wasm-backend :module "(module (global $g (mut i32) (i32.const 0))
  (func $init (global.set $g (i32.const 9))) (start $init))"))
      (ok (equal (vals (repl-eval w "(global.get $g)")) '("(i32.const 9)")))))
  (testing "a first module as a wasm-module"
    (with-session (w (make-wasm-backend :module (stack-wasm:read-wat "(module (func $k (result i32) (i32.const 11)))")))
      (ok (equal (vals (repl-eval w "(call $k)")) '("(i32.const 11)")))))
  (testing "a first module as WAT forms (wasm-protocol 0.18.0)"
    (let ((n 12))
      (with-session (w (make-wasm-backend :module `((module (func $k (result i32) (i32.const ,n))))))
        (ok (equal (vals (repl-eval w "(call $k)")) '("(i32.const 12)"))))))
  (testing "fuel bounds each call"
    (with-session (w (make-wasm-backend :fuel 1000))
      (let ((state (repl-eval w "(loop $l (br $l))")))
        (ok (typep state 'debugger-state))
        (when (typep state 'debugger-state)
          (ok (contains "fuel exhausted" (debugger-state-condition state)))
          (ok (member "RETRY-INSTRUCTION" (restart-names state) :test #'string=))))))
  (testing "max-depth bounds each call"
    (with-session (w (make-wasm-backend :max-depth 5))
      (repl-eval w "(func $down (param i32) (result i32)
  (if (result i32) (i32.eqz (local.get 0)) (then (i32.const 0))
    (else (call $down (i32.sub (local.get 0) (i32.const 1))))))")
      (ok (equal (vals (repl-eval w "(call $down (i32.const 2))")) '("(i32.const 0)")))
      (let ((state (repl-eval w "(call $down (i32.const 10))")))
        (ok (and (typep state 'debugger-state)
                 (contains "call stack exhausted" (debugger-state-condition state))))))))
