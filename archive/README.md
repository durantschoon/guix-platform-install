# archive/

Material kept for history. Files here are moved in verbatim and not
maintained: their links and paths are as they were when archived, so some no
longer resolve. Nothing in the install path reads this directory, with one
exception: `tools/generate-customize-batch.sh` (a dormant batch tool) reads
`docs/POSTINSTALL_DEV.md` from here.

Dates for items archived before 2026-12-07 are the date of the commit that
added them (`git log --diff-filter=A`).

| Path | Archived | Why | Replaced by |
|---|---|---|---|
| `docs/CONVERTED_SCRIPTS_ANALYSIS.md` | 2026-12-07 | Analysis of the batch-converted recipes from 2025-12-18; describes the bash era throughout | The status table in `docs/GUILE_CONVERSION.md` |
| `docs/SCRIPT_REVIEW_add-fonts.md` | 2026-12-07 | Review of one batch conversion (`add-fonts`) from 2025-12-18 | `postinstall/recipes/add/fonts.scm` is the deployed version; status in `docs/GUILE_CONVERSION.md` |
| `docs/TESTING_RESULTS.md` | 2026-12-07 | Test results for the converted recipes from 2025-12-18 | The status table in `docs/GUILE_CONVERSION.md` |
| `docs/POSTINSTALL_DEV.md` | 2026-12-07 | Postinstall development guide written for the bash `customize` scripts, which are gone | None |
| `docs/AUTOMATION_ANALYSIS.md` | 2026-12-07 | Compares a manual recovery with the bash recovery scripts of that time | None |
| `tools/README.md` | 2026-12-07 | Workflow guide for the bash-to-Guile batch conversion tools, now dormant | `tools/README.md` (a short index of what is in `tools/`) |
| `tools/BATCH_CONVERSION_PLAN.md` | 2026-12-07 | Roadmap for the batch conversion, which is finished | None |
| `tools/converted-scripts/` | 2026-12-07 | Batch-generated Guile copies and their generated tests; never deployed as-is | The deployed files listed in `docs/GUILE_CONVERSION.md` |
| `CHECKLIST_COMPLETED.md` | 2025-11-15 | Completed items moved out of `CHECKLIST.md`, newest at top | Not replaced; still appended to |
| `batch/` | 2025-11-15 | Timestamped batch request/result files from the conversion runs | None |
| `exploratory-approaches/` | 2025-11-12 | Approaches tried and not used (kernel prebuild 2025-11-12, Guix container testing 2025-11-14); see its `README.md` | None |
