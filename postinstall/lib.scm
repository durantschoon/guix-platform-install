#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; postinstall/lib.scm - Shared functions for post-installation customization scripts
;;; Loaded by every platform's customize.scm menu (see postinstall/LAYOUT.md).
;;; These functions run AFTER the system boots (not on the ISO).
;;;
;;; Purpose and design notes: postinstall/lib_purpose.txt

(use-modules (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 format)
             (ice-9 ftw)
             (ice-9 regex)
             (srfi srfi-1)
             (srfi srfi-19))  ; For date/time

;;; ============================================================================
;;; Output (ASCII only; escape sequences written as \x1b, never \033)
;;; ============================================================================

(define (msg text)
  "Display a section heading in blue."
  (format #t "\n\x1b[1;34m==> ~a\x1b[0m\n" text))

(define (warn text)
  "Display a warning in yellow."
  (format #t "\n\x1b[1;33m[WARN]\x1b[0m ~a\n" text))

(define (err text)
  "Display an error in red."
  (format #t "\n\x1b[1;31m[ERROR]\x1b[0m ~a\n" text))

(define (info text)
  "Display an indented info line."
  (format #t "  ~a\n" text))

(define (success text)
  "Display a success message in green."
  (format #t "\n\x1b[1;32m[OK] ~a\x1b[0m\n" text))

;;; ============================================================================
;;; Installed layout: finding INSTALL_ROOT
;;; ============================================================================

(define (layout-root? dir)
  "True when DIR is an install root: it contains postinstall/lib.scm."
  (file-exists? (string-append dir "/postinstall/lib.scm")))

(define* (resolve-install-root script-path
                               #:key
                               (env-root (getenv "INSTALL_ROOT"))
                               (home (getenv "HOME")))
  "Return the install root for the menu at SCRIPT-PATH.
   Order (postinstall/LAYOUT.md):
     1. ENV-ROOT (the INSTALL_ROOT environment variable), if it is set;
     2. the first directory, walking up from SCRIPT-PATH's resolved real
        path, that contains postinstall/lib.scm;
     3. HOME/guix-customize."
  (or env-root
      (let ((real (and script-path
                       (false-if-exception (canonicalize-path script-path)))))
        (and real
             (let up ((dir (dirname real)))
               (cond ((layout-root? dir) dir)
                     ((string=? dir "/") #f)
                     (else (up (dirname dir)))))))
      (string-append (or home "") "/guix-customize")))

;;; ============================================================================
;;; Interactive input: always the terminal, never stdin
;;; ============================================================================

;; The port prompts read from.  #f means "the terminal" (/dev/tty).
;; run-menu parameterizes it, so every nested prompt (ask-yes, the desktop
;; choice, the console font name, "Press Enter") reads the same port; tests
;; parameterize it with a string port.
(define current-menu-input (make-parameter #f))

(define %tty-port #f)

(define (tty-input-port)
  "Open /dev/tty once and return it.  Exits with [ERROR] when there is no
   controlling terminal: falling back to stdin is exactly what CLAUDE.md
   forbids."
  (unless %tty-port
    (set! %tty-port
          (catch 'system-error
            (lambda () (open-input-file "/dev/tty"))
            (lambda args
              (err "Cannot open /dev/tty: this menu needs an interactive terminal")
              (exit 1)))))
  %tty-port)

(define (menu-input-port)
  "The port interactive prompts read from."
  (or (current-menu-input) (tty-input-port)))

(define* (ask-yes prompt #:optional (default "N"))
  "Ask yes/no question. Returns #t if yes, #f if no.
   Default can be 'Y' or 'N'.  Reads the answer from (menu-input-port)."
  (let* ((default-upper (string-upcase default))
         (default-prompt (if (string=? default-upper "Y")
                             "[Y/n]"
                             "[y/N]"))
         (full-prompt (format #f "~a ~a " prompt default-prompt)))
    (display full-prompt)
    (force-output)
    (let ((answer (read-line (menu-input-port))))
      (if (or (eof-object? answer) (string=? (string-trim-both answer) ""))
          (string=? default-upper "Y")
          (let ((ans-upper (string-upcase (string-trim-both answer))))
            (or (string=? ans-upper "Y")
                (string=? ans-upper "YES")))))))

(define (press-enter-to-continue port)
  "The pause bash printed after each action.  EOF counts as Enter."
  (display "Press Enter to continue...")
  (force-output)
  (read-line port)
  #t)

;;; ============================================================================
;;; Menus as data, and the one loop that runs them
;;; ============================================================================

;; An entry is (key label action).  ACTION is a thunk, or the symbol `quit'.
(define menu-quit 'quit)

(define (menu-entry key label action)
  "Build one menu entry."
  (list key label action))

(define (menu-entry-key entry) (first entry))
(define (menu-entry-label entry) (second entry))
(define (menu-entry-action entry) (third entry))

(define (menu-entry-keys entries)
  "The keys of ENTRIES, in order."
  (map menu-entry-key entries))

(define* (find-menu-entry entries choice #:key (case-insensitive? #f))
  "The entry whose key is CHOICE, or #f."
  (let ((same? (if case-insensitive? string-ci=? string=?)))
    (find (lambda (entry) (same? (menu-entry-key entry) choice)) entries)))

(define (run-menu-action entry)
  "Run ENTRY's action.  A failing action reports [ERROR] and returns to the
   menu instead of killing it; `quit' (from exit) is passed through."
  (catch #t
    (lambda () ((menu-entry-action entry)))
    (lambda (key . args)
      (if (eq? key 'quit)
          (apply throw key args)
          (begin
            (err (format #f "Option ~a failed: ~a ~s"
                         (menu-entry-key entry) key args))
            #f)))))

(define* (run-menu entries
                   #:key
                   (port #f)
                   (render (lambda (entries) #t))
                   (pause press-enter-to-continue)
                   (no-pause-keys '("v"))
                   (case-insensitive? #f)
                   (invalid-delay 1))
  "Show ENTRIES, read a choice per line from PORT (default /dev/tty), run it.
   Returns 'quit when the user picks the quit entry and 'eof when input ends;
   it never loops on EOF.  An unknown key prints [ERROR] and runs nothing.
   After an action PAUSE is called with the port, except for NO-PAUSE-KEYS."
  (let ((in (or port (tty-input-port))))
    (parameterize ((current-menu-input in))
      (let loop ()
        (render entries)
        (display "Select option: ")
        (force-output)
        (let ((line (read-line in)))
          (if (eof-object? line)
              (begin
                (newline)
                (msg "Goodbye!")
                'eof)
              (let* ((choice (string-trim-both line))
                     (entry (find-menu-entry entries choice
                                             #:case-insensitive? case-insensitive?)))
                (cond
                 ((not entry)
                  (err "Invalid option")
                  (when (> invalid-delay 0) (sleep invalid-delay))
                  (loop))
                 ((eq? (menu-entry-action entry) menu-quit)
                  (msg "Goodbye!")
                  'quit)
                 (else
                  (run-menu-action entry)
                  (unless (member (menu-entry-key entry) no-pause-keys)
                    (pause in))
                  (loop))))))))))

(define* (make-menu-renderer #:key title platform-line config-file sections
                             (footer '()) (clear clear-screen))
  "Return a procedure that draws the menu screen the bash menus drew.
   SECTIONS is a list of (heading key ...); labels come from the entries, so
   each label is written once."
  (lambda (entries)
    (clear)
    (msg title)
    (newline)
    (display platform-line)
    (newline)
    (format #t "Current config: ~a\n" config-file)
    (newline)
    (for-each
     (lambda (section)
       (display (car section))
       (newline)
       (for-each (lambda (key)
                   (let ((entry (find-menu-entry entries key)))
                     (when entry
                       (format #t "  ~a) ~a\n" key (menu-entry-label entry)))))
                 (cdr section))
       (newline))
     sections)
    (unless (null? footer)
      (for-each info footer)
      (newline))))

;;; ============================================================================
;;; Recipes: run as subprocesses, never loaded into the menu
;;; ============================================================================

(define (recipe-script-path install-root recipe)
  "Where RECIPE (e.g. \"fonts\" or \"doom/emacs\") lives in the layout."
  (string-append install-root "/postinstall/recipes/add/" recipe ".scm"))

(define (status->exit-code status)
  "Exit code of a waitpid STATUS; 128+signal when killed by a signal."
  (or (status:exit-val status)
      (+ 128 (or (status:term-sig status) 0))))

(define (run-recipe-subprocess script config-file)
  "Run SCRIPT with guile in a child process with CONFIG_FILE set.
   Returns the child's exit code."
  (let ((previous (getenv "CONFIG_FILE")))
    (dynamic-wind
      (lambda () (setenv "CONFIG_FILE" config-file))
      (lambda ()
        (status->exit-code
         (system* "guile" "--no-auto-compile" "-s" script)))
      (lambda ()
        (if previous
            (setenv "CONFIG_FILE" previous)
            (unsetenv "CONFIG_FILE"))))))

(define* (recipe-action install-root config-file recipe
                        #:key (runner run-recipe-subprocess))
  "Thunk for a menu entry: run RECIPE's .scm with RUNNER, report the exit
   status, and return to the menu either way."
  (lambda ()
    (let ((script (recipe-script-path install-root recipe)))
      (if (not (file-exists? script))
          (begin
            (err (format #f "Recipe not found: ~a" script))
            (info "Please ensure bootstrap-postinstall.scm has been run")
            #f)
          (let ((code (runner script config-file)))
            (if (zero? code)
                (begin
                  (info (format #f "[OK] Recipe ~a finished (exit status 0)" recipe))
                  #t)
                (begin
                  (err (format #f "Recipe ~a failed with exit status ~a" recipe code))
                  #f)))))))

;;; ============================================================================
;;; Configuration backup
;;; ============================================================================

(define (mkdir-p dir)
  "Create DIR and any missing parents (mkdir -p)."
  (unless (or (string-null? dir) (file-exists? dir))
    (mkdir-p (dirname dir))
    (mkdir dir)))

(define (read-config config-file)
  "The text of CONFIG-FILE."
  (call-with-input-file config-file read-string))

(define (backup-config config-file backup-dir)
  "Backup current config file with timestamp.
   Creates backup directory (and parents) if needed."
  (let* ((timestamp (date->string (current-date) "~Y~m~d-~H~M~S"))
         (backup-file (string-append backup-dir "/config.scm." timestamp)))
    ;; Create backup directory
    (mkdir-p backup-dir)

    ;; Copy config file (with sudo if needed)
    (let ((copy-cmd (if (access? config-file W_OK)
                        (format #f "cp ~s ~s" config-file backup-file)
                        (format #f "sudo cp ~s ~s && sudo chown ~a ~s"
                                config-file backup-file
                                (getenv "USER") backup-file))))
      (let ((status (system copy-cmd)))
        (if (zero? status)
            (info (format #f "Backed up config to: ~a" backup-file))
            (err (format #f "Failed to backup config")))
        (zero? status)))))

;;; ============================================================================
;;; Guile helper integration
;;; ============================================================================

(define (find-guile-helper install-root)
  "Find the guile-config-helper.scm relative to INSTALL_ROOT.
   Returns the full path or #f if not found."
  (let ((helper-path (string-append install-root "/lib/guile-config-helper.scm")))
    (if (file-exists? helper-path)
        helper-path
        #f)))

;;; Writing an edited config back
;;;
;;; The edit runs on a private copy; the result reaches the config only by a
;;; rename(2) of a fully written temp file that lives beside it, so the config
;;; is at every moment either the old file or the new one, never a short one.

;; Test seam.  The value is a procedure of the resolved config path that
;; says whether the write-back must run its commands through sudo.  The
;; default is the production rule: sudo exactly when the file or its
;; directory is not writable by us.  Tests run as root, where access? never
;; says "not writable", so they parameterize this to (const #t) and put a
;; recording `sudo' first on PATH.  Nothing in this file parameterizes it.
(define config-write-needs-sudo?
  (make-parameter
   (lambda (target)
     (not (and (access? target W_OK)
               (access? (dirname target) W_OK))))))

(define (config-command sudo? . args)
  "Run ARGS (the program, then its arguments) without a shell, through sudo
   when SUDO?.  True when it exits 0."
  (let ((status (apply system* (if sudo? (cons "sudo" args) args))))
    (eqv? 0 (status:exit-val status))))

(define (config-command-output sudo? . args)
  "Standard output of ARGS (through sudo when SUDO?) without its trailing
   newline, or #f when the command does not exit 0 or prints nothing."
  (let* ((port (apply open-pipe* OPEN_READ (if sudo? (cons "sudo" args) args)))
         (text (read-string port))
         (status (close-pipe port)))
    (and (eqv? 0 (status:exit-val status))
         (string? text)
         (let ((name (string-trim-right text #\newline)))
           (and (not (string-null? name)) name)))))

(define (config-bytes path)
  "The bytes of PATH as a bytevector (empty for an empty file)."
  (let ((bytes (call-with-input-file path
                 (@ (ice-9 binary-ports) get-bytevector-all)
                 #:binary #t)))
    (if (eof-object? bytes) #vu8() bytes)))

(define (private-temp-file)
  "Create an empty file with an unpredictable name (mkstemp!, mode 0600) in
   $TMPDIR, or /tmp when it is unset, and return its name."
  (let ((template (string-append (or (getenv "TMPDIR") "/tmp")
                                 "/guix-config-edit-XXXXXX")))
    (close-port (mkstemp! template))
    template))

(define (snapshot-config target sudo?)
  "TARGET's bytes now, or #f when they cannot be read.  Copied out through a
   private temp file (with sudo when SUDO?, as the first copy was), so a
   config that only root can read is handled the same way."
  (let ((copy (private-temp-file)))
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (and (config-command sudo? "cp" "--" target copy)
             (config-bytes copy)))
      (lambda ()
        (when (file-exists? copy) (delete-file copy))))))

(define (config-unchanged? target metadata original sudo?)
  "True when TARGET is still the file described by METADATA (same device and
   inode, one link, same ctime) and still holds the bytes ORIGINAL."
  (let ((current (catch 'system-error (lambda () (stat target)) (lambda _ #f))))
    (and current
         (= (stat:dev metadata) (stat:dev current))
         (= (stat:ino metadata) (stat:ino current))
         (= 1 (stat:nlink current))
         (= (stat:ctime metadata) (stat:ctime current))
         (= (stat:ctimensec metadata) (stat:ctimensec current))
         (equal? original (snapshot-config target sudo?)))))

(define (write-back-error target step detail)
  "Print the single [ERROR] line of a failed write-back, naming STEP."
  (err (format #f "Config write-back failed at step '~a': ~a; ~a was not changed"
               step detail target)))

(define (replace-config-file target metadata original source sudo?)
  "Atomically replace TARGET with the contents of SOURCE.  Returns #t when
   TARGET now holds them, #f (after one [ERROR] line) otherwise.

   Steps, each checked; every command runs through sudo when SUDO?:
     1. create TARGET.XXXXXX beside TARGET (mktemp; mkstemp! without sudo);
     2. cp SOURCE into it;
     3. cp --attributes-only --preserve=mode,ownership,xattr from TARGET,
        then confirm owner, group and mode by stat;
     4. re-read TARGET and refuse if it is not METADATA's file holding
        ORIGINAL (a concurrent edit);
     5. rename the temp over TARGET (mv -f -T; rename-file without sudo).
   A failure at any step removes the temp file (rm -f through sudo when
   SUDO?) and leaves TARGET as it was."
  (let ((temp #f))
    (define (fail step detail)
      (write-back-error target step detail)
      #f)
    (dynamic-wind
      (lambda () #t)
      (lambda ()
        (set! temp
              (if sudo?
                  (config-command-output #t "mktemp" "--"
                                         (string-append target ".XXXXXX"))
                  (catch 'system-error
                    (lambda ()
                      (let ((name (string-append target ".XXXXXX")))
                        (close-port (mkstemp! name))
                        name))
                    (lambda _ #f))))
        (cond
         ((not temp)
          (fail "create temp file" "cannot create a temp file beside the config"))
         ((not (config-command sudo? "cp" "--" source temp))
          (fail "copy edit" "cannot copy the edited config into the temp file"))
         ((not (config-command sudo? "cp" "--attributes-only"
                               "--preserve=mode,ownership,xattr"
                               "--" target temp))
          (fail "copy attributes" "cannot copy mode, owner or xattrs"))
         ((let ((copied (stat temp)))
            (not (and (= (stat:uid metadata) (stat:uid copied))
                      (= (stat:gid metadata) (stat:gid copied))
                      (= (stat:perms metadata) (stat:perms copied)))))
          (fail "check attributes" "the temp file's owner or mode differs"))
         ((not (config-unchanged? target metadata original sudo?))
          (fail "re-read config"
                "it changed during the edit, so the other change is kept"))
         ((not (if sudo?
                   (config-command #t "mv" "-f" "-T" "--" temp target)
                   (catch 'system-error
                     (lambda () (rename-file temp target) #t)
                     (lambda _ #f))))
          (fail "rename" "cannot rename the temp file over the config"))
         (else
          (set! temp #f)
          #t)))
      (lambda ()
        (when temp
          (if sudo?
              (config-command #t "rm" "-f" "--" temp)
              (when (file-exists? temp) (delete-file temp))))))))

(define (edit-config-file config-file edit!)
  "Apply EDIT! to a private copy of CONFIG-FILE and write the result back.

   EDIT! receives the copy's path and returns true on success.  Returns #t
   when CONFIG-FILE now holds the edit or already held it, #f when the edit
   or the write-back failed; then CONFIG-FILE is byte-identical to before.
   Throws 'copy-failed when the config cannot be copied (as before).

   A symlinked config has its resolved target replaced; the link stays.  A
   target with more than one hard link is refused, because a rename would
   split it from its other names.  Whether commands run through sudo is
   decided once, by (config-write-needs-sudo?), for the resolved target."
  (unless (file-exists? config-file)
    (err "Failed to copy config to temp file")
    (throw 'copy-failed))
  (let* ((target (canonicalize-path config-file))
         (metadata (stat target)))
    (if (not (and (eq? 'regular (stat:type metadata))
                  (= 1 (stat:nlink metadata))))
        (begin
          (write-back-error target "check config"
                            "not a regular file with exactly one hard link")
          #f)
        (let ((sudo? ((config-write-needs-sudo?) target))
              (copy (private-temp-file)))
          (dynamic-wind
            (lambda () #t)
            (lambda ()
              (unless (config-command sudo? "cp" "--" target copy)
                (err "Failed to copy config to temp file")
                (throw 'copy-failed))
              (let ((original (config-bytes copy)))
                (and (edit! copy)
                     (or (equal? original (config-bytes copy))
                         (replace-config-file target metadata original
                                              copy sudo?)))))
            (lambda ()
              (when (file-exists? copy) (delete-file copy))))))))

;;; Which Guix runs the helper
;;;
;;; The helper edits through (guix read-print), and what that module can do
;;; depends on the Guix it comes from: an old one cannot read #~, or drops the
;;; comments inside it.  So the runner is chosen once per run, by asking the
;;; helper's own `probe' (exit 0: fine, exit 3: this Guix cannot read the
;;; config), in this order:
;;;   1. the user's Guix:     guix repl -- HELPER ARGS...
;;;   2. no guix on PATH:      guile --no-auto-compile -s HELPER ARGS...
;;;      (only when its probe passes).
;;;   3. when 1 or 2 fails, the Guix modules shipped in LIB/vendor, when
;;;      their probe passes (one [INFO] line, no question, nothing fetched):
;;;        env GUIX_PLATFORM_VENDORED_GUIX=LIB/vendor guile --no-auto-compile -s HELPER ARGS...
;;;   4. otherwise the refusal; or, only while %offer-provided-guix? is true
;;;      (it is #f), the pinned Guix after a yes on the terminal:
;;;        guix time-machine -C LIB/guix-channels.scm -- repl -- HELPER ARGS...
;;; oracle/postinstall/preferences.scm carries a copy of this logic, because
;;; it is delivered on its own and must not load this file.  Keep the two in
;;; step: same order, same commands, same messages.
;;;
;;; Test seams: the question reads (menu-input-port), so tests parameterize
;;; current-menu-input; `guix' and `guile' are found on PATH, so tests put
;;; recording stubs first on it; forget-helper-runner! clears the cached
;;; decision between cases; tests set! %offer-provided-guix? to reach the pinned offer in step 4.
;;; Nothing in this file calls forget-helper-runner! or changes the constant.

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

;; 'undecided, or the decision: a list (the runner's program and arguments,
;; to which HELPER ARGS... are appended) or #f (no usable Guix; refused).
(define %helper-runner 'undecided)

(define (forget-helper-runner!)
  "Clear the cached runner decision (tests only)."
  (set! %helper-runner 'undecided))

(define (program-on-path name)
  "The first executable NAME in $PATH, or #f."
  (find (lambda (path) (and (file-exists? path) (access? path X_OK)))
        (map (lambda (dir) (string-append dir "/" name))
             (parse-path (or (getenv "PATH") "")))))

(define (helper-command-status . args)
  "Run ARGS (program, then arguments, no shell) with stdout and stderr sent
   to /dev/null; return its exit code (#f when a signal killed it).  system*
   gives the child the fds of the current file ports, so the probe's own
   [ERROR] text does not reach the terminal ahead of the one-line reason."
  (with-output-to-file "/dev/null"
    (lambda ()
      (with-error-to-file "/dev/null"
        (lambda ()
          (status:exit-val (apply system* args)))))))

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
  (err (user-guix-reason probe-status))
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
      (err (format #f "Not editing the configuration: ~a is missing, so the pinned Guix is not available."
                   channels))
      (pinned-guix-advice)
      #f)
     (else
      (info (format #f "The edit can run with the Guix this script is tested with, pinned in ~a," channels))
      (info "through `guix time-machine'. The first time, that Guix is fetched: it can take")
      (info "several minutes and needs network access and some disk space.")
      (if (not (ask-yes "Fetch and use the pinned Guix?" "N"))
          (begin
            (err "Not editing the configuration: it needs a Guix that can read G-expressions (#~).")
            (pinned-guix-advice)
            #f)
          (let ((runner (list "guix" "time-machine" "-C" channels "--" "repl" "--")))
            (info "Fetching the pinned Guix with guix time-machine...")
            (force-output)
            (let ((status (status:exit-val
                           (apply system* (append runner (list helper "probe"))))))
              (if (eqv? 0 status)
                  runner
                  (begin
                    (err (format #f "The pinned Guix could not be fetched or cannot read the configuration (exit ~a)."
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
           (and (eqv? 0 (apply helper-command-status
                               (append runner (list helper "probe"))))
                (begin
                  ;; Tagged [INFO] (as in preferences.scm), unlike `info'
                  ;; here: the one line that says which Guix edits.
                  (format #t "\x1b[0;34m[INFO]\x1b[0m  ~a\n"
                          "This Guix cannot edit the configuration, so the copy of the Guix modules shipped with these scripts is used.")
                  ;; Before the first edit's child writes to the same fd.
                  (force-output)
                  runner))))))

(define (decide-helper-runner helper)
  "Choose the runner for HELPER (see above).  A list, or #f after an [ERROR]."
  (cond
   ((program-on-path "guix")
    (let ((status (helper-command-status "guix" "repl" "--" helper "probe")))
      (cond
       ((eqv? 0 status) (list "guix" "repl" "--"))
       ((vendored-guix-runner helper))
       (%offer-provided-guix? (pinned-guix-runner helper status))
       (else (user-guix-refusal status)))))
   ((eqv? 0 (helper-command-status "guile" "--no-auto-compile" "-s" helper "probe"))
    (list "guile" "--no-auto-compile" "-s"))
   ((vendored-guix-runner helper))
   (else
    (err "Guix is needed to edit the configuration: `guix' is not on PATH, and this Guile cannot read G-expressions (#~) in it.")
    #f)))

(define (helper-runner helper)
  "The cached runner decision for this run; decided on first use."
  (when (eq? %helper-runner 'undecided)
    (set! %helper-runner (decide-helper-runner helper)))
  %helper-runner)

(define (decode-helper-arg text)
  "TEXT, one call-guile-helper extra argument written with ~s (Scheme string
   syntax), read back to the string it stands for; #f when TEXT is not
   exactly one string datum."
  (catch #t
    (lambda ()
      (call-with-input-string text
        (lambda (port)
          (let* ((datum (read port))
                 (rest (read port)))
            (and (string? datum) (eof-object? rest) datum)))))
    (lambda _ #f)))

(define* (call-guile-helper config-file subcommand extra-args #:optional (install-root #f))
  "Run guile-config-helper.scm SUBCOMMAND against CONFIG-FILE.

   The edit is performed on a private temp copy (mkstemp!) and written back
   by edit-config-file only on success: atomically, by renaming a temp file
   beside the config, keeping its mode, owner and xattrs, and never over a
   change someone else made meanwhile.  A helper failure leaves the config
   untouched; an unchanged result writes nothing.

   extra-args: list of argument strings appended after the temp file name,
   each written with ~s (Scheme string syntax, as the callers always have).
   They are read back here and passed as an argument list, never through a
   shell; one that is not exactly one string datum is refused.  Empty for
   subcommands that take only the config.
   The helper runs with the Guix helper-runner chooses (once per run), before
   anything is copied.  Returns #t on success, #f on failure.

   Tests force the sudo path with the config-write-needs-sudo? parameter."
  (let* ((root (or install-root
                   (getenv "INSTALL_ROOT")
                   ;; Fallback: try to detect from current directory
                   (getcwd)))
         (guile-helper (find-guile-helper root)))

    (unless guile-helper
      (err (format #f "guile-config-helper.scm not found at: ~a/lib/guile-config-helper.scm"
                   root))
      (err (format #f "INSTALL_ROOT: ~a" (or (getenv "INSTALL_ROOT") "<not set>")))
      (err (format #f "Calculated install_root: ~a" root))
      (throw 'helper-not-found))

    (let ((args (map decode-helper-arg extra-args)))
      (cond
       ((memv #f args)
        (err (format #f "Not running the config helper: argument ~s is not one quoted string"
                     (list-ref extra-args (list-index not args))))
        #f)
       ((helper-runner guile-helper)
        => (lambda (runner)
             (edit-config-file
              config-file
              (lambda (tmp-file)
                (eqv? 0 (status:exit-val
                         (apply system*
                                (append runner
                                        (list guile-helper subcommand tmp-file)
                                        args))))))))
       (else #f)))))

(define* (guile-add-service config-file module service #:optional (install-root #f))
  "Add service using Guile S-expression parser.
   module: e.g., \"(gnu services ssh)\"
   service: e.g., \"(service openssh-service-type)\"
   install-root: root directory of installation (optional, will try to detect)"
  (call-guile-helper config-file "add-service"
                     (list (format #f "~s" module) (format #f "~s" service))
                     install-root))

(define* (guile-switch-to-desktop config-file #:optional (install-root #f))
  "Switch the config's base from %base-services to %desktop-services.

   %desktop-services is a SUPERSET of %base-services, so a minimal config's
   explicit network-manager / wpa-supplicant / dbus / polkit / ntp become
   duplicates and the build fails with

     guix system: error: more than one target service of type 'dbus'

   The helper removes those, and rewrites any that carried a configuration
   record into a modify-services clause so the settings are not lost with the
   service.  Returns #t on success, #f on failure."
  (call-guile-helper config-file "switch-to-desktop" '() install-root))

;;; ============================================================================
;;; Service addition functions
;;; ============================================================================

(define* (add-ssh config-file backup-dir #:optional (install-root #f))
  "Add SSH service to config file.
   Returns #t on success, #f on failure."
  (msg "Adding SSH Service")

  ;; Check if already configured
  (let ((config-content (call-with-input-file config-file read-string)))
    (if (string-contains config-content "openssh-service-type")
        (begin
          (warn "SSH service already configured")
          #t)
        (begin
          (backup-config config-file backup-dir)

          ;; Use Guile helper to add SSH service
          (if (guile-add-service config-file
                                 "(gnu services ssh)"
                                 "(service openssh-service-type)"
                                 install-root)
              (begin
                (info "[OK] SSH service added")
                (info "After reconfigure, SSH will be available on port 22")
                #t)
              (begin
                (err "Failed to add SSH service")
                (err "Please add SSH manually to /etc/config.scm")
                #f))))))

;;; ============================================================================
;;; Desktop environment addition
;;; ============================================================================

(define %duplicate-desktop-service-regexp
  ;; The instantiation form only: a modify-services clause also names these
  ;; types and is correct, not a duplicate.  Same pattern as lib.sh.
  (make-regexp "\\(service (network-manager|wpa-supplicant|dbus-root|polkit|ntp)-service-type"))

(define (grep-context-lines lines pattern after)
  "LINES matching PATTERN (a substring) plus AFTER lines following each,
   in order and without repeats -- what `grep -A AFTER' prints, minus the
   `--' separators."
  (let* ((indexed (iota (length lines)))
         (hits (filter (lambda (i) (string-contains (list-ref lines i) pattern))
                       indexed))
         (keep (lambda (i) (any (lambda (h) (and (>= i h) (<= i (+ h after)))) hits))))
    (map (lambda (i) (list-ref lines i)) (filter keep indexed))))

(define (first-regexp-group regexp lines)
  "Group 1 of the first line in LINES that REGEXP matches, or #f."
  (any (lambda (line)
         (let ((m (regexp-exec regexp line)))
           (and m (match:substring m 1))))
       lines))

(define (keyboard-layout-and-options config-content)
  "Port of lib.sh's extraction for the GNOME autostart file:
     grep -A 3 keyboard-layout | grep -oP 'keyboard-layout \"\\K[^\"]+'
     grep -A 3 keyboard-layout | grep -oP '#:options.*\"\\K[^\"]+'
   Returns (layout . options); either may be #f.  Ported as-is, including
   the greedy options pattern -- see Open questions in the stage report."
  (let ((context (grep-context-lines (string-split config-content #\newline)
                                     "keyboard-layout" 3)))
    (cons (first-regexp-group (make-regexp "keyboard-layout \"([^\"]+)") context)
          (first-regexp-group (make-regexp "#:options.*\"([^\"]+)") context))))

(define (gnome-autostart-content options)
  "The keyboard-layout.desktop file lib.sh wrote, for OPTIONS."
  (string-append
   "[Desktop Entry]\n"
   "Type=Application\n"
   "Name=Set Keyboard Layout\n"
   "Exec=sh -c 'gsettings set org.gnome.desktop.input-sources xkb-options \"['"
   options
   "']\" 2>/dev/null || true'\n"
   "Hidden=false\n"
   "NoDisplay=false\n"
   "X-GNOME-Autostart-enabled=true\n"))

(define (configure-gnome-keyboard config-file)
  "GNOME follow-up from lib.sh add_desktop: when the config has a keyboard
   layout with options, write an autostart entry that applies them."
  (let ((content (read-config config-file)))
    (cond
     ((and (string-contains content "keyboard-layout")
           (string-contains content "#:options"))
      (info "Detected keyboard layout with options - configuring GNOME keyboard layout...")
      (let* ((found (keyboard-layout-and-options content))
             (layout (car found))
             (options (cdr found)))
        (if (and layout options)
            (let* ((autostart-dir (string-append (getenv "HOME") "/.config/autostart"))
                   (autostart-file (string-append autostart-dir "/keyboard-layout.desktop"))
                   (gsettings-options (string-append "['" options "']")))
              (if (file-exists? autostart-file)
                  (info "GNOME autostart script already exists - skipping creation")
                  (begin
                    (mkdir-p autostart-dir)
                    (call-with-output-file autostart-file
                      (lambda (port) (display (gnome-autostart-content options) port)))
                    (info "[OK] GNOME autostart script created: ~/.config/autostart/keyboard-layout.desktop")
                    (info (format #f "  This will automatically set keyboard layout (~a with ~a) when GNOME starts"
                                  layout options))
                    (info "  Uses gsettings (for Wayland/GNOME) instead of setxkbmap (X11 only)")
                    (newline)
                    (warn "[WARN] IMPORTANT: GDM Login Screen Keyboard Layout")
                    (warn "   The autostart script only runs AFTER you log in.")
                    (warn "   The GDM login screen may use a different keyboard layout than the console.")
                    (warn "   If you can't log in:")
                    (warn "   1. Check GDM keyboard layout (keyboard icon at login screen)")
                    (warn "   2. Switch to text console (Ctrl+Alt+F3)")
                    (warn "   3. Log in there (uses layout from config.scm)")
                    (warn "   4. Reset password: passwd yourusername")
                    (warn "      (Type password as it should work in GDM - may need translation)")
                    (warn "   5. Switch back to graphical login (Alt+F7)")
                    (warn "   Note: Password mismatch can occur even if password doesn't use swapped keys")
                    (warn "   Once logged in, your ctrl:swapcaps layout will be active")
                    (newline)
                    (info "To manually configure keyboard layout in GNOME (if autostart doesn't work):")
                    (info (format #f "  gsettings set org.gnome.desktop.input-sources xkb-options \"~a\""
                                  gsettings-options))
                    (newline))))
            (begin
              (warn "Could not extract keyboard layout/options from config.scm")
              (warn "You may need to manually configure GNOME keyboard layout")))))
     ((string-contains content "keyboard-layout")
      (info "Keyboard layout detected without options - GNOME should inherit system layout")))))

(define (desktop-added-notes config-file desktop-name)
  "Everything lib.sh add_desktop printed after the desktop service was added."
  (info (format #f "[OK] ~a desktop added" desktop-name))
  (newline)
  (when (regexp-exec %duplicate-desktop-service-regexp (read-config config-file))
    (warn "This config instantiates a service %desktop-services already provides.")
    (warn "The build will fail with \"more than one target service of type ...\".")
    (warn "Remove the explicit entry, or move its configuration into a")
    (warn "modify-services clause so the settings are not lost with it."))
  (when (string=? desktop-name "gnome")
    (configure-gnome-keyboard config-file))
  (newline)
  (info "IMPORTANT: After running 'r' to reconfigure, you will need to:")
  (info "  1. Log out of your current session")
  (info "  2. Log back in at the graphical login screen")
  (info (format #f "  3. Select '~a' from the session menu (if multiple desktops installed)"
                desktop-name))
  (newline)
  (info "The display manager will start automatically after reconfigure.")
  (info "")
  (info "If you see text login instead of graphical login after reconfigure:")
  (info "  - Check service status: sudo herd status")
  (info "  - Look for 'gdm' service (for GNOME) or 'lightdm' (for Xfce/MATE/LXQt)")
  (info "  - Try starting manually: sudo herd start gdm"))

(define* (add-desktop config-file backup-dir #:optional (install-root #f))
  "Add desktop environment to config file.
   Prompts user for selection. Returns #t on success, #f on failure."
  (msg "Desktop Environment Selection")
  (newline)
  (display "Available desktop environments:\n")
  (display "  1) GNOME   - Full-featured, modern desktop\n")
  (display "  2) Xfce    - Lightweight, traditional desktop\n")
  (display "  3) MATE    - Classic GNOME 2 experience\n")
  (display "  4) LXQt    - Very lightweight, minimal resources\n")
  (display "  0) Cancel\n")
  (newline)
  (display "Select desktop [1-4, 0 to cancel]: ")
  (force-output)

  (let ((choice (read-line (menu-input-port))))
    (if (eof-object? choice)
        (begin
          (info "Cancelled")
          #f)
        (let* ((choice-num (string-trim-both choice))
               (desktop-service (cond
                                 ((string=? choice-num "1")
                                  '("gnome" . "gnome-desktop-service-type"))
                                 ((string=? choice-num "2")
                                  '("xfce" . "xfce-desktop-service-type"))
                                 ((string=? choice-num "3")
                                  '("mate" . "mate-desktop-service-type"))
                                 ((string=? choice-num "4")
                                  '("lxqt" . "lxqt-desktop-service-type"))
                                 ((string=? choice-num "0")
                                  #f)
                                 (else 'invalid))))
          (cond
           ((eq? desktop-service 'invalid)
            (err "Invalid choice")
            #f)
           ((not desktop-service)
            (info "Cancelled")
            #f)
           (else
            (let ((desktop-name (car desktop-service))
                  (service-type (cdr desktop-service)))
              ;; Check if already configured
              (let ((config-content (call-with-input-file config-file read-string)))
                (if (string-contains config-content "desktop-service-type")
                    (begin
                      (warn "Desktop environment already configured")
                      #t)
                    (begin
                      (backup-config config-file backup-dir)

                      ;; The display manager (GDM) lives in %desktop-services,
                      ;; not in the desktop service itself, so a config still
                      ;; built on %base-services would gain the desktop packages
                      ;; and no graphical login.  Switch the base first -- and
                      ;; via the helper, which also drops the services the new
                      ;; base already provides and preserves the configuration
                      ;; of any that carried one.  See guile-switch-to-desktop.
                      (let ((switch-ok
                             (or (not (and (string-contains config-content "%base-services")
                                           (not (string-contains config-content "%desktop-services"))))
                                 (begin
                                   (info "Switching from %base-services to %desktop-services for desktop support...")
                                   (if (guile-switch-to-desktop config-file install-root)
                                       (begin
                                         (info "[OK] Switched to %desktop-services")
                                         (info "  Services %desktop-services already provides (NetworkManager,")
                                         (info "  wpa-supplicant, dbus, polkit, ntp) were removed from the explicit")
                                         (info "  list; any that carried configuration were preserved as")
                                         (info "  modify-services clauses.")
                                         #t)
                                       #f)))))
                        (cond
                         ((not switch-ok)
                          (err "Could not switch to %desktop-services")
                          (err "Aborting rather than leaving a config that cannot build.")
                          (err "Change %base-services to %desktop-services manually, and remove the")
                          (err "explicit network-manager/wpa-supplicant/dbus/polkit/ntp services.")
                          #f)
                         ;; Use Guile helper to add desktop service
                         ((guile-add-service config-file
                                             "(gnu services desktop)"
                                             (format #f "(service ~a)" service-type)
                                             install-root)
                          (desktop-added-notes config-file desktop-name)
                          #t)
                         (else
                          (err "Failed to add desktop service")
                          (err (format #f "Please add ~a manually to /etc/config.scm"
                                       desktop-name))
                          #f)))))))))))))

;;; ============================================================================
;;; Console font (high-DPI displays)
;;; ============================================================================

(define %console-font-dir "/run/current-system/profile/share/consolefonts")

(define (large-console-fonts names)
  "Pure port of lib.sh's
     ls DIR | grep -E '24|32|36' | head -10 | sed 's/\\.psf.*$//' | sort -u
   NAMES is the directory listing in ls order."
  (let* ((large (filter (lambda (name)
                          (or (string-contains name "24")
                              (string-contains name "32")
                              (string-contains name "36")))
                        names))
         (first-ten (take large (min 10 (length large))))
         (stripped (map (lambda (name)
                          (let ((cut (string-contains name ".psf")))
                            (if cut (substring name 0 cut) name)))
                        first-ten)))
    (sort (delete-duplicates stripped) string<?)))

(define (font-columns fonts)
  "Lines showing FONTS in 3 columns, column-major, each cell %-25s --
   the layout lib.sh printed."
  (let* ((count (length fonts))
         (cols 3)
         (rows (quotient (+ count cols -1) cols)))
    (map (lambda (row)
           (string-append
            "  "
            (string-concatenate
             (filter-map (lambda (col)
                           (let ((idx (+ row (* col rows))))
                             (and (< idx count)
                                  (format #f "~25a" (list-ref fonts idx)))))
                         (iota cols)))))
         (iota rows))))

(define (console-font-service-expr font-name)
  "The service expression lib.sh add_console_font passed to the helper."
  (format #f "(service console-font-service-type (map (lambda (tty) (cons tty \"~a\")) '(\"tty1\" \"tty2\" \"tty3\" \"tty4\" \"tty5\" \"tty6\")))"
          font-name))

(define* (add-console-font config-file backup-dir #:optional (install-root #f)
                           #:key (font-dir %console-font-dir))
  "Configure a larger console font for tty1-tty6 (port of lib.sh
   add_console_font).  Reads the font name from (menu-input-port).
   Returns #t on success, #f on failure."
  (msg "Console Font Configuration")
  (newline)
  (display "This will configure a larger console font for all TTYs (tty1-tty6).\n")
  (display "Recommended for high-DPI displays like Framework 13.\n")
  (newline)
  (if (string-contains (read-config config-file) "console-font-service-type")
      (begin
        (warn "Console font already configured")
        #t)
      (begin
        (display "Available large fonts:\n")
        (if (and (file-exists? font-dir) (file-is-directory? font-dir))
            (let ((fonts (large-console-fonts
                          (or (scandir font-dir
                                       (lambda (name)
                                         (not (member name '("." "..")))))
                              '()))))
              (if (null? fonts)
                  (display "  (No large fonts found - will use default)\n")
                  (for-each (lambda (line) (display line) (newline))
                            (font-columns fonts))))
            (display "  (Font directory not found - will use default)\n"))
        (newline)
        (display "Enter font name (default: solar24x32): ")
        (force-output)
        (let* ((answer (read-line (menu-input-port)))
               (trimmed (if (eof-object? answer) "" (string-trim-both answer)))
               (font-name (if (string-null? trimmed) "solar24x32" trimmed)))
          (backup-config config-file backup-dir)

          ;; guile-add-service imports (gnu services base) itself, inside the
          ;; use-modules form; no separate module edit is needed.
          (if (guile-add-service config-file
                                 "(gnu services base)"
                                 (console-font-service-expr font-name)
                                 install-root)
              (begin
                (info (format #f "[OK] Console font '~a' configured for all TTYs" font-name))
                (info "Font will be applied after running 'r' to reconfigure")
                #t)
              (begin
                (err "Failed to add console font service")
                (err "You can add it manually to /etc/config.scm:")
                (newline)
                (display "  (service console-font-service-type\n")
                (display "           (map (lambda (tty)\n")
                (format #t "                  (cons tty \"~a\"))\n" font-name)
                (display "                '(\"tty1\" \"tty2\" \"tty3\" \"tty4\" \"tty5\" \"tty6\")))\n")
                (newline)
                #f))))))

;;; ============================================================================
;;; Package management
;;; ============================================================================

(define %common-package-exprs
  ;; The packages menu option 3 adds, as config expressions.
  '((specification->package "emacs")
    (specification->package "git")
    (specification->package "vim")
    (specification->package "htop")
    (specification->package "curl")
    (specification->package "wget")
    (specification->package "go")))

(define (helper-expression-args exprs)
  "EXPRS as call-guile-helper arguments: each written as Scheme text, then
   written again with ~s, the way guile-add-service writes its arguments;
   call-guile-helper reads that second layer back."
  (map (lambda (expr) (format #f "~s" (format #f "~s" expr))) exprs))

(define* (add-packages config-file backup-dir #:optional (install-root #f))
  "Add common packages to config file, through guile-config-helper
   add-packages: each package is added once to whatever packages field the
   config has (an absent field means %base-packages).
   Returns #t on success, #f on failure."
  (msg "Adding Common Packages")

  ;; Check if already configured
  (let ((config-content (call-with-input-file config-file read-string)))
    (if (string-contains config-content "specification->package")
        (begin
          (warn "Custom packages already defined")
          #t)
        (begin
          (backup-config config-file backup-dir)

          (if (call-guile-helper config-file "add-packages"
                                 (helper-expression-args %common-package-exprs)
                                 install-root)
              (begin
                (info "[OK] Added: emacs, git, vim, htop, curl, wget, go")
                #t)
              (begin
                (err "Failed to add packages")
                (err "Please add them manually to /etc/config.scm")
                #f))))))

;;; ============================================================================
;;; Nonguix channel management
;;; ============================================================================

;; Channel introductions: the first signed commit and the key that signed it.
;; `guix pull' authenticates a channel only when it carries one.  Must equal
;; what lib/common.go writes (guixChannelIntroduction* and
;; NonguixChannelsContent); lib/common_test.go
;; (TestChannelIntroductionsMatchGuile) compares the two.
(define %guix-introduction-commit "9edb3f66fd807b096b48283debdcddccfea34bad")
(define %guix-introduction-fingerprint
  "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA")
(define %nonguix-introduction-commit "897c1a470da759236cc11798f4e0a5f7d4d59fbc")
(define %nonguix-introduction-fingerprint
  "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5")

(define %default-guix-git-url "https://git.savannah.gnu.org/git/guix.git")
(define %default-nonguix-git-url "https://gitlab.com/nonguix/nonguix")

(define (non-empty-env name)
  "The value of environment variable NAME, or #f when unset or empty
   (bash's ${NAME:-default} treats both the same way)."
  (let ((value (getenv name)))
    (and value (not (string-null? value)) value)))

(define (channel-urls-from-environment)
  "(guix-url . nonguix-url): GUIX_GIT_URL and NONGUIX_GIT_URL, or the
   defaults.  GUIX_REGION is not consulted (see lib_purpose.txt)."
  (cons (or (non-empty-env "GUIX_GIT_URL") %default-guix-git-url)
        (or (non-empty-env "NONGUIX_GIT_URL") %default-nonguix-git-url)))

(define (channels-scm-text guix-url nonguix-url)
  "The text of a channels.scm with the guix and nonguix channels at GUIX-URL
   and NONGUIX-URL, each with its introduction.  Pure: no I/O."
  (format #f ";; Guix channels configuration
;; Generated with regional mirror optimization

(list (channel
        (name 'guix)
        (url ~s)
        (branch \"master\")
        (introduction
         (make-channel-introduction
          ~s
          (openpgp-fingerprint
           ~s))))
      (channel
        (name 'nonguix)
        (url ~s)
        (branch \"master\")
        (introduction
         (make-channel-introduction
          ~s
          (openpgp-fingerprint
           ~s)))))
"
          guix-url %guix-introduction-commit %guix-introduction-fingerprint
          nonguix-url %nonguix-introduction-commit %nonguix-introduction-fingerprint))

(define (display-manual-nonguix-instructions)
  "The channels.scm text to write by hand, printed when the user declines
   generation."
  (info "To add nonguix channel manually, create ~/.config/guix/channels.scm:")
  (newline)
  (display "(cons* (channel\n")
  (display "        (name 'nonguix)\n")
  (display "        (url \"https://gitlab.com/nonguix/nonguix\")\n")
  (display "        (branch \"master\")\n")
  (display "        (introduction\n")
  (display "         (make-channel-introduction\n")
  (format #t "          ~s\n" %nonguix-introduction-commit)
  (display "          (openpgp-fingerprint\n")
  (format #t "           ~s))))\n" %nonguix-introduction-fingerprint)
  (display "       %default-channels)\n")
  (newline)
  (info "Then run: guix pull && sudo guix system reconfigure /etc/config.scm"))

(define* (add-nonguix-info #:optional (install-root #f)
                           #:key (generate-default "Y"))
  "Display nonguix channel information and optionally generate channels.scm
   from channels-scm-text.  No bash is run.
   install-root: kept for the callers' signature; nothing is read from it.
   generate-default: the answer Enter gives to the generate question -- \"Y\"
   for the shared menus, \"N\" for raspberry-pi, whose bash asked [y/N]."
  (msg "Nonguix Channel (for proprietary software/firmware)")
  (newline)
  (info "Nonguix provides:")
  (info "  - Proprietary firmware (WiFi, graphics drivers)")
  (info "  - Non-free software (Steam, Discord, etc.)")
  (newline)

  (let* ((channels-file (string-append (getenv "HOME") "/.config/guix/channels.scm"))
         (channels-dir (dirname channels-file)))

    ;; Create config directory if needed (mkdir -p, as lib.sh did)
    (mkdir-p channels-dir)

    (if (ask-yes "Generate channels.scm with regional mirror optimization?"
                 generate-default)
        (let* ((urls (channel-urls-from-environment))
               (text (channels-scm-text (car urls) (cdr urls))))
          (call-with-output-file channels-file
            (lambda (port) (display text port)))
          (success (format #f "Created ~a with optimized mirrors" channels-file))
          (newline)
          (display text)
          (newline)
          (info "Then run: guix pull && sudo guix system reconfigure /etc/config.scm")
          #t)
        ;; User declined generation
        (begin
          (display-manual-nonguix-instructions)
          #t))))

;;; ============================================================================
;;; System reconfiguration
;;; ============================================================================

(define (run-system-reconfigure config-file)
  "Really reconfigure.  Tests pass their own runner instead."
  (zero? (system* "sudo" "guix" "system" "reconfigure" config-file)))

(define* (reconfigure config-file #:key (runner run-system-reconfigure))
  "Apply changes by reconfiguring system, behind the same confirmation as
   lib.sh.  Returns #t on success, #f on failure or when cancelled."
  (msg "System Reconfigure")
  (newline)
  (info "This will apply all changes to your system.")
  (info (format #f "Current config: ~a" config-file))
  (newline)

  (if (ask-yes "Proceed with system reconfigure?")
      ;; Checked before reconfiguring, as lib.sh did.
      (let* ((has-desktop (string-contains (read-config config-file)
                                           "desktop-service-type"))
             (ok (runner config-file)))
        (when (and ok has-desktop)
          (newline)
          (info "==========================================")
          (info "Desktop Environment Configured")
          (info "==========================================")
          (newline)
          (info "To start using your desktop environment:")
          (info "  1. Log out of your current session")
          (info "  2. Log back in at the graphical login screen")
          (info "  3. Select your desktop from the session menu (if multiple installed)")
          (newline)
          (info "The display manager should now be running.")
          (info "If you're on a text console, switch to tty1 or tty7 to see the login screen.")
          (newline))
        ok)
      (begin
        (info "Cancelled")
        #f)))

;;; ============================================================================
;;; Config file viewing and editing
;;; ============================================================================

(define (edit-config config-file)
  "Edit config file with fallback editors.
   Returns #t on success, #f on failure."
  (let ((editor (or (getenv "EDITOR") "nano")))
    (cond
     ((not (zero? (system (format #f "command -v ~a >/dev/null 2>&1" editor))))
      ;; Editor not found, try nano
      (if (zero? (system "command -v nano >/dev/null 2>&1"))
          (zero? (system (format #f "nano ~s" config-file)))
          ;; Try vi as last resort
          (if (zero? (system "command -v vi >/dev/null 2>&1"))
              (zero? (system (format #f "vi ~s" config-file)))
              (begin
                (err "No editor found. Install nano or set EDITOR variable")
                #f))))
     (else
      (zero? (system (format #f "~a ~s" editor config-file)))))))

(define (view-config config-file)
  "View config file with fallback pagers.
   Returns #t on success, #f on failure."
  (cond
   ((zero? (system "command -v less >/dev/null 2>&1"))
    (zero? (system (format #f "less ~s" config-file))))
   ((zero? (system "command -v more >/dev/null 2>&1"))
    (zero? (system (format #f "more ~s" config-file))))
   (else
    ;; No pager, show first 100 lines
    (let* ((port (open-input-pipe (format #f "cat ~s | head -100" config-file)))
           (content (read-string port)))
      (close-pipe port)
      (display content)
      (info "Install 'less' for better viewing (currently showing first 100 lines)")
      (press-enter-to-continue (menu-input-port))))))

;;; ============================================================================
;;; Screen management
;;; ============================================================================

(define (clear-screen)
  "Clear screen with fallback."
  (if (zero? (system "command -v clear >/dev/null 2>&1"))
      (system "clear")
      (display "\n\n========================================\n\n")))
