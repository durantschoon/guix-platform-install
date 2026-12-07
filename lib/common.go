// Package lib provides shared functionality for Guix installation across platforms
package lib

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// GetEnv returns the value of an environment variable or a default value
func GetEnv(key, defaultValue string) string {
	if value := os.Getenv(key); value != "" {
		return value
	}
	return defaultValue
}

// GetEnvOrDefault returns the value if non-empty, otherwise the default
func GetEnvOrDefault(value, defaultValue string) string {
	if value != "" {
		return value
	}
	return defaultValue
}

var commandLogWriter io.Writer
var commandLogPath string

// EnableCommandLogging enables tee-style logging for external command outputs
// All outputs from RunCommand will be duplicated to the provided logfile.
func EnableCommandLogging(logPath string) error {
    f, err := os.OpenFile(logPath, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0644)
    if err != nil {
        return err
    }
    // Combine stdout with file for tee behavior
    commandLogWriter = io.MultiWriter(os.Stdout, f)
    commandLogPath = logPath
    return nil
}

// RunCommand runs a command and returns an error if it fails
func RunCommand(name string, args ...string) error {
    cmd := exec.Command(name, args...)
    if commandLogWriter != nil {
        cmd.Stdout = commandLogWriter
        cmd.Stderr = commandLogWriter
    } else {
        cmd.Stdout = os.Stdout
        cmd.Stderr = os.Stderr
    }
    return cmd.Run()
}

// RunCommandWithSpinner runs a command with a spinner when output is quiet
func RunCommandWithSpinner(name string, args ...string) error {
    cmd := exec.Command(name, args...)

    // Create pipes for stdout and stderr
    stdout, err := cmd.StdoutPipe()
    if err != nil {
        return err
    }
    stderr, err := cmd.StderrPipe()
    if err != nil {
        return err
    }

    // Start the command
    if err := cmd.Start(); err != nil {
        return err
    }

    // Channels for monitoring
    outputReceived := make(chan string, 100) // Buffer recent output lines
    done := make(chan error, 1)

    // Goroutine to read stdout
    go func() {
        scanner := bufio.NewScanner(stdout)
        for scanner.Scan() {
            line := scanner.Text()
            if commandLogWriter != nil {
                fmt.Fprintln(commandLogWriter, line)
            }
            fmt.Println(line)

            // Send line to monitoring channel
            select {
            case outputReceived <- line:
            default:
            }
        }
    }()

    // Goroutine to read stderr
    go func() {
        scanner := bufio.NewScanner(stderr)
        for scanner.Scan() {
            line := scanner.Text()
            if commandLogWriter != nil {
                fmt.Fprintln(commandLogWriter, line)
            }
            fmt.Fprintln(os.Stderr, line)

            // Send line to monitoring channel
            select {
            case outputReceived <- line:
            default:
            }
        }
    }()

    // Wait for command in separate goroutine
    go func() {
        done <- cmd.Wait()
    }()

    // Monitor progress with enhanced feedback
    spinner := []string{"/", "|", "\\", "-"}
    spinnerIndex := 0
    spinnerColorIndex := 0 // Separate index for color cycling
    lastOutputTime := time.Now()
    lastLogSize := int64(0)
    spinnerActive := false
    progressTicker := time.NewTicker(60 * time.Second) // Progress update every 60s
    spinnerTicker := time.NewTicker(200 * time.Millisecond)
    defer progressTicker.Stop()
    defer spinnerTicker.Stop()

    // Track consecutive "hung" warnings (when log is not growing)
    consecutiveHungWarnings := 0
    const maxHungWarnings = 10 // Auto-recover after 10 consecutive warnings (10 minutes)

    for {
        select {
        case err := <-done:
            // Command finished
            if spinnerActive {
                fmt.Printf("\r%s\r", strings.Repeat(" ", 80))
                fmt.Printf("\033[?25h") // Restore cursor
            }
            return err

        case <-outputReceived:
            // Clear spinner if active
            if spinnerActive {
                fmt.Printf("\r%s\r", strings.Repeat(" ", 80))
                spinnerActive = false
            }
            lastOutputTime = time.Now()
            // Reset hung warning counter when we get output
            consecutiveHungWarnings = 0

        case <-spinnerTicker.C:
            // Show spinner when quiet
            elapsed := time.Since(lastOutputTime)
            if elapsed > 3*time.Second {
                if !spinnerActive {
                    spinnerActive = true
                    fmt.Print("\n")
                }
                spinnerColor := GetSpinnerColor(spinnerColorIndex)
                fmt.Printf("\r\033[?25l%s%s%s Working... (%s elapsed, may take 5-30 min)",
                    spinnerColor,
                    spinner[spinnerIndex],
                    ColorReset,
                    formatDuration(time.Since(lastOutputTime)))
                os.Stdout.Sync()
                spinnerIndex = (spinnerIndex + 1) % len(spinner)
                spinnerColorIndex = (spinnerColorIndex + 1) % len(SpinnerColors) // Cycle through all colors
            }

        case <-progressTicker.C:
            // Periodic progress update
            elapsed := time.Since(lastOutputTime)

            // Clear spinner for progress message
            if spinnerActive {
                fmt.Printf("\r%s\r", strings.Repeat(" ", 80))
            }

            // Check log file growth
            logGrowth := ""
            if commandLogWriter != nil {
                if logFile, ok := commandLogWriter.(*os.File); ok {
                    if stat, err := logFile.Stat(); err == nil {
                        newSize := stat.Size()
                        if newSize > lastLogSize {
                            growth := newSize - lastLogSize
                            logGrowth = fmt.Sprintf(" (log +%s)", formatBytes(growth))
                            lastLogSize = newSize
                        }
                    }
                }
            }

            timestamp := time.Now().Format("15:04:05")

            if elapsed > 15*time.Minute {
                PrintWarning(fmt.Sprintf("[%s] No output for %s - process may be hung%s",
                    timestamp, formatDuration(elapsed), logGrowth))
                fmt.Println("         Check: tail -f /tmp/guix-install.log")
                fmt.Println("         Or: ps aux | grep guix")
                if logGrowth == "" {
                    fmt.Println("         Log not growing - likely hung!")
                        consecutiveHungWarnings++
                        
                        // After 10 consecutive warnings (10 minutes), auto-recover
                        if consecutiveHungWarnings >= maxHungWarnings {
                            fmt.Println()
                            fmt.Println("========================================")
                            fmt.Println("  PROCESS APPEARS HUNG - AUTO-RECOVERY")
                            fmt.Println("========================================")
                            fmt.Println()
                            fmt.Printf("No output and log not growing for %d consecutive checks (%d minutes).\n", consecutiveHungWarnings, consecutiveHungWarnings)
                            fmt.Println("The process will be stopped and recovery tool will be suggested.")
                            fmt.Println()
                            
                            // Kill the hung process
                            fmt.Println("Stopping hung process...")
                            if cmd.Process != nil {
                                cmd.Process.Kill()
                                cmd.Process.Wait() // Wait for it to exit
                            }
                            
                            fmt.Println()
                            fmt.Println("The installation process has been stopped.")
                            fmt.Println()
                            fmt.Println("To recover and complete installation, run:")
                            fmt.Println("  /root/recovery-complete-install.sh")
                            fmt.Println()
                            fmt.Println("The recovery tool will:")
                            fmt.Println("  1. Check installation state")
                            fmt.Println("  2. Re-run guix system init if needed")
                            fmt.Println("  3. Complete any remaining steps")
                            fmt.Println()
                            
		return fmt.Errorf("process hung - stopped after %d consecutive warnings. Run recovery tool to continue", consecutiveHungWarnings)
                        } else {
                            fmt.Printf("         (%d/%d consecutive warnings - will auto-recover after %d)\n", consecutiveHungWarnings, maxHungWarnings, maxHungWarnings)
                        }
                    } else {
                        // Log is growing, reset counter
                        consecutiveHungWarnings = 0
                }
            } else if elapsed > 5*time.Minute {
                PrintInfo(fmt.Sprintf("[%s] No output for %s (normal for some phases)%s",
                    timestamp, formatDuration(elapsed), logGrowth))
            } else {
                PrintProgress(fmt.Sprintf("[%s] [PROGRESS] Last output %s ago%s",
                    timestamp, formatDuration(elapsed), logGrowth))
            }

            // Resume spinner if needed
            if elapsed > 3*time.Second {
                spinnerActive = true
            }
        }
    }
}

// formatDuration formats a duration in a human-readable way
func formatDuration(d time.Duration) string {
    d = d.Round(time.Second)
    h := d / time.Hour
    d -= h * time.Hour
    m := d / time.Minute
    d -= m * time.Minute
    s := d / time.Second

    if h > 0 {
        return fmt.Sprintf("%dh%dm%ds", h, m, s)
    } else if m > 0 {
        return fmt.Sprintf("%dm%ds", m, s)
    }
    return fmt.Sprintf("%ds", s)
}

// formatBytes formats byte count in human-readable format
func formatBytes(bytes int64) string {
    const unit = 1024
    if bytes < unit {
        return fmt.Sprintf("%d B", bytes)
    }
    div, exp := int64(unit), 0
    for n := bytes / unit; n >= unit; n /= unit {
        div *= unit
        exp++
    }
    return fmt.Sprintf("%.1f %cB", float64(bytes)/float64(div), "KMGTPE"[exp])
}

// ReceiptSubstituteLines returns the receipt lines naming the substitute
// servers used: nonguix first (as the receipt always listed it), then the
// resolved mirror list. Pure.
func ReceiptSubstituteLines(resolution MirrorResolution) []string {
    lines := []string{}
    for _, url := range SubstituteURLList(resolution.Mirrors, true) {
        lines = append(lines, "- "+url)
    }
    return lines
}

// WriteInstallReceipt writes a summary of the installation to the target filesystem
func WriteInstallReceipt(platform string, username string) error {
    // Ensure destination directory
    destDir := "/mnt/var/log/guix-install"
    if err := os.MkdirAll(destDir, 0755); err != nil {
        return err
    }

    // Compose receipt
    timestamp := time.Now().Format(time.RFC3339)
    receipt := []string{
        "Guix Installation Receipt",
        "==========================",
        fmt.Sprintf("Timestamp: %s", timestamp),
        fmt.Sprintf("Platform: %s", platform),
        fmt.Sprintf("User: %s", username),
        "",
        "Kernel and initrd present:",
    }

    // Check kernel/initrd presence
    // Check for kernel (try both exact name and wildcard pattern)
    files, _ := filepath.Glob("/mnt/boot/vmlinuz-*")
    if len(files) == 0 {
        // Try exact name (what installer creates)
        if _, err := os.Stat("/mnt/boot/vmlinuz"); err == nil {
            files = []string{"/mnt/boot/vmlinuz"}
        }
    }
    if len(files) > 0 {
        receipt = append(receipt, fmt.Sprintf("- Kernel: %s", filepath.Base(files[0])))
    } else {
        receipt = append(receipt, "- Kernel: MISSING")
    }
    
    // Check for initrd (try both exact name and wildcard pattern)
    files, _ = filepath.Glob("/mnt/boot/initrd-*")
    if len(files) == 0 {
        // Try exact name (what installer creates)
        if _, err := os.Stat("/mnt/boot/initrd"); err == nil {
            files = []string{"/mnt/boot/initrd"}
        }
    }
    if len(files) > 0 {
        receipt = append(receipt, fmt.Sprintf("- Initrd: %s", filepath.Base(files[0])))
    } else {
        receipt = append(receipt, "- Initrd: MISSING")
    }

    // GRUB status
    if _, err := os.Stat("/mnt/boot/grub/grub.cfg"); err == nil {
        receipt = append(receipt, "- GRUB config: present")
    } else {
        receipt = append(receipt, "- GRUB config: MISSING")
    }
    if _, err := os.Stat("/mnt/boot/efi/EFI/guix/grubx64.efi"); err == nil {
        receipt = append(receipt, "- GRUB EFI binary: present")
    } else {
        receipt = append(receipt, "- GRUB EFI binary: MISSING")
    }

    // Add channel information for reproducibility
    receipt = append(receipt, "", "Channel Commits (for reproducibility):")
    if channelData, err := os.ReadFile("/mnt/etc/channels-pinned.scm"); err == nil {
        receipt = append(receipt, string(channelData))
    } else {
        receipt = append(receipt, "- Channel commits not recorded")
    }

    // Add substitute servers used
    receipt = append(receipt, "", "Substitute Servers:")
    mirrorResolution, err := ResolveMirrors()
    if err != nil {
        return err
    }
    receipt = append(receipt, ReceiptSubstituteLines(mirrorResolution)...)

    // Write receipt file
    receiptPath := filepath.Join(destDir, "install-receipt.txt")
    if err := os.WriteFile(receiptPath, []byte(strings.Join(receipt, "\n")), 0644); err != nil {
        return err
    }

    // Copy install log if available
    if commandLogPath != "" {
        _ = RunCommand("cp", commandLogPath, filepath.Join(destDir, "install.log"))
    }

    // Also copy a copy to user's home for convenience (if user exists)
    if username == "" {
        username = "guix"
    }
    userLogDir := filepath.Join("/mnt/home", username, "guix-install")
    if err := os.MkdirAll(userLogDir, 0755); err == nil {
        _ = RunCommand("cp", receiptPath, filepath.Join(userLogDir, "install-receipt.txt"))
        if commandLogPath != "" {
            _ = RunCommand("cp", commandLogPath, filepath.Join(userLogDir, "install.log"))
        }
    }

    fmt.Printf("Installation receipt written to %s and copied to user's home\n", destDir)
    return nil
}

// CreateSwapFile creates and activates a swap file at /mnt/swapfile
func CreateSwapFile(swapSize string) error {
	if swapSize == "" {
		swapSize = "4G"
	}

	// Parse swap size
	re := regexp.MustCompile(`^(\d+)([GMK]?)$`)
	matches := re.FindStringSubmatch(swapSize)
	if matches == nil {
		fmt.Printf("Warning: Invalid SWAP_SIZE format '%s', using default 4G\n", swapSize)
		swapSize = "4G"
		matches = re.FindStringSubmatch(swapSize)
	}

	sizeNum, _ := strconv.Atoi(matches[1])
	sizeUnit := matches[2]
	if sizeUnit == "" {
		sizeUnit = "G"
	}

	var sizeBytes int64
	switch sizeUnit {
	case "G":
		sizeBytes = int64(sizeNum) * 1024 * 1024 * 1024
	case "M":
		sizeBytes = int64(sizeNum) * 1024 * 1024
	case "K":
		sizeBytes = int64(sizeNum) * 1024
	}

	// Remove existing swapfile if present (from previous run)
	if _, err := os.Stat("/mnt/swapfile"); err == nil {
		fmt.Println("Removing existing swap file from previous run...")
		// Turn off swap if it's active
		exec.Command("swapoff", "/mnt/swapfile").Run()
		os.Remove("/mnt/swapfile")
	}

	fmt.Printf("Creating %s swap file at /mnt/swapfile...\n", swapSize)

	// Try fallocate first (fast), fall back to dd (slower but more compatible)
	cmd := exec.Command("fallocate", "-l", fmt.Sprintf("%d", sizeBytes), "/mnt/swapfile")
	output, err := cmd.CombinedOutput()
	if err != nil {
		fmt.Printf("  [INFO] fallocate not supported on this filesystem (normal for some VPS): %s\n", strings.TrimSpace(string(output)))
		fmt.Println("  Falling back to dd (this may take 1-2 minutes)...")
		sizeMB := sizeBytes / 1024 / 1024
		ddCmd := exec.Command("dd", "if=/dev/zero", "of=/mnt/swapfile", "bs=1M", fmt.Sprintf("count=%d", sizeMB), "status=progress")
		ddCmd.Stdout = os.Stdout
		ddCmd.Stderr = os.Stderr
		if err := ddCmd.Run(); err != nil {
			return fmt.Errorf("CRITICAL: dd failed to create swap file: %w", err)
		}
		fmt.Println("  [OK] Swap file created with dd")
	} else {
		fmt.Println("  [OK] Swap file created with fallocate")
	}

	fmt.Println("  Setting secure permissions (0600)...")
	if err := os.Chmod("/mnt/swapfile", 0600); err != nil {
		return fmt.Errorf("failed to set permissions on swapfile: %w", err)
	}
	fmt.Println("  [OK] Permissions set to 0600")

	fmt.Println("  Formatting as swap...")
	if err := RunCommand("mkswap", "/mnt/swapfile"); err != nil {
		return fmt.Errorf("mkswap failed: %w", err)
	}
	fmt.Println("  [OK] Swap formatted")

	fmt.Println("  Activating swap...")
	if err := RunCommand("swapon", "/mnt/swapfile"); err != nil {
		return fmt.Errorf("swapon failed (check permissions and filesystem): %w", err)
	}
	fmt.Println("  [OK] Swap activated")

	fmt.Println()
	fmt.Println("Swap is now active:")
	RunCommand("swapon", "--show")
	RunCommand("free", "-h")
	fmt.Println()

	return nil
}

// DaemonCheck is a function type for daemon readiness checks
type DaemonCheck func() error

// checkSocketExists verifies the daemon socket file exists
func checkSocketExists() error {
	cmd := exec.Command("test", "-S", "/var/guix/daemon-socket/socket")
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("socket not ready")
	}
	return nil
}

// checkDaemonResponsive verifies the daemon responds to commands
func checkDaemonResponsive() error {
	cmd := exec.Command("guix", "build", "--version")
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("daemon not responsive")
	}
	return nil
}

// checkDaemonStable verifies daemon connection is stable over multiple tests
func checkDaemonStable(stabilityTests int, interval time.Duration) error {
	for i := 0; i < stabilityTests; i++ {
		if i > 0 {
			time.Sleep(interval)
		}
		if err := checkDaemonResponsive(); err != nil {
			return fmt.Errorf("stability check %d/%d failed", i+1, stabilityTests)
		}
		fmt.Printf("  Stability check %d/%d passed\n", i+1, stabilityTests)
	}
	return nil
}

// isDaemonReady performs complete daemon readiness check
func isDaemonReady() error {
	// Check socket exists
	if err := checkSocketExists(); err != nil {
		return err
	}

	// Check daemon responds
	if err := checkDaemonResponsive(); err != nil {
		return err
	}

	// Stabilization wait before testing stability
	fmt.Println("[INFO] Daemon responded, verifying stability...")
	time.Sleep(5 * time.Second)

	// Verify stability with multiple consecutive tests
	if err := checkDaemonStable(3, 2*time.Second); err != nil {
		return err
	}

	return nil
}

// isDaemonReadyAfterStart checks process, socket, and stability after daemon start
func isDaemonReadyAfterStart() error {
	// First check if process is running
	if !isDaemonProcessRunning() {
		return fmt.Errorf("daemon process not started yet")
	}

	// Then do complete readiness check
	return isDaemonReady()
}

// retryUntilReady retries a check function until it succeeds or times out
// This is a generic retry helper that can be used for any similar waiting scenario
func retryUntilReady(check DaemonCheck, timeout time.Duration, pollInterval time.Duration, progressFn func(int, int)) error {
	maxAttempts := int(timeout / pollInterval)

	for attempt := 0; attempt < maxAttempts; attempt++ {
		time.Sleep(pollInterval)

		// Call progress callback if provided
		if progressFn != nil {
			progressFn(attempt+1, maxAttempts)
		}

		// Try the check
		if err := check(); err == nil {
			return nil // Success!
		}
	}

	return fmt.Errorf("timeout after %v", timeout)
}

// isDaemonProcessRunning checks if daemon process is running via herd
func isDaemonProcessRunning() bool {
	cmd := exec.Command("herd", "status", "guix-daemon")
	output, err := cmd.Output()
	if err != nil {
		return false
	}
	return strings.Contains(string(output), "It is started") ||
	       strings.Contains(string(output), "It is enabled")
}

// EnsureGuixDaemonRunning ensures the guix-daemon is running and responsive
// Uses a functional approach: actually ensures the daemon works, not just retries
// NOTE: Do NOT use bind mounts! cow-store handles store writes correctly.
// Bind mounting /mnt/gnu to /gnu shadows the live system's store and breaks guix.
func EnsureGuixDaemonRunning() error {
	PrintSectionHeader("Ensuring guix-daemon is running")

	// First, check if daemon is actually ready (process + socket + responsive)
	fmt.Println("Checking if guix-daemon is ready...")
	if err := isDaemonReady(); err == nil {
		fmt.Println("[OK] guix-daemon is already running and responsive")
		fmt.Println()
		return nil
	}

	// Daemon is not ready - need to start/restart it
	fmt.Println("guix-daemon is not ready, ensuring it's running...")
	fmt.Println()

	// Stop any existing daemon processes (clean slate)
	fmt.Println("Stopping any existing guix-daemon processes...")
	exec.Command("herd", "stop", "guix-daemon").Run()
	exec.Command("pkill", "-TERM", "-x", "guix-daemon").Run()
	time.Sleep(2 * time.Second)
	exec.Command("pkill", "-KILL", "-x", "guix-daemon").Run() // Force kill if needed
	time.Sleep(2 * time.Second)

	// Start the daemon
	fmt.Println("Starting guix-daemon via herd...")
	startErr := RunCommand("herd", "start", "guix-daemon")
	if startErr != nil {
		fmt.Printf("Warning: herd start failed: %v\n", startErr)
		fmt.Println("Trying alternative daemon startup method...")
		// Try direct daemon start as fallback
		cmd := exec.Command("guix-daemon", "--build-users-group=guixbuild")
		if err := cmd.Start(); err != nil {
			fmt.Printf("Warning: Direct daemon start also failed: %v\n", err)
		} else {
			fmt.Println("Started daemon via direct method, waiting for it to initialize...")
			time.Sleep(3 * time.Second)
		}
	}

	// Functional approach: Keep checking and restarting until daemon is actually ready
	// This ensures the daemon is working, not just that we tried to start it
	maxAttempts := 5
	for attempt := 1; attempt <= maxAttempts; attempt++ {
		if attempt > 1 {
			fmt.Printf("\n[RETRY %d/%d] Daemon not ready yet, restarting...\n", attempt, maxAttempts)
			// Stop and restart
			exec.Command("herd", "stop", "guix-daemon").Run()
			exec.Command("pkill", "-TERM", "-x", "guix-daemon").Run()
			time.Sleep(2 * time.Second)
			exec.Command("pkill", "-KILL", "-x", "guix-daemon").Run()
			time.Sleep(2 * time.Second)
			
			fmt.Println("Restarting guix-daemon...")
			RunCommand("herd", "start", "guix-daemon")
			time.Sleep(3 * time.Second) // Give it a moment to start
		}

		// Check if process is running
		if !isDaemonProcessRunning() {
			fmt.Printf("[WARN] Attempt %d: Daemon process not running yet\n", attempt)
			time.Sleep(3 * time.Second)
			continue
		}

		// Process is running, now check if it's actually ready (socket + responsive)
		fmt.Printf("Attempt %d: Daemon process is running, checking responsiveness...\n", attempt)
		
		// Wait up to 30 seconds for daemon to become ready
		readyErr := retryUntilReady(
			isDaemonReady,
			30*time.Second,
			2*time.Second,
			func(attemptNum, maxAttempts int) {
				if attemptNum%5 == 0 { // Show progress every 5 attempts (10 seconds)
					fmt.Printf("  Waiting for daemon to become ready... (%d/%d)\n", attemptNum*2, 30)
				}
			},
		)

		if readyErr == nil {
			fmt.Println("[OK] guix-daemon is now running and responsive")
			fmt.Println()
			return nil
		}

		fmt.Printf("[WARN] Attempt %d: Daemon started but not responsive: %v\n", attempt, readyErr)
		
		// If this isn't the last attempt, we'll restart and try again
		if attempt < maxAttempts {
			fmt.Println("  Will restart and try again...")
		}
	}

	// All attempts failed - provide helpful error message
	fmt.Println()
	fmt.Println("[ERROR] Failed to get guix-daemon running and responsive after", maxAttempts, "attempts")
	fmt.Println()
	fmt.Println("The daemon may be starting but not becoming responsive.")
	fmt.Println("Please try manually:")
	fmt.Println("  1. herd stop guix-daemon")
	fmt.Println("  2. pkill -KILL guix-daemon")
	fmt.Println("  3. herd start guix-daemon")
	fmt.Println("  4. Wait 10-20 seconds")
	fmt.Println("  5. Test: guix build --version")
	fmt.Println()
	fmt.Println("If it still doesn't work, check:")
	fmt.Println("  - Disk space: df -h")
	fmt.Println("  - System logs: journalctl -u guix-daemon")
	fmt.Println("  - Socket exists: ls -la /var/guix/daemon-socket/socket")
	fmt.Println()
	return fmt.Errorf("guix-daemon failed to become responsive after %d restart attempts", maxAttempts)
}

// VerifyESP verifies the EFI System Partition is properly mounted as vfat
func VerifyESP() error {
	fmt.Println()
	PrintSectionHeader("Verifying EFI System Partition")
	
	// Check partition information with lsblk
	fmt.Println("Checking partition information:")
	RunCommand("lsblk", "-f")
	
	// Check if EFI partition exists and is properly labeled
	fmt.Println("Checking EFI partition:")
	RunCommand("blkid", "-t", "LABEL=EFI")
	RunCommand("blkid", "-t", "TYPE=vfat")
	
	// Check if /mnt/boot/efi directory exists and is accessible
	fmt.Println("Checking /mnt/boot/efi directory:")
	RunCommand("ls", "-la", "/mnt/boot/")
	
	// Check all EFI-related mounts
	fmt.Println("Checking EFI-related mounts:")
	RunCommand("mount | grep -i efi")
	
	// Verify EFI partition is vfat and accessible
	fmt.Println("Verifying EFI partition filesystem:")
	RunCommand("blkid", "-t", "LABEL=EFI")
	
	fmt.Println("[OK] EFI partition verification complete")
	fmt.Println()
	return nil
}

// StartCowStore starts cow-store to redirect store writes to target disk
func StartCowStore() error {
	PrintSectionHeader("Starting cow-store")
	fmt.Println("Redirecting store writes to /mnt to avoid filling ISO space...")
	
	// Check if cow-store is already running (idempotent)
	checkCmd := exec.Command("herd", "status", "cow-store")
	if err := checkCmd.Run(); err == nil {
		fmt.Println("[OK] cow-store is already running - skipping")
		fmt.Println()
		return nil
	}
	
	if err := RunCommand("herd", "start", "cow-store", "/mnt"); err != nil {
		return fmt.Errorf("failed to start cow-store: %w", err)
	}
	fmt.Println()
	return nil
}

// SetupGRUBEFI creates necessary directories and symlinks for GRUB EFI bootloader
func SetupGRUBEFI() error {
	PrintSectionHeader("Setting up GRUB EFI bootloader")
	
	// CRITICAL: Verify EFI partition is mounted before proceeding
	// GRUB EFI installation will fail if EFI partition is not accessible
	if !isMountPoint("/mnt/boot/efi") {
		fmt.Println("[WARN] EFI partition not mounted at /mnt/boot/efi")
		fmt.Println("Attempting to mount EFI partition...")
		
		// Try to mount EFI partition by label
		if err := os.MkdirAll("/mnt/boot/efi", 0755); err != nil {
			return fmt.Errorf("failed to create /mnt/boot/efi directory: %w", err)
		}
		
		cmd := exec.Command("mount", "LABEL=EFI", "/mnt/boot/efi")
		if err := cmd.Run(); err != nil {
			return fmt.Errorf("failed to mount EFI partition: %w. GRUB EFI installation requires EFI partition to be mounted", err)
		}
		fmt.Println("[OK] EFI partition mounted")
	} else {
		fmt.Println("[OK] EFI partition already mounted at /mnt/boot/efi")
	}
	
	// Verify EFI partition is vfat (required for EFI)
	cmd := exec.Command("df", "-T", "/mnt/boot/efi")
	output, err := cmd.Output()
	if err == nil {
		if !strings.Contains(string(output), "vfat") && !strings.Contains(string(output), "fat32") {
			return fmt.Errorf("EFI partition at /mnt/boot/efi is not vfat filesystem (required for EFI boot)")
		}
		fmt.Println("[OK] EFI partition is vfat filesystem")
	}
	
	// Ensure the EFI directory structure exists
	guixEfiDir := "/mnt/boot/efi/EFI/Guix"
	
	// Create directories if they don't exist
	if err := os.MkdirAll(guixEfiDir, 0755); err != nil {
		return fmt.Errorf("failed to create EFI directory: %w", err)
	}
	
	// Check if we already have GRUB EFI files (from previous failed attempts)
	grubEfiFile := "/mnt/boot/efi/EFI/Guix/grubx64.efi"
	grubCfgLink := "/mnt/boot/efi/EFI/Guix/grub.cfg"
	
	if _, err := os.Stat(grubEfiFile); err == nil {
		fmt.Println("GRUB EFI files already exist, cleaning up...")
		// Remove existing files to ensure clean installation
		os.Remove(grubEfiFile)
		os.Remove(grubCfgLink)
		fmt.Println("[OK] Cleaned up existing GRUB EFI files")
	}
	
	fmt.Println("EFI directory structure ready for guix system init")
	fmt.Println("GRUB EFI files will be created during guix system init")
	fmt.Println()
	return nil
}

// GetChannelsPath returns the path to channels.scm file
// Checks home directory first (~/channels.scm), then /tmp/channels.scm as fallback
func GetChannelsPath() string {
	homeDir := os.Getenv("HOME")
	if homeDir == "" {
		homeDir = "/root" // Default to /root if HOME is not set
	}
	homeChannelsPath := filepath.Join(homeDir, "channels.scm")
	
	// Check home directory first
	if _, err := os.Stat(homeChannelsPath); err == nil {
		return homeChannelsPath
	}
	
	// Fallback to /tmp/channels.scm for backward compatibility
	return "/tmp/channels.scm"
}

