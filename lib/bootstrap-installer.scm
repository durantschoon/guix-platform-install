#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; bootstrap-installer.scm --- Download, verify, build and run the installer
;;;
;;; Run on the Guix ISO.  Users start it through lib/bootstrap-installer.sh,
;;; a small bash forwarder that downloads this file from the same repository
;;; and ref and runs it with guile:
;;;
;;;   curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh | bash -s -- <platform>
;;;
;;; Steps: download the repository tarball, check every file listed in its
;;; SOURCE_MANIFEST.txt, show the manifest hash and ask the user on /dev/tty
;;; whether it matches what they recorded, check this running file against
;;; the manifest, copy the recovery tools to /root, build run-remote-steps
;;; with go and run it.
;;; Purpose and design notes: lib/bootstrap-installer_purpose.txt
;;;
;;; Usage: bootstrap-installer.scm [platform] [--channel-repo URL]
;;;                                [--channel-branch BRANCH] [--channel-path PATH]
;;; Environment: GUIX_INSTALL_REPO, GUIX_INSTALL_REF, GUIX_PLATFORM, USEBIGFONT

(use-modules (ice-9 ftw)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (srfi srfi-1))

;;; ---------------------------------------------------------------------------
;;; Data
;;; ---------------------------------------------------------------------------

(define default-repository "durantschoon/guix-platform-install")
(define default-reference "main")

;;; The platforms run-remote-steps.go handles; a positional argument must
;;; name one of them.
(define known-platforms '("cloudzy" "framework" "framework-dual"))

;;; Absolute paths; each is prefixed with ROOT when touched.
(define console-font-directory "/run/current-system/profile/share/consolefonts")
(define go-cache-directory "/tmp/go-cache")
(define go-temp-directory "/tmp/go-tmp")
(define recovery-directory "/root")

;;; Copied to /root for manual recovery, in this order.
(define critical-scripts
  '("lib/clean-install.scm"
    "lib/verify-guix-install.scm"
    "tools/serve-logs.scm"))

;;; The manifest entry the running file is checked against.
(define self-manifest-entry "lib/bootstrap-installer.scm")

(define this-file (current-filename))

