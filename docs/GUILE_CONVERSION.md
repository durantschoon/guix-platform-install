# Guile Conversion Plan

## Overview

We're systematically converting all shell scripts that run on Guix systems to Guile Scheme. This provides:

- **Proper S-expression handling** for config.scm manipulation
- **Type safety** and better error handling
- **Consistency** with Guix's native language
- **Maintainability** through structured code
- **Future-proofing** for advanced Guix features

## Conversion Strategy

### Phase 1: Library Infrastructure (COMPLETED)
- ✅ Created `lib/guile-config-helper.scm` for S-expression manipulation
- ✅ Set up Guile testing in Docker
- ✅ Created test framework in `lib/tests/`
- ✅ Verified Guile integration with existing Go/shell tests

### Phase 2: Postinstall Scripts (COMPLETED)
The customize menus and their library are Guile on every platform:

- `cloudzy/postinstall/customize.scm`, `framework/postinstall/customize.scm`,
  `framework-dual/postinstall/customize.scm`,
  `raspberry-pi/postinstall/customize.scm`
- `postinstall/lib.scm`, the shared library every menu loads
- the recipes under `postinstall/recipes/add/` (`development.scm`, `fonts.scm`,
  `spacemacs.scm`, `doom/emacs.scm`, `vanilla/emacs.scm`, `gips.scm`,
  `personal-config.scm`, `personal-sync.scm`)

There are no bash `customize` menus, no `postinstall/lib.sh` and no
`postinstall/recipes/*.sh`.

### Phase 3: Critical Installation Scripts (COMPLETED)
Each `lib/*.sh` that ran on Guix has a replacement:

| Retired bash | Replacement |
|---|---|
| `lib/postinstall.sh` | deleted; its channels generator is `channels-scm-text` in `postinstall/lib.scm` |
| `lib/clean-install.sh` | `lib/clean-install.scm` |
| `lib/verify-guix-install.sh` | `lib/verify-guix-install.scm` |
| `lib/bootstrap-installer.sh` (logic) | `lib/bootstrap-installer.scm`; `lib/bootstrap-installer.sh` remains as a bash forwarder that downloads and runs it |
| `lib/recovery-complete-install.sh` | deleted; the Go tool `cmd/recovery`, built to `/root/recovery-complete-install` during install |
| `lib/channel-utils.sh` | `lib/channel-utils.scm` |
| `lib/verify-postinstall.sh` | `lib/verify-postinstall.scm` |
| `lib/fix-iso-artifacts.sh` | `lib/fix-iso-artifacts.scm` |
| `raspberry-pi/postinstall/templates/setup-config.sh` | `raspberry-pi/postinstall/templates/setup-config.scm` |

Each replacement has a `<name>_purpose.txt` next to it recording what it
ported from and where it deliberately differs.

**Remaining bash on Guix targets:** the bootstrap forwarder (to be retired
before v1.0; see the "Before v1.0" block in `CHECKLIST.md`),
`lib/enforce-guix-filesystem-invariants.sh`,
`diagnose-guix-build.sh` and `investigate-kernel-location.sh`.

### Phase 4: Integration and Testing
- Update all platform READMEs
- Create comprehensive Guile test suite
- Docker testing for all conversions
- Update documentation

## Conversion Guidelines

### Shebang for Guile Scripts on Guix
```scheme
#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#
```

The kernel passes only the first line to Guile; the trailing `\` makes Guile
read its options from the second line. Commit the file with mode 100755 (see
"Bash Shebang Paths" in `CLAUDE.md`).

### Module Structure
```scheme
(use-modules (ice-9 pretty-print)
             (ice-9 match)
             (ice-9 rdelim)
             (srfi srfi-1)
             (srfi srfi-26))  ; cut/cute for partial application
```

### Common Patterns

#### Bash → Guile

**Command execution:**
```bash
# Bash
output=$(command arg1 arg2)
if [ $? -eq 0 ]; then
    echo "Success"
fi
```

```scheme
;; Guile
(use-modules (ice-9 popen) (ice-9 rdelim))

(let* ((port (open-input-pipe "command arg1 arg2"))
       (output (read-string port))
       (status (close-pipe port)))
  (if (zero? status)
      (display "Success\n")))
```

**File operations:**
```bash
# Bash
if [ -f "$file" ]; then
    content=$(cat "$file")
