#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; channel-utils.scm --- Channel management utilities for Guix installations
;;;
;;; Writes, shows, downloads and checks ~/.config/guix/channels.scm.
;;; Purpose and design notes: lib/channel-utils_purpose.txt
;;;
;;; Usage: lib/channel-utils.scm <command> [args...]
;;;   status | setup-default | download <url> [branch] [path] | validate
;;;   | interactive | help

(use-modules (ice-9 ftw)
             (ice-9 rdelim)
             (rnrs bytevectors)
             (rnrs io ports)
             (srfi srfi-1))

;;; Colours for output (the bash RED/GREEN/YELLOW/BLUE/NC).
(define color-red "\x1b[0;31m")
(define color-green "\x1b[0;32m")
(define color-yellow "\x1b[1;33m")
(define color-blue "\x1b[0;34m")
(define color-none "\x1b[0m")

(define (info message) (format #t "~a[INFO]~a ~a\n" color-blue color-none message))
(define (success message) (format #t "~a[OK]~a ~a\n" color-green color-none message))
(define (warn message) (format #t "~a[WARN]~a ~a\n" color-yellow color-none message))
(define (error-line message) (format #t "~a[ERROR]~a ~a\n" color-red color-none message))

;;; The channels.scm setup-default writes, byte for byte (echo adds the
;;; final newline).
(define default-channels-text
  "(cons* (channel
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

(define (guix-config-dir) (string-append (getenv "HOME") "/.config/guix"))
(define (channels-file) (string-append (guix-config-dir) "/channels.scm"))

(define (regular-file? path)
  "bash `[[ -f PATH ]]'."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'regular))))

(define (mkdir-p dir)
  "mkdir -p DIR."
  (unless (or (string-null? dir) (file-exists? dir))
    (mkdir-p (dirname dir))
    (false-if-exception (mkdir dir))))

(define (delete-tree path)
  "rm -rf PATH, never following symlinks."
  (let ((info (false-if-exception (lstat path))))
    (when info
      (if (eq? (stat:type info) 'directory)
          (begin
            (for-each (lambda (name) (delete-tree (string-append path "/" name)))
                      (or (scandir path (lambda (n) (not (member n '("." "..")))))
                          '()))
            (false-if-exception (rmdir path)))
          (false-if-exception (delete-file path))))))

(define (cat file)
  "Copy FILE's bytes to the current output port, as `cat' does."
  (put-bytevector (current-output-port)
                  (call-with-input-file file get-bytevector-all #:binary #t)))

(define (show-channel-status)
  (display "\n=== Channel Status ===\n")
  (let ((file (channels-file)))
    (if (regular-file? file)
        (begin
          (format #t "Channels file: ~a\n\n" file)
          (display "Current channel configuration:\n")
          (cat file)
          (newline))
        (begin
          (warn "No channels.scm found - using default channels only")
          (format #t "Location: ~a\n" file))))
  0)

(define (setup-default-channels)
  (display "\n=== Setting up Default Channels ===\n")
  (mkdir-p (guix-config-dir))
  (call-with-output-file (channels-file)
    (lambda (port) (display default-channels-text port)))
  (success "Default channels configured (nonguix + official)")
  (info (string-append "Channels file: " (channels-file)))
  0)

(define* (download-user-channels repo-url branch path #:key (root ""))
  "Clone REPO-URL at BRANCH into a temporary directory under ROOT/tmp and
copy its channels.scm (PATH/channels.scm, else one of three fallback
locations) to ~/.config/guix.  Return the exit status."
  (display "\n=== Downloading Channels from Repository ===\n")
  (format #t "Repository: ~a\nBranch: ~a\nPath: ~a\n\n" repo-url branch path)
  (let ((temp-dir (string-append root "/tmp/guix-channels-"
                                 (number->string (getpid)))))
    (mkdir-p temp-dir)
    ;; The bash removed the clone from an EXIT trap.
    (dynamic-wind
      (const #t)
      (lambda ()
        (info "Cloning channel repository...")
        (force-output (current-output-port))
        (if (not (eqv? 0 (status:exit-val
                          (system* "git" "clone" "--branch" branch "--depth" "1"
                                   repo-url temp-dir))))
            (begin
              (error-line (string-append "Failed to clone repository: " repo-url))
              1)
            (let* ((first-choice (string-append temp-dir "/" path "/channels.scm"))
                   (alternatives
                    (map (lambda (p) (string-append temp-dir p))
                         '("/channels.scm" "/config/channels.scm"
                           "/.config/guix/channels.scm")))
                   (found (find regular-file? (cons first-choice alternatives))))
              (if (not found)
                  (begin
                    (error-line "channels.scm not found in repository")
                    (display "Tried locations:\n")
                    (for-each (lambda (p) (format #t "  - ~a\n" p))
                              (cons first-choice alternatives))
                    1)
                  (begin
                    (mkdir-p (guix-config-dir))
                    (if (not (catch 'system-error
                               (lambda () (copy-file found (channels-file)) #t)
                               (lambda args
                                 (format (current-error-port) "cp: ~a\n"
                                         (strerror (system-error-errno args)))
                                 #f)))
                        (begin (error-line "Failed to copy channels.scm") 1)
                        (begin
                          (success (string-append "Channels configured from: "
                                                  repo-url))
                          (info (string-append "Channels file: " (channels-file)))
                          (display "\nChannel configuration:\n")
                          (cat (channels-file))
                          0)))))))
      (lambda () (delete-tree temp-dir)))))

(define (validate-channels)
  (display "\n=== Validating Channel Configuration ===\n")
  (let ((file (channels-file)))
    (if (not (regular-file? file))
        (warn "No channels.scm found - will use default channels")
        (begin
          (info (string-append "Checking channels file: " file))
          (display "\nChannel configuration:\n")
          (cat file)
          (newline)
          (info "Validating channel configuration...")
          (if (guix-describe-succeeds?)
              (success "Channel configuration is valid")
              (begin
                (warn "Channel validation failed - this is expected on ISO")
                (info "Channels will be validated during system init"))))))
  0)

(define (guix-describe-succeeds?)
  "Run `guix describe --format=channels' with its output and errors
discarded (read and dropped through a pipe).  True on exit status 0."
  (let* ((ends (pipe))
         (read-end (car ends))
         (write-end (cdr ends))
         (pid (catch 'system-error
                (lambda ()
                  (spawn "guix" '("guix" "describe" "--format=channels")
                         #:output write-end #:error write-end))
                (lambda args #f))))
    (close-port write-end)
    (get-bytevector-all read-end)
    (close-port read-end)
    (and pid
         (let ((status (cdr (waitpid pid))))
           (eqv? 0 (status:exit-val status))))))

(define (read-variable port)
  "Read one line from PORT the way `read VAR' (no -r) does: a backslash
quotes the next character and a trailing backslash continues the line;
leading and trailing blanks are trimmed.  Return the value, or #f when the
input ends before a newline (read fails, so `set -e' exits)."
  (let loop ((acc ""))
    (let* ((line+delim (read-line port 'split))
           (line (car line+delim)))
      (if (eof-object? (cdr line+delim))
          #f
          (let* ((text (if (eof-object? line) "" line))
                 (continued? (let count ((i (- (string-length text) 1)) (n 0))
                               (if (and (>= i 0)
                                        (char=? (string-ref text i) #\\))
                                   (count (- i 1) (+ n 1))
                                   (odd? n))))
                 (body (if continued?
                           (substring text 0 (- (string-length text) 1))
                           text))
                 (joined (string-append acc body)))
            (if continued?
                (loop joined)
                (string-trim-both (unescape-backslashes joined)
                                  (char-set #\space #\tab))))))))

(define (unescape-backslashes text)
  "Drop each unquoted backslash and keep the character after it."
  (let loop ((chars (string->list text)) (out '()))
    (cond ((null? chars) (list->string (reverse out)))
          ((and (char=? (car chars) #\\) (pair? (cdr chars)))
           (loop (cddr chars) (cons (cadr chars) out)))
          ((char=? (car chars) #\\) (loop (cdr chars) out))
          (else (loop (cdr chars) (cons (car chars) out))))))

(define (prompt port text)
  "`read -p TEXT': the prompt goes to stderr, and only when PORT is a terminal."
  (when (isatty? port)
    (display text (current-error-port))
    (force-output (current-error-port))))

(define* (interactive-setup #:key (root "") (input (current-input-port)))
  (display "\n=== Interactive Channel Configuration ===\n\n")
  (display "1) Use default channels (nonguix + official)\n")
  (display "2) Download channels from your Git repository\n")
  (display "3) Skip channel configuration\n\n")
  (prompt input "Choose option [1-3]: ")
  (let ((choice (read-variable input)))
    (cond
     ((not choice) 1)
     ((string=? choice "1") (setup-default-channels))
     ((string=? choice "2")
      (let* ((repo-url (begin (prompt input "Enter your channel repository URL: ")
                              (read-variable input)))
             (branch (and repo-url
                          (begin (prompt input "Enter branch/tag [main]: ")
                                 (read-variable input))))
             (path (and branch
                        (begin (prompt input "Enter path within repo [channels/]: ")
                               (read-variable input)))))
        (if (not path)
            1
            (download-user-channels repo-url
                                    (if (string-null? branch) "main" branch)
                                    (if (string-null? path) "channels/" path)
                                    #:root root))))
     ((string=? choice "3") (info "Skipping channel configuration") 0)
     (else (error-line "Invalid choice") 1))))

(define (show-help program)
  (display "Guix Channel Management Utilities\n\n")
  (format #t "Usage: ~a <command> [args...]\n\n" program)
  (display "Commands:
  status          Show current channel status
  setup-default   Set up default channels (nonguix + official)
  download <url> [branch] [path]  Download channels from Git repository
  validate        Validate current channel configuration
  interactive     Interactive channel setup
  help            Show this help message

Examples:
")
  (format #t "  ~a status\n" program)
  (format #t "  ~a setup-default\n" program)
  (format #t "  ~a download https://github.com/user/channels main config/\n" program)
  (format #t "  ~a interactive\n" program)
  0)

(define* (channel-utils program args #:key (root "") (input (current-input-port)))
  "Dispatch ARGS (the command-line arguments after the program name) as
the bash main did.  PROGRAM is the name shown in the help ($0).  Return the
exit status."
  (define (arg n default)
    "bash ${N:-DEFAULT}: argument N (1-based), or DEFAULT when unset or empty."
    (if (and (> (length args) (- n 1))
             (not (string-null? (list-ref args (- n 1)))))
        (list-ref args (- n 1))
        default))
  (let ((command (arg 1 "help")))
    (cond
     ((string=? command "status") (show-channel-status))
     ((string=? command "setup-default") (setup-default-channels))
     ((string=? command "download")
      (if (< (length args) 2)
          (begin
            (error-line (string-append "Usage: " program
                                       " download <repo-url> [branch] [path]"))
            1)
          (download-user-channels (list-ref args 1) (arg 3 "main")
                                  (arg 4 "channels/") #:root root)))
     ((string=? command "validate") (validate-channels))
     ((string=? command "interactive") (interactive-setup #:root root #:input input))
     (else (show-help program)))))

(define (main args)
  (exit (channel-utils (car args) (cdr args))))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
