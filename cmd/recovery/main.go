package main

import (
	"bufio"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/durantschoon/guix-platform-install/lib"
)

const maxRetryAttempts = 3

func main() {
	retryCount := 0
	if retryEnv := os.Getenv("RECOVERY_RETRY_COUNT"); retryEnv != "" {
		fmt.Sscanf(retryEnv, "%d", &retryCount)
	}

	if proceed, status := startRecovery(retryCount); !proceed {
		os.Exit(status)
	}

	username, err := runRecovery(retryCount)
	if err != nil {
		// errRetryCompleted: a re-executed copy of this tool finished the
		// recovery (and printed its own completion and reboot prompt); do
		// not repeat them here.
		if !errors.Is(err, errRetryCompleted) {
			fmt.Printf("\n[ERROR] Recovery failed: %v\n", err)
		}
		os.Exit(exitStatusFor(err))
	}

	fmt.Println()
	fmt.Println("========================================")
	fmt.Println("  RECOVERY COMPLETE")
	fmt.Println("========================================")
	fmt.Println()
	fmt.Println("The system is ready to boot.")
	fmt.Println()
	fmt.Println("Next steps:")
	fmt.Println("  1. Sync and unmount:")
	fmt.Println("     sync")
	fmt.Println("     umount -R /mnt")
	fmt.Println("  2. Reboot:")
	fmt.Println("     reboot")
	fmt.Println()
	fmt.Println("After first boot:")
	fmt.Printf("  - Log in with username: %s\n", username)
	fmt.Println("  - Run: ~/guix-customize/customize")
	fmt.Println("  - For Pop!_OS: Press F12 at boot or select from GRUB menu")
	fmt.Println()

	if err := promptRebootNow(); err != nil {
		fmt.Printf("\n[ERROR] %v\n", err)
		os.Exit(1)
	}
}

// guixISOMarker is the file whose absence means this is not the Guix ISO.
const guixISOMarker = "/run/current-system/profile/bin/guix"

// Seams: package-level hooks the tests replace. Each defaults to the real
// behaviour, so the tool itself never sees anything else.
var (
	// isoMarkerPath is the file requireGuixISO checks for.
	isoMarkerPath = guixISOMarker
	// verifyMountsStep is the first step after the ISO guard.
	verifyMountsStep = verifyMounts
	// downloadCustomizationTools fetches the customize tree into the user's home.
	downloadCustomizationTools = lib.DownloadCustomizationTools
	// runCommand runs a command, discarding its output.
	runCommand = func(name string, args ...string) error {
		return exec.Command(name, args...).Run()
	}
	// bootDir is where the installed kernel and initrd are looked for.
	bootDir = "/mnt/boot"
	// verifyScriptPath is the comprehensive verifier installed on the ISO.
	verifyScriptPath = "/root/verify-guix-install.scm"
	// runVerifier runs the verifier on this terminal.
	runVerifier = func(path string) error {
		cmd := exec.Command(path)
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		return cmd.Run()
	}
	// reexecStep re-runs the recovery with the next attempt number.
	reexecStep = reexecRecovery
)

// openTerminal opens the terminal the prompts read from (CLAUDE.md,
// "Reading User Input"): /dev/tty, never the standard input, which may be
// redirected. Tests replace it.
var openTerminal = func() (io.ReadCloser, error) {
	return os.Open("/dev/tty")
}

// usernameConfigPath is the config.scm detectUsername reads the user from.
// Tests replace it.
var usernameConfigPath = "/mnt/etc/config.scm"

// errNoUsername: config.scm named no user and none was typed at the prompt.
var errNoUsername = errors.New("could not detect username from config.scm and none was entered")

