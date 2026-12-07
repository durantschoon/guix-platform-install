# Cloudzy VPS Installation Scripts

Scripts for installing Guix OS on a fresh VPS instance (originally designed for Cloudzy).

## ⚠️ CRITICAL WARNING

**THIS SCRIPT WILL DESTROY ALL DATA ON THE TARGET DEVICE!**

These installation scripts are designed for **fresh VPS instances** where you want to completely replace the existing system with Guix. They will:

- **Wipe the entire disk** and create new partitions
- **Destroy all existing data** on the target device
- **Replace the operating system** with Guix

### ✅ Safe to Use When:

- You have a **fresh VPS instance** with no important data
- You're running from a **Guix live ISO**
- You want to **completely replace** the existing system
- You're **100% certain** you're targeting the right device

### ❌ DO NOT USE When:

- You have **important data** on the target device
- You're running on a **production server** with existing data
- You're **unsure** which device will be targeted
- You want to **preserve** any existing data or system
- You want to **dual-boot** (use `framework-dual/` scripts instead)

### 🛡️ Safety Features:

- Script detects if you're not on a Guix live ISO
- Script warns if multiple filesystems are mounted (existing system)
- Script shows which device will be targeted before proceeding
- **10-second delay** when warnings are triggered (time to abort)

## Directory Structure

```text
cloudzy/
├── install/              # ISO phase: Minimal Guix installation (Go)
│   ├── 01-partition.go
│   ├── 02-mount.go
│   ├── 03-config.go
│   ├── 04-system-init.go
│   └── state.go
│
└── postinstall/          # Post-boot phase: VPS-specific customization
    ├── customize         # Interactive bash customization tool
    └── customize.scm     # Interactive Guile customization tool
```

## Installation Steps (ISO Phase)

Located in `install/` - Go packages compiled and run by `run-remote-steps.go` from the Guix live ISO to create a minimal bootable system:

1. **`01-partition.go`**: Device detection and partitioning
   - Auto-detects primary storage device or uses `DEVICE` env var
   - Creates GPT partition table with EFI (512MB) and root (remaining)
   - Formats partitions with labels: `EFI` (FAT32) and `GUIX_ROOT` (ext4)
   - Validates device exists before proceeding

2. **`02-mount.go`**: Mount setup and store copy
   - Mounts partitions by label: `/dev/disk/by-label/GUIX_ROOT` and `/dev/disk/by-label/EFI`
   - Copies Guix store from ISO to target
   - Sets up bind mounts for `/gnu` and `/var/guix`

3. **`03-config.go`**: System configuration
   - Generates **minimal** `/mnt/etc/config.scm` (no desktop, no SSH)
   - Auto-detects BIOS/UEFI boot mode
   - Uses `lib/common.go` for config generation

4. **`04-system-init.go`**: System installation
   - Sets up swap space (default 4G)
   - Pulls specified Guix version
   - Initializes the bootable system

These steps are invoked automatically by `run-remote-steps.go` via `lib/bootstrap-installer.sh`.

## ⚠️ Important: Daemon Startup Before Reboot

**After Step 4 completes, before rebooting:**

The installer stops `guix-daemon` during Step 2 (Mount) to copy the store. Before rebooting, you should verify the daemon is running:

```bash
# Check if daemon is running
herd status guix-daemon

# If not running, start it:
herd start guix-daemon

# Verify it's working
guix build --version

# Now safe to reboot
reboot
```

**Why:** The installed system needs the daemon running to function properly. If the daemon isn't started before reboot, you may encounter issues after first boot.

**Note:** If the installer completes successfully, it should start the daemon automatically. However, if you encounter any issues or want to be extra safe, manually start it before rebooting.

## Customization Tools (Post-Boot Phase)

Located in `postinstall/` - Run after booting into installed minimal Guix system.

**`customize.scm`** - Interactive VPS customization tool (Guile), installed as `~/guix-customize/customize`:

- Add SSH service (critical for headless VPS)
- Add common packages (git, vim, emacs, etc.)
- View/edit config manually
- Apply changes with system reconfigure

**Usage:**
```bash
# After booting into minimal Guix system: the installer already put it here
~/guix-customize/customize

# If ~/guix-customize is missing, fetch and verify it with the bootstrap
wget -qO ~/bootstrap-postinstall.scm https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-postinstall.scm
guix shell curl go -- guile --no-auto-compile -s ~/bootstrap-postinstall.scm
~/guix-customize/customize
```

See [`../postinstall/CUSTOMIZATION.md`](../postinstall/CUSTOMIZATION.md) for detailed post-boot customization workflows.

## Environment Variables

- `DEVICE`: Target storage device (auto-detected if not set)
- `BOOT_MODE`: "uefi" or "bios" (default: "bios" for cloud VPS compatibility)
  - Most cloud VPS providers (Oracle Cloud, Cloudzy, etc.) use BIOS/legacy boot
  - Set `BOOT_MODE=uefi` if your VPS specifically requires UEFI
- `SWAP_SIZE`: Swap file size (default: 4G)
- `USER_NAME`: Login username (required)
- `FULL_NAME`: Full name for user account (required)
- `TIMEZONE`: System timezone (required, e.g., "America/New_York")
- `HOST_NAME`: System hostname (required)
