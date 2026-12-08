# Repository Structure

Clean separation between installation (ISO phase) and customization (post-boot phase), organized by platform.

## Directory Layout

```text
.
├── oracle/                     # Oracle Cloud Always Free (x86_64 & aarch64 QCOW2 images)
│   ├── image/                  # Declarative Guix image definitions & metadata SSH service
│   ├── scripts/                # Deployment, validation, and GIPS benchmark harnesses (Guile)
│   ├── postinstall/            # Oracle-specific post-boot helpers
│   ├── tests/                  # Offline Scheme test suites
│   └── README.md
│
├── framework-dual/             # Framework 13 Laptop (Dual-boot with Pop!_OS)
│   ├── install/                # ISO phase: Go installer steps + unit tests
│   ├── postinstall/            # Post-boot phase: Guile customize menu (`customize.scm`)
│   └── README.md
│
├── framework/                  # Framework 13 Laptop (Single-boot, Guix only)
│   ├── install/                # ISO phase: Go installer steps + unit tests
│   ├── postinstall/            # Post-boot phase: Guile customize menu (`customize.scm`)
│   └── README.md
│
├── raspberry-pi/               # Raspberry Pi 3/4/5 (ARM64, image-based)
│   ├── install/                # Image-based setup notes (`README.md`)
│   ├── postinstall/            # Post-boot phase: Guile customize menu (`customize.scm`),
│   │                           #   `templates/` (`setup-config.scm`, `config-pi*.txt`)
│   ├── CHANGELOG.md
│   └── README.md
│
├── cloudzy/                    # VPS Platform (Cloudzy, DigitalOcean, AWS, etc.)
│   ├── install/                # ISO phase: Go installer steps
│   ├── postinstall/            # Post-boot phase: Guile customize menu (`customize.scm`)
│   └── README.md
│
├── gips/                       # GIPS (Guix IPFS Package Substitutes) subsystem
│   ├── components/             # Rust crates (`gipsd`, `gips` CLI, `gips-gns`, `gips-http`)
│   ├── scheme/                 # Guile Scheme API `(gips api)` and service definitions
│   ├── manifest.scm            # Runtime dependency manifest
│   ├── manifest-build.scm      # Source-build dependency manifest
│   └── README.md
│
├── known-good/                 # Provenance-captured bootable machine configurations
│   ├── capture-provenance.scm  # Immutable system-closure capture script (Guile)
│   └── README.md
│
├── lib/                        # Shared installation libraries (Go + Guile + bootstrap)
│   ├── common.go               # Shared Go functions + `common_test.go`, `colors.go`
│   ├── check-kernel-modules.go # Initrd module filtering (Go)
│   ├── mirrors.go              # Regional mirror selection (Go) + `mirrors_test.go`
│   ├── bootstrap-installer.sh  # Bash forwarder: downloads and runs `bootstrap-installer.scm`
│   ├── bootstrap-installer.scm # Guile bootstrap installer
│   ├── bootstrap-postinstall.scm # Downloads the customize tools on an installed system (Guile)
│   ├── channel-utils.scm       # Channel management utilities (Guile)
│   ├── clean-install.scm       # Clean installation preparation (Guile, copied to /root on the ISO)
│   ├── verify-guix-install.scm # Installation verification (Guile, copied to /root on the ISO)
│   ├── verify-postinstall.scm  # Post-install verification (Guile)
│   ├── finish-installation.scm # Final checks before reboot after install (Guile)
│   ├── fix-network.scm         # Network fixes on an installed system (Guile)
│   ├── guile-config-helper.scm # Declarative config helper (Guile)
│   ├── fix-iso-artifacts.scm   # One-time ISO artifact fixes (Guile)
│   ├── enforce-guix-filesystem-invariants.sh # Filesystem recovery (bash)
│   ├── validate-before-deploy.sh # Pre-deployment validation gate
│   ├── tests/                  # Guile test suites for the lib/ tools
│   ├── mirrors.md              # Mirror configuration documentation
│   └── channel-templates/      # Pre-configured channel templates (`*.scm`)
│
├── cmd/                        # Go command-line tools
│   ├── hash-to-words/          # Hash verification tool (converts hex to words)
│   ├── oracle-download/        # Oracle image downloader
│   ├── oracle-ssh/             # Oracle SSH helper
│   ├── oracle-wizard/          # Interactive Oracle setup wizard
│   └── recovery/               # Go recovery tool, built to /root/recovery-complete-install
│
├── internal/                   # Internal Go packages
│   └── sshwait/                # SSH readiness poller
│
├── postinstall/                # Shared post-installation documentation & Guile recipes
│   ├── CHANNEL_MANAGEMENT.md   # Guix channel configuration guide
│   ├── CUSTOMIZATION.md        # Post-boot customization guide
│   ├── EMACS_IMPORT_GUIDE.md   # Emacs configuration import guide
│   ├── README.md
│   ├── lib.scm                 # Shared Guile postinstall library
│   ├── recipes/add/            # Modular Guile recipes (`personal-config.scm`, `gips.scm`, `personal-sync.scm`, `development.scm`, `fonts.scm`, `spacemacs.scm`, `doom/`, `vanilla/`)
│   └── tests/                  # Guile postinstall test suites
│
├── docs/                       # Technical documentation, roadmaps, and protocols
│   ├── README.md               # Documentation navigation hub
│   ├── INSTALLATION_KNOWLEDGE.md # Hard-won installation knowledge
│   ├── GIPS_BENCHMARK_PROTOCOL.md # Pre-registered GIPS timing protocol
│   ├── GIPS_MULTI_MACHINE_SYNC.md # Multi-machine GIPS hub/spoke setup
│   ├── ORACLE_ONE_CLICK_ROADMAP.md # Friend-facing Oracle path
│   ├── ORACLE_VALIDATION_STAGES.md # OV-0..OV-6 release gates
│   ├── ORACLE_VALIDATION_CHECKPOINT.md # Live-cloud restart checkpoint
│   ├── STRUCTURE.md            # This file
│   ├── TESTING.md              # Testing guide and test structure
│   ├── TROUBLESHOOTING.md      # Common issues and solutions
│   └── VERIFICATION.md         # Installation verification guide
│
├── tools/                      # Developer and batch-conversion utilities; `serve-logs.scm`
│                               #   (copied to /root on the ISO, serves logs over HTTP)
├── web/                        # Static presentation walkthrough site
├── archive/                    # Completed checklists and historical records
├── Makefile                    # Stable entry points (`make help`, `make test`, `make check`, `make oracle-*`, `make gips-*`)
├── AGENTS.md                   # Vendor-neutral current-state orientation for AI assistants
├── CLAUDE.md                   # Operating rules and conventions
├── CHECKLIST.md                # Active goals and completion log
├── QUICKSTART.md               # Quick start guide
├── README.md                   # Main entry point
├── SOURCE_MANIFEST.txt         # SHA-256 manifest of installation sources
├── go.mod                      # Go module definition
├── run-remote-steps.go         # Main Go installer entry point
├── run-tests.sh                # Local test runner
├── test-docker.sh              # Docker-based test runner
├── update-manifest.sh          # Manifest checksum generator
├── Dockerfile.test             # Docker test environment
└── docker-compose.test.yml     # Docker Compose test configuration
```

