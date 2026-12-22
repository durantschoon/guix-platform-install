#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; add-vanilla-emacs.scm --- Install vanilla Emacs with minimal configuration
;;; Can be called from any platform's customize tool

(use-modules (ice-9 binary-ports)
             (ice-9 popen)
             (ice-9 rdelim)
             (ice-9 format)
             (ice-9 match)
             (rnrs bytevectors)
             (srfi srfi-1))

;;; Configuration

(define config-file
  (or (getenv "CONFIG_FILE") "/etc/config.scm"))

(define import-emacs-config "")

;;; Terminal colors and output

(define (info . args)
  (format #t "  ~a~%" (string-join (map (lambda (x) (format #f "~a" x)) args) " ")))

(define (warn . args)
  (format #t "\n\033[1;33m[warn]\033[0m ~a~%"
          (string-join (map (lambda (x) (format #f "~a" x)) args) " ")))

(define (success . args)
  (format #t "\n\033[1;32m[OK]\033[0m ~a~%"
          (string-join (map (lambda (x) (format #f "~a" x)) args) " ")))

;;; Utility procedures

(define (read-user-input prompt)
  "Read a line from /dev/tty with the given prompt."
  (display prompt)
  (force-output)
  (call-with-input-file "/dev/tty"
    (lambda (port)
      (let ((line (read-line port)))
        (if (eof-object? line) "" line)))))

(define (yes-response? str)
  "Check if string is a yes response (y or Y)."
  (and (string? str)
       (> (string-length str) 0)
       (or (char=? (string-ref str 0) #\y)
           (char=? (string-ref str 0) #\Y))))

(define (run-command cmd)
  "Execute shell command, return exit status."
  (let ((status (system cmd)))
    (zero? status)))

(define (backup-file filepath)
  "Create timestamped backup of file."
  (let* ((timestamp (strftime "%Y%m%d-%H%M%S" (localtime (current-time))))
         (backup-path (format #f "~a.backup.~a" filepath timestamp)))
    (run-command (format #f "mv ~s ~s" filepath backup-path))
    (info (format #f "Backed up to: ~a" backup-path))))

(define (backup-emacs-config)
  "Backup existing Emacs configuration files."
  (let ((emacs-dir (string-append (getenv "HOME") "/.emacs.d"))
        (emacs-file (string-append (getenv "HOME") "/.emacs")))
    (when (file-exists? emacs-dir)
      (backup-file emacs-dir))
    (when (file-exists? emacs-file)
      (backup-file emacs-file))))

(define (create-emacs-directory)
  "Create ~/.emacs.d directory if it doesn't exist."
  (let ((emacs-dir (string-append (getenv "HOME") "/.emacs.d")))
    (unless (file-exists? emacs-dir)
      (run-command (format #f "mkdir -p ~s" emacs-dir)))))

;;; Config file manipulation
;;; config.scm is edited as Scheme forms, not as lines of text: the forms are
;;; read, the use-modules form and the operating-system packages field are
;;; located by their source positions, and only the missing names are inserted.
;;; Shapes this cannot edit safely are refused before anything is written.
(define (read-vanilla-config text)
  (call-with-input-string text
    (lambda (port)
      (let loop ((forms '()))
        (let ((form (read port)))
          (if (eof-object? form)
              (reverse forms)
              (loop (cons form forms))))))))

(define (vanilla-form-named? name form)
  (and (pair? form) (eq? (car form) name)))

(define (vanilla-config-positions text form)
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
      (error "Vanilla Emacs: missing source position" (car form)))
    (call-with-input-string text
      (lambda (port)
        (let* ((start-index
                (let find-start ((index 0))
                  (cond
                   ((and (= (port-line port) line) (= (port-column port) column))
                    index)
                   ((eof-object? (read-char port))
                    (error "Vanilla Emacs: cannot locate form in config" (car form)))
                   (else (find-start (+ index 1))))))
               (start (ftell port)))
          (unless (and (memv (peek-char port) '(#\( #\[))
                       (equal? (read port) form))
            (error "Vanilla Emacs: cannot locate form in config" (car form)))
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

(define (edit-vanilla-config! transform)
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
      (error "Vanilla Emacs: expected a regular config file with one hard link" target))
    (let* ((original (read-bytes))
           (decoded (utf8->string original))
           ;; Guile's text ports consume a leading BOM. Track it outside
           ;; the reader so the position indices and original bytes agree.
           (bom? (and (positive? (string-length decoded))
                      (char=? (string-ref decoded 0) (integer->char #xfeff))))
           (text (if bom? (substring decoded 1) decoded))
           (edited (transform text (read-vanilla-config text))))
      (unless (string=? text edited)
        (read-vanilla-config edited)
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
                (error "Vanilla Emacs: cannot preserve config metadata" target))
              (let ((copied (stat temp-file)))
                (unless (and (= (stat:uid metadata) (stat:uid copied))
                             (= (stat:gid metadata) (stat:gid copied))
                             (= (stat:perms metadata) (stat:perms copied)))
                  (error "Vanilla Emacs: cannot preserve config owner or mode" target)))
              (let ((current (stat target)))
                (unless (and (= (stat:dev metadata) (stat:dev current))
                             (= (stat:ino metadata) (stat:ino current))
                             (= 1 (stat:nlink current))
                             (= (stat:ctime metadata) (stat:ctime current))
                             (= (stat:ctimensec metadata) (stat:ctimensec current))
                             (equal? original (read-bytes)))
                  (error "Vanilla Emacs: config changed during edit" target)))
              (rename-file temp-file target))
            (lambda ()
              (unless (port-closed? out) (close-port out))
              (when (file-exists? temp-file) (delete-file temp-file)))))))))

(define (vanilla-imports-transform text forms)
  "Return TEXT with missing Emacs and Git imports added to its use-modules form.
FORMS must be the forms read from TEXT itself."
     (let* ((import? (lambda (form) (vanilla-form-named? 'use-modules form)))
            (before-system
             (take-while (lambda (form)
                           (not (vanilla-form-named? 'operating-system form)))
                         forms))
            (imports (filter import? before-system)))
       (when (any import? (drop forms (length before-system)))
         (error "Vanilla Emacs: expected module imports before operating-system"))
       (unless (and (pair? imports) (every list? imports))
         (error "Vanilla Emacs: expected a top-level use-modules form"))
       (let* ((specs (append-map cdr imports))
              (missing
               (remove
                (lambda (name)
                  (cond
                   ((member name specs) #t)
                   ((any (lambda (spec)
                           (and (pair? spec) (equal? (car spec) name)))
                         specs)
                    (error "Vanilla Emacs: unsupported options on module import" name))
                   (else #f)))
                '((gnu packages emacs) (gnu packages version-control)))))
         (if (null? missing)
             text
             (let ((close (cdr (vanilla-config-positions text (car imports)))))
               (string-append (substring text 0 close)
                              (apply string-append
                                     (map (lambda (module) (format #f " ~s" module))
                                          missing))
                              (substring text close)))))))

(define (vanilla-packages-transform text forms)
  "Return TEXT with missing Emacs and Git packages added to its packages field.
FORMS must be the forms read from TEXT itself."
     (let* ((systems (filter (lambda (form) (vanilla-form-named? 'operating-system form))
                             forms))
            (fields (match systems
                      ((('operating-system fields ...)) fields)
                      (_ #f))))
       (unless fields
         (error "Vanilla Emacs: expected one top-level operating-system form"))
       (match (filter (lambda (field) (vanilla-form-named? 'packages field))
                      fields)
         (((and field ('packages '%base-packages)))
          (let* ((positions (vanilla-config-positions text field))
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
                (let ((close (cdr (vanilla-config-positions text first))))
                  (string-append (substring text 0 close)
                                 (apply string-append
                                        (map (lambda (package) (format #f " ~a" package))
                                             missing))
                                 (substring text close))))))
         (_ (error "Vanilla Emacs: unsupported packages field")))))

;;; Main procedures

(define (add-emacs-to-config)
  "Ensure config.scm has the Emacs and Git imports and packages, in one edit.
Both transforms run on the same in-memory text before anything is written, so a
refusal by either leaves the file untouched, and a complete config keeps its
bytes and inode.  The words in the file are not consulted: a comment, host name,
import or package can say emacs while an import or package is still missing."
  (let ((changed? #f))
    (info "Checking Emacs and Git in config.scm...")
    (edit-vanilla-config!
     (lambda (text forms)
       (let* ((imported (vanilla-imports-transform text forms))
              ;; Re-read so the package edit uses forms and positions of
              ;; the text it edits, not of the text before the imports.
              (edited (vanilla-packages-transform
                       imported (read-vanilla-config imported))))
         (set! changed? (not (string=? text edited)))
         edited)))
    (info (if changed?
              "Emacs and Git added to configuration"
              "Emacs and Git already in configuration"))))

(define (prompt-import-config)
  "Ask user if they want to import existing Emacs config."
  (newline)
  (let ((response (read-user-input "Do you have an existing vanilla Emacs config to import? [y/N] ")))
    (when (yes-response? response)
      (newline)
      (info "Import options:")
      (info "  1. Git repository URL (for .emacs.d or init.el)")
      (info "  2. Skip import (install fresh, import manually later)")
      (newline)
      (let ((choice (read-user-input "Enter choice [1-2]: ")))
        (cond
         ((string=? choice "1")
          (let ((repo-url (read-user-input "Enter Git repository URL (e.g., https://github.com/user/emacs-config): ")))
            (if (and (string? repo-url) (> (string-length repo-url) 0))
                (begin
                  (info (format #f "Will import config from: ~a" repo-url))
                  (set! import-emacs-config repo-url))
                (warn "No URL provided, will create default config"))))
         ((string=? choice "2")
          (info "Skipping import - you can manually import later")
          (info "See: https://github.com/durantschoon/guix-platform-install/blob/main/postinstall/EMACS_IMPORT_GUIDE.md"))
         (else
          (warn "Invalid choice, will create default config")))))))

(define (import-emacs-config-from-git)
  "Import Emacs configuration from Git repository."
  (info "Importing your Emacs configuration...")
  
  (let ((emacs-dir (string-append (getenv "HOME") "/.emacs.d"))
        (emacs-file (string-append (getenv "HOME") "/.emacs")))
    
    (when (or (file-exists? emacs-dir) (file-exists? emacs-file))
      (warn "Existing Emacs configuration found")
      (let ((response (read-user-input "Backup and replace with imported config? [y/N] ")))
        (when (yes-response? response)
          (backup-emacs-config)
          (info "Backed up existing Emacs configuration"))))
    
    (if (run-command (format #f "git clone ~s ~s" import-emacs-config emacs-dir))
        (success "Emacs config imported successfully!")
        (begin
          (warn "Failed to clone repository, creating default config instead")
          (set! import-emacs-config "")))))

(define emacs-init-el-content
  ";;; init.el --- Minimal Emacs configuration -*- lexical-binding: t -*-

;;; Commentary:
;; A minimal Emacs configuration with sensible defaults

;;; Code:

;; Performance tweaks
(setq gc-cons-threshold 100000000)
(setq read-process-output-max (* 1024 1024))

;; Package management
(require 'package)
(setq package-archives '((\"melpa\" . \"https://melpa.org/packages/\")
                          (\"gnu\" . \"https://elpa.gnu.org/packages/\")))
(package-initialize)

;; UI improvements
(setq inhibit-startup-message t)
(tool-bar-mode -1)
(menu-bar-mode -1)
(scroll-bar-mode -1)
(column-number-mode t)
(show-paren-mode t)
(global-hl-line-mode t)

;; Line numbers
(global-display-line-numbers-mode t)
(setq display-line-numbers-type 'relative)

;; Better defaults
(setq-default indent-tabs-mode nil)
(setq-default tab-width 4)
(setq require-final-newline t)
(setq visible-bell t)
(setq ring-bell-function 'ignore)
(setq backup-directory-alist '((\"\" . \"~/.emacs.d/backups\")))
(setq auto-save-file-name-transforms '((\".*\" \"~/.emacs.d/auto-save-list/\" t)))

;; Recent files
(recentf-mode 1)
(setq recentf-max-menu-items 25)
(setq recentf-max-saved-items 25)

;; IDO mode for better file/buffer switching
(ido-mode 1)
(ido-everywhere 1)
(setq ido-enable-flex-matching t)

;; Electric pair mode
(electric-pair-mode 1)

;; Whitespace cleanup
(add-hook 'before-save-hook 'whitespace-cleanup)

;; Custom key bindings
(global-set-key (kbd \"C-x C-b\") 'ibuffer)
(global-set-key (kbd \"M-/\") 'hippie-expand)

;; Theme (built-in)
(load-theme 'wombat t)

;; Custom file
(setq custom-file (expand-file-name \"custom.el\" user-emacs-directory))
(when (file-exists-p custom-file)
  (load custom-file))

;;; init.el ends here
")

(define (create-minimal-emacs-config)
  "Create minimal Emacs configuration if not imported."
  (info "Creating minimal Emacs configuration...")
  
  (let ((emacs-dir (string-append (getenv "HOME") "/.emacs.d"))
        (emacs-file (string-append (getenv "HOME") "/.emacs")))
    
    (when (or (file-exists? emacs-dir) (file-exists? emacs-file))
      (warn "Existing Emacs configuration found")
      (let ((response (read-user-input "Backup and create minimal config? [y/N] ")))
        (if (yes-response? response)
            (begin
              (backup-emacs-config)
              (info "Backed up existing Emacs configuration"))
            (begin
              (info "Keeping existing configuration")
              (exit 0)))))
    
    ;; Create init.el with sensible defaults
    (create-emacs-directory)
    (call-with-output-file (string-append emacs-dir "/init.el")
      (lambda (port)
        (display emacs-init-el-content port)))))

(define (print-next-steps)
  "Print next steps and usage information."
  (success "Vanilla Emacs configuration created!")
  (newline)
  (info "Next steps:")
  (info "  1. Apply config: sudo guix system reconfigure /etc/config.scm")
  (info "  2. Launch Emacs to start using it")
  (when (string=? import-emacs-config "")
    (info "  3. Customize ~/.emacs.d/init.el as needed"))
  (newline)
  (info "Basic Emacs commands:")
  (info "  C-x C-f - Find file")
  (info "  C-x C-s - Save file")
  (info "  C-x b   - Switch buffer")
  (info "  C-x 2   - Split window horizontally")
  (info "  C-x 3   - Split window vertically")
  (info "  C-x 1   - Close other windows")
  (info "  C-x C-c - Quit Emacs")
  (newline)
  (when (string=? import-emacs-config "")
    (info "To add packages:")
    (info "  M-x package-list-packages")
    (info "  i (mark), x (install), d (mark delete)")
    (newline)
    (info "To import your config later, see: https://github.com/durantschoon/guix-platform-install/blob/main/postinstall/EMACS_IMPORT_GUIDE.md"))
  (newline))

(define (add-vanilla-emacs)
  "Main procedure: Install vanilla Emacs with minimal configuration."
  (newline)
  (display "=== Installing Vanilla Emacs ===\n")
  (newline)
  
  (add-emacs-to-config)
  (prompt-import-config)
  
  ;; Import or create config
  (if (and (string? import-emacs-config) (> (string-length import-emacs-config) 0))
      (import-emacs-config-from-git)
      (when (string=? import-emacs-config "")
        (create-minimal-emacs-config)))
  
  (print-next-steps))

;;; Main entry point

(add-vanilla-emacs)