// startRecovery prints the banner and asks "Continue? [Y/n]" on the
// terminal, or, on a retry (retryCount > 0), says it continues without
// asking. It returns whether to go on and, if not, the exit status: 0 when
// the user answered n, 1 when there is no terminal to confirm on.
func startRecovery(retryCount int) (proceed bool, status int) {
	if retryCount > 0 {
		fmt.Printf("Automatically continuing (retry attempt %d/%d)...\n", retryCount, maxRetryAttempts)
		fmt.Println()
		return true, 0
	}
	fmt.Println("========================================")
	fmt.Println("  Guix Installation Recovery")
	fmt.Println("========================================")
	fmt.Println()
	fmt.Println("This tool will complete or retry installation steps.")
	fmt.Println()
	fmt.Print("Continue? [Y/n] ")
	tty, err := openTerminal()
	if err != nil {
		fmt.Println()
		fmt.Println("No terminal to confirm on; recovery cancelled.")
		return false, 1
	}
	defer tty.Close()
	if !readContinueAnswer(tty) {
		fmt.Println("Recovery cancelled.")
		return false, 0
	}
	fmt.Println()
	return true, 0
}

// readContinueAnswer reads one line, the answer to "Continue? [Y/n]", from
// input. It returns false (cancel) only for "n" or "N", surrounding
// whitespace ignored; an empty line, any other answer and end of input
// continue, as [Y/n] promises.
func readContinueAnswer(input io.Reader) bool {
	line, _ := bufio.NewReader(input).ReadString('\n')
	answer := strings.TrimSpace(line)
	return answer != "n" && answer != "N"
}

// readUsernameAnswer reads one line, the answer to the username prompt,
// from input and trims whitespace from it. An empty answer, or end of input
// before any text, is errNoUsername.
func readUsernameAnswer(input io.Reader) (string, error) {
	line, _ := bufio.NewReader(input).ReadString('\n')
	username := strings.TrimSpace(line)
	if username == "" {
		return "", errNoUsername
	}
	return username, nil
}

// exitStatusFor maps runRecovery's error to the process exit status: 0 for
// success or a retry that completed the recovery, 1 for any failure.
func exitStatusFor(err error) int {
	if err == nil || errors.Is(err, errRetryCompleted) {
		return 0
	}
	return 1
}

// errRetryCompleted reports that a re-executed copy of this tool ran the
// recovery to a successful end, so the calling copy has nothing left to do.
var errRetryCompleted = errors.New("recovery completed by a retry")

// requireGuixISO refuses to run anywhere but the Guix ISO, where guixPath
// (normally guixISOMarker) exists.
func requireGuixISO(guixPath string) error {
	if _, err := os.Stat(guixPath); err != nil {
		return fmt.Errorf("not running on Guix ISO (%s not found) - cannot continue", guixPath)
	}
	return nil
}

// presentChannelsPath returns path when it is an existing regular file and ""
// otherwise. lib.GetChannelsPath falls back to /tmp/channels.scm whether or
// not that file exists; a missing channels file means a free-software
// (non-time-machine) install.
func presentChannelsPath(path string) string {
	if info, err := os.Stat(path); err == nil && info.Mode().IsRegular() {
		return path
	}
	return ""
}

// customizeChownArgs is the chroot command that gives the user the
// customization tools downloaded into their home directory.
func customizeChownArgs(username string) []string {
	return []string{"chroot", "/mnt", "/run/current-system/profile/bin/chown", "-R",
		username + ":users", "/home/" + username + "/guix-customize"}
}

// installCustomizationTools downloads the customize tree into the user's
// home and then gives it to the user with chown -R inside /mnt. Neither
// failure fails the recovery. The chown runs whenever username is non-empty,
// even when the tree was already there; the bash ran it only when it had
// just created guix-customize. Re-owning the user's own tree is harmless.
func installCustomizationTools(platform, username string) {
	if err := downloadCustomizationTools(platform, username); err != nil {
		fmt.Printf("[WARN] Failed to download customization tools: %v\n", err)
		fmt.Println("You can download manually after first boot.")
	}
	if username != "" {
		// Ignore failure, as the bash did (|| true)
		chown := customizeChownArgs(username)
		runCommand(chown[0], chown[1:]...)
	}
}