---

## Phase Separation

### Phase 1: Installation (ISO)
**Location:** `{platform}/install/`
**Purpose:** Create minimal bootable Guix system
**Duration:** ~10-15 minutes
**Result:**
- Bootable system
- User account with password
- Network support (wired ethernet)
- Customize tool in ~/guix-customize/
- NO desktop, NO SSH, NO extras

### Phase 2: Boot
**Action:** Reboot, remove ISO, login at console
**Status:** Free of ISO, running on installed system

### Phase 3: Customization (Post-boot)
**Location:** `{platform}/postinstall/` and `postinstall/`
**Purpose:** Add features specific to platform needs
**Tools:**
- Interactive: `./customize` menu
- Modular: `postinstall/recipes/add/*.scm` recipes
- Templates: Pre-configured `templates/*.scm` files

---

## Platform Differences

### Cloudzy (VPS)
**Installation focus:**
- Wipe entire disk
- Auto-detect VPS storage (vda, sda, xvda, nvme)
- BIOS or UEFI auto-detection
- Free software only (no nonguix)

**Customization focus:**
- SSH (critical for headless access)
- Server monitoring
- Web/database servers
- Container runtimes
- Security hardening

### Framework 13 Single-Boot
**Installation focus:**
- Wipe entire disk (like VPS)
- Auto-detect NVMe storage (typically /dev/nvme0n1)
- UEFI only (Framework requirement)
- Full disk installation (no dual-boot)
- Requires nonguix channel for WiFi firmware

