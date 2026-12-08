# Framework 13 Dual-Boot Installation Scripts

Scripts for installing minimal Guix OS on Framework 13 alongside an existing Pop!_OS installation.

## ⚠️ IMPORTANT: Dual-Boot Specific Warnings

**These scripts are designed for dual-boot installations ONLY.**

### Prerequisites

- **Existing Pop!_OS installation** with EFI System Partition (ESP)
- **Secure Boot DISABLED** in BIOS
  - Guix does not support Secure Boot
  - Press F2 at boot → Security tab → Disable Secure Boot
  - Framework 13: Boot menu is F12, BIOS is F2
- **Labeled partitions** (filesystem labels in UPPERCASE, set during/after partition creation):
  - ESP labeled as `EFI` (set with: `fatlabel /dev/nvme0n1p1 EFI`)
  - Pop!_OS root optionally labeled as `POPOS_ROOT` (set with: `e2label /dev/nvme0n1pX POPOS_ROOT`)
- **Pre-created partition for Guix** (40-60GB minimum)
  - Use GParted or `parted` to create the partition
  - Leave it unformatted (script will format as ext4)
  - **Label it `GUIX_ROOT` after formatting** (script does this automatically)
- **Optional: Separate /home or /data partition**
  - If you have a separate partition to share between Pop!_OS and Guix
  - **Label the partition `DATA`** (set with: `e2label /dev/nvme0n1p5 DATA`)
  - Script will auto-detect and mount at /data
- **Backup of all important data** before proceeding
- **Running from a Guix live ISO** (not Pop!_OS)

### What These Scripts Do

1. ✅ **Keep** your existing Pop!_OS installation (untouched)
2. ✅ **Reuse** your existing EFI System Partition (ESP)
3. ✅ **Create** a new partition for Guix in free space
4. ✅ **Install** Guix bootloader to ESP (will chain to Pop!_OS)

### What These Scripts DON'T Do

- ❌ Shrink or resize existing partitions (do this manually first if needed)
- ❌ Modify Pop!_OS partitions
- ❌ Create a new ESP (uses existing one)

## Directory Structure

```text
framework-dual/
├── install/                   # ISO phase: Minimal Guix dual-boot installation (Go)
│   ├── 01-partition-check.go
│   ├── 02-mount-existing.go
│   ├── 03-config-dual-boot.go
│   ├── 04-system-init.go
│   ├── state.go
│   └── *_test.go
│
└── postinstall/               # Post-boot phase: Laptop-specific customization
    ├── customize.scm          # Interactive Guile tool for WiFi firmware, desktop, etc.
    └── tests/
```

## Installation Steps (ISO Phase)

Located in `install/` - Go packages compiled and run by `run-remote-steps.go` from the Guix live ISO to create a minimal bootable dual-boot system:

1. **`01-partition-check.go`**: Dual-boot partition setup
   - Detects existing ESP (required for dual-boot)
   - Checks for Pop!_OS installation
   - Verifies sufficient free space (warns if < 40GB)
   - Creates new Guix root partition in free space
   - Requires explicit "YES" confirmation

2. **`02-mount-existing.go`**: Mount existing ESP
   - Mounts new Guix root partition
   - Mounts existing ESP (shared with Pop!_OS)
   - Copies Guix store from ISO
   - Sets up bind mounts

3. **`03-config-dual-boot.go`**: Dual-boot configuration
   - Forces UEFI mode (required for Framework 13)
   - Generates **minimal** `/mnt/etc/config.scm` (no desktop, no SSH)
   - Configures bootloader to share ESP with Pop!_OS
   - Uses `lib/common.go` for config generation

4. **`04-system-init.go`**: System installation
   - Sets up swap space (default 4G)
   - Pulls specified Guix version
   - Initializes the bootable dual-boot system

These steps are invoked automatically by `run-remote-steps.go` via `lib/bootstrap-installer.sh`.

## Customization Tools (Post-Boot Phase)

