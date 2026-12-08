#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-guix-tools.scm --- Tests for the five small Guix-target Guile tools
;;;
;;; Covers lib/clean-install.scm, lib/verify-postinstall.scm,
;;; lib/channel-utils.scm, raspberry-pi/postinstall/templates/setup-config.scm
;;; and lib/fix-iso-artifacts.scm (section 9),
;;; which replaced bash scripts of the same names.  Each tool is loaded into
;;; its own module (its main does not run on load) and driven through the
;;; procedure its main calls, with every absolute path under a temporary
;;; root.
;;;
;;; The expected outputs are the bash scripts' own results, captured once on
;;; the same fixtures before the bash was deleted and frozen here as
;;; literals.  Paths in them are written as placeholders (@ROOT@, @HOME@,
;;; @DIR@) and backup timestamps as @TS@.
;;;
;;; Since 2026-12-07 the clean-install literals no longer match the bash:
;;; clean-install also removes /root/recovery-complete-install.sh, the
;;; recovery script's old name, which a session started with an older
;;; bootstrap still has (see lib/clean-install_purpose.txt).  Its banner
;;; line, its removal line and the counts that follow from it are the
;;; port's, not the bash's.
;;;
;;; Offline: no network, no /boot, /mnt, /root, /tmp/channels.scm or
;;; ~/.config/guix.  HOME and PATH are set here; curl and guix are shimmed;
;;; the git repository downloaded from is a local bare repository built here.
;;;
;;; Run: guile --no-auto-compile -s lib/tests/test-guix-tools.scm
;;; Exits 0 if every check passes, 1 otherwise.

(use-modules (ice-9 format)
             (ice-9 ftw)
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
   (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp") "/test-guix-tools-XXXXXX"))))

(define (mkdir-p dir)
  (unless (file-exists? dir)
    (mkdir-p (dirname dir))
    (mkdir dir)))

(define (write-file path content)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (port) (display content port))))

