#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#
;;; oci-capacity-sample.scm --- sample OCI's compute capacity report over time.
;;;
;;; Purpose: Always Free VM.Standard.A1.Flex launches in a busy region are
;;; routinely refused with "Out of host capacity".  Oracle offers a read-only
;;; capacity report that answers, per availability domain, whether a shape
;;; could be placed right now.  Sampling that report every few minutes for a
;;; week and bucketing the answers by hour and weekday says WHEN a launch is
;;; most likely to succeed.  See docs/ORACLE_CAPACITY_SAMPLING.md.
;;;
;;; Commands:
;;;   sample  ask the report for every availability domain and append one CSV
;;;           row per domain; with --every, repeat until --until (or forever)
;;;   report  read the CSV and print availability by domain, hour and weekday
;;;
;;; The capacity report creates no resource and costs nothing.  It measures
;;; HOST capacity only; the Always Free limit is checked separately at launch,
;;; so AVAILABLE is necessary for a free launch, not sufficient.
;;;
;;; Layout: the pure procedures (formatting, parsing, classification, time
;;; bucketing, streaks, rendering) come first and depend on core Guile,
;;; (srfi srfi-1) and (ice-9 format) only, so
;;; oracle/tests/test-oracle-capacity-sample.scm can read them out of this file
;;; and exercise them offline.  `main' and the procedures below the
;;; "Effectful shell" marker are the only parts that touch the CLI or the clock.

(use-modules (ice-9 format)
             (ice-9 rdelim)
             (srfi srfi-1))

(define %capacity-script-directory
  (canonicalize-path (dirname (car (command-line)))))

(load (string-append %capacity-script-directory "/oci-common.scm"))

;;; ---------------------------------------------------------------------
;;; Constants

(define %capacity-csv-header
  "timestamp_utc,region,availability_domain,shape,ocpus,memory_gb,status,note")

(define %capacity-csv-field-count 8)

;; The three values the CLI's model documents for availability-status
;; (oci.core.models.CapacityReportShapeAvailability, oci-cli 3.96.3).  Any
;; other value a future CLI returns is recorded verbatim, never coerced.
(define %capacity-statuses
  '("AVAILABLE" "OUT_OF_HOST_CAPACITY" "HARDWARE_NOT_SUPPORTED"))

(define %capacity-default-shape "VM.Standard.A1.Flex")
(define %capacity-default-ocpus "2")
(define %capacity-default-memory-gb "12")
(define %capacity-default-out ".oracle-validation/capacity/samples.csv")

;; Guard on the availability-domain enumeration, as in 04-deploy.scm: real
;; tenancies have 1-3 domains; this only stops a surprising CLI answer from
;; turning the walk into an unbounded loop.
(define %capacity-max-availability-domains 10)

;; Below this cadence the sampler would be polling an API, not sampling a
;; daily pattern.  A week at 15 minutes is 672 passes, plenty for 24 buckets.
(define %capacity-minimum-every 60)

;; Error notes are one line in a CSV cell; a full ServiceError JSON is not.
(define %capacity-note-limit 200)

;; Index 0 is Sunday, matching weekday-of.  Tables list Monday first.
(define %capacity-weekday-names
  #("Sun" "Mon" "Tue" "Wed" "Thu" "Fri" "Sat"))
(define %capacity-weekday-order '(1 2 3 4 5 6 0))

;;; ---------------------------------------------------------------------
;;; CSV rows (PURE)

(define (redact-ocids text)
  "Return TEXT with every OCID (a token starting \"ocid1.\") replaced by
\"ocid1.<redacted>\".  CLI error text can name the tenancy; the CSV and the
terminal output are meant to be pasteable, so no OCID ever reaches them."
  (let loop ((start 0) (pieces '()))
    (let ((hit (string-contains text "ocid1." start)))
      (if (not hit)
          (string-concatenate-reverse pieces (substring text start))
          (let ((end (or (string-index text
                                       (lambda (c)
                                         (or (char-whitespace? c)
                                             (memv c '(#\" #\' #\, #\) #\]))))
                                       hit)
                         (string-length text))))
            (loop end (cons "ocid1.<redacted>"
                            (cons (substring text start hit) pieces))))))))

(define (csv-escape-field field)
  "Return FIELD as one CSV cell: newlines become spaces, and the cell is
double-quoted (inner quotes doubled) when it holds a comma or a quote."
  (let ((flat (string-map (lambda (c) (if (memv c '(#\newline #\return)) #\space c))
                          field)))
    (if (or (string-index flat #\,) (string-index flat #\"))
        (string-append "\""
                       (string-join (string-split flat #\") "\"\"")
                       "\"")
        flat)))

(define (format-sample-row timestamp region domain shape ocpus memory-gb
                           status note)
  "Return one CSV line (no newline) in %capacity-csv-header's column order.
Every argument is a string; NOTE is redacted and flattened to one line."
  (string-join
   (map csv-escape-field
        (list timestamp region domain shape ocpus memory-gb status
              (redact-ocids note)))
   ","))

(define (parse-csv-line line)
  "Split LINE into its CSV fields, honouring double-quoted cells with doubled
inner quotes.  The inverse of format-sample-row for any line it produces."
  (let loop ((chars (string->list line)) (field '()) (fields '()) (quoted? #f))
    (define (finish) (list->string (reverse field)))
    (cond
     ((null? chars) (reverse (cons (finish) fields)))
     (quoted?
      (cond ((and (char=? (car chars) #\")
                  (pair? (cdr chars)) (char=? (cadr chars) #\"))
             (loop (cddr chars) (cons #\" field) fields #t))
            ((char=? (car chars) #\") (loop (cdr chars) field fields #f))
            (else (loop (cdr chars) (cons (car chars) field) fields #t))))
     ((char=? (car chars) #\") (loop (cdr chars) field fields #t))
     ((char=? (car chars) #\,) (loop (cdr chars) '() (cons (finish) fields) #f))
     (else (loop (cdr chars) (cons (car chars) field) fields #f)))))

;;; ---------------------------------------------------------------------
;;; Classifying one CLI answer (PURE)

(define (json-line-value text key)
  "Return the string value of the first \"KEY\": \"...\" line in TEXT, or #f.
Line-based on purpose: the CLI pretty-prints ServiceError one field per line,
and there is no JSON parser here (see oracle-scripts_purpose.txt)."
  (let* ((needle (string-append "\"" key "\":"))
         (line (find (lambda (l) (string-contains l needle))
                     (string-split text #\newline))))
    (and line
         (let* ((after (substring line (+ (string-contains line needle)
                                          (string-length needle))))
                (value (string-trim-right (string-trim-both after) #\,)))
           (string-trim-both value #\")))))

(define (one-line-error output exit-status)
  "Summarize a failed CLI call's OUTPUT as one short line for the note column:
\"code: message\" from a ServiceError, else the first meaningful line, else
the exit status.  OCIDs are redacted and the result is length-limited."
  (let* ((code (json-line-value output "code"))
         (message (json-line-value output "message"))
         (first-line
          (find (lambda (l)
                  (let ((t (string-trim-both l)))
                    (and (not (string-null? t))
                         (not (member t '("ServiceError:" "{" "}"))))))
                (string-split output #\newline)))
         (summary
          (cond ((and code message) (string-append code ": " message))
                (message message)
                (first-line (string-trim-both first-line))
                (else (string-append "oci exited "
                                     (number->string exit-status)
                                     " with no output"))))
         (clean (redact-ocids summary)))
    (if (> (string-length clean) %capacity-note-limit)
        (substring clean 0 %capacity-note-limit)
        clean)))

(define (classify-capacity-output output exit-status)
  "Classify one capacity-report call.  OUTPUT is the combined stdout+stderr of
the call made with --raw-output on availability-status; EXIT-STATUS its exit
code.  Returns two values, STATUS and NOTE:
  - a nonzero exit is \"ERROR\" with a one-line NOTE (see one-line-error);
  - a zero exit with an empty or null answer is \"ERROR\" too, because a
    missing status is not evidence of anything;
  - otherwise STATUS is the answer, one of %capacity-statuses, or any other
    value verbatim, and NOTE is empty.
When warnings share the output, a documented status line is preferred, then
the last non-empty line."
  (if (not (zero? exit-status))
      (values "ERROR" (one-line-error output exit-status))
      (let* ((lines (filter (lambda (l) (not (string-null? l)))
                            (map string-trim-both
                                 (string-split output #\newline))))
             (answer (or (find (lambda (l) (member l %capacity-statuses)) lines)
                         (and (pair? lines) (last lines)))))
        (if (or (not answer) (member answer '("None" "null")))
            (values "ERROR" "empty availability-status in a successful reply")
            (values (redact-ocids answer) "")))))

(define (short-domain-name domain)
  "Shorten an availability-domain name such as DMeV:US-ASHBURN-AD-1 to AD-1
for terminal lines; a name without an \"AD-\" part is returned unchanged."
  (let ((hit (string-contains domain "AD-")))
    (if hit (substring domain hit) domain)))

(define (status-line domain status note)
  "Return the ASCII terminal line for one sample: [OK] for AVAILABLE, [ERROR]
for a failed call (with its note), [WARN] for every other status."
  (cond ((string=? status "AVAILABLE")
         (string-append "[OK] " (short-domain-name domain) " " status))
        ((string=? status "ERROR")
         (string-append "[ERROR] " (short-domain-name domain) " " note))
        (else
         (string-append "[WARN] " (short-domain-name domain) " " status))))

;;; ---------------------------------------------------------------------
;;; Time (PURE: epoch seconds in, numbers and strings out)

(define (days-from-civil year month day)
  "Days from 1970-01-01 to YEAR-MONTH-DAY in the proleptic Gregorian calendar
(Howard Hinnant's algorithm).  Avoids strptime/mktime, which use the
process's local timezone."
  (let* ((y (if (<= month 2) (- year 1) year))
         (era (floor-quotient y 400))
         (yoe (- y (* era 400)))
         (mp (modulo (+ month 9) 12))
         (doy (+ (quotient (+ (* 153 mp) 2) 5) (- day 1)))
         (doe (+ (* yoe 365) (quotient yoe 4) (- (quotient yoe 100)) doy)))
    (+ (* era 146097) doe -719468)))

(define (parse-utc-timestamp text)
  "Parse YYYY-MM-DDTHH:MM:SSZ (a trailing Z, +00:00 or nothing all mean UTC)
into epoch seconds, or #f when TEXT is not in that form."
  (let* ((body (cond ((string-suffix? "Z" text)
                      (substring text 0 (- (string-length text) 1)))
                     ((string-suffix? "+00:00" text)
                      (substring text 0 (- (string-length text) 6)))
                     (else text)))
         (digits-at (lambda (start end)
                      (and (<= end (string-length body))
                           (string-every char-numeric?
                                         (substring body start end))
                           (string->number (substring body start end))))))
    (and (= (string-length body) 19)
         (char=? (string-ref body 4) #\-) (char=? (string-ref body 7) #\-)
         (memv (string-ref body 10) '(#\T #\space))
         (char=? (string-ref body 13) #\:) (char=? (string-ref body 16) #\:)
         (let ((year (digits-at 0 4)) (month (digits-at 5 7))
               (day (digits-at 8 10)) (hour (digits-at 11 13))
               (minute (digits-at 14 16)) (second (digits-at 17 19)))
           (and year month day hour minute second
                (<= 1 month 12) (<= 1 day 31) (< hour 24) (< minute 60)
                (< second 61)
                (+ (* 86400 (days-from-civil year month day))
                   (* 3600 hour) (* 60 minute) second))))))

(define (format-utc-timestamp epoch)
  "Format EPOCH seconds as YYYY-MM-DDTHH:MM:SSZ, the CSV's timestamp form."
  (strftime "%Y-%m-%dT%H:%M:%SZ" (gmtime epoch)))

(define (format-offset offset)
  "Name OFFSET seconds east of UTC as UTC+HH:MM or UTC-HH:MM."
  (let ((minutes (quotient (abs offset) 60)))
    (format #f "UTC~a~2,'0d:~2,'0d" (if (< offset 0) "-" "+")
            (quotient minutes 60) (remainder minutes 60))))

(define (format-time-at epoch offset)
  "Format EPOCH as YYYY-MM-DD HH:MM:SS on a clock OFFSET seconds east of UTC."
  (strftime "%Y-%m-%d %H:%M:%S" (gmtime (+ epoch offset))))

(define (hour-of-day epoch offset)
  "Hour 0-23 of EPOCH on a clock OFFSET seconds east of UTC."
  (modulo (floor-quotient (+ epoch offset) 3600) 24))

(define (weekday-of epoch offset)
  "Weekday 0-6 (0 = Sunday) of EPOCH on a clock OFFSET seconds east of UTC.
1970-01-01 was a Thursday, hence the 4."
  (modulo (+ (floor-quotient (+ epoch offset) 86400) 4) 7))

;;; ---------------------------------------------------------------------
;;; Samples, buckets, streaks (PURE)
;;;
;;; A sample is a list (EPOCH DOMAIN STATUS), built from one parsed CSV row.

(define (sample-epoch sample) "EPOCH of SAMPLE." (first sample))
(define (sample-domain sample) "Availability domain of SAMPLE." (second sample))
(define (sample-status sample) "Status string of SAMPLE." (third sample))

(define (fields->sample fields)
  "Turn parsed CSV FIELDS into a sample, or #f for a header, a short row or an
unparseable timestamp."
  (and (= (length fields) %capacity-csv-field-count)
       (let ((epoch (parse-utc-timestamp (first fields))))
         (and epoch
              (list epoch (third fields) (seventh fields))))))

(define (csv-lines->samples lines)
  "Parse CSV LINES into samples sorted by time.  Returns two values: the
samples and the number of non-blank, non-header lines that were skipped as
malformed (reported, never silently dropped)."
  (let loop ((rest lines) (samples '()) (skipped 0))
    (cond
     ((null? rest)
      (values (sort (reverse samples)
                    (lambda (a b) (< (sample-epoch a) (sample-epoch b))))
              skipped))
     ((or (string-null? (string-trim-both (car rest)))
          (string-prefix? "timestamp_utc," (car rest)))
      (loop (cdr rest) samples skipped))
     (else
      (let ((sample (fields->sample (parse-csv-line (car rest)))))
        (if sample
            (loop (cdr rest) (cons sample samples) skipped)
            (loop (cdr rest) samples (+ skipped 1))))))))

(define (tally samples)
  "Count SAMPLES as a list (TOTAL ERRORS AVAILABLE).  ERROR samples are
calls that did not answer; they are excluded from the availability share."
  (list (length samples)
        (count (lambda (s) (string=? (sample-status s) "ERROR")) samples)
        (count (lambda (s) (string=? (sample-status s) "AVAILABLE")) samples)))

(define (share-text counts)
  "Availability share of a (TOTAL ERRORS AVAILABLE) tally as \"NN.N%\" over
the answered samples, or \"-\" when no sample answered (no data is not 0%)."
  (let ((answered (- (first counts) (second counts))))
    (if (zero? answered)
        "-"
        (format #f "~,1f%" (/ (* 100.0 (third counts)) answered)))))

(define (bucket-samples samples key size)
  "Group SAMPLES by (KEY sample), an integer in 0..SIZE-1, and return a vector
of SIZE tallies (see tally)."
  (let ((groups (make-vector size '())))
    (for-each (lambda (s)
                (let ((k (key s)))
                  (vector-set! groups k (cons s (vector-ref groups k)))))
              samples)
    (list->vector (map tally (vector->list groups)))))

(define (hour-buckets samples offset)
  "Tallies of SAMPLES by hour of day on a clock OFFSET seconds east of UTC."
  (bucket-samples samples (lambda (s) (hour-of-day (sample-epoch s) offset)) 24))

(define (weekday-buckets samples offset)
  "Tallies of SAMPLES by weekday (0 = Sunday) at OFFSET seconds east of UTC."
  (bucket-samples samples (lambda (s) (weekday-of (sample-epoch s) offset)) 7))

(define (longest-available-streak samples)
  "Longest run of consecutive AVAILABLE samples in time-ordered SAMPLES (one
domain).  Any other status, ERROR included, ends a run.  Returns a list
(START-EPOCH END-EPOCH LENGTH) for the earliest longest run, or #f."
  (let loop ((rest samples) (run-start #f) (run-end #f) (run-length 0) (best #f))
    (define (better)
      (if (and (> run-length 0) (or (not best) (> run-length (third best))))
          (list run-start run-end run-length)
          best))
    (cond ((null? rest) (better))
          ((string=? (sample-status (car rest)) "AVAILABLE")
           (loop (cdr rest)
                 (or run-start (sample-epoch (car rest)))
                 (sample-epoch (car rest))
                 (+ run-length 1)
                 best))
          (else (loop (cdr rest) #f #f 0 (better))))))

;;; ---------------------------------------------------------------------
;;; Rendering (PURE: returns strings)

(define (render-table title labels tallies)
  "Render a table titled TITLE with one row per label in LABELS and the
matching tally (see tally) in TALLIES, as columns samples, errors,
available and share.  An empty bucket shows \"-\" as its share."
  (string-append
   title "\n"
   (format #f "  ~5a ~8@a ~7@a ~10@a ~7@a\n"
           "" "samples" "errors" "available" "share")
   (string-concatenate
    (map (lambda (label counts)
           (format #f "  ~5a ~8@a ~7@a ~10@a ~7@a\n" label
                   (first counts) (second counts) (third counts)
                   (share-text counts)))
         labels tallies))))

(define (render-tables title samples offset)
  "Render TITLE, the totals and share of SAMPLES, and their hour-of-day and
weekday tables on a clock OFFSET seconds east of UTC."
  (let ((counts (tally samples))
        (hours (hour-buckets samples offset))
        (days (weekday-buckets samples offset)))
    (string-append
     "== " title " ==\n"
     (format #f "samples ~a, errors ~a, AVAILABLE ~a of ~a answered (~a)\n"
             (first counts) (second counts) (third counts)
             (- (first counts) (second counts)) (share-text counts))
     (render-table "By hour of day:"
                   (map (lambda (h) (format #f "~2,'0d" h)) (iota 24))
                   (vector->list hours))
     (render-table "By weekday:"
                   (map (lambda (d) (vector-ref %capacity-weekday-names d))
                        %capacity-weekday-order)
                   (map (lambda (d) (vector-ref days d))
                        %capacity-weekday-order)))))

(define (render-section title samples offset)
  "Render one availability domain's block: render-tables for its
time-ordered SAMPLES, then the longest AVAILABLE streak and the latest
status, times OFFSET seconds east of UTC."
  (let ((streak (longest-available-streak samples))
        (latest (last samples)))
    (string-append
     (render-tables title samples offset)
     (if streak
         (format #f "Longest AVAILABLE streak: ~a samples, ~a to ~a\n"
                 (third streak)
                 (format-time-at (first streak) offset)
                 (format-time-at (second streak) offset))
         "Longest AVAILABLE streak: none (no AVAILABLE sample)\n")
     (format #f "Latest: ~a at ~a\n\n"
             (sample-status latest)
             (format-time-at (sample-epoch latest) offset)))))

(define (render-report samples offset zone-label)
  "Render the whole report for time-ordered SAMPLES: one section per
availability domain (sorted by name), then the combined tables across all
domains (no streak there: interleaved domains have no meaningful run).  Times are shown OFFSET seconds east of UTC; ZONE-LABEL says which
clock that is (for example \"local time\" or \"UTC\")."
  (let ((domains (sort (delete-duplicates (map sample-domain samples)) string<?)))
    (string-append
     (format #f "Capacity samples: ~a rows, ~a domains; times in ~a (~a)\n\n"
             (length samples) (length domains) zone-label (format-offset offset))
     (string-concatenate
      (map (lambda (domain)
             (render-section domain
                             (filter (lambda (s) (string=? (sample-domain s) domain))
                                     samples)
                             offset))
           domains))
     (render-tables "All domains combined" samples offset))))

;;; ---------------------------------------------------------------------
;;; Effectful shell: options, the CLI, the clock, files

(define (usage)
  "Print the command summary."
  (say "Usage:")
  (say "  oci-capacity-sample.scm sample [--shape S] [--ocpus N] [--memory-gb N]")
  (say "                                 [--out FILE] [--every SECONDS] [--until ISO8601]")
  (say "  oci-capacity-sample.scm report [--out FILE] [--tz local|utc]")
  (say "")
  (say "sample asks OCI's compute capacity report (read-only, creates nothing) for")
  (say "every availability domain and appends one CSV row per domain to --out")
  (say (string-append "(default " %capacity-default-out ")."))
  (say "--every repeats the pass until --until (UTC, e.g. 2026-12-26T00:00:00Z).")
  (say "report prints availability by domain, hour of day and weekday."))

(define (usage-error . parts)
  "Print PARTS and the usage, then exit 1."
  (apply say (cons "[ERROR] " parts))
  (usage)
  (exit 1))

(define (parse-options args allowed)
  "Parse ARGS as --name value pairs restricted to ALLOWED option strings into
an alist keyed by symbol.  Unknown or valueless options are usage errors."
  (let loop ((rest args) (options '()))
    (cond ((null? rest) options)
          ((not (member (car rest) allowed))
           (usage-error "unknown option: " (car rest)))
          ((null? (cdr rest))
           (usage-error "option requires a value: " (car rest)))
          (else (loop (cddr rest)
                      (acons (string->symbol (substring (car rest) 2))
                             (cadr rest) options))))))

(define (option options key default)
  "Value of KEY in OPTIONS, or DEFAULT."
  (let ((entry (assq key options))) (if entry (cdr entry) default)))

(define (positive-number-text text name)
  "Return TEXT if it reads as a positive number, else a usage error."
  (let ((n (string->number text)))
    (if (and n (real? n) (> n 0)) text
        (usage-error name " must be a positive number: " text))))

(define (require-oci)
  "Exit 2, saying what is missing, unless the CLI and its config are present.
Returns two values: the tenancy OCID (the root compartment) and the region."
  (unless (access? %oci-cli X_OK)
    (say "[ERROR] oci CLI not found or not executable: " %oci-cli)
    (say "        install it (oracle/scripts/01-setup-client.scm) or set OCI_CLI")
    (exit 2))
  (unless (file-exists? %oci-config)
    (say "[ERROR] OCI config missing: " %oci-config)
    (exit 2))
  (let ((tenancy (oci-config-value "tenancy"))
        (region (oci-config-value "region")))
    (unless tenancy
      (say "[ERROR] no tenancy= line in " %oci-config)
      (exit 2))
    (unless region
      (say "[ERROR] no region= line in " %oci-config)
      (exit 2))
    (values tenancy region)))

(define (list-availability-domains)
  "Every availability domain name, via oci-availability-domain-at until it
answers #f, bounded by %capacity-max-availability-domains."
  (let loop ((index 0) (found '()))
    (let ((name (and (< index %capacity-max-availability-domains)
                     (oci-availability-domain-at index))))
      (if name
          (loop (+ index 1) (cons name found))
          (reverse found)))))

(define (shape-availabilities-json shape ocpus memory-gb)
  "The --shape-availabilities argument for one flexible shape configuration."
  (string-append "[{\"instanceShape\":\"" shape "\","
                 "\"instanceShapeConfig\":{\"ocpus\":" ocpus
                 ",\"memoryInGBs\":" memory-gb "}}]"))

(define (capacity-status tenancy domain shape ocpus memory-gb)
  "Ask the capacity report for DOMAIN.  Returns (values status note)."
  (call-with-values
      (lambda ()
        (oci/status
         (string-append
          "compute compute-capacity-report create -c " (sh-quote tenancy)
          " --availability-domain " (sh-quote domain)
          " --shape-availabilities "
          (sh-quote (shape-availabilities-json shape ocpus memory-gb))
          " --query 'data.\"shape-availabilities\"[0].\"availability-status\"'"
          " --raw-output 2>&1")))
    classify-capacity-output))

(define (append-lines path lines)
  "Append LINES to PATH, writing the CSV header first when PATH is new or
empty, and close the file so a crash loses at most the pass in progress."
  (let ((fresh? (or (not (file-exists? path)) (zero? (stat:size (stat path))))))
    (let ((port (open-file path "a")))
      (when fresh? (display %capacity-csv-header port) (newline port))
      (for-each (lambda (line) (display line port) (newline port)) lines)
      (close-port port))))

(define (sample-pass tenancy region shape ocpus memory-gb out)
  "One pass: ask every availability domain, print one line and append one
row per domain.  A failed call becomes an ERROR row; an empty domain list
becomes a single ERROR row with domain \"-\", so outages show up as data."
  (let* ((domains (list-availability-domains))
         (rows
          (if (null? domains)
              (let ((note "no availability domains listed (CLI, network or auth failure)"))
                (say "[ERROR] - " note)
                (list (format-sample-row (format-utc-timestamp (current-time))
                                         region "-" shape ocpus memory-gb
                                         "ERROR" note)))
              (map (lambda (domain)
                     (call-with-values
                         (lambda () (capacity-status tenancy domain shape ocpus memory-gb))
                       (lambda (status note)
                         (say (status-line domain status note))
                         (format-sample-row (format-utc-timestamp (current-time))
                                            region domain shape ocpus memory-gb
                                            status note))))
                   domains))))
    (append-lines out rows)
    (force-output)))

(define (sample-command args)
  "The `sample' subcommand: validate options, then run one pass or the loop."
  (let* ((options (parse-options args '("--shape" "--ocpus" "--memory-gb" "--out"
                                        "--every" "--until")))
         (shape (option options 'shape %capacity-default-shape))
         (ocpus (positive-number-text
                 (option options 'ocpus %capacity-default-ocpus) "--ocpus"))
         (memory-gb (positive-number-text
                     (option options 'memory-gb %capacity-default-memory-gb)
                     "--memory-gb"))
         (out (option options 'out %capacity-default-out))
         (every-text (option options 'every #f))
         (every (and every-text (string->number every-text)))
         (until-text (option options 'until #f))
         (until-epoch (and until-text (parse-utc-timestamp until-text))))
    (unless (string-every (lambda (c) (or (char-alphabetic? c) (char-numeric? c)
                                          (memv c '(#\. #\_ #\-))))
                          shape)
      (usage-error "--shape must be a shape name such as VM.Standard.A1.Flex: " shape))
    (when (and every-text (not (and every (exact-integer? every)
                                    (>= every %capacity-minimum-every))))
      (usage-error "--every must be a whole number of seconds >= "
                   %capacity-minimum-every ": " every-text))
    (when (and until-text (not until-epoch))
      (usage-error "--until must be UTC like 2026-12-26T00:00:00Z: " until-text))
    (when (and until-text (not every-text))
      (usage-error "--until needs --every (one pass has nothing to stop)"))
    (call-with-values require-oci
      (lambda (tenancy region)
        (unless (zero? (system* "mkdir" "-p" (dirname out)))
          (say "[ERROR] could not create directory: " (dirname out))
          (exit 2))
        (let loop ()
          (let ((started (current-time)))
            (if (and until-epoch (>= started until-epoch))
                (say "[OK] reached --until " (format-utc-timestamp until-epoch))
                (begin
                  (say "-- " (format-utc-timestamp started) " " region " " shape
                       " " ocpus " OCPU " memory-gb " GB")
                  (sample-pass tenancy region shape ocpus memory-gb out)
                  (when every
                    (let ((next (+ started every)))
                      (if (and until-epoch (>= next until-epoch))
                          (say "[OK] reached --until " (format-utc-timestamp until-epoch))
                          (begin
                            (sleep (max 0 (- next (current-time))))
                            (loop)))))))))
        (exit 0)))))

(define (report-command args)
  "The `report' subcommand: read the CSV and print the availability report."
  (let* ((options (parse-options args '("--out" "--tz")))
         (out (option options 'out %capacity-default-out))
         (tz (option options 'tz "local"))
         (offset (cond ((string=? tz "utc") 0)
                       ((string=? tz "local")
                        ;; tm:gmtoff counts seconds WEST of UTC.
                        (- (tm:gmtoff (localtime (current-time)))))
                       (else (usage-error "--tz must be local or utc: " tz)))))
    (if (not (file-exists? out))
        (begin (say "[WARN] no sample file: " out) (exit 0))
        (call-with-values
            (lambda ()
              (csv-lines->samples
               (call-with-input-file out
                 (lambda (port)
                   (let loop ((acc '()))
                     (let ((line (read-line port)))
                       (if (eof-object? line) (reverse acc)
                           (loop (cons line acc)))))))))
          (lambda (samples skipped)
            (when (> skipped 0)
              (say "[WARN] skipped " skipped " malformed line(s) in " out))
            (if (null? samples)
                (begin (say "[WARN] no sample rows in " out) (exit 0))
                (begin
                  (display (render-report samples offset
                                          (if (string=? tz "utc") "UTC" "local time")))
                  (exit 0))))))))

(define (main args)
  "Dispatch ARGS to a subcommand."
  (if (null? args)
      (begin (usage) (exit 1))
      (let ((command (car args)))
        (cond ((string=? command "sample") (sample-command (cdr args)))
              ((string=? command "report") (report-command (cdr args)))
              ((member command '("help" "--help" "-h")) (usage))
              (else (usage-error "unknown command: " command))))))

(main (cdr (command-line)))