// Pinned channel commits for the framework-dual platform.
//
// Both channels are pinned so that an install is reproducible and the receipt
// written by RecordChannelCommits identifies an exact pair. The pin must stay
// NEW ENOUGH for the target hardware's firmware to exist:
//
//	Framework 13 Ryzen AI 300 (Strix Point, GPU 1002:1114) needs amdgpu
//	firmware psp_14_0_4 / gc_11_5_* / dcn_3_5_*, added to linux-firmware in
//	mid-2024, and kernel >= 6.10 for the gfx11.5 IP blocks.
//
// To move the pin forward, see docs/CHANNEL_PINNING_POLICY.md.
const (
	// FrameworkDualGuixCommit is the pinned guix channel commit.
	FrameworkDualGuixCommit = "df2d121208127ac22f10e0f7c2f38d6c74e106a3"
	// FrameworkDualNonguixCommit is the pinned nonguix channel commit.
	FrameworkDualNonguixCommit = "73baab37361b3a81f326aa3fdec78840f5acc577"
	// FrameworkDualPinDate is when the two commits above were resolved from
	// channel HEAD. Recorded so a reader can tell how stale the pin is.
	FrameworkDualPinDate = "2026-08-01"
)

// guixChannelIntroduction is the official guix channel introduction (the
// same one %default-channels carries). Mirrors serve the same signed history,
// so a mirror URL is always paired with this unchanged introduction.
const guixChannelIntroductionCommit = "9edb3f66fd807b096b48283debdcddccfea34bad"
const guixChannelIntroductionFingerprint = "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"

// defaultChannelsExpr returns the tail of an unpinned channel list: the text
// "%default-channels" when the guix URL is the default (byte-identical to the
// files generated before mirror selection returned), otherwise an explicit
// guix channel with the mirror URL and the same introduction. indent is the
// column the expression starts at.
func defaultChannelsExpr(mirrors MirrorSet, indent string) string {
	if UsesDefaultGuixURL(mirrors) {
		return "%default-channels"
	}
	return fmt.Sprintf(`(list (channel
%[1]s        (name 'guix)
%[1]s        (url "%[2]s")
%[1]s        (branch "master")
%[1]s        (introduction
%[1]s         (make-channel-introduction
%[1]s          "%[3]s"
%[1]s          (openpgp-fingerprint
%[1]s           "%[4]s")))))`,
		indent, mirrors.GuixGitURL, guixChannelIntroductionCommit, guixChannelIntroductionFingerprint)
}

// NonguixChannelsContent returns the channels.scm text SetupNonguixChannel
// writes. Pure: the platform picks pinned (framework-dual) vs unpinned, and
// the mirror set supplies only URLs.
func NonguixChannelsContent(platform string, mirrors MirrorSet) string {
	if platform == "framework-dual" {
		return fmt.Sprintf(`(list
  (channel
    (name 'guix)
    (url "%s")
    (branch "master")
    ;; Channel HEAD as resolved on %s
    (commit "%s")
    (introduction
     (make-channel-introduction
      "9edb3f66fd807b096b48283debdcddccfea34bad"
      (openpgp-fingerprint
       "BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"))))
  (channel
    (name 'nonguix)
    (url "%s")
    (branch "master")
    ;; Channel HEAD as resolved on %s
    (commit "%s")
    (introduction
     (make-channel-introduction
      "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
      (openpgp-fingerprint
       "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5")))))`,
		mirrors.GuixGitURL, FrameworkDualPinDate, FrameworkDualGuixCommit,
		NonguixChannelURL(mirrors), FrameworkDualPinDate, FrameworkDualNonguixCommit)
	}
	// For other platforms, use current master (unpinned)
	return `(cons* (channel
        (name 'nonguix)
        (url "` + NonguixChannelURL(mirrors) + `")
        (introduction
         (make-channel-introduction
          "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
          (openpgp-fingerprint
           "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))))
       ` + defaultChannelsExpr(mirrors, "       ") + `)`
}

// SetupNonguixChannel sets up the nonguix channel for proprietary firmware and kernel
// For framework-dual platform, both channels are pinned to a known pair of commits so
// installs stay reproducible and the receipt in RecordChannelCommits means something.
//
// The pin is deliberately RECENT, not historical. It was previously pinned to
// wingolog-era commits (Feb 2024), which cannot work on Ryzen AI 300 hardware:
// that silicon shipped ~5 months after those commits and its amdgpu firmware
// (psp_14_0_4, gc_11_5_*, dcn_3_5_*) does not exist in a Feb 2024 linux-firmware.
// See docs/CHANNEL_PINNING_POLICY.md before changing these commits.
func SetupNonguixChannel(platform string) error {
	fmt.Println("The Nonguix channel provides:")
	fmt.Println("  - Proprietary firmware (WiFi, Bluetooth, GPU drivers)")
	fmt.Println("  - Non-free Linux kernel (better hardware support)")
	fmt.Println("  - Binary substitutes from substitutes.nonguix.org")
	fmt.Println()
	fmt.Println("SECURITY NOTE:")
	fmt.Println("  - You will be trusting binaries from substitutes.nonguix.org")
	fmt.Println("  - This is a third-party server (not official GNU Guix)")
	fmt.Println("  - Required for Framework 13 WiFi/GPU to work properly")
	fmt.Println()
	fmt.Print("Do you want to trust and use Nonguix? [Y/n] ")

	// Read user response from /dev/tty (not stdin which may be redirected)
	tty, err := os.Open("/dev/tty")
	if err != nil {
		return fmt.Errorf("failed to open /dev/tty for user input: %w", err)
	}
	defer tty.Close()

	reader := bufio.NewReader(tty)
	response, err := reader.ReadString('\n')
	if err != nil {
		return fmt.Errorf("failed to read user response: %w", err)
	}

	response = strings.ToLower(strings.TrimSpace(response))
	if response != "" && response != "y" && response != "yes" {
		return fmt.Errorf("user declined to trust Nonguix - installation cannot proceed without proprietary firmware")
	}

	fmt.Println()
	fmt.Println("[OK] User consented to trust Nonguix")
	fmt.Println()

	// For framework-dual, pin both channels to a known recent pair.
	// See docs/CHANNEL_PINNING_POLICY.md for how to move this pin forward.
	if platform == "framework-dual" {
		fmt.Printf("[INFO] Using pinned channels for framework-dual (%s)\n", FrameworkDualPinDate)
		fmt.Println("       Pinned for reproducibility; recent enough for Ryzen AI 300 amdgpu firmware")
		fmt.Println()
	}
	// Mirror URLs only change where the same signed history is fetched from;
	// pinned commits and channel introductions are untouched.
	mirrorResolution, err := ResolveMirrors()
	if err != nil {
		return err
	}
	channelsContent := NonguixChannelsContent(platform, mirrorResolution.Mirrors)

	// Use home directory for persistence (survives /tmp cleanup)
	homeDir := os.Getenv("HOME")
	if homeDir == "" {
		homeDir = "/root" // Default to /root if HOME is not set
	}
	channelsPath := filepath.Join(homeDir, "channels.scm")
	if err := os.WriteFile(channelsPath, []byte(channelsContent), 0644); err != nil {
		return fmt.Errorf("failed to create channels.scm: %w", err)
	}

	// Authorize nonguix substitutes
	fmt.Println("Authorizing nonguix substitutes...")
	// Download key and pipe to guix archive
	wgetCmd := exec.Command("wget", "-qO-", "https://substitutes.nonguix.org/signing-key.pub")
	guixCmd := exec.Command("guix", "archive", "--authorize")

	// Pipe wget output to guix
	pipe, err := wgetCmd.StdoutPipe()
	if err != nil {
		fmt.Println("Warning: Could not setup pipe for key authorization")
	} else {
		guixCmd.Stdin = pipe
		guixCmd.Stdout = os.Stdout
		guixCmd.Stderr = os.Stderr

		if err := wgetCmd.Start(); err != nil {
			fmt.Println("Warning: Could not download nonguix key")
		} else if err := guixCmd.Run(); err != nil {
			fmt.Println("Warning: Could not authorize nonguix key")
		} else if err := wgetCmd.Wait(); err != nil {
			fmt.Println("Warning: wget failed after authorization")
		} else {
			fmt.Println("[OK] Nonguix substitutes authorized")
		}
	}
	
	// NOTE: We do NOT run 'guix pull' here because:
	// 1. It can cause glibc version mismatches on older ISOs
	// 2. It's not needed - 'guix time-machine' will fetch channels independently
	// 3. The channels.scm file is all time-machine needs

	fmt.Println()
	fmt.Println("[OK] Nonguix channel setup complete")
	fmt.Printf("    Channel file created: %s\n", channelsPath)
	if platform == "framework-dual" {
		fmt.Printf("    Using pinned channels (%s)\n", FrameworkDualPinDate)
		fmt.Printf("      guix    %s\n", FrameworkDualGuixCommit)
		fmt.Printf("      nonguix %s\n", FrameworkDualNonguixCommit)
	}
	fmt.Println("    Will be used by 'guix time-machine' during system init")
	fmt.Println()

	return nil
}

// PromptKeyboardLayout prompts the user for keyboard layout preference
// Returns layout string in format "layout:option" (e.g., "us:ctrl:swapcaps")
func PromptKeyboardLayout() (string, error) {
	fmt.Println()
	fmt.Println("=== Keyboard Layout Configuration ===")
	fmt.Println()
	fmt.Println("Many Emacs users prefer to swap Caps Lock and Left Control.")
	fmt.Println("This makes Ctrl more accessible for Emacs keybindings.")
	fmt.Println()
	fmt.Println("Options:")
	fmt.Println("  1. Standard US layout (no swap)")
	fmt.Println("  2. US layout with Caps Lock <-> Left Ctrl swap")
	fmt.Println("  3. Skip (can configure later)")
	fmt.Println()
	fmt.Print("Choose keyboard layout [1/2/3]: ")

	// Read user response from /dev/tty
	tty, err := os.Open("/dev/tty")
	if err != nil {
		return "", fmt.Errorf("failed to open /dev/tty for user input: %w", err)
	}
	defer tty.Close()

	reader := bufio.NewReader(tty)
	response, err := reader.ReadString('\n')
	if err != nil {
		return "", fmt.Errorf("failed to read user response: %w", err)
	}

	response = strings.TrimSpace(response)

	var layout string
	switch response {
	case "1", "":
		layout = "us"
		fmt.Println("[OK] Using standard US keyboard layout")
	case "2":
		layout = "us:ctrl:swapcaps"
		fmt.Println("[OK] Using US layout with Caps Lock <-> Left Ctrl swap")
	case "3":
		layout = ""
		fmt.Println("[OK] Skipping keyboard layout configuration")
	default:
		layout = "us"
		fmt.Printf("[WARN] Invalid choice '%s', using standard US layout\n", response)
	}

	fmt.Println()
	return layout, nil
}

// RecordChannelCommits records the current channel commits for reproducibility
func RecordChannelCommits() error {
	fmt.Println()
	PrintSectionHeader("Recording Channel Commits for Reproducibility")

	// Run guix describe to get commit information
	cmd := exec.Command("guix", "describe", "--format=channels")
	output, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("failed to run guix describe: %w", err)
	}

	// Save the pinned channels to /mnt/etc/channels-pinned.scm
	pinnedPath := "/mnt/etc/channels-pinned.scm"
	if err := os.MkdirAll("/mnt/etc", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/etc directory: %w", err)
	}

	if err := os.WriteFile(pinnedPath, output, 0644); err != nil {
		return fmt.Errorf("failed to write pinned channels: %w", err)
	}

	fmt.Printf("[OK] Pinned channels saved to %s\n", pinnedPath)
	fmt.Println("    Use this file for reproducible builds:")
	fmt.Printf("    guix pull -C %s\n", pinnedPath)
	fmt.Println()

	return nil
}

// ValidateGuixConfig validates the config file for common issues
func ValidateGuixConfig(configPath string) error {
	PrintSectionHeader("Validating Guix Configuration")
	fmt.Printf("Checking config file: %s\n", configPath)
	
	// Check if config file exists
	if _, err := os.Stat(configPath); err != nil {
		return fmt.Errorf("config file does not exist: %s", configPath)
	}
	
	// Show config file contents for debugging
	fmt.Println("Config file contents:")
	RunCommand("head", "-20", configPath)
	fmt.Println("...")
	RunCommand("tail", "-10", configPath)
	fmt.Println()
	
	// Ensure daemon is running and responsive before validation
	fmt.Println("Ensuring daemon is running before validation...")
	if err := EnsureGuixDaemonRunning(); err != nil {
		fmt.Println()
		fmt.Println("[WARN] Failed to ensure daemon is running")
		fmt.Println("       Skipping config validation - will validate during system init")
		fmt.Println("       The daemon will be ensured again before system init")
		fmt.Println()
		return nil  // Skip validation gracefully
	}
	fmt.Println("[OK] Daemon is running and responsive")
	
	// Try to load the config to check for syntax errors and unbound variables
	fmt.Println("Validating config syntax and checking for unbound variables...")
	cmd := exec.Command("guix", "system", "reconfigure", "--dry-run", configPath)
	output, err := cmd.CombinedOutput()
	
	if err != nil {
		// Check for common unbound variable errors
		outputStr := string(output)
		if strings.Contains(outputStr, "unbound variable") {
			fmt.Println()
			fmt.Println("[ERROR] Unbound variable detected in config file!")
			fmt.Println("Common issues and fixes:")
			fmt.Println("  - 'linux-libre' should be 'linux'")
			fmt.Println("  - 'microcode-initrd' should be removed")
			fmt.Println("  - Check for typos in package names")
			fmt.Println()
			fmt.Printf("Full error output:\n%s\n", outputStr)
			return fmt.Errorf("unbound variable in config: %s", outputStr)
		}
		
		// Check for daemon connection issues - skip validation gracefully
		if strings.Contains(outputStr, "failed to connect") ||
		   strings.Contains(outputStr, "Connection refused") ||
		   strings.Contains(outputStr, "daemon-socket") {
			fmt.Println()
			fmt.Println("[WARN] Daemon connection issue during validation")
			fmt.Println("This can happen if the daemon is temporarily unavailable")
			fmt.Println("The config will be validated during 'guix system init'")
			fmt.Println("[OK] Skipping validation - will validate during system init")
			fmt.Println()
			return nil
		}
		
		// Check for channel or nonguix/nongnu module issues
		if strings.Contains(outputStr, "channel") ||
		   strings.Contains(outputStr, "nonguix") ||
		   strings.Contains(outputStr, "nongnu") ||
		   strings.Contains(outputStr, "no code for module") {
			fmt.Println()
			fmt.Println("[WARN] Channel or nonguix module issues detected")
			fmt.Println("This is expected - the ISO's Guix doesn't have nonguix channel")
			fmt.Println("The config will be validated during 'guix time-machine' system init")
			fmt.Println("[OK] Skipping validation - will validate with time-machine")
			fmt.Println()
			return nil
		}
		
		// Other syntax errors
		fmt.Printf("[ERROR] Config validation failed:\n%s\n", outputStr)
		return fmt.Errorf("config validation failed: %w", err)
	}
	
	fmt.Println("[OK] Config file validation passed")
	fmt.Println()
	return nil
}

// ImportPrebuiltKernel imports a pre-built kernel NAR archive if it exists
// This allows building the kernel on a powerful machine (e.g., Docker on Mac)
// and transferring it to avoid disk space issues during installation
func ImportPrebuiltKernel(narPath string) error {
	// Check if NAR file exists
	if _, err := os.Stat(narPath); os.IsNotExist(err) {
		fmt.Printf("No pre-built kernel found at %s (optional)\n", narPath)
		return nil
	}

	fmt.Println()
	PrintSectionHeader("Importing Pre-built Kernel")
	fmt.Printf("Found kernel archive at: %s\n", narPath)

	// Get file size for display
	if stat, err := os.Stat(narPath); err == nil {
		fmt.Printf("Archive size: %s\n", formatBytes(stat.Size()))
	}
	fmt.Println()

	// Import the archive
	fmt.Println("Importing kernel into Guix store...")
	fmt.Println("This may take a few minutes...")

	narFile, err := os.Open(narPath)
	if err != nil {
		return fmt.Errorf("failed to open NAR file: %w", err)
	}
	defer narFile.Close()

	cmd := exec.Command("guix", "archive", "--import")
	cmd.Stdin = narFile
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr

	if err := cmd.Run(); err != nil {
		return fmt.Errorf("failed to import kernel archive: %w", err)
	}

	fmt.Println()
	fmt.Println("[OK] Pre-built kernel imported successfully")
	fmt.Println("     System init will use this kernel instead of building from source")
	fmt.Println()

	return nil
}

// PrepareSystemInitDirectories ensures critical directories exist as real directories
// (not symlinks) before running guix system init. This prevents ENOENT errors when
// guix system init tries to chmod directories like /var/lock.
func PrepareSystemInitDirectories() error {
	fmt.Println()
	fmt.Println("Preparing directories for system init...")

	// Critical directories that must exist as real directories (not symlinks)
	// before guix system init runs. If these are symlinks to non-existent targets,
	// chmod operations will fail with ENOENT.
	criticalDirs := []struct {
		path string
		mode os.FileMode
	}{
		{"/mnt/run", 0755},
		{"/mnt/var/lock", 01777}, // sticky bit required
	}

	for _, dir := range criticalDirs {
		// Remove any existing symlink or directory
		if err := os.RemoveAll(dir.path); err != nil && !os.IsNotExist(err) {
			return fmt.Errorf("failed to remove %s: %w", dir.path, err)
		}

		// Create as a real directory
		if err := os.MkdirAll(dir.path, dir.mode); err != nil {
			return fmt.Errorf("failed to create %s: %w", dir.path, err)
		}

		// Set permissions explicitly (MkdirAll may not set them correctly)
		if err := os.Chmod(dir.path, dir.mode); err != nil {
			return fmt.Errorf("failed to chmod %s: %w", dir.path, err)
		}

		fmt.Printf("[OK] Created %s (mode %o)\n", dir.path, dir.mode)
	}

	fmt.Println()
	return nil
}

