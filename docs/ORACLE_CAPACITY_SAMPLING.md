# Sampling Oracle's A1.Flex capacity

Always Free `VM.Standard.A1.Flex` (ARM) launches in a busy region such as
`us-ashburn-1` are often refused with "Out of host capacity".  The sampler asks
Oracle's compute capacity report the same question every few minutes, keeps
the answers in a CSV, and reports which hours and weekdays have answered
`AVAILABLE` most often.  The aim is to launch an A1.Flex instance for local
models (Goal 2 of the checklist), which the 1 GiB micro shapes cannot hold.

Script: `oracle/scripts/oci-capacity-sample.scm`.  Offline tests:
`make oracle-test-capacity-sample`.

## What the capacity report is, and is not

- `oci compute compute-capacity-report create` asks whether hosts in ONE
  availability domain could place the given shape and size right now.  It
  creates no resource and costs nothing; a call answers in a second or two.
- Per domain it answers `AVAILABLE`, `OUT_OF_HOST_CAPACITY` or
  `HARDWARE_NOT_SUPPORTED` (the three values the OCI CLI's model documents,
  checked against oci-cli 3.96.3).  Any other value is recorded verbatim.
- It measures HOST capacity only.  The Always Free limit (currently 2 OCPUs
  and 12 GB of A1 in total) is checked separately when you launch.
  `AVAILABLE` is therefore necessary for a free launch, not sufficient, and a
  launch can still be refused minutes later when the capacity is gone.

## The two commands

```sh
# One pass: three read-only reports (one per availability domain), three rows.
guile --no-auto-compile -s oracle/scripts/oci-capacity-sample.scm sample

# Repeat every 15 minutes until a UTC time (omit --until to run forever).
guile --no-auto-compile -s oracle/scripts/oci-capacity-sample.scm sample \
  --every 900 --until 2026-12-26T00:00:00Z

# Read the CSV back (local time by default, with the offset named).
guile --no-auto-compile -s oracle/scripts/oci-capacity-sample.scm report
guile --no-auto-compile -s oracle/scripts/oci-capacity-sample.scm report --tz utc
```

The same through make, with the script's options in `ARGS`:

```sh
make oracle-capacity-sample ARGS='--every 900 --until 2026-12-26T00:00:00Z'
make oracle-capacity-report ARGS='--tz utc'
```

`sample` options: `--shape` (default `VM.Standard.A1.Flex`), `--ocpus`
(default 2), `--memory-gb` (default 12), `--out` (default
`.oracle-validation/capacity/samples.csv`, which git ignores; the directory is
created), `--every SECONDS` (at least 60) and `--until` (UTC, needs
`--every`).  Each pass prints one ASCII line per domain:

```text
-- 2026-12-18T22:17:38Z us-ashburn-1 VM.Standard.A1.Flex 2 OCPU 12 GB
[WARN] AD-1 OUT_OF_HOST_CAPACITY
[WARN] AD-2 OUT_OF_HOST_CAPACITY
[WARN] AD-3 OUT_OF_HOST_CAPACITY
```

A failed call prints `[ERROR] AD-n <one-line reason>`, is recorded as an
`ERROR` row, and never stops the loop.  Exit status: 0 at the end, 1 for a
usage error, 2 when the oci CLI or `~/.oci/config` (or its `tenancy=` /
`region=` line) is missing.

## The CSV

```text
timestamp_utc,region,availability_domain,shape,ocpus,memory_gb,status,note
2026-12-18T22:17:41Z,us-ashburn-1,DMeV:US-ASHBURN-AD-1,VM.Standard.A1.Flex,2,12,OUT_OF_HOST_CAPACITY,
```

| Column | Meaning |
|---|---|
| `timestamp_utc` | when that domain's call was made, UTC, ISO 8601 to the second |
| `region` | `region=` from `~/.oci/config` |
| `availability_domain` | full domain name; `-` when no domain could be listed |
| `shape`, `ocpus`, `memory_gb` | what was asked for |
| `status` | the report's answer, or `ERROR` when the call failed |
| `note` | for `ERROR`, the CLI's error in one line (OCIDs redacted); else empty |

The tenancy OCID is passed to the CLI but never written to the CSV or the
terminal; any OCID inside an error text is replaced by `ocid1.<redacted>`.

## A week of sampling on the Mac

Run it as a background job with the job tooling, so it survives logout and a
crash:

```sh
launchd-run a1-sample --restart on-failure -- \
  make oracle-capacity-sample \
  ARGS='--every 900 --until 2026-12-26T00:00:00Z --out .oracle-validation/capacity/samples.csv'
```

or, without make, with the direct command:

```sh
launchd-run a1-sample --restart on-failure -- \
  guile --no-auto-compile -s oracle/scripts/oci-capacity-sample.scm sample \
  --every 900 --until 2026-12-26T00:00:00Z --out .oracle-validation/capacity/samples.csv
```

The loop itself never exits on a failed call, and `--restart on-failure`
restarts the job if the process dies; the CSV is appended to and closed after
every pass, so a restart loses at most one pass and continues the same file.
After `--until` the script exits 0 and the job stays stopped.  A usage
error (exit 1) or a missing CLI or config (exit 2) is a failure too, so check
the job log after the first pass rather than letting launchd restart it every
few seconds.  A reboot only resumes the job once the user session is back,
which on an unattended Mac means auto-login must be on.

At 900 seconds a week is 672 passes: for three domains, 2016 rows and 2016
capacity-report calls, plus 2688 domain
listings (four per pass, the last answering "none"); all are read-only.

## Reading the report

`report` prints, per availability domain:

- the sample count, errors, and the share of `AVAILABLE` among the samples
  that answered (`ERROR` rows are counted but left out of the share, since a
  failed call says nothing about capacity);
- a 24-row table by hour of day and a 7-row table by weekday, each with
  samples, errors, available and share.  An hour or day with no answered
  sample shows `-`, not `0.0%`: no data is not "never available";
- the longest run of consecutive `AVAILABLE` samples, with its start, end and
  length in samples (any other status, `ERROR` included, ends a run);
- the latest status and its time.

Then one combined section pools every domain into the same two tables.
Times are local by default, with the offset named in the first line; the
offset is the one in force when the report runs, so a week that crosses a
daylight-saving change is off by an hour on one side of it (use `--tz utc`
to avoid that).

## What to do with the answer

Pick the hours (and domains) with the highest share and the longest streaks,
and try the A1.Flex launch then.  A launcher that waits for those hours, or
for an `AVAILABLE` sample, is later work; for now the launch is manual.
Remember that the repo's published image is x86_64 and does not boot on the
ARM shape (see `capacity-advice` in `oracle/scripts/04-deploy.scm`).
