#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; Raspberry Pi 4 Customization Tool
;;; Optimized for Raspberry Pi 4 (aarch64)
;;;
;;; Installed layout and how INSTALL_ROOT is found: postinstall/LAYOUT.md
;;; Purpose and design notes: raspberry-pi/postinstall/customize_purpose.txt

;;; --- Bootstrap: find and load postinstall/lib.scm -------------------------
;;; Identical in every customize.scm.  Same order as resolve-install-root in
;;; lib.scm, which cannot be called before lib.scm is loaded.
(define %menu-lib
  (string-append
   (or (getenv "INSTALL_ROOT")
       (let up ((dir (dirname (current-filename))))
         (cond ((file-exists? (string-append dir "/postinstall/lib.scm")) dir)
               ((string=? dir "/") #f)
               (else (up (dirname dir)))))
       (string-append (getenv "HOME") "/guix-customize"))
   "/postinstall/lib.scm"))
(unless (file-exists? %menu-lib)
  (format #t "[ERROR] postinstall/lib.scm not found at ~a\n" %menu-lib)
  (display "Run lib/bootstrap-postinstall.scm first, or set INSTALL_ROOT.\n")
  (exit 1))
(load %menu-lib)
;;; --- End bootstrap ---------------------------------------------------------

(define install-root (resolve-install-root (current-filename)))

;;; Configuration (CONFIG_FILE overrides /etc/config.scm, as for the recipes)
(define config-file (or (getenv "CONFIG_FILE") "/etc/config.scm"))
(define backup-dir (string-append (getenv "HOME") "/.config/guix-customize/backups"))

;;; ============================================================================
;;; Platform-specific actions (ported from the bash raspberry-pi customize)
;;;
;;; The Pi keeps its own SSH, desktop and packages procedures: their checks,
;;; prompts, messages and package list are the Pi bash menu's.  The config
;;; edits themselves go through guile-config-helper (guile-add-service,
;;; guile-switch-to-desktop and the add-packages command), as the shared
;;; lib.scm procedures do, so imports land inside the use-modules form and
;;; nothing is added twice.  The edits used to be the bash menu's own sed
;;; commands, kept for byte-identical output; that property was given up
;;; when the sed editor was removed.  See customize_purpose.txt.
;;; ============================================================================

(define (config-has? config-file text)
  "grep -q TEXT CONFIG_FILE, for a fixed TEXT without newlines."
  (and (string-contains (read-config config-file) text) #t))

(define (config-line-matches? config-file pattern)
  "grep -q PATTERN CONFIG_FILE for a regular expression: line by line, so
   `.' never crosses a newline, as in grep."
  (let ((rx (make-regexp pattern)))
    (any (lambda (line) (regexp-exec rx line))
         (string-split (read-config config-file) #\newline))))

(define* (pi-add-ssh config-file backup-dir #:optional (install-root #f))
  "Port of the Pi's add_ssh: add openssh-service-type (and its module)."
  (msg "Adding SSH Service")
  (if (config-has? config-file "openssh-service-type")
      (begin
        (warn "SSH service already configured")
        #t)
      (begin
        (backup-config config-file backup-dir)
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
              #f)))))

(define %pi-desktops
  ;; choice -> (name . service type), as in the bash case statement
  '(("1" . ("gnome" . "gnome-desktop-service-type"))
    ("2" . ("xfce" . "xfce-desktop-service-type"))
    ("3" . ("mate" . "mate-desktop-service-type"))
    ("4" . ("lxqt" . "lxqt-desktop-service-type"))))

(define (pi-desktop-for-choice choice)
  "(name . service-type) for CHOICE \"1\"-\"4\", 'cancel for \"0\", 'invalid
   otherwise."
  (cond ((assoc choice %pi-desktops) => cdr)
        ((string=? choice "0") 'cancel)
        (else 'invalid)))

(define* (pi-insert-desktop-service config-file service-type
                                    #:optional (install-root #f))
  "Add (service SERVICE-TYPE) and import (gnu services desktop).  The helper
   handles every services shape the bash's three sed branches did (a bare
   %desktop-services or %base-services, or an append list).  Returns #t on
   success, #f on failure."
  (guile-add-service config-file
                     "(gnu services desktop)"
                     (format #f "(service ~a)" service-type)
                     install-root))

(define* (pi-add-desktop config-file backup-dir #:optional (install-root #f))
  "Port of the Pi's add_desktop and its picker (1-4, 0 to cancel).
   Reads the choice from (menu-input-port).  Returns #t when a desktop was
   added or was already present, #f when cancelled, invalid or failed."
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
  (let* ((answer (read-line (menu-input-port)))
         (choice (if (eof-object? answer) "0" (string-trim-both answer)))
         (picked (pi-desktop-for-choice choice)))
    (cond
     ((eq? picked 'cancel)
      (info "Cancelled")
      #f)
     ((eq? picked 'invalid)
      (err "Invalid choice")
      #f)
     ((config-has? config-file "desktop-service-type")
      (warn "Desktop environment already configured")
      #t)
     (else
      (let ((desktop (car picked))
            (service-type (cdr picked)))
        (backup-config config-file backup-dir)

        ;; Desktop environments require %desktop-services for proper display
        ;; manager support.  The helper's switch also imports
        ;; (gnu services desktop) and drops the services %desktop-services
        ;; already provides.
        (let ((switch-ok
               (or (not (and (config-has? config-file "%base-services")
                             (not (config-has? config-file "%desktop-services"))))
                   (begin
                     (info "Switching from %base-services to %desktop-services for desktop support...")
                     (and (guile-switch-to-desktop config-file install-root)
                          (begin
                            (info "[OK] Switched to %desktop-services")
                            (info "  Note: %desktop-services includes NetworkManager and wpa-supplicant")
                            (info "        so the switch removed the explicit NetworkManager/wpa-supplicant entries")
                            #t))))))
          (cond
           ((not switch-ok)
            (err "Could not switch to %desktop-services")
            (err "Change %base-services to %desktop-services manually in /etc/config.scm")
            #f)
           ((not (pi-insert-desktop-service config-file service-type install-root))
            (err "Failed to add desktop service")
            (err (format #f "Please add ~a manually to /etc/config.scm" desktop))
            #f)
           (else
            (info (format #f "[OK] ~a desktop added" desktop))
            (newline)

            ;; Warn about NetworkManager if %desktop-services is used
            (when (and (config-has? config-file "%desktop-services")
                       (or (config-has? config-file "network-manager-service-type")
                           (config-has? config-file "wpa-supplicant-service-type")))
              (warn "Note: %desktop-services already includes NetworkManager and wpa-supplicant")
              (warn "      You may have duplicate entries - remove explicit NetworkManager/wpa-supplicant")
              (warn "      to avoid 'service provided more than once' errors"))

            (newline)
            (info "IMPORTANT: After running 'r' to reconfigure, you will need to:")
            (info "  1. Log out of your current session")
            (info "  2. Log back in at the graphical login screen")
            (info (format #f "  3. Select '~a' from the session menu (if multiple desktops installed)"
                          desktop))
            (newline)
            (info "The display manager will start automatically after reconfigure.")
            #t))))))))

(define %pi-package-exprs
  ;; The Pi bash list: the shared list without go.
  '((specification->package "emacs")
    (specification->package "git")
    (specification->package "vim")
    (specification->package "htop")
    (specification->package "curl")
    (specification->package "wget")))

(define* (pi-add-packages config-file backup-dir #:optional (install-root #f))
  "Port of the Pi's add_packages: emacs, git, vim, htop, curl, wget (no go,
   unlike the shared add-packages), through guile-config-helper add-packages."
  (msg "Adding Common Packages")
  (if (config-has? config-file "specification->package")
      (begin
        (warn "Custom packages already defined")
        #t)
      (begin
        (backup-config config-file backup-dir)
        (if (call-guile-helper config-file "add-packages"
                               (helper-expression-args %pi-package-exprs)
                               install-root)
            (begin
              (info "[OK] Added: emacs, git, vim, htop, curl, wget")
              #t)
            (begin
              (err "Failed to add packages")
              (err "Please add them manually to /etc/config.scm")
              #f)))))

(define (pi-wifi-warning)
  "The `w' option: the bash only printed this warning."
  (warn "WiFi firmware requires nonguix channel. See option 5 first.")
  #t)

;;; ============================================================================
;;; The menu, as data
;;; ============================================================================

(define* (raspberry-pi-menu-entries #:key config-file backup-dir install-root
                                         (recipe-runner run-recipe-subprocess)
                                         (reconfigure-runner run-system-reconfigure))
  "The menu entries (key label action).  Pure: it only builds closures;
   nothing runs until run-menu calls an action."
  (define (recipe name)
    (recipe-action install-root config-file name #:runner recipe-runner))
  (list
   (menu-entry "w" "Add WiFi support (requires nonguix firmware)" pi-wifi-warning)
   (menu-entry "1" "Add SSH service (recommended for headless setup)"
               (lambda () (pi-add-ssh config-file backup-dir install-root)))
   (menu-entry "2" "Add lightweight desktop (LXDE/Xfce recommended for RPi)"
               (lambda () (pi-add-desktop config-file backup-dir install-root)))
   (menu-entry "3" "Add common packages (git, vim, emacs, etc.)"
               (lambda () (pi-add-packages config-file backup-dir install-root)))
   (menu-entry "5" "Show nonguix channel info (proprietary software)"
               (lambda () (add-nonguix-info install-root #:generate-default "N")))
   (menu-entry "s" "Install Spacemacs (Emacs distribution)" (recipe "spacemacs"))
   (menu-entry "d" "Install development tools (git, vim, python, etc.)" (recipe "development"))
   (menu-entry "f" "Install fonts (Fira Code, JetBrains Mono, etc.)" (recipe "fonts"))
   (menu-entry "r" "Apply changes (reconfigure system)"
               (lambda () (reconfigure config-file #:runner reconfigure-runner)))
   (menu-entry "e" "Edit config manually" (lambda () (edit-config config-file)))
   (menu-entry "v" "View current config" (lambda () (view-config config-file)))
   (menu-entry "q" "Quit" menu-quit)))

(define raspberry-pi-sections
  '(("Network (Important!):" "w")
    ("Desktop Environment:" "2")
    ("Essential Services:" "1" "3")
    ("Advanced:" "5")
    ("Shared Recipes:" "s" "d" "f")
    ("Actions:" "r" "e" "v" "q")))

(define (main)
  (setenv "INSTALL_ROOT" install-root)
  ;; Check if running as root
  (when (zero? (geteuid))
    (err "Do not run this script as root")
    (info "Run as normal user (will prompt for sudo when needed)")
    (exit 1))
  ;; Check if config exists
  (unless (file-exists? config-file)
    (err (format #f "Config file not found: ~a" config-file))
    (info "Are you running this on an installed Guix system?")
    (exit 1))
  (run-menu (raspberry-pi-menu-entries #:config-file config-file
                                       #:backup-dir backup-dir
                                       #:install-root install-root)
            #:render (make-menu-renderer
                      #:title "Raspberry Pi 4 Customization Tool"
                      #:platform-line "Platform: Raspberry Pi 4 (aarch64)"
                      #:config-file config-file
                      #:sections raspberry-pi-sections
                      #:footer '("Tip: Ethernet works out of the box. Use 'w' for WiFi firmware."
                                 "Tip: For better performance, use Xfce instead of GNOME")))
  (exit 0))

;;; Run only when executed, not when loaded (tests load this file).
(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main))
