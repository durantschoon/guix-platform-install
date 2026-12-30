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
;;; probe: can this Guix read the config?
;;;
;;; The helper reads a sample with #~, #$ and a comment inside the
;;; G-expression at startup and exits 3 when they do not survive.  The
;;; failing Guix is a stub (guix read-print) put first on the load path in a
;;; private directory: its read-with-comments is Guile's plain `read', which
;;; stops at #~ exactly as the distribution Guix 1.4.0 does under plain guile.
;;; ---------------------------------------------------------------------------

(section "probe")

(define (file-bytes path)
  (call-with-input-file path
    (@ (ice-9 binary-ports) get-bytevector-all) #:binary #t))

(define probe-stub-dir (string-append work-dir "/stub-load-path"))
(mkdir probe-stub-dir)
(mkdir (string-append probe-stub-dir "/guix"))
(call-with-output-file (string-append probe-stub-dir "/guix/read-print.scm")
  (lambda (port)
    (display "(define-module (guix read-print)
  #:export (read-with-comments pretty-print-with-comments comment? blank?))
;; A reader that cannot read #~: Guile's own, without the gexp extension.
(define (read-with-comments port) (read port))
(define (pretty-print-with-comments port obj) (write obj port) (newline port))
(define (comment? obj) #f)
(define (blank? obj) #f)
" port)))

(define (run-helper-with-stub . args)
  "Run the helper with the stub (guix read-print) first on the load path."
  (let* ((port (apply open-pipe* OPEN_READ
                      "sh" "-c" "exec \"$@\" 2>&1" "sh"
                      "guile" "-L" probe-stub-dir "--no-auto-compile" "-s"
                      helper-file args))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

(define probe-error-line
  "[ERROR] This Guix cannot read G-expressions (#~) in a configuration;")

(let ((result (run-helper "probe")))
  (check-equal "probe: exits 0 with this Guix" (car result) 0)
  (check-equal "probe: prints nothing when it passes" (cdr result) ""))

(let ((result (run-helper-with-stub "probe")))
  (check-equal "probe with a reader that rejects #~: exits 3" (car result) 3)
  (check "probe with a reader that rejects #~: prints the [ERROR] line"
         (string-contains (cdr result) probe-error-line)
         (cdr result)))

(let* ((path (fixture "(operating-system\n  (host-name \"old-host\"))\n"))
       (bytes (file-bytes path))
       (result (run-helper-with-stub "set-host-name" path "new-host")))
  (check-equal "edit with a reader that rejects #~: exits 3" (car result) 3)
  (check "edit with a reader that rejects #~: prints the [ERROR] line"
         (string-contains (cdr result) probe-error-line)
         (cdr result))
  (check "edit with a reader that rejects #~: the target keeps its exact bytes"
         (equal? bytes (file-bytes path))))

;; set-host-name refuses what preferences.scm's valid-host-name? refuses.
(let* ((path (fixture "(operating-system\n  (host-name \"old-host\"))\n"))
       (result (run-helper "set-host-name" path "new-host")))
  (check-equal "set-host-name: a valid name is accepted (exit 0)" (car result) 0)
  (check-equal "set-host-name: a valid name is written"
               (os-fields (find-os (read-forms path)) 'host-name) '("new-host")))

(for-each
 (lambda (bad)
   (let* ((path (fixture "(operating-system\n  (host-name \"old-host\"))\n"))
          (bytes (file-bytes path))
          (result (run-helper "set-host-name" path bad))
          (label (format #f "set-host-name ~s" bad)))
     (check-equal (string-append label ": refused (exit 1)") (car result) 1)
     (check (string-append label ": [ERROR] line")
            (string-contains (cdr result) "[ERROR] not a valid host name")
            (cdr result))
     (check (string-append label ": the target keeps its exact bytes")
            (equal? bytes (file-bytes path)))))
 '("not a valid host name!" "-leading-hyphen" "trailing-hyphen-" ""))

(let ((long (make-string 64 #\a))
      (path (fixture "(operating-system\n  (host-name \"old-host\"))\n")))
  (check-equal "set-host-name: 64 characters refused (exit 1)"
               (car (run-helper "set-host-name" path long)) 1)
  (check-equal "set-host-name: 63 characters accepted (exit 0)"
               (car (run-helper "set-host-name" path (make-string 63 #\a))) 0))

(delete-file (string-append probe-stub-dir "/guix/read-print.scm"))
(rmdir (string-append probe-stub-dir "/guix"))
(rmdir probe-stub-dir)

;;; ---------------------------------------------------------------------------
;;; Vendored mode (GUIX_PLATFORM_VENDORED_GUIX)
;;;
;;; With the variable naming lib/vendor, the helper must take (guix
;;; read-print) and its five Guix modules from that directory's source.  The
;;; fakes below would win under a naive load-path setup: a (guix read-print)
;;; that rejects #~ first on the load path, and a compiled copy of it, dated
;;; a day ahead, first on the compiled path.
;;; ---------------------------------------------------------------------------

(section "vendored mode")

(define vendor-dir (string-append repository-root "/lib/vendor"))
(define fake-source-dir (string-append work-dir "/fake-source"))
(define fake-compiled-dir (string-append work-dir "/fake-compiled"))
(define fake-source (string-append fake-source-dir "/guix/read-print.scm"))
(define fake-compiled (string-append fake-compiled-dir "/guix/read-print.go"))
(for-each mkdir (list fake-source-dir (string-append fake-source-dir "/guix")
                      fake-compiled-dir (string-append fake-compiled-dir "/guix")))
(call-with-output-file fake-source
  (lambda (port)
    (display "(define-module (guix read-print)
  #:export (read-with-comments pretty-print-with-comments comment? blank?))
;; A fake: Guile's own reader, which cannot read #~.
(define (read-with-comments port) (read port))
(define (pretty-print-with-comments port obj) (write obj port) (newline port))
(define (comment? obj) #f)
(define (blank? obj) #f)
" port)))
(let ((status (system* "guile" "--no-auto-compile" "-c"
                       (format #f "(use-modules (system base compile)) (compile-file ~s #:output-file ~s)"
                               fake-source fake-compiled))))
  (check "fake compiled (guix read-print) built" (and (zero? status)
                                                      (file-exists? fake-compiled))))
;; Newer than every source, so Guile would prefer it to any .scm.
(let ((tomorrow (+ (current-time) 86400)))
  (utime fake-compiled tomorrow tomorrow))

(define* (run-helper-env env load-path compiled-path . args)
  "Run the helper with ENV (a list of VAR=VALUE strings, through env), and
   LOAD-PATH and COMPILED-PATH (#f or a directory) first on Guile's paths."
  (let* ((port (apply open-pipe* OPEN_READ
                      "sh" "-c" "exec \"$@\" 2>&1" "sh"
                      "env" (append env
                                    (list "guile")
                                    (if load-path (list "-L" load-path) '())
                                    (if compiled-path (list "-C" compiled-path) '())
                                    (list "--no-auto-compile" "-s" helper-file)
                                    args)))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

(define vendored-env
  (list (string-append "GUIX_PLATFORM_VENDORED_GUIX=" vendor-dir)))

(let ((result (run-helper-env vendored-env #f #f "probe")))
  (check-equal "vendored mode: probe exits 0" (car result) 0)
  (check-equal "vendored mode: probe prints nothing" (cdr result) ""))

(let ((result (run-helper-env vendored-env fake-source-dir fake-compiled-dir "probe")))
  (check-equal "vendored mode, fake source first on the load path and a newer fake .go on the compiled path: probe exits 0"
               (car result) 0)
  (check-equal "vendored mode, fakes present: prints nothing (the fake is never loaded)"
               (cdr result) ""))

;; The fakes are live: without the variable they win.
(let ((result (run-helper-env '() fake-source-dir fake-compiled-dir "probe")))
  (check-equal "without the variable, the fakes are used: probe exits 3" (car result) 3))
(let ((result (run-helper-env '() fake-source-dir #f "probe")))
  (check-equal "without the variable, the fake source alone is used: probe exits 3"
               (car result) 3))
;; The naive design (lib/vendor first on the load path) loses to the newer
;; compiled fake.  This is why vendored mode does not rely on %load-path.
(let ((result (run-helper-env '() vendor-dir fake-compiled-dir "probe")))
  (check-equal "lib/vendor only first on the load path: the newer fake .go wins, probe exits 3"
               (car result) 3))

;; The August Oracle config: an edit keeps every comment line.
(define august-config
  (let* ((port (open-pipe* OPEN_READ "git" "-C" repository-root "show"
                           "1d87e87:oracle/image/oracle-image.scm"))
         (text (get-string-all port))
         (status (close-pipe port)))
    (and (zero? (status:exit-val status)) (not (string-null? text)) text)))

(define (comment-lines text)
  "The lines of TEXT holding a `;' (the count the live check uses)."
  (filter (lambda (line) (string-index line #\;))
          (string-split text #\newline)))

(define (own-line-comments text)
  "The comment lines of TEXT that hold only a comment, trimmed: the helper
   re-indents what it reprints, so indentation is not compared."
  (filter (lambda (line) (string-prefix? ";" line))
          (map string-trim (string-split text #\newline))))

(if (not august-config)
    (fail "vendored mode, August config: git show 1d87e87:oracle/image/oracle-image.scm"
          "not a checkout with that commit")
    (let* ((path (fixture august-config))
           (result (run-helper-env vendored-env fake-source-dir fake-compiled-dir
                                   "set-host-name" path "vendored-host"))
           (after (file-text path)))
      (check-equal "vendored mode, August config: set-host-name exits 0" (car result) 0)
      (check "vendored mode, August config: the host name is written"
             (string-contains after "(host-name \"vendored-host\")") after)
      (check-equal "vendored mode, August config: 144 comment lines before"
                   (length (comment-lines august-config)) 144)
      (check-equal "vendored mode, August config: 144 comment lines after"
                   (length (comment-lines after)) 144)
      (check-equal "vendored mode, August config: every own-line comment kept, in order"
                   (own-line-comments after) (own-line-comments august-config))))

;; A value that is not a usable vendored directory is refused, never
;; silently replaced by the load path.
(let ((result (run-helper-env (list (string-append "GUIX_PLATFORM_VENDORED_GUIX="
                                                   work-dir "/no-such-dir"))
                              #f #f "probe")))
  (check-equal "vendored mode, not a directory: exit 1" (car result) 1)
  (check "vendored mode, not a directory: [ERROR] line"
         (string-contains (cdr result) "[ERROR] Vendored Guix modules") (cdr result)))
(let ((result (run-helper-env (list (string-append "GUIX_PLATFORM_VENDORED_GUIX="
                                                   fake-source-dir))
                              #f #f "probe")))
  (check-equal "vendored mode, a directory missing the six files: exit 1" (car result) 1)
  (check "vendored mode, a directory missing the six files: names the missing file"
         (string-contains (cdr result) "profiling.scm is missing") (cdr result)))

;; The vendored load happens before (guix read-print) is resolved.
(let* ((text (file-text helper-file))
       (load (string-contains text "(load-vendored-guix! dir)"))
       (resolve (string-contains text "(resolve-interface '(guix read-print))")))
  (check "helper: the vendored modules are loaded before (guix read-print) is resolved"
         (and load resolve (< load resolve))))

(delete-file fake-source)
(delete-file fake-compiled)
(for-each rmdir (list (string-append fake-source-dir "/guix") fake-source-dir
                      (string-append fake-compiled-dir "/guix") fake-compiled-dir))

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
