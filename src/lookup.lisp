(in-package #:repl-backend-wasm)

;;; Look-ups on the session module, macroexpand and compile-string. They run
;;; in the caller's thread; nothing here runs wasm code.

(defun session-module (conn)
  (stack-wasm:instance-module (connection-instance conn)))

(defun bare-name (name)
  (string-left-trim "$" name))

(defun named-fields (module)
  (remove-if-not #'field-name (stack-wasm:module-fields module)))

(defun fields-named (module name)
  (let ((name (bare-name name)))
    (remove name (named-fields module) :key #'field-name :test-not #'equal)))

(defmethod repl-describe ((conn wasm-connection) name &key &allow-other-keys)
  (check-open conn)
  (format nil "~{~A~%~}" (mapcar #'wat-text (fields-named (session-module conn) name))))

(defmethod repl-documentation ((conn wasm-connection) name &key &allow-other-keys)
  (check-open conn)
  (let ((texts (loop for field in (fields-named (session-module conn) name)
                     append (mapcar (lambda (c) (string-trim '(#\Space #\Tab) (stack-wasm:comment-text c)))
                                    (stack-wasm:node-comments field)))))
    (and texts (format nil "~{~A~^~%~}" texts))))

(defun func-signature (module func)
  "FUNC's params and results: ((name . val-type) ...) and (val-type ...)."
  (let* ((use (stack-wasm:func-type-use func))
         (params (stack-wasm:type-use-params use))
         (results (stack-wasm:type-use-results use))
         (index (stack-wasm:type-use-index use)))
    (if (and index (null params) (null results))
        (let ((type (aref (stack-wasm:module-type-space module)
                          (if (typep index 'stack-wasm:idx) (stack-wasm:idx-value index) index))))
          (values (stack-wasm:func-type-params type) (stack-wasm:func-type-results type)))
        (values params results))))

(defmethod repl-arglist ((conn wasm-connection) name &key &allow-other-keys)
  (check-open conn)
  (let* ((module (session-module conn))
         (func (find-if (lambda (f) (typep f 'stack-wasm:func)) (fields-named module name))))
    (when func
      (multiple-value-bind (params results) (func-signature module func)
        (format nil "~{~A~^ ~}"
                (append (loop for (pname . type) in params
                              collect (format nil "(param ~@[$~A ~]~A)" pname (type-text type)))
                        (when results
                          (list (format nil "(result~{ ~A~})" (mapcar #'type-text results))))))))))

(defmethod repl-completions ((conn wasm-connection) prefix &key &allow-other-keys)
  (check-open conn)
  (let ((prefix (bare-name prefix)))
    (sort (remove-duplicates
           (loop for field in (named-fields (session-module conn))
                 for name = (field-name field)
                 when (and (>= (length name) (length prefix)) (string= prefix name :end2 (length prefix)))
                   collect (format nil "$~A" name))
           :test #'string=)
          #'string<)))

(defmethod repl-apropos ((conn wasm-connection) pattern &key &allow-other-keys)
  (check-open conn)
  (sort (remove-duplicates
         (loop for field in (named-fields (session-module conn))
               when (search pattern (field-name field) :test #'char-equal)
                 collect (format nil "~A $~A" (field-kind field) (field-name field)))
         :test #'string=)
        #'string<))

(defmethod repl-macroexpand ((conn wasm-connection) string &key &allow-other-keys)
  (check-open conn)
  (handler-case
      (let ((object (stack-wasm:read-wat-input string :module (session-module conn) :redefine t)))
        (if object (wat-text object :style :flat) ""))
    (stack-wasm:wasm-error (e)
      (error 'repl-remote-error :reason (princ-to-string e)))))

(defun error-note (condition &optional location)
  (make-instance 'compile-result
                 :success nil
                 :notes (list (make-instance 'compiler-note :severity :error
                                                            :message (princ-to-string condition)
                                                            :location location))))

(defmethod repl-compile-string ((conn wasm-connection) string &key &allow-other-keys)
  (check-open conn)
  (let ((instance (connection-instance conn)))
    (handler-case
        (multiple-value-bind (object kind replaces)
            (stack-wasm:read-wat-input string :module (stack-wasm:instance-module instance) :redefine t)
          (cond ((not (eq kind :fields)) (error-note "not module fields"))
                (t (stack-wasm:redefine-fields instance object :replaces replaces)
                   (make-instance 'compile-result :success t :notes '()))))
      (stack-wasm:wat-syntax-error (e)
        (error-note e (make-instance 'source-location :line (stack-wasm:wat-syntax-error-line e))))
      (error (e) (error-note e)))))