(define usage-lines
  "Set the platform with an argument or with the environment variable:
  curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh | bash -s -- <platform>
  curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh | GUIX_PLATFORM=<platform> bash
Platforms: cloudzy, framework, framework-dual
Flags: --channel-repo URL, --channel-branch BRANCH, --channel-path PATH
")

(define cdn-lag-lines
  "This likely means GitHub's CDN hasn't caught up with the latest push.
Wait a few minutes and try again, or check the repo on GitHub.
")

;;; ---------------------------------------------------------------------------
;;; Small helpers
;;; ---------------------------------------------------------------------------

(define (say . parts)
  "Print PARTS and a newline (bash `echo')."
  (for-each display parts)
  (newline))

(define (warn-line . parts)
  "Print PARTS and a newline on stderr."
  (let ((port (current-error-port)))
    (for-each (lambda (p) (display p port)) parts)
    (newline port)
    (force-output port)))

(define (bail status)
  "End the run with exit STATUS (bash `exit' or a `set -e' abort)."
  (throw 'bootstrap-exit status))

(define (regular-file? path)
  "bash `[[ -f PATH ]]': follows symlinks, true only for a regular file."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'regular))))

(define (directory? path)
  "bash `[[ -d PATH ]]'."
  (let ((info (false-if-exception (stat path))))
    (and info (eq? (stat:type info) 'directory))))

(define (mkdir-p dir)
  (unless (directory? dir)
    (unless (or (string-null? dir) (string=? dir "/"))
      (mkdir-p (dirname dir)))
    (mkdir dir)))

(define (delete-tree path)
  "rm -rf PATH."
  (let ((info (false-if-exception (lstat path))))
    (when info
      (if (eq? (stat:type info) 'directory)
          (begin
            (for-each (lambda (n) (delete-tree (string-append path "/" n)))
                      (or (scandir path (lambda (n) (not (member n '("." "..")))))
                          '()))
            (false-if-exception (rmdir path)))
          (false-if-exception (delete-file path))))))

(define (exit-code status)
  "The shell's exit code for a waitpid STATUS."
  (or (status:exit-val status)
      (+ 128 (or (status:term-sig status) 0))))

(define (run . args)
  "Run ARGS (a program found through PATH and its arguments) with the
current ports; return its exit code."
  (force-output (current-output-port))
  (exit-code (apply system* args)))

(define (with-stderr-discarded thunk)
  "Run THUNK with stderr sent to /dev/null (bash `2>/dev/null')."
  (let ((null (open-output-file "/dev/null")))
    (dynamic-wind
      (lambda () #f)
      (lambda () (with-error-to-port null thunk))
      (lambda () (close-port null)))))

(define* (capture args #:key (stdin-text #f))
  "bash `$(ARGS)': run ARGS, return (stdout-without-trailing-newlines . code).
STDIN-TEXT, when given, is fed to the program's stdin (`echo X | ARGS')."
  (define (go)
    (force-output (current-output-port))
    (let* ((port (apply open-pipe* OPEN_READ args))
           (text (read-string port))
           (code (exit-code (close-pipe port))))
      (cons (string-trim-right text #\newline) code)))
  (if stdin-text
      (let ((ends (pipe)))
        (display stdin-text (cdr ends))
        (close-port (cdr ends))
        (let ((result (with-input-from-port (car ends) go)))
          (close-port (car ends))
          result))
      (go)))

(define (first-field text)
  "awk '{print $1}'."
  (let ((fields (whitespace-fields text)))
    (if (null? fields) "" (car fields))))

(define (whitespace-fields text)
  (filter (lambda (s) (not (string-null? s)))
          (string-split (string-map (lambda (c) (if (char-whitespace? c) #\space c))
                                    text)
                        #\space)))

(define (file-sha256 path)
  "`sha256sum PATH | awk '{print $1}'' under pipefail: the hash, or the run
ends with sha256sum's status."
  (let ((result (capture (list "sha256sum" path))))
    (if (zero? (cdr result))
        (first-field (car result))
        (bail (cdr result)))))

(define (on-path? name)
  "bash `command -v NAME' for a program: an executable file in PATH."
  (any (lambda (dir)
         (let ((full (string-append (if (string-null? dir) "." dir) "/" name)))
           (and (regular-file? full) (access? full X_OK))))
       (string-split (or (getenv "PATH") "") #\:)))

(define (chmod+x path)
  "chmod +x PATH: add the execute bits the umask allows."
  (let* ((mask (umask))
         (mode (stat:perms (stat path))))
    (umask mask)
    (chmod path (logior mode (logand #o111 (lognot mask))))))

(define (strip-psf name)
  "sed 's/\\.psf.*$//': drop everything from the first \".psf\"."
  (let ((at (string-contains name ".psf")))
    (if at (substring name 0 at) name)))

(define (directory-names dir)
  "`ls DIR': the names not starting with a dot, sorted by the locale."
  (or (scandir dir (lambda (n) (not (string-prefix? "." n)))) '()))

(define (pad-right text width)
  (if (>= (string-length text) width)
      text
      (string-append text (make-string (- width (string-length text)) #\space))))

(define (pad-left text width)
  (if (>= (string-length text) width)
      text
      (string-append (make-string (- width (string-length text)) #\space) text)))

;;; ---------------------------------------------------------------------------
;;; Reading from the terminal, the way bash `read' does
;;; ---------------------------------------------------------------------------

(define (read-raw-line port)
  "`read -r' with no variable: the line without its newline, or #f when the
input ends before a newline (read fails)."
  (let ((line+delim (read-line port 'split)))
    (if (eof-object? (cdr line+delim)) #f (car line+delim))))

(define (read-cooked-line port)
  "`read VAR' without -r: a backslash quotes the next character, a trailing
backslash continues the line, and leading and trailing blanks are trimmed.
#f at end of input."
  (let loop ((acc ""))
    (let ((line (read-raw-line port)))
      (and line
           (let walk ((chars (string->list line)) (out '()))
             (cond
              ((null? chars)
               (string-trim-both (string-append acc (list->string (reverse out)))
                                 (char-set #\space #\tab #\newline)))
              ((and (char=? (car chars) #\\) (null? (cdr chars)))
               (loop (string-append acc (list->string (reverse out)))))
              ((char=? (car chars) #\\)
               (walk (cddr chars) (cons (cadr chars) out)))
              (else (walk (cdr chars) (cons (car chars) out)))))))))

(define (stty . args)
  "Run stty on /dev/tty; return (output . code)."
  (with-stderr-discarded
   (lambda () (capture (append (list "stty" "-F" "/dev/tty") args)))))

(define* (read-one-char port #:key (terminal? (isatty? port)))
  "`read -n 1 -r': one character, \"\" for a newline, #f at end of input.
On a terminal (TERMINAL?, default: PORT is a tty) the line discipline is
switched off for the one character, as bash does, so the answer needs no
Enter.  The saved mode is put back on every way out of the read: normal
return, a non-local exit (dynamic-wind), and Ctrl+C (a SIGINT handler
active only during the read restores the mode, puts the previous handler
back and exits 130, as bash does)."
  (let* ((saved (and terminal?
                     (let ((r (false-if-exception (stty "-g"))))
                       (and r (zero? (cdr r)) (car r)))))
         (raw? (and saved
                    (let ((r (false-if-exception (stty "-icanon" "min" "1" "time" "0"))))
                      (and r (zero? (cdr r))))))
         (previous-handler #f))
    (define (restore-mode)
      (when raw?
        (set! raw? #f)
        (false-if-exception (stty saved))))
    (define (reinstate-previous-handler)
      (when previous-handler
        (let ((previous previous-handler))
          (set! previous-handler #f)
          (sigaction SIGINT (car previous) (cdr previous)))))
    (let ((c (dynamic-wind
               (lambda ()
                 (when raw?
                   (set! previous-handler
                         (sigaction SIGINT
                                    (lambda (signal)
                                      (restore-mode)
                                      (reinstate-previous-handler)
                                      (exit 130))))))
               (lambda () (read-char port))
               (lambda ()
                 (reinstate-previous-handler)
                 (restore-mode)))))
      (cond
       ((eof-object? c) #f)
       ((char=? c #\newline) "")
       (else (string c))))))

(define (prompt port text)
  "bash `read -p TEXT': the prompt goes to stderr, only on a terminal."
  (when (isatty? port)
    (display text (current-error-port))
    (force-output (current-error-port))))

;;; ---------------------------------------------------------------------------
;;; Arguments
;;; ---------------------------------------------------------------------------

(define (argument-error first-line)
  (say first-line)
  (display usage-lines)
  (bail 1))

(define (parse-arguments args)
  "Return an alist with channel-repo, channel-branch, channel-path and
platform (#f when no positional argument names one)."
  (let loop ((args args)
             (settings `((channel-repo . "") (channel-branch . "main")
                         (channel-path . "") (platform . #f))))
    (define (set key value) (assq-set! (map (lambda (p) (cons (car p) (cdr p))) settings)
                                       key value))
    (cond
     ((null? args) settings)
     ((member (car args) '("--channel-repo" "--channel-branch" "--channel-path"))
      (when (null? (cdr args))
        (warn-line "bootstrap-installer: " (car args) ": missing value")
        (bail 1))
      (loop (cddr args)
            (set (cdr (assoc (car args) '(("--channel-repo" . channel-repo)
                                          ("--channel-branch" . channel-branch)
                                          ("--channel-path" . channel-path))))
                 (cadr args))))
     ((string-prefix? "-" (car args))
      (argument-error (string-append "Unknown argument: " (car args))))
     ((assq-ref settings 'platform)
      (argument-error (string-append "Only one platform argument is allowed: "
                                     (car args))))
     ((not (member (car args) known-platforms))
      (argument-error (string-append "Unknown platform: " (car args))))
     (else (loop (cdr args) (set 'platform (car args)))))))

;;; ---------------------------------------------------------------------------
;;; USEBIGFONT
;;; ---------------------------------------------------------------------------

(define (find-font font-dir name)
  "The font file for NAME in FONT-DIR: NAME.psf, NAME.psfu or NAME, else the
first `ls' entry matching ^NAME\\. whose name without .psf... is NAME.  #f
when there is none."
  (or (find regular-file?
            (map (lambda (suffix) (string-append font-dir "/" name suffix))
                 '(".psf" ".psfu" "")))
      (let ((rx (false-if-exception
                 (make-regexp (string-append "^" name "\\.") regexp/extended))))
        (and rx
             (let ((hit (find (lambda (f)
                                (and (regexp-exec rx f) (string=? (strip-psf f) name)))
                              (directory-names font-dir))))
               (and hit (string-append font-dir "/" hit)))))))

(define (set-font font-file)
  "sudo setfont FONT-FILE-without-.psf..., printing the bash result line."
  (let* ((base (strip-psf font-file))
         (code (with-stderr-discarded (lambda () (run "sudo" "setfont" base)))))
    (if (zero? code)
        (say "  [OK] Set font: " (basename base))
        (say "  [WARN] Could not set font (may need sudo)"))))

(define (large-font-names font-dir)
  "Base names of the fonts whose first two-digit number is 16 or more, in
`ls | sort -u' order, skipping README, readme and ERROR files."
  (filter-map
   (lambda (file)
     (and (not (any (lambda (s) (string-contains file s)) '("README" "readme" "ERROR")))
          (let* ((base (strip-psf file))
                 (m (string-match "[0-9][0-9]" base)))
            (and m
                 (>= (string->number (match:substring m) 10) 16)
                 base))))
   (delete-duplicates (directory-names font-dir))))

(define (bash-integer text)
  "TEXT (all digits) as bash arithmetic reads it: a leading 0 means octal.
#f, with bash's message on stderr, when an octal digit is out of range."
  (if (and (> (string-length text) 1) (char=? (string-ref text 0) #\0))
      (or (string->number text 8)
          (begin
            (warn-line "bootstrap-installer: [[: " text
                       ": value too great for base (error token is \"" text "\")")
            #f))
      (string->number text 10)))

(define (choose-font fonts read-port)
  "List FONTS in three columns and ask for a choice.  Return the chosen
base name, or \"\" to keep the current font.  Ends the run at end of input."
  (let* ((total (length fonts))
         (rows (quotient (+ total 2) 3)))
    (say "  Available large fonts (size >= 16):")
    (do ((row 0 (+ row 1))) ((= row rows))
      (display "    ")
      (do ((col 0 (+ col 1))) ((= col 3))
        (let ((idx (+ row (* col rows))))
          (when (< idx total)
            (display (pad-left (number->string (+ idx 1)) 2))
            (display ") ")
            (display (pad-right (list-ref fonts idx) 25)))))
      (newline))
    (newline)
    (say "    " (+ total 1) ") Keep current font (skip font change)")
    (newline)
    (let loop ()
      (let ((port (read-port)))
        (when port
          (prompt port (format #f "  Enter your choice [1-~a]: " (+ total 1))))
        (let ((choice (and port (read-cooked-line port))))
          (unless choice (bail 1))
          (cond
           ((not (string-match "^[0-9]+$" choice))
            (say "  Invalid input. Please enter a number")
            (loop))
           ((let ((n (bash-integer choice))) (and n (>= n 1) (<= n total)))
            (list-ref fonts (- (bash-integer choice) 1)))
           ((let ((n (bash-integer choice))) (and n (= n (+ total 1))))
            (say "  Keeping current font")
            "")
           (else
            (say "  Invalid choice. Please enter a number between 1 and "
                 (+ total 1))
            (loop))))))))

(define (current-console-font)
  "`showconsolefont 2>/dev/null | head -1 | awk '{print $NF}'', when
showconsolefont is on PATH and succeeds; \"\" (current font unknown)
otherwise.  The bash's pipefail and set -e ended the whole install when
showconsolefont failed; the font is cosmetic, so a failure now only means
the current font is unknown (fixed 2026-12-07)."
  (if (not (on-path? "showconsolefont"))
      ""
      (let ((result (with-stderr-discarded
                     (lambda () (capture (list "showconsolefont"))))))
        (if (not (zero? (cdr result)))
            ""
            (let* ((text (car result))
               (first-line (let ((nl (string-index text #\newline)))
                             (if nl (substring text 0 nl) text)))
               (fields (whitespace-fields first-line)))
              (cond
               ((string-null? first-line) "")
               ((null? fields) first-line)
               (else (last fields))))))))

(define (console-font-setup usebigfont font-dir read-port)
  "The bash USEBIGFONT block.  Return #t when the user was asked to choose
a font (bash STDIN_VERIFIED), #f otherwise.  With no font of size 16 or
more to offer, nobody is asked: it warns, keeps the current font and
returns #f, so the caller still runs its stdin check (the bash ended the
install there with `SELECTED_FONT: unbound variable'; fixed 2026-12-07)."
  (cond
   ((string=? usebigfont "0")
    (say "USEBIGFONT=0: Keeping current font (skipping font change)")
    (newline)
    #f)
   (else
    (say "Setting larger console font (USEBIGFONT enabled)...")
    (let* ((font-name (if (member usebigfont '("1" "yes" "true" "t"))
                          "solar24x32"
                          usebigfont))
           (verified #f))
      (if (not (directory? font-dir))
          (begin
            (say "  [WARN] Font directory not found: " font-dir)
            (say "  Font will be set after installation completes"))
          (let* ((found (find-font font-dir font-name))
                 (fallback
                  (and (not found)
                       (let ((psf (string-append font-dir "/solar24x32.psf"))
                             (psfu (string-append font-dir "/solar24x32.psfu")))
                         (cond ((regular-file? psf) psf)
                               ((regular-file? psfu) psfu)
                               (else #f)))))
                 (font-name (if fallback "solar24x32" font-name))
                 (font-file (or found fallback)))
            (when fallback
              (say "  [WARN] Font '" usebigfont "' not found, using default: solar24x32"))
            (cond
             (font-file
              (if (on-path? "setfont")
                  (set-font font-file)
                  (say "  [WARN] setfont command not found")))
             (else
              (let ((current (current-console-font)))
                (if (and (not (string-null? current))
                         (string-match "(24|32|36)" current))
                    (begin
                      (newline)
                      (say "  [INFO] Current font appears to be already large: " current)
                      (say "  Skipping font selection (already using a suitable font)")
                      (newline))
                    (let ((fonts (large-font-names font-dir)))
                      (newline)
                      (say "  [WARN] Font '" font-name "' not found in " font-dir)
                      (newline)
                      (if (null? fonts)
                          ;; Nothing to choose from: keep the font and go on
                          ;; (the bash crashed here under set -u).  verified
                          ;; stays #f, since nobody was asked anything.
                          (say "  [WARN] No console font of size 16 or more found; keeping the current font")
                          (begin
                            (say "  Please choose a font from the list below, or keep the current font:")
                            (newline)
                            (set! verified #t)
                            (let ((selected (choose-font fonts read-port)))
                              (unless (string-null? selected)
                                (let ((file (find-font font-dir selected)))
                                  (if (and file (on-path? "setfont"))
                                      (set-font file)
                                      (say "  [WARN] Could not set selected font"))))))))))))))
      (newline)
      verified))))

;;; ---------------------------------------------------------------------------
;;; Manifest
;;; ---------------------------------------------------------------------------

(define (manifest-entries path)
  "The (hash . file) pairs of the manifest at PATH, in order: lines starting
with # and empty lines skipped, fields split as awk does.  A last line
without a newline is not read (bash `while read')."
  (call-with-input-file path
    (lambda (port)
      (let loop ((acc '()))
        (let ((line (read-raw-line port)))
          (cond
           ((not line) (reverse acc))
           ((or (string-prefix? "#" line) (string-null? line)) (loop acc))
           (else
            (let ((fields (whitespace-fields line)))
              (loop (cons (cons (if (pair? fields) (car fields) "")
                                (if (and (pair? fields) (pair? (cdr fields)))
                                    (cadr fields)
                                    ""))
                          acc))))))))))

(define (verify-manifest-files entries)
  "Check each listed regular file; print [OK] or the mismatch and end."
  (for-each
   (lambda (entry)
     (let ((expected (car entry)) (file (cdr entry)))
       (when (regular-file? file)
         (let ((actual (file-sha256 file)))
           (unless (string=? actual expected)
             (say "ERROR: Checksum mismatch for " file)
             (say "  Expected: " expected)
             (say "  Got:      " actual)
             (newline)
             (display cdn-lag-lines)
             (bail 1))
           (say "[OK] " file)))))
   entries))

(define (self-check entries self)
  "Compare the running file SELF with the manifest's entry for
lib/bootstrap-installer.scm.  A missing entry counts as a mismatch."
  (let ((expected (or (any (lambda (e) (and (string=? (cdr e) self-manifest-entry)
                                            (car e)))
                           entries)
                      "(not in the manifest)"))
        (actual (if (and self (regular-file? self)) (file-sha256 self) "(unreadable)")))
    (if (string=? expected actual)
        (say "[OK] The running bootstrap matches " self-manifest-entry " in the manifest")
        (begin
          (say "ERROR: Checksum mismatch for the running bootstrap (" self-manifest-entry ")")
          (say "  Expected: " expected)
          (say "  Got:      " actual)
          (newline)
          (say "This likely means GitHub's CDN hasn't caught up with the latest push,")
          (say "or the bootstrap script and the tarball came from different refs.")
          (say "Wait a few minutes and try again, or check the repo on GitHub.")
          (bail 1)))))

(define (build-hash-to-words quiet?)
  "go build ./cmd/hash-to-words; #t on success."
  (let ((code (if quiet?
                  (with-stderr-discarded
                   (lambda () (run "go" "build" "-o" "hash-to-words" "./cmd/hash-to-words")))
                  (run "go" "build" "-o" "hash-to-words" "./cmd/hash-to-words"))))
    (and (zero? code)
         (begin (chmod+x "hash-to-words") #t))))

(define (manifest-words hash)
  "`echo HASH | ./hash-to-words 2>/dev/null'; a failure ends the run with
its status (set -e on the assignment)."
  (let ((result (with-stderr-discarded
                 (lambda () (capture (list "./hash-to-words")
                                     #:stdin-text (string-append hash "\n"))))))
    (unless (zero? (cdr result)) (bail (cdr result)))
    (car result)))

(define (confirm-manifest-hash read-port)
  "Show the manifest hash (and words) and ask on the terminal.  Ends the run
unless the answer is y or Y."
  (let* ((hash (file-sha256 "SOURCE_MANIFEST.txt"))
         (words (if (regular-file? "hash-to-words") (manifest-words hash) "")))
    (say "================================================================")
    (say "MANIFEST HASH VERIFICATION")
    (say "================================================================")
    (newline)
    (say "The manifest hash for this download is:")
    (say "  Hash: " hash)
    (unless (string-null? words)
      (say "  Words: " words)
      (let ((w (whitespace-fields words)))
        (when (< (length w) 3)
          ;; The bash indexed WORD_ARRAY[0..2]: `set -u' ended it, status 1.
          (warn-line "bootstrap-installer: WORD_ARRAY: unbound variable")
          (bail 1))
        (say "  Quick: " (string-join (list-head w 3) " ") " ... "
             (string-join (take-right w 3) " ")))
      (newline)
      (say "You can verify using either:")
      (say "  - Compare the hex hash above")
      (say "  - Compare the words above (easier to read aloud)"))
    (newline)
    (say "Before proceeding, you should verify this matches the expected hash")
    (say "from the repository documentation or a trusted source.")
    (newline)
    (let* ((port (read-port))
           (_ (when port (prompt port "Does this hash match what you expect? [y/N] ")))
           (reply (and port (read-one-char port))))
      (newline)
      (unless reply
        (say "ERROR: Cannot read from stdin")
        (bail 1))
      (unless (member reply '("y" "Y"))
        (say "Installation aborted by user")
        (bail 1)))))

;;; ---------------------------------------------------------------------------
;;; The whole run
;;; ---------------------------------------------------------------------------

(define* (bootstrap-installer args #:key (root "") (input #f) (self this-file))
  "Run the bootstrap with command-line ARGS.  ROOT (default \"\", the real
filesystem) prefixes the font directory, the go cache directories and
/root.  INPUT is the port answers are read from; #f opens /dev/tty as the
bash did.  SELF is the file checked against the manifest (default: this
file).  Return the exit status."
  (let ((saved-cwd (getcwd))
        (work-dir #f)
        (tty #f))
    (define (read-port)
      (or input
          tty
          (catch 'system-error
            (lambda () (set! tty (open-input-file "/dev/tty")) tty)
            (lambda err
              (warn-line "/dev/tty: " (strerror (system-error-errno err)))
              #f))))
    (catch 'bootstrap-exit
      (lambda ()
        (dynamic-wind
          (lambda () #f)
          (lambda ()
            (run-bootstrap args root read-port self
                           (lambda (dir) (set! work-dir dir))))
          (lambda ()
            (force-output (current-output-port))
            (false-if-exception (chdir saved-cwd))
            (when work-dir (delete-tree work-dir))
            (when tty (close-port tty)))))
      (lambda (key status) status))))

(define (run-bootstrap args root read-port self note-work-dir)
  (let* ((settings (parse-arguments args))
         (repository (or (getenv "GUIX_INSTALL_REPO") default-repository))
         (repository (if (string-null? repository) default-repository repository))
         (reference (let ((r (getenv "GUIX_INSTALL_REF")))
                      (if (or (not r) (string-null? r)) default-reference r)))
         (channel-repo (assq-ref settings 'channel-repo))
         (channel-branch (assq-ref settings 'channel-branch))
         (channel-path (assq-ref settings 'channel-path))
         (platform (or (assq-ref settings 'platform)
                       (let ((p (getenv "GUIX_PLATFORM")))
                         (if (or (not p) (string-null? p)) "cloudzy" p))))
         (usebigfont (or (getenv "USEBIGFONT") "")))
    (say "=== Guix Installer Bootstrap ===")
    (say "Repository: " repository)
    (say "Reference: " reference)
    (unless (string-null? channel-repo)
      (say "Channel Repository: " channel-repo)
      (say "Channel Branch: " channel-branch)
      (say "Channel Path: " channel-path))
    (newline)

    (let ((verified (and (not (string-null? usebigfont))
                         (console-font-setup usebigfont
                                             (string-append root console-font-directory)
                                             read-port))))
      (unless verified
        (say "Testing stdin availability...")
        (let ((port (read-port)))
          (when port (prompt port "Press Enter to continue (or Ctrl+C to abort): "))
          (unless (and port (read-raw-line port)) (bail 1)))
        (newline)))

    (let ((dir (false-if-exception
                (mkdtemp (string-append
                          (let ((t (getenv "TMPDIR")))
                            (if (or (not t) (string-null? t)) "/tmp" t))
                          "/tmp.XXXXXXXXXX")))))
      (unless dir
        (warn-line "mktemp: failed to create directory")
        (bail 1))
      (note-work-dir dir)
      (chdir dir))

    (say "Downloading repository...")
    (let ((url (string-append "https://github.com/" repository
                              "/archive/refs/heads/" reference ".tar.gz")))
      (unless (zero? (run "curl" "-k" "-fsSL" url "-o" "repo.tar.gz"))
        (say "Error: Failed to download repository")
        (bail 1)))

    (say "Extracting...")
    (let ((code (run "tar" "-xzf" "repo.tar.gz")))
      (unless (zero? code) (bail code)))
    (let ((trees (filter (lambda (n) (string-prefix? "guix-platform-install-" n))
                         (directory-names "."))))
      (cond
       ((null? trees)
        (warn-line "bootstrap-installer: cd: guix-platform-install-*: No such file or directory")
        (bail 1))
       ((pair? (cdr trees))
        (warn-line "bootstrap-installer: cd: too many arguments")
        (bail 1))
       ((not (directory? (car trees)))
        (warn-line "bootstrap-installer: cd: " (car trees) ": Not a directory")
        (bail 1))
       (else (chdir (car trees)))))

    (newline)
    (say "Building from: " repository " (" reference ")")
    (newline)

    (let ((cache (string-append root go-cache-directory))
          (temp (string-append root go-temp-directory)))
      (catch 'system-error
        (lambda () (mkdir-p cache) (mkdir-p temp))
        (lambda err
          (warn-line "mkdir: " (strerror (system-error-errno err)))
          (bail 1)))
      (setenv "GOCACHE" cache)
      (setenv "GOTMPDIR" temp))

    (if (regular-file? "SOURCE_MANIFEST.txt")
        (let ((entries (manifest-entries "SOURCE_MANIFEST.txt")))
          (say "Verifying source file checksums...")
          (newline)
          (verify-manifest-files entries)
          (newline)
          (say "All source files verified!")
          (newline)
          (say "Building hash-to-words helper tool for verification...")
          (if (build-hash-to-words #t)
              (say "[OK] hash-to-words tool built")
              (say "[WARN] hash-to-words build failed (will use hex hash only)"))
          (newline)
          (confirm-manifest-hash read-port)
          (self-check entries self)
          (newline))
        (begin
          (say "Warning: SOURCE_MANIFEST.txt not found. Skipping checksum verification.")
          (say "  (This is okay but means GitHub CDN freshness isn't verified)")
          (newline)))

    (say "Installing critical recovery scripts to /root...")
    (for-each
     (lambda (script)
       (if (regular-file? script)
           (let ((target (string-append root recovery-directory "/" (basename script))))
             (catch 'system-error
               (lambda ()
                 (copy-file script target)
                 (chmod+x target))
               (lambda err
                 (warn-line "cp: " script ": " (strerror (system-error-errno err)))
                 (bail 1)))
             (say "[OK] Copied " (basename script) " to /root/"))
           (say "[WARN] " script " not found (skipping)")))
     critical-scripts)
    (newline)

    (unless (regular-file? "go.mod")
      (say "Error: go.mod not found. This doesn't appear to be a Go module.")
      (bail 1))

    (say "Building installer from source...")
    (unless (zero? (run "go" "build" "-o" "run-remote-steps" "."))
      (say "Error: Build failed")
      (bail 1))
    (unless (regular-file? "run-remote-steps")
      (say "Error: Binary not created")
      (bail 1))

    (unless (regular-file? "hash-to-words")
      (say "Building hash-to-words helper tool...")
      (if (build-hash-to-words #f)
          (say "[OK] hash-to-words tool built")
          (say "[WARN] hash-to-words build failed (not critical, continuing)")))

    (setenv "GUIX_CHANNEL_REPO" channel-repo)
    (setenv "GUIX_CHANNEL_BRANCH" channel-branch)
    (setenv "GUIX_CHANNEL_PATH" channel-path)
    (setenv "GUIX_PLATFORM" platform)

    (say "Platform: " platform)
    (newline)
    (say "Starting installation...")
    (newline)
    ;; A child, not exec: the bash ran it as its last command and exited
    ;; with its status.
    (run "./run-remote-steps")))

(define (main args)
  (exit (bootstrap-installer (cdr args))))

(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main (command-line)))