**Customization focus:**
- WiFi/Bluetooth firmware (critical first step)
- Desktop environments
- Power management (TLP, auto-cpufreq)
- Audio enhancements
- High-DPI display scaling

### Framework 13 Dual-Boot
**Installation focus:**
- Preserve existing Pop!_OS
- Reuse existing ESP
- Create partition in free space
- UEFI only (Framework requirement)
- Requires nonguix channel for WiFi firmware

**Customization focus:**
- WiFi/Bluetooth firmware (critical first step)
- Desktop environments
- Power management (TLP, auto-cpufreq)
- Audio enhancements
- Dual-boot GRUB integration

### Raspberry Pi 3/4/5
**Installation focus:**
- Image-based installation (different from script-based)
- Built on Apple Silicon Mac (native ARM64)
- Single image works on Pi 3, 4, and 5
- Manual firmware addition (licensing restrictions)

**Customization focus:**
- GPIO and hardware interfaces
- Camera support
- ARM-specific optimizations
- Headless server configurations

---

## Shared vs Platform-Specific

### Shared (via lib/common.go)
- Password setup (`SetUserPassword`)
- Customization tool download (`DownloadCustomizationTools`)
- Swap file creation (`CreateSwapFile`)
- System initialization (`RunGuixSystemInit`, `RunGuixSystemInitFreeSoftware`)
- Installation verification (`VerifyInstallation`)
- UUID extraction (`GetUUID`, `GetRootUUID`)
- Device detection (`DetectDevice`, `DetectDeviceFromState`)
- Partition path generation (`MakePartitionPath`)
- Environment variable handling (`GetEnv`, `GetEnvOrDefault`)
- Command availability checking (`CommandExists`)
- Live ISO detection (`IsGuixLiveISO`)

### Platform-Specific

**cloudzy/install:**
- Full disk partitioning (`01-partition.go`)
- Standard mount with bind mounts (`02-mount.go`)
- Server-oriented defaults (free software only)
- Uses `RunGuixSystemInitFreeSoftware()` (standard init, no time-machine)

**framework/install:**
- Full disk partitioning for laptop (`01-partition.go`)
- Standard mount (`02-mount.go`)
- UEFI-only (Framework 13 requirement)
- Uses `RunGuixSystemInit()` (time-machine + nonguix, 3-step kernel workaround)

**framework-dual/install:**
- Dual-boot partition check (`01-partition-check.go`)
- Existing ESP mount (`02-mount-existing.go`)
- UEFI-only config (`03-config-dual-boot.go`)
- Uses `RunGuixSystemInit()` (time-machine + nonguix, 3-step kernel workaround)
- Comprehensive test coverage (`*_test.go` files)

**raspberry-pi/install:**
- Image-based approach (not script-based)
- Different workflow (build on Mac, flash to SD card)

**cloudzy/postinstall:**
- SSH-first workflow
- No desktop options
- Server recipes

**framework/postinstall:**
- WiFi firmware first (critical!)
- Desktop + laptop optimizations
- Single-boot focus

**framework-dual/postinstall:**
- WiFi firmware first (critical!)
- Desktop + laptop optimizations
- Dual-boot tools

**raspberry-pi/postinstall:**
- GPIO and hardware interfaces
- Camera support
- ARM-specific features

---

## Testing Structure

