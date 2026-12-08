#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; fix-iso-artifacts.scm --- Fix the filesystem invariants an ISO copy breaks
;;;
;;; Run on an installed Guix system, or from the ISO with the target mounted
;;; at /mnt.  Makes /var/run a symlink to /run and /etc/mtab a symlink to
;;; /proc/self/mounts, removes four ISO-only artifacts, and gives /var/guix
;;; to root.
;;; Purpose and design notes: lib/fix-iso-artifacts_purpose.txt
;;;
;;; Usage: guile --no-auto-compile -s lib/fix-iso-artifacts.scm
;;;    or: ./lib/fix-iso-artifacts.scm

(use-modules (ice-9 ftw)
             (ice-9 format))

;;; The symlink targets.  Written into the links as they are, never prefixed
;;; with ROOT: they must resolve on the installed system.
(define var-run-target "/run")
(define mtab-target "/proc/self/mounts")

;;; The ISO-only files removed, relative to PREFIX (and ROOT).
(define iso-artifacts
  '("/etc/machine-id"
    "/etc/resolv.conf"
    "/var/guix/profiles/per-user/live-image-user"
    "/home/live-image-user"))

(define banner
  "========================================
  ISO Artifacts Fix Script
========================================

This script fixes filesystem invariants that can cause boot/service issues
after copying from the Guix ISO.

")

(define no-prefix-message
  "ERROR: Cannot determine if running from ISO or installed system
If running from ISO, ensure /mnt is mounted
If running on installed system, ensure /etc/config.scm exists
")

(define complete-message
  "
========================================
  Fix Complete!
========================================

All filesystem invariants have been fixed.

")

;;; ---------------------------------------------------------------------------
;;; File tests, as bash's [ ] spells them
;;; ---------------------------------------------------------------------------

(define (file-type path follow?)
  "The stat type of PATH ('directory, 'regular, 'symlink, 'fifo, ...), or #f
if it does not exist.  FOLLOW? follows symlinks (stat), else lstat."
  (let ((info (false-if-exception (if follow? (stat path) (lstat path)))))
    (and info (stat:type info))))

(define (directory? path) (eq? (file-type path #t) 'directory))      ; [ -d ]
(define (regular-file? path) (eq? (file-type path #t) 'regular))     ; [ -f ]
(define (symlink? path) (eq? (file-type path #f) 'symlink))          ; [ -L ]
(define (exists? path) (and (file-type path #t) #t))                 ; [ -e ]

(define (link-target path)
  "readlink PATH, or #f if PATH is not a symlink."
  (and (symlink? path) (readlink path)))

;;; ---------------------------------------------------------------------------
;;; The rm and ln the bash ran, in Guile
;;; ---------------------------------------------------------------------------

;;; A failed removal or symlink ended the bash (set -e) with status 1.  These
;;; raise 'fix-iso-failure with the message; fix-iso-artifacts prints it on
;;; stderr and returns 1.
(define (fail fmt . args)
  (throw 'fix-iso-failure (apply format #f fmt args)))

(define (system-error-reason args)
  "The strerror text of a 'system-error's ARGS: (key subr message
message-args (errno))."
  (let* ((rest (and (= (length args) 5) (list-ref args 4)))
         (errno (and (pair? rest) (car rest))))
    (if (integer? errno) (strerror errno) "unknown error")))

(define (remove-file path)
  "rm -f PATH: remove a file or symlink; a missing PATH is not an error."
  (catch 'system-error
    (lambda () (delete-file path))
    (lambda args
      (when (exists-or-link? path)
        (fail "cannot remove '~a': ~a" path (system-error-reason args))))))

(define (exists-or-link? path) (and (file-type path #f) #t))

(define (remove-tree path)
  "rm -rf PATH: remove PATH and, if it is a real directory, everything under
it.  Symlinks are removed, never followed."
  (catch 'system-error
    (lambda ()
      (when (exists-or-link? path)
        (file-system-fold
         (lambda (name info result) #t)                       ; enter every dir
         (lambda (name info result) (delete-file name) result) ; leaf
         (lambda (name info result) result)                   ; down
         (lambda (name info result) (rmdir name) result)      ; up
         (lambda (name info result) result)                   ; skip
         (lambda (name info errno result)                     ; error
           (throw 'system-error "remove-tree" "~A" (list (strerror errno))
                  (list errno)))
         #t
         path)))
    (lambda args
      (fail "cannot remove '~a': ~a" path (system-error-reason args)))))

(define (make-symlink target path)
  "ln -sf TARGET PATH, after PATH has been removed (or never existed)."
  (catch 'system-error
    (lambda () (symlink target path))
    (lambda args
      (fail "cannot create symlink '~a' -> '~a': ~a"
            path target (system-error-reason args)))))

;;; ---------------------------------------------------------------------------
;;; chown -R root:root
;;; ---------------------------------------------------------------------------

(define (chown-tree-to-root path)
  "chown -R root:root PATH, as GNU chown does it by default with -R: the walk
does not follow symlinks, and a symlink's own owner is changed (lchown).  An
entry that fails does not stop the walk.  Returns #t if every entry changed,
#f otherwise."
  (define (lchown-root name info)
    ;; Guile has no lchown; chown-at with AT_SYMLINK_NOFOLLOW needs a port
    ;; on the parent directory.  Anything else is a plain chown.
    (false-if-exception
     (begin
       (if (eq? (stat:type info) 'symlink)
           (let ((parent (open (dirname name) O_RDONLY)))
             (dynamic-wind
               (lambda () #t)
               (lambda ()
                 (chown-at parent (basename name) 0 0 AT_SYMLINK_NOFOLLOW))
               (lambda () (close-port parent))))
           (chown name 0 0))
       #t)))
  (file-system-fold
   (lambda (name info ok?) #t)
   (lambda (name info ok?) (and (lchown-root name info) ok?))
   (lambda (name info ok?) (and (lchown-root name info) ok?))
   (lambda (name info ok?) ok?)
   (lambda (name info ok?) ok?)
   (lambda (name info errno ok?) #f)
   #t
   path))

;;; ---------------------------------------------------------------------------
;;; The script
;;; ---------------------------------------------------------------------------

(define (status kind message)
  "The bash status(): two spaces, MESSAGE, then the bracketed KIND."
  (format #t "  ~a: [~a]\n" message kind))

(define (fix-symlink path label target accept-type)
  "Steps 1 and 2 of the bash: make PATH (shown as LABEL) a symlink to TARGET.
ACCEPT-TYPE is the type the bash replaced with rm then ln: 'directory for
/var/run (rm -rf), 'regular for /etc/mtab (rm -f)."
  (cond
   ((symlink? path)
    (let ((current (readlink path)))
      (if (string=? current target)
          (status "OK" (string-append label " symlink"))
          (begin
            (format #t "  Fixing ~a: wrong target (~a), fixing...\n" label current)
            (remove-file path)
            (make-symlink target path)
            (status "FIXED" (string-append label " symlink"))))))
   ((eq? (file-type path #t) accept-type)
    (format #t "  Fixing ~a: ~a, creating symlink...\n" label
            (if (eq? accept-type 'directory) "removing directory" "removing file"))
    (if (eq? accept-type 'directory) (remove-tree path) (remove-file path))
    (make-symlink target path)
    (status "FIXED" (string-append label " symlink")))
   ((not (exists? path))
    (format #t "  Creating ~a symlink...\n" label)
    (make-symlink target path)
    (status "OK" (string-append label " symlink")))
   (else
    (status "WARNING" (string-append label ": unexpected file type")))))

(define (verify-symlink path label target)
  "Step 5 of the bash: #t if PATH is a symlink to TARGET, printing the OK or
ERROR line."
  (if (equal? (link-target path) target)
      (begin
        (status "OK" (format #f "~a -> ~a symlink verified" label target))
        #t)
      (begin
        (status "ERROR" (string-append label " symlink verification failed"))
        #f)))

(define* (fix-iso-artifacts #:key (root "") (chown-tree chown-tree-to-root))
  "The whole script.  ROOT (default \"\", the real filesystem) prefixes every
path the tool looks at or changes; the tests point it at a temporary
directory.  CHOWN-TREE is called with the /var/guix path and returns true on
success.  Returns the exit status instead of exiting."
  (display banner)
  (let ((prefix (cond
                 ((and (directory? (string-append root "/mnt/etc"))
                       (directory? (string-append root "/mnt/var")))
                  (display "Running from ISO: fixing files in /mnt\n")
                  "/mnt")
                 ((regular-file? (string-append root "/etc/config.scm"))
                  (display "Running on installed system: fixing files in /\n")
                  "")
                 (else #f))))
    (if (not prefix)
        (begin (display no-prefix-message) 1)
        (catch 'fix-iso-failure
          (lambda () (fix-iso-artifacts-in (string-append root prefix)
                                           (string-null? prefix)
                                           chown-tree))
          (lambda (key message)
            (force-output (current-output-port))
            (format (current-error-port) "fix-iso-artifacts: ~a\n" message)
            1)))))

(define (fix-iso-artifacts-in base installed? chown-tree)
  "Steps 1 to 5 and the closing text, with BASE = ROOT + PREFIX."
  (let ((var-run (string-append base "/var/run"))
        (mtab (string-append base "/etc/mtab"))
        (var-guix (string-append base "/var/guix")))
    (display "\nFixing filesystem invariants...\n\n")
    (fix-symlink var-run "/var/run" var-run-target 'directory)
    (fix-symlink mtab "/etc/mtab" mtab-target 'regular)
    (display "\nRemoving ISO artifacts...\n")
    (for-each (lambda (relative)
                (let ((artifact (string-append base relative)))
                  (if (exists? artifact)
                      (begin
                        (remove-tree artifact)
                        (status "OK" (string-append "Removed: " artifact)))
                      (status "SKIP" (string-append "Not found: " artifact)))))
              iso-artifacts)
    (when (directory? var-guix)
      (display "\nFixing /var/guix ownership...\n")
      (if (chown-tree var-guix)
          (status "OK" "/var/guix ownership")
          (status "WARNING" "/var/guix ownership (may need root)")))
    (display "\nVerifying fixes...\n\n")
    (if (and (verify-symlink var-run "/var/run" var-run-target)
             (verify-symlink mtab "/etc/mtab" mtab-target))
        (begin
          (display complete-message)
          (display (if installed?
                       "You may want to reboot to ensure all services start correctly.\n"
                       "You can now continue with your installation or reboot.\n"))
          (newline)
          0)
        1)))

(define (main args)
  (exit (fix-iso-artifacts)))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
