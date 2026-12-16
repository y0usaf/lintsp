
(require :asdf)

(defvar *here*
  (or *load-truename* (merge-pathnames "build.lisp" (uiop:getcwd))))

(defvar *dir*
  (make-pathname :name nil :type nil :version nil :defaults *here*))

(asdf:load-asd (merge-pathnames "lintsp.asd" *dir*))

(asdf:load-system "lintsp")

(format t "~&lintsp: system loaded~%")

(defvar *entry*
  (let ((run (find-symbol "RUN" "LINTSP")))
    (unless run (error "LINTSP:RUN is missing after loading the system"))
    run))

(setf (logical-pathname-translations "SYS") nil)
(asdf:clear-configuration)

(sb-ext:save-lisp-and-die (merge-pathnames "lintsp" *dir*)
                          :executable t
                          :save-runtime-options t
                          :toplevel (lambda ()
                                      (funcall *entry* (uiop:command-line-arguments))))
