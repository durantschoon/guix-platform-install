#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-oracle-preferences.scm --- tests for first-boot preference editing.
;;;
;;; Guile per the language policy.  Modelled on test-oracle-image.scm, but with
;;; one important difference: these tests are FULLY OFFLINE.  No `guix system`,
;;; no `guix time-machine`, no network, and -- most importantly -- no contact
;;; with the real /etc/config.scm.  (Section 11 runs the helper the way
;;; preferences.scm does, so with guix on PATH that is an offline `guix repl`;
;;; section 12 replaces guix with a recording stub.)  Every config in here is a fixture written into a
;;; temporary directory, because a test suite that edits the machine it runs on
;;; is not a test suite.
;;;
;;; What makes that possible is that the transformation in
;;; lib/guile-config-helper.scm is a pure function from S-expression to
;;; S-expression.  The assertions call it directly.  Only the four checks that
;;; are ABOUT file handling -- byte-identity, failure atomicity -- go through
;;; the subprocess CLI, because that is the property being tested.
;;;
;;; Run: guile --no-auto-compile -s oracle/tests/test-oracle-preferences.scm
;;; Exits 0 if every check passes, 1 otherwise.  Requires guile only.

(use-modules (ice-9 popen)
             (ice-9 format)
             (ice-9 match)
             (ice-9 textual-ports)
             (srfi srfi-1))

;;; ---------------------------------------------------------------------------
;;; Locating the repository
;;; ---------------------------------------------------------------------------

(define (absolute path)
  "Resolve PATH against the working directory if it is not already absolute."
  (if (string-prefix? "/" path)
      path
      (string-append (getcwd) "/" path)))

(define script-directory (absolute (dirname (car (command-line)))))
(define repository-root (dirname (dirname script-directory)))
(define helper-file
  (string-append repository-root "/lib/guile-config-helper.scm"))
(define preferences-file
  (string-append repository-root "/oracle/postinstall/preferences.scm"))

;;; ---------------------------------------------------------------------------
;;; Reporting
;;; ---------------------------------------------------------------------------
;;;
;;; ASCII only, and every ANSI escape is written "\x1b[".  Guile has no octal
;;; string escape, so writing that introducer with a leading octal 033 instead
;;; yields NUL followed by the two characters "33".

(define failures 0)
(define checks 0)

