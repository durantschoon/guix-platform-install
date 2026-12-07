#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-verify-guix-install.scm --- Tests for lib/verify-guix-install.scm
;;;
;;; The .scm is loaded into its own module (its main does not run on load)
;;; and driven through verify-guix-install, the procedure its main calls,
;;; with #:host-prefix set to a temporary directory that stands for / .
;;; Each case builds a fake tree under that prefix (an ISO's /mnt, or an
;;; installed system's /), runs the check with stdout and stderr sent to
;;; files, and compares both and the exit status with the frozen results.
;;;
;;; The frozen results (frozen-bash below) are the replaced bash script's
;;; own output, captured once on the same fixtures before it was deleted:
;;; a copy of that script with "${PFX}" put in front of every absolute path
;;; it touches was run with PFX set to the prefix and the same PATH, and the
;;; prefix was then removed from its stdout and stderr.  The same removal is
;;; applied to the port's output here (external programs such as ls print
;;; the prefixed paths they were given).  Recapturing needs that copy; set
;;; VERIFY_GUIX_INSTALL_CAPTURE to its path and this file prints a new
;;; frozen-bash instead of running the checks.  Normal runs need no bash.
;;;
;;; Since 2026-12-07 the frozen results no longer equal the bash's in two
;;; ways, because two bash bugs were fixed in the port (see "Fixed bash
;;; bugs" in lib/verify-guix-install_purpose.txt), and a recapture from the
;;; bash copy would undo both:
;;;   - Users: the bash's grep -E ':/home/.*:(bash|sh)' never matched a Guix
;;;     passwd line (its shell is /run/current-system/profile/bin/bash).
;;;     The port lists every user with a /home/ home and a login shell, so
;;;     each fixture with the healthy passwd now also lists alice, and the
;;;     fixtures iso-only-system-accounts and iso-guix-users-only were added
;;;     with the port's output.
;;;   - Summary: the bash printed U+2713, U+26A0 and U+2717, which the ISO
;;;     console cannot show; the port prints [OK], [WARN] and [ERROR].
;;;
;;; Offline: nothing outside the temporary directory is read or written.
;;; PATH is a shim directory holding mountpoint, blkid, df and ls shims
;;; (small sh scripts driven by FAKE_* variables), a link to the real stat
;;; and, for one case, a bc shim that echoes the expression it was given.
;;;
;;; Run: guile --no-auto-compile -s lib/tests/test-verify-guix-install.scm
;;; Exits 0 if every check passes, 1 otherwise.

(use-modules (ice-9 ftw)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 textual-ports)
             (srfi srfi-1))

(define repository-root
  (dirname (dirname (dirname (canonicalize-path (current-filename))))))

(define (repo path) (string-append repository-root "/" path))

(umask #o022)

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

(define (make-temp-dir)
  (canonicalize-path
   (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp")
                           "/test-verify-guix-install-XXXXXX"))))

(define (mkdir-p dir)
  (unless (file-exists? dir)
    (mkdir-p (dirname dir))
    (mkdir dir)))

(define (write-file path content)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (port) (display content port))))

(define (write-mode path content mode)
  (write-file path content)
  (chmod path mode))

