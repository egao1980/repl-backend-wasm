(in-package #:repl-backend-wasm)

;;; One repl-eval input: module fields, a (module ...), instructions, or nothing.
;;; Runs in the request's thread.

(defun field-kind (field)
  (etypecase field
    (stack-wasm:func "func")
    (stack-wasm:global "global")
    (stack-wasm:memory "memory")
    (stack-wasm:table "table")
    (stack-wasm:type-def "type")
    (stack-wasm:data-segment "data")
    (stack-wasm:element-segment "elem")
    (stack-wasm:wasm-import "import")
    (stack-wasm:wasm-export "export")
    (stack-wasm:start "start")
    (stack-wasm:wasm-node "field")))

(defun field-name (field)
  "FIELD's name without $, or NIL."
  (typecase field
    (stack-wasm:func (stack-wasm:func-name field))
    (stack-wasm:global (stack-wasm:global-name field))
    (stack-wasm:memory (stack-wasm:memory-name field))
    (stack-wasm:table (stack-wasm:table-name field))
    (stack-wasm:type-def (stack-wasm:type-def-name field))
    (stack-wasm:data-segment (stack-wasm:data-name field))
    (stack-wasm:element-segment (stack-wasm:elem-name field))))

(defun field-space (module field)
  "The import kind and the defined fields of FIELD's index space in MODULE."
  (typecase field
    (stack-wasm:func (values :func (stack-wasm:module-funcs module)))
    (stack-wasm:global (values :global (stack-wasm:module-globals module)))
    (stack-wasm:memory (values :memory (stack-wasm:module-memories module)))
    (stack-wasm:table (values :table (stack-wasm:module-tables module)))
    (stack-wasm:type-def (values nil (stack-wasm:module-types module)))
    (stack-wasm:data-segment (values nil (stack-wasm:module-datas module)))
    (stack-wasm:element-segment (values nil (stack-wasm:module-elems module)))))

(defun field-index (module field)
  "FIELD's index in its index space of MODULE (imports first), or NIL."
  (multiple-value-bind (kind fields) (field-space module field)
    (let ((position (or (position field fields)
                        (and (field-name field)
                             (position (field-name field) fields :key #'field-name :test #'equal)))))
      (and position
           (+ position (if kind
                           (count kind (stack-wasm:module-imports module) :key #'stack-wasm:import-kind)
                           0))))))

(defun describe-field (module field redefined)
  (typecase field
    (stack-wasm:wasm-export (format nil "added export ~S" (stack-wasm:export-name field)))
    (stack-wasm:wasm-import (format nil "added import ~S ~S"
                                    (stack-wasm:import-module field) (stack-wasm:import-name field)))
    (t (format nil "~:[added~;redefined~] ~A~@[ ~D~]~@[ $~A~]"
               redefined (field-kind field) (field-index module field) (field-name field)))))

(defun describe-fields (module fields replaces)
  (loop for field in fields
        collect (describe-field module field (and (assoc field replaces) t))))

(defun step-comment-p (instructions)
  "True when the input's leading comments include ;;@step. Folded input is read
flat, so the leading comment sits on the first instruction that has comments."
  (let ((first (find-if #'stack-wasm:node-comments instructions)))
    (and first
         (some (lambda (comment)
                 (string= (string-trim '(#\Space #\Tab) (stack-wasm:comment-text comment)) "@step"))
               (stack-wasm:node-comments first)))))

(defun repl-function-name (results module)
  (format nil "repl~{:~A~}" (mapcar (lambda (type) (type-token type module)) results)))

(defun run-instructions (conn request instance instructions)
  "Run INSTRUCTIONS as the body of the session's $repl... function."
  (let ((module (stack-wasm:instance-module instance))
        (backend (connection-backend conn)))
    (multiple-value-bind (results params) (stack-wasm:type-instructions instructions :module module)
      (when params
        (return-from run-instructions
          (values nil (format nil "instructions take operands: [~{~A~^ ~}]" (mapcar (lambda (type) (type-wat type module)) params)))))
      (let* ((name (repl-function-name results module))
             (old (find name (stack-wasm:module-funcs module) :key #'stack-wasm:func-name :test #'equal))
             (func (make-instance 'stack-wasm:func
                                  :name name :locals '() :body instructions
                                  :type-use (make-instance 'stack-wasm:type-use :params '() :results results))))
        (stack-wasm:redefine-fields instance (list func) :replaces (and old (list (cons func old))))
        (let ((index (field-index (stack-wasm:instance-module instance) func)))
          (with-wlock (conn)
            (setf (request-before-calls request) (stack-wasm:engine-calls (connection-engine conn))))
          (print-values (stack-wasm:invoke instance index '()
                                           :fuel (backend-fuel backend)
                                           :max-depth (backend-max-depth backend)
                                           :step (step-comment-p instructions))
                        results instance))))))

(defun refuse-imports (instance string)
  "STRING failed to read against INSTANCE's module. When it reads alone as
fields with an import (the reader refuses an import after the module's
definitions), let REDEFINE-FIELDS refuse it as it refuses any import added to a
live instance (wasm-access-error). Else return NIL."
  (multiple-value-bind (fields kind)
      (ignore-errors (stack-wasm:read-wat-input string))
    (when (and (eq kind :fields) (some (lambda (f) (typep f 'stack-wasm:wasm-import)) fields))
      (stack-wasm:redefine-fields instance fields))))

(defun run-input (conn request string)
  "Read STRING against the session module and run it. Returns the printed values, or NIL
and the reason of a refusal."
  (let ((instance (connection-instance conn)))
    (multiple-value-bind (object kind replaces)
        (handler-bind ((stack-wasm:wat-syntax-error (lambda (e)
                                                      (declare (ignore e))
                                                      (refuse-imports instance string))))
          (stack-wasm:read-wat-input string :module (stack-wasm:instance-module instance) :redefine t))
      (ecase kind
        (:fields
         (stack-wasm:redefine-fields instance object :replaces replaces)
         (describe-fields (stack-wasm:instance-module instance) object replaces))
        (:module
         (let ((new (stack-wasm:instantiate (connection-engine conn) object
                                            :imports (backend-imports (connection-backend conn)))))
           (with-wlock (conn) (setf (connection-instance conn) new))
           (describe-fields object (stack-wasm:module-fields object) '())))
        (:instructions
         (if object
             (run-instructions conn request instance object)
             '()))))))
