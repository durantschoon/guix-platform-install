#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; verify-guix-install.scm --- Check a Guix installation
;;;
;;; Run from the Guix ISO it checks /mnt (the system being installed); run on
;;; an installed system it checks /.  It reports boot files, EFI files, the
;;; system configuration, user accounts, the store, filesystem labels and
;;; disk space, then a summary.
;;; Purpose and design notes: lib/verify-guix-install_purpose.txt
;;;
;;; Usage:
;;;   From ISO:       /root/verify-guix-install.scm
;;;   From installed: sudo verify-guix-install   (installed in /usr/local/bin)
;;;
;;;   For maximum verbosity (shows debug output on stderr):
;;;   VERBOSE=1 /root/verify-guix-install.scm
;;;   VERBOSE=1 sudo verify-guix-install
;;;
;;; Exit status: 0 when there are no errors (warnings allowed), 1 otherwise.
;;;
;;; This is a line-for-line port of the bash script it replaced; its output
;;; is byte-for-byte the bash's, quirks included (see the purpose file).
;;; External programs (mountpoint, stat, bc, ls, blkid, df) are run by name
;;; through PATH, with no shell in between.

(use-modules (ice-9 ftw)
             (ice-9 popen)
             (ice-9 textual-ports)
             (srfi srfi-1))

;;; ---------------------------------------------------------------------------
;;; Shell-equivalent helpers
;;; ---------------------------------------------------------------------------

;;; The bash colour variables: literal backslash sequences that echo -e
;;; turns into escape characters.
(define red "\\033[0;31m")
(define green "\\033[0;32m")
(define yellow "\\033[1;33m")
(define blue "\\033[0;34m")
(define no-colour "\\033[0m")

(define (file-type path)
  "The type of PATH following symlinks, or #f when it does not exist."
  (let ((info (false-if-exception (stat path))))
    (and info (stat:type info))))