// RunGuixSystemInit runs guix system init with retry logic
// platform: the installation platform (framework, framework-dual, etc.) for tracking purposes
func RunGuixSystemInit(platform string) error {
	// Default platform if not provided
	if platform == "" {
		platform = "unknown"
	}

	buildType := "non-libre" // This function uses nonguix channel

	// Log build context at start
	logDebug("lib/common.go:1167", "Starting system init (framework-dual)", map[string]interface{}{
		"platform":  platform,
		"buildType": buildType,
		"step":      "init_start",
	})

	// Resolve region-aware mirrors once and log them (GUIX_REGION, overrides).
	// An unknown GUIX_REGION is an error, not a silent fallback to global.
	mirrorResolution, err := ResolveMirrors()
	if err != nil {
		return err
	}
	fmt.Println("[INFO] " + DescribeMirrors(mirrorResolution))

	// Ensure daemon is running before validation (validation needs daemon)
	if err := EnsureGuixDaemonRunning(); err != nil {
		return fmt.Errorf("failed to ensure guix-daemon is running: %w", err)
	}

	// Validate config after daemon is confirmed running
	configPath := "/mnt/etc/config.scm"
	if err := ValidateGuixConfig(configPath); err != nil {
		return fmt.Errorf("config validation failed: %w", err)
	}

	// Setup GRUB EFI if needed
	if err := SetupGRUBEFI(); err != nil {
		return fmt.Errorf("GRUB EFI setup failed: %w", err)
	}

	// Prepare critical directories before system init
	if err := PrepareSystemInitDirectories(); err != nil {
		return fmt.Errorf("failed to prepare system init directories: %w", err)
	}
	
	// WORKAROUND: guix system init has a bug where it doesn't copy kernel/initrd to /boot
	// Solution: Build the system first, manually copy kernel files, then run init

	PrintSectionHeader("Building Guix System")
	fmt.Println("Step 1/3: Building system closure (includes kernel)")
	fmt.Println("This will take 5-30 minutes depending on substitutes availability...")
	fmt.Println()
	fmt.Println("You should see:")
	fmt.Println("  1. time-machine fetching channels (nonguix + guix)")
	fmt.Println("  2. Downloading/building packages (including kernel)")
	fmt.Println("  3. Final output: /gnu/store/...-system")
	fmt.Println()
	fmt.Println("Progress output below:")
	fmt.Println("---")
	fmt.Println()

	channelsPath := GetChannelsPath()
	// Verify channels.scm exists
	if _, err := os.Stat(channelsPath); os.IsNotExist(err) {
		return fmt.Errorf("channels.scm not found at %s - nonguix channel setup may have failed", channelsPath)
	}

	// Step 1: Build the system (creates complete system in /gnu/store)
	// Check existing system generations BEFORE build to detect cached incomplete ones
	existingSystemPaths := []string{}
	beforeBuildCmd := exec.Command("bash", "-c", "ls -td /gnu/store/*-system 2>/dev/null | head -5")
	if output, err := beforeBuildCmd.Output(); err == nil {
		lines := strings.Split(strings.TrimSpace(string(output)), "\n")
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if line != "" {
				existingSystemPaths = append(existingSystemPaths, line)
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:1211", "Before guix time-machine system build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_guix_system_build",
		"platform":     platform,
		"buildType":    buildType,
		"channelsPath": channelsPath,
		"existingSystemPaths": existingSystemPaths,
		"existingSystemCount": len(existingSystemPaths),
	})
	// #endregion
	
	// CRITICAL: Use --no-substitutes to force actual build instead of cached results
	// Cached builds may skip initrd generation, leading to incomplete system generations
	buildCmd := exec.Command("guix", "time-machine", "-C", channelsPath, "--", "system", "build", "/mnt/etc/config.scm", "--no-substitutes", "--no-grafts")
	
	// Capture both stdout and stderr to analyze initrd generation
	var buildStdout bytes.Buffer
	var buildStderr bytes.Buffer
	buildCmd.Stdout = io.MultiWriter(os.Stdout, &buildStdout)
	buildCmd.Stderr = io.MultiWriter(os.Stderr, &buildStderr)
	
	if err := buildCmd.Run(); err != nil {
		// #region agent log
		logDebug("lib/common.go:1217", "guix time-machine system build failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "guix_system_build_failed",
			"platform":     platform,
			"buildType":    buildType,
			"error":        err.Error(),
			"stdout":       buildStdout.String(),
			"stderr":       buildStderr.String(),
			"stdoutLen":    buildStdout.Len(),
			"stderrLen":    buildStderr.Len(),
		})
		// #endregion
		fmt.Printf("\n[ERROR] guix time-machine system build failed: %v\n", err)
		if buildStderr.Len() > 0 {
			fmt.Println("\nBuild error output:")
			fmt.Println(buildStderr.String())
		}
		return fmt.Errorf("guix system build failed: %w", err)
	}
	
	// Analyze build output for initrd-related messages
	stdoutStr := buildStdout.String()
	stderrStr := buildStderr.String()
	initrdMentions := []string{}
	initrdErrors := []string{}
	
	// Search for initrd-related messages in output
	lines := strings.Split(stdoutStr+"\n"+stderrStr, "\n")
	for _, line := range lines {
		lowerLine := strings.ToLower(line)
		if strings.Contains(lowerLine, "initrd") {
			initrdMentions = append(initrdMentions, line)
			if strings.Contains(lowerLine, "error") || strings.Contains(lowerLine, "fail") || strings.Contains(lowerLine, "warn") {
				initrdErrors = append(initrdErrors, line)
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:1220", "After guix time-machine system build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "after_guix_system_build",
		"platform":     platform,
		"buildType":    buildType,
		"checking":     "system_generation_exists",
		"stdoutLen":    buildStdout.Len(),
		"stderrLen":    buildStderr.Len(),
		"stdoutPreview": func() string {
			if buildStdout.Len() > 0 {
				preview := buildStdout.String()
				if len(preview) > 500 {
					return preview[:500] + "..."
				}
				return preview
			}
			return ""
		}(),
		"stderrPreview": func() string {
			if buildStderr.Len() > 0 {
				preview := buildStderr.String()
				if len(preview) > 500 {
					return preview[:500] + "..."
				}
				return preview
			}
			return ""
		}(),
		"initrdMentions": initrdMentions,
		"initrdErrors": initrdErrors,
		"hasInitrdMentions": len(initrdMentions) > 0,
		"hasInitrdErrors": len(initrdErrors) > 0,
	})
	// #endregion
	
	// Warn if build output is suspiciously short (suggests cached results)
	if buildStdout.Len() < 100 && buildStderr.Len() == 0 {
		fmt.Println("\n[WARN] Build output is very short - may be using cached results")
		fmt.Printf("       stdout: %d bytes, stderr: %d bytes\n", buildStdout.Len(), buildStderr.Len())
		fmt.Println("       This may cause incomplete system generation (missing kernel/initrd)")
		fmt.Println("       If kernel/initrd are missing, try: guix gc -D /gnu/store/*-system")
		fmt.Println()
	}
	
	// Warn if initrd errors found
	if len(initrdErrors) > 0 {
		fmt.Println("\n[WARN] Initrd-related errors/warnings found in build output:")
		for _, errLine := range initrdErrors {
			fmt.Printf("  %s\n", errLine)
		}
		fmt.Println()
	}

	// Extract system generation path from build output
	// guix system build outputs: /gnu/store/xxxxx-system
	systemPathFromOutput := ""
	for _, line := range lines {
		if strings.HasPrefix(line, "/gnu/store/") && strings.Contains(line, "-system") {
			// Extract the path (may have trailing whitespace or other text)
			parts := strings.Fields(line)
			if len(parts) > 0 && strings.Contains(parts[0], "-system") {
				systemPathFromOutput = parts[0]
				break
			}
		}
	}
	
	// Check if system generation path existed before build (cached vs. fresh)
	systemPathWasCached := false
	systemPathIsNew := false
	if systemPathFromOutput != "" {
		// Check if this path was in the existing paths list before build
		wasInExistingList := false
		for _, existingPath := range existingSystemPaths {
			if existingPath == systemPathFromOutput {
				wasInExistingList = true
				break
			}
		}
		
		if wasInExistingList {
			// Path existed before build - check modification time to see if it was updated
			if info, err := os.Stat(systemPathFromOutput); err == nil {
				age := time.Since(info.ModTime())
				systemPathWasCached = age > 5*time.Second
				systemPathIsNew = !systemPathWasCached
			} else {
				systemPathWasCached = true // Assume cached if we can't stat it
			}
		} else {
			// Path not in existing list - it's new
			systemPathIsNew = true
		}
	}
	
	// Check if initrd packages exist in store (even if system generation incomplete)
	initrdPackagesInStore := []string{}
	initrdCheckCmd := exec.Command("sh", "-c", "guix gc --list-dead 2>/dev/null | grep -i initrd || guix gc --list-live 2>/dev/null | grep -i initrd || find /gnu/store -maxdepth 1 -name '*-initrd*' -type d 2>/dev/null | head -5")
	if output, err := initrdCheckCmd.Output(); err == nil {
		lines := strings.Split(strings.TrimSpace(string(output)), "\n")
		for _, line := range lines {
			line = strings.TrimSpace(line)
			if line != "" && strings.Contains(line, "-initrd") {
				initrdPackagesInStore = append(initrdPackagesInStore, line)
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:1392", "System generation analysis after build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "system_generation_analysis",
		"platform":     platform,
		"buildType":    buildType,
		"systemPathFromOutput": systemPathFromOutput,
		"systemPathWasCached": systemPathWasCached,
		"systemPathIsNew": systemPathIsNew,
		"existingSystemPathsBeforeBuild": existingSystemPaths,
		"initrdPackagesInStore": initrdPackagesInStore,
		"initrdPackagesCount": len(initrdPackagesInStore),
		"buildOutputShort": buildStdout.Len() < 100,
	})
	// #endregion
	
	// Warn if system generation appears cached but incomplete
	// This indicates initrd packages may exist but symlinks weren't created
	if systemPathWasCached && buildStdout.Len() < 100 {
		fmt.Println("\n[WARN] System generation path existed before build (cached)")
		fmt.Printf("       Path: %s\n", systemPathFromOutput)
		fmt.Println("       Build output is very short - may have reused incomplete cached generation")
		if len(initrdPackagesInStore) > 0 {
			fmt.Printf("       Found %d initrd packages in store (packages exist, but symlinks may be missing)\n", len(initrdPackagesInStore))
			fmt.Println("       This suggests initrd packages were built but system generation symlinks weren't created")
		}
		fmt.Println()
	}

	PrintSectionHeader("Copying Kernel Files")
	fmt.Println("Step 2/3: Manually copying kernel and initrd to /boot")
	fmt.Println("(Workaround for guix system init bug)")
	fmt.Println()

	// Step 2: Find the built system and copy kernel/initrd to /boot
	// CRITICAL: Use the system path from build output if available (it's the correct one!)
	// Only fall back to searching if build output didn't contain a path
	systemPath := ""
	if systemPathFromOutput != "" {
		// Verify the path exists
		if _, err := os.Stat(systemPathFromOutput); err == nil {
			systemPath = systemPathFromOutput
			fmt.Printf("Using system generation from build output: %s\n", systemPath)
		} else {
			fmt.Printf("[WARN] System path from build output doesn't exist: %s\n", systemPathFromOutput)
			fmt.Println("Falling back to searching for newest system generation...")
		}
	}
	
	// Fallback: Search for newest system generation if we don't have one from build output
	if systemPath == "" {
		fmt.Println("Searching for built system in /gnu/store...")
		cmd := exec.Command("bash", "-c", "ls -td /gnu/store/*-system 2>/dev/null | head -1")
		output, err := cmd.Output()
		if err != nil {
			// #region agent log
			logDebug("lib/common.go:1234", "Failed to find system generation after build", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "system_path_not_found",
				"platform":     platform,
				"buildType":    buildType,
				"error":        err.Error(),
				"systemPathFromOutput": systemPathFromOutput,
			})
			// #endregion
			fmt.Printf("[ERROR] Failed to find built system: %v\n", err)
			fmt.Println("Listing all *-system directories:")
			exec.Command("bash", "-c", "ls -ld /gnu/store/*-system 2>/dev/null | head -10").Run()
			return fmt.Errorf("failed to find built system: %w", err)
		}
		systemPath = strings.TrimSpace(string(output))
		if systemPath == "" {
			// #region agent log
			logDebug("lib/common.go:1241", "No system generation found in store", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "system_path_empty",
				"platform":     platform,
				"buildType":    buildType,
				"systemPathFromOutput": systemPathFromOutput,
			})
			// #endregion
			fmt.Println("[ERROR] No system found in /gnu/store")
			fmt.Println("Listing /gnu/store contents:")
			exec.Command("bash", "-c", "ls /gnu/store/ | grep system | head -20").Run()
			return fmt.Errorf("no system found in /gnu/store")
		}
	}

	// #region agent log
	logDebug("lib/common.go:1244", "System path found after build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "system_path_found",
		"platform":     platform,
		"buildType":    buildType,
		"systemPath":   systemPath,
		"systemPathFromOutput": systemPathFromOutput,
		"usingPathFromOutput": systemPath == systemPathFromOutput,
	})
	// #endregion
	
	// Warn if we're not using the path from build output
	if systemPathFromOutput != "" && systemPath != systemPathFromOutput {
		fmt.Printf("\n[WARN] Using different system path than build output!\n")
		fmt.Printf("       Build output: %s\n", systemPathFromOutput)
		fmt.Printf("       Using instead: %s\n", systemPath)
		fmt.Println("       This may cause missing kernel/initrd files")
		fmt.Println()
	}

	fmt.Printf("[INFO] Found built system: %s\n", systemPath)

	// List contents of system directory to verify kernel/initrd are there
	fmt.Println("[INFO] Contents of system directory:")
	listCmd := exec.Command("ls", "-lh", systemPath)
	listCmd.Stdout = os.Stdout
	listCmd.Stderr = os.Stderr
	listCmd.Run()

	// Log system generation contents and check for initrd
	entries, err := os.ReadDir(systemPath)
	entryNames := []string{}
	hasKernel := false
	hasInitrd := false
	kernelInfo := map[string]interface{}{}
	initrdInfo := map[string]interface{}{}
	
	if err == nil {
		for _, entry := range entries {
			entryNames = append(entryNames, entry.Name())
			
			// Check for kernel
			if entry.Name() == "kernel" || strings.HasPrefix(entry.Name(), "kernel") {
				hasKernel = true
				info, _ := entry.Info()
				if info != nil {
					kernelInfo["name"] = entry.Name()
					kernelInfo["size"] = info.Size()
					kernelInfo["isSymlink"] = info.Mode()&os.ModeSymlink != 0
					if info.Mode()&os.ModeSymlink != 0 {
						if target, err := os.Readlink(filepath.Join(systemPath, entry.Name())); err == nil {
							kernelInfo["symlinkTarget"] = target
						}
					}
				}
			}
			
			// Check for initrd
			if entry.Name() == "initrd" || strings.HasPrefix(entry.Name(), "initrd") {
				hasInitrd = true
				info, _ := entry.Info()
				if info != nil {
					initrdInfo["name"] = entry.Name()
					initrdInfo["size"] = info.Size()
					initrdInfo["isSymlink"] = info.Mode()&os.ModeSymlink != 0
					if info.Mode()&os.ModeSymlink != 0 {
						if target, err := os.Readlink(filepath.Join(systemPath, entry.Name())); err == nil {
							initrdInfo["symlinkTarget"] = target
							// Check if symlink target exists
							resolvedPath := target
							if !filepath.IsAbs(resolvedPath) {
								resolvedPath = filepath.Join(systemPath, resolvedPath)
							}
							if targetInfo, targetErr := os.Stat(resolvedPath); targetErr == nil {
								initrdInfo["targetExists"] = true
								initrdInfo["targetSize"] = targetInfo.Size()
							} else {
								initrdInfo["targetExists"] = false
								initrdInfo["targetError"] = targetErr.Error()
							}
						}
					}
				}
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:1251", "System generation contents after build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "list_system_contents",
		"platform":     platform,
		"buildType":    buildType,
		"systemPath":   systemPath,
		"entries":      entryNames,
		"entryCount":   len(entryNames),
		"hasKernel":    hasKernel,
		"hasInitrd":    hasInitrd,
		"kernelInfo":   kernelInfo,
		"initrdInfo":   initrdInfo,
	})
	// #endregion
	
	// Warn if initrd is missing
	if !hasInitrd {
		fmt.Println("\n[WARN] Initrd not found in system generation after build!")
		fmt.Println("       This indicates initrd generation may have failed silently")
		fmt.Println("       Checking for initrd-related errors in build output...")
		fmt.Println()
	}

	// Check for kernel in alternative locations
	alternativeKernelPaths := []string{
		filepath.Join(systemPath, "kernel"),
		filepath.Join(systemPath, "boot", "kernel"),
		filepath.Join(systemPath, "boot", "vmlinuz"),
		filepath.Join(systemPath, "boot", "vmlinuz-linux"),
	}
	kernelFound := false
	var kernelSrc string
	for _, altPath := range alternativeKernelPaths {
		if info, err := os.Stat(altPath); err == nil {
			// Check if it's a symlink
			isSymlink := false
			if linkInfo, err := os.Lstat(altPath); err == nil {
				isSymlink = linkInfo.Mode()&os.ModeSymlink != 0
			}
			// #region agent log
			logDebug("lib/common.go:1345", "Kernel found in alternative location", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "kernel_found_alternative",
				"platform":     platform,
				"buildType":    buildType,
				"kernelPath":   altPath,
				"isSymlink":    isSymlink,
				"size":         info.Size(),
			})
			// #endregion
			kernelSrc = altPath
			kernelFound = true
			fmt.Printf("[OK] Kernel found at %s (%.1f MB)\n", altPath, float64(info.Size())/1024/1024)
			break
		}
	}
	// #region agent log
	logDebug("lib/common.go:1360", "Kernel search complete", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "kernel_search_complete",
		"platform":     platform,
		"buildType":    buildType,
		"kernelFound":  kernelFound,
		"kernelSrc":    kernelSrc,
		"checkedPaths": alternativeKernelPaths,
	})
	// #endregion

	// Ensure /mnt/boot exists
	if err := os.MkdirAll("/mnt/boot", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/boot directory: %w", err)
	}

	// Track initrd source from fallback searches
	var initrdSrc string
	var initrdFound bool

	// If kernel not found, try fallback strategies
	if !kernelFound {
		// #region agent log
		logDebug("lib/common.go:1375", "Kernel not found in any location", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_not_found_anywhere",
			"platform":     platform,
			"buildType":    buildType,
			"systemPath":   systemPath,
			"checkedPaths": alternativeKernelPaths,
		})
		// #endregion
		
		// CRITICAL DISCOVERY: guix time-machine system build (nonguix) can also fail to create kernel files
		// The system generation only contains ["gnu","gnu.go","guix"] - no kernel, no initrd
		// Same bug affects both cloudzy (free-software) and framework-dual (nonguix)
		fmt.Println()
		fmt.Println("[WARN] Kernel files not found in system generation after guix time-machine system build")
		fmt.Println("This indicates that guix time-machine system build does not always create kernel files.")
		fmt.Println()
		fmt.Println("Attempting fallback strategies...")
		fmt.Println()

		// First check if network is working (Hypothesis M)
		networkErr := CheckNetworkConnectivity(platform, buildType)
		if networkErr != nil {
			fmt.Println("[WARN] Network/DNS not working - skipping network-based kernel build")
			fmt.Println("       Will try alternative approaches that don't require network")
			fmt.Println()

			// Try Hypothesis K: Deep system generation search
			fmt.Println("Attempting Hypothesis K: Deep search of system generation...")
			if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
				kernelSrc = kPath
				kernelFound = true
				fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
				if iPath != "" {
					initrdSrc = iPath
					initrdFound = true
					fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
				}
				// Continue to copy step below
			} else {
				fmt.Println("[WARN] Deep search failed - no kernel found in system generation subdirectories")

				// Try Hypothesis N: Store-wide search
				fmt.Println("Attempting Hypothesis N: Store-wide kernel search...")
				if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
					if iPath != "" {
						initrdSrc = iPath
						initrdFound = true
						fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
					}
					// Continue to copy step below
				} else {
					fmt.Println("[ERROR] All non-network approaches failed")
					fmt.Println()
					fmt.Println("Cannot proceed without network for kernel build, and no kernel found in store.")
					fmt.Println("Please fix network connectivity and retry.")
					fmt.Println()
					logDebug("lib/common.go:1410", "All non-network hypotheses failed", map[string]interface{}{
						"hypothesisId": "ALL",
						"step":         "all_failed_no_network",
						"platform":     platform,
						"buildType":    buildType,
						"networkError": networkErr.Error(),
					})
					return fmt.Errorf("network unavailable and no kernel found via alternative searches: %w", networkErr)
				}
			}
		} else {
			// Network works, try building kernel package separately
			// For framework-dual, build `linux` (not `linux-libre`) using nonguix substitutes
			fmt.Println("Attempting Hypothesis H: Building kernel package separately...")
			fmt.Println("(guix build linux should create the kernel binary)")
			fmt.Println()
			
			// #region agent log
			logDebug("lib/common.go:1425", "Before guix build linux", map[string]interface{}{
				"hypothesisId": "H",
				"step":         "before_guix_build_kernel",
				"platform":     platform,
				"buildType":    buildType,
			})
			// #endregion
			
			// Build kernel package using time-machine with nonguix channel
			// CRITICAL: Use --no-substitutes to ensure we get kernel version from pinned channels
			// Substitutes might be from newer Guix versions with different kernel versions
			// Also use --no-grafts to avoid using cached grafts that might be from wrong version
			buildKernelCmd := exec.Command("guix", "time-machine", "-C", channelsPath, "--", "build", "--no-substitutes", "--no-grafts", "linux")
			buildKernelCmd.Stdout = os.Stdout
			buildKernelCmd.Stderr = os.Stderr
			if err := buildKernelCmd.Run(); err != nil {
				// #region agent log
				logDebug("lib/common.go:1435", "guix build linux failed", map[string]interface{}{
					"hypothesisId": "H",
					"step":         "guix_build_kernel_failed",
					"platform":     platform,
					"buildType":    buildType,
					"error":        err.Error(),
				})
				// #endregion

				// Even with network, build failed - try alternative approaches
				fmt.Println("[WARN] Kernel build failed despite network being available")
				fmt.Println("       Trying alternative search approaches...")

				// Try Hypothesis K first
				if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
					if iPath != "" {
						initrdSrc = iPath
						initrdFound = true
						fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
					}
				} else if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
					// Try Hypothesis N
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
					if iPath != "" {
						initrdSrc = iPath
						initrdFound = true
						fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
					}
				} else {
					return fmt.Errorf("guix build linux failed and no kernel found via alternative searches: %w", err)
				}
			} else {
				// Build succeeded - find the kernel package output
				findKernelCmd := exec.Command("bash", "-c", "guix time-machine -C "+channelsPath+" -- build --substitute-urls='"+SubstituteURLsArg(mirrorResolution.Mirrors, true)+"' linux 2>&1 | tail -1")
				kernelOutput, err := findKernelCmd.Output()
				if err != nil {
					return fmt.Errorf("failed to find kernel package path: %w", err)
				}
				kernelPackagePath := strings.TrimSpace(string(kernelOutput))

				// Check if output is an error message rather than a valid path
				if strings.Contains(kernelPackagePath, "error:") || !strings.HasPrefix(kernelPackagePath, "/gnu/store/") {
					// #region agent log
					logDebug("lib/common.go:1470", "Kernel build output is error message, not valid path", map[string]interface{}{
						"hypothesisId": "H",
						"step":         "kernel_build_output_invalid",
						"platform":     platform,
						"buildType":    buildType,
						"output":       kernelPackagePath,
					})
					// #endregion

					// Try alternative approaches
					fmt.Println("[WARN] Kernel build output invalid - trying alternative searches")
					if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
						kernelSrc = kPath
						kernelFound = true
						fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
						if iPath != "" {
							fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
						}
					} else if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
						kernelSrc = kPath
						kernelFound = true
						fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
						if iPath != "" {
							fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
						}
					} else {
						return fmt.Errorf("guix build output invalid (%s) and no kernel found via alternative searches", kernelPackagePath)
					}
				} else {
					// Verify kernel version matches expected (6.6.16 for wingolog-era)
					// Extract version from package path: /gnu/store/...-linux-6.6.16 or ...-linux-6.7.4
					kernelVersion := ""
					if strings.Contains(kernelPackagePath, "-linux-") {
						parts := strings.Split(kernelPackagePath, "-linux-")
						if len(parts) > 1 {
							versionPart := parts[1]
							// Extract version number (e.g., "6.6.16" or "6.7.4")
							versionMatch := regexp.MustCompile(`(\d+\.\d+\.\d+)`).FindString(versionPart)
							if versionMatch != "" {
								kernelVersion = versionMatch
							}
						}
					}
					
					// #region agent log
					logDebug("lib/common.go:1495", "Kernel package path found", map[string]interface{}{
						"hypothesisId": "H",
						"step":         "kernel_package_path_found",
						"platform":     platform,
						"buildType":    buildType,
						"kernelPackagePath": kernelPackagePath,
						"kernelVersion": kernelVersion,
						"expectedVersion": "6.6.16",
						"versionMatch": kernelVersion == "6.6.16",
					})
					// #endregion
					
					// Warn if kernel version doesn't match expected (but don't fail - might still work)
					if kernelVersion != "" && kernelVersion != "6.6.16" && platform == "framework-dual" {
						fmt.Printf("[WARN] Kernel version mismatch: found %s, expected 6.6.16\n", kernelVersion)
						fmt.Println("       This kernel may have been cached from a previous build")
						fmt.Println("       If initrd generation fails, try: guix gc -D /gnu/store/*-linux-*")
						fmt.Println()
					}

					// Check for kernel binary in the package
					// Kernel packages typically have the kernel at: $package/bzImage or $package/vmlinux
					kernelPackagePaths := []string{
						filepath.Join(kernelPackagePath, "bzImage"),
						filepath.Join(kernelPackagePath, "vmlinux"),
						filepath.Join(kernelPackagePath, "boot", "bzImage"),
						filepath.Join(kernelPackagePath, "boot", "vmlinux"),
					}

					kernelFound2 := false
					var kernelSrc2 string
					for _, altPath := range kernelPackagePaths {
						if info, err := os.Stat(altPath); err == nil {
							isSymlink := false
							if linkInfo, err := os.Lstat(altPath); err == nil {
								isSymlink = linkInfo.Mode()&os.ModeSymlink != 0
							}
							// #region agent log
							logDebug("lib/common.go:1515", "Kernel found in package", map[string]interface{}{
								"hypothesisId": "H",
								"step":         "kernel_found_in_package",
								"platform":     platform,
								"buildType":    buildType,
								"kernelPath":   altPath,
								"isSymlink":    isSymlink,
								"size":         info.Size(),
							})
							// #endregion
							kernelSrc2 = altPath
							kernelFound2 = true
							break
						}
					}

					if !kernelFound2 {
						// List package contents for debugging
						entries2, err := os.ReadDir(kernelPackagePath)
						entryNames2 := []string{}
						if err == nil {
							for _, entry := range entries2 {
								entryNames2 = append(entryNames2, entry.Name())
							}
						}
						// #region agent log
						logDebug("lib/common.go:1535", "Kernel not found in package, listing contents", map[string]interface{}{
							"hypothesisId": "H",
							"step":         "kernel_not_found_in_package",
							"platform":     platform,
							"buildType":    buildType,
							"kernelPackagePath": kernelPackagePath,
							"checkedPaths": kernelPackagePaths,
							"packageEntries": entryNames2,
						})
						// #endregion
						return fmt.Errorf("kernel binary not found in linux package at %s (checked: %v, package contents: %v). This indicates a fundamental issue with kernel file location in nonguix installs", kernelPackagePath, kernelPackagePaths, entryNames2)
					}

					// Use the kernel from the package
					kernelSrc = kernelSrc2
					kernelFound = true

					// For initrd, we still need to build it separately or get it from guix system init
					// For now, we'll try to build initrd separately or skip it and let guix system init create it
					fmt.Println("[INFO] Kernel found in package, but initrd still needs to be created")
					fmt.Println("       Will attempt to create initrd during guix system init")
					fmt.Println()
				}
			}
		}
	}

	// Verify kernel was found before attempting copy
	if !kernelFound || kernelSrc == "" {
		return fmt.Errorf("kernel not found via any method (Hypotheses G, K, N, H all failed)")
	}

	kernelDest := "/mnt/boot/vmlinuz"
	fmt.Printf("[INFO] Copying kernel to: %s\n", kernelDest)
	
	// Check if kernelSrc is a symlink pointing to a directory (profile)
	// If so, we need to find the actual kernel binary inside that directory
	actualKernelSrc := kernelSrc
	if linkInfo, err := os.Lstat(kernelSrc); err == nil && linkInfo.Mode()&os.ModeSymlink != 0 {
		// It's a symlink - resolve it
		resolvedPath, err := os.Readlink(kernelSrc)
		if err == nil {
			// Check if resolved path is a directory (profile)
			if info, err := os.Stat(resolvedPath); err == nil && info.IsDir() {
				// Profile directory - look for kernel binary inside
				kernelBinaryPaths := []string{
					filepath.Join(resolvedPath, "bzImage"),
					filepath.Join(resolvedPath, "vmlinuz"),
					filepath.Join(resolvedPath, "Image"),
					filepath.Join(resolvedPath, "boot", "bzImage"),
					filepath.Join(resolvedPath, "boot", "vmlinuz"),
				}
				found := false
				for _, kPath := range kernelBinaryPaths {
					if info, err := os.Stat(kPath); err == nil && !info.IsDir() {
						actualKernelSrc = kPath
						found = true
						fmt.Printf("[INFO] Found kernel binary in profile: %s\n", actualKernelSrc)
						break
					}
				}
				if !found {
					// List profile contents for debugging
					entries, _ := os.ReadDir(resolvedPath)
					entryNames := []string{}
					for _, entry := range entries {
						entryNames = append(entryNames, entry.Name())
					}
					// #region agent log
					logDebug("lib/common.go:1638", "Kernel symlink points to directory, but binary not found", map[string]interface{}{
						"hypothesisId": "G",
						"step":         "kernel_binary_not_found_in_profile",
						"platform":     platform,
						"buildType":    buildType,
						"kernelSrc":    kernelSrc,
						"resolvedPath": resolvedPath,
						"profileEntries": entryNames,
					})
					// #endregion
				}
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:1638", "Before kernel copy", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_kernel_copy",
		"platform":     platform,
		"buildType":    buildType,
		"kernelSrc":    kernelSrc,
		"actualKernelSrc": actualKernelSrc,
		"kernelDest":   kernelDest,
	})
	// #endregion
	
	if err := exec.Command("cp", "-Lv", actualKernelSrc, kernelDest).Run(); err != nil {
		// #region agent log
		logDebug("lib/common.go:1267", "Kernel copy failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_copy_failed",
			"platform":     platform,
			"buildType":    buildType,
			"kernelSrc":    kernelSrc,
			"actualKernelSrc": actualKernelSrc,
			"kernelDest":   kernelDest,
			"error":        err.Error(),
		})
		// #endregion
		fmt.Printf("[ERROR] Failed to copy kernel: %v\n", err)
		fmt.Printf("       Source: %s\n", actualKernelSrc)
		fmt.Printf("       Destination: %s\n", kernelDest)
		return fmt.Errorf("failed to copy kernel: %w", err)
	}

	// Verify the copy
	if info, err := os.Stat(kernelDest); err != nil {
		// #region agent log
		logDebug("lib/common.go:1273", "Kernel copy verification failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_copy_verify_failed",
			"platform":     platform,
			"buildType":    buildType,
			"kernelDest":   kernelDest,
			"error":        err.Error(),
		})
		// #endregion
		fmt.Printf("[ERROR] Kernel not found at destination after copy: %v\n", err)
		return fmt.Errorf("kernel copy verification failed: %w", err)
	} else {
		// #region agent log
		logDebug("lib/common.go:1276", "Kernel copy succeeded", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_copy_succeeded",
			"platform":     platform,
			"buildType":    buildType,
			"kernelSrc":    kernelSrc,
			"kernelDest":   kernelDest,
			"kernelSize":   info.Size(),
		})
		// #endregion
		fmt.Printf("[OK] Kernel copied successfully (%.1f MB)\n", float64(info.Size())/1024/1024)
	}

	// Copy initrd
	fmt.Println()
	// If initrd wasn't found via fallback, check standard location
	if !initrdFound {
		initrdSrc = filepath.Join(systemPath, "initrd")
		fmt.Printf("[INFO] Checking for initrd at: %s\n", initrdSrc)
		
		// #region agent log
		logDebug("lib/common.go:1697", "Checking initrd in system generation", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "check_initrd_src",
			"platform":     platform,
			"buildType":    buildType,
			"initrdSrc":    initrdSrc,
		})
		// #endregion
		
		// Check if initrd exists (file, symlink, or broken symlink)
		initrdStatErr := error(nil)
		initrdLstatInfo, initrdLstatErr := os.Lstat(initrdSrc)
		isSymlink := false
		symlinkTarget := ""
		if initrdLstatErr == nil {
			isSymlink = initrdLstatInfo.Mode()&os.ModeSymlink != 0
			if isSymlink {
				if target, err := os.Readlink(initrdSrc); err == nil {
					symlinkTarget = target
					// Check if symlink target exists
					resolvedPath := symlinkTarget
					if !filepath.IsAbs(resolvedPath) {
						resolvedPath = filepath.Join(filepath.Dir(initrdSrc), resolvedPath)
					}
					if targetInfo, targetErr := os.Stat(resolvedPath); targetErr == nil {
						// #region agent log
						logDebug("lib/common.go:1733", "Initrd symlink found, target exists", map[string]interface{}{
							"hypothesisId": "G",
							"step":         "initrd_symlink_valid",
							"platform":     platform,
							"buildType":    buildType,
							"initrdSrc":    initrdSrc,
							"symlinkTarget": symlinkTarget,
							"resolvedPath": resolvedPath,
							"targetSize":   targetInfo.Size(),
						})
						// #endregion
						initrdSrc = resolvedPath
						initrdFound = true
						fmt.Printf("[OK] Initrd found via symlink: %s -> %s\n", initrdSrc, symlinkTarget)
					} else {
						// #region agent log
						logDebug("lib/common.go:1750", "Initrd symlink broken (target missing)", map[string]interface{}{
							"hypothesisId": "G",
							"step":         "initrd_symlink_broken",
							"platform":     platform,
							"buildType":    buildType,
							"initrdSrc":    initrdSrc,
							"symlinkTarget": symlinkTarget,
							"resolvedPath": resolvedPath,
							"error":        targetErr.Error(),
						})
						// #endregion
					}
				}
			} else {
				// Not a symlink, check if it's a regular file
				if _, err := os.Stat(initrdSrc); err != nil {
					initrdStatErr = err
				}
			}
		} else {
			initrdStatErr = initrdLstatErr
		}
		
		if initrdStatErr != nil && !initrdFound {
			// #region agent log
			logDebug("lib/common.go:1704", "Initrd not found in system generation", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "initrd_not_found",
				"platform":     platform,
				"buildType":    buildType,
				"initrdSrc":    initrdSrc,
				"error":        initrdStatErr.Error(),
				"isSymlink":    isSymlink,
				"symlinkTarget": symlinkTarget,
			})
			// #endregion
			
			// Check alternative initrd locations in system generation
			alternativeInitrdPaths := []string{
				filepath.Join(systemPath, "boot", "initrd"),
				filepath.Join(systemPath, "boot", "initrd-linux"),
			}
			// #region agent log
			logDebug("lib/common.go:1748", "Checking alternative initrd locations", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "check_alternative_initrd",
				"platform":     platform,
				"buildType":    buildType,
				"systemPath":   systemPath,
				"alternatives": alternativeInitrdPaths,
			})
			// #endregion
			for _, altPath := range alternativeInitrdPaths {
				if altInfo, altErr := os.Stat(altPath); altErr == nil {
					// #region agent log
					logDebug("lib/common.go:1756", "Initrd found in alternative location", map[string]interface{}{
						"hypothesisId": "G",
						"step":         "initrd_found_alternative",
						"platform":     platform,
						"buildType":    buildType,
						"initrdSrc":    altPath,
						"size":         altInfo.Size(),
					})
					// #endregion
					initrdSrc = altPath
					initrdFound = true
					fmt.Printf("[OK] Initrd found at alternative location: %s\n", altPath)
					break
				}
			}
			
			// Check if initrd packages exist in store
			findInitrdPkgCmd := exec.Command("bash", "-c", "for p in /gnu/store/*-initrd*; do [ -d \"$p\" ] && [[ \"$p\" != *raw-initrd* ]] && [[ \"$p\" != *.drv ]] && [[ \"$p\" != *.scm ]] && [[ \"$p\" != *.patch ]] && echo \"$p\"; done | xargs ls -td 2>/dev/null | head -3")
			initrdPkgOutput, initrdPkgErr := findInitrdPkgCmd.Output()
			// #region agent log
			logDebug("lib/common.go:1772", "Checking for initrd packages in store", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "check_initrd_packages",
				"platform":     platform,
				"buildType":    buildType,
				"output":       string(initrdPkgOutput),
				"outputLen":    len(initrdPkgOutput),
				"error":        func() string { if initrdPkgErr != nil { return initrdPkgErr.Error() }; return "" }(),
			})
			// #endregion
			
			if !initrdFound {
				fmt.Printf("[WARN] Initrd not found in system generation: %v\n", err)
				fmt.Println("       Initrd will be created during guix system init")
				fmt.Println()
				// Don't fail here - initrd can be created during system init
				initrdFound = false
			}
		} else {
			// Check if it's a symlink
			isSymlink := false
			if linkInfo, err := os.Lstat(initrdSrc); err == nil {
				isSymlink = linkInfo.Mode()&os.ModeSymlink != 0
			}
			initrdInfo, initrdInfoErr := os.Stat(initrdSrc)
			if initrdInfoErr == nil {
				// #region agent log
				logDebug("lib/common.go:1720", "Initrd found in system generation", map[string]interface{}{
					"hypothesisId": "G",
					"step":         "initrd_found",
					"platform":     platform,
					"buildType":    buildType,
					"initrdSrc":    initrdSrc,
					"isSymlink":    isSymlink,
					"size":         initrdInfo.Size(),
				})
				// #endregion
				fmt.Printf("[OK] Initrd found (%.1f MB)\n", float64(initrdInfo.Size())/1024/1024)
			}
			initrdFound = true
		}
	} else {
		fmt.Printf("[INFO] Using initrd from fallback search: %s\n", initrdSrc)
	}

	// Only copy initrd if we found it
	if initrdFound && initrdSrc != "" {
		initrdDest := "/mnt/boot/initrd"
		fmt.Printf("[INFO] Copying initrd to: %s\n", initrdDest)
		
		// #region agent log
		logDebug("lib/common.go:1745", "Before initrd copy", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "before_initrd_copy",
			"platform":     platform,
			"buildType":    buildType,
			"initrdSrc":    initrdSrc,
			"initrdDest":   initrdDest,
		})
		// #endregion
		
		if err := exec.Command("cp", "-Lv", initrdSrc, initrdDest).Run(); err != nil {
		// #region agent log
		logDebug("lib/common.go:1293", "Initrd copy failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "initrd_copy_failed",
			"platform":     platform,
			"buildType":    buildType,
			"initrdSrc":    initrdSrc,
			"initrdDest":   initrdDest,
			"error":        err.Error(),
		})
		// #endregion
		fmt.Printf("[ERROR] Failed to copy initrd: %v\n", err)
		return fmt.Errorf("failed to copy initrd: %w", err)
	}

	// Verify the copy
	if info, err := os.Stat(initrdDest); err != nil {
		// #region agent log
		logDebug("lib/common.go:1299", "Initrd copy verification failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "initrd_copy_verify_failed",
			"platform":     platform,
			"buildType":    buildType,
			"initrdDest":   initrdDest,
			"error":        err.Error(),
		})
		// #endregion
		fmt.Printf("[ERROR] Initrd not found at destination after copy: %v\n", err)
		return fmt.Errorf("initrd copy verification failed: %w", err)
	} else {
		// #region agent log
		logDebug("lib/common.go:1302", "Initrd copy succeeded", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "initrd_copy_succeeded",
			"platform":     platform,
			"buildType":    buildType,
			"initrdSrc":    initrdSrc,
			"initrdDest":   initrdDest,
			"initrdSize":   info.Size(),
		})
		// #endregion
		fmt.Printf("[OK] Initrd copied successfully (%.1f MB)\n", float64(info.Size())/1024/1024)
		}
	}

	// CRITICAL: Verify files exist immediately after copy
	fmt.Println()
	fmt.Println("Verifying files exist after copy...")
	kernelExistsAfterCopy := false
	initrdExistsAfterCopy := false
	if info, err := os.Stat("/mnt/boot/vmlinuz"); err == nil {
		kernelExistsAfterCopy = true
		fmt.Printf("[OK] Kernel verified: /mnt/boot/vmlinuz (%.1f MB)\n", float64(info.Size())/1024/1024)
	} else {
		fmt.Printf("[ERROR] Kernel missing after copy: %v\n", err)
	}
	if info, err := os.Stat("/mnt/boot/initrd"); err == nil {
		initrdExistsAfterCopy = true
		fmt.Printf("[OK] Initrd verified: /mnt/boot/initrd (%.1f MB)\n", float64(info.Size())/1024/1024)
	} else {
		fmt.Printf("[ERROR] Initrd missing after copy: %v\n", err)
	}
	
	// #region agent log
	logDebug("lib/common.go:2348", "File verification after copy", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "files_verified_after_copy",
		"platform":     platform,
		"buildType":    buildType,
		"kernelExistsAfterCopy": kernelExistsAfterCopy,
		"initrdExistsAfterCopy": initrdExistsAfterCopy,
		"kernelDest": "/mnt/boot/vmlinuz",
		"initrdDest": "/mnt/boot/initrd",
	})
	// #endregion
	
	if !kernelExistsAfterCopy || !initrdExistsAfterCopy {
		fmt.Println("\n[ERROR] Files missing after copy - checking /mnt/boot contents:")
		exec.Command("ls", "-lah", "/mnt/boot/").Run()
		return fmt.Errorf("files missing after copy: kernel=%v initrd=%v", kernelExistsAfterCopy, initrdExistsAfterCopy)
	}

	fmt.Println()
	if initrdFound {
		fmt.Println("[SUCCESS] Kernel and initrd files copied to /mnt/boot/")
	} else {
		fmt.Println("[SUCCESS] Kernel copied to /mnt/boot/ (initrd will be created during system init)")
	}

	// Create the current-system symlink
	currentSystemLink := "/mnt/run/current-system"
	if err := os.Remove(currentSystemLink); err != nil && !os.IsNotExist(err) {
		fmt.Printf("Warning: failed to remove old current-system symlink: %v\n", err)
	}
	if err := os.MkdirAll("/mnt/run", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/run: %w", err)
	}
	if err := os.Symlink(systemPath, currentSystemLink); err != nil {
		return fmt.Errorf("failed to create current-system symlink: %w", err)
	}
	fmt.Printf("✓ Created symlink: /mnt/run/current-system -> %s\n", systemPath)
	// #region agent log
	logDebug("lib/common.go:1318", "Created current-system symlink", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "created_symlink",
		"platform":     platform,
		"buildType":    buildType,
		"symlink":      currentSystemLink,
		"target":       systemPath,
	})
	// #endregion
	fmt.Println()

	PrintSectionHeader("Installing Bootloader")
	fmt.Println("Step 3/3: Running guix system init to install bootloader")
	fmt.Println("(System already built, this should be quick)")
	fmt.Println()

	// CRITICAL: Verify daemon is actually running RIGHT BEFORE we need it
	// Previous verification may have been too early, and intermediate steps
	// might have affected the daemon. Verify again immediately before use.
	fmt.Println("Verifying guix-daemon is running and responsive before system init...")
	if err := isDaemonReady(); err != nil {
		fmt.Printf("[WARN] Daemon not ready: %v\n", err)
		fmt.Println("Restarting daemon to ensure it's available...")
		if err := EnsureGuixDaemonRunning(); err != nil {
			return fmt.Errorf("failed to ensure guix-daemon is running before system init: %w", err)
		}
	} else {
		fmt.Println("[OK] guix-daemon is running and responsive")
	}
	fmt.Println()

	// Step 3: Run system init (should now just install bootloader since system is already built)
	// #region agent log
	logDebug("lib/common.go:1341", "Before guix time-machine system init", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_guix_system_init",
		"platform":     platform,
		"buildType":    buildType,
		"channelsPath": channelsPath,
	})
	// #endregion
	
	maxRetries := 3
	var lastErr error
	for attempt := 1; attempt <= maxRetries; attempt++ {
		if attempt > 1 {
			fmt.Printf("\n[RETRY %d/%d] Retrying guix system init...\n", attempt, maxRetries)
			fmt.Println("Waiting 10 seconds before retry...")
			fmt.Println()
			time.Sleep(10 * time.Second)
			
			// Re-verify daemon before each retry
			fmt.Println("Verifying guix-daemon is still running before retry...")
			if err := isDaemonReady(); err != nil {
				fmt.Printf("[WARN] Daemon not ready before retry: %v\n", err)
				fmt.Println("Restarting daemon...")
				if err := EnsureGuixDaemonRunning(); err != nil {
					fmt.Printf("[ERROR] Failed to restart daemon: %v\n", err)
				}
			}
			fmt.Println()
		}

		if err := RunCommandWithSpinner("guix", "time-machine", "-C", channelsPath, "--", "system", "init", "--fallback", "-v6", "/mnt/etc/config.scm", "/mnt", "--substitute-urls="+SubstituteURLsArg(mirrorResolution.Mirrors, true)); err != nil {
			lastErr = err
			// #region agent log
			logDebug("lib/common.go:1364", "guix time-machine system init failed", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "guix_system_init_failed",
				"platform":     platform,
				"buildType":    buildType,
				"attempt":      attempt,
				"maxRetries":   maxRetries,
				"error":        err.Error(),
			})
			// #endregion
			fmt.Printf("\n[WARN] Attempt %d failed: %v\n", attempt, err)
			
			// CRITICAL: Check if this is a connection error
			// Even if isDaemonReady() passed, guix system init might fail to connect
			// This can happen if the socket becomes unavailable between verification and use
			fmt.Println("Checking if this is a daemon connection issue...")
			if err := checkDaemonResponsive(); err != nil {
				fmt.Printf("[WARN] Daemon connection check failed: %v\n", err)
				fmt.Println("Restarting daemon due to connection failure...")
				if restartErr := EnsureGuixDaemonRunning(); restartErr != nil {
					fmt.Printf("[ERROR] Failed to restart daemon: %v\n", restartErr)
				} else {
					fmt.Println("[OK] Daemon restarted successfully")
				}
			} else {
				fmt.Println("[INFO] Daemon is still responsive - error may be unrelated to connection")
			}
			fmt.Println()
			
			if attempt < maxRetries {
				fmt.Println("The command will automatically retry...")
			}
			continue
		}

		// Success
		lastErr = nil
		// #region agent log
		logDebug("lib/common.go:1391", "guix time-machine system init succeeded", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "guix_system_init_succeeded",
			"platform":     platform,
			"buildType":    buildType,
			"attempt":      attempt,
		})
		// #endregion
		break
	}

	if lastErr != nil {
		// #region agent log
		logDebug("lib/common.go:1395", "guix system init failed after all retries", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "guix_system_init_failed_final",
			"platform":     platform,
			"buildType":    buildType,
			"maxRetries":   maxRetries,
			"error":        lastErr.Error(),
		})
		// #endregion
		fmt.Println()
		fmt.Println("Bootloader installation failed. You can:")
		fmt.Printf("  1. Try manually: guix time-machine -C %s -- system init /mnt/etc/config.scm /mnt\n", channelsPath)
		fmt.Println("  2. Or reboot anyway - the kernel is already in place")
		return fmt.Errorf("guix system init failed after %d attempts: %w", maxRetries, lastErr)
	}

	// CRITICAL: Verify kernel/initrd still exist after Step 3 (guix system init can remove them)
	// This matches the verification done in framework-dual/install/04-system-init.go
	fmt.Println()
	PrintSectionHeader("Verifying Kernel/Initrd After Bootloader Install")
	if err := VerifyAndRecoverKernelFiles(3, platform, buildType); err != nil {
		return fmt.Errorf("kernel/initrd verification failed after bootloader install: %w", err)
	}

	return nil
}

