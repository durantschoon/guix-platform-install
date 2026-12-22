#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-config-helper-edits.scm --- the add-packages and add-firmware commands.
;;;
;;; Runs lib/guile-config-helper.scm as a child process, the way
;;; postinstall/lib.scm's call-guile-helper does, against small configs in a
;;; private temporary directory.  Offline: nothing here touches /etc, the home
;;; directory or the network, and nothing runs as root.
;;;
;;; Every assertion is structural: the result is read back with Guile's `read'
;;; to end of file and the forms are inspected (imports inside the use-modules
;;; form, the field present once, each package present once).  Text
;;; comparisons are used only for "nothing was written" (the bytes are
;;; unchanged) and for comment preservation (the comment lines survive).
;;;
;;; Run: guile --no-auto-compile -s lib/tests/test-config-helper-edits.scm
;;; Exits 0 if every check passes, 1 otherwise.  Requires guile and the
;;; (guix read-print) module, as the helper does.

(use-modules (ice-9 match)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 textual-ports)
             (srfi srfi-1))

;;; ---------------------------------------------------------------------------
;;; Locating the repository
;;; ---------------------------------------------------------------------------

(define repository-root
  (dirname (dirname (dirname (canonicalize-path (current-filename))))))
(define helper-file
  (string-append repository-root "/lib/guile-config-helper.scm"))

;;; ---------------------------------------------------------------------------
;;; Reporting (ASCII only; ANSI escapes written "\x1b[")
;;; ---------------------------------------------------------------------------

(define failures 0)
(define checks 0)