Located in `postinstall/` - Run after booting into installed minimal Guix system.

**`customize.scm`** - Interactive Framework 13 customization tool (Guile), installed as `~/guix-customize/customize`:

- Add WiFi/Bluetooth firmware (critical for Framework 13)
- Add desktop environment (GNOME/Xfce/MATE/LXQt)
- Add common packages (git, vim, emacs, etc.)
- View/edit config manually
- Apply changes with system reconfigure

**Usage:**

```bash
# After booting into minimal Guix system. The installer puts the menu in
# ~/guix-customize (./customize links to customize.scm); see
# postinstall/LAYOUT.md
cd ~/guix-customize
./customize
```

See [`../postinstall/CUSTOMIZATION.md`](../postinstall/CUSTOMIZATION.md) for detailed post-boot customization workflows.

## Usage

These scripts are called by the main installer runner from the repository root.

### Required Environment Variables

```bash
# User configuration (required)
export USER_NAME="yourname"
export FULL_NAME="Your Full Name"
export TIMEZONE="America/New_York"
export HOST_NAME="framework-guix"

# Optional configuration
export SWAP_SIZE="4G"       # Default: 4G
```

## Partition Planning

### Recommended Partition Layout

This is a suggested partition layout for dual-booting Guix with Pop!_OS on Framework 13:

**Note:** All partitions should be primary partitions on a GPT partition table (GPT is standard for UEFI systems).

| Partition | Size | Filesystem | Label | Set Label Command | Purpose |
|-----------|------|------------|-------|-------------------|---------|
| p1 **EFI System Partition (ESP)** | 1 GB | FAT32 | `EFI` | `fatlabel /dev/nvme0n1p1 EFI` | Shared UEFI bootloader (Pop!\_OS creates, Guix adds entries, room for Windows) |
| p2 **Swap** *(optional)* | 8 – 32 GB | swap | *(none)* | N/A | Suspend-to-disk / extra memory (optional) |
| p3 **Pop!\_OS Root (`/`)** | 60 – 100 GB | ext4 | `POPOS_ROOT` | `e2label /dev/nvme0n1p3 POPOS_ROOT` | Pop!\_OS system files |
| p4 **Guix Root (`/`)** | 40 – 60 GB | ext4 | `GUIX_ROOT` | `e2label /dev/nvme0n1p4 GUIX_ROOT` | Guix system files (leave unformatted until Guix install) |
| p5 **Home / Data** *(optional)* | Remainder | ext4 *(or exFAT)* | `DATA` | `e2label /dev/nvme0n1p5 DATA` | Shared personal files (optional) |

**Verify labels:**

```bash
lsblk -o NAME,SIZE,FSTYPE,LABEL
```

### Manual Partition Resizing

If you don't have free space, shrink Pop!_OS first:

```bash
# Boot into Pop!_OS live ISO (not Guix ISO)
# Use GParted to shrink your Pop!_OS partition
# Leave at least 40-60GB of unallocated space
# Then boot into Guix ISO and run these scripts
```

## Key Differences from VPS (Cloudzy) Scripts

| Feature | Cloudzy | Framework Dual-Boot |
|---------|---------|---------------------|
| **Partitioning** | Wipes entire disk | Creates partition in free space |
| **ESP** | Creates new ESP | Reuses existing ESP |
| **Boot Mode** | Auto-detects BIOS/UEFI | Forces UEFI only |
| **Safety Checks** | Warns about existing data | Requires existing Pop!_OS |
| **Confirmation** | Optional | Explicit "YES" required |
| **Target** | Fresh VPS | Existing laptop dual-boot |

## Skipping Installation Steps

You can safely skip steps during installation (e.g., if you've already
created partitions):

- **Variables automatically pass through** - Disk info (DEVICE, EFI, ROOT)
  and user config (USER_NAME, FULL_NAME) carry forward
- **Skipping is safe** - Downstream steps receive all necessary variables
  even when earlier steps are skipped
- **Example**: Skip step 01 if partition already formatted, variables from
  user environment still flow to step 03

