#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; verify-postinstall.scm --- Verify postinstall scripts against SOURCE_MANIFEST.txt
;;;
;;; Run from the top of a downloaded copy of the repository, after the
;;; postinstall scripts are on disk, to check their integrity.  Paths are
;;; relative to the current directory.
;;; Purpose and design notes: lib/verify-postinstall_purpose.txt
;;;
;;; Usage: lib/verify-postinstall.scm

(use-modules (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (srfi srfi-1))

(define verify-postinstall-manifest-url
  "https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/SOURCE_MANIFEST.txt")

;;; Status marks, as the bash printed them.  Written as escapes so the file
;;; stays ASCII: U+2713 CHECK MARK, U+2717 BALLOT X, U+2298 CIRCLED DIVISION
;;; SLASH.
(define mark-ok "\u2713")
(define mark-bad "\u2717")
(define mark-skip "\u2298")

;;; Platforms whose postinstall/customize.scm is checked, in the bash order.
(define verify-postinstall-platforms
  '("cloudzy" "framework" "framework-dual" "raspberry-pi"))

(define (command-output program . args)
  "Run PROGRAM (found through PATH) with ARGS.  Return (stdout . exit-code);
the exit code is 127 when PROGRAM cannot be started."
  (catch 'system-error
    (lambda ()
      (let* ((port (apply open-pipe* OPEN_READ program args))
             (text (read-string port))
             (status (close-pipe port)))
        (cons text (or (status:exit-val status) 128))))
    (lambda args (cons "" 127))))

(define (strip-trailing-newlines text)
  "What $(...) does to command output."
  (string-trim-right text #\newline))

(define (first-field line)
  "awk '{print $1}': the first blank-separated field, or \"\"."
  (let ((fields (string-tokenize line (char-set-complement
                                       (char-set #\space #\tab)))))
    (if (null? fields) "" (car fields))))

(define (regular-file? path)
  "bash `[ -f PATH ]'."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'regular))))

(define (manifest-expected-hash manifest-lines section file)
  "The bash pipeline
  grep -A 100 \"^## SECTION\" | grep \"FILE\" | awk '{print $1}' | head -1
over MANIFEST-LINES.  SECTION and FILE are basic regular expressions, as
grep reads them, and FILE matches anywhere in the line.  Return the hash
string, \"\" when nothing matches."
  (let* ((header-rx (make-regexp (string-append "^## " section) regexp/basic))
         (file-rx (make-regexp file regexp/basic))
         (lines (list->vector manifest-lines))
         (count (vector-length lines))
         ;; Indices printed by grep -A 100: each header line and the 100
         ;; lines after it.
         (in-context?
          (let ((flags (make-vector count #f)))
            (do ((i 0 (+ i 1))) ((= i count) flags)
              (when (regexp-exec header-rx (vector-ref lines i))
                (do ((j i (+ j 1))) ((or (= j count) (> j (+ i 100))))
                  (vector-set! flags j #t)))))))
    (let loop ((i 0))
      (cond ((= i count) "")
            ((and (vector-ref in-context? i)
                  (regexp-exec file-rx (vector-ref lines i)))
             (first-field (vector-ref lines i)))
            (else (loop (+ i 1)))))))

(define (file-sha256 file)
  "SHA-256 of FILE as sha256sum prints it (first field), or \"\" on failure."
  (first-field (car (command-output "sha256sum" file))))

(define (verify-file manifest-lines file section)
  "Check FILE against SECTION of the manifest.  Print one status line (three
on a mismatch).  Return #t unless the hash differs."
  (cond
   ((not (regular-file? file))
    (format #t "  ~a ~a (not found, skipping)\n" mark-skip file)
    #t)
   (else
    (let ((expected (manifest-expected-hash manifest-lines section file)))
      (if (string-null? expected)
          (begin
            (format #t "  ~a ~a (not in manifest, skipping)\n" mark-skip file)
            #t)
          (let ((actual (file-sha256 file)))
            (if (string=? actual expected)
                (begin (format #t "  ~a ~a\n" mark-ok file) #t)
                (begin
                  (format #t "  ~a ~a (checksum mismatch!)\n" mark-bad file)
                  (format #t "    Expected: ~a\n" expected)
                  (format #t "    Got:      ~a\n" actual)
                  #f))))))))

(define* (verify-postinstall #:key (url verify-postinstall-manifest-url))
  "Download the manifest with curl and verify the postinstall scripts under
the current directory.  Return the exit status: 1 when the download fails
or at the first mismatch (where `set -e' stopped the bash), else 0."
  (display "=== Postinstall Script Verification ===\n\n")
  (display "Downloading manifest...\n")
  (let ((download (command-output "curl" "-fsSL" url)))
    (if (not (zero? (cdr download)))
        (begin
          (display "Error: Failed to download manifest from GitHub\n")
          1)
        (let ((manifest-lines
               (string-split (strip-trailing-newlines (car download)) #\newline)))
          (display "Manifest downloaded successfully\n\n")
          (display "Verifying Guile library scripts...\n")
          (if (not (verify-file manifest-lines "lib/guile-config-helper.scm"
                                "Guile Library Scripts"))
              1
              (begin
                (newline)
                (display "Verifying postinstall customize scripts...\n")
                (if (not (every
                          (lambda (platform)
                            (let ((menu (string-append platform
                                                       "/postinstall/customize.scm")))
                              (or (not (regular-file? menu))
                                  (verify-file manifest-lines menu
                                               "Post-Install Customization Scripts"))))
                          verify-postinstall-platforms))
                    1
                    (begin
                      (newline)
                      (display "=== Verification Complete ===\n\n")
                      (format #t "If all files show ~a, your postinstall scripts are verified.\n"
                              mark-ok)
                      (format #t "If any show ~a, re-download those files or check for updates.\n"
                              mark-bad)
                      0))))))))

(define (main args)
  ;; The marks are UTF-8 bytes in the bash output, whatever the locale.
  (set-port-encoding! (current-output-port) "UTF-8")
  (exit (verify-postinstall)))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