// retryRecovery re-runs the whole recovery through reexec with the next
// attempt number, or fails once maxRetryAttempts attempts have been made.
// On a successful re-run it returns errRetryCompleted.
func retryRecovery(retryCount int, reexec func(nextAttempt int) error) error {
	if retryCount >= maxRetryAttempts {
		return fmt.Errorf("recovery failed after %d attempts", maxRetryAttempts)
	}
	nextAttempt := retryCount + 1
	fmt.Printf("Automatically retrying recovery (attempt %d/%d)...\n", nextAttempt, maxRetryAttempts)
	fmt.Println()
	if err := reexec(nextAttempt); err != nil {
		return fmt.Errorf("retry failed: %w", err)
	}
	return errRetryCompleted
}

// reexecRecovery runs this executable again with RECOVERY_RETRY_COUNT set to
// nextAttempt, on the same terminal.
func reexecRecovery(nextAttempt int) error {
	os.Setenv("RECOVERY_RETRY_COUNT", fmt.Sprintf("%d", nextAttempt))
	executable, _ := os.Executable()
	cmd := exec.Command(executable)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	return cmd.Run()
}

// rebootAnswerIsYes matches the answer to "Unmount and reboot now? [y/N]":
// exactly "y" or "Y" (the line without its newline), as bash's ^[Yy]$ did.
func rebootAnswerIsYes(line string) bool {
	line = strings.TrimSuffix(line, "\n")
	return line == "y" || line == "Y"
}

// offerReboot asks "Unmount and reboot now? [y/N]", reading the answer from
// input. On yes it runs sync, umount -R /mnt and reboot through run,
// stopping at the first failure; otherwise it prints how to do it by hand.
func offerReboot(input io.Reader, run func(name string, args ...string) error) error {
	fmt.Print("Unmount and reboot now? [y/N] ")
	line, _ := bufio.NewReader(input).ReadString('\n')
	if !rebootAnswerIsYes(line) {
		fmt.Println()
		fmt.Println("Remember to unmount before rebooting:")
		fmt.Println("  sync && umount -R /mnt && reboot")
		return nil
	}
	for _, command := range [][]string{{"sync"}, {"umount", "-R", "/mnt"}, {"reboot"}} {
		if err := run(command[0], command[1:]...); err != nil {
			return fmt.Errorf("%s failed: %w", strings.Join(command, " "), err)
		}
	}
	return nil
}

// promptRebootNow offers the reboot on /dev/tty (not stdin, which may be
// redirected). Without a terminal it only prints the manual steps.
func promptRebootNow() error {
	tty, err := os.Open("/dev/tty")
	if err != nil {
		fmt.Println("Remember to unmount before rebooting:")
		fmt.Println("  sync && umount -R /mnt && reboot")
		return nil
	}
	defer tty.Close()
	return offerReboot(tty, func(name string, args ...string) error {
		cmd := exec.Command(name, args...)
		cmd.Stdout = os.Stdout
		cmd.Stderr = os.Stderr
		return cmd.Run()
	})
}