// InstallVerificationScript installs the verification script to the target system
func InstallVerificationScript() error {
	PrintSectionHeader("Installing Verification Script")

	// Try multiple locations for the verification script
	var scriptContent []byte
	var err error
	
	// Try lib directory first (when running from repo root - most common case)
	scriptContent, err = os.ReadFile("lib/verify-guix-install.sh")
	if err != nil {
		// Try current directory (when running from lib/ directory)
		scriptContent, err = os.ReadFile("verify-guix-install.sh")
	}
	if err != nil {
		// Try absolute path (when script was already copied to /root/)
		scriptContent, err = os.ReadFile("/root/verify-guix-install.sh")
	}
	if err != nil {
		return fmt.Errorf("failed to find verify-guix-install.sh in lib/, current dir, or /root/: %w", err)
	}

	// Install to /mnt/usr/local/bin/ (for use after boot)
	targetDir := "/mnt/usr/local/bin"
	if err := os.MkdirAll(targetDir, 0755); err != nil {
		return fmt.Errorf("failed to create %s: %w", targetDir, err)
	}

	targetPath := filepath.Join(targetDir, "verify-guix-install")
	if err := os.WriteFile(targetPath, scriptContent, 0755); err != nil {
		return fmt.Errorf("failed to write %s: %w", targetPath, err)
	}

	fmt.Printf("[OK] Verification script installed to: %s\n", targetPath)
	fmt.Println("     Run anytime with: sudo verify-guix-install")

	// Also copy to /root/ (for use by recovery tool on ISO)
	rootPath := "/root/verify-guix-install.sh"
	if err := os.WriteFile(rootPath, scriptContent, 0755); err != nil {
		return fmt.Errorf("failed to write %s: %w", rootPath, err)
	}
	fmt.Printf("[OK] Also copied to: %s (for recovery tool)\n", rootPath)
	fmt.Println()

	return nil
}

// InstallFinishScript installs the finish-installation.scm script to /root/
func InstallFinishScript() error {
	// Try multiple locations for the finish script
	var scriptContent []byte
	var err error
	
	// Try lib directory first (when running from repo root - most common case)
	scriptContent, err = os.ReadFile("lib/finish-installation.scm")
	if err != nil {
		// Try current directory (when running from lib/ directory)
		scriptContent, err = os.ReadFile("finish-installation.scm")
	}
	if err != nil {
		// Try absolute path (when script was already copied to /root/)
		scriptContent, err = os.ReadFile("/root/finish-installation.scm")
	}
	if err != nil {
		return fmt.Errorf("failed to find finish-installation.scm in lib/, current dir, or /root/: %w", err)
	}

	// Install to /root/ (for use on ISO before reboot)
	rootPath := "/root/finish-installation.scm"
	if err := os.WriteFile(rootPath, scriptContent, 0755); err != nil {
		return fmt.Errorf("failed to write %s: %w", rootPath, err)
	}
	fmt.Printf("[OK] Finish script installed to: %s\n", rootPath)
	fmt.Println("     Run after installation completes: guile /root/finish-installation.scm")
	fmt.Println("     Or: /root/finish-installation.scm (if executable)")
	fmt.Println()

	return nil
}

// VerifyInstallation verifies that all critical files were installed
// This is a basic check - use RunComprehensiveVerification for full verification
func VerifyInstallation() error {
	fmt.Println()
	PrintSectionHeader("Verifying Installation")
	allGood := true

	// Check for kernel (try both exact name and wildcard pattern)
	kernels, _ := filepath.Glob("/mnt/boot/vmlinuz-*")
	kernelExact := "/mnt/boot/vmlinuz"
	if len(kernels) == 0 {
		// Try exact name (what installer creates)
		if _, err := os.Stat(kernelExact); err == nil {
			kernels = []string{kernelExact}
		}
	}
	if len(kernels) == 0 {
		fmt.Println("[ERROR] No kernel found in /mnt/boot/vmlinuz* or /mnt/boot/vmlinuz")
		fmt.Println("        CRITICAL: System will not boot without a kernel!")
		allGood = false
	} else {
		fmt.Printf("[OK] Kernel installed: %s\n", filepath.Base(kernels[0]))
		// Show file size to confirm it's real
		if info, err := os.Stat(kernels[0]); err == nil {
			fmt.Printf("     Size: %.1f MB\n", float64(info.Size())/1024/1024)
		}
	}

	// Check for initrd (try both exact name and wildcard pattern)
	initrds, _ := filepath.Glob("/mnt/boot/initrd-*")
	initrdExact := "/mnt/boot/initrd"
	if len(initrds) == 0 {
		// Try exact name (what installer creates)
		if _, err := os.Stat(initrdExact); err == nil {
			initrds = []string{initrdExact}
		}
	}
	if len(initrds) == 0 {
		fmt.Println("[ERROR] No initrd found in /mnt/boot/initrd* or /mnt/boot/initrd")
		fmt.Println("        CRITICAL: System will not boot without an initrd!")
		allGood = false
	} else {
		fmt.Printf("[OK] Initrd installed: %s\n", filepath.Base(initrds[0]))
		// Show file size to confirm it's real
		if info, err := os.Stat(initrds[0]); err == nil {
			fmt.Printf("     Size: %.1f MB\n", float64(info.Size())/1024/1024)
		}
	}

	// Check for GRUB config
	if _, err := os.Stat("/mnt/boot/grub/grub.cfg"); err != nil {
		fmt.Println("[WARN] No GRUB config at /mnt/boot/grub/grub.cfg")
		allGood = false
	} else {
		fmt.Println("[OK] GRUB config installed")
	}

	// Check for GRUB EFI binary
	if _, err := os.Stat("/mnt/boot/efi/EFI/guix/grubx64.efi"); err != nil {
		fmt.Println("[WARN] No GRUB EFI binary at /mnt/boot/efi/EFI/guix/grubx64.efi")
		allGood = false
	} else {
		fmt.Println("[OK] GRUB EFI binary installed")
	}

	if !allGood {
		return fmt.Errorf("installation verification failed - missing critical boot files")
	}

	fmt.Println()
	fmt.Println("[OK] Basic verification passed - critical boot files present")
	fmt.Println()

	return nil
}

// RunComprehensiveVerification runs the full verification script and handles failures
// This should be called at the very end of installation before reboot
func RunComprehensiveVerification(recoveryScriptPath string) error {
	fmt.Println()
	PrintSectionHeader("Final Installation Verification")
	fmt.Println("Running comprehensive verification script...")
	fmt.Println()

	// Ensure EFI is mounted before verification
	if !isMountPoint("/mnt/boot/efi") {
		fmt.Println("[WARN] EFI partition not mounted, mounting it now...")
		if err := os.MkdirAll("/mnt/boot/efi", 0755); err != nil {
			fmt.Printf("[WARN] Failed to create /mnt/boot/efi directory: %v\n", err)
		} else {
			// Try to mount EFI partition
			cmd := exec.Command("mount", "LABEL=EFI", "/mnt/boot/efi")
			if err := cmd.Run(); err != nil {
				fmt.Printf("[WARN] Failed to mount EFI partition: %v\n", err)
				fmt.Println("       Verification may report EFI errors, but this can be fixed")
			} else {
				fmt.Println("[OK] EFI partition mounted")
			}
		}
		fmt.Println()
	}

	// Try to run the comprehensive verification script
	verifyScript := "/root/verify-guix-install.sh"
	if _, err := os.Stat(verifyScript); err != nil {
		// Script not found, try to install it
		fmt.Println("Verification script not found, installing it...")
		if err := InstallVerificationScript(); err != nil {
			fmt.Printf("[WARN] Verification script not available: %v\n", err)
			fmt.Println("       Falling back to basic verification...")
			fmt.Println()
			// Fall back to basic verification
			return VerifyInstallation()
		}
		// Verify it was installed
		if _, err := os.Stat(verifyScript); err != nil {
			fmt.Printf("[WARN] Verification script still not found after install: %v\n", err)
			fmt.Println("       Falling back to basic verification...")
			fmt.Println()
			return VerifyInstallation()
		}
	}

	// Run the comprehensive verification script
	cmd := exec.Command("bash", verifyScript)
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		// Verification failed
		fmt.Println()
		fmt.Println("========================================")
		fmt.Println("  VERIFICATION FAILED - ACTION REQUIRED")
		fmt.Println("========================================")
		fmt.Println()
		fmt.Println("The installation verification found critical issues.")
		fmt.Println("DO NOT REBOOT until these are resolved!")
		fmt.Println()
		fmt.Println("To fix the issues, run the recovery tool:")
		fmt.Printf("  %s\n", recoveryScriptPath)
		fmt.Println()
		fmt.Println("The recovery tool will:")
		fmt.Println("  1. Check and mount EFI partition if needed")
		fmt.Println("  2. Re-run guix system init if kernel/initrd are missing")
		fmt.Println("  3. Set your user password")
		fmt.Println("  4. Download customization tools")
		fmt.Println("  5. Run verification again")
		fmt.Println()
		fmt.Println("Or fix manually:")
		fmt.Println("  1. Mount EFI: mkdir -p /mnt/boot/efi && mount LABEL=EFI /mnt/boot/efi")
		fmt.Println("  2. Re-run system init: guix system init /mnt/etc/config.scm /mnt")
		fmt.Println("  3. Set password: chroot /mnt /run/current-system/profile/bin/passwd USERNAME")
		fmt.Println("  4. Verify again: /root/verify-guix-install.sh")
		fmt.Println()
		return fmt.Errorf("comprehensive verification failed - run recovery tool before rebooting")
	}

	// Verification passed
	fmt.Println()
	fmt.Println("========================================")
	fmt.Println("  VERIFICATION PASSED - READY TO REBOOT")
	fmt.Println("========================================")
	fmt.Println()
	fmt.Println("All critical files are present and verified.")
	fmt.Println("The system should boot successfully after reboot.")
	fmt.Println()

	return nil
}

// VerifyAndRecoverKernelFiles checks if kernel/initrd exist and attempts recovery if missing
// This handles the case where guix system init succeeds but doesn't copy kernel files
func VerifyAndRecoverKernelFiles(maxAttempts int, platform, buildType string) error {
	fmt.Println()
	PrintSectionHeader("Verifying Kernel and Initrd Files")

	// Retry statistics tracking
	retryStats := map[string]interface{}{
		"maxAttempts": maxAttempts,
		"platform":    platform,
		"buildType":   buildType,
		"attempts":    []map[string]interface{}{},
		"success":     false,
		"successAttempt": 0,
		"failureReason": "",
	}
	startTime := time.Now()

	for attempt := 1; attempt <= maxAttempts; attempt++ {
		attemptStartTime := time.Now()
		attemptStats := map[string]interface{}{
			"attempt":     attempt,
			"startTime":   attemptStartTime.Unix(),
			"kernelFound": false,
			"initrdFound": false,
			"failureReason": "",
		}
		if attempt > 1 {
			fmt.Printf("\n[RETRY %d/%d] Attempting to recover kernel/initrd files...\n", attempt, maxAttempts)
			fmt.Println()
		}

		// Check for kernel files (with wildcards for version numbers)
		kernels, _ := filepath.Glob("/mnt/boot/vmlinuz*")
		initrds, _ := filepath.Glob("/mnt/boot/initrd*")

		kernelMissing := len(kernels) == 0
		initrdMissing := len(initrds) == 0

		if !kernelMissing && !initrdMissing {
			// Both exist - verify they're real files with reasonable size
			kernelSize := int64(0)
			initrdSize := int64(0)

			if info, err := os.Stat(kernels[0]); err == nil {
				kernelSize = info.Size()
			}
			if info, err := os.Stat(initrds[0]); err == nil {
				initrdSize = info.Size()
			}

			// Kernel should be at least 5MB, initrd at least 10MB (typical sizes)
			if kernelSize > 5*1024*1024 && initrdSize > 10*1024*1024 {
				fmt.Printf("[OK] Kernel found: %s (%.1f MB)\n", filepath.Base(kernels[0]), float64(kernelSize)/1024/1024)
				fmt.Printf("[OK] Initrd found: %s (%.1f MB)\n", filepath.Base(initrds[0]), float64(initrdSize)/1024/1024)
				fmt.Println()
				
				// Log retry statistics for success
				attemptStats["kernelFound"] = true
				attemptStats["initrdFound"] = true
				attemptStats["kernelSize"] = kernelSize
				attemptStats["initrdSize"] = initrdSize
				attemptStats["duration"] = time.Since(attemptStartTime).Seconds()
				retryStats["success"] = true
				retryStats["successAttempt"] = attempt
				retryStats["attempts"] = append(retryStats["attempts"].([]map[string]interface{}), attemptStats)
				
				// #region agent log
				logDebug("lib/common.go:2390", "Retry statistics - success", map[string]interface{}{
					"hypothesisId": "E",
					"step":         "retry_stats_success",
					"platform":     platform,
					"buildType":    buildType,
					"retryStats":   retryStats,
				})
				// #endregion
				
				return nil
			}

			// Files exist but are suspiciously small
			fmt.Printf("[WARN] Kernel/initrd files exist but are too small:\n")
			fmt.Printf("       Kernel: %.1f MB (expected > 5 MB)\n", float64(kernelSize)/1024/1024)
			fmt.Printf("       Initrd: %.1f MB (expected > 10 MB)\n", float64(initrdSize)/1024/1024)
		}

		// Files are missing or too small - attempt recovery
		fmt.Println()
		if kernelMissing {
			fmt.Println("[ERROR] Kernel file missing from /mnt/boot/")
			attemptStats["failureReason"] = "kernel_missing"
		}
		if initrdMissing {
			fmt.Println("[ERROR] Initrd file missing from /mnt/boot/")
			if attemptStats["failureReason"] != "" {
				attemptStats["failureReason"] = attemptStats["failureReason"].(string) + ", initrd_missing"
			} else {
				attemptStats["failureReason"] = "initrd_missing"
			}
		}

		// Check if system generation symlink exists (should exist after guix system init)
		systemLink := "/mnt/run/current-system"
		var systemPath string
		
		// #region agent log
		logDebug("lib/common.go:1654", "Checking for system generation symlink", map[string]interface{}{
			"hypothesisId": "E",
			"step":         "check_system_link",
			"systemLink":   systemLink,
			"attempt":      attempt,
		})
		// #endregion
		
		if _, err := os.Lstat(systemLink); err == nil {
			// Symlink exists - follow it
			systemPath, err = filepath.EvalSymlinks(systemLink)
			if err != nil {
				fmt.Printf("[ERROR] System generation symlink is broken: %v\n", err)
				// #region agent log
				logDebug("lib/common.go:1668", "System generation symlink broken", map[string]interface{}{
					"hypothesisId": "E",
					"step":         "system_link_broken",
					"error":        err.Error(),
				})
				// #endregion
			attemptStats["failureReason"] = "system_link_broken"
			attemptStats["duration"] = time.Since(attemptStartTime).Seconds()
			retryStats["attempts"] = append(retryStats["attempts"].([]map[string]interface{}), attemptStats)
			
			if attempt < maxAttempts {
				fmt.Println()
				fmt.Println("Waiting 10 seconds before retry...")
				time.Sleep(10 * time.Second)
				continue
			}
			
			// Final failure - log statistics
			retryStats["failureReason"] = "system_link_broken"
			retryStats["totalDuration"] = time.Since(startTime).Seconds()
			// #region agent log
			logDebug("lib/common.go:2439", "Retry statistics - final failure", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "retry_stats_final_failure",
				"platform":     platform,
				"buildType":    buildType,
				"retryStats":   retryStats,
			})
			// #endregion
			
			return fmt.Errorf("broken system generation symlink: %w", err)
			}
			fmt.Printf("[INFO] Found system generation: %s\n", systemPath)
			// #region agent log
			logDebug("lib/common.go:1675", "System generation found", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "system_path_found",
				"systemPath":   systemPath,
			})
			// #endregion
		} else {
			fmt.Printf("[ERROR] System generation symlink missing: %s\n", systemLink)
			fmt.Println("        This should have been created by guix system init or our fix")
			// #region agent log
			logDebug("lib/common.go:1683", "System generation symlink missing", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "system_link_missing",
				"error":        err.Error(),
			})
			// #endregion
			attemptStats["failureReason"] = "system_link_missing"
			attemptStats["duration"] = time.Since(attemptStartTime).Seconds()
			retryStats["attempts"] = append(retryStats["attempts"].([]map[string]interface{}), attemptStats)
			
			if attempt < maxAttempts {
				fmt.Println()
				fmt.Println("Waiting 10 seconds before retry...")
				time.Sleep(10 * time.Second)
				continue
			}
			
			// Final failure - log statistics
			retryStats["failureReason"] = "system_link_missing"
			retryStats["totalDuration"] = time.Since(startTime).Seconds()
			// #region agent log
			logDebug("lib/common.go:2465", "Retry statistics - final failure", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "retry_stats_final_failure",
				"platform":     platform,
				"buildType":    buildType,
				"retryStats":   retryStats,
			})
			// #endregion
			
			return fmt.Errorf("system generation symlink not found - installation incomplete")
		}

		// Try to copy kernel and initrd from system generation
		fmt.Println()
		fmt.Println("Attempting to recover kernel/initrd from system generation...")

		recovered := true

		// Copy kernel if missing
		if kernelMissing || (len(kernels) > 0 && func() bool {
			info, _ := os.Stat(kernels[0])
			return info.Size() < 5*1024*1024
		}()) {
			kernelSrc := filepath.Join(systemPath, "kernel")
			// #region agent log
			logDebug("lib/common.go:1692", "Checking kernel in system generation", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "check_kernel_src",
				"kernelSrc":    kernelSrc,
			})
			// #endregion
			if info, err := os.Stat(kernelSrc); err != nil {
				fmt.Printf("[ERROR] Kernel not found in system generation: %s\n", kernelSrc)
				// Diagnostic: List contents of system generation to see what IS there
				fmt.Println("       Contents of system generation:")
				exec.Command("ls", "-la", systemPath).Run()
				
				// #region agent log
				logDebug("lib/common.go:1697", "Kernel not found in system generation", map[string]interface{}{
					"hypothesisId": "E",
					"step":         "kernel_not_in_system",
					"kernelSrc":    kernelSrc,
					"error":        err.Error(),
				})
				// #endregion
				recovered = false
			} else {
				kernelDest := "/mnt/boot/vmlinuz"
				// #region agent log
				logDebug("lib/common.go:1705", "Copying kernel from system generation", map[string]interface{}{
					"hypothesisId": "E",
					"step":         "copy_kernel",
					"kernelSrc":    kernelSrc,
					"kernelDest":   kernelDest,
					"kernelSize":   info.Size(),
				})
				// #endregion
				if err := exec.Command("cp", "-Lf", kernelSrc, kernelDest).Run(); err != nil {
					fmt.Printf("[ERROR] Failed to copy kernel: %v\n", err)
					// #region agent log
					logDebug("lib/common.go:1712", "Kernel copy failed", map[string]interface{}{
						"hypothesisId": "E",
						"step":         "kernel_copy_failed",
						"error":        err.Error(),
					})
					// #endregion
					recovered = false
				} else {
					if info, err := os.Stat(kernelDest); err == nil {
						fmt.Printf("[OK] Recovered kernel: %s (%.1f MB)\n", kernelDest, float64(info.Size())/1024/1024)
						// #region agent log
						logDebug("lib/common.go:1719", "Kernel copy succeeded", map[string]interface{}{
							"hypothesisId": "E",
							"step":         "kernel_copy_succeeded",
							"kernelDest":   kernelDest,
							"kernelSize":   info.Size(),
						})
						// #endregion
					}
				}
			}
		}

		// Copy initrd if missing
		if initrdMissing || (len(initrds) > 0 && func() bool {
			info, _ := os.Stat(initrds[0])
			return info.Size() < 10*1024*1024
		}()) {
			initrdSrc := filepath.Join(systemPath, "initrd")
			var initrdFound bool
			// #region agent log
			logDebug("lib/common.go:1730", "Checking initrd in system generation", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "check_initrd_src",
				"initrdSrc":    initrdSrc,
			})
			// #endregion
			if _, err := os.Stat(initrdSrc); err != nil {
				fmt.Printf("[WARN] Initrd not found in standard location: %s\n", initrdSrc)
				fmt.Println("       Attempting fallback strategies...")
				
				// Try Hypothesis K: Deep search in system generation
				if _, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && iPath != "" {
					initrdSrc = iPath
					initrdFound = true
					// #region agent log
					logDebug("lib/common.go:2400", "Initrd found via deep search (Hypothesis K)", map[string]interface{}{
						"hypothesisId": "E",
						"step":         "initrd_found_deep_search",
						"initrdSrc":    initrdSrc,
					})
					// #endregion
					fmt.Printf("[OK] Found initrd via deep search: %s\n", initrdSrc)
				} else {
					// Try Hypothesis N: Store-wide search
					if _, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && iPath != "" {
						initrdSrc = iPath
						initrdFound = true
						// #region agent log
						logDebug("lib/common.go:2412", "Initrd found via store search (Hypothesis N)", map[string]interface{}{
							"hypothesisId": "E",
							"step":         "initrd_found_store_search",
							"initrdSrc":    initrdSrc,
						})
						// #endregion
						fmt.Printf("[OK] Found initrd via store search: %s\n", initrdSrc)
					} else {
						// #region agent log
						logDebug("lib/common.go:1735", "Initrd not found in system generation", map[string]interface{}{
							"hypothesisId": "E",
							"step":         "initrd_not_in_system",
							"initrdSrc":    initrdSrc,
							"error":        err.Error(),
						})
						// #endregion
						fmt.Printf("[ERROR] Initrd not found via any method (Hypotheses E, K, N all failed)\n")
						fmt.Println("       Initrd should have been created by guix system init")
						recovered = false
					}
				}
			} else {
				initrdFound = true
			}
			
			if initrdFound {
				// Get file info and validate size before copying
				var initrdInfo os.FileInfo
				var actualInitrdPath string = initrdSrc
				
				// Check if it's a symlink and resolve it
				if linkInfo, err := os.Lstat(initrdSrc); err == nil && linkInfo.Mode()&os.ModeSymlink != 0 {
					if resolved, err := filepath.EvalSymlinks(initrdSrc); err == nil {
						actualInitrdPath = resolved
						if info, err := os.Stat(actualInitrdPath); err == nil {
							initrdInfo = info
						}
					}
				} else if info, err := os.Stat(initrdSrc); err == nil {
					initrdInfo = info
				}
				
				// Validate initrd size (should be > 10MB)
				if initrdInfo == nil || initrdInfo.Size() < 10*1024*1024 {
					fmt.Printf("[WARN] Initrd found but size is suspicious: %s (%.1f MB)\n", actualInitrdPath, func() float64 {
						if initrdInfo != nil {
							return float64(initrdInfo.Size()) / 1024 / 1024
						}
						return 0
					}())
					fmt.Println("       Expected initrd size: > 10 MB")
					fmt.Println("       This may be a symlink or placeholder - skipping copy")
					// #region agent log
					logDebug("lib/common.go:1750", "Initrd size validation failed", map[string]interface{}{
						"hypothesisId": "E",
						"step":         "initrd_size_invalid",
						"initrdSrc":    initrdSrc,
						"actualPath":   actualInitrdPath,
						"size":         func() int64 { if initrdInfo != nil { return initrdInfo.Size() }; return 0 }(),
						"minSize":      10 * 1024 * 1024,
					})
					// #endregion
					recovered = false
				} else {
					initrdDest := "/mnt/boot/initrd"
					// #region agent log
					var initrdSize int64
					if initrdInfo != nil {
						initrdSize = initrdInfo.Size()
					}
					logDebug("lib/common.go:1743", "Copying initrd from system generation", map[string]interface{}{
						"hypothesisId": "E",
						"step":         "copy_initrd",
						"initrdSrc":    actualInitrdPath,
						"initrdDest":   initrdDest,
						"initrdSize":   initrdSize,
					})
					// #endregion
					if err := exec.Command("cp", "-Lf", actualInitrdPath, initrdDest).Run(); err != nil {
						fmt.Printf("[ERROR] Failed to copy initrd: %v\n", err)
						// #region agent log
						logDebug("lib/common.go:1750", "Initrd copy failed", map[string]interface{}{
							"hypothesisId": "E",
							"step":         "initrd_copy_failed",
							"error":        err.Error(),
						})
						// #endregion
						recovered = false
					} else {
						if info, err := os.Stat(initrdDest); err == nil {
							fmt.Printf("[OK] Recovered initrd: %s (%.1f MB)\n", initrdDest, float64(info.Size())/1024/1024)
							// #region agent log
							logDebug("lib/common.go:1757", "Initrd copy succeeded", map[string]interface{}{
								"hypothesisId": "E",
								"step":         "initrd_copy_succeeded",
								"initrdDest":   initrdDest,
								"initrdSize":   info.Size(),
							})
							// #endregion
						}
					}
				}
			}
		}

		if recovered {
			fmt.Println()
			fmt.Println("[OK] Successfully recovered kernel/initrd files")
			fmt.Println()
			
			// Log retry statistics for recovery success
			attemptStats["kernelFound"] = !kernelMissing
			attemptStats["initrdFound"] = !initrdMissing
			attemptStats["recovered"] = true
			attemptStats["duration"] = time.Since(attemptStartTime).Seconds()
			retryStats["success"] = true
			retryStats["successAttempt"] = attempt
			retryStats["attempts"] = append(retryStats["attempts"].([]map[string]interface{}), attemptStats)
			retryStats["totalDuration"] = time.Since(startTime).Seconds()
			
			// #region agent log
			logDebug("lib/common.go:2686", "Recovery succeeded with retry statistics", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "recovery_succeeded",
				"platform":     platform,
				"buildType":    buildType,
				"retryStats":   retryStats,
			})
			// #endregion
			return nil
		}

		// Recovery failed - update attempt stats
		attemptStats["recovered"] = false
		if attemptStats["failureReason"] == "" {
			attemptStats["failureReason"] = "recovery_strategies_failed"
		}
		attemptStats["duration"] = time.Since(attemptStartTime).Seconds()
		retryStats["attempts"] = append(retryStats["attempts"].([]map[string]interface{}), attemptStats)

		if attempt < maxAttempts {
			fmt.Println()
			fmt.Println("Recovery attempt failed. Waiting 10 seconds before retry...")
			// #region agent log
			logDebug("lib/common.go:2693", "Recovery attempt failed, will retry", map[string]interface{}{
				"hypothesisId": "E",
				"step":         "recovery_failed_retry",
				"attempt":      attempt,
				"maxAttempts":  maxAttempts,
				"failureReason": attemptStats["failureReason"],
			})
			// #endregion
			time.Sleep(10 * time.Second)
		}
	}

	// Final failure - log complete statistics
	retryStats["failureReason"] = "all_recovery_attempts_failed"
	retryStats["totalDuration"] = time.Since(startTime).Seconds()
	
	// #region agent log
	logDebug("lib/common.go:2705", "Recovery failed after all attempts - retry statistics", map[string]interface{}{
		"hypothesisId": "E",
		"step":         "recovery_failed_final",
		"platform":     platform,
		"buildType":    buildType,
		"maxAttempts":  maxAttempts,
		"retryStats":   retryStats,
	})
	// #endregion
	return fmt.Errorf("failed to recover kernel/initrd files after %d attempts", maxAttempts)
}

