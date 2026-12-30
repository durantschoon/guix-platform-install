#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-customize.scm --- Tests for the Guile customize menus
;;;
;;; Covers postinstall/lib.scm (resolve-install-root, run-menu, recipe
;;; dispatch, console font, channels) and the cloudzy, framework,
;;; framework-dual and raspberry-pi customize.scm menus.  Offline: nothing
;;; here runs `guix system reconfigure' or `guix pull', touches
;;; /etc/config.scm or reads the terminal.  Config edits run on copies of
;;; postinstall/tests/test-config.scm.  NetworkManager is compared with a
;;; bash result frozen as a literal (the bash files no longer exist); the
;;; edits made through the helper are checked structurally.
;;;
;;; Run: guile --no-auto-compile -s postinstall/tests/test-customize.scm

(use-modules (ice-9 format)
             (ice-9 match)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (srfi srfi-1))

(define repository-root
  (dirname (dirname (dirname (canonicalize-path (current-filename))))))

(define (repo path) (string-append repository-root "/" path))

;;; ---------------------------------------------------------------------------
;;; Harness
;;; ---------------------------------------------------------------------------

(define *failures* 0)
(define *checks* 0)

(define (pass label)
  (set! *checks* (+ *checks* 1))
  (format #t "  \x1b[0;32m[OK]\x1b[0m   ~a\n" label))

(define (fail label reason)
  (set! *checks* (+ *checks* 1))
  (set! *failures* (+ *failures* 1))
  (format #t "  \x1b[0;31m[FAIL]\x1b[0m ~a\n         ~a\n" label reason))

(define (check label ok? . reason)
  (if ok? (pass label) (fail label (if (null? reason) "" (car reason)))))

(define (check-equal label got want)
  (check label (equal? got want) (format #f "got ~s, want ~s" got want)))

(define (section title)
  (format #t "\n~a\n" title))

(define (quietly thunk)
  "Run THUNK with its output captured; return (value . output)."
  (let* ((value #f)
         (output (with-output-to-string (lambda () (set! value (thunk))))))
    (cons value output)))

(define (make-temp-dir)
  (canonicalize-path
   (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp") "/test-customize-XXXXXX"))))

(define (write-file path content)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (port) (display content port))))

(define (copy path to)
  (mkdir-p (dirname to))
  (copy-file path to))

(define (file-text path) (call-with-input-file path read-string))

(define (command-output . args)
  "Stdout of ARGS (a program and its arguments), and its exit code."
  (let* ((port (apply open-pipe* OPEN_READ args))
         (text (read-string port))
         (status (close-pipe port)))
    (cons text (status:exit-val status))))

(define (directory-entries dir)
  (filter (lambda (n) (not (member n '("." ".."))))
          (or (scandir dir) '())))

;;; ---------------------------------------------------------------------------
;;; Structural inspection of an edited config
;;;
;;; The menu edits go through guile-config-helper, which reprints what it
;;; changes, so they are checked by reading the result back with Guile's own
;;; reader and inspecting the forms, not by comparing text.
;;; ---------------------------------------------------------------------------

(define (config-forms path)
  "Every form in PATH read to end of file, or #f when it does not read."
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

(define (config-os forms)
  "The first (operating-system ...) form anywhere in FORMS, or #f."
  (let walk ((x forms))
    (match x
      (('operating-system . _) x)
      ((a . b) (or (walk a) (walk b)))
      (_ #f))))

(define (os-field-values os name)
  "The values of every NAME field of OS: one per field, so a duplicated
   field shows up as a list longer than one."
  (if os
      (filter-map (match-lambda
                    (((? symbol? field) value) (and (eq? field name) value))
                    (_ #f))
                  (cdr os))
      '()))

(define (config-imports forms)
  "Every module named in a top-level use-modules form."
  (append-map (match-lambda (('use-modules . mods) mods) (_ '())) forms))

(define (stray-imports forms)
  "Top-level forms that are a bare module name, e.g. (gnu services base):
   what a line inserted after a one-line (use-modules (gnu)) becomes."
  (filter (match-lambda (('gnu . _) #t) (_ #f)) forms))

(define (count-equal tree item)
  "How many subforms of TREE are equal? to ITEM."
  (cond ((equal? tree item) 1)
        ((pair? tree) (+ (count-equal (car tree) item)
                         (count-equal (cdr tree) item)))
        (else 0)))

(define (menu-action entries key)
  "The action of the menu entry KEY in ENTRIES: the procedure the menu
   itself would run, with the arguments the menu passes."
  (menu-entry-action (find (lambda (e) (equal? (menu-entry-key e) key)) entries)))

(define (check-config-reads label path)
  "Checks shared by every structural test; returns the forms (or '())."
  (let ((forms (config-forms path)))
    (check (string-append label ": result reads to EOF") forms (file-text path))
    (check-equal (string-append label ": no import outside the use-modules form")
                 (if forms (stray-imports forms) 'unread) '())
    (or forms '())))

;;; ---------------------------------------------------------------------------
;;; Load the library and the four menus (their main does not run on load)
;;; ---------------------------------------------------------------------------

(unsetenv "INSTALL_ROOT")
(load (repo "postinstall/lib.scm"))
(use-modules (ice-9 ftw))
(load (repo "framework/postinstall/customize.scm"))
(load (repo "framework-dual/postinstall/customize.scm"))
(load (repo "cloudzy/postinstall/customize.scm"))
(load (repo "raspberry-pi/postinstall/customize.scm"))

(define menu-files
  '("framework/postinstall/customize.scm"
    "framework-dual/postinstall/customize.scm"
    "cloudzy/postinstall/customize.scm"
    "raspberry-pi/postinstall/customize.scm"))

;;; ---------------------------------------------------------------------------
;;; 1. INSTALL_ROOT resolution
;;; ---------------------------------------------------------------------------

(section "1. INSTALL_ROOT resolution")

(define layout-tree (string-append (make-temp-dir) "/guix-customize"))
(for-each (lambda (path) (copy (repo path) (string-append layout-tree "/" path)))
          (append menu-files '("postinstall/lib.scm")))
(symlink "framework-dual/postinstall/customize.scm"
         (string-append layout-tree "/customize"))

(check-equal "via the customize symlink -> tree root"
             (resolve-install-root (string-append layout-tree "/customize") #:env-root #f)
             layout-tree)
(check-equal "menu run directly -> tree root"
             (resolve-install-root
              (string-append layout-tree "/framework-dual/postinstall/customize.scm")
              #:env-root #f)
             layout-tree)
(check-equal "INSTALL_ROOT wins over the walk"
             (resolve-install-root (string-append layout-tree "/customize")
                                   #:env-root "/somewhere/else")
             "/somewhere/else")

(let* ((lonely (make-temp-dir))
       (home (make-temp-dir))
       (script (string-append lonely "/a/b/menu.scm"))
       (saved-home (getenv "HOME")))
  (write-file script ";; no lib.scm anywhere above\n")
  (setenv "HOME" home)
  (check-equal "no postinstall/lib.scm above -> $HOME/guix-customize"
               (resolve-install-root script #:env-root #f)
               (string-append home "/guix-customize"))
  (setenv "HOME" saved-home))

;; End to end: the real menu file, loaded from the tree, through its own
;; inline bootstrap.  A child guile, so `current-filename' is the tree's copy.
(define (menu-install-root path . env)
  (let ((result (apply command-output
                       (append '("env" "-u" "INSTALL_ROOT") env
                               (list "guile" "--no-auto-compile" "-c"
                                     (format #f "(load ~s) (display install-root)" path))))))
    (and (eqv? (cdr result) 0) (car result))))

(check-equal "real menu via symlink: bootstrap + resolve -> tree root"
             (menu-install-root (string-append layout-tree "/customize"))
             layout-tree)
(check-equal "real menu run directly: bootstrap + resolve -> tree root"
             (menu-install-root (string-append layout-tree "/cloudzy/postinstall/customize.scm"))
             layout-tree)
(let ((other (string-append (make-temp-dir) "/other-root")))
  (copy (repo "postinstall/lib.scm") (string-append other "/postinstall/lib.scm"))
  (check-equal "real menu with INSTALL_ROOT set: the variable wins"
               (menu-install-root (string-append layout-tree "/customize")
                                  (string-append "INSTALL_ROOT=" other))
               other))

;;; ---------------------------------------------------------------------------
;;; 2. Menu data
;;; ---------------------------------------------------------------------------

(section "2. Menu data")

(define stub-context '(#:config-file "/nonexistent/config.scm"
                       #:backup-dir "/nonexistent/backups"
                       #:install-root "/nonexistent/root"))

;; Written out from the bash case statements.
(define expected-framework-dual-keys
  '("0" "1" "2" "3" "4" "5" "6" "s" "d" "f" "r" "e" "v" "q"))
(define expected-framework-keys
  '("1" "2" "3" "4" "5" "s" "d" "f" "r" "e" "v" "q"))

(check-equal "framework-dual keys = bash menu keys"
             (menu-entry-keys (apply framework-dual-menu-entries stub-context))
             expected-framework-dual-keys)
(check-equal "framework keys = bash menu keys"
             (menu-entry-keys (apply framework-menu-entries stub-context))
             expected-framework-keys)
(check-equal "cloudzy keeps its keys"
             (menu-entry-keys (apply cloudzy-menu-entries stub-context))
             '("p" "1" "3" "5" "s" "d" "f" "r" "e" "v" "q"))
;; Test 4: written out from the bash raspberry-pi menu.
(check-equal "raspberry-pi keys = w 1 2 3 5 s d f r e v q"
             (menu-entry-keys (apply raspberry-pi-menu-entries stub-context))
             '("w" "1" "2" "3" "5" "s" "d" "f" "r" "e" "v" "q"))

(for-each
 (match-lambda
   ((name entries sections)
    (let ((shown (append-map cdr sections))
          (keys (menu-entry-keys entries)))
      (check (format #f "~a: every key is on screen exactly once" name)
             (and (lset= string=? shown keys)
                  (= (length shown) (length (delete-duplicates shown))))
             (format #f "screen ~s, entries ~s" shown keys)))))
 (list (list "framework-dual" (apply framework-dual-menu-entries stub-context)
             framework-dual-sections)
       (list "framework" (apply framework-menu-entries stub-context) framework-sections)
       (list "cloudzy" (apply cloudzy-menu-entries stub-context) cloudzy-sections)
       (list "raspberry-pi" (apply raspberry-pi-menu-entries stub-context)
             raspberry-pi-sections)))

(check "building the entries performs no I/O (pure)"
       (string-null? (cdr (quietly (lambda ()
                                     (apply framework-dual-menu-entries stub-context))))))

;;; ---------------------------------------------------------------------------
;;; 3. run-menu with a string port
;;; ---------------------------------------------------------------------------

(section "3. run-menu with a string port")

(define (counting-entries)
  "Entries 3 and 4 with call counters; returns (entries . counters-thunk)."
  (let ((calls (make-vector 2 0)))
    (cons (list (menu-entry "3" "three" (lambda () (vector-set! calls 0 (+ 1 (vector-ref calls 0)))))
                (menu-entry "4" "four" (lambda () (vector-set! calls 1 (+ 1 (vector-ref calls 1)))))
                (menu-entry "q" "Quit" menu-quit))
          (lambda () (vector->list calls)))))

(define (drive input . options)
  "Run a counting menu on INPUT; return (result counts output)."
  (match (counting-entries)
    ((entries . counts)
     (match (quietly (lambda ()
                       (apply run-menu entries
                              #:port (open-input-string input)
                              #:invalid-delay 0
                              options)))
       ((result . output) (list result (counts) output))))))

(match (drive "3\nq\n" #:pause (lambda (port) #t))
  ((result counts output)
   (check-equal "\"3\\nq\\n\": returns 'quit" result 'quit)
   (check-equal "\"3\\nq\\n\": action 3 ran once, 4 never" counts '(1 0))))

(match (drive "3\n\nq\n")
  ((result counts output)
   (check-equal "default pause consumes one line, then q quits" (list result counts) '(quit (1 0)))
   (check "default pause prints the bash prompt" (string-contains output "Press Enter to continue..."))))

(match (drive "7\nq\n" #:pause (lambda (port) #t))
  ((result counts output)
   (check "unknown key prints [ERROR]" (string-contains output "[ERROR]") output)
   (check-equal "unknown key runs no action" counts '(0 0))
   (check-equal "unknown key then q returns 'quit" result 'quit)))

(match (drive "3\n" #:pause (lambda (port) #t))
  ((result counts output)
   (check-equal "EOF without q returns 'eof (no loop)" result 'eof)
   (check-equal "EOF case still ran 3 once" counts '(1 0))))

(match (drive "")
  ((result counts output)
   (check-equal "empty input returns 'eof at once" (list result counts) '(eof (0 0)))))

(match (quietly (lambda ()
                  (run-menu (list (menu-entry "x" "boom" (lambda () (error "boom")))
                                  (menu-entry "q" "Quit" menu-quit))
                            #:port (open-input-string "x\nq\n")
                            #:pause (lambda (port) #t))))
  ((result . output)
   (check "a throwing action is reported and the menu continues"
          (and (eq? result 'quit) (string-contains output "[ERROR]")) output)))

(match (quietly (lambda ()
                  (run-menu (list (menu-entry "q" "Quit" menu-quit))
                            #:port (open-input-string "Q\n")
                            #:case-insensitive? #t)))
  ((result . output)
   (check-equal "case-insensitive matching (cloudzy) accepts Q" result 'quit)))

;;; ---------------------------------------------------------------------------
;;; 4. Recipe dispatch
;;; ---------------------------------------------------------------------------

(section "4. Recipe dispatch")

(define recipe-tree (make-temp-dir))
(for-each (lambda (name)
            (write-file (recipe-script-path recipe-tree name) ";; stub recipe\n"))
          '("spacemacs" "development" "fonts" "personal-config"))

(define (dispatch-run make-entries)
  "Drive s, d, f through MAKE-ENTRIES with a recording runner.  d fails."
  (let* ((calls '())
         (runner (lambda (script config-file)
                   (set! calls (cons (list script config-file) calls))
                   (if (string-suffix? "/development.scm" script) 3 0)))
         (entries (make-entries #:config-file "/tmp/scratch-config.scm"
                                #:backup-dir "/nonexistent"
                                #:install-root recipe-tree
                                #:recipe-runner runner)))
    (match (quietly (lambda ()
                      (run-menu entries #:port (open-input-string "s\nd\nf\nq\n")
                                #:pause (lambda (port) #t) #:invalid-delay 0)))
      ((result . output) (list result (reverse calls) output)))))

(for-each
 (match-lambda
   ((name make-entries)
    (match (dispatch-run make-entries)
      ((result calls output)
       (check-equal (format #f "~a: s/d/f run the layout .scm paths with CONFIG_FILE" name)
                    calls
                    (map (lambda (recipe)
                           (list (recipe-script-path recipe-tree recipe) "/tmp/scratch-config.scm"))
                         '("spacemacs" "development" "fonts")))
       (check (format #f "~a: non-zero exit is reported as [ERROR] with the status" name)
              (and (string-contains output "[ERROR]")
                   (string-contains output "exit status 3"))
              output)
       (check-equal (format #f "~a: the menu continues after a failing recipe" name)
                    result 'quit)))))
 (list (list "framework-dual" framework-dual-menu-entries)
       (list "framework" framework-menu-entries)
       (list "cloudzy" cloudzy-menu-entries)
       (list "raspberry-pi" raspberry-pi-menu-entries)))

(match (quietly (lambda ()
                  ((recipe-action "/nonexistent-root" "/tmp/c.scm" "fonts"
                                  #:runner (lambda args (error "must not run"))))))
  ((value . output)
   (check "missing recipe: [ERROR], runner not called"
          (and (not value) (string-contains output "Recipe not found")) output)))

;; The real runner: a child guile sees CONFIG_FILE, its exit code comes back,
;; and the menu's own environment is left as it was.
(let* ((dir (make-temp-dir))
       (out (string-append dir "/seen"))
       (script (string-append dir "/probe.scm")))
  (write-file script
              (format #f "(call-with-output-file ~s (lambda (p) (display (getenv \"CONFIG_FILE\") p)))\n(exit 7)\n"
                      out))
  (unsetenv "CONFIG_FILE")
  (let ((code (run-recipe-subprocess script "/tmp/probe-config.scm")))
    (check-equal "run-recipe-subprocess returns the child's exit status" code 7)
    (check-equal "the child saw CONFIG_FILE" (file-text out) "/tmp/probe-config.scm")
    (check-equal "CONFIG_FILE is restored in the menu process" (getenv "CONFIG_FILE") #f)))

;;; ---------------------------------------------------------------------------
;;; 5. Config edits: NetworkManager against the bash result, the rest structural
;;; ---------------------------------------------------------------------------

(section "5. Config edits (NetworkManager against the bash result; the rest structural)")

;; Captured 2026-12-07 by running the bash add_networkmanager (from
;; framework-dual/postinstall/customize at 3b34cd9, with postinstall/lib.sh)
;; on a copy of postinstall/tests/test-config.scm, before that file was
;; deleted.  sha256 52939e9b40abc710c6c4cc21d89df97298d8fce817a8b90ce5f0e584ca8e7e8a
;; The helper now re-prints only what it changed, so the file-systems form
;; keeps the fixture's own layout and only the services value is re-printed;
;; the forms are the same as in the bash result.
(define bash-networkmanager-result
  ";; Test config.scm file for testing guile-config-helper
(use-modules (gnu)
             (gnu services networking))

(operating-system
  (host-name \"test-system\")
  (timezone \"America/New_York\")

  (bootloader (bootloader-configuration
                (bootloader grub-efi-bootloader)
                (targets '(\"/boot/efi\"))))

  (file-systems (cons* (file-system
                         (device (file-system-label \"guix-root\"))
                         (mount-point \"/\")
                         (type \"ext4\"))
                       %base-file-systems))

  (users (cons (user-account
                 (name \"test\")
                 (group \"users\")
                 (supplementary-groups '(\"wheel\" \"netdev\")))
               %base-user-accounts))

  (packages %base-packages)

  (services (append (list (service wpa-supplicant-service-type)
                          (service network-manager-service-type))
                    %base-services)))
")

(define (fresh-config)
  "A copy of the fixture and an empty backup dir: (config . backup-dir)."
  (let ((dir (make-temp-dir)))
    (copy (repo "postinstall/tests/test-config.scm") (string-append dir "/config.scm"))
    (cons (string-append dir "/config.scm") (string-append dir "/backups"))))

(define (config-from text)
  "A config holding TEXT and an empty backup dir: (config . backup-dir)."
  (let ((dir (make-temp-dir)))
    (write-file (string-append dir "/config.scm") text)
    (cons (string-append dir "/config.scm") (string-append dir "/backups"))))

(match (fresh-config)
  ((config . backups)
   (let ((ok (car (quietly (lambda () (add-networkmanager config backups repository-root))))))
     (check "NetworkManager: action reports success" ok)
     (check-equal "NetworkManager: same config as the bash version (literal)"
                  (file-text config) bash-networkmanager-result)
     (check "NetworkManager: a backup exists afterwards"
            (= 1 (length (directory-entries backups)))))))

;;; Framework hardware (menu option 4) in BOTH menus.  The two files define
;;; add-framework-hardware under the same name, so loading both into this
;;; module leaves only the last one reachable; each is therefore loaded into
;;; a module of its own and run through its own menu entry, the code path the
;;; menu takes.

(define (menu-module path)
  "PATH (a customize.scm, which loads lib.scm itself) loaded into a fresh
   module; its main does not run on load."
  (let ((module (make-fresh-user-module)))
    ;; Not declarative: the loaded file `load's lib.scm into the module,
    ;; which Guile warns about for a declarative one.
    (set-module-declarative?! module #f)
    (save-module-excursion
     (lambda ()
       (set-current-module module)
       (load (repo path))))
    module))

(define firmware-present-config
  ;; A config that already has a firmware field (and no linux-firmware).
  ";; Firmware already set
(use-modules (gnu))

(operating-system
  (host-name \"fw\")
  (firmware (cons* realtek-firmware %base-firmware))
  (packages %base-packages)
  (services %base-services))
")

(for-each
 (match-lambda
   ((name path entries-name)
    (let* ((module (menu-module path))
           (entries (module-ref module entries-name)))
      (define (run-option-4 config backups)
        (car (quietly
              (lambda ()
                ((menu-action (entries #:config-file config
                                       #:backup-dir backups
                                       #:install-root repository-root)
                              "4"))))))
      ;; One-line (use-modules (gnu)), no firmware field.
      (match (fresh-config)
        ((config . backups)
         (let* ((label (string-append name " firmware, field absent"))
                (ok (run-option-4 config backups))
                (forms (check-config-reads label config))
                (fields (os-field-values (config-os forms) 'firmware)))
           (check (string-append label ": reports success") ok)
           (check (string-append label ": (gnu packages linux) imported")
                  (member '(gnu packages linux) (config-imports forms)))
           (check-equal (string-append label ": the field is (list linux-firmware)")
                        fields '((list linux-firmware)))
           (check (string-append label ": a backup exists afterwards")
                  (= 1 (length (directory-entries backups))))
           (let ((before (file-text config)))
             (run-option-4 config backups)
             (check-equal (string-append label ": second run changes nothing")
                          (file-text config) before)))))
      ;; A firmware field already present.
      (match (config-from firmware-present-config)
        ((config . backups)
         (let* ((label (string-append name " firmware, field present"))
                (ok (run-option-4 config backups))
                (forms (check-config-reads label config))
                (fields (os-field-values (config-os forms) 'firmware)))
           (check (string-append label ": reports success") ok)
           (check-equal (string-append label ": exactly one firmware field")
                        (length fields) 1)
           (check-equal (string-append label ": linux-firmware added once, the rest kept")
                        fields '((cons* realtek-firmware linux-firmware %base-firmware)))
           (check (string-append label ": comment kept")
                  (string-contains (file-text config) ";; Firmware already set"))
           (let ((before (file-text config)))
             (run-option-4 config backups)
             (check-equal (string-append label ": second run changes nothing")
                          (file-text config) before))))))))
 '(("framework" "framework/postinstall/customize.scm" framework-menu-entries)
   ("framework-dual" "framework-dual/postinstall/customize.scm"
    framework-dual-menu-entries)))

;;; Common packages (lib.scm add-packages), through the framework menu's
;;; option 3, the way the menu calls it.

(define common-package-exprs
  '((specification->package "emacs")
    (specification->package "git")
    (specification->package "vim")
    (specification->package "htop")
    (specification->package "curl")
    (specification->package "wget")
    (specification->package "go")))

(define (config-text-with packages-line)
  (string-append ";; Packages fixture
(use-modules (gnu))

(operating-system
  (host-name \"pkgs\")
" packages-line "  (services %base-services))
"))

(for-each
 (match-lambda
   ((label make-config)
    (match (make-config)
      ((config . backups)
       (let* ((ok (car (quietly
                        (lambda ()
                          ((menu-action (framework-dual-menu-entries
                                         #:config-file config
                                         #:backup-dir backups
                                         #:install-root repository-root)
                                        "3"))))))
              (forms (check-config-reads label config))
              (fields (os-field-values (config-os forms) 'packages)))
         (check (string-append label ": reports success") ok)
         (check-equal (string-append label ": exactly one packages field")
                      (length fields) 1)
         (check (string-append label ": each of the seven packages present once")
                (every (lambda (expr) (= 1 (count-equal fields expr)))
                       common-package-exprs)
                (format #f "~s" fields))
         (check (string-append label ": %base-packages kept")
                (= 1 (count-equal fields '%base-packages))
                (format #f "~s" fields)))))))
 (list
  (list "add-packages, (packages %base-packages), one-line use-modules" fresh-config)
  (list "add-packages, packages field absent"
        (lambda () (config-from (config-text-with ""))))
  (list "add-packages, (append (list ...) %base-packages)"
        (lambda () (config-from (config-text-with
                                 "  (packages (append (list nss-certs) %base-packages))\n"))))))

;; Console font (lib.scm add-console-font) on the fixture's one-line
;; (use-modules (gnu)), default font (empty input).
(match (fresh-config)
  ((guile-config . guile-backups)
   (let* ((label "console font")
          (ok (car (quietly
                    (lambda ()
                      (parameterize ((current-menu-input (open-input-string "\n")))
                        (add-console-font guile-config guile-backups repository-root))))))
          (forms (check-config-reads label guile-config))
          (services (os-field-values (config-os forms) 'services)))
     (check "console font: action reports success" ok)
     (check-equal "console font: (gnu services base) imported once, inside the form"
                  (count-equal (config-imports forms) '(gnu services base)) 1)
     (check-equal "console font: one services field" (length services) 1)
     (check-equal "console font: one console-font-service-type service"
                  (count-equal services 'console-font-service-type) 1)
     (check "console font: the default font is configured"
            (= 1 (count-equal services "solar24x32")))
     (check "console font: %base-services kept"
            (= 1 (count-equal services '%base-services)))
     (check "console font: a backup exists afterwards"
            (= 1 (length (directory-entries guile-backups)))))))

(match (fresh-config)
  ((config . backups)
   (quietly (lambda () (add-networkmanager config backups repository-root)))
   (let ((before (file-text config)))
     (quietly (lambda () (add-networkmanager config backups repository-root)))
     (check-equal "NetworkManager is idempotent (second run changes nothing)"
                  (file-text config) before))))

;; Reconfigure keeps its confirmation and never runs guix here.
(match (fresh-config)
  ((config . backups)
   (let ((ran 0))
     (parameterize ((current-menu-input (open-input-string "\n")))
       (quietly (lambda () (reconfigure config #:runner (lambda (c) (set! ran (+ ran 1)) #t)))))
     (check-equal "reconfigure: default answer N does not run" ran 0)
     (parameterize ((current-menu-input (open-input-string "y\n")))
       (quietly (lambda () (reconfigure config #:runner (lambda (c) (set! ran (+ ran 1)) #t)))))
     (check-equal "reconfigure: y runs the (stub) runner once" ran 1))))

;; Pure helpers ported from lib.sh
(check-equal "large-console-fonts: grep 24|32|36, strip .psf*, sort -u"
             (large-console-fonts '("a.psf" "ter-132n.psf.gz" "solar24x32.psfu.gz"
                                    "ter-132n.psfu.gz" "ter-124b.psf.gz"))
             '("solar24x32" "ter-124b" "ter-132n"))
(check-equal "large-console-fonts: head -10 before sort"
             (length (large-console-fonts (map (lambda (i) (format #f "f24-~2,'0d.psf" i))
                                               (iota 12))))
             10)
(check-equal "font-columns: column-major, 3 columns, %-25s"
             (font-columns '("a" "b" "c" "d"))
             (list (string-append "  " (format #f "~25a~25a" "a" "c"))
                   (string-append "  " (format #f "~25a~25a" "b" "d"))))
(check-equal "keyboard-layout-and-options: same as grep -oP (greedy options)"
             (keyboard-layout-and-options
              "  (keyboard-layout\n   (keyboard-layout \"us\" #:options '(\"ctrl:swapcaps\")))\n")
             '("us" . ")))"))

;;; ---------------------------------------------------------------------------
;;; 6. No stdin
;;; ---------------------------------------------------------------------------

(section "6. No stdin")

(define bare-read-line (make-regexp "\\(read-line[ \t\n]*\\)"))
(check "the bare (read-line) detector detects (self-test)"
       (regexp-exec bare-read-line "(let ((x (read-line))) x)"))
(for-each
 (lambda (path)
   (let ((hit (regexp-exec bare-read-line (file-text (repo path)))))
     (check (format #f "~a: no (read-line) without a port" path)
            (not hit)
            (if hit (match:substring hit) ""))))
 (cons "postinstall/lib.scm" menu-files))

;;; ---------------------------------------------------------------------------
;;; 9. Manifest coverage
;;; ---------------------------------------------------------------------------

(section "9. Manifest coverage (update-manifest.sh in a temp copy)")

;; The temp copy runs update-manifest.sh, a developer-side bash script: this
;; test file is not part of the installed layout, so it is outside test 12's
;; scan.

(define (bootstrap-customization-files platform)
  "Evaluate only the customization-files form of the bootstrap."
  (let ((form (call-with-input-file (repo "lib/bootstrap-postinstall.scm")
                (lambda (port)
                  (let loop ()
                    (match (read port)
                      ((? eof-object?) (error "customization-files not found"))
                      ((and f ('define ('customization-files . _) . _)) f)
                      (_ (loop))))))))
    (let ((module (make-fresh-user-module)))
      (eval form module)
      ((eval 'customization-files module) platform))))

(define layout-paths
  (delete-duplicates
   (append-map bootstrap-customization-files
               '("cloudzy" "framework" "framework-dual" "raspberry-pi"))))

(let* ((copy-dir (make-temp-dir))
       (copied (zero? (system (format #f "tar -C ~s --exclude=./.git --exclude=./.claude -cf - . | tar -C ~s -xf -"
                                      repository-root copy-dir))))
       (generated (and copied
                       (zero? (system (format #f "cd ~s && ./update-manifest.sh >/dev/null 2>&1"
                                              copy-dir)))))
       (manifest (and generated (file-text (string-append copy-dir "/SOURCE_MANIFEST.txt"))))
       (listed (if manifest
                   (filter-map (lambda (line)
                                 (match (string-tokenize line)
                                   ((hash path) (if (string-prefix? "./" path)
                                                    (substring path 2)
                                                    path))
                                   (_ #f)))
                               (string-split manifest #\newline))
                   '())))
  (check "temp copy made and update-manifest.sh succeeded" generated)
  (check-equal "layout has 18 distinct paths over the four platforms"
               (length layout-paths) 18)
  ;; Test 7: every raspberry-pi layout path is in the generated manifest.
  (for-each (lambda (path)
              (check (format #f "raspberry-pi layout path in manifest: ~a" path)
                     (member path listed)))
            (bootstrap-customization-files "raspberry-pi"))
  (for-each (lambda (path)
              (check (format #f "manifest lists ~a" path) (member path listed)))
            layout-paths))

;;; ---------------------------------------------------------------------------
;;; 10. raspberry-pi menu: config edits, checked structurally
;;; ---------------------------------------------------------------------------

(section "10. raspberry-pi menu (structural checks of the config edits)")

;; The Pi options edit through guile-config-helper.  Each check below
;; replaces a byte comparison against a frozen bash Pi result: the bash sed
;; output put imports outside a one-line use-modules form, which these
;; assertions reject.

(define (pi-entries config backups)
  (raspberry-pi-menu-entries #:config-file config
                             #:backup-dir backups
                             #:install-root repository-root))

(define (pi-desktop-on config backups choice)
  "Run Pi option 2 with CHOICE on CONFIG: (value config-text backup-count output)."
  (match (quietly (lambda ()
                    (parameterize ((current-menu-input
                                    (open-input-string (string-append choice "\n"))))
                      ((menu-action (pi-entries config backups) "2")))))
    ((value . output)
     (list value (file-text config) (length (directory-entries backups)) output))))

(define (pi-desktop-run choice)
  "Run Pi option 2 with CHOICE on a fresh fixture copy:
   (value config-text backup-count output config)."
  (match (fresh-config)
    ((config . backups)
     (append (pi-desktop-on config backups choice) (list config)))))

(define fixture-text (file-text (repo "postinstall/tests/test-config.scm")))

(define (check-pi-desktop label config service-type)
  "The structural assertions for a Pi desktop result."
  (let* ((forms (check-config-reads label config))
         (services (os-field-values (config-os forms) 'services)))
    (check (string-append label ": %desktop-services replaces %base-services")
           (and (= 0 (count-equal forms '%base-services))
                (= 1 (count-equal services '%desktop-services)))
           (format #f "~s" services))
    (check-equal (string-append label ": (service " (symbol->string service-type)
                                ") present once")
                 (count-equal services `(service ,service-type)) 1)
    (check-equal (string-append label ": (gnu services desktop) imported once")
                 (count-equal (config-imports forms) '(gnu services desktop)) 1)
    forms))

(for-each
 (match-lambda
   ((choice . service-type)
    (match (pi-desktop-run choice)
      ((value text backups output config)
       (check-pi-desktop (format #f "Pi desktop ~a" choice) config service-type)
       (check (format #f "Pi desktop ~a: reports success, one backup" choice)
              (and value (= backups 1)))))))
 '(("1" . gnome-desktop-service-type)
   ("2" . xfce-desktop-service-type)
   ("3" . mate-desktop-service-type)
   ("4" . lxqt-desktop-service-type)))

(match (pi-desktop-run "0")
  ((value text backups output config)
   (check-equal "Pi desktop 0: config unchanged" text fixture-text)
   (check "Pi desktop 0: Cancelled, no backup taken"
          (and (not value) (= backups 0) (string-contains output "Cancelled")))))

(match (pi-desktop-run "9")
  ((value text backups output config)
   (check "Pi desktop invalid choice: [ERROR], config unchanged, no backup"
          (and (not value) (string=? text fixture-text) (= backups 0)
               (string-contains output "Invalid choice")))))

;; Choice 2 on a config that already has (append (list ...)) holding the
;; NetworkManager and wpa-supplicant services %desktop-services provides.
(match (config-from bash-networkmanager-result)
  ((config . backups)
   (pi-desktop-on config backups "2")
   (let* ((label "Pi desktop on an (append (list ...)) config")
          (forms (check-pi-desktop label config 'xfce-desktop-service-type))
          (services (os-field-values (config-os forms) 'services)))
     (check-equal (string-append label ": one services field") (length services) 1)
     (check (string-append label ": services %desktop-services provides not listed again")
            (and (= 0 (count-equal services '(service network-manager-service-type)))
                 (= 0 (count-equal services '(service wpa-supplicant-service-type))))
            (format #f "~s" services))
     (check-equal (string-append label ": (gnu services networking) still imported once")
                  (count-equal (config-imports forms) '(gnu services networking)) 1))))

;; The Pi desktop option and the shared add-desktop now make the same edit
;; (both switch the base, then add the service through the helper).
(match (list (pi-desktop-run "1") (fresh-config))
  (((_ _ _ _ pi-config) (config . backups))
   (quietly (lambda ()
              (parameterize ((current-menu-input (open-input-string "1\n")))
                (add-desktop config backups repository-root))))
   (check "shared add-desktop and Pi desktop 1 write the same forms"
          (equal? (config-forms config) (config-forms pi-config)))))

(match (fresh-config)
  ((config . backups)
   (let* ((run (lambda ()
                 (car (quietly (lambda () ((menu-action (pi-entries config backups) "1")))))))
          (ok (run))
          (label "Pi SSH")
          (forms (check-config-reads label config))
          (services (os-field-values (config-os forms) 'services)))
     (check "Pi SSH: reports success" ok)
     (check-equal "Pi SSH: (gnu services ssh) imported once"
                  (count-equal (config-imports forms) '(gnu services ssh)) 1)
     (check-equal "Pi SSH: (service openssh-service-type) present once"
                  (count-equal services '(service openssh-service-type)) 1)
     (check "Pi SSH: %base-services kept"
            (= 1 (count-equal services '%base-services)))
     (let ((before (file-text config)))
       (run)
       (check-equal "Pi SSH: second run changes nothing" (file-text config) before)))))

(define pi-package-exprs
  (filter (lambda (expr) (not (equal? expr '(specification->package "go"))))
          common-package-exprs))

(match (fresh-config)
  ((config . backups)
   (let* ((ok (car (quietly (lambda () ((menu-action (pi-entries config backups) "3"))))))
          (label "Pi packages")
          (forms (check-config-reads label config))
          (fields (os-field-values (config-os forms) 'packages)))
     (check "Pi packages: reports success" ok)
     (check-equal "Pi packages: exactly one packages field" (length fields) 1)
     (check "Pi packages: the six packages present once each"
            (every (lambda (expr) (= 1 (count-equal fields expr))) pi-package-exprs)
            (format #f "~s" fields))
     (check-equal "Pi packages: no go"
                  (count-equal fields '(specification->package "go")) 0)
     (check "Pi packages: %base-packages kept"
            (= 1 (count-equal fields '%base-packages))))))

;; Test 4: `w' prints the warning and changes nothing.
(match (fresh-config)
  ((config . backups)
   (match (quietly
           (lambda ()
             (run-menu (raspberry-pi-menu-entries #:config-file config
                                                  #:backup-dir backups
                                                  #:install-root repository-root)
                       #:port (open-input-string "w\nq\n")
                       #:pause (lambda (port) #t)
                       #:invalid-delay 0)))
     ((result . output)
      (check "Pi w: prints the WiFi warning"
             (string-contains output "WiFi firmware requires nonguix channel. See option 5 first.")
             output)
      (check-equal "Pi w: config unchanged" (file-text config) fixture-text)
      (check "Pi w: no backup taken" (not (file-exists? backups)))
      (check-equal "Pi w then q: returns 'quit" result 'quit)))))

;;; ---------------------------------------------------------------------------
;;; 11. Channels (channels-scm-text, add-nonguix-info)
;;; ---------------------------------------------------------------------------

(section "11. Channels")

;; Test 1.  Written out here, not taken from lib.scm.
(define want-guix-introduction
  '("9edb3f66fd807b096b48283debdcddccfea34bad"
    "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"))
(define want-nonguix-introduction
  '("897c1a470da759236cc11798f4e0a5f7d4d59fbc"
    "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))

(define (read-all-data text)
  "Every datum TEXT holds, in order."
  (let ((port (open-input-string text)))
    (let loop ((data '()))
      (let ((datum (read port)))
        (if (eof-object? datum) (reverse data) (loop (cons datum data)))))))

(define (channel-field channel field)
  "The value of (FIELD value) in a (channel ...) form, or #f."
  (let ((entry (assq field (cdr channel))))
    (and entry (cadr entry))))

(define (channel-introduction channel)
  "(commit fingerprint) of a channel's introduction, or #f."
  (match (channel-field channel 'introduction)
    (('make-channel-introduction commit ('openpgp-fingerprint fingerprint))
     (list commit fingerprint))
    (_ #f)))

(define (channels-by-name text)
  "((name . channel-form) ...) of a (list (channel ...) ...) TEXT."
  (match (read-all-data text)
    ((('list . channels))
     (map (lambda (channel) (cons (cadr (channel-field channel 'name)) channel))
          channels))
    (_ #f)))

(define (without-env thunk)
  "THUNK with GUIX_GIT_URL and NONGUIX_GIT_URL unset."
  (let ((saved (map (lambda (n) (cons n (getenv n))) '("GUIX_GIT_URL" "NONGUIX_GIT_URL"))))
    (for-each (lambda (n) (unsetenv (car n))) saved)
    (let ((value (thunk)))
      (for-each (lambda (n) (if (cdr n) (setenv (car n) (cdr n)) (unsetenv (car n)))) saved)
      value)))

(define default-channels-text
  (without-env (lambda ()
                 (let ((urls (channel-urls-from-environment)))
                   (channels-scm-text (car urls) (cdr urls))))))

(check-equal "channels text reads as exactly one datum"
             (length (read-all-data default-channels-text)) 1)
(let ((channels (channels-by-name default-channels-text)))
  (check-equal "channels text names guix and nonguix"
               (and channels (map car channels)) '(guix nonguix))
  (when channels
    (check-equal "guix channel: default URL"
                 (channel-field (assq-ref channels 'guix) 'url)
                 "https://git.savannah.gnu.org/git/guix.git")
    (check-equal "nonguix channel: default URL"
                 (channel-field (assq-ref channels 'nonguix) 'url)
                 "https://gitlab.com/nonguix/nonguix")
    (check-equal "guix channel: official introduction commit and fingerprint"
                 (channel-introduction (assq-ref channels 'guix)) want-guix-introduction)
    (check-equal "nonguix channel: introduction commit and fingerprint"
                 (channel-introduction (assq-ref channels 'nonguix)) want-nonguix-introduction)))

(let ((mirrored
       (without-env
        (lambda ()
          (setenv "GUIX_GIT_URL" "https://mirror.example/guix.git")
          (setenv "NONGUIX_GIT_URL" "https://mirror.example/nonguix")
          (let ((urls (channel-urls-from-environment)))
            (channels-scm-text (car urls) (cdr urls)))))))
  (check-equal "GUIX_GIT_URL/NONGUIX_GIT_URL set: only the URLs change"
               (regexp-substitute/global
                #f "https://mirror.example/nonguix"
                (regexp-substitute/global #f "https://mirror.example/guix.git" mirrored
                                          'pre "https://git.savannah.gnu.org/git/guix.git" 'post)
                'pre "https://gitlab.com/nonguix/nonguix" 'post)
               default-channels-text)
  (check "mirror URLs appear in the text"
         (and (string-contains mirrored "\"https://mirror.example/guix.git\"")
              (string-contains mirrored "\"https://mirror.example/nonguix\""))))

(check-equal "empty GUIX_GIT_URL counts as unset (bash ${VAR:-default})"
             (without-env (lambda ()
                            (setenv "GUIX_GIT_URL" "")
                            (car (channel-urls-from-environment))))
             "https://git.savannah.gnu.org/git/guix.git")

(define (nonguix-info-run answer default)
  "Run add-nonguix-info with HOME in a temp dir; return the channels file
   text or #f when none was written."
  (let ((home (make-temp-dir))
        (saved-home (getenv "HOME")))
    (setenv "HOME" home)
    (without-env
     (lambda ()
       (quietly (lambda ()
                  (parameterize ((current-menu-input (open-input-string answer)))
                    (add-nonguix-info "/nonexistent-root" #:generate-default default))))))
    (setenv "HOME" saved-home)
    (let ((file (string-append home "/.config/guix/channels.scm")))
      (and (file-exists? file) (file-text file)))))

(check-equal "add-nonguix-info y: writes channels-scm-text, no bash needed"
             (nonguix-info-run "y\n" "Y") default-channels-text)
(check-equal "add-nonguix-info Enter with default Y (shared menus): writes the file"
             (nonguix-info-run "\n" "Y") default-channels-text)
(check-equal "add-nonguix-info Enter with default N (raspberry-pi): writes nothing"
             (nonguix-info-run "\n" "N") #f)

;;; ---------------------------------------------------------------------------
;;; 12. No bash left
;;; ---------------------------------------------------------------------------

(section "12. No bash left")

;; Test 5.  The .scm files this change touches that ship in the layout or
;; the bootstrap.  (This test file is excluded: test 9 runs
;; update-manifest.sh, a developer-side bash script.)
(define shipped-scheme-files
  '("postinstall/lib.scm"
    "raspberry-pi/postinstall/customize.scm"
    "lib/bootstrap-postinstall.scm"))

(define bash-call-patterns
  ;; (label . regexp), matched against code lines (';' comment lines dropped)
  (list (cons "a \"bash -c\" / \"sh -c\" command string"
              (make-regexp "\"(ba)?sh -c "))
        (cons "a \"bash\" / \"sh\" program argument"
              (make-regexp "\"(ba)?sh\""))
        (cons "system / open-pipe with a .sh path"
              (make-regexp "\\((system\\*?|open-pipe\\*?|open-input-pipe)[^)]*\\.sh([^a-zA-Z0-9_]|$)"))
        (cons "a deleted bash file"
              (make-regexp "(lib/postinstall|postinstall/lib|recipes/add-[a-z-]+)\\.sh"))))

(define (code-lines text)
  "Lines of TEXT that are not ';' comments."
  (remove (lambda (line) (string-prefix? ";" (string-trim line)))
          (string-split text #\newline)))

(define (bash-call-hits text)
  "(label line) for every pattern hit in TEXT's code lines."
  (append-map (lambda (line)
                (filter-map (match-lambda
                              ((label . rx) (and (regexp-exec rx line) (list label line))))
                            bash-call-patterns))
              (code-lines text)))

;; The detectors detect (each sample is the kind of bash call the Guile ports removed).
(for-each
 (match-lambda
   ((label sample)
    (check (format #f "detector self-test: ~a" label)
           (not (null? (bash-call-hits sample))))))
 (list (list "bash -c string"
             "(let* ((cmd (format #f \"bash -c 'source ~s && generate_channels_scm' > ~s\" a b)))")
       (list "system* bash" "(system* \"bash\" \"-c\" script)")
       (list "system with .sh" "(system \"./recipes/add-fonts.sh\")")
       (list "deleted path" "(string-append root \"/lib/postinstall.sh\")")))
(check "detector ignores ';' comments and the GNOME Exec=sh -c text"
       (null? (bash-call-hits
               (string-append ";; (system* \"bash\" x)\n"
                              "   \"Exec=sh -c 'gsettings set ...'\\n\"\n"))))

(for-each
 (lambda (path)
   (let ((hits (bash-call-hits (file-text (repo path)))))
     (check (format #f "~a: no bash, sh -c or .sh call" path)
            (null? hits)
            (format #f "~s" hits))))
 shipped-scheme-files)

;; The bash files are gone from the repository.  `:(glob)' keeps `*' inside
;; one directory, so postinstall/tests/run-guile-tests.sh (a developer test
;; runner, not part of the layout) is not matched.
(let ((saved-cwd (getcwd)))
  (chdir repository-root)
  (let ((result (command-output "git" "ls-files"
                                ":(glob)postinstall/*.sh"
                                ":(glob)postinstall/recipes/*.sh"
                                "lib/postinstall.sh"
                                "raspberry-pi/postinstall/customize")))
    (chdir saved-cwd)
    (check-equal "git ls-files lists none of the deleted bash files"
                 result (cons "" 0))))

;;; ---------------------------------------------------------------------------

;;; ---------------------------------------------------------------------------
;;; 13. Spacemacs recipe config edits
;;; ---------------------------------------------------------------------------

(section "13. Spacemacs recipe config edits")

(use-modules (ice-9 binary-ports)
             (rnrs bytevectors))

(define (read-forms-to-eof port)
  (let loop ((forms '()))
    (let ((form (read port)))
      (if (eof-object? form)
          (reverse forms)
          (loop (cons form forms))))))

(define spacemacs-helpers
  '(read-spacemacs-config
    spacemacs-config-positions
    edit-spacemacs-config!
    spacemacs-form-named?
    spacemacs-imports-transform
    spacemacs-packages-transform
    add-emacs-modules-to-config!
    add-emacs-to-packages!))

(define spacemacs-module
  (let* ((forms (call-with-input-file
                    (repo "postinstall/recipes/add/spacemacs.scm")
                  read-forms-to-eof))
         (module (make-fresh-user-module)))
    (check-equal "recipe reads to EOF with its entry point last"
                 (last forms) '(add-spacemacs))
    (check "recipe helpers are top-level procedures with no stray rename"
           (and (every (lambda (name)
                         (any (match-lambda
                                (('define (head . _) . _) (eq? name head))
                                (_ #f))
                              forms))
                       '(add-emacs-modules-to-config! add-emacs-to-packages!))
                (not (any (match-lambda (('rename-file . _) #t) (_ #f))
                          forms))))
    ;; Evaluate only imports and explicitly selected procedures, never the
    ;; entry point or any of the recipe's terminal and network operations.
    (for-each
     (lambda (form)
       (match form
         (('use-modules . _) (eval form module))
         (('define (name . _) . _)
          (when (memq name spacemacs-helpers) (eval form module)))
         (_ #f)))
     forms)
    module))

(define (check-spacemacs-config path imports packages)
  (define (comments text)
    (filter-map (lambda (line)
                  (and=> (string-index line #\;)
                         (lambda (index) (substring line index))))
                (string-split text #\newline)))
  (let* ((dir (dirname path))
         (before (call-with-input-file path read-forms-to-eof))
         (os (cadr before))
         (expected-os (map (match-lambda
                             (('packages _) packages)
                             (field field))
                           os))
         (sentinel-comments (comments (file-text path)))
         (add-modules! (module-ref spacemacs-module 'add-emacs-modules-to-config!))
         (add-packages! (module-ref spacemacs-module 'add-emacs-to-packages!)))
    (module-define! spacemacs-module 'config-file path)
    (add-modules!)
    (check-equal "module edit changes only imports"
                 (call-with-input-file path read-forms-to-eof)
                 (list imports os))
    (add-packages!)
    (check-equal "package edit preserves all other forms and package operands"
                 (call-with-input-file path read-forms-to-eof)
                 (list imports expected-os))
    (check-equal "original comments survive"
                 (comments (file-text path)) sentinel-comments)
    (let ((edited (file-text path)))
      (add-modules!)
      (add-packages!)
      (check-equal "repeated edits leave the result byte-for-byte unchanged"
                   (file-text path) edited))
    (check-equal "no temporary sibling after edits"
                 (directory-entries dir) '("config.scm"))))

(let ((path (string-append (make-temp-dir) "/config.scm")))
  (copy (repo "postinstall/tests/test-config.scm") path)
  (check-spacemacs-config path
                          '(use-modules (gnu)
                                        (gnu packages emacs)
                                        (gnu packages version-control))
                          '(packages (append (list emacs git) %base-packages))))

(let ((path (string-append (make-temp-dir) "/config.scm")))
  (write-file path
    ";; Préserve the multiline config.
(use-modules (gnu) ; keep the base import
             (gnu packages emacs)
             (gnu packages vim))

(operating-system
  (host-name \"keep-me\")
  (packages
   (append
\t(list vim ; keep Vim
          (specification->package \"git\")
          ) ; keep this list
    (list htop)
    %base-packages))
  (services %base-services))")
  (check-spacemacs-config path
                          '(use-modules (gnu)
                                        (gnu packages emacs)
                                        (gnu packages vim)
                                        (gnu packages version-control))
                          '(packages (append (list vim (specification->package "git") emacs)
                                             (list htop)
                                             %base-packages))))

(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (unsupported "(use-modules (gnu))\n(operating-system (packages (calculate-packages)))\n")
       (qualified "(use-modules ((gnu packages emacs) #:prefix emacs:))")
       (late "(use-modules (gnu))
(operating-system (packages %base-packages))
(use-modules (gnu packages emacs) (gnu packages version-control))")
       (malformed "(use-modules (gnu))\n(operating-system (packages %base-packages))\n("))
  (module-define! spacemacs-module 'config-file path)
  (for-each
   (match-lambda
     ((helper input expected-error)
      (let ((edit! (module-ref spacemacs-module helper)))
        (write-file path input)
        (check-equal (format #f "~s rejects ~s input" helper expected-error)
                     (catch #t
                       (lambda () (edit!) #f)
                       (lambda (key . _) key))
                     expected-error)
        (check-equal "rejected edit preserves the original bytes"
                     (file-text path) input)
        (check-equal "no temporary sibling after refusal"
                     (directory-entries dir) '("config.scm")))))
   (list (list 'add-emacs-to-packages! unsupported 'misc-error)
         (list 'add-emacs-modules-to-config! qualified 'misc-error)
         (list 'add-emacs-modules-to-config! late 'misc-error)
         (list 'add-emacs-modules-to-config! malformed 'read-error)
         (list 'add-emacs-to-packages! malformed 'read-error))))

(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (bytes (u8-list->bytevector
               (append (bytevector->u8-list (string->utf8 ";; invalid UTF-8: "))
                       '(255)
                       (bytevector->u8-list (string->utf8 "\n(use-modules (gnu))\n"))))))
  (call-with-port (open-file path "wb")
    (lambda (port) (put-bytevector port bytes)))
  (module-define! spacemacs-module 'config-file path)
  (check-equal "module edit rejects invalid UTF-8"
               (catch #t
                 (lambda ()
                   ((module-ref spacemacs-module 'add-emacs-modules-to-config!))
                   #f)
                 (lambda (key . _) key))
               'decoding-error)
  (check-equal "invalid UTF-8 rejection preserves the original bytes"
               (call-with-port (open-file path "rb") get-bytevector-all)
               bytes)
  (check-equal "no temporary sibling after invalid UTF-8 rejection"
               (directory-entries dir) '("config.scm")))

(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (bom (string (integer->char #xfeff)))
       (input (string-append bom "(use-modules (gnu))\n"))
       (expected
        (string-append bom "(use-modules (gnu) (gnu packages emacs)"
                       " (gnu packages version-control))\n")))
  (call-with-port (open-file path "wb")
    (lambda (port) (put-bytevector port (string->utf8 input))))
  ;; Exercise different ownership when this runner has permission to set it.
  (when (zero? (geteuid))
    (false-if-exception (chown path 65534 65534)))
  (chmod path #o2640)
  (module-define! spacemacs-module 'config-file path)
  (let ((before (stat path)))
    ((module-ref spacemacs-module 'add-emacs-modules-to-config!))
    (let ((after (stat path)))
      (check-equal "module edit preserves ownership and permissions"
                   (list (stat:uid after) (stat:gid after) (stat:perms after))
                   (list (stat:uid before) (stat:gid before) (stat:perms before)))))
  (check-equal "module edit preserves an initial UTF-8 BOM"
               (call-with-port (open-file path "rb") get-bytevector-all)
               (string->utf8 expected))
  (check-equal "no temporary sibling after BOM edit"
               (directory-entries dir) '("config.scm")))

(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (other (string-append dir "/other.scm"))
       (input "(use-modules (gnu))\n"))
  (write-file path input)
  (link path other)
  (module-define! spacemacs-module 'config-file path)
  (check-equal "module edit rejects a multiply linked config"
               (catch #t
                 (lambda ()
                   ((module-ref spacemacs-module 'add-emacs-modules-to-config!))
                   #f)
                 (lambda (key . _) key))
               'misc-error)
  (check-equal "both links retain their original content"
               (list (file-text path) (file-text other)) (list input input))
  (check-equal "rejected edit leaves the hard link intact"
               (stat:ino (stat path)) (stat:ino (stat other)))
  (check-equal "no temporary sibling after hard-link rejection"
               (directory-entries dir) '("config.scm" "other.scm")))

;; The recipe's entry point, add-spacemacs, run up to its first question.
;; Each run gets a fresh module holding only the recipe's imports and the
;; procedures the config step needs; the source's final call is never
;; evaluated.  yes-or-no? is replaced by a recorder that throws a dedicated
;; sentinel, so nothing interactive, home-directory or installing is defined,
;; let alone reached.  The list names file-contains? so the same test also
;; runs against a recipe that still has the substring guard.
(define spacemacs-entry-procedures
  '(info warn success file-contains?
    read-spacemacs-config spacemacs-config-positions edit-spacemacs-config!
    spacemacs-form-named? spacemacs-imports-transform
    spacemacs-packages-transform add-emacs-modules-to-config!
    add-emacs-to-packages! ensure-emacs-in-config! add-spacemacs))

(define spacemacs-prompt-reached 'spacemacs-test-prompt-reached)

(define spacemacs-first-question
  "Do you have an existing Spacemacs config (.spacemacs) to import? [y/N] ")

(define (run-spacemacs-entry path)
  "Run add-spacemacs with config-file bound to PATH.
Return (outcome questions output): outcome is 'prompt when the sentinel
arrived, otherwise the exception key and arguments or 'returned."
  (let ((forms (call-with-input-file
                   (repo "postinstall/recipes/add/spacemacs.scm")
                 read-forms-to-eof))
        (module (make-fresh-user-module))
        (questions '()))
    (for-each
     (lambda (form)
       (match form
         (('use-modules . _) (eval form module))
         (('define (name . _) . _)
          (when (memq name spacemacs-entry-procedures) (eval form module)))
         (_ #f)))
     forms)
    (module-define! module 'config-file path)
    (module-define! module 'yes-or-no?
                    (lambda (question)
                      (set! questions (cons question questions))
                      (throw spacemacs-prompt-reached question)))
    (let* ((outcome #f)
           (output
            (with-output-to-string
              (lambda ()
                (set! outcome
                      (catch #t
                        (lambda () ((module-ref module 'add-spacemacs)) 'returned)
                        (lambda (key . args)
                          (if (eq? key spacemacs-prompt-reached)
                              'prompt
                              (cons key args)))))))))
      (list outcome (reverse questions) output))))

(define (duplicates items)
  (let loop ((items items) (seen '()) (found '()))
    (cond
     ((null? items) (reverse found))
     ((member (car items) seen) (loop (cdr items) seen (cons (car items) found)))
     (else (loop (cdr items) (cons (car items) seen) found)))))

(define (check-spacemacs-entry label input expected)
  "Run the entry point on INPUT; require the prompt and EXPECTED text."
  (let* ((dir (make-temp-dir))
         (path (string-append dir "/config.scm")))
    (write-file path input)
    (match (run-spacemacs-entry path)
      ((outcome questions output)
       (check-equal (string-append label ": entry point reaches its first question")
                    outcome 'prompt)
       (check-equal (string-append label ": exactly that question, once")
                    questions (list spacemacs-first-question))
       (check-equal (string-append label ": resulting config text")
                    (file-text path) expected)
       (let* ((forms (call-with-input-file path read-forms-to-eof))
              (modules (append-map cdr (filter (lambda (form)
                                                  (and (pair? form)
                                                       (eq? (car form) 'use-modules)))
                                                forms)))
              (packages (append-map
                         (match-lambda
                           (('operating-system fields ...)
                            (append-map
                             (match-lambda
                               (('packages ('append lists ...))
                                (append-map (match-lambda
                                              (('list items ...) items)
                                              (_ '()))
                                            lists))
                               (_ '()))
                             fields))
                           (_ '()))
                         forms)))
         (check (string-append label ": no duplicate imports or packages")
                (and (null? (duplicates modules)) (null? (duplicates packages)))
                (format #f "modules ~s, packages ~s" modules packages)))
       (check-equal (string-append label ": no temporary sibling")
                    (directory-entries dir) '("config.scm"))))
    path))

;; (a) The word emacs in a comment and a host name; imports and packages missing.
(define spacemacs-entry-word-only
  (check-spacemacs-entry
   "emacs only in a comment and host name"
   ";; This machine will run emacs.
(use-modules (gnu)) ; no emacs import yet

(operating-system
  (host-name \"emacs-box\")
  (packages %base-packages)
  (services %base-services))
"
   ";; This machine will run emacs.
(use-modules (gnu) (gnu packages emacs) (gnu packages version-control)) ; no emacs import yet

(operating-system
  (host-name \"emacs-box\")
  (packages (append (list emacs git) %base-packages))
  (services %base-services))
"))

;; (b) Each counterpart partly present.
(check-spacemacs-entry
 "Emacs import without the Git import; Git package without Emacs"
 "(use-modules (gnu)
             (gnu packages emacs))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs) %base-packages)))
"
 "(use-modules (gnu)
             (gnu packages emacs) (gnu packages version-control))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs emacs) %base-packages)))
")

(check-spacemacs-entry
 "both imports present; packages missing"
 "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control))
(operating-system (packages %base-packages))
"
 "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control))
(operating-system (packages (append (list emacs git) %base-packages)))
")

(check-spacemacs-entry
 "Emacs and Git packages present; Emacs import missing"
 "(use-modules (gnu) (gnu packages version-control))
(operating-system (packages (append (list emacs git) %base-packages)))
"
 "(use-modules (gnu) (gnu packages version-control) (gnu packages emacs))
(operating-system (packages (append (list emacs git) %base-packages)))
")

;; (c) A complete config, and the result of (a) run again: nothing is written.
(for-each
 (match-lambda
   ((label path)
    (let ((before-bytes (call-with-port (open-file path "rb") get-bytevector-all))
          (before-inode (stat:ino (stat path))))
      (check-spacemacs-entry label (file-text path) (file-text path))
      ;; check-spacemacs-entry writes its own copy; re-run on PATH itself.
      (match (run-spacemacs-entry path)
        ((outcome questions _)
         (check-equal (string-append label ": in place, reaches its first question")
                      (list outcome questions)
                      (list 'prompt (list spacemacs-first-question)))))
      (check-equal (string-append label ": bytes unchanged")
                   (call-with-port (open-file path "rb") get-bytevector-all)
                   before-bytes)
      (check-equal (string-append label ": inode unchanged")
                   (stat:ino (stat path)) before-inode)
      (check-equal (string-append label ": no temporary sibling in place")
                   (directory-entries (dirname path)) '("config.scm")))))
 (list (list "complete config"
             (let ((path (string-append (make-temp-dir) "/config.scm")))
               (write-file path
                 ";; Complete.
(use-modules (gnu)
             (gnu packages emacs)
             (gnu packages version-control))
(operating-system
  (host-name \"done\")
  (packages (append (list emacs git) %base-packages)))
")
               path))
       (list "comment and host name config after its edit"
             spacemacs-entry-word-only)))

;; A leading BOM survives the single combined edit.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (bom (string (integer->char #xfeff)))
       (input (string-append bom "(use-modules (gnu))\n"
                             "(operating-system (packages %base-packages))\n"))
       (expected (string-append bom "(use-modules (gnu) (gnu packages emacs)"
                                " (gnu packages version-control))\n"
                                "(operating-system (packages"
                                " (append (list emacs git) %base-packages)))\n")))
  (call-with-port (open-file path "wb")
    (lambda (port) (put-bytevector port (string->utf8 input))))
  (match (run-spacemacs-entry path)
    ((outcome questions _)
     (check-equal "BOM config: entry point reaches its first question"
                  (list outcome questions)
                  (list 'prompt (list spacemacs-first-question)))))
  (check-equal "BOM config: one edit adds imports and packages, BOM kept"
               (call-with-port (open-file path "rb") get-bytevector-all)
               (string->utf8 expected))
  (check-equal "no temporary sibling after the BOM config edit"
               (directory-entries dir) '("config.scm")))

;; Imports missing and an unsupported packages field: the import edit would
;; succeed before the package edit refuses.  Nothing may be written, and the
;; recipe must stop before its first question.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (input "(use-modules (gnu))\n(operating-system (packages (calculate-packages)))\n"))
  (write-file path input)
  (let ((before-inode (stat:ino (stat path))))
    (match (run-spacemacs-entry path)
      ((outcome questions _)
       (check "missing imports with unsupported packages: genuine refusal"
              (match outcome
                (('misc-error _ _ (message . _) . _)
                 (and (string? message)
                      (string-contains message "unsupported packages field")))
                (_ #f))
              (format #f "got ~s" outcome))
       (check-equal "refusal before any question" questions '())))
    (check-equal "refusal leaves the bytes unchanged" (file-text path) input)
    (check-equal "refusal leaves the inode unchanged"
                 (stat:ino (stat path)) before-inode)
    (check-equal "no temporary sibling after the refusal"
                 (directory-entries dir) '("config.scm"))))

;;; ---------------------------------------------------------------------------
;;; 14. Doom Emacs recipe config edits, from its entry point
;;; ---------------------------------------------------------------------------

(section "14. Doom Emacs recipe config edits, from its entry point")

;; The recipe's entry point, add-doom-emacs, run up to its first question,
;; as for Spacemacs above.  Each run gets a fresh module holding only the
;; recipe's imports and the procedures the config step needs; the source's
;; final (add-doom-emacs) call is never evaluated.  yes-or-no? is replaced by
;; a recorder that throws a dedicated sentinel, so no terminal, clone, Doom
;; installer or home directory is reached.  The list also names the line
;; editors (file-contains?, run-command, add-emacs-modules,
;; add-emacs-packages) so the same tests run against a recipe that still
;; edits config.scm with sed.
(define doom-entry-procedures
  '(info warn success file-contains? run-command
    add-emacs-modules add-emacs-packages
    read-doom-config doom-form-named? doom-config-positions edit-doom-config!
    doom-imports-transform doom-packages-transform
    ensure-emacs-in-config prompt-import-config add-doom-emacs))

(define doom-prompt-reached 'doom-test-prompt-reached)

(define doom-first-question
  "Do you have an existing Doom Emacs config to import? [y/N] ")

(define doom-modules
  '((gnu packages emacs) (gnu packages version-control) (gnu packages rust-apps)))

(define doom-recipe-forms
  (call-with-input-file (repo "postinstall/recipes/add/doom/emacs.scm")
    read-forms-to-eof))

(check-equal "Doom recipe reads to EOF with its entry point last"
             (last doom-recipe-forms) '(add-doom-emacs))

(define (run-doom-entry path)
  "Run add-doom-emacs with config-file bound to PATH.
Return (outcome questions output): outcome is 'prompt when the sentinel
arrived, otherwise the exception key and arguments or 'returned."
  (let ((module (make-fresh-user-module))
        (questions '()))
    (for-each
     (lambda (form)
       (match form
         (('use-modules . _) (eval form module))
         (('define (name . _) . _)
          (when (memq name doom-entry-procedures) (eval form module)))
         (_ #f)))
     doom-recipe-forms)
    (module-define! module 'config-file path)
    (module-define! module 'yes-or-no?
                    (lambda (question)
                      (set! questions (cons question questions))
                      (throw doom-prompt-reached question)))
    (let* ((outcome #f)
           (output
            (with-output-to-string
              (lambda ()
                (set! outcome
                      (catch #t
                        (lambda () ((module-ref module 'add-doom-emacs)) 'returned)
                        (lambda (key . args)
                          (if (eq? key doom-prompt-reached)
                              'prompt
                              (cons key args)))))))))
      (list outcome (reverse questions) output))))

(define (doom-file-forms path)
  "The forms of PATH read to EOF, or the reader's exception key and arguments."
  (catch #t
    (lambda () (call-with-input-file path read-forms-to-eof))
    (lambda (key . args) (list 'unreadable key args))))

(define (doom-imports forms)
  (append-map cdr (filter (lambda (form)
                            (and (pair? form) (eq? (car form) 'use-modules)))
                          forms)))

(define (doom-packages-field forms)
  (append-map (match-lambda
                (('operating-system fields ...)
                 (filter (lambda (field)
                           (and (pair? field) (eq? (car field) 'packages)))
                         fields))
                (_ '()))
              forms))

(define (file-bytes path)
  (call-with-port (open-file path "rb") get-bytevector-all))

(define (check-doom-entry label input expected imports packages)
  "Write INPUT, run the entry point on it, and require the first question,
EXPECTED text, IMPORTS as the use-modules operands, PACKAGES as the packages
field and the added status line.  Return the config path."
  (let* ((dir (make-temp-dir))
         (path (string-append dir "/config.scm")))
    (write-file path input)
    (match (run-doom-entry path)
      ((outcome questions output)
       (check-equal (string-append label ": entry point reaches its first question")
                    outcome 'prompt)
       (check-equal (string-append label ": exactly the base question, once")
                    questions (list doom-first-question))
       (check (string-append label ": status line says added")
              (string-contains output "Emacs and dependencies added to configuration")
              (format #f "output ~s" output))
       (check-equal (string-append label ": resulting config text")
                    (file-text path) expected)
       (let ((forms (doom-file-forms path)))
         (check (string-append label ": result reads to EOF")
                (not (and (pair? forms) (eq? (car forms) 'unreadable)))
                (format #f "~s" forms))
         (unless (and (pair? forms) (eq? (car forms) 'unreadable))
           (check-equal (string-append label ": use-modules operands")
                        (doom-imports forms) imports)
           (check-equal (string-append label ": packages field")
                        (doom-packages-field forms) (list packages))
           (check (string-append label ": no duplicate imports or packages")
                  (and (null? (duplicates (doom-imports forms)))
                       (null? (duplicates
                               (match packages
                                 (('packages ('append lists ...))
                                  (append-map (match-lambda
                                                (('list items ...) items)
                                                (_ '()))
                                              lists))
                                 (_ '()))))))))
       (check-equal (string-append label ": no temporary sibling")
                    (directory-entries dir) '("config.scm"))))
    path))

;; 1. Fixture A: a minimal config whose first line is (use-modules (gnu)).
(define doom-fixture-a
  (check-doom-entry
   "Doom fixture A (one-line use-modules, %base-packages)"
   "(use-modules (gnu))

(operating-system
  (host-name \"guix\")
  (packages %base-packages)
  (services %base-services))
"
   "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control) (gnu packages rust-apps))

(operating-system
  (host-name \"guix\")
  (packages (append (list emacs git ripgrep fd) %base-packages))
  (services %base-services))
"
   (cons '(gnu) doom-modules)
   '(packages (append (list emacs git ripgrep fd) %base-packages))))

;; 2. Fixture B: the host name says emacs; nothing else is present.
(define doom-fixture-b
  (check-doom-entry
   "Doom fixture B (host name contains emacs)"
   "(use-modules (gnu))

(operating-system
  (host-name \"emacs-box\")
  (packages %base-packages)
  (services %base-services))
"
   "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control) (gnu packages rust-apps))

(operating-system
  (host-name \"emacs-box\")
  (packages (append (list emacs git ripgrep fd) %base-packages))
  (services %base-services))
"
   (cons '(gnu) doom-modules)
   '(packages (append (list emacs git ripgrep fd) %base-packages))))

(check-equal "Doom fixture B: host name unchanged"
             (match (doom-file-forms doom-fixture-b)
               ((_ ('operating-system ('host-name name) . _)) name)
               (forms forms))
             "emacs-box")

;; 3. Partial: one import and one package already present.
(check-doom-entry
 "Doom partial (Emacs import, Git package present)"
 "(use-modules (gnu)
             (gnu packages emacs))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs) %base-packages)))
"
 "(use-modules (gnu)
             (gnu packages emacs) (gnu packages version-control) (gnu packages rust-apps))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs emacs ripgrep fd) %base-packages)))
"
 (cons '(gnu) doom-modules)
 '(packages (append (list git nss-certs emacs ripgrep fd) %base-packages)))

;; 6. Byte preservation: comments and layout outside the insertions survive.
(check-doom-entry
 "Doom comments and layout"
 ";; Doom box; keep this comment.
(use-modules (gnu) ; keep the base import
             (gnu packages vim))

(operating-system
  (host-name \"keep-me\") ; keep the host
  (packages
   (append
\t(list vim ; keep Vim
          (specification->package \"git\")
          ) ; keep this list
    (list htop)
    %base-packages))
  (services %base-services))
"
 ";; Doom box; keep this comment.
(use-modules (gnu) ; keep the base import
             (gnu packages vim) (gnu packages emacs) (gnu packages version-control) (gnu packages rust-apps))

(operating-system
  (host-name \"keep-me\") ; keep the host
  (packages
   (append
\t(list vim ; keep Vim
          (specification->package \"git\")
           emacs ripgrep fd) ; keep this list
    (list htop)
    %base-packages))
  (services %base-services))
"
 (append '((gnu) (gnu packages vim)) doom-modules)
 '(packages (append (list vim (specification->package "git") emacs ripgrep fd)
                    (list htop)
                    %base-packages)))

;; 6. A leading byte-order mark survives the single combined edit.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (bom (string (integer->char #xfeff)))
       (input (string-append bom "(use-modules (gnu))\n"
                             "(operating-system (packages %base-packages))\n"))
       (expected (string-append bom "(use-modules (gnu) (gnu packages emacs)"
                                " (gnu packages version-control)"
                                " (gnu packages rust-apps))\n"
                                "(operating-system (packages"
                                " (append (list emacs git ripgrep fd)"
                                " %base-packages)))\n")))
  (call-with-port (open-file path "wb")
    (lambda (port) (put-bytevector port (string->utf8 input))))
  (match (run-doom-entry path)
    ((outcome questions _)
     (check-equal "Doom BOM config: entry point reaches the base question"
                  (list outcome questions)
                  (list 'prompt (list doom-first-question)))))
  (check-equal "Doom BOM config: one edit adds imports and packages, BOM kept"
               (file-bytes path) (string->utf8 expected))
  (check-equal "no temporary sibling after the Doom BOM config edit"
               (directory-entries dir) '("config.scm")))

;; 4. A complete config, and fixture A run a second time: nothing is written.
(for-each
 (match-lambda
   ((label path)
    (let ((before-bytes (file-bytes path))
          (before-inode (stat:ino (stat path))))
      (match (run-doom-entry path)
        ((outcome questions output)
         (check-equal (string-append label ": reaches the base question")
                      (list outcome questions)
                      (list 'prompt (list doom-first-question)))
         (check (string-append label ": status line says already")
                (string-contains output
                                 "Emacs and dependencies already in configuration")
                (format #f "output ~s" output))))
      (check-equal (string-append label ": bytes unchanged")
                   (file-bytes path) before-bytes)
      (check-equal (string-append label ": inode unchanged")
                   (stat:ino (stat path)) before-inode)
      (check-equal (string-append label ": no temporary sibling")
                   (directory-entries (dirname path)) '("config.scm")))))
 (list (list "Doom complete config"
             (let ((path (string-append (make-temp-dir) "/config.scm")))
               (write-file path
                 ";; Complete.
(use-modules (gnu)
             (gnu packages emacs)
             (gnu packages version-control)
             (gnu packages rust-apps))
(operating-system
  (host-name \"done\")
  (packages (append (list emacs git ripgrep fd) %base-packages)))
")
               path))
       (list "Doom fixture A on its second run" doom-fixture-a)))

;; 5. Imports missing and an unsupported packages field: the import edit
;; would succeed before the package edit refuses.  Nothing may be written,
;; and the recipe must stop before its first question.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (input "(use-modules (gnu))\n(operating-system (packages (calculate-packages)))\n"))
  (write-file path input)
  (let ((before-bytes (file-bytes path))
        (before-inode (stat:ino (stat path))))
    (match (run-doom-entry path)
      ((outcome questions _)
       (check "Doom missing imports with unsupported packages: genuine refusal"
              (match outcome
                (('misc-error _ _ (message . _) . _)
                 (and (string? message)
                      (string-contains message "Doom: unsupported packages field")))
                (_ #f))
              (format #f "got ~s" outcome))
       (check-equal "Doom refusal before any question" questions '())))
    (check-equal "Doom refusal leaves the bytes unchanged"
                 (file-bytes path) before-bytes)
    (check-equal "Doom refusal leaves the inode unchanged"
                 (stat:ino (stat path)) before-inode)
    (check-equal "no temporary sibling after the Doom refusal"
                 (directory-entries dir) '("config.scm"))))

;;; ---------------------------------------------------------------------------
;;; 15. Vanilla Emacs recipe config edits, from its entry point
;;; ---------------------------------------------------------------------------

(section "15. Vanilla Emacs recipe config edits, from its entry point")

;; The recipe's entry point, add-vanilla-emacs, run up to its first question,
;; as for Doom above.  Each run gets a fresh module holding only the recipe's
;; imports and the procedures the config step needs; the source's final
;; (add-vanilla-emacs) call is never evaluated.  The first question goes
;; through read-user-input, which is replaced by a recorder that throws a
;; dedicated sentinel, so no terminal, clone or home directory is reached.
;; The list also names the line editors (file-contains-string?, run-command,
;; sed-insert-after-use-modules, sed-replace) so the same tests run against a
;; recipe that still edits config.scm with sed.
(define vanilla-entry-procedures
  '(info warn success file-contains-string? run-command
    sed-insert-after-use-modules sed-replace
    read-vanilla-config vanilla-form-named? vanilla-config-positions
    edit-vanilla-config! vanilla-imports-transform vanilla-packages-transform
    add-emacs-to-config prompt-import-config add-vanilla-emacs))

(define vanilla-prompt-reached 'vanilla-test-prompt-reached)

(define vanilla-first-question
  "Do you have an existing vanilla Emacs config to import? [y/N] ")

(define vanilla-modules
  '((gnu packages emacs) (gnu packages version-control)))

(define vanilla-added-status "Emacs and Git added to configuration")

(define vanilla-already-status "Emacs and Git already in configuration")

(define vanilla-recipe-forms
  (call-with-input-file (repo "postinstall/recipes/add/vanilla/emacs.scm")
    read-forms-to-eof))

(check-equal "vanilla recipe reads to EOF with its entry point last"
             (last vanilla-recipe-forms) '(add-vanilla-emacs))

(define (run-vanilla-entry path)
  "Run add-vanilla-emacs with config-file bound to PATH.
Return (outcome questions output): outcome is 'prompt when the sentinel
arrived, otherwise the exception key and arguments or 'returned."
  (let ((module (make-fresh-user-module))
        (questions '()))
    (for-each
     (lambda (form)
       (match form
         (('use-modules . _) (eval form module))
         (('define (name . _) . _)
          (when (memq name vanilla-entry-procedures) (eval form module)))
         (_ #f)))
     vanilla-recipe-forms)
    (module-define! module 'config-file path)
    (module-define! module 'read-user-input
                    (lambda (question)
                      (set! questions (cons question questions))
                      (throw vanilla-prompt-reached question)))
    (let* ((outcome #f)
           (output
            (with-output-to-string
              (lambda ()
                (set! outcome
                      (catch #t
                        (lambda () ((module-ref module 'add-vanilla-emacs)) 'returned)
                        (lambda (key . args)
                          (if (eq? key vanilla-prompt-reached)
                              'prompt
                              (cons key args)))))))))
      (list outcome (reverse questions) output))))

(define (vanilla-form-heads forms)
  (map (lambda (form) (if (pair? form) (car form) form)) forms))

(define (check-vanilla-entry label input expected imports packages)
  "Write INPUT, run the entry point on it, and require the first question,
EXPECTED text, IMPORTS as the use-modules operands, PACKAGES as the packages
field, the same top-level forms as INPUT and the added status line.  Return
the config path."
  (let* ((dir (make-temp-dir))
         (path (string-append dir "/config.scm"))
         (input-heads (vanilla-form-heads
                       (call-with-input-string input read-forms-to-eof))))
    (write-file path input)
    (match (run-vanilla-entry path)
      ((outcome questions output)
       (check-equal (string-append label ": entry point reaches its first question")
                    outcome 'prompt)
       (check-equal (string-append label ": exactly the base question, once")
                    questions (list vanilla-first-question))
       (check (string-append label ": status line says added")
              (string-contains output vanilla-added-status)
              (format #f "output ~s" output))
       (check-equal (string-append label ": resulting config text")
                    (file-text path) expected)
       (let ((forms (doom-file-forms path)))
         (check (string-append label ": result reads to EOF")
                (not (and (pair? forms) (eq? (car forms) 'unreadable)))
                (format #f "~s" forms))
         (unless (and (pair? forms) (eq? (car forms) 'unreadable))
           (check-equal (string-append label ": only the original top-level forms")
                        (vanilla-form-heads forms) input-heads)
           (check-equal (string-append label ": use-modules operands")
                        (doom-imports forms) imports)
           (check-equal (string-append label ": packages field")
                        (doom-packages-field forms) (list packages))
           (check (string-append label ": no duplicate imports or packages")
                  (and (null? (duplicates (doom-imports forms)))
                       (null? (duplicates
                               (match packages
                                 (('packages ('append lists ...))
                                  (append-map (match-lambda
                                                (('list items ...) items)
                                                (_ '()))
                                              lists))
                                 (_ '()))))))))
       (check-equal (string-append label ": no temporary sibling")
                    (directory-entries dir) '("config.scm"))))
    path))

;; 1. Fixture A: a minimal config whose first line is (use-modules (gnu)).
;; A line editor appends the imports after that line, outside the form, so
;; the file still reads but holds top-level expressions it did not have.
(define vanilla-fixture-a
  (check-vanilla-entry
   "vanilla fixture A (one-line use-modules, %base-packages)"
   "(use-modules (gnu))
(use-service-modules networking ssh)

(operating-system
  (host-name \"guix\")
  (packages %base-packages)
  (services %base-services))
"
   "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control))
(use-service-modules networking ssh)

(operating-system
  (host-name \"guix\")
  (packages (append (list emacs git) %base-packages))
  (services %base-services))
"
   (cons '(gnu) vanilla-modules)
   '(packages (append (list emacs git) %base-packages))))

;; 2. Fixture B: the host name says emacs; nothing else is present.
(define vanilla-fixture-b
  (check-vanilla-entry
   "vanilla fixture B (host name contains emacs)"
   "(use-modules (gnu))
(use-service-modules networking ssh)

(operating-system
  (host-name \"emacs-box\")
  (packages %base-packages)
  (services %base-services))
"
   "(use-modules (gnu) (gnu packages emacs) (gnu packages version-control))
(use-service-modules networking ssh)

(operating-system
  (host-name \"emacs-box\")
  (packages (append (list emacs git) %base-packages))
  (services %base-services))
"
   (cons '(gnu) vanilla-modules)
   '(packages (append (list emacs git) %base-packages))))

(check-equal "vanilla fixture B: host name unchanged"
             (match (doom-file-forms vanilla-fixture-b)
               ((_ _ ('operating-system ('host-name name) . _)) name)
               (forms forms))
             "emacs-box")

;; 3. Partial: one import and one package already present.
(check-vanilla-entry
 "vanilla partial (Emacs import, Git package present)"
 "(use-modules (gnu)
             (gnu packages emacs))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs) %base-packages)))
"
 "(use-modules (gnu)
             (gnu packages emacs) (gnu packages version-control))
(operating-system
  (host-name \"partial\")
  (packages (append (list git nss-certs emacs) %base-packages)))
"
 (cons '(gnu) vanilla-modules)
 '(packages (append (list git nss-certs emacs) %base-packages)))

;; 6. Byte preservation: comments and layout outside the insertions survive.
(check-vanilla-entry
 "vanilla comments and layout"
 ";; Emacs box; keep this comment.
(use-modules (gnu) ; keep the base import
             (gnu packages vim))

(operating-system
  (host-name \"keep-me\") ; keep the host
  (packages
   (append
\t(list vim ; keep Vim
          (specification->package \"git\")
          ) ; keep this list
    (list htop)
    %base-packages))
  (services %base-services))
"
 ";; Emacs box; keep this comment.
(use-modules (gnu) ; keep the base import
             (gnu packages vim) (gnu packages emacs) (gnu packages version-control))

(operating-system
  (host-name \"keep-me\") ; keep the host
  (packages
   (append
\t(list vim ; keep Vim
          (specification->package \"git\")
           emacs) ; keep this list
    (list htop)
    %base-packages))
  (services %base-services))
"
 (append '((gnu) (gnu packages vim)) vanilla-modules)
 '(packages (append (list vim (specification->package "git") emacs)
                    (list htop)
                    %base-packages)))

;; 6. A leading byte-order mark survives the single combined edit.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (bom (string (integer->char #xfeff)))
       (input (string-append bom ";; BOM config\n(use-modules (gnu))\n"
                             "(operating-system (packages %base-packages))\n"))
       (expected (string-append bom ";; BOM config\n"
                                "(use-modules (gnu) (gnu packages emacs)"
                                " (gnu packages version-control))\n"
                                "(operating-system (packages"
                                " (append (list emacs git)"
                                " %base-packages)))\n")))
  (call-with-port (open-file path "wb")
    (lambda (port) (put-bytevector port (string->utf8 input))))
  (match (run-vanilla-entry path)
    ((outcome questions _)
     (check-equal "vanilla BOM config: entry point reaches the base question"
                  (list outcome questions)
                  (list 'prompt (list vanilla-first-question)))))
  (check-equal "vanilla BOM config: one edit adds imports and packages, BOM kept"
               (file-bytes path) (string->utf8 expected))
  (check-equal "no temporary sibling after the vanilla BOM config edit"
               (directory-entries dir) '("config.scm")))

;; 4. A complete config, and fixture A run a second time: nothing is written.
(for-each
 (match-lambda
   ((label path)
    (let ((before-bytes (file-bytes path))
          (before-inode (stat:ino (stat path))))
      (match (run-vanilla-entry path)
        ((outcome questions output)
         (check-equal (string-append label ": reaches the base question")
                      (list outcome questions)
                      (list 'prompt (list vanilla-first-question)))
         (check (string-append label ": status line says already")
                (string-contains output vanilla-already-status)
                (format #f "output ~s" output))))
      (check-equal (string-append label ": bytes unchanged")
                   (file-bytes path) before-bytes)
      (check-equal (string-append label ": inode unchanged")
                   (stat:ino (stat path)) before-inode)
      (check-equal (string-append label ": no temporary sibling")
                   (directory-entries (dirname path)) '("config.scm")))))
 (list (list "vanilla complete config"
             (let ((path (string-append (make-temp-dir) "/config.scm")))
               (write-file path
                 ";; Complete.
(use-modules (gnu)
             (gnu packages emacs)
             (gnu packages version-control))
(operating-system
  (host-name \"done\")
  (packages (append (list emacs git) %base-packages)))
")
               path))
       (list "vanilla fixture A on its second run" vanilla-fixture-a)))

;; 5. Imports missing and an unsupported packages field: the import edit
;; would succeed before the package edit refuses.  Nothing may be written,
;; and the recipe must stop before its first question.
(let* ((dir (make-temp-dir))
       (path (string-append dir "/config.scm"))
       (input "(use-modules (gnu))\n(operating-system (packages (calculate-packages)))\n"))
  (write-file path input)
  (let ((before-bytes (file-bytes path))
        (before-inode (stat:ino (stat path))))
    (match (run-vanilla-entry path)
      ((outcome questions _)
       (check "vanilla missing imports with unsupported packages: genuine refusal"
              (match outcome
                (('misc-error _ _ (message . _) . _)
                 (and (string? message)
                      (string-contains message
                                       "Vanilla Emacs: unsupported packages field")))
                (_ #f))
              (format #f "got ~s" outcome))
       (check-equal "vanilla refusal before any question" questions '())))
    (check-equal "vanilla refusal leaves the bytes unchanged"
                 (file-bytes path) before-bytes)
    (check-equal "vanilla refusal leaves the inode unchanged"
                 (stat:ino (stat path)) before-inode)
    (check-equal "no temporary sibling after the vanilla refusal"
                 (directory-entries dir) '("config.scm"))))

;;; ---------------------------------------------------------------------------
;;; 16. Config write-back (call-guile-helper through add-packages)
;;;
;;; Every case runs the real helper on a config in a private directory, with
;;; TMPDIR pointed at a private directory too, so "nothing left behind" can
;;; be checked exactly.  The sudo path is forced with the
;;; config-write-needs-sudo? parameter and a recording `sudo' first on PATH:
;;; it logs its arguments and runs them, or exits 1 when its arguments
;;; contain WRITEBACK_SUDO_FAIL.  Nothing here runs the real sudo or touches
;;; /etc.
;;; ---------------------------------------------------------------------------

(section "16. Config write-back (atomic, attribute-preserving, never over a concurrent edit)")

(define writeback-sudo-dir (make-temp-dir))
(define writeback-sudo-log (string-append writeback-sudo-dir "/sudo.log"))
(write-file (string-append writeback-sudo-dir "/sudo")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$WRITEBACK_SUDO_LOG\"\n"
             "if [ -n \"$WRITEBACK_SUDO_FAIL\" ]; then\n"
             "  case \"$*\" in *\"$WRITEBACK_SUDO_FAIL\"*) exit 1 ;; esac\n"
             "fi\n"
             ;; An interrupted command whose last argument is $WRITEBACK_SUDO_INTERRUPT:
             ;; cp has truncated its destination when it is cut off; mv
             ;; (rename) has done nothing.
             "if [ -n \"$WRITEBACK_SUDO_INTERRUPT\" ]; then\n"
             "  for last in \"$@\"; do :; done\n"
             "  if [ \"$last\" = \"$WRITEBACK_SUDO_INTERRUPT\" ]; then\n"
             "    if [ \"$1\" = cp ]; then : > \"$last\"; fi\n"
             "    exit 1\n"
             "  fi\n"
             "fi\n"
             "exec \"$@\"\n"))
(chmod (string-append writeback-sudo-dir "/sudo") #o755)

;; A fake install root whose helper runs the real one, then appends a line
;; to the file named by WRITEBACK_CONCURRENT: an edit made by someone else
;; between the copy and the write-back.
(define writeback-concurrent-root (make-temp-dir))
(write-file (string-append writeback-concurrent-root "/lib/guile-config-helper.scm")
            (format #f "(let ((status (apply system* \"guile\" \"--no-auto-compile\" \"-s\" ~s
                       (cdr (command-line))))
      (port (open-file (getenv \"WRITEBACK_CONCURRENT\") \"a\")))
  (display \";; edited by someone else\\n\" port)
  (close-port port)
  (exit (status:exit-val status)))\n"
                    (repo "lib/guile-config-helper.scm")))

(define (writeback-variable name)
  "The variable NAME in this module, or #f (the base code has no seam)."
  (module-variable (current-module) name))

(define writeback-dirs (list writeback-sudo-dir writeback-concurrent-root))

(define (writeback-case setup)
  "A fresh case: a directory holding etc/config.scm (the fixture, mode 0640,
   owner 1234:5678) and an empty tmp/.  SETUP may rearrange the directory.
   Returns an alist."
  (let* ((dir (let ((d (make-temp-dir)))
                (set! writeback-dirs (cons d writeback-dirs))
                d))
         (etc (string-append dir "/etc"))
         (config (string-append etc "/config.scm"))
         (tmp (string-append dir "/tmp")))
    (mkdir-p etc)
    (mkdir-p tmp)
    (copy (repo "postinstall/tests/test-config.scm") config)
    (chmod config #o640)
    (chown config 1234 5678)
    (setup dir config)
    `((dir . ,dir) (etc . ,etc) (config . ,config) (tmp . ,tmp))))

(define (global-tmp-leftovers)
  "Names in /tmp that this code's temp files would have."
  (filter (lambda (n) (string-prefix? "guix-config-edit-" n))
          (directory-entries "/tmp")))

(define* (run-writeback case #:key (sudo? #f) (fail #f) (interrupt #f)
                        (subcommand "add-packages")
                        (args (helper-expression-args %common-package-exprs))
                        (root repository-root) (concurrent #f))
  "Run call-guile-helper on CASE's config.  Returns (value output sudo-calls),
   where value is 'threw when it raised and sudo-calls the stub's log lines."
  (let ((old-path (getenv "PATH"))
        (old-tmpdir (getenv "TMPDIR"))
        (seam (writeback-variable 'config-write-needs-sudo?)))
    ;; Flush our own buffered report lines before the children write theirs.
    (force-output)
    (when (file-exists? writeback-sudo-log) (delete-file writeback-sudo-log))
    (setenv "PATH" (string-append writeback-sudo-dir ":" old-path))
    (setenv "TMPDIR" (assq-ref case 'tmp))
    (setenv "WRITEBACK_SUDO_LOG" writeback-sudo-log)
    (if fail (setenv "WRITEBACK_SUDO_FAIL" fail) (unsetenv "WRITEBACK_SUDO_FAIL"))
    (if interrupt (setenv "WRITEBACK_SUDO_INTERRUPT" interrupt)
        (unsetenv "WRITEBACK_SUDO_INTERRUPT"))
    (if concurrent (setenv "WRITEBACK_CONCURRENT" concurrent)
        (unsetenv "WRITEBACK_CONCURRENT"))
    (let ((result
           (quietly
            (lambda ()
              (catch #t
                (lambda ()
                  (let ((run (lambda ()
                               (call-guile-helper (assq-ref case 'config)
                                                  subcommand args root))))
                    (if (and sudo? seam)
                        (parameterize (((variable-ref seam) (lambda (target) #t)))
                          (run))
                        (run))))
                (lambda _ 'threw))))))
      (setenv "PATH" old-path)
      (if old-tmpdir (setenv "TMPDIR" old-tmpdir) (unsetenv "TMPDIR"))
      (list (car result) (cdr result)
            (if (file-exists? writeback-sudo-log)
                (string-split (string-trim-right (file-text writeback-sudo-log))
                              #\newline)
                '())))))

(define (has-packages-edit? path)
  (string-contains (file-text path) "htop"))

(define (check-nothing-left label case expected-etc)
  (check-equal (string-append label ": nothing left beside the config")
               (sort (directory-entries (assq-ref case 'etc)) string<?)
               expected-etc)
  (check-equal (string-append label ": nothing left in the private TMPDIR")
               (directory-entries (assq-ref case 'tmp)) '()))

;; 1. Success, unprivileged.
(let* ((case (writeback-case (lambda (dir config) #t)))
       (config (assq-ref case 'config))
       (before (stat config))
       (global-before (global-tmp-leftovers)))
  (match (run-writeback case)
    ((value output _)
     (check-equal "success: returns #t" value #t)
     (check "success: the config holds the edit" (has-packages-edit? config))
     (let ((after (stat config)))
       (check "success: the inode is new (renamed into place)"
              (not (= (stat:ino before) (stat:ino after)))
              (format #f "inode ~a both times" (stat:ino after)))
       (check-equal "success: mode kept" (stat:perms after) #o640)
       (check-equal "success: owner and group kept"
                    (list (stat:uid after) (stat:gid after)) '(1234 5678)))
     (check-nothing-left "success" case '("config.scm"))
     (check-equal "success: no new temp files in /tmp"
                  (global-tmp-leftovers) global-before))))

;; 2. No-op: the config already holds the edit.
(let* ((case (writeback-case (lambda (dir config) #t)))
       (config (assq-ref case 'config)))
  (run-writeback case)
  (let ((bytes (file-bytes config))
        (inode (stat:ino (stat config))))
    (match (run-writeback case)
      ((value _ _)
       (check-equal "no-op: returns #t" value #t)
       (check-equal "no-op: bytes unchanged" (file-bytes config) bytes)
       (check-equal "no-op: inode unchanged" (stat:ino (stat config)) inode)
       (check-nothing-left "no-op" case '("config.scm"))))))

;; 3. Write-back failure: each privileged step made to fail in turn.
(for-each
 (match-lambda
   ((fail step)
    (let* ((case (writeback-case (lambda (dir config) #t)))
           (config (assq-ref case 'config))
           (bytes (file-bytes config))
           (inode (stat:ino (stat config)))
           (label (string-append "write-back failure (" fail ")")))
      (match (run-writeback case #:sudo? #t #:fail fail)
        ((value output _)
         (check-equal (string-append label ": returns #f") value #f)
         (check-equal (string-append label ": bytes unchanged")
                      (file-bytes config) bytes)
         (check-equal (string-append label ": inode unchanged")
                      (stat:ino (stat config)) inode)
         (check (string-append label ": one [ERROR] line names the step")
                (and (= 1 (length (filter (lambda (l) (string-contains l "[ERROR]"))
                                          (string-split output #\newline))))
                     (string-contains output (string-append "step '" step "'")))
                output)
         (check-nothing-left label case '("config.scm")))))))
 '(("mktemp" "create temp file")
   ("--attributes-only" "copy attributes")
   ("mv -f" "rename")))

;; 3b. The command that writes the config itself is interrupted.
(let* ((case (writeback-case (lambda (dir config) #t)))
       (config (assq-ref case 'config))
       (bytes (file-bytes config)))
  (match (run-writeback case #:sudo? #t #:interrupt config)
    ((value output _)
     (check-equal "interrupted write onto the config: returns #f" value #f)
     (check-equal "interrupted write onto the config: bytes unchanged (not truncated)"
                  (file-bytes config) bytes)
     (check "interrupted write onto the config: [ERROR] line"
            (string-contains output "[ERROR]") output)
     (check-nothing-left "interrupted write onto the config" case '("config.scm")))))

;; 4. Concurrent edit, unprivileged and through sudo.
(for-each
 (lambda (sudo?)
   (let* ((case (writeback-case (lambda (dir config) #t)))
          (config (assq-ref case 'config))
          (label (if sudo? "concurrent edit (sudo)" "concurrent edit")))
     (match (run-writeback case #:sudo? sudo? #:root writeback-concurrent-root
                           #:concurrent config)
       ((value output _)
        (check-equal (string-append label ": refused (#f)") value #f)
        (check-equal (string-append label ": the other edit is kept byte for byte")
                     (file-text config)
                     (string-append (file-text (repo "postinstall/tests/test-config.scm"))
                                    ";; edited by someone else\n"))
        (check (string-append label ": [ERROR] names the re-read step")
               (string-contains output "step 're-read config'") output)
        (check-nothing-left label case '("config.scm"))))))
 '(#f #t))

;; 5. Symlinked config: the link stays, its target takes the edit.
(let* ((case (writeback-case
              (lambda (dir config)
                (mkdir-p (string-append dir "/real"))
                (rename-file config (string-append dir "/real/config.scm"))
                (symlink "../real/config.scm" config))))
       (config (assq-ref case 'config))
       (real (string-append (assq-ref case 'dir) "/real/config.scm")))
  (match (run-writeback case)
    ((value _ _)
     (check-equal "symlink: returns #t" value #t)
     (check-equal "symlink: the link is still a link"
                  (stat:type (lstat config)) 'symlink)
     (check-equal "symlink: the link still points where it did"
                  (readlink config) "../real/config.scm")
     (check "symlink: the target holds the edit" (has-packages-edit? real))
     (check-equal "symlink: nothing left beside the target"
                  (directory-entries (string-append (assq-ref case 'dir) "/real"))
                  '("config.scm")))))

;; 6. Hard-linked config: refused.
(let* ((case (writeback-case
              (lambda (dir config)
                (link config (string-append dir "/etc/other-name.scm")))))
       (config (assq-ref case 'config))
       (bytes (file-bytes config))
       (inode (stat:ino (stat config))))
  (match (run-writeback case)
    ((value output _)
     (check-equal "hard link: refused (#f)" value #f)
     (check-equal "hard link: bytes unchanged" (file-bytes config) bytes)
     (check-equal "hard link: inode unchanged" (stat:ino (stat config)) inode)
     (check "hard link: [ERROR] line" (string-contains output "[ERROR]") output)
     (check-nothing-left "hard link" case '("config.scm" "other-name.scm")))))

;; 7. Privileged path: every step through the stub, in order.
(let* ((case (writeback-case (lambda (dir config) #t)))
       (config (assq-ref case 'config))
       (before (stat config)))
  (match (run-writeback case #:sudo? #t)
    ((value _ calls)
     (check-equal "sudo path: returns #t" value #t)
     (check "sudo path: the config holds the edit" (has-packages-edit? config))
     (let ((after (stat config)))
       (check "sudo path: the inode is new"
              (not (= (stat:ino before) (stat:ino after))))
       (check-equal "sudo path: mode, owner and group kept"
                    (list (stat:perms after) (stat:uid after) (stat:gid after))
                    '(#o640 1234 5678)))
     (check-equal "sudo path: the privileged steps, in order"
                  (map (lambda (line)
                         (let ((words (string-split line #\space)))
                           (if (and (string=? (car words) "cp")
                                    (string=? (cadr words) "--attributes-only"))
                               "cp --attributes-only"
                               (car words))))
                       calls)
                  '("cp" "mktemp" "cp" "cp --attributes-only" "cp" "mv"))
     (check "sudo path: the rename is mv -f -T onto the config"
            (and (pair? calls)
                 (string-prefix? "mv -f -T -- " (last calls))
                 (string-suffix? (string-append " " config) (last calls)))
            (format #f "~s" calls))
     (check-nothing-left "sudo path" case '("config.scm")))))

;; 8. Helper failure: unchanged behaviour.  The helper refuses a config
;; with no operating-system form, and exits 1.
(let* ((case (writeback-case
              (lambda (dir config)
                (write-file config
                            ";; no operating-system here\n(use-modules (gnu))\n"))))
       (config (assq-ref case 'config))
       (bytes (file-bytes config))
       (inode (stat:ino (stat config))))
  (match (run-writeback case)
    ((value _ _)
     (check-equal "helper failure: returns #f" value #f)
     (check-equal "helper failure: bytes unchanged" (file-bytes config) bytes)
     (check-equal "helper failure: inode unchanged" (stat:ino (stat config)) inode)
     (check-nothing-left "helper failure" case '("config.scm")))))

;; The section's directories are removed; nothing outside them was created.
(for-each (lambda (dir) (system* "rm" "-rf" "--" dir)) writeback-dirs)

;;; ---------------------------------------------------------------------------
;;; 17. Which Guix runs the helper (lib/guix-channels.scm, call-guile-helper)
;;;
;;; The channel file is read as data.  The runner cases put a recording stub
;;; `guix' first on PATH: it logs its arguments, answers `repl -- HELPER
;;; probe' with $RUNNER_USER_PROBE and `time-machine -C FILE -- repl --
;;; HELPER probe' with $RUNNER_PINNED_PROBE, and runs every other helper call
;;; with the real guile.  It never runs the real `guix time-machine', and
;;; nothing here fetches anything.  The question is answered through
;;; current-menu-input; forget-helper-runner! clears the decision per case.
;;; ---------------------------------------------------------------------------

(section "17. Which Guix runs the helper")

;; The channel file.
(define channels-file (repo "lib/guix-channels.scm"))
(let ((data (read-all-data (file-text channels-file))))
  (check-equal "channel file: reads as exactly one datum" (length data) 1)
  (match data
    ((('list . channels))
     (check-equal "channel file: exactly one channel" (length channels) 1)
     (let ((channel (car channels)))
       (check-equal "channel file: the channel is named guix"
                    (channel-field channel 'name) ''guix)
       (check-equal "channel file: the product's default guix URL"
                    (channel-field channel 'url)
                    "https://git.savannah.gnu.org/git/guix.git")
       (let ((commit (channel-field channel 'commit)))
         (check "channel file: the commit is 40 hex digits"
                (and (string? commit)
                     (= 40 (string-length commit))
                     (string-every (char-set-union (char-set-intersection
                                                    char-set:hex-digit
                                                    char-set:lower-case)
                                                   char-set:digit)
                                   commit))
                (format #f "~s" commit)))
       (check-equal "channel file: the official guix introduction"
                    (channel-introduction channel) want-guix-introduction)))
    (_ (fail "channel file: (list (channel ...))" (format #f "~s" data)))))

(for-each
 (lambda (platform)
   (check (format #f "channel file in customization-files (~a)" platform)
          (member "lib/guix-channels.scm" (bootstrap-customization-files platform))))
 '("cloudzy" "framework" "framework-dual" "raspberry-pi"))

(let* ((go (file-text (repo "lib/common.go")))
       (start (string-contains go "func CustomizationFiles("))
       (end (and start (string-contains go "\n}\n" start))))
  (check "channel file in lib.CustomizationFiles (lib/common.go)"
         (and end (string-contains (substring go start end)
                                   "\"lib/guix-channels.scm\","))))

(let* ((copy-dir (make-temp-dir))
       (generated
        (and (zero? (system* "sh" "-c"
                             "tar -C \"$1\" --exclude=./.git --exclude=./.claude -cf - . | tar -C \"$2\" -xf -"
                             "sh" repository-root copy-dir))
             (zero? (system* "sh" "-c" "cd \"$1\" && ./update-manifest.sh >/dev/null 2>&1"
                             "sh" copy-dir))))
       (manifest (if generated
                     (file-text (string-append copy-dir "/SOURCE_MANIFEST.txt"))
                     ""))
       (want-hash (car (string-tokenize
                        (car (command-output "sha256sum" "--" channels-file))))))
  (check "channel file in a manifest regenerated in a temp copy, with its hash"
         (member (list want-hash "lib/guix-channels.scm")
                 (map string-tokenize (string-split manifest #\newline))))
  (system* "rm" "-rf" "--" copy-dir))

;; The runner.
(define runner-real-guile
  (let ((dir (find (lambda (d) (file-exists? (string-append d "/guile")))
                   (parse-path (getenv "PATH")))))
    (string-append dir "/guile")))
(define runner-stub-dir (make-temp-dir))
(define runner-noguix-dir (make-temp-dir))
(define runner-guix-log (string-append runner-stub-dir "/guix.log"))
(define runner-guile-log (string-append runner-noguix-dir "/guile.log"))
(define runner-vendored-log (string-append runner-stub-dir "/vendored.log"))
(write-file (string-append runner-stub-dir "/guix")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$RUNNER_GUIX_LOG\"\n"
             "case \"$1\" in\n"
             "  repl)\n"
             "    [ \"$2\" = -- ] || exit 98\n"
             "    shift 2\n"
             "    if [ \"$2\" = probe ]; then exit \"$RUNNER_USER_PROBE\"; fi\n"
             "    exec \"$RUNNER_REAL_GUILE\" --no-auto-compile -s \"$@\" ;;\n"
             "  time-machine)\n"
             "    [ \"$2\" = -C ] && [ \"$4\" = -- ] && [ \"$5\" = repl ] && [ \"$6\" = -- ] || exit 98\n"
             "    shift 6\n"
             "    if [ \"$2\" = probe ]; then exit \"$RUNNER_PINNED_PROBE\"; fi\n"
             "    exec \"$RUNNER_REAL_GUILE\" --no-auto-compile -s \"$@\" ;;\n"
             "esac\n"
             "exit 99\n"))
(chmod (string-append runner-stub-dir "/guix") #o755)
;; A stub `guile' beside the stub `guix' (so only on PATH when it is): it
;; answers the shipped-modules probe (GUIX_PLATFORM_VENDORED_GUIX set, then
;; `--no-auto-compile -s HELPER probe') with $RUNNER_VENDORED_PROBE, logs
;; every shipped-modules call in $RUNNER_VENDORED_LOG (not the guix log, so
;; the guix calls the cases below count are unchanged), and runs the real
;; guile for everything else.
(write-file (string-append runner-stub-dir "/guile")
            (string-append
             "#!/bin/sh\n"
             "if [ -n \"$GUIX_PLATFORM_VENDORED_GUIX\" ]; then\n"
             "  printf '%s\\n' \"$*\" >> \"$RUNNER_VENDORED_LOG\"\n"
             "  if [ \"$4\" = probe ] && [ -n \"$RUNNER_VENDORED_PROBE\" ]; then exit \"$RUNNER_VENDORED_PROBE\"; fi\n"
             "fi\n"
             "exec \"$RUNNER_REAL_GUILE\" \"$@\"\n"))
(chmod (string-append runner-stub-dir "/guile") #o755)
(write-file (string-append runner-noguix-dir "/guile")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$RUNNER_GUILE_LOG\"\n"
             "exec \"$RUNNER_REAL_GUILE\" \"$@\"\n"))
(chmod (string-append runner-noguix-dir "/guile") #o755)

(define runner-path-without-guix
  (string-join
   (cons runner-noguix-dir
         (remove (lambda (d) (file-exists? (string-append d "/guix")))
                 (parse-path (getenv "PATH"))))
   ":"))

;; A fake install root whose helper records its arguments (one `write' per
;; call) in $RUNNER_ARGV_LOG and edits nothing; its probe passes.
(define runner-argv-root (make-temp-dir))
(define runner-argv-log (string-append runner-argv-root "/argv.log"))
(write-file (string-append runner-argv-root "/lib/guile-config-helper.scm")
            "(let ((args (cdr (command-line))))
  (unless (equal? args '(\"probe\"))
    (let ((port (open-file (getenv \"RUNNER_ARGV_LOG\") \"a\")))
      (write args port)
      (newline port)
      (close-port port)))
  (exit 0))\n")

(define runner-channels (canonicalize-path channels-file))
(define runner-helper (repo "lib/guile-config-helper.scm"))
(define pinned-question "Fetch and use the pinned Guix?")

(define (log-lines path)
  (if (file-exists? path)
      (string-split (string-trim-right (file-text path)) #\newline)
      '()))

(define (occurrences needle text)
  (let loop ((start 0) (n 0))
    (let ((i (string-contains text needle start)))
      (if i (loop (+ i (string-length needle)) (+ n 1)) n))))

(define* (run-runner case edits #:key (user-probe 0) (pinned-probe 0)
                     (answers "") (guix? #t) (offer? #f) (vendored-probe 1))
  "Run EDITS (procedures of the config path) in one run, on CASE's config.
   OFFER? forces %offer-provided-guix? to #t for the run (the seam for the
   dormant pinned-Guix path).  VENDORED-PROBE is the stub guile's answer to
   the shipped-modules probe (default 1: not usable); #f lets the real guile
   and the real lib/vendor answer.  Returns (values output guix-calls
   guile-calls); the shipped-modules calls are in runner-vendored-log."
  (let ((old-path (getenv "PATH"))
        (old-tmpdir (getenv "TMPDIR"))
        (old-offer %offer-provided-guix?))
    (when offer? (set! %offer-provided-guix? #t))
    (force-output)
    (for-each (lambda (f) (when (file-exists? f) (delete-file f)))
              (list runner-guix-log runner-guile-log runner-argv-log
                    runner-vendored-log))
    (setenv "PATH" (if guix?
                       (string-append runner-stub-dir ":" old-path)
                       runner-path-without-guix))
    (setenv "TMPDIR" (assq-ref case 'tmp))
    (setenv "RUNNER_GUIX_LOG" runner-guix-log)
    (setenv "RUNNER_GUILE_LOG" runner-guile-log)
    (setenv "RUNNER_ARGV_LOG" runner-argv-log)
    (setenv "RUNNER_VENDORED_LOG" runner-vendored-log)
    (setenv "RUNNER_REAL_GUILE" runner-real-guile)
    (setenv "RUNNER_USER_PROBE" (number->string user-probe))
    (setenv "RUNNER_PINNED_PROBE" (number->string pinned-probe))
    (if vendored-probe
        (setenv "RUNNER_VENDORED_PROBE" (number->string vendored-probe))
        (unsetenv "RUNNER_VENDORED_PROBE"))
    (forget-helper-runner!)
    (let ((result
           (quietly
            (lambda ()
              (parameterize ((current-menu-input (open-input-string answers)))
                (map (lambda (edit)
                       (catch #t
                         (lambda () (edit (assq-ref case 'config)))
                         (lambda _ 'threw)))
                     edits))))))
      (forget-helper-runner!)
      (set! %offer-provided-guix? old-offer)
      (setenv "PATH" old-path)
      (if old-tmpdir (setenv "TMPDIR" old-tmpdir) (unsetenv "TMPDIR"))
      (list (car result) (cdr result)
            (log-lines runner-guix-log) (log-lines runner-guile-log)))))

(define (add-packages-edit config)
  (call-guile-helper config "add-packages"
                     (helper-expression-args %common-package-exprs)
                     repository-root))

(define (add-ssh-edit config)
  (guile-add-service config "(gnu services ssh)" "(service openssh-service-type)"
                     repository-root))

(define (fresh-runner-case) (writeback-case (lambda (dir config) #t)))

(define (calls-starting prefix calls)
  (filter (lambda (line) (string-prefix? prefix line)) calls))

;; The default: the offer is off.  A failed probe (3, or any other code)
;; is refused at once: no question, no time-machine, nothing fetched.
(check-equal "offer of the pinned Guix: off by default (%offer-provided-guix? is #f)"
             %offer-provided-guix? #f)
(for-each
 (match-lambda
   ((probe reason)
    (let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
           (bytes (file-bytes config))
           (label (format #f "runner, offer off, probe ~a" probe))
           (global-before (global-tmp-leftovers)))
      (match (run-runner case (list add-packages-edit add-ssh-edit)
                         #:user-probe probe #:answers "y\ny\n")
        ((values output guix-calls guile-calls)
         (check-equal (string-append label ": both edits return #f") values '(#f #f))
         (check-equal (string-append label ": the config is byte-identical")
                      (file-bytes config) bytes)
         (check (string-append label ": no question asked")
                (not (string-contains output pinned-question)) output)
         (check-equal (string-append label ": one probe, no time-machine, no edit")
                      guix-calls (list (string-append "repl -- " runner-helper " probe")))
         (check (string-append label ": [ERROR] with the reason")
                (string-contains output (string-append "[ERROR]\x1b[0m " reason))
                output)
         (check (string-append label ": points to the Installation page and to guix pull")
                (and (string-contains output
                                      "https://guix.gnu.org/manual/en/html_node/Installation.html")
                     (string-contains output "try")
                     (string-contains output "guix pull"))
                output)
         (check (string-append label ": never mentions the pinned Guix or a fetch")
                (not (or (string-contains output "pinned")
                         (string-contains output "time-machine")
                         (string-contains output "Fetching")))
                output)
         (check-nothing-left label case '("config.scm"))
         (check-equal (string-append label ": no new temp files in /tmp")
                      (global-tmp-leftovers) global-before))))))
 '((3 "Your Guix cannot read G-expressions (#~)")
   (1 "Your Guix could not run the config helper (exit 1;")))

;; The cases below marked "offer forced on" set %offer-provided-guix? to #t
;; for their run, so the dormant pinned-Guix path stays tested.

;; (a) The user's Guix passes the probe: the edit runs through guix repl --.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit))
    ((values output guix-calls guile-calls)
     (check-equal "runner (a) user's Guix: returns #t" values '(#t))
     (check "runner (a) user's Guix: the config holds the edit" (has-packages-edit? config))
     (check-equal "runner (a) user's Guix: probe, then the edit, through guix repl --"
                  (map (lambda (l) (string-join (list-head (string-split l #\space) 4) " "))
                       guix-calls)
                  (list (string-append "repl -- " runner-helper " probe")
                        (string-append "repl -- " runner-helper " add-packages")))
     (check "runner (a) user's Guix: no question asked"
            (not (string-contains output pinned-question)) output)
     (check-nothing-left "runner (a)" case '("config.scm")))))

;; (b) The probe returns 3 and the answer is yes: time-machine -C with the
;; channel file, then the edit through it.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
       (pinned (string-append "time-machine -C " runner-channels " -- repl -- "
                              runner-helper)))
  (match (run-runner case (list add-packages-edit) #:user-probe 3 #:answers "y\n"
                     #:offer? #t)
    ((values output guix-calls guile-calls)
     (check-equal "runner (b) offer forced on, pinned Guix, yes: returns #t" values '(#t))
     (check "runner (b) offer forced on, pinned Guix, yes: the config holds the edit"
            (has-packages-edit? config))
     (check-equal "runner (b) offer forced on, pinned Guix, yes: user probe, pinned probe, edit"
                  (map (lambda (l)
                         (cond ((string-prefix? (string-append pinned " probe") l) 'pinned-probe)
                               ((string-prefix? (string-append pinned " add-packages ") l) 'pinned-edit)
                               ((string=? l (string-append "repl -- " runner-helper " probe")) 'user-probe)
                               (else l)))
                       guix-calls)
                  '(user-probe pinned-probe pinned-edit))
     (check "runner (b) offer forced on, pinned Guix, yes: says why, and that the first fetch is slow"
            (and (string-contains output "cannot read G-expressions (#~)")
                 (string-contains output "several minutes")
                 (string-contains output "network access"))
            output)
     (check-equal "runner (b) offer forced on, pinned Guix, yes: asked once"
                  (occurrences pinned-question output) 1)
     (check-nothing-left "runner (b)" case '("config.scm")))))

;; (c) The probe returns 3 and the answer is no (and the default, Enter).
(for-each
 (match-lambda
   ((label answers)
    (let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
           (bytes (file-bytes config))
           (global-before (global-tmp-leftovers)))
      (match (run-runner case (list add-packages-edit) #:user-probe 3 #:answers answers
                                #:offer? #t)
        ((values output guix-calls guile-calls)
         (check-equal (string-append label ": returns #f") values '(#f))
         (check-equal (string-append label ": the config is byte-identical")
                      (file-bytes config) bytes)
         (check (string-append label ": prints the guix pull advice")
                (and (string-contains output "[ERROR]")
                     (string-contains output "guix pull"))
                output)
         (check-equal (string-append label ": no time-machine, no edit")
                      guix-calls (list (string-append "repl -- " runner-helper " probe")))
         (check-nothing-left label case '("config.scm"))
         (check-equal (string-append label ": no new temp files in /tmp")
                      (global-tmp-leftovers) global-before))))))
 '(("runner (c) offer forced on, pinned Guix, no" "n\n")
   ("runner (c) offer forced on, pinned Guix, Enter (default no)" "\n")))

;; (c') Yes, but the pinned Guix's probe fails: refused the same way.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
       (bytes (file-bytes config)))
  (match (run-runner case (list add-packages-edit) #:user-probe 3 #:pinned-probe 1
                     #:answers "y\n" #:offer? #t)
    ((values output guix-calls guile-calls)
     (check-equal "runner offer forced on, pinned probe fails: returns #f" values '(#f))
     (check-equal "runner offer forced on, pinned probe fails: the config is byte-identical"
                  (file-bytes config) bytes)
     (check "runner offer forced on, pinned probe fails: [ERROR] and the guix pull advice"
            (and (string-contains output "could not be fetched")
                 (string-contains output "guix pull"))
            output)
     (check-equal "runner offer forced on, pinned probe fails: no edit was run"
                  (length (calls-starting "time-machine" guix-calls)) 1)
     (check-nothing-left "runner offer forced on, pinned probe fails" case '("config.scm")))))

;; Any other nonzero probe (here 1, as for a missing (guix read-print)) also
;; offers the pinned Guix, and the message says which case it was.
(let* ((case (fresh-runner-case)))
  (match (run-runner case (list add-packages-edit) #:user-probe 1 #:answers "n\n"
                     #:offer? #t)
    ((values output guix-calls guile-calls)
     (check-equal "runner offer forced on, probe exit 1: returns #f" values '(#f))
     (check "runner offer forced on, probe exit 1: offered the pinned Guix"
            (string-contains output pinned-question) output)
     (check "runner offer forced on, probe exit 1: the reason names the exit code, not #~"
            (and (string-contains output "could not run the config helper (exit 1;")
                 (not (string-contains output "cannot read G-expressions (#~) in a configuration without")))
            output))))

;; (d) No guix on PATH: plain guile, after its probe.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit) #:guix? #f)
    ((values output guix-calls guile-calls)
     (check-equal "runner (d) no guix: returns #t" values '(#t))
     (check "runner (d) no guix: the config holds the edit" (has-packages-edit? config))
     (check-equal "runner (d) no guix: the stub guix was not run" guix-calls '())
     (check-equal "runner (d) no guix: plain guile, probe then the edit"
                  (map (lambda (l) (string-join (list-head (string-split l #\space) 4) " "))
                       guile-calls)
                  (list (string-append "--no-auto-compile -s " runner-helper " probe")
                        (string-append "--no-auto-compile -s " runner-helper " add-packages")))
     (check-nothing-left "runner (d)" case '("config.scm")))))

;; (e) Several edits in one run: the question is asked once, either answer.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit add-ssh-edit)
                     #:user-probe 3 #:answers "y\n" #:offer? #t)
    ((values output guix-calls guile-calls)
     (check-equal "runner (e) offer forced on, two edits, yes: both return #t" values '(#t #t))
     (check-equal "runner (e) offer forced on, two edits, yes: asked once"
                  (occurrences pinned-question output) 1)
     (check-equal "runner (e) offer forced on, two edits, yes: probed once each, two pinned edits"
                  (list (length (calls-starting "repl -- " guix-calls))
                        (length (calls-starting "time-machine " guix-calls)))
                  '(1 3))
     (check "runner (e) offer forced on, two edits, yes: both edits are in the config"
            (and (has-packages-edit? config)
                 (string-contains (file-text config) "openssh-service-type"))))))
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
       (bytes (file-bytes config)))
  (match (run-runner case (list add-packages-edit add-ssh-edit)
                     #:user-probe 3 #:answers "n\nn\n" #:offer? #t)
    ((values output guix-calls guile-calls)
     (check-equal "runner (e) offer forced on, two edits, no: both return #f" values '(#f #f))
     (check-equal "runner (e) offer forced on, two edits, no: asked once"
                  (occurrences pinned-question output) 1)
     (check-equal "runner (e) offer forced on, two edits, no: the config is byte-identical"
                  (file-bytes config) bytes))))

;; Every argument shape the real callers pass reaches the helper unchanged,
;; as an argument list.
(define (argv-run edit)
  "Run EDIT against a fresh case with the recording helper; return
   (value . argv-records)."
  (let ((case (fresh-runner-case)))
    (match (run-runner case (list edit))
      ((values output guix-calls guile-calls)
       (cons (car values)
             (if (file-exists? runner-argv-log)
                 (map (lambda (line) (call-with-input-string line read))
                      (log-lines runner-argv-log))
                 '()))))))

(define (argv-without-copy record)
  "RECORD (subcommand copy args...) without the private copy's name."
  (cons (car record) (cddr record)))

(for-each
 (match-lambda
   ((label edit want)
    (match (argv-run edit)
      ((value . records)
       (check-equal (string-append "argument shape (" label "): returns #t") value #t)
       (check-equal (string-append "argument shape (" label "): reaches the helper unchanged")
                    (map argv-without-copy records) (list want))))))
 `(("guile-add-service"
    ,(lambda (config)
       (guile-add-service config "(gnu services ssh)" "(service openssh-service-type)"
                          runner-argv-root))
    ("add-service" "(gnu services ssh)" "(service openssh-service-type)"))
   ("framework add-firmware"
    ,(lambda (config)
       (call-guile-helper config "add-firmware"
                          (list (format #f "~s" "(gnu packages linux)")
                                (format #f "~s" "linux-firmware"))
                          runner-argv-root))
    ("add-firmware" "(gnu packages linux)" "linux-firmware"))
   ("helper-expression-args"
    ,(lambda (config)
       (call-guile-helper config "add-packages"
                          (helper-expression-args %common-package-exprs)
                          runner-argv-root))
    ("add-packages" ,@(map (lambda (e) (format #f "~s" e)) %common-package-exprs)))
   ("no extra arguments"
    ,(lambda (config)
       (call-guile-helper config "switch-to-desktop" '() runner-argv-root))
    ("switch-to-desktop"))
   ("shell metacharacters"
    ,(lambda (config)
       (call-guile-helper config "add-packages"
                          (list (format #f "~s" "a b $HOME `id` \"q\" \\ ;"))
                          runner-argv-root))
    ("add-packages" "a b $HOME `id` \"q\" \\ ;"))))

(for-each
 (lambda (bad)
   (let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
          (bytes (file-bytes config))
          (label (format #f "argument ~s" bad)))
     (match (run-runner case (list (lambda (config)
                                     (call-guile-helper config "add-packages" (list bad)
                                                        runner-argv-root))))
       ((values output guix-calls guile-calls)
        (check-equal (string-append label ": refused (#f)") values '(#f))
        (check (string-append label ": [ERROR] line")
               (string-contains output "is not one quoted string") output)
        (check-equal (string-append label ": the helper was not run, nothing probed")
                     (list guix-calls (file-exists? runner-argv-log)) '(() #f))
        (check-equal (string-append label ": the config is byte-identical")
                     (file-bytes config) bytes)))))
 '("emacs" "\"a\" \"b\"" "(gnu packages linux)" "\"unterminated"))

;;; ---------------------------------------------------------------------------
;;; 18. Licence, the shipped Guix modules, and the runner's step 3
;;;
;;; COPYING and lib/vendor/guix/*.scm are checked against sha256 sums
;;; recorded here and, when a local Guix checkout holds the pinned commit,
;;; against the commit itself.  The runner cases reuse section 17's stubs;
;;; #:vendored-probe 0 makes the stub guile pass the shipped-modules probe,
;;; and #f lets the real guile and the real lib/vendor answer it.
;;; ---------------------------------------------------------------------------

(section "18. Licence and the shipped Guix modules")

(define vendored-guix-commit "df2d121208127ac22f10e0f7c2f38d6c74e106a3")

(define want-copying-sha256
  "8ceb4b9ee5adedde47b31e975c1d90c73ad27b6b165a1dcd80c7c545eb65b903")

;; Dependency order, as the helper loads them.
(define want-vendored-sha256
  '(("profiling"   . "b534d22ee8b2daea26f7bb1c2b1a50401644e973db53d1f19ac1333722a45782")
    ("memoization" . "d3db6947c0418df39d4ca6b9386751d2f21d1b98861d9dcea9f79f7675987161")
    ("colors"      . "c148e5080d961556fd2d26bd2409e3e238f4d734bb51b7bc2143e243d83f9aae")
    ("i18n"        . "eb7817099e75c55d40f77df5c93b84f4c3604570e81903735413074f52569361")
    ("diagnostics" . "cb1fdfd5eb23d1a2a898228e04473c33630e91bec7e43531130b54aadca5d575")
    ("read-print"  . "276bdfd9d38051dd412fba56879a238b9a8d56ff12cf06c34b8c79aba93b270d")))

(define vendored-paths
  (map (lambda (entry) (string-append "lib/vendor/guix/" (car entry) ".scm"))
       want-vendored-sha256))

(define (file-sha256 path)
  (car (string-tokenize (car (command-output "sha256sum" "--" path)))))

(define (git-show-bytes checkout spec)
  "The bytes of SPEC (COMMIT:PATH) in CHECKOUT, or #f."
  (let* ((port (open-pipe* OPEN_READ "git" "-C" checkout "show" spec))
         (bytes ((@ (ice-9 binary-ports) get-bytevector-all) port))
         (status (close-pipe port)))
    (and (zero? (status:exit-val status)) (bytevector? bytes) bytes)))

;; A local Guix checkout with the pinned commit, when there is one.
(define guix-checkout
  (let ((root (string-append (or (getenv "HOME") "/nonexistent")
                             "/.cache/guix/checkouts")))
    (find (lambda (dir)
            (zero? (status:exit-val
                    (system* "sh" "-c"
                             "git -C \"$1\" cat-file -e \"$2\" 2>/dev/null"
                             "sh" dir (string-append vendored-guix-commit ":COPYING")))))
          (map (lambda (n) (string-append root "/" n)) (directory-entries root)))))

(check-equal "licence: COPYING has the recorded sha256 (Guix's COPYING at the pinned commit)"
             (file-sha256 (repo "COPYING")) want-copying-sha256)
(if guix-checkout
    (check "licence: COPYING is byte-identical to git show <pin>:COPYING in the local Guix checkout"
           (equal? (file-bytes (repo "COPYING"))
                   (git-show-bytes guix-checkout
                                   (string-append vendored-guix-commit ":COPYING"))))
    (format #t "  (no local Guix checkout with ~a; checked against the recorded sha256 only)\n"
            vendored-guix-commit))

(let* ((readme (file-text (repo "README.md")))
       (start (string-contains readme "\n## License\n"))
       (section-text (if start (substring readme start) "")))
  (check "licence: README has a License section" start)
  (for-each
   (match-lambda
     ((label needle)
      (check (string-append "licence: README License section " label)
             (string-contains section-text needle) section-text)))
   '(("says GPL version 3 or any later version"
      "version 3 of the License, or (at your option)\nany later version (GPL-3.0-or-later)")
     ("says it is the licence of Guix" "same licence as Guix")
     ("names COPYING" "[COPYING](COPYING)")
     ("names lib/vendor/guix/ and Guix's copyright notices"
      "`lib/vendor/guix/` holds unmodified files from Guix, under Guix's own\n  copyright notices")
     ("names gips/ and its own terms" "`gips/` is a copy of the separate GIPS project")
     ("says nonguix is not part of the project, not distributed, fetched by the user's Guix"
      "the full Linux kernel). That software is not part of this project, is not\n  distributed here, and is fetched by the user's own Guix"))))

(for-each
 (match-lambda
   ((name . want)
    (let ((path (string-append "lib/vendor/guix/" name ".scm")))
      (check-equal (format #f "vendored ~a: has the recorded sha256" path)
                   (file-sha256 (repo path)) want)
      (when guix-checkout
        (check (format #f "vendored ~a: byte-identical to git show <pin>:guix/~a.scm" path name)
               (equal? (file-bytes (repo path))
                       (git-show-bytes guix-checkout
                                       (string-append vendored-guix-commit
                                                      ":guix/" name ".scm"))))))))
 want-vendored-sha256)

(check-equal "vendored: lib/vendor/guix holds exactly the six files"
             (sort (directory-entries (repo "lib/vendor/guix")) string<?)
             (sort (map (lambda (e) (string-append (car e) ".scm")) want-vendored-sha256)
                   string<?))

(let ((channel-commit
       (match (read-all-data (file-text channels-file))
         ((('list channel)) (channel-field channel 'commit))
         (_ #f))))
  (check-equal "vendored: the pin in lib/guix-channels.scm is the vendored commit"
               channel-commit vendored-guix-commit)
  (check "vendored: lib/vendor/README.md names the commit of lib/guix-channels.scm"
         (and channel-commit
              (string-contains (file-text (repo "lib/vendor/README.md")) channel-commit))))

(let ((hits (car (command-output "grep" "-ril" "nonguix" "--" (repo "lib/vendor")))))
  (check-equal "vendored: no file under lib/vendor/ mentions nonguix" hits ""))

(for-each
 (lambda (platform)
   (check (format #f "vendored: all six in customization-files (~a)" platform)
          (every (lambda (p) (member p (bootstrap-customization-files platform)))
                 vendored-paths)))
 '("cloudzy" "framework" "framework-dual" "raspberry-pi"))

(for-each
 (match-lambda
   ((label file func)
    (let* ((go (file-text (repo file)))
           (start (string-contains go func))
           (end (and start (string-contains go "\n}\n" start)))
           (body (if end (substring go start end) "")))
      (check (string-append "vendored: all six in " label)
             (every (lambda (p) (string-contains body (format #f "~s," p)))
                    vendored-paths)
             body))))
 '(("lib.CustomizationFiles (lib/common.go)" "lib/common.go" "func CustomizationFiles(")
   ("layoutPaths (lib/common_test.go)" "lib/common_test.go" "func layoutPaths(")))

(let* ((copy-dir (make-temp-dir))
       (generated
        (and (zero? (system* "sh" "-c"
                             "tar -C \"$1\" --exclude=./.git --exclude=./.claude -cf - . | tar -C \"$2\" -xf -"
                             "sh" repository-root copy-dir))
             (zero? (system* "sh" "-c" "cd \"$1\" && ./update-manifest.sh >/dev/null 2>&1"
                             "sh" copy-dir))))
       (lines (map string-tokenize
                   (string-split (if generated
                                     (file-text (string-append copy-dir "/SOURCE_MANIFEST.txt"))
                                     "")
                                 #\newline))))
  (for-each
   (match-lambda
     ((name . want)
      (check (format #f "vendored: lib/vendor/guix/~a.scm in a manifest regenerated in a temp copy, with its hash" name)
             (member (list want (string-append "lib/vendor/guix/" name ".scm")) lines))))
   want-vendored-sha256)
  (system* "rm" "-rf" "--" copy-dir))

(section "18. Which Guix runs the helper: the shipped modules (step 3)")

(define shipped-info
  "This Guix cannot edit the configuration, so the copy of the Guix modules shipped with these scripts is used.")
(define runner-vendor-dir (canonicalize-path (repo "lib/vendor")))

(define (vendored-calls)
  (log-lines runner-vendored-log))

(define (vendored-kinds calls)
  "Each shipped-modules call as 'probe, an edit's subcommand, or the line."
  (map (lambda (line)
         (let ((words (string-split line #\space)))
           (if (and (>= (length words) 4)
                    (equal? (list-head words 3)
                            (list "--no-auto-compile" "-s" runner-helper)))
               (if (equal? (list-ref words 3) "probe")
                   'probe
                   (list-ref words 3))
               line)))
       calls))

;; (a) The user's Guix passes: guix repl, no [INFO] line, step 3 never runs.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit) #:vendored-probe 0)
    ((values output guix-calls guile-calls)
     (check-equal "runner 18(a) user's Guix passes: returns #t" values '(#t))
     (check-equal "runner 18(a) user's Guix passes: probe and edit through guix repl --"
                  (map (lambda (l) (string-join (list-head (string-split l #\space) 4) " "))
                       guix-calls)
                  (list (string-append "repl -- " runner-helper " probe")
                        (string-append "repl -- " runner-helper " add-packages")))
     (check "runner 18(a) user's Guix passes: no [INFO] line about the shipped modules"
            (not (string-contains output shipped-info)) output)
     (check-equal "runner 18(a) user's Guix passes: the shipped modules are not tried"
                  (vendored-calls) '()))))

;; (b) The user's probe returns 3 and the shipped modules pass.
(for-each
 (match-lambda
   ((label offer?)
    (let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
           (global-before (global-tmp-leftovers)))
      (match (run-runner case (list add-packages-edit) #:user-probe 3
                         #:vendored-probe 0 #:answers "n\n" #:offer? offer?)
        ((values output guix-calls guile-calls)
         (check-equal (string-append label ": returns #t") values '(#t))
         (check (string-append label ": the config holds the edit")
                (has-packages-edit? config))
         (check-equal (string-append label ": one [INFO] line about the shipped modules")
                      (occurrences shipped-info output) 1)
         (check (string-append label ": it is an [INFO] line")
                (string-contains output (string-append "[INFO]\x1b[0m  " shipped-info))
                output)
         (check (string-append label ": no question, no [ERROR], no fetch")
                (not (or (string-contains output pinned-question)
                         (string-contains output "[ERROR]")
                         (string-contains output "Fetching")))
                output)
         (check-equal (string-append label ": guix ran only the user's probe")
                      guix-calls (list (string-append "repl -- " runner-helper " probe")))
         (check-equal (string-append label ": shipped modules: probe, then the edit, with guile --no-auto-compile -s")
                      (vendored-kinds (vendored-calls)) '(probe "add-packages"))
         (check-nothing-left label case '("config.scm"))
         (check-equal (string-append label ": no new temp files in /tmp")
                      (global-tmp-leftovers) global-before))))))
 '(("runner 18(b) probe 3, shipped modules pass" #f)
   ("runner 18(f) offer forced on, probe 3, shipped modules pass (step 3 before the offer)" #t)))

;; (b') The user's probe fails with another code (1): the same.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit) #:user-probe 1 #:vendored-probe 0)
    ((values output guix-calls guile-calls)
     (check-equal "runner 18(b) probe 1, shipped modules pass: returns #t" values '(#t))
     (check-equal "runner 18(b) probe 1, shipped modules pass: one [INFO] line"
                  (occurrences shipped-info output) 1))))

;; (c) Both fail: the refusal (user-guix-refusal), byte-identical, nothing left.
(for-each
 (match-lambda
   ((probe reason)
    (let* ((case (fresh-runner-case)) (config (assq-ref case 'config))
           (bytes (file-bytes config))
           (label (format #f "runner 18(c) probe ~a, shipped modules fail" probe))
           (global-before (global-tmp-leftovers)))
      (match (run-runner case (list add-packages-edit add-ssh-edit)
                         #:user-probe probe #:vendored-probe 3 #:answers "y\ny\n")
        ((values output guix-calls guile-calls)
         (check-equal (string-append label ": both edits return #f") values '(#f #f))
         (check-equal (string-append label ": the config is byte-identical")
                      (file-bytes config) bytes)
         (check (string-append label ": the refusal (user-guix-refusal)")
                (and (string-contains output (string-append "[ERROR]\x1b[0m " reason))
                     (string-contains output
                                      "https://guix.gnu.org/manual/en/html_node/Installation.html"))
                output)
         (check (string-append label ": no [INFO] line about the shipped modules, no question")
                (not (or (string-contains output shipped-info)
                         (string-contains output pinned-question)))
                output)
         (check-equal (string-append label ": shipped modules probed once, no edit")
                      (vendored-kinds (vendored-calls)) '(probe))
         (check-nothing-left label case '("config.scm"))
         (check-equal (string-append label ": no new temp files in /tmp")
                      (global-tmp-leftovers) global-before))))))
 '((3 "Your Guix cannot read G-expressions (#~)")
   (1 "Your Guix could not run the config helper (exit 1;")))

;; (d) No guix, plain guile passes: plain guile, step 3 not tried.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit) #:guix? #f #:vendored-probe 0)
    ((values output guix-calls guile-calls)
     (check-equal "runner 18(d) no guix, plain guile passes: returns #t" values '(#t))
     (check-equal "runner 18(d) no guix, plain guile passes: plain guile, probe then the edit"
                  (map (lambda (l) (string-join (list-head (string-split l #\space) 4) " "))
                       guile-calls)
                  (list (string-append "--no-auto-compile -s " runner-helper " probe")
                        (string-append "--no-auto-compile -s " runner-helper " add-packages")))
     (check "runner 18(d) no guix, plain guile passes: no [INFO] line about the shipped modules"
            (not (string-contains output shipped-info)) output))))

;; (d') No guix and plain guile fails its probe: step 3, with the real
;; shipped modules.  A guile first on PATH fails the plain probe (no
;; GUIX_PLATFORM_VENDORED_GUIX) and runs the real guile otherwise.
(let* ((dir (make-temp-dir))
       (log (string-append dir "/guile.log"))
       (saved-path runner-path-without-guix))
  (write-file (string-append dir "/guile")
              (string-append
               "#!/bin/sh\n"
               "printf '%s|%s\\n' \"${GUIX_PLATFORM_VENDORED_GUIX:-plain}\" \"$4\" >> \"" log "\"\n"
               "if [ -z \"$GUIX_PLATFORM_VENDORED_GUIX\" ] && [ \"$4\" = probe ]; then exit 3; fi\n"
               "exec \"$RUNNER_REAL_GUILE\" \"$@\"\n"))
  (chmod (string-append dir "/guile") #o755)
  (set! runner-path-without-guix (string-append dir ":" saved-path))
  (let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
    (match (run-runner case (list add-packages-edit add-ssh-edit) #:guix? #f)
      ((values output guix-calls guile-calls)
       (check-equal "runner 18(d') no guix, plain guile fails: both edits return #t"
                    values '(#t #t))
       (check "runner 18(d') no guix, plain guile fails: both edits are in the config"
              (and (has-packages-edit? config)
                   (string-contains (file-text config) "openssh-service-type")))
       (check-equal "runner 18(d') no guix, plain guile fails: one [INFO] line"
                    (occurrences shipped-info output) 1)
       (check-equal "runner 18(d') no guix, plain guile fails: plain probe, shipped probe, two shipped edits"
                    (log-lines log)
                    (list "plain|probe"
                          (string-append runner-vendor-dir "|probe")
                          (string-append runner-vendor-dir "|add-packages")
                          (string-append runner-vendor-dir "|add-service")))
       (check-nothing-left "runner 18(d')" case '("config.scm")))))
  (set! runner-path-without-guix saved-path)
  (system* "rm" "-rf" "--" dir))

;; (e) Several edits in one run decide once.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit add-ssh-edit)
                     #:user-probe 3 #:vendored-probe 0)
    ((values output guix-calls guile-calls)
     (check-equal "runner 18(e) two edits, shipped modules: both return #t" values '(#t #t))
     (check-equal "runner 18(e) two edits, shipped modules: one user probe"
                  guix-calls (list (string-append "repl -- " runner-helper " probe")))
     (check-equal "runner 18(e) two edits, shipped modules: one shipped probe, two shipped edits"
                  (vendored-kinds (vendored-calls)) '(probe "add-packages" "add-service"))
     (check-equal "runner 18(e) two edits, shipped modules: one [INFO] line"
                  (occurrences shipped-info output) 1)
     (check "runner 18(e) two edits, shipped modules: both edits are in the config"
            (and (has-packages-edit? config)
                 (string-contains (file-text config) "openssh-service-type"))))))

;; Integration: the real guile and the real lib/vendor answer the probe
;; (no stubbed answer), the user's probe is 3.
(let* ((case (fresh-runner-case)) (config (assq-ref case 'config)))
  (match (run-runner case (list add-packages-edit) #:user-probe 3 #:vendored-probe #f
                     #:answers "y\n")
    ((values output guix-calls guile-calls)
     (check-equal "runner 18 integration, real guile and lib/vendor: returns #t" values '(#t))
     (check "runner 18 integration, real guile and lib/vendor: the config holds the edit"
            (has-packages-edit? config))
     (check-equal "runner 18 integration, real guile and lib/vendor: one [INFO] line"
                  (occurrences shipped-info output) 1)
     (check "runner 18 integration, real guile and lib/vendor: no question"
            (not (string-contains output pinned-question)) output)
     (check-equal "runner 18 integration, real guile and lib/vendor: real probe, then the edit"
                  (vendored-kinds (vendored-calls)) '(probe "add-packages"))
     (check-nothing-left "runner 18 integration" case '("config.scm")))))

;; The runner passes the variable as an `env' argument, not through a shell.
(let ((lib (file-text (repo "postinstall/lib.scm"))))
  (check "runner 18: step 3 runs env GUIX_PLATFORM_VENDORED_GUIX=... guile --no-auto-compile -s as a list"
         (string-contains lib "(list \"env\"
                             (string-append \"GUIX_PLATFORM_VENDORED_GUIX=\"")))

(for-each (lambda (dir) (system* "rm" "-rf" "--" dir))
          (append (list runner-stub-dir runner-noguix-dir runner-argv-root)
                  writeback-dirs))

(format #t "\n~a checks, ~a failed\n" *checks* *failures*)
(exit (if (zero? *failures*) 0 1))