func runRecovery(retryCount int) (string, error) {
	// Refuse to run anywhere but the Guix ISO
	if err := requireGuixISO(isoMarkerPath); err != nil {
		return "", err
	}

	// Step 1: Verify mounts
	if err := verifyMountsStep(); err != nil {
		return "", fmt.Errorf("mount verification failed: %w", err)
	}

	// Step 2: Verify config exists
	if err := verifyConfig(); err != nil {
		return "", fmt.Errorf("config verification failed: %w", err)
	}

	// Step 3: Detect platform
	platform := detectPlatform()

	// Step 4: Check installation state
	state, err := checkInstallationState()
	if err != nil {
		return "", fmt.Errorf("failed to check installation state: %w", err)
	}

	// Step 5: Run system init if needed
	if state.NeedSystemInit {
		if err := runSystemInit(platform); err != nil {
			return "", fmt.Errorf("system init failed: %w", err)
		}
	} else {
		fmt.Println()
		fmt.Println("[OK] System init already complete - skipping")
	}

	// Step 6: Set user password (CRITICAL - must always run)
	fmt.Println()
	fmt.Println("========================================")
	fmt.Println("  SETTING USER PASSWORD")
	fmt.Println("========================================")
	fmt.Println()
	username, err := detectUsername()
	if err != nil {
		fmt.Printf("[ERROR] Failed to detect username: %v\n", err)
		fmt.Println("        Password setup will be skipped.")
		fmt.Println("        You can set it manually after first boot with:")
		fmt.Println("          sudo passwd <username>")
		fmt.Println()
		// Don't fail the entire recovery - password can be set manually
	} else {
		fmt.Printf("Detected username: %s\n", username)
		fmt.Println("You will be prompted to enter a password for this user.")
		fmt.Println("This password is required to log in after first boot.")
		fmt.Println()
		
		if err := lib.SetUserPassword(username); err != nil {
			fmt.Printf("[ERROR] Failed to set password: %v\n", err)
			fmt.Println("        You can set it manually after first boot with:")
			fmt.Printf("          sudo passwd %s\n", username)
			fmt.Println()
			// Don't fail the entire recovery - password can be set manually
		} else {
			fmt.Printf("[OK] Password set successfully for user: %s\n", username)
			fmt.Println()
		}
	}

	// Step 7: Download customization tools and give them to the user
	installCustomizationTools(platform, username)

	// Step 8: Configure dual-boot GRUB (if framework-dual)
	if platform == "framework-dual" {
		if err := configureDualBootGRUB(); err != nil {
			fmt.Printf("[WARN] Failed to configure dual-boot GRUB: %v\n", err)
			fmt.Println("You can configure it manually after first boot.")
		}
	}

	// Step 9: Write installation receipt
	if err := lib.WriteInstallReceipt(platform, username); err != nil {
		fmt.Printf("[WARN] Failed to write installation receipt: %v\n", err)
	}

	// Step 10: Final verification
	if err := runFinalVerification(retryCount); err != nil {
		return username, err
	}

	return username, nil
}

type installationState struct {
	HasKernel   bool
	HasInitrd   bool
	HasGRUBEFI  bool
	NeedSystemInit bool
}

func verifyMounts() error {
	fmt.Println()
	fmt.Println("=== Verifying Mounts ===")

	if !lib.IsMounted("/mnt") {
		fmt.Println("[WARN] /mnt is not mounted. Attempting to mount GUIX_ROOT...")
		if err := lib.MountByLabel("GUIX_ROOT", "/mnt"); err != nil {
			return fmt.Errorf("failed to mount /mnt: %w. Please check partitions.", err)
		}
		fmt.Println("[OK] Automatically mounted GUIX_ROOT to /mnt")
	} else {
		fmt.Println("[OK] /mnt is mounted")
	}

	// Check if EFI partition should be mounted (UEFI systems)
	bootMode := lib.DetectBootModeFromConfig("/mnt/etc/config.scm")
	if bootMode == "uefi" {
		if !lib.IsMounted("/mnt/boot/efi") {
			fmt.Println("[WARN] /mnt/boot/efi is not mounted. Attempting to mount EFI...")
			if err := lib.MountByLabel("EFI", "/mnt/boot/efi"); err != nil {
				return fmt.Errorf("failed to mount /mnt/boot/efi: %w. Please check partitions.", err)
			}
			fmt.Println("[OK] Automatically mounted EFI to /mnt/boot/efi")
		} else {
			fmt.Println("[OK] /mnt/boot/efi is mounted")
		}
	}

	return nil
}

func verifyConfig() error {
	fmt.Println()
	fmt.Println("=== Verifying Config ===")

	if _, err := os.Stat("/mnt/etc/config.scm"); os.IsNotExist(err) {
		return fmt.Errorf("/mnt/etc/config.scm not found! Please generate config first (step 3)")
	}
	fmt.Println("[OK] Config exists: /mnt/etc/config.scm")

	return nil
}