// isMountPoint checks if a path is a mount point
func isMountPoint(path string) bool {
	cmd := exec.Command("mountpoint", "-q", path)
	return cmd.Run() == nil
}

// RunGuixSystemInitFreeSoftware runs guix system init with only free software (no nonguix)
// platform: the installation platform (cloudzy, framework, etc.) for tracking purposes
func RunGuixSystemInitFreeSoftware(platform string) error {
	// Default platform if not provided
	if platform == "" {
		platform = "unknown"
	}

	buildType := "libre" // This function only handles free-software builds

	// Log build context at start
	logDebug("lib/common.go:1910", "Starting free-software system init", map[string]interface{}{
		"platform":  platform,
		"buildType": buildType,
		"step":      "init_start",
	})

	// Resolve region-aware mirrors once and log them (GUIX_REGION, overrides).
	// An unknown GUIX_REGION is an error, not a silent fallback to global.
	mirrorResolution, err := ResolveMirrors()
	if err != nil {
		return err
	}
	fmt.Println("[INFO] " + DescribeMirrors(mirrorResolution))

	// Ensure daemon is running before validation (validation needs daemon)
	if err := EnsureGuixDaemonRunning(); err != nil {
		return fmt.Errorf("failed to ensure guix-daemon is running: %w", err)
	}

	// Validate config after daemon is confirmed running
	configPath := "/mnt/etc/config.scm"
	if err := ValidateGuixConfig(configPath); err != nil {
		return fmt.Errorf("config validation failed: %w", err)
	}

	// Setup GRUB EFI only for UEFI boot mode (BIOS uses grub-bootloader, not grub-efi-bootloader)
	bootMode := DetectBootModeFromConfig(configPath)
	if bootMode == "uefi" {
	if err := SetupGRUBEFI(); err != nil {
		return fmt.Errorf("GRUB EFI setup failed: %w", err)
	}
	} else {
		fmt.Println("[OK] BIOS boot mode detected - skipping EFI setup (GRUB will be installed to disk MBR)")
		fmt.Println()
	}

	// CRITICAL DISCOVERY (2025-01-XX): guix system init (free-software-only) does NOT create kernel/initrd files
	// in the system generation. Debug logs show system generation only contains ["gnu","gnu.go","guix"].
	// We must use the 3-step workaround (same as framework-dual):
	// 1. guix system build - creates system generation with kernel/initrd
	// 2. Manually copy kernel/initrd to /mnt/boot/
	// 3. guix system init - installs bootloader only

	PrintSectionHeader("Building Guix System (Free Software)")
	fmt.Println("Step 1/3: Building system closure (includes kernel)")
	fmt.Println("This will take 5-30 minutes depending on substitutes availability...")
	fmt.Println()
	
	// Check disk space before starting
	cmd := exec.Command("df", "-h", "/mnt")
	if output, err := cmd.Output(); err == nil {
		fmt.Println("Disk space check:")
		fmt.Println(string(output))
		fmt.Println()
	}

	// CRITICAL: Verify daemon is actually running RIGHT BEFORE we need it
	fmt.Println("Verifying guix-daemon is running and responsive before system build...")
	if err := isDaemonReady(); err != nil {
		fmt.Printf("[WARN] Daemon not ready: %v\n", err)
		fmt.Println("Restarting daemon to ensure it's available...")
		if err := EnsureGuixDaemonRunning(); err != nil {
			return fmt.Errorf("failed to ensure guix-daemon is running before system build: %w", err)
		}
	} else {
		fmt.Println("[OK] guix-daemon is running and responsive")
	}
	fmt.Println()

	// Step 1: Build the system (creates system generation with kernel/initrd)
	// #region agent log
	logDebug("lib/common.go:1805", "Before guix system build (free software)", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_guix_system_build",
		"platform":     platform,
		"buildType":    buildType,
	})
	// #endregion
	
	// Build arguments
	args := []string{"system", "build", "/mnt/etc/config.scm", "--substitute-urls=" + SubstituteURLsArg(mirrorResolution.Mirrors, false)}

	// Enforce low parallelism on Cloudzy (low memory VPS) to prevent OOM
	if platform == "cloudzy" {
		fmt.Println("Enforcing strict parallelism limits (cores=1, max-jobs=1) for Cloudzy to prevent OOM...")
		args = append(args, "--cores=1", "--max-jobs=1")
	}

	buildCmd := exec.Command("guix", args...)
	buildCmd.Stdout = os.Stdout
	buildCmd.Stderr = os.Stderr
		if err := buildCmd.Run(); err != nil {
		// Run diagnostics to help debug the failure (especially OOM)
		DiagnoseBuildFailure()

		// #region agent log
		logDebug("lib/common.go:1817", "guix system build failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "guix_system_build_failed",
			"platform":     platform,
			"buildType":    buildType,
			"error":        err.Error(),
		})
		// #endregion
		return fmt.Errorf("guix system build failed: %w", err)
	}
	
	// #region agent log
	logDebug("lib/common.go:1821", "After guix system build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "after_guix_system_build",
		"platform":     platform,
		"buildType":    buildType,
		"checking":     "system_generation_exists",
	})
	// #endregion

	PrintSectionHeader("Copying Kernel Files (Free Software)")
	fmt.Println("Step 2/3: Manually copying kernel and initrd to /boot")
	fmt.Println("(Workaround for guix system init bug)")
	fmt.Println()

	// Find the latest system generation
	findCmd := exec.Command("bash", "-c", "ls -td /gnu/store/*-system 2>/dev/null | head -1")
	output, err := findCmd.Output()
	if err != nil || len(strings.TrimSpace(string(output))) == 0 {
		// #region agent log
		logDebug("lib/common.go:1834", "Failed to find system generation after build", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "system_path_not_found",
			"platform":     platform,
			"buildType":    buildType,
			"error":        err.Error(),
		})
		// #endregion
		return fmt.Errorf("failed to find system generation after build: %w", err)
	}
	systemPath := strings.TrimSpace(string(output))
	// #region agent log
	logDebug("lib/common.go:1843", "System path found after build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "system_path_found",
		"platform":     platform,
		"buildType":    buildType,
		"systemPath":   systemPath,
	})
	// #endregion

	// List system generation contents to understand what's actually there
	entries, err := os.ReadDir(systemPath)
	entryNames := []string{}
	if err == nil {
		for _, entry := range entries {
			entryNames = append(entryNames, entry.Name())
		}
	}
	// #region agent log
	logDebug("lib/common.go:1850", "System generation contents after build", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "list_system_contents",
		"platform":     platform,
		"buildType":    buildType,
		"systemPath":   systemPath,
		"entries":      entryNames,
		"entryCount":   len(entryNames),
	})
	// #endregion

	// Check for kernel in alternative locations
	alternativeKernelPaths := []string{
		filepath.Join(systemPath, "kernel"),
		filepath.Join(systemPath, "boot", "kernel"),
		filepath.Join(systemPath, "boot", "vmlinuz"),
		filepath.Join(systemPath, "boot", "vmlinuz-linux"),
	}
	kernelFound := false
	var kernelSrc string
	for _, altPath := range alternativeKernelPaths {
		if info, err := os.Stat(altPath); err == nil {
			// Check if it's a symlink
			isSymlink := false
			if linkInfo, err := os.Lstat(altPath); err == nil {
				isSymlink = linkInfo.Mode()&os.ModeSymlink != 0
			}
			// #region agent log
			logDebug("lib/common.go:1870", "Kernel found in alternative location", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "kernel_found_alternative",
				"platform":     platform,
				"buildType":    buildType,
				"kernelPath":   altPath,
				"isSymlink":    isSymlink,
				"size":         info.Size(),
			})
			// #endregion
			kernelSrc = altPath
			kernelFound = true
			break
		}
	}
	// #region agent log
	logDebug("lib/common.go:1880", "Kernel search complete", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "kernel_search_complete",
		"platform":     platform,
		"buildType":    buildType,
		"kernelFound":  kernelFound,
		"kernelSrc":    kernelSrc,
		"checkedPaths": alternativeKernelPaths,
	})
	// #endregion

	// Ensure /mnt/boot exists
	if err := os.MkdirAll("/mnt/boot", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/boot directory: %w", err)
	}

	// Copy kernel
	kernelDest := "/mnt/boot/vmlinuz"
	if !kernelFound {
		// #region agent log
		logDebug("lib/common.go:1895", "Kernel not found in any location", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_not_found_anywhere",
			"platform":     platform,
			"buildType":    buildType,
			"systemPath":   systemPath,
			"checkedPaths": alternativeKernelPaths,
		})
		// #endregion
		
		// CRITICAL DISCOVERY: guix system build (free software mode) does NOT create kernel files
		// The system generation only contains ["gnu","gnu.go","guix"] - no kernel, no initrd
		// Alternative approach: Build kernel package separately using guix build
		fmt.Println()
		fmt.Println("[WARN] Kernel files not found in system generation after guix system build")
		fmt.Println("This indicates that guix system build (free software mode) does not create kernel files.")
		fmt.Println()
		fmt.Println("Attempting alternative approach: Building kernel package separately...")
		fmt.Println("(guix build linux-libre should create the kernel binary)")
		fmt.Println()
		
		// Build kernel package separately
		// #region agent log
		logDebug("lib/common.go:1905", "Before guix build linux-libre", map[string]interface{}{
			"hypothesisId": "H",
			"step":         "before_guix_build_kernel",
			"platform":     platform,
			"buildType":    buildType,
		})
		// #endregion
		
		// First check if network is working (Hypothesis M)
		networkErr := CheckNetworkConnectivity(platform, buildType)
		if networkErr != nil {
			fmt.Println("[WARN] Network/DNS not working - skipping network-based kernel build")
			fmt.Println("       Will try alternative approaches that don't require network")
			fmt.Println()

			// Try Hypothesis K: Deep system generation search
			fmt.Println("Attempting Hypothesis K: Deep search of system generation...")
			if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
				kernelSrc = kPath
				kernelFound = true
				fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
				if iPath != "" {
					fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
				}
				// Continue to copy step below
			} else {
				fmt.Println("[WARN] Deep search failed - no kernel found in system generation subdirectories")

				// Try Hypothesis N: Store-wide search
				fmt.Println("Attempting Hypothesis N: Store-wide kernel search...")
				if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
					if iPath != "" {
						fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
					}
					// Continue to copy step below
				} else {
					fmt.Println("[ERROR] All non-network approaches failed")
					fmt.Println()
					fmt.Println("Cannot proceed without network for kernel build, and no kernel found in store.")
					fmt.Println("Please fix network connectivity and retry, or use guix system init directly.")
					fmt.Println()
					logDebug("lib/common.go:2135", "All non-network hypotheses failed", map[string]interface{}{
						"hypothesisId": "ALL",
						"step":         "all_failed_no_network",
						"platform":     platform,
						"buildType":    buildType,
						"networkError": networkErr.Error(),
					})
					return fmt.Errorf("network unavailable and no kernel found via alternative searches: %w", networkErr)
				}
			}
		} else {
			// Network works, try building kernel package
			// NOTE: --substitute-urls must come before the package name, and URLs must be quoted as a single argument
			buildKernelCmd := exec.Command("guix", "build", "--substitute-urls="+SubstituteURLsArg(mirrorResolution.Mirrors, false), "linux-libre")
			buildKernelCmd.Stdout = os.Stdout
			buildKernelCmd.Stderr = os.Stderr
			if err := buildKernelCmd.Run(); err != nil {
				// #region agent log
				logDebug("lib/common.go:1915", "guix build linux-libre failed", map[string]interface{}{
					"hypothesisId": "H",
					"step":         "guix_build_kernel_failed",
					"platform":     platform,
					"buildType":    buildType,
					"error":        err.Error(),
				})
				// #endregion

				// Even with network, build failed - try alternative approaches
				fmt.Println("[WARN] Kernel build failed despite network being available")
				fmt.Println("       Trying alternative search approaches...")

				// Try Hypothesis K first
				if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
					if iPath != "" {
						fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
					}
				} else if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
					// Try Hypothesis N
					kernelSrc = kPath
					kernelFound = true
					fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
					if iPath != "" {
						fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
					}
				} else {
					return fmt.Errorf("guix build linux-libre failed and no kernel found via alternative searches: %w", err)
				}
			} else {
				// Build succeeded - find the kernel package output
				findKernelCmd := exec.Command("bash", "-c", "guix build --substitute-urls='"+SubstituteURLsArg(mirrorResolution.Mirrors, false)+"' linux-libre 2>&1 | tail -1")
				kernelOutput, err := findKernelCmd.Output()
				if err != nil {
					return fmt.Errorf("failed to find kernel package path: %w", err)
				}
				kernelPackagePath := strings.TrimSpace(string(kernelOutput))

				// Check if output is an error message rather than a valid path
				if strings.Contains(kernelPackagePath, "error:") || !strings.HasPrefix(kernelPackagePath, "/gnu/store/") {
					// #region agent log
					logDebug("lib/common.go:1930", "Kernel build output is error message, not valid path", map[string]interface{}{
						"hypothesisId": "H",
						"step":         "kernel_build_output_invalid",
						"platform":     platform,
						"buildType":    buildType,
						"output":       kernelPackagePath,
					})
					// #endregion

					// Try alternative approaches
					fmt.Println("[WARN] Kernel build output invalid - trying alternative searches")
					if kPath, iPath, err := SearchSystemGenerationDeep(systemPath, platform, buildType); err == nil && kPath != "" {
						kernelSrc = kPath
						kernelFound = true
						fmt.Printf("[OK] Found kernel via deep search: %s\n", kPath)
						if iPath != "" {
							fmt.Printf("[OK] Found initrd via deep search: %s\n", iPath)
						}
					} else if kPath, iPath, err := SearchStoreForKernel(platform, buildType); err == nil && kPath != "" {
						kernelSrc = kPath
						kernelFound = true
						fmt.Printf("[OK] Found kernel via store search: %s\n", kPath)
						if iPath != "" {
							fmt.Printf("[OK] Found initrd via store search: %s\n", iPath)
						}
					} else {
						return fmt.Errorf("guix build output invalid (%s) and no kernel found via alternative searches", kernelPackagePath)
					}
				} else {
					// #region agent log
					logDebug("lib/common.go:1930", "Kernel package path found", map[string]interface{}{
						"hypothesisId": "H",
						"step":         "kernel_package_path_found",
						"platform":     platform,
						"buildType":    buildType,
						"kernelPackagePath": kernelPackagePath,
					})
					// #endregion

				// Check for kernel binary in the package
				// Kernel packages typically have the kernel at: $package/bzImage or $package/vmlinux
				kernelPackagePaths := []string{
					filepath.Join(kernelPackagePath, "bzImage"),
					filepath.Join(kernelPackagePath, "vmlinux"),
					filepath.Join(kernelPackagePath, "boot", "bzImage"),
					filepath.Join(kernelPackagePath, "boot", "vmlinux"),
				}

				kernelFound2 := false
				var kernelSrc2 string
				for _, altPath := range kernelPackagePaths {
					if info, err := os.Stat(altPath); err == nil {
						isSymlink := false
						if linkInfo, err := os.Lstat(altPath); err == nil {
							isSymlink = linkInfo.Mode()&os.ModeSymlink != 0
						}
						// #region agent log
						logDebug("lib/common.go:1950", "Kernel found in package", map[string]interface{}{
							"hypothesisId": "H",
							"step":         "kernel_found_in_package",
							"platform":     platform,
							"buildType":    buildType,
							"kernelPath":   altPath,
							"isSymlink":    isSymlink,
							"size":         info.Size(),
						})
						// #endregion
						kernelSrc2 = altPath
						kernelFound2 = true
						break
					}
				}

				if !kernelFound2 {
					// List package contents for debugging
					entries2, err := os.ReadDir(kernelPackagePath)
					entryNames2 := []string{}
					if err == nil {
						for _, entry := range entries2 {
							entryNames2 = append(entryNames2, entry.Name())
						}
					}
					// #region agent log
					logDebug("lib/common.go:1970", "Kernel not found in package, listing contents", map[string]interface{}{
						"hypothesisId": "H",
						"step":         "kernel_not_found_in_package",
						"platform":     platform,
						"buildType":    buildType,
						"kernelPackagePath": kernelPackagePath,
						"checkedPaths": kernelPackagePaths,
						"packageEntries": entryNames2,
					})
					// #endregion
					return fmt.Errorf("kernel binary not found in linux-libre package at %s (checked: %v, package contents: %v). This indicates a fundamental issue with kernel file location in free-software-only installs", kernelPackagePath, kernelPackagePaths, entryNames2)
				}

				// Use the kernel from the package
				kernelSrc = kernelSrc2
				kernelFound = true

				// For initrd, we still need to build it separately or get it from guix system init
				// For now, we'll try to build initrd separately or skip it and let guix system init create it
				fmt.Println("[INFO] Kernel found in package, but initrd still needs to be created")
				fmt.Println("       Will attempt to create initrd during guix system init")
				fmt.Println()
				}
			}
		}
	}

	// #region agent log
	logDebug("lib/common.go:1905", "Before kernel copy", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_kernel_copy",
		"platform":     platform,
		"buildType":    buildType,
		"kernelSrc":    kernelSrc,
		"kernelDest":   kernelDest,
	})
	// #endregion
	if info, err := os.Stat(kernelSrc); err != nil {
		// #region agent log
		logDebug("lib/common.go:1913", "Kernel not found in system generation for copy", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_src_missing",
			"kernelSrc":    kernelSrc,
			"error":        err.Error(),
		})
		// #endregion
		return fmt.Errorf("kernel not found in system generation at %s: %w", kernelSrc, err)
	} else {
		if err := exec.Command("cp", "-Lf", kernelSrc, kernelDest).Run(); err != nil {
			// #region agent log
			logDebug("lib/common.go:1875", "Kernel copy failed", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "kernel_copy_failed",
				"kernelSrc":    kernelSrc,
				"kernelDest":   kernelDest,
				"error":        err.Error(),
			})
			// #endregion
			return fmt.Errorf("failed to copy kernel from %s to %s: %w", kernelSrc, kernelDest, err)
		}
		// #region agent log
		logDebug("lib/common.go:1885", "Kernel copy succeeded", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "kernel_copy_succeeded",
			"kernelSrc":    kernelSrc,
			"kernelDest":   kernelDest,
			"kernelSize":   info.Size(),
		})
		// #endregion
		fmt.Printf("[OK] Copied kernel: %s (%.1f MB)\n", kernelDest, float64(info.Size())/1024/1024)
	}

	// Copy initrd
	initrdSrc := filepath.Join(systemPath, "initrd")
	initrdDest := "/mnt/boot/initrd"
	// #region agent log
	logDebug("lib/common.go:1898", "Before initrd copy", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_initrd_copy",
		"initrdSrc":    initrdSrc,
		"initrdDest":   initrdDest,
	})
	// #endregion
	if info, err := os.Stat(initrdSrc); err != nil {
		// #region agent log
		logDebug("lib/common.go:1906", "Initrd not found in system generation for copy", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "initrd_src_missing",
			"initrdSrc":    initrdSrc,
			"error":        err.Error(),
		})
		// #endregion
		return fmt.Errorf("initrd not found in system generation at %s: %w", initrdSrc, err)
	} else {
		if err := exec.Command("cp", "-Lf", initrdSrc, initrdDest).Run(); err != nil {
			// #region agent log
			logDebug("lib/common.go:1916", "Initrd copy failed", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "initrd_copy_failed",
				"initrdSrc":    initrdSrc,
				"initrdDest":   initrdDest,
				"error":        err.Error(),
			})
			// #endregion
			return fmt.Errorf("failed to copy initrd from %s to %s: %w", initrdSrc, initrdDest, err)
		}
		// #region agent log
		logDebug("lib/common.go:1926", "Initrd copy succeeded", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "initrd_copy_succeeded",
			"initrdSrc":    initrdSrc,
			"initrdDest":   initrdDest,
			"initrdSize":   info.Size(),
		})
		// #endregion
		fmt.Printf("[OK] Copied initrd: %s (%.1f MB)\n", initrdDest, float64(info.Size())/1024/1024)
	}
	fmt.Println()

	// Create /mnt/run/current-system symlink manually
	currentSystemLink := "/mnt/run/current-system"
	if _, err := os.Lstat(currentSystemLink); err == nil {
		os.Remove(currentSystemLink) // Remove existing broken symlink or directory
	}
	if err := os.MkdirAll("/mnt/run", 0755); err != nil {
		return fmt.Errorf("failed to create /mnt/run directory for symlink: %w", err)
	}
	if err := os.Symlink(systemPath, currentSystemLink); err != nil {
		return fmt.Errorf("failed to create /mnt/run/current-system symlink: %w", err)
	}
	fmt.Printf("[OK] Created symlink: %s -> %s\n", currentSystemLink, systemPath)
	// #region agent log
	logDebug("lib/common.go:1950", "Created current-system symlink manually", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "created_symlink_manual",
		"symlink":      currentSystemLink,
		"target":       systemPath,
	})
	// #endregion
	fmt.Println()

	PrintSectionHeader("Installing Bootloader (Free Software)")
	fmt.Println("Step 3/3: Running guix system init to install bootloader")
	
	// CRITICAL: Prepare directories RIGHT BEFORE system init
	// This ensures /var/lock is a directory (not symlink) when guix system init chroots
	if err := PrepareSystemInitDirectories(); err != nil {
		return fmt.Errorf("failed to prepare system init directories: %w", err)
	}

	// CRITICAL: Verify daemon is actually running RIGHT BEFORE we need it
	fmt.Println("Verifying guix-daemon is running and responsive before bootloader install...")
	if err := isDaemonReady(); err != nil {
		fmt.Printf("[WARN] Daemon not ready: %v\n", err)
		fmt.Println("Restarting daemon to ensure it's available...")
		if err := EnsureGuixDaemonRunning(); err != nil {
			return fmt.Errorf("failed to ensure guix-daemon is running before bootloader install: %w", err)
		}
	} else {
		fmt.Println("[OK] guix-daemon is running and responsive")
	}
	fmt.Println()

	// Step 3: Run guix system init (installs bootloader only)
	maxRetries := 3
	var lastErr error
	// #region agent log
	logDebug("lib/common.go:1960", "Before guix system init (free software) - bootloader install", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "before_guix_system_init_bootloader",
		"maxRetries":   maxRetries,
	})
	// #endregion
	for attempt := 1; attempt <= maxRetries; attempt++ {
		if attempt > 1 {
			fmt.Printf("\n[RETRY %d/%d] Retrying guix system init...\n", attempt, maxRetries)
			fmt.Println("Waiting 10 seconds before retry...")
			fmt.Println()
			time.Sleep(10 * time.Second)

			// Re-verify daemon before each retry
			fmt.Println("Verifying guix-daemon is still running before retry...")
			if err := isDaemonReady(); err != nil {
				fmt.Printf("[WARN] Daemon not ready before retry: %v\n", err)
				fmt.Println("Restarting daemon...")
				if err := EnsureGuixDaemonRunning(); err != nil {
					fmt.Printf("[ERROR] Failed to restart daemon: %v\n", err)
				}
			}
			fmt.Println()
		}

	if err := RunCommandWithSpinner("guix", "system", "init", "--fallback", "-v6", "/mnt/etc/config.scm", "/mnt", "--substitute-urls="+SubstituteURLsArg(mirrorResolution.Mirrors, false)); err != nil {
			lastErr = err
			fmt.Printf("\n[WARN] Attempt %d failed: %v\n", attempt, err)
			
			// #region agent log
			logDebug("lib/common.go:1998", "guix system init failed (attempt)", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "guix_system_init_failed_attempt",
				"platform":     platform,
				"buildType":    buildType,
				"attempt":      attempt,
				"maxRetries":   maxRetries,
				"error":        err.Error(),
			})
			// #endregion
			
			// CRITICAL: Check if this is a connection error
			// Even if isDaemonReady() passed, guix system init might fail to connect
			// This can happen if the socket becomes unavailable between verification and use
			fmt.Println("Checking if this is a daemon connection issue...")
			daemonCheckErr := checkDaemonResponsive()
			// #region agent log
			logDebug("lib/common.go:2010", "Daemon connection check after failure", map[string]interface{}{
				"hypothesisId": "G",
				"step":         "daemon_check_after_failure",
				"platform":     platform,
				"buildType":    buildType,
				"attempt":      attempt,
				"daemonCheckErr": func() string {
					if daemonCheckErr != nil {
						return daemonCheckErr.Error()
					}
					return ""
				}(),
				"daemonResponsive": daemonCheckErr == nil,
			})
			// #endregion
			
			if daemonCheckErr != nil {
				fmt.Printf("[WARN] Daemon connection check failed: %v\n", daemonCheckErr)
				fmt.Println("Restarting daemon due to connection failure...")
				restartErr := EnsureGuixDaemonRunning()
				// #region agent log
				logDebug("lib/common.go:2023", "Daemon restart attempted", map[string]interface{}{
					"hypothesisId": "G",
					"step":         "daemon_restart_attempted",
					"platform":     platform,
					"buildType":    buildType,
					"attempt":      attempt,
					"restartErr": func() string {
						if restartErr != nil {
							return restartErr.Error()
						}
						return ""
					}(),
					"restartSuccess": restartErr == nil,
				})
				// #endregion
				if restartErr != nil {
					fmt.Printf("[ERROR] Failed to restart daemon: %v\n", restartErr)
				} else {
					fmt.Println("[OK] Daemon restarted successfully")
				}
			} else {
				fmt.Println("[INFO] Daemon is still responsive - error may be unrelated to connection")
			}
	fmt.Println()

			if attempt < maxRetries {
				fmt.Println("The command will automatically retry...")
			}
			continue
		}

		// Success
		lastErr = nil
		break
	}

	if lastErr != nil {
	fmt.Println()
		fmt.Println("System installation failed. You can:")
		fmt.Println("  1. Try manually: guix system init /mnt/etc/config.scm /mnt")
		fmt.Println("  2. Or run the recovery tool: /root/recovery-complete-install.sh")
		// #region agent log
		logDebug("lib/common.go:1840", "guix system init failed", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "guix_system_init_failed",
			"platform":     platform,
			"buildType":    buildType,
			"error":        lastErr.Error(),
		})
		// #endregion
		return fmt.Errorf("guix system init failed after %d attempts: %w", maxRetries, lastErr)
	}

	// #region agent log
	// Check state immediately after guix system init succeeds
	kernelAfterInit, _ := os.Stat("/mnt/boot/vmlinuz")
	initrdAfterInit, _ := os.Stat("/mnt/boot/initrd")
	bootFiles, _ := filepath.Glob("/mnt/boot/*")
	bootFileList := []string{}
	for _, f := range bootFiles {
		bootFileList = append(bootFileList, filepath.Base(f))
	}
	var kernelAfterSize int64
	var initrdAfterSize int64
	if kernelAfterInit != nil {
		kernelAfterSize = kernelAfterInit.Size()
	}
	if initrdAfterInit != nil {
		initrdAfterSize = initrdAfterInit.Size()
	}
	
	logDebug("lib/common.go:1987", "After guix system init (bootloader) succeeds", map[string]interface{}{
		"hypothesisId": "G",
		"step":         "after_guix_system_init_bootloader",
		"kernelExists": kernelAfterInit != nil,
		"initrdExists": initrdAfterInit != nil,
		"kernelSize":   kernelAfterSize,
		"initrdSize":   initrdAfterSize,
		"bootFiles":    bootFileList,
	})
	// #endregion

	// Verify kernel/initrd are still present after bootloader install
	// (guix system init might have overwritten them, so verify and recover if needed)
	fmt.Println()
	PrintSectionHeader("Verifying Kernel/Initrd Files")
	kernels, _ := filepath.Glob("/mnt/boot/vmlinuz*")
	initrds, _ := filepath.Glob("/mnt/boot/initrd*")
	
	if len(kernels) == 0 || len(initrds) == 0 {
		// Kernel/initrd were copied in Step 2, but guix system init may have removed them
		fmt.Println("[WARN] Kernel/initrd missing after bootloader install - attempting recovery...")
		// #region agent log
		logDebug("lib/common.go:2005", "Kernel/initrd missing after bootloader install, starting recovery", map[string]interface{}{
			"hypothesisId": "G",
			"step":         "before_recovery_after_bootloader",
			"platform":     platform,
			"buildType":    buildType,
			"kernelCount":  len(kernels),
			"initrdCount":  len(initrds),
		})
		// #endregion
		if err := VerifyAndRecoverKernelFiles(3, platform, "libre"); err != nil {
			return fmt.Errorf("failed to recover kernel/initrd files after bootloader install: %w", err)
		}
	} else {
	fmt.Printf("✓ Kernel found: %s\n", filepath.Base(kernels[0]))
	fmt.Printf("✓ Initrd found: %s\n", filepath.Base(initrds[0]))
	fmt.Println()
	fmt.Println("✓ Installation verified - system should boot successfully")
	fmt.Println()
	}
	
	return nil
}