The installer uses an `INCOMING_VARS` pattern where each step passes all
variables forward, not just the ones it uses.

## Post-Installation

After installation, your GRUB menu should show:

- Guix System (default)
- Pop!_OS (available via submenu or chainloading)

If Pop!_OS doesn't appear in GRUB, you can manually add it or use `update-grub` after first boot.

## Troubleshooting

### "No EFI System Partition found"

- You need to install Pop!_OS first
- Pop!_OS must be installed in UEFI mode (not legacy BIOS)

### "Less than 40GB of free space available"

- Use GParted (from Pop!_OS live ISO) to shrink Pop!_OS partition
- Create at least 40-60GB of unallocated space

### GRUB doesn't show Pop!_OS

- Boot into Guix
- Run: `sudo os-prober` (may need to install)
- Run: `sudo grub-mkconfig -o /boot/grub/grub.cfg`

## Framework 13 Hardware Notes

- Uses NVMe SSD (typically `/dev/nvme0n1`)
- Requires UEFI boot (not legacy BIOS)
- WiFi/Bluetooth firmware needed (add via `~/guix-customize/customize`, options 0 and 4, after first boot)
- **AMD GPU**: needs a channel pin newer than the GPU — see below. The installer
  generates `(kernel-arguments (append '("loglevel=3") %default-kernel-arguments))`
  and no longer adds `nomodeset`/`acpi=off`/`noapic`/`nolapic`

## Framework 13 AMD: Channel Pinning

**Problem:** Framework 13 AMD laptops may experience GDM login loops or AMD GPU firmware failures. Symptoms include:

- TTY login works, but GDM immediately drops you back to login after entering password
- The greeter renders but the keyboard does nothing (see the kernel-argument note below)
- `dmesg` shows: `Direct firmware load for amdgpu/psp_14_0_4_toc.bin failed with error -2`
- GNOME sessions never register and are immediately removed

**Cause:** the amdgpu firmware is older than the GPU.

`psp_14_0_4` is the Strix Point PSP. On a **Ryzen AI 300** machine that firmware,
plus `gc_11_5_*` and `dcn_3_5_*`, entered `linux-firmware` in mid-2024, and
gfx11.5 support entered Linux 6.10. Anything older cannot drive this GPU.

**Solution:** the installer pins both channels to a recent commit pair
(`FrameworkDualGuixCommit` / `FrameworkDualNonguixCommit` in `lib/common.go`) and
writes them to `~/channels.scm`. To reconfigure through them:

```bash
sudo guix time-machine -C ~/channels.scm -- \
  system reconfigure /etc/config.scm
sudo reboot
```

> ### Do not use `wingolog-channels.scm` on Ryzen AI 300
>
> Earlier revisions of this README told you to reconfigure with
> `framework-dual/wingolog-channels.scm`, which pins to
> [Wingo's Framework 13 AMD guide](https://wingolog.org/archives/2024/02/16/guix-on-the-framework-13-amd)
> commits from 2024-02-16.
>
> **That advice is withdrawn.** Wingo's post is about the earlier **Ryzen 7040**
> Framework 13. Strix Point shipped in July 2024, five months after those
> commits, so pinning to them guarantees the exact `psp_14_0_4` failure above
> rather than fixing it. The file is retained for Ryzen 7040 machines only.
>
> Check which machine you have before choosing:
>
> ```bash
> cat /sys/class/dmi/id/product_name    # Laptop 13 (AMD Ryzen AI 300 Series)?
> lspci -nn | grep -iE 'vga|display'    # 1002:1114 = Radeon 890M, Strix Point
> ```

See [docs/CHANNEL_PINNING_POLICY.md](../docs/CHANNEL_PINNING_POLICY.md) for how to
move the pin forward, and
[docs/GNOME_LOGIN_TROUBLESHOOTING.md](../docs/GNOME_LOGIN_TROUBLESHOOTING.md) for
detailed troubleshooting.
