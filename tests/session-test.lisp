(in-package #:repl-backend-wasm/tests)

;;; The connection, look-ups, compile-string, and the shared conformance.

(defparameter *wasm-capabilities*
  '(:eval :output :interrupt :compile-string :compiler-notes :redefine-function :patch-live-frame
    :break-on-error :backtrace :frame-locals :eval-in-frame :step :restart-arguments
    :restart-frame :return-from-frame :describe :documentation :arglist :completions :apropos
    :macroexpand))

(deftest backend-and-connection
  (let ((backend (make-wasm-backend)))
    (ok (typep backend 'wasm-backend))
    (ok (typep backend 'repl-backend))
    (ok (signals (repl-connect backend :port 1) 'repl-not-supported)))
  (with-session (w)
    (ok (typep w 'wasm-connection))
    (ok (typep w 'repl-connection))
    (ok (null (set-exclusive-or (repl-capabilities w) *wasm-capabilities*)) "the capabilities")
    (ok (null (repl-capability-gaps w)))
    (ok (not (repl-concurrent-p w)))
    (let ((info (repl-connection-info w)))
      (ok (eq (connection-info-language info) :wasm))
      (ok (equal (connection-info-implementation info) "wasm-backend-lisp"))
      (ok (stringp (connection-info-version info)))
      (ok (null (connection-info-pid info)))
      (ok (member "live-frames" (connection-info-features info) :test #'string=)))))

(deftest look-up
  (with-session (w)
    (repl-eval w *avg*)
    (repl-eval w "(global $avg-count (mut i32) (i32.const 0))")
    (testing "describe"
      (let ((text (repl-describe w "$avg")))
        (ok (contains "(func $avg" text))
        (ok (contains ";; mean of two numbers" text)))
      (ok (contains "(func $avg" (repl-describe w "avg")) "without the $")
      (ok (equal (repl-describe w "$nothing") "")))
    (testing "documentation"
      (ok (equal (repl-documentation w "$avg") "mean of two numbers"))
      (ok (null (repl-documentation w "$avg-count")))
      (ok (null (repl-documentation w "$nothing"))))
    (testing "arglist"
      (ok (equal (repl-arglist w "$avg") "(param $sum i32) (param $n i32) (result i32)"))
      (ok (null (repl-arglist w "$avg-count"))))
    (testing "completions"
      (ok (equal (repl-completions w "$avg") '("$avg" "$avg-count")))
      (ok (equal (repl-completions w "avg-") '("$avg-count")))
      (ok (null (repl-completions w "$zz"))))
    (testing "apropos"
      (let ((found (repl-apropos w "AVG")))
        (ok (member "func $avg" found :test #'string=))
        (ok (member "global $avg-count" found :test #'string=))
        (ok (equal found (sort (copy-list found) #'string<)))))
    (testing "macroexpand: read and printed flat, nothing runs"
      (let ((text (repl-macroexpand w "(i32.add (i32.const 1) (global.get $avg-count))")))
        (ok (contains "global.get $avg-count" text))
        (ok (contains "i32.add" text))
        (ok (not (find #\( text))))
      (ok (contains "export" (repl-macroexpand w "(func $e (export \"e\"))")) "an inline export expanded")
      (ok (equal (repl-describe w "$e") "") "not defined"))))

(deftest compile-string
  (with-session (w)
    (let ((r (repl-compile-string w "(func $c (result i32) (i32.const 3))")))
      (ok (typep r 'compile-result))
      (ok (compile-result-success-p r))
      (ok (null (compile-result-notes r))))
    (ok (equal (vals (repl-eval w "(call $c)")) '("(i32.const 3)")))
    (flet ((one-error (r text)
             (ok (typep r 'compile-result))
             (ok (not (compile-result-success-p r)))
             (let ((notes (compile-result-notes r)))
               (ok (= (length notes) 1))
               (when notes
                 (ok (eq (compiler-note-severity (first notes)) :error))
                 (ok (contains text (compiler-note-message (first notes)))))
               notes)))
      (testing "a read error has a line"
        (let ((notes (one-error (repl-compile-string w (format nil "(func $d~%  (result i32)~%  (i32.const")) "")))
          (when notes
            (let ((where (compiler-note-location (first notes))))
              (ok (typep where 'source-location))
              (ok (and (typep where 'source-location) (integerp (source-location-line where))))))))
      (one-error (repl-compile-string w "(func $d (result i32) (f32.const 1))") "type mismatch")
      (one-error (repl-compile-string w "(i32.const 1)") "not module fields")
      (ok (equal (repl-describe w "$d") "") "nothing was added"))))

(defparameter *wat-phrases*
  (list :value '("(i32.add (i32.const 1) (i32.const 2))" "(i32.const 3)")
        :output '("(call $print (i32.const 42))" "42")
        :state '("(global $conformance-s (mut i32) (i32.const 41))"
                 "(i32.add (global.get $conformance-s) (i32.const 1))" "(i32.const 42)")
        :error '("(i32.div_s (i32.const 1) (i32.const 0))" "integer divide by zero")
        :long "(loop $l (br $l))"
        :redefine '("(func $conformance-r (result i32) (i32.const 1))"
                    "(func $conformance-r (result i32) (i32.const 2))"
                    "(call $conformance-r)" "(i32.const 1)" "(i32.const 2)")
        :bad-code "(func $conformance-b (result i32) (i32.add (i32.const 1) (f32.const 2)))"
        :frame-eval '("(i32.add (i32.const 40) (i32.const 2))" "(i32.const 42)")
        :step (format nil ";;@step~%(drop (i32.const 1))")
        :describe '("$conformance-r" "(func $conformance-r")
        :documentation '("$conformance-documented" "documented for conformance"
                         ";; documented for conformance
(func $conformance-documented)")
        :arglist '("$conformance-r" "(result i32)")
        :completions '("$conformance-" "$conformance-r")
        :apropos '("conformance-r" "conformance-r")
        :macroexpand '("(i32.add (i32.const 1) (i32.const 2))" "i32.add")
        :eval-while-stopped
        '("(i32.mul (i32.const 6) (i32.const 7))" "(i32.const 42)")
        :continue
        (list (format nil ";;@step~%(i32.const 5)") "CONTINUE" "(i32.const 5)")
        :output-before-stop
        '("(call $print (i32.const 42)) (drop (i32.div_s (i32.const 1) (i32.const 0)))" "42"))
  "repl-protocol conformance phrases in WAT.")

(deftest conformance
  (with-session (w (printing-backend))
    (repl-protocol/conformance:run-capability-conformance w *wat-phrases*)))