fi
```

```scheme
;; Guile
(when (file-exists? file)
  (let ((content (call-with-input-file file read-string)))
    ...))
```

**Argument parsing:**
```bash
# Bash
while [[ $# -gt 0 ]]; do
    case $1 in
        --flag) FLAG=true; shift ;;
        *) ARG=$1; shift ;;
    esac
done
```

```scheme
;; Guile
(use-modules (ice-9 getopt-long))

(define option-spec
  '((flag (single-char #\f) (value #f))
    (arg (single-char #\a) (value #t))))

(let ((options (getopt-long (command-line) option-spec)))
  (define flag (option-ref options 'flag #f))
  (define arg (option-ref options 'arg #f))
  ...)
```

## Testing Requirements

Each converted script must have:

1. **Unit tests** in `lib/tests/test-<script-name>.scm`
2. **Integration tests** verifying behavior matches bash version
3. **Docker tests** ensuring Guile dependencies are available
4. **Documentation** explaining any behavior changes

## Status Tracking

Measured with `git ls-files` and `wc -l` on 2026-12-07.

| Script | Lines | Status | Tests |
|--------|-------|--------|-------|
| `lib/guile-config-helper.scm` | 774 | Done | `lib/tests/test-config-helper-*.scm` |
| `lib/bootstrap-installer.scm` | 813 | Done (behind the `.sh` forwarder) | `lib/tests/test-bootstrap.scm` |
| `lib/clean-install.scm` | 157 | Done | `lib/tests/test-guix-tools.scm` |
| `lib/verify-guix-install.scm` | 713 | Done | `lib/tests/test-verify-guix-install.scm` |
| `lib/verify-postinstall.scm` | 156 | Done | `lib/tests/test-guix-tools.scm` |
| `lib/channel-utils.scm` | 307 | Done | `lib/tests/test-guix-tools.scm` |
| `raspberry-pi/postinstall/templates/setup-config.scm` | 207 | Done | `lib/tests/test-guix-tools.scm` |
| `postinstall/lib.scm` | 1006 | Done | `postinstall/tests/test-customize.scm` |
| `*/postinstall/customize.scm` (4 platforms) | 104-273 | Done | `postinstall/tests/test-customize.scm` |
| `postinstall/recipes/add/**/*.scm` | various | Done | `test/test-recipe-script.sh` (run by hand); `gips.scm` and `personal-sync.scm` also have `--self-test` |
| `cmd/recovery/main.go` (Go, not Guile) | 759 | Replaces `lib/recovery-complete-install.sh` | `cmd/recovery/main_test.go` |

## Current State

There is no conversion work in progress. The tree holds no bash version of
any script in the table above. `archive/tools/converted-scripts/` still holds the
batch-generated postinstall copies (`postinstall_*.scm`, `postinstall/...`)
and `update-manifest.scm`; the deployed versions are the files in the table,
not those copies.

**Analysis documents** (written while the recipes were being deployed):
- `archive/docs/CONVERTED_SCRIPTS_ANALYSIS.md` - Analysis of the converted scripts, risk levels, approaches
- `archive/docs/SCRIPT_REVIEW_add-fonts.md` - Review of the add-fonts conversion
- `archive/docs/TESTING_RESULTS.md` - Test results and issues found

**Test Infrastructure**:
- `test/test-recipe-script.sh` - Automated test runner for recipe scripts
- `test/fixtures/postinstall-recipes/` - Test fixtures (minimal-config.scm, existing-packages-config.scm, has-fonts-config.scm)
- `./run-tests.sh` runs the Guile suites in `lib/tests/` and `postinstall/tests/`

## Migration Path

For each script:

1. **Analyze** - Understand current bash implementation
2. **Design** - Plan Guile equivalent with better structure
3. **Implement** - Write .scm version alongside .sh
4. **Test** - Comprehensive testing in Docker + real Guix
5. **Document** - Update all references and docs
6. **Deploy** - Switch references from .sh to .scm
7. **Deprecate** - Mark .sh as deprecated
8. **Remove** - Delete .sh after stable period

## Notes

- **Coexistence**: none remains; each `.sh` was deleted once its `.scm` replaced it. Older versions are in git history.
- **Knowledge Base**: See [GUILE_KNOWLEDGE.md](GUILE_KNOWLEDGE.md) for lessons learned and best practices
- **Read First**: Review GUILE_KNOWLEDGE.md before starting any Guile development work
