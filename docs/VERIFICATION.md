# Guix Installation Verification

The `verify-guix-install.scm` script (Guile) helps diagnose and prevent Guix installation issues.

## Purpose

This script verifies that all critical components of a Guix installation are present and properly configured. It can be run from either:
- **Guix ISO** (checks `/mnt` before first boot)
- **Installed system** (checks `/` after booting)

## What It Checks

Each check prints one line tagged `[OK]`, `[WARN]`, `[ERROR]` or `[INFO]`
(ASCII, so the ISO console can show it).

### Critical Boot Files
- Kernel (`/boot/vmlinuz-*`) - with file size
- Initrd (`/boot/initrd-*`) - with file size
- GRUB config (`/boot/grub/grub.cfg`)
- GRUB EFI binary and config (`/boot/efi/EFI/Guix/`)

### System Configuration
- Nonguix channel file for the platform (expected for framework and framework-dual, not for cloudzy)
- Config file exists (`/etc/config.scm`)
- Parses hostname and timezone
- `[WARN]` on problematic kernel parameters and VFS mount flags

### User Accounts
- Password file exists
- Lists the Guix users: a home under `/home/` and a login shell (not `nologin` or `false`)
- Checks home directories exist
- `[WARN]` if no such user is found

### Storage
- GNU store populated (should have >100 items)
- Filesystem labels (GUIX_ROOT, EFI)
- Available disk space

## Usage

### Before First Boot (from Guix ISO)

```bash
# After running installation, before rebooting
/root/verify-guix-install.scm

# For maximum verbosity (shows debug output):
VERBOSE=1 /root/verify-guix-install.scm

# Should end with:
# [OK] ALL CHECKS PASSED
# (or [WARN] PASSED WITH WARNINGS; review the warnings)
```

**If verification fails:**
- DO NOT REBOOT
- Review error messages
- Run with verbose output for more details: `VERBOSE=1 /root/verify-guix-install.scm`
- Re-run `guix system init /mnt/etc/config.scm /mnt`
- Run verification again

### After Boot (from installed system)

```bash
# If you encounter boot or system issues
sudo verify-guix-install

# For maximum verbosity (shows debug output):
VERBOSE=1 sudo verify-guix-install

# Or with full path:
sudo /usr/local/bin/verify-guix-install
VERBOSE=1 sudo /usr/local/bin/verify-guix-install
```

## Exit Codes

- `0` - All checks passed (`[OK] ALL CHECKS PASSED`) or passed with warnings (`[WARN] PASSED WITH WARNINGS`)
- `1` - Critical errors found (`[ERROR] VERIFICATION FAILED`; do not reboot)

## Output Examples

### Successful Verification

```
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: framework-dual
Checking: /mnt

=== Critical Boot Files ===

[OK] Kernel: vmlinuz-6.6.16-gnu (9.8 MB)
[OK] Initrd: initrd-6.6.16-gnu (52.3 MB)
[OK] GRUB config: /boot/grub/grub.cfg (0.1 MB)

=== EFI Boot Files ===

[OK] EFI partition mounted at /mnt/boot/efi
[OK] GRUB EFI binary (Guix): /boot/efi/EFI/Guix/grubx64.efi (2.1 MB)
[OK] GRUB EFI config: /boot/efi/EFI/Guix/grub.cfg (0.1 MB)

=== System Configuration ===

[OK] Nonguix channel configured: /mnt/root/channels.scm
[OK] System configuration: /etc/config.scm (0.1 MB)
[INFO]   Hostname: framework-guix
[INFO]   Timezone: America/New_York
[INFO]   Kernel args:   (kernel-arguments (cons* "quiet" %default-kernel-arguments))

=== User Accounts ===

[OK] Password file exists: /mnt/etc/passwd
[OK]   User: alice
[INFO]     Home: /home/alice exists

=== GNU Store ===

[OK] GNU store populated: 2453 items

=== Filesystem Mounts ===

[OK] GUIX_ROOT label found: /dev/nvme0n1p4
[OK] EFI label found: /dev/nvme0n1p1

=== Disk Space ===

[OK] Available space on root: 42G

==========================================
  Verification Summary
==========================================

[OK] ALL CHECKS PASSED

Installation appears complete and healthy.
System should be ready to boot.
```

### Failed Verification

```
==========================================
  Guix Installation Verification
==========================================

Context: Guix ISO (checking /mnt)
Platform: cloudzy
Checking: /mnt

=== Critical Boot Files ===

[ERROR] Kernel NOT FOUND: /mnt/boot/vmlinuz-* (CRITICAL)
[ERROR] Initrd NOT FOUND: /mnt/boot/initrd-* (CRITICAL)
[OK] GRUB config: /boot/grub/grub.cfg (0.1 MB)

...

==========================================
  Verification Summary
==========================================

[ERROR] VERIFICATION FAILED

Errors: 2
Warnings: 0

CRITICAL ISSUES DETECTED!
DO NOT REBOOT until errors are resolved.

Common fixes:
  - Re-run: guix system init /mnt/etc/config.scm /mnt
  - Set user password: guix system chroot /mnt && passwd USERNAME
  - Check disk space: df -h /mnt
  - Review installation logs
  - Platform: cloudzy (free software only - no nonguix channel needed)
```

## When to Use

### During Installation
1. Run **after** `guix system init` completes
2. **Before** rebooting from ISO
3. Verification must pass before proceeding

### After Installation
1. System won't boot - run from live ISO
2. System boots but has issues - run from installed system
3. After making system configuration changes
4. Before system upgrades to verify baseline

### During Troubleshooting
1. To confirm installation state
2. To verify fixes worked
3. To gather diagnostic information
4. To check if files got deleted/corrupted

## Integration with Installation Process

The verification script is automatically:
- **Installed** to `/usr/local/bin/verify-guix-install` during `guix system init`
- **Called** by the installer after system init completes
- **Available** in installed system for future use

You can also run it manually at any time from the repository (it runs
directly through its Guile shebang):

```bash
./lib/verify-guix-install.scm
```

## Troubleshooting

### Script not found in installed system

```bash
# Download from repository
curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/verify-guix-install.scm -o /tmp/verify-guix-install.scm
chmod +x /tmp/verify-guix-install.scm
sudo /tmp/verify-guix-install.scm
```

### Script shows wrong context

The script auto-detects whether it's running from ISO or installed system:
- If `/mnt` is mounted and `/mnt/boot` exists → checks `/mnt` (ISO context)
- Otherwise → checks `/` (installed system context)

### Permission denied

```bash
# Make sure it's executable
chmod +x verify-guix-install.scm

# Or run it with guile explicitly
guile --no-auto-compile -s verify-guix-install.scm
```

## See Also

- [TROUBLESHOOTING.md](TROUBLESHOOTING.md) - Complete troubleshooting and rescue guide
- [CHECKLIST.md](../CHECKLIST.md) - Installation implementation checklist
- [README.md](README.md) - Main installation documentation
- [INSTALLATION_KNOWLEDGE.md](INSTALLATION_KNOWLEDGE.md) - Technical installation details
