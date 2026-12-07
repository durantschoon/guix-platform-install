#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-bootstrap.scm --- Tests for the bootstrap installer and its forwarder
;;;
;;; Covers lib/bootstrap-installer.scm (the Guile port of the bash bootstrap)
;;; and lib/bootstrap-installer.sh (the bash forwarder that downloads and
;;; runs it).  The .scm is loaded into its own module (its main does not run
;;; on load) and driven through bootstrap-installer, the procedure its main
;;; calls, with every absolute path under a temporary root and the answers
;;; read from a string port instead of /dev/tty.
;;;
;;; The expected outputs are the replaced bash's own results, captured once
;;; on the same fixture before it was replaced and frozen here as literals
;;; (frozen-bash below).  The temporary root is written @ROOT@ and the
;;; fixture manifest's SHA-256 @HASH@.  The only line the port adds to a
;;; frozen output is the self-check line after the hash confirmation
;;; (with-self-line).
;;;
;;; Since 2026-12-07 two font paths no longer match the bash, because the
;;; bash ended the whole install over a cosmetic console font (see "Fixed
;;; bash bugs" in lib/bootstrap-installer_purpose.txt):
;;;   - no font of size 16 or more: the bash died with `SELECTED_FONT:
;;;     unbound variable' (set -u), status 1; the port warns, keeps the
;;;     current font and goes on;
;;;   - a failing showconsolefont: the bash died with its status (pipefail,
;;;     set -e); the port treats the current font as unknown and shows the
;;;     font list.
;;; Their frozen bash results (crash-small, crash-scf) were removed; section 4
;;; checks the fixed behaviour against the frozen runs it now matches.
;;;
;;; Offline: no network, no /root, /tmp/go-*, setfont or sudo.  PATH is set
;;; here; curl, go, sudo, setfont and showconsolefont are shims written into
;;; the temporary root.  The go shim writes a fake run-remote-steps (a sh
;;; script printing its argv and exported variables) instead of building
;;; anything.  The forwarder tests replace the guile path literal in a copy
;;; of the forwarder with a guile shim (section 6).
;;;
;;; Run: guile --no-auto-compile -s lib/tests/test-bootstrap.scm
;;; Exits 0 if every check passes, 1 otherwise.

(use-modules (ice-9 binary-ports)
             (ice-9 ftw)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 regex)
             (rnrs bytevectors)
             (srfi srfi-1))

(define repository-root
  (dirname (dirname (dirname (canonicalize-path (current-filename))))))

(define (repo path) (string-append repository-root "/" path))

(umask #o022)

;;; ---------------------------------------------------------------------------
;;; Harness
;;; ---------------------------------------------------------------------------

(define *failures* 0)
(define *checks* 0)

(define (pass label)
  (set! *checks* (+ *checks* 1))
  (format #t "  \x1b[0;32m[OK]\x1b[0m   ~a\n" label))

(define (fail label reason)
  (set! *checks* (+ *checks* 1))
  (set! *failures* (+ *failures* 1))
  (format #t "  \x1b[0;31m[FAIL]\x1b[0m ~a\n         ~a\n" label reason))

(define (check label ok? . reason)
  (if ok? (pass label) (fail label (if (null? reason) "" (car reason)))))

(define (check-equal label got want)
  (check label (equal? got want) (format #f "got ~s, want ~s" got want)))

(define (section title)
  (format #t "\n~a\n" title))

(define (make-temp-dir)
  (canonicalize-path
   (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp") "/test-bootstrap-XXXXXX"))))

(define (mkdir-p dir)
  (unless (file-exists? dir)
    (mkdir-p (dirname dir))
    (mkdir dir)))

(define (write-file path content)
  (mkdir-p (dirname path))
  (call-with-output-file path (lambda (port) (display content port))))

(define (write-mode path content mode)
  (write-file path content)
  (chmod path mode))

(define (file-text path) (call-with-input-file path read-string))

(define (file-text-or-empty path)
  (if (file-exists? path) (file-text path) ""))

(define (delete-tree path)
  (let ((info (false-if-exception (lstat path))))
    (when info
      (if (eq? (stat:type info) 'directory)
          (begin
            (for-each (lambda (n) (delete-tree (string-append path "/" n)))
                      (scandir path (lambda (n) (not (member n '("." ".."))))))
            (rmdir path))
          (delete-file path)))))

(define (command-output . args)
  "Stdout of ARGS (a program and its arguments), and its exit code."
  (let* ((port (apply open-pipe* OPEN_READ args))
         (text (read-string port))
         (status (close-pipe port)))
    (cons text (status:exit-val status))))

(define (sha256 path)
  (car (string-split (car (command-output "sha256sum" path)) #\space)))

(define (replace-all text old new)
  (regexp-substitute/global #f (regexp-quote old) text 'pre new 'post))

(define (fill template . pairs)
  "Replace each placeholder in TEMPLATE: PAIRS is placeholder, value, ..."
  (let loop ((text template) (pairs pairs))
    (if (null? pairs)
        text
        (loop (replace-all text (car pairs) (cadr pairs)) (cddr pairs)))))

(define (with-cwd dir thunk)
  (let ((saved (getcwd)))
    (dynamic-wind (lambda () (chdir dir)) thunk (lambda () (chdir saved)))))

(define (in-git-checkout?)
  (with-cwd repository-root
    (lambda ()
      (false-if-exception
       (equal? (command-output "git" "rev-parse" "--is-inside-work-tree")
               (cons "true\n" 0))))))

(define (directory-entries dir)
  (or (scandir dir (lambda (n) (not (member n '("." ".."))))) '()))

;;; ---------------------------------------------------------------------------
;;; Load the bootstrap
;;; ---------------------------------------------------------------------------

(define scm-path (repo "lib/bootstrap-installer.scm"))
(define forwarder-path (repo "lib/bootstrap-installer.sh"))

(define bootstrap-module
  (let ((module (make-fresh-user-module)))
    (save-module-excursion
     (lambda ()
       (set-current-module module)
       (load scm-path)))
    module))

(define bootstrap-installer (module-ref bootstrap-module 'bootstrap-installer))

;;; ---------------------------------------------------------------------------
;;; Fixture
;;; ---------------------------------------------------------------------------
;;;
;;; A temporary root holding:
;;;   bin/     shims for curl, go, sudo, setfont, showconsolefont (and guile,
;;;            for the forwarder tests)
;;;   srv/     repo.tar.gz, laid out like a GitHub archive
;;;            (guix-platform-install-main/...), and the fake run-remote-steps
;;;   root/    stands for /root
;;;   tmpdir/  TMPDIR, where the work directory is made
;;;   log/     what the shims were asked to do
;;;   run/current-system/profile/share/consolefonts/  when a font set is chosen

(define fixture-curl-shim "#!/bin/sh
echo \"curl $*\" >> \"$FAKE_LOG/curl.log\"
out=\"\"
url=\"\"
while [ $# -gt 0 ]; do
  case \"$1\" in
    -o) out=\"$2\"; shift 2 ;;
    http*) url=\"$1\"; shift ;;
    *) shift ;;
  esac
done
if [ -n \"${FAKE_CURL_FAIL:-}\" ]; then
  echo \"curl: (22) The requested URL returned error: 404\" >&2
  exit 22
fi
case \"$url\" in
  *.scm) cp \"$FAKE_SCM_SRC\" \"$out\" ;;
  *) cp \"$FAKE_CURL_SRC\" \"$out\" ;;
esac
")

(define fixture-go-shim "#!/bin/sh
echo \"go $* GOCACHE=${GOCACHE-<unset>} GOTMPDIR=${GOTMPDIR-<unset>}\" >> \"$FAKE_LOG/go.log\"
out=\"\"
while [ $# -gt 0 ]; do
  case \"$1\" in
    -o) out=\"$2\"; shift 2 ;;
    *) shift ;;
  esac
done
name=$(basename \"$out\")
if [ \"$name\" = \"${FAKE_GO_FAIL:-}\" ]; then
  echo \"fake go: build of $name failed\" >&2
  exit 1
fi
case \"$name\" in
  hash-to-words)
    printf '#!/bin/sh\\ncat >/dev/null\\necho \"able baker charlie delta easy fox george how\"\\n' > \"$out\"
    chmod 644 \"$out\" ;;
  run-remote-steps)
    cp \"$FAKE_RRS_SRC\" \"$out\"
    chmod 755 \"$out\" ;;
esac
")

(define fixture-run-remote-steps "#!/bin/sh
echo \"run\" >> \"$FAKE_LOG/rrs.log\"
echo \"fake run-remote-steps: argc=$# argv=$*\"
echo \"GUIX_PLATFORM=${GUIX_PLATFORM-<unset>}\"
echo \"GUIX_CHANNEL_REPO=${GUIX_CHANNEL_REPO-<unset>}\"
echo \"GUIX_CHANNEL_BRANCH=${GUIX_CHANNEL_BRANCH-<unset>}\"
echo \"GUIX_CHANNEL_PATH=${GUIX_CHANNEL_PATH-<unset>}\"
echo \"GOCACHE=${GOCACHE-<unset>}\"
echo \"GOTMPDIR=${GOTMPDIR-<unset>}\"
if [ -x hash-to-words ]; then echo \"hash-to-words: executable\"; else echo \"hash-to-words: missing\"; fi
exit \"${FAKE_RRS_STATUS:-0}\"
")

(define fixture-setfont-shim "#!/bin/sh
echo \"setfont $*\" >> \"$FAKE_LOG/font.log\"
exit \"${FAKE_SETFONT_STATUS:-0}\"
")

(define fixture-sudo-shim "#!/bin/sh
echo \"sudo $*\" >> \"$FAKE_LOG/font.log\"
exec \"$@\"
")

(define fixture-showconsolefont-shim "#!/bin/sh
echo \"showconsolefont $*\" >> \"$FAKE_LOG/font.log\"
printf '%s\\n' \"${FAKE_SCF_OUTPUT:-}\"
exit \"${FAKE_SCF_STATUS:-0}\"
")

;;; Stands in for /run/current-system/profile/bin/guile in a copy of the
;;; forwarder.  It logs its arguments, whether its stdin is a terminal and
;;; (when it is not) how many bytes were left unread on it, then loads the
;;; downloaded .scm with the real guile and runs bootstrap-installer with
;;; ROOT and the answers file standing in for /dev/tty.  Without
;;; FAKE_TTY_INPUT it only logs and exits FAKE_GUILE_STATUS.
(define fixture-guile-shim "#!/bin/sh
{
  echo \"argv: $*\"
  if [ -t 0 ]; then echo \"stdin: tty\"; else echo \"stdin: not a tty\"; fi
} >> \"$FAKE_LOG/guile.log\"
if [ \"$1\" != \"--no-auto-compile\" ] || [ \"$2\" != \"-s\" ]; then
  echo \"unexpected guile arguments: $*\" >&2
  exit 99
fi
shift 2
if [ -z \"${FAKE_TTY_INPUT:-}\" ]; then
  exit \"${FAKE_GUILE_STATUS:-0}\"
fi
if [ ! -t 0 ]; then
  echo \"stdin left: $(cat | wc -c | tr -d ' ')\" >> \"$FAKE_LOG/guile.log\"
fi
exec \"$REAL_GUILE\" --no-auto-compile -c '
(let* ((args (cdr (command-line)))
       (file (car args))
       (module (make-fresh-user-module)))
  (save-module-excursion
   (lambda () (set-current-module module) (load file)))
  (exit ((module-ref module (quote bootstrap-installer))
         (cdr args)
         #:root (getenv \"FAKE_ROOT\")
         #:input (open-input-file (getenv \"FAKE_TTY_INPUT\"))
         #:self file)))' \"$@\"
")

(define fixture-font-sets
  '((none)
    (full "solar24x32.psfu" "ter-v32n.psf.gz" "Lat2-Terminus16.psfu.gz")
    (nosolar "Lat2-Terminus16.psfu.gz" "README.fonts" "lat9w-08.psfu.gz"
             "sun12x22.psfu" "ter-v24b.psf.gz" "ter-v32n.psf.gz")
    (small "README.fonts" "lat9w-08.psfu.gz" "sun12x22.psfu")))

(define fixture-tree-name "guix-platform-install-main")

(define* (make-fixture root #:key (variant 'normal) (fonts 'none)
                       (scm-text (file-text scm-path)))
  "Build the fixture under ROOT; return the SHA-256 of its manifest.
VARIANT: normal, mismatch (main.go changed after the manifest was written),
no-gomod, or self-mismatch (the tarball's lib/bootstrap-installer.scm, and
so the manifest entry, differ from the running file)."
  (for-each (lambda (d) (mkdir-p (string-append root "/" d)))
            '("bin" "srv" "root" "tmpdir" "log"))
  (write-mode (string-append root "/bin/curl") fixture-curl-shim #o755)
  (write-mode (string-append root "/bin/go") fixture-go-shim #o755)
  (write-mode (string-append root "/bin/setfont") fixture-setfont-shim #o755)
  (write-mode (string-append root "/bin/sudo") fixture-sudo-shim #o755)
  (write-mode (string-append root "/bin/showconsolefont")
              fixture-showconsolefont-shim #o755)
  (write-mode (string-append root "/bin/guile-shim") fixture-guile-shim #o755)
  (write-mode (string-append root "/srv/fake-rrs") fixture-run-remote-steps #o755)
  (let ((font-dir (string-append root "/run/current-system/profile/share/consolefonts"))
        (font-files (cdr (assq fonts fixture-font-sets))))
    (unless (eq? fonts 'none)
      (mkdir-p font-dir)
      (for-each (lambda (f) (write-file (string-append font-dir "/" f) "font\n"))
                font-files)))
  (let* ((src (string-append root "/src"))
         (tree (string-append src "/" fixture-tree-name))
         (at (lambda (p) (string-append tree "/" p))))
    (unless (eq? variant 'no-gomod)
      (write-mode (at "go.mod") "module example.com/fixture\n\ngo 1.22\n" #o644))
    (write-mode (at "main.go") "package main\n\nfunc main() {}\n" #o644)
    (write-mode (at "cmd/hash-to-words/main.go") "package main\n\nfunc main() {}\n" #o644)
    (write-mode (at "lib/bootstrap-installer.sh") "#!/bin/sh\n# fixture forwarder\n" #o755)
    (write-mode (at "lib/bootstrap-installer.scm")
                (if (eq? variant 'self-mismatch)
                    ";; bootstrap-installer.scm from another ref\n"
                    scm-text)
                #o755)
    (write-mode (at "lib/clean-install.scm") ";; fixture clean-install\n" #o644)
    (write-mode (at "lib/verify-guix-install.scm") "#!/bin/sh\necho verify\n" #o755)
    (write-mode (at "tools/serve-logs.scm") ";; fixture serve-logs\n" #o644)
    (let ((h (lambda (p) (sha256 (at p)))))
      (write-file
       (at "SOURCE_MANIFEST.txt")
       (string-append
        "# Source Manifest\n# Fixture\n\n## Go Source Files\n\n"
        (h "cmd/hash-to-words/main.go") "  ./cmd/hash-to-words/main.go\n"
        (h "main.go") "  ./main.go\n"
        "0000000000000000000000000000000000000000000000000000000000000000  ./missing.go\n"
        "\n## Critical Shell Scripts\n\n"
        (h "lib/bootstrap-installer.sh") "  lib/bootstrap-installer.sh\n"
        (h "lib/bootstrap-installer.scm") "  lib/bootstrap-installer.scm\n"
        (h "lib/clean-install.scm") "  lib/clean-install.scm\n"
        (h "lib/verify-guix-install.scm") "  lib/verify-guix-install.scm\n"
        (h "tools/serve-logs.scm") "  tools/serve-logs.scm\n")))
    (when (eq? variant 'mismatch)
      (write-file (at "main.go") "package main\n\nfunc main() { panic(1) }\n"))
    (command-output "tar" "-czf" (string-append root "/srv/repo.tar.gz")
                    "-C" src fixture-tree-name)
    (sha256 (at "SOURCE_MANIFEST.txt"))))

(define (fixture-env root)
  "The environment every run gets."
  `(("PATH" . ,(string-append root "/bin:" (getenv "PATH")))
    ("TMPDIR" . ,(string-append root "/tmpdir"))
    ("FAKE_LOG" . ,(string-append root "/log"))
    ("FAKE_CURL_SRC" . ,(string-append root "/srv/repo.tar.gz"))
    ("FAKE_SCM_SRC" . ,scm-path)
    ("FAKE_RRS_SRC" . ,(string-append root "/srv/fake-rrs"))
    ("LC_ALL" . "C")))