func detectPlatform() string {
	// Use environment variable if set
	if platform := os.Getenv("GUIX_PLATFORM"); platform != "" {
		return platform
	}

	// Check for channels.scm (framework-dual/framework use nonguix)
	channelsPath := presentChannelsPath(lib.GetChannelsPath())
	if channelsPath != "" {
		return "framework-dual"
	}

	// Check for dual-boot (GUIX_ROOT filesystem with separate EFI)
	if lib.IsMounted("/mnt") {
		if lib.IsMounted("/mnt/boot/efi") {
			// Check if this looks like a dual-boot setup
			if _, err := os.Stat("/mnt/etc/config.scm"); err == nil {
				content, _ := os.ReadFile("/mnt/etc/config.scm")
				if strings.Contains(string(content), "os-prober") {
					return "framework-dual"
				}
			}
		}
	}

	// Check for VPS vendors (cloudzy)
	if vendor, err := os.ReadFile("/sys/class/dmi/id/sys_vendor"); err == nil {
		vendorStr := strings.ToLower(string(vendor))
		if strings.Contains(vendorStr, "cloudzy") || strings.Contains(vendorStr, "ovh") ||
			strings.Contains(vendorStr, "digitalocean") || strings.Contains(vendorStr, "vultr") {
			return "cloudzy"
		}
	}

	// Default to cloudzy (most common VPS case)
	return "cloudzy"
}

func checkInstallationState() (*installationState, error) {
	fmt.Println()
	fmt.Println("=== Checking Installation State ===")

	state := &installationState{}

	// Check for kernel files
	kernels, _ := filepath.Glob("/mnt/boot/vmlinuz*")
	if len(kernels) > 0 {
		fmt.Printf("[OK] Kernel found: %s\n", filepath.Base(kernels[0]))
		state.HasKernel = true
	} else {
		fmt.Println("[MISSING] No kernel in /mnt/boot/")
	}

	// Check for initrd files
	initrds, _ := filepath.Glob("/mnt/boot/initrd*")
	if len(initrds) > 0 {
		fmt.Printf("[OK] Initrd found: %s\n", filepath.Base(initrds[0]))
		state.HasInitrd = true
	} else {
		fmt.Println("[MISSING] No initrd in /mnt/boot/")
	}

	// Check for GRUB EFI bootloader (only for UEFI systems)
	bootMode := lib.DetectBootModeFromConfig("/mnt/etc/config.scm")
	if bootMode == "uefi" {
		if _, err := os.Stat("/mnt/boot/efi/EFI/Guix/grubx64.efi"); err == nil {
			fmt.Println("[OK] GRUB EFI bootloader found")
			state.HasGRUBEFI = true
		} else if _, err := os.Stat("/mnt/boot/efi/EFI/guix/grubx64.efi"); err == nil {
			fmt.Println("[OK] GRUB EFI bootloader found")
			state.HasGRUBEFI = true
		} else {
			fmt.Println("[MISSING] No GRUB EFI bootloader")
		}
	}

	// Determine if we need to run system init
	if !state.HasKernel || !state.HasInitrd {
		fmt.Println()
		fmt.Println("[!] Installation is INCOMPLETE - system init must be run")
		state.NeedSystemInit = true
	}

	return state, nil
}

func runSystemInit(platform string) error {
	fmt.Println()
	fmt.Println("=== Running System Init ===")

	// Setup environment
	if err := setupEnvironment(); err != nil {
		return fmt.Errorf("failed to setup environment: %w", err)
	}

	// Verify ESP before init (for UEFI systems)
	bootMode := lib.DetectBootModeFromConfig("/mnt/etc/config.scm")
	if bootMode == "uefi" {
		if err := lib.VerifyESP(); err != nil {
			return fmt.Errorf("ESP verification failed: %w", err)
		}
	}

	// Force restart cow-store to ensure it binds to the correct (disk) /mnt
	// This is critical for recovery where /mnt might have been remounted
	fmt.Println("Restarting cow-store to ensure valid store redirection...")
	exec.Command("herd", "stop", "cow-store").Run()

	// Start cow-store
	if err := lib.StartCowStore(); err != nil {
		return fmt.Errorf("failed to start cow-store: %w", err)
	}

	// Ensure guix-daemon is responsive
	if err := lib.EnsureGuixDaemonRunning(); err != nil {
		return fmt.Errorf("failed to ensure guix-daemon is running: %w", err)
	}

	// Check if we should use time-machine (has channels.scm)
	channelsPath := presentChannelsPath(lib.GetChannelsPath())
	useTimeMachine := channelsPath != ""

	// Platform is already provided as parameter for tracking purposes

	if useTimeMachine {
		// Use time-machine path (framework-dual)
		if err := lib.RunGuixSystemInit(platform); err != nil {
			return fmt.Errorf("guix time-machine system init failed: %w", err)
		}
	} else {
		// Use free-software path (cloudzy)
		if err := lib.RunGuixSystemInitFreeSoftware(platform); err != nil {
			return fmt.Errorf("guix system init failed: %w", err)
		}
	}

	return nil
}

