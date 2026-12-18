#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; test-oracle-capacity-sample.scm --- offline tests for the capacity sampler.
;;;
;;; Guile per the language policy; the thing under test is a Guile file.
;;;
;;; OFFLINE by design, like test-oracle-capacity.scm: no OCI account, no oci
;;; CLI, no network, no guix.  oracle/scripts/oci-capacity-sample.scm is a
;;; SCRIPT (it loads oci-common.scm and runs main at the bottom), so this file
;;; reads its top-level forms and evaluates only the named pure definitions.
;;; The production script carries no test hook.
;;;
;;; Fixtures (oracle/tests/fixtures/capacity-sample/):
;;;   status-*.txt   the three availability-status values the CLI's model
;;;                  documents, as --raw-output prints them
;;;   cli-error.txt  a ServiceError in the CLI's documented printed form (NOT
;;;                  a captured transcript); it names a fake tenancy OCID so
;;;                  the redaction is exercised
;;;   samples.csv    32 rows over 2026-12-19 (Sat) and 2026-12-20 (Sun) UTC,
;;;                  every 3 hours, two domains.  AD-1 is AVAILABLE at
;;;                  19th 06/09/12 (the known 3-sample streak) and 20th 09;
;;;                  AD-2 is AVAILABLE at 19th 09 and ERROR at 20th 21.
;;;
;;; What these tests CANNOT cover: the live CLI call, the real wording of a
;;; live error, the loop's sleep and --until handling, or file appends.
;;;
;;; Run: guile --no-auto-compile -s oracle/tests/test-oracle-capacity-sample.scm
;;; Exits 0 if every check passes, 1 otherwise.

(use-modules (ice-9 format)
             (ice-9 rdelim)
             (ice-9 textual-ports)
             (srfi srfi-1))

(define (absolute path)
  "Resolve PATH against the working directory if it is not already absolute."
  (if (string-prefix? "/" path)
      path
      (string-append (getcwd) "/" path)))

(define script-directory (absolute (dirname (car (command-line)))))
(define repository-root (dirname (dirname script-directory)))
(define sampler-script
  (string-append repository-root "/oracle/scripts/oci-capacity-sample.scm"))
(define this-file
  (string-append repository-root "/oracle/tests/test-oracle-capacity-sample.scm"))
(define fixture-directory
  (string-append repository-root "/oracle/tests/fixtures/capacity-sample"))

(define (fixture name)
  "Contents of fixture NAME as a string."
  (call-with-input-file (string-append fixture-directory "/" name) get-string-all))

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

;;; ---------------------------------------------------------------------
;;; Selective loading (same technique as test-oracle-capacity.scm)

