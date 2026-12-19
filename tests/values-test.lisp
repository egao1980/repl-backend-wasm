(in-package #:repl-backend-wasm/tests)

;;; repl-backend-wasm#6: printed values for WebAssembly 3.0 results (v128, GC,
;;; exnref, host references). Brief: wasm.md, "Printed values".

(defparameter *gc-module*
  "(module
  (import \"env\" \"host\" (func $host (result externref)))
  (type $point (struct (field $x i32) (field $y i32)))
  (type $line (struct (field (ref $point)) (field (ref $point))))
  (type $node (struct (field $v i32) (field $next (mut (ref null $node)))))
  (type $bytes (array (mut i8)))
  (type $points (array (ref $point)))
  (tag $oops (param i32))
  (func $cycle (result (ref $node))
    (local $n (ref null $node))
    (local.set $n (struct.new $node (i32.const 1) (ref.null $node)))
    (struct.set $node $next (local.get $n) (local.get $n))
    (ref.as_non_null (local.get $n)))
  (func $catch (result exnref)
    (block $h (result exnref)
      (try_table (catch_all_ref $h) (throw $oops (i32.const 7)))
      (ref.null exn)))
  (func $boom (param $p (ref $point)) (result i32)
    (unreachable))
  (func $px (param $p (ref null $point)) (result i32)
    (struct.get $point $x (local.get $p))))")

(defun gc-backend ()
  "A backend over *GC-MODULE*; env.host gives the Lisp list (:HOST) as an externref."
  (make-wasm-backend
   :module *gc-module*
   :imports `(("env" . (("host" . ,(stack-wasm:make-host-function
                                   '(() (:externref))
                                   (lambda () (list :host))
                                   :name "host")))))))

(defun reads-back (w printed)
  "True when PRINTED, run as input in W, prints as PRINTED again."
  (equal (vals (repl-eval w printed)) (list printed)))

(defun comment-runs-nothing (w printed)
  "True when PRINTED is a ;; comment and running it gives no values."
  (and (stringp printed)
       (eql 0 (search ";; " printed))
       (null (find #\Newline printed))
       (equal (vals (repl-eval w printed)) '())))

(defun count-matches (needle string)
  "How many times NEEDLE occurs in STRING, without overlaps."
  (if (stringp string)
      (loop for start = 0 then (+ at (length needle))
            for at = (search needle string :start2 start)
            while at count t)
      0))

(deftest v128-results
  (with-session (w)
    (ok (equal (vals (repl-eval w "(v128.const i32x4 1 2 3 4)"))
               '("(v128.const i32x4 0x1 0x2 0x3 0x4)")))
    (ok (equal (vals (repl-eval w "(v128.const i64x2 -1 0)"))
               '("(v128.const i32x4 0xffffffff 0xffffffff 0x0 0x0)"))
        "any shape prints as i32x4 hex lanes")
    (ok (equal (vals (repl-eval w "(v128.const i8x16 1 0 0 0 0 0 0 0 0 0 0 0 0 0 0 2)"))
               '("(v128.const i32x4 0x1 0x0 0x0 0x2000000)")))
    (ok (equal (vals (repl-eval w "(i32.const 5) (v128.const i32x4 0 0 0 0)"))
               '("(i32.const 5)" "(v128.const i32x4 0x0 0x0 0x0 0x0)"))
        "with other results")
    (ok (reads-back w "(v128.const i32x4 0xffffffff 0xffffffff 0x0 0x0)"))))

(deftest gc-results-print-as-constructors
  (with-session (w (gc-backend))
    (ok (equal (vals (repl-eval w "(struct.new $point (i32.const 1) (i32.const 2))"))
               '("(struct.new $point (i32.const 1) (i32.const 2))")))
    (ok (equal (vals (repl-eval w "(struct.new $line (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 3) (i32.const 4)))"))
               '("(struct.new $line (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 3) (i32.const 4)))"))
        "a tree nests")
    (ok (equal (vals (repl-eval w "(array.new_fixed $bytes 2 (i32.const 104) (i32.const 105))"))
               '("(array.new_fixed $bytes 2 (i32.const 104) (i32.const 105))")))
    (ok (equal (vals (repl-eval w "(array.new_fixed $bytes 1 (i32.const -1))"))
               '("(array.new_fixed $bytes 1 (i32.const 255))"))
        "packed elements as stored bits")
    (ok (equal (vals (repl-eval w "(array.new_default $bytes (i32.const 0))"))
               '("(array.new_fixed $bytes 0)"))
        "an empty array")
    (ok (equal (vals (repl-eval w "(ref.i31 (i32.const -5))")) '("(ref.i31 (i32.const -5))")))
    (ok (equal (vals (repl-eval w "(extern.convert_any (struct.new $point (i32.const 1) (i32.const 2)))"))
               '("(extern.convert_any (struct.new $point (i32.const 1) (i32.const 2)))"))
        "a GC object as externref")
    (ok (equal (vals (repl-eval w "(ref.null $point)")) '("(ref.null $point)")))
    (ok (equal (vals (repl-eval w "(ref.null any)")) '("(ref.null any)")))
    (ok (equal (vals (repl-eval w "(ref.null exn)")) '("(ref.null exn)")))
    (ok (equal (vals (repl-eval w "(call $px (struct.new $point (i32.const 9) (i32.const 0)))"))
               '("(i32.const 9)"))
        "numbers as before")
    (testing "each reads back to an equal value"
      (dolist (printed '("(struct.new $point (i32.const 1) (i32.const 2))"
                         "(struct.new $line (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 3) (i32.const 4)))"
                         "(array.new_fixed $bytes 1 (i32.const 255))"
                         "(ref.i31 (i32.const -5))"
                         "(extern.convert_any (struct.new $point (i32.const 1) (i32.const 2)))"))
        (ok (reads-back w printed) printed)))))

(deftest values-with-no-constant-form-print-as-comments
  (with-session (w (gc-backend))
    (let ((cycle (first (vals (repl-eval w "(call $cycle)")))))
      (ok (equal cycle ";; (ref $node) struct (i32.const 1) <struct $node>") "a cycle")
      (ok (comment-runs-nothing w cycle)))
    (let ((shared (first (vals (repl-eval w "(array.new $points (struct.new $point (i32.const 1) (i32.const 2)) (i32.const 2))")))))
      (ok (equal shared ";; (ref $points) array 2 (struct.new $point (i32.const 1) (i32.const 2)) (struct.new $point (i32.const 1) (i32.const 2))")
          "one object twice: shared")
      (ok (comment-runs-nothing w shared)))
    (let ((long (first (vals (repl-eval w "(array.new $points (struct.new $point (i32.const 0) (i32.const 0)) (i32.const 20))")))))
      (ok (eql 0 (search ";; (ref $points) array 20 (struct.new $point (i32.const 0) (i32.const 0))" long)))
      (ok (eql 16 (count-matches "(struct.new $point" long)) "the first 16 elements")
      (ok (let ((end (format nil " ~C" (code-char #x2026))))   ; a space and U+2026
            (and (stringp long) (string= end long :start2 (- (length long) (length end)))))
          "then an ellipsis (U+2026)"))
    (let ((exn (first (vals (repl-eval w "(call $catch)")))))
      (ok (equal exn ";; exn $oops (i32.const 7)") "an exception")
      (ok (comment-runs-nothing w exn)))
    (let ((host (first (vals (repl-eval w "(call $host)")))))
      (ok (equal host ";; (ref extern) host (:HOST)") "a host externref")
      (ok (comment-runs-nothing w host)))
    (let ((any (first (vals (repl-eval w "(any.convert_extern (call $host))")))))
      (ok (equal any ";; (ref any) host (:HOST)") "a host object as anyref"))
    (testing "a value kept in a global is used from there"
      (repl-eval w "(global $keep (mut (ref null $node)) (ref.null $node))")
      (ok (equal (vals (repl-eval w "(global.set $keep (call $cycle))")) '()))
      (ok (equal (vals (repl-eval w "(struct.get $node $v (global.get $keep))")) '("(i32.const 1)")))
      (ok (equal (vals (repl-eval w "(global.get $keep)"))
                 '(";; (ref $node) struct (i32.const 1) <struct $node>"))))))

(deftest frame-locals-and-eval-in-frame-print-the-same-way
  (with-session (w (gc-backend))
    (let ((state (repl-eval w "(call $boom (struct.new $point (i32.const 1) (i32.const 2)))")))
      (ok (typep state 'debugger-state))
      (when (typep state 'debugger-state)
        (ok (equal (mapcar (lambda (l) (list (frame-local-name l) (frame-local-value l)))
                           (repl-frame-locals w 0))
                   '(("$p" "(struct.new $point (i32.const 1) (i32.const 2))"))))
        (ok (equal (repl-eval-in-frame w 0 "(local.get $p) (v128.const i32x4 1 0 0 0)")
                   "(struct.new $point (i32.const 1) (i32.const 2)) (v128.const i32x4 0x1 0x0 0x0 0x0)"))
        (ok (equal (repl-eval-in-frame w 0 "(call $cycle)")
                   ";; (ref $node) struct (i32.const 1) <struct $node>"))))))

(deftest types-print-through-wasm-protocol
  (with-session (w (gc-backend))
    (ok (equal (repl-arglist w "$px") "(param $p (ref null $point)) (result i32)"))
    (ok (equal (repl-arglist w "$cycle") "(result (ref $node))"))
    (ok (aborted-with (repl-eval w "struct.get $point $x")
                      "instructions take operands: [(ref null $point)]"))
    (ok (aborted-with (repl-eval w "v128.not") "instructions take operands: [v128]"))))
