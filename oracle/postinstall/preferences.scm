#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; preferences.scm --- set host name, timezone and login shell after first boot.
;;;
;;; oracle/image/oracle-image.scm bakes (host-name "guix-oracle") and
;;; (timezone "America/New_York") into the image.  That was fine while every
;;; user built their own image.  It stops being fine the moment ONE image is
;;; published for everyone -- you cannot bake a stranger's timezone.  So the
;;; preferences move out of the build and into first boot, which is here.
;;;
;;; Run it after your first SSH login.  It asks, it shows you what it will do,
;;; and it OFFERS to reconfigure.  It never reconfigures on its own: on the
;;; 1 GiB VM.Standard.E2.1.Micro that is slow and leans on the swap file, and
;;; you should choose when to spend that.
;;;
;;; See preferences_purpose.txt for why each decision is the way it is,
;;; including the user name, which is deliberately NOT settable here.
;;;
;;; ASCII only, and every ANSI escape is written "\x1b[".  Guile has no octal
;;; string escape, so writing that introducer with a leading octal 033 instead
;;; yields NUL followed by the two characters "33" -- garbage on screen rather
;;; than colour.  This output has to stay readable on the OCI serial console.

(use-modules (ice-9 format)
             (ice-9 rdelim)
             (ice-9 popen)
             (ice-9 textual-ports)
             (srfi srfi-1))

;;; ============================================================================
;;; Output
;;; ============================================================================

