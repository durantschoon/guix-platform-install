# Installed layout of `~/guix-customize`

The contract between the two delivery paths and every customize menu.
`lib.DownloadCustomizationTools` (Go, run by the installer) and
`lib/bootstrap-postinstall.scm` (Guile, run by hand after boot) both create
this tree, and the menus assume nothing beyond it.

```
~/guix-customize/
  customize                      -> the platform's customize.scm (file or symlink)
  <platform>/postinstall/customize.scm
  postinstall/lib.scm
  postinstall/recipes/add/{spacemacs,development,fonts}.scm
  postinstall/recipes/add/doom/emacs.scm
  postinstall/recipes/add/vanilla/emacs.scm
  lib/guile-config-helper.scm
  lib/guix-channels.scm          the pinned Guix the helper can run with
  lib/vendor/guix/{profiling,memoization,colors,i18n,diagnostics,read-print}.scm  Guix modules the helper falls back to
```

`<platform>` is `cloudzy`, `framework`, `framework-dual` or `raspberry-pi`.
Every path except `customize` is the file's path in this repository, so a
checkout of the repository is also a valid install root.

Both delivery paths create `customize` as a symlink to
`<platform>/postinstall/customize.scm`. No `.sh` file is part of the layout.

## Finding INSTALL_ROOT

Every menu finds the install root in this order:

1. the `INSTALL_ROOT` environment variable, if it is set;
2. the first directory, walking up from the script's resolved real path,
   that contains `postinstall/lib.scm`;
3. `~/guix-customize`.

Step 2 resolves symlinks first, so `~/guix-customize/customize` (the link)
and `~/guix-customize/<platform>/postinstall/customize.scm` (the file) both
find `~/guix-customize`, and a menu run from a repository checkout finds the
checkout.

The procedure is `resolve-install-root` in `postinstall/lib.scm`. A menu has
to find `lib.scm` before it can call it, so each `customize.scm` starts with
the same few lines of inline bootstrap doing the same walk; keep them
identical across the menus.

## Where the lists live

| Place | What |
|---|---|
| `lib.CustomizationFiles` in `lib/common.go` | what the installer downloads, per platform |
| `customization-files` in `lib/bootstrap-postinstall.scm` | what the bootstrap downloads and checksum-verifies |
| `TestCustomizationFiles`, `TestCustomizationFilesMatchBootstrap` in `lib/common_test.go` | this layout, and that the two lists agree |
| test 9 in `postinstall/tests/test-customize.scm` | every layout path (all four platforms) is in a manifest `update-manifest.sh` generates |

Change all of them together.
