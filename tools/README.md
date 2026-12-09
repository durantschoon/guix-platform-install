# tools/

One line per tracked file, taken from each file's own header.

## Install and diagnostics

- `serve-logs.scm` - gathers install logs and serves them over HTTP; the
  bootstrap copies it to the ISO (`critical-scripts` in
  `lib/bootstrap-installer.scm`).
- `test-serve-logs.scm` - test suite for `serve-logs.scm`.
- `diagnose-boot-files.sh` - run on the Guix ISO after a failed install, before
  unmounting `/mnt`, to see why kernel/initrd are missing.
- `check-kernel-modules.sh` - lists which modules a kernel package ships as
  loadable vs built-in.

## Dormant: bash-to-Guile batch conversion

The conversion these tools drove is finished; nothing in the install path uses
them. They are kept, not deleted. How they were used:
`archive/tools/README.md` and `archive/tools/BATCH_CONVERSION_PLAN.md`. Their
output, `tools/converted-scripts/`, is archived at
`archive/tools/converted-scripts/`; the scripts still name the old path.

- `verify-setup.sh` - checks the batch conversion prerequisites and config.
- `generate-batch-conversion.sh` - builds Batch API requests to convert `.sh`
  scripts to `.scm`.
- `generate-customize-batch.sh` - the same for the extensionless `customize`
  scripts.
- `submit-batch.sh` - submits the requests to the Anthropic Batch API.
- `check-batch-status.sh` - reports the status of a batch job.
- `retrieve-batch.sh` - downloads a batch's results and extracts the `.scm`
  files.
- `unwrap-converted-scripts.sh` - strips markdown fences from extracted `.scm`
  files.
- `validate-comment-structure.sh` - checks a converted `.scm` keeps the comment
  sections of its `.sh` original.
- `diff-conversions.sh` - pages through `.sh` vs `.scm` diffs.
- `deploy-converted-recipes.sh` - copies converted recipes over the bash
  versions, with a timestamped backup.
- `rollback-recipe-deployment.sh` - restores the bash versions from that
  backup.
- `view-jsonl.sh` - interactive pager for batch request/result JSONL files.
- `pretty-print-jsonl.sh` - indents a JSONL file for reading.
- `.env.example` - template for the API key the batch tools read from `.env`.
- `.gitignore` - ignores batch intermediates and `.env`.
- `DEPLOYMENT_CHECKLIST.md` - historical plan for deploying the converted recipes to
  cloudzy.
- `GENERALIZATION_PLAN.md` - historical proposal for generalizing the batch system beyond
  bash-to-Guile.
