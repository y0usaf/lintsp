
(in-package #:lintsp)

(defparameter *house-policy*
  (list
   (list :name "carcdr" :matcher :call-heads
         :heads '("CAR" "CDR")
         :rename '(("CAR" . "FIRST") ("CDR" . "REST"))
         :severity :note :default t :fix t :opt-out t
         :message "~A is the same function as ~A in Common Lisp; the project's style prefers FIRST/REST in application code"
         :description "CAR/CDR in application code; the project's style prefers FIRST/REST (fixable: they are the same functions, so the rename is a no-op; opt out per path with `opt-out carcdr GLOB`)")
   (list :name "no-defconstant" :matcher :call-heads
         :heads '("DEFCONSTANT" "DEFINE-CONSTANT")
         :severity :warning :default t :fix nil
         :message "~A is forbidden by the project's Lisp style; use DEFPARAMETER for reloadable policy or DEFVAR for state"
         :description "DEFCONSTANT/DEFINE-CONSTANT, forbidden by the project's Lisp style (not auto-fixed: DEFPARAMETER vs DEFVAR is a judgement)")
   (list :name "positional-arity-limit" :matcher :lambda-arity
         :definers '("DEFUN" "DEFMACRO" "DEFMETHOD" "LAMBDA")
         :limit 3
         :severity :note :default t :fix nil
         :message "~A ~A has ~D required positional parameters; the project's style uses keyword arguments for four or more"
         :description "a lambda list with more than 3 required positional parameters; the project's style uses keyword arguments for four or more (not auto-fixed: an API change; tune with `threshold positional-arity-limit N`)")
   (list :name "docstring" :matcher :docstring
         :severity :note :default t :fix t :opt-out t
         :message "~A ~A has a documentation string; this code base carries none"
         :description "a documentation string in a DEFUN/DEFMETHOD/DEFMACRO/DEFGENERIC/DEFCLASS/DEFINE-* form, the doc argument of a DEFVAR/DEFPARAMETER, or a (:documentation ...) option in a class, generic function or slot (auto-fixed: the string is deleted, and only the string: a DEFVAR/DEFPARAMETER keeps its value argument; the fix is refused where the string is the only body form, because deleting it changes the return value. Tune with `opt-out docstring GLOB`)")
   (list :name "keyword-quoting" :matcher :kw-value-quote
         :severity :note :default t :fix t :opt-out t
         :message "keyword value ~A directly follows the keyword-argument name ~A; the project's style quotes it as ~A"
         :description "a bare keyword in an evaluated keyword-value position (a call argument, an evaluated plist, a defclass :initform or :default-initargs); the project's style quotes it (auto-fixed: a keyword self-evaluates, so in these evaluated positions ':X and :X are the same value and ' is inserted before the token - but only where the form's head is an unqualified symbol the analysed set defines as a function, the one case the reader proves the arguments are evaluated; every other head, package-qualified included, is reported without the fix because a macro or an unknown operator can read its arguments instead of evaluating them. CL heads, macros and unevaluated positions are not reported, and neither is anything inside an alien/FFI definition form, whose contents are type syntax)")
   (list :name "keyword-quoting-in-unevaluated" :matcher :kw-unquoted
         :severity :warning :default t :fix nil
         :cases '("INITARG" "CASE") 
         :message "~A is quoted in the unevaluated ~A position; the project's style never quotes keywords there"
         :description "a keyword quoted in an unevaluated syntax position the project's style names: a defclass :initarg value, or a case clause key (not auto-fixed; member type specifiers and quoted configuration data are NOT detected because a reader cannot tell them from a legitimate MEMBER call or a quoted list)")))

(defstruct policy-settings limits optout)

(defvar *policy-settings* nil)

(defun policy-settings-current ()
  (or *policy-settings*
      (setf *policy-settings* (make-policy-settings :limits (make-hash-table :test #'equal)
                                                    :optout (make-hash-table :test #'equal)))))

(defun policy-row (name)
  (find name *house-policy* :key (lambda (r) (getf r :name)) :test #'string=))

(defun policy-opt-out-p (row path)
  (when (getf row :opt-out)
    (let ((pats (append (getf row :opt-out-patterns)
                        (gethash (getf row :name)
                                 (policy-settings-optout (policy-settings-current))))))
      (and pats (excluded-path-p path pats)))))

(defun policy-limit (row)
  (or (gethash (getf row :name) (policy-settings-limits (policy-settings-current)))
      (getf row :limit)))

(defun cl-name-p (name)
  "NAME names a symbol in the COMMON-LISP package (a built-in, not a project
function). Used to keep keyword-quoting away from (list :a :b) and friends."
  (and name (nth-value 1 (find-symbol name "CL"))))

(defun keyword-node (n) (and n (eq (node-kind n) :symbol) (keywordp (node-form n))))
(defun keyword-node-name (n) (and (keyword-node n) (symbol-name (node-form n))))

(defun definer-name (node)
  (or (node-atom-name (second (node-items node))) "?"))

(defun definer-lambda-list-node (node)
  (let ((items (node-items node)) (h (node-head node)))
    (cond ((string= h "LAMBDA") (second items))
          ((member h '("DEFUN" "DEFMACRO" "DEFSUBST" "DEFINE-COMPILER-MACRO") :test #'string=)
           (third items))
          ((member h '("DEFMETHOD" "DEFGENERIC") :test #'string=)
           (find-if (lambda (c) (eq (node-kind c) :list)) (cddr items)))
          (t nil))))

(defun required-positional-count (ll)
  "Count of required positional parameters: plain symbols before the first
lambda-list keyword. A (var init) pair is optional, so it is not counted."
  (let ((n 0))
    (dolist (x (node-items ll))
      (let ((nm (node-atom-name x)))
        (when nm
          (if (char= (char nm 0) #\&) (return) (incf n)))))
    n))

(defun match-call-heads (row node model ctx out)
  (declare (ignore ctx))
  (let ((h (node-head node)))
    (when (and h
               (member h (getf row :heads) :test #'string=)
               (not (gethash node (fm-quoted-nodes model))))
      (emit (make-diagnostic (getf row :name) (getf row :severity)
                             (file-model-path model) (node-line node) (node-col node)
                             (format nil (getf row :message) h
                                     (or (cdr (assoc h (getf row :rename) :test #'string=)) nil)))
            out))))

(defun match-lambda-arity (row node model ctx out)
  (declare (ignore ctx))
  (when (and (member (node-head node) (getf row :definers) :test #'string=)
             (not (gethash node (fm-quoted-nodes model))))
    (let* ((ll (definer-lambda-list-node node))
           (n (and ll (eq (node-kind ll) :list) (required-positional-count ll))))
      (when (and n (> n (policy-limit row)))
        (emit (make-diagnostic (getf row :name) (getf row :severity)
                               (file-model-path model) (node-line node) (node-col node)
                               (format nil (getf row :message)
                                       (string-downcase (node-head node)) (definer-name node) n))
              out)))))

(defparameter *option-docstring-definers* '("DEFCLASS" "DEFGENERIC" "DEFINE-CONDITION")
  "Definers whose documentation may also be a (:documentation ...) option or a
slot's :documentation pair. None of them has a body, so their documentation
string is never the return value and deleting it is always safe.")

(defun docstring-definer-p (h)
  "T when H is a definer that documents itself: DEFUN, DEFMETHOD, DEFMACRO,
DEFGENERIC, DEFCLASS, DEFVAR, DEFPARAMETER, or any DEFINE-* form."
  (and h
       (or (member h '("DEFUN" "DEFMETHOD" "DEFMACRO" "DEFGENERIC" "DEFCLASS" "DEFSUBST"
                       "DEFVAR" "DEFPARAMETER")
                   :test #'string=)
           (and (> (length h) 7) (string= "DEFINE-" h :end2 7)))))

(defun documentation-option-node-p (n)
  "T when N is a (:documentation ...) option form."
  (and n (eq (node-kind n) :list)
       (keywordp (car (node-form n)))
       (string= (node-head n) "DOCUMENTATION")))

(defun docstring-slot-list (node)
  "The slot list of class-like definer NODE, when it has one."
  (let ((c (nth 3 (node-items node))))
    (and c (eq (node-kind c) :list) c)))

(defun slot-documentation-pair (slot)
  "The keyword and string nodes of slot definition SLOT's :documentation pair."
  (let ((items (node-items slot)))
    (loop for i from 1 below (1- (length items))
          for k = (nth i items)
          when (and (eq (node-kind k) :symbol)
                    (keywordp (node-form k))
                    (string= (symbol-name (node-form k)) "DOCUMENTATION")
                    (eq (node-kind (nth (1+ i) items)) :string))
            return (list k (nth (1+ i) items)))))

(defun list-form-node-p (n)
  "T when N is parenthesised, the empty list included: `()` reads as the symbol
NIL, so its node is a :symbol, not a :list."
  (and n
       (or (eq (node-kind n) :list)
           (and (eq (node-kind n) :symbol)
                (equal (node-raw n) "()")))))

(defun docstring-sites (node)
  "Every documentation site in definer NODE, each as (FIRST LAST ONLY-BODY-P):
the text to delete spans node FIRST through node LAST, and ONLY-BODY-P says the
deletion would change the definition's return value."
  (let ((h (node-head node)) (items (node-items node)) (sites nil))
    (if (member h '("DEFVAR" "DEFPARAMETER") :test #'string=)
        (let ((d (nth 3 items)))
          (when (and d (eq (node-kind d) :string))
            (push (list d d nil) sites)))
        (let ((i (loop for i from 3 below (length items)
                        when (and (eq (node-kind (nth i items)) :string)
                                  (list-form-node-p (nth (1- i) items)))
                          return i)))
          (when i
            (push (list (nth i items) (nth i items)
                        (and (null (nth (1+ i) items))
                             (not (member h *option-docstring-definers* :test #'string=))))
                  sites))))
    (when (member h *option-docstring-definers* :test #'string=)
      (dolist (c (cddr items))
        (when (eq (node-kind c) :list)
          (if (documentation-option-node-p c)
              (push (list c c nil) sites)
              (dolist (o (cdr (node-items c)))
                (when (documentation-option-node-p o) (push (list o o nil) sites))))))
      (let ((slots (docstring-slot-list node)))
        (when slots
          (dolist (slot (node-items slots))
            (when (eq (node-kind slot) :list)
              (let ((pair (slot-documentation-pair slot)))
                (when pair (push (list (first pair) (second pair) nil) sites))))))))
    (nreverse sites)))

(defun docstring-edit (model rule first last)
  "The splice that deletes the documentation spanning FIRST through LAST."
  (let* ((src (file-model-src model))
         (s (nth-value 0 (node-span src first)))
         (e (nth-value 1 (node-span src last))))
    (make-edit :path (file-model-path model) :line (node-line first)
               :rule rule :start s :end e :text "")))

(defun propose-docstring (row model node ctx)
  "Proposals for every documentation site in NODE. The rule's own predicate:
CHECK emits these, and the fix applies their edits, so the two cannot disagree."
  (declare (ignore ctx))
  (let ((h (node-head node)) (rule (getf row :name)))
    (when (and (docstring-definer-p h)
               (not (gethash node (fm-quoted-nodes model))))
      (let ((msg (format nil (getf row :message)
                         (string-downcase h) (definer-name node)))
            (severity (getf row :severity))
            (path (file-model-path model))
            (out nil))
        (dolist (site (docstring-sites node))
          (destructuring-bind (first last only-body) site
            (if only-body
                (progn
                  (record-fix-refusal path (node-line first) rule
                                      "the documentation string is the only body form, so deleting it would change the return value")
                  (push (list rule severity (node-line first) (node-col first) msg nil) out))
                (push (list rule severity (node-line first) (node-col first) msg
                            (list (docstring-edit model rule first last)))
                      out))))
        (nreverse out)))))

(defun match-docstring (row node model ctx out)
  (emit-proposals (propose-docstring row model node ctx) model out))

(defparameter *unevaluated-tree-heads*
  '("DEFINE-ALIEN-ROUTINE" "DEFINE-ALIEN-TYPE" "DEFINE-ALIEN-VARIABLE" "DEFINE-ALIEN-CALLABLE"
    "DEFINE-ALIEN-STRUCT" "DEFINE-ALIEN-UNION" "EXTERN-ALIEN"
    "DEFCFUN" "DEFCTYPE" "DEFCSTRUCT" "DEFCUNION" "DEFCVAR" "DEFCBITFIELD" "DEFCENUM"
    "DEFCALLBACK")
  "Alien/FFI definition and type forms. Everything inside one is type syntax, so
no keyword in it is a keyword-argument value: the head names are compared without
their package, which is how sb-alien: and cffi: spell the same constructs.")

(defun fm-unevaluated-nodes (m)
  "Eq-set of the nodes inside an alien/FFI definition form of M, the form itself
included. Built once per file, like the quoted-data set."
  (or (file-model-unevaluated m)
      (setf (file-model-unevaluated m)
            (let ((h (make-hash-table :test 'eq)))
              (labels ((mark (n)
                         (setf (gethash n h) t)
                         (dolist (c (node-items n)) (mark c))))
                (dolist (n (fm-list-nodes m))
                  (when (and (eq (node-kind n) :list)
                             (member (node-head n) *unevaluated-tree-heads*
                                     :test #'string=))
                    (mark n))))
              h))))

(defun call-head-proven-function-p (node ctx)
  "T when NODE's head is an unqualified symbol the analysed set defines as a
function, so its argument positions are provably evaluated."
  (let ((head (first (node-items node))))
    (and head
         (eq (node-kind head) :symbol)
         (let ((raw (node-raw head)))
           (and raw (null (find #\: raw))))
         (ctx-fn-defs ctx)
         (gethash (node-head node) (ctx-fn-defs ctx)))))

(defun kw-quote-edit (model node)
  "The insertion of ' immediately before keyword NODE, covering exactly the token
span: START = END = the first character of the token."
  (when (keyword-node node)
    (multiple-value-bind (s e) (node-span (file-model-src model) node)
      (declare (ignore e))
      (make-edit :path (file-model-path model) :line (node-line node)
                 :rule "keyword-quoting" :start s :end s :text "'"))))

(defun kw-proposal (row model node message &optional (fixable t))
  "A keyword-quoting proposal: (RULE SEVERITY LINE COL MESSAGE EDITS). EDITS is
empty when FIXABLE is false - a position whose head is not provably a function,
kept report-only."
  (list (getf row :name) (getf row :severity) (node-line node) (node-col node)
        message (if fixable (list (kw-quote-edit model node)) nil)))

(defun propose-kw-value (row v key-name model)
  (when (keyword-node v)
    (list (kw-proposal row model v
                       (format nil (getf row :message) (symbol-name (node-form v))
                               key-name (concatenate 'string "'" (symbol-name (node-form v))))))))

(defun propose-keyword-run (row items model &optional (fixable t))
  "Proposals for every keyword that sits in a VALUE slot of a maximal run of
consecutive keywords in a call's argument list: the odd positions from the run's
start. FIXABLE is false where the call itself is not proven: the finding stands,
the quote is not applied."
  (let ((i 1) (n (length items)) (out nil))
    (loop while (< i n) do
      (if (keyword-node (nth i items))
          (let ((start i))
            (loop while (and (< i n) (keyword-node (nth i items))) do (incf i))
            (loop for j from (1+ start) below i by 2
                  for v = (nth j items) do
                    (when (keyword-node v)
                      (push (kw-proposal row model v
                                         (format nil (getf row :message)
                                                 (symbol-name (node-form v))
                                                 (symbol-name (node-form (nth (1- j) items)))
                                                 (concatenate 'string "'" (symbol-name (node-form v))))
                                         fixable)
                            out))))
          (incf i)))
    (nreverse out)))

(defun propose-slot-options (row node model fixable)
  "In a slot definition, a keyword that is the value of an evaluated option
(:initform or :default-initargs). FIXABLE is false when the enclosing head is a
macro known to the analysed set: the finding stands, the quote is not applied."
  (let ((items (node-items node)) (i 1) (n (length (node-items node))) (out nil))
    (loop while (< i (1- n)) do
      (let ((opt (nth i items)) (val (nth (1+ i) items)))
        (when (and (keyword-node opt) (keyword-node val)
                   (member (keyword-node-name opt) '("INITFORM" "DEFAULT-INITARGS")
                           :test #'string=))
          (dolist (p (propose-kw-value row val (concatenate 'string ":" (string-downcase (keyword-node-name opt))) model))
            (unless fixable (setf (sixth p) nil))
            (push p out))))
      (incf i 2))
    (nreverse out)))

(defparameter *unevaluated-op-heads*
  '("CASE" "ECASE" "CCASE" "TYPECASE" "ETYPECASE" "COND" "QUOTE" "FUNCTION")
  "Call-like heads whose keyword arguments are syntax, not evaluated values.")

(defparameter *slot-option-keywords*
  '("INITFORM" "INITARG" "INITARGS" "ACCESSOR" "READER" "WRITER" "TYPE" "DOCUMENTATION"
    "ALLOCATION" "DEFAULT-INITARGS")
  "The slot-option names a DEFCLASS/DEFSTRUCT slot list uses. A node whose head is a
slot NAME and whose second element is one of these is a slot definition, not a
call - (state :initform :idle :initarg :state) must not read :state as a keyword
argument value.")

(defun propose-kw-value-quote (row node model ctx)
  "Proposals for every keyword-quoting finding in NODE. The rule's own predicate:
CHECK emits these, and the fix applies their edits, so the two cannot disagree."
  (let ((h (node-head node)) (form (node-form node)))
    (when (and h
               (not (gethash node (fm-quoted-nodes model)))
               (not (gethash node (fm-unevaluated-nodes model))))
      (let ((macros (ctx-macro-names ctx)))
        (cond
          ((and (symbolp (car form)) (not (keywordp (car form)))
                (keyword-node (second (node-items node)))
                (member (keyword-node-name (second (node-items node)))
                        *slot-option-keywords* :test #'string=))
           (propose-slot-options row node model (not (call-head-macro-p h macros))))
          ((and (keywordp (car form)) (member h '("INITFORM" "DEFAULT-INITARGS") :test #'string=))
           (if (string= h "INITFORM")
               (loop for v in (cdr (node-items node))
                     append (propose-kw-value row v ":initform" model))
               (propose-keyword-run row (node-items node) model)))
          ((and (symbolp (car form)) (not (keywordp (car form)))
                (not (cl-name-p h))
                (not (member h *unevaluated-op-heads* :test #'string=))
                (not (call-head-macro-p h macros)))
           (propose-keyword-run row (node-items node) model
                                (call-head-proven-function-p node ctx))))))))

(defun match-kw-value-quote (row node model ctx out)
  (emit-proposals (propose-kw-value-quote row node model ctx) model out))

(defun quote-keyword-node (n)
  "N is a literal (QUOTE :kw) form; return the keyword node, else NIL."
  (when (quoted-keyword-node-p n) (second (node-items n))))

(defun match-kw-unquoted (row node model ctx out)
  (declare (ignore ctx))
  (let ((h (node-head node)))
    (when h
      (cond
        ((string= h "INITARG")
         (dolist (a (cdr (node-items node)))
           (let ((k (quote-keyword-node a)))
             (when k
               (emit (make-diagnostic (getf row :name) (getf row :severity)
                                      (file-model-path model) (node-line a) (node-col a)
                                      (format nil (getf row :message) (node-text (file-model-src model) k)
                                              ":initarg"))
                     out)))))
        ((member h '("CASE" "ECASE" "CCASE" "TYPECASE" "ETYPECASE") :test #'string=)
         (dolist (clause (cddr (node-items node)))
           (when (eq (node-kind clause) :list)
             (let ((key (first (node-items clause))))
               (cond
                 ((quote-keyword-node key) (flag-case-key row key model out))
                 ((and key (eq (node-kind key) :list))
                  (dolist (k (node-items key)) (flag-case-key row k model out))))))))))))

(defun flag-case-key (row key model out)
  (let ((k (quote-keyword-node key)))
    (when k
      (emit (make-diagnostic (getf row :name) (getf row :severity)
                             (file-model-path model) (node-line key) (node-col key)
                             (format nil (getf row :message)
                                     (node-text (file-model-src model) k) "case clause key"))
            out))))

(defun policy-check-rule (name model ctx out)
  (let* ((row (policy-row name))
         (fn (and row (case (getf row :matcher)
                       (:call-heads #'match-call-heads)
                       (:lambda-arity #'match-lambda-arity)
                       (:docstring #'match-docstring)
                       (:kw-value-quote #'match-kw-value-quote)
                       (:kw-unquoted #'match-kw-unquoted)))))
    (when (and row fn (not (policy-opt-out-p row (file-model-path model))))
      (dolist (node (fm-list-nodes model))
        (handler-case (funcall fn row node model ctx out)
          (error () nil))))))

(defun policy-fix-edits (models)
  "The carcdr rename: replace the operator token CAR/CDR by FIRST/REST. The two
are the same function in Common Lisp, so the rename is provably a no-op."
  (let ((row (policy-row "carcdr")) (edits nil))
    (when (getf row :fix)
      (dolist (m models)
        (unless (policy-opt-out-p row (file-model-path m))
          (let ((src (file-model-src m)) (quoted (fm-quoted-nodes m)))
            (dolist (node (fm-list-nodes m))
              (let* ((h (node-head node))
                     (rename (and h (cdr (assoc h (getf row :rename) :test #'string=)))))
                (when (and rename (not (gethash node quoted))
                           (node-symbol-node (first (node-items node))))
                  (multiple-value-bind (s e) (node-span src (first (node-items node)))
                    (let ((raw (node-text src (first (node-items node)))))
                      (push (make-edit :path (file-model-path m) :line (node-line node)
                                       :rule "carcdr" :start s :end e
                                       :text (if (string= raw (string-downcase raw))
                                                 (string-downcase rename) rename))
                            edits))))))))))
    edits))

(defun policy-kw-quote-fix-edits (models)
  (let ((row (policy-row "keyword-quoting")) (edits nil))
    (when (getf row :fix)
      (let ((ctx (make-ctx :macros (defmacro-names-of models)
                           :fn-defs (function-def-index models))))
        (dolist (m models)
          (unless (policy-opt-out-p row (file-model-path m))
            (dolist (node (fm-list-nodes m))
              (setf edits (append (proposal-edits (propose-kw-value-quote row node m ctx))
                                  edits)))))))
    edits))

(defun policy-docstring-fix-edits (models)
  (let ((row (policy-row "docstring")) (edits nil))
    (when (getf row :fix)
      (dolist (m models)
        (unless (policy-opt-out-p row (file-model-path m))
          (dolist (node (fm-list-nodes m))
            (setf edits (append (proposal-edits (propose-docstring row m node nil))
                                edits))))))
    edits))

(dolist (row *house-policy*)
  (let ((r (make-rule :name (getf row :name) :scope :file
                      :severity (getf row :severity) :default (getf row :default)
                      :description (getf row :description))))
    (setf *rules* (remove (getf row :name) *rules* :key #'rule-name :test #'string=))
    (push r *rules*)))
