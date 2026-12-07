#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; clean-install.scm --- Remove installer artifacts before a clean reinstall
;;;
;;; Run from the Guix ISO before re-running the installer.  The bootstrap
;;; installer delivers this file as /root/clean-install.scm.
;;; Purpose and design notes: lib/clean-install_purpose.txt
;;;
;;; Usage: /root/clean-install.scm   (asks for confirmation on /dev/tty)

(use-modules (ice-9 rdelim)
             (srfi srfi-1))

;;; The files removed, grouped under the heading printed before each group.
;;; Absolute paths; every one is prefixed with ROOT when it is touched.
(define clean-install-groups
  '(("=== Configuration Files ==="
     "/mnt/etc/config.scm"
     "/tmp/channels.scm")
    ("=== Bootstrap Scripts ==="
     "/root/bootstrap-installer.sh"
     "/root/bootstrap.sh")
    ("=== Compiled Binaries and Helper Scripts ==="
     "/root/run-remote-steps"
     "/root/guix-init-time-machine.sh"
     "/root/recovery-complete-install"
     "/root/recovery-complete-install.sh")
    ("=== Installation Logs ==="
     "/tmp/guix-install.log")))

(define clean-install-banner
  "=== Guix Installer Cleanup ===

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

(define clean-install-next-steps
  "[OK] Cleanup complete!

Next steps:
  1. Download the latest bootstrap installer:
     curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh -o bootstrap-installer.sh

  2. Run the installer with your platform:
     bash bootstrap-installer.sh framework-dual

  3. The installer will download fresh source code and compile a new binary

")

(define (regular-file? path)
  "True when PATH is a regular file, following symlinks (bash `[ -f ]')."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'regular))))

(define (read-reply port)
  "Read one line from PORT the way `read -r' with no variable name fills
REPLY: no backslash processing and no whitespace trimming.  Return the line,
or #f when the input ends before a newline (read fails, so `set -e' exits)."
  (let ((line+delim (read-line port 'split)))
    (if (eof-object? (cdr line+delim))
        #f
        (car line+delim))))

(define (confirmed? reply)
  "The bash test: lowercase REPLY matches ^(y|yes)$."
  (and (member (string-downcase reply) '("y" "yes")) #t))

(define (remove-if-exists path)
  "Remove PATH when it is a regular file.  Print the bash status line and
return 'removed or 'not-found."
  (if (regular-file? path)
      (begin
        (false-if-exception (delete-file path))
        (format #t "[REMOVED] ~a\n" path)
        'removed)
      (begin
        (format #t "[NOT FOUND] ~a\n" path)
        'not-found)))

(define* (clean-install #:key (root "") (input #f))
  "Ask for confirmation, then remove the installer artifacts under ROOT
(default \"\", the real filesystem).  INPUT is the port the answer is read
from; #f opens /dev/tty as the bash does.  Return the exit status."
  (display clean-install-banner)
  (let ((port (or input
                  (catch 'system-error
                    (lambda () (open-input-file "/dev/tty"))
                    (lambda args
                      (format (current-error-port) "/dev/tty: ~a\n"
                              (strerror (system-error-errno args)))
                      #f)))))
    (when (and port (isatty? port))
      (display "Continue with cleanup? [y/N] " (current-error-port))
      (force-output (current-error-port)))
    (let ((reply (and port (read-reply port))))
      (cond
       ((not reply) 1)
       (else
        (newline)
        (if (not (confirmed? reply))
            (begin (display "Cleanup cancelled.\n") 0)
            (begin
              (display "Starting cleanup...\n\n")
              (let* ((results
                      (append-map
                       (lambda (group)
                         (format #t "~a\n" (car group))
                         (let ((group-results
                                (map (lambda (path)
                                       (let ((full (string-append root path)))
                                         (cons (remove-if-exists full) full)))
                                     (cdr group))))
                           (newline)
                           group-results))
                       clean-install-groups))
                     (removed (filter-map (lambda (r)
                                            (and (eq? (car r) 'removed) (cdr r)))
                                          results))
                     (not-found (filter (lambda (r) (eq? (car r) 'not-found))
                                        results)))
                (display "=== Cleanup Summary ===\n")
                (format #t "Removed: ~a files\n" (length removed))
                (format #t "Not found: ~a files\n" (length not-found))
                (newline)
                (unless (null? removed)
                  (display "Files removed:\n")
                  (for-each (lambda (path) (format #t "  - ~a\n" path)) removed)
                  (newline))
                (display clean-install-next-steps)
                0))))))))

(define (main args)
  (exit (clean-install)))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