(define (write-executable path content)
  (write-file path content)
  (chmod path #o755))

(define (file-text path) (call-with-input-file path read-string))

(define (delete-tree path)
  (let ((info (false-if-exception (lstat path))))
    (when info
      (if (eq? (stat:type info) 'directory)
          (begin
            (for-each (lambda (n) (delete-tree (string-append path "/" n)))
                      (scandir path (lambda (n) (not (member n '("." ".."))))))
            (rmdir path))
          (delete-file path)))))

(define (command-output . args)
  "Stdout of ARGS (a program and its arguments), and its exit code."
  (let* ((port (apply open-pipe* OPEN_READ args))
         (text (read-string port))
         (status (close-pipe port)))
    (cons text (status:exit-val status))))

(define (fill template . pairs)
  "Replace each placeholder in TEMPLATE: PAIRS is placeholder, value, ..."
  (let loop ((text template) (pairs pairs))
    (if (null? pairs)
        text
        (loop (regexp-substitute/global #f (regexp-quote (car pairs)) text
                                        'pre (cadr pairs) 'post)
              (cddr pairs)))))

(define (with-env bindings thunk)
  "Run THUNK with the environment variables in BINDINGS ((name . value) ...)
set, restoring the old values afterwards."
  (let ((saved (map (lambda (b) (cons (car b) (getenv (car b)))) bindings)))
    (dynamic-wind
      (lambda () (for-each (lambda (b) (setenv (car b) (cdr b))) bindings))
      thunk
      (lambda ()
        (for-each (lambda (s) (if (cdr s) (setenv (car s) (cdr s)) (unsetenv (car s))))
                  saved)))))

(define (with-cwd dir thunk)
  (let ((saved (getcwd)))
    (dynamic-wind (lambda () (chdir dir)) thunk (lambda () (chdir saved)))))

(define (in-git-checkout?)
  (with-cwd repository-root
    (lambda ()
      (false-if-exception
       (equal? (command-output "git" "rev-parse" "--is-inside-work-tree")
               (cons "true\n" 0))))))

;;; ---------------------------------------------------------------------------
;;; Load the four tools, each into its own module
;;; ---------------------------------------------------------------------------

(define (load-tool path)
  "Load PATH into a fresh module and return the module.  The tool's main
guard sees this test as the program, so main does not run."
  (let ((module (make-fresh-user-module)))
    (save-module-excursion
     (lambda ()
       (set-current-module module)
       (load (repo path))))
    module))

(define tool-files
  '("lib/clean-install.scm"
    "lib/verify-postinstall.scm"
    "lib/channel-utils.scm"
    "raspberry-pi/postinstall/templates/setup-config.scm"))

(define clean-install-module (load-tool "lib/clean-install.scm"))
(define verify-postinstall-module (load-tool "lib/verify-postinstall.scm"))
(define channel-utils-module (load-tool "lib/channel-utils.scm"))
(define setup-config-module
  (load-tool "raspberry-pi/postinstall/templates/setup-config.scm"))

(define clean-install (module-ref clean-install-module 'clean-install))
(define verify-postinstall (module-ref verify-postinstall-module 'verify-postinstall))
(define file-sha256 (module-ref verify-postinstall-module 'file-sha256))
(define channel-utils (module-ref channel-utils-module 'channel-utils))
(define setup-config (module-ref setup-config-module 'setup-config))

(define shell-shebang "#!/bin/sh\n")

;;; ---------------------------------------------------------------------------
;;; 1. clean-install
;;; ---------------------------------------------------------------------------

(section "1. clean-install")

(define ci-frozen-remove "=== Guix Installer Cleanup ===

This script will remove all installer artifacts to prepare for a clean reinstall.

Files that will be removed:
  - /mnt/etc/config.scm (generated configuration)
  - /tmp/channels.scm (nonguix channel configuration)
  - /root/bootstrap-installer.sh (downloaded bootstrap script)
  - /root/bootstrap.sh (alternative name, if present)
  - /root/run-remote-steps (compiled installer binary)
  - /root/guix-init-time-machine.sh (helper script)
  - /root/recovery-complete-install (recovery script)
  - /root/recovery-complete-install.sh (recovery script, old name)
  - /tmp/guix-install.log (installation log)

WARNING: This will NOT remove:
  - Partitions or filesystem data
  - /mnt/gnu/store/ (already downloaded packages)
  - /mnt/boot/ files (if any exist)


Starting cleanup...

=== Configuration Files ===
[REMOVED] @ROOT@/mnt/etc/config.scm
[NOT FOUND] @ROOT@/tmp/channels.scm

=== Bootstrap Scripts ===
[REMOVED] @ROOT@/root/bootstrap-installer.sh
[NOT FOUND] @ROOT@/root/bootstrap.sh

=== Compiled Binaries and Helper Scripts ===
[REMOVED] @ROOT@/root/run-remote-steps
[NOT FOUND] @ROOT@/root/guix-init-time-machine.sh
[NOT FOUND] @ROOT@/root/recovery-complete-install
[REMOVED] @ROOT@/root/recovery-complete-install.sh

=== Installation Logs ===
[REMOVED] @ROOT@/tmp/guix-install.log

=== Cleanup Summary ===
Removed: 5 files
Not found: 4 files

Files removed:
  - @ROOT@/mnt/etc/config.scm
  - @ROOT@/root/bootstrap-installer.sh
  - @ROOT@/root/run-remote-steps
  - @ROOT@/root/recovery-complete-install.sh
  - @ROOT@/tmp/guix-install.log

[OK] Cleanup complete!

Next steps:
  1. Download the latest bootstrap installer:
     curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh -o bootstrap-installer.sh

  2. Run the installer with your platform:
     bash bootstrap-installer.sh framework-dual

  3. The installer will download fresh source code and compile a new binary

")
(define ci-frozen-empty "=== Guix Installer Cleanup ===

This script will remove all installer artifacts to prepare for a clean reinstall.

Files that will be removed:
  - /mnt/etc/config.scm (generated configuration)
  - /tmp/channels.scm (nonguix channel configuration)
  - /root/bootstrap-installer.sh (downloaded bootstrap script)
  - /root/bootstrap.sh (alternative name, if present)
  - /root/run-remote-steps (compiled installer binary)
  - /root/guix-init-time-machine.sh (helper script)
  - /root/recovery-complete-install (recovery script)
  - /root/recovery-complete-install.sh (recovery script, old name)
  - /tmp/guix-install.log (installation log)

WARNING: This will NOT remove:
  - Partitions or filesystem data
  - /mnt/gnu/store/ (already downloaded packages)
  - /mnt/boot/ files (if any exist)


Starting cleanup...

=== Configuration Files ===
[NOT FOUND] @ROOT@/mnt/etc/config.scm
[NOT FOUND] @ROOT@/tmp/channels.scm

=== Bootstrap Scripts ===
[NOT FOUND] @ROOT@/root/bootstrap-installer.sh
[NOT FOUND] @ROOT@/root/bootstrap.sh

=== Compiled Binaries and Helper Scripts ===
[NOT FOUND] @ROOT@/root/run-remote-steps
[NOT FOUND] @ROOT@/root/guix-init-time-machine.sh
[NOT FOUND] @ROOT@/root/recovery-complete-install
[NOT FOUND] @ROOT@/root/recovery-complete-install.sh

=== Installation Logs ===
[NOT FOUND] @ROOT@/tmp/guix-install.log

=== Cleanup Summary ===
Removed: 0 files
Not found: 9 files

[OK] Cleanup complete!

Next steps:
  1. Download the latest bootstrap installer:
     curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh -o bootstrap-installer.sh

  2. Run the installer with your platform:
     bash bootstrap-installer.sh framework-dual

  3. The installer will download fresh source code and compile a new binary

")
(define ci-frozen-cancel "=== Guix Installer Cleanup ===

This script will remove all installer artifacts to prepare for a clean reinstall.

Files that will be removed:
  - /mnt/etc/config.scm (generated configuration)
  - /tmp/channels.scm (nonguix channel configuration)
  - /root/bootstrap-installer.sh (downloaded bootstrap script)
  - /root/bootstrap.sh (alternative name, if present)
  - /root/run-remote-steps (compiled installer binary)
  - /root/guix-init-time-machine.sh (helper script)
  - /root/recovery-complete-install (recovery script)
  - /root/recovery-complete-install.sh (recovery script, old name)
  - /tmp/guix-install.log (installation log)

WARNING: This will NOT remove:
  - Partitions or filesystem data
  - /mnt/gnu/store/ (already downloaded packages)
  - /mnt/boot/ files (if any exist)


Cleanup cancelled.
")
(define ci-frozen-eof "=== Guix Installer Cleanup ===

This script will remove all installer artifacts to prepare for a clean reinstall.

Files that will be removed:
  - /mnt/etc/config.scm (generated configuration)
  - /tmp/channels.scm (nonguix channel configuration)
  - /root/bootstrap-installer.sh (downloaded bootstrap script)
  - /root/bootstrap.sh (alternative name, if present)
  - /root/run-remote-steps (compiled installer binary)
  - /root/guix-init-time-machine.sh (helper script)
  - /root/recovery-complete-install (recovery script)
  - /root/recovery-complete-install.sh (recovery script, old name)
  - /tmp/guix-install.log (installation log)

WARNING: This will NOT remove:
  - Partitions or filesystem data
  - /mnt/gnu/store/ (already downloaded packages)
  - /mnt/boot/ files (if any exist)

")

(let* ((root (make-temp-dir))
       (present '("/mnt/etc/config.scm" "/root/bootstrap-installer.sh"
                  "/root/run-remote-steps" "/root/recovery-complete-install.sh"
                  "/tmp/guix-install.log"))
       (absent '("/tmp/channels.scm" "/root/bootstrap.sh"
                 "/root/guix-init-time-machine.sh"
                 "/root/recovery-complete-install"))
       (keep (string-append root "/root/keep.txt")))
  (for-each (lambda (p) (write-file (string-append root p) "x\n")) present)
  (write-file keep "keep\n")
  (define (run answer)
    (quietly (lambda () (clean-install #:root root
                                       #:input (open-input-string answer)))))

  (let ((result (run "n\n")))
    (check-equal "answer n: exit status" (car result) 0)
    (check-equal "answer n: output equals the bash" (cdr result) ci-frozen-cancel)
    (check "answer n: nothing removed"
           (every (lambda (p) (file-exists? (string-append root p))) present)))

  (let ((result (run "")))
    (check-equal "no answer (end of input): exit status 1, as read under set -e"
                 (car result) 1)
    (check-equal "no answer: output equals the bash" (cdr result) ci-frozen-eof))

  (let ((result (run "y\n")))
    (check-equal "answer y: exit status" (car result) 0)
    (check-equal "answer y: output equals the bash"
                 (cdr result) (fill ci-frozen-remove "@ROOT@" root))
    (check "answer y: the listed files present are removed"
           (not (any (lambda (p) (file-exists? (string-append root p))) present)))
    (check "answer y: a file not on the list is left" (file-exists? keep))
    (check "answer y: the old recovery script name, /root/recovery-complete-install.sh, is removed"
           (not (file-exists? (string-append root "/root/recovery-complete-install.sh")))))

  (let ((result (run "YES\n")))
    (check-equal "second run (YES): exit status" (car result) 0)
    (check-equal "second run: every file NOT FOUND, summary 0/9"
                 (cdr result) (fill ci-frozen-empty "@ROOT@" root))
    (check "second run: the unlisted file is still there" (file-exists? keep))
    (check "no file was created for the absent names"
           (not (any (lambda (p) (file-exists? (string-append root p))) absent))))
  (delete-tree root))

;;; ---------------------------------------------------------------------------
;;; 2. verify-postinstall
;;; ---------------------------------------------------------------------------

(section "2. verify-postinstall")

(define vp-frozen-manifest "# Source Manifest

## Guile Library Scripts

78d1950be584881175681b583396a3edf33164a75fe06c6528fb480375ce17de  lib/guile-config-helper.scm

## Post-Install Customization Scripts

65169977ebae4f190a36608bf2aa912cf40d9b7ce9c9142ae917a66ad6aa214b  framework/postinstall/customize.scm
a24a34e0d7e1b9c1d6aef3b9ded02e948e16ee7a5014afa6ff4ce13407ba48be  raspberry-pi/postinstall/customize.scm
")
(define vp-frozen-match "=== Postinstall Script Verification ===

Downloading manifest...
Manifest downloaded successfully

Verifying Guile library scripts...
  \u2713 lib/guile-config-helper.scm

Verifying postinstall customize scripts...
  \u2713 framework/postinstall/customize.scm
  \u2298 framework-dual/postinstall/customize.scm (not in manifest, skipping)
  \u2713 raspberry-pi/postinstall/customize.scm

=== Verification Complete ===

If all files show \u2713, your postinstall scripts are verified.
If any show \u2717, re-download those files or check for updates.
")
(define vp-frozen-missing "=== Postinstall Script Verification ===

Downloading manifest...
Manifest downloaded successfully

Verifying Guile library scripts...
  \u2298 lib/guile-config-helper.scm (not found, skipping)

Verifying postinstall customize scripts...
  \u2713 framework/postinstall/customize.scm
  \u2298 framework-dual/postinstall/customize.scm (not in manifest, skipping)
  \u2713 raspberry-pi/postinstall/customize.scm

=== Verification Complete ===

If all files show \u2713, your postinstall scripts are verified.
If any show \u2717, re-download those files or check for updates.
")
(define vp-frozen-mismatch "=== Postinstall Script Verification ===

Downloading manifest...
Manifest downloaded successfully

Verifying Guile library scripts...
  \u2713 lib/guile-config-helper.scm

Verifying postinstall customize scripts...
  \u2717 framework/postinstall/customize.scm (checksum mismatch!)
    Expected: 65169977ebae4f190a36608bf2aa912cf40d9b7ce9c9142ae917a66ad6aa214b
    Got:      ba4540860400c4cbcc56587d10eaaef5795bdccbfde08cd987401a9063261210
")
(define vp-frozen-curl-fails "=== Postinstall Script Verification ===

Downloading manifest...
Error: Failed to download manifest from GitHub
")

(let* ((dir (make-temp-dir))
       (tree (string-append dir "/tree"))
       (manifest (string-append dir "/manifest.txt"))
       (good-bin (string-append dir "/bin-good"))
       (bad-bin (string-append dir "/bin-bad"))
       (helper (string-append tree "/lib/guile-config-helper.scm"))
       (framework-menu (string-append tree "/framework/postinstall/customize.scm")))
  (write-file helper "(define helper 1)\n")
  (write-file framework-menu ";; framework menu\n")
  (write-file (string-append tree "/framework-dual/postinstall/customize.scm")
              ";; framework-dual menu\n")
  (write-file (string-append tree "/raspberry-pi/postinstall/customize.scm")
              ";; raspberry-pi menu\n")
  (write-file manifest vp-frozen-manifest)
  (write-executable (string-append good-bin "/curl")
                    (string-append shell-shebang "cat '" manifest "'\n"))
  (write-executable (string-append bad-bin "/curl")
                    (string-append shell-shebang
                                   "echo 'curl: (22) fixture failure' >&2\nexit 22\n"))
  (define (run bin)
    (with-env `(("PATH" . ,(string-append bin ":" (getenv "PATH"))))
      (lambda () (with-cwd tree (lambda () (quietly verify-postinstall))))))

  (let ((result (run good-bin)))
    (check-equal "(a) all hashes match: exit status" (car result) 0)
    (check-equal "(a) all hashes match: output equals the bash"
                 (cdr result) vp-frozen-match))

  (rename-file helper (string-append dir "/helper.bak"))
  (let ((result (run good-bin)))
    (check-equal "(a') a listed file missing: exit status" (car result) 0)
    (check-equal "(a') a listed file missing: output equals the bash"
                 (cdr result) vp-frozen-missing))
  (rename-file (string-append dir "/helper.bak") helper)

  (write-file framework-menu ";; altered\n")
  (let ((result (run good-bin)))
    (check-equal "(b) one file altered: exit status 1" (car result) 1)
    (check-equal "(b) one file altered: stops at the first mismatch, as the bash"
                 (cdr result) vp-frozen-mismatch))
  (write-file framework-menu ";; framework menu\n")

  (let ((result (run bad-bin)))
    (check-equal "(c) curl fails: exit status 1" (car result) 1)
    (check-equal "(c) curl fails: the bash error line"
                 (cdr result) vp-frozen-curl-fails))

  (let ((frozen-hash
         "65169977ebae4f190a36608bf2aa912cf40d9b7ce9c9142ae917a66ad6aa214b")
        (sha256sum-hash
         (car (string-split (car (command-output "sha256sum" framework-menu))
                            #\space))))
    (check-equal "(d) the hash procedure equals sha256sum"
                 (file-sha256 framework-menu) sha256sum-hash)
    (check-equal "(d) ... and the hash the bash's manifest recorded"
                 (file-sha256 framework-menu) frozen-hash))
  (delete-tree dir))

;;; ---------------------------------------------------------------------------
;;; 3. channel-utils
;;; ---------------------------------------------------------------------------

(section "3. channel-utils")

(define cu-frozen-setup-default "
=== Setting up Default Channels ===
\x1b[0;32m[OK]\x1b[0m Default channels configured (nonguix + official)
\x1b[0;34m[INFO]\x1b[0m Channels file: @HOME@/.config/guix/channels.scm
")
(define cu-frozen-setup-default-file "(cons* (channel
        (name 'nonguix)
        (url \"https://gitlab.com/nonguix/nonguix\")
        (branch \"master\")
        (introduction
         (make-channel-introduction
          \"897c1a470da759236cc11798f4e0a5f7d4d59fbc\"
          (openpgp-fingerprint
           \"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5\"))))
       %default-channels)
")
(define cu-frozen-status-none "
=== Channel Status ===
\x1b[1;33m[WARN]\x1b[0m No channels.scm found - using default channels only
Location: @HOME@/.config/guix/channels.scm
")
(define cu-frozen-status-file "
=== Channel Status ===
Channels file: @HOME@/.config/guix/channels.scm

Current channel configuration:
(cons* (channel
        (name 'nonguix)
        (url \"https://gitlab.com/nonguix/nonguix\")
        (branch \"master\")
        (introduction
         (make-channel-introduction
          \"897c1a470da759236cc11798f4e0a5f7d4d59fbc\"
          (openpgp-fingerprint
           \"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5\"))))
       %default-channels)

")
(define cu-frozen-download-branch-path "
=== Downloading Channels from Repository ===
Repository: file://@DIR@/bare.git
Branch: cfg
Path: config/

\x1b[0;34m[INFO]\x1b[0m Cloning channel repository...
\x1b[0;32m[OK]\x1b[0m Channels configured from: file://@DIR@/bare.git
\x1b[0;34m[INFO]\x1b[0m Channels file: @HOME@/.config/guix/channels.scm

Channel configuration:
;; cfg branch
(list (channel (name (quote extra)) (url \"file:///fixture/extra\")))
")
(define cu-frozen-download-branch-path-file ";; cfg branch
(list (channel (name (quote extra)) (url \"file:///fixture/extra\")))
")
(define cu-frozen-download-default "
=== Downloading Channels from Repository ===
Repository: file://@DIR@/bare.git
Branch: main
Path: channels/

\x1b[0;34m[INFO]\x1b[0m Cloning channel repository...
\x1b[0;32m[OK]\x1b[0m Channels configured from: file://@DIR@/bare.git
\x1b[0;34m[INFO]\x1b[0m Channels file: @HOME@/.config/guix/channels.scm

Channel configuration:
;; root-level
(list)
")
(define cu-frozen-download-default-file ";; root-level
(list)
")
(define cu-frozen-download-bad-url "
=== Downloading Channels from Repository ===
Repository: file://@DIR@/nonexistent.git
Branch: main
Path: channels/

\x1b[0;34m[INFO]\x1b[0m Cloning channel repository...
\x1b[0;31m[ERROR]\x1b[0m Failed to clone repository: file://@DIR@/nonexistent.git
")
(define cu-frozen-download-no-url "\x1b[0;31m[ERROR]\x1b[0m Usage: channel-utils.sh download <repo-url> [branch] [path]
")
(define cu-frozen-validate-none "
=== Validating Channel Configuration ===
\x1b[1;33m[WARN]\x1b[0m No channels.scm found - will use default channels
")
(define cu-frozen-validate-ok "
=== Validating Channel Configuration ===
\x1b[0;34m[INFO]\x1b[0m Checking channels file: @HOME@/.config/guix/channels.scm

Channel configuration:
(cons* (channel
        (name 'nonguix)
        (url \"https://gitlab.com/nonguix/nonguix\")
        (branch \"master\")
        (introduction
         (make-channel-introduction
          \"897c1a470da759236cc11798f4e0a5f7d4d59fbc\"
          (openpgp-fingerprint
           \"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5\"))))
       %default-channels)

\x1b[0;34m[INFO]\x1b[0m Validating channel configuration...
\x1b[0;32m[OK]\x1b[0m Channel configuration is valid
")
(define cu-frozen-validate-fails "
=== Validating Channel Configuration ===
\x1b[0;34m[INFO]\x1b[0m Checking channels file: @HOME@/.config/guix/channels.scm

Channel configuration:
(cons* (channel
        (name 'nonguix)
        (url \"https://gitlab.com/nonguix/nonguix\")
        (branch \"master\")
        (introduction
         (make-channel-introduction
          \"897c1a470da759236cc11798f4e0a5f7d4d59fbc\"
          (openpgp-fingerprint
           \"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5\"))))
       %default-channels)

\x1b[0;34m[INFO]\x1b[0m Validating channel configuration...
\x1b[1;33m[WARN]\x1b[0m Channel validation failed - this is expected on ISO
\x1b[0;34m[INFO]\x1b[0m Channels will be validated during system init
")
(define cu-frozen-interactive-1 "
=== Interactive Channel Configuration ===

1) Use default channels (nonguix + official)
2) Download channels from your Git repository
3) Skip channel configuration


=== Setting up Default Channels ===
\x1b[0;32m[OK]\x1b[0m Default channels configured (nonguix + official)
\x1b[0;34m[INFO]\x1b[0m Channels file: @HOME@/.config/guix/channels.scm
")
(define cu-frozen-interactive-3 "
=== Interactive Channel Configuration ===

1) Use default channels (nonguix + official)
2) Download channels from your Git repository
3) Skip channel configuration

\x1b[0;34m[INFO]\x1b[0m Skipping channel configuration
")
(define cu-frozen-interactive-9 "
=== Interactive Channel Configuration ===

1) Use default channels (nonguix + official)
2) Download channels from your Git repository
3) Skip channel configuration

\x1b[0;31m[ERROR]\x1b[0m Invalid choice
")
(define cu-frozen-interactive-eof "
=== Interactive Channel Configuration ===

1) Use default channels (nonguix + official)
2) Download channels from your Git repository
3) Skip channel configuration

")
(define cu-frozen-help-no-argument "Guix Channel Management Utilities

Usage: channel-utils.sh <command> [args...]

Commands:
  status          Show current channel status
  setup-default   Set up default channels (nonguix + official)
  download <url> [branch] [path]  Download channels from Git repository
  validate        Validate current channel configuration
  interactive     Interactive channel setup
  help            Show this help message

Examples:
  channel-utils.sh status
  channel-utils.sh setup-default
  channel-utils.sh download https://github.com/user/channels main config/
  channel-utils.sh interactive
")
(define cu-frozen-help-unknown "Guix Channel Management Utilities

Usage: channel-utils.sh <command> [args...]

Commands:
  status          Show current channel status
  setup-default   Set up default channels (nonguix + official)
  download <url> [branch] [path]  Download channels from Git repository
  validate        Validate current channel configuration
  interactive     Interactive channel setup
  help            Show this help message

Examples:
  channel-utils.sh status
  channel-utils.sh setup-default
  channel-utils.sh download https://github.com/user/channels main config/
  channel-utils.sh interactive
")

(let* ((dir (make-temp-dir))
       (root (string-append dir "/root"))
       (home (string-append dir "/home"))
       (channels (string-append home "/.config/guix/channels.scm"))
       (work (string-append dir "/work"))
       (bare (string-append dir "/bare.git"))
       (guix-ok (string-append dir "/guix-ok"))
       (guix-fails (string-append dir "/guix-fails")))
  (mkdir-p (string-append root "/tmp"))
  (write-executable (string-append guix-ok "/guix")
                    (string-append shell-shebang
                                   "echo 'guix describe output'\necho noise >&2\nexit 0\n"))
  (write-executable (string-append guix-fails "/guix")
                    (string-append shell-shebang "echo 'guix: error' >&2\nexit 1\n"))

  ;; The repository downloaded from: main has channels.scm at the top and a
  ;; config/channels.scm; branch cfg changes config/channels.scm.
  (define (git . args)
    (apply system* "git" "-C" work "-c" "user.name=test" "-c" "user.email=test@example"
           args))
  (mkdir-p work)
  (system* "git" "init" "-q" "-b" "main" work)
  (write-file (string-append work "/config/channels.scm")
              "(list (channel (name (quote guix)) (url \"file:///fixture/guix\")))\n")
  (write-file (string-append work "/channels.scm") ";; root-level\n(list)\n")
  (git "add" "-A")
  (git "commit" "-qm" "one")
  (git "checkout" "-qb" "cfg")
  (write-file (string-append work "/config/channels.scm")
              ";; cfg branch\n(list (channel (name (quote extra)) (url \"file:///fixture/extra\")))\n")
  (git "commit" "-qam" "two")
  (git "checkout" "-q" "main")
  (system* "git" "clone" "-q" "--bare" work bare)

  (define (fresh-home)
    (when (file-exists? home) (delete-tree home))
    (mkdir-p home))
  (define* (run args #:key (input "") (path #f))
    (with-env `(("HOME" . ,home)
                ("PATH" . ,(if path
                               (string-append path ":" (getenv "PATH"))
                               (getenv "PATH"))))
      (lambda ()
        (quietly (lambda ()
                   (channel-utils "channel-utils.sh" args #:root root
                                  #:input (open-input-string input)))))))
  (define (expect frozen) (fill frozen "@HOME@" home "@DIR@" dir))

  ;; (a) setup-default
  (fresh-home)
  (let ((result (run '("setup-default"))))
    (check-equal "(a) setup-default: exit status" (car result) 0)
    (check-equal "(a) setup-default: output equals the bash"
                 (cdr result) (expect cu-frozen-setup-default))
    (check-equal "(a) channels.scm byte-identical to the bash's"
                 (file-text channels) cu-frozen-setup-default-file)
    (check "(a) channels.scm reads as exactly one datum"
           (call-with-input-file channels
             (lambda (port)
               (let* ((datum (read port)) (next (read port)))
                 (and (pair? datum) (eof-object? next)))))))

  ;; (b) status, with a channels.scm (still there from (a)) and without
  (let ((result (run '("status"))))
    (check-equal "(b) status with channels.scm: output equals the bash"
                 (cdr result) (expect cu-frozen-status-file))
    (check-equal "(b) status with channels.scm: exit status" (car result) 0))
  (fresh-home)
  (let ((result (run '("status"))))
    (check-equal "(b) status without channels.scm: output equals the bash"
                 (cdr result) (expect cu-frozen-status-none))
    (check-equal "(b) status without channels.scm: exit status" (car result) 0))

  ;; (c) download from the local bare repository
  (let ((url (string-append "file://" bare)))
    (fresh-home)
    (let ((result (run (list "download" url "cfg" "config/"))))
      (check-equal "(c) download branch cfg, path config/: exit status" (car result) 0)
      (check-equal "(c) download branch cfg, path config/: output equals the bash"
                   (cdr result) (expect cu-frozen-download-branch-path))
      (check-equal "(c) ... the file written equals the bash's"
                   (file-text channels) cu-frozen-download-branch-path-file))
    (fresh-home)
    (let ((result (run (list "download" url))))
      (check-equal "(c) download, defaults (falls back to ./channels.scm): exit status"
                   (car result) 0)
      (check-equal "(c) download, defaults: output equals the bash"
                   (cdr result) (expect cu-frozen-download-default))
      (check-equal "(c) ... the file written equals the bash's"
                   (file-text channels) cu-frozen-download-default-file))
    (fresh-home)
    (let ((result (run (list "download" (string-append "file://" dir "/nonexistent.git")))))
      (check-equal "(c) bad URL: exit status 1" (car result) 1)
      (check-equal "(c) bad URL: output equals the bash"
                   (cdr result) (expect cu-frozen-download-bad-url))
      (check "(c) bad URL: no channels.scm written" (not (file-exists? channels))))
    (let ((result (run '("download"))))
      (check-equal "(c) download without a URL: exit status 1" (car result) 1)
      (check-equal "(c) download without a URL: output equals the bash"
                   (cdr result) cu-frozen-download-no-url))
    (check-equal "(c) the temporary clones under ROOT/tmp are removed"
                 (scandir (string-append root "/tmp")
                          (lambda (n) (not (member n '("." "..")))))
                 '()))

  ;; (d) validate
  (fresh-home)
  (let ((result (run '("validate"))))
    (check-equal "(d) validate without channels.scm: exit status" (car result) 0)
    (check-equal "(d) validate without channels.scm: output equals the bash"
                 (cdr result) (expect cu-frozen-validate-none)))
  (write-file channels cu-frozen-setup-default-file)
  (let ((result (run '("validate") #:path guix-ok)))
    (check-equal "(d) validate, guix succeeds: exit status" (car result) 0)
    (check-equal "(d) validate, guix succeeds: output equals the bash"
                 (cdr result) (expect cu-frozen-validate-ok)))
  (let ((result (run '("validate") #:path guix-fails)))
    (check-equal "(d) validate, guix fails: exit status" (car result) 0)
    (check-equal "(d) validate, guix fails: output equals the bash"
                 (cdr result) (expect cu-frozen-validate-fails)))

  ;; (e) interactive
  (fresh-home)
  (let ((result (run '("interactive") #:input "1\n")))
    (check-equal "(e) interactive, option 1: exit status" (car result) 0)
    (check-equal "(e) interactive, option 1: output equals the bash"
                 (cdr result) (expect cu-frozen-interactive-1))
    (check-equal "(e) interactive, option 1: writes the setup-default file"
                 (file-text channels) cu-frozen-setup-default-file))
  (let ((result (run '("interactive") #:input "3\n")))
    (check-equal "(e) interactive, option 3: exit status" (car result) 0)
    (check-equal "(e) interactive, option 3: output equals the bash"
                 (cdr result) cu-frozen-interactive-3))
  (let ((result (run '("interactive") #:input "9\n")))
    (check-equal "(e) interactive, invalid option: exit status 1" (car result) 1)
    (check-equal "(e) interactive, invalid option: output equals the bash"
                 (cdr result) cu-frozen-interactive-9))
  (let ((result (run '("interactive") #:input "")))
    (check-equal "(e) interactive, end of input: exit status 1" (car result) 1)
    (check-equal "(e) interactive, end of input: output equals the bash"
                 (cdr result) cu-frozen-interactive-eof))

  ;; (f) no argument, unknown subcommand
  (let ((result (run '())))
    (check-equal "(f) no argument: exit status 0" (car result) 0)
    (check-equal "(f) no argument: help equals the bash"
                 (cdr result) cu-frozen-help-no-argument))
  (let ((result (run '("bogus"))))
    (check-equal "(f) unknown subcommand: exit status 0" (car result) 0)
    (check-equal "(f) unknown subcommand: help equals the bash"
                 (cdr result) cu-frozen-help-unknown))
  (delete-tree dir))

;;; ---------------------------------------------------------------------------
;;; 4. setup-config
;;; ---------------------------------------------------------------------------

(section "4. setup-config")

(define sc-frozen-auto3 "\x1b[0;34m[INFO]\x1b[0m No model specified, attempting to auto-detect...
\x1b[0;34m[INFO]\x1b[0m Detected Raspberry Pi model: PI3
\x1b[0;34m[INFO]\x1b[0m Backing up existing config.txt to @ROOT@/boot/config.txt.backup.@TS@
\x1b[0;34m[INFO]\x1b[0m Copying config for Raspberry Pi PI3...
\x1b[0;32m[SUCCESS]\x1b[0m Config.txt updated for Raspberry Pi PI3
\x1b[0;34m[INFO]\x1b[0m You may need to reboot for changes to take effect
")
(define sc-frozen-auto4 "\x1b[0;34m[INFO]\x1b[0m No model specified, attempting to auto-detect...
\x1b[0;34m[INFO]\x1b[0m Detected Raspberry Pi model: PI4
\x1b[0;34m[INFO]\x1b[0m Backing up existing config.txt to @ROOT@/boot/config.txt.backup.@TS@
\x1b[0;34m[INFO]\x1b[0m Copying config for Raspberry Pi PI4...
\x1b[0;32m[SUCCESS]\x1b[0m Config.txt updated for Raspberry Pi PI4
\x1b[0;34m[INFO]\x1b[0m You may need to reboot for changes to take effect
")
(define sc-frozen-auto5 "\x1b[0;34m[INFO]\x1b[0m No model specified, attempting to auto-detect...
\x1b[0;34m[INFO]\x1b[0m Detected Raspberry Pi model: PI5
\x1b[0;34m[INFO]\x1b[0m Backing up existing config.txt to @ROOT@/boot/config.txt.backup.@TS@
\x1b[0;34m[INFO]\x1b[0m Copying config for Raspberry Pi PI5...
\x1b[0;32m[SUCCESS]\x1b[0m Config.txt updated for Raspberry Pi PI5
\x1b[0;34m[INFO]\x1b[0m You may need to reboot for changes to take effect
")
(define sc-frozen-explicit-pi4 "\x1b[0;34m[INFO]\x1b[0m Backing up existing config.txt to @ROOT@/boot/config.txt.backup.@TS@
\x1b[0;34m[INFO]\x1b[0m Copying config for Raspberry Pi PI4...
\x1b[0;32m[SUCCESS]\x1b[0m Config.txt updated for Raspberry Pi PI4
\x1b[0;34m[INFO]\x1b[0m You may need to reboot for changes to take effect
")
(define sc-frozen-invalid "\x1b[0;31m[ERROR]\x1b[0m Invalid model: pi7
Usage: setup-config.sh [pi3|pi4|pi5]

This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
  setup-config.sh pi4    # Setup for Raspberry Pi 4
  setup-config.sh pi5    # Setup for Raspberry Pi 5
")
(define sc-frozen-unknown "\x1b[0;34m[INFO]\x1b[0m No model specified, attempting to auto-detect...
\x1b[1;33m[WARNING]\x1b[0m Could not auto-detect Raspberry Pi model

Usage: setup-config.sh [pi3|pi4|pi5]

This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
  setup-config.sh pi4    # Setup for Raspberry Pi 4
  setup-config.sh pi5    # Setup for Raspberry Pi 5
")
(define sc-frozen-no-model-file "\x1b[0;34m[INFO]\x1b[0m No model specified, attempting to auto-detect...
\x1b[1;33m[WARNING]\x1b[0m Could not auto-detect Raspberry Pi model

Usage: setup-config.sh [pi3|pi4|pi5]

This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
  setup-config.sh pi4    # Setup for Raspberry Pi 4
  setup-config.sh pi5    # Setup for Raspberry Pi 5
")
(define sc-frozen-too-many "\x1b[0;31m[ERROR]\x1b[0m Too many arguments
Usage: setup-config.sh [pi3|pi4|pi5]

This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
  setup-config.sh pi4    # Setup for Raspberry Pi 4
  setup-config.sh pi5    # Setup for Raspberry Pi 5
")
(define sc-frozen-help "Usage: setup-config.sh [pi3|pi4|pi5]

This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
  setup-config.sh pi4    # Setup for Raspberry Pi 4
  setup-config.sh pi5    # Setup for Raspberry Pi 5
")
(define sc-frozen-no-boot "\x1b[0;31m[ERROR]\x1b[0m Boot directory not found. Are you running this on a Raspberry Pi?
")
(define sc-frozen-no-backup "\x1b[0;34m[INFO]\x1b[0m Copying config for Raspberry Pi PI5...
\x1b[0;32m[SUCCESS]\x1b[0m Config.txt updated for Raspberry Pi PI5
\x1b[0;34m[INFO]\x1b[0m You may need to reboot for changes to take effect
")

(define templates-dir (repo "raspberry-pi/postinstall/templates"))
(define timestamp-rx "[0-9]{8}_[0-9]{6}")

(let* ((root (make-temp-dir))
       (boot (string-append root "/boot"))
       (config (string-append boot "/config.txt"))
       (model-file (string-append root "/proc/device-tree/model")))
  (define (fresh-root model)
    (delete-tree root)
    (mkdir-p boot)
    (mkdir-p (dirname model-file))
    (write-file config "old config\n")
    (when model (write-file model-file model)))
  (define (run . args)
    (let ((result (quietly (lambda ()
                             (setup-config "setup-config.sh" args #:root root
                                           #:script-dir templates-dir)))))
      (cons (car result)
            (regexp-substitute/global #f timestamp-rx (cdr result) 'pre "@TS@" 'post))))
  (define (expect frozen) (fill frozen "@ROOT@" root))
  (define (backups)
    (filter (lambda (n) (string-match (string-append "^config\\.txt\\.backup\\."
                                                     timestamp-rx "$")
                                      n))
            (or (scandir boot) '())))

  (for-each
   (lambda (n frozen)
     (let ((label (format #f "auto-detect Raspberry Pi ~a" n)))
       (fresh-root (format #f "Raspberry Pi ~a Model B Rev 1.2\x00" n))
       (let ((result (run)))
         (check-equal (string-append label ": exit status") (car result) 0)
         (check-equal (string-append label ": output equals the bash")
                      (cdr result) (expect frozen))
         (check-equal (string-append label ": the old config.txt is backed up")
                      (map (lambda (b) (file-text (string-append boot "/" b))) (backups))
                      '("old config\n"))
         (check-equal (string-append label ": config.txt equals the template")
                      (file-text config)
                      (file-text (format #f "~a/config-pi~a.txt" templates-dir n))))))
   '(3 4 5)
   (list sc-frozen-auto3 sc-frozen-auto4 sc-frozen-auto5))

  (fresh-root #f)
  (let ((result (run "pi4")))
    (check-equal "explicit pi4: exit status" (car result) 0)
    (check-equal "explicit pi4: output equals the bash"
                 (cdr result) (expect sc-frozen-explicit-pi4))
    (check-equal "explicit pi4: config.txt equals the template"
                 (file-text config) (file-text (string-append templates-dir "/config-pi4.txt"))))

  (for-each
   (lambda (label model args status frozen)
     (fresh-root model)
     (let ((result (apply run args)))
       (check-equal (string-append label ": exit status") (car result) status)
       (check-equal (string-append label ": output equals the bash")
                    (cdr result) (expect frozen))
       (check-equal (string-append label ": config.txt untouched")
                    (file-text config) "old config\n")))
   '("invalid model pi7" "unknown detected model" "no model file"
     "too many arguments" "--help")
   (list #f "Banana Pi M5\x00" #f #f #f)
   '(("pi7") () () ("pi4" "pi5") ("--help"))
   '(1 1 1 1 0)
   (list sc-frozen-invalid sc-frozen-unknown sc-frozen-no-model-file
         sc-frozen-too-many sc-frozen-help))

  (fresh-root #f)
  (delete-tree boot)
  (let ((result (run "pi3")))
    (check-equal "no /boot: exit status 1" (car result) 1)
    (check-equal "no /boot: output equals the bash" (cdr result) (expect sc-frozen-no-boot)))

  (fresh-root #f)
  (delete-file config)
  (let ((result (run "pi5")))
    (check-equal "no existing config.txt: exit status" (car result) 0)
    (check-equal "no existing config.txt: output equals the bash (no backup line)"
                 (cdr result) (expect sc-frozen-no-backup))
    (check-equal "no existing config.txt: no backup made" (backups) '()))
  (delete-tree root))

;;; ---------------------------------------------------------------------------
;;; 5. Shebang and mode
;;; ---------------------------------------------------------------------------

(section "5. Shebang and mode")

(define (first-lines path n)
  (call-with-input-file path
    (lambda (port) (map (lambda (_) (read-line port)) (iota n)))))

(let ((want (first-lines (repo "framework/postinstall/customize.scm") 3))
      (git? (in-git-checkout?)))
  (for-each
   (lambda (file)
     (check-equal (string-append file ": first three lines equal customize.scm's")
                  (first-lines (repo file) 3) want)
     (if git?
         (let ((entry (with-cwd repository-root
                        (lambda () (car (command-output "git" "ls-files" "-s" file))))))
           (check (string-append file ": git mode 100755")
                  (string-prefix? "100755 " entry)
                  (format #f "git ls-files -s: ~s" entry)))
         (format #t "  [SKIP] ~a: git mode (not in a git checkout)\n" file)))
   (append tool-files '("lib/fix-iso-artifacts.scm"))))

;;; ---------------------------------------------------------------------------
;;; 6. No bash left
;;; ---------------------------------------------------------------------------

(section "6. No bash left")

;;; Ways a Guile file could hand work to a shell: running bash or sh by
;;; name, `sh -c', `system' with a command string, or the popen procedures
;;; that go through /bin/sh (open-pipe, open-input-pipe, open-output-pipe).
(define shell-call-patterns
  '("\"bash\"" "\"sh\"" "\"-c\"" "sh -c" "\\(system \"" "\\(system [a-z]"
    "\\(open-pipe " "open-input-pipe" "open-output-pipe" "/bin/sh"))

(for-each
 (lambda (file)
   (let* ((text (file-text (repo file)))
          (hits (filter (lambda (rx) (string-match rx text)) shell-call-patterns)))
     (check (string-append file ": no call to bash, sh -c or system with a shell string")
            (null? hits)
            (format #f "matched ~s" hits))))
 (append tool-files '("lib/fix-iso-artifacts.scm")))

(if (in-git-checkout?)
    (check-equal "git ls-files lists none of the deleted bash files"
                 (with-cwd repository-root
                   (lambda ()
                     (command-output "git" "ls-files" "lib/clean-install.sh"
                                     "lib/verify-postinstall.sh" "lib/channel-utils.sh"
                                     "raspberry-pi/postinstall/templates/*.sh"
                                     "lib/fix-iso-artifacts.sh")))
                 (cons "" 0))
    (display "  [SKIP] git ls-files check (not in a git checkout)\n"))

;;; ---------------------------------------------------------------------------
;;; 7. Manifest coverage
;;; ---------------------------------------------------------------------------

(section "7. Manifest coverage")

(define (tree-files)
  "Files of the working tree: from git (tracked plus untracked, not ignored)
when in a checkout, otherwise everything outside .git and .claude."
  (if (in-git-checkout?)
      (with-cwd repository-root
        (lambda ()
          (filter (lambda (f) (and (not (string-null? f))
                                   (file-exists? (repo f))))
                  (string-split
                   (car (command-output "git" "ls-files" "--cached" "--others"
                                        "--exclude-standard"))
                   #\newline))))
      (let ((prefix (+ 1 (string-length repository-root))))
        (file-system-fold
         (lambda (path stat result)
           (not (member (basename path) '(".git" ".claude"))))
         (lambda (path stat result) (cons (substring path prefix) result))
         (lambda (path stat result) result)
         (lambda (path stat result) result)
         (lambda (path stat result) result)
         (lambda (path stat errno result) result)
         '()
         repository-root))))

(let ((copy (make-temp-dir)))
  (for-each (lambda (f)
              (let ((to (string-append copy "/" f))
                    (info (lstat (repo f))))
                (when (eq? (stat:type info) 'regular)
                  (mkdir-p (dirname to))
                  (copy-file (repo f) to)
                  (chmod to (stat:perms info)))))
            (tree-files))
  (let* ((run (with-cwd copy (lambda () (command-output "./update-manifest.sh"))))
         (manifest (file-text (string-append copy "/SOURCE_MANIFEST.txt")))
         (listed? (lambda (f) (string-match (string-append "  " (regexp-quote f) "\n")
                                            manifest))))
    (check-equal "update-manifest.sh exits 0 in a copy of the tree" (cdr run) 0)
    (check "the manifest lists lib/clean-install.scm"
           (listed? "lib/clean-install.scm"))
    (check "the manifest does not list lib/clean-install.sh"
           (not (listed? "lib/clean-install.sh")))
    (check "the manifest lists lib/fix-iso-artifacts.scm"
           (listed? "lib/fix-iso-artifacts.scm"))
    (check "the manifest does not list lib/fix-iso-artifacts.sh"
           (not (listed? "lib/fix-iso-artifacts.sh"))))
  (delete-tree copy))

;;; ---------------------------------------------------------------------------
;;; 8. Bootstrap delivery
;;; ---------------------------------------------------------------------------

(section "8. Bootstrap delivery")

;;; The delivery list lives in lib/bootstrap-installer.scm as
;;; (define critical-scripts '(...)); lib/bootstrap-installer.sh only forwards
;;; to it.  Read as data, not loaded, so nothing in the file runs.
(let* ((block (call-with-input-file (repo "lib/bootstrap-installer.scm")
                (lambda (port)
                  (let loop ()
                    (let ((form (read port)))
                      (cond
                       ((eof-object? form) #f)
                       ((and (pair? form) (eq? (car form) 'define)
                             (pair? (cdr form)) (eq? (cadr form) 'critical-scripts))
                        form)
                       (else (loop))))))))
       (value (and block (pair? (cddr block)) (caddr block)))
       (entries (if (and (pair? value) (eq? (car value) 'quote)
                         (pair? (cdr value)) (list? (cadr value)))
                    (cadr value)
                    '())))
  (check "CRITICAL_SCRIPTS is found" block)
  (check "CRITICAL_SCRIPTS names lib/clean-install.scm"
         (member "lib/clean-install.scm" entries) (format #f "entries: ~s" entries))
  (check "CRITICAL_SCRIPTS no longer names lib/clean-install.sh"
         (not (member "lib/clean-install.sh" entries)))
  (check "CRITICAL_SCRIPTS no longer names lib/recovery-complete-install.sh"
         (not (member "lib/recovery-complete-install.sh" entries)))
  (for-each (lambda (entry)
              (check (string-append "CRITICAL_SCRIPTS entry exists: " entry)
                     (file-exists? (repo entry))))
            entries))

;;; ---------------------------------------------------------------------------
;;; 9. fix-iso-artifacts
;;; ---------------------------------------------------------------------------
;;;
;;; lib/fix-iso-artifacts.scm replaced lib/fix-iso-artifacts.sh.  The
;;; expected outputs below were captured once, before the bash was deleted,
;;; from a scratch copy of the bash that was never committed.  The copy
;;; differed from lib/fix-iso-artifacts.sh only in this: a ROOT variable
;;; (required, set to the fixture's temp directory) prefixed the /mnt/etc,
;;; /mnt/var and /etc/config.scm probes and every ${PREFIX}/... path, and the
;;; shebang was /usr/bin/env bash.  Each fixture was built under a fresh temp
;;; root with the same layout this section builds, the copy ran as root on
;;; that root (fixture 7 with a `chown' on PATH that exits 1), and its stdout
;;; and exit status were saved, with the root written back as @ROOT@.  The
;;; one edit to the frozen text: the bash printed U+2192 (a right arrow) in
;;; the two "verified" lines, and the port prints "->" (CLAUDE.md's ISO
;;; ASCII rule; see lib/fix-iso-artifacts_purpose.txt).  The file trees the
;;; bash left were compared with the port's at capture time; the checks
;;; here restate them.
;;;
;;; The chown step runs through #:chown-tree, so no fixture changes an
;;; owner: fixtures pass a procedure that succeeds or fails.  The default
;;; procedure is checked on its own on a temp tree.  The symlink targets
;;; (/run, /proc/self/mounts) are written as they are; the tool only reads
;;; them back with readlink.

(section "9. fix-iso-artifacts")

(define fix-iso-artifacts-module (load-tool "lib/fix-iso-artifacts.scm"))
(define fix-iso-artifacts (module-ref fix-iso-artifacts-module 'fix-iso-artifacts))
(define chown-tree-to-root (module-ref fix-iso-artifacts-module 'chown-tree-to-root))

(define (run-fix-iso root chown-ok?)
  "Run the tool on ROOT with a chown that succeeds if CHOWN-OK?.  Returns
(status stdout stderr chown-calls), with ROOT written as @ROOT@."
  (let* ((calls '())
         (status #f)
         (err "")
         (out (with-output-to-string
                (lambda ()
                  (set! err
                    (with-error-to-string
                      (lambda ()
                        (set! status
                          (fix-iso-artifacts
                           #:root root
                           #:chown-tree (lambda (path)
                                          (set! calls (cons path calls))
                                          chown-ok?))))))))))
    (list status
          (fill out root "@ROOT@")
          (fill err root "@ROOT@")
          (map (lambda (p) (fill p root "@ROOT@")) (reverse calls)))))

(define (tree-snapshot root)
  "Every entry under ROOT, sorted, as \"TYPE PATH\" or \"l PATH -> TARGET\".
Uses lstat, so symlinks are listed, not followed."
  (let ((prefix (string-length root)))
    (sort
     (file-system-fold
      (lambda (path info result) #t)
      (lambda (path info result)
        (let ((rel (substring path prefix)))
          (cons (case (stat:type info)
                  ((symlink) (string-append "l " rel " -> " (readlink path)))
                  ((regular) (string-append "f " rel))
                  ((fifo) (string-append "p " rel))
                  (else (string-append "? " rel)))
                result)))
      (lambda (path info result)
        (if (string=? path root) result
            (cons (string-append "d " (substring path prefix)) result)))
      (lambda (path info result) result)
      (lambda (path info result) result)
      (lambda (path info errno result) result)
      '()
      root)
     string<?)))

(define (link-at root rel) (false-if-exception (readlink (string-append root rel))))

(define (with-fixture build thunk)
  "Make a temp root, let BUILD populate it, call (THUNK root), then delete it."
  (let ((root (make-temp-dir)))
    (build root)
    (thunk root)
    (delete-tree root)))

(define (put root rel content) (write-file (string-append root rel) content))
(define (dir root rel) (mkdir-p (string-append root rel)))
(define (link root target rel) (symlink target (string-append root rel)))

(define (ascii-only? text)
  (string-every (lambda (c) (< (char->integer c) #x80)) text))

;;; Every fixture's stdout and stderr, for the ASCII check (test 8).
(define fia-all-output '())

(define (fia-run root chown-ok?)
  (let ((result (run-fix-iso root chown-ok?)))
    (set! fia-all-output (cons (cadr result) (cons (caddr result) fia-all-output)))
    result))

;;; Frozen stdout of the bash, one per fixture (see the header above).

(define fia-frozen-iso-all-wrong "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running from ISO: fixing files in /mnt

Fixing filesystem invariants...

  Fixing /var/run: removing directory, creating symlink...
  /var/run symlink: [FIXED]
  Fixing /etc/mtab: removing file, creating symlink...
  /etc/mtab symlink: [FIXED]

Removing ISO artifacts...
  Removed: @ROOT@/mnt/etc/machine-id: [OK]
  Removed: @ROOT@/mnt/etc/resolv.conf: [OK]
  Removed: @ROOT@/mnt/var/guix/profiles/per-user/live-image-user: [OK]
  Removed: @ROOT@/mnt/home/live-image-user: [OK]

Fixing /var/guix ownership...
  /var/guix ownership: [OK]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You can now continue with your installation or reboot.

")

(define fia-frozen-installed-right "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  /var/run symlink: [OK]
  /etc/mtab symlink: [OK]

Removing ISO artifacts...
  Not found: @ROOT@/etc/machine-id: [SKIP]
  Not found: @ROOT@/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/home/live-image-user: [SKIP]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You may want to reboot to ensure all services start correctly.

")

(define fia-frozen-wrong-targets "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  Fixing /var/run: wrong target (/var/run-old), fixing...
  /var/run symlink: [FIXED]
  Fixing /etc/mtab: wrong target (/etc/mtab-old), fixing...
  /etc/mtab symlink: [FIXED]

Removing ISO artifacts...
  Not found: @ROOT@/etc/machine-id: [SKIP]
  Not found: @ROOT@/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/home/live-image-user: [SKIP]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You may want to reboot to ensure all services start correctly.

")

(define fia-frozen-missing "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  Creating /var/run symlink...
  /var/run symlink: [OK]
  Creating /etc/mtab symlink...
  /etc/mtab symlink: [OK]

Removing ISO artifacts...
  Not found: @ROOT@/etc/machine-id: [SKIP]
  Not found: @ROOT@/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/home/live-image-user: [SKIP]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You may want to reboot to ensure all services start correctly.

")

(define fia-frozen-no-prefix "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

ERROR: Cannot determine if running from ISO or installed system
If running from ISO, ensure /mnt is mounted
If running on installed system, ensure /etc/config.scm exists
")

(define fia-frozen-fifo "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  /var/run: unexpected file type: [WARNING]
  /etc/mtab symlink: [OK]

Removing ISO artifacts...
  Not found: @ROOT@/etc/machine-id: [SKIP]
  Not found: @ROOT@/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/home/live-image-user: [SKIP]

Verifying fixes...

  /var/run symlink verification failed: [ERROR]
")

(define fia-frozen-chown-fails "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running from ISO: fixing files in /mnt

Fixing filesystem invariants...

  /var/run symlink: [OK]
  /etc/mtab symlink: [OK]

Removing ISO artifacts...
  Not found: @ROOT@/mnt/etc/machine-id: [SKIP]
  Not found: @ROOT@/mnt/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/mnt/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/mnt/home/live-image-user: [SKIP]

Fixing /var/guix ownership...
  /var/guix ownership (may need root): [WARNING]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You can now continue with your installation or reboot.

")

(define fia-frozen-ln-fails "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  Creating /var/run symlink...
")

(define fia-frozen-dangling-artifact "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

Running on installed system: fixing files in /

Fixing filesystem invariants...

  /var/run symlink: [OK]
  /etc/mtab symlink: [OK]

Removing ISO artifacts...
  Not found: @ROOT@/etc/machine-id: [SKIP]
  Not found: @ROOT@/etc/resolv.conf: [SKIP]
  Not found: @ROOT@/var/guix/profiles/per-user/live-image-user: [SKIP]
  Not found: @ROOT@/home/live-image-user: [SKIP]

Verifying fixes...

  /var/run -> /run symlink verified: [OK]
  /etc/mtab -> /proc/self/mounts symlink verified: [OK]

========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

You may want to reboot to ensure all services start correctly.

")

;;; Test 1: ISO, everything wrong.
(with-fixture
 (lambda (root)
   (dir root "/mnt/etc")
   (put root "/mnt/var/run/pid" "pid\n")
   (put root "/mnt/etc/mtab" "mtab\n")
   (put root "/mnt/etc/machine-id" "id\n")
   (put root "/mnt/etc/resolv.conf" "ns\n")
   (put root "/mnt/gnu/profile-target/file" "x\n")
   (dir root "/mnt/var/guix/profiles/per-user")
   (link root "../../../../gnu/profile-target"
         "/mnt/var/guix/profiles/per-user/live-image-user")
   (put root "/mnt/home/live-image-user/.config/guix/channels.scm" "c\n")
   (put root "/mnt/home/live-image-user/.bashrc" "b\n"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "ISO, everything wrong: exit status" (car r) 0)
     (check-equal "ISO, everything wrong: stdout equals the bash's"
                  (cadr r) fia-frozen-iso-all-wrong)
     (check-equal "ISO, everything wrong: nothing on stderr" (caddr r) "")
     (check-equal "ISO, everything wrong: /var/run -> /run"
                  (link-at root "/mnt/var/run") "/run")
     (check-equal "ISO, everything wrong: /etc/mtab -> /proc/self/mounts"
                  (link-at root "/mnt/etc/mtab") "/proc/self/mounts")
     (check-equal "ISO, everything wrong: chown ran once, on /mnt/var/guix"
                  (cadddr r) '("@ROOT@/mnt/var/guix"))
     (check-equal "ISO, everything wrong: artifacts gone, symlinked profile's target kept"
                  (tree-snapshot root)
                  '("d /mnt" "d /mnt/etc" "d /mnt/gnu" "d /mnt/gnu/profile-target"
                    "d /mnt/home" "d /mnt/var" "d /mnt/var/guix"
                    "d /mnt/var/guix/profiles" "d /mnt/var/guix/profiles/per-user"
                    "f /mnt/gnu/profile-target/file"
                    "l /mnt/etc/mtab -> /proc/self/mounts"
                    "l /mnt/var/run -> /run")))))

;;; Test 2: installed, already right.
(define (installed-right root)
  (put root "/etc/config.scm" "cfg\n")
  (dir root "/var")
  (link root "/run" "/var/run")
  (link root "/proc/self/mounts" "/etc/mtab"))

(with-fixture
 installed-right
 (lambda (root)
   (let* ((before (tree-snapshot root))
          (r (fia-run root #t)))
     (check-equal "installed, already right: exit status" (car r) 0)
     (check-equal "installed, already right: stdout equals the bash's (OK and SKIP lines)"
                  (cadr r) fia-frozen-installed-right)
     (check-equal "installed, already right: nothing changed" (tree-snapshot root) before)
     (check-equal "installed, already right: no /var/guix, so no chown"
                  (cadddr r) '()))))

;;; Test 3: wrong symlink targets.
(with-fixture
 (lambda (root)
   (put root "/etc/config.scm" "cfg\n")
   (dir root "/var")
   (link root "/var/run-old" "/var/run")
   (link root "/etc/mtab-old" "/etc/mtab"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "wrong targets: exit status" (car r) 0)
     (check-equal "wrong targets: stdout equals the bash's"
                  (cadr r) fia-frozen-wrong-targets)
     (check-equal "wrong targets: /var/run fixed" (link-at root "/var/run") "/run")
     (check-equal "wrong targets: /etc/mtab fixed"
                  (link-at root "/etc/mtab") "/proc/self/mounts"))))

;;; Test 4: missing symlinks.
(with-fixture
 (lambda (root)
   (put root "/etc/config.scm" "cfg\n")
   (dir root "/var"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "missing symlinks: exit status" (car r) 0)
     (check-equal "missing symlinks: stdout equals the bash's (created, reported OK)"
                  (cadr r) fia-frozen-missing)
     (check "missing symlinks: reported OK, not FIXED"
            (not (string-contains (cadr r) "[FIXED]")))
     (check-equal "missing symlinks: /var/run created" (link-at root "/var/run") "/run")
     (check-equal "missing symlinks: /etc/mtab created"
                  (link-at root "/etc/mtab") "/proc/self/mounts"))))

;;; Test 5: no prefix found (/mnt/etc without /mnt/var, no /etc/config.scm).
(with-fixture
 (lambda (root) (dir root "/mnt/etc"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "no prefix: exit status 1" (car r) 1)
     (check-equal "no prefix: stdout equals the bash's (error text)"
                  (cadr r) fia-frozen-no-prefix)
     (check-equal "no prefix: nothing created" (tree-snapshot root) '("d /mnt" "d /mnt/etc")))))

;;; Test 6: unexpected file type (/var/run is a FIFO).
(with-fixture
 (lambda (root)
   (put root "/etc/config.scm" "cfg\n")
   (dir root "/var")
   (mknod (string-append root "/var/run") 'fifo #o644 0)
   (link root "/proc/self/mounts" "/etc/mtab"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "FIFO at /var/run: exit status 1" (car r) 1)
     (check-equal "FIFO at /var/run: stdout equals the bash's (WARNING, then ERROR)"
                  (cadr r) fia-frozen-fifo)
     (check-equal "FIFO at /var/run: left as it was"
                  (false-if-exception (stat:type (lstat (string-append root "/var/run"))))
                  'fifo))))

;;; Test 7: chown fails.
(with-fixture
 (lambda (root)
   (dir root "/mnt/etc")
   (put root "/mnt/var/guix/db/db.sqlite" "d\n")
   (link root "/run" "/mnt/var/run")
   (link root "/proc/self/mounts" "/mnt/etc/mtab"))
 (lambda (root)
   (let ((r (fia-run root #f)))
     (check-equal "chown fails: exit status 0 (only a warning)" (car r) 0)
     (check-equal "chown fails: stdout equals the bash's (WARNING, run continues)"
                  (cadr r) fia-frozen-chown-fails)
     (check-equal "chown fails: nothing on stderr" (caddr r) ""))))

;;; The default chown procedure, on a temp tree only.  As root it succeeds;
;;; as anyone else it fails (EPERM), which is the WARNING path.
(let ((root (make-temp-dir)))
  (put root "/guix/db/db.sqlite" "d\n")
  (link root "db/db.sqlite" "/guix/link")
  (check-equal "default chown-tree: succeeds exactly when run as root"
               (chown-tree-to-root (string-append root "/guix"))
               (zero? (getuid)))
  (delete-tree root))

;;; Extra: ln fails (no /var), so the run stops with status 1, as set -e did.
(with-fixture
 (lambda (root) (put root "/etc/config.scm" "cfg\n"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "ln fails: exit status 1" (car r) 1)
     (check-equal "ln fails: stdout equals the bash's, up to the failing step"
                  (cadr r) fia-frozen-ln-fails)
     (check-equal "ln fails: own message on stderr"
                  (caddr r)
                  (string-append "fix-iso-artifacts: cannot create symlink "
                                 "'@ROOT@/var/run' -> '/run': "
                                 (strerror ENOENT) "\n")))))

;;; Extra (kept bash behaviour): [ -e ] follows symlinks, so a dangling
;;; artifact symlink is "Not found" and stays.
(with-fixture
 (lambda (root)
   (installed-right root)
   (link root "resolv.conf.missing" "/etc/resolv.conf"))
 (lambda (root)
   (let ((r (fia-run root #t)))
     (check-equal "dangling artifact: exit status" (car r) 0)
     (check-equal "dangling artifact: stdout equals the bash's (Not found)"
                  (cadr r) fia-frozen-dangling-artifact)
     (check-equal "dangling artifact: left in place"
                  (link-at root "/etc/resolv.conf") "resolv.conf.missing"))))

;;; Test 8: ASCII.
(check (format #f "ASCII: no byte above 0x7f in any fixture's stdout or stderr (~a texts)"
               (length fia-all-output))
       (every ascii-only? fia-all-output))

;;; Test 9 (registration): validate's Unicode and shebang scans name the
;;; .scm.  The shebang, mode, git and manifest checks are in sections 5-7.
(let* ((text (file-text (repo "lib/validate-before-deploy.sh")))
       (unicode-list (string-match "for script in ([^;]*); do" text))
       (shebang-list (string-match "for pattern in ([^;]*)\n *do\n" text)))
  (check "validate: the Unicode scan list names lib/fix-iso-artifacts.scm"
         (and unicode-list
              (string-contains (match:substring unicode-list 1) "lib/fix-iso-artifacts.scm")))
  (check "validate: the shebang scan list names lib/fix-iso-artifacts.scm"
         (and shebang-list
              (string-contains (match:substring shebang-list 1) "lib/fix-iso-artifacts.scm")))
  (check "validate: neither scan list names lib/fix-iso-artifacts.sh"
         (not (string-contains text "lib/fix-iso-artifacts.sh"))))

;;; ---------------------------------------------------------------------------

(format #t "\n~a checks, ~a failed\n" *checks* *failures*)
(exit (if (zero? *failures*) 0 1))