(define (say fmt . args) (apply format #t fmt args))

(define (info text)  (format #t "\x1b[0;34m[INFO]\x1b[0m  ~a\n" text))
(define (ok text)    (format #t "\x1b[0;32m[OK]\x1b[0m    ~a\n" text))
(define (warn text)  (format #t "\x1b[1;33m[WARN]\x1b[0m  ~a\n" text))
(define (oops text)  (format #t "\x1b[0;31m[ERROR]\x1b[0m ~a\n" text))

(define (heading text)
  (format #t "\n\x1b[1;34m~a\x1b[0m\n" text)
  (format #t "~a\n" (make-string (string-length text) #\-)))

(define (die text)
  (oops text)
  (exit 1))

;;; ============================================================================
;;; Prompting
;;; ============================================================================
;;;
;;; Every prompt reads /dev/tty, never stdin.  This script is documented as
;;; runnable from a pipe, and a pipe is exactly the case where stdin is the
;;; script's own text rather than the user.

(define tty-port #f)

;; Test seam: the port prompts read.  #f (the default, and the only value
;; this file ever gives it) means /dev/tty; tests parameterize it with a
;; string port, as postinstall/lib.scm's menus do with current-menu-input.
(define prompt-port (make-parameter #f))

(define (tty)
  (unless (or (prompt-port) tty-port)
    (set! tty-port
          (catch #t
            (lambda () (open-input-file "/dev/tty"))
            (lambda _ (die "cannot open /dev/tty; run this from a terminal")))))
  (or (prompt-port) tty-port))

(define (ask prompt default)
  "Prompt for a line.  An empty answer keeps DEFAULT, so pressing Enter through
   the whole script is a safe no-op."
  (format #t "~a" prompt)
  (when default (format #t " [~a]" default))
  (format #t ": ")
  (force-output)
  (let ((line (read-line (tty))))
    (if (or (eof-object? line) (string-null? (string-trim-both line)))
        default
        (string-trim-both line))))

(define (yes? prompt)
  "Ask a yes/no question defaulting to NO.  Anything that is not an explicit
   yes is a no -- this script writes to /etc and offers a reconfigure, and
   neither should happen because someone hit Enter."
  (format #t "~a [y/N]: " prompt)
  (force-output)
  (let ((line (read-line (tty))))
    (and (string? line)
         (member (string-downcase (string-trim-both line)) '("y" "yes"))
         #t)))

;;; ============================================================================
;;; Running commands
;;; ============================================================================

(define (root?) (zero? (getuid)))

(define (run-command . args)
  (status:exit-val (apply system* args)))

(define (run-privileged . args)
  "Run ARGS via sudo unless we are already root.  The image gives wheel
   passwordless sudo precisely so this works over SSH with a key and no
   password."
  (if (root?)
      (apply run-command args)
      (apply run-command "sudo" args)))

(define (writable-target? path)
  "Can we write PATH without becoming root?  Either it exists and is writable,
   or it does not exist and its directory is."
  (if (file-exists? path)
      (access? path W_OK)
      (access? (dirname path) W_OK)))

(define (run-for-target path . args)
  "Run ARGS directly when PATH is already ours to write, via sudo otherwise.

   Same shape as postinstall/lib.scm, and for the same reason: /etc/config.scm
   needs root, a temp file under /tmp does not, and invoking sudo for the
   second one prompts for nothing.  It also means the whole apply path can be
   exercised against a fixture without privileges."
  (if (writable-target? path)
      (apply run-command args)
      (apply run-privileged args)))

(define (run-quietly . args)
  "Run ARGS (a program and its arguments), returning (STATUS . OUTPUT) with
   stderr in OUTPUT.  No shell sees the data: the sh script is constant and
   only redirects stderr, and every piece of data is an argument."
  (let* ((port (apply open-pipe* OPEN_READ "sh" "-c" "exec \"$@\" 2>&1" "sh" args))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

;;; ============================================================================
;;; Locating the config helper
;;; ============================================================================
;;;
;;; The S-expression editing lives in lib/guile-config-helper.scm, which already
;;; does parsed edits for add-service / switch-to-desktop.  It is not duplicated
;;; here, and it is emphatically not replaced by sed: a sed path was removed on
;;; 2026-08-03 in 954bb8b because it cannot tell a field from the same text in a
;;; comment, and the failure mode is a config that no longer parses on a machine
;;; reachable only by SSH.
;;;
;;; This does mean the repository has to be present.  Unlike
;;; postinstall/recipes/add/personal-config.scm, this script cannot be run
;;; straight from a pipe unless the helper is already on disk.

(define (script-directory)
  (let ((self (car (command-line))))
    (if (string-prefix? "/" self)
        (dirname self)
        (string-append (getcwd) "/" (dirname self)))))

(define (find-config-helper)
  (let* ((suffix "/lib/guile-config-helper.scm")
         (roots (filter string?
                        (list (getenv "GUIX_PLATFORM_INSTALL_ROOT")
                              (getenv "INSTALL_ROOT")
                              (string-append (script-directory) "/../..")
                              (getcwd)
                              (string-append (or (getenv "HOME") "/root")
                                             "/guix-platform-install")))))
    (find file-exists? (map (lambda (r) (string-append r suffix)) roots))))

;;; ============================================================================
;;; Locating the system configuration
;;; ============================================================================
;;;
;;; Do NOT assume /etc/config.scm exists.  An image built by `guix system image`
;;; ships the system, not the source that produced it, so on a freshly booted
;;; Oracle instance that file may simply not be there.
;;;
;;; What IS always there is the generation's own provenance:
;;;
;;;   /run/current-system/configuration.scm -> /gnu/store/...-configuration.scm
;;;
;;; That is a STORE path.  The store is read-only, so it has to be copied to
;;; /etc/config.scm and the copy made writable before anything can edit it.
;;; Editing it in place is not merely rude, it is impossible.

(define %config-file "/etc/config.scm")
(define %provenance-file "/run/current-system/configuration.scm")

(define (ensure-config-file)
  "Return the path to an editable system configuration, or die trying."
  (cond
   ((file-exists? %config-file)
    (info (string-append "Using the existing " %config-file))
    %config-file)

   ((file-exists? %provenance-file)
    (info (string-append "No " %config-file "; recovering it from "
                         %provenance-file))
    (unless (zero? (run-for-target %config-file
                                   "cp" "-L" %provenance-file %config-file))
      (die (string-append "failed to copy " %provenance-file " to "
                          %config-file)))
    ;; The store path is read-only (mode 444) and the copy inherits that, so
    ;; without this chmod every later write fails with EACCES on a file that
    ;; looks perfectly ordinary in `ls`.
    (unless (zero? (run-for-target %config-file "chmod" "644" %config-file))
      (die (string-append "failed to make " %config-file " writable")))
    (ok (string-append "Recovered " %config-file
                       " from the current system generation"))
    %config-file)

   (else
    ;; Inventing a config here would be worse than failing.  A generated
    ;; approximation that omits, say, the swap file service or the serial
    ;; console arguments produces a machine that reconfigures successfully and
    ;; then cannot be reached.
    (oops "Cannot find a system configuration to edit.")
    (oops (string-append "Neither " %config-file " nor " %provenance-file
                         " exists."))
    (oops "Refusing to invent one: a guessed config that drops the serial")
    (oops "console or the swap file service would reconfigure cleanly and")
    (oops "leave you with an instance you cannot log in to.")
    (exit 1))))

;;; ============================================================================
;;; Current values
;;; ============================================================================
;;;
;;; Read from the RUNNING system rather than parsed out of the config file.
;;; They are what the user actually experiences, and they stay correct even if
;;; the config expresses them through a variable -- oracle-image.scm writes
;;; (host-name %host-name), from which no useful default could be read.

(define (current-host-name)
  (catch #t (lambda () (gethostname)) (lambda _ "guix-oracle")))

(define (zoneinfo-directory)
  "Locate the tzdata zoneinfo tree.  On Guix /etc/localtime is a symlink into
   the store: /gnu/store/...-tzdata.../share/zoneinfo/America/New_York."
  (catch #t
    (lambda ()
      (let* ((target (readlink "/etc/localtime"))
             (marker "/zoneinfo/")
             (index (string-contains target marker)))
        (and index (substring target 0 (+ index (string-length marker) -1)))))
    (lambda _ #f)))

(define (current-timezone)
  (catch #t
    (lambda ()
      (let* ((target (readlink "/etc/localtime"))
             (marker "/zoneinfo/")
             (index (string-contains target marker)))
        (if index
            (substring target (+ index (string-length marker)))
            "America/New_York")))
    (lambda _ "America/New_York")))

(define (current-user-name)
  (or (getenv "USER")
      (getenv "LOGNAME")
      (catch #t
        (lambda () (passwd:name (getpwuid (getuid))))
        (lambda _ "guix"))))

(define (current-login-shell)
  (catch #t
    (lambda () (basename (passwd:shell (getpwuid (getuid)))))
    (lambda _ "bash")))

;;; ============================================================================
;;; Validation
;;; ============================================================================
;;;
;;; Checked here rather than discovered by `guix system reconfigure`, which on
;;; this instance size is a long wait for the news that you typed a slash in a
;;; host name.

(define (host-name-character? c)
  ;; RFC 1123, ASCII only.  char-alphabetic? would happily accept a non-ASCII
  ;; letter, which is the sort of host name that works until something else
  ;; reads it.
  (or (and (char>=? c #\a) (char<=? c #\z))
      (and (char>=? c #\A) (char<=? c #\Z))
      (and (char>=? c #\0) (char<=? c #\9))
      (char=? c #\-)))

(define (valid-host-name? name)
  (and (string? name)
       (> (string-length name) 0)
       (<= (string-length name) 63)
       (not (string-prefix? "-" name))
       (not (string-suffix? "-" name))
       (string-every host-name-character? name)))

(define (timezone-status tz)
  "One of 'valid, 'invalid or 'unchecked."
  (cond
   ((or (string-null? tz)
        (string-prefix? "/" tz)
        (string-contains tz ".."))
    'invalid)
   (else
    (let ((dir (zoneinfo-directory)))
      (cond ((not dir) 'unchecked)
            ((file-exists? (string-append dir "/" tz)) 'valid)
            (else 'invalid))))))

(define %shells '("bash" "zsh" "fish"))

;;; ============================================================================
;;; Asking
;;; ============================================================================

(define (ask-host-name default)
  (let loop ()
    (let ((answer (ask "Host name" default)))
      (if (valid-host-name? answer)
          answer
          (begin
            (warn "A host name may contain only ASCII letters, digits and")
            (warn "hyphens, may not start or end with a hyphen, and must be")
            (warn "1 to 63 characters long.")
            (loop))))))

(define (ask-timezone default)
  (let loop ()
    (let ((answer (ask "Timezone (Area/Location)" default)))
      (case (timezone-status answer)
        ((valid) answer)
        ((unchecked)
         (warn (string-append "Cannot verify \"" answer
                              "\" against the zoneinfo database; accepting it."))
         answer)
        (else
         (warn (string-append "\"" answer "\" is not a timezone on this system."))
         (warn "Examples: America/New_York, Europe/Berlin, Asia/Tokyo, UTC")
         (loop))))))

(define (ask-login-shell default)
  (say "Login shell. Choose one of: ~a\n" (string-join %shells ", "))
  (say "  bash is the default and needs nothing installed.\n")
  (say "  zsh and fish are added to the system packages as well, because a\n")
  (say "  shell that is not in the closure is a login that fails.\n")
  (let loop ()
    (let ((answer (string-downcase (ask "Shell" default))))
      (if (member answer %shells)
          answer
          (begin
            (warn (string-append "\"" answer "\" is not one of: "
                                 (string-join %shells ", ")))
            (loop))))))

;;; ============================================================================
;;; Applying
;;; ============================================================================
;;;
;;; Never edit the config in place.  The edits are applied to a temporary copy
;;; and written back only once every one of them has succeeded, exactly as
;;; call-guile-helper in postinstall/lib.scm does.  A half-edited
;;; /etc/config.scm on a machine reachable only by SSH is a very bad afternoon.

(define (make-temp-copy config-file)
  (let* ((template (string-copy "/tmp/guix-preferences-XXXXXX"))
         (port (mkstemp! template)))
    (close-port port)
    (if (access? config-file R_OK)
        (unless (zero? (run-command "cp" config-file template))
          (die "failed to copy the configuration to a temporary file"))
        ;; Unreadable to us, so root has to do the copy -- and then hand the
        ;; result back, because the helper that edits it runs unprivileged.
        (begin
          (unless (zero? (run-privileged "cp" config-file template))
            (die "failed to copy the configuration to a temporary file"))
          (run-privileged "chown"
                          (string-append (number->string (getuid)) ":"
                                         (number->string (getgid)))
                          template)
          (run-privileged "chmod" "644" template)))
    template))

(define (backup-config config-file)
  "Timestamped backup beside the config.  Overwriting a user's configuration is
   ceremony, not a side effect, so there is always something to go back to."
  (let ((backup (string-append config-file ".BAK-"
                               (strftime "%Y%m%d-%H%M%S"
                                         (localtime (current-time))))))
    (if (zero? (run-for-target backup "cp" config-file backup))
        (begin (ok (string-append "Backed up the previous config to " backup))
               backup)
        (begin (warn "Could not write a backup of the configuration")
               #f))))

;;; ----------------------------------------------------------------------------
;;; Which Guix runs the helper
;;; ----------------------------------------------------------------------------
;;;
;;; A copy of the runner choice in postinstall/lib.scm (decide-helper-runner
;;; and its helpers), because this script is delivered on its own and must
;;; not load lib.scm.  Keep the two in step: same order, same commands, same
;;; messages.  Decided once per run, before anything is copied:
;;;   1. the user's Guix, when `guix repl -- HELPER probe' exits 0:
;;;        guix repl -- HELPER ARGS...
;;;   2. no guix on PATH: guile --no-auto-compile -s HELPER ARGS..., only when
;;;      its probe passes.
;;;   3. when 1 or 2 fails, the Guix modules shipped in LIB/vendor, when
;;;      their probe passes (one [INFO] line, no question, nothing fetched):
;;;        env GUIX_PLATFORM_VENDORED_GUIX=LIB/vendor guile --no-auto-compile -s HELPER ARGS...
;;;   4. otherwise the refusal; or, only while %offer-provided-guix? is true
;;;      (it is #f), after a yes on the terminal (default no), the pinned Guix:
;;;        guix time-machine -C LIB/guix-channels.scm -- repl -- HELPER ARGS...
;;; Test seams: prompt-port for the question; recording stubs of `guix' and
;;; `guile' first on PATH; forget-helper-runner! between cases; module-set!
;;; of %offer-provided-guix? to reach step 2.  This file never calls
;;; forget-helper-runner! or changes the constant.

(define %helper-probe-cannot-read 3)

;; Whether a failed probe offers the pinned Guix (step 4 above).  Off: from
;; the distribution Guix 1.4.0, `guix time-machine' spends about an hour
;; fetching and authenticating the pin and then cannot build it
;; (compute-guix-derivation fails with "spawn: unbound variable").  While it
;; is #f a failed probe goes straight to user-guix-refusal: no question, no
;; time-machine, no fetch.  The pinned-runner code stays for when a provided
;; Guix that such a machine can run exists.  Tests set it to #t to exercise
;; that path; nothing in this file changes it.
(define %offer-provided-guix? #f)

;; 'undecided, or the decision: the runner's program and arguments (a list
;; HELPER ARGS... are appended to), or #f (no usable Guix; refused).
(define %helper-runner 'undecided)

(define (forget-helper-runner!)
  "Clear the cached runner decision (tests only)."
  (set! %helper-runner 'undecided))

(define (program-on-path name)
  "The first executable NAME in $PATH, or #f."
  (find (lambda (path) (and (file-exists? path) (access? path X_OK)))
        (map (lambda (dir) (string-append dir "/" name))
             (parse-path (or (getenv "PATH") "")))))

(define (pinned-guix-advice)
  (info "Update your Guix with `guix pull' and run this again, or answer yes")
  (info "when asked to use the pinned Guix."))

(define (user-guix-reason probe-status)
  "One line: why the user's Guix cannot edit the config, by PROBE-STATUS."
  (if (eqv? probe-status %helper-probe-cannot-read)
      "Your Guix cannot read G-expressions (#~) in a configuration without losing comments, so it cannot edit this one."
      (format #f "Your Guix could not run the config helper (exit ~a; (guix read-print) may be missing), so it cannot edit this one."
              probe-status)))

(define (user-guix-refusal probe-status)
  "The refusal while %offer-provided-guix? is #f: the reason, then what to
   do.  Returns #f.  It does not promise that `guix pull' works: from the
   distribution Guix 1.4.0 it may not."
  (oops (user-guix-reason probe-status))
  (info "Install a current Guix (see the Guix manual's Installation page,")
  (info "https://guix.gnu.org/manual/en/html_node/Installation.html), or try")
  (info "updating this one with `guix pull', then run this again.")
  #f)

(define (pinned-guix-runner helper probe-status)
  "Offer the pinned Guix after the user's Guix failed its probe with
   PROBE-STATUS.  The runner list, or #f after the advice."
  (let* ((beside (string-append (dirname helper) "/guix-channels.scm"))
         (channels (if (file-exists? beside) (canonicalize-path beside) beside)))
    (warn (user-guix-reason probe-status))
    (cond
     ((not (file-exists? channels))
      (oops (string-append "Not editing the configuration: " channels
                           " is missing, so the pinned Guix is not available."))
      (pinned-guix-advice)
      #f)
     (else
      (info (string-append "The edit can run with the Guix this script is tested with, pinned in "
                           channels ","))
      (info "through `guix time-machine'. The first time, that Guix is fetched: it can take")
      (info "several minutes and needs network access and some disk space.")
      (if (not (yes? "Fetch and use the pinned Guix?"))
          (begin
            (oops "Not editing the configuration: it needs a Guix that can read G-expressions (#~).")
            (pinned-guix-advice)
            #f)
          (let ((runner (list "guix" "time-machine" "-C" channels "--" "repl" "--")))
            (info "Fetching the pinned Guix with guix time-machine...")
            (force-output)
            (let ((status (apply run-command (append runner (list helper "probe")))))
              (if (eqv? 0 status)
                  runner
                  (begin
                    (oops (format #f "The pinned Guix could not be fetched or cannot read the configuration (exit ~a)."
                                  status))
                    (pinned-guix-advice)
                    #f)))))))))

(define (vendored-guix-runner helper)
  "The runner that uses the Guix modules shipped beside HELPER (LIB/vendor),
   when its probe passes; #f otherwise.  `env' sets the one variable for the
   helper alone, as an argument, so nothing goes through a shell and this
   process's environment is untouched."
  (let ((vendor (string-append (dirname helper) "/vendor")))
    (and (file-exists? (string-append vendor "/guix/read-print.scm"))
         (let ((runner (list "env"
                             (string-append "GUIX_PLATFORM_VENDORED_GUIX="
                                            (canonicalize-path vendor))
                             "guile" "--no-auto-compile" "-s")))
           (and (eqv? 0 (car (apply run-quietly
                                    (append runner (list helper "probe")))))
                (begin
                  (info "This Guix cannot edit the configuration, so the copy of the Guix modules shipped with these scripts is used.")
                  runner))))))

(define (decide-helper-runner helper)
  "Choose the runner for HELPER (see above).  A list, or #f after an [ERROR]."
  (cond
   ((program-on-path "guix")
    (let ((status (car (run-quietly "guix" "repl" "--" helper "probe"))))
      (cond
       ((eqv? 0 status) (list "guix" "repl" "--"))
       ((vendored-guix-runner helper))
       (%offer-provided-guix? (pinned-guix-runner helper status))
       (else (user-guix-refusal status)))))
   ((eqv? 0 (car (run-quietly "guile" "--no-auto-compile" "-s" helper "probe")))
    (list "guile" "--no-auto-compile" "-s"))
   ((vendored-guix-runner helper))
   (else
    (oops "Guix is needed to edit the configuration: `guix' is not on PATH, and this Guile cannot read G-expressions (#~) in it.")
    #f)))

(define (helper-runner helper)
  "The cached runner decision for this run; decided on first use."
  (when (eq? %helper-runner 'undecided)
    (set! %helper-runner (decide-helper-runner helper)))
  %helper-runner)

(define (apply-edit helper temp-file arguments description)
  "Run one helper subcommand against TEMP-FILE, with the runner of this run,
   as an argument list.  Returns #t on success."
  (let ((runner (helper-runner helper)))
    (and runner
         (let ((result (apply run-quietly (append runner (list helper) arguments))))
           (if (eqv? 0 (car result))
               (begin (ok description) #t)
               (begin (oops (string-append description " -- FAILED"))
                      (for-each (lambda (line) (say "        ~a\n" line))
                                (string-split (string-trim-right (cdr result)) #\newline))
                      #f))))))

;;; ----------------------------------------------------------------------------
;;; Writing the edited copy back
;;; ----------------------------------------------------------------------------
;;;
;;; The same guarantees as edit-config-file in postinstall/lib.scm, written
;;; out again here because this script is delivered on its own and must not
;;; load lib.scm: the config is replaced by renaming a fully written temp file
;;; that lives beside it (so it is never left half-written), with the
;;; original's mode, owner and xattrs, and never over a change made by someone
;;; else while the edits ran.
;;;
;;; Test seam: privileged commands go through run-privileged (and
;;; run-privileged-output, which mirrors it), and the decision to use them is
;;; write-back-privileged?, built on writable-target?.  The tests load this
;;; file into a module of their own and rebind root? and writable-target?
;;; there, with a recording `sudo' first on PATH.  This file rebinds nothing.

(define (run-privileged-output . args)
  "Like run-privileged, but returns the command's standard output without
   its trailing newline, or #f when it does not exit 0 or prints nothing.
   Used only for mktemp, whose output is the name it created."
  (let* ((port (apply open-pipe* OPEN_READ (if (root?) args (cons "sudo" args))))
         (text (get-string-all port))
         (status (close-pipe port)))
    (and (eqv? 0 (status:exit-val status))
         (string? text)
         (let ((name (string-trim-right text #\newline)))
           (and (not (string-null? name)) name)))))

(define (write-back-privileged? target)
  "Must the write-back of TARGET run as root?  Yes unless both the file and
   its directory are ours to write, since the temp file is created there."
  (not (and (writable-target? target)
            (access? (dirname target) W_OK))))

(define (run-for-write-back privileged? . args)
  "Run ARGS through run-privileged when PRIVILEGED?, directly otherwise."
  (apply (if privileged? run-privileged run-command) args))

(define (file-bytes path)
  "The bytes of PATH as a bytevector (empty for an empty file)."
  (let ((bytes (call-with-input-file path
                 (@ (ice-9 binary-ports) get-bytevector-all)
                 #:binary #t)))
    (if (eof-object? bytes) #vu8() bytes)))

(define (config-bytes-now target)
  "TARGET's bytes now, or #f.  Read directly when it is readable to us; when
   it is not, copied out by root into a temp file, as make-temp-copy does."
  (if (access? target R_OK)
      (catch 'system-error (lambda () (file-bytes target)) (lambda _ #f))
      (let* ((template (string-copy "/tmp/guix-preferences-XXXXXX"))
             (port (mkstemp! template)))
        (close-port port)
        (dynamic-wind
          (lambda () #t)
          (lambda ()
            (and (zero? (run-privileged "cp" target template))
                 (file-bytes template)))
          (lambda ()
            (when (file-exists? template) (delete-file template)))))))

(define (config-unchanged? target metadata original)
  "True when TARGET is still the file METADATA describes (device, inode, one
   link, ctime) and still holds the bytes ORIGINAL."
  (let ((current (catch 'system-error (lambda () (stat target)) (lambda _ #f))))
    (and current
         (= (stat:dev metadata) (stat:dev current))
         (= (stat:ino metadata) (stat:ino current))
         (= 1 (stat:nlink current))
         (= (stat:ctime metadata) (stat:ctime current))
         (= (stat:ctimensec metadata) (stat:ctimensec current))
         (equal? original (config-bytes-now target)))))

(define (replace-config-file config-file target metadata original source)
  "Atomically replace TARGET (CONFIG-FILE resolved) with SOURCE's contents.
   Returns #t when done; otherwise prints one [ERROR] line naming the step,
   removes the temp file and returns #f with TARGET unchanged.

   Steps, each checked, as root when write-back-privileged?:
     1. create TARGET.XXXXXX beside TARGET (mktemp; mkstemp! when ours);
     2. cp SOURCE into it;
     3. cp --attributes-only --preserve=mode,ownership,xattr from TARGET,
        then confirm owner, group and mode by stat;
     4. re-read TARGET; refuse if it changed since the copy was taken;
     5. mv -f -T the temp over TARGET (rename-file when ours)."
  (let ((privileged? (write-back-privileged? target))
        (temp #f))
    (define (fail step detail)
      (oops (string-append "Failed to write " config-file " at step '" step
                           "': " detail "; it was not changed"))
      #f)
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (set! temp
              (if privileged?
                  (run-privileged-output "mktemp" "--"
                                         (string-append target ".XXXXXX"))
                  (catch 'system-error
                    (lambda ()
                      (let ((name (string-append target ".XXXXXX")))
                        (close-port (mkstemp! name))
                        name))
                    (lambda _ #f))))
        (cond
         ((not temp)
          (fail "create temp file" "cannot create a temp file beside it"))
         ((not (zero? (run-for-write-back privileged? "cp" "--" source temp)))
          (fail "copy edit" "cannot copy the edited configuration into the temp file"))
         ((not (zero? (run-for-write-back privileged? "cp" "--attributes-only"
                                          "--preserve=mode,ownership,xattr"
                                          "--" target temp)))
          (fail "copy attributes" "cannot copy its mode, owner or xattrs"))
         ((let ((copied (stat temp)))
            (not (and (= (stat:uid metadata) (stat:uid copied))
                      (= (stat:gid metadata) (stat:gid copied))
                      (= (stat:perms metadata) (stat:perms copied)))))
          (fail "check attributes" "the temp file's owner or mode differs"))
         ((not (config-unchanged? target metadata original))
          (fail "re-read config"
                "it changed while the edits ran, so that change is kept"))
         ((not (if privileged?
                   (zero? (run-privileged "mv" "-f" "-T" "--" temp target))
                   (catch 'system-error
                     (lambda () (rename-file temp target) #t)
                     (lambda _ #f))))
          (fail "rename" "cannot rename the temp file over it"))
         (else
          (set! temp #f)
          #t)))
      (lambda ()
        (when temp
          (if privileged?
              (run-privileged "rm" "-f" "--" temp)
              (when (file-exists? temp) (delete-file temp))))))))

(define (apply-preferences helper config-file user-name
                           host-name timezone shell)
  "Apply every requested change to a temp copy; write back only if all of them
   worked, and then only by replace-config-file (atomic, attributes kept,
   refused if the config changed meanwhile).  Returns #t if the configuration
   was updated or already held these values.  A config with more than one
   hard link is refused before anything is copied, and so is a run with no
   Guix that can read the config (helper-runner)."
  (let* ((target (canonicalize-path config-file))
         (metadata (stat target)))
    (if (not (and (eq? 'regular (stat:type metadata))
                  (= 1 (stat:nlink metadata))))
        (begin
          (oops (string-append config-file " is not a regular file with exactly"
                               " one hard link; refusing to replace it."))
          (oops "No changes were written; your configuration is untouched.")
          #f)
        (if (not (helper-runner helper))
            (begin
              (oops "No changes were written; your configuration is untouched.")
              #f)
            (let* ((temp (make-temp-copy config-file))
                   (original (file-bytes temp)))
              (define (cleanup!)
                (when (file-exists? temp) (delete-file temp)))
              (let ((all-ok?
                     (and (apply-edit helper temp
                                      (list "set-host-name" temp host-name)
                                      (string-append "Host name -> " host-name))
                          (apply-edit helper temp
                                      (list "set-timezone" temp timezone)
                                      (string-append "Timezone -> " timezone))
                          (apply-edit helper temp
                                      (list "set-login-shell" temp user-name shell)
                                      (string-append "Login shell -> " shell)))))
                (cond
                 ((not all-ok?)
                  (cleanup!)
                  (oops "No changes were written; your configuration is untouched.")
                  #f)
                 ((equal? original (file-bytes temp))
                  (cleanup!)
                  (ok (string-append config-file " already holds these values;"
                                     " nothing to write"))
                  #t)
                 (else
                  (backup-config config-file)
                  (let ((written? (replace-config-file config-file target metadata
                                                       original temp)))
                    (cleanup!)
                    (when written?
                      (ok (string-append "Wrote " config-file)))
                    written?)))))))))

;;; ============================================================================
;;; The reconfigure OFFER
;;; ============================================================================
;;;
;;; Offered, never automatic.  On VM.Standard.E2.1.Micro (1 GiB) a reconfigure
;;; is slow and leans on the swap file that oracle-image.scm sets up, and the
;;; user is the one who knows whether now is a good time to lose the machine's
;;; attention for a while.  It is also the step that can break the boot, and a
;;; script that triggers that without being asked is a script nobody should
;;; run.

(define (offer-reconfigure config-file)
  (heading "Reconfigure")
  (say "Nothing has changed on the running system yet. The new values take\n")
  (say "effect when the system is reconfigured:\n\n")
  (say "    sudo guix system reconfigure ~a\n\n" config-file)
  (say "On a 1 GiB E2.1.Micro instance this is slow and will use the swap\n")
  (say "file. It is also the step that can break the boot -- if it does, the\n")
  (say "OCI serial console shows the GRUB menu and older generations are\n")
  (say "still there to boot.\n\n")
  (if (yes? "Run it now?")
      (let ((status (run-privileged "guix" "system" "reconfigure" config-file)))
        (if (zero? status)
            (begin
              (ok "Reconfigure finished.")
              (info "The host name and timezone are live now.")
              (info "A new login shell applies to your NEXT login."))
            (begin
              (oops (format #f "guix system reconfigure exited ~a" status))
              (info (string-append "Your configuration is still at " config-file))
              (info "and the previous generation is still bootable."))))
      (begin
        (info "Not reconfiguring. Run the command above whenever you like.")
        (info "Until then the running system keeps its current values."))))

;;; ============================================================================
;;; Help
;;; ============================================================================

(define (show-help)
  (say "Usage: guile --no-auto-compile -s preferences.scm [--help]\n")
  (newline)
  (say "Sets the host name, timezone and login shell of an Oracle Guix\n")
  (say "instance after first boot, by editing the system configuration and\n")
  (say "offering to reconfigure.\n")
  (newline)
  (say "Why can I not change the user name here?\n")
  (say "  Because renaming an account after first boot moves the home\n")
  (say "  directory, which orphans ~~/.ssh/authorized_keys -- the file the\n")
  (say "  metadata service wrote your key into. On an instance reachable only\n")
  (say "  by SSH that locks you out of the only account there is. The gain is\n")
  (say "  cosmetic and the loss is the machine, so it is left out on purpose.\n")
  (say "  If you want a differently named account, add a second user-account\n")
  (say "  to the configuration, give it your key, verify you can log in as it,\n")
  (say "  and only then remove the first.\n")
  (newline)
  (say "See preferences_purpose.txt for the rest of the reasoning.\n"))

;;; ============================================================================
;;; Main
;;; ============================================================================

(define (main args)
  (when (or (member "--help" args) (member "-h" args))
    (show-help)
    (exit 0))

  (heading "Oracle first boot: preferences")
  (say "The published image ships one host name and one timezone for\n")
  (say "everybody. This is where they become yours.\n\n")
  (say "Press Enter at any prompt to keep the value shown in brackets.\n")
  (say "The user name is deliberately not settable here; run with --help for\n")
  (say "why, and what to do instead.\n")

  (let ((helper (find-config-helper)))
    (unless helper
      (oops "Cannot find lib/guile-config-helper.scm.")
      (oops "This script edits the configuration by parsing it, not with sed,")
      (oops "so it needs the helper from this repository on disk. Clone it and")
      (oops "run from the clone, or point GUIX_PLATFORM_INSTALL_ROOT at it:")
      (oops "")
      (oops "  git clone https://github.com/durantschoon/guix-platform-install")
      (oops "  cd guix-platform-install")
      (oops "  guile --no-auto-compile -s oracle/postinstall/preferences.scm")
      (exit 1))
    (info (string-append "Config helper: " helper))

    (let* ((config-file (ensure-config-file))
           (user-name   (current-user-name)))
      (heading "Preferences")
      (let* ((host-name (ask-host-name (current-host-name)))
             (timezone  (ask-timezone (current-timezone)))
             (shell     (ask-login-shell (current-login-shell))))

        (heading "Review")
        (say "  Host name    : ~a\n" host-name)
        (say "  Timezone     : ~a\n" timezone)
        (say "  Login shell  : ~a\n" shell)
        (say "  Account      : ~a (not changed -- see --help)\n" user-name)
        (say "  Config file  : ~a\n\n" config-file)
        (say "Nothing has been written yet. A timestamped backup is taken\n")
        (say "before anything is.\n\n")

        (if (yes? (string-append "Apply these to " config-file "?"))
            (when (apply-preferences helper config-file user-name
                                     host-name timezone shell)
              (offer-reconfigure config-file))
            (info "Nothing written. Run this again whenever you like."))))))

(main (command-line))