func setupEnvironment() error {
	fmt.Println()
	fmt.Println("=== Setting Up Environment ===")

	os.Setenv("TMPDIR", "/mnt/var/tmp")
	os.Setenv("XDG_CACHE_HOME", "/mnt/var/cache")

	if err := os.MkdirAll("/mnt/var/tmp", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/var/tmp: %w", err)
	}
	if err := os.MkdirAll("/mnt/var/cache", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/var/cache: %w", err)
	}

	fmt.Println("TMPDIR=/mnt/var/tmp")
	fmt.Println("XDG_CACHE_HOME=/mnt/var/cache")

	// Clear substitute cache to free space
	fmt.Println("Clearing substitute cache...")
	os.RemoveAll("/var/guix/substitute-cache/")

	return nil
}

func detectUsername() (string, error) {
	fmt.Println()
	fmt.Println("=== Detecting Username ===")

	content, err := os.ReadFile(usernameConfigPath)
	if err != nil {
		return "", fmt.Errorf("failed to read config.scm: %w", err)
	}

	// Simple regex-like extraction: look for (name "username")
	lines := strings.Split(string(content), "\n")
	for _, line := range lines {
		if strings.Contains(line, "(name") {
			// Extract username from line like: (name "username")
			start := strings.Index(line, `"`)
			if start != -1 {
				end := strings.Index(line[start+1:], `"`)
				if end != -1 {
					username := line[start+1 : start+1+end]
					fmt.Printf("Username: %s\n", username)
					return username, nil
				}
			}
		}
	}

	// Fallback: ask on the terminal. Without one, or with an empty answer,
	// there is no username: the caller skips the password step.
	fmt.Print("Could not detect username from config.scm. Enter your username: ")
	tty, err := openTerminal()
	if err != nil {
		fmt.Println()
		return "", errNoUsername
	}
	defer tty.Close()
	return readUsernameAnswer(tty)
}

func configureDualBootGRUB() error {
	fmt.Println()
	fmt.Println("=== Configuring Dual-Boot GRUB ===")

	// Check if os-prober is available in the installed system
	cmd := exec.Command("chroot", "/mnt", "/run/current-system/profile/bin/bash", "-c", "command -v os-prober")
	if err := cmd.Run(); err != nil {
		fmt.Println("[WARN] os-prober not found in installed system")
		fmt.Println("You'll need to manually configure dual-boot after first boot")
		return nil
	}

	fmt.Println("Enabling os-prober...")
	cmd = exec.Command("chroot", "/mnt", "/run/current-system/profile/bin/bash", "-c",
		`echo "GRUB_DISABLE_OS_PROBER=false" >> /etc/default/grub`)
	cmd.Run() // Ignore errors

	fmt.Println("Running os-prober to detect Pop!_OS...")
	cmd = exec.Command("chroot", "/mnt", "/run/current-system/profile/bin/os-prober")
	cmd.Run() // Ignore errors

	fmt.Println("Updating GRUB configuration...")
	cmd = exec.Command("chroot", "/mnt", "/run/current-system/profile/bin/grub-mkconfig", "-o", "/boot/grub/grub.cfg")
	if err := cmd.Run(); err != nil {
		fmt.Println("[WARN] Failed to update GRUB config")
		fmt.Println("You can run this after first boot:")
		fmt.Println("  sudo os-prober && sudo grub-mkconfig -o /boot/grub/grub.cfg")
		return nil
	}

	fmt.Println("[OK] Dual-boot GRUB configured")
	return nil
}