**Test Files:**
- `lib/common_test.go` - Unit tests for shared functions
- `framework-dual/install/*_test.go` - Integration tests for framework-dual steps
- `framework/install/03-config_test.go` - Config generation tests
- `cmd/hash-to-words/main_test.go` - Hash verification tool tests

**Test Execution:**
- `./run-tests.sh` - Run all tests locally (requires Go 1.21+)
- `./test-docker.sh` - Run tests in Docker container (no local Go needed)

**Test Coverage:**
- Common library functions (device detection, partition paths, etc.)
- Platform-specific installation steps
- String operations and error handling
- State management

See [`docs/TESTING.md`](TESTING.md) for complete testing documentation.

---

## Adding New Platforms

To add a new platform (e.g., `new-platform/`):

1. **Create directory structure:**
   ```bash
   mkdir -p new-platform/{install,postinstall/{recipes,templates}}
   ```

2. **Write platform-specific install scripts:**
   ```go
   new-platform/install/01-partition.go    # Platform-specific partitioning
   new-platform/install/02-mount.go         # Mount logic
   new-platform/install/03-config.go        # Config generation
   new-platform/install/04-system-init.go   # System initialization
   new-platform/install/state.go            # State management
   ```

3. **Use shared functions from lib/common.go:**
   - Call `lib.SetUserPassword()`, `lib.DownloadCustomizationTools()`, etc.
   - Use `lib.RunGuixSystemInit()` or `lib.RunGuixSystemInitFreeSoftware()` as appropriate

4. **Create platform-specific customize tool:**
   ```bash
   new-platform/postinstall/customize.scm    # Interactive Guile menu; loads postinstall/lib.scm
   postinstall/recipes/add/feature.scm       # Shared recipe, if the feature is new
   ```

5. **Update main installer:**
   - Add platform case to `run-remote-steps.go`
   - Add platform to `GUIX_PLATFORM` environment variable options

6. **Add tests:**
   ```go
   new-platform/install/01-partition_test.go
   # etc.
   ```

---

## Current Architecture

**Language:** Go installer, Guile bootstrap and tools, one bash forwarder
**Entry point:** `lib/bootstrap-installer.sh` (forwarder) → `lib/bootstrap-installer.scm` → downloads, verifies, builds → `run-remote-steps.go`
**Structure:**
```
lib/bootstrap-installer.sh      # Forwarder: downloads and runs the .scm
    ↓
lib/bootstrap-installer.scm     # Downloads repo, verifies checksums, builds the installer
    ↓
run-remote-steps.go            # Builds from source, runs platform steps
    ↓
{platform}/install/*.go        # Step implementations (01-04)
    ↓
lib/common.go                  # Shared functions
```

**Benefits:**
- ✅ Type-safe installation logic
- ✅ Verified source checksums (SOURCE_MANIFEST.txt)
- ✅ Clear phase separation (ISO vs booted system)
- ✅ Platform-specific customization
- ✅ Modular, extensible design
- ✅ Comprehensive test coverage
- ✅ Docker-based testing environment

---

## Development Status

**Completed platforms:**

- ✅ **cloudzy** - VPS installer (free software only, BIOS/UEFI auto-detect)
- ✅ **framework-dual** - Framework 13 dual-boot with Pop!_OS (WiFi working, NetworkManager integrated)
- ✅ **framework** - Framework 13 single-boot (derived from framework-dual)
- ✅ **raspberry-pi** - Raspberry Pi 3/4/5 image builder (Apple Silicon Mac required)

**Key Features:**

- ✅ Go-based installer with type safety
- ✅ Comprehensive test suite (unit + integration tests)
- ✅ Docker-based testing environment
- ✅ Recovery scripts for incomplete installations
- ✅ NetworkManager integration for WiFi
- ✅ Channel management utilities
- ✅ Hash-to-words verification tool
- ✅ Platform-specific customization tools
- ✅ Extensive documentation

**Architecture Highlights:**

- Clean separation between installation and customization phases
- Shared code in `lib/common.go` with platform-specific implementations
- Idempotent operations (safe to rerun)
- Robust error handling and recovery
- Comprehensive documentation in `docs/`
