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

(defun field-space (field)
  "The index space of FIELD, a kind for MODULE-INDEX-SPACE, or NIL."
  (typecase field
    (stack-wasm:func :func)
    (stack-wasm:global :global)
    (stack-wasm:memory :memory)
    (stack-wasm:table :table)
    (stack-wasm:type-def :type)
    (stack-wasm:data-segment :data)
    (stack-wasm:element-segment :elem)))

(defun field-index (module field)
  "FIELD's index in its index space of MODULE, or NIL."
  (let ((kind (field-space field)))
    (when kind
      (let ((nodes (stack-wasm:module-index-space module kind)))
        (or (position field nodes)
            (and (field-name field)
                 (position (field-name field) nodes :key #'field-name :test #'equal)))))))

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
          (print-values (stack-wasm:invoke instance index '()
                                           :fuel (backend-fuel backend)
                                           :max-depth (backend-max-depth backend)
                                           :step (step-comment-p instructions)
                                           :on-start (lambda (call)
                                                       (with-wlock (conn)
                                                         (setf (request-call request) call))))
                        results instance))))))

(defun run-input (conn request string)
  "Read STRING against the session module and run it. Returns the printed values, or NIL
and the reason of a refusal."
  (let ((instance (connection-instance conn)))
    (multiple-value-bind (object kind replaces)
        (stack-wasm:read-wat-input string :module (stack-wasm:instance-module instance) :redefine t)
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
