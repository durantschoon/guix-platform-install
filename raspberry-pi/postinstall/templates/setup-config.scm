#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; setup-config.scm --- Set up /boot/config.txt for the Raspberry Pi model
;;;
;;; Copies config-<model>.txt from this directory to /boot/config.txt,
;;; backing up the existing file first.  With no argument the model is read
;;; from /proc/device-tree/model.
;;; Purpose and design notes:
;;;   raspberry-pi/postinstall/templates/setup-config_purpose.txt
;;;
;;; Usage: ./setup-config.scm [pi3|pi4|pi5]

(use-modules (ice-9 rdelim)
             (rnrs io ports))

;;; This file's directory (the bash SCRIPT_DIR), where the templates live.
(define setup-config-script-dir
  (let ((file (current-filename)))
    (if file (canonicalize-path (dirname file)) (getcwd))))

;;; Colours (the bash RED/GREEN/YELLOW/BLUE/NC, \033 there, ESC here).
(define color-red "\x1b[0;31m")
(define color-green "\x1b[0;32m")
(define color-yellow "\x1b[1;33m")
(define color-blue "\x1b[0;34m")
(define color-none "\x1b[0m")

(define (echo-e text)
  "Print TEXT and a newline as `echo -e' does: backslash escapes are
interpreted (\\a \\b \\e \\E \\f \\n \\r \\t \\v \\\\ \\0NNN \\xHH), and \\c
ends the output."
  (define (octal-digit? c) (and (char>=? c #\0) (char<=? c #\7)))
  (define (hex-digit? c) (char-set-contains? char-set:hex-digit c))
  (define (take-while pred chars limit)
    (let loop ((chars chars) (acc '()) (n 0))
      (if (and (pair? chars) (< n limit) (pred (car chars)))
          (loop (cdr chars) (cons (car chars) acc) (+ n 1))
          (values (list->string (reverse acc)) chars))))
  (let loop ((chars (string->list text)))
    (cond
     ((null? chars) (newline))
     ((and (char=? (car chars) #\\) (pair? (cdr chars)))
      (let ((c (cadr chars)) (rest (cddr chars)))
        (case c
          ((#\a) (display #\alarm) (loop rest))
          ((#\b) (display #\backspace) (loop rest))
          ((#\e #\E) (display #\esc) (loop rest))
          ((#\f) (display #\page) (loop rest))
          ((#\n) (display #\newline) (loop rest))
          ((#\r) (display #\return) (loop rest))
          ((#\t) (display #\tab) (loop rest))
          ((#\v) (display #\vtab) (loop rest))
          ((#\\) (display #\\) (loop rest))
          ((#\c) #t)                    ; \c: no further output, no newline
          ((#\0)
           (call-with-values (lambda () (take-while octal-digit? rest 3))
             (lambda (digits rest)
               (display (integer->char
                         (if (string-null? digits) 0 (string->number digits 8))))
               (loop rest))))
          ((#\x)
           (call-with-values (lambda () (take-while hex-digit? rest 2))
             (lambda (digits rest)
               (if (string-null? digits)
                   (begin (display "\\x") (loop rest))
                   (begin (display (integer->char (string->number digits 16)))
                          (loop rest))))))
          (else (display #\\) (display c) (loop rest)))))
     (else (display (car chars)) (loop (cdr chars))))))

(define (print-status message)
  (echo-e (string-append color-blue "[INFO]" color-none " " message)))
(define (print-success message)
  (echo-e (string-append color-green "[SUCCESS]" color-none " " message)))
(define (print-warning message)
  (echo-e (string-append color-yellow "[WARNING]" color-none " " message)))
(define (print-error message)
  (echo-e (string-append color-red "[ERROR]" color-none " " message)))

(define (show-usage program)
  (format #t "Usage: ~a [pi3|pi4|pi5]\n\n" program)
  (display "This script copies the appropriate config.txt template for your Raspberry Pi model.

Arguments:
  pi3    - Raspberry Pi 3 (BCM2837, 1GB RAM)
  pi4    - Raspberry Pi 4 (BCM2711, 2GB/4GB/8GB RAM)
  pi5    - Raspberry Pi 5 (BCM2712, 4GB/8GB RAM)

Examples:
")
  (format #t "  ~a pi4    # Setup for Raspberry Pi 4\n" program)
  (format #t "  ~a pi5    # Setup for Raspberry Pi 5\n" program))

(define (regular-file? path)
  "bash `[ -f PATH ]'."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'regular))))

(define (directory? path)
  "bash `[ -d PATH ]'."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'directory))))

(define* (detect-pi-model #:key (root ""))
  "\"pi3\", \"pi4\" or \"pi5\" from ROOT/proc/device-tree/model, else
\"unknown\"."
  (let ((model-file (string-append root "/proc/device-tree/model")))
    (if (not (regular-file? model-file))
        "unknown"
        (let ((model (or (false-if-exception
                          (call-with-input-file model-file get-string-all
                            #:encoding "ISO-8859-1"))
                         "")))
          (cond ((string-contains model "Raspberry Pi 3") "pi3")
                ((string-contains model "Raspberry Pi 4") "pi4")
                ((string-contains model "Raspberry Pi 5") "pi5")
                (else "unknown"))))))

(define (copy-file/cp from to)
  "copy-file, reporting a failure the way `cp' would.  True on success."
  (catch 'system-error
    (lambda () (copy-file from to) #t)
    (lambda args
      (format (current-error-port) "cp: cannot copy '~a' to '~a': ~a\n"
              from to (strerror (system-error-errno args)))
      #f)))

(define* (copy-config model #:key (root "") (script-dir setup-config-script-dir))
  "Copy SCRIPT-DIR/config-MODEL.txt to ROOT/boot/config.txt, backing up the
existing file.  Return the exit status."
  (let ((source-file (string-append script-dir "/config-" model ".txt"))
        (boot-dir (string-append root "/boot"))
        (target-file (string-append root "/boot/config.txt"))
        (model-name (string-upcase model)))
    (cond
     ((not (regular-file? source-file))
      (print-error (string-append "Config template not found: " source-file))
      1)
     ((not (directory? boot-dir))
      (print-error "Boot directory not found. Are you running this on a Raspberry Pi?")
      1)
     (else
      (let ((backed-up?
             (or (not (regular-file? target-file))
                 (let ((backup-file
                        (string-append target-file ".backup."
                                       (strftime "%Y%m%d_%H%M%S"
                                                 (localtime (current-time))))))
                   (print-status (string-append
                                  "Backing up existing config.txt to " backup-file))
                   (copy-file/cp target-file backup-file)))))
        (if (not backed-up?)
            1
            (begin
              (print-status (string-append "Copying config for Raspberry Pi "
                                           model-name "..."))
              (if (not (copy-file/cp source-file target-file))
                  1
                  (begin
                    (print-success (string-append "Config.txt updated for Raspberry Pi "
                                                  model-name))
                    (print-status "You may need to reboot for changes to take effect")
                    0)))))))))

(define* (setup-config program args #:key (root "")
                       (script-dir setup-config-script-dir))
  "The bash main.  PROGRAM is the name shown in the usage ($0); ARGS are the
arguments after it.  Return the exit status."
  (cond
   ((= (length args) 1)
    (let ((arg (car args)))
      (cond
       ((member arg '("pi3" "pi4" "pi5"))
        (copy-config arg #:root root #:script-dir script-dir))
       ((member arg '("-h" "--help" "help"))
        (show-usage program)
        0)
       (else
        (print-error (string-append "Invalid model: " arg))
        (show-usage program)
        1))))
   ((null? args)
    (print-status "No model specified, attempting to auto-detect...")
    (let ((model (detect-pi-model #:root root)))
      (if (string=? model "unknown")
          (begin
            (print-warning "Could not auto-detect Raspberry Pi model")
            (newline)
            (show-usage program)
            1)
          (begin
            (print-status (string-append "Detected Raspberry Pi model: "
                                         (string-upcase model)))
            (copy-config model #:root root #:script-dir script-dir)))))
   (else
    (print-error "Too many arguments")
    (show-usage program)
    1)))

(define (main args)
  (exit (setup-config (car args) (cdr args))))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
