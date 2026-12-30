#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-config-helper-splice.scm --- the helper re-prints only what it changed.
;;;
;;; lib/guile-config-helper.scm keeps each config's original text and writes
;;; back only the forms an edit changed: the smallest differing subforms
;;; (level `nested'), else each changed top-level form (`top'), else the whole
;;; file as before (`full').  Every candidate is read back and must equal the
;;; new forms before it is written.  This suite checks that:
;;;
;;;   1. a set-host-name or set-timezone on the August Oracle config changes
;;;      one line, at level nested;
;;;   2. for every editing command on every fixture, the written file reads
;;;      back equal to what the whole-file re-print writes, and every
;;;      top-level item the command did not change keeps its exact text;
;;;   3. an element added to a list keeps every existing element's text and
;;;      goes on its own line at its neighbour's column;
;;;   4. the span scanner places every tricky token where the reader does, and
;;;      an inconsistent span falls back instead of writing a wrong file;
;;;   5. each level falls back to the next when it is made to fail;
;;;   6. running a command twice leaves the second output identical;
;;;   7. the headline case passes in vendored mode;
;;;   8. two broken helpers (no read-back check with an off-by-one span; an
;;;      always-full write) are caught by the checks above.
;;;
;;; The level is read from GUIX_PLATFORM_HELPER_SPLICE_REPORT; the oracle for
;;; check 2 is the helper with GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM=full,
;;; which is itself compared byte for byte with the helper before splicing
;;; (git show 53da4b7:lib/guile-config-helper.scm).
;;;
;;; Offline: every config is a private temporary file.
;;; Run: guile --no-auto-compile -s lib/tests/test-config-helper-splice.scm
;;; Exits 0 if every check passes, 1 otherwise.  Requires guile and the
;;; (guix read-print) module, as the helper does.

(use-modules (ice-9 match)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 textual-ports)
             (srfi srfi-1))

;;; ---------------------------------------------------------------------------
;;; Locating the repository
;;; ---------------------------------------------------------------------------

(define repository-root
  (dirname (dirname (dirname (canonicalize-path (current-filename))))))
(define helper-file
  (string-append repository-root "/lib/guile-config-helper.scm"))

;;; ---------------------------------------------------------------------------
;;; Reporting (ASCII only; ANSI escapes written "\x1b[")
;;; ---------------------------------------------------------------------------

(define failures 0)
(define checks 0)

(define (pass text)
  (set! checks (+ checks 1))
  (format #t "  \x1b[0;32m[OK]\x1b[0m   ~a\n" text))

(define (fail text detail)
  (set! checks (+ checks 1))
  (set! failures (+ failures 1))
  (format #t "  \x1b[0;31m[FAIL]\x1b[0m ~a\n         ~a\n" text detail))

(define* (check text ok? #:optional (detail ""))
  (if ok? (pass text) (fail text detail)))

(define (check-equal text got want)
  (check text (equal? got want) (format #f "got ~s, want ~s" got want)))

(define (section title)
  (format #t "\n\x1b[1;34m~a\x1b[0m\n" title))

;;; ---------------------------------------------------------------------------
;;; The helper's own definitions, for the scanner and the reader
;;; ---------------------------------------------------------------------------

(define (load-helper-bindings file)
  "Evaluate FILE's top-level forms into a fresh module, skipping the final
   (main (command-line)), which would dispatch on this suite's argv."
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

(define read-config-text   (helper 'read-config-text))
(define read-with-comments (helper 'read-with-comments))
(define comment?           (helper 'comment?))
(define comment->string    (helper 'comment->string))
(define blank?             (helper 'blank?))
(define scan-datum         (helper 'scan-datum))
(define skip-atmosphere    (helper 'skip-atmosphere))
(define config-text-for    (helper 'config-text-for))
(define make-config-source (helper 'make-config-source))
(define config-set-host-name (helper 'config-set-host-name))

(define (items-of text)
  "TEXT's items as the helper reads them, or #f when TEXT does not read."
  (catch #t
    (lambda () (call-with-values (lambda () (read-config-text text))
                 (lambda (items ranges) items)))
    (lambda _ #f)))

(define (items+ranges text)
  (catch #t
    (lambda () (call-with-values (lambda () (read-config-text text)) cons))
    (lambda _ #f)))

;;; ---------------------------------------------------------------------------
;;; Files and the helper as a child process
;;; ---------------------------------------------------------------------------

(define work-dir
  (mkdtemp (string-append (or (getenv "TMPDIR") "/tmp")
                          "/test-config-helper-splice-XXXXXX")))

(define file-counter 0)

(define (new-path name)
  (set! file-counter (+ file-counter 1))
  (format #f "~a/~a-~a" work-dir file-counter name))

(define (file-text path) (call-with-input-file path get-string-all))

(define (write-text path text)
  (call-with-output-file path (lambda (port) (display text port))))

(define (fixture-file text)
  (let ((path (new-path "config.scm")))
    (write-text path text)
    path))

(define (run-helper helper env args)
  "Run HELPER with ARGS under `env' with ENV (VAR=VALUE strings); return
   (exit-code . stdout+stderr)."
  (let* ((port (apply open-pipe* OPEN_READ
                      "sh" "-c" "exec \"$@\" 2>&1" "sh"
                      "env" (append env
                                    (list "guile" "--no-auto-compile" "-s" helper)
                                    args)))
         (output (get-string-all port))
         (status (close-pipe port)))
    (cons (status:exit-val status) output)))

(define (last-report-line report)
  (and (file-exists? report)
       (let ((lines (remove string-null?
                            (string-split (file-text report) #\newline))))
         (and (pair? lines) (string-split (last lines) #\tab)))))

(define* (edit helper text command args #:key (env '()) (path #f))
  "Run COMMAND on a new copy of TEXT (or on PATH when given).  Return an
   alist: exit, output, text (the file afterwards), level, reason, path."
  (let* ((path (or path (fixture-file text)))
         (report (new-path "report.txt"))
         (result (run-helper helper
                             (cons (string-append "GUIX_PLATFORM_HELPER_SPLICE_REPORT="
                                                  report)
                                   env)
                             (cons* command path args)))
         (line (last-report-line report)))
    `((exit . ,(car result))
      (output . ,(cdr result))
      (text . ,(file-text path))
      (level . ,(and line (car line)))
      (reason . ,(and line (pair? (cddr line)) (caddr line)))
      (path . ,path))))

(define (ref run key) (assq-ref run key))

(define full-seam '("GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM=full"))

(define (changed-lines before after)
  "The lines `diff' reports for BEFORE -> AFTER: (REMOVED . ADDED), two lists
   of lines."
  (let* ((a (new-path "before.scm"))
         (b (new-path "after.scm")))
    (write-text a before)
    (write-text b after)
    (let* ((port (open-pipe* OPEN_READ "diff" a b))
           (text (get-string-all port)))
      (close-pipe port)
      (let ((lines (string-split text #\newline)))
        (cons (filter-map (lambda (l) (and (string-prefix? "< " l) (substring l 2))) lines)
              (filter-map (lambda (l) (and (string-prefix? "> " l) (substring l 2))) lines))))))

(define (diff-line-count before after)
  (match (changed-lines before after)
    ((removed . added) (+ (length removed) (length added)))))

;;; ---------------------------------------------------------------------------
;;; Locality: every item the command did not change keeps its exact text
;;; ---------------------------------------------------------------------------

(define (align old new)
  "Pairs (OLD-ITEM-INDEX . NEW-ITEM-INDEX) of items that are equal?: by
   position when the counts match, else with OLD as a subsequence of NEW.
   #f when neither works."
  (if (= (length old) (length new))
      (filter-map (lambda (i o n) (and (equal? o n) (cons i i)))
                  (iota (length old)) old new)
      (let loop ((old old) (i 0) (new new) (j 0) (pairs '()))
        (cond ((null? old) (reverse pairs))
              ((null? new) #f)
              ((equal? (car old) (car new))
               (loop (cdr old) (+ i 1) (cdr new) (+ j 1) (cons (cons i j) pairs)))
              (else (loop old i (cdr new) (+ j 1) pairs))))))

(define (unchanged-items-identical before after)
  "(OK? FORMS DETAIL): whether every top-level item of BEFORE that is equal?
   to its counterpart in AFTER has the same text there, and how many code
   forms that covered."
  (match (list (items+ranges before) (items+ranges after))
    (((old . old-ranges) (new . new-ranges))
     (let ((pairs (align old new))
           (old-ranges (list->vector old-ranges))
           (new-ranges (list->vector new-ranges))
           (old (list->vector old)))
       (if (not pairs)
           (list #f 0 "the top-level items do not align")
           (let ((bad (remove (match-lambda
                                ((i . j)
                                 (let ((a (vector-ref old-ranges i))
                                       (b (vector-ref new-ranges j)))
                                   (string=? (substring before (car a) (cdr a))
                                             (substring after (car b) (cdr b))))))
                              pairs)))
             (list (null? bad)
                   (count (match-lambda ((i . _) (not (blank? (vector-ref old i)))))
                          pairs)
                   (if (null? bad)
                       ""
                       (format #f "~a items differ, first old item ~a"
                               (length bad) (car (car bad)))))))))
    (_ (list #f 0 "a file does not read"))))

;;; ---------------------------------------------------------------------------
;;; Fixtures
;;;
;;; The August Oracle image config comes from git.  The framework, cloudzy
;;; and framework-dual configs are what each installer's generateMinimalConfig
;;; (framework/install/03-config.go, cloudzy/install/03-config.go,
;;; framework-dual/install/03-config-dual-boot.go) wrote at 53da4b7 for host
;;; PLATFORM-host, user "user", keyboard us:ctrl:swapcaps and, for
;;; framework-dual, a /data partition.  The raspberry-pi config is the example
;;; in raspberry-pi/README.md, which has no installer.  The customize fixture
;;; is postinstall/tests/test-config.scm, the file test-customize.scm edits
;;; for all four platform menus, read at run time.
;;; ---------------------------------------------------------------------------

(define august-config
  (let* ((port (open-pipe* OPEN_READ "git" "-C" repository-root "show"
                           "1d87e87:oracle/image/oracle-image.scm"))
         (text (get-string-all port))
         (status (close-pipe port)))
    (and (zero? (status:exit-val status)) (not (string-null? text)) text)))

;; framework/install/03-config.go, generateMinimalConfig
(define framework-fixture
  ";; Framework 13 AMD - Hardware-Aware Minimal Configuration
;; Includes kernel, firmware, and initrd modules for Framework 13 AMD hardware
;; Customize after installation using: guix-customize

(use-modules (gnu)
             (gnu packages linux)
             (gnu system nss)
             (nongnu packages linux)
             (nongnu system linux-initrd)
             (srfi srfi-1))

(operating-system
 (host-name \"framework-host\")
 (timezone \"America/New_York\")
 (locale \"en_US.utf8\")

 (keyboard-layout
  (keyboard-layout \"us\"
                   #:options '(\"ctrl:swapcaps\")))

 ;; Linux kernel with proprietary firmware support (from nonguix)
 (kernel linux)
 (initrd microcode-initrd)
 (firmware (list linux-firmware))

 ;; The initrd only has to mount the root filesystem; udev handles the rest.
 ;; %base-initrd-modules already includes usbhid and hid-generic for keyboards
 ;; during early boot.  amdgpu / usbhid / i2c_piix4 used to be prepended here
 ;; and were removed -- see framework-dual/install/03-config-dual-boot.go for
 ;; the full reasoning and docs/NVME_MODULE_FIX.md for the NVMe caveat.
 (initrd-modules %base-initrd-modules)

 ;; Append rather than replace: %default-kernel-arguments carries
 ;; modprobe.blacklist=usbmouse,usbkbd, and usbkbd races usbhid.
 (kernel-arguments %default-kernel-arguments)

 (bootloader
  (bootloader-configuration
   (bootloader grub-efi-bootloader)
   (targets '(\"/boot/efi\"))
   (timeout 5)))

 (file-systems
  (cons*          (file-system
          (mount-point \"/\")
          (device (file-system-label \"GUIX_ROOT\"))
          (type \"ext4\"))
         (file-system
          (mount-point \"/boot/efi\")
          (device (file-system-label \"EFI\"))
          (type \"vfat\"))
         %base-file-systems))

 (users (cons* (user-account
                (name \"user\")
                (comment \"Example User\")
                (group \"users\")
                (home-directory \"/home/user\")
                (supplementary-groups '(\"wheel\" \"netdev\")))
               %base-user-accounts))

 ;; Minimal packages - add more after installation
 (packages %base-packages)

 ;; Minimal services - add SSH, desktop, etc. after installation
 (services %base-services))
")

;; framework-dual/install/03-config-dual-boot.go, generateMinimalConfig
(define framework-dual-fixture
  ";; Framework 13 AMD Dual-Boot - Hardware-Aware Minimal Configuration
;; Includes kernel, firmware, and initrd modules for Framework 13 AMD hardware
;; Configured for dual-boot with Pop!_OS (shared EFI partition)
;; Customize after installation using: guix-customize

(use-modules (gnu)
             (gnu packages linux)
             (gnu services dbus)       ;dbus-root-service-type, polkit-service-type
             (gnu services networking) ;network-manager, wpa-supplicant, ntp
             (gnu system nss)
             (guix channels)           ;channel, make-channel-introduction
             (nongnu packages linux)
             (nongnu system linux-initrd)
             (srfi srfi-1))

;; Channels pinned 2026-08-01, mirrored from the installer into this system.
;; The guix service writes these to /etc/guix/channels.scm at activation.
(define %framework-dual-channels
  (list (channel
         (name 'guix)
         (url \"https://git.savannah.gnu.org/git/guix.git\")
         (branch \"master\")
         (commit \"df2d121208127ac22f10e0f7c2f38d6c74e106a3\")
         (introduction
          (make-channel-introduction
           \"9edb3f66fd807b096b48283debdcddccfea34bad\"
           (openpgp-fingerprint
            \"BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA\"))))
        (channel
         (name 'nonguix)
         (url \"https://gitlab.com/nonguix/nonguix\")
         (branch \"master\")
         (commit \"73baab37361b3a81f326aa3fdec78840f5acc577\")
         (introduction
          (make-channel-introduction
           \"897c1a470da759236cc11798f4e0a5f7d4d59fbc\"
           (openpgp-fingerprint
            \"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5\"))))))

;; The nonguix substitute server's signing key, verbatim from
;; https://substitutes.nonguix.org/signing-key.pub -- embedded rather than
;; fetched so the config evaluates on a machine with no network yet.
(define %nonguix-signing-key
  (plain-file \"nonguix.pub\"
              \"(public-key
 (ecc
  (curve Ed25519)
  (q #C1FD53E5D4CE971933EC50C9F307AE2171A2D3B52C804642A7A35F84F3A4EA98#)
  )
 )\"))

;; Pop!_OS chainload entry, emitted only when Pop!_OS is actually installed.
;;
;; Decided at CONFIG EVALUATION time, not at boot: stat runs on whichever
;; machine evaluates this file, so the ESP has to be reachable from here.  That
;; is a different path depending on when you run:
;;
;;   /boot/efi                a running, installed system (guix system reconfigure)
;;   /mnt/guixroot/boot/efi   the installer, mid \"guix system init\"
;;
;; so both are probed.
;;
;; The check FAILS OPEN, and the distinction is not academic.  An ESP is vfat
;; mounted umask=0077, so only root can stat anything beneath it: file-exists?
;; answers #f for \"not there\" and for \"you may not look\" alike.  reconfigure
;; and init run as root and see the truth, but a user-level \"guix system build\"
;; does not, and would quietly emit a system with no way back to Pop!_OS from
;; GRUB.  Hence three states rather than two: present and unknown both keep the
;; entry, only a definite ENOENT drops it.  A spurious entry costs a \"file not
;; found\" at the GRUB prompt; a missing one costs the boot menu route to the
;; other OS, which is the more expensive mistake.
(define %popos-boot-loader \"/EFI/systemd/systemd-bootx64.efi\")

(define %esp-mount-candidates
  '(\"/boot/efi\" \"/mnt/guixroot/boot/efi\" \"/mnt/boot/efi\"))

(define (popos-loader-state esp)
  \"Return 'present, 'absent, or 'unknown for the Pop!_OS loader under ESP.\"
  (catch 'system-error
    (lambda ()
      (stat (string-append esp %popos-boot-loader))
      'present)
    (lambda args
      (if (= (system-error-errno args) ENOENT) 'absent 'unknown))))

(define (popos-menu-entry)
  (menu-entry
   (label \"Pop!_OS\")
   ;; The ESP is matched by LABEL rather than device path -- partition
   ;; numbering on a dual-boot disk is whatever the other OS's installer left
   ;; behind.  GRUB renders this as \"search --label\" then \"chainloader\".
   (device (file-system-label \"EFI\"))
   (chain-loader %popos-boot-loader)))

(define %popos-menu-entries
  (let ((states (map popos-loader-state %esp-mount-candidates)))
    (cond
     ((memq 'present states) (list (popos-menu-entry)))
     ((memq 'unknown states)
      (format (current-error-port)
              \"note: cannot read the ESP (run as root to check); keeping the Pop!_OS entry~%\")
      (list (popos-menu-entry)))
     (else
      (format (current-error-port)
              \"note: no Pop!_OS boot loader under ~a; omitting its GRUB entry~%\"
              %esp-mount-candidates)
      '()))))

(operating-system
 (host-name \"framework-dual-host\")
 (timezone \"America/New_York\")
 (locale \"en_US.utf8\")

 (keyboard-layout
  (keyboard-layout \"us\"
                   #:options '(\"ctrl:swapcaps\")))

 ;; Linux kernel with proprietary firmware support (from nonguix)
 ;;
 ;; microcode-initrd, not base-initrd: it prepends the CPU microcode blob so
 ;; the AMD update is applied before the kernel proper starts.  It comes from
 ;; (nongnu system linux-initrd), which this config already imports.  This is
 ;; also what the previously deployed system on this laptop used, so keeping it
 ;; means the repo reproduces the configuration that was verified on hardware.
 (kernel linux)
 (initrd microcode-initrd)
 (firmware (list linux-firmware))

 ;; The initrd only has to get us far enough to mount the root filesystem;
 ;; everything else is udev's job once the real system is up.
 ;;
 ;; %base-initrd-modules already covers this machine: ahci, usb-storage/uas,
 ;; and -- importantly for a laptop -- usbhid and hid-generic for keyboards
 ;; during early boot.  We previously prepended three modules here; all three
 ;; are removed on purpose:
 ;;   - amdgpu:    not needed to mount root.  Loading the GPU driver from the
 ;;                initrd also means its firmware must be in the initrd, which
 ;;                is a second way to fail before there is any console to see
 ;;                it on.  udev loads it fine later.
 ;;   - usbhid:    already in %base-initrd-modules; listing it twice is noise.
 ;;   - i2c_piix4: SMBus for sensors.  Nothing to do with booting.
 ;;
 ;; NVMe note: \"nvme\" is deliberately absent, matching %base-initrd-modules.
 ;; NVMe root works because the driver is built into the kernel rather than
 ;; loadable.  If a future kernel makes it modular, root will fail to mount and
 ;; \"nvme\" must be added here -- see docs/NVME_MODULE_FIX.md.
 (initrd-modules %base-initrd-modules)

 ;; Kernel arguments.  Append to %default-kernel-arguments rather than
 ;; replacing it: the default carries modprobe.blacklist=usbmouse,usbkbd, and
 ;; upstream blacklists usbkbd because it races usbhid (bugs.gnu.org/35574).
 ;; On a laptop, losing that blacklist is a way to lose your keyboard.
 ;;
 ;; Several display/interrupt workarounds that used to live here have been
 ;; removed -- do not add them back without reading
 ;; docs/FRAMEWORK_STARTUP_HANG_FIX.md first.
 (kernel-arguments (append '(\"loglevel=3\") %default-kernel-arguments))

 (bootloader
  (bootloader-configuration
   (bootloader grub-efi-bootloader)
   (targets '(\"/boot/efi\"))
   (timeout 5)
   ;; Chainload Pop!_OS's systemd-boot from Guix's GRUB, so switching back does
   ;; not require the firmware boot menu.  Guix and Pop!_OS occupy separate
   ;; directories on the one shared ESP (\\EFI\\Guix\\ and \\EFI\\systemd\\); this
   ;; hands control to the other bootloader without modifying it.
   ;;
   ;;
   ;; Conditional on Pop!_OS actually being present -- see %popos-menu-entries
   ;; above, which resolves to the empty list on a machine without it so GRUB
   ;; shows only the Guix generations.  This installer also targets Frameworks
   ;; with no Pop!_OS at all, where an unconditional entry advertises an OS
   ;; that was never installed.
   (menu-entries %popos-menu-entries)))
 (file-systems
  (cons*          (file-system
          (mount-point \"/\")
          (device (file-system-label \"GUIX_ROOT\"))
          (type \"ext4\"))
         (file-system
          (mount-point \"/boot/efi\")
          (device (file-system-label \"EFI\"))
          (type \"vfat\"))
         (file-system
          (mount-point \"/data\")
          (device (file-system-label \"DATA\"))
          (type \"ext4\")
          (flags '(no-atime)))
         %base-file-systems))

 (users (cons* (user-account
                (name \"user\")
                (comment \"Example User\")
                (group \"users\")
                (home-directory \"/home/user\")
                (supplementary-groups '(\"wheel\" \"netdev\")))
               %base-user-accounts))

 ;; Minimal packages - add more after installation
 (packages %base-packages)

 ;; Minimal services PLUS networking.  Add SSH, desktop, etc. after install.
 ;;
 ;; Networking is NOT optional here, even though everything else is minimal.
 ;; This machine's only network interface is the MediaTek MT7925 wireless card
 ;; (14c3:0717, driver mt7925e); Framework 13 has no built-in ethernet, it uses
 ;; expansion cards.  %base-services provides loopback and nothing else, so a
 ;; system installed without these boots with no way to reach the network --
 ;; and therefore no way to guix pull and repair itself.  That is a very
 ;; expensive state to land in on a laptop whose keyboard may also be suspect.
 ;;
 ;; dbus and polkit are prerequisites, not extras: network-manager-service-type
 ;; declares service-extensions onto dbus-root-service-type and
 ;; polkit-service-type, and Guix aborts the build with \"no target of type ...\"
 ;; if either is missing.  %base-services instantiates neither.  Guix's own
 ;; %desktop-services pairs wpa-supplicant with NetworkManager, annotated in
 ;; gnu/services/desktop.scm as \";needed by NetworkManager\".
 ;;
 ;; ntp is here because clock skew breaks TLS, which breaks guix pull -- an
 ;; unpleasant thing to debug on a fresh install with no network.
 ;;
 ;; nmcli/nmtui reach PATH automatically; the service extends
 ;; profile-service-type.  After first boot, run nmtui on the console.
 ;;
 ;; NetworkManager carries an explicit DNS block; see the comment on it below.
 ;;
 ;; The guix service is reconfigured rather than taken as-is.  Two separate
 ;; things are wrong with the default on this machine:
 ;;
 ;;   channels        %base-services carries no channel list, so the installed
 ;;                   system knows only the \"guix\" channel.  Reconfiguring this
 ;;                   very config then fails with \"no code for module
 ;;                   (nongnu packages linux)\", and a bare \"guix pull\" would
 ;;                   silently abandon the pin and jump to HEAD.
 ;;   substitute-urls Authorizing a signing key and querying a substitute
 ;;                   server are two different settings.  %default-substitute-
 ;;                   urls does not include nonguix, so with the key alone guix
 ;;                   never asks -- it just compiles Linux from source, which
 ;;                   is hours of CPU and several GiB of store on a laptop.
 ;;
 ;; The console font is likewise overridden rather than added.  This panel is
 ;; 2256x1504 on a 13.5\" diagonal, and %default-console-font is
 ;; Unifont-APL8x16 -- roughly 1.5 mm of cap height, which is not readable at
 ;; laptop distance.  Since the console is where you land when the desktop is
 ;; not up yet, that matters most exactly when something has gone wrong.
 (services
  (append
   (list ;; NetworkManager with a resolver that survives reconnects.
         ;;
         ;; Observed 2026-08-02: after a reboot the machine had connectivity but
         ;; an unusable /etc/resolv.conf, so \"guix pull\" died in
         ;; getaddrinfo: Name or service not known -- which ALSO surfaced as
         ;; \"nonguix untrusted\", because a channel introduction is verified
         ;; against the keyring branch of a repo that could not be cloned.  One
         ;; fault, two error messages, and the second one sends you chasing
         ;; signing keys.  Editing /etc/resolv.conf by hand fixes it until the
         ;; next re-association, when NetworkManager rewrites the file.
         ;;
         ;; This machine's ability to repair itself runs entirely through
         ;; \"guix pull\", and that needs DNS.  Everything else in this config is
         ;; minimal; a resolver is not somewhere to be minimal.
         ;;
         ;; [global-dns-domain-*] is NetworkManager's own override -- it beats
         ;; whatever DHCP hands out, for every connection, so it cannot be
         ;; undone by roaming.  TRADEOFF: that is an override, not a fallback.
         ;; On a network with split-horizon DNS (corporate, or a home router
         ;; serving .lan names) internal hostnames will stop resolving.  If you
         ;; want DHCP's servers back, delete the whole
         ;; network-manager-configuration record below, leaving the service
         ;; instantiated with no configuration argument.
         (service network-manager-service-type
                  (network-manager-configuration
                   (extra-configuration-files
                    (list (list \"dns.conf\"
                                (plain-file \"nm-global-dns.conf\"
                                            \"[global-dns]
searches=

[global-dns-domain-*]
servers=9.9.9.9,1.1.1.1
\"))))))
         (service wpa-supplicant-service-type)
         (service dbus-root-service-type)
         (service polkit-service-type)
         (service ntp-service-type))
   (modify-services %base-services
     ;; Rewrite the font in the tty/font alist that %base-services already
     ;; provides, preserving its tty list rather than restating tty1-tty6.
     ;; This MUST be modify-services, not another (service console-font-...)
     ;; in the list above: %base-services already instantiates that type, and
     ;; a second instance covering the same ttys collides on the shepherd
     ;; provisions console-font-tty1 .. console-font-tty6.
     ;;
     ;; \"solar24x32\" is a bare name, which is what the service documents
     ;; (\"the name of a font provided by the kbd package\"); it resolves to
     ;; solar24x32.psfu.gz in kbd, the same package the service runs setfont
     ;; from.  Only two large fonts ship in kbd -- this one and
     ;; latarcyrheb-sun32.  The Terminus console fonts named in older notes in
     ;; this repo come from font-terminus, which is NOT installed here; naming
     ;; one silently leaves the console at the default font.
     (console-font-service-type
      config => (map (lambda (tty+font)
                       (cons (car tty+font) \"solar24x32\"))
                     config))
     (guix-service-type
      config => (guix-configuration
                 (inherit config)
                 (channels %framework-dual-channels)
                 (substitute-urls
                  (cons \"https://substitutes.nonguix.org\"
                        %default-substitute-urls))
                 (authorized-keys
                  (cons %nonguix-signing-key
                        %default-authorized-guix-keys))))))))
")

;; cloudzy/install/03-config.go, generateMinimalConfig
(define cloudzy-fixture
  ";; Minimal Guix System Configuration (Free Software Only)
;; This is the bare minimum to get a bootable system using only free software.
;; Customize after installation using: guix-customize

(use-modules (gnu)
             (gnu packages linux)
             (gnu system nss))

(operating-system
 (host-name \"cloudzy-host\")
 (timezone \"America/New_York\")
 (locale \"en_US.utf8\")

 ;; Linux-libre kernel (free software only)
 (kernel linux-libre)

 ;; Initrd: Let Guix use default (automatically handles kernel and modules)

 (bootloader
  (bootloader-configuration
   (bootloader grub-efi-bootloader)
   (targets '(\"/boot/efi\"))
   (timeout 5)))

 (file-systems
  (cons* (file-system
          (mount-point \"/\")
          (device (file-system-label \"GUIX_ROOT\"))
          (type \"ext4\"))
         (file-system
          (mount-point \"/boot/efi\")
          (device (file-system-label \"EFI\"))
          (type \"vfat\"))
         %base-file-systems))

 (users (cons* (user-account
                (name \"user\")
                (comment \"Example User\")
                (group \"users\")
                (home-directory \"/home/user\")
                (supplementary-groups '(\"wheel\" \"netdev\")))
               %base-user-accounts))

 ;; Minimal packages - add more after installation
 (packages %base-packages)

 ;; Minimal services - add SSH, desktop, etc. after installation
 (services %base-services))
")

;; raspberry-pi/README.md, "Configuration Example"
(define raspberry-pi-fixture
  ";; raspberry-pi-minimal.scm
(use-modules (gnu)
             (gnu bootloader u-boot)
             (gnu system nss))

(operating-system
  (host-name \"raspberry-pi\")
  (timezone \"America/New_York\")
  (locale \"en_US.utf8\")

  ;; U-Boot bootloader for Raspberry Pi 4
  (bootloader (bootloader-configuration
                (bootloader u-boot-raspberry-pi-arm64-bootloader)
                (targets '(\"/dev/mmcblk0\"))))

  ;; File systems
  (file-systems (cons* (file-system
                         (mount-point \"/\")
                         (device (file-system-label \"Guix-on-RPi\"))
                         (type \"ext4\"))
                       %base-file-systems))

  ;; User account
  (users (cons* (user-account
                  (name \"pi\")
                  (comment \"Raspberry Pi User\")
                  (group \"users\")
                  (home-directory \"/home/pi\")
                  (supplementary-groups '(\"wheel\" \"netdev\" \"audio\" \"video\")))
                %base-user-accounts))

  ;; Minimal packages
  (packages %base-packages)

  ;; Minimal services
  (services %base-services))
")

;; #~, #$, #$@, #+, #+@ and comments inside G-expressions
(define gexp-fixture
  ";; A config whose services carry G-expressions with comments inside them.
(use-modules (gnu)
             (gnu services shepherd)
             (guix gexp))   ;#~ and #$

(define %greeting \"hello\")

(define %hello-service
  (simple-service 'hello shepherd-root-service-type
                  (list (shepherd-service
                         (provision '(hello))
                         (start #~(lambda _
                                    ;; A comment inside the gexp.
                                    (let ((port (open-output-file \"/tmp/hello\")))
                                      (display #$%greeting port) ; margin, inside
                                      (display #$@(list \"a\" \"b\") port)
                                      #+(file-append coreutils \"/bin/true\")
                                      #+@(list #\\( #\\) \"x)y;z\")
                                      #| a block comment ) |#
                                      #;(ignored datum)
                                      (close-port port))
                                    #t))
                         (stop #~(const #f))))))

(operating-system
  (host-name \"gexp-host\")
  (timezone \"Etc/UTC\")
  ;; Bootloader comment
  (bootloader (bootloader-configuration
               (bootloader grub-efi-bootloader)
               (targets '(\"/boot/efi\"))))
  (file-systems (cons (file-system
                        (device (file-system-label \"root\"))
                        (mount-point \"/\")
                        (type \"ext4\"))
                      %base-file-systems))
  (users (cons (user-account
                 (name \"alice\")
                 (group \"users\")
                 (supplementary-groups '(\"wheel\")))
               %base-user-accounts))
  (packages (cons* (specification->package \"git\") ; version control
                   %base-packages))
  (services (append (list %hello-service
                          (service dhcp-client-service-type))
                    %base-services)))
")

(define customize-fixture
  (file-text (string-append repository-root "/postinstall/tests/test-config.scm")))

(define fixtures
  (filter cdr
          `(("august" . ,august-config)
            ("framework" . ,framework-fixture)
            ("framework-dual" . ,framework-dual-fixture)
            ("cloudzy" . ,cloudzy-fixture)
            ("raspberry-pi" . ,raspberry-pi-fixture)
            ("gexp" . ,gexp-fixture)
            ("customize" . ,customize-fixture))))

;;; Every editing subcommand in the helper's usage, with its arguments after
;;; CONFIG-FILE.
(define commands
  '(("add-service" "(gnu services ssh)" "(service openssh-service-type)")
    ("add-gips-service")
    ("switch-to-desktop")
    ("set-host-name" "splice-host")
    ("set-timezone" "Europe/Paris")
    ("set-login-shell" "user" "zsh")
    ("add-packages" "(specification->package \"emacs\")")
    ("add-firmware" "(gnu packages linux)" "linux-firmware")))

;;; ---------------------------------------------------------------------------
;;; The checks, as functions of the helper, so the negative controls can run
;;; them against broken copies
;;; ---------------------------------------------------------------------------

(define (headline-results helper command args field env)
  "COMMAND on the August config: ((LABEL OK? DETAIL) ...)."
  (let* ((run (edit helper august-config command args #:env env))
         (lines (changed-lines august-config (ref run 'text))))
    (match lines
      ((removed . added)
       (list (list "exits 0" (eqv? (ref run 'exit) 0) (ref run 'output))
             (list "diff is exactly one changed line"
                   (and (= 1 (length removed)) (= 1 (length added)))
                   (format #f "~a removed, ~a added" (length removed) (length added)))
             (list (string-append "the changed line is the " field " field")
                   (and (= 1 (length added))
                        (string-contains (car added) (string-append "(" field " ")))
                   (format #f "~s" added))
             (list "level nested" (equal? (ref run 'level) "nested")
                   (format #f "level ~s, reason ~s" (ref run 'level) (ref run 'reason))))))))

(define (command-results helper label text command)
  "COMMAND on TEXT, against the full re-print: ((LABEL OK? DETAIL) ...) and
   the run itself, as (RESULTS . RUN)."
  (let* ((name (car command))
         (args (cdr command))
         (run (edit helper text name args))
         (oracle (edit helper-file text name args #:env full-seam))
         (wrote? (and (eqv? (ref run 'exit) 0)
                      (not (string=? (ref run 'text) text))))
         (results
          (append
           (list (list "exits as the full re-print does"
                       (equal? (ref run 'exit) (ref oracle 'exit))
                       (format #f "~a vs ~a: ~a" (ref run 'exit) (ref oracle 'exit)
                               (ref run 'output))))
           (if (not (eqv? (ref run 'exit) 0))
               (list (list "a refusal leaves the file as it was"
                           (string=? (ref run 'text) text) ""))
               (let ((back (items-of (ref run 'text)))
                     (want (items-of (ref oracle 'text))))
                 (list
                  (list "reads back equal to the full re-print"
                        (and back want (equal? back want))
                        (if back "the forms differ" "the written file does not read"))
                  (match (unchanged-items-identical text (ref run 'text))
                    ((ok? forms detail)
                     (list (format #f "every unchanged top-level item byte-identical (~a forms)"
                                   forms)
                           ok? detail))))))
           (if wrote?
               (let ((again (edit helper #f name args
                                  #:path (let ((p (fixture-file (ref run 'text)))) p))))
                 (list (list "a second run leaves the output byte-identical"
                             (string=? (ref again 'text) (ref run 'text))
                             (format #f "level ~s" (ref again 'level)))))
               '()))))
    (cons results (cons run oracle))))

(define (record prefix results)
  (for-each (match-lambda
              ((label ok? detail)
               (check (string-append prefix ": " label) ok? detail)))
            results))

(define (all-ok? results) (every cadr results))

;;; ---------------------------------------------------------------------------
;;; 1. The headline case
;;; ---------------------------------------------------------------------------

(section "1. headline: one field on the August config changes one line")

(if (not august-config)
    (fail "August config: git show 1d87e87:oracle/image/oracle-image.scm"
          "not a checkout with that commit")
    (begin
      (record "set-host-name"
              (headline-results helper-file "set-host-name" '("splice-host") "host-name" '()))
      (record "set-timezone"
              (headline-results helper-file "set-timezone" '("Europe/Paris") "timezone" '()))))

;;; ---------------------------------------------------------------------------
;;; The oracle is the helper before splicing
;;; ---------------------------------------------------------------------------

(section "oracle: the full seam writes what the helper before splicing wrote")

(define base-helper
  (let* ((port (open-pipe* OPEN_READ "git" "-C" repository-root "show"
                           "53da4b7:lib/guile-config-helper.scm"))
         (text (get-string-all port))
         (status (close-pipe port)))
    (and (zero? (status:exit-val status)) (not (string-null? text))
         (let ((path (new-path "base-helper.scm")))
           (write-text path text)
           path))))

(if (not (and base-helper august-config))
    (fail "git show 53da4b7:lib/guile-config-helper.scm" "not a checkout with that commit")
    (for-each
     (lambda (command)
       (let ((seam (edit helper-file august-config (car command) (cdr command)
                         #:env full-seam))
             (base (edit base-helper august-config (car command) (cdr command))))
         (check (format #f "~a on the August config: full seam = helper at 53da4b7, byte for byte"
                        (car command))
                (and (equal? (ref seam 'exit) (ref base 'exit))
                     (string=? (ref seam 'text) (ref base 'text)))
                (format #f "exit ~a vs ~a" (ref seam 'exit) (ref base 'exit)))))
     commands))

;;; ---------------------------------------------------------------------------
;;; 2 and 6. Every command, every fixture
;;; ---------------------------------------------------------------------------

(section "2 and 6. every command on every fixture: datum, locality, idempotence")

(define evidence '())

(for-each
 (match-lambda
   ((label . text)
    (for-each
     (lambda (command)
       (match (command-results helper-file label text command)
         ((results . (run . oracle))
          (record (format #f "~a ~a" label (car command)) results)
          (set! evidence
                (cons (list label (car command) (ref run 'level)
                            (diff-line-count text (ref oracle 'text))
                            (diff-line-count text (ref run 'text))
                            (ref run 'reason))
                      evidence)))))
     commands)))
 fixtures)

(format #t "\n  fixture / command / level / diff lines full -> spliced\n")
(for-each (match-lambda
            ((label command level full spliced reason)
             (format #t "  ~a ~a: ~a, ~a -> ~a~a\n" label command level full spliced
                     (if (and reason (not (string=? reason "-")))
                         (string-append " (" reason ")") ""))))
          (reverse evidence))

;;; ---------------------------------------------------------------------------
;;; 3. Insertion
;;; ---------------------------------------------------------------------------

(section "3. insertion: existing elements keep their text, the new one gets its own line")

(define insertion-fixture
  ";; Insertion fixture
(use-modules (gnu)
             (gnu services networking))

(operating-system
  (host-name \"insert\")
  (packages (append (list (specification->package \"git\") ; vcs
                          htop)
                    %base-packages))
  (services (append (list (service dhcp-client-service-type)
                          (service ntp-service-type))
                    %base-services)))
")

(define (check-insertion label run before expect-added)
  "RUN's file holds every line of BEFORE except the ones it completes, and
   exactly the EXPECT-ADDED lines are new."
  (match (changed-lines before (ref run 'text))
    ((removed . added)
     (check-equal (string-append label ": exits 0") (ref run 'exit) 0)
     (check-equal (string-append label ": level nested") (ref run 'level) "nested")
     (check-equal (string-append label ": the new lines")
                  (filter (lambda (line) (member line expect-added)) added)
                  expect-added)
     ;; A removed line is only ever an old line that gained a newline: its
     ;; text, minus the closing parentheses, is still a prefix of a line.
     (check (string-append label ": every changed old line keeps its text, element included")
            (every (lambda (line)
                     (let ((kept (string-trim-right line #\))))
                       (any (lambda (new) (string-prefix? kept new)) added)))
                   removed)
            (format #f "removed ~s, added ~s" removed added))
     (check-equal (string-append label ": one old line changed per insertion")
                  (length removed) (length expect-added))
     (check-equal (string-append label ": lines added = insertions")
                  (- (length added) (length removed)) (length expect-added)))))

(check-insertion
 "add-service"
 (edit helper-file insertion-fixture "add-service"
       '("(gnu services ssh)" "(service openssh-service-type)"))
 insertion-fixture
 '("             (gnu services ssh))"
   "                          (service openssh-service-type))"))

(check-insertion
 "add-packages"
 (edit helper-file insertion-fixture "add-packages" '("(specification->package \"emacs\")"))
 insertion-fixture
 '("                          (specification->package \"emacs\"))"))

;; A margin comment on the line the new element follows stays on that line.
(define margin-fixture
  "(use-modules (gnu)
             (gnu services networking) ; networking
             )
(operating-system
  (host-name \"margin\")
  (services (append (list (service dhcp-client-service-type)) %base-services)))
")

(let* ((run (edit helper-file margin-fixture "add-service"
                  '("(gnu services ssh)" "(service openssh-service-type)")))
       (lines (string-split (ref run 'text) #\newline)))
  (check-equal "margin comment: exits 0" (ref run 'exit) 0)
  (check "margin comment: still on the line of (gnu services networking)"
         (member "             (gnu services networking) ; networking" lines)
         (ref run 'text))
  (check "margin comment: the module goes on the next line, at its column"
         (member "             (gnu services ssh)" lines)
         (ref run 'text))
  (check "margin comment: the one-line services list gains the service on its own line"
         (member "                          (service openssh-service-type)) %base-services)))"
                 lines)
         (ref run 'text)))

;;; ---------------------------------------------------------------------------
;;; 4. The scanner
;;; ---------------------------------------------------------------------------

(section "4. scanner: spans match what reading them gives")

(define (spans-match? text node datum)
  "Does every node under NODE cover exactly the text that reads as the
   corresponding part of DATUM?"
  (define (reads-as? start end want)
    (let ((got (catch #t
                 (lambda () (call-with-input-string (substring text start end)
                              read-with-comments))
                 (lambda _ (list 'unreadable)))))
      (equal? got want)))
  (match node
    (('list start end children)
     (and (reads-as? start end datum)
          (or (not (proper-list? datum))
              (let ((elements (remove (lambda (x) (and (blank? x) (not (comment? x))))
                                      datum)))
                (and (= (length elements) (length children))
                     (every (lambda (child element) (spans-match? text child element))
                            children elements))))))
    (('comment start end)
     (and (comment? datum)
          (string=? (string-append (substring text start end) "\n")
                    (comment->string datum))))
    (('prefix start end symbol inner)
     (and (reads-as? start end datum)
          (pair? datum) (eq? (car datum) symbol)
          (spans-match? text inner (cadr datum))))
    ((kind start end) (reads-as? start end datum))))

(define tricky-tokens
  '(("a string with ) and ;" "\"x ) y ; z\"")
    ("a string with escapes" "\"a \\\" b \\\\ c\"")
    ("#\\( and #\\)" "#\\(")
    ("#\\)" "#\\)")
    ("#\\; and a named character" "#\\;")
    ("#\\space" "#\\space")
    ("a block comment before" "#| ( |# y")
    ("a nested block comment" "#| a #| ) |# b |# y")
    ("a datum comment before" "#;(skip ( me)) y")
    ("a quoted list" "'(a \"b)\" c)")
    ("quasiquote with unquote" "`(a ,b ,@c)")
    ("#~ with #$ and nested lists" "#~(begin (f #$x (g #$@(list 1 (h)))))")
    ("#+ and #+@" "(list #+a #+@(b))")
    ("a vector" "#(1 (2) \")\")")
    ("a bytevector" "#vu8(1 2 3)")
    ("a bracketed list" "[a (b) c]")
    ("a keyword and a boolean" "#:key")
    ("a dotted pair" "(a . b)")))

(for-each
 (match-lambda
   ((label token)
    (let* ((text (string-append "(form " token "\n  ;; trailing comment\n  last)"))
           (datum (call-with-input-string text read-with-comments))
           (node (catch 'splice-failure
                   (lambda () (scan-datum text 0 (string-length text)))
                   (lambda (key message) message))))
      (check (string-append "scanner: " label)
             (and (pair? node)
                  (= (caddr node) (string-length text))
                  (spans-match? text node datum))
             (format #f "~s -> ~s" text node)))))
 tricky-tokens)

(define tricky-form
  "(define (f)
  ;; own-line comment
  (g \"a ) string ; with \\\" escapes\" #\\( #\\) #\\; ; margin
     #| block ( |# #;(datum comment) [bracketed (list)] #(1 2 3)
     'q `(qq ,u ,@v) #~(gexp #$x #$@(list 1) #+y #+@(list z) (nested (deeper)))

     (a . b) #:key #t 1.5))")

(let* ((datum (call-with-input-string tricky-form read-with-comments))
       (node (scan-datum tricky-form 0 (string-length tricky-form))))
  (check "scanner: every token at once, nested, with comments and a blank line"
         (spans-match? tricky-form node datum)))

(for-each
 (match-lambda
   ((label . text)
    (let ((parsed (items+ranges text)))
      (check (string-append "scanner: every code form of the " label " fixture")
             (and parsed
                  (every (lambda (item range)
                           (or (blank? item)
                               (let* ((start (skip-atmosphere text (car range) (cdr range)))
                                      (node (scan-datum text start (cdr range))))
                                 (and (= (caddr node) (cdr range))
                                      (spans-match? text node item)))))
                         (car parsed) (cdr parsed)))))))
 fixtures)

;; An unterminated form is a splice-failure, not a guess.
(check "scanner: an unterminated list is refused"
       (eq? 'refused (catch 'splice-failure
                       (lambda () (scan-datum "(a (b c)" 0 8))
                       (lambda _ 'refused))))

;; Inconsistent spans: the ranges read-config kept, each shifted one
;; character.  The edit must not be written from them.
(when august-config
  (match (items+ranges august-config)
    ((items . ranges)
     (let* ((shifted (map (lambda (r) (cons (+ 1 (car r)) (min (string-length august-config)
                                                               (+ 1 (cdr r)))))
                          ranges))
            (new (config-set-host-name items "inconsistent")))
       (call-with-values
           (lambda () (config-text-for new (make-config-source august-config items shifted)))
         (lambda (text level reason)
           (check "inconsistent spans: falls back to top or full"
                  (memq level '(top full)) (format #f "level ~a" level))
           (check "inconsistent spans: the text reads back as the new forms"
                  (equal? (items-of text) new))))))))

;;; ---------------------------------------------------------------------------
;;; 5. Fallback through the test seam
;;; ---------------------------------------------------------------------------

(section "5. fallback: nested falls to top, top falls to full")

(when august-config
  (let ((oracle (edit helper-file august-config "set-host-name" '("splice-host")
                      #:env full-seam))
        (top (edit helper-file august-config "set-host-name" '("splice-host")
                   #:env '("GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM=nested-span")))
        (full (edit helper-file august-config "set-host-name" '("splice-host")
                    #:env '("GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM=nested-span,top-span"))))
    (check-equal "nested made to fail: level top" (ref top 'level) "top")
    (check "nested made to fail: the reason names the nested read-back"
           (and (ref top 'reason) (string-contains (ref top 'reason) "nested:"))
           (ref top 'reason))
    (check "nested made to fail: datum-equal to the full re-print"
           (equal? (items-of (ref top 'text)) (items-of (ref oracle 'text))))
    (check "nested made to fail: unchanged top-level items byte-identical"
           (car (unchanged-items-identical august-config (ref top 'text))))
    (check-equal "nested and top made to fail: level full" (ref full 'level) "full")
    (check "nested and top made to fail: the reason names both levels"
           (and (ref full 'reason) (string-contains (ref full 'reason) "nested:")
                (string-contains (ref full 'reason) "top:"))
           (ref full 'reason))
    (check "nested and top made to fail: byte-identical to the full re-print"
           (string=? (ref full 'text) (ref oracle 'text)))))

;; A no-op writes the original bytes back.
(let* ((text ";; keep   this   spacing\n(use-modules (gnu))\n(operating-system (host-name \"same\")   (services %base-services))\n")
       (run (edit helper-file text "add-service" '("(gnu)" "(service xyz)"))))
  (check-equal "an edit that changes something: exits 0" (ref run 'exit) 0)
  (let ((again (edit helper-file #f "add-service" '("(gnu)" "(service xyz)")
                     #:path (fixture-file (ref run 'text)))))
    (check-equal "add-service already present: level unchanged" (ref again 'level) "unchanged")
    (check "add-service already present: the bytes are kept"
           (string=? (ref again 'text) (ref run 'text)))))

;; The report variable changes nothing that is written or printed.
(when august-config
  (let* ((path (fixture-file august-config))
         (plain (run-helper helper-file '() (list "set-host-name" path "splice-host")))
         (plain-text (file-text path))
         (reported (edit helper-file august-config "set-host-name" '("splice-host"))))
    (check "the report variable changes neither the file nor the output"
           (and (string=? plain-text (ref reported 'text))
                (string=? (cdr plain) (ref reported 'output))))))

;;; ---------------------------------------------------------------------------
;;; 7. Vendored mode
;;; ---------------------------------------------------------------------------

(section "7. vendored mode: the headline case with lib/vendor")

(when august-config
  (let ((vendored (list (string-append "GUIX_PLATFORM_VENDORED_GUIX="
                                       repository-root "/lib/vendor"))))
    (record "vendored set-host-name"
            (headline-results helper-file "set-host-name" '("splice-host") "host-name"
                              vendored))
    (record "vendored set-timezone"
            (headline-results helper-file "set-timezone" '("Europe/Paris") "timezone"
                              vendored))))

;;; ---------------------------------------------------------------------------
;;; 8. Negative controls: broken copies of the helper are caught
;;; ---------------------------------------------------------------------------

(section "8. negative controls")

(define (mutant name replacements)
  "A copy of the helper with each (OLD . NEW) of REPLACEMENTS applied once,
   or #f when an OLD is not found (the control could not be built)."
  (let loop ((text (file-text helper-file)) (replacements replacements))
    (match replacements
      (()
       (let ((path (new-path name)))
         (write-text path text)
         path))
      (((old . new) . rest)
       (let ((at (string-contains text old)))
         (and at
              (loop (string-append (substring text 0 at) new
                                   (substring text (+ at (string-length old))))
                    rest)))))))

(define no-check-off-by-one
  (mutant "helper-unverified-off-by-one.scm"
          '(("((equal? (read-back outcome) exprs)" . "(#t")
            ("(list (list (node-start node) (node-end node)"
             . "(list (list (node-start node) (+ 1 (node-end node))"))))

(define off-by-one-only
  (mutant "helper-off-by-one.scm"
          '(("(list (list (node-start node) (node-end node)"
             . "(list (list (node-start node) (+ 1 (node-end node))"))))

(define always-full
  (mutant "helper-always-full.scm"
          '(("(config-text-for exprs (hash-ref %config-sources config-file))"
             . "(config-text-for exprs #f)"))))

(check "negative controls: the three broken copies were built"
       (and no-check-off-by-one off-by-one-only always-full))

(define (failing-labels results)
  (filter-map (match-lambda ((label ok? _) (and (not ok?) label))) results))

(when (and august-config no-check-off-by-one off-by-one-only always-full)
  ;; Unverified, off by one: check 2's read-back comparison catches it.
  (match (command-results no-check-off-by-one "august" august-config
                          '("set-host-name" "splice-host"))
    ((results . _)
     (check "unverified off-by-one splicer: caught by \"reads back equal to the full re-print\""
            (member "reads back equal to the full re-print" (failing-labels results))
            (format #f "failing: ~s" (failing-labels results)))))
  ;; The same span error with the read-back check in place is never written.
  (match (command-results off-by-one-only "august" august-config
                          '("set-host-name" "splice-host"))
    ((results . (run . _))
     (check "off-by-one splicer with the read-back check: every check 2 result passes"
            (all-ok? results) (format #f "failing: ~s" (failing-labels results)))
     (check "off-by-one splicer with the read-back check: it fell back from nested"
            (not (equal? (ref run 'level) "nested")) (ref run 'level))))
  ;; Always a full re-print: check 1 and check 2's locality catch it.
  (let ((headline (headline-results always-full "set-host-name" '("splice-host")
                                    "host-name" '())))
    (check "always-full writer: caught by check 1 \"diff is exactly one changed line\""
           (member "diff is exactly one changed line" (failing-labels headline))
           (format #f "failing: ~s" (failing-labels headline))))
  (match (command-results always-full "august" august-config
                          '("set-host-name" "splice-host"))
    ((results . _)
     (check "always-full writer: caught by check 2's locality check"
            (any (lambda (label) (string-prefix? "every unchanged top-level item" label))
                 (failing-labels results))
            (format #f "failing: ~s" (failing-labels results))))))

;;; ---------------------------------------------------------------------------
;;; Cleanup and summary
;;; ---------------------------------------------------------------------------

(for-each (lambda (name)
            (unless (member name '("." ".."))
              (delete-file (string-append work-dir "/" name))))
          (let ((dir (opendir work-dir)))
            (let loop ((names '()))
              (let ((entry (readdir dir)))
                (if (eof-object? entry)
                    (begin (closedir dir) names)
                    (loop (cons entry names)))))))
(rmdir work-dir)

(newline)
(format #t "~a checks, ~a failed\n" checks failures)
(exit (if (zero? failures) 0 1))