(define (regular-file? path) (eq? (file-type path) 'regular))   ; [ -f ]
(define (directory? path) (eq? (file-type path) 'directory))    ; [ -d ]
(define (exists? path) (and (file-type path) #t))               ; [ -e ]

(define (read-text path)
  "The contents of PATH as a string (invalid UTF-8 substituted), or #f when
it cannot be read (the bash's 2>/dev/null)."
  (false-if-exception
   (let ((port (open-input-file path #:encoding "UTF-8")))
     (set-port-conversion-strategy! port 'substitute)
     (let ((text (get-string-all port)))
       (close-port port)
       text))))

(define (text-lines text)
  "The lines of TEXT as grep sees them: split on newlines, without the
empty piece after a final newline."
  (let ((pieces (string-split text #\newline)))
    (if (and (pair? pieces) (string-null? (last pieces)))
        (drop-right pieces 1)
        pieces)))

(define (trim-newlines text)
  "bash $( ): drop every trailing newline."
  (string-trim-right text #\newline))

(define (exit-code status)
  "The shell's exit code for a waitpid STATUS."
  (or (status:exit-val status)
      (+ 128 (or (status:term-sig status) 0))))

(define (flush-ports)
  (force-output (current-output-port))
  (force-output (current-error-port)))

(define (with-stderr-discarded thunk)
  "Run THUNK with stderr sent to /dev/null (bash `2>/dev/null')."
  (let ((null (open-output-file "/dev/null")))
    (dynamic-wind
      (lambda () #f)
      (lambda () (with-error-to-port null thunk))
      (lambda () (close-port null)))))

(define* (capture args #:key (stdin-text #f) (discard-stderr? #f))
  "Run ARGS (a program found through PATH and its arguments); return
(stdout . exit-code).  STDIN-TEXT, when given, is fed to its stdin
(`echo X | ARGS').  DISCARD-STDERR? sends its stderr to /dev/null."
  (define (go)
    (flush-ports)
    (let* ((port (apply open-pipe* OPEN_READ args))
           (_ (set-port-encoding! port "UTF-8"))
           (_ (set-port-conversion-strategy! port 'substitute))
           (text (get-string-all port))
           (code (exit-code (close-pipe port))))
      (cons text code)))
  (define (with-stdin thunk)
    (if stdin-text
        (let ((ends (pipe)))
          (display stdin-text (cdr ends))
          (close-port (cdr ends))
          (let ((result (with-input-from-port (car ends) thunk)))
            (close-port (car ends))
            result))
        (thunk)))
  (with-stdin
   (lambda ()
     (if discard-stderr?
         (with-stderr-discarded go)
         (go)))))

(define (run-quietly . args)
  "`ARGS >/dev/null 2>&1': the exit code only."
  (cdr (capture args #:discard-stderr? #t)))

(define (run-to-stderr . args)
  "`ARGS >&2': run ARGS with its stdout and stderr on our stderr; return
its exit code."
  (flush-ports)
  (exit-code (with-output-to-port (current-error-port)
               (lambda () (apply system* args)))))

(define (on-path? name)
  "bash `command -v NAME' for a program: an executable file in PATH."
  (any (lambda (dir)
         (let ((full (string-append (if (string-null? dir) "." dir) "/" name)))
           (and (regular-file? full) (access? full X_OK))))
       (string-split (or (getenv "PATH") "") #\:)))

(define (first-lines text count)
  "`head -COUNT': the first COUNT lines of TEXT, each with its newline."
  (let loop ((start 0) (left count))
    (if (zero? left)
        (substring text 0 start)
        (let ((newline-at (string-index text #\newline start)))
          (if newline-at
              (loop (+ newline-at 1) (- left 1))
              text)))))

(define (last-line text)
  "`tail -1' with the newline dropped."
  (let* ((body (if (string-suffix? "\n" text)
                   (substring text 0 (- (string-length text) 1))
                   text))
         (newline-at (string-rindex body #\newline)))
    (if newline-at (substring body (+ newline-at 1)) body)))

(define (blank-fields line)
  "awk's default field splitting: runs of spaces and tabs."
  (filter (lambda (s) (not (string-null? s)))
          (string-split (string-map (lambda (c) (if (char=? c #\tab) #\space c))
                                    line)
                        #\space)))

(define (sed-delete-first-g text)
  "sed 's/G//'."
  (let ((at (string-index text #\G)))
    (if at
        (string-append (substring text 0 at) (substring text (+ at 1)))
        text)))

(define (sed-last-quoted line)
  "sed 's/.*\"\\(.*\\)\".*/\\1/' on one line: the text between the last two
double quotes, or LINE unchanged when it has fewer than two."
  (let* ((close (string-rindex line #\"))
         (open (and close (string-rindex line #\" 0 close))))
    (if open (substring line (+ open 1) close) line)))

(define (ascii-downcase text)
  "tr '[:upper:]' '[:lower:]' on bytes: ASCII letters only."
  (string-map (lambda (c)
                (if (and (char>=? c #\A) (char<=? c #\Z)) (char-downcase c) c))
              text))

(define (contains-any? text needles)
  (any (lambda (needle) (string-contains text needle)) needles))

(define (vfs-flags-in-options? line)
  "grep -E '\\(options \"[^\"]*(noatime|defaults|nosuid|nodev|ro)' on one
line: after some `(options \"', one of the words occurs before the next
double quote."
  (let loop ((from 0))
    (let ((at (string-contains line "(options \"" from)))
      (and at
           (let* ((start (+ at (string-length "(options \"")))
                  (end (or (string-index line #\" start) (string-length line))))
             (or (contains-any? (substring line start end)
                                '("noatime" "defaults" "nosuid" "nodev" "ro"))
                 (loop (+ at 1))))))))

(define (regular-user-line? line)
  "True when LINE, one /etc/passwd entry, is a regular user's: it has the
7 colon-separated fields, its home (field 6) starts with \"/home/\", and its
shell (field 7) is non-empty and its basename is neither nologin nor false.
Guix writes the shell as a profile path such as
/run/current-system/profile/bin/bash, so only the basename is compared."
  (let ((fields (string-split line #\:)))
    (and (= (length fields) 7)
         (let ((home (list-ref fields 5))
               (shell (list-ref fields 6)))
           (and (string-prefix? "/home/" home)
                (not (string-null? shell))
                (not (member (basename shell) '("nologin" "false"))))))))

(define (shell-words text)
  "Unquoted $VAR word splitting on the default IFS."
  (filter (lambda (s) (not (string-null? s)))
          (string-split (string-map (lambda (c)
                                      (if (memv c '(#\tab #\newline)) #\space c))
                                    text)
                        #\space)))

(define (shell-integer text)
  "The integer bash `[ X -gt N ]' reads from TEXT, or #f when it is not
one (bash then reports an error and the test is false)."
  (let* ((trimmed (string-trim-both text char-whitespace?))
         (digits (if (and (> (string-length trimmed) 1)
                          (memv (string-ref trimmed 0) '(#\+ #\-)))
                     (substring trimmed 1)
                     trimmed)))
    (and (not (string-null? digits))
         (string-every char-numeric? digits)
         (string->number trimmed))))

(define (hex-digit? c) (and (char->digit c 16) #t))
(define (octal-digit? c) (and (char->digit c 8) #t))

(define (char->digit c radix)
  (let ((value (string->number (string c) radix)))
    (and value (exact-integer? value) value)))

(define (echo-e-expand text)
  "The text bash `echo -e' prints for TEXT: backslash escapes replaced.
Returns (expanded . stop?); stop? is true after \\c, which ends the output
and suppresses the newline."
  (let ((len (string-length text)))
    (define (digits-at start radix max)
      ;; The end index of up to MAX digits of RADIX from START.
      (let loop ((i start))
        (if (and (< i len) (< (- i start) max) (char->digit (string-ref text i) radix))
            (loop (+ i 1))
            i)))
    (let loop ((i 0) (out '()))
      (cond
       ((>= i len) (cons (reverse-list->string out) #f))
       ((or (not (char=? (string-ref text i) #\\)) (= i (- len 1)))
        (loop (+ i 1) (cons (string-ref text i) out)))
       (else
        (let ((c (string-ref text (+ i 1))))
          (case c
            ((#\a) (loop (+ i 2) (cons #\alarm out)))
            ((#\b) (loop (+ i 2) (cons #\backspace out)))
            ((#\c) (cons (reverse-list->string out) #t))
            ((#\e #\E) (loop (+ i 2) (cons #\esc out)))
            ((#\f) (loop (+ i 2) (cons #\page out)))
            ((#\n) (loop (+ i 2) (cons #\newline out)))
            ((#\r) (loop (+ i 2) (cons #\return out)))
            ((#\t) (loop (+ i 2) (cons #\tab out)))
            ((#\v) (loop (+ i 2) (cons #\vtab out)))
            ((#\\) (loop (+ i 2) (cons #\\ out)))
            ((#\0)
             (let ((end (digits-at (+ i 2) 8 3)))
               (loop end (cons (integer->char
                                (logand #xff
                                        (or (string->number
                                             (substring text (+ i 2) end) 8)
                                            0)))
                               out))))
            ((#\x #\u #\U)
             (let* ((max (case c ((#\x) 2) ((#\u) 4) (else 8)))
                    (end (digits-at (+ i 2) 16 max)))
               (if (= end (+ i 2))
                   (loop (+ i 2) (cons c (cons #\\ out)))
                   (loop end (cons (integer->char
                                    (string->number (substring text (+ i 2) end) 16))
                                   out)))))
            (else (loop (+ i 2) (cons c (cons #\\ out)))))))))))

;;; ---------------------------------------------------------------------------
;;; The verification
;;; ---------------------------------------------------------------------------

(define* (verify-guix-install #:key (host-prefix ""))
  "Check the installation and print the report; return the exit status.
HOST-PREFIX is for tests only: it is put in front of every absolute path
the check touches (it never appears in ROOT or in the report's own text).
Production runs leave it empty."
  (define (host path) (string-append host-prefix path))

  (set-port-encoding! (current-output-port) "UTF-8")
  (set-port-encoding! (current-error-port) "UTF-8")

  (define (say . parts)                  ; echo
    (display (string-concatenate parts))
    (newline))

  (define (say-e . parts)                ; echo -e
    (let ((expanded (echo-e-expand (string-concatenate parts))))
      (display (car expanded))
      (unless (cdr expanded) (newline))))

  (define (say-err . parts)              ; echo ... >&2
    (display (string-concatenate parts) (current-error-port))
    (newline (current-error-port)))

  (define mountpoint? (lambda (path) (zero? (run-quietly "mountpoint" "-q" (host path)))))

  ;; ROOT is "/mnt" from the ISO and "" on an installed system.  The second
  ;; test asks for /etc/config.scm as a directory: it is a file, so that
  ;; branch is never taken and the fallthrough gives the same answer.
  (define-values (root context)
    (cond
     ((and (mountpoint? "/mnt") (directory? (host "/mnt/boot"))
           (directory? (host "/mnt/etc")))
      (values "/mnt" "Guix ISO (checking /mnt)"))
     ((and (directory? (host "/boot/grub")) (directory? (host "/etc/config.scm")))
      (values "" "Installed System (checking /)"))
     ((mountpoint? "/mnt")
      (if (directory? (host "/mnt/boot"))
          (values "/mnt" "Guix ISO (checking /mnt)")
          (values "" "Installed System (checking /)")))
     (else
      (values "" "Installed System (checking /)"))))

  ;; "~/channels.scm" is quoted in the bash, so it names a directory called
  ;; ~ under the current directory, not the home directory.
  (define (channels-file-anywhere?)
    (or (regular-file? (host (string-append root "/root/channels.scm")))
        (regular-file? "~/channels.scm")
        (regular-file? (host (string-append root "/tmp/channels.scm")))
        (regular-file? (host "/tmp/channels.scm"))))

  (define (detect-platform)
    (cond
     ((channels-file-anywhere?) "framework-dual")
     ((and (or (regular-file? (host (string-append root "/proc/mounts")))
               (regular-file? (host "/proc/mounts")))
           (let* ((own (host (string-append root "/proc/mounts")))
                  (mounts-file (if (regular-file? own) own (host "/proc/mounts"))))
             (and (regular-file? mounts-file)
                  (let ((mounts (or (read-text mounts-file) "")))
                    (and (string-contains mounts "GUIX_ROOT")
                         (string-contains mounts "/boot/efi"))))))
      "framework-dual")
     ((and (or (regular-file? (host (string-append root "/sys/firmware/devicetree/base/model")))
               (regular-file? (host "/sys/firmware/devicetree/base/model")))
           (let* ((own (host (string-append root "/sys/firmware/devicetree/base/model")))
                  (model-file (if (regular-file? own)
                                  own
                                  (host "/sys/firmware/devicetree/base/model"))))
             (and (regular-file? model-file)
                  (let ((model (read-text model-file)))
                    (and model (string-contains model "Raspberry Pi"))))))
      "raspberry-pi")
     ((and (or (regular-file? (host (string-append root "/sys/class/dmi/id/sys_vendor")))
               (regular-file? (host "/sys/class/dmi/id/sys_vendor")))
           (let* ((own (host (string-append root "/sys/class/dmi/id/sys_vendor")))
                  (vendor-file (if (regular-file? own)
                                   own
                                   (host "/sys/class/dmi/id/sys_vendor"))))
             (and (regular-file? vendor-file)
                  (contains-any? (ascii-downcase (or (read-text vendor-file) ""))
                                 '("cloudzy" "ovh" "digitalocean" "vultr")))))
      "cloudzy")
     (else "framework")))

  (define platform (detect-platform))
  (define framework-platform?
    (member platform '("framework-dual" "framework")))

  (define errors 0)
  (define warnings 0)

  (define (error-line . parts)
    (say-e red "[ERROR]" no-colour " " (string-concatenate parts))
    (set! errors (+ errors 1)))

  (define (warn-line . parts)
    (say-e yellow "[WARN]" no-colour " " (string-concatenate parts))
    (set! warnings (+ warnings 1)))

  (define (ok-line . parts)
    (say-e green "[OK]" no-colour " " (string-concatenate parts)))

  (define (info-line . parts)
    (say-e blue "[INFO]" no-colour " " (string-concatenate parts)))

  (define (size-in-mb path)
    ;; size=$(stat -f%z P 2>/dev/null || stat -c%s P 2>/dev/null)
    ;; size_mb=$(echo "scale=1; $size / 1024 / 1024" | bc 2>/dev/null || echo "?")
    (let* ((bsd (capture (list "stat" "-f%z" path) #:discard-stderr? #t))
           (size (trim-newlines
                  (if (zero? (cdr bsd))
                      (car bsd)
                      (string-append
                       (car bsd)
                       (car (capture (list "stat" "-c%s" path)
                                     #:discard-stderr? #t))))))
           (bc (capture '("bc")
                        #:stdin-text (string-append "scale=1; " size
                                                    " / 1024 / 1024\n")
                        #:discard-stderr? #t)))
      (trim-newlines (if (zero? (cdr bc))
                         (car bc)
                         (string-append (car bc) "?\n")))))

  (define (show-listing dir)
    ;; ls -la DIR 2>/dev/null | head -10
    (display (first-lines (car (capture (list "ls" "-la" (host dir))
                                        #:discard-stderr? #t))
                          10)))

  (define (cfg-files dir)
    ;; "DIR"/*.cfg: the matches, or the pattern itself when none match.
    (let ((names (scandir (host dir)
                          (lambda (n)
                            (and (string-suffix? ".cfg" n)
                                 (not (string-prefix? "." n)))))))
      (if (or (not names) (null? names))
          (list (string-append (host dir) "/*.cfg"))
          (map (lambda (n) (string-append (host dir) "/" n)) names))))

  (define* (check-file file description #:optional (critical "yes"))
    (let ((full-path (string-append root file)))
      (when (equal? (getenv "VERBOSE") "1")
        (say-err "DEBUG: Checking " full-path)
        (unless (zero? (run-to-stderr "ls" "-la" (host full-path)))
          (say-err "DEBUG: ls failed")))
      (if (regular-file? (host full-path))
          (begin
            (ok-line description ": " file " (" (size-in-mb (host full-path)) " MB)")
            #t)
          (begin
            (if (equal? critical "yes")
                (let ((dir-path (dirname full-path)))
                  (error-line description ": " file " NOT FOUND (CRITICAL)")
                  (info-line "  Expected path: " full-path)
                  (if (directory? (host dir-path))
                      (begin
                        (info-line "  Directory " dir-path " exists, contents:")
                        (show-listing dir-path)
                        ;; ls "DIR"/*.cfg 2>/dev/null | grep -i grub | head -1
                        (let* ((listed (car (capture (cons "ls" (cfg-files dir-path))
                                                     #:discard-stderr? #t)))
                               (found (find (lambda (line) (string-contains-ci line "grub"))
                                            (text-lines listed))))
                          (when found
                            (warn-line "  Found similar file: " found)
                            (info-line "  Consider: This might be a case sensitivity issue"))))
                      (let ((parent-dir (dirname dir-path)))
                        (warn-line "  Directory " dir-path " does not exist")
                        (when (directory? (host parent-dir))
                          (info-line "  Parent directory " parent-dir " exists, contents:")
                          (show-listing parent-dir)))))
                (warn-line description ": " file " NOT FOUND"))
            #f))))

  (define* (check-pattern dir name-prefix description #:optional (critical "yes"))
    ;; files=(${ROOT}DIR/NAME-PREFIX*): the sorted matches, or the pattern.
    (let* ((pattern (string-append root dir "/" name-prefix "*"))
           (names (or (scandir (host (string-append root dir))
                               (lambda (n) (string-prefix? name-prefix n)))
                      '()))
           (files (if (null? names)
                      (list (host pattern))
                      (map (lambda (n) (host (string-append root dir "/" n))) names))))
      (if (exists? (car files))
          (begin
            (ok-line description ": " (basename (car files))
                     " (" (size-in-mb (car files)) " MB)")
            (when (> (length files) 1)
              (info-line "  Found " (number->string (length files))
                         " files matching pattern"))
            #t)
          (begin
            (if (equal? critical "yes")
                (error-line description " NOT FOUND: " pattern " (CRITICAL)")
                (warn-line description " NOT FOUND: " pattern))
            #f))))

  (say)
  (say "==========================================")
  (say "  Guix Installation Verification")
  (say "==========================================")
  (say)
  (say "Context: " context)
  (say "Platform: " platform)
  (say "Checking: " (if (string-null? root) "/" root))
  (say)

  (say "=== Critical Boot Files ===")
  (say)
  (check-pattern "/boot" "vmlinuz-" "Kernel" "yes")
  (check-pattern "/boot" "initrd-" "Initrd" "yes")
  (check-file "/boot/grub/grub.cfg" "GRUB config" "yes")

  (say)
  (say "=== EFI Boot Files ===")
  (say)
  (if (directory? (host (string-append root "/boot/efi/EFI")))
      (begin
        (ok-line "EFI partition mounted at " root "/boot/efi")
        (cond
         ((regular-file? (host (string-append root "/boot/efi/EFI/Guix/grubx64.efi")))
          (check-file "/boot/efi/EFI/Guix/grubx64.efi" "GRUB EFI binary (Guix)" "yes"))
         ((regular-file? (host (string-append root "/boot/efi/EFI/BOOT/BOOTX64.EFI")))
          (check-file "/boot/efi/EFI/BOOT/BOOTX64.EFI" "GRUB EFI binary (fallback)" "yes"))
         (else
          (error-line "GRUB EFI binary NOT FOUND in " root "/boot/efi/EFI/")))
        (check-file "/boot/efi/EFI/Guix/grub.cfg" "GRUB EFI config" "no"))
      (error-line "EFI partition not mounted at " root "/boot/efi"))

  (say)
  (say "=== System Configuration ===")
  (say)
  (cond
   (framework-platform?
    (let ((channels-path
           (cond
            ((regular-file? (host (string-append root "/root/channels.scm")))
             (string-append root "/root/channels.scm"))
            ((regular-file? "~/channels.scm") "~/channels.scm")
            ((regular-file? (host (string-append root "/tmp/channels.scm")))
             (string-append root "/tmp/channels.scm"))
            ((regular-file? (host "/tmp/channels.scm")) "/tmp/channels.scm")
            (else ""))))
      (if (not (string-null? channels-path))
          (ok-line "Nonguix channel configured: " channels-path)
          (begin
            (warn-line "Nonguix channel not found (expected for framework-dual/framework)")
            (info-line "  This is OK if using free software only")))))
   ((equal? platform "cloudzy")
    (if (channels-file-anywhere?)
        (warn-line "Found channels.scm (unexpected for cloudzy - should be free software only)")
        (ok-line "No channels.scm (expected for cloudzy - free software only)"))))

  (when (check-file "/etc/config.scm" "System configuration" "yes")
    (let* ((config (or (read-text (host (string-append root "/etc/config.scm"))) ""))
           (config-lines (text-lines config))
           (first-line-with (lambda (needle)
                              (find (lambda (line) (string-contains line needle))
                                    config-lines))))
      (let ((line (first-line-with "host-name")))
        (when line (info-line "  Hostname: " (sed-last-quoted line))))
      (let ((line (first-line-with "timezone")))
        (when line (info-line "  Timezone: " (sed-last-quoted line))))
      (let ((kargs (first-line-with "kernel-arguments")))
        (when kargs
          (info-line "  Kernel args: " kargs)
          (when (contains-any? kargs '("acpi=off" "noapic" "nolapic" "nomodeset"))
            (warn-line "  Aggressive kernel parameters detected - these break this hardware")
            (warn-line "    noapic/nolapic starve the i8042 internal keyboard of interrupts")
            (warn-line "    acpi=off breaks xhci_hcd (USB); nomodeset disables modesetting")
            (warn-line "    See docs/FRAMEWORK_STARTUP_HANG_FIX.md"))
          ;; kernel-arguments must build on %default-kernel-arguments, which
          ;; carries modprobe.blacklist=usbmouse,usbkbd (bugs.gnu.org/35574).
          (unless (string-contains kargs "%default-kernel-arguments")
            (warn-line "  kernel-arguments replaces %default-kernel-arguments instead of appending")
            (warn-line "    This drops modprobe.blacklist=usbmouse,usbkbd"))))
      ;; VFS mount flags belong in 'flags'; in 'options' the kernel rejects
      ;; the mount and the machine can boot with no login ttys.
      (when (any vfs-flags-in-options? config-lines)
        (warn-line "  VFS mount flags found in (options ...) - use (flags '(no-atime ...)) instead")
        (warn-line "    ext4 rejects these as parameters and the mount fails"))))

  (say)
  (say "=== User Accounts ===")
  (say)
  (let ((passwd (host (string-append root "/etc/passwd"))))
    (if (regular-file? passwd)
        (begin
          (ok-line "Password file exists: " root "/etc/passwd")
          ;; The user names (field 1) of the regular-user lines, split on
          ;; whitespace as the bash's unquoted $users was.
          (let ((users (shell-words
                        (string-join
                         (map (lambda (line) (car (string-split line #\:)))
                              (filter regular-user-line?
                                      (text-lines (or (read-text passwd) ""))))
                         "\n"))))
            (if (pair? users)
                (for-each
                 (lambda (user)
                   (ok-line "  User: " user)
                   (if (directory? (host (string-append root "/home/" user)))
                       (info-line "    Home: /home/" user " exists")
                       (warn-line "    Home: /home/" user " NOT FOUND")))
                 users)
                (begin
                  (warn-line "No regular user accounts found (only system accounts)")
                  (if (not (string-null? root))
                      (info-line "  Set password: chroot /mnt /run/current-system/profile/bin/bash -c 'passwd USERNAME'")
                      (info-line "  Set password: passwd USERNAME"))))))
        (error-line "Password file NOT FOUND: " root "/etc/passwd")))

  (say)
  (say "=== GNU Store ===")
  (say)
  (let ((store (host (string-append root "/gnu/store"))))
    (if (directory? store)
        ;; ls -1 STORE 2>/dev/null | wc -l
        (let ((store-count (string-count (car (capture (list "ls" "-1" store)
                                                       #:discard-stderr? #t))
                                         #\newline)))
          (cond
           ((> store-count 100)
            (ok-line "GNU store populated: " (number->string store-count) " items"))
           ((> store-count 0)
            (warn-line "GNU store has only " (number->string store-count)
                       " items (seems low)"))
           (else (error-line "GNU store is empty"))))
        (error-line "GNU store directory NOT FOUND")))

  (say)
  (say "=== Filesystem Mounts ===")
  (say)
  (when (on-path? "blkid")
    (for-each
     (lambda (label)
       (if (zero? (run-quietly "blkid" "-t" (string-append "LABEL=" label)))
           (let ((device (trim-newlines
                          (car (capture (list "blkid" "-t" (string-append "LABEL=" label)
                                              "-o" "device"))))))
             (ok-line label " label found: " device))
           (warn-line label " label not found (may need to be set)")))
     '("GUIX_ROOT" "EFI")))

  (say)
  (say "=== Disk Space ===")
  (say)
  (when (on-path? "df")
    ;; df -BG "${ROOT}/" 2>/dev/null | tail -1 | awk '{print $4}' | sed 's/G//'
    (let* ((df-output (car (capture (list "df" "-BG" (host (string-append root "/")))
                                    #:discard-stderr? #t)))
           (fields (blank-fields (last-line df-output)))
           (root-avail (sed-delete-first-g
                        (if (>= (length fields) 4) (list-ref fields 3) "")))
           (available (shell-integer root-avail)))
      (when (and (not (string-null? root-avail)) (not available))
        (say-err "verify-guix-install: [: " root-avail ": integer expression expected"))
      (cond
       ((and (not (string-null? root-avail)) available (> available 5))
        (ok-line "Available space on root: " root-avail "G"))
       ((not (string-null? root-avail))
        (warn-line "Low disk space on root: " root-avail "G")))))

  (say)
  (say "==========================================")
  (say "  Verification Summary")
  (say "==========================================")
  (say)

  (cond
   ((and (zero? errors) (zero? warnings))
    (say-e green "[OK] ALL CHECKS PASSED" no-colour)
    (say)
    (say "Installation appears complete and healthy.")
    (say "System should be ready to boot.")
    0)
   ((zero? errors)
    (say-e yellow "[WARN] PASSED WITH WARNINGS" no-colour)
    (say)
    (say "Errors: " (number->string errors))
    (say "Warnings: " (number->string warnings))
    (say)
    (say "Installation is likely OK, but review warnings above.")
    0)
   (else
    (say-e red "[ERROR] VERIFICATION FAILED" no-colour)
    (say)
    (say "Errors: " (number->string errors))
    (say "Warnings: " (number->string warnings))
    (say)
    (say "CRITICAL ISSUES DETECTED!")
    (say "DO NOT REBOOT until errors are resolved.")
    (say)
    (say "Common fixes:")
    (if framework-platform?
        ;; [ -f ~/channels.scm ] here is unquoted: the home directory.
        (let* ((home (or (getenv "HOME") (passwd:dir (getpwuid (getuid)))))
               (channels-path
                (cond
                 ((regular-file? (host (string-append home "/channels.scm")))
                  "~/channels.scm")
                 ((regular-file? (host "/tmp/channels.scm")) "/tmp/channels.scm")
                 (else "/tmp/channels.scm"))))
          (say "  - Re-run: guix time-machine -C " channels-path
               " -- system init /mnt/etc/config.scm /mnt"))
        (say "  - Re-run: guix system init /mnt/etc/config.scm /mnt"))
    (say "  - Set user password: guix system chroot /mnt && passwd USERNAME")
    (say "  - Check disk space: df -h /mnt")
    (say "  - Review installation logs")
    (when (equal? platform "cloudzy")
      (say "  - Platform: cloudzy (free software only - no nonguix channel needed)"))
    (say)
    1)))

(define (main args)
  (let ((status (verify-guix-install)))
    (flush-ports)
    (exit status)))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