func runFinalVerification(retryCount int) error {
	fmt.Println()
	fmt.Println("========================================")
	fmt.Println("  FINAL VERIFICATION")
	fmt.Println("========================================")
	fmt.Println()

	// Always verify kernel/initrd are present (critical check)
	kernels, _ := filepath.Glob(filepath.Join(bootDir, "vmlinuz*"))
	initrds, _ := filepath.Glob(filepath.Join(bootDir, "initrd*"))

	kernelMissing := len(kernels) == 0
	initrdMissing := len(initrds) == 0

	if !kernelMissing {
		fmt.Printf("[OK] Kernel present: %s\n", filepath.Base(kernels[0]))
	} else {
		fmt.Println("[ERROR] Kernel file missing from /mnt/boot/")
	}

	if !initrdMissing {
		fmt.Printf("[OK] Initrd present: %s\n", filepath.Base(initrds[0]))
	} else {
		fmt.Println("[ERROR] Initrd file missing from /mnt/boot/")
	}

	if kernelMissing || initrdMissing {
		fmt.Println()
		fmt.Println("CRITICAL: Kernel or initrd files are missing!")
		fmt.Println("The system will NOT boot without these files.")
		fmt.Println()

		// Check if we've exceeded retry limit
		if retryCount >= maxRetryAttempts {
			fmt.Println("========================================")
			fmt.Printf("  RECOVERY FAILED AFTER %d ATTEMPTS\n", maxRetryAttempts)
			fmt.Println("========================================")
			fmt.Println()
			fmt.Println("The recovery script has been run", maxRetryAttempts, "times but kernel/initrd files")
			fmt.Println("are still missing. Manual intervention is required.")
			fmt.Println()
			fmt.Println("Next steps:")
			fmt.Println("  1. Check logs: cat /tmp/guix-install.log | tail -100")
			fmt.Println("  2. Verify config.scm has kernel specified: grep -A 5 kernel /mnt/etc/config.scm")
			fmt.Println("  3. Check system generation: ls -la /gnu/store/*-system | head -5")
			fmt.Println("  4. Try manual recovery:")
			fmt.Println("     SYSTEM=$(ls -td /gnu/store/*-system | head -1)")
			fmt.Println("     cp -L $SYSTEM/kernel /mnt/boot/vmlinuz")
			fmt.Println("     cp -L $SYSTEM/initrd /mnt/boot/initrd")
			fmt.Println()
		}

		// Automatically retry (re-execute with the next attempt number)
		return retryRecovery(retryCount, reexecStep)
	}

	// Run comprehensive verification script if available
	verifyScript := verifyScriptPath
	if _, err := os.Stat(verifyScript); err == nil {
		fmt.Println("Running comprehensive verification script...")
		if err := runVerifier(verifyScript); err != nil {
			fmt.Println()
			fmt.Println("[WARN] Comprehensive verification found issues")
			fmt.Println()
			// The verifier exits 1 for "do not reboot": retry the recovery,
			// and after maxRetryAttempts attempts fail instead of reporting
			// the system ready to boot.
			if retryCount >= maxRetryAttempts {
				fmt.Println("========================================")
				fmt.Printf("  RECOVERY FAILED AFTER %d ATTEMPTS\n", maxRetryAttempts)
				fmt.Println("========================================")
				fmt.Println()
				fmt.Println("The recovery tool has been run", maxRetryAttempts, "times but verification")
				fmt.Println("still fails. Manual intervention is required. DO NOT REBOOT.")
				fmt.Println()
				fmt.Println("Run the verification script manually to see details:")
				fmt.Printf("  %s\n", verifyScript)
				fmt.Println()
			}
			return retryRecovery(retryCount, reexecStep)
		} else {
			fmt.Println("[OK] Comprehensive verification passed")
		}
	}

	fmt.Println()
	fmt.Println("[OK] Final verification passed - system is ready to boot")
	return nil
}