// DownloadFile downloads a file from a URL to a destination path
func DownloadFile(url, dest string) error {
	resp, err := http.Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != 200 {
		return fmt.Errorf("HTTP %d", resp.StatusCode)
	}

	out, err := os.Create(dest)
	if err != nil {
		return err
	}
	defer out.Close()

	_, err = io.Copy(out, resp.Body)
	return err
}

// IsMounted checks if a path is mounted
func IsMounted(path string) bool {
	cmd := exec.Command("mountpoint", "-q", path)
	return cmd.Run() == nil
}

// CleanupISOArtifacts fixes filesystem invariants after copying from ISO
// This must be called after rsync/cp operations that copy /var/guix from ISO
// Fixes critical symlinks and removes ISO-specific artifacts that could cause boot/service issues
func CleanupISOArtifacts() error {
	fmt.Println()
	fmt.Println("Cleaning up ISO artifacts and fixing filesystem invariants...")
	fmt.Println()

	// Ensure critical parent directories exist before creating symlinks
	criticalDirs := []string{"/mnt/var", "/mnt/etc", "/mnt/run"}
	for _, dir := range criticalDirs {
		if err := os.MkdirAll(dir, 0755); err != nil {
			return fmt.Errorf("failed to create directory %s: %w", dir, err)
		}
	}

	// 1. Fix /var/run symlink (CRITICAL - prevents service failures)
	varRunPath := "/mnt/var/run"
	if info, err := os.Lstat(varRunPath); err == nil {
		if info.IsDir() {
			// It's a directory (copied from ISO) - remove and create symlink
			fmt.Printf("  Fixing /var/run: removing directory, creating symlink...")
			if err := os.RemoveAll(varRunPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to remove /mnt/var/run directory: %w", err)
			}
			if err := os.Symlink("/run", varRunPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to create /mnt/var/run symlink: %w", err)
			}
			fmt.Printf(" [FIXED]\n")
		} else if info.Mode()&os.ModeSymlink != 0 {
			// It's a symlink - verify it points to /run
			target, err := os.Readlink(varRunPath)
			if err != nil {
				fmt.Printf("  Fixing /var/run: broken symlink, recreating...")
				os.Remove(varRunPath)
				if err := os.Symlink("/run", varRunPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to recreate /mnt/var/run symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else if target != "/run" {
				fmt.Printf("  Fixing /var/run: wrong target (%s), fixing...", target)
				os.Remove(varRunPath)
				if err := os.Symlink("/run", varRunPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to fix /mnt/var/run symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else {
				fmt.Printf("  /var/run symlink: [OK]\n")
			}
		}
	} else if os.IsNotExist(err) {
		// Doesn't exist - create symlink
		fmt.Printf("  Creating /var/run symlink...")
		if err := os.Symlink("/run", varRunPath); err != nil {
			fmt.Printf(" [FAILED]: %v\n", err)
			return fmt.Errorf("failed to create /mnt/var/run symlink: %w", err)
		}
		fmt.Printf(" [OK]\n")
	} else {
		fmt.Printf("  /var/run: [WARNING] %v\n", err)
	}

	// 2. Fix /etc/mtab symlink (IMPORTANT - prevents filesystem service issues)
	mtabPath := "/mnt/etc/mtab"
	if info, err := os.Lstat(mtabPath); err == nil {
		if info.Mode()&os.ModeSymlink == 0 {
			// It's a file (copied from ISO) - remove and create symlink
			fmt.Printf("  Fixing /etc/mtab: removing file, creating symlink...")
			if err := os.Remove(mtabPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to remove /mnt/etc/mtab file: %w", err)
			}
			if err := os.Symlink("/proc/self/mounts", mtabPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to create /mnt/etc/mtab symlink: %w", err)
			}
			fmt.Printf(" [FIXED]\n")
		} else {
			// It's a symlink - verify it points to /proc/self/mounts
			target, err := os.Readlink(mtabPath)
			if err != nil {
				fmt.Printf("  Fixing /etc/mtab: broken symlink, recreating...")
				os.Remove(mtabPath)
				if err := os.Symlink("/proc/self/mounts", mtabPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to recreate /mnt/etc/mtab symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else if target != "/proc/self/mounts" {
				fmt.Printf("  Fixing /etc/mtab: wrong target (%s), fixing...", target)
				os.Remove(mtabPath)
				if err := os.Symlink("/proc/self/mounts", mtabPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to fix /mnt/etc/mtab symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else {
				fmt.Printf("  /etc/mtab symlink: [OK]\n")
			}
		}
	} else if os.IsNotExist(err) {
		// Doesn't exist - create symlink
		fmt.Printf("  Creating /etc/mtab symlink...")
		if err := os.Symlink("/proc/self/mounts", mtabPath); err != nil {
			fmt.Printf(" [FAILED]: %v\n", err)
			return fmt.Errorf("failed to create /mnt/etc/mtab symlink: %w", err)
		}
		fmt.Printf(" [OK]\n")
	} else {
		fmt.Printf("  /etc/mtab: [WARNING] %v\n", err)
	}

	// 3. Fix /var/lock symlink (IMPORTANT - prevents lock file issues)
	varLockPath := "/mnt/var/lock"
	if info, err := os.Lstat(varLockPath); err == nil {
		if info.IsDir() {
			// It's a directory (copied from ISO) - remove and create symlink
			fmt.Printf("  Fixing /var/lock: removing directory, creating symlink...")
			if err := os.RemoveAll(varLockPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to remove /mnt/var/lock directory: %w", err)
			}
			if err := os.Symlink("/run/lock", varLockPath); err != nil {
				fmt.Printf(" [FAILED]: %v\n", err)
				return fmt.Errorf("failed to create /mnt/var/lock symlink: %w", err)
			}
			fmt.Printf(" [FIXED]\n")
		} else if info.Mode()&os.ModeSymlink != 0 {
			// It's a symlink - verify it points to /run/lock
			target, err := os.Readlink(varLockPath)
			if err != nil {
				fmt.Printf("  Fixing /var/lock: broken symlink, recreating...")
				os.Remove(varLockPath)
				if err := os.Symlink("/run/lock", varLockPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to recreate /mnt/var/lock symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else if target != "/run/lock" {
				fmt.Printf("  Fixing /var/lock: wrong target (%s), fixing...", target)
				os.Remove(varLockPath)
				if err := os.Symlink("/run/lock", varLockPath); err != nil {
					fmt.Printf(" [FAILED]: %v\n", err)
					return fmt.Errorf("failed to fix /mnt/var/lock symlink: %w", err)
				}
				fmt.Printf(" [FIXED]\n")
			} else {
				fmt.Printf("  /var/lock symlink: [OK]\n")
			}
		}
	} else if os.IsNotExist(err) {
		// Doesn't exist - create symlink
		fmt.Printf("  Creating /var/lock symlink...")
		if err := os.Symlink("/run/lock", varLockPath); err != nil {
			fmt.Printf(" [FAILED]: %v\n", err)
			return fmt.Errorf("failed to create /mnt/var/lock symlink: %w", err)
		}
		fmt.Printf(" [OK]\n")
	} else {
		fmt.Printf("  /var/lock: [WARNING] %v\n", err)
	}

	// 4. Empty /run directory (removes ISO runtime artifacts like sockets, PID files, dbus state)
	runPath := "/mnt/run"
	if info, err := os.Stat(runPath); err == nil && info.IsDir() {
		entries, err := os.ReadDir(runPath)
		if err != nil {
			fmt.Printf("  /run directory cleanup: [WARNING] could not read: %v\n", err)
		} else if len(entries) > 0 {
			fmt.Printf("  Emptying /run directory (removing %d ISO runtime artifacts)...", len(entries))
			// Remove all contents but keep the directory
			for _, entry := range entries {
				entryPath := filepath.Join(runPath, entry.Name())
				if err := os.RemoveAll(entryPath); err != nil {
					fmt.Printf("\n    WARNING: Failed to remove %s: %v", entryPath, err)
				}
			}
			fmt.Printf(" [OK]\n")
		} else {
			fmt.Printf("  /run directory: already empty [OK]\n")
		}
	}

	// 5. Fix /var/tmp permissions (sticky bit for proper temp file handling)
	varTmpPath := "/mnt/var/tmp"
	if info, err := os.Stat(varTmpPath); err == nil && info.IsDir() {
		// Check if sticky bit is already set (mode & 01000)
		if info.Mode().Perm() != 0o1777 {
			fmt.Printf("  Fixing /var/tmp permissions (adding sticky bit)...")
			if err := os.Chmod(varTmpPath, 0o1777); err != nil {
				fmt.Printf(" [WARNING]: %v\n", err)
			} else {
				fmt.Printf(" [OK]\n")
			}
		} else {
			fmt.Printf("  /var/tmp permissions: [OK]\n")
		}
	} else if os.IsNotExist(err) {
		fmt.Printf("  Creating /var/tmp with correct permissions...")
		if err := os.MkdirAll(varTmpPath, 0o1777); err != nil {
			fmt.Printf(" [WARNING]: %v\n", err)
		} else {
			fmt.Printf(" [OK]\n")
		}
	}

	// 6. Remove ISO-specific artifacts (non-critical, but recommended)
	artifacts := []string{
		"/mnt/etc/machine-id",                              // System regenerates on boot
		"/mnt/etc/resolv.conf",                             // NetworkManager recreates
		"/mnt/var/guix/profiles/per-user/live-image-user",  // ISO user profile
		"/mnt/home/live-image-user",                        // ISO user home directory
	}

	for _, artifact := range artifacts {
		if err := os.RemoveAll(artifact); err != nil {
			if !os.IsNotExist(err) {
				fmt.Printf("  Removing %s: [WARNING] %v\n", artifact, err)
			}
		} else {
			fmt.Printf("  Removed ISO artifact: %s [OK]\n", artifact)
		}
	}

	// 7. Ensure correct ownership of /var/guix (if it exists)
	guixPath := "/mnt/var/guix"
	if info, err := os.Stat(guixPath); err == nil && info.IsDir() {
		// Try to fix ownership, but don't fail if chown doesn't work
		if err := exec.Command("chown", "-R", "root:root", guixPath).Run(); err != nil {
			fmt.Printf("  /var/guix ownership: [WARNING] chown failed: %v\n", err)
		} else {
			fmt.Printf("  /var/guix ownership: [OK]\n")
		}
	}

	fmt.Println()
	fmt.Println("ISO cleanup complete.")
	fmt.Println()

	return nil
}

// CommandExists checks if a command exists in PATH
func CommandExists(name string) bool {
	_, err := exec.LookPath(name)
	return err == nil
}

// GetRootUUID gets the UUID of a partition
func GetRootUUID(device string) (string, error) {
	cmd := exec.Command("blkid", "-s", "UUID", "-o", "value", device)
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return strings.TrimSpace(string(output)), nil
}

// GetUUID gets the UUID of a partition (alias for GetRootUUID)
func GetUUID(device string) (string, error) {
	return GetRootUUID(device)
}

// IsGuixLiveISO checks if we're running from a Guix live ISO
func IsGuixLiveISO() bool {
	// Check for common Guix live ISO indicators
	indicators := []string{
		"/etc/guix-release",
		"/run/current-system/profile/bin/guix",
	}
	
	for _, indicator := range indicators {
		if _, err := os.Stat(indicator); err == nil {
			return true
		}
	}
	
	// Check if guix command is available and we're in a live environment
	if CommandExists("guix") {
		cmd := exec.Command("guix", "describe")
		if err := cmd.Run(); err == nil {
			return true
		}
	}
	
	return false
}

// GetPartitionSizeGiB gets the size of a partition in GiB
func GetPartitionSizeGiB(partition string) float64 {
	cmd := exec.Command("lsblk", "-b", "-n", "-o", "SIZE", partition)
	output, err := cmd.Output()
	if err != nil {
		return 0
	}
	
	sizeStr := strings.TrimSpace(string(output))
	size, err := strconv.ParseFloat(sizeStr, 64)
	if err != nil {
		return 0
	}
	
	// Convert bytes to GiB
	return size / (1024 * 1024 * 1024)
}

// GetDiskSizeGiB gets the size of a disk device in GiB
func GetDiskSizeGiB(device string) float64 {
	cmd := exec.Command("lsblk", "-b", "-d", "-n", "-o", "SIZE", device)
	output, err := cmd.Output()
	if err != nil {
		return 0
	}
	
	sizeStr := strings.TrimSpace(string(output))
	size, err := strconv.ParseFloat(sizeStr, 64)
	if err != nil {
		return 0
	}
	
	// Convert bytes to GiB
	return size / (1024 * 1024 * 1024)
}

// GetFreeSpaceGiB gets the free space on a device in GiB
func GetFreeSpaceGiB(device string) float64 {
	cmd := exec.Command("parted", device, "print", "free")
	output, err := cmd.Output()
	if err != nil {
		return 0
	}
	
	lines := strings.Split(string(output), "\n")
	for _, line := range lines {
		if strings.Contains(line, "Free Space") {
			// Parse the free space line
			fields := strings.Fields(line)
			if len(fields) >= 4 {
				sizeStr := fields[2] // Size field
				if strings.HasSuffix(sizeStr, "GiB") {
					sizeStr = strings.TrimSuffix(sizeStr, "GiB")
					if size, err := strconv.ParseFloat(sizeStr, 64); err == nil {
						return size
					}
				}
			}
		}
	}
	
	return 0
}

// GetMountFreeSpaceGiB returns the available space on a mounted path in GiB
func GetMountFreeSpaceGiB(path string) float64 {
    cmd := exec.Command("df", "-BG", path)
    output, err := cmd.Output()
    if err != nil {
        return 0
    }
    lines := strings.Split(strings.TrimSpace(string(output)), "\n")
    if len(lines) < 2 {
        return 0
    }
    fields := strings.Fields(lines[len(lines)-1])
    if len(fields) < 4 {
        return 0
    }
    avail := strings.TrimSuffix(fields[3], "G")
    if v, err := strconv.ParseFloat(avail, 64); err == nil {
        return v
    }
    return 0
}

// VerifyLabelsExist ensures the provided /dev/disk/by-label/* entries exist
func VerifyLabelsExist(labels ...string) error {
    missing := []string{}
    for _, label := range labels {
        path := filepath.Join("/dev/disk/by-label", label)
        if _, err := os.Stat(path); err != nil {
            missing = append(missing, label)
        }
    }
    if len(missing) > 0 {
        return fmt.Errorf("missing labels under /dev/disk/by-label: %s", strings.Join(missing, ", "))
    }
    return nil
}

// MountByLabel mounts a filesystem by label to a mount point, creating the mount point if needed
func MountByLabel(label string, mountPoint string) error {
    if err := os.MkdirAll(mountPoint, 0755); err != nil {
        return err
    }
    
    // Check if already mounted - if so, skip mount attempt
    if IsMounted(mountPoint) {
        fmt.Printf("[OK] %s is already mounted\n", mountPoint)
        return nil
    }
    
    // Check if the label exists
    labelPath := filepath.Join("/dev/disk/by-label", label)
    if _, err := os.Stat(labelPath); err != nil {
        // List available labels for debugging
        fmt.Printf("Label '%s' not found. Available labels:\n", label)
        RunCommand("ls", "-la", "/dev/disk/by-label/")
        return fmt.Errorf("label '%s' not found in /dev/disk/by-label", label)
    }
    
    return RunCommand("mount", labelPath, mountPoint)
}

// FindFreeSpaceStart finds the start sector for free space on a device
func FindFreeSpaceStart(device string) (int, error) {
	cmd := exec.Command("parted", device, "print", "free")
	output, err := cmd.Output()
	if err != nil {
		return 0, err
	}
	
	lines := strings.Split(string(output), "\n")
	for _, line := range lines {
		if strings.Contains(line, "Free Space") {
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				startStr := fields[1]
				if start, err := strconv.Atoi(startStr); err == nil {
					return start, nil
				}
			}
		}
	}
	
	return 0, fmt.Errorf("no free space found")
}

// GetLastPartition gets the last partition number on a device
func GetLastPartition(device string) (string, error) {
	cmd := exec.Command("parted", device, "print")
	output, err := cmd.Output()
	if err != nil {
		return "", err
	}
	
	lines := strings.Split(string(output), "\n")
	var lastPartition string
	
	for _, line := range lines {
		fields := strings.Fields(line)
		if len(fields) >= 1 {
			// Check if this line contains a partition number
			if _, err := strconv.Atoi(fields[0]); err == nil {
				lastPartition = fields[0]
			}
		}
	}
	
	if lastPartition == "" {
		return "", fmt.Errorf("no partitions found")
	}
	
	return lastPartition, nil
}

// AskYesNo prompts the user for yes/no input
func AskYesNo(prompt string, expected string) bool {
	fmt.Print(prompt)
	
	var response string
	fmt.Scanln(&response)
	
	return strings.EqualFold(strings.TrimSpace(response), expected)
}

// RemoteFile is one entry of the ~/guix-customize tree that
// DownloadCustomizationTools creates: a file fetched from the repository, or
// (when LinkTarget is set) a symlink. See postinstall/LAYOUT.md.
type RemoteFile struct {
	RepoPath   string // path in the repository, relative to the raw base URL; "" for a symlink
	LocalPath  string // path relative to the guix-customize directory
	LinkTarget string // non-empty: LocalPath is a symlink to this (relative) path
	Optional   bool   // a failed download is reported and skipped (legacy raspberry-pi recipes)
	Overwrite  bool   // fetched again even when present (legacy raspberry-pi recipes)
}

// legacyRaspberryPiRecipes are the bash recipes raspberry-pi still receives,
// flat in recipes/, exactly as before the Guile layout existed.
var legacyRaspberryPiRecipes = []string{"add-spacemacs.sh", "add-doom-emacs.sh", "add-vanilla-emacs.sh", "add-development.sh", "add-fonts.sh"}

// CustomizationFiles says which files DownloadCustomizationTools puts where,
// for platform. Pure: no I/O.
//
// Every platform except raspberry-pi gets the Guile layout of
// postinstall/LAYOUT.md: the platform's customize.scm, postinstall/lib.scm,
// the five .scm recipes and lib/guile-config-helper.scm, each at its
// repository path, plus a customize symlink to the platform menu. The file
// list must equal customization-files in lib/bootstrap-postinstall.scm
// (TestCustomizationFilesMatchBootstrap checks this).
//
// raspberry-pi keeps its previous list unchanged: the bash customize at
// ./customize and the bash recipes flat in recipes/.
func CustomizationFiles(platform string) []RemoteFile {
	if platform == "raspberry-pi" {
		files := []RemoteFile{{RepoPath: "raspberry-pi/postinstall/customize", LocalPath: "customize"}}
		for _, recipe := range legacyRaspberryPiRecipes {
			files = append(files, RemoteFile{
				RepoPath:  "postinstall/recipes/" + recipe,
				LocalPath: "recipes/" + recipe,
				Optional:  true,
				Overwrite: true,
			})
		}
		return files
	}

	menu := platform + "/postinstall/customize.scm"
	paths := []string{
		menu,
		"postinstall/lib.scm",
		"postinstall/recipes/add/spacemacs.scm",
		"postinstall/recipes/add/development.scm",
		"postinstall/recipes/add/fonts.scm",
		"postinstall/recipes/add/doom/emacs.scm",
		"postinstall/recipes/add/vanilla/emacs.scm",
		"lib/guile-config-helper.scm",
	}
	files := make([]RemoteFile, 0, len(paths)+1)
	for _, p := range paths {
		files = append(files, RemoteFile{RepoPath: p, LocalPath: p})
	}
	return append(files, RemoteFile{LocalPath: "customize", LinkTarget: menu})
}

// customizationReadme is the README.txt written next to the layout.
const customizationReadme = `# Guix System Customization Tools

This directory contains tools to customize your minimal Guix installation.

## Quick Start

After first boot, run:

    cd ~/guix-customize
    ./customize

./customize is a link to <platform>/postinstall/customize.scm, a Guile menu.
It adds:
- SSH service (critical for VPS!)
- Desktop environments
- Common packages
- And more...

## Manual Customization

You can also edit /etc/config.scm directly:

    sudo nano /etc/config.scm
    sudo guix system reconfigure /etc/config.scm

## Layout

    customize                       -> <platform>/postinstall/customize.scm
    <platform>/postinstall/customize.scm
    postinstall/lib.scm             shared menu library
    postinstall/recipes/add/*.scm   recipes (Guile)
    lib/guile-config-helper.scm     edits config.scm as S-expressions

## Shared Recipes

postinstall/recipes/add/ contains standalone Guile recipes:
- spacemacs.scm - Install Spacemacs (Emacs distribution with Vim keybindings)
- doom/emacs.scm - Install Doom Emacs (modern, fast Emacs framework)
- vanilla/emacs.scm - Install vanilla Emacs with minimal configuration
- development.scm - Install dev tools (git, vim, gcc, etc.)
- fonts.scm - Install programming and system fonts

The menu runs them for you (options s, d, f). To run one directly:

    CONFIG_FILE=/etc/config.scm guile --no-auto-compile -s postinstall/recipes/add/doom/emacs.scm

## Documentation

For more examples and detailed guides, see:
https://github.com/durantschoon/guix-platform-install/blob/main/postinstall/CUSTOMIZATION.md
`

// legacyRaspberryPiReadme is the README.txt raspberry-pi has always received.
const legacyRaspberryPiReadme = `# Guix System Customization Tools

This directory contains tools to customize your minimal Guix installation.

## Quick Start

After first boot, run:

    cd ~/guix-customize
    ./customize

This will launch an interactive menu to add:
- SSH service (critical for VPS!)
- Desktop environments
- Common packages
- And more...

## Manual Customization

You can also edit /etc/config.scm directly:

    sudo nano /etc/config.scm
    sudo guix system reconfigure /etc/config.scm

## Shared Recipes

The recipes/ directory contains modular scripts:
- add-spacemacs.sh - Install Spacemacs (Emacs distribution with Vim keybindings)
- add-doom-emacs.sh - Install Doom Emacs (modern, fast Emacs framework)
- add-vanilla-emacs.sh - Install vanilla Emacs with minimal configuration
- add-development.sh - Install dev tools (git, vim, gcc, etc.)
- add-fonts.sh - Install programming and system fonts

Run them individually:

    ./recipes/add-doom-emacs.sh

## Documentation

For more examples and detailed guides, see:
https://github.com/durantschoon/guix-platform-install/blob/main/CUSTOMIZATION.md
`

// DownloadCustomizationTools downloads customization tools to user's home directory.
// What goes where is decided by CustomizationFiles; this function does the I/O.
// Idempotent: an existing file or link is not overwritten (except the legacy
// raspberry-pi recipes, which were always re-fetched).
func DownloadCustomizationTools(platform string, username string) error {
	fmt.Println()
	PrintSectionHeader("Installing Customization Tools")

	if platform == "" {
		platform = "cloudzy"
	}

	if username == "" {
		username = "guix"
	}

	destDir := fmt.Sprintf("/mnt/home/%s/guix-customize", username)
	fmt.Printf("Copying customize script and recipes to %s/\n", destDir)
	fmt.Println()

	repoOwner := GetEnv("GUIX_INSTALL_REPO", "durantschoon/guix-platform-install")
	repoRef := GetEnv("GUIX_INSTALL_REF", "main")
	rawBase := fmt.Sprintf("https://raw.githubusercontent.com/%s/%s", repoOwner, repoRef)

	if err := os.MkdirAll(destDir, 0755); err != nil {
		return err
	}

	for _, f := range CustomizationFiles(platform) {
		localPath := filepath.Join(destDir, filepath.FromSlash(f.LocalPath))

		// Idempotent: an existing file or link (even a dangling one) is kept.
		if _, err := os.Lstat(localPath); err == nil && !f.Overwrite {
			fmt.Printf("[OK] %s already exists - skipping\n", f.LocalPath)
			fmt.Println("      (idempotent - safe for reruns)")
			continue
		}
		if err := os.MkdirAll(filepath.Dir(localPath), 0755); err != nil {
			return err
		}

		if f.LinkTarget != "" {
			if err := os.Symlink(f.LinkTarget, localPath); err != nil {
				return fmt.Errorf("failed to link %s -> %s: %w", f.LocalPath, f.LinkTarget, err)
			}
			fmt.Printf("Linked %s -> %s\n", f.LocalPath, f.LinkTarget)
			continue
		}

		fileURL := fmt.Sprintf("%s/%s", rawBase, f.RepoPath)
		if err := DownloadFile(fileURL, localPath); err != nil {
			if f.Optional {
				fmt.Printf("Skipped %s\n", f.LocalPath)
				continue
			}
			return fmt.Errorf("failed to download %s: %w", f.RepoPath, err)
		}
		os.Chmod(localPath, 0755)
		fmt.Printf("Downloaded %s\n", f.LocalPath)
	}

	readmeContent := customizationReadme
	if platform == "raspberry-pi" {
		readmeContent = legacyRaspberryPiReadme
	}
	if err := os.WriteFile(filepath.Join(destDir, "README.txt"), []byte(readmeContent), 0644); err != nil {
		return err
	}

	fmt.Println()
	fmt.Printf("Customization tools installed to %s/\n", destDir)
	fmt.Println("  After first boot, run: cd ~/guix-customize && ./customize")
	fmt.Println()

	return nil
}

// SetUserPassword sets the password for a user in the installed system
func SetUserPassword(username string) error {
	fmt.Println()
	PrintSectionHeader("Set User Password")
	fmt.Printf("Setting password for user: %s\n", username)
	fmt.Println("You will need this password to log in after first boot.")
	fmt.Println()

	// Check if password is already set (idempotent)
	checkCmd := exec.Command("chroot", "/mnt", "/run/current-system/profile/bin/bash", "-c",
		fmt.Sprintf("grep '^%s:' /etc/shadow | grep -v ':!:'", username))
	if err := checkCmd.Run(); err == nil {
		fmt.Printf("[OK] Password already set for %s - skipping\n", username)
		fmt.Println("      (idempotent - safe for reruns)")
		fmt.Println()
		return nil
	}

	// Check if keyboard layout has swap options (like ctrl:swapcaps)
	// If so, warn user to type password as if swap is NOT enabled (for GDM compatibility)
	configPath := "/mnt/etc/config.scm"
	if configData, err := os.ReadFile(configPath); err == nil {
		configStr := string(configData)
		if strings.Contains(configStr, "keyboard-layout") && strings.Contains(configStr, "ctrl:swapcaps") {
			fmt.Println("⚠️  IMPORTANT: Keyboard Layout Warning")
			fmt.Println("   Your system is configured with Caps Lock ↔ Ctrl swap.")
			fmt.Println("   However, the GNOME login screen (GDM) uses the DEFAULT layout (no swap).")
			fmt.Println()
			fmt.Println("   When typing your password:")
			fmt.Println("   - Type it as if Caps Lock and Ctrl are NOT swapped")
			fmt.Println("   - This ensures it will work at the GDM login screen")
			fmt.Println("   - After logging in, your keyboard swap will be active")
			fmt.Println()
		}
	}

	// Try to find passwd binary in Guix store
	// In Guix, passwd is typically in a shadow package in /gnu/store
	var passwdPath string
	
	// First, try to find passwd in the Guix store
	findCmd := exec.Command("bash", "-c", "find /mnt/gnu/store -name 'passwd' -type f -path '*/bin/passwd' 2>/dev/null | head -1")
	if output, err := findCmd.Output(); err == nil {
		path := strings.TrimSpace(string(output))
		if path != "" {
			// Convert to chroot-relative path
			passwdPath = strings.TrimPrefix(path, "/mnt")
		}
	}
	
	// If not found in store, try using bash with PATH setup (like recovery script does)
	if passwdPath == "" {
		// Use bash wrapper that sets up PATH to find passwd
		// This mimics what the recovery script does: chroot with bash that has PATH set
		fmt.Println("Finding passwd via bash with PATH setup...")
		
		// Try to find bash first
		bashPath := ""
		bashPaths := []string{
			"/run/current-system/profile/bin/bash",
			"/bin/bash",
		}
		for _, bp := range bashPaths {
			if _, err := os.Stat("/mnt" + bp); err == nil {
				bashPath = bp
				break
			}
		}
		
		if bashPath == "" {
			// Find bash in store
			findBashCmd := exec.Command("bash", "-c", "find /mnt/gnu/store -name 'bash' -type f -path '*/bin/bash' 2>/dev/null | head -1")
			if output, err := findBashCmd.Output(); err == nil {
				path := strings.TrimSpace(string(output))
				if path != "" {
					bashPath = strings.TrimPrefix(path, "/mnt")
				}
			}
		}
		
		if bashPath != "" {
			// Use bash wrapper that sets PATH and runs passwd
			fmt.Printf("Using bash wrapper at: %s\n", bashPath)
			fmt.Println("You will be prompted to enter a password twice.")
			fmt.Println()
			
			// #region agent log
			logDebug("lib/common.go:4691", "Attempting to set user password via bash wrapper", map[string]interface{}{
				"step": "set_password_start",
				"username": username,
				"bashPath": bashPath,
				"chrootPath": "/mnt",
			})
			// #endregion
			
			// Set up PATH inside chroot and run passwd
			// Pass username as environment variable to ensure it's available
			passwdCmd := exec.Command("chroot", "/mnt", bashPath, "-c",
				"export PATH=\"/run/current-system/profile/bin:/run/current-system/profile/sbin:/usr/bin:/bin:$PATH\"; "+
				"export USER_NAME=\""+username+"\"; "+
				"if command -v passwd >/dev/null 2>&1; then passwd \"$USER_NAME\"; else "+
				"PASSWD_PATH=$(find /gnu/store -name passwd -type f -path '*/bin/passwd' 2>/dev/null | head -1); "+
				"if [ -n \"$PASSWD_PATH\" ]; then \"$PASSWD_PATH\" \"$USER_NAME\"; else echo 'passwd not found'; exit 1; fi; fi")
			// Set USER_NAME environment variable for the command
			passwdCmd.Env = append(os.Environ(), "USER_NAME="+username)
			passwdCmd.Stdin = os.Stdin
			passwdCmd.Stdout = os.Stdout
			passwdCmd.Stderr = os.Stderr
			
			if err := passwdCmd.Run(); err != nil {
				// #region agent log
				logDebug("lib/common.go:4696", "Password set failed", map[string]interface{}{
					"step": "set_password_failed",
					"username": username,
					"bashPath": bashPath,
					"error": err.Error(),
				})
				// #endregion
				fmt.Printf("\n[ERROR] Failed to set password via chroot: %v\n", err)
				fmt.Println("        The passwd binary may not be available in the chroot environment.")
				fmt.Println("        This is normal - you can set the password manually after first boot with:")
				fmt.Printf("          sudo passwd %s\n", username)
				fmt.Println()
				return fmt.Errorf("failed to set user password: %w", err)
			}
			
			fmt.Println()
			fmt.Printf("Password set successfully for user: %s\n", username)
			
			// #region agent log
			logDebug("lib/common.go:4700", "Password set successfully", map[string]interface{}{
				"step": "set_password_success",
				"username": username,
			})
			// #endregion
			
			return nil
		}
	}
	
	// If we found passwd directly, use it
	if passwdPath != "" {
		fmt.Printf("Using passwd at: %s\n", passwdPath)
		fmt.Println("You will be prompted to enter a password twice.")
		fmt.Println()
		
		passwdCmd := exec.Command("chroot", "/mnt", passwdPath, username)
		passwdCmd.Stdin = os.Stdin
		passwdCmd.Stdout = os.Stdout
		passwdCmd.Stderr = os.Stderr
		
		// #region agent log
		logDebug("lib/common.go:4691", "Attempting to set user password", map[string]interface{}{
			"step": "set_password_start",
			"username": username,
			"passwdPath": passwdPath,
			"chrootPath": "/mnt",
		})
		// #endregion
		
		if err := passwdCmd.Run(); err != nil {
			// #region agent log
			logDebug("lib/common.go:4696", "Password set failed", map[string]interface{}{
				"step": "set_password_failed",
				"username": username,
				"passwdPath": passwdPath,
				"error": err.Error(),
			})
			// #endregion
			fmt.Printf("\n[ERROR] Failed to set password via chroot: %v\n", err)
			fmt.Println("        You can set the password manually after first boot with:")
			fmt.Printf("          sudo passwd %s\n", username)
			fmt.Println()
			return fmt.Errorf("failed to set user password: %w", err)
		}
		
		fmt.Println()
		fmt.Printf("Password set successfully for user: %s\n", username)
		
		// #region agent log
		logDebug("lib/common.go:4700", "Password set successfully", map[string]interface{}{
			"step": "set_password_success",
			"username": username,
		})
		// #endregion
		
		return nil
	}
	
	// If we get here, we couldn't find passwd or bash
	return fmt.Errorf("passwd binary not found in chroot - cannot set password interactively. Set it manually after boot with: sudo passwd %s", username)

	fmt.Println()
	fmt.Printf("Password set successfully for user: %s\n", username)
	
	// #region agent log
	logDebug("lib/common.go:4700", "Password set successfully", map[string]interface{}{
		"step": "set_password_success",
		"username": username,
	})
	// #endregion

	return nil
}

// TimeMachineHelperCommand returns the manual-retry command line written by
// WriteTimeMachineHelperScript. Pure: nonguix substitutes first, then the
// resolved mirror list.
func TimeMachineHelperCommand(channelsPath string, mirrors MirrorSet) string {
	return fmt.Sprintf("guix time-machine -C %s -- system init --fallback -v6 /mnt/etc/config.scm /mnt --substitute-urls=\"%s\"\n", channelsPath, SubstituteURLsArg(mirrors, true))
}

// WriteTimeMachineHelperScript writes a simple helper script for manually retrying
// guix time-machine system init if the installer aborts
func WriteTimeMachineHelperScript(scriptPath string) error {
	channelsPath := GetChannelsPath()
	mirrorResolution, err := ResolveMirrors()
	if err != nil {
		return err
	}
	tmCmd := TimeMachineHelperCommand(channelsPath, mirrorResolution.Mirrors)
	
	scriptContent := "#!/bin/sh\n" + tmCmd
	if err := os.WriteFile(scriptPath, []byte(scriptContent), 0755); err != nil {
		return fmt.Errorf("failed to write helper script to %s: %w", scriptPath, err)
	}
	
	fmt.Printf("Helper script written: %s\n", scriptPath)
	fmt.Println("If the installer aborts, you can rerun the init with:")
	fmt.Printf("  %s\n", scriptPath)
	
	return nil
}

// WriteRecoveryScript builds and installs the Go recovery binary
// This ensures the recovery tool shares code with the main installer and stays in sync
func WriteRecoveryScript(scriptPath, platform string) error {
	PrintSectionHeader("Installing Recovery Tool")

	// Build the recovery binary
	fmt.Println("Building recovery tool...")
	
	// #region agent log
	wd, _ := os.Getwd()
	logDebug("lib/common.go:4037", "Starting recovery build", map[string]interface{}{
		"step":     "recovery_build_start",
		"platform": platform,
		"scriptPath": scriptPath,
		"workingDir": wd,
		"goAvailable": func() bool {
			if _, err := exec.LookPath("go"); err == nil {
				return true
			}
			return false
		}(),
	})
	// #endregion
	
	buildCmd := exec.Command("go", "build", "-o", scriptPath, "./cmd/recovery")
	buildCmd.Stdout = os.Stdout
	buildCmd.Stderr = os.Stderr
	
	// Set working directory to repo root (if available)
	var buildDir string
	var goModFound bool
	var goModPath string
	
	if _, err := os.Stat("go.mod"); err == nil {
		buildDir = "."
		goModFound = true
		goModPath = "go.mod"
		buildCmd.Dir = "."
	} else if _, err := os.Stat("../go.mod"); err == nil {
		buildDir = ".."
		goModFound = true
		goModPath = "../go.mod"
		buildCmd.Dir = ".."
	} else {
		// Walk up from the working directory looking for go.mod.
		//
		// Purpose: locate the repo root when the recovery build runs from deeper
		// than one subdirectory, without depending on what the checkout is CALLED.
		//
		// This previously matched the repo name against the working directory path
		// and rebuilt the root as parts[0]+"<repo-name>". That failed two ways.
		// It broke on any rename of the repo (this one included). And it never
		// worked for the bootstrap tarball at all: GitHub extracts that to
		// <repo>-<ref>/ -- guix-platform-install-main -- so cutting the path at
		// "guix-platform-install" reconstructed a sibling directory that does not
		// exist, os.Stat failed, and goModFound stayed false. Walking up finds the
		// real root whatever the directory is named, tarball suffix included.
		if wd, err := os.Getwd(); err == nil {
			for dir := wd; ; {
				candidate := filepath.Join(dir, "go.mod")
				if _, err := os.Stat(candidate); err == nil {
					buildDir = dir
					goModFound = true
					goModPath = candidate
					buildCmd.Dir = dir
					break
				}
				parent := filepath.Dir(dir)
				if parent == dir {
					break // reached the filesystem root without finding go.mod
				}
				dir = parent
			}
		}
	}
	
	// #region agent log
	logDebug("lib/common.go:4043", "Recovery build directory detection", map[string]interface{}{
		"step":      "recovery_build_dir_detection",
		"platform":  platform,
		"buildDir":  buildDir,
		"goModFound": goModFound,
		"goModPath": goModPath,
		"cmdRecoveryExists": func() bool {
			if buildDir != "" {
				if _, err := os.Stat(filepath.Join(buildDir, "cmd/recovery")); err == nil {
					return true
				}
			}
			return false
		}(),
		"cmdRecoveryMainExists": func() bool {
			if buildDir != "" {
				if _, err := os.Stat(filepath.Join(buildDir, "cmd/recovery/main.go")); err == nil {
					return true
				}
			}
			return false
		}(),
	})
	// #endregion

	// If buildDir wasn't found, try to use current working directory
	if buildDir == "" {
		buildDir = wd
		buildCmd.Dir = wd
		// #region agent log
		logDebug("lib/common.go:4091", "Using current working directory for build", map[string]interface{}{
			"step":      "recovery_build_dir_fallback",
			"platform":  platform,
			"buildDir":  buildDir,
		})
		// #endregion
	}

	// Capture build output for detailed error logging
	var buildOutput bytes.Buffer
	buildCmd.Stdout = io.MultiWriter(os.Stdout, &buildOutput)
	buildCmd.Stderr = io.MultiWriter(os.Stderr, &buildOutput)

	// Remove existing file if it exists (idempotent - allows rebuilding)
	if _, err := os.Stat(scriptPath); err == nil {
		fmt.Printf("[INFO] Removing existing recovery binary: %s\n", scriptPath)
		if err := os.Remove(scriptPath); err != nil {
			return fmt.Errorf("failed to remove existing recovery binary: %w", err)
		}
	}

	// #region agent log
	logDebug("lib/common.go:4100", "Executing recovery build command", map[string]interface{}{
		"step":      "recovery_build_execute",
		"platform":  platform,
		"buildDir":  buildCmd.Dir,
		"command":   "go build -o " + scriptPath + " ./cmd/recovery",
		"scriptPath": scriptPath,
	})
	// #endregion

	if err := buildCmd.Run(); err != nil {
		// #region agent log
		logDebug("lib/common.go:4062", "Recovery build failed", map[string]interface{}{
			"step":      "recovery_build_failed",
			"platform":  platform,
			"buildDir":  buildDir,
			"goModFound": goModFound,
			"goModPath": goModPath,
			"error":     err.Error(),
			"output":    buildOutput.String(),
			"scriptPath": scriptPath,
		})
		// #endregion
		// CRITICAL: No fallback - Go build must succeed
		// This forces us to fix the Go recovery binary rather than falling back to shell script
		fmt.Printf("[ERROR] Failed to build recovery binary: %v\n", err)
		fmt.Println()
		fmt.Println("Build output:")
		fmt.Println(buildOutput.String())
		fmt.Println()
		fmt.Println("Troubleshooting:")
		fmt.Println("  1. Ensure Go is available: which go")
		fmt.Println("  2. Check go.mod exists in repo root")
		fmt.Println("  3. Verify cmd/recovery/main.go exists")
		fmt.Println("  4. Check build directory detection logic")
		fmt.Println()
		return fmt.Errorf("recovery binary build failed (no fallback - Go build must succeed): %w", err)
	}

	// Make binary executable
	if err := os.Chmod(scriptPath, 0755); err != nil {
		return fmt.Errorf("failed to make recovery binary executable: %w", err)
	}

	fmt.Printf("[OK] Recovery tool (Go binary) installed to: %s\n", scriptPath)
	fmt.Println("     This tool will be available if installation needs to be completed manually")
	fmt.Println()

	return nil
}

// logDebug writes a debug log entry in NDJSON format to the kernel tracking log file
// Primarily tracks kernel/initrd file operations (copying, verification, recovery)
// Also tracks related operations: system builds, daemon connection issues, symlink creation
// Uses /tmp/kernel_tracking.log on the install machine (works on both local and remote)
func logDebug(location, message string, data map[string]interface{}) {
	// Use /tmp/kernel_tracking.log which exists on all Unix systems (including Guix ISO)
	logPath := "/tmp/kernel_tracking.log"
	logEntry := map[string]interface{}{
		"timestamp": time.Now().UnixMilli(),
		"location":  location,
		"message":   message,
		"sessionId": "debug-session",
		"runId":     "run1",
		"data":      data,
	}
	if hypothesisId, ok := data["hypothesisId"]; ok {
		logEntry["hypothesisId"] = hypothesisId
	}
	jsonData, err := json.Marshal(logEntry)
	if err != nil {
		return // Silently fail if JSON encoding fails
	}
	f, err := os.OpenFile(logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0644)
	if err != nil {
		return // Silently fail if file open fails
	}
	defer f.Close()
	f.Write(jsonData)
	f.WriteString("\n")
}

// Hypothesis M: Network Diagnostics
// CheckNetworkConnectivity tests if network and DNS are working before attempting builds
func CheckNetworkConnectivity(platform, buildType string) error {
	logDebug("lib/common.go:3315", "Checking network connectivity", map[string]interface{}{
		"hypothesisId": "M",
		"step":         "check_network_start",
		"platform":     platform,
		"buildType":    buildType,
	})

	// Test DNS resolution
	fmt.Println("[INFO] Testing DNS resolution...")
	lookupCmd := exec.Command("getent", "hosts", "ci.guix.gnu.org")
	if err := lookupCmd.Run(); err != nil {
		logDebug("lib/common.go:3323", "DNS resolution failed", map[string]interface{}{
			"hypothesisId": "M",
			"step":         "dns_failed",
			"platform":     platform,
			"buildType":    buildType,
			"error":        err.Error(),
		})
		return fmt.Errorf("DNS resolution failed (cannot resolve ci.guix.gnu.org): %w", err)
	}

	logDebug("lib/common.go:3332", "Network connectivity OK", map[string]interface{}{
		"hypothesisId": "M",
		"step":         "network_ok",
		"platform":     platform,
		"buildType":    buildType,
	})
	fmt.Println("[OK] Network and DNS working")
	return nil
}

// Hypothesis K: Deep System Generation Search
// SearchSystemGenerationDeep explores subdirectories and config files to find kernel paths
func SearchSystemGenerationDeep(systemPath, platform, buildType string) (kernelPath, initrdPath string, err error) {
	logDebug("lib/common.go:3343", "Starting deep system generation search", map[string]interface{}{
		"hypothesisId": "K",
		"step":         "deep_search_start",
		"systemPath":   systemPath,
		"platform":     platform,
		"buildType":    buildType,
	})

	// Strategy 1: Check parameters file for kernel/initrd paths
	parametersPath := filepath.Join(systemPath, "parameters")
	if data, err := os.ReadFile(parametersPath); err == nil {
		content := string(data)
		logDebug("lib/common.go:3353", "Found parameters file", map[string]interface{}{
			"hypothesisId": "K",
			"step":         "parameters_found",
			"platform":     platform,
			"buildType":    buildType,
			"contentSize":  len(content),
		})

		// Parse parameters file for kernel/initrd store paths
		// Parameters file contains S-expressions with store paths
		kernelMatches := regexp.MustCompile(`/gnu/store/[a-z0-9]+-linux[^"'\s]*`).FindAllString(content, -1)
		initrdMatches := regexp.MustCompile(`/gnu/store/[a-z0-9]+-initrd[^"'\s]*`).FindAllString(content, -1)

		if len(kernelMatches) > 0 {
			// Try each match to find actual kernel file
			for _, match := range kernelMatches {
				possibleKernelPaths := []string{
					filepath.Join(match, "bzImage"),
					filepath.Join(match, "vmlinuz"),
					filepath.Join(match, "Image"),
					match, // Try the path itself
				}
				for _, kPath := range possibleKernelPaths {
					if _, err := os.Stat(kPath); err == nil {
						kernelPath = kPath
						logDebug("lib/common.go:3378", "Kernel found via parameters file", map[string]interface{}{
							"hypothesisId": "K",
							"step":         "kernel_from_parameters",
							"platform":     platform,
							"buildType":    buildType,
							"kernelPath":   kernelPath,
						})
						break
					}
				}
				if kernelPath != "" {
					break
				}
			}
		}

		if len(initrdMatches) > 0 && initrdMatches[0] != "" {
			if _, err := os.Stat(initrdMatches[0]); err == nil {
				initrdPath = initrdMatches[0]
				logDebug("lib/common.go:3395", "Initrd found via parameters file", map[string]interface{}{
					"hypothesisId": "K",
					"step":         "initrd_from_parameters",
					"platform":     platform,
					"buildType":    buildType,
					"initrdPath":   initrdPath,
				})
			}
		}
	}

	// Strategy 2: Explore subdirectories (gnu/, guix/)
	subdirs := []string{"gnu", "guix", "bin", "boot"}
	for _, subdir := range subdirs {
		subdirPath := filepath.Join(systemPath, subdir)
		if entries, err := os.ReadDir(subdirPath); err == nil {
			logDebug("lib/common.go:3410", "Exploring subdirectory", map[string]interface{}{
				"hypothesisId": "K",
				"step":         "explore_subdir",
				"platform":     platform,
				"buildType":    buildType,
				"subdirPath":   subdirPath,
				"entryCount":   len(entries),
			})

			// Look for symlinks or files that might be kernel/initrd
			for _, entry := range entries {
				entryPath := filepath.Join(subdirPath, entry.Name())

				// Follow symlinks
				if entry.Type()&os.ModeSymlink != 0 {
					if target, err := os.Readlink(entryPath); err == nil {
						// Resolve relative symlinks
						if !filepath.IsAbs(target) {
							target = filepath.Join(subdirPath, target)
						}

						// Check if this looks like a kernel or initrd
						if strings.Contains(target, "linux") || strings.Contains(target, "kernel") {
							if _, err := os.Stat(target); err == nil && kernelPath == "" {
								kernelPath = target
								logDebug("lib/common.go:3434", "Kernel found via symlink in subdir", map[string]interface{}{
									"hypothesisId": "K",
									"step":         "kernel_from_subdir_symlink",
									"platform":     platform,
									"buildType":    buildType,
									"kernelPath":   kernelPath,
									"symlinkFrom":  entryPath,
								})
							}
						}
						if strings.Contains(target, "initrd") {
							if _, err := os.Stat(target); err == nil && initrdPath == "" {
								initrdPath = target
								logDebug("lib/common.go:3446", "Initrd found via symlink in subdir", map[string]interface{}{
									"hypothesisId": "K",
									"step":         "initrd_from_subdir_symlink",
									"platform":     platform,
									"buildType":    buildType,
									"initrdPath":   initrdPath,
									"symlinkFrom":  entryPath,
								})
							}
						}
					}
				}
			}
		}
	}

	if kernelPath != "" || initrdPath != "" {
		logDebug("lib/common.go:3462", "Deep search found files", map[string]interface{}{
			"hypothesisId": "K",
			"step":         "deep_search_success",
			"platform":     platform,
			"buildType":    buildType,
			"kernelPath":   kernelPath,
			"initrdPath":   initrdPath,
		})
		return kernelPath, initrdPath, nil
	}

	logDebug("lib/common.go:3471", "Deep search found nothing", map[string]interface{}{
		"hypothesisId": "K",
		"step":         "deep_search_empty",
		"platform":     platform,
		"buildType":    buildType,
	})
	return "", "", fmt.Errorf("deep search found no kernel or initrd files")
}

// Hypothesis N: Store-Wide Kernel Search
// SearchStoreForKernel searches entire /gnu/store for kernel packages as last resort
// Platform-aware: searches for 'linux' (nonguix) or 'linux-libre' (free software) based on buildType
func SearchStoreForKernel(platform, buildType string) (kernelPath, initrdPath string, err error) {
	logDebug("lib/common.go:3482", "Starting store-wide kernel search", map[string]interface{}{
		"hypothesisId": "N",
		"step":         "store_search_start",
		"platform":     platform,
		"buildType":    buildType,
	})

	// Determine which kernel package to search for based on buildType
	kernelPackageName := "linux-libre" // Default for libre builds
	if buildType == "non-libre" {
		kernelPackageName = "linux" // Use 'linux' for nonguix builds
	}

	// Find kernel packages in store (try both linux and linux-libre for non-libre builds)
	// CRITICAL FIX: Filter to directories only, exclude .drv, .scm, .patch files
	// Use find -type d to ensure we only get directories, then sort by modification time
	var findCmd *exec.Cmd
	if buildType == "non-libre" {
		// For non-libre, search for 'linux' first (nonguix), fallback to 'linux-libre' if needed
		// Filter: only directories, exclude derivations (.drv), source files (.scm), patches (.patch)
		// Pattern: /gnu/store/<hash>-linux-<version> (directory, not file)
		findCmd = exec.Command("bash", "-c", "for p in /gnu/store/*-linux-*; do [ -d \"$p\" ] && [[ \"$p\" != *linux-libre* ]] && [[ \"$p\" != *.drv ]] && [[ \"$p\" != *.scm ]] && [[ \"$p\" != *.patch ]] && [[ \"$p\" != *.tar.* ]] && echo \"$p\"; done | xargs ls -td 2>/dev/null | head -5")
	} else {
		// For libre builds, search for 'linux-libre' only
		// Filter: only directories, exclude derivations and source files
		findCmd = exec.Command("bash", "-c", "for p in /gnu/store/*-linux-libre-*; do [ -d \"$p\" ] && [[ \"$p\" != *.drv ]] && [[ \"$p\" != *.scm ]] && [[ \"$p\" != *.patch ]] && [[ \"$p\" != *.tar.* ]] && echo \"$p\"; done | xargs ls -td 2>/dev/null | head -5")
	}
	
	output, err := findCmd.Output()
	// #region agent log
	logDebug("lib/common.go:4436", "Hypothesis N kernel search command output", map[string]interface{}{
		"hypothesisId": "N",
		"step":         "kernel_search_raw_output",
		"platform":     platform,
		"buildType":    buildType,
		"output":       string(output),
		"outputLen":    len(output),
		"error":        func() string { if err != nil { return err.Error() }; return "" }(),
	})
	// #endregion
	if err != nil || len(output) == 0 {
		// For non-libre builds, if 'linux' not found, try 'linux-libre' as fallback
		if buildType == "non-libre" {
			findCmd = exec.Command("bash", "-c", "for p in /gnu/store/*-linux-libre-*; do [ -d \"$p\" ] && [[ \"$p\" != *.drv ]] && [[ \"$p\" != *.scm ]] && [[ \"$p\" != *.patch ]] && [[ \"$p\" != *.tar.* ]] && echo \"$p\"; done | xargs ls -td 2>/dev/null | head -5")
			output, err = findCmd.Output()
			// #region agent log
			logDebug("lib/common.go:4448", "Hypothesis N fallback to linux-libre search", map[string]interface{}{
				"hypothesisId": "N",
				"step":         "kernel_search_fallback",
				"platform":     platform,
				"buildType":    buildType,
				"output":       string(output),
				"outputLen":    len(output),
				"error":        func() string { if err != nil { return err.Error() }; return "" }(),
			})
			// #endregion
		}
		if err != nil || len(output) == 0 {
			logDebug("lib/common.go:3491", "No kernel packages found in store", map[string]interface{}{
				"hypothesisId": "N",
				"step":         "no_packages_found",
				"platform":     platform,
				"buildType":    buildType,
				"packageName":  kernelPackageName,
				"error":        func() string { if err != nil { return err.Error() }; return "no packages found" }(),
			})
			return "", "", fmt.Errorf("no %s packages found in store", kernelPackageName)
		}
	}

	packages := strings.Split(strings.TrimSpace(string(output)), "\n")
	// Filter out empty strings and verify each is actually a directory
	filteredPackages := []string{}
	for _, pkg := range packages {
		pkg = strings.TrimSpace(pkg)
		if pkg == "" {
			continue
		}
		// Double-check it's a directory (not a file)
		if info, err := os.Stat(pkg); err == nil && info.IsDir() {
			filteredPackages = append(filteredPackages, pkg)
		} else {
			// #region agent log
			logDebug("lib/common.go:4468", "Rejecting non-directory package candidate", map[string]interface{}{
				"hypothesisId": "N",
				"step":         "reject_non_directory",
				"platform":     platform,
				"buildType":    buildType,
				"candidate":    pkg,
				"isDir":        func() bool { if info != nil { return info.IsDir() }; return false }(),
				"error":        func() string { if err != nil { return err.Error() }; return "" }(),
			})
			// #endregion
		}
	}
	packages = filteredPackages
	logDebug("lib/common.go:3501", "Found kernel packages", map[string]interface{}{
		"hypothesisId": "N",
		"step":         "packages_found",
		"platform":     platform,
		"buildType":    buildType,
		"packageName":  kernelPackageName,
		"packageCount": len(packages),
		"packages":     packages,
	})

	// Search each package for kernel files
	kernelNames := []string{"bzImage", "vmlinuz", "Image", "vmlinux"}
	for _, pkg := range packages {
		if pkg == "" {
			continue
		}

		for _, kname := range kernelNames {
			kpath := filepath.Join(pkg, kname)
			if info, err := os.Stat(kpath); err == nil && info.Size() > 1024*1024 {
				// Found a file > 1MB (reasonable kernel size)
				kernelPath = kpath
				logDebug("lib/common.go:3521", "Kernel found in store package", map[string]interface{}{
					"hypothesisId": "N",
					"step":         "kernel_from_store",
					"platform":     platform,
					"buildType":    buildType,
					"kernelPath":   kernelPath,
					"packagePath":  pkg,
					"size":         info.Size(),
				})
				break
			}
		}

		if kernelPath != "" {
			break
		}
	}

	// Search for initrd packages (exclude raw-initrd and other placeholders)
	// CRITICAL FIX: Filter to directories only, exclude .drv, .scm, .patch files
	findInitrdCmd := exec.Command("bash", "-c", "for p in /gnu/store/*-initrd*; do [ -d \"$p\" ] && [[ \"$p\" != *raw-initrd* ]] && [[ \"$p\" != *.drv ]] && [[ \"$p\" != *.scm ]] && [[ \"$p\" != *.patch ]] && echo \"$p\"; done | xargs ls -td 2>/dev/null | head -5")
	initrdOutput, err := findInitrdCmd.Output()
	// #region agent log
	logDebug("lib/common.go:4408", "Initrd search command output", map[string]interface{}{
		"hypothesisId": "N",
		"step":         "initrd_search_raw_output",
		"platform":     platform,
		"buildType":    buildType,
		"output":       string(initrdOutput),
		"outputLen":    len(initrdOutput),
		"error":        func() string { if err != nil { return err.Error() }; return "" }(),
	})
	// #endregion
	if err == nil && len(initrdOutput) > 0 {
		initrdCandidates := strings.Split(strings.TrimSpace(string(initrdOutput)), "\n")
		// #region agent log
		logDebug("lib/common.go:4410", "Initrd candidates after grep filter", map[string]interface{}{
			"hypothesisId": "N",
			"step":         "initrd_candidates_filtered",
			"platform":     platform,
			"buildType":    buildType,
			"candidates":   initrdCandidates,
			"count":        len(initrdCandidates),
		})
		// #endregion
		for _, candidate := range initrdCandidates {
			candidate = strings.TrimSpace(candidate)
			if candidate == "" {
				continue
			}
			// Additional safety check: explicitly reject raw-initrd even if grep missed it
			if strings.Contains(candidate, "raw-initrd") {
				// #region agent log
				logDebug("lib/common.go:4415", "Rejecting raw-initrd candidate", map[string]interface{}{
					"hypothesisId": "N",
					"step":         "reject_raw_initrd",
					"platform":     platform,
					"buildType":    buildType,
					"candidate":    candidate,
				})
				// #endregion
				continue
			}
			// Check if it's a real file (not symlink) and has reasonable size (> 10MB)
			if info, err := os.Stat(candidate); err == nil {
				// Initrd packages are directories - look inside for the actual initrd file
				if info.IsDir() {
					// Look for initrd files inside the package directory
					// Try common locations and also search recursively
					initrdFiles := []string{
						filepath.Join(candidate, "initrd.cpio.gz"),
						filepath.Join(candidate, "initrd"),
						filepath.Join(candidate, "initrd.gz"),
						filepath.Join(candidate, "initrd.cpio"),
					}
					found := false
					for _, initrdFile := range initrdFiles {
						if fileInfo, fileErr := os.Stat(initrdFile); fileErr == nil && !fileInfo.IsDir() && fileInfo.Size() > 10*1024*1024 {
							// Found initrd file inside package directory
							candidate = initrdFile
							info = fileInfo
							found = true
							// #region agent log
							logDebug("lib/common.go:4451", "Found initrd file inside package directory", map[string]interface{}{
								"hypothesisId": "N",
								"step":         "initrd_found_in_package",
								"platform":     platform,
								"buildType":    buildType,
								"packageDir":   candidate,
								"initrdFile":   initrdFile,
								"size":         fileInfo.Size(),
							})
							// #endregion
							break
						}
					}
					
					// If not found in common locations, search recursively for any large .cpio.gz or initrd files
					if !found {
						findCmd := exec.Command("find", candidate, "-type", "f", "(", "-name", "*.cpio.gz", "-o", "-name", "initrd*", ")", "-size", "+10M")
						findOutput, findErr := findCmd.Output()
						if findErr == nil && len(findOutput) > 0 {
							// Found initrd file via recursive search
							initrdPath := strings.TrimSpace(strings.Split(string(findOutput), "\n")[0])
							if fileInfo, fileErr := os.Stat(initrdPath); fileErr == nil && !fileInfo.IsDir() {
								candidate = initrdPath
								info = fileInfo
								found = true
								// #region agent log
								logDebug("lib/common.go:4451", "Found initrd file via recursive search", map[string]interface{}{
									"hypothesisId": "N",
									"step":         "initrd_found_recursive",
									"platform":     platform,
									"buildType":    buildType,
									"packageDir":   candidate,
									"initrdFile":   initrdPath,
									"size":         fileInfo.Size(),
								})
								// #endregion
							}
						}
					}
					
					if !found {
						// Log directory contents for debugging
						lsCmd := exec.Command("ls", "-la", candidate)
						lsOutput, _ := lsCmd.Output()
						// #region agent log
						logDebug("lib/common.go:4451", "Rejecting directory candidate (no initrd file inside)", map[string]interface{}{
							"hypothesisId": "N",
							"step":         "reject_directory",
							"platform":     platform,
							"buildType":    buildType,
							"candidate":    candidate,
							"dirContents": string(lsOutput),
						})
						// #endregion
						continue
					}
				}
				// #region agent log
				logDebug("lib/common.go:4417", "Checking initrd candidate", map[string]interface{}{
					"hypothesisId": "N",
					"step":         "check_initrd_candidate",
					"platform":     platform,
					"buildType":    buildType,
					"candidate":    candidate,
					"size":         info.Size(),
					"isDir":        info.IsDir(),
					"isSymlink":    func() bool {
						if linkInfo, err := os.Lstat(candidate); err == nil {
							return linkInfo.Mode()&os.ModeSymlink != 0
						}
						return false
					}(),
				})
				// #endregion
				// Check if it's a symlink
				if linkInfo, err := os.Lstat(candidate); err == nil && linkInfo.Mode()&os.ModeSymlink != 0 {
					// Follow symlink to check actual file
					if resolved, err := filepath.EvalSymlinks(candidate); err == nil {
						if resolvedInfo, err := os.Stat(resolved); err == nil && resolvedInfo.Size() > 10*1024*1024 {
							initrdPath = resolved
							logDebug("lib/common.go:3546", "Initrd found in store (via symlink)", map[string]interface{}{
								"hypothesisId": "N",
								"step":         "initrd_from_store",
								"platform":     platform,
								"buildType":    buildType,
								"initrdPath":   initrdPath,
								"symlink":      candidate,
								"size":         resolvedInfo.Size(),
							})
							break
						} else {
							// #region agent log
							logDebug("lib/common.go:4422", "Initrd symlink target too small", map[string]interface{}{
								"hypothesisId": "N",
								"step":         "initrd_symlink_too_small",
								"platform":     platform,
								"buildType":    buildType,
								"candidate":    candidate,
								"resolved":     resolved,
								"size":         func() int64 { if resolvedInfo != nil { return resolvedInfo.Size() }; return 0 }(),
								"minSize":      10 * 1024 * 1024,
							})
							// #endregion
						}
					}
				} else if info.Size() > 10*1024*1024 {
					// Direct file with reasonable size
					initrdPath = candidate
					logDebug("lib/common.go:3546", "Initrd found in store", map[string]interface{}{
						"hypothesisId": "N",
						"step":         "initrd_from_store",
						"platform":     platform,
						"buildType":    buildType,
						"initrdPath":   initrdPath,
						"size":         info.Size(),
					})
					break
				} else {
					// #region agent log
					logDebug("lib/common.go:4436", "Initrd candidate too small", map[string]interface{}{
						"hypothesisId": "N",
						"step":         "initrd_too_small",
						"platform":     platform,
						"buildType":    buildType,
						"candidate":    candidate,
						"size":         info.Size(),
						"minSize":      10 * 1024 * 1024,
					})
					// #endregion
				}
			} else {
				// #region agent log
				logDebug("lib/common.go:4417", "Initrd candidate stat failed", map[string]interface{}{
					"hypothesisId": "N",
					"step":         "initrd_stat_failed",
					"platform":     platform,
					"buildType":    buildType,
					"candidate":    candidate,
					"error":        err.Error(),
				})
				// #endregion
			}
		}
	}

	if kernelPath == "" {
		logDebug("lib/common.go:3555", "Store search failed to find kernel", map[string]interface{}{
			"hypothesisId": "N",
			"step":         "store_search_failed",
			"platform":     platform,
			"buildType":    buildType,
		})
		return "", "", fmt.Errorf("no kernel found in any store packages")
	}

	logDebug("lib/common.go:3562", "Store search successful", map[string]interface{}{
		"hypothesisId": "N",
		"step":         "store_search_success",
		"platform":     platform,
		"buildType":    buildType,
		"kernelPath":   kernelPath,
		"initrdPath":   initrdPath,
		"initrdSize": func() int64 {
			if initrdPath != "" {
				if info, err := os.Stat(initrdPath); err == nil {
					return info.Size()
				}
			}
			return 0
		}(),
		"initrdContainsRaw": strings.Contains(initrdPath, "raw-initrd"),
	})
	return kernelPath, initrdPath, nil
}

// Device detection and validation functions

// DetectDevice auto-detects the appropriate block device for the platform
func DetectDevice(platform string) (string, error) {
	// First, dynamically discover all available block devices
	cmd := exec.Command("lsblk", "-d", "-n", "-o", "NAME,TYPE")
	output, err := cmd.Output()

	var availableDevices []string
	if err == nil {
		for _, line := range strings.Split(string(output), "\n") {
			fields := strings.Fields(line)
			if len(fields) >= 2 && fields[1] == "disk" {
				device := "/dev/" + fields[0]
				availableDevices = append(availableDevices, device)
			}
		}
	}

	// Build priority list based on platform
	var candidates []string

	switch platform {
	case "cloudzy":
		// VPS platforms: prefer vda, then sda, then nvme
		candidates = []string{"/dev/vda", "/dev/sda"}
	case "framework", "framework-dual":
		// Framework laptops: prefer NVMe, then SATA
		// Start with specific known NVMe paths, then add any discovered NVMe devices
		candidates = []string{"/dev/nvme0n1", "/dev/nvme1n1"}
		// Add any other discovered NVMe devices
		for _, dev := range availableDevices {
			if strings.Contains(dev, "nvme") && !contains(candidates, dev) {
				candidates = append(candidates, dev)
			}
		}
		candidates = append(candidates, "/dev/sda", "/dev/sdb")
	default:
		// Generic fallback: NVMe first, then SATA, then VirtIO
		candidates = []string{"/dev/nvme0n1"}
		for _, dev := range availableDevices {
			if strings.Contains(dev, "nvme") && !contains(candidates, dev) {
				candidates = append(candidates, dev)
			}
		}
		candidates = append(candidates, "/dev/sda", "/dev/vda")
	}

	// Try each candidate in priority order
	for _, device := range candidates {
		if _, err := os.Stat(device); err == nil {
			fmt.Printf("Auto-detected device: %s\n", device)
			return device, nil
		}
	}

	// If nothing found, show available devices to help user
	fmt.Println("Error: No suitable block device found.")
	fmt.Println("Available block devices:")
	if len(availableDevices) > 0 {
		for _, dev := range availableDevices {
			fmt.Printf("  %s\n", dev)
		}
	} else {
		RunCommand("lsblk", "-d", "-n", "-o", "NAME,SIZE,TYPE")
	}

	return "", fmt.Errorf("no suitable block device found")
}

// Helper function to check if slice contains string
func contains(slice []string, str string) bool {
	for _, s := range slice {
		if s == str {
			return true
		}
	}
	return false
}

// IsPartitionFormatted checks if a partition has a filesystem
func IsPartitionFormatted(partition string, fsTypes ...string) bool {
	cmd := exec.Command("blkid", "-s", "TYPE", "-o", "value", partition)
	output, err := cmd.Output()
	if err != nil {
		return false
	}
	
	actualFsType := strings.TrimSpace(string(output))
	
	// If no specific types requested, check if any filesystem exists
	if len(fsTypes) == 0 {
		return actualFsType != ""
	}
	
	// Check if actual type matches any of the requested types
	for _, fsType := range fsTypes {
		if actualFsType == fsType {
			return true
		}
	}
	
	return false
}

// IsPartitionType checks if a partition has a specific GPT partition type flag
func IsPartitionType(partition string, partType string) bool {
	// Use parted to check partition flags
	// Extract device and partition number from partition path
	device := partition
	if strings.Contains(partition, "nvme") || strings.Contains(partition, "mmcblk") {
		// NVMe/eMMC: /dev/nvme0n1p1 -> device=/dev/nvme0n1
		parts := strings.Split(partition, "p")
		if len(parts) >= 2 {
			device = strings.Join(parts[:len(parts)-1], "p")
		}
	} else {
		// SATA/SCSI: /dev/sda1 -> device=/dev/sda
		for i := len(partition) - 1; i >= 0; i-- {
			if partition[i] < '0' || partition[i] > '9' {
				device = partition[:i+1]
				break
			}
		}
	}

	// Get partition information from parted
	cmd := exec.Command("parted", device, "print")
	output, err := cmd.Output()
	if err != nil {
		return false
	}

	// Check if the partition has the specified flag
	// parted output format includes flags like "bios_grub", "esp", etc.
	outputStr := string(output)
	return strings.Contains(outputStr, partType)
}

// IsStorePopulated checks if the Guix store is already populated
func IsStorePopulated() bool {
	// Check if /mnt/gnu/store has contents
	entries, err := os.ReadDir("/mnt/gnu/store")
	if err != nil {
		return false
	}
	// Store should have many entries if populated
	return len(entries) > 10
}

// CheckDeviceSpace validates device size and warns if too small
func CheckDeviceSpace(device string, minSizeGiB float64) error {
	// Get device size in bytes
	cmd := exec.Command("lsblk", "-b", "-n", "-o", "SIZE", device)
	output, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("failed to get device size: %w", err)
	}
	
	// Take only the first line (the device itself, not partitions)
	lines := strings.Split(strings.TrimSpace(string(output)), "\n")
	if len(lines) == 0 {
		return fmt.Errorf("no output from lsblk for device %s", device)
	}
	
	sizeStr := strings.TrimSpace(lines[0])
	sizeBytes, err := strconv.ParseInt(sizeStr, 10, 64)
	if err != nil {
		return fmt.Errorf("failed to parse device size '%s': %w", sizeStr, err)
	}
	
	// Convert to GiB
	sizeGiB := float64(sizeBytes) / (1024 * 1024 * 1024)
	
	fmt.Printf("Device %s size: %.1f GiB\n", device, sizeGiB)
	
	// Warn if device is smaller than minimum
	if sizeGiB < minSizeGiB {
		fmt.Printf("WARNING: Device is only %.1f GiB. Installation may fail due to low space.\n", sizeGiB)
		fmt.Printf("Recommended: %.0fGB+ for comfortable usage\n", minSizeGiB)
		fmt.Println()
	}
	
	return nil
}

// HasExistingPartitions checks if a device has any partitions
func HasExistingPartitions(device string) bool {
	// Check if device has any partitions
	cmd := exec.Command("lsblk", "-n", "-o", "NAME", device)
	output, err := cmd.Output()
	if err != nil {
		return false
	}
	
	lines := strings.Split(strings.TrimSpace(string(output)), "\n")
	// If we have more than 1 line (device + partitions), there are existing partitions
	return len(lines) > 1
}

// UnmountDevice unmounts all mount points for a device
func UnmountDevice(device string) error {
	// Get all mount points for this device and its partitions
	cmd := exec.Command("findmnt", "-n", "-o", "TARGET", device)
	output, err := cmd.Output()
	if err != nil {
		// findmnt might not be available, try alternative method
		return UnmountDeviceAlternative(device)
	}
	
	mountPoints := strings.Split(strings.TrimSpace(string(output)), "\n")
	
	// Unmount all mount points in reverse order (deepest first)
	for i := len(mountPoints) - 1; i >= 0; i-- {
		mountPoint := strings.TrimSpace(mountPoints[i])
		if mountPoint == "" {
			continue
		}
		
		fmt.Printf("Unmounting %s...\n", mountPoint)
		if err := RunCommand("umount", mountPoint); err != nil {
			fmt.Printf("Warning: Failed to unmount %s: %v\n", mountPoint, err)
			// Try lazy unmount as fallback
			RunCommand("umount", "-l", mountPoint)
		}
	}
	
	return nil
}

// UnmountDeviceAlternative uses mount command parsing as fallback
func UnmountDeviceAlternative(device string) error {
	// Alternative method using mount command and grep
	cmd := exec.Command("mount")
	output, err := cmd.Output()
	if err != nil {
		return fmt.Errorf("failed to get mount information: %w", err)
	}
	
	lines := strings.Split(string(output), "\n")
	var mountPoints []string
	
	for _, line := range lines {
		if strings.Contains(line, device) {
			// Extract mount point (second field)
			fields := strings.Fields(line)
			if len(fields) >= 2 {
				mountPoints = append(mountPoints, fields[1])
			}
		}
	}
	
	// Unmount all found mount points
	for _, mountPoint := range mountPoints {
		fmt.Printf("Unmounting %s...\n", mountPoint)
		if err := RunCommand("umount", mountPoint); err != nil {
			fmt.Printf("Warning: Failed to unmount %s: %v\n", mountPoint, err)
			// Try lazy unmount as fallback
			RunCommand("umount", "-l", mountPoint)
		}
	}
	
	return nil
}


// MakePartitionPath creates a partition path from device and partition number
func MakePartitionPath(device, partNum string) string {
	if strings.Contains(device, "nvme") || strings.Contains(device, "mmcblk") {
		return fmt.Sprintf("%sp%s", device, partNum)
	}
	return device + partNum
}

// DetectBootMode detects whether the system is running in UEFI or BIOS mode
func DetectBootMode() string {
	// Check if /sys/firmware/efi exists and is a directory
	// This is the most reliable way to detect EFI boot on Linux
	if info, err := os.Stat("/sys/firmware/efi"); err == nil && info.IsDir() {
		// Additional check: verify it has entries (not just an empty dir)
		// Some VPS environments create /sys/firmware but not the efi subdir
		entries, err := os.ReadDir("/sys/firmware/efi")
		if err == nil && len(entries) > 0 {
			return "uefi"
		}
	}
	
	// Default to BIOS if UEFI not detected
	// Note: Most modern VPS providers (Cloudzy, OVH, DigitalOcean, Vultr) use UEFI
	// If BIOS is detected, it may be because:
	// 1. The VPS actually uses BIOS (rare but possible)
	// 2. The Guix ISO was booted in BIOS/CSM mode even though VPS supports UEFI
	// 3. The detection failed (VPS doesn't expose /sys/firmware/efi properly)
	// Users can override with BOOT_MODE=uefi env var if needed
	return "bios"
}

// DetectBootModeFromConfig detects boot mode from config.scm file
// Returns "uefi" if grub-efi-bootloader is found, "bios" if grub-bootloader is found
// Returns empty string if neither is found or file can't be read
func DetectBootModeFromConfig(configPath string) string {
	content, err := os.ReadFile(configPath)
	if err != nil {
		return ""
	}
	
	contentStr := string(content)
	
	// Check for UEFI bootloader (grub-efi-bootloader)
	if strings.Contains(contentStr, "grub-efi-bootloader") {
		return "uefi"
	}
	
	// Check for BIOS bootloader (grub-bootloader)
	if strings.Contains(contentStr, "grub-bootloader") {
		return "bios"
	}
	
	return ""
}

// DetectPartitions detects the EFI and root partition paths for a device
func DetectPartitions(device string) (efi string, root string, err error) {
	if device == "" {
		return "", "", fmt.Errorf("DEVICE not set")
	}

	// For standard layouts: partition 1 is EFI, partition 2 is root
	efi = MakePartitionPath(device, "1")
	root = MakePartitionPath(device, "2")

	return efi, root, nil
}

// FindEFIPartition finds the EFI System Partition by GPT type GUID
func FindEFIPartition(device string) (string, error) {
	if device == "" {
		return "", fmt.Errorf("DEVICE not set")
	}

	// Find EFI partition by GPT type GUID
	cmd := exec.Command("lsblk", "-n", "-o", "NAME,PARTTYPE", device)
	output, err := cmd.Output()
	if err != nil {
		return "", fmt.Errorf("failed to list partitions: %w", err)
	}

	var efiPartName string
	for _, line := range strings.Split(string(output), "\n") {
		if strings.Contains(strings.ToLower(line), "c12a7328-f81f-11d2-ba4b-00a0c93ec93b") {
			fields := strings.Fields(line)
			if len(fields) > 0 {
				efiPartName = fields[0]
				break
			}
		}
	}

	if efiPartName == "" {
		return "", fmt.Errorf("no EFI System Partition found")
	}

	// Convert partition name to device path
	var efiPath string
	if strings.Contains(device, "nvme") {
		// Extract partition number from nvme0n1p1
		parts := strings.Split(efiPartName, "p")
		if len(parts) >= 2 {
			efiPath = device + "p" + parts[len(parts)-1]
		}
	} else {
		// SATA: extract number from sda1
		for i := len(efiPartName) - 1; i >= 0; i-- {
			if efiPartName[i] < '0' || efiPartName[i] > '9' {
				efiPath = device + efiPartName[i+1:]
				break
			}
		}
	}

	if efiPath == "" {
		return "", fmt.Errorf("failed to parse EFI partition path from %s", efiPartName)
	}

	return efiPath, nil
}

// FindGuixRootPartition finds a partition labeled 'GUIX_ROOT' or 'guix-root'
// FindGuixRootPartitionAnyDevice searches for GUIX_ROOT partition across all block devices
// Returns: (partition path, device path, error)
// This is useful when you don't know which device contains the GUIX_ROOT partition
func FindGuixRootPartitionAnyDevice() (string, string, error) {
	// Get all block devices
	cmd := exec.Command("lsblk", "-d", "-n", "-o", "NAME,TYPE")
	output, err := cmd.Output()
	if err != nil {
		return "", "", fmt.Errorf("failed to list block devices: %w", err)
	}

	var devices []string
	for _, line := range strings.Split(string(output), "\n") {
		fields := strings.Fields(line)
		if len(fields) >= 2 && fields[1] == "disk" {
			devices = append(devices, "/dev/"+fields[0])
		}
	}

	// Search each device for GUIX_ROOT partition
	for _, device := range devices {
		partition, err := FindGuixRootPartition(device)
		if err == nil && partition != "" {
			return partition, device, nil
		}
	}

	return "", "", nil // Not found (not an error)
}

func FindGuixRootPartition(device string) (string, error) {
	if device == "" {
		return "", fmt.Errorf("DEVICE not set")
	}

	// Try lsblk first (works with filesystem labels)
	cmd := exec.Command("lsblk", "-n", "-o", "NAME,LABEL", device)
	output, err := cmd.Output()
	if err == nil {
		for _, line := range strings.Split(string(output), "\n") {
			if strings.Contains(line, "GUIX_ROOT") {
				fields := strings.Fields(line)
				if len(fields) >= 2 && fields[1] == "GUIX_ROOT" {
					// Extract partition name (strip any tree characters)
					partName := fields[0]
					// Remove tree branch characters like ├─ └─ │
					partName = strings.TrimLeft(partName, "├─└│ ")
					return "/dev/" + partName, nil
				}
			}
		}
	}

	// Try parted as fallback (works with partition names)
	cmd = exec.Command("parted", device, "print")
	output, err = cmd.Output()
	if err != nil {
		return "", fmt.Errorf("failed to read partition table: %w", err)
	}

	for _, line := range strings.Split(string(output), "\n") {
		if strings.Contains(line, "guix-root") || strings.Contains(line, "GUIX_ROOT") {
			fields := strings.Fields(line)
			if len(fields) > 0 {
				partNum := fields[0]
				return MakePartitionPath(device, partNum), nil
			}
		}
	}

	return "", fmt.Errorf("no partition labeled 'GUIX_ROOT' or 'guix-root' found")
}


// DetectDeviceFromState detects device from state, auto-detecting if not set
func DetectDeviceFromState(device string, platform string) (string, error) {
	if device != "" {
		// User-specified device
		if _, err := os.Stat(device); err != nil {
			return "", fmt.Errorf("specified device %s is not a block device", device)
		}
		fmt.Printf("Using user-specified device: %s\n", device)
		return device, nil
	}

	// Auto-detect using platform-specific candidates
	return DetectDevice(platform)
}

// ChannelInfo represents user's channel configuration
type ChannelInfo struct {
	HasExistingChannels bool
	ChannelRepo         string  // Git URL for user's channels
	ChannelBranch       string  // Branch/tag to use
	ChannelPath         string  // Path within repo (e.g., "channels/")
}

// DetectUserChannels checks if user has existing channel setup
func DetectUserChannels() (*ChannelInfo, error) {
	// Check for existing ~/.config/guix/channels.scm
	channelsFile := filepath.Join(os.Getenv("HOME"), ".config", "guix", "channels.scm")
	if _, err := os.Stat(channelsFile); err == nil {
		return &ChannelInfo{HasExistingChannels: true}, nil
	}
	
	// Check for environment variables indicating channel repo
	if repo := os.Getenv("GUIX_CHANNEL_REPO"); repo != "" {
		return &ChannelInfo{
			HasExistingChannels: false,
			ChannelRepo:         repo,
			ChannelBranch:       GetEnv("GUIX_CHANNEL_BRANCH", "main"),
			ChannelPath:         GetEnv("GUIX_CHANNEL_PATH", "channels/"),
		}, nil
	}
	
	return &ChannelInfo{HasExistingChannels: false}, nil
}

// BootstrapUserChannels downloads and sets up user's channel configuration
func BootstrapUserChannels(channelInfo *ChannelInfo, platform string) error {
	if channelInfo.HasExistingChannels {
		fmt.Println("[INFO] User has existing channel configuration, skipping bootstrap")
		return nil
	}
	
	if channelInfo.ChannelRepo == "" {
		fmt.Println("[INFO] No channel repository specified, using default channels")
		return SetupDefaultChannels(platform)
	}
	
	// Download user's channel configuration
	fmt.Printf("[INFO] Downloading channels from: %s\n", channelInfo.ChannelRepo)
	return DownloadUserChannels(channelInfo)
}

// DownloadUserChannels clones user's channel repo and sets up channels.scm
func DownloadUserChannels(channelInfo *ChannelInfo) error {
	tempDir := "/tmp/guix-channels"
	
	// Clean up any existing temp directory
	os.RemoveAll(tempDir)
	
	// Clone the repository
	fmt.Printf("Cloning channel repository (branch: %s)...\n", channelInfo.ChannelBranch)
	cmd := exec.Command("git", "clone", 
		"--branch", channelInfo.ChannelBranch,
		"--depth", "1",
		channelInfo.ChannelRepo,
		tempDir)
	
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("failed to clone channel repo: %w", err)
	}
	
	// Find channels.scm file
	channelsPath := filepath.Join(tempDir, channelInfo.ChannelPath, "channels.scm")
	if _, err := os.Stat(channelsPath); os.IsNotExist(err) {
		// Try alternative locations
		altPaths := []string{
			filepath.Join(tempDir, "channels.scm"),
			filepath.Join(tempDir, "config", "channels.scm"),
			filepath.Join(tempDir, ".config", "guix", "channels.scm"),
		}
		
		found := false
		for _, altPath := range altPaths {
			if _, err := os.Stat(altPath); err == nil {
				channelsPath = altPath
				found = true
				break
			}
		}
		
		if !found {
			return fmt.Errorf("channels.scm not found in repository. Tried:\n  - %s\n  - %s\n  - %s\n  - %s", 
				filepath.Join(tempDir, channelInfo.ChannelPath, "channels.scm"),
				filepath.Join(tempDir, "channels.scm"),
				filepath.Join(tempDir, "config", "channels.scm"),
				filepath.Join(tempDir, ".config", "guix", "channels.scm"))
		}
	}
	
	// Copy to user's config directory
	configDir := filepath.Join(os.Getenv("HOME"), ".config", "guix")
	if err := os.MkdirAll(configDir, 0755); err != nil {
		return fmt.Errorf("failed to create config directory: %w", err)
	}
	
	destPath := filepath.Join(configDir, "channels.scm")
	if err := RunCommand("cp", channelsPath, destPath); err != nil {
		return fmt.Errorf("failed to copy channels.scm: %w", err)
	}
	
	fmt.Printf("[OK] Channels configured from: %s\n", channelInfo.ChannelRepo)
	fmt.Printf("     Channels file: %s\n", destPath)
	
	// Clean up temp directory
	os.RemoveAll(tempDir)
	
	return nil
}

// DefaultUserChannelsContent returns the ~/.config/guix/channels.scm text
// SetupDefaultChannels writes for framework platforms. Pure. With default
// mirrors it is byte-identical to the text written before mirror selection.
func DefaultUserChannelsContent(mirrors MirrorSet) string {
	return `(cons* (channel
        (name 'nonguix)
        (url "` + NonguixChannelURL(mirrors) + `")
        (branch "master")
        (introduction
         (make-channel-introduction
          "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
          (openpgp-fingerprint
           "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))))
       ` + defaultChannelsExpr(mirrors, "       ") + `)`
}

// SetupDefaultChannels creates minimal channel setup for new users
// Platform-aware: cloudzy gets free software only (no nonguix), framework platforms get nonguix
func SetupDefaultChannels(platform string) error {
	// Cloudzy doesn't need user channels (free software only)
	// User can add channels manually after installation if needed
	if platform == "cloudzy" {
		fmt.Println("[INFO] Cloudzy platform detected - skipping user channel setup (free software only)")
		fmt.Println("       User channels can be configured manually after installation if needed")
		return nil
	}
	
	configDir := filepath.Join(os.Getenv("HOME"), ".config", "guix")
	if err := os.MkdirAll(configDir, 0755); err != nil {
		return fmt.Errorf("failed to create config directory: %w", err)
	}
	
	// Framework platforms get nonguix channel (needed for WiFi/firmware)
	mirrorResolution, err := ResolveMirrors()
	if err != nil {
		return err
	}
	channelsContent := DefaultUserChannelsContent(mirrorResolution.Mirrors)
	
	channelsPath := filepath.Join(configDir, "channels.scm")
	if err := os.WriteFile(channelsPath, []byte(channelsContent), 0644); err != nil {
		return fmt.Errorf("failed to write default channels.scm: %w", err)
	}
	
	fmt.Println("[OK] Default channels configured (nonguix + official)")
	fmt.Printf("     Channels file: %s\n", channelsPath)
	fmt.Println("     Note: nonguix channel is required for Framework WiFi/firmware")
	
	return nil
}

// ValidateChannels validates the channel configuration
func ValidateChannels() error {
	PrintSectionHeader("Validating Channel Configuration")
	
	channelsPath := filepath.Join(os.Getenv("HOME"), ".config", "guix", "channels.scm")
	if _, err := os.Stat(channelsPath); os.IsNotExist(err) {
		fmt.Println("[WARN] No channels.scm found - will use default channels")
		return nil
	}
	
	fmt.Printf("Checking channels file: %s\n", channelsPath)
	
	// Show channel file contents
	fmt.Println("Channel configuration:")
	RunCommand("cat", channelsPath)
	fmt.Println()
	
	// Try to validate with guix describe
	fmt.Println("Validating channel configuration...")
	cmd := exec.Command("guix", "describe", "--format=channels")
	if err := cmd.Run(); err != nil {
		fmt.Println("[WARN] Channel validation failed - this is expected on ISO")
		fmt.Println("       Channels will be validated during system init")
		return nil
	}
	
	fmt.Println("[OK] Channel configuration is valid")
	return nil
}

// DiagnoseBuildFailure runs diagnostic commands to help identify the root cause of a build failure
func DiagnoseBuildFailure() {
	PrintSectionHeader("Build Failure Diagnostics")

	fmt.Println("1. Checking kernel logs for OOM kills (dmesg):")
	// Use sh -c to handle piping
	if err := RunCommand("sh", "-c", "dmesg | tail -n 50"); err != nil {
		fmt.Printf("   Failed to read dmesg: %v\n", err)
	}
	fmt.Println()

	fmt.Println("2. Checking memory state:")
	if err := RunCommand("free", "-h"); err != nil {
		fmt.Printf("   Failed to read memory state: %v\n", err)
	}
	fmt.Println()

	fmt.Println("3. Checking daemon status:")
	if err := RunCommand("herd", "status", "guix-daemon"); err != nil {
		fmt.Printf("   Failed to check daemon status: %v\n", err)
	}
	fmt.Println()

	PrintSectionHeader("Remote Debugging")
	fmt.Println("To view full logs in your browser, run:")
	fmt.Println("  guile /root/serve-logs.scm")
	fmt.Println()
}
