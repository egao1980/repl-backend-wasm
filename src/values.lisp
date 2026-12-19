(in-package #:repl-backend-wasm)

;;; Wasm values and types as WAT text. Values print through WRITE-WAT of a
;;; constant instruction: never a host float, NaN payloads kept.

(defun wat-text (node &rest keys)
  "WRITE-WAT of NODE as a string, its trailing newline trimmed."
  (string-right-trim '(#\Newline) (apply #'stack-wasm:write-wat node keys)))

(defun wat-const (op &rest args)
  (wat-text (make-instance 'stack-wasm:instruction :op op :args args)))

(defun type-text (type)
  "A val-type as WAT: i32, f64, funcref, externref, (ref func)."
  (etypecase type
    (stack-wasm:num-type (string-downcase (symbol-name (stack-wasm:num-type-kind type))))
    (stack-wasm:ref-type
     (let ((heap (string-downcase (princ-to-string (stack-wasm:ref-type-heap-type type)))))
       (if (stack-wasm:ref-type-nullable type)
           (format nil "~Aref" heap)
           (format nil "(ref ~A)" heap))))))

(defun func-import-count (module)
  (count :func (stack-wasm:module-imports module) :key #'stack-wasm:import-kind))

(defun func-index-name (instance index)
  "Name (without $) of function INDEX of INSTANCE's module, or NIL."
  (let* ((module (stack-wasm:instance-module instance))
         (imports (func-import-count module)))
    (when (>= index imports)
      (let ((f (nth (- index imports) (stack-wasm:module-funcs module))))
        (and f (stack-wasm:func-name f))))))

(defun function-index (instance extern)
  "Index of function EXTERN in INSTANCE, or NIL."
  (loop for i from 0
        for x = (ignore-errors (stack-wasm:instance-extern instance :func i))
        while x
        when (eq x extern) return i))

(defun print-value (value type instance)
  "VALUE of val-type TYPE as a WAT constant instruction."
  (etypecase type
    (stack-wasm:num-type
     (ecase (stack-wasm:num-type-kind type)
       (:i32 (wat-const :i32.const (stack-wasm:wasm-signed value 32)))
       (:i64 (wat-const :i64.const (stack-wasm:wasm-signed value 64)))
       (:f32 (wat-const :f32.const (stack-wasm:wasm-float-bits value)))
       (:f64 (wat-const :f64.const (stack-wasm:wasm-float-bits value)))))
    (stack-wasm:ref-type
     (let ((heap (stack-wasm:ref-type-heap-type type)))
       (cond ((eq value :null) (wat-const :ref.null heap))
             ((typep value 'stack-wasm:function-extern)
              (let ((index (and instance (function-index instance value))))
                (if index
                    (wat-const :ref.func (stack-wasm:make-idx index :name (func-index-name instance index)))
                    "(ref.func)")))
             (t (format nil "(ref.extern ~A)" value)))))))

(defun print-values (values types instance)
  (loop for v in values
        for type in types
        collect (print-value v type instance)))