(define (file-text path)
  (let ((port (open-input-file path #:encoding "UTF-8")))
    (let ((text (get-string-all port)))
      (close-port port)
      text)))

(define (delete-tree path)
  (let ((info (false-if-exception (lstat path))))
    (when info
      (if (eq? (stat:type info) 'directory)
          (begin
            (for-each (lambda (n) (delete-tree (string-append path "/" n)))
                      (scandir path (lambda (n) (not (member n '("." ".."))))))
            (rmdir path))
          (delete-file path)))))

(define (replace-all text old new)
  (let ((len (string-length old)))
    (let loop ((from 0) (acc '()))
      (let ((at (string-contains text old from)))
        (if at
            (loop (+ at len) (cons* new (substring text from at) acc))
            (string-concatenate-reverse (cons (substring text from) acc)))))))

(define (command-output . args)
  "Stdout of ARGS (a program and its arguments), and its exit code."
  (let* ((port (apply open-pipe* OPEN_READ args))
         (text (get-string-all port))
         (status (close-pipe port)))
    (cons text (status:exit-val status))))

(define (with-cwd dir thunk)
  (let ((saved (getcwd)))
    (dynamic-wind (lambda () (chdir dir)) thunk (lambda () (chdir saved)))))

(define (in-git-checkout?)
  (with-cwd repository-root
    (lambda ()
      (false-if-exception
       (equal? (command-output "git" "rev-parse" "--is-inside-work-tree")
               (cons "true\n" 0))))))

(define (find-program name)
  (any (lambda (dir)
         (let ((full (string-append dir "/" name)))
           (and (file-exists? full) (access? full X_OK) full)))
       (string-split (or (getenv "PATH") "") #\:)))

;;; ---------------------------------------------------------------------------
;;; Load the port
;;; ---------------------------------------------------------------------------

(define scm-path (repo "lib/verify-guix-install.scm"))

(define verify-module
  (let ((module (make-fresh-user-module)))
    (save-module-excursion
     (lambda ()
       (set-current-module module)
       (load scm-path)))
    module))

(define verify-guix-install (module-ref verify-module 'verify-guix-install))

;;; ---------------------------------------------------------------------------
;;; Shims
;;; ---------------------------------------------------------------------------

;;; mountpoint -q PATH: mounted when PATH is $FAKE_MOUNTED.
(define mountpoint-shim "#!/bin/sh
[ -n \"${FAKE_MOUNTED:-}\" ] && [ \"$2\" = \"$FAKE_MOUNTED\" ]
")

;;; blkid -t LABEL=X [-o device]: X is found when it is in $FAKE_LABELS.
(define blkid-shim "#!/bin/sh
label=${2#LABEL=}
case \" ${FAKE_LABELS:-} \" in
  *\" $label \"*)
    if [ \"${3:-}\" = \"-o\" ]; then echo \"/dev/fake-$label\"; fi
    exit 0 ;;
esac
exit 2
")

;;; df -BG PATH: one filesystem with $FAKE_DF_AVAIL gigabytes free.
(define df-shim "#!/bin/sh
echo \"Filesystem     1G-blocks  Used Available Use% Mounted on\"
echo \"/dev/fake          100G   40G ${FAKE_DF_AVAIL:-60}G  40% /\"
")

;;; ls: a deterministic stand-in (no dates, owners or sizes).
;;;   ls -la DIR   one line per entry;  ls -la FILE   the file's path
;;;   ls -1 DIR    the entry names;     ls PATH...    each path that exists
(define ls-shim "#!/bin/sh
missing() { echo \"ls: cannot access '$1': No such file or directory\" >&2; }
case \"$1\" in
  -la)
    if [ -d \"$2\" ]; then
      echo \"total 0\"
      for f in \"$2\"/*; do [ -e \"$f\" ] && echo \"entry ${f##*/}\"; done
    elif [ -e \"$2\" ]; then
      echo \"file $2\"
    else
      missing \"$2\"; exit 2
    fi ;;
  -1)
    for f in \"$2\"/*; do [ -e \"$f\" ] && echo \"${f##*/}\"; done ;;
  *)
    rc=0
    for p in \"$@\"; do
      if [ -e \"$p\" ]; then echo \"$p\"; else missing \"$p\"; rc=2; fi
    done
    exit $rc ;;
esac
exit 0
")

;;; bc: echo the expression back, so the output shows what was asked.
(define bc-shim "#!/bin/sh
read -r line
echo \"<$line>\"
")

(define real-stat (find-program "stat"))

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(define healthy-config
  "(operating-system
  (host-name \"fw13\")
  (timezone \"America/Los_Angeles\")
  (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))
  (file-systems (cons* (file-system (mount-point \"/\") (device (file-system-label \"GUIX_ROOT\")) (type \"ext4\"))
                       %base-file-systems)))
")

;;; alice is the usual Guix entry (a profile path as the shell); bob has a
;;; bare "bash" shell, which the bash's grep needed.  Both are regular users.
;;; root (home /root) and nobody (home /var/empty, nologin) are not.
(define healthy-passwd
  "root:x:0:0:System administrator:/root:/run/current-system/profile/bin/bash
alice:x:1000:998::/home/alice:/run/current-system/profile/bin/bash
bob:x:1001:998:Bob:/home/bob:bash
nobody:x:65534:65534::/var/empty:/run/current-system/profile/bin/nologin
")

(define (healthy-files sysroot)
  "The files of a complete installation under SYSROOT (\"/mnt\" or \"\")."
  (map (lambda (entry) (cons (string-append sysroot (car entry)) (cdr entry)))
       `(("/boot/vmlinuz-6.6.16-gnu" . "kernel image\n")
         ("/boot/initrd-6.6.16-gnu" . "initrd image\n")
         ("/boot/grub/grub.cfg" . "menuentry \"GNU\" {}\n")
         ("/boot/efi/EFI/Guix/grubx64.efi" . "efi binary\n")
         ("/boot/efi/EFI/Guix/grub.cfg" . "configfile\n")
         ("/etc/config.scm" . ,healthy-config)
         ("/etc/passwd" . ,healthy-passwd))))

(define (healthy-dirs sysroot)
  (map (lambda (d) (string-append sysroot d)) '("/home/alice" "/home/bob" "/gnu/store")))

(define* (fixture name
                  #:key (sysroot "/mnt") (mounted? #t)
                  (remove '()) (add '()) (dirs '()) (store-items 101)
                  (labels "GUIX_ROOT EFI") (df-avail "60")
                  (env '()) (bc? #f) (channels? #t))
  "A case: NAME and how to build it.  SYSROOT is where the installation's
files go; REMOVE drops some of them, ADD writes extra (path . content)
pairs (a content of 'dir makes a directory), STORE-ITEMS is how many
entries /gnu/store gets.  CHANNELS? puts a channels.scm in SYSROOT/root."
  (list name sysroot mounted? remove add dirs store-items labels df-avail
        env bc? channels?))

(define (build-fixture prefix spec)
  (apply
   (lambda (name sysroot mounted? remove add dirs store-items labels df-avail
                 env bc? channels?)
     (define (at path) (string-append prefix path))
     (for-each (lambda (entry)
                 (unless (member (car entry) remove)
                   (write-file (at (car entry)) (cdr entry))))
               (append (healthy-files sysroot)
                       (if channels?
                           `((,(string-append sysroot "/root/channels.scm")
                              . "(list %default-channels)\n"))
                           '())))
     (for-each (lambda (d) (unless (member d remove) (mkdir-p (at d))))
               (append (healthy-dirs sysroot) dirs))
     (when (member (string-append sysroot "/gnu/store") remove)
       (delete-tree (at (string-append sysroot "/gnu/store"))))
     (when (file-exists? (at (string-append sysroot "/gnu/store")))
       (for-each (lambda (i)
                   (mkdir-p (at (format #f "~a/gnu/store/~4,'0d-item" sysroot i))))
                 (iota store-items)))
     (for-each (lambda (entry)
                 (if (eq? (cdr entry) 'dir)
                     (mkdir-p (at (car entry)))
                     (write-file (at (car entry)) (cdr entry))))
               add)
     (mkdir-p (at "/cwd"))
     (write-mode (at "/bin/mountpoint") mountpoint-shim #o755)
     (write-mode (at "/bin/blkid") blkid-shim #o755)
     (write-mode (at "/bin/df") df-shim #o755)
     (write-mode (at "/bin/ls") ls-shim #o755)
     (when real-stat (symlink real-stat (at "/bin/stat")))
     (when bc? (write-mode (at "/bin/bc") bc-shim #o755))
     (append `(("PATH" . ,(at "/bin"))
               ("HOME" . "/home/tester")
               ("LC_ALL" . "C")
               ("FAKE_MOUNTED" . ,(if mounted? (at "/mnt") ""))
               ("FAKE_LABELS" . ,labels)
               ("FAKE_DF_AVAIL" . ,df-avail))
             env))
   spec))

(define cases
  (list
   ;; 1. ISO context, healthy tree.
   (fixture "iso-healthy")
   (fixture "iso-healthy-with-bc" #:bc? #t)
   ;; 2. ISO context, broken trees.
   (fixture "iso-missing-kernel" #:remove '("/mnt/boot/vmlinuz-6.6.16-gnu"))
   (fixture "iso-missing-initrd" #:remove '("/mnt/boot/initrd-6.6.16-gnu"))
   (fixture "iso-efi-not-mounted"
            #:remove '("/mnt/boot/efi/EFI/Guix/grubx64.efi"
                       "/mnt/boot/efi/EFI/Guix/grub.cfg")
            #:add '(("/mnt/boot/efi/README" . "empty ESP mount point\n")))
   (fixture "iso-no-config" #:remove '("/mnt/etc/config.scm"))
   (fixture "iso-nomodeset"
            #:add '(("/mnt/etc/config.scm" . "(operating-system
  (host-name \"fw13\")
  (kernel-arguments (cons* \"nomodeset\" %default-kernel-arguments)))
")))
   (fixture "iso-kernel-args-replace-default"
            #:add '(("/mnt/etc/config.scm" . "(operating-system
  (host-name \"fw13\")
  (kernel-arguments '(\"quiet\")))
")))
   (fixture "iso-vfs-flags-in-options"
            #:add '(("/mnt/etc/config.scm" . "(operating-system
  (host-name \"fw13\")
  (timezone \"Europe/Paris\")
  (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))
  (file-systems (cons* (file-system (mount-point \"/data\") (options \"noatime,errors=remount-ro\"))
                       %base-file-systems)))
")))
   (fixture "iso-no-user-with-password"
            #:add '(("/mnt/etc/passwd" . "root:x:0:0::/root:/run/current-system/profile/bin/bash
")))
   ;; Only accounts that are not regular users: under /home but with a
   ;; nologin, false or empty shell, or not under /home.  None is listed.
   (fixture "iso-only-system-accounts"
            #:add '(("/mnt/etc/passwd" . "root:x:0:0::/root:/run/current-system/profile/bin/bash
svc:x:900:900::/home/svc:/sbin/nologin
locked:x:901:900::/home/locked:/run/current-system/profile/bin/false
noshell:x:902:900::/home/noshell:
nobody:x:65534:65534::/var/empty:/run/current-system/profile/bin/nologin
")))
   ;; Only Guix-style entries: the whole run must reach ALL CHECKS PASSED.
   (fixture "iso-guix-users-only"
            #:add '(("/mnt/etc/passwd" . "root:x:0:0:System administrator:/root:/run/current-system/profile/bin/bash
alice:x:1000:998::/home/alice:/run/current-system/profile/bin/bash
nobody:x:65534:65534::/var/empty:/run/current-system/profile/bin/nologin
")))
   (fixture "iso-user-home-missing"
            #:add '(("/mnt/etc/passwd" . "root:x:0:0::/root:/run/current-system/profile/bin/bash
dave:x:1002:998::/home/dave:sh
bob:x:1001:998:Bob:/home/bob:bash
")))
   (fixture "iso-missing-grub-cfg-similar-file"
            #:remove '("/mnt/boot/grub/grub.cfg")
            #:add '(("/mnt/boot/grub/GRUB.CFG.cfg" . "x\n")
                    ("/mnt/boot/grub/fonts" . dir)))
   (fixture "iso-missing-grub-dir" #:remove '("/mnt/boot/grub/grub.cfg"))
   (fixture "iso-low-store-low-disk" #:store-items 3 #:df-avail "4" #:labels "")
   (fixture "iso-empty-store" #:store-items 0)
   (fixture "iso-two-kernels"
            #:add '(("/mnt/boot/vmlinuz-6.7.1-gnu" . "second kernel\n")))
   ;; 3. Installed context: /mnt is not a mountpoint, / is checked.
   (fixture "installed-healthy" #:sysroot "" #:mounted? #f)
   (fixture "installed-mnt-mounted-without-boot" #:sysroot "" #:mounted? #t)
   ;; Line 23 of the bash asks for /etc/config.scm as a directory.  Here
   ;; /mnt is mounted with a boot directory but no etc: with the real
   ;; config.scm (a file) present on /, that test fails and the fallthrough
   ;; checks /mnt, not /.
   (fixture "quirk-config-scm-file-falls-through"
            #:sysroot "" #:mounted? #t
            #:add '(("/mnt/boot" . dir)))
   ;; ... and with /etc/config.scm a directory the branch is taken.
   (fixture "quirk-config-scm-directory-branch-taken"
            #:sysroot "" #:mounted? #t
            #:remove '("/etc/config.scm")
            #:add '(("/mnt/boot" . dir) ("/etc/config.scm" . dir)))
   ;; 4. Platform detection.
   (fixture "platform-dual-boot-labels" #:channels? #f
            #:add '(("/proc/mounts" . "/dev/nvme0n1p5 /mnt ext4 rw 0 0 GUIX_ROOT\n/dev/nvme0n1p1 /mnt/boot/efi vfat rw 0 0\n")))
   (fixture "platform-raspberry-pi" #:channels? #f
            #:add '(("/sys/firmware/devicetree/base/model" . "Raspberry Pi 4 Model B Rev 1.4\x00")))
   (fixture "platform-vps-vendor" #:channels? #f
            #:add '(("/sys/class/dmi/id/sys_vendor" . "DigitalOcean\n")))
   (fixture "platform-channels-beat-vps-vendor"
            #:add '(("/sys/class/dmi/id/sys_vendor" . "Vultr\n")))
   (fixture "platform-vps-failure" #:channels? #f
            #:remove '("/mnt/boot/vmlinuz-6.6.16-gnu")
            #:add '(("/sys/class/dmi/id/sys_vendor" . "OVH SAS\n")))
   (fixture "platform-default" #:channels? #f)
   (fixture "platform-default-failure-home-channels" #:channels? #f
            #:remove '("/mnt/boot/initrd-6.6.16-gnu")
            #:add '(("/home/tester/channels.scm" . "(list)\n")))
   (fixture "platform-dual-failure-tmp-channels" #:channels? #f
            #:remove '("/mnt/boot/initrd-6.6.16-gnu")
            #:add '(("/tmp/channels.scm" . "(list)\n")))
   ;; 5. VERBOSE=1: debug lines and ls output on stderr.
   (fixture "verbose-missing-config" #:env '(("VERBOSE" . "1"))
            #:remove '("/mnt/etc/config.scm"))))

;;; ---------------------------------------------------------------------------
;;; Running a case
;;; ---------------------------------------------------------------------------

(define (with-environment pairs thunk)
  "Run THUNK with the variables in PAIRS set (an empty value unsets)."
  (let ((saved (map (lambda (p) (cons (car p) (getenv (car p)))) pairs))
        (saved-verbose (getenv "VERBOSE")))
    (define (apply-pairs ps)
      (for-each (lambda (p)
                  (if (and (cdr p) (not (string-null? (cdr p))))
                      (setenv (car p) (cdr p))
                      (unsetenv (car p))))
                ps))
    (dynamic-wind
      (lambda ()
        (unless (assoc "VERBOSE" pairs) (unsetenv "VERBOSE"))
        (apply-pairs pairs))
      thunk
      (lambda ()
        (apply-pairs (map (lambda (p) (cons (car p) (or (cdr p) ""))) saved))
        (if saved-verbose (setenv "VERBOSE" saved-verbose) (unsetenv "VERBOSE"))))))

(define (run-case spec runner)
  "Build SPEC under a fresh prefix and run RUNNER (prefix -> exit code)
there.  Return (stdout stderr code) with the prefix removed."
  (let* ((prefix (make-temp-dir))
         (env (build-fixture prefix spec))
         (out-file (string-append prefix "/stdout"))
         (err-file (string-append prefix "/stderr"))
         (code (with-environment env
                 (lambda ()
                   (with-cwd (string-append prefix "/cwd")
                     (lambda ()
                       (with-output-to-file out-file
                         (lambda ()
                           (with-error-to-file err-file
                             (lambda () (runner prefix)))))))))))
    (let ((result (list (replace-all (file-text out-file) prefix "")
                        (replace-all (file-text err-file) prefix "")
                        code)))
      (delete-tree prefix)
      result)))

(define (run-port prefix)
  (let ((code (verify-guix-install #:host-prefix prefix)))
    (force-output (current-output-port))
    (force-output (current-error-port))
    code))

(define (bash-runner script)
  (lambda (prefix)
    (setenv "PFX" prefix)
    (let ((code (status:exit-val
                 (system* (find-program-in "bash" (getenv "VERIFY_SAVED_PATH"))
                          script))))
      (unsetenv "PFX")
      code)))

(define (find-program-in name path)
  (any (lambda (dir)
         (let ((full (string-append dir "/" name)))
           (and (file-exists? full) full)))
       (string-split path #\:)))

;;; ---------------------------------------------------------------------------
;;; Capture mode: print a new frozen-bash from the bash copy and stop.
;;; ---------------------------------------------------------------------------

(define (write-ascii-string text port)
  "Write TEXT as a Guile string literal using only ASCII: newlines stay
literal, other control and non-ASCII characters become escapes."
  (display "\"" port)
  (string-for-each
   (lambda (c)
     (let ((n (char->integer c)))
       (cond
        ((char=? c #\") (display "\\\"" port))
        ((char=? c #\\) (display "\\\\" port))
        ((char=? c #\newline) (newline port))
        ((< n 32) (format port "\\x~2,'0x" n))
        ((< n 127) (display c port))
        (else (format port "\\u~4,'0x" n)))))
   text)
  (display "\"" port))

(let ((script (getenv "VERIFY_GUIX_INSTALL_CAPTURE")))
  (when script
    (setenv "VERIFY_SAVED_PATH" (getenv "PATH"))
    (let ((results
           (map (lambda (spec)
                  (cons (car spec)
                        (run-case spec
                                  (lambda (prefix)
                                    ;; The bash needs grep, sed and the rest
                                    ;; after the shims.
                                    (setenv "PATH" (string-append
                                                    (getenv "PATH") ":"
                                                    (getenv "VERIFY_SAVED_PATH")))
                                    ((bash-runner script) prefix)))))
                cases)))
      (display "(define frozen-bash\n  '(")
      (for-each
       (lambda (r)
         (format #t "\n    (~s\n     " (car r))
         (write-ascii-string (list-ref r 1) (current-output-port))
         (display "\n     ")
         (write-ascii-string (list-ref r 2) (current-output-port))
         (format #t "\n     ~a)" (list-ref r 3)))
       results)
      (display "))\n")
      (exit 0))))

;;; ---------------------------------------------------------------------------
;;; Frozen bash results
;;; ---------------------------------------------------------------------------

(define frozen-bash
  '(
    ("iso-healthy"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("iso-healthy-with-bc"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (<scale=1; 13 / 1024 / 1024> MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (<scale=1; 13 / 1024 / 1024> MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (<scale=1; 19 / 1024 / 1024> MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (<scale=1; 11 / 1024 / 1024> MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (<scale=1; 11 / 1024 / 1024> MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (<scale=1; 292 / 1024 / 1024> MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("iso-missing-kernel"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;31m[ERROR]\x1b[0m Kernel NOT FOUND: /mnt/boot/vmlinuz-* (CRITICAL)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-missing-initrd"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;31m[ERROR]\x1b[0m Initrd NOT FOUND: /mnt/boot/initrd-* (CRITICAL)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-efi-not-mounted"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;31m[ERROR]\x1b[0m EFI partition not mounted at /mnt/boot/efi

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-no-config"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;31m[ERROR]\x1b[0m System configuration: /etc/config.scm NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/etc/config.scm
\x1b[0;34m[INFO]\x1b[0m   Directory /mnt/etc exists, contents:
total 0
entry passwd

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-nomodeset"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"nomodeset\" %default-kernel-arguments)))
\x1b[1;33m[WARN]\x1b[0m   Aggressive kernel parameters detected - these break this hardware
\x1b[1;33m[WARN]\x1b[0m     noapic/nolapic starve the i8042 internal keyboard of interrupts
\x1b[1;33m[WARN]\x1b[0m     acpi=off breaks xhci_hcd (USB); nomodeset disables modesetting
\x1b[1;33m[WARN]\x1b[0m     See docs/FRAMEWORK_STARTUP_HANG_FIX.md

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 4

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-kernel-args-replace-default"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments '(\"quiet\")))
\x1b[1;33m[WARN]\x1b[0m   kernel-arguments replaces %default-kernel-arguments instead of appending
\x1b[1;33m[WARN]\x1b[0m     This drops modprobe.blacklist=usbmouse,usbkbd

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 2

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-vfs-flags-in-options"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: Europe/Paris
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))
\x1b[1;33m[WARN]\x1b[0m   VFS mount flags found in (options ...) - use (flags '(no-atime ...)) instead
\x1b[1;33m[WARN]\x1b[0m     ext4 rejects these as parameters and the mount fails

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 2

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-no-user-with-password"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[1;33m[WARN]\x1b[0m No regular user accounts found (only system accounts)
\x1b[0;34m[INFO]\x1b[0m   Set password: chroot /mnt /run/current-system/profile/bin/bash -c 'passwd USERNAME'

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 1

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-only-system-accounts"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[1;33m[WARN]\x1b[0m No regular user accounts found (only system accounts)
\x1b[0;34m[INFO]\x1b[0m   Set password: chroot /mnt /run/current-system/profile/bin/bash -c 'passwd USERNAME'

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 1

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-guix-users-only"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("iso-user-home-missing"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: dave
\x1b[1;33m[WARN]\x1b[0m     Home: /home/dave NOT FOUND
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 1

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-missing-grub-cfg-similar-file"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;31m[ERROR]\x1b[0m GRUB config: /boot/grub/grub.cfg NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/boot/grub/grub.cfg
\x1b[0;34m[INFO]\x1b[0m   Directory /mnt/boot/grub exists, contents:
total 0
entry GRUB.CFG.cfg
entry fonts
\x1b[1;33m[WARN]\x1b[0m   Found similar file: /mnt/boot/grub/GRUB.CFG.cfg
\x1b[0;34m[INFO]\x1b[0m   Consider: This might be a case sensitivity issue

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 1

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-missing-grub-dir"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;31m[ERROR]\x1b[0m GRUB config: /boot/grub/grub.cfg NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/boot/grub/grub.cfg
\x1b[1;33m[WARN]\x1b[0m   Directory /mnt/boot/grub does not exist
\x1b[0;34m[INFO]\x1b[0m   Parent directory /mnt/boot exists, contents:
total 0
entry efi
entry initrd-6.6.16-gnu
entry vmlinuz-6.6.16-gnu

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 1

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-low-store-low-disk"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[1;33m[WARN]\x1b[0m GNU store has only 3 items (seems low)

=== Filesystem Mounts ===

\x1b[1;33m[WARN]\x1b[0m GUIX_ROOT label not found (may need to be set)
\x1b[1;33m[WARN]\x1b[0m EFI label not found (may need to be set)

=== Disk Space ===

\x1b[1;33m[WARN]\x1b[0m Low disk space on root: 4G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 4

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("iso-empty-store"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;31m[ERROR]\x1b[0m GNU store is empty

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("iso-two-kernels"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;34m[INFO]\x1b[0m   Found 2 files matching pattern
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("installed-healthy"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Installed System (checking /)
Platform: framework-dual
Checking: /

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("installed-mnt-mounted-without-boot"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Installed System (checking /)
Platform: framework-dual
Checking: /

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("quirk-config-scm-file-falls-through"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;31m[ERROR]\x1b[0m Kernel NOT FOUND: /mnt/boot/vmlinuz-* (CRITICAL)
\x1b[0;31m[ERROR]\x1b[0m Initrd NOT FOUND: /mnt/boot/initrd-* (CRITICAL)
\x1b[0;31m[ERROR]\x1b[0m GRUB config: /boot/grub/grub.cfg NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/boot/grub/grub.cfg
\x1b[1;33m[WARN]\x1b[0m   Directory /mnt/boot/grub does not exist
\x1b[0;34m[INFO]\x1b[0m   Parent directory /mnt/boot exists, contents:
total 0

=== EFI Boot Files ===

\x1b[0;31m[ERROR]\x1b[0m EFI partition not mounted at /mnt/boot/efi

=== System Configuration ===

\x1b[1;33m[WARN]\x1b[0m Nonguix channel not found (expected for framework-dual/framework)
\x1b[0;34m[INFO]\x1b[0m   This is OK if using free software only
\x1b[0;31m[ERROR]\x1b[0m System configuration: /etc/config.scm NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/etc/config.scm
\x1b[1;33m[WARN]\x1b[0m   Directory /mnt/etc does not exist
\x1b[0;34m[INFO]\x1b[0m   Parent directory /mnt exists, contents:
total 0
entry boot

=== User Accounts ===

\x1b[0;31m[ERROR]\x1b[0m Password file NOT FOUND: /mnt/etc/passwd

=== GNU Store ===

\x1b[0;31m[ERROR]\x1b[0m GNU store directory NOT FOUND

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 7
Warnings: 3

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("quirk-config-scm-directory-branch-taken"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Installed System (checking /)
Platform: framework-dual
Checking: /

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /root/channels.scm
\x1b[0;31m[ERROR]\x1b[0m System configuration: /etc/config.scm NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /etc/config.scm
\x1b[0;34m[INFO]\x1b[0m   Directory /etc exists, contents:
total 0
entry config.scm
entry passwd

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("platform-dual-boot-labels"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[1;33m[WARN]\x1b[0m Nonguix channel not found (expected for framework-dual/framework)
\x1b[0;34m[INFO]\x1b[0m   This is OK if using free software only
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 1

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("platform-raspberry-pi"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: raspberry-pi
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("platform-vps-vendor"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: cloudzy
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m No channels.scm (expected for cloudzy - free software only)
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("platform-channels-beat-vps-vendor"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m

Installation appears complete and healthy.
System should be ready to boot.
"
     ""
     0)
    ("platform-vps-failure"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: cloudzy
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;31m[ERROR]\x1b[0m Kernel NOT FOUND: /mnt/boot/vmlinuz-* (CRITICAL)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m No channels.scm (expected for cloudzy - free software only)
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs
  - Platform: cloudzy (free software only - no nonguix channel needed)

"
     ""
     1)
    ("platform-default"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[1;33m[WARN]\x1b[0m Nonguix channel not found (expected for framework-dual/framework)
\x1b[0;34m[INFO]\x1b[0m   This is OK if using free software only
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m

Errors: 0
Warnings: 1

Installation is likely OK, but review warnings above.
"
     ""
     0)
    ("platform-default-failure-home-channels"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;31m[ERROR]\x1b[0m Initrd NOT FOUND: /mnt/boot/initrd-* (CRITICAL)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[1;33m[WARN]\x1b[0m Nonguix channel not found (expected for framework-dual/framework)
\x1b[0;34m[INFO]\x1b[0m   This is OK if using free software only
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 1

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C ~/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("platform-dual-failure-tmp-channels"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;31m[ERROR]\x1b[0m Initrd NOT FOUND: /mnt/boot/initrd-* (CRITICAL)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /tmp/channels.scm
\x1b[0;32m[OK]\x1b[0m System configuration: /etc/config.scm (? MB)
\x1b[0;34m[INFO]\x1b[0m   Hostname: fw13
\x1b[0;34m[INFO]\x1b[0m   Timezone: America/Los_Angeles
\x1b[0;34m[INFO]\x1b[0m   Kernel args:   (kernel-arguments (cons* \"quiet\" %default-kernel-arguments))

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     ""
     1)
    ("verbose-missing-config"
     "
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

\x1b[0;32m[OK]\x1b[0m Kernel: vmlinuz-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m Initrd: initrd-6.6.16-gnu (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB config: /boot/grub/grub.cfg (? MB)

=== EFI Boot Files ===

\x1b[0;32m[OK]\x1b[0m EFI partition mounted at /mnt/boot/efi
\x1b[0;32m[OK]\x1b[0m GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (? MB)
\x1b[0;32m[OK]\x1b[0m GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (? MB)

=== System Configuration ===

\x1b[0;32m[OK]\x1b[0m Nonguix channel configured: /mnt/root/channels.scm
\x1b[0;31m[ERROR]\x1b[0m System configuration: /etc/config.scm NOT FOUND (CRITICAL)
\x1b[0;34m[INFO]\x1b[0m   Expected path: /mnt/etc/config.scm
\x1b[0;34m[INFO]\x1b[0m   Directory /mnt/etc exists, contents:
total 0
entry passwd

=== User Accounts ===

\x1b[0;32m[OK]\x1b[0m Password file exists: /mnt/etc/passwd
\x1b[0;32m[OK]\x1b[0m   User: alice
\x1b[0;34m[INFO]\x1b[0m     Home: /home/alice exists
\x1b[0;32m[OK]\x1b[0m   User: bob
\x1b[0;34m[INFO]\x1b[0m     Home: /home/bob exists

=== GNU Store ===

\x1b[0;32m[OK]\x1b[0m GNU store populated: 101 items

=== Filesystem Mounts ===

\x1b[0;32m[OK]\x1b[0m GUIX_ROOT label found: /dev/fake-GUIX_ROOT
\x1b[0;32m[OK]\x1b[0m EFI label found: /dev/fake-EFI

=== Disk Space ===

\x1b[0;32m[OK]\x1b[0m Available space on root: 60G

==========================================
  Verification Summary
==========================================

\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m

Errors: 1
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix time-machine -C /tmp/channels.scm -- system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs

"
     "DEBUG: Checking /mnt/boot/grub/grub.cfg
file /mnt/boot/grub/grub.cfg
DEBUG: Checking /mnt/boot/efi/EFI/Guix/grubx64.efi
file /mnt/boot/efi/EFI/Guix/grubx64.efi
DEBUG: Checking /mnt/boot/efi/EFI/Guix/grub.cfg
file /mnt/boot/efi/EFI/Guix/grub.cfg
DEBUG: Checking /mnt/etc/config.scm
ls: cannot access '/mnt/etc/config.scm': No such file or directory
DEBUG: ls failed
"
     1)))

;;; ---------------------------------------------------------------------------
;;; 1-5. Output and exit status equal the bash's
;;; ---------------------------------------------------------------------------

(section "1-5. Each fixture: stdout, stderr and exit status equal the frozen results")

(check "the stat link target was found on PATH" real-stat)
(check-equal "every case has a frozen bash result"
             (map car cases) (map car frozen-bash))

;;; (name stdout stderr code) of every fixture, as the port ran it.
(define port-results
  (map (lambda (spec)
         (let* ((name (car spec))
                (want (assoc-ref frozen-bash name))
                (got (run-case spec run-port)))
           (check-equal (string-append name ": stdout") (list-ref got 0) (list-ref want 0))
           (check-equal (string-append name ": stderr") (list-ref got 1) (list-ref want 1))
           (check-equal (string-append name ": exit status") (list-ref got 2) (list-ref want 2))
           (cons name got)))
       cases))

(section "Spot checks on the frozen results (what each case is for)")

(define (frozen-stdout name) (car (assoc-ref frozen-bash name)))

(check "healthy ISO passes with no warnings"
       (string-contains (frozen-stdout "iso-healthy") "ALL CHECKS PASSED"))
(check "the line 23 quirk: config.scm as a file falls through to /mnt"
       (string-contains (frozen-stdout "quirk-config-scm-file-falls-through")
                        "Context: Guix ISO (checking /mnt)"))
(check "the line 23 branch is taken only for a config.scm directory"
       (string-contains (frozen-stdout "quirk-config-scm-directory-branch-taken")
                        "Context: Installed System (checking /)"))
(for-each
 (lambda (pair)
   (check (string-append (car pair) " reports platform " (cdr pair))
          (string-contains (frozen-stdout (car pair))
                           (string-append "Platform: " (cdr pair) "\n"))))
 '(("platform-dual-boot-labels" . "framework-dual")
   ("platform-raspberry-pi" . "raspberry-pi")
   ("platform-vps-vendor" . "cloudzy")
   ("platform-default" . "framework")))
(check "VERBOSE=1 writes debug lines to stderr"
       (string-contains (list-ref (assoc-ref frozen-bash "verbose-missing-config") 1)
                        "DEBUG: ls failed"))

;;; ---------------------------------------------------------------------------
;;; 6. Fixed bash bugs: Guix users are found, the output is ASCII
;;; ---------------------------------------------------------------------------

(section "6. Fixed bash bugs: Guix users are found, the output is ASCII")

(define regular-user-line? (module-ref verify-module 'regular-user-line?))

(for-each
 (lambda (entry)
   (check-equal (string-append "regular-user-line?: " (car entry))
                (and (regular-user-line? (cadr entry)) #t)
                (caddr entry)))
 '(("Guix entry, profile bash shell: a user"
    "alice:x:1000:998::/home/alice:/run/current-system/profile/bin/bash" #t)
   ("bare bash shell: a user"
    "bob:x:1001:998:Bob:/home/bob:bash" #t)
   ("/home entry with /sbin/nologin: not a user"
    "svc:x:900:900::/home/svc:/sbin/nologin" #f)
   ("/home entry with a profile false: not a user"
    "locked:x:901:900::/home/locked:/run/current-system/profile/bin/false" #f)
   ("/home entry with an empty shell: not a user"
    "noshell:x:902:900::/home/noshell:" #f)
   ("root, home /root: not a user"
    "root:x:0:0:System administrator:/root:/run/current-system/profile/bin/bash" #f)
   ("/home/ only inside another field: not a user"
    "odd:x:903:900:/home/odd:/var/empty:/run/current-system/profile/bin/bash" #f)
   ("6 fields: not a user"
    "short:x:904:900:/home/short:/run/current-system/profile/bin/bash" #f)))

(define (port-stdout name) (list-ref (assoc-ref port-results name) 0))

(check "a Guix-style entry (/home/alice, profile bash) is listed as a user"
       (string-contains (port-stdout "iso-healthy") "[OK]\x1b[0m   User: alice\n"))
(check "only nologin, false, empty-shell and non-/home entries: nobody listed, the warning"
       (let ((out (port-stdout "iso-only-system-accounts")))
         (and (not (string-contains out "User: "))
              (string-contains out "No regular user accounts found (only system accounts)"))))
(check "only system accounts (root): still the \"No regular user accounts found\" warning"
       (string-contains (port-stdout "iso-no-user-with-password")
                        "No regular user accounts found (only system accounts)"))
(check "wiring: a passwd holding only Guix-style entries reaches ALL CHECKS PASSED"
       (let ((out (port-stdout "iso-guix-users-only")))
         (and (string-contains out "User: alice\n")
              (string-contains out "[OK] ALL CHECKS PASSED")
              (not (string-contains out "No regular user accounts found")))))

(define (ascii-text? text)
  (string-every (lambda (c) (< (char->integer c) 128)) text))

(for-each
 (lambda (result)
   (check (string-append (car result) ": stdout and stderr are ASCII")
          (and (ascii-text? (list-ref result 1)) (ascii-text? (list-ref result 2)))))
 port-results)

(for-each
 (lambda (summary)
   (check (string-append "some fixture prints the summary " summary)
          (any (lambda (result) (string-contains (list-ref result 1) summary))
               port-results)))
 '("\x1b[0;32m[OK] ALL CHECKS PASSED\x1b[0m\n"
   "\x1b[1;33m[WARN] PASSED WITH WARNINGS\x1b[0m\n"
   "\x1b[0;31m[ERROR] VERIFICATION FAILED\x1b[0m\n"))

;;; ---------------------------------------------------------------------------
;;; 7. Rename coverage
;;; ---------------------------------------------------------------------------

(section "7. Rename coverage")

(define (first-lines-of path count)
  (call-with-input-file path
    (lambda (port)
      (let loop ((n count) (acc '()))
        (if (zero? n)
            (reverse acc)
            (let ((line (read-line port)))
              (if (eof-object? line) (reverse acc) (loop (- n 1) (cons line acc)))))))))

(if (in-git-checkout?)
    (with-cwd repository-root
      (lambda ()
        (check-equal "git ls-files lib/verify-guix-install.sh prints nothing"
                     (command-output "git" "ls-files" "lib/verify-guix-install.sh")
                     (cons "" 0))
        (let ((staged (car (command-output "git" "ls-files" "-s"
                                           "lib/verify-guix-install.scm"))))
          (check "lib/verify-guix-install.scm is tracked with mode 100755"
                 (string-prefix? "100755 " staged) staged))))
    (pass "not a git checkout: git checks skipped"))

(check-equal "the .scm starts with the three-line Guile shebang"
             (first-lines-of scm-path 3)
             '("#!/run/current-system/profile/bin/guile \\"
               "--no-auto-compile -s"
               "!#"))
(check "the .scm is executable"
       (= (logand (stat:perms (stat scm-path)) #o111) #o111))

(define (code-files-under dirs)
  "Code files (.go, .scm, .sh) under DIRS, relative to the repository root,
outside lib/tests/ (whose literals describe the patterns searched for): git's
tracked list in a checkout, else a walk of the tree."
  (define (code-file? f)
    (and (not (string-prefix? "lib/tests/" f))
         (or (string-suffix? ".go" f) (string-suffix? ".scm" f)
             (string-suffix? ".sh" f))))
  (filter code-file?
          (if (in-git-checkout?)
              (with-cwd repository-root
                (lambda ()
                  (string-split
                   (string-trim-right
                    (car (apply command-output "git" "ls-files" dirs))
                    #\newline)
                   #\newline)))
              (append-map
               (lambda (dir)
                 (let walk ((rel dir))
                   (let ((info (false-if-exception (lstat (repo rel)))))
                     (cond ((not info) '())
                           ((eq? (stat:type info) 'directory)
                            (append-map
                             (lambda (n) (walk (string-append rel "/" n)))
                             (scandir (repo rel)
                                      (lambda (n)
                                        (not (member n '("." "..")))))))
                           (else (list rel))))))
               dirs))))

(define (runs-verifier-through-bash? text)
  "True when a line of TEXT names bash and, after it, the verifier."
  (any (lambda (line)
         (let ((at (string-contains line "bash")))
           (and at
                (or (string-contains line "verify-guix-install" at)
                    (string-contains line "$VERIFY_SCRIPT" at)))))
       (string-split text #\newline)))

(check "lib/recovery-complete-install.sh is not tracked"
       (if (in-git-checkout?)
           (with-cwd repository-root
             (lambda ()
               (equal? (command-output "git" "ls-files"
                                       "lib/recovery-complete-install.sh")
                       (cons "" 0))))
           (not (file-exists? (repo "lib/recovery-complete-install.sh")))))
(check "cmd/recovery/main.go names verify-guix-install.scm"
       (string-contains (file-text (repo "cmd/recovery/main.go"))
                        "verify-guix-install.scm"))
(let ((offenders (filter (lambda (f)
                           (runs-verifier-through-bash? (file-text (repo f))))
                         (code-files-under '("lib" "cmd")))))
  (check "no tracked file under lib/ or cmd/ runs the verifier through bash"
         (null? offenders) offenders))

(define (tree-files)
  "The files of the checkout to copy: git's list when available."
  (if (in-git-checkout?)
      (with-cwd repository-root
        (lambda ()
          (filter (lambda (f) (file-exists? (repo f)))
                  (string-split
                   (string-trim-right
                    (car (command-output "git" "ls-files" "--cached" "--others"
                                         "--exclude-standard"))
                    #\newline)
                   #\newline))))
      #f))

(let ((copy (make-temp-dir))
      (files (tree-files)))
  (if files
      (for-each (lambda (f)
                  (let ((target (string-append copy "/" f)))
                    (mkdir-p (dirname target))
                    (copy-file (repo f) target)
                    (chmod target (stat:perms (stat (repo f))))))
                files)
      (system* "cp" "-a" (string-append repository-root "/.") copy))
  (let* ((null (open-output-file "/dev/null"))
         (code (with-cwd copy
                 (lambda ()
                   (with-output-to-port null
                     (lambda ()
                       (with-error-to-port null
                         (lambda () (status:exit-val (system* "./update-manifest.sh"))))))))))
    (close-port null)
    (check-equal "update-manifest.sh in a copy of the tree exits 0" code 0)
    (let ((manifest (file-text (string-append copy "/SOURCE_MANIFEST.txt"))))
      (check "the regenerated manifest lists lib/verify-guix-install.scm"
             (string-contains manifest "  lib/verify-guix-install.scm\n"))
      (check "the regenerated manifest does not list lib/verify-guix-install.sh"
             (not (string-contains manifest "lib/verify-guix-install.sh")))))
  (delete-tree copy))

;;; ---------------------------------------------------------------------------
;;; Hygiene
;;; ---------------------------------------------------------------------------

(section "Hygiene")

(define (ascii-only? path)
  (let ((port (open-input-file path #:binary #t)))
    (let loop ()
      (let ((c (read-char port)))
        (cond ((eof-object? c) (close-port port) #t)
              ((> (char->integer c) 127) (close-port port) #f)
              (else (loop)))))))

(for-each
 (lambda (f)
   (check (string-append f " is ASCII-only") (ascii-only? (repo f))))
 '("lib/verify-guix-install.scm"
   "lib/verify-guix-install_purpose.txt"
   "lib/tests/test-verify-guix-install.scm"))

(let ((source (file-text scm-path)))
  (check "the port names no bash, sh -c or system with a shell string"
         (not (any (lambda (needle) (string-contains source needle))
                   '("\"bash\"" "\"sh\"" "\"-c\"" "(system \"")))))

;;; ---------------------------------------------------------------------------

(format #t "\n~a checks, ~a failed\n" *checks* *failures*)
(exit (if (zero? *failures*) 0 1))
