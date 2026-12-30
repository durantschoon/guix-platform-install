# Vendored Guix modules

`guix/` holds six files copied unmodified from Guix:

- `guix/read-print.scm`, the reader and printer that keep comments and
  G-expressions (`#~`) in a configuration, and the five Guix modules it needs:
- `guix/i18n.scm`, `guix/diagnostics.scm`, `guix/colors.scm`,
  `guix/memoization.scm` and `guix/profiling.scm`.

## Source

- Repository: <https://git.savannah.gnu.org/git/guix.git> (the URL in
  `lib/guix-channels.scm`; also at <https://codeberg.org/guix/guix.git>).
- Commit: `df2d121208127ac22f10e0f7c2f38d6c74e106a3`, the commit pinned in
  `lib/guix-channels.scm`.
- Each file is byte-identical to `git show <commit>:guix/<name>.scm`.
  `postinstall/tests/test-customize.scm` records their sha256 sums.

## Licence

GPL-3.0-or-later, the licence of Guix and of this repository (see
`COPYING` at the top of the repository). The copyright notices at the top
of each file are Guix's and are kept as they are, including their non-ASCII
names.

## Why they are here

`lib/guile-config-helper.scm` edits `config.scm` through `(guix read-print)`.
An older Guix, such as the distribution Guix 1.4.0 on Ubuntu, cannot read
`#~` with it, or drops the comments inside a G-expression. When the user's
Guix fails the helper's probe, the runner (`postinstall/lib.scm` and
`oracle/postinstall/preferences.scm`) runs the helper with plain `guile` and
`GUIX_PLATFORM_VENDORED_GUIX` set to this directory. The helper then loads
these six files from source, never a compiled copy from elsewhere. Nothing
is downloaded.

Nothing from any channel other than Guix itself is here.

## Refreshing them

When `lib/guix-channels.scm` moves to a new commit:

1. Copy the six files from that same commit, unmodified:

   ```sh
   for m in read-print i18n diagnostics colors memoization profiling; do
     git -C GUIX-CHECKOUT show COMMIT:guix/$m.scm > lib/vendor/guix/$m.scm
   done
   ```

2. Check that `(guix read-print)` still needs only these modules. Its
   `#:use-module` lines, and those of the modules it uses, name no other
   `(guix ...)` module.
3. Update the commit above and the sha256 sums in
   `postinstall/tests/test-customize.scm`.
4. Run `./update-manifest.sh` and the tests.
