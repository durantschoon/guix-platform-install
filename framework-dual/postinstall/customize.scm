#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; Framework 13 Laptop Customization Tool
;;; Optimized for Framework 13 dual-boot with Pop!_OS
;;;
;;; Installed layout and how INSTALL_ROOT is found: postinstall/LAYOUT.md
;;; Purpose and design notes: framework-dual/postinstall/customize_purpose.txt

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
;;; Platform-specific actions (ported from the bash customize)
;;; ============================================================================

(define* (add-networkmanager config-file backup-dir #:optional (install-root #f))
  "Add NetworkManager (and wpa-supplicant, which provides the wireless daemon
   it needs) unless already configured or provided by %desktop-services."
  (msg "Adding NetworkManager Service")
  (let ((content (read-config config-file)))
    (cond
     ;; Check if NetworkManager is already explicitly configured
     ((string-contains content "network-manager-service-type")
      (warn "NetworkManager already configured")
      #t)
     ;; Check if %desktop-services is being used (which includes NetworkManager)
     ((string-contains content "%desktop-services")
      (warn "NetworkManager is already included in %desktop-services")
      (info "No need to add it explicitly - it will be available after reconfigure")
      #t)
     (else
      ;; Also check if wpa-supplicant is already there (might be added separately)
      (let ((has-wpa (string-contains content "wpa-supplicant-service-type")))
        (backup-config config-file backup-dir)
        (cond
         ;; Add wpa-supplicant first if not already present
         ((and (not has-wpa)
               (not (guile-add-service config-file
                                       "(gnu services networking)"
                                       "(service wpa-supplicant-service-type)"
                                       install-root)))
          (err "Failed to add wpa-supplicant service")
          (err "Please add services manually to /etc/config.scm")
          #f)
         ((guile-add-service config-file
                             "(gnu services networking)"
                             "(service network-manager-service-type)"
                             install-root)
          (info (if has-wpa
                    "[OK] NetworkManager service added (wpa-supplicant was already configured)"
                    "[OK] NetworkManager and wpa-supplicant services added"))
          (info "After reconfigure, use: nmcli device wifi list")
          (info "                   and: nmcli device wifi connect SSID --ask")
          #t)
         (else
          (err "Failed to add NetworkManager service")
          (err "Please add services manually to /etc/config.scm")
          #f)))))))

(define* (add-framework-hardware config-file backup-dir #:optional (install-root #f))
  "Add linux-firmware (WiFi/Bluetooth) to the operating-system, through
   guile-config-helper add-firmware: (gnu packages linux) is imported inside
   the use-modules form, and linux-firmware goes into the one firmware field
   (set to (list linux-firmware) when the config has none)."
  (msg "Adding Framework 13 Hardware Support")
  (let ((content (read-config config-file)))
    (if (string-contains content "linux-firmware")
        (begin
          (warn "Hardware firmware already configured")
          #t)
        (begin
          (backup-config config-file backup-dir)
          (if (call-guile-helper config-file "add-firmware"
                                 (list (format #f "~s" "(gnu packages linux)")
                                       (format #f "~s" "linux-firmware"))
                                 install-root)
              (begin
                (info "[OK] Added WiFi/Bluetooth firmware (linux-firmware)")
                (info "Note: For best results, also add nonguix channel for proprietary firmware")
                #t)
              (begin
                (err "Failed to add linux-firmware")
                (err "Please add (firmware (list linux-firmware)) manually to /etc/config.scm")
                #f))))))

;;; ============================================================================
;;; The menu, as data
;;; ============================================================================

(define* (framework-dual-menu-entries #:key config-file backup-dir install-root
                                      (recipe-runner run-recipe-subprocess)
                                      (reconfigure-runner run-system-reconfigure))
  "The menu entries (key label action), in the bash case order.  Pure: it
   only builds closures; nothing runs until run-menu calls an action."
  (define (recipe name)
    (recipe-action install-root config-file name #:runner recipe-runner))
  (list
   (menu-entry "0" "Add NetworkManager service (required for WiFi connectivity)"
               (lambda () (add-networkmanager config-file backup-dir install-root)))
   (menu-entry "1" "Add SSH service (optional for laptop)"
               (lambda () (add-ssh config-file backup-dir install-root)))
   (menu-entry "2" "Add desktop environment (GNOME/Xfce/MATE/LXQt)"
               (lambda () (add-desktop config-file backup-dir install-root)))
   (menu-entry "3" "Add common packages (git, vim, emacs, go, etc.)"
               (lambda () (add-packages config-file backup-dir install-root)))
   (menu-entry "4" "Add Framework 13 hardware support (WiFi/BT firmware)"
               (lambda () (add-framework-hardware config-file backup-dir install-root)))
   (menu-entry "5" "Show nonguix channel info (proprietary software)"
               (lambda () (add-nonguix-info install-root)))
   (menu-entry "6" "Configure console font (for high-DPI displays)"
               (lambda () (add-console-font config-file backup-dir install-root)))
   (menu-entry "s" "Install Spacemacs (Emacs distribution)" (recipe "spacemacs"))
   (menu-entry "d" "Install development tools (git, vim, python, etc.)" (recipe "development"))
   (menu-entry "f" "Install fonts (Fira Code, JetBrains Mono, etc.)" (recipe "fonts"))
   (menu-entry "r" "Apply changes (reconfigure system)"
               (lambda () (reconfigure config-file #:runner reconfigure-runner)))
   (menu-entry "e" "Edit config manually" (lambda () (edit-config config-file)))
   (menu-entry "v" "View current config" (lambda () (view-config config-file)))
   (menu-entry "q" "Quit" menu-quit)))

(define framework-dual-sections
  '(("CRITICAL FOR WIFI (do these first):" "0" "4")
    ("Desktop Environment:" "2")
    ("Essential Services:" "1" "3" "6")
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
  (run-menu (framework-dual-menu-entries #:config-file config-file
                                         #:backup-dir backup-dir
                                         #:install-root install-root)
            #:render (make-menu-renderer
                      #:title "Framework 13 Laptop Customization Tool"
                      #:platform-line "Platform: Framework 13 (Dual-boot with Pop!_OS)"
                      #:config-file config-file
                      #:sections framework-dual-sections
                      #:footer '("Tip: Run option 0 and 4, then 'r' to reconfigure and get WiFi working")))
  (exit 0))

;;; Run only when executed, not when loaded (tests load this file).
(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main))
