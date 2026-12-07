#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-customize.scm --- Tests for the Guile customize menus
;;;
;;; Covers postinstall/lib.scm (resolve-install-root, run-menu, recipe
;;; dispatch, console font) and the cloudzy, framework and framework-dual
;;; customize.scm menus.  Offline: nothing here runs `guix system
;;; reconfigure', touches /etc/config.scm or reads the terminal.  Config
;;; edits run on copies of postinstall/tests/test-config.scm.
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
;;; Load the library and the three menus (their main does not run on load)
;;; ---------------------------------------------------------------------------

(unsetenv "INSTALL_ROOT")
(load (repo "postinstall/lib.scm"))
(use-modules (ice-9 ftw))
(load (repo "framework/postinstall/customize.scm"))
(load (repo "framework-dual/postinstall/customize.scm"))
(load (repo "cloudzy/postinstall/customize.scm"))

(define menu-files
  '("framework/postinstall/customize.scm"
    "framework-dual/postinstall/customize.scm"
    "cloudzy/postinstall/customize.scm"))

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
       (list "cloudzy" (apply cloudzy-menu-entries stub-context) cloudzy-sections)))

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
       (list "cloudzy" cloudzy-menu-entries)))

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
;;; 5. Config edits match the bash versions
;;; ---------------------------------------------------------------------------

(section "5. Config edits match the bash versions")

;; Captured 2026-12-07 by running the bash add_networkmanager (from
;; framework-dual/postinstall/customize at 3b34cd9, with postinstall/lib.sh)
;; on a copy of postinstall/tests/test-config.scm, before that file was
;; deleted.  sha256 52939e9b40abc710c6c4cc21d89df97298d8fce817a8b90ce5f0e584ca8e7e8a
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
                         (type \"ext4\")) %base-file-systems))

  (users (cons (user-account
                 (name \"test\")
                 (group \"users\")
                 (supplementary-groups '(\"wheel\" \"netdev\")))
               %base-user-accounts))

  (packages %base-packages)

  (services
   (append (list (service wpa-supplicant-service-type)
                 (service network-manager-service-type)) %base-services)))
")

;; Captured the same way from the bash add_framework_hardware (identical in
;; framework/ and framework-dual/ customize).  The single-line use-modules of
;; the fixture makes sed's append land outside the form: a bash behaviour,
;; ported as-is (see the report's Open questions).
(define bash-framework-hardware-result
  ";; Test config.scm file for testing guile-config-helper
(use-modules (gnu))
             (gnu packages linux)

(operating-system
 (firmware (list linux-firmware))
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

  (services %base-services))
")

(define (fresh-config)
  "A copy of the fixture and an empty backup dir: (config . backup-dir)."
  (let ((dir (make-temp-dir)))
    (copy (repo "postinstall/tests/test-config.scm") (string-append dir "/config.scm"))
    (cons (string-append dir "/config.scm") (string-append dir "/backups"))))

(match (fresh-config)
  ((config . backups)
   (let ((ok (car (quietly (lambda () (add-networkmanager config backups repository-root))))))
     (check "NetworkManager: action reports success" ok)
     (check-equal "NetworkManager: same config as the bash version (literal)"
                  (file-text config) bash-networkmanager-result)
     (check "NetworkManager: a backup exists afterwards"
            (= 1 (length (directory-entries backups)))))))

(match (fresh-config)
  ((config . backups)
   (quietly (lambda () (add-framework-hardware config backups)))
   (check-equal "framework hardware: same config as the bash version (literal)"
                (file-text config) bash-framework-hardware-result)
   (check "framework hardware: a backup exists afterwards"
          (= 1 (length (directory-entries backups))))))

;; Console font: postinstall/lib.sh stays in the repository (raspberry-pi
;; uses it), so the bash add_console_font is run live on a second copy.
(match (list (fresh-config) (fresh-config))
  (((guile-config . guile-backups) (bash-config . bash-backups))
   (let ((bash-status
          (status:exit-val
           (system* "bash" "-c"
                    (string-append
                     "set -euo pipefail\n"
                     "CONFIG_FILE=\"$1\"; BACKUP_DIR=\"$2\"; INSTALL_ROOT=\"$3\"; export INSTALL_ROOT\n"
                     "source \"$3/postinstall/lib.sh\"\n"
                     "add_console_font <<< '' >/dev/null\n")
                    "bash" bash-config bash-backups repository-root))))
     (check-equal "console font: bash reference run succeeded" bash-status 0)
     (let ((ok (car (quietly
                     (lambda ()
                       (parameterize ((current-menu-input (open-input-string "\n")))
                         (add-console-font guile-config guile-backups repository-root)))))))
       (check "console font: action reports success" ok)
       (check "console font: the config changed" (string-contains (file-text guile-config)
                                                                  "console-font-service-type"))
       (check-equal "console font: same config as the bash version (live run)"
                    (file-text guile-config) (file-text bash-config))
       (check "console font: a backup exists afterwards"
              (= 1 (length (directory-entries guile-backups))))))))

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
   (append-map bootstrap-customization-files '("cloudzy" "framework" "framework-dual"))))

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
  (check-equal "layout has 10 distinct paths over the three platforms"
               (length layout-paths) 10)
  (for-each (lambda (path)
              (check (format #f "manifest lists ~a" path) (member path listed)))
            layout-paths))

;;; ---------------------------------------------------------------------------

(format #t "\n~a checks, ~a failed\n" *checks* *failures*)
(exit (if (zero? *failures*) 0 1))
