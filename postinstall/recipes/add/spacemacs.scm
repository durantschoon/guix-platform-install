#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; Shared recipe: Install and configure Spacemacs
;;; Can be called from any platform's customize tool

(use-modules (ice-9 binary-ports)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 format)
             (ice-9 match)
             (ice-9 regex)
             (rnrs bytevectors)
             (srfi srfi-1))

;;; Configuration
(define config-file
  (or (getenv "CONFIG_FILE") "/etc/config.scm"))

;;; Output helpers
(define (info msg)
  (format #t "  ~a~%" msg))

(define (warn msg)
  (format #t "~%\x1b[1;33m[warn]\x1b[0m ~a~%" msg))

(define (success msg)
  (format #t "~%\x1b[1;32m[[OK]]\x1b[0m ~a~%" msg))

;;; Helper procedures
(define (read-user-input prompt)
  "Read a line of input from /dev/tty with a prompt"
  (display prompt)
  (force-output)
  (call-with-input-file "/dev/tty"
    (lambda (port)
      (let ((line (read-line port)))
        (if (eof-object? line) "" line)))))

(define (yes-or-no? prompt)
  "Ask a yes/no question, return #t for yes, #f for no"
  (let ((response (read-user-input prompt)))
    (and (> (string-length response) 0)
         (or (char=? (string-ref response 0) #\y)
             (char=? (string-ref response 0) #\Y)))))

(define (file-exists-and-directory? path)
  "Check if path exists and is a directory"
  (and (file-exists? path)
       (eq? (stat:type (stat path)) 'directory)))

(define (run-command cmd)
  "Execute a shell command, return #t on success"
  (zero? (system cmd)))

(define (backup-path path)
  "Generate backup path with timestamp"
  (let* ((timestamp (strftime "%Y%m%d-%H%M%S" (localtime (current-time)))))
    (format #f "~a.backup.~a" path timestamp)))

;;; Config manipulation helpers
(define (read-spacemacs-config text)
  (call-with-input-string text
    (lambda (port)
      (let loop ((forms '()))
        (let ((form (read port)))
          (if (eof-object? form)
              (reverse forms)
              (loop (cons form forms))))))))

(define (spacemacs-form-named? name form)
  (and (pair? form) (eq? (car form) name)))

(define (spacemacs-config-positions text form)
  "Return the string indices after FORM's head and before its closing delimiter."
  (define (index-at port offset index)
    ;; Port offsets count bytes, while substring indices count characters.
    (if (= (ftell port) offset)
        index
        (begin
          (read-char port)
          (index-at port offset (+ index 1)))))
  (let ((line (source-property form 'line))
        (column (source-property form 'column)))
    (unless (and line column)
      (error "Spacemacs: missing source position" (car form)))
    (call-with-input-string text
      (lambda (port)
        (let* ((start-index
                (let find-start ((index 0))
                  (cond
                   ((and (= (port-line port) line) (= (port-column port) column))
                    index)
                   ((eof-object? (read-char port))
                    (error "Spacemacs: cannot locate form in config" (car form)))
                   (else (find-start (+ index 1))))))
               (start (ftell port)))
          (unless (and (memv (peek-char port) '(#\( #\[))
                       (equal? (read port) form))
            (error "Spacemacs: cannot locate form in config" (car form)))
          (let* ((end (ftell port))
                 (head-end (begin
                             (seek port start SEEK_SET)
                             (read-char port)
                             (read port)
                             (ftell port))))
            (seek port start SEEK_SET)
            (let* ((head-index (index-at port head-end start-index))
                   (end-index (index-at port end head-index)))
              (cons head-index (- end-index 1)))))))))

(define (edit-spacemacs-config! transform)
  ;; Resolve symlinks so the edit replaces their target, keeping the link.
  (let* ((target (canonicalize-path config-file))
         (metadata (stat target))
         (read-bytes (lambda ()
                       (call-with-port (open-file target "rb")
                         (lambda (port)
                           (let ((bytes (get-bytevector-all port)))
                             (if (eof-object? bytes) #vu8() bytes)))))))
    (unless (and (eq? 'regular (stat:type metadata))
                 (= 1 (stat:nlink metadata)))
      (error "Spacemacs: expected a regular config file with one hard link" target))
    (let* ((original (read-bytes))
           (decoded (utf8->string original))
           ;; Guile's text ports consume a leading BOM. Track it outside
           ;; the reader so the position indices and original bytes agree.
           (bom? (and (positive? (string-length decoded))
                      (char=? (string-ref decoded 0) (integer->char #xfeff))))
           (text (if bom? (substring decoded 1) decoded))
           (edited (transform text (read-spacemacs-config text))))
      (unless (string=? text edited)
        (read-spacemacs-config edited)
        (let* ((temp-file (string-append target ".XXXXXX"))
               (out (mkstemp! temp-file)))
          (dynamic-wind
            (lambda () #t)
            (lambda ()
              (when bom? (put-bytevector out #vu8(239 187 191)))
              (put-bytevector out (string->utf8 edited))
              (close-port out)
              ;; Explicit attributes make a failed metadata copy an error.
              ;; GNU cp's mode attribute includes POSIX ACLs.
              (unless (zero? (system* "cp" "--attributes-only"
                                      "--preserve=mode,ownership,xattr"
                                      "--" target temp-file))
                (error "Spacemacs: cannot preserve config metadata" target))
              (let ((copied (stat temp-file)))
                (unless (and (= (stat:uid metadata) (stat:uid copied))
                             (= (stat:gid metadata) (stat:gid copied))
                             (= (stat:perms metadata) (stat:perms copied)))
                  (error "Spacemacs: cannot preserve config owner or mode" target)))
              (let ((current (stat target)))
                (unless (and (= (stat:dev metadata) (stat:dev current))
                             (= (stat:ino metadata) (stat:ino current))
                             (= 1 (stat:nlink current))
                             (= (stat:ctime metadata) (stat:ctime current))
                             (= (stat:ctimensec metadata) (stat:ctimensec current))
                             (equal? original (read-bytes)))
                  (error "Spacemacs: config changed during edit" target)))
              (rename-file temp-file target))
            (lambda ()
              (unless (port-closed? out) (close-port out))
              (when (file-exists? temp-file) (delete-file temp-file)))))))))

(define (spacemacs-imports-transform text forms)
  "Return TEXT with missing Emacs and Git imports added to its use-modules form.
FORMS must be the forms read from TEXT itself."
     (let* ((import? (lambda (form) (spacemacs-form-named? 'use-modules form)))
            (before-system
             (take-while (lambda (form)
                           (not (spacemacs-form-named? 'operating-system form)))
                         forms))
            (imports (filter import? before-system)))
       (when (any import? (drop forms (length before-system)))
         (error "Spacemacs: expected module imports before operating-system"))
       (unless (and (pair? imports) (every list? imports))
         (error "Spacemacs: expected a top-level use-modules form"))
       (let* ((specs (append-map cdr imports))
              (missing
               (remove
                (lambda (name)
                  (cond
                   ((member name specs) #t)
                   ((any (lambda (spec)
                           (and (pair? spec) (equal? (car spec) name)))
                         specs)
                    (error "Spacemacs: unsupported options on module import" name))
                   (else #f)))
                '((gnu packages emacs) (gnu packages version-control)))))
         (if (null? missing)
             text
             (let ((close (cdr (spacemacs-config-positions text (car imports)))))
               (string-append (substring text 0 close)
                              (apply string-append
                                     (map (lambda (module) (format #f " ~s" module))
                                          missing))
                              (substring text close)))))))

(define (add-emacs-modules-to-config!)
  "Add missing Emacs and Git imports to an existing top-level use-modules form."
  (edit-spacemacs-config! spacemacs-imports-transform))

(define (spacemacs-packages-transform text forms)
  "Return TEXT with missing Emacs and Git packages added to its packages field.
FORMS must be the forms read from TEXT itself."
     (let* ((systems (filter (lambda (form) (spacemacs-form-named? 'operating-system form))
                             forms))
            (fields (match systems
                      ((('operating-system fields ...)) fields)
                      (_ #f))))
       (unless fields
         (error "Spacemacs: expected one top-level operating-system form"))
       (match (filter (lambda (field) (spacemacs-form-named? 'packages field))
                      fields)
         (((and field ('packages '%base-packages)))
          (let* ((positions (spacemacs-config-positions text field))
                 (head (car positions))
                 (close (cdr positions)))
            (string-append (substring text 0 head)
                           " (append (list emacs git)"
                           (substring text head close)
                           ")" (substring text close))))
         ((('packages ('append (and first ('list _ ...)) rest ...)))
          (let* ((items (append-map (match-lambda (('list items ...) items) (_ '()))
                                    (cons first rest)))
                 (missing
                  (remove (lambda (package)
                            (or (memq package items)
                                (member `(specification->package ,(symbol->string package))
                                        items)))
                          '(emacs git))))
            (if (null? missing)
                text
                (let ((close (cdr (spacemacs-config-positions text first))))
                  (string-append (substring text 0 close)
                                 (apply string-append
                                        (map (lambda (package) (format #f " ~a" package))
                                             missing))
                                 (substring text close))))))
         (_ (error "Spacemacs: unsupported packages field")))))

(define (add-emacs-to-packages!)
  "Add missing Emacs and Git packages to the operating-system packages field."
  (edit-spacemacs-config! spacemacs-packages-transform))

(define (ensure-emacs-in-config!)
  "Ensure config.scm has the Emacs and Git imports and packages, in one edit.
Both transforms run on the same in-memory text before anything is written, so a
refusal by either leaves the file untouched, and a complete config keeps its
bytes and inode.  The words in the file are not consulted: a comment, host name,
import or package can say emacs while an import or package is still missing."
  (let ((changed? #f))
    (info "Checking Emacs and Git in config.scm...")
    (edit-spacemacs-config!
     (lambda (text forms)
       (let* ((imported (spacemacs-imports-transform text forms))
              ;; Re-read so the package edit uses forms and positions of
              ;; the text it edits, not of the text before the imports.
              (edited (spacemacs-packages-transform
                       imported (read-spacemacs-config imported))))
         (set! changed? (not (string=? text edited)))
         edited)))
    (info (if changed?
              "Emacs and Git added to configuration"
              "Emacs and Git already in configuration"))))

(define (clone-repository url destination)
  "Clone git repository, return #t on success"
  (run-command (format #f "git clone '~a' '~a'" url destination)))

(define (create-default-spacemacs-config!)
  "Create basic .spacemacs configuration"
  (let ((spacemacs-path (string-append (getenv "HOME") "/.spacemacs")))
    (call-with-output-file spacemacs-path
      (lambda (port)
        (display ";; -*- mode: emacs-lisp; lexical-binding: t -*-
;; Basic Spacemacs configuration

(defun dotspacemacs/layers ()
  (setq-default
   dotspacemacs-distribution 'spacemacs
   dotspacemacs-enable-lazy-installation 'unused
   dotspacemacs-ask-for-lazy-installation t
   dotspacemacs-configuration-layer-path '()

   dotspacemacs-configuration-layers
   '(
     ;; Add your layers here
     helm
     auto-completion
     better-defaults
     emacs-lisp
     git
     markdown
     org
     (shell :variables
            shell-default-height 30
            shell-default-position 'bottom)
     syntax-checking
     version-control
     )

   dotspacemacs-additional-packages '()
   dotspacemacs-frozen-packages '()
   dotspacemacs-excluded-packages '()
   dotspacemacs-install-packages 'used-only))

(defun dotspacemacs/init ()
  (setq-default
   dotspacemacs-elpa-https t
   dotspacemacs-elpa-timeout 5
   dotspacemacs-check-for-update nil
   dotspacemacs-elpa-subdirectory nil
   dotspacemacs-editing-style 'vim
   dotspacemacs-verbose-loading nil
   dotspacemacs-startup-banner 'official
   dotspacemacs-startup-lists '((recents . 5)
                                 (projects . 7))
   dotspacemacs-themes '(spacemacs-dark
                          spacemacs-light)
   dotspacemacs-colorize-cursor-according-to-state t
   dotspacemacs-default-font '(\"Source Code Pro\"
                                :size 13
                                :weight normal
                                :width normal)
   dotspacemacs-leader-key \"SPC\"
   dotspacemacs-emacs-command-key \"SPC\"
   dotspacemacs-ex-command-key \":\"
   dotspacemacs-emacs-leader-key \"M-m\"
   dotspacemacs-major-mode-leader-key \",\"
   dotspacemacs-major-mode-emacs-leader-key \"C-M-m\"
   dotspacemacs-distinguish-gui-tab nil
   dotspacemacs-remap-Y-to-y$ nil
   dotspacemacs-retain-visual-state-on-shift t
   dotspacemacs-visual-line-move-text nil
   dotspacemacs-ex-substitute-global nil
   dotspacemacs-default-layout-name \"Default\"
   dotspacemacs-display-default-layout nil
   dotspacemacs-auto-resume-layouts nil
   dotspacemacs-large-file-size 1
   dotspacemacs-auto-save-file-location 'cache
   dotspacemacs-max-rollback-slots 5
   dotspacemacs-helm-resize nil
   dotspacemacs-helm-no-header nil
   dotspacemacs-helm-position 'bottom
   dotspacemacs-helm-use-fuzzy 'always
   dotspacemacs-enable-paste-transient-state nil
   dotspacemacs-which-key-delay 0.4
   dotspacemacs-which-key-position 'bottom
   dotspacemacs-loading-progress-bar t
   dotspacemacs-fullscreen-at-startup nil
   dotspacemacs-fullscreen-use-non-native nil
   dotspacemacs-maximized-at-startup nil
   dotspacemacs-active-transparency 90
   dotspacemacs-inactive-transparency 90
   dotspacemacs-show-transient-state-title t
   dotspacemacs-show-transient-state-color-guide t
   dotspacemacs-mode-line-unicode-symbols t
   dotspacemacs-smooth-scrolling t
   dotspacemacs-line-numbers nil
   dotspacemacs-folding-method 'evil
   dotspacemacs-smartparens-strict-mode nil
   dotspacemacs-smart-closing-parenthesis nil
   dotspacemacs-highlight-delimiters 'all
   dotspacemacs-persistent-server nil
   dotspacemacs-search-tools '(\"ag\" \"pt\" \"ack\" \"grep\")
   dotspacemacs-default-package-repository nil
   dotspacemacs-whitespace-cleanup nil
   ))

(defun dotspacemacs/user-init ()
  \"Initialization function for user code.\")

(defun dotspacemacs/user-config ()
  \"Configuration function for user code.\")

;; Do not write anything past this comment.
" port)))
    (success "Created .spacemacs configuration")))

(define (import-spacemacs-config repo-url config-path)
  "Import .spacemacs from git repository"
  (let ((temp-dir (string-append (getenv "HOME") "/.spacemacs-tmp"))
        (target-path (string-append (getenv "HOME") "/.spacemacs")))
    (info "Importing your .spacemacs from repository...")
    (if (clone-repository repo-url temp-dir)
        (let ((source-file (string-append temp-dir "/" config-path)))
          (if (file-exists? source-file)
              (begin
                (copy-file source-file target-path)
                (run-command (format #f "rm -rf '~a'" temp-dir))
                (success ".spacemacs imported successfully!")
                #t)
              (begin
                (warn (format #f "Could not find ~a in repository" config-path))
                (run-command (format #f "rm -rf '~a'" temp-dir))
                #f)))
        (begin
          (warn "Failed to clone repository, creating default config instead")
          #f))))

(define (install-spacemacs!)
  "Install Spacemacs to ~/.emacs.d"
  (let ((emacs-dir (string-append (getenv "HOME") "/.emacs.d")))
    (info "Installing Spacemacs to ~/.emacs.d...")
    
    (when (file-exists-and-directory? emacs-dir)
      (warn "~/.emacs.d already exists")
      (when (yes-or-no? "Backup and replace with Spacemacs? [y/N] ")
        (let ((backup (backup-path emacs-dir)))
          (rename-file emacs-dir backup)
          (info "Backed up existing .emacs.d"))))
    
    (unless (file-exists? emacs-dir)
      (clone-repository "https://github.com/syl20bnr/spacemacs" emacs-dir))))

(define (show-next-steps imported?)
  "Display next steps after installation"
  (success "Spacemacs installation complete!")
  (newline)
  (info "Next steps:")
  (info "  1. Apply config: sudo guix system reconfigure /etc/config.scm")
  (info "  2. Launch Emacs to complete Spacemacs setup")
  (if imported?
      (info "  3. Imported config will install its packages on first launch")
      (info "  3. First launch will download and install packages (may take a while)"))
  (newline)
  (info "Spacemacs quick start:")
  (info "  SPC f f - Find file")
  (info "  SPC p f - Find file in project")
  (info "  SPC b b - Switch buffer")
  (info "  SPC w / - Split window vertically")
  (info "  SPC w - - Split window horizontally")
  (info "  SPC q q - Quit")
  (newline)
  (unless imported?
    (info "To import your config later, see: https://github.com/durantschoon/guix-platform-install/blob/main/postinstall/EMACS_IMPORT_GUIDE.md"))
  (newline))

(define (add-spacemacs)
  "Main procedure to install and configure Spacemacs"
  (newline)
  (display "=== Installing Spacemacs ===")
  (newline)
  (newline)
  
  ;; Ensure the Emacs and Git imports and packages are in config
  (ensure-emacs-in-config!)
  
  ;; Ask about importing existing config
  (newline)
  (let* ((import? (yes-or-no? "Do you have an existing Spacemacs config (.spacemacs) to import? [y/N] "))
         (imported? #f))
    
    (when import?
      (newline)
      (info "Import options:")
      (info "  1. Git repository URL (for .spacemacs file)")
      (info "  2. Skip import (install fresh, import manually later)")
      (newline)
      (let ((choice (read-user-input "Enter choice [1-2]: ")))
        (cond
         ((string=? choice "1")
          (let ((repo-url (read-user-input "Enter Git repository URL (e.g., https://github.com/user/dotfiles): "))
                (config-path (read-user-input "Path to .spacemacs in repo (e.g., .spacemacs or emacs/.spacemacs): ")))
            (unless (string=? repo-url "")
              (info (format #f "Will import .spacemacs from: ~a" repo-url))
              ;; Install Spacemacs first
              (install-spacemacs!)
              ;; Then try to import config
              (set! imported? (import-spacemacs-config 
                               repo-url 
                               (if (string=? config-path "") ".spacemacs" config-path))))))
         ((string=? choice "2")
          (info "Skipping import - you can manually import later")
          (info "See: https://github.com/durantschoon/guix-platform-install/blob/main/postinstall/EMACS_IMPORT_GUIDE.md"))
         (else
          (warn "Invalid choice, will create default config")))))
    
    ;; Install Spacemacs if not already done
    (unless imported?
      (install-spacemacs!))
    
    ;; Create default config if needed
    (let ((spacemacs-config (string-append (getenv "HOME") "/.spacemacs")))
      (if (and (not imported?) (not (file-exists? spacemacs-config)))
          (begin
            (info "Creating basic .spacemacs configuration...")
            (create-default-spacemacs-config!))
          (info ".spacemacs already exists, keeping your configuration")))
    
    ;; Show next steps
    (show-next-steps imported?)))

;;; Main entry point
(add-spacemacs)