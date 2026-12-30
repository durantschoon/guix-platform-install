#!/usr/bin/env -S guile --no-auto-compile -s
!#
;;; Guile helper for safely modifying Guix config.scm files
;;; This script properly parses and manipulates S-expressions
;;;
;;; Note: Shebang uses env -S for portability between Guix and other systems
;;; On Guix, you can also run with: guile --no-auto-compile -s guile-config-helper.scm

(use-modules (ice-9 match)
             (ice-9 rdelim)
             (ice-9 textual-ports)
             (srfi srfi-1)
             (srfi srfi-9))

;;; --- The reader/printer: (guix read-print) ----------------------------------
;;;
;;; This module is the engine behind `guix style'.  It is used here for one
;;; reason above all others: it represents comments as NODES IN THE TREE rather
;;; than discarding them.  Guile's stock `read' throws every comment away, so
;;; the previous read/pretty-print pair silently deleted all 134 comment lines
;;; of oracle/image/oracle-image.scm on any edit -- in a repository whose entire
;;; documentation convention is that non-obvious decisions are explained where
;;; they live.
;;;
;;; It also parses #~ / #$ / #$@ / #+ / #+@ natively and prints them back in
;;; that same spelling, which is why the reader-macro workaround that
;;; used to live here is gone.  See lib/guile-config-helper_purpose.txt.
;;;
;;; Resolved at run time rather than with `use-modules' so that a machine
;;; without guix on its load path gets the sentence below instead of Guile's
;;; "no code for module (guix read-print)" backtrace.

;;; --- Vendored mode: the Guix modules shipped in lib/vendor -----------------
;;;
;;; When GUIX_PLATFORM_VENDORED_GUIX names a directory (the runner passes
;;; INSTALL_ROOT/lib/vendor), (guix read-print) and the five Guix modules it
;;; needs are taken from that directory's SOURCE, never from anywhere else.
;;;
;;; Putting the directory first on %load-path is not enough: Guile looks for
;;; a compiled .go on %load-compiled-path as well, and loads it instead of the
;;; source whenever it is newer.  A distribution Guix keeps its compiled
;;; modules there (measured on Ubuntu noble: "source file .../guix/
;;; diagnostics.scm newer than compiled .../site-ccache/guix/diagnostics.go"),
;;; so an old compiled copy could silently replace the vendored one.  Instead
;;; each file is read and evaluated with primitive-load, which never looks for
;;; a compiled file, in dependency order.  Each `define-module' registers its
;;; module, so when read-print.scm (and the resolve-interface below) ask for
;;; (guix i18n) and the others, Guile finds them already loaded and searches
;;; no path at all.  Core Guile only: this runs before any Guix module exists.
;;;
;;; Unset or empty: nothing here runs, and the helper resolves (guix
;;; read-print) from the load path exactly as before.  A value that is not a
;;; directory, or a file that is missing or fails to load, is an [ERROR] and
;;; exit 1: falling back to the load path would edit with a Guix nobody chose.
;;; The startup probe below still runs, so a vendored copy that cannot keep
;;; #~ and its comments is refused with exit 3 like any other.
(define %vendored-guix-modules
  ;; Dependency order: each file needs only the ones before it.
  '("profiling" "memoization" "colors" "i18n" "diagnostics" "read-print"))

(define (vendored-guix-failure message)
  (display (string-append "[ERROR] Vendored Guix modules (GUIX_PLATFORM_VENDORED_GUIX): "
                          message "\n")
           (current-error-port))
  (exit 1))

(define (load-vendored-guix! dir)
  "Evaluate DIR/guix/NAME.scm for each of %vendored-guix-modules, from
   source, so that their modules are registered before anything resolves
   them."
  (for-each
   (lambda (name)
     (let ((file (string-append dir "/guix/" name ".scm")))
       (unless (file-exists? file)
         (vendored-guix-failure (string-append file " is missing")))
       (catch #t
         (lambda ()
           (save-module-excursion
            (lambda () (primitive-load file))))
         (lambda (key . args)
           (vendored-guix-failure
            (format #f "cannot load ~a (~a ~s)" file key args))))))
   %vendored-guix-modules))

(let ((dir (getenv "GUIX_PLATFORM_VENDORED_GUIX")))
  (when (and dir (not (string-null? dir)))
    (unless (and (file-exists? dir) (file-is-directory? dir))
      (vendored-guix-failure (string-append dir " is not a directory")))
    (load-vendored-guix! dir)))

(define %read-print
  (catch #t
    (lambda () (resolve-interface '(guix read-print)))
    (lambda _ #f)))

(unless %read-print
  (display
   (string-append
    "[ERROR] The Guile module (guix read-print) is not available.\n"
    "        It ships with Guix itself, and this helper needs it to edit a\n"
    "        configuration without deleting its comments.\n"
    "        Run this on a Guix system, or with guix on GUILE_LOAD_PATH.\n")
   (current-error-port))
  (exit 1))

(define read-with-comments        (module-ref %read-print 'read-with-comments))
(define pretty-print-with-comments
  (module-ref %read-print 'pretty-print-with-comments))
(define comment? (module-ref %read-print 'comment?))

;;; blank? is TRUE for comments as well as for vertical space and page breaks:
;;; it is the "this item is not code" predicate, and therefore the one to use
;;; for pass-through.  comment? alone would let vertical space be mistaken for
;;; a field.
(define blank? (module-ref %read-print 'blank?))

;;; --- Can this Guix read the config? ---------------------------------------
;;;
;;; Resolving (guix read-print) is not enough.  Measured with the distribution
;;; Guix 1.4.0 on Ubuntu noble: under plain `guile' its reader stops at the
;;; first `#~' ("Unknown # object"); under `guix repl' it reads `#~' but drops
;;; every comment INSIDE a G-expression on the way back out, and the edit
;;; still reports success.  So the probe reads a small sample with #~, #$ and
;;; a comment inside the G-expression, prints it back, and requires all three
;;; to survive.  Exit code 3 (and only this) means "this Guix cannot do it";
;;; callers use it to offer a Guix that can (lib/guix-channels.scm).
(define %probe-exit-code 3)

(define %probe-sample
  (string-append
   ";; probe: a comment before the form\n"
   "(operating-system\n"
   "  (services\n"
   "   (list #~(begin\n"
   "             ;; probe: a comment inside the gexp\n"
   "             #$probe-value))))\n"))

(define (probe-round-trip)
  "%probe-sample read with read-with-comments and printed back, or #f when
   reading or printing it raises."
  (catch #t
    (lambda ()
      (call-with-output-string
        (lambda (out)
          (call-with-input-string %probe-sample
            (lambda (in)
              (let loop ()
                (let ((item (read-with-comments in)))
                  (unless (eof-object? item)
                    (pretty-print-with-comments out item)
                    (loop)))))))))
    (lambda _ #f)))

(define (can-read-config-gexps?)
  "Does this Guix's (guix read-print) keep #~, #$ and the comments inside a
   G-expression through a read and a print?"
  (let ((text (probe-round-trip)))
    (and text
         (string-contains text "#~(begin")
         (string-contains text "#$probe-value")
         (string-contains text ";; probe: a comment inside the gexp")
         (string-contains text ";; probe: a comment before the form")
         #t)))

(unless (can-read-config-gexps?)
  (display
   (string-append
    "[ERROR] This Guix cannot read G-expressions (#~) in a configuration; it\n"
    "        would fail, or drop the comments inside them.  Nothing was\n"
    "        changed.  Update it with `guix pull' and try again.\n")
   (current-error-port))
  (exit %probe-exit-code))

;;; Resolved only after the probe: a (guix read-print) that cannot read the
;;; config is refused above with exit 3 before anything else is asked of it.
;;; write-config uses it to check comments against the span scanner.
(define comment->string (module-ref %read-print 'comment->string))

(define (code? item)
  "Is ITEM a real S-expression rather than a comment or blank line?"
  (not (blank? item)))

(define (map-code proc items)
  "Apply PROC to each code item of ITEMS, leaving comments and blank lines
   exactly where they are.  Rebuilding a form with `map' alone would hand PROC
   a <comment> record and corrupt the configuration."
  (map (lambda (item) (if (blank? item) item (proc item))) items))

;;; What read-config keeps about each file it reads, for write-config: the
;;; exact text, the items, and each item's (START . END) character range.
;;; Defined ahead of read-config because a record constructor is syntax.
(define-record-type <config-source>
  (make-config-source text items ranges)
  config-source?
  (text   config-source-text)
  (items  config-source-items)
  (ranges config-source-ranges))

(define %config-sources (make-hash-table))

;;; Read all S-expressions from config file, comments included.
;;;
;;; Deliberately a read-with-comments LOOP and not read-with-comments/sequence,
;;; which looks like the obvious choice and is not: /sequence discards the
;;; <vertical-space> nodes between top-level forms.  Those nodes are what tell
;;; the printer to keep a comment on its own line, so without them a comment
;;; that followed a blank line is re-emitted glued to the end of the preceding
;;; form as a margin comment -- measured on oracle-image.scm, 2026-08-08.
;;;
;;; The file's exact text and each top-level item's character range are kept
;;; as well (in %config-sources, keyed by CONFIG-FILE), so that write-config
;;; can copy what did not change instead of re-printing it.  The items are
;;; read from a string port over that text; ftell on a string port counts
;;; UTF-8 bytes, so the offsets are turned into character indices.
(define (read-config config-file)
  (let ((text (call-with-input-file config-file get-string-all)))
    (call-with-values (lambda () (read-config-text text))
      (lambda (items ranges)
        (hash-set! %config-sources config-file
                   (make-config-source text items ranges))
        items))))

(define (read-config-text text)
  "Read TEXT with read-with-comments to end of file.  Return two values: the
   items, and for each item its (START . END) character range in TEXT, or #f
   in place of the ranges when an offset could not be mapped."
  (let ((byte->index (byte-offset->index-table text)))
    (call-with-input-string text
      (lambda (port)
        (let loop ((items '()) (ranges '()) (start 0))
          (let ((item (read-with-comments port)))
            (if (eof-object? item)
                (values (reverse items)
                        (and (every (lambda (range) (cdr range)) ranges)
                             (reverse ranges)))
                (let ((end (hashv-ref byte->index (ftell port))))
                  (loop (cons item items)
                        (cons (cons start end) ranges)
                        (or end start))))))))))

(define (char-utf8-length char)
  (let ((code (char->integer char)))
    (cond ((< code #x80) 1) ((< code #x800) 2) ((< code #x10000) 3) (else 4))))

(define (byte-offset->index-table text)
  "A table from each character boundary's UTF-8 byte offset in TEXT to its
   character index."
  (let ((table (make-hash-table)))
    (let loop ((index 0) (byte 0))
      (hashv-set! table byte index)
      (when (< index (string-length text))
        (loop (+ index 1)
              (+ byte (char-utf8-length (string-ref text index))))))
    table))

;;; --- Writing back: splice the changed forms into the original text ---------
;;;
;;; Re-printing every top-level form restyles the whole file: on the August
;;; oracle-image.scm a one-field set-host-name changed 655 diff lines.  So
;;; write-config works from the original text and replaces only what changed,
;;; at the finest level that can be verified:
;;;
;;;   nested  inside each changed top-level form, only the smallest subforms
;;;           that differ are re-printed (or, for a list that only gained
;;;           elements, only the new elements are inserted);
;;;   top     each changed top-level form is re-printed whole, and everything
;;;           between and around the forms is copied;
;;;   full    every form is re-printed: the previous behaviour.
;;;
;;; Each candidate text is read back with read-with-comments and must be
;;; equal? -- comments and vertical space included -- to the new forms before
;;; it is used; otherwise the next level is tried.  `full' is the reference
;;; and needs no check.  No Guix module beyond the reader and printer is
;;; involved, so this works the same in vendored mode.

(define (splice-failure format-string . args)
  (throw 'splice-failure (apply format #f format-string args)))

;;; GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM: a comma-separated list, for tests
;;; only.  `nested-span' and `top-span' move the start of that level's first
;;; replacement one character to the right, an inconsistent span the
;;; read-back check must refuse; `full' skips straight to the full re-print.
;;; Unset in production, where none of this runs.
(define (splice-test-seam? name)
  (let ((value (getenv "GUIX_PLATFORM_HELPER_SPLICE_TEST_SEAM")))
    (and value (member name (string-split value #\,)) #t)))

;;; GUIX_PLATFORM_HELPER_SPLICE_REPORT=FILE: append one line per write,
;;; LEVEL TAB CONFIG-FILE TAB REASON, where LEVEL is nested, top, full or
;;; unchanged and REASON says why the finer levels were not used ("-" when
;;; nothing fell back).  It never changes what is written or printed.
(define (splice-report! level config-file reason)
  (let ((file (getenv "GUIX_PLATFORM_HELPER_SPLICE_REPORT")))
    (when (and file (not (string-null? file)))
      (catch #t
        (lambda ()
          (let ((port (open-file file "a")))
            (format port "~a\t~a\t~a\n" level config-file
                    (if reason
                        (string-map (lambda (c) (if (char=? c #\newline) #\space c))
                                    reason)
                        "-"))
            (close-port port)))
        (lambda _ #f)))))

(define (print-form form column)
  "FORM pretty-printed as it would be if it started at COLUMN."
  (call-with-output-string
    (lambda (port) (pretty-print-with-comments port form #:indent column))))

(define (print-config exprs)
  "Every item of EXPRS re-printed: the full level."
  (call-with-output-string
    (lambda (port)
      (for-each (lambda (expr) (pretty-print-with-comments port expr)) exprs))))

(define (read-back text)
  "TEXT read with read-with-comments to end of file, or #f when it does not
   read."
  (catch #t
    (lambda () (call-with-values (lambda () (read-config-text text))
                 (lambda (items ranges) items)))
    (lambda _ #f)))

;;; Write all S-expressions back to file, comments and #~ syntax included.
(define (write-config exprs config-file)
  (call-with-values
      (lambda () (config-text-for exprs (hash-ref %config-sources config-file)))
    (lambda (text level reason)
      (splice-report! level config-file reason)
      (call-with-output-file config-file
        (lambda (port) (display text port))))))

(define (config-text-for exprs source)
  "The text to write for EXPRS, given SOURCE (what read-config kept, or #f).
   Three values: the text, the level used, and why finer levels were not."
  (cond
   ((not (and source (config-source-ranges source)))
    (values (print-config exprs) 'full "no original text to splice into"))
   ((equal? exprs (config-source-items source))
    ;; Nothing changed: the original bytes, not a re-print of them.
    (values (config-source-text source) 'unchanged #f))
   ((splice-test-seam? "full")
    (values (print-config exprs) 'full "test seam"))
   (else
    (let try ((levels '(nested top)) (reasons '()))
      (if (null? levels)
          (values (print-config exprs) 'full
                  (string-join (reverse reasons) "; "))
          (let* ((level (car levels))
                 (outcome
                  (catch #t
                    (lambda () (splice-config source exprs level))
                    (lambda (key . args)
                      (if (eq? key 'splice-failure)
                          (cons 'failed (car args))
                          (cons 'failed (format #f "~a ~s" key args)))))))
            (cond
             ((and (pair? outcome) (eq? (car outcome) 'failed))
              (try (cdr levels)
                   (cons (format #f "~a: ~a" level (cdr outcome)) reasons)))
             ((equal? (read-back outcome) exprs)
              (values outcome level
                      (and (pair? reasons)
                           (string-join (reverse reasons) "; "))))
             (else
              (try (cdr levels)
                   (cons (format #f "~a: the spliced text does not read back to the new forms"
                                 level)
                         reasons))))))))))

;;; --- Top level --------------------------------------------------------------

(define (align-items old new)
  "Pair NEW's items with OLD's.  Same length: (OLD-INDEX . NEW-ITEM) for each
   position.  Otherwise OLD must be a subsequence of NEW, and an added item is
   (#f . NEW-ITEM).  Anything else is a splice-failure."
  (if (= (length old) (length new))
      (map cons (iota (length old)) new)
      (let loop ((old old) (index 0) (new new) (pairs '()))
        (cond
         ((null? new)
          (if (null? old)
              (reverse pairs)
              (splice-failure "top-level forms were removed or reordered")))
         ((and (pair? old) (equal? (car old) (car new)))
          (loop (cdr old) (+ index 1) (cdr new) (cons (cons index (car new)) pairs)))
         (else
          (loop old index (cdr new) (cons (cons #f (car new)) pairs)))))))

(define (splice-config source exprs level)
  "SOURCE's text with the items of EXPRS that differ from SOURCE's items
   replaced at LEVEL (nested or top).  Unchanged items, and everything between
   them, are copied."
  (let* ((text   (config-source-text source))
         (old    (list->vector (config-source-items source)))
         (ranges (list->vector (config-source-ranges source)))
         (seam?  (splice-test-seam? (if (eq? level 'nested) "nested-span" "top-span")))
         (seam-used? #f)
         (pieces
          (map (lambda (pair)
                 (match pair
                   ((#f . item) (print-form item 0))
                   ((index . item)
                    (let* ((range (vector-ref ranges index))
                           (start (car range))
                           (end   (cdr range))
                           (was   (vector-ref old index)))
                      (cond
                       ((equal? was item) (substring text start end))
                       ((or (blank? was) (blank? item))
                        (splice-failure "a top-level comment or blank line changed"))
                       (else
                        (let* ((form-start (skip-atmosphere text start end))
                               (node       (scan-datum text form-start end))
                               (form-end   (node-end node)))
                          (unless (= (skip-atmosphere text form-end end) end)
                            (splice-failure "text after the form at ~a" form-end))
                          (let ((start* (if (and seam? (not seam-used?))
                                            (begin (set! seam-used? #t)
                                                   (+ form-start 1))
                                            form-start)))
                            (string-append
                             (substring text start form-start)
                             (if (eq? level 'nested)
                                 (apply-edits text form-start form-end
                                              (nested-edits text node was item)
                                              seam?)
                                 (string-append
                                  (substring text form-start start*)
                                  (print-form item (column-at text form-start))))
                             (substring text form-end end))))))))))
               (align-items (vector->list old) exprs)))
         (last-end (if (zero? (vector-length ranges))
                       0
                       (cdr (vector-ref ranges (- (vector-length ranges) 1))))))
    (string-append (string-concatenate pieces)
                   (substring text last-end))))

(define (column-at text position)
  "The column of POSITION in TEXT: characters since the previous newline."
  (let ((newline (string-rindex text #\newline 0 position)))
    (if newline (- position newline 1) position)))

;;; --- The span scanner ---------------------------------------------------------
;;;
;;; Finds where each subform of a top-level form starts and ends in the
;;; original text, which read-with-comments does not say.  Core Guile only.
;;; Nodes:
;;;
;;;   (list START END CHILDREN)    ( ... ) or [ ... ]; CHILDREN are the code
;;;                                and comment nodes inside, in order
;;;   (vector START END)           #( ... ), #vu8( ... ): never descended into
;;;   (prefix START END SYMBOL INNER)  ' ` , ,@ #~ #$ #$@ #+ #+@ #' #` #, #,@
;;;   (atom START END)             strings, characters, symbols, numbers, #t
;;;   (comment START END)          ; to the end of the line, newline excluded
;;;
;;; Whitespace, #| ... |# (nested) and #; DATUM are skipped, as the reader
;;; skips them.  Anything it cannot place is a splice-failure, never a guess:
;;; the read-back check would refuse a wrong span anyway, but failing early
;;; says why.

(define (node-start node) (cadr node))
(define (node-end node) (caddr node))
(define (node-kind node) (car node))

(define (looking-at? text position limit prefix)
  (let ((end (+ position (string-length prefix))))
    (and (<= end limit) (string=? (substring text position end) prefix))))

(define (scanner-delimiter? char)
  (or (char-whitespace? char)
      (memv char '(#\( #\) #\[ #\] #\" #\;))))

(define (token-end text position limit)
  (let loop ((position position))
    (if (and (< position limit)
             (not (scanner-delimiter? (string-ref text position))))
        (loop (+ position 1))
        position)))

(define (block-comment-end text position limit)
  "The index after the |# that closes a #| whose body starts at POSITION."
  (let loop ((position position) (depth 1))
    (cond ((>= position limit) (splice-failure "unterminated #| comment"))
          ((looking-at? text position limit "|#")
           (if (= depth 1) (+ position 2) (loop (+ position 2) (- depth 1))))
          ((looking-at? text position limit "#|") (loop (+ position 2) (+ depth 1)))
          (else (loop (+ position 1) depth)))))

(define (skip-atmosphere text position limit)
  "The first index at or after POSITION that is not whitespace, a #| |#
   comment or a #; datum comment.  ; comments are not skipped: they are
   nodes."
  (let loop ((position position))
    (cond ((>= position limit) limit)
          ((char-whitespace? (string-ref text position)) (loop (+ position 1)))
          ((looking-at? text position limit "#|")
           (loop (block-comment-end text (+ position 2) limit)))
          ((looking-at? text position limit "#;")
           (loop (node-end (scan-datum text (skip-atmosphere text (+ position 2) limit)
                                       limit))))
          (else position))))

(define (string-end text position limit)
  "The index after the \" closing a string whose body starts at POSITION."
  (let loop ((position position))
    (cond ((>= position limit) (splice-failure "unterminated string"))
          ((char=? (string-ref text position) #\\) (loop (+ position 2)))
          ((char=? (string-ref text position) #\") (+ position 1))
          (else (loop (+ position 1))))))

(define (scan-prefix text start width symbol limit)
  (let ((inner (scan-datum text (skip-atmosphere text (+ start width) limit) limit)))
    (list 'prefix start (node-end inner) symbol inner)))

(define (scan-sequence text start body limit kind)
  "Scan the elements of a list or vector whose first element may start at
   BODY, up to its closing delimiter."
  (let ((closer (if (char=? (string-ref text (- body 1)) #\[) #\] #\))))
    (let loop ((position body) (children '()))
      (let ((position (skip-atmosphere text position limit)))
        (when (>= position limit) (splice-failure "unterminated list at ~a" start))
        (let ((char (string-ref text position)))
          (cond
           ((char=? char closer)
            (if (eq? kind 'vector)
                (list 'vector start (+ position 1))
                (list 'list start (+ position 1) (reverse children))))
           ((memv char '(#\) #\]))
            (splice-failure "mismatched ~a at ~a" char position))
           ((char=? char #\;)
            (let ((end (or (string-index text #\newline position limit) limit)))
              (loop end (cons (list 'comment position end) children))))
           (else
            (let ((child (scan-datum text position limit)))
              (loop (node-end child) (cons child children))))))))))

(define (scan-hash text start limit)
  (define (next offset) (and (< (+ start offset) limit)
                             (string-ref text (+ start offset))))
  (match (next 1)
    (#\\
     (unless (next 2) (splice-failure "unterminated character at ~a" start))
     (list 'atom start (token-end text (+ start 3) limit)))
    (#\~ (scan-prefix text start 2 'gexp limit))
    (#\$ (if (eqv? (next 2) #\@)
             (scan-prefix text start 3 'ungexp-splicing limit)
             (scan-prefix text start 2 'ungexp limit)))
    (#\+ (if (eqv? (next 2) #\@)
             (scan-prefix text start 3 'ungexp-native-splicing limit)
             (scan-prefix text start 2 'ungexp-native limit)))
    (#\' (scan-prefix text start 2 'syntax limit))
    (#\` (scan-prefix text start 2 'quasisyntax limit))
    (#\, (if (eqv? (next 2) #\@)
             (scan-prefix text start 3 'unsyntax-splicing limit)
             (scan-prefix text start 2 'unsyntax limit)))
    (#\( (scan-sequence text start (+ start 2) limit 'vector))
    (#\{ (let ((close (string-contains text "}#" (+ start 2) limit)))
           (unless close (splice-failure "unterminated #{ symbol at ~a" start))
           (list 'atom start (+ close 2))))
    (_
     (let ((end (token-end text (+ start 1) limit)))
       (if (and (< end limit) (> end (+ start 1))
                (char=? (string-ref text end) #\())
           (scan-sequence text start (+ end 1) limit 'vector)
           (list 'atom start end))))))

(define (scan-datum text start limit)
  "The node for the datum that starts at START."
  (when (>= start limit) (splice-failure "a form was expected at ~a" start))
  (match (string-ref text start)
    ((or #\( #\[) (scan-sequence text start (+ start 1) limit 'list))
    ((and char (or #\) #\])) (splice-failure "unexpected ~a at ~a" char start))
    (#\" (list 'atom start (string-end text (+ start 1) limit)))
    (#\' (scan-prefix text start 1 'quote limit))
    (#\` (scan-prefix text start 1 'quasiquote limit))
    (#\, (if (looking-at? text (+ start 1) limit "@")
             (scan-prefix text start 2 'unquote-splicing limit)
             (scan-prefix text start 1 'unquote limit)))
    (#\# (scan-hash text start limit))
    (#\; (splice-failure "a comment where a form was expected at ~a" start))
    (_ (list 'atom start (token-end text start limit)))))

;;; --- Nested level -----------------------------------------------------------

(define (spacing? item)
  "Vertical space or a page break: an item the scanner has no node for."
  (and (blank? item) (not (comment? item))))

(define (pair-with-nodes text elements children)
  "ELEMENTS (a form's items) with the scanner node of each, #f for spacing.
   A count or kind that does not match is a splice-failure."
  (let loop ((elements elements) (children children) (pairs '()))
    (cond
     ((null? elements)
      (unless (null? children)
        (splice-failure "the scanner found more elements than were read"))
      (reverse pairs))
     ((spacing? (car elements))
      (loop (cdr elements) children (cons (cons (car elements) #f) pairs)))
     ((null? children)
      (splice-failure "the scanner found fewer elements than were read"))
     (else
      (let ((element (car elements)) (node (car children)))
        (cond
         ((comment? element)
          (unless (and (eq? (node-kind node) 'comment)
                       (string=? (string-trim-right (comment->string element) #\newline)
                                 (substring text (node-start node) (node-end node))))
            (splice-failure "a comment is not where the scanner found it"))
          (loop (cdr elements) (cdr children) (cons (cons element node) pairs)))
         ((eq? (node-kind node) 'comment)
          (splice-failure "the scanner found a comment where a form was read"))
         (else
          (loop (cdr elements) (cdr children) (cons (cons element node) pairs)))))))))

(define (descendable? old new)
  (and (pair? old) (pair? new)
       (proper-list? old) (proper-list? new)
       (not (blank? (car old)))
       (equal? (car old) (car new))))

(define (reprint-edit text node new)
  (list (list (node-start node) (node-end node)
              (print-form new (column-at text (node-start node))))))

(define (nested-edits text node old new)
  "Edits (START END REPLACEMENT) that turn NODE's text, which reads as OLD,
   into text that reads as NEW, touching as little as possible."
  (cond
   ((equal? old new) '())
   ((and (eq? (node-kind node) 'list) (descendable? old new))
    (let ((pairs (pair-with-nodes text old (cadddr node))))
      (cond
       ((= (length old) (length new))
        (if (any (lambda (pair n)
                   (and (not (equal? (car pair) n))
                        (or (not (cdr pair)) (blank? (car pair)) (blank? n))))
                 pairs new)
            (reprint-edit text node new)
            (append-map (lambda (pair n) (nested-edits text (cdr pair) (car pair) n))
                        pairs new)))
       ((insertion-runs old new)
        => (lambda (runs) (or (insertion-edits text node pairs runs)
                              (reprint-edit text node new))))
       (else (reprint-edit text node new)))))
   ((and (eq? (node-kind node) 'prefix)
         (pair? old) (pair? new)
         (eq? (car old) (list-ref node 3)) (eq? (car new) (list-ref node 3))
         (= 2 (length old)) (= 2 (length new)))
    (nested-edits text (list-ref node 4) (cadr old) (cadr new)))
   (else (reprint-edit text node new))))

(define (insertion-runs old new)
  "When OLD is NEW with code elements inserted (never before the head),
   a list of (INDEX . ELEMENTS): ELEMENTS go after OLD's element INDEX.
   Otherwise #f."
  (let loop ((old (cdr old)) (index 0) (new (cdr new)) (runs '()) (run '()))
    (define (flush) (if (null? run) runs (cons (cons index (reverse run)) runs)))
    (cond
     ((null? new) (and (null? old) (reverse (flush))))
     ((and (pair? old) (equal? (car old) (car new)))
      (loop (cdr old) (+ index 1) (cdr new) (flush) '()))
     ((blank? (car new)) #f)
     (else (loop old index (cdr new) runs (cons (car new) run))))))

(define (line-start? text position)
  "Is POSITION the first non-blank character of its line?"
  (let loop ((i (- position 1)))
    (cond ((< i 0) #t)
          ((char=? (string-ref text i) #\newline) #t)
          ((char-whitespace? (string-ref text i)) (loop (- i 1)))
          (else #f))))

(define (insertion-edits text node pairs runs)
  "Edits inserting each run's elements on lines of their own after the
   element they follow, at the column of their neighbour.  #f when there is
   no neighbour to align with."
  (let ((nodes (list->vector (map cdr pairs))))
    (define (next-index index)
      ;; The first element after INDEX that has a node (spacing has none).
      (let loop ((i (+ index 1)))
        (cond ((>= i (vector-length nodes)) #f)
              ((vector-ref nodes i) i)
              (else (loop (+ i 1))))))
    (define (node-at index) (and index (vector-ref nodes index)))
    (let loop ((runs runs) (edits '()))
      (match runs
        (() (reverse edits))
        (((index . elements) . rest)
         (let* ((before   (node-at index))
                (follower (node-at (next-index index)))
                ;; A margin comment after BEFORE stays on BEFORE's line: the
                ;; new elements go after it.
                (margin?  (and before follower
                               (not (eq? (node-kind before) 'comment))
                               (eq? (node-kind follower) 'comment)
                               (not (string-index text #\newline
                                                  (node-end before)
                                                  (node-start follower)))))
                (anchor   (if margin? follower before))
                (after    (node-at (next-index (if margin? (next-index index) index))))
                ;; The element to align under: BEFORE, or, when BEFORE is a
                ;; margin comment, the code element whose line it ends.
                (aligned  (and before
                               (if (and (eq? (node-kind before) 'comment)
                                        (not (line-start? text (node-start before))))
                                   (let back ((i (- index 1)))
                                     (cond ((< i 1) #f)
                                           ((and (node-at i)
                                                 (not (eq? (node-kind (node-at i)) 'comment)))
                                            (node-at i))
                                           (else (back (- i 1)))))
                                   before)))
                (column   (cond ((not before) #f)
                                ((and after (line-start? text (node-start after)))
                                 (column-at text (node-start after)))
                                ((and (> index 0) aligned)
                                 (column-at text (node-start aligned)))
                                (after (column-at text (node-start after)))
                                (else #f))))
           (and column
                (loop rest
                      (cons (list (node-end anchor) (node-end anchor)
                                  (string-concatenate
                                   (map (lambda (element)
                                          (string-append "\n" (make-string column #\space)
                                                         (print-form element column)))
                                        elements)))
                            edits)))))))))

(define (apply-edits text start end edits seam?)
  "TEXT from START to END with EDITS applied.  Overlapping edits are a
   splice-failure.  SEAM? (tests only) moves the first edit's start one
   character right."
  (let* ((sorted (sort edits (lambda (a b) (< (car a) (car b)))))
         (sorted (if (and seam? (pair? sorted))
                     (match sorted
                       (((s e r) . rest) (cons (list (+ s 1) (max e (+ s 1)) r) rest)))
                     sorted)))
    (let loop ((position start) (edits sorted) (pieces '()))
      (match edits
        (()
         (string-concatenate (reverse (cons (substring text position end) pieces))))
        (((edit-start edit-end replacement) . rest)
         (when (or (< edit-start position) (> edit-end end))
           (splice-failure "overlapping replacements at ~a" edit-start))
         (loop edit-end rest
               (cons* replacement (substring text position edit-start) pieces)))))))

;;; Check if a module is in use-modules
(define (has-module? use-modules-expr module)
  (match use-modules-expr
    (('use-modules modules ...)
     (member module modules))
    (_ #f)))

;;; Add a module to use-modules if not present
(define (add-module-to-use-modules use-modules-expr module)
  (match use-modules-expr
    (('use-modules modules ...)
     (if (member module modules)
         use-modules-expr
         `(use-modules ,@modules ,module)))
    (_ use-modules-expr)))

;;; Check if a service is in the services list
(define (service-type-matches? svc target-type)
  (match svc
    (('service type-sym _ ...) (eq? type-sym target-type))
    (('service type-sym) (eq? type-sym target-type))
    (_ #f)))

(define (has-service-type? services-expr target-type)
  (match services-expr
    (('append ('list services ...) rest ...)
     (any (lambda (s) (service-type-matches? s target-type)) services))
    (('list services ...)
     (any (lambda (s) (service-type-matches? s target-type)) services))
    (_ #f)))

(define (has-service? services-expr service-expr)
  (match services-expr
    (('append ('list services ...) rest ...)
     (member service-expr services))
    (('list services ...)
     (member service-expr services))
    (_ #f)))

;;; Add a service to the services field
(define (add-service-to-services services-expr service-expr)
  (match services-expr
    ;; Already using append with a list
    (('append ('list services ...) base-services ...)
     (if (member service-expr services)
         services-expr
         `(append (list ,@services ,service-expr) ,@base-services)))

    ;; Just %base-services - wrap in append
    ('%base-services
     `(append (list ,service-expr) %base-services))

    ;; Just %desktop-services - wrap in append
    ('%desktop-services
     `(append (list ,service-expr) %desktop-services))

    ;; Simple list - add to it
    (('list services ...)
     (if (member service-expr services)
         services-expr
         `(list ,@services ,service-expr)))

    ;; Unknown structure - return as-is
    (_ services-expr)))

;;; Modify the services field in operating-system
(define (modify-os-services os-expr service-expr)
  (match os-expr
    (('operating-system fields ...)
     (let loop ((fields fields)
                (result '()))
       (match fields
         (() `(operating-system ,@(reverse result)))
         ((('services services-expr) rest ...)
          (loop rest
                (cons `(services ,(add-service-to-services services-expr service-expr))
                      result)))
         ((field rest ...)
          (loop rest (cons field result))))))
    (_ os-expr)))

;;; Process all expressions, adding module and service
(define (process-exprs exprs module service-expr)
  (let loop ((exprs exprs)
             (result '())
             (module-added? #f))
    (match exprs
      (() (reverse result))

      ;; Handle use-modules - add our module if needed
      (((and use-mod ('use-modules mods ...)) rest ...)
       (loop rest
             (cons (add-module-to-use-modules use-mod module) result)
             #t))

      ;; Handle operating-system - add our service
      (((and os-expr ('operating-system fields ...)) rest ...)
       (loop rest
             (cons (modify-os-services os-expr service-expr) result)
             module-added?))

      ;; Other expressions - keep as-is
      ((expr rest ...)
       (loop rest (cons expr result) module-added?)))))

;;; ---------------------------------------------------------------------------
;;; Switching to %desktop-services
;;;
;;; %desktop-services is a SUPERSET of %base-services. A config written against
;;; %base-services must instantiate networking itself; once the base becomes
;;; %desktop-services those same services are provided twice, and the build
;;; fails with:
;;;
;;;   guix system: error: more than one target service of type 'dbus'
;;;
;;; A plain sed of %base-services -> %desktop-services therefore produces a
;;; config that cannot build. The duplicates have to be removed from the
;;; explicit list at the same time.
;;;
;;; The subtle case is a service carrying a CONFIGURATION RECORD, e.g.
;;;
;;;   (service network-manager-service-type
;;;            (network-manager-configuration (extra-configuration-files ...)))
;;;
;;; Deleting that outright silently discards the configuration -- for
;;; framework-dual it would drop the DNS block and reintroduce the getaddrinfo
;;; failure of 2026-08-02. Such a service is instead rewritten as a
;;; modify-services clause against the new base, preserving the settings.

;;; Service types %desktop-services already provides, which a %base-services
;;; config commonly lists explicitly.
(define %desktop-provided-services
  '(network-manager-service-type
    wpa-supplicant-service-type
    dbus-root-service-type
    polkit-service-type
    ntp-service-type))

;;; Recursively replace %base-services with %desktop-services.
(define (rewrite-base-services expr)
  (cond
   ((eq? expr '%base-services) '%desktop-services)
   ((pair? expr) (cons (rewrite-base-services (car expr))
                       (rewrite-base-services (cdr expr))))
   (else expr)))

;;; A bare (service TYPE) -- no configuration argument to lose.
(define (bare-duplicate? expr)
  (match expr
    (('service type) (memq type %desktop-provided-services))
    (_ #f)))

;;; A (service TYPE CONFIG) whose CONFIG must be preserved.
(define (configured-duplicate? expr)
  (match expr
    (('service type config) (and (memq type %desktop-provided-services) #t))
    (_ #f)))

;;; Turn (service TYPE (record FIELDS ...)) into a modify-services clause that
;;; inherits the base service's value and applies the same fields.
(define (service->modify-clause expr)
  (match expr
    (('service type (record fields ...))
     `(,type config => (,record (inherit config) ,@fields)))
    (_ #f)))

;;; Rewrite a services expression for %desktop-services.
(define (switch-services-to-desktop services-expr)
  (match services-expr
    (('append ('list services ...) base ...)
     (let* ((keep    (remove (lambda (s)
                               (or (bare-duplicate? s)
                                   (configured-duplicate? s)))
                             services))
            (clauses (filter-map service->modify-clause
                                 (filter configured-duplicate? services)))
            (base*   (rewrite-base-services base)))
       ;; Fold the preserved clauses into an existing modify-services on the
       ;; base if there is one; otherwise wrap the base in a new one.
       ;;
       ;; The decision is taken on the CODE items only.  Matching base* itself
       ;; would be a real bug now that comments are nodes: a single blank line
       ;; inside the append makes base* two items long, the ((single) ...)
       ;; pattern stops matching, and control falls to the catch-all -- which
       ;; drops CLAUSES on the floor, silently discarding the very
       ;; network-manager configuration this function exists to preserve.  The
       ;; rebuild then goes through map-code so the blanks stay put.
       (let ((base-code (filter code? base*)))
         (match base-code
           ((('modify-services base-sym existing ...))
            `(append (list ,@keep)
                     ,@(map-code
                        (lambda (_)
                          `(modify-services ,base-sym ,@clauses ,@existing))
                        base*)))
           ((single)
            (if (null? clauses)
                `(append (list ,@keep) ,@base*)
                `(append (list ,@keep)
                         ,@(map-code
                            (lambda (s) `(modify-services ,s ,@clauses))
                            base*))))
           (_ `(append (list ,@keep) ,@base*))))))

    ;; Bare %base-services with no explicit list -- nothing to de-duplicate.
    ('%base-services '%desktop-services)

    (_ (rewrite-base-services services-expr))))

(define (switch-os-to-desktop os-expr)
  (match os-expr
    (('operating-system fields ...)
     `(operating-system
       ,@(map (lambda (field)
                (match field
                  (('services services-expr)
                   `(services ,(switch-services-to-desktop services-expr)))
                  (_ field)))
              fields)))
    (_ os-expr)))

(define (cmd-switch-to-desktop config-file)
  ;; %desktop-services is exported by (gnu services desktop). Rewriting the base
  ;; without importing that module leaves a config that fails with
  ;; "%desktop-services: unbound variable" -- so the module goes in here rather
  ;; than relying on a subsequent add-service call to bring it along.
  (let* ((exprs (read-config config-file))
         (desktop-module '(gnu services desktop))
         (modified (map (lambda (expr)
                          (match expr
                            (('use-modules _ ...)
                             (add-module-to-use-modules expr desktop-module))
                            (('operating-system _ ...) (switch-os-to-desktop expr))
                            (_ expr)))
                        exprs)))
    (write-config modified config-file)
    (display "Switched to %desktop-services\n")))

;;; Main command handlers
(define (cmd-add-service config-file module-name service-expr-str)
  (let* ((exprs (read-config config-file))
         (service-expr (call-with-input-string service-expr-str read))
         (module (call-with-input-string module-name read))
         (modified-exprs (process-exprs exprs module service-expr)))
    (write-config modified-exprs config-file)
    (display "Service added successfully\n")))

(define (cmd-check-service config-file service-type)
  (let ((exprs (read-config config-file))
        (target-service `(service ,(string->symbol service-type))))
    (let loop ((exprs exprs))
      (match exprs
        (() (display "no\n") (exit 1))

        ;; Found operating-system with services
        ((('operating-system fields ...) rest ...)
         (let ((services-field (assoc 'services
                                      (filter-map (lambda (f)
                                                    (match f
                                                      (('services val) (cons 'services val))
                                                      (_ #f)))
                                                  fields))))
           (if (and services-field
                    (has-service? (cdr services-field) target-service))
               (begin
                 (display "yes\n")
                 (exit 0))
               (loop rest))))

        ;; Not an operating-system, keep looking
        ((_ rest ...)
         (loop rest))))))

;;; ---------------------------------------------------------------------------
;;; First-boot preferences: host name, timezone, login shell
;;;
;;; oracle/image/oracle-image.scm bakes (host-name "guix-oracle") and
;;; (timezone "America/New_York") into the image.  That was correct while every
;;; user built their own image; it stops being correct the moment ONE image is
;;; published for everyone, because you cannot bake a stranger's timezone.  So
;;; the preferences move out of the build and into first boot, and these
;;; subcommands are what oracle/postinstall/preferences.scm calls to apply them.
;;;
;;; Everything below the CLI layer is a pure function from S-expression to
;;; S-expression.  That is not stylistic: it is what lets
;;; oracle/tests/test-oracle-preferences.scm assert on the transformation
;;; directly, offline, without a config file, a guix, or a network.
;;;
;;; A sed-based path is deliberately absent.  One was removed on 2026-08-03 in
;;; 954bb8b and must not come back -- `s/(host-name ...)/.../` cannot tell the
;;; field from the same text inside a comment or a string, and the failure mode
;;; is a config that no longer parses on a machine reachable only by SSH.

;;; --- Generic record-form field access ---------------------------------------
;;;
;;; Both (operating-system (field value) ...) and (user-account (field value) ...)
;;; are the same shape, so one set of accessors serves both.
;;;
;;; These are comment-safe for a structural reason worth stating, because it is
;;; what everything below relies on: a <comment> or <vertical-space> node is a
;;; RECORD, not a pair, so field-name returns #f for it.  Every lookup here is
;;; driven by field-name, so comments are invisible to inspection and untouched
;;; by rewriting, without a single explicit test for them.

(define (field-name field)
  "Return the field name of a (NAME VALUE) form, or #f if FIELD is not one."
  (match field
    (((? symbol? name) . _) name)
    (_ #f)))

(define (record-has-field? record name)
  (and (pair? record)
       (any (lambda (f) (eq? (field-name f) name)) (cdr record))))

(define (record-field-ref record name)
  "Return the value of field NAME in RECORD, or #f when it is absent.
   Callers that must distinguish an absent field from a #f value use
   record-has-field? first."
  (if (pair? record)
      (let loop ((fields (cdr record)))
        (cond ((not (pair? fields)) #f)
              ((eq? (field-name (car fields)) name)
               (match (car fields) ((_ value) value) (_ #f)))
              (else (loop (cdr fields)))))
      #f))

(define (record-field-set record name value)
  "Return RECORD with field NAME set to VALUE.

   An absent field is INSERTED rather than ignored.  Silently returning the
   record unchanged would report success while changing nothing, which on a
   remote machine is discovered only after a reconfigure that did not do what
   was asked."
  (if (record-has-field? record name)
      (cons (car record)
            (map (lambda (f)
                   (if (eq? (field-name f) name) (list name value) f))
                 (cdr record)))
      (cons (car record) (cons (list name value) (cdr record)))))

(define (record-field-remove record name)
  (cons (car record)
        (remove (lambda (f) (eq? (field-name f) name)) (cdr record))))

;;; --- Walking the configuration ----------------------------------------------

(define (operating-system-form? expr)
  (match expr (('operating-system _ ...) #t) (_ #f)))

(define (user-account-form? expr)
  (match expr (('user-account _ ...) #t) (_ #f)))

(define (collect-forms pred expr)
  "Every subform of EXPR satisfying PRED, outermost first."
  (cond ((pred expr) (list expr))
        ((pair? expr) (append (collect-forms pred (car expr))
                              (collect-forms pred (cdr expr))))
        (else '())))

(define (replace-form expr target replacement)
  "EXPR with every subform equal? to TARGET replaced by REPLACEMENT."
  (cond ((equal? expr target) replacement)
        ((pair? expr) (cons (replace-form (car expr) target replacement)
                            (replace-form (cdr expr) target replacement)))
        (else expr)))

(define (map-operating-systems proc exprs)
  "Apply PROC to every (operating-system ...) form anywhere in EXPRS.

   Searched recursively rather than only at top level, because a config may
   bind it -- (define %system (operating-system ...)) -- instead of ending in
   it.  Finding none is an error, not a no-op."
  (let ((seen 0))
    (define (walk expr)
      (cond ((operating-system-form? expr)
             (set! seen (+ seen 1))
             (proc expr))
            ((pair? expr) (cons (walk (car expr)) (walk (cdr expr))))
            (else expr)))
    (let ((result (map walk exprs)))
      (when (zero? seen)
        (throw 'config-edit-error
               "no (operating-system ...) form found in the configuration"))
      result)))

;;; --- Host name and timezone -------------------------------------------------

(define (set-os-host-name os-expr host-name)
  (record-field-set os-expr 'host-name host-name))

(define (set-os-timezone os-expr timezone)
  (record-field-set os-expr 'timezone timezone))

;;; --- Login shell ------------------------------------------------------------
;;;
;;; NAME PACKAGE BINARY MODULE.
;;;
;;; bash has no package and no binary on purpose.  It is already the default, so
;;; the correct representation of "I want bash" is the ABSENCE of a shell field,
;;; not (shell (file-append bash "/bin/bash")): writing the field pins one
;;; particular bash store path into the account for no benefit, and it is the
;;; thing that has to be undone if the user later changes their mind.
;;;
;;; Every other shell carries its package and its module, because
;;; (file-append zsh "/bin/zsh") is only meaningful if zsh is (a) a bound
;;; variable, which needs (gnu packages shells) imported, and (b) actually in
;;; the system closure, which needs it in the packages field.  Miss either and
;;; the account gets a login shell that does not exist -- on a machine whose
;;; only access path is SSH, which runs that shell.
(define %login-shells
  '(("bash" #f   #f          #f)
    ("zsh"  zsh  "/bin/zsh"  (gnu packages shells))
    ("fish" fish "/bin/fish" (gnu packages shells))))

(define (login-shell-names)
  (map car %login-shells))

(define (login-shell-spec name)
  (or (assoc name %login-shells)
      (throw 'config-edit-error
             (string-append "unknown login shell \"" name
                            "\"; choose one of: "
                            (string-join (login-shell-names) ", ")))))

(define (select-user-account accounts user-name)
  "Pick the account whose shell is to be set.

   Matching on the literal name handles (name \"guix\").  It cannot handle
   (name %user-name), which is what oracle-image.scm writes and therefore what
   /run/current-system/configuration.scm contains -- the value is a symbol, not
   the string the user typed.  A config with exactly one user-account is
   unambiguous regardless, so that is the fallback.  Anything genuinely
   ambiguous is refused rather than guessed."
  (let ((named (filter (lambda (a) (equal? (record-field-ref a 'name) user-name))
                       accounts)))
    (cond
     ((= 1 (length named)) (car named))
     ((> (length named) 1)
      (throw 'config-edit-error
             (string-append "several user-account forms are named \""
                            user-name "\"; refusing to guess which to edit")))
     ((= 1 (length accounts)) (car accounts))
     ((null? accounts)
      (throw 'config-edit-error
             "no (user-account ...) form found in the configuration"))
     (else
      (throw 'config-edit-error
             (string-append "found " (number->string (length accounts))
                            " user-account forms and none is named \""
                            user-name "\"; set the shell field by hand"))))))

(define (add-package-to-packages packages-expr package)
  "Add PACKAGE to a packages field value, preserving whatever shape it has.

   PACKAGE may be a symbol (zsh) or an expression such as
   (specification->package \"emacs\"), so presence is tested with member
   (equal?), not memq: two readings of the same expression are never eq?,
   and memq would add a second copy on every run.  The same procedure serves
   the firmware field, whose values take the same shapes."
  (match packages-expr
    (('append ('list items ...) rest ...)
     (if (member package items)
         packages-expr
         `(append (list ,@items ,package) ,@rest)))
    (('list items ...)
     (if (member package items) packages-expr `(list ,@items ,package)))
    ;; `base' is guarded with code? because it is the improper-list tail: an
    ;; unguarded `items ... base' binds BASE to a trailing comment node, and
    ;; the rebuild would then move the real base into the middle of the list
    ;; and leave a <comment> record as the tail.  A trailing comment instead
    ;; falls through to the catch-all below, which is merely a different shape,
    ;; not a broken one.
    (('cons* items ... (? code? base))
     (if (member package items) packages-expr `(cons* ,@items ,package ,base)))
    (('cons item base)
     (if (equal? item package) packages-expr `(cons* ,item ,package ,base)))
    ((? symbol? base) `(append (list ,package) ,base))
    (_ `(append (list ,package) ,packages-expr))))

(define (add-package-to-os os-expr package)
  (if (record-has-field? os-expr 'packages)
      (record-field-set os-expr 'packages
                        (add-package-to-packages
                         (record-field-ref os-expr 'packages) package))
      ;; An absent packages field means the default, which is %base-packages.
      (record-field-set os-expr 'packages `(append (list ,package) %base-packages))))

(define (set-os-login-shell os-expr user-name shell-name)
  "Return OS-EXPR with USER-NAME's login shell set to SHELL-NAME.

   Pure, and deliberately does both halves of the job: the shell field on the
   account and the package in the system closure.  Splitting them into two
   functions is how you end up shipping one without the other."
  (let* ((spec     (login-shell-spec shell-name))
         (package  (list-ref spec 1))
         (binary   (list-ref spec 2))
         (accounts (collect-forms user-account-form? os-expr))
         (target   (select-user-account accounts user-name))
         (edited   (if package
                       (record-field-set target 'shell
                                         `(file-append ,package ,binary))
                       (record-field-remove target 'shell)))
         (result   (replace-form os-expr target edited)))
    (if package
        (add-package-to-os result package)
        result)))

;;; --- Module imports ---------------------------------------------------------

(define (config-has-module? exprs module)
  (any (lambda (e)
         (match e
           (('use-modules mods ...) (and (member module mods) #t))
           (_ #f)))
       exprs))

(define (ensure-module exprs module)
  "Ensure MODULE is imported, so a package variable it exports is bound.
   Without this, (file-append zsh ...) fails with 'zsh: unbound variable' and
   the reconfigure aborts before it changes anything -- noisy, but only after
   the user has waited for it."
  (if (config-has-module? exprs module)
      exprs
      (let loop ((rest exprs) (acc '()) (added? #f))
        (cond
         ((null? rest)
          (if added?
              (reverse acc)
              ;; No use-modules form at all: add one ahead of everything else.
              (cons `(use-modules ,module) (reverse acc))))
         ((and (not added?)
               (match (car rest) (('use-modules _ ...) #t) (_ #f)))
          (loop (cdr rest)
                (cons (add-module-to-use-modules (car rest) module) acc)
                #t))
         (else (loop (cdr rest) (cons (car rest) acc) added?))))))

;;; --- Whole-config transformations (pure) ------------------------------------

(define (config-set-host-name exprs host-name)
  (map-operating-systems (lambda (os) (set-os-host-name os host-name)) exprs))

(define (config-set-timezone exprs timezone)
  (map-operating-systems (lambda (os) (set-os-timezone os timezone)) exprs))

(define (config-set-login-shell exprs user-name shell-name)
  (let* ((spec   (login-shell-spec shell-name))
         (module (list-ref spec 3))
         (edited (map-operating-systems
                  (lambda (os) (set-os-login-shell os user-name shell-name))
                  exprs)))
    (if module (ensure-module edited module) edited)))

(define (config-has-gips-service? exprs)
  "Check whether any operating-system in EXPRS contains gips-service-type."
  (any (lambda (expr)
         (match expr
           (('operating-system fields ...)
            (any (lambda (f)
                   (match f
                     (('services services-expr)
                      (has-service-type? services-expr 'gips-service-type))
                     (_ #f)))
                 fields))
           (_ #f)))
       (filter code? exprs)))

(define (config-add-gips-service exprs . maybe-config)
  "Pure transform: ensure (gips service) is imported and (service gips-service-type ...)
   is added to operating-system services without corrupting comments or duplicate entries."
  (let* ((service-expr (if (and (pair? maybe-config) (car maybe-config))
                           `(service gips-service-type ,(car maybe-config))
                           `(service gips-service-type)))
         (gips-module '(gips service)))
    (if (config-has-gips-service? exprs)
        exprs
        (let ((with-module (ensure-module exprs gips-module)))
          (map-operating-systems
           (lambda (os)
             (modify-os-services os service-expr))
           with-module)))))

;;; --- Packages and firmware (the customize menus) ----------------------------
;;;
;;; These replace text edits the menus used to make with sed.  The sed
;;; versions matched one literal spelling -- "(packages %base-packages)", a
;;; line starting "(operating-system" -- and did nothing (while reporting
;;; success) on any other shape, inserted a second firmware field when one
;;; was already there, and placed an import after the line holding
;;; "(use-modules", which on the one-line (use-modules (gnu)) the installer
;;; writes is outside the form.

(define (config-add-packages exprs packages)
  "Pure transform: add each of PACKAGES (expressions such as
   (specification->package \"emacs\")) not already present to the packages
   field of every operating-system, keeping the field's shape.  An absent
   field means %base-packages (see add-package-to-os)."
  (map-operating-systems
   (lambda (os) (fold (lambda (package os) (add-package-to-os os package))
                      os packages))
   exprs))

(define (add-firmware-to-os os-expr package)
  "Add PACKAGE to OS-EXPR's firmware field.

   An absent field becomes (list PACKAGE).  That REPLACES the default
   (%base-firmware) rather than extending it; it is what the menus' firmware
   option always wrote, and is kept so the option writes the same field it
   did.  A present field is extended the way a packages field is, so there is
   never a second firmware field."
  (if (record-has-field? os-expr 'firmware)
      (record-field-set os-expr 'firmware
                        (add-package-to-packages
                         (record-field-ref os-expr 'firmware) package))
      (record-field-set os-expr 'firmware `(list ,package))))

(define (config-add-firmware exprs module package)
  "Pure transform: import MODULE (inside the use-modules form) and add
   PACKAGE to the firmware field of every operating-system."
  (map-operating-systems (lambda (os) (add-firmware-to-os os package))
                         (ensure-module exprs module)))

;;; --- CLI layer --------------------------------------------------------------

(define (run-config-edit config-file transform)
  "Apply TRANSFORM to CONFIG-FILE's forms and write the result back.

   Two properties matter here.  TRANSFORM runs to completion before anything is
   written, so a refusal leaves the file byte-for-byte as it was.  And a
   transform that changes nothing writes nothing -- re-running with the value
   already in place must not reformat the user's file as a side effect."
  (let* ((original (read-config config-file))
         (edited   (transform original)))
    (if (equal? original edited)
        (display "[OK] Already set; configuration left untouched\n")
        (begin
          (write-config edited config-file)
          (display "[OK] Configuration updated\n")))))

(define (guarded thunk)
  "Turn a config-edit-error into an ASCII [ERROR] line and exit 1."
  (catch 'config-edit-error
    thunk
    (lambda (key message)
      (display (string-append "[ERROR] " message "\n") (current-error-port))
      (exit 1))))

(define (host-name-label? name)
  "Is NAME one RFC 1123 label: 1 to 63 ASCII letters, digits and hyphens,
   not starting or ending with a hyphen?  The same rule as valid-host-name?
   in oracle/postinstall/preferences.scm."
  (and (string? name)
       (<= 1 (string-length name) 63)
       (not (string-prefix? "-" name))
       (not (string-suffix? "-" name))
       (string-every (lambda (c)
                       (or (char<=? #\a c #\z) (char<=? #\A c #\Z)
                           (char<=? #\0 c #\9) (char=? c #\-)))
                     name)))

(define (cmd-set-host-name config-file host-name)
  (unless (host-name-label? host-name)
    (display (string-append "[ERROR] not a valid host name: " host-name "\n")
             (current-error-port))
    (exit 1))
  (guarded (lambda ()
             (run-config-edit config-file
                              (lambda (exprs)
                                (config-set-host-name exprs host-name))))))

(define (cmd-set-timezone config-file timezone)
  (guarded (lambda ()
             (run-config-edit config-file
                              (lambda (exprs)
                                (config-set-timezone exprs timezone))))))

(define (cmd-set-login-shell config-file user-name shell-name)
  (guarded (lambda ()
             (run-config-edit config-file
                              (lambda (exprs)
                                (config-set-login-shell exprs user-name
                                                        shell-name))))))

(define (cmd-add-gips-service config-file . maybe-config-str)
  (guarded (lambda ()
             (let ((custom-config (if (pair? maybe-config-str)
                                      (call-with-input-string (car maybe-config-str) read)
                                      #f)))
               (run-config-edit config-file
                                (lambda (exprs)
                                  (if custom-config
                                      (config-add-gips-service exprs custom-config)
                                      (config-add-gips-service exprs))))))))

(define (read-one-expression text)
  "TEXT read as exactly one expression.  Anything else is refused: `read'
   alone would take the first expression of \"a b\" and silently drop the
   rest, so a quoting mistake in a caller would edit the config with half
   of what was meant."
  (call-with-input-string text
    (lambda (port)
      (let* ((expr (catch #t (lambda () (read port)) (lambda _ (eof-object))))
             (rest (catch #t (lambda () (read port)) (lambda _ #f))))
        (if (and (not (eof-object? expr)) (eof-object? rest))
            expr
            (throw 'config-edit-error
                   (string-append "not exactly one expression: " text)))))))

(define (cmd-add-packages config-file package-strs)
  (guarded (lambda ()
             (let ((packages (map read-one-expression package-strs)))
               (run-config-edit config-file
                                (lambda (exprs)
                                  (config-add-packages exprs packages)))))))

(define (cmd-add-firmware config-file module-str package-str)
  (guarded (lambda ()
             (let ((module (read-one-expression module-str))
                   (package (read-one-expression package-str)))
               (run-config-edit config-file
                                (lambda (exprs)
                                  (config-add-firmware exprs module package)))))))

(define (cmd-check-gips-service config-file)
  (let* ((exprs (read-config config-file))
         (has?  (config-has-gips-service? exprs)))
    (if has?
        (begin (display "yes\n") (exit 0))
        (begin (display "no\n") (exit 1)))))

;;; Main entry point
(define (main args)
  (match args
    ((_ "add-service" config-file module-name service-expr)
     (cmd-add-service config-file module-name service-expr))

    ;; Only the startup check above; reaching here means it passed.
    ((_ "probe")
     (exit 0))

    ((_ "check-service" config-file service-type)
     (cmd-check-service config-file service-type))

    ((_ "add-gips-service" config-file)
     (cmd-add-gips-service config-file))

    ((_ "add-gips-service" config-file config-expr-str)
     (cmd-add-gips-service config-file config-expr-str))

    ((_ "check-gips-service" config-file)
     (cmd-check-gips-service config-file))

    ((_ "has-gips-service" config-file)
     (cmd-check-gips-service config-file))

    ((_ "switch-to-desktop" config-file)
     (cmd-switch-to-desktop config-file))

    ((_ "set-host-name" config-file host-name)
     (cmd-set-host-name config-file host-name))

    ((_ "set-timezone" config-file timezone)
     (cmd-set-timezone config-file timezone))

    ((_ "set-login-shell" config-file user-name shell-name)
     (cmd-set-login-shell config-file user-name shell-name))

    ((_ "add-packages" config-file package-exprs ..1)
     (cmd-add-packages config-file package-exprs))

    ((_ "add-firmware" config-file module-name package)
     (cmd-add-firmware config-file module-name package))

    (_
     (display "Usage:\n")
     (display "  guile-config-helper.scm probe\n")
     (display "  guile-config-helper.scm add-service CONFIG-FILE MODULE SERVICE-EXPR\n")
     (display "  guile-config-helper.scm check-service CONFIG-FILE SERVICE-TYPE\n")
     (display "  guile-config-helper.scm add-gips-service CONFIG-FILE [CONFIG-EXPR]\n")
     (display "  guile-config-helper.scm check-gips-service CONFIG-FILE\n")
     (display "  guile-config-helper.scm switch-to-desktop CONFIG-FILE\n")
     (display "  guile-config-helper.scm set-host-name CONFIG-FILE HOST-NAME\n")
     (display "  guile-config-helper.scm set-timezone CONFIG-FILE TIMEZONE\n")
     (display "  guile-config-helper.scm set-login-shell CONFIG-FILE USER SHELL\n")
     (display "  guile-config-helper.scm add-packages CONFIG-FILE PACKAGE-EXPR...\n")
     (display "  guile-config-helper.scm add-firmware CONFIG-FILE MODULE PACKAGE\n")
     (exit 1))))

(main (command-line))
