package main

// Tests for the recovery tool's guards, prompts and retry decisions. They are
// offline: no /mnt, /root, guix, herd, chroot or reboot is touched; commands
// are recorded through fakes and paths point into t.TempDir().

import (
	"errors"
	"io"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// TestRequireGuixISO: the tool refuses to run when the Guix ISO's guix
// binary is absent, and runs when it is present.
func TestRequireGuixISO(t *testing.T) {
	dir := t.TempDir()
	guixPath := filepath.Join(dir, "guix")

	err := requireGuixISO(guixPath)
	if err == nil || !strings.Contains(err.Error(), "not running on Guix ISO") {
		t.Fatalf("missing marker: got %v, want a not-on-ISO error", err)
	}

	if err := os.WriteFile(guixPath, []byte("#!/bin/sh\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := requireGuixISO(guixPath); err != nil {
		t.Fatalf("marker present: got %v, want nil", err)
	}
}

// TestGuixISOMarkerPath: the guard checks the path the bash checked.
func TestGuixISOMarkerPath(t *testing.T) {
	if guixISOMarker != "/run/current-system/profile/bin/guix" {
		t.Fatalf("guixISOMarker = %q", guixISOMarker)
	}
}

// TestPresentChannelsPath: a channels file counts only when it exists as a
// regular file, so a missing /tmp/channels.scm means a free-software install.
func TestPresentChannelsPath(t *testing.T) {
	dir := t.TempDir()
	channels := filepath.Join(dir, "channels.scm")

	if got := presentChannelsPath(channels); got != "" {
		t.Fatalf("missing file: got %q, want empty", got)
	}
	if got := presentChannelsPath(dir); got != "" {
		t.Fatalf("directory: got %q, want empty", got)
	}
	if err := os.WriteFile(channels, []byte("(list)\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if got := presentChannelsPath(channels); got != channels {
		t.Fatalf("present file: got %q, want %q", got, channels)
	}
}

// TestDetectPlatformWithoutChannels: with no GUIX_PLATFORM and no channels
// file, the platform is not framework-dual just because lib.GetChannelsPath
// returned its /tmp fallback.
func TestDetectPlatformWithoutChannels(t *testing.T) {
	if _, err := os.Stat("/tmp/channels.scm"); err == nil {
		t.Skip("/tmp/channels.scm exists on this host")
	}
	t.Setenv("GUIX_PLATFORM", "")
	t.Setenv("HOME", t.TempDir())
	if _, err := os.Stat("/mnt/etc/config.scm"); err == nil {
		t.Skip("/mnt/etc/config.scm exists on this host")
	}
	if got := detectPlatform(); got == "framework-dual" {
		t.Fatalf("detectPlatform() = %q with no channels file", got)
	}
}

// TestDetectPlatformWithChannels: a channels file in HOME still selects
// framework-dual, and GUIX_PLATFORM still wins over everything.
func TestDetectPlatformWithChannels(t *testing.T) {
	home := t.TempDir()
	if err := os.WriteFile(filepath.Join(home, "channels.scm"), []byte("(list)\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	t.Setenv("HOME", home)
	t.Setenv("GUIX_PLATFORM", "")
	if got := detectPlatform(); got != "framework-dual" {
		t.Fatalf("detectPlatform() = %q, want framework-dual", got)
	}
	t.Setenv("GUIX_PLATFORM", "framework")
	if got := detectPlatform(); got != "framework" {
		t.Fatalf("detectPlatform() = %q, want framework", got)
	}
}

// TestCustomizeChownArgs: the downloaded tools are given to the user inside
// the installed system, as the bash did.
func TestCustomizeChownArgs(t *testing.T) {
	want := []string{"chroot", "/mnt", "/run/current-system/profile/bin/chown", "-R",
		"alice:users", "/home/alice/guix-customize"}
	if got := customizeChownArgs("alice"); !reflect.DeepEqual(got, want) {
		t.Fatalf("customizeChownArgs = %q, want %q", got, want)
	}
}

// TestRetryRecovery: below the limit the next attempt number is passed to
// the re-run and a successful re-run reports errRetryCompleted; a failing
// re-run is an error; at the limit there is no re-run and the result is the
// "failed after 3 attempts" error.
func TestRetryRecovery(t *testing.T) {
	var attempts []int
	record := func(next int) error { attempts = append(attempts, next); return nil }

	if err := retryRecovery(0, record); !errors.Is(err, errRetryCompleted) {
		t.Fatalf("attempt 0: got %v, want errRetryCompleted", err)
	}
	if err := retryRecovery(2, record); !errors.Is(err, errRetryCompleted) {
		t.Fatalf("attempt 2: got %v, want errRetryCompleted", err)
	}
	if !reflect.DeepEqual(attempts, []int{1, 3}) {
		t.Fatalf("re-run attempts = %v, want [1 3]", attempts)
	}

	failing := func(int) error { return errors.New("exit status 1") }
	err := retryRecovery(1, failing)
	if err == nil || errors.Is(err, errRetryCompleted) || !strings.Contains(err.Error(), "retry failed") {
		t.Fatalf("failing re-run: got %v", err)
	}

	attempts = nil
	err = retryRecovery(maxRetryAttempts, record)
	if err == nil || !strings.Contains(err.Error(), "recovery failed after 3 attempts") {
		t.Fatalf("at limit: got %v", err)
	}
	if len(attempts) != 0 {
		t.Fatalf("at limit: re-ran %v", attempts)
	}
}

// TestRebootAnswerIsYes: only a bare y or Y means yes; the default is no.
func TestRebootAnswerIsYes(t *testing.T) {
	cases := map[string]bool{
		"y\n": true, "Y\n": true, "y": true,
		"\n": false, "": false, "n\n": false, "N\n": false,
		"yes\n": false, " y\n": false, "y \n": false,
	}
	for answer, want := range cases {
		if got := rebootAnswerIsYes(answer); got != want {
			t.Errorf("rebootAnswerIsYes(%q) = %v, want %v", answer, got, want)
		}
	}
}

// TestOfferReboot: yes runs sync, umount -R /mnt and reboot in that order;
// anything else, including end of input, runs nothing; a failing command
// stops the sequence and is reported.
func TestOfferReboot(t *testing.T) {
	var ran []string
	record := func(name string, args ...string) error {
		ran = append(ran, strings.Join(append([]string{name}, args...), " "))
		return nil
	}

	if err := offerReboot(strings.NewReader("y\n"), record); err != nil {
		t.Fatal(err)
	}
	if want := []string{"sync", "umount -R /mnt", "reboot"}; !reflect.DeepEqual(ran, want) {
		t.Fatalf("yes ran %q, want %q", ran, want)
	}

	for _, answer := range []string{"n\n", "\n", "", "yes\n"} {
		ran = nil
		if err := offerReboot(strings.NewReader(answer), record); err != nil {
			t.Fatalf("%q: %v", answer, err)
		}
		if len(ran) != 0 {
			t.Fatalf("answer %q ran %q", answer, ran)
		}
	}

	ran = nil
	failUmount := func(name string, args ...string) error {
		ran = append(ran, name)
		if name == "umount" {
			return errors.New("target is busy")
		}
		return nil
	}
	err := offerReboot(strings.NewReader("Y\n"), failUmount)
	if err == nil || !strings.Contains(err.Error(), "umount -R /mnt failed") {
		t.Fatalf("umount failure: got %v", err)
	}
	if want := []string{"sync", "umount"}; !reflect.DeepEqual(ran, want) {
		t.Fatalf("after umount failure ran %q, want %q", ran, want)
	}
}

// swap sets *target to value for the rest of the test and restores it after.
func swap[T any](t *testing.T, target *T, value T) {
	t.Helper()
	saved := *target
	*target = value
	t.Cleanup(func() { *target = saved })
}

// captureStdout runs fn and returns what it printed to os.Stdout.
func captureStdout(t *testing.T, fn func()) string {
	t.Helper()
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	saved := os.Stdout
	os.Stdout = writer
	done := make(chan string)
	go func() {
		text, _ := io.ReadAll(reader)
		done <- string(text)
	}()
	defer func() { os.Stdout = saved }()
	fn()
	writer.Close()
	return <-done
}

// installedBoot makes a boot directory holding a kernel and an initrd, and
// an executable verifier file, and points the seams at them. The verifier's
// outcome comes from runVerifier, which the caller sets; nothing is executed.
func installedBoot(t *testing.T) {
	t.Helper()
	dir := t.TempDir()
	boot := filepath.Join(dir, "boot")
	for _, name := range []string{"vmlinuz-6.6", "initrd-6.6"} {
		if err := os.MkdirAll(boot, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(boot, name), []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	verifier := filepath.Join(dir, "verify-guix-install.scm")
	if err := os.WriteFile(verifier, []byte("#!/bin/false\n"), 0o755); err != nil {
		t.Fatal(err)
	}
	swap(t, &bootDir, boot)
	swap(t, &verifyScriptPath, verifier)
}

// TestRunFinalVerification_VerifierFailsBelowLimit: with kernel and initrd
// present and the verifier failing, the recovery is re-executed with the
// next attempt number and the run ends as a completed retry (exit 0).
func TestRunFinalVerification_VerifierFailsBelowLimit(t *testing.T) {
	installedBoot(t)
	swap(t, &runVerifier, func(string) error { return errors.New("exit status 1") })
	var attempts []int
	swap(t, &reexecStep, func(next int) error { attempts = append(attempts, next); return nil })

	for _, retryCount := range []int{0, 2} {
		attempts = nil
		var err error
		output := captureStdout(t, func() { err = runFinalVerification(retryCount) })
		if !errors.Is(err, errRetryCompleted) {
			t.Fatalf("retryCount %d: got %v, want errRetryCompleted", retryCount, err)
		}
		if !reflect.DeepEqual(attempts, []int{retryCount + 1}) {
			t.Fatalf("retryCount %d: re-exec attempts %v, want [%d]", retryCount, attempts, retryCount+1)
		}
		if strings.Contains(output, "DO NOT REBOOT") || strings.Contains(output, "ready to boot") {
			t.Fatalf("retryCount %d: unexpected output:\n%s", retryCount, output)
		}
		if status := exitStatusFor(err); status != 0 {
			t.Fatalf("retryCount %d: exit status %d, want 0", retryCount, status)
		}
	}
}

// TestRunFinalVerification_VerifierFailsAtLimit: at the retry limit a failing
// verifier prints DO NOT REBOOT, re-executes nothing, never says the system
// is ready to boot, and returns an error main maps to exit status 1.
func TestRunFinalVerification_VerifierFailsAtLimit(t *testing.T) {
	installedBoot(t)
	swap(t, &runVerifier, func(string) error { return errors.New("exit status 1") })
	reexecuted := false
	swap(t, &reexecStep, func(int) error { reexecuted = true; return nil })

	var err error
	output := captureStdout(t, func() { err = runFinalVerification(maxRetryAttempts) })
	if err == nil || errors.Is(err, errRetryCompleted) {
		t.Fatalf("got %v, want a failure", err)
	}
	if reexecuted {
		t.Fatal("re-executed at the retry limit")
	}
	if !strings.Contains(output, "DO NOT REBOOT") {
		t.Fatalf("output lacks DO NOT REBOOT:\n%s", output)
	}
	if strings.Contains(output, "ready to boot") {
		t.Fatalf("output claims ready to boot:\n%s", output)
	}
	if status := exitStatusFor(err); status != 1 {
		t.Fatalf("exit status %d, want 1", status)
	}
}

// TestRunFinalVerification_VerifierPasses: a passing verifier means no retry
// and no error.
func TestRunFinalVerification_VerifierPasses(t *testing.T) {
	installedBoot(t)
	var ranVerifier string
	swap(t, &runVerifier, func(path string) error { ranVerifier = path; return nil })
	reexecuted := false
	swap(t, &reexecStep, func(int) error { reexecuted = true; return nil })

	var err error
	output := captureStdout(t, func() { err = runFinalVerification(0) })
	if err != nil {
		t.Fatalf("got %v, want nil", err)
	}
	if reexecuted {
		t.Fatal("re-executed after a passing verifier")
	}
	if ranVerifier != verifyScriptPath {
		t.Fatalf("verifier run = %q, want %q", ranVerifier, verifyScriptPath)
	}
	if !strings.Contains(output, "ready to boot") {
		t.Fatalf("output lacks ready to boot:\n%s", output)
	}
	if status := exitStatusFor(err); status != 0 {
		t.Fatalf("exit status %d, want 0", status)
	}
}

// TestExitStatusFor: success and a completed retry exit 0, failures exit 1.
func TestExitStatusFor(t *testing.T) {
	cases := []struct {
		err  error
		want int
	}{
		{nil, 0},
		{errRetryCompleted, 0},
		{errors.New("recovery failed after 3 attempts"), 1},
		{errors.New("not running on Guix ISO"), 1},
	}
	for _, tc := range cases {
		if got := exitStatusFor(tc.err); got != tc.want {
			t.Errorf("exitStatusFor(%v) = %d, want %d", tc.err, got, tc.want)
		}
	}
}

// TestRunRecovery_StopsAtISOGuard: without the ISO marker, runRecovery
// returns the guard's error before the mount step (and so before config,
// system init or anything later). With the marker present, the mount step is
// reached, which shows the guard is what stopped it.
func TestRunRecovery_StopsAtISOGuard(t *testing.T) {
	dir := t.TempDir()
	marker := filepath.Join(dir, "guix")
	swap(t, &isoMarkerPath, marker)
	mountCalls := 0
	stop := errors.New("fake mount step stops here")
	swap(t, &verifyMountsStep, func() error { mountCalls++; return stop })
	swap(t, &runCommand, func(name string, args ...string) error {
		t.Fatalf("runCommand(%s %v) called", name, args)
		return nil
	})

	var err error
	captureStdout(t, func() { _, err = runRecovery(0) })
	if err == nil || !strings.Contains(err.Error(), "not running on Guix ISO") {
		t.Fatalf("no marker: got %v, want the ISO guard error", err)
	}
	if mountCalls != 0 {
		t.Fatalf("no marker: mount step ran %d times", mountCalls)
	}
	if status := exitStatusFor(err); status != 1 {
		t.Fatalf("no marker: exit status %d, want 1", status)
	}

	if err := os.WriteFile(marker, []byte(""), 0o755); err != nil {
		t.Fatal(err)
	}
	captureStdout(t, func() { _, err = runRecovery(0) })
	if !errors.Is(err, stop) || mountCalls != 1 {
		t.Fatalf("marker present: got %v after %d mount calls, want the fake mount error after 1", err, mountCalls)
	}
}

// TestInstallCustomizationTools_Chown: after the download, a non-empty
// username's chown argv reaches the command runner; a failing chown (or a
// failing download) does not stop anything; an empty username runs no chown.
func TestInstallCustomizationTools_Chown(t *testing.T) {
	var events []string
	swap(t, &downloadCustomizationTools, func(platform, username string) error {
		events = append(events, "download "+platform+" "+username)
		return nil
	})
	swap(t, &runCommand, func(name string, args ...string) error {
		events = append(events, strings.Join(append([]string{name}, args...), " "))
		return errors.New("chown: invalid user")
	})

	captureStdout(t, func() { installCustomizationTools("cloudzy", "alice") })
	want := []string{
		"download cloudzy alice",
		"chroot /mnt /run/current-system/profile/bin/chown -R alice:users /home/alice/guix-customize",
	}
	if !reflect.DeepEqual(events, want) {
		t.Fatalf("events = %q, want %q", events, want)
	}

	events = nil
	swap(t, &downloadCustomizationTools, func(platform, username string) error {
		events = append(events, "download "+platform+" "+username)
		return errors.New("network down")
	})
	captureStdout(t, func() { installCustomizationTools("framework-dual", "bob") })
	if len(events) != 2 || !strings.HasPrefix(events[1], "chroot /mnt /run/current-system/profile/bin/chown -R bob:users") {
		t.Fatalf("after failed download, events = %q", events)
	}

	events = nil
	captureStdout(t, func() { installCustomizationTools("cloudzy", "") })
	if len(events) != 1 {
		t.Fatalf("empty username: events = %q, want the download only", events)
	}
}

// TestRunRecoveryCallsInstallCustomizationTools: the wiring itself. runRecovery
// must give the tools to the user through installCustomizationTools (which
// holds the chown), not by calling the download directly.
func TestRunRecoveryCallsInstallCustomizationTools(t *testing.T) {
	source, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	text := string(source)
	start := strings.Index(text, "func runRecovery(")
	end := strings.Index(text[start:], "\n}\n")
	if start < 0 || end < 0 {
		t.Fatal("runRecovery not found in main.go")
	}
	body := text[start : start+end]
	if !strings.Contains(body, "installCustomizationTools(platform, username)") {
		t.Fatal("runRecovery does not call installCustomizationTools(platform, username)")
	}
	if strings.Contains(body, "DownloadCustomizationTools(") {
		t.Fatal("runRecovery calls the download directly, bypassing the chown")
	}
}

// TestReadContinueAnswer: only "n" or "N" cancels; an empty line, "y", any
// other text and end of input continue ([Y/n]).
func TestReadContinueAnswer(t *testing.T) {
	cases := []struct {
		input string
		want  bool
	}{
		{"n\n", false},
		{"N\n", false},
		{"  n \n", false},
		{"n", false},
		{"\n", true},
		{"y\n", true},
		{"Y\n", true},
		{"no\n", true},
		{"maybe\n", true},
		{"", true},
	}
	for _, tc := range cases {
		if got := readContinueAnswer(strings.NewReader(tc.input)); got != tc.want {
			t.Errorf("readContinueAnswer(%q) = %v, want %v", tc.input, got, tc.want)
		}
	}
}

// TestReadUsernameAnswer: the answer is trimmed; an empty answer, a blank
// one and end of input are errNoUsername.
func TestReadUsernameAnswer(t *testing.T) {
	for _, input := range []string{"alice\n", "  alice \t\n", "alice", "alice\nbob\n"} {
		got, err := readUsernameAnswer(strings.NewReader(input))
		if err != nil || got != "alice" {
			t.Errorf("readUsernameAnswer(%q) = %q, %v; want \"alice\", nil", input, got, err)
		}
	}
	for _, input := range []string{"\n", "   \n", ""} {
		got, err := readUsernameAnswer(strings.NewReader(input))
		if !errors.Is(err, errNoUsername) || got != "" {
			t.Errorf("readUsernameAnswer(%q) = %q, %v; want \"\", errNoUsername", input, got, err)
		}
	}
	if want := "could not detect username from config.scm and none was entered"; errNoUsername.Error() != want {
		t.Errorf("errNoUsername = %q, want %q", errNoUsername.Error(), want)
	}
}

// terminalWith makes openTerminal return a terminal holding input.
func terminalWith(t *testing.T, input string) {
	t.Helper()
	swap(t, &openTerminal, func() (io.ReadCloser, error) {
		return io.NopCloser(strings.NewReader(input)), nil
	})
}

// TestStartRecovery: the Continue step main runs. Without a terminal it
// cancels with exit status 1; "n" cancels with 0; an empty answer or end of
// input go on; a retry goes on without opening the terminal.
func TestStartRecovery(t *testing.T) {
	swap(t, &openTerminal, func() (io.ReadCloser, error) {
		return nil, errors.New("open /dev/tty: no such device or address")
	})
	var proceed bool
	var status int
	output := captureStdout(t, func() { proceed, status = startRecovery(0) })
	if proceed || status != 1 {
		t.Fatalf("no terminal: proceed %v, status %d; want false, 1", proceed, status)
	}
	if !strings.Contains(output, "No terminal to confirm on; recovery cancelled.\n") {
		t.Fatalf("no terminal: output lacks the cancel message:\n%s", output)
	}

	terminalWith(t, "n\n")
	output = captureStdout(t, func() { proceed, status = startRecovery(0) })
	if proceed || status != 0 || !strings.Contains(output, "Recovery cancelled.\n") {
		t.Fatalf("answer n: proceed %v, status %d, output:\n%s", proceed, status, output)
	}

	for _, input := range []string{"\n", "", "y\n"} {
		terminalWith(t, input)
		captureStdout(t, func() { proceed, status = startRecovery(0) })
		if !proceed || status != 0 {
			t.Fatalf("answer %q: proceed %v, status %d; want true, 0", input, proceed, status)
		}
	}

	swap(t, &openTerminal, func() (io.ReadCloser, error) {
		t.Fatal("a retry opened the terminal")
		return nil, nil
	})
	output = captureStdout(t, func() { proceed, status = startRecovery(1) })
	if !proceed || status != 0 || !strings.Contains(output, "Automatically continuing (retry attempt 1/3)") {
		t.Fatalf("retry: proceed %v, status %d, output:\n%s", proceed, status, output)
	}
}

// TestMainUsesStartRecovery: the wiring. main must decide through
// startRecovery and exit with the status it returns.
func TestMainUsesStartRecovery(t *testing.T) {
	source, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	text := string(source)
	start := strings.Index(text, "func main() {")
	if start < 0 {
		t.Fatal("main not found in main.go")
	}
	end := strings.Index(text[start:], "\n}\n")
	body := text[start : start+end]
	if !strings.Contains(body, "if proceed, status := startRecovery(retryCount); !proceed {\n\t\tos.Exit(status)") {
		t.Fatal("main does not exit with startRecovery's status")
	}
}

// TestDetectUsernameFallback: a config.scm with no (name "...") falls back
// to the prompt on the terminal. The typed name is trimmed; no terminal or
// an empty answer is errNoUsername, which makes runRecovery skip the
// password step.
func TestDetectUsernameFallback(t *testing.T) {
	config := filepath.Join(t.TempDir(), "config.scm")
	if err := os.WriteFile(config, []byte("(operating-system (host-name \"guix\"))\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	swap(t, &usernameConfigPath, config)

	terminalWith(t, "  bob \n")
	var got string
	var err error
	captureStdout(t, func() { got, err = detectUsername() })
	if err != nil || got != "bob" {
		t.Fatalf("typed bob: got %q, %v", got, err)
	}

	terminalWith(t, "\n")
	captureStdout(t, func() { got, err = detectUsername() })
	if !errors.Is(err, errNoUsername) || got != "" {
		t.Fatalf("empty answer: got %q, %v; want errNoUsername", got, err)
	}

	swap(t, &openTerminal, func() (io.ReadCloser, error) { return nil, errors.New("no tty") })
	captureStdout(t, func() { got, err = detectUsername() })
	if !errors.Is(err, errNoUsername) || got != "" {
		t.Fatalf("no terminal: got %q, %v; want errNoUsername", got, err)
	}
}

// TestRecoverySourceReadsNoStdin: no fmt.Scanln in main.go, and the only
// os.Stdin is the re-exec handing its stdin to the child process.
func TestRecoverySourceReadsNoStdin(t *testing.T) {
	source, err := os.ReadFile("main.go")
	if err != nil {
		t.Fatal(err)
	}
	text := string(source)
	if strings.Contains(text, "fmt.Scanln") {
		t.Error("main.go calls fmt.Scanln")
	}
	var lines []string
	for _, line := range strings.Split(text, "\n") {
		if strings.Contains(line, "os.Stdin") {
			lines = append(lines, strings.TrimSpace(line))
		}
	}
	if want := []string{"cmd.Stdin = os.Stdin"}; !reflect.DeepEqual(lines, want) {
		t.Errorf("os.Stdin lines = %q, want %q", lines, want)
	}
}