(define (pass text)
  (set! checks (+ checks 1))
  (format #t "  \x1b[0;32m[OK]\x1b[0m   ~a\n" text))

(define (fail text detail)
  (set! checks (+ checks 1))
  (set! failures (+ failures 1))
  (format #t "  \x1b[0;31m[FAIL]\x1b[0m ~a\n" text)
  (unless (string-null? detail)
    (for-each (lambda (line) (format #t "         ~a\n" line))
              (string-split (string-trim-right detail) #\newline))))

(define* (check text ok? #:optional (detail ""))
  (if ok? (pass text) (fail text detail)))

(define (section title)
  (format #t "\n\x1b[1;34m~a\x1b[0m\n" title))

;;; ---------------------------------------------------------------------------
;;; Loading the helper's definitions without running it
;;; ---------------------------------------------------------------------------

(define (load-helper-bindings file)
  "Evaluate FILE's top-level definitions into a fresh module and return it.

   lib/guile-config-helper.scm is a script: its last form is
   (main (command-line)).  Loading it the ordinary way would dispatch on this
   test's own argv, print the usage text and exit 1 before a single assertion
   ran.  So the forms are read one at a time and that final application is
   skipped -- everything else, including the (use-modules ...) at the top, is
   evaluated as written.  Nothing in the helper is modified to accommodate
   this."
  (let ((module (make-fresh-user-module)))
    (call-with-input-file file
      (lambda (port)
        (let loop ()
          (let ((form (read port)))
            (unless (eof-object? form)
              (unless (and (pair? form) (eq? (car form) 'main))
                (eval form module))
              (loop))))))
    module))

(define helper-module (load-helper-bindings helper-file))
(define (helper name) (module-ref helper-module name))

(define set-os-host-name    (helper 'set-os-host-name))
(define set-os-timezone     (helper 'set-os-timezone))
(define set-os-login-shell  (helper 'set-os-login-shell))
(define config-set-host-name   (helper 'config-set-host-name))
(define config-set-timezone    (helper 'config-set-timezone))
(define config-set-login-shell (helper 'config-set-login-shell))
(define record-field-ref    (helper 'record-field-ref))
(define record-has-field?   (helper 'record-has-field?))
(define collect-forms       (helper 'collect-forms))
(define user-account-form?  (helper 'user-account-form?))
;;; read-config replaces the old read-config/gexp, which no longer exists:
;;; (guix read-print) parses gexps natively, so the read-hash-extend variant was
;;; deleted in 3a364db and the ordinary reader is now the gexp-capable one.
(define read-config         (helper 'read-config))

;;; blank? is true for comments, vertical space and page breaks alike -- every
;;; node the reader now interleaves among real forms.  Needed here because a
;;; config's top-level item count is no longer its form count.
(define blank?              (helper 'blank?))

(define (code-forms exprs)
  "The real S-expressions of EXPRS, without comment or blank-line nodes."
  (remove blank? exprs))

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;; ---------------------------------------------------------------------------

(define %fixture-os
  '(operating-system
    (host-name "guix-oracle")
    (timezone "America/New_York")
    (locale "en_US.utf8")
    (users (cons (user-account
                  (name "guix")
                  (comment "Guix User")
                  (group "users")
                  (home-directory "/home/guix")
                  (supplementary-groups '("wheel" "netdev")))
                 %base-user-accounts))
    (packages %base-packages)
    (services %base-services)))

(define %fixture-config
  (list '(use-modules (gnu))
        %fixture-os))

;;; An account that already carries a shell, to prove bash removes it.
(define %fixture-os/zsh
  (set-os-login-shell %fixture-os "guix" "zsh"))

;;; The name written as a VARIABLE, which is what oracle-image.scm does and
;;; therefore what /run/current-system/configuration.scm contains.  No string
;;; match is possible here.
(define %fixture-os/variable-name
  '(operating-system
    (host-name %host-name)
    (timezone %timezone)
    (users (cons (user-account
                  (name %user-name)
                  (group "users"))
                 %base-user-accounts))
    (packages %base-packages)))

(define (os-fields-except os name)
  "OS's fields with field NAME dropped, for 'and nothing else' assertions."
  (filter (lambda (f) (not (and (pair? f) (eq? (car f) name))))
          (cdr os)))

(define (sole-account os)
  (let ((accounts (collect-forms user-account-form? os)))
    (and (= 1 (length accounts)) (car accounts))))

(define (count-fields os name)
  (length (filter (lambda (f) (and (pair? f) (eq? (car f) name))) (cdr os))))

;;; ---------------------------------------------------------------------------
;;; Temporary working directory
;;; ---------------------------------------------------------------------------

(define work-dir
  (string-append "/tmp/oracle-preferences-test-" (number->string (getpid))))

(unless (file-exists? work-dir) (mkdir work-dir))

(define (work-file name) (string-append work-dir "/" name))

(define (write-text file text)
  (call-with-output-file file (lambda (port) (display text port))))

(define (read-text file)
  (call-with-input-file file get-string-all))

(define (shell-quote s)
  "Single-quote S for /bin/sh, escaping any embedded single quote."
  (string-append "'" (string-join (string-split s #\') "'\\''") "'"))

(define (run-helper . args)
  "Run the helper as a subprocess.  Returns (EXIT-STATUS . COMBINED-OUTPUT).

   The four file-handling checks go through this rather than calling the pure
   functions, because 'writes nothing when nothing changed' and 'leaves the
   file alone when it refuses' are properties of the CLI layer, not of the
   transformation."
  (let* ((command (string-append
                   "guile --no-auto-compile -s " (shell-quote helper-file) " "
                   (string-join (map shell-quote args) " ")
                   " 2>&1"))
         (port (open-input-pipe command))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

;;; ---------------------------------------------------------------------------
;;; 1. Setting the hostname rewrites (host-name ...) and nothing else.
;;; ---------------------------------------------------------------------------

(section "1. Host name")

(let ((result (set-os-host-name %fixture-os "my-box")))
  (check "host-name is rewritten"
         (equal? (record-field-ref result 'host-name) "my-box")
         (format #f "got: ~s" (record-field-ref result 'host-name)))
  (check "exactly one host-name field remains"
         (= 1 (count-fields result 'host-name)))
  (check "every other field is untouched"
         (equal? (os-fields-except result 'host-name)
                 (os-fields-except %fixture-os 'host-name))
         (format #f "got: ~s" (os-fields-except result 'host-name))))

;; A host-name written as a variable reference is still replaceable.
(let ((result (set-os-host-name %fixture-os/variable-name "my-box")))
  (check "a variable host-name is replaced by the literal"
         (equal? (record-field-ref result 'host-name) "my-box")))

;;; ---------------------------------------------------------------------------
;;; 2. Setting the timezone rewrites (timezone ...) and nothing else.
;;; ---------------------------------------------------------------------------

(section "2. Timezone")

(let ((result (set-os-timezone %fixture-os "Europe/Berlin")))
  (check "timezone is rewritten"
         (equal? (record-field-ref result 'timezone) "Europe/Berlin")
         (format #f "got: ~s" (record-field-ref result 'timezone)))
  (check "exactly one timezone field remains"
         (= 1 (count-fields result 'timezone)))
  (check "every other field is untouched"
         (equal? (os-fields-except result 'timezone)
                 (os-fields-except %fixture-os 'timezone))))

;;; ---------------------------------------------------------------------------
;;; 3. zsh adds (shell (file-append zsh "/bin/zsh")) to the user-account.
;;; ---------------------------------------------------------------------------

(section "3. Login shell: the shell field")

(let* ((result  (set-os-login-shell %fixture-os "guix" "zsh"))
       (account (sole-account result)))
  (check "the user-account is still the only one"
         (and account #t))
  (check "shell is (file-append zsh \"/bin/zsh\")"
         (equal? (record-field-ref account 'shell)
                 '(file-append zsh "/bin/zsh"))
         (format #f "got: ~s" (and account (record-field-ref account 'shell))))
  (check "the account's other fields are untouched"
         (equal? (filter (lambda (f) (not (eq? (car f) 'shell))) (cdr account))
                 (cdr (sole-account %fixture-os)))))

;; The account whose name is a variable, not a string: matching by name is
;; impossible, and a single account must still be found.
(let* ((result  (set-os-login-shell %fixture-os/variable-name "guix" "fish"))
       (account (sole-account result)))
  (check "an account named by variable is still found"
         (equal? (record-field-ref account 'shell)
                 '(file-append fish "/bin/fish"))
         (format #f "got: ~s" (and account (record-field-ref account 'shell)))))

;;; ---------------------------------------------------------------------------
;;; 4. zsh also joins the system packages.
;;; ---------------------------------------------------------------------------

(section "4. Login shell: the package must be in the closure")

(let ((result (set-os-login-shell %fixture-os "guix" "zsh")))
  (check "zsh is added to packages"
         (equal? (record-field-ref result 'packages)
                 '(append (list zsh) %base-packages))
         (format #f "got: ~s" (record-field-ref result 'packages))))

;; An existing explicit package list is extended, not replaced.
(let* ((os '(operating-system
             (host-name "h")
             (users (cons (user-account (name "guix")) %base-user-accounts))
             (packages (append (list git vim) %base-packages))))
       (result (set-os-login-shell os "guix" "zsh")))
  (check "an existing package list is extended, not replaced"
         (equal? (record-field-ref result 'packages)
                 '(append (list git vim zsh) %base-packages))
         (format #f "got: ~s" (record-field-ref result 'packages))))

;; A package already present is not duplicated.
(let* ((os '(operating-system
             (host-name "h")
             (users (cons (user-account (name "guix")) %base-user-accounts))
             (packages (append (list zsh) %base-packages))))
       (result (set-os-login-shell os "guix" "zsh")))
  (check "an already-present package is not duplicated"
         (equal? (record-field-ref result 'packages)
                 '(append (list zsh) %base-packages))))

;; ... and the module that binds the package variable is imported, or the
;; reconfigure dies with "zsh: unbound variable".
(let ((result (config-set-login-shell %fixture-config "guix" "zsh")))
  (check "(gnu packages shells) is imported"
         (equal? (car result) '(use-modules (gnu) (gnu packages shells)))
         (format #f "got: ~s" (car result))))

;;; ---------------------------------------------------------------------------
;;; 5. bash writes NO shell field, and removes one if present.
;;; ---------------------------------------------------------------------------

(section "5. bash omits the field entirely")

(let* ((result  (set-os-login-shell %fixture-os "guix" "bash"))
       (account (sole-account result)))
  (check "bash writes no shell field"
         (not (record-has-field? account 'shell))
         (format #f "got: ~s" account))
  (check "bash on a config that had none is a complete no-op"
         (equal? result %fixture-os)
         (format #f "got: ~s" result)))

(let* ((account/before (sole-account %fixture-os/zsh))
       (result  (set-os-login-shell %fixture-os/zsh "guix" "bash"))
       (account (sole-account result)))
  (check "the fixture really did carry a zsh shell to begin with"
         (record-has-field? account/before 'shell))
  (check "bash removes an existing shell field"
         (not (record-has-field? account 'shell))
         (format #f "got: ~s" account))
  (check "bash adds no package of its own"
         ;; zsh stays in packages: removing a package the user may now depend
         ;; on is destructive, and an unused package costs disk, not a login.
         (equal? (record-field-ref result 'packages)
                 (record-field-ref %fixture-os/zsh 'packages))))

;;; ---------------------------------------------------------------------------
;;; 6. An unchanged preference leaves the config byte-identical.
;;; ---------------------------------------------------------------------------

(section "6. An unchanged preference changes nothing")

(check "setting the host name it already has is an identity"
       (equal? (set-os-host-name %fixture-os "guix-oracle") %fixture-os))
(check "setting the timezone it already has is an identity"
       (equal? (set-os-timezone %fixture-os "America/New_York") %fixture-os))

;; And at the file level, where "identity" has to mean the bytes, not just the
;; S-expressions: write-config pretty-prints, so a needless write would reflow
;; the whole file and drop every comment in it.
(let* ((file (work-file "unchanged.scm"))
       (text (string-append
              ";; A comment that a needless rewrite would destroy.\n"
              "(use-modules (gnu))\n"
              "\n"
              "(operating-system\n"
              "  (host-name \"guix-oracle\")\n"
              "  (timezone \"America/New_York\"))\n")))
  (write-text file text)
  (let ((result (run-helper "set-host-name" file "guix-oracle")))
    (check "re-setting the same host name exits 0"
           (eqv? 0 (car result)) (cdr result))
    (check "re-setting the same host name leaves the file byte-identical"
           (string=? text (read-text file))
           (read-text file)))
  (let ((result (run-helper "set-timezone" file "America/New_York")))
    (check "re-setting the same timezone leaves the file byte-identical"
           (and (eqv? 0 (car result)) (string=? text (read-text file)))
           (read-text file))))

;;; ---------------------------------------------------------------------------
;;; 7. The result still reads back as one well-formed operating-system form.
;;; ---------------------------------------------------------------------------

(section "7. The written file still parses")

(let ((file (work-file "roundtrip.scm")))
  (write-text file
              (string-append
               "(use-modules (gnu))\n"
               "(operating-system\n"
               "  (host-name \"guix-oracle\")\n"
               "  (timezone \"America/New_York\")\n"
               "  (users (cons (user-account (name \"guix\")"
               " (group \"users\")) %base-user-accounts))\n"
               "  (packages %base-packages))\n"))
  (let ((r1 (run-helper "set-host-name" file "my-box"))
        (r2 (run-helper "set-timezone" file "Europe/Berlin"))
        (r3 (run-helper "set-login-shell" file "guix" "zsh")))
    (check "three successive edits all exit 0"
           (and (eqv? 0 (car r1)) (eqv? 0 (car r2)) (eqv? 0 (car r3)))
           (string-append (cdr r1) (cdr r2) (cdr r3))))
  (let* ((exprs (read-config file))
         (systems (collect-forms (helper 'operating-system-form?) exprs)))
    (check "the file reads back without error"
           (pair? exprs))
    (check "it contains exactly one operating-system form"
           (= 1 (length systems))
           (format #f "found ~a" (length systems)))
    (let ((os (car systems)))
      (check "all three edits are present together"
             (and (equal? (record-field-ref os 'host-name) "my-box")
                  (equal? (record-field-ref os 'timezone) "Europe/Berlin")
                  (equal? (record-field-ref (sole-account os) 'shell)
                          '(file-append zsh "/bin/zsh")))
             (format #f "got: ~s" os)))))

;; A real Guix config contains gexps, which Guile's stock reader cannot read at
;; all ("Unknown # object: \"#~\"").  They must survive the round trip, or the
;; first edit on a real machine writes a config that no longer builds.
(let ((file (work-file "gexps.scm")))
  (write-text file
              (string-append
               "(use-modules (gnu))\n"
               "(define %program (program-file \"p\" #~(begin (display #$foo))))\n"
               "(operating-system\n"
               "  (host-name \"guix-oracle\")\n"
               "  (users (cons (user-account (name \"guix\"))"
               " %base-user-accounts))\n"
               "  (packages %base-packages))\n"))
  (let ((before (code-forms (read-config file))))
    (check "a config containing #~ and #$ can be read at all"
           (= 3 (length before))
           (format #f "read ~a forms" (length before)))
    ;; f9dff27 asserted here that #~ read as (gexp ...) and #$ as (ungexp ...),
    ;; which was true of the read-hash-extend reader it had just added.  3a364db
    ;; deleted that reader: (guix read-print) keeps gexps in their own syntax
    ;; both ways, so the assertion is inverted -- the round trip must NOT
    ;; rewrite #~ into (gexp ...).  That spelling is what a human then has to
    ;; read in their own config file.
    (let ((result (run-helper "set-host-name" file "my-box")))
      (check "a config containing gexps can be edited" (eqv? 0 (car result))
             (cdr result)))
    (let ((text (read-text file)))
      (check "the written config still spells gexps #~, not (gexp ...)"
             (and (string-contains text "#~") (string-contains text "#$")
                  (not (string-contains text "(gexp ")))
             text))
    (let ((after (code-forms (read-config file))))
      (check "the gexp form survives the write unchanged"
             (equal? (list-ref before 1) (list-ref after 1))
             (format #f "got: ~s" (list-ref after 1)))
      (check "a second read/write is stable"
             (begin (run-helper "set-host-name" file "my-box")
                    (equal? after (code-forms (read-config file))))))))

;;; ---------------------------------------------------------------------------
;;; 8. A config lacking the field being set is handled, never silently dropped.
;;; ---------------------------------------------------------------------------

(section "8. Missing fields are inserted or refused, never dropped")

;; Inserted: host-name and timezone are plain scalars with an obvious place.
(let* ((os '(operating-system (locale "en_US.utf8")))
       (result (set-os-timezone os "Europe/Berlin")))
  (check "an absent timezone is inserted"
         (equal? (record-field-ref result 'timezone) "Europe/Berlin")
         (format #f "got: ~s" result))
  (check "it is inserted exactly once"
         (= 1 (count-fields result 'timezone)))
  (check "the fields that were there are kept"
         (equal? (record-field-ref result 'locale) "en_US.utf8")))

(let* ((os '(operating-system (locale "en_US.utf8")))
       (result (set-os-host-name os "my-box")))
  (check "an absent host-name is inserted"
         (equal? (record-field-ref result 'host-name) "my-box")))

;; Inserted: an absent packages field means the default, %base-packages, so the
;; correct insertion is an append onto it.
(let* ((os '(operating-system
             (host-name "h")
             (users (cons (user-account (name "guix")) %base-user-accounts))))
       (result (set-os-login-shell os "guix" "zsh")))
  (check "an absent packages field is inserted as an append on %base-packages"
         (equal? (record-field-ref result 'packages)
                 '(append (list zsh) %base-packages))
         (format #f "got: ~s" (record-field-ref result 'packages))))

;; Refused: there is no correct guess for which account to edit.
(define (refuses? thunk)
  "Return the refusal message if THUNK throws config-edit-error, else #f."
  (catch 'config-edit-error
    (lambda () (thunk) #f)
    (lambda (key message) message)))

(let ((message (refuses? (lambda ()
                           (set-os-login-shell
                            '(operating-system (host-name "h")) "guix" "zsh")))))
  (check "a config with no user-account is refused, not silently unchanged"
         (and message #t))
  (check "and the refusal says what was wrong"
         (and message (string-contains message "user-account"))
         (or message "no message")))

(let* ((os '(operating-system
             (host-name "h")
             (users (list (user-account (name "alice"))
                          (user-account (name "bob"))))))
       (message (refuses? (lambda () (set-os-login-shell os "carol" "zsh")))))
  (check "an ambiguous account choice is refused rather than guessed"
         (and message #t))
  (check "and the refusal names the user it could not find"
         (and message (string-contains message "carol"))
         (or message "no message")))

(let ((message (refuses? (lambda () (config-set-host-name '((use-modules (gnu)))
                                                          "my-box")))))
  (check "a file with no operating-system form is refused"
         (and message (string-contains message "operating-system"))
         (or message "no message")))

(let ((message (refuses? (lambda () (set-os-login-shell %fixture-os "guix" "ksh")))))
  (check "an unsupported shell is refused and the choices listed"
         (and message
              (string-contains message "bash")
              (string-contains message "zsh")
              (string-contains message "fish"))
         (or message "no message")))

;;; ---------------------------------------------------------------------------
;;; 9. The original file is untouched when the edit fails.
;;; ---------------------------------------------------------------------------

(section "9. A failed edit leaves the file alone")

(let* ((file (work-file "ambiguous.scm"))
       (text (string-append
              "(use-modules (gnu))\n"
              "(operating-system\n"
              "  (host-name \"guix-oracle\")\n"
              "  (users (list (user-account (name \"alice\"))\n"
              "               (user-account (name \"bob\")))))\n")))
  (write-text file text)
  (let ((result (run-helper "set-login-shell" file "carol" "zsh")))
    (check "an ambiguous edit exits non-zero"
           (not (eqv? 0 (car result))) (cdr result))
    (check "it reports the failure as [ERROR]"
           (string-contains (cdr result) "[ERROR]") (cdr result))
    (check "and the file is byte-identical to before"
           (string=? text (read-text file))
           (read-text file))))

(let* ((file (work-file "badshell.scm"))
       (text (string-append
              "(use-modules (gnu))\n"
              "(operating-system\n"
              "  (host-name \"guix-oracle\")\n"
              "  (users (cons (user-account (name \"guix\"))"
              " %base-user-accounts)))\n")))
  (write-text file text)
  (let ((result (run-helper "set-login-shell" file "guix" "ksh")))
    (check "an unsupported shell exits non-zero"
           (not (eqv? 0 (car result))) (cdr result))
    (check "and the file is byte-identical to before"
           (string=? text (read-text file))
           (read-text file))))

;;; ---------------------------------------------------------------------------
;;; 10. ASCII only, and no octal-escaped ANSI introducer.
;;; ---------------------------------------------------------------------------

(section "10. Readable over the OCI serial console")

(define (non-ascii-characters text)
  (delete-duplicates
   (filter (lambda (c) (> (char->integer c) 127)) (string->list text))))

;;; The forbidden escape, assembled at run time rather than written as a
;;; literal.  Spelling it out here would make this file contain the very
;;; sequence it exists to reject, and the check would fail on itself.
(define %octal-escape-introducer (string-append "\\" "033["))

(for-each
 (lambda (file)
   (let* ((name (basename file))
          (text (if (file-exists? file) (read-text file) #f)))
     (if (not text)
         (fail (string-append name " exists") file)
         (let ((offenders (non-ascii-characters text)))
           (check (string-append name " is ASCII only")
                  (null? offenders)
                  (format #f "found: ~s" offenders))
           ;; Guile has no octal string escape, so an ANSI introducer written
           ;; with a leading octal 033 is NUL followed by "33[" -- it must be
           ;; written "\x1b[" instead.
           (check (string-append name " uses no octal ANSI escape")
                  (not (string-contains text %octal-escape-introducer))
                  "use \\x1b[ instead")))))
 (list preferences-file
       helper-file
       (string-append script-directory "/test-oracle-preferences.scm")
       (string-append repository-root
                      "/oracle/postinstall/preferences_purpose.txt")))

;;; preferences.scm must read from /dev/tty.  It is documented as safe to run
;;; from a pipe, and a pipe is exactly when stdin is not the terminal.
(when (file-exists? preferences-file)
  (let ((text (read-text preferences-file)))
    (check "preferences.scm prompts on /dev/tty"
           (string-contains text "/dev/tty"))
    (check "preferences.scm never reads (current-input-port) for prompts"
           (not (string-contains text "(read-line (current-input-port))")))
    ;; The offer must be an offer.  A bare `guix system reconfigure` reachable
    ;; without a prompt is the thing preferences.scm must not ship.
    (check "preferences.scm offers reconfigure rather than assuming it"
           (string-contains text "reconfigure"))))

;;; ---------------------------------------------------------------------------
;;; 11. Writing the configuration back (apply-preferences)
;;;
;;; preferences.scm is loaded into a module of its own (its final
;;; (main (command-line)) skipped), and apply-preferences runs the real helper
;;; on a fixture in a private directory.  For the privileged path the test
;;; rebinds root? and writable-target? in that module only, and puts a
;;; recording `sudo' first on PATH: it logs its arguments and runs them, or
;;; exits 1 when its arguments contain PREFS_SUDO_FAIL.  Nothing here runs the
;;; real sudo or touches /etc.
;;; ---------------------------------------------------------------------------

(section "11. Writing the configuration back")

(define prefs-module (load-helper-bindings preferences-file))
(define apply-preferences (module-ref prefs-module 'apply-preferences))
(define prefs-root? (module-ref prefs-module 'root?))
(define prefs-writable-target? (module-ref prefs-module 'writable-target?))

(define (fresh-directory)
  (mkdtemp (string-copy "/tmp/oracle-preferences-writeback-XXXXXX")))

(define (file-bytes path)
  (call-with-input-file path
    (@ (ice-9 binary-ports) get-bytevector-all) #:binary #t))

(define (entries dir)
  (sort (filter (lambda (n) (not (member n '("." ".."))))
                (or ((@ (ice-9 ftw) scandir) dir) '()))
        string<?))

(define (remove-tree path)
  (if (and (not (eq? 'symlink (stat:type (lstat path))))
           (eq? 'directory (stat:type (stat path))))
      (begin (for-each (lambda (n) (remove-tree (string-append path "/" n)))
                       (entries path))
             (rmdir path))
      (delete-file path)))

(define prefs-sudo-dir (fresh-directory))
(define prefs-sudo-log (string-append prefs-sudo-dir "/sudo.log"))
(write-text (string-append prefs-sudo-dir "/sudo")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$PREFS_SUDO_LOG\"\n"
             "if [ -n \"$PREFS_SUDO_FAIL\" ]; then\n"
             "  case \"$*\" in *\"$PREFS_SUDO_FAIL\"*) exit 1 ;; esac\n"
             "fi\n"
             ;; An interrupted command whose last argument is $PREFS_SUDO_INTERRUPT:
             ;; cp has truncated its destination when it is cut off; mv
             ;; (rename) has done nothing.
             "if [ -n \"$PREFS_SUDO_INTERRUPT\" ]; then\n"
             "  for last in \"$@\"; do :; done\n"
             "  if [ \"$last\" = \"$PREFS_SUDO_INTERRUPT\" ]; then\n"
             "    if [ \"$1\" = cp ]; then : > \"$last\"; fi\n"
             "    exit 1\n"
             "  fi\n"
             "fi\n"
             "exec \"$@\"\n"))
(chmod (string-append prefs-sudo-dir "/sudo") #o755)

;; A wrapper helper that runs the real one and then appends a line to the
;; file named by PREFS_CONCURRENT: someone else's edit made while the
;; preferences were being applied.
(define prefs-concurrent-helper (string-append prefs-sudo-dir "/concurrent-helper.scm"))
(write-text prefs-concurrent-helper
            (format #f "(let ((status (apply system* \"guile\" \"--no-auto-compile\" \"-s\" ~s
                       (cdr (command-line))))
      (port (open-file (getenv \"PREFS_CONCURRENT\") \"a\")))
  (display \";; edited by someone else\\n\" port)
  (close-port port)
  (exit (status:exit-val status)))\n"
                    helper-file))

(define prefs-fixture-text
  (string-append ";; preferences write-back fixture\n"
                 (string-join (map (lambda (form) (format #f "~s" form))
                                   %fixture-config)
                              "\n")
                 "\n"))

(define (prefs-case setup)
  "A directory with etc/config.scm (mode 0640, owner 1234:5678); SETUP may
   rearrange it.  Returns (DIR ETC CONFIG)."
  (let* ((dir (fresh-directory))
         (etc (string-append dir "/etc"))
         (config (string-append etc "/config.scm")))
    (mkdir etc)
    (write-text config prefs-fixture-text)
    (chmod config #o640)
    (chown config 1234 5678)
    (setup dir config)
    (list dir etc config)))

(define (temp-copies)
  "The preference temp copies in /tmp."
  (filter (lambda (n) (string-prefix? "guix-preferences-" n)) (entries "/tmp")))

(define* (run-apply config #:key (host "new-host") (sudo? #f) (fail #f) (interrupt #f)
                    (helper helper-file) (concurrent #f))
  "apply-preferences on CONFIG.  Returns (VALUE OUTPUT SUDO-CALLS)."
  (let ((old-path (getenv "PATH")))
    ;; Flush our own buffered report lines before the children write theirs.
    (force-output)
    (when (file-exists? prefs-sudo-log) (delete-file prefs-sudo-log))
    (setenv "PATH" (string-append prefs-sudo-dir ":" old-path))
    (setenv "PREFS_SUDO_LOG" prefs-sudo-log)
    (if fail (setenv "PREFS_SUDO_FAIL" fail) (unsetenv "PREFS_SUDO_FAIL"))
    (if interrupt (setenv "PREFS_SUDO_INTERRUPT" interrupt)
        (unsetenv "PREFS_SUDO_INTERRUPT"))
    (if concurrent (setenv "PREFS_CONCURRENT" concurrent) (unsetenv "PREFS_CONCURRENT"))
    (when sudo?
      (module-set! prefs-module 'root? (lambda () #f))
      (module-set! prefs-module 'writable-target? (lambda (path) #f)))
    (let* ((value #f)
           (output (with-output-to-string
                     (lambda ()
                       (set! value
                             (catch #t
                               (lambda ()
                                 (apply-preferences helper config "guix"
                                                    host "America/New_York" "bash"))
                               (lambda _ 'threw)))))))
      (module-set! prefs-module 'root? prefs-root?)
      (module-set! prefs-module 'writable-target? prefs-writable-target?)
      (setenv "PATH" old-path)
      (list value output
            (if (file-exists? prefs-sudo-log)
                (string-split (string-trim-right (read-text prefs-sudo-log)) #\newline)
                '())))))

(define (holds-host? config host)
  (let ((text (read-text config)))
    (string-contains text (format #f "(host-name ~s)" host))))

(define* (no-temp-beside label etc expected #:optional tmp-before)
  (check (string-append label ": no temp file beside the config")
         (equal? (filter (lambda (n) (not (string-contains n ".BAK-")))
                         (entries etc))
                 expected)
         (format #f "~s" (entries etc)))
  (when tmp-before
    (check (string-append label ": no temp copy left in /tmp")
           (equal? (temp-copies) tmp-before))))

(define prefs-cleanup '())
(define (track! case) (set! prefs-cleanup (cons (car case) prefs-cleanup)) case)

;; 1. Success.
(let* ((case (track! (prefs-case (lambda (dir config) #t))))
       (etc (cadr case)) (config (caddr case))
       (inode (stat:ino (stat config)))
       (tmp-before (temp-copies)))
  (match (run-apply config)
    ((value output _)
     (check "write-back success: returns #t" (eq? value #t) output)
     (check "write-back success: the config holds the edit"
            (holds-host? config "new-host"))
     (let ((after (stat config)))
       (check "write-back success: the inode is new (renamed into place)"
              (not (= inode (stat:ino after))))
       (check "write-back success: mode, owner and group kept"
              (equal? (list (stat:perms after) (stat:uid after) (stat:gid after))
                      '(#o640 1234 5678))
              (format #f "~o ~a ~a" (stat:perms after) (stat:uid after)
                      (stat:gid after))))
     (check "write-back success: the backup was taken"
            (any (lambda (n) (string-contains n ".BAK-")) (entries etc)))
     (no-temp-beside "write-back success" etc '("config.scm"))
     (check "write-back success: no temp copy left in /tmp"
            (equal? (temp-copies) tmp-before)))))

;; 2. No-op.
(let* ((case (track! (prefs-case (lambda (dir config) #t))))
       (etc (cadr case)) (config (caddr case))
       (bytes (file-bytes config))
       (inode (stat:ino (stat config))))
  (match (run-apply config #:host "guix-oracle")
    ((value output _)
     (check "write-back no-op: returns #t" (eq? value #t) output)
     (check "write-back no-op: bytes unchanged" (equal? bytes (file-bytes config)))
     (check "write-back no-op: inode unchanged" (= inode (stat:ino (stat config))))
     (check "write-back no-op: nothing written, not even a backup"
            (equal? (entries etc) '("config.scm"))
            (format #f "~s" (entries etc))))))

;; 3. Write-back failure, each privileged step in turn.
(for-each
 (match-lambda
   ((fail step)
    (let* ((case (track! (prefs-case (lambda (dir config) #t))))
           (etc (cadr case)) (config (caddr case))
           (bytes (file-bytes config))
           (inode (stat:ino (stat config)))
           (label (string-append "write-back failure (" fail ")"))
           (tmp-before (temp-copies)))
      (match (run-apply config #:sudo? #t #:fail fail)
        ((value output _)
         (check (string-append label ": returns #f") (eq? value #f) output)
         (check (string-append label ": bytes unchanged")
                (equal? bytes (file-bytes config)))
         (check (string-append label ": inode unchanged")
                (= inode (stat:ino (stat config))))
         (check (string-append label ": [ERROR] names the step")
                (string-contains output (string-append "step '" step "'"))
                output)
         (no-temp-beside label etc '("config.scm") tmp-before))))))
 '(("mktemp" "create temp file")
   ("--attributes-only" "copy attributes")
   ("mv -f" "rename")))

;; 3b. The command that writes the config itself is interrupted.
(let* ((case (track! (prefs-case (lambda (dir config) #t))))
       (etc (cadr case)) (config (caddr case))
       (bytes (file-bytes config))
       (tmp-before (temp-copies)))
  (match (run-apply config #:sudo? #t #:interrupt (canonicalize-path config))
    ((value output _)
     (check "interrupted write onto the config: returns #f" (eq? value #f) output)
     (check "interrupted write onto the config: bytes unchanged (not truncated)"
            (equal? bytes (file-bytes config)))
     (check "interrupted write onto the config: [ERROR] line"
            (string-contains output "[ERROR]") output)
     (no-temp-beside "interrupted write onto the config" etc '("config.scm")
                     tmp-before))))

;; 4. Concurrent edit.
(for-each
 (lambda (sudo?)
   (let* ((case (track! (prefs-case (lambda (dir config) #t))))
          (etc (cadr case)) (config (caddr case))
          (label (if sudo? "concurrent edit (sudo)" "concurrent edit"))
          (tmp-before (temp-copies)))
     (match (run-apply config #:sudo? sudo? #:helper prefs-concurrent-helper
                       #:concurrent config)
       ((value output _)
        (check (string-append label ": refused (#f)") (eq? value #f) output)
        (check (string-append label ": the other edit is kept byte for byte")
               (equal? (read-text config)
                       (string-append prefs-fixture-text
                                      ";; edited by someone else\n"
                                      ";; edited by someone else\n"
                                      ";; edited by someone else\n"))
               (read-text config))
        (check (string-append label ": [ERROR] names the re-read step")
               (string-contains output "step 're-read config'") output)
        (no-temp-beside label etc '("config.scm") tmp-before)))))
 '(#f #t))

;; 5. Symlinked config.
(let* ((case (track! (prefs-case
                      (lambda (dir config)
                        (mkdir (string-append dir "/real"))
                        (rename-file config (string-append dir "/real/config.scm"))
                        (symlink "../real/config.scm" config)))))
       (dir (car case)) (config (caddr case))
       (real (string-append dir "/real/config.scm")))
  (match (run-apply config)
    ((value output _)
     (check "write-back symlink: returns #t" (eq? value #t) output)
     (check "write-back symlink: the link is still a link"
            (eq? 'symlink (stat:type (lstat config))))
     (check "write-back symlink: the link still points where it did"
            (equal? (readlink config) "../real/config.scm"))
     (check "write-back symlink: the target holds the edit"
            (holds-host? real "new-host"))
     (check "write-back symlink: nothing left beside the target"
            (equal? (entries (string-append dir "/real")) '("config.scm"))))))

;; 6. Hard-linked config.
(let* ((case (track! (prefs-case
                      (lambda (dir config)
                        (link config (string-append dir "/etc/other-name.scm"))))))
       (etc (cadr case)) (config (caddr case))
       (bytes (file-bytes config))
       (inode (stat:ino (stat config))))
  (match (run-apply config)
    ((value output _)
     (check "write-back hard link: refused (#f)" (eq? value #f) output)
     (check "write-back hard link: bytes unchanged" (equal? bytes (file-bytes config)))
     (check "write-back hard link: inode unchanged" (= inode (stat:ino (stat config))))
     (check "write-back hard link: [ERROR] line" (string-contains output "[ERROR]"))
     (check "write-back hard link: nothing written beside it"
            (equal? (entries etc) '("config.scm" "other-name.scm"))
            (format #f "~s" (entries etc))))))

;; 7. Privileged path.
(let* ((case (track! (prefs-case (lambda (dir config) #t))))
       (etc (cadr case)) (config (caddr case))
       (inode (stat:ino (stat config))))
  (match (run-apply config #:sudo? #t)
    ((value output calls)
     (check "write-back sudo path: returns #t" (eq? value #t) output)
     (check "write-back sudo path: the config holds the edit"
            (holds-host? config "new-host"))
     (let ((after (stat config)))
       (check "write-back sudo path: the inode is new" (not (= inode (stat:ino after))))
       (check "write-back sudo path: mode, owner and group kept"
              (equal? (list (stat:perms after) (stat:uid after) (stat:gid after))
                      '(#o640 1234 5678))))
     (check "write-back sudo path: the privileged steps, in order"
            (equal? (map (lambda (line)
                           (let ((words (string-split line #\space)))
                             (if (and (string=? (car words) "cp")
                                      (string=? (cadr words) "--attributes-only"))
                                 "cp --attributes-only"
                                 (car words))))
                         calls)
                    '("cp" "mktemp" "cp" "cp --attributes-only" "mv"))
            (format #f "~s" calls))
     (check "write-back sudo path: the rename is mv -f -T onto the config"
            (and (pair? calls)
                 (string-prefix? "mv -f -T -- " (last calls))
                 (string-suffix? (string-append " " config) (last calls)))
            (format #f "~s" calls))
     (no-temp-beside "write-back sudo path" etc '("config.scm")))))

;; 8. Helper failure.
(let* ((case (track! (prefs-case (lambda (dir config) #t))))
       (etc (cadr case)) (config (caddr case))
       (bytes (file-bytes config))
       (inode (stat:ino (stat config)))
       (tmp-before (temp-copies)))
  (match (run-apply config #:host "not a valid host name!")
    ((value output _)
     (check "write-back helper failure: returns #f" (eq? value #f) output)
     (check "write-back helper failure: bytes unchanged"
            (equal? bytes (file-bytes config)))
     (check "write-back helper failure: inode unchanged"
            (= inode (stat:ino (stat config))))
     (check "write-back helper failure: says nothing was written"
            (string-contains output "No changes were written"))
     (check "write-back helper failure: nothing beside the config, no temp copy"
            (and (equal? (entries etc) '("config.scm"))
                 (equal? (temp-copies) tmp-before))
            (format #f "~s" (entries etc))))))

(for-each remove-tree (cons prefs-sudo-dir prefs-cleanup))

;;; ---------------------------------------------------------------------------
;;; 12. Which Guix runs the helper (apply-preferences)
;;;
;;; A recording stub `guix' goes first on PATH: it logs its arguments,
;;; answers `repl -- HELPER probe' with $PREFS_USER_PROBE and `time-machine
;;; -C FILE -- repl -- HELPER probe' with $PREFS_PINNED_PROBE, and runs every
;;; other helper call with the real guile.  It never runs the real `guix
;;; time-machine'; nothing here fetches anything.  The question reads the
;;; module's prompt-port parameter; forget-helper-runner! clears the cached
;;; decision before and after each case.
;;; ---------------------------------------------------------------------------

(section "12. Which Guix runs the helper")

(define prefs-forget-runner! (module-ref prefs-module 'forget-helper-runner!))
(define prefs-prompt-port (module-ref prefs-module 'prompt-port))

(define runner-real-guile
  (let ((dir (find (lambda (d) (file-exists? (string-append d "/guile")))
                   (parse-path (getenv "PATH")))))
    (string-append dir "/guile")))
(define runner-stub-dir (fresh-directory))
(define runner-noguix-dir (fresh-directory))
(define runner-guix-log (string-append runner-stub-dir "/guix.log"))
(define runner-guile-log (string-append runner-noguix-dir "/guile.log"))
(define runner-vendored-log (string-append runner-stub-dir "/vendored.log"))
(write-text (string-append runner-stub-dir "/guix")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$PREFS_GUIX_LOG\"\n"
             "case \"$1\" in\n"
             "  repl)\n"
             "    [ \"$2\" = -- ] || exit 98\n"
             "    shift 2\n"
             "    if [ \"$2\" = probe ]; then exit \"$PREFS_USER_PROBE\"; fi\n"
             "    exec \"$PREFS_REAL_GUILE\" --no-auto-compile -s \"$@\" ;;\n"
             "  time-machine)\n"
             "    [ \"$2\" = -C ] && [ \"$4\" = -- ] && [ \"$5\" = repl ] && [ \"$6\" = -- ] || exit 98\n"
             "    shift 6\n"
             "    if [ \"$2\" = probe ]; then exit \"$PREFS_PINNED_PROBE\"; fi\n"
             "    exec \"$PREFS_REAL_GUILE\" --no-auto-compile -s \"$@\" ;;\n"
             "esac\n"
             "exit 99\n"))
(chmod (string-append runner-stub-dir "/guix") #o755)
;; A stub `guile' beside the stub `guix' (so only on PATH when it is): it
;; answers the shipped-modules probe (GUIX_PLATFORM_VENDORED_GUIX set, then
;; `--no-auto-compile -s HELPER probe') with $PREFS_VENDORED_PROBE, logs
;; every shipped-modules call in $PREFS_VENDORED_LOG (not the guix log, so
;; the guix calls the cases below compare are unchanged), and runs the real
;; guile for everything else.
(write-text (string-append runner-stub-dir "/guile")
            (string-append
             "#!/bin/sh\n"
             "if [ -n \"$GUIX_PLATFORM_VENDORED_GUIX\" ]; then\n"
             "  printf '%s\\n' \"$*\" >> \"$PREFS_VENDORED_LOG\"\n"
             "  if [ \"$4\" = probe ] && [ -n \"$PREFS_VENDORED_PROBE\" ]; then exit \"$PREFS_VENDORED_PROBE\"; fi\n"
             "fi\n"
             "exec \"$PREFS_REAL_GUILE\" \"$@\"\n"))
(chmod (string-append runner-stub-dir "/guile") #o755)
(write-text (string-append runner-noguix-dir "/guile")
            (string-append
             "#!/bin/sh\n"
             "printf '%s\\n' \"$*\" >> \"$PREFS_GUILE_LOG\"\n"
             "exec \"$PREFS_REAL_GUILE\" \"$@\"\n"))
(chmod (string-append runner-noguix-dir "/guile") #o755)

(define runner-path-without-guix
  (string-join
   (cons runner-noguix-dir
         (remove (lambda (d) (file-exists? (string-append d "/guix")))
                 (parse-path (getenv "PATH"))))
   ":"))

(define runner-channels
  (canonicalize-path (string-append repository-root "/lib/guix-channels.scm")))
(define pinned-question "Fetch and use the pinned Guix?")
(define runner-cleanup (list runner-stub-dir runner-noguix-dir))

(define (log-lines path)
  (if (file-exists? path)
      (string-split (string-trim-right (read-text path)) #\newline)
      '()))

(define (occurrences needle text)
  (let loop ((start 0) (n 0))
    (let ((i (string-contains text needle start)))
      (if i (loop (+ i (string-length needle)) (+ n 1)) n))))

(define prefs-offer-default (module-ref prefs-module '%offer-provided-guix?))

(define* (run-runner config #:key (user-probe 0) (pinned-probe 0) (answers "")
                     (guix? #t) (host "new-host") (offer? #f) (vendored-probe 1))
  "apply-preferences on CONFIG with the stubs.  OFFER? forces
   %offer-provided-guix? to #t in the script's module for the run (the seam
   for the dormant pinned-Guix path).  VENDORED-PROBE is the stub guile's
   answer to the shipped-modules probe (default 1: not usable); #f lets the
   real guile and the real lib/vendor answer.  Returns
   (VALUE OUTPUT GUIX-CALLS GUILE-CALLS); the shipped-modules calls are in
   runner-vendored-log."
  (let ((old-path (getenv "PATH")))
    (when offer? (module-set! prefs-module '%offer-provided-guix? #t))
    (force-output)
    (for-each (lambda (f) (when (file-exists? f) (delete-file f)))
              (list runner-guix-log runner-guile-log runner-vendored-log))
    (setenv "PATH" (if guix?
                       (string-append runner-stub-dir ":" old-path)
                       runner-path-without-guix))
    (setenv "PREFS_GUIX_LOG" runner-guix-log)
    (setenv "PREFS_GUILE_LOG" runner-guile-log)
    (setenv "PREFS_REAL_GUILE" runner-real-guile)
    (setenv "PREFS_USER_PROBE" (number->string user-probe))
    (setenv "PREFS_PINNED_PROBE" (number->string pinned-probe))
    (setenv "PREFS_VENDORED_LOG" runner-vendored-log)
    (if vendored-probe
        (setenv "PREFS_VENDORED_PROBE" (number->string vendored-probe))
        (unsetenv "PREFS_VENDORED_PROBE"))
    (prefs-forget-runner!)
    (let* ((value #f)
           (output (with-output-to-string
                     (lambda ()
                       (set! value
                             (catch #t
                               (lambda ()
                                 (parameterize ((prefs-prompt-port
                                                 (open-input-string answers)))
                                   (apply-preferences helper-file config "guix"
                                                      host "Europe/Berlin" "zsh")))
                               (lambda _ 'threw)))))))
      (prefs-forget-runner!)
      (module-set! prefs-module '%offer-provided-guix? prefs-offer-default)
      (setenv "PATH" old-path)
      (list value output (log-lines runner-guix-log) (log-lines runner-guile-log)))))

(define (runner-case)
  (let ((case (prefs-case (lambda (dir config) #t))))
    (set! runner-cleanup (cons (car case) runner-cleanup))
    case))

(define (first-words line n)
  (string-join (list-head (string-split line #\space) n) " "))

(define user-probe-call (string-append "repl -- " helper-file " probe"))
(define pinned-prefix (string-append "time-machine -C " runner-channels
                                     " -- repl -- " helper-file))

(define (classify-call line)
  (cond ((string=? line user-probe-call) 'user-probe)
        ((string-prefix? (string-append "repl -- " helper-file " ") line) 'user-edit)
        ((string=? line (string-append pinned-prefix " probe")) 'pinned-probe)
        ((string-prefix? (string-append pinned-prefix " ") line) 'pinned-edit)
        (else line)))

;; The default: the offer is off.  A failed probe (3, or any other code) is
;; refused before anything is copied: no question, no time-machine.
(check "offer of the pinned Guix: off by default (%offer-provided-guix? is #f)"
       (eq? prefs-offer-default #f))
(for-each
 (match-lambda
   ((probe reason)
    (let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
           (bytes (file-bytes config))
           (tmp-before (temp-copies))
           (label (format #f "runner, offer off, probe ~a" probe)))
      (match (run-runner config #:user-probe probe #:answers "y\ny\ny\n")
        ((value output guix-calls guile-calls)
         (check (string-append label ": returns #f") (eq? value #f) output)
         (check (string-append label ": the config is byte-identical")
                (equal? bytes (file-bytes config)))
         (check (string-append label ": no question asked")
                (not (string-contains output pinned-question)) output)
         (check (string-append label ": one probe, no time-machine, no edit")
                (equal? guix-calls (list user-probe-call))
                (format #f "~s" guix-calls))
         (check (string-append label ": [ERROR] with the reason")
                (string-contains output (string-append "[ERROR]\x1b[0m " reason))
                output)
         (check (string-append label ": points to the Installation page and to guix pull")
                (and (string-contains output
                                      "https://guix.gnu.org/manual/en/html_node/Installation.html")
                     (string-contains output "guix pull")
                     (string-contains output "No changes were written"))
                output)
         (check (string-append label ": never mentions the pinned Guix or a fetch")
                (not (or (string-contains output "pinned")
                         (string-contains output "time-machine")
                         (string-contains output "Fetching")))
                output)
         (check (string-append label ": nothing written, not even a backup")
                (equal? (entries etc) '("config.scm"))
                (format #f "~s" (entries etc)))
         (check (string-append label ": no temp copy left in /tmp")
                (equal? (temp-copies) tmp-before)))))))
 '((3 "Your Guix cannot read G-expressions (#~)")
   (1 "Your Guix could not run the config helper (exit 1;")))

;; The cases below marked "offer forced on" set %offer-provided-guix? to #t
;; for their run, so the dormant pinned-Guix path stays tested.

;; (a) The user's Guix passes the probe.
(let* ((case (runner-case)) (etc (cadr case)) (config (caddr case)))
  (match (run-runner config)
    ((value output guix-calls guile-calls)
     (check "runner (a) user's Guix: returns #t" (eq? value #t) output)
     (check "runner (a) user's Guix: the config holds the edit"
            (holds-host? config "new-host"))
     (check "runner (a) user's Guix: probe, then three edits through guix repl --"
            (equal? (map classify-call guix-calls)
                    '(user-probe user-edit user-edit user-edit))
            (format #f "~s" guix-calls))
     (check "runner (a) user's Guix: the edits are set-host-name, set-timezone, set-login-shell"
            (and (pair? guix-calls)
                 (equal? (map (lambda (l) (list-ref (string-split l #\space) 3))
                              (cdr guix-calls))
                         '("set-host-name" "set-timezone" "set-login-shell")))
            (format #f "~s" guix-calls))
     (check "runner (a) user's Guix: no question asked"
            (not (string-contains output pinned-question)) output))))

;; (b) Probe 3, yes: time-machine -C with the channel file, then the edits.
(let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
       (tmp-before (temp-copies)))
  (match (run-runner config #:user-probe 3 #:answers "y\n" #:offer? #t)
    ((value output guix-calls guile-calls)
     (check "runner (b) offer forced on, pinned Guix, yes: returns #t" (eq? value #t) output)
     (check "runner (b) offer forced on, pinned Guix, yes: the config holds the edit"
            (holds-host? config "new-host"))
     (check "runner (b) offer forced on, pinned Guix, yes: user probe, pinned probe, then the edits"
            (equal? (map classify-call guix-calls)
                    '(user-probe pinned-probe pinned-edit pinned-edit pinned-edit))
            (format #f "~s" guix-calls))
     (check "runner (b) offer forced on, pinned Guix, yes: says why, and that the first fetch is slow"
            (and (string-contains output "cannot read G-expressions (#~)")
                 (string-contains output "several minutes")
                 (string-contains output "network access"))
            output)
     (no-temp-beside "runner (b) offer forced on" etc '("config.scm") tmp-before))))

;; (c) Probe 3, no (or Enter): #f, byte-identical, the advice, nothing left.
(for-each
 (match-lambda
   ((label answers)
    (let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
           (bytes (file-bytes config))
           (tmp-before (temp-copies)))
      (match (run-runner config #:user-probe 3 #:answers answers #:offer? #t)
        ((value output guix-calls guile-calls)
         (check (string-append label ": returns #f") (eq? value #f) output)
         (check (string-append label ": the config is byte-identical")
                (equal? bytes (file-bytes config)))
         (check (string-append label ": prints the guix pull advice and says nothing was written")
                (and (string-contains output "guix pull")
                     (string-contains output "No changes were written"))
                output)
         (check (string-append label ": no time-machine, no edit")
                (equal? guix-calls (list user-probe-call))
                (format #f "~s" guix-calls))
         (check (string-append label ": nothing written, not even a backup")
                (equal? (entries etc) '("config.scm"))
                (format #f "~s" (entries etc)))
         (check (string-append label ": no temp copy left in /tmp")
                (equal? (temp-copies) tmp-before)))))))
 '(("runner (c) offer forced on, pinned Guix, no" "n\n")
   ("runner (c) offer forced on, pinned Guix, Enter (default no)" "\n")))

;; Yes, but the pinned Guix's probe fails.
(let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
       (bytes (file-bytes config)))
  (match (run-runner config #:user-probe 3 #:pinned-probe 1 #:answers "y\n"
                     #:offer? #t)
    ((value output guix-calls guile-calls)
     (check "runner offer forced on, pinned probe fails: returns #f" (eq? value #f) output)
     (check "runner offer forced on, pinned probe fails: the config is byte-identical"
            (equal? bytes (file-bytes config)))
     (check "runner offer forced on, pinned probe fails: [ERROR] and the guix pull advice"
            (and (string-contains output "could not be fetched")
                 (string-contains output "guix pull"))
            output)
     (check "runner offer forced on, pinned probe fails: nothing written beside the config"
            (equal? (entries etc) '("config.scm"))))))

;; Probe exit 1 (as for a missing (guix read-print)): offered, reason says so.
(let* ((case (runner-case)) (config (caddr case)))
  (match (run-runner config #:user-probe 1 #:answers "n\n" #:offer? #t)
    ((value output guix-calls guile-calls)
     (check "runner offer forced on, probe exit 1: returns #f" (eq? value #f) output)
     (check "runner offer forced on, probe exit 1: offered the pinned Guix"
            (string-contains output pinned-question) output)
     (check "runner offer forced on, probe exit 1: the reason names the exit code, not #~"
            (and (string-contains output "could not run the config helper (exit 1;")
                 (not (string-contains output "cannot read G-expressions (#~) in a configuration without")))
            output))))

;; (d) No guix on PATH: plain guile, after its probe.
(let* ((case (runner-case)) (config (caddr case)))
  (match (run-runner config #:guix? #f)
    ((value output guix-calls guile-calls)
     (check "runner (d) no guix: returns #t" (eq? value #t) output)
     (check "runner (d) no guix: the config holds the edit"
            (holds-host? config "new-host"))
     (check "runner (d) no guix: the stub guix was not run" (null? guix-calls))
     (check "runner (d) no guix: plain guile, probe then three edits"
            (equal? (map (lambda (l) (first-words l 4)) guile-calls)
                    (list (string-append "--no-auto-compile -s " helper-file " probe")
                          (string-append "--no-auto-compile -s " helper-file " set-host-name")
                          (string-append "--no-auto-compile -s " helper-file " set-timezone")
                          (string-append "--no-auto-compile -s " helper-file " set-login-shell")))
            (format #f "~s" guile-calls)))))

;; (e) Three edits in one run, the question asked once.
(let* ((case (runner-case)) (config (caddr case)))
  (match (run-runner config #:user-probe 3 #:answers "y\ny\ny\n" #:offer? #t)
    ((value output guix-calls guile-calls)
     (check "runner (e) offer forced on, three edits: returns #t" (eq? value #t) output)
     (check "runner (e) offer forced on, three edits: asked once"
            (= 1 (occurrences pinned-question output))
            output)
     (check "runner (e) offer forced on, three edits: one pinned probe for three edits"
            (equal? (map classify-call guix-calls)
                    '(user-probe pinned-probe pinned-edit pinned-edit pinned-edit))))))

;;; ---------------------------------------------------------------------------
;;; 13. The shipped Guix modules (step 3 of the runner)
;;;
;;; Section 12's stubs, with #:vendored-probe 0 (the stub guile passes the
;;; shipped-modules probe) or #f (the real guile and the real lib/vendor
;;; answer it).
;;; ---------------------------------------------------------------------------

(section "13. The shipped Guix modules (step 3)")

(define shipped-info
  "This Guix cannot edit the configuration, so the copy of the Guix modules shipped with these scripts is used.")
(define runner-vendor-dir
  (canonicalize-path (string-append repository-root "/lib/vendor")))

(define (vendored-kinds)
  "Each logged shipped-modules call as 'probe or the edit's subcommand."
  (map (lambda (line)
         (let ((words (string-split line #\space)))
           (if (and (>= (length words) 4)
                    (equal? (list-head words 3)
                            (list "--no-auto-compile" "-s" helper-file)))
               (if (equal? (list-ref words 3) "probe") 'probe (list-ref words 3))
               line)))
       (log-lines runner-vendored-log)))

(define shipped-edits '(probe "set-host-name" "set-timezone" "set-login-shell"))

;; (a) The user's Guix passes: no [INFO] line, step 3 never runs.
(let* ((case (runner-case)) (config (caddr case)))
  (match (run-runner config #:vendored-probe 0)
    ((value output guix-calls guile-calls)
     (check "runner 13(a) user's Guix passes: returns #t" (eq? value #t) output)
     (check "runner 13(a) user's Guix passes: probe, then three edits through guix repl --"
            (equal? (map classify-call guix-calls)
                    '(user-probe user-edit user-edit user-edit))
            (format #f "~s" guix-calls))
     (check "runner 13(a) user's Guix passes: no [INFO] line about the shipped modules"
            (not (string-contains output shipped-info)) output)
     (check "runner 13(a) user's Guix passes: the shipped modules are not tried"
            (null? (vendored-kinds))))))

;; (b) Probe 3 (and, offer forced on, the same: step 3 comes first).
(for-each
 (match-lambda
   ((label probe offer?)
    (let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
           (tmp-before (temp-copies)))
      (match (run-runner config #:user-probe probe #:vendored-probe 0
                         #:answers "n\n" #:offer? offer?)
        ((value output guix-calls guile-calls)
         (check (string-append label ": returns #t") (eq? value #t) output)
         (check (string-append label ": the config holds the edit")
                (holds-host? config "new-host"))
         (check (string-append label ": one [INFO] line about the shipped modules")
                (and (= 1 (occurrences shipped-info output))
                     (string-contains output (string-append "[INFO]\x1b[0m  " shipped-info)))
                output)
         (check (string-append label ": no question, no fetch, nothing refused")
                (not (or (string-contains output pinned-question)
                         (string-contains output "Fetching")
                         (string-contains output "No changes were written")))
                output)
         (check (string-append label ": guix ran only the user's probe")
                (equal? guix-calls (list user-probe-call))
                (format #f "~s" guix-calls))
         (check (string-append label ": shipped modules: one probe, then the three edits")
                (equal? (vendored-kinds) shipped-edits)
                (format #f "~s" (vendored-kinds)))
         (no-temp-beside label etc '("config.scm") tmp-before))))))
 '(("runner 13(b) probe 3, shipped modules pass" 3 #f)
   ("runner 13(b) probe 1, shipped modules pass" 1 #f)
   ("runner 13(f) offer forced on, probe 3, shipped modules pass" 3 #t)))

;; (c) Both fail: the refusal (user-guix-refusal), byte-identical, nothing left.
(for-each
 (match-lambda
   ((probe reason)
    (let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
           (bytes (file-bytes config))
           (tmp-before (temp-copies))
           (label (format #f "runner 13(c) probe ~a, shipped modules fail" probe)))
      (match (run-runner config #:user-probe probe #:vendored-probe 3
                         #:answers "y\ny\ny\n")
        ((value output guix-calls guile-calls)
         (check (string-append label ": returns #f") (eq? value #f) output)
         (check (string-append label ": the config is byte-identical")
                (equal? bytes (file-bytes config)))
         (check (string-append label ": the refusal (user-guix-refusal)")
                (and (string-contains output (string-append "[ERROR]\x1b[0m " reason))
                     (string-contains output
                                      "https://guix.gnu.org/manual/en/html_node/Installation.html")
                     (string-contains output "No changes were written"))
                output)
         (check (string-append label ": no [INFO] line about the shipped modules, no question")
                (not (or (string-contains output shipped-info)
                         (string-contains output pinned-question)))
                output)
         (check (string-append label ": shipped modules probed once, no edit")
                (equal? (vendored-kinds) '(probe))
                (format #f "~s" (vendored-kinds)))
         (check (string-append label ": nothing written, not even a backup")
                (equal? (entries etc) '("config.scm"))
                (format #f "~s" (entries etc)))
         (check (string-append label ": no temp copy left in /tmp")
                (equal? (temp-copies) tmp-before)))))))
 '((3 "Your Guix cannot read G-expressions (#~)")
   (1 "Your Guix could not run the config helper (exit 1;")))

;; (d) No guix, plain guile passes: plain guile; step 3 not tried.
(let* ((case (runner-case)) (config (caddr case)))
  (match (run-runner config #:guix? #f #:vendored-probe 0)
    ((value output guix-calls guile-calls)
     (check "runner 13(d) no guix, plain guile passes: returns #t" (eq? value #t) output)
     (check "runner 13(d) no guix, plain guile passes: plain guile, probe then three edits"
            (equal? (map (lambda (l) (first-words l 4)) guile-calls)
                    (list (string-append "--no-auto-compile -s " helper-file " probe")
                          (string-append "--no-auto-compile -s " helper-file " set-host-name")
                          (string-append "--no-auto-compile -s " helper-file " set-timezone")
                          (string-append "--no-auto-compile -s " helper-file " set-login-shell")))
            (format #f "~s" guile-calls))
     (check "runner 13(d) no guix, plain guile passes: no [INFO] line about the shipped modules"
            (not (string-contains output shipped-info)) output))))

;; (d') No guix and plain guile fails its probe: step 3 with the real
;; shipped modules.  This guile fails the plain probe and runs the real
;; guile for everything else.
(let* ((dir (fresh-directory))
       (log (string-append dir "/guile.log"))
       (saved-path runner-path-without-guix))
  (write-text (string-append dir "/guile")
              (string-append
               "#!/bin/sh\n"
               "printf '%s|%s\\n' \"${GUIX_PLATFORM_VENDORED_GUIX:-plain}\" \"$4\" >> \"" log "\"\n"
               "if [ -z \"$GUIX_PLATFORM_VENDORED_GUIX\" ] && [ \"$4\" = probe ]; then exit 3; fi\n"
               "exec \"$PREFS_REAL_GUILE\" \"$@\"\n"))
  (chmod (string-append dir "/guile") #o755)
  (set! runner-path-without-guix (string-append dir ":" saved-path))
  (let* ((case (runner-case)) (etc (cadr case)) (config (caddr case)))
    (match (run-runner config #:guix? #f)
      ((value output guix-calls guile-calls)
       (check "runner 13(d') no guix, plain guile fails: returns #t" (eq? value #t) output)
       (check "runner 13(d') no guix, plain guile fails: the config holds the edit"
              (holds-host? config "new-host"))
       (check "runner 13(d') no guix, plain guile fails: one [INFO] line"
              (= 1 (occurrences shipped-info output)) output)
       (check "runner 13(d') no guix, plain guile fails: plain probe, shipped probe, three shipped edits"
              (equal? (log-lines log)
                      (cons "plain|probe"
                            (map (lambda (k)
                                   (string-append runner-vendor-dir "|"
                                                  (if (eq? k 'probe) "probe" k)))
                                 shipped-edits)))
              (format #f "~s" (log-lines log)))
       (check "runner 13(d') no guix, plain guile fails: the config and one backup, no temp file"
              (match (entries etc)
                (("config.scm" backup) (string-prefix? "config.scm.BAK-" backup))
                (_ #f))
              (format #f "~s" (entries etc))))))
  (set! runner-path-without-guix saved-path)
  (remove-tree dir))

;; (e) Three edits, one decision: covered by (b), which checks one user
;; probe and one shipped probe for the three edits of one run.

;; Integration: the real guile and the real lib/vendor answer the probe;
;; the user's probe is 3.
(let* ((case (runner-case)) (etc (cadr case)) (config (caddr case))
       (tmp-before (temp-copies)))
  (match (run-runner config #:user-probe 3 #:vendored-probe #f #:answers "y\ny\ny\n")
    ((value output guix-calls guile-calls)
     (check "runner 13 integration, real guile and lib/vendor: returns #t" (eq? value #t) output)
     (check "runner 13 integration, real guile and lib/vendor: the config holds the edit"
            (holds-host? config "new-host"))
     (check "runner 13 integration, real guile and lib/vendor: one [INFO] line, no question"
            (and (= 1 (occurrences shipped-info output))
                 (not (string-contains output pinned-question)))
            output)
     (check "runner 13 integration, real guile and lib/vendor: real probe, then the three edits"
            (equal? (vendored-kinds) shipped-edits)
            (format #f "~s" (vendored-kinds)))
     (no-temp-beside "runner 13 integration" etc '("config.scm") tmp-before))))

(for-each remove-tree runner-cleanup)


;;; ---------------------------------------------------------------------------
;;; Cleanup and summary
;;; ---------------------------------------------------------------------------

(for-each (lambda (name)
            (let ((file (work-file name)))
              (when (file-exists? file) (delete-file file))))
          '("unchanged.scm" "roundtrip.scm" "gexps.scm"
            "ambiguous.scm" "badshell.scm"))
(when (file-exists? work-dir) (rmdir work-dir))

(newline)
(if (zero? failures)
    (begin (format #t "\x1b[0;32mAll ~a oracle preference checks passed!\x1b[0m\n"
                   checks)
           (exit 0))
    (begin (format #t "\x1b[0;31m~a of ~a oracle preference checks FAILED\x1b[0m\n"
                   failures checks)
           (exit 1)))