(define (pass text)
  (set! checks (+ checks 1))
  (format #t "  \x1b[0;32m[OK]\x1b[0m   ~a\n" text))

(define (fail text detail)
  (set! checks (+ checks 1))
  (set! failures (+ failures 1))
  (format #t "  \x1b[0;31m[FAIL]\x1b[0m ~a\n         ~a\n" text detail))

(define* (check text ok? #:optional (detail ""))
  (if ok? (pass text) (fail text detail)))

(define (check-equal text got want)
  (check text (equal? got want) (format #f "got ~s, want ~s" got want)))

(define (section title)
  (format #t "\n\x1b[1;34m~a\x1b[0m\n" title))

;;; ---------------------------------------------------------------------------
;;; Fixtures and the helper as a child process
;;; ---------------------------------------------------------------------------

(define work-dir
  (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp")
                          "/test-config-helper-edits-XXXXXX")))

(define fixture-counter 0)

(define (fixture text)
  "Write TEXT to a new config file in the private work directory."
  (set! fixture-counter (+ fixture-counter 1))
  (let ((path (format #f "~a/config-~a.scm" work-dir fixture-counter)))
    (call-with-output-file path (lambda (port) (display text port)))
    path))

(define (file-text path) (call-with-input-file path get-string-all))

(define (run-helper . args)
  "Run the helper with ARGS; return (exit-code . stdout+stderr)."
  (let* ((port (apply open-pipe* OPEN_READ
                      "sh" "-c" "exec \"$@\" 2>&1" "sh"
                      "guile" "--no-auto-compile" "-s" helper-file args))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

(define (read-forms path)
  "Every form in PATH, read with Guile's own reader to end of file, or #f
   when the file does not read."
  (catch #t
    (lambda ()
      (call-with-input-file path
        (lambda (port)
          (let loop ((forms '()))
            (let ((form (read port)))
              (if (eof-object? form)
                  (reverse forms)
                  (loop (cons form forms))))))))
    (lambda _ #f)))

(define (find-os forms)
  "The first (operating-system ...) form anywhere in FORMS."
  (let walk ((x forms))
    (match x
      (('operating-system . _) x)
      ((a . b) (or (walk a) (walk b)))
      (_ #f))))

(define (os-fields os name)
  "The values of every NAME field of OS (a list: empty, one, or several)."
  (filter-map (match-lambda
                (((? symbol? field) value) (and (eq? field name) value))
                (_ #f))
              (cdr os)))

(define (imported-modules forms)
  (append-map (match-lambda (('use-modules . mods) mods) (_ '())) forms))

(define (stray-module-forms forms)
  "Top-level forms that are a bare module name, such as (gnu packages
   linux): what a line inserted after a one-line use-modules becomes."
  (filter (match-lambda (('gnu . _) #t) (_ #f)) forms))

(define (count-equal tree item)
  "How many subforms of TREE are equal? to ITEM."
  (cond ((equal? tree item) 1)
        ((pair? tree) (+ (count-equal (car tree) item)
                         (count-equal (cdr tree) item)))
        (else 0)))

;;; ---------------------------------------------------------------------------
;;; add-packages
;;; ---------------------------------------------------------------------------

(section "add-packages")

(define package-args
  '("(specification->package \"emacs\")"
    "(specification->package \"git\")"
    "(specification->package \"vim\")"))

(define package-exprs
  (map (lambda (s) (call-with-input-string s read)) package-args))

(define header
  ";; A comment kept by every edit
(use-modules (gnu))

")

(define (os-with packages-line)
  (string-append header
                 "(operating-system
  ;; Host comment
  (host-name \"edits\")
" packages-line "  (services %base-services))
"))

(define package-shapes
  (list (cons "(packages %base-packages)"
              (os-with "  (packages %base-packages)\n"))
        (cons "absent packages field"
              (os-with ""))
        (cons "(append (list ...) %base-packages)"
              (os-with "  (packages (append (list (specification->package \"git\") htop) %base-packages))\n"))
        (cons "cons*"
              (os-with "  (packages (cons* (specification->package \"vim\") nss-certs %base-packages))\n"))))

(for-each
 (match-lambda
   ((label . text)
    (let* ((path (fixture text))
           (first-run (apply run-helper "add-packages" path package-args))
           (forms (read-forms path))
           (os (and forms (find-os forms)))
           (fields (if os (os-fields os 'packages) '())))
      (check-equal (string-append label ": helper exits 0") (car first-run) 0)
      (check (string-append label ": result reads to EOF") forms)
      (check-equal (string-append label ": exactly one packages field")
                   (length fields) 1)
      (for-each
       (lambda (expr)
         (check-equal (format #f "~a: ~s present once" label expr)
                      (count-equal fields expr) 1))
       package-exprs)
      (check (string-append label ": the base list is kept")
             (positive? (count-equal fields '%base-packages)))
      (check (string-append label ": comments kept")
             (and (string-contains (file-text path) ";; A comment kept by every edit")
                  (string-contains (file-text path) ";; Host comment"))
             (file-text path))
      (let* ((before (file-text path))
             (before-mtime (stat:mtime (stat path)))
             (second-run (apply run-helper "add-packages" path package-args)))
        (check-equal (string-append label ": second run exits 0") (car second-run) 0)
        (check (string-append label ": second run writes nothing")
               (and (string=? (file-text path) before)
                    (= (stat:mtime (stat path)) before-mtime)
                    (string-contains (cdr second-run) "Already set"))
               (cdr second-run))))))
 package-shapes)

;; A packages value already in place under a different spelling is compared
;; with equal?, so the very same expression is never added twice even when it
;; is a list rather than a symbol (memq would miss it).
(let* ((path (fixture (os-with "  (packages (list (specification->package \"emacs\")))\n")))
       (result (run-helper "add-packages" path (car package-args)))
       (forms (read-forms path)))
  (check "list containing the same expression: second copy not added"
         (and (zero? (car result))
              (= 1 (count-equal forms (car package-exprs)))
              (string-contains (cdr result) "Already set"))
         (cdr result)))

;; Refusals leave the file as it was.
(let* ((text "(use-modules (gnu))\n(define x 1)\n")
       (path (fixture text))
       (result (run-helper "add-packages" path (car package-args))))
  (check "no operating-system: exits 1 with [ERROR]"
         (and (= (car result) 1) (string-contains (cdr result) "[ERROR]"))
         (cdr result))
  (check-equal "no operating-system: file unchanged" (file-text path) text))

(let* ((text (os-with "  (packages %base-packages)\n"))
       (path (fixture text))
       (result (run-helper "add-packages" path "(specification->package \"a\") extra")))
  (check "an argument holding two expressions: exits 1 with [ERROR]"
         (and (= (car result) 1) (string-contains (cdr result) "[ERROR]"))
         (cdr result))
  (check-equal "an argument holding two expressions: file unchanged"
               (file-text path) text))

;;; ---------------------------------------------------------------------------
;;; add-firmware
;;; ---------------------------------------------------------------------------

(section "add-firmware")

(define (firmware-run label text)
  "Run add-firmware on TEXT; return (exit-code forms os firmware-fields path)."
  (let* ((path (fixture text))
         (result (run-helper "add-firmware" path "(gnu packages linux)" "linux-firmware"))
         (forms (read-forms path))
         (os (and forms (find-os forms))))
    (check-equal (string-append label ": helper exits 0") (car result) 0)
    (check (string-append label ": result reads to EOF") forms)
    (check (string-append label ": (gnu packages linux) imported inside use-modules")
           (and forms (member '(gnu packages linux) (imported-modules forms))))
    (check-equal (string-append label ": no import outside the form")
                 (if forms (stray-module-forms forms) 'unread) '())
    (list path forms (if os (os-fields os 'firmware) '()))))

(match (firmware-run "firmware absent" (os-with "  (packages %base-packages)\n"))
  ((path forms fields)
   (check-equal "firmware absent: field becomes (list linux-firmware)"
                fields '((list linux-firmware)))
   (check "firmware absent: comments kept"
          (string-contains (file-text path) ";; Host comment"))
   (let* ((before (file-text path))
          (second-run (run-helper "add-firmware" path "(gnu packages linux)"
                                  "linux-firmware")))
     (check "firmware absent: second run writes nothing"
            (and (zero? (car second-run))
                 (string=? (file-text path) before)
                 (string-contains (cdr second-run) "Already set"))
            (cdr second-run)))))

(match (firmware-run "firmware present"
                     (string-append
                      "(use-modules (gnu))\n"
                      "(operating-system\n"
                      "  (host-name \"fw\")\n"
                      "  (firmware (cons* realtek-firmware %base-firmware))\n"
                      "  (services %base-services))\n"))
  ((path forms fields)
   (check-equal "firmware present: exactly one firmware field" (length fields) 1)
   (check-equal "firmware present: linux-firmware added once, the rest kept"
                fields '((cons* realtek-firmware linux-firmware %base-firmware)))
   (let* ((before (file-text path))
          (second-run (run-helper "add-firmware" path "(gnu packages linux)"
                                  "linux-firmware")))
     (check "firmware present: second run writes nothing"
            (and (zero? (car second-run)) (string=? (file-text path) before))
            (cdr second-run)))))

(match (firmware-run "firmware %base-firmware"
                     (string-append
                      "(use-modules (gnu) (gnu packages linux))\n"
                      "(operating-system (host-name \"fw\") (firmware %base-firmware))\n"))
  ((path forms fields)
   (check-equal "firmware %base-firmware: appended to the base, one field"
                fields '((append (list linux-firmware) %base-firmware)))
   (check-equal "firmware %base-firmware: module not imported twice"
                (count-equal (imported-modules forms) '(gnu packages linux)) 1)))

;; The one-line (use-modules (gnu)) the installer writes: the module must go
;; inside the form.  Covered above by every fixture; stated once by name.
(match (firmware-run "one-line use-modules"
                     "(use-modules (gnu))\n(operating-system (host-name \"x\"))\n")
  ((path forms fields)
   (check-equal "one-line use-modules: the form is (use-modules (gnu) (gnu packages linux))"
                (car forms) '(use-modules (gnu) (gnu packages linux)))))

;;; ---------------------------------------------------------------------------
;;; Usage text
;;; ---------------------------------------------------------------------------

(section "usage text")

(let ((result (run-helper)))
  (check "usage names add-packages"
         (string-contains (cdr result) "add-packages CONFIG-FILE PACKAGE-EXPR..."))
  (check "usage names add-firmware"
         (string-contains (cdr result) "add-firmware CONFIG-FILE MODULE PACKAGE")))

;;; ---------------------------------------------------------------------------
;;; Cleanup and summary
;;; ---------------------------------------------------------------------------

(for-each (lambda (name)
            (unless (member name '("." ".."))
              (delete-file (string-append work-dir "/" name))))
          (let ((dir (opendir work-dir)))
            (let loop ((names '()))
              (let ((entry (readdir dir)))
                (if (eof-object? entry)
                    (begin (closedir dir) names)
                    (loop (cons entry names)))))))
(rmdir work-dir)

(newline)
(format #t "~a checks, ~a failed\n" checks failures)
(exit (if (zero? failures) 0 1))
