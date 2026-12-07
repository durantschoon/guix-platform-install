#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; VPS Server Customization Tool
;;; Optimized for headless VPS/server environments (Cloudzy, DigitalOcean, AWS, etc.)
;;;
;;; Installed layout and how INSTALL_ROOT is found: postinstall/LAYOUT.md
;;; Purpose and design notes: cloudzy/postinstall/customize_purpose.txt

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
;;; The menu, as data
;;; ============================================================================

(define* (cloudzy-menu-entries #:key config-file backup-dir install-root
                               (recipe-runner run-recipe-subprocess)
                               (reconfigure-runner run-system-reconfigure))
  "The menu entries (key label action).  Pure: it only builds closures."
  (define (recipe name)
    (recipe-action install-root config-file name #:runner recipe-runner))
  (list
   ;; Bootstrapping the user's own configuration repository.  Listed
   ;; first in the menu because it is what someone wants immediately
   ;; after an install finishes, and because everything else here is
   ;; a fallback for a user who has not written a contract yet.
   ;; See docs/PERSONAL_CONFIG_CONTRACT.md.
   (menu-entry "p" "Load my personal config (git + clone + apply)" (recipe "personal-config"))
   (menu-entry "1" "Add SSH service (required for remote access)"
               (lambda () (add-ssh config-file backup-dir install-root)))
   (menu-entry "3" "Add common packages (git, vim, emacs, go, etc.)"
               (lambda () (add-packages config-file backup-dir)))
   (menu-entry "5" "Show nonguix channel info (proprietary software)"
               (lambda () (add-nonguix-info install-root)))
   (menu-entry "s" "Install Spacemacs (Emacs distribution)" (recipe "spacemacs"))
   (menu-entry "d" "Install development tools (git, vim, python, etc.)" (recipe "development"))
   (menu-entry "f" "Install fonts (Fira Code, JetBrains Mono, etc.)" (recipe "fonts"))
   (menu-entry "r" "Apply changes (reconfigure system)"
               (lambda () (reconfigure config-file #:runner reconfigure-runner)))
   (menu-entry "e" "Edit config manually" (lambda () (edit-config config-file)))
   (menu-entry "v" "View current config" (lambda () (view-config config-file)))
   (menu-entry "q" "Quit" menu-quit)))

(define cloudzy-sections
  '(("First Step:" "p")
    ("Essential Services:" "1" "3")
    ("Server Features:" "5")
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
  (run-menu (cloudzy-menu-entries #:config-file config-file
                                  #:backup-dir backup-dir
                                  #:install-root install-root)
            ;; The previous cloudzy menu matched letters case-insensitively.
            #:case-insensitive? #t
            #:render (make-menu-renderer
                      #:title "VPS Server Customization Tool"
                      #:platform-line "Platform: Cloudzy / VPS / Cloud Server"
                      #:config-file config-file
                      #:sections cloudzy-sections
                      #:footer '("Note: This is a VPS-focused tool. Desktop/hardware features removed."
                                 "      For Framework 13 laptop, use framework-dual/postinstall/customize.scm")))
  (exit 0))

;;; Run only when executed, not when loaded (tests load this file).
(when (equal? (false-if-exception (canonicalize-path (car (command-line))))
              (current-filename))
  (main))