(define (definition-name form)
  "The symbol defined by top-level FORM, or #f if FORM is not a define."
  (and (pair? form)
       (eq? (car form) 'define)
       (pair? (cdr form))
       (let ((target (cadr form)))
         (cond ((symbol? target) target)
               ((pair? target) (car target))
               (else #f)))))

(define (load-definitions file wanted)
  "Evaluate only FILE's top-level definitions named in WANTED; return the
names evaluated so a rename fails loudly instead of skipping tests."
  (call-with-input-file file
    (lambda (port)
      (let loop ((loaded '()))
        (let ((form (read port)))
          (if (eof-object? form)
              (reverse loaded)
              (let ((name (definition-name form)))
                (if (and name (memq name wanted))
                    (begin
                      (eval form (current-module))
                      (loop (cons name loaded)))
                    (loop loaded)))))))))

(format #t "\x1b[1;34mTesting OCI capacity sampler\x1b[0m\n")
(format #t "  Script: ~a\n\n" sampler-script)

(define wanted-definitions
  '(%capacity-csv-header %capacity-csv-field-count %capacity-statuses
    %capacity-note-limit %capacity-weekday-names %capacity-weekday-order
    redact-ocids csv-escape-field format-sample-row parse-csv-line
    json-line-value one-line-error classify-capacity-output
    short-domain-name status-line
    days-from-civil parse-utc-timestamp format-utc-timestamp format-offset
    format-time-at hour-of-day weekday-of
    sample-epoch sample-domain sample-status fields->sample
    csv-lines->samples tally share-text bucket-samples hour-buckets
    weekday-buckets longest-available-streak
    render-table render-tables render-section render-report))

(define loaded-definitions (load-definitions sampler-script wanted-definitions))

(check "every pure definition is present in oci-capacity-sample.scm"
       (= (length loaded-definitions) (length wanted-definitions))
       (format #f "missing: ~s" (lset-difference eq? wanted-definitions
                                                 loaded-definitions)))

(when (< (length loaded-definitions) (length wanted-definitions))
  (format #t "\n\x1b[0;31mCannot continue without every definition.\x1b[0m\n")
  (exit 1))

;;; ---------------------------------------------------------------------
;;; 1. Row format and parser round trip

(define plain-row
  (format-sample-row "2026-12-18T22:09:14Z" "us-ashburn-1" "Abcd:US-ASHBURN-AD-1"
                     "VM.Standard.A1.Flex" "2" "12" "OUT_OF_HOST_CAPACITY" ""))

(check "a plain row is the eight columns joined by commas"
       (string=? plain-row
                 (string-append "2026-12-18T22:09:14Z,us-ashburn-1,"
                                "Abcd:US-ASHBURN-AD-1,VM.Standard.A1.Flex,2,12,"
                                "OUT_OF_HOST_CAPACITY,"))
       plain-row)

(check "the header names the eight columns in row order"
       (equal? (parse-csv-line %capacity-csv-header)
               '("timestamp_utc" "region" "availability_domain" "shape"
                 "ocpus" "memory_gb" "status" "note"))
       %capacity-csv-header)

(define awkward-note "code: a \"quoted\", comma\nand a second line")
(define awkward-row
  (format-sample-row "2026-12-18T22:09:14Z" "us-ashburn-1" "Abcd:US-ASHBURN-AD-2"
                     "VM.Standard.A1.Flex" "2" "12" "ERROR" awkward-note))

(check "a note with a comma and quotes is quoted, and the row stays one line"
       (and (not (string-index awkward-row #\newline))
            (string-suffix? "\"code: a \"\"quoted\"\", comma and a second line\""
                            awkward-row))
       awkward-row)

(check "parse-csv-line round-trips a quoted note (newline flattened)"
       (equal? (parse-csv-line awkward-row)
               (list "2026-12-18T22:09:14Z" "us-ashburn-1" "Abcd:US-ASHBURN-AD-2"
                     "VM.Standard.A1.Flex" "2" "12" "ERROR"
                     "code: a \"quoted\", comma and a second line"))
       (format #f "~s" (parse-csv-line awkward-row)))

(check "parse-csv-line round-trips a plain row with an empty note"
       (= (length (parse-csv-line plain-row)) %capacity-csv-field-count)
       (format #f "~s" (parse-csv-line plain-row)))

(check "an OCID in a note never reaches the row"
       (let ((row (format-sample-row "t" "r" "d" "s" "2" "12" "ERROR"
                                     "no such ocid1.tenancy.oc1..aaaasecret here")))
         (and (not (string-contains row "aaaasecret"))
              (string-contains row "ocid1.<redacted>")))
       "")

;;; ---------------------------------------------------------------------
;;; 2. Classifier

(define (classified output status)
  "classify-capacity-output's two values as a list."
  (call-with-values (lambda () (classify-capacity-output output status)) list))

(check "AVAILABLE fixture classifies as AVAILABLE"
       (equal? (classified (fixture "status-available.txt") 0) '("AVAILABLE" ""))
       (format #f "~s" (classified (fixture "status-available.txt") 0)))

(check "OUT_OF_HOST_CAPACITY fixture classifies verbatim"
       (equal? (classified (fixture "status-out-of-host-capacity.txt") 0)
               '("OUT_OF_HOST_CAPACITY" ""))
       (format #f "~s" (classified (fixture "status-out-of-host-capacity.txt") 0)))

(check "HARDWARE_NOT_SUPPORTED fixture classifies verbatim"
       (equal? (classified (fixture "status-hardware-not-supported.txt") 0)
               '("HARDWARE_NOT_SUPPORTED" ""))
       (format #f "~s" (classified (fixture "status-hardware-not-supported.txt") 0)))

(define error-result (classified (fixture "cli-error.txt") 1))

(check "a failed call classifies as ERROR with code: message as the note"
       (and (string=? (first error-result) "ERROR")
            (string-prefix? "NotAuthorizedOrNotFound: Authorization failed"
                            (second error-result)))
       (format #f "~s" error-result))

(check "the error note redacts the tenancy OCID and stays one short line"
       (and (not (string-contains (second error-result) "aaaaaaaaexample"))
            (string-contains (second error-result) "ocid1.<redacted>")
            (not (string-index (second error-result) #\newline))
            (<= (string-length (second error-result)) %capacity-note-limit))
       (second error-result))

(check "a failed call with no output still yields a note naming the exit"
       (equal? (classified "" 2) '("ERROR" "oci exited 2 with no output"))
       (format #f "~s" (classified "" 2)))

(check "a successful reply with an empty or None status is ERROR, not data"
       (and (string=? (first (classified "" 0)) "ERROR")
            (string=? (first (classified "None\n" 0)) "ERROR"))
       "")

(check "an undocumented status is kept verbatim"
       (equal? (classified "SOME_FUTURE_STATUS\n" 0) '("SOME_FUTURE_STATUS" ""))
       (format #f "~s" (classified "SOME_FUTURE_STATUS\n" 0)))

(check "a warning line before the status does not hide it"
       (equal? (classified "WARNING: something advisory\nAVAILABLE\n" 0)
               '("AVAILABLE" ""))
       (format #f "~s" (classified "WARNING: something advisory\nAVAILABLE\n" 0)))

(check "terminal lines are ASCII [OK]/[WARN]/[ERROR] with a short domain"
       (and (string=? (status-line "Abcd:US-ASHBURN-AD-1" "AVAILABLE" "")
                      "[OK] AD-1 AVAILABLE")
            (string=? (status-line "Abcd:US-ASHBURN-AD-2" "OUT_OF_HOST_CAPACITY" "")
                      "[WARN] AD-2 OUT_OF_HOST_CAPACITY")
            (string=? (status-line "Abcd:US-ASHBURN-AD-3" "ERROR" "boom")
                      "[ERROR] AD-3 boom"))
       "")

;;; ---------------------------------------------------------------------
;;; 3. Time parsing and bucketing at two offsets

;; 2026-12-19T00:00:00Z, cross-checked with `date -u -d 2026-12-19 +%s'.
(check "parse-utc-timestamp matches date(1) for 2026-12-19T00:00:00Z"
       (eqv? (parse-utc-timestamp "2026-12-19T00:00:00Z") 1797638400)
       (format #f "~s" (parse-utc-timestamp "2026-12-19T00:00:00Z")))

(check "format-utc-timestamp inverts parse-utc-timestamp"
       (string=? (format-utc-timestamp (parse-utc-timestamp "2026-12-26T13:45:07Z"))
                 "2026-12-26T13:45:07Z")
       "")

(check "malformed timestamps parse as #f"
       (not (or (parse-utc-timestamp "2026-12-19")
                (parse-utc-timestamp "2026-13-19T00:00:00Z")
                (parse-utc-timestamp "yesterday")))
       "")

(define nine-utc (parse-utc-timestamp "2026-12-19T09:00:00Z"))
(define midnight-utc (parse-utc-timestamp "2026-12-19T00:00:00Z"))
(define pst (* -8 3600))

(check "hour buckets: 09:00Z is hour 9 at UTC and hour 1 at UTC-08:00"
       (and (= (hour-of-day nine-utc 0) 9) (= (hour-of-day nine-utc pst) 1))
       "")

(check "weekday buckets: 2026-12-19 00:00Z is Saturday at UTC, Friday at UTC-08:00"
       (and (= (weekday-of midnight-utc 0) 6) (= (weekday-of midnight-utc pst) 5))
       "")

(check "format-offset names the offset"
       (and (string=? (format-offset 0) "UTC+00:00")
            (string=? (format-offset pst) "UTC-08:00")
            (string=? (format-offset 19800) "UTC+05:30"))
       "")

(define-values (samples skipped)
  (csv-lines->samples (string-split (fixture "samples.csv") #\newline)))

(check "the fixture CSV parses to 32 samples, none skipped"
       (and (= (length samples) 32) (= skipped 0))
       (format #f "samples ~a skipped ~a" (length samples) skipped))

(check "a malformed line is counted, not silently dropped"
       (call-with-values
           (lambda () (csv-lines->samples (list %capacity-csv-header "garbage,row" "")))
         (lambda (parsed bad) (and (null? parsed) (= bad 1))))
       "")

(define utc-hours (hour-buckets samples 0))
(define pst-hours (hour-buckets samples pst))
(define utc-days (weekday-buckets samples 0))
(define pst-days (weekday-buckets samples pst))

(check "UTC hour 09: 4 samples, 0 errors, 3 AVAILABLE"
       (equal? (vector-ref utc-hours 9) '(4 0 3))
       (format #f "~s" (vector-ref utc-hours 9)))

(check "UTC-08:00 hour 01 holds the same 09:00Z samples"
       (equal? (vector-ref pst-hours 1) '(4 0 3))
       (format #f "~s" (vector-ref pst-hours 1)))

(check "UTC hour 01 has no samples"
       (equal? (vector-ref utc-hours 1) '(0 0 0))
       (format #f "~s" (vector-ref utc-hours 1)))

(check "UTC weekdays: Saturday 16 samples / 4 AVAILABLE, Sunday 16 / 1 error / 1"
       (and (equal? (vector-ref utc-days 6) '(16 0 4))
            (equal? (vector-ref utc-days 0) '(16 1 1))
            (equal? (vector-ref utc-days 5) '(0 0 0)))
       (format #f "~s" utc-days))

(check "UTC-08:00 weekdays: Friday gains the first 3 slots (6 samples, 1 AVAILABLE)"
       (and (equal? (vector-ref pst-days 5) '(6 0 1))
            (equal? (vector-ref pst-days 6) '(16 0 3))
            (equal? (vector-ref pst-days 0) '(10 1 1)))
       (format #f "~s" pst-days))

;;; ---------------------------------------------------------------------
;;; 4. Streaks

(define (domain-samples suffix)
  "The fixture samples of the domain ending in SUFFIX."
  (filter (lambda (s) (string-suffix? suffix (sample-domain s))) samples))

(define ad1-streak (longest-available-streak (domain-samples "AD-1")))

(check "AD-1's longest AVAILABLE streak is 3 samples, 19th 06:00Z to 12:00Z"
       (equal? ad1-streak
               (list (parse-utc-timestamp "2026-12-19T06:00:00Z")
                     (parse-utc-timestamp "2026-12-19T12:00:00Z")
                     3))
       (format #f "~s" ad1-streak))

(check "AD-2's longest streak is its single AVAILABLE sample"
       (equal? (longest-available-streak (domain-samples "AD-2"))
               (list nine-utc nine-utc 1))
       "")

(check "no AVAILABLE sample means no streak"
       (not (longest-available-streak
             (list (list 0 "d" "OUT_OF_HOST_CAPACITY") (list 1 "d" "ERROR"))))
       "")

;;; ---------------------------------------------------------------------
;;; 5. Rendered report headline numbers

(define report-utc (render-report samples 0 "UTC"))

(define (report-has? needle)
  "Check that the UTC report contains NEEDLE."
  (check (string-append "report shows: " needle)
         (string-contains report-utc needle)
         report-utc))

(report-has? "Capacity samples: 32 rows, 2 domains; times in UTC (UTC+00:00)")
(report-has? "== Abcd:US-ASHBURN-AD-1 ==\nsamples 16, errors 0, AVAILABLE 4 of 16 answered (25.0%)")
(report-has? "== Abcd:US-ASHBURN-AD-2 ==\nsamples 16, errors 1, AVAILABLE 1 of 15 answered (6.7%)")
(report-has? "== All domains combined ==\nsamples 32, errors 1, AVAILABLE 5 of 31 answered (16.1%)")
(report-has? "Longest AVAILABLE streak: 3 samples, 2026-12-19 06:00:00 to 2026-12-19 12:00:00")
(report-has? "Latest: ERROR at 2026-12-20 21:00:00")
(report-has? "  09           4       0          3   75.0%")
(report-has? "  01           0       0          0       -")
(report-has? "  Sat         16       0          4   25.0%")

(define report-pst (render-report samples pst "local time"))

(check "the UTC-08:00 report names its offset and shifts the streak"
       (and (string-contains report-pst "times in local time (UTC-08:00)")
            (string-contains report-pst
                             "3 samples, 2026-12-18 22:00:00 to 2026-12-19 04:00:00"))
       report-pst)

(check "the report has three hour tables (two domains, one combined)"
       (let ((hour-tables (length (filter (lambda (l) (string=? l "By hour of day:"))
                                          (string-split report-utc #\newline)))))
         (= hour-tables 3))
       "")

;;; ---------------------------------------------------------------------
;;; 6. Source hygiene

(define sampler-source (call-with-input-file sampler-script get-string-all))
(define test-source (call-with-input-file this-file get-string-all))

(define (non-ascii-characters text)
  (delete-duplicates
   (filter (lambda (c) (> (char->integer c) 127)) (string->list text))))

(check "oci-capacity-sample.scm is ASCII only"
       (null? (non-ascii-characters sampler-source))
       (format #f "found: ~s" (non-ascii-characters sampler-source)))

(check "this test file is ASCII only"
       (null? (non-ascii-characters test-source))
       (format #f "found: ~s" (non-ascii-characters test-source)))

(check "the rendered report is ASCII only"
       (null? (non-ascii-characters report-utc))
       "")

(define octal-escape (string-append "\\" "033["))

(check (string-append "oci-capacity-sample.scm contains no " octal-escape " escape")
       (not (string-contains sampler-source octal-escape))
       "")

(check "the sampler never launches, terminates or mutates an instance"
       (not (or (string-contains sampler-source "instance launch")
                (string-contains sampler-source "terminate")
                (string-contains sampler-source "instance update")))
       "")

(newline)
(if (zero? failures)
    (begin (format #t "\x1b[0;32mAll ~a capacity sampler checks passed!\x1b[0m\n"
                   checks)
           (exit 0))
    (begin (format #t "\x1b[0;31m~a of ~a capacity sampler checks FAILED\x1b[0m\n"
                   failures checks)
           (exit 1)))
