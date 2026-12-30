# Guix Installation Scripts

Modular scripts for installing minimal Guix OS on different platforms with
automated hardware detection, safety checks, and guided workflows.

**AI-Assisted Development:** This project was developed with significant contributions from Claude (Anthropic), ChatGPT-4 (OpenAI), and Cursor's native LLM agents. The codebase, documentation, and troubleshooting guides were collaboratively created through iterative human-AI pairing.

buymeacoffee.com/durantschoon (🙏 help support my LLM habit)

**New to Guix?** [Guix System on Oracle Cloud's free tier](https://durantschoon.github.io/guix-platform-install/)
walks through getting a free always-on Guix machine, written for someone who has
never used Guix. It is a description of the flow, not a button — it deploys
nothing and asks you for nothing. Parts are still unfinished, and the page says
which. Source: [`web/index.html`](web/index.html).

## ⚠️ Choose Your Platform

**Pick the right installer for your use case:**

| Platform | Use Case | Data Safety | Requirements |
|----------|----------|-------------|--------------|
| **[`framework`](framework/)** | Framework 13 single-boot | ⚠️ **WIPES ENTIRE DISK** | Framework 13, no existing OS needed |
| **[`framework-dual`](framework-dual/)** | Framework 13 dual-boot with Pop!_OS | ✅ **PRESERVES existing OS** | Framework 13 with Pop!_OS already installed |
| **[`oracle`](oracle/)** | Oracle Cloud Always Free (x86_64; aarch64 image in progress) | N/A (Image-based) | OCI account (QCOW2 custom image); [newcomer walkthrough](docs/ORACLE_NEWCOMER_WALKTHROUGH.md) |
| **[`raspberry-pi`](raspberry-pi/)** | Raspberry Pi 3/4/5 | N/A (Image-based) | Apple Silicon Mac for building |
| **[`cloudzy`](cloudzy/)** | Fresh paid VPS (Cloudzy, etc.); needs re-testing | ⚠️ **WIPES ENTIRE DISK** | VPS with Guix ISO access |

### Hardware Requirements

- **Disk Space**: 40GB minimum (60GB+ recommended)
- **RAM**: 2GB minimum (4GB+ recommended)
- **Architecture**: x86_64 (Framework, Oracle E2.1.Micro, VPS) or aarch64 (Raspberry Pi; Oracle A1.Flex image in progress)
- **Secure Boot**: Not supported - disable in BIOS before installation

---

## Quick Install

**One command from Guix ISO:**

```bash
curl -fsSL https://raw.githubusercontent.com/durantschoon/\
guix-platform-install/main/lib/bootstrap-installer.sh | \
bash -s -- <platform>
```

Replace `<platform>` with: `framework`, `framework-dual`, or `cloudzy`
(Oracle and the Raspberry Pi are image-based and do not use this command)

**⚠️ WARNING:** `framework` and `cloudzy` will **WIPE YOUR ENTIRE DISK**.
Only use on fresh systems.

See [`QUICKSTART.md`](QUICKSTART.md) for complete instructions.

## 📖 Documentation Guide

**Choose your documentation path:**

- 🚀 **New to Guix?** → [`QUICKSTART.md`](QUICKSTART.md) - Simple, step-by-step guide
- 🔧 **Experienced with Guix?** → [`docs/GUIDE_SEASONED_GUIX.md`](docs/GUIDE_SEASONED_GUIX.md) - Advanced configuration, channel pinning, custom packages
- 💻 **Setting up dual-boot?** → [`docs/GUIDE_DUAL_BOOT.md`](docs/GUIDE_DUAL_BOOT.md) - Framework 13 + Pop!_OS dual-boot guide
- 📚 **Need technical reference?** → [`docs/GUIDE_REFERENCE.md`](docs/GUIDE_REFERENCE.md) - Troubleshooting, technical deep-dives, recovery
- 👨‍💻 **Contributing to this project?** → [`docs/GUIDE_CONTRIBUTING.md`](docs/GUIDE_CONTRIBUTING.md) - Developer documentation, code patterns, testing
- 🖥️ **Platform-specific help?** → See platform READMEs: [`framework/README.md`](framework/README.md), [`framework-dual/README.md`](framework-dual/README.md), [`oracle/README.md`](oracle/README.md), [`raspberry-pi/README.md`](raspberry-pi/README.md), [`cloudzy/README.md`](cloudzy/README.md)

**Not sure where to start?** See [`docs/README.md`](docs/README.md) for complete documentation navigation with suggested reading paths.

## Quick Navigation

- ⚡ **Quick Start Guide**: See [`QUICKSTART.md`](QUICKSTART.md) -
  Complete workflow from ISO to customized system
- 🎨 **Customization Guide**: See
  [`postinstall/CUSTOMIZATION.md`](postinstall/CUSTOMIZATION.md) -
  Add features after minimal install
- 📦 **Channel Management**: See
  [`postinstall/CHANNEL_MANAGEMENT.md`](postinstall/CHANNEL_MANAGEMENT.md) -
  Configure Guix channels (nonguix, custom repos)
- 🌍 **Mirror Configuration**: See [`lib/mirrors.md`](lib/mirrors.md) -
  Optimize download speeds globally
- 🔄 **P2P Binary Sync (GIPS)**: See
  [`docs/GIPS_MULTI_MACHINE_SYNC.md`](docs/GIPS_MULTI_MACHINE_SYNC.md) -
  Binary substitute sharing between your own machines via IPFS, with no VPN
  or port-forwarding (setup is a few commands per machine, not zero). Whether
  it is faster than the central servers is unmeasured; the experiment is
  specified in [`docs/GIPS_BENCHMARK_PROTOCOL.md`](docs/GIPS_BENCHMARK_PROTOCOL.md)
- 📚 **Installation Knowledge**: See
  [`docs/INSTALLATION_KNOWLEDGE.md`](docs/INSTALLATION_KNOWLEDGE.md) -
  Deep technical details and lessons learned
- 🔧 **Troubleshooting**: See
  [`docs/TROUBLESHOOTING.md`](docs/TROUBLESHOOTING.md) -
  Common issues and solutions
- ✅ **Verification Guide**: See
  [`docs/VERIFICATION.md`](docs/VERIFICATION.md) -
  Verify installation integrity
- 💻 **Framework 13 Single-Boot**: See [`framework/README.md`](framework/README.md)
- 💻 **Framework 13 Dual-Boot**: See [`framework-dual/README.md`](framework-dual/README.md)
- ☁️ **Oracle Cloud Always Free**: See [`oracle/README.md`](oracle/README.md),
  or [`docs/ORACLE_NEWCOMER_WALKTHROUGH.md`](docs/ORACLE_NEWCOMER_WALKTHROUGH.md) if new to Guix
- 🥧 **Raspberry Pi 3/4/5** (Experimental): See
  [`raspberry-pi/README.md`](raspberry-pi/README.md)
- 🚀 **VPS Installation** (paid, needs re-testing): See [`cloudzy/README.md`](cloudzy/README.md)

---

## Installation Philosophy

### Minimal First, Customize Later

All installation scripts create a **truly minimal** bootable Guix system:

- ✅ Base system packages only
- ✅ User account with sudo access
- ❌ No desktop environment
- ❌ No SSH server
- ❌ No extra packages

**Why?** Get a working system fast (~10 min), boot into it (free of ISO!),
then customize for your exact needs.

**Workflow:**

1. Install minimal Guix from ISO (scripts 01-04)
2. Boot into installed system
3. Customize using `guix-customize` tool or manual config edits

See [`QUICKSTART.md`](QUICKSTART.md) for complete workflow.

---

## Installation Types

### 1. Framework 13 Single-Boot

**⚠️ THIS WILL DESTROY ALL DATA ON THE TARGET DEVICE!**

Designed for **Framework 13 laptops** where you want Guix as your only OS:

- **Wipes the entire disk** and creates new partitions
- **Destroys all existing data** on the laptop
- **Replaces any existing OS** with minimal Guix
- **WiFi firmware** needed after boot (add via customize tool)

**Prerequisites:**

- Fresh Framework 13 or willingness to wipe everything
- Guix live ISO
- Backup of all important data

**Installation:** See [`framework/README.md`](framework/README.md)

**After Boot:** See
[`postinstall/CUSTOMIZATION.md`](postinstall/CUSTOMIZATION.md) to add
WiFi/desktop

---

### 2. Framework 13 Dual-Boot

**Safe dual-boot installation alongside existing Pop!_OS.**

Designed for Framework 13 laptops with existing Pop!_OS installations:

- **Preserves** existing Pop!_OS installation
- **Reuses** existing EFI System Partition
- **Creates** new Guix partition in free space
- **Shares** bootloader with Pop!_OS

**Prerequisites:**

- Existing Pop!_OS installation
- At least 40-60GB free space (unallocated)
- Backup of important data

**Installation:** See [`framework-dual/README.md`](framework-dual/README.md)

**After Boot:** See
[`postinstall/CUSTOMIZATION.md`](postinstall/CUSTOMIZATION.md) to add
desktop/WiFi

---

### 3. Oracle Cloud Always Free

**Image-based: no ISO, no disk wiping.** OCI cannot boot an installer ISO, so a
prebuilt Guix System image is imported as a custom image and launched. Your
SSH key is supplied at launch, so one published image serves everyone.

- **x86_64** `VM.Standard.E2.1.Micro` (1 GiB RAM): published image, verified
  on live instances
- **aarch64** `VM.Standard.A1.Flex` (up to 24 GB RAM): image in progress
  (`CHECKLIST.md` G2.0)

**New to Guix or Oracle?** Follow
[`docs/ORACLE_NEWCOMER_WALKTHROUGH.md`](docs/ORACLE_NEWCOMER_WALKTHROUGH.md):
browser console only, no Guix needed on your own computer.

**Building the image yourself:** See [`oracle/README.md`](oracle/README.md)

**After Boot:** See
[`oracle/postinstall/README.md`](oracle/postinstall/README.md)

---

### 4. Raspberry Pi (Apple Silicon Required)

⚠️ **REQUIRES APPLE SILICON MAC** - Build Raspberry Pi images on M1/M2/M3/M4 Macs.

Designed for building **Raspberry Pi 3/4/5** images using Apple Silicon:

- **Build on Mac** with Apple Silicon (M1/M2/M3/M4)
- **Native ARM64** compilation (no cross-compilation needed)
- **Single image** works on Pi 3, 4, and 5 (all aarch64)
- **Manual firmware** addition (licensing restrictions)
- **Flash to SD card** and boot on any compatible Raspberry Pi

**Prerequisites:**

- **Apple Silicon Mac** (M1, M2, M3, or M4) - Intel Macs won't work
- **Raspberry Pi** (3, 4, or 5)
  - Pi 5: 4GB+ recommended (best performance)
  - Pi 4: 2GB+ works well
  - Pi 3: 1GB (headless/server only)
- MicroSD card (32GB+, Class 10)
- Guix installed on your Mac
- Balena Etcher or `dd` for SD card flashing

**Installation:** See [`raspberry-pi/README.md`](raspberry-pi/README.md)
**After Boot:** Use customize tool + shared recipes

**Why Apple Silicon?**

- Native ARM64 architecture (same as all Raspberry Pi models)
- Fast builds without emulation
- Build once, works on Pi 3, 4, and 5
- Proven workflow on M-series Macs
- Simplified process compared to cross-compilation

---

### 5. VPS Fresh Install (Cloudzy)

> **Paid option, lowest priority, needs re-testing.** Kept because a VPS
> with Guix ISO access is a real use case. Whether this installer still works
> end to end is to be revisited; Oracle's free tier covers the cloud case for
> now.

**⚠️ THIS WILL DESTROY ALL DATA ON THE TARGET DEVICE!**

Designed for **fresh VPS instances** where you want to completely replace
the existing system with Guix. It will:

- **Wipe the entire disk** and create new partitions
- **Destroy all existing data** on the target device
- **Replace the operating system** with minimal Guix
- **No SSH/desktop** until you customize after boot

### ✅ **Safe to Use When:**

- You have a **fresh VPS instance** with no important data
- You're running from a **Guix live ISO**
- You want to **completely replace** the existing system
- You're **100% certain** you're targeting the right device

### ❌ **DO NOT USE When:**

- You have **important data** on the target device
- You're running on a **production server** with existing data
- You're **unsure** which device will be targeted
- You want to **preserve** any existing data or system

### 🛡️ **Safety Features:**

- Script detects if you're not on a Guix live ISO
- Script warns if multiple filesystems are mounted (existing system)
- Script shows which device will be targeted before proceeding
- **10-second delay** when warnings are triggered (time to abort)

**If you're not absolutely certain you're in the right situation, STOP NOW!**

**Installation:** See [`cloudzy/README.md`](cloudzy/README.md)

**After Boot:** See
[`postinstall/CUSTOMIZATION.md`](postinstall/CUSTOMIZATION.md) to add
SSH/packages

---

## Global Mirror Optimization

The installer picks Git and substitute mirrors by region, for the `cloudzy`,
`framework` and `framework-dual` installers.

### Region Detection

Set `GUIX_REGION`, or leave it unset and the region is derived from your
timezone (`TIMEZONE`, then `/etc/timezone`, then `TZ`). The region sets:

- **Git mirror** for `guix pull` and the channel URLs in `channels.scm`
- **Substitute servers** passed to `guix system init` / `guix build`
- **framework-dual only:** the same channel URLs and substitute servers in
  the installed system's `/etc/config.scm`

Pinned channel commits and introductions never change, and no new signing
keys are trusted: the mirrors serve substitutes signed by the official build
farms.

### Supported Regions

- 🇨🇳 **Asia/China** (`asia`, `china`, `cn`): SJTU Git and substitute mirror,
  Tsinghua (TUNA) substitutes, official servers as fallback. Speed gains are
  unmeasured. The TUNA substitute URL returned 404 when probed on 2026-12-07.
- 🇪🇺 **Europe** (`europe`, `eu`): Bordeaux build farm first, then CI; Savannah Git
- 🇺🇸 **Americas** (`americas`, `us`, `na`): CI first, then Bordeaux; Savannah Git
- 🌍 **Global** (`global`, default): same as Americas

An unrecognised `GUIX_REGION` stops the installer with an error.

### Manual Override

```bash
# Set region before installation
export GUIX_REGION="asia"
bash lib/bootstrap-installer.sh <platform>

# Or override individual mirrors
export GUIX_GIT_URL="https://your-mirror.example.com/guix.git"
export NONGUIX_GIT_URL="https://your-mirror.example.com/nonguix.git"
export GUIX_SUBSTITUTE_URLS="https://your-mirror.example.com/substitutes https://ci.guix.gnu.org"
```

The installer logs what it chose at the start of system init:
`[INFO] Mirrors: region=... guix=... nonguix=... substitutes=...`

**Full documentation:** [`lib/mirrors.md`](lib/mirrors.md)

---

## Architecture

### New Safety Checks and Logging

- Mounts use filesystem labels (`/dev/disk/by-label/GUIX_ROOT` and `EFI`) for reliability
- Installers verify labels exist before mounting and warn if free space on `/mnt` is < 40GiB
- Command output is tee-logged to `/tmp/guix-install.log` during system init steps
- If an install fails, review `/tmp/guix-install.log` for details

### Go-Based Installer (ISO Platforms)

All ISO-based platforms (`cloudzy`, `framework`, `framework-dual`) use a **Go-based installer** (`run-remote-steps.go`) for reliability and type safety. Image-based platforms (`oracle` and `raspberry-pi`) build declarative disk images instead — see [`oracle/README.md`](oracle/README.md) and [`raspberry-pi/README.md`](raspberry-pi/README.md).

**Benefits:**

- ✅ No bash variable passing issues
- ✅ Type-safe error handling
- ✅ Built-in verification via Git and Go modules
- ✅ Easier to debug and maintain

**Prerequisites (install on Guix ISO first):**

```bash
guix install go gcc-toolchain curl perl rsync
source ~/.guix-profile/etc/profile
```

**Usage from Guix ISO:**

Step 1: Verify the manifest checksum (get this from your local machine after running `./update-manifest.sh`):

**Option A: Hex hash verification (traditional method):**
```bash
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/SOURCE_MANIFEST.txt | shasum -a 256
# Compare the output with the expected hash from update-manifest.sh output
```

**Option B: Word-based verification (easier to read aloud/verify):**
```bash
# After bootstrap builds hash-to-words tool (see Step 2):
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/SOURCE_MANIFEST.txt | shasum -a 256 | awk '{print $1}' | ./hash-to-words
# Compare the word output with the expected words from update-manifest.sh
```

The word-based method converts the 64-character hex hash into a series of readable English words, making it easier to verify over phone/voice or when comparing manually.

Step 2: Download and run the bootstrap:

```bash
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh -o bootstrap.sh
bash bootstrap.sh
```

**For specific version:**

```bash
export GUIX_INSTALL_REF=v0.1.6  # Use a specific tag
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/${GUIX_INSTALL_REF}/lib/bootstrap-installer.sh -o bootstrap.sh
bash bootstrap.sh
```

**Verification strategy:**

1. Git verifies commit/tag integrity when cloning
2. Go verifies go.mod (and go.sum if external deps exist)
3. Source compiled locally before execution

**Interactive installation flow:**

The installer prompts before each step:

- Answer **"Y"** (yes) to run the step - idempotent design skips already-completed work
- Answer **"n"** (no) to skip and exit - useful for pausing installation

**Idempotency for safe reruns:**

- Step 1: Skips formatting if partition already has ext4 filesystem
- Step 2: Skips store sync if /mnt is mounted and populated
- Step 3: Skips config generation if /mnt/etc/config.scm exists

This means you can safely rerun after interruptions - answer "yes" to all steps and only incomplete work will be performed.

**Manual build (for advanced users):**

```bash
git clone --depth 1 --branch main https://github.com/durantschoon/guix-platform-install.git
cd guix-platform-install
go build -o run-remote-steps .
./run-remote-steps
```

---

## Preparation

### On local machine

Before running the bootstrap on the Guix ISO, record the SHA-256 hash of `SOURCE_MANIFEST.txt` from the same branch or tag you will install from:

```bash
# For testing latest changes (main branch)
shasum -a 256 SOURCE_MANIFEST.txt

# For a specific release tag
git checkout v0.1.6
shasum -a 256 SOURCE_MANIFEST.txt
```

Compare this hash (or its `./hash-to-words` output from `./update-manifest.sh`) when prompted during `lib/bootstrap-installer.sh`.

Once you confirm it, the bootstrap also checks its own Guile code (`lib/bootstrap-installer.scm`, which `lib/bootstrap-installer.sh` downloads and runs) against that manifest, and stops if they differ.

## Environment Variables

### Pre-Installation Setup (Recommended)

Set these environment variables **before** running the bootstrap script to customize your installation:

```bash
# User configuration
export USER_NAME="yourname"
export FULL_NAME="Your Full Name"
export TIMEZONE="America/New_York"
export HOST_NAME="my-guix-system"

# High-DPI display: Set larger console font before installer runs
export USEBIGFONT="1"  # Use default (solar24x32), or specify any font name from consolefonts directory

# Keyboard: Swap Caps Lock and Left Ctrl (useful for Emacs users)
export KEYBOARD_LAYOUT="us:ctrl:swapcaps"  # or "us" for standard layout

# Then run bootstrap
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh | bash -s -- <platform>
```

**Benefits:**
- **USEBIGFONT**: Larger console font makes installer output easier to read on high-DPI displays (Framework 13, etc.)
- **KEYBOARD_LAYOUT**: Caps Lock ↔ Ctrl swap is applied at first login (no need to configure manually)

### DEVICE (auto-detected)

The `DEVICE` environment variable specifies the target storage device for installation. If not set, the script automatically detects from common VPS device names in order of preference:

- `/dev/sda` - Standard SATA/SCSI devices (most common)
- `/dev/vda` - Virtio block devices (KVM/QEMU)
- `/dev/xvda` - Xen virtual block devices
- `/dev/nvme0n1` - NVMe SSD devices (first drive)
- `/dev/nvme1n1` - NVMe SSD devices (second drive)
- `/dev/sdb` - Secondary SATA/SCSI devices
- `/dev/vdb` - Secondary Virtio block devices

You can override with: `DEVICE="/dev/sdb"`

### BOOT_MODE (auto-detected)

The `BOOT_MODE` environment variable specifies the boot mode for the system. If not set, the script automatically detects whether the system uses BIOS or UEFI boot:

- **UEFI**: Uses `grub-efi-bootloader` with `/boot/efi` target
- **BIOS**: Uses `grub-bootloader` with device target

You can override with: `BOOT_MODE="bios"` or `BOOT_MODE="uefi"`

### SWAP_SIZE (default: 4G)

The `SWAP_SIZE` environment variable controls the size of the swap file created during installation. The default of 4G is chosen because:

- **VPS Compatibility**: Covers most VPS memory configurations (1-8GB RAM)
- **Guix Requirements**: Guix package compilation and system updates are memory-intensive
- **Modern Best Practices**: 2-4GB is recommended for systems with 1-8GB RAM
- **Safety Margin**: Provides headroom for memory spikes and system stability
- **Hibernation Support**: Allows for suspend-to-disk if needed

You can customize the swap size using formats like:

- `SWAP_SIZE="2G"` - 2 gigabytes
- `SWAP_SIZE="512M"` - 512 megabytes  
- `SWAP_SIZE="8192K"` - 8192 kilobytes

### USEBIGFONT (optional)

The `USEBIGFONT` environment variable enables automatic setting of a larger console font **before** the installer runs. This makes the installer output easier to read on high-DPI displays (Framework 13, etc.).

**Usage:**
```bash
# Keep current font (skip font change) - EASIEST OPTION
export USEBIGFONT="0"

# Use default font (solar24x32)
export USEBIGFONT="1"  # or "yes", "true", or "t"

# Specify a custom font name (matches on prefix, handles .psf, .psfu, .psf.gz, etc.)
export USEBIGFONT="solar24x32"  # Explicitly use default
export USEBIGFONT="solar24x36"  # Matches solar24x36.psf, solar24x36.psf.gz, etc.
export USEBIGFONT="<font-name>"  # Use any font found in consolefonts directory
```

**What it does:**
- Sets a larger console font immediately when bootstrap script starts
- **`USEBIGFONT="0"`** - Keeps current font (easiest option, no font change)
- If you specify a font name, it matches on prefix (handles `.psf`, `.psfu`, `.psf.gz`, etc.)
- If you use boolean values ("1", "yes", "true", "t"), defaults to `solar24x32`
- If specified font is not found, falls back to `solar24x32`
- Makes installer output easier to read during installation
- Font persists for the duration of the installation session

**Finding available fonts:**
Fonts available on the ISO vary. Check what's available:
```bash
ls /run/current-system/profile/share/consolefonts/
```

**Note:** Available fonts depend on the Guix ISO version. The script will show available fonts if your specified font isn't found. If `solar24x32` isn't available, the script will attempt to find any large font (containing "32" in the name).

**Recommended for:**
- Framework 13 AMD (2256x1504 display)
- Any high-DPI laptop display
- Users who find default console font too small

**Note:** Font is set temporarily for the installation session. To make it permanent, add console-font-service-type to your config.scm after installation (see [`docs/CONSOLE_FONT_TIPS.md`](docs/CONSOLE_FONT_TIPS.md)).

### KEYBOARD_LAYOUT (optional)

The `KEYBOARD_LAYOUT` environment variable configures keyboard layout and options for the installed system. Set this **before** running the bootstrap script.

**Usage:**
```bash
# Standard US layout
export KEYBOARD_LAYOUT="us"

# US layout with Caps Lock ↔ Left Ctrl swap (recommended for Emacs users)
export KEYBOARD_LAYOUT="us:ctrl:swapcaps"
```

**Format:** `layout:option1:option2` (e.g., `us:ctrl:swapcaps`)

**Options:**
- **`us`** - Standard US keyboard layout
- **`us:ctrl:swapcaps`** - US layout with Caps Lock and Left Ctrl swapped (useful for Emacs)

**When to use:**
- Set before bootstrap script to avoid prompts during installation
- Caps Lock ↔ Ctrl swap is especially useful for Emacs users
- Applied automatically at first login (no manual configuration needed)

**Note:** If not set, the installer will prompt you during config generation (step 3).

### GUIX_PLATFORM (default: cloudzy)

The `GUIX_PLATFORM` environment variable specifies which platform's installation scripts to use. If not set, defaults to `cloudzy`:

- **`cloudzy`** (default) - VPS fresh install (Cloudzy and similar providers)
- **`framework`** - Framework 13 single-boot (Guix only)
- **`framework-dual`** - Framework 13 dual-boot with Pop!_OS

You can override with: `GUIX_PLATFORM="framework"` or `GUIX_PLATFORM="framework-dual"`

**Platform-specific script sequences:**

- **cloudzy**: `01-partition` → `02-mount-bind` → `03-config-write` → `04-system-init`
- **framework**: `01-partition` → `02-mount-bind` → `03-config-write` → `04-system-init`
- **framework-dual**: `01-partition-check` → `02-mount-existing` → `03-config-dual-boot` → `04-system-init`

**Note**: Raspberry Pi installation uses a different approach (image-based) and is not supported by this script-based installer.

---

## Development

### Running Tests

For detailed testing information, see [`docs/TESTING.md`](docs/TESTING.md).

Common development tasks have stable GNU Make entry points:

```bash
make help
make check
make test
make manifest
make oracle-help
```

The underlying scripts remain directly executable; Make is a documented
interface, not a second implementation.

**Local Testing** (requires Go 1.21+):

```bash
./run-tests.sh
```

Runs unit tests for:
- Common library functions ([lib/common.go](lib/common.go))
- Platform-specific installation steps
- String operations and error handling
- State management

**Docker Testing** (no local Go installation needed):

```bash
# Run all tests in Docker container
./test-docker.sh

# Open interactive shell for debugging
./test-docker.sh shell

# Clean up Docker volumes
./test-docker.sh clean
```

The Docker environment uses Alpine Linux + Go 1.21 and includes all necessary tools (bash, partitioning utilities, etc.). Works with Docker Desktop or Colima.

**Test Files:**
- [lib/common_test.go](lib/common_test.go) - Unit tests for shared functions
- `*/install/*_test.go` - Platform-specific integration tests
- [cmd/hash-to-words/main_test.go](cmd/hash-to-words/main_test.go) - Hash verification tool tests

See [`docs/TESTING.md`](docs/TESTING.md) for complete test documentation including test structure, coverage details, and how to add new tests.

### Updating Manifest

After modifying installation scripts, update the manifest:

```bash
./update-manifest.sh
```

This regenerates SHA256 checksums for all critical scripts and displays the manifest hash for verification.

### Contributing

**Platform-specific READMEs:**

- [cloudzy/README.md](cloudzy/README.md) - VPS installation
- [framework/README.md](framework/README.md) - Framework 13 single-boot
- [framework-dual/README.md](framework-dual/README.md) - Framework 13 dual-boot
- [oracle/README.md](oracle/README.md) - Oracle Cloud Always Free images
- [raspberry-pi/README.md](raspberry-pi/README.md) - Raspberry Pi images

**Technical documentation:**

- [docs/INSTALLATION_KNOWLEDGE.md](docs/INSTALLATION_KNOWLEDGE.md) - Implementation details and lessons learned
- [CLAUDE.md](CLAUDE.md) - Development notes for AI assistants

## License

This repository is free software: you can redistribute it and/or modify it
under the terms of the GNU General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option)
any later version (GPL-3.0-or-later). This is the same licence as Guix. The
full text is in [COPYING](COPYING).

- `lib/vendor/guix/` holds unmodified files from Guix, under Guix's own
  copyright notices. See [lib/vendor/README.md](lib/vendor/README.md).
- `gips/` is a copy of the separate GIPS project and carries that project's
  terms.
- Some platform recipes can add the nonguix channel (non-free firmware and
  the full Linux kernel). That software is not part of this project, is not
  distributed here, and is fetched by the user's own Guix under its own
  terms.
