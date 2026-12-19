(in-package #:repl-backend-wasm)

;;; Wasm values and types as WAT text. Values print through WRITE-WAT of a
;;; constant instruction: never a host float, NaN payloads kept.

(defun wat-text (node &rest keys)
  "WRITE-WAT of NODE as a string, its trailing newline trimmed."
  (string-right-trim '(#\Newline) (apply #'stack-wasm:write-wat node keys)))

(defun one-line (text)
  "TEXT's lines trimmed and joined by one space, with no space before a line
that starts with ). Blank lines are dropped."
  (with-output-to-string (out)
    (let ((start 0) (first t))
      (loop
        (let* ((end (position #\Newline text :start start))
               (line (string-trim '(#\Space #\Tab #\Return) (subseq text start end))))
          (when (plusp (length line))
            (unless (or first (char= (char line 0) #\)))
              (write-char #\Space out))
            (write-string line out)
            (setf first nil))
          (if end (setf start (1+ end)) (return)))))))

;;; Types: WRITE-WAT of the type. A type index without a name (as the validator
;;; gives it) is named from the session module.

(defun module-type-idx (module k)
  "Type index K of MODULE as an idx, with its $name when the type has one."
  (let ((def (nth k (stack-wasm:module-types module))))
    (stack-wasm:make-idx k :name (and def (stack-wasm:type-def-name def)))))

(defun session-type (type module &key (nullable nil nullable-p))
  "TYPE, a val-type, with an unnamed type index named from MODULE. NULLABLE, when
given, replaces a reference type's nullability. TYPE itself is not changed."
  (if (typep type 'stack-wasm:ref-type)
      (let ((heap (stack-wasm:ref-type-heap-type type)))
        (make-instance 'stack-wasm:ref-type
                       :nullable (if nullable-p nullable (stack-wasm:ref-type-nullable type))
                       :heap-type (if (and (typep heap 'stack-wasm:idx) (null (stack-wasm:idx-name heap)))
                                      (module-type-idx module (stack-wasm:idx-value heap))
                                      heap)))
      type))

(defun type-wat (type module &rest keys)
  "TYPE as WAT, its type indexes named from MODULE: i32, funcref, (ref null $t)."
  (wat-text (apply #'session-type type module keys)))

(defun type-use-wat (params results module)
  "PARAMS ((name . val-type) ...) and RESULTS as WAT: (param $n i32) (result i32)."
  (wat-text (make-instance 'stack-wasm:type-use
                           :params (loop for (name . type) in params
                                         collect (cons name (session-type type module)))
                           :results (loop for type in results
                                          collect (session-type type module)))))

(defun type-token (type module)
  "TYPE as a part of a WAT id (no spaces or parentheses), from its WAT: i32,
funcref, ref.func, ref.null.$t, ref.0."
  (substitute #\. #\Space (remove-if (lambda (c) (find c "()")) (type-wat type module))))

;;; Values. One printer for every value the backend shows: the constant form
;;; (VALUE-CONSTANT, WRITE-WAT :module, one line), else a ;; comment.

(defconstant +ellipsis+ (code-char #x2026))
(defparameter *elements-shown* 16 "Elements of an array shown in a comment.")
(defparameter *host-width* 80 "Characters of a host object shown in a comment.")

(defun constant-text (value type instance)
  "VALUE's constant form on one line, or NIL when it has none. Each call starts
with no object seen, so an object shared by two values prints in full in each."
  (let* ((module (stack-wasm:instance-module instance))
         (insns (stack-wasm:value-constant value (session-type type module) instance)))
    (and insns (one-line (stack-wasm:write-wat insns :module module)))))

(defun gc-type-index (object module)
  "Index in MODULE of the type of OBJECT (a gc-struct or gc-array): its definition,
else the same canonical type. NIL when MODULE lacks it."
  (let ((def (etypecase object
               (stack-wasm:gc-struct (stack-wasm:gc-struct-type object))
               (stack-wasm:gc-array (stack-wasm:gc-array-type object))))
        (defs (stack-wasm:module-types module)))
    (or (position def defs)
        (let ((id (stack-wasm:value-type-identity object)))
          (and id (position id (stack-wasm:module-type-identities module) :end (length defs)))))))

(defun object-type (value type module)
  "The non-null type a comment shows for VALUE: a GC object's own type in MODULE,
else TYPE (the static type) made non-null."
  (let ((k (and (typep value '(or stack-wasm:gc-struct stack-wasm:gc-array))
                (gc-type-index value module))))
    (if k
        (make-instance 'stack-wasm:ref-type :nullable nil :heap-type (module-type-idx module k))
        (session-type type module :nullable nil))))

(defun object-heap-text (value type module)
  "The heap part of OBJECT-TYPE's WAT: $node, 3, any."
  (let ((text (wat-text (object-type value type module))))
    (string-right-trim ")" (subseq text (length "(ref ")))))

(defun session-tags (module)
  "MODULE's tags in index order: the imported ones first."
  (append (loop for import in (stack-wasm:module-imports module)
                when (eq (stack-wasm:import-kind import) :tag)
                  collect (stack-wasm:import-desc import))
          (stack-wasm:module-tags module)))

(defun tag-label (tag instance)
  "TAG (a tag-extern) as a comment shows it: $name, else tag N (its index in
INSTANCE), else host."
  (let ((i (loop for i from 0
                 for x = (stack-wasm:instance-extern instance :tag i)
                 while x
                 when (eq x tag) return i)))
    (if (null i)
        "host"
        (let* ((node (nth i (session-tags (stack-wasm:instance-module instance))))
               (name (or (and (typep node 'stack-wasm:tag) (stack-wasm:tag-name node))
                         (stack-wasm:tag-extern-name tag))))
          (if name (format nil "$~A" name) (format nil "tag ~D" i))))))

(defun storage-val-type (storage)
  "The val-type of a field's value as the engine gives it: packed i8 and i16 are
i32 (their stored bits)."
  (if (keywordp storage) (stack-wasm:make-val-type :i32) storage))

(defun host-text (object)
  "OBJECT as PRIN1 writes it, on one line, cut to *HOST-WIDTH* characters and an
ellipsis."
  (let ((text (with-standard-io-syntax
                  (let ((*print-readably* nil) (*print-pretty* nil) (*print-circle* t)
                        (*print-length* *host-width*) (*print-level* *host-width*))
                    (prin1-to-string object)))))
    (setf text (substitute-if #\Space (lambda (c) (member c '(#\Newline #\Return #\Tab))) text))
    (if (> (length text) *host-width*)
        (format nil "~A~C" (subseq text 0 *host-width*) +ellipsis+)
        text)))

(defun placeholder (value type instance)
  "A value inside a comment that has no constant form of its own."
  (let ((module (stack-wasm:instance-module instance)))
    (typecase value
      (stack-wasm:exception-object
       (format nil "<exn ~A>" (tag-label (stack-wasm:exception-object-tag value) instance)))
      (stack-wasm:gc-struct (format nil "<struct ~A>" (object-heap-text value type module)))
      (stack-wasm:gc-array (format nil "<array ~A ~D>" (object-heap-text value type module)
                                   (stack-wasm:gc-array-length value)))
      (stack-wasm:function-extern "<func>")
      (t (if (and (typep type 'stack-wasm:ref-type)
                  (eq (stack-wasm:ref-type-heap-type type) :extern))
             "<extern host>"
             "<any host>")))))

(defun part-text (value type instance)
  "A field, element or payload value: its own constant form, else a placeholder."
  (or (constant-text value type instance) (placeholder value type instance)))

(defun comment-form (value type instance)
  "VALUE, which has no constant form, as a ;; comment on one line."
  (let ((module (stack-wasm:instance-module instance)))
    (flet ((type-part () (wat-text (object-type value type module))))
      (typecase value
        (stack-wasm:exception-object
         (let ((tag (stack-wasm:exception-object-tag value)))
           (format nil ";; exn ~A~{ ~A~}" (tag-label tag instance)
                   (loop for x in (stack-wasm:exception-object-values value)
                         for (nil . vt) in (stack-wasm:func-type-params (stack-wasm:extern-type tag))
                         collect (part-text x vt instance)))))
        (stack-wasm:gc-struct
         (format nil ";; ~A struct~{ ~A~}" (type-part)
                 (loop for field in (stack-wasm:struct-type-fields
                                     (stack-wasm:type-def-type (stack-wasm:gc-struct-type value)))
                       for i from 0
                       collect (part-text (stack-wasm:gc-struct-field value i)
                                          (storage-val-type (stack-wasm:field-type-storage field))
                                          instance))))
        (stack-wasm:gc-array
         (let ((vt (storage-val-type
                    (stack-wasm:field-type-storage
                     (stack-wasm:array-type-field
                      (stack-wasm:type-def-type (stack-wasm:gc-array-type value))))))
               (n (stack-wasm:gc-array-length value)))
           (format nil ";; ~A array ~D~{ ~A~}~:[~; ~C~]" (type-part) n
                   (loop for i below (min n *elements-shown*)
                         collect (part-text (stack-wasm:gc-array-element value i) vt instance))
                   (> n *elements-shown*) +ellipsis+)))
        (stack-wasm:function-extern
         (format nil ";; ~A not in this session" (type-part)))
        (t (format nil ";; ~A host ~A" (type-part) (host-text value)))))))

(defun print-value (value type instance)
  "VALUE of val-type TYPE as one line: its constant form, else a ;; comment."
  (or (constant-text value type instance) (comment-form value type instance)))

(defun print-values (values types instance)
  (loop for v in values
        for type in types
        collect (print-value v type instance)))
