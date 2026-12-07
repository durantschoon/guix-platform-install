# Shared Post-Installation Recipes

Common customization recipes that work across all platforms (cloudzy, framework, framework-dual, raspberry-pi),
and the Guile menus that run them.

## What Are Recipes?

Recipes are modular, reusable Guile scripts under `recipes/add/` that add specific features to your Guix system. They're designed to be:

- **Platform-agnostic**: Work on VPS, laptop, single-boot, dual-boot
- **Standalone**: Can be run individually or from customize tools
- **Safe**: Backup config before making changes
- **Idempotent**: Safe to run multiple times

## Available Recipes

### recipes/add/personal-config.scm — start here

The first postinstall step: turn a machine that merely boots into your machine.
It installs `git`, sets up an SSH key and pauses while you register it, clones
your own configuration repository, and runs whatever that repository declares.

Unlike every other recipe here, it needs nothing already on the machine:

```sh
wget -qO- https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/postinstall/recipes/add/personal-config.scm \
  | guile --no-auto-compile -s /dev/stdin
```

A fresh Guix System has `wget`, `guile` and `nss-certs` but no `git`, `curl`,
`gnu-make` or OpenSSH client — so the entry point assumes only the first three
and provisions the rest. The pipe is safe because every prompt reads `/dev/tty`.

What it runs is declared by a `guix-personal.scm` file at the root of *your*
repository, not by anything in this one:

```scheme
(personal-config
  (version 1)
  (requires "git" "gnu-make" "zsh")
  (steps
    (step (name "home") (run "make apply")
          (description "guix home reconfigure") (default? #t))
    (step (name "keyd") (run "make setup-keyd")
          (description "Physical machines only"))))
```

Full specification: [../docs/PERSONAL_CONFIG_CONTRACT.md](../docs/PERSONAL_CONFIG_CONTRACT.md)

Other entry points, all offline and side-effect free:

```sh
--validate FILE   parse and check a contract
--plan DIR        show what an already-cloned repository would run
--init [DIR]      write a starter contract from what a repository contains
--self-test       check the pure helpers
```

Also reachable as option `p` in `cloudzy/postinstall/customize.scm`, and
documented for Oracle first boot in [../oracle/postinstall/README.md](../oracle/postinstall/README.md).

---

### recipes/add/spacemacs.scm

Installs Spacemacs, a community-driven Emacs distribution.

**What it does:**
- Adds Emacs package to config.scm
- Clones Spacemacs from GitHub
- Creates basic .spacemacs configuration
- Backs up existing .emacs.d if present

**Usage:**
```bash
# From the customize menu
~/guix-customize/customize  # then press 's'

# Standalone
CONFIG_FILE=/etc/config.scm guile --no-auto-compile -s postinstall/recipes/add/spacemacs.scm
```

---

### recipes/add/development.scm

Installs common development tools and programming languages (git, vim,
emacs, make, gcc-toolchain, python, node, go, curl, wget, ripgrep, fd, tmux,
htop).

**Usage:**
```bash
~/guix-customize/customize  # then press 'd'
CONFIG_FILE=/etc/config.scm guile --no-auto-compile -s postinstall/recipes/add/development.scm
```

---

### recipes/add/fonts.scm

Installs programming and general-purpose fonts (Fira Code, JetBrains Mono,
DejaVu, Liberation, GNU FreeFont, Font Awesome, Google Noto).

**Usage:**
```bash
~/guix-customize/customize  # then press 'f'
CONFIG_FILE=/etc/config.scm guile --no-auto-compile -s postinstall/recipes/add/fonts.scm
```

**After installation:**
```bash
# Rebuild font cache
fc-cache -f -v
```

---

### recipes/add/doom/emacs.scm and recipes/add/vanilla/emacs.scm

Doom Emacs and a minimal vanilla Emacs. Not on a menu key; run them
standalone the same way.

---

## How Recipes Work

### Installed layout

The installer (`lib.DownloadCustomizationTools`) and
`lib/bootstrap-postinstall.scm` both create the tree described in
[LAYOUT.md](LAYOUT.md):

```
~/guix-customize/
  customize                      -> <platform>/postinstall/customize.scm
  <platform>/postinstall/customize.scm
  postinstall/lib.scm
  postinstall/recipes/add/{spacemacs,development,fonts}.scm
  postinstall/recipes/add/doom/emacs.scm
  postinstall/recipes/add/vanilla/emacs.scm
  lib/guile-config-helper.scm
```

### Integration with the customize menus