(define fixture-cleared-env
  '("GUIX_INSTALL_REPO" "GUIX_INSTALL_REF" "GUIX_PLATFORM" "USEBIGFONT"
    "GUIX_CHANNEL_REPO" "GUIX_CHANNEL_BRANCH" "GUIX_CHANNEL_PATH"
    "GOCACHE" "GOTMPDIR" "FAKE_CURL_FAIL" "FAKE_GO_FAIL" "FAKE_RRS_STATUS"
    "FAKE_SETFONT_STATUS" "FAKE_SCF_OUTPUT" "FAKE_SCF_STATUS"
    "FAKE_TTY_INPUT" "FAKE_GUILE_STATUS"))

(define (with-fixture-env root env thunk)
  "Run THUNK with the fixture environment plus ENV, restoring the whole
environment afterwards (the bootstrap exports variables in-process)."
  (let ((saved (environ)))
    (dynamic-wind
      (lambda ()
        (for-each unsetenv fixture-cleared-env)
        (for-each (lambda (b) (setenv (car b) (cdr b)))
                  (append (fixture-env root) env)))
      thunk
      (lambda () (environ saved)))))

(define (root-copies root)
  "The files in ROOT/root with their modes, as (name \"755\") pairs."
  (let ((dir (string-append root "/root")))
    (map (lambda (n)
           (list n (number->string
                    (logand #o7777 (stat:perms (stat (string-append dir "/" n)))) 8)))
         (directory-entries dir))))

(define* (run-scm #:key (variant 'normal) (fonts 'none) (env '()) (args '())
                  (input "") (self scm-path))
  "Run the bootstrap in-process on a fresh fixture.  Return an alist:
stdout, stderr, status, copies, go, font, curl, ran (did run-remote-steps
run), tmpdir-left.  The root and manifest hash in the texts are replaced by
@ROOT@ and @HASH@."
  (let* ((root (make-temp-dir))
         (hash (make-fixture root #:variant variant #:fonts fonts))
         (out-file (string-append root "/stdout"))
         (err-file (string-append root "/stderr"))
         (status #f))
    (with-fixture-env root env
      (lambda ()
        (call-with-output-file out-file
          (lambda (out)
            (call-with-output-file err-file
              (lambda (err)
                (with-output-to-port out
                  (lambda ()
                    (with-error-to-port err
                      (lambda ()
                        (set! status
                              (bootstrap-installer args
                                                   #:root root
                                                   #:input (open-input-string input)
                                                   #:self self))))))))))))
    (let* ((back (lambda (text) (fill text root "@ROOT@" hash "@HASH@")))
           (log (lambda (n) (back (file-text-or-empty (string-append root "/log/" n)))))
           (result `((stdout . ,(back (file-text out-file)))
                     (stderr . ,(back (file-text err-file)))
                     (status . ,status)
                     (copies . ,(root-copies root))
                     (go . ,(log "go.log"))
                     (font . ,(log "font.log"))
                     (curl . ,(log "curl.log"))
                     (ran . ,(file-exists? (string-append root "/log/rrs.log")))
                     (tmpdir-left . ,(directory-entries (string-append root "/tmpdir"))))))
      (delete-tree root)
      result)))

(define self-check-line
  "[OK] The running bootstrap matches lib/bootstrap-installer.scm in the manifest\n")

(define (with-self-line text)
  "TEXT (a frozen bash stdout) with the port's self-check line where it goes:
after the confirmation, when the user confirmed."
  (replace-all text
               "from the repository documentation or a trusted source.\n\n\n\n"
               (string-append "from the repository documentation or a trusted source.\n\n\n"
                              self-check-line "\n")))

;;; ---------------------------------------------------------------------------
;;; Frozen results of the replaced bash
;;; ---------------------------------------------------------------------------
;;;
;;; Captured once from `git show ac18a80:lib/bootstrap-installer.sh', run with
;;; bash 5.2 on this fixture (with a placeholder .scm in the tarball).  The
;;; copy's absolute paths were prefixed with the temporary root (the font
;;; directory, /tmp/go-cache, /tmp/go-tmp and /root) and its `</dev/tty'
;;; redirections pointed at its stdin, which was a pipe carrying the
;;; answers.  Each entry: exit status, whether run-remote-steps ran, the
;;; /root copies and their modes, what the go, font (sudo, setfont,
;;; showconsolefont) and curl shims were asked to do, and stdout.
;;;
;;; positional and unknown-flag are the bash refusing every positional
;;; argument (the documented command did not work); the port's own output
;;; for them is checked in section 3.

(define frozen-bash
  '(
    (happy
     #:status 7
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (happy-zero
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (refuse-n
     #:status 1
     #:ran #f
     #:copies ()
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.


Installation aborted by user
")
    (confirm-eof
     #:status 1
     #:ran #f
     #:copies ()
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.


ERROR: Cannot read from stdin
")
    (enter-eof
     #:status 1
     #:ran #f
     #:copies ()
     #:go ""
     #:font ""
     #:curl ""
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...
")
    (mismatch
     #:status 1
     #:ran #f
     #:copies ()
     #:go ""
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
ERROR: Checksum mismatch for ./main.go
  Expected: 55a60bb97151b2b4b680462447ce60ec34511b14fa10d77440c97b9777101566
  Got:      51ebfb17e1324975cfa796c06582b354b1e9718605a97e00263b7f71723c8164

This likely means GitHub's CDN hasn't caught up with the latest push.
Wait a few minutes and try again, or check the repo on GitHub.
")
    (download-fail
     #:status 1
     #:ran #f
     #:copies ()
     #:go ""
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Error: Failed to download repository
")
    (no-gomod
     #:status 1
     #:ran #f
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Error: go.mod not found. This doesn't appear to be a Go module.
")
    (build-fail
     #:status 1
     #:ran #f
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Error: Build failed
")
    (htw-fail
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[WARN] hash-to-words build failed (will use hex hash only)

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Building hash-to-words helper tool...
[WARN] hash-to-words build failed (not critical, continuing)
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: missing
")
    (channels
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main
Channel Repository: https://example.org/chan.git
Channel Branch: dev
Channel Path: sub/dir

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: framework

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=framework
GUIX_CHANNEL_REPO=https://example.org/chan.git
GUIX_CHANNEL_BRANCH=dev
GUIX_CHANNEL_PATH=sub/dir
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (env-platform
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: framework-dual

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=framework-dual
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (positional
     #:status 1
     #:ran #f
     #:copies ()
     #:go ""
     #:font ""
     #:curl ""
     #:stdout "Unknown argument: framework-dual
Use GUIX_PLATFORM environment variable to set platform (cloudzy, framework, framework-dual)
")
    (unknown-flag
     #:status 1
     #:ran #f
     #:copies ()
     #:go ""
     #:font ""
     #:curl ""
     #:stdout "Unknown argument: --bogus
Use GUIX_PLATFORM environment variable to set platform (cloudzy, framework, framework-dual)
")
    (font-0
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

USEBIGFONT=0: Keeping current font (skipping font change)

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-explicit
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "sudo setfont @ROOT@/run/current-system/profile/share/consolefonts/ter-v32n
setfont @ROOT@/run/current-system/profile/share/consolefonts/ter-v32n
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...
  [OK] Set font: ter-v32n

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-unset
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-1
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "sudo setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...
  [OK] Set font: solar24x32

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-setfont-fails
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "sudo setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...
  [WARN] Could not set font (may need sudo)

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-fallback
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "sudo setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
setfont @ROOT@/run/current-system/profile/share/consolefonts/solar24x32
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...
  [WARN] Font 'nosuch' not found, using default: solar24x32
  [OK] Set font: solar24x32

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-choose
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "showconsolefont 
sudo setfont @ROOT@/run/current-system/profile/share/consolefonts/ter-v24b
setfont @ROOT@/run/current-system/profile/share/consolefonts/ter-v24b
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...

  [WARN] Font 'nosuch' not found in @ROOT@/run/current-system/profile/share/consolefonts

  Please choose a font from the list below, or keep the current font:

  Available large fonts (size >= 16):
     1) Lat2-Terminus16           2) ter-v24b                  3) ter-v32n                 

    4) Keep current font (skip font change)

  Invalid input. Please enter a number
  Invalid choice. Please enter a number between 1 and 4
  Invalid choice. Please enter a number between 1 and 4
  [OK] Set font: ter-v24b

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-keep
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "showconsolefont 
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...

  [WARN] Font 'nosuch' not found in @ROOT@/run/current-system/profile/share/consolefonts

  Please choose a font from the list below, or keep the current font:

  Available large fonts (size >= 16):
     1) Lat2-Terminus16           2) ter-v24b                  3) ter-v32n                 

    4) Keep current font (skip font change)

  Keeping current font

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-large
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font "showconsolefont 
"
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...

  [INFO] Current font appears to be already large: ter-v32n
  Skipping font selection (already using a suitable font)


Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    (font-nodir
     #:status 0
     #:ran #t
     #:copies (("clean-install.scm" "755") ("serve-logs.scm" "755") ("verify-guix-install.scm" "755"))
     #:go "go build -o hash-to-words ./cmd/hash-to-words GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
go build -o run-remote-steps . GOCACHE=@ROOT@/tmp/go-cache GOTMPDIR=@ROOT@/tmp/go-tmp
"
     #:font ""
     #:curl "curl -k -fsSL https://github.com/durantschoon/guix-platform-install/archive/refs/heads/main.tar.gz -o repo.tar.gz
"
     #:stdout "=== Guix Installer Bootstrap ===
Repository: durantschoon/guix-platform-install
Reference: main

Setting larger console font (USEBIGFONT enabled)...
  [WARN] Font directory not found: @ROOT@/run/current-system/profile/share/consolefonts
  Font will be set after installation completes

Testing stdin availability...

Downloading repository...
Extracting...

Building from: durantschoon/guix-platform-install (main)

Verifying source file checksums...

[OK] ./cmd/hash-to-words/main.go
[OK] ./main.go
[OK] lib/bootstrap-installer.sh
[OK] lib/bootstrap-installer.scm
[OK] lib/clean-install.scm
[OK] lib/verify-guix-install.scm
[OK] tools/serve-logs.scm

All source files verified!

Building hash-to-words helper tool for verification...
[OK] hash-to-words tool built

================================================================
MANIFEST HASH VERIFICATION
================================================================

The manifest hash for this download is:
  Hash: @HASH@
  Words: able baker charlie delta easy fox george how
  Quick: able baker charlie ... fox george how

You can verify using either:
  - Compare the hex hash above
  - Compare the words above (easier to read aloud)

Before proceeding, you should verify this matches the expected hash
from the repository documentation or a trusted source.



Installing critical recovery scripts to /root...
[OK] Copied clean-install.scm to /root/
[OK] Copied verify-guix-install.scm to /root/
[OK] Copied serve-logs.scm to /root/

Building installer from source...
Platform: cloudzy

Starting installation...

fake run-remote-steps: argc=0 argv=
GUIX_PLATFORM=cloudzy
GUIX_CHANNEL_REPO=
GUIX_CHANNEL_BRANCH=main
GUIX_CHANNEL_PATH=
GOCACHE=@ROOT@/tmp/go-cache
GOTMPDIR=@ROOT@/tmp/go-tmp
hash-to-words: executable
")
    ))

(define (frozen name key)
  "The frozen KEY (#:stdout, #:status, ...) of scenario NAME."
  (let loop ((plist (cdr (assq name frozen-bash))))
    (cond ((null? plist) (error "no frozen key" name key))
          ((eq? (car plist) key) (cadr plist))
          (else (loop (cddr plist))))))

(define* (expect-bash label name result #:key (stdout-of with-self-line))
  "Check RESULT (from run-scm) against frozen scenario NAME: stdout (through
STDOUT-OF), exit status, and the files and shim calls."
  (check-equal (string-append label ": stdout equals the bash's")
               (assq-ref result 'stdout)
               (stdout-of (frozen name #:stdout)))
  (check-equal (string-append label ": exit status equals the bash's")
               (assq-ref result 'status)
               (frozen name #:status))
  (check-equal (string-append label ": /root copies, go, font and curl calls equal the bash's")
               (list (assq-ref result 'copies) (assq-ref result 'go)
                     (assq-ref result 'font) (assq-ref result 'curl)
                     (assq-ref result 'ran) (assq-ref result 'tmpdir-left))
               (list (frozen name #:copies) (frozen name #:go)
                     (frozen name #:font) (frozen name #:curl)
                     (frozen name #:ran) '())))

;;; ---------------------------------------------------------------------------
;;; 1. Happy path parity
;;; ---------------------------------------------------------------------------

(section "1. Happy path parity")

(expect-bash "happy path, run-remote-steps exits 7" 'happy
             (run-scm #:env '(("FAKE_RRS_STATUS" . "7")) #:input "\ny"))
(expect-bash "happy path, run-remote-steps exits 0" 'happy-zero
             (run-scm #:input "\ny"))

;;; ---------------------------------------------------------------------------
;;; 2. Refusals
;;; ---------------------------------------------------------------------------

(section "2. Refusals")

(expect-bash "confirmation answered n" 'refuse-n (run-scm #:input "\nn"))
(expect-bash "confirmation at end of input" 'confirm-eof (run-scm #:input "\n"))
(expect-bash "Press Enter at end of input" 'enter-eof (run-scm #:input ""))
(expect-bash "file mismatch against the manifest" 'mismatch
             (run-scm #:variant 'mismatch #:input "\ny"))
(expect-bash "tarball download fails" 'download-fail
             (run-scm #:env '(("FAKE_CURL_FAIL" . "1")) #:input "\ny"))
(expect-bash "go.mod missing" 'no-gomod (run-scm #:variant 'no-gomod #:input "\ny"))
(expect-bash "go build of run-remote-steps fails" 'build-fail
             (run-scm #:env '(("FAKE_GO_FAIL" . "run-remote-steps")) #:input "\ny"))
(expect-bash "go build of hash-to-words fails (warning only)" 'htw-fail
             (run-scm #:env '(("FAKE_GO_FAIL" . "hash-to-words")) #:input "\ny"))

;;; ---------------------------------------------------------------------------
;;; 3. Flags and platform
;;; ---------------------------------------------------------------------------

(section "3. Flags and platform")

(expect-bash "--channel-repo, --channel-branch, --channel-path" 'channels
             (run-scm #:env '(("GUIX_PLATFORM" . "framework"))
                      #:args '("--channel-repo" "https://example.org/chan.git"
                               "--channel-branch" "dev" "--channel-path" "sub/dir")
                      #:input "\ny"))
(expect-bash "GUIX_PLATFORM alone" 'env-platform
             (run-scm #:env '(("GUIX_PLATFORM" . "framework-dual")) #:input "\ny"))

;;; A positional platform gives exactly what GUIX_PLATFORM gave the bash.
(expect-bash "positional framework-dual (as GUIX_PLATFORM=framework-dual did)"
             'env-platform
             (run-scm #:args '("framework-dual") #:input "\ny"))
(expect-bash "positional cloudzy overrides GUIX_PLATFORM=framework" 'happy-zero
             (run-scm #:env '(("GUIX_PLATFORM" . "framework"))
                      #:args '("cloudzy") #:input "\ny"))

(define (expect-usage-error label args first-line)
  (let ((result (run-scm #:args args #:input "\ny")))
    (check-equal (string-append label ": exit 1") (assq-ref result 'status) 1)
    (check (string-append label ": first line names the argument")
           (string-prefix? (string-append first-line "\n") (assq-ref result 'stdout))
           (assq-ref result 'stdout))
    (check (string-append label ": the message shows both forms")
           (and (string-contains (assq-ref result 'stdout) "| bash -s -- <platform>")
                (string-contains (assq-ref result 'stdout) "| GUIX_PLATFORM=<platform> bash"))
           (assq-ref result 'stdout))
    (check (string-append label ": nothing downloaded or run")
           (and (string-null? (assq-ref result 'curl)) (not (assq-ref result 'ran))))))

(expect-usage-error "two positional arguments" '("framework" "cloudzy")
                    "Only one platform argument is allowed: cloudzy")
(expect-usage-error "unknown platform" '("framework-tripple")
                    "Unknown platform: framework-tripple")
(expect-usage-error "unknown flag" '("--bogus") "Unknown argument: --bogus")
(check "unknown flag: first line is the bash's"
       (string-prefix? "Unknown argument: --bogus\n" (frozen 'unknown-flag #:stdout)))
(check "the bash refused the positional platform (frozen)"
       (and (= (frozen 'positional #:status) 1)
            (string-prefix? "Unknown argument: framework-dual\n"
                            (frozen 'positional #:stdout))))

;;; ---------------------------------------------------------------------------
;;; 4. USEBIGFONT
;;; ---------------------------------------------------------------------------

(section "4. USEBIGFONT")

(expect-bash "USEBIGFONT=0" 'font-0
             (run-scm #:fonts 'full #:env '(("USEBIGFONT" . "0")) #:input "\ny"))
(expect-bash "USEBIGFONT=ter-v32n (explicit font, prefix match)" 'font-explicit
             (run-scm #:fonts 'full #:env '(("USEBIGFONT" . "ter-v32n")) #:input "\ny"))
(expect-bash "USEBIGFONT unset" 'font-unset (run-scm #:fonts 'full #:input "\ny"))
(expect-bash "USEBIGFONT=1 (solar24x32)" 'font-1
             (run-scm #:fonts 'full #:env '(("USEBIGFONT" . "1")) #:input "\ny"))
(expect-bash "USEBIGFONT=1, setfont fails" 'font-setfont-fails
             (run-scm #:fonts 'full
                      #:env '(("USEBIGFONT" . "1") ("FAKE_SETFONT_STATUS" . "1"))
                      #:input "\ny"))
(expect-bash "unknown font falls back to solar24x32" 'font-fallback
             (run-scm #:fonts 'full #:env '(("USEBIGFONT" . "nosuch")) #:input "\ny"))
(expect-bash "unknown font, menu, bad answers then 2" 'font-choose
             (run-scm #:fonts 'nosolar
                      #:env '(("USEBIGFONT" . "nosuch") ("FAKE_SCF_OUTPUT" . "font 8x16"))
                      #:input "abc\n9\n08\n2\ny"))
(expect-bash "unknown font, menu, keep current" 'font-keep
             (run-scm #:fonts 'nosolar #:env '(("USEBIGFONT" . "nosuch")) #:input "4\ny"))
(expect-bash "unknown font, current font already large" 'font-large
             (run-scm #:fonts 'nosolar
                      #:env '(("USEBIGFONT" . "nosuch")
                              ("FAKE_SCF_OUTPUT" . "Font is 16x32 ter-v32n"))
                      #:input "\ny"))
(expect-bash "font directory missing" 'font-nodir
             (run-scm #:env '(("USEBIGFONT" . "1")) #:input "\ny"))

;;; The two paths where the bash ended the install over the font (fixed
;;; 2026-12-07; see the header).  Both now run to the end.

;;; No font of size 16 or more: a warning, the current font kept, and then
;;; the stdin check and the rest of the happy path, exactly as happy-zero
;;; (nobody was asked to choose, so console-font-setup returns #f).  The one
;;; other difference from happy-zero is the showconsolefont call.
(define no-large-font-lines
  "Setting larger console font (USEBIGFONT enabled)...

  [WARN] Font 'nosuch' not found in @ROOT@/run/current-system/profile/share/consolefonts

  [WARN] No console font of size 16 or more found; keeping the current font

")

(let ((result (run-scm #:fonts 'small #:env '(("USEBIGFONT" . "nosuch")) #:input "\ny")))
  (check-equal "no font of size 16 or more: stdout is happy-zero's with the font lines"
               (assq-ref result 'stdout)
               (with-self-line
                (replace-all (frozen 'happy-zero #:stdout)
                             "Reference: main\n\nTesting stdin"
                             (string-append "Reference: main\n\n" no-large-font-lines
                                            "Testing stdin"))))
  (check-equal "no font of size 16 or more: /root copies, go, font and curl calls"
               (list (assq-ref result 'copies) (assq-ref result 'go)
                     (assq-ref result 'font) (assq-ref result 'curl)
                     (assq-ref result 'tmpdir-left))
               (list (frozen 'happy-zero #:copies) (frozen 'happy-zero #:go)
                     "showconsolefont \n" (frozen 'happy-zero #:curl) '()))
  (check "no font of size 16 or more: the run goes on to the end, exit 0"
         (and (assq-ref result 'ran) (eqv? (assq-ref result 'status) 0)))
  (check "no font of size 16 or more: stdout has the [WARN] line"
         (string-contains (assq-ref result 'stdout)
                          "  [WARN] No console font of size 16 or more found; keeping the current font\n"))
  (check "no font of size 16 or more: stderr has no SELECTED_FONT"
         (not (string-contains (assq-ref result 'stderr) "SELECTED_FONT"))
         (assq-ref result 'stderr)))

;;; showconsolefont fails: the current font is unknown, so the font list is
;;; shown; keeping the current font gives exactly font-keep.
(let ((result (run-scm #:fonts 'nosolar
                       #:env '(("USEBIGFONT" . "nosuch") ("FAKE_SCF_STATUS" . "3"))
                       #:input "4\ny")))
  (expect-bash "showconsolefont fails: the font list, then as font-keep" 'font-keep result)
  (check "showconsolefont fails: the run reaches the font list and finishes, exit 0"
         (and (string-contains (assq-ref result 'stdout) "Available large fonts (size >= 16):")
              (assq-ref result 'ran)
              (eqv? (assq-ref result 'status) 0))))

;;; ---------------------------------------------------------------------------
;;; 5. Self-check
;;; ---------------------------------------------------------------------------

(section "5. Self-check")

(let ((result (run-scm #:variant 'self-mismatch #:input "\ny")))
  (check-equal "manifest entry differs from the running file: exit 1"
               (assq-ref result 'status) 1)
  (check "manifest entry differs: refused after the confirmation, with the message"
         (let ((out (assq-ref result 'stdout)))
           (and (string-contains out "trusted source.\n\n\nERROR: Checksum mismatch for the running bootstrap (lib/bootstrap-installer.scm)\n")
                (string-contains out (string-append "  Got:      " (sha256 scm-path) "\n"))
                (string-contains out "or the bootstrap script and the tarball came from different refs.\n")
                (not (string-contains out "Installing critical recovery scripts"))))
         (assq-ref result 'stdout))
  (check "manifest entry differs: run-remote-steps never runs, nothing copied"
         (and (not (assq-ref result 'ran)) (null? (assq-ref result 'copies)))))

(let ((result (run-scm #:input "\ny")))
  (check "manifest entry matches: the run continues past the self-check"
         (and (string-contains (assq-ref result 'stdout) self-check-line)
              (assq-ref result 'ran)
              (= (assq-ref result 'status) 0))))

;;; ---------------------------------------------------------------------------
;;; 6. Forwarder
;;; ---------------------------------------------------------------------------
;;;
;;; The shipped forwarder names /run/current-system/profile/bin/guile, which
;;; does not exist off the ISO.  A copy with that one literal replaced by the
;;; guile shim is run here; nothing else in the copy changes.  The tests run
;;; without a controlling terminal, so the forwarder takes its "inherited
;;; stdin" branch; the "</dev/tty" branch is checked under script(1) when
;;; script is available.

(section "6. Forwarder")

(define guile-literal "/run/current-system/profile/bin/guile")
(define real-guile
  (or (search-path (string-split (getenv "PATH") #\:) "guile") "guile"))

(define (forwarder-copy root)
  (let ((text (file-text forwarder-path))
        (to (string-append root "/forwarder.sh")))
    (write-mode to (replace-all text guile-literal (string-append root "/bin/guile-shim")) #o755)
    to))

(define* (run-forwarder shell-command #:key (env '()) (input "\ny"))
  "Run SHELL-COMMAND (with $0 the forwarder copy) under sh on a fresh
fixture.  Return stdout, status, curl log, guile log, ran, tmpdir-left."
  (let* ((root (make-temp-dir))
         (hash (make-fixture root))
         (fwd (forwarder-copy root))
         (answers (string-append root "/answers")))
    (write-file answers input)
    (let* ((res (with-fixture-env root
                  (append `(("FAKE_ROOT" . ,root) ("FAKE_TTY_INPUT" . ,answers)
                            ("REAL_GUILE" . ,real-guile))
                          env)
                  (lambda () (command-output "sh" "-c" shell-command fwd))))
           (back (lambda (text) (fill text root "@ROOT@" hash "@HASH@")))
           (log (lambda (n) (back (file-text-or-empty (string-append root "/log/" n)))))
           (result `((stdout . ,(back (car res)))
                     (status . ,(cdr res))
                     (curl . ,(log "curl.log"))
                     (guile . ,(log "guile.log"))
                     (ran . ,(file-exists? (string-append root "/log/rrs.log")))
                     (tmpdir-left . ,(directory-entries (string-append root "/tmpdir"))))))
      (delete-tree root)
      result)))

(define (guile-argv-tail result)
  "The arguments the guile shim got after the downloaded file's name."
  (let ((m (string-match "argv: --no-auto-compile -s [^ \n]+( [^\n]*)?\n"
                         (assq-ref result 'guile))))
    (and m (if (match:substring m 1) (string-trim (match:substring m 1)) ""))))

(define (as-platform text platform)
  (fill text "Platform: cloudzy" (string-append "Platform: " platform)
        "GUIX_PLATFORM=cloudzy" (string-append "GUIX_PLATFORM=" platform)))

(define frozen-happy-stdout (with-self-line (frozen 'happy #:stdout)))

;;; Piped, as documented.
(let ((result (run-forwarder "cat \"$0\" | bash -s -- framework 2>/dev/null"
                             #:env '(("FAKE_RRS_STATUS" . "5")))))
  (check-equal "piped: stdout is the bootstrap's, platform framework"
               (assq-ref result 'stdout) (as-platform frozen-happy-stdout "framework"))
  (check-equal "piped: exit status of run-remote-steps passes through"
               (assq-ref result 'status) 5)
  (check-equal "piped: guile gets the arguments after the downloaded file"
               (guile-argv-tail result) "framework")
  (check "piped: bash had read the whole script before guile ran (0 bytes left on stdin)"
         (string-contains (assq-ref result 'guile) "stdin left: 0\n")
         (assq-ref result 'guile))
  (check "piped: guile's stdin is the inherited one (no terminal here)"
         (string-contains (assq-ref result 'guile) "stdin: not a tty\n"))
  (check "piped: the .scm is fetched from raw.githubusercontent, main, without -k"
         (string-prefix?
          "curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.scm -o "
          (assq-ref result 'curl))
         (assq-ref result 'curl))
  (check-equal "piped: the downloaded file and the work directory are removed"
               (assq-ref result 'tmpdir-left) '()))

;;; Saved and run; environment passes through.
(let ((result (run-forwarder "bash \"$0\" --channel-branch dev </dev/null 2>/dev/null"
                             #:env '(("GUIX_PLATFORM" . "framework-dual")))))
  (check-equal "saved: stdout is the bootstrap's"
               (assq-ref result 'stdout)
               (fill (as-platform frozen-happy-stdout "framework-dual")
                     "GUIX_CHANNEL_BRANCH=main" "GUIX_CHANNEL_BRANCH=dev"))
  (check-equal "saved: exit status 0 passes through" (assq-ref result 'status) 0)
  (check-equal "saved: guile gets the arguments" (guile-argv-tail result) "--channel-branch dev"))

;;; GUIX_INSTALL_REF names the ref of both downloads.
(let ((result (run-forwarder "bash \"$0\" </dev/null 2>/dev/null"
                             #:env '(("GUIX_INSTALL_REF" . "v9")))))
  (check "GUIX_INSTALL_REF=v9: the .scm URL names v9"
         (string-prefix?
          "curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/v9/lib/bootstrap-installer.scm -o "
          (assq-ref result 'curl))
         (assq-ref result 'curl))
  (check "GUIX_INSTALL_REF=v9: the tarball URL names v9"
         (string-contains (assq-ref result 'curl)
                          "https://github.com/durantschoon/guix-platform-install/archive/refs/heads/v9.tar.gz"))
  (check "GUIX_INSTALL_REF=v9: the bootstrap reports Reference: v9"
         (string-contains (assq-ref result 'stdout) "\nReference: v9\n"))
  (check-equal "GUIX_INSTALL_REF=v9: exit 0" (assq-ref result 'status) 0))

;;; curl fails.
(let ((result (run-forwarder "bash \"$0\" framework </dev/null 2>/dev/null"
                             #:env '(("FAKE_CURL_FAIL" . "1")))))
  (check-equal "curl fails: one error line naming the URL"
               (assq-ref result 'stdout)
               "Error: Failed to download https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.scm\n")
  (check-equal "curl fails: exit 1" (assq-ref result 'status) 1)
  (check "curl fails: guile never runs" (string-null? (assq-ref result 'guile)))
  (check-equal "curl fails: the temporary file is removed" (assq-ref result 'tmpdir-left) '()))

;;; With a terminal: guile's stdin is /dev/tty.
(if (search-path (string-split (getenv "PATH") #\:) "script")
    (let ((result (run-forwarder
                   "script -qec \"bash $0 framework\" /dev/null </dev/null >/dev/null 2>&1"
                   #:env '(("FAKE_TTY_INPUT" . "") ("FAKE_GUILE_STATUS" . "4")))))
      (check "with a terminal: guile's stdin is the terminal"
             (string-contains (assq-ref result 'guile) "stdin: tty\n")
             (assq-ref result 'guile))
      (check-equal "with a terminal: guile's exit status passes through"
                   (assq-ref result 'status) 4))
    (display "  [SKIP] terminal branch (script(1) not found)\n"))

(let* ((lines (string-split (file-text forwarder-path) #\newline))
       (code (filter (lambda (l)
                       (let ((t (string-trim l)))
                         (not (or (string-null? t) (string-prefix? "#" t)))))
                     lines)))
  (check "the forwarder has at most 20 non-comment, non-blank lines"
         (<= (length code) 20) (format #f "~a lines" (length code)))
  (check "the forwarder does not exec"
         (not (any (lambda (l) (string-match "(^|[;&|[:space:]])exec([[:space:]]|$)" l)) code)))
  (check "the forwarder calls main on its last line"
         (equal? (last code) "main \"$@\"")))

;;; ---------------------------------------------------------------------------
;;; 7. Shebang, mode and Unicode
;;; ---------------------------------------------------------------------------

(section "7. Shebang, mode and Unicode")

(define (first-lines path n)
  (call-with-input-file path
    (lambda (port) (map (lambda (_) (read-line port)) (iota n)))))

(define (ascii? path)
  (let ((bytes (call-with-input-file path get-bytevector-all #:binary #t)))
    (or (eof-object? bytes)
        (not (any (lambda (b) (>= b #x80)) (bytevector->u8-list bytes))))))

(check-equal "bootstrap-installer.scm: first three lines equal customize.scm's"
             (first-lines scm-path 3)
             (first-lines (repo "framework/postinstall/customize.scm") 3))
(check-equal "bootstrap-installer.scm: file mode 755"
             (number->string (logand #o777 (stat:perms (stat scm-path))) 8) "755")
(if (in-git-checkout?)
    (let ((entry (with-cwd repository-root
                   (lambda () (car (command-output "git" "ls-files" "-s"
                                                   "lib/bootstrap-installer.scm"))))))
      (if (string-null? entry)
          (display "  [SKIP] bootstrap-installer.scm: git mode (not yet tracked)\n")
          (check "bootstrap-installer.scm: git mode 100755"
                 (string-prefix? "100755 " entry) entry)))
    (display "  [SKIP] bootstrap-installer.scm: git mode (not in a git checkout)\n"))
(check-equal "bootstrap-installer.sh keeps #!/run/current-system/profile/bin/bash"
             (car (first-lines forwarder-path 1)) "#!/run/current-system/profile/bin/bash")
(check "bootstrap-installer.scm is ASCII" (ascii? scm-path))
(check "bootstrap-installer.sh is ASCII" (ascii? forwarder-path))

;;; Ways a Guile file could hand work to a shell (as in test-guix-tools.scm).
(define shell-call-patterns
  '("\"bash\"" "\"sh\"" "\"-c\"" "sh -c" "\\(system \"" "\\(system [a-z]"
    "\\(open-pipe " "open-input-pipe" "open-output-pipe" "/bin/sh"))
(let ((hits (filter (lambda (rx) (string-match rx (file-text scm-path)))
                    shell-call-patterns)))
  (check "bootstrap-installer.scm: no call to bash, sh -c or system with a shell string"
         (null? hits) (format #f "matched ~s" hits)))

;;; ---------------------------------------------------------------------------
;;; 8. Manifest and validate coverage
;;; ---------------------------------------------------------------------------

(section "8. Manifest and validate coverage")

(define (tree-files)
  "Files of the working tree: from git (tracked plus untracked, not ignored)
when in a checkout, otherwise everything outside .git and .claude."
  (if (in-git-checkout?)
      (with-cwd repository-root
        (lambda ()
          (filter (lambda (f) (and (not (string-null? f))
                                   (file-exists? (repo f))))
                  (string-split
                   (car (command-output "git" "ls-files" "--cached" "--others"
                                        "--exclude-standard"))
                   #\newline))))
      (let ((prefix (+ 1 (string-length repository-root))))
        (file-system-fold
         (lambda (path stat result)
           (not (member (basename path) '(".git" ".claude"))))
         (lambda (path stat result) (cons (substring path prefix) result))
         (lambda (path stat result) result)
         (lambda (path stat result) result)
         (lambda (path stat result) result)
         (lambda (path stat errno result) result)
         '()
         repository-root))))

(let ((copy (make-temp-dir)))
  (for-each (lambda (f)
              (let ((to (string-append copy "/" f))
                    (info (lstat (repo f))))
                (when (eq? (stat:type info) 'regular)
                  (mkdir-p (dirname to))
                  (copy-file (repo f) to)
                  (chmod to (stat:perms info)))))
            (tree-files))
  (let* ((run (with-cwd copy (lambda () (command-output "./update-manifest.sh"))))
         (manifest (file-text (string-append copy "/SOURCE_MANIFEST.txt")))
         (entry (lambda (f)
                  (let ((m (string-match (string-append "(^|\n)([0-9a-f]{64})  "
                                                        (regexp-quote f) "\n")
                                         manifest)))
                    (and m (match:substring m 2))))))
    (check-equal "update-manifest.sh exits 0 in a copy of the tree" (cdr run) 0)
    (check-equal "the manifest lists lib/bootstrap-installer.sh with its hash"
                 (entry "lib/bootstrap-installer.sh") (sha256 forwarder-path))
    (check-equal "the manifest lists lib/bootstrap-installer.scm with its hash"
                 (entry "lib/bootstrap-installer.scm") (sha256 scm-path)))
  (delete-tree copy))

(let* ((text (file-text (repo "lib/validate-before-deploy.sh")))
       (unicode (string-match "for script in (lib/bootstrap-installer[^;]*); do" text))
       (shebang-list (let ((start (string-contains text "local targets=()")))
                       (and start
                            (let ((end (string-contains text "\n    do\n" start)))
                              (and end (substring text start end))))))
       (names-both? (lambda (block)
                      (and block
                           (string-contains block "lib/bootstrap-installer.sh")
                           (string-contains block "lib/bootstrap-installer.scm")))))
  (check "validate: the Unicode scan names both bootstrap files"
         (names-both? (and unicode (match:substring unicode 1))))
  (check "validate: the shebang scan names both bootstrap files"
         (names-both? shebang-list)))

;;; ---------------------------------------------------------------------------
;;; 9. Terminal mode around the y/N read
;;; ---------------------------------------------------------------------------
;;;
;;; read-one-char switches the terminal out of canonical mode for one
;;; character (bash `read -n 1').  The saved mode must come back on every
;;; way out: normal return, a non-local exit, and Ctrl+C (exit 130).  stty
;;; is shimmed to record its calls (no terminal is touched); TERMINAL? is
;;; forced to #t because the test has no terminal; the input ports are soft
;;; ports whose read returns, throws, or raises SIGINT at the process.

(section "9. Terminal mode around the y/N read")

(define read-one-char (module-ref bootstrap-module 'read-one-char))

(define stty-shim "#!/bin/sh
echo \"stty $*\" >> \"$FAKE_LOG/stty.log\"
case \"$*\" in
  *-g) echo saved-mode-token ;;
esac
exit 0
")

(define stty-expected-calls
  "stty -F /dev/tty -g
stty -F /dev/tty -icanon min 1 time 0
stty -F /dev/tty saved-mode-token
")

(define (with-stty-shim thunk)
  "Call THUNK with a fresh directory holding the stty shim first on PATH;
THUNK gets the directory.  Returns THUNK's value."
  (let* ((dir (make-temp-dir))
         (saved (environ)))
    (write-mode (string-append dir "/bin/stty") stty-shim #o755)
    (mkdir-p (string-append dir "/log"))
    (dynamic-wind
      (lambda ()
        (setenv "PATH" (string-append dir "/bin:" (getenv "PATH")))
        (setenv "FAKE_LOG" (string-append dir "/log")))
      (lambda () (thunk dir))
      (lambda () (environ saved) (delete-tree dir)))))

(define (stty-log dir) (file-text-or-empty (string-append dir "/log/stty.log")))

(define (reading-port get-char)
  (make-soft-port (vector #f #f #f get-char #f) "r"))

(with-stty-shim
 (lambda (dir)
   (let* ((handler-before (sigaction SIGINT))
          (reply (read-one-char (reading-port (lambda () #\y)) #:terminal? #t)))
     (check-equal "normal return: the answer is read" reply "y")
     (check-equal "normal return: stty saves, switches and restores the mode"
                  (stty-log dir) stty-expected-calls)
     (check-equal "normal return: the previous SIGINT handler is back"
                  (sigaction SIGINT) handler-before))))

(with-stty-shim
 (lambda (dir)
   (let* ((handler-before (sigaction SIGINT))
          (outcome (catch 'test-read-failure
                     (lambda ()
                       (read-one-char (reading-port
                                       (lambda () (throw 'test-read-failure)))
                                      #:terminal? #t))
                     (lambda _ 'thrown))))
     (check-equal "non-local exit from the read: it propagates" outcome 'thrown)
     (check-equal "non-local exit from the read: the mode is restored"
                  (stty-log dir) stty-expected-calls)
     (check-equal "non-local exit from the read: the previous SIGINT handler is back"
                  (sigaction SIGINT) handler-before))))

;;; SIGINT is raised at a child guile process (kill (getpid) SIGINT) from
;;; inside the read, because the handler exits the process.
(with-stty-shim
 (lambda (dir)
   (let ((res (command-output
               real-guile "--no-auto-compile" "-c"
               "(let ((module (make-fresh-user-module)))
                  (save-module-excursion
                   (lambda () (set-current-module module) (load (cadr (command-line)))))
                  ((module-ref module 'read-one-char)
                   (make-soft-port
                    (vector #f #f #f
                            (lambda () (kill (getpid) SIGINT) (sleep 5) #\\y)
                            #f)
                    \"r\")
                   #:terminal? #t)
                  (display \"NOT INTERRUPTED\"))"
               scm-path)))
     (check-equal "SIGINT during the read: exit 130" (cdr res) 130)
     (check "SIGINT during the read: the read does not return"
            (not (string-contains (car res) "NOT INTERRUPTED")) (car res))
     (check-equal "SIGINT during the read: the mode is restored, once"
                  (stty-log dir) stty-expected-calls))))

(with-stty-shim
 (lambda (dir)
   (read-one-char (open-input-string "y"))
   (check-equal "not a terminal: stty is not run" (stty-log dir) "")))

;;; ---------------------------------------------------------------------------

(format #t "\n~a checks, ~a failed\n" *checks* *failures*)
(exit (if (zero? *failures*) 0 1))