The menus are Guile: `cloudzy/postinstall/customize.scm`,
`framework/postinstall/customize.scm`,
`framework-dual/postinstall/customize.scm` and
`raspberry-pi/postinstall/customize.scm`. Each one loads
`postinstall/lib.scm` and describes its menu as data, a list of
`(key label action)` entries, which the shared `run-menu` runs. Menu input
is read from `/dev/tty`, never stdin.

Recipes are run as separate processes, never loaded into the menu:

```scheme
(menu-entry "s" "Install Spacemacs (Emacs distribution)"
            (recipe-action install-root config-file "spacemacs"))
```

`recipe-action` runs `guile --no-auto-compile -s
postinstall/recipes/add/spacemacs.scm` with `CONFIG_FILE` set, reports the
exit status, and returns to the menu even when the recipe fails.

### Recipe template

```scheme
#!/run/current-system/profile/bin/guile \
--no-auto-compile -s
!#

;;; Shared recipe: Description

(use-modules (ice-9 format))

(define config-file
  (or (getenv "CONFIG_FILE") "/etc/config.scm"))

(define (add-your-feature)
  (format #t "\n=== Installing Your Feature ===\n\n")
  ;; Modify config-file as needed; back it up first.
  (format #t "  [OK] Feature installed!\n")
  (format #t "  Apply changes with: sudo guix system reconfigure /etc/config.scm\n"))

(add-your-feature)
```

Output stays ASCII (`[OK]`, `[WARN]`, `[ERROR]`); write escape sequences
as `"\x1b["`, never `"\033["`. Prompts read `/dev/tty`.

---

## Creating New Recipes

1. **Create the script** at `postinstall/recipes/add/yourfeature.scm`
   (follow the template above) and `chmod +x` it.

2. **Test standalone:**
   ```bash
   CONFIG_FILE=/tmp/config-copy.scm guile --no-auto-compile -s postinstall/recipes/add/yourfeature.scm
   ```

3. **Add it to a menu:** one entry in the platform's `*-menu-entries`
   procedure, and its key in that menu's sections list:

   ```scheme
   (menu-entry "y" "Add your feature" (recipe "yourfeature"))
   ```

4. **Deliver it:** add the path to `lib.CustomizationFiles` (lib/common.go),
   `customization-files` (lib/bootstrap-postinstall.scm) and LAYOUT.md.
   `lib/common_test.go` fails if the Go and Guile lists disagree.

5. **Document it** in this README

The bash recipes (`postinstall/recipes/add-*.sh`) and `postinstall/lib.sh`
are gone; every platform's menu runs the Guile recipes above.

---

## Benefits of Shared Recipes

- **Write once, use everywhere**: the same Spacemacs recipe works on VPS, Framework 13, any platform
- **Consistent experience**: all users get the same Spacemacs setup, development tools, fonts
- **Easy to maintain**: fix bugs in one place
- **Discoverable**: browse `recipes/add/`; visible in all customize menus

---

## Platform-Specific vs Shared

**Use shared recipes for:**
- Development tools (git, vim, languages)
- Editors (Spacemacs, Neovim configs)
- Fonts
- Common packages
- General utilities

**Use platform-specific menu actions for:**
- SSH (critical for VPS, optional for laptop)
- Desktop environments (not needed on VPS)
- Hardware firmware (Framework WiFi, specific to laptop)
- Power management (laptop-specific)
- Dual-boot configuration (framework-dual only)

---

## Examples

### Install Spacemacs on Framework 13 laptop

```bash
~/guix-customize/customize
# Press 4 to add WiFi firmware first
# Press 2 to add desktop (GNOME)
# Press s to install Spacemacs
# Press r to reconfigure
# Launch emacs to complete Spacemacs setup
```

### Install dev tools on VPS

```bash
~/guix-customize/customize
# Press 1 to add SSH (critical!)
# Press d to install development tools
# Press r to reconfigure
```

### Install fonts on dual-boot system

```bash
~/guix-customize/customize
# Press 0 to add NetworkManager, 4 to add WiFi firmware
# Press 2 to add desktop
# Press f to install fonts
# Press r to reconfigure
# Run: fc-cache -f -v
```

---

## See Also

- Platform customize menus (Guile):
  - `cloudzy/postinstall/customize.scm` - VPS/server focus
  - `framework/postinstall/customize.scm` - Laptop single-boot
  - `framework-dual/postinstall/customize.scm` - Laptop dual-boot
  - `raspberry-pi/postinstall/customize.scm` - Raspberry Pi 4
- Installed layout: [LAYOUT.md](LAYOUT.md)
- Main customization guide: `CUSTOMIZATION.md`
- Repository structure: [`../docs/STRUCTURE.md`](../docs/STRUCTURE.md)
