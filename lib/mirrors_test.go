package lib

import (
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// Test 1: every old mirrors.sh spelling, case-insensitive; "" and auto mean auto.
func TestParseRegion_AcceptsOldSpellings(t *testing.T) {
	testCases := []struct {
		input    string
		expected Region
	}{
		{"asia", RegionAsia}, {"china", RegionAsia}, {"cn", RegionAsia},
		{"ASIA", RegionAsia}, {"China", RegionAsia}, {"CN", RegionAsia},
		{"europe", RegionEurope}, {"eu", RegionEurope},
		{"Europe", RegionEurope}, {"EU", RegionEurope},
		{"americas", RegionAmericas}, {"us", RegionAmericas}, {"na", RegionAmericas},
		{"AMERICAS", RegionAmericas}, {"Us", RegionAmericas}, {"NA", RegionAmericas},
		{"global", RegionGlobal}, {"GLOBAL", RegionGlobal},
	}
	for _, tc := range testCases {
		t.Run(tc.input, func(t *testing.T) {
			region, auto, err := ParseRegion(tc.input)
			if err != nil || auto || region != tc.expected {
				t.Errorf("ParseRegion(%q) = (%q, %v, %v), want (%q, false, nil)",
					tc.input, region, auto, err, tc.expected)
			}
		})
	}
	for _, autoValue := range []string{"", "auto", "AUTO", "  "} {
		region, auto, err := ParseRegion(autoValue)
		if err != nil || !auto || region != "" {
			t.Errorf("ParseRegion(%q) = (%q, %v, %v), want auto", autoValue, region, auto, err)
		}
	}
}

// Test 2: an unknown region is an error naming the accepted values.
func TestParseRegion_UnknownIsError(t *testing.T) {
	_, auto, err := ParseRegion("mars")
	if err == nil {
		t.Fatal("ParseRegion(\"mars\") returned no error; unknown regions must not fall back silently")
	}
	if auto {
		t.Error("ParseRegion(\"mars\") reported auto")
	}
	for _, accepted := range []string{"mars", "auto", "global", "americas", "us", "na", "europe", "eu", "asia", "china", "cn"} {
		if !strings.Contains(err.Error(), accepted) {
			t.Errorf("error %q does not mention %q", err.Error(), accepted)
		}
	}
}

// Test 3: one case per row of the old detect_region table, plus fallbacks.
func TestRegionFromTimezone(t *testing.T) {
	testCases := []struct {
		timezone string
		expected Region
	}{
		{"Asia/Shanghai", RegionAsia},
		{"Asia/Hong_Kong", RegionAsia},
		{"Asia/Tokyo", RegionAsia},
		{"Asia/Seoul", RegionAsia},
		{"Asia/Singapore", RegionAsia},
		{"Europe/Paris", RegionEurope},
		{"Africa/Lagos", RegionEurope},
		{"America/New_York", RegionAmericas},
		{"US/Pacific", RegionAmericas},
		{"UTC", RegionGlobal},
		{"Australia/Sydney", RegionGlobal},
		{"", RegionGlobal},
		{"Asia/Kolkata", RegionGlobal}, // not in the old table: verbatim, not improved
	}
	for _, tc := range testCases {
		t.Run(tc.timezone, func(t *testing.T) {
			if got := RegionFromTimezone(tc.timezone); got != tc.expected {
				t.Errorf("RegionFromTimezone(%q) = %q, want %q", tc.timezone, got, tc.expected)
			}
		})
	}
}

// Test 4: MirrorsFor equals the old mirrors.sh values, written out here.
func TestMirrorsFor_MatchesOldMirrorsSh(t *testing.T) {
	testCases := []struct {
		region   Region
		expected MirrorSet
	}{
		{RegionAsia, MirrorSet{
			GuixGitURL:    "https://mirror.sjtu.edu.cn/git/guix.git",
			NonguixGitURL: "https://gitlab.com/nonguix/nonguix.git",
			SubstituteURLs: []string{
				"https://mirror.sjtu.edu.cn/guix",
				"https://mirrors.tuna.tsinghua.edu.cn/guix",
				"https://ci.guix.gnu.org",
				"https://bordeaux.guix.gnu.org",
			},
		}},
		{RegionEurope, MirrorSet{
			GuixGitURL:     "https://git.savannah.gnu.org/git/guix.git",
			NonguixGitURL:  "https://gitlab.com/nonguix/nonguix.git",
			SubstituteURLs: []string{"https://bordeaux.guix.gnu.org", "https://ci.guix.gnu.org"},
		}},
		{RegionAmericas, MirrorSet{
			GuixGitURL:     "https://git.savannah.gnu.org/git/guix.git",
			NonguixGitURL:  "https://gitlab.com/nonguix/nonguix.git",
			SubstituteURLs: []string{"https://ci.guix.gnu.org", "https://bordeaux.guix.gnu.org"},
		}},
		{RegionGlobal, MirrorSet{
			GuixGitURL:     "https://git.savannah.gnu.org/git/guix.git",
			NonguixGitURL:  "https://gitlab.com/nonguix/nonguix.git",
			SubstituteURLs: []string{"https://ci.guix.gnu.org", "https://bordeaux.guix.gnu.org"},
		}},
	}
	for _, tc := range testCases {
		t.Run(string(tc.region), func(t *testing.T) {
			if got := MirrorsFor(tc.region); !reflect.DeepEqual(got, tc.expected) {
				t.Errorf("MirrorsFor(%q) = %+v, want %+v", tc.region, got, tc.expected)
			}
		})
	}
	if len(AllRegions) != 4 {
		t.Errorf("AllRegions has %d entries, want 4", len(AllRegions))
	}
}

// MirrorsFor must hand out fresh slices so one caller cannot edit another's.
func TestMirrorsFor_ReturnsFreshSlices(t *testing.T) {
	first := MirrorsFor(RegionAsia)
	first.SubstituteURLs[0] = "mutated"
	if MirrorsFor(RegionAsia).SubstituteURLs[0] == "mutated" {
		t.Error("MirrorsFor shares its substitute slice between calls")
	}
}

// Test 5: per-field overrides; empty values change nothing.
func TestApplyMirrorOverrides(t *testing.T) {
	base := MirrorsFor(RegionGlobal)

	onlyGuix := ApplyMirrorOverrides(base, "https://example.org/guix.git", "", "")
	if onlyGuix.GuixGitURL != "https://example.org/guix.git" ||
		onlyGuix.NonguixGitURL != base.NonguixGitURL ||
		!reflect.DeepEqual(onlyGuix.SubstituteURLs, base.SubstituteURLs) {
		t.Errorf("GUIX_GIT_URL alone changed more than the guix URL: %+v", onlyGuix)
	}

	onlyNonguix := ApplyMirrorOverrides(base, "", "https://example.org/nonguix.git", "")
	if onlyNonguix.NonguixGitURL != "https://example.org/nonguix.git" ||
		onlyNonguix.GuixGitURL != base.GuixGitURL ||
		!reflect.DeepEqual(onlyNonguix.SubstituteURLs, base.SubstituteURLs) {
		t.Errorf("NONGUIX_GIT_URL alone changed more than the nonguix URL: %+v", onlyNonguix)
	}

	substitutes := ApplyMirrorOverrides(base, "", "", "a b")
	if !reflect.DeepEqual(substitutes.SubstituteURLs, []string{"a", "b"}) ||
		substitutes.GuixGitURL != base.GuixGitURL || substitutes.NonguixGitURL != base.NonguixGitURL {
		t.Errorf("GUIX_SUBSTITUTE_URLS=\"a b\" gave %+v", substitutes)
	}

	for _, empty := range []string{"", "   "} {
		if got := ApplyMirrorOverrides(base, empty, empty, empty); !reflect.DeepEqual(got, base) {
			t.Errorf("empty overrides %q changed the set: %+v", empty, got)
		}
	}

	// The input set is not modified.
	if !reflect.DeepEqual(base, MirrorsFor(RegionGlobal)) {
		t.Error("ApplyMirrorOverrides mutated its input")
	}
}

func TestResolveMirrorsFrom(t *testing.T) {
	detected, err := ResolveMirrorsFrom("", "Asia/Shanghai", "", "", "")
	if err != nil || detected.Region != RegionAsia || !detected.Detected || detected.Source != "Asia/Shanghai" {
		t.Errorf("auto from Asia/Shanghai gave %+v, %v", detected, err)
	}
	set, err := ResolveMirrorsFrom("EU", "Asia/Shanghai", "", "", "")
	if err != nil || set.Region != RegionEurope || set.Detected || set.Source != "EU" {
		t.Errorf("GUIX_REGION=EU gave %+v, %v", set, err)
	}
	overridden, err := ResolveMirrorsFrom("asia", "", "https://example.org/g.git", "", "")
	if err != nil || overridden.Mirrors.GuixGitURL != "https://example.org/g.git" ||
		overridden.Mirrors.SubstituteURLs[0] != SJTUSubstituteURL {
		t.Errorf("override on asia gave %+v, %v", overridden, err)
	}
	if _, err := ResolveMirrorsFrom("mars", "", "", "", ""); err == nil {
		t.Error("ResolveMirrorsFrom(\"mars\") returned no error")
	}
}

func TestResolveMirrors_ReadsEnvironment(t *testing.T) {
	t.Setenv("GUIX_REGION", "cn")
	t.Setenv("TIMEZONE", "Europe/Paris")
	t.Setenv("GUIX_GIT_URL", "")
	t.Setenv("NONGUIX_GIT_URL", "")
	t.Setenv("GUIX_SUBSTITUTE_URLS", "x y z")
	resolution, err := ResolveMirrors()
	if err != nil {
		t.Fatal(err)
	}
	if resolution.Region != RegionAsia || resolution.Detected {
		t.Errorf("GUIX_REGION=cn gave %+v", resolution)
	}
	if !reflect.DeepEqual(resolution.Mirrors.SubstituteURLs, []string{"x", "y", "z"}) {
		t.Errorf("GUIX_SUBSTITUTE_URLS ignored: %+v", resolution.Mirrors.SubstituteURLs)
	}

	t.Setenv("GUIX_REGION", "auto")
	t.Setenv("GUIX_SUBSTITUTE_URLS", "")
	resolution, err = ResolveMirrors()
	if err != nil || resolution.Region != RegionEurope || resolution.Source != "Europe/Paris" {
		t.Errorf("auto with TIMEZONE=Europe/Paris gave %+v, %v", resolution, err)
	}

	t.Setenv("GUIX_REGION", "mars")
	if _, err := ResolveMirrors(); err == nil {
		t.Error("ResolveMirrors with GUIX_REGION=mars returned no error")
	}
}

func TestDetectTimezone_PrefersTIMEZONEThenTZ(t *testing.T) {
	t.Setenv("TIMEZONE", "Asia/Tokyo")
	t.Setenv("TZ", "Europe/Paris")
	if got := detectTimezone(); got != "Asia/Tokyo" {
		t.Errorf("detectTimezone() = %q, want TIMEZONE value", got)
	}
	t.Setenv("TIMEZONE", "")
	expected := "Europe/Paris"
	if data, err := os.ReadFile("/etc/timezone"); err == nil && strings.TrimSpace(string(data)) != "" {
		expected = strings.TrimSpace(string(data)) // /etc/timezone outranks TZ
	}
	if got := detectTimezone(); got != expected {
		t.Errorf("detectTimezone() = %q, want %q", got, expected)
	}
}

func TestDescribeMirrors_ASCIIAndContent(t *testing.T) {
	resolution, _ := ResolveMirrorsFrom("", "Asia/Shanghai", "", "", "")
	line := DescribeMirrors(resolution)
	for _, want := range []string{"Mirrors: region=asia (detected from Asia/Shanghai)",
		"guix=" + SJTUGuixGitURL, "substitutes=" + SJTUSubstituteURL + " " + TUNASubstituteURL} {
		if !strings.Contains(line, want) {
			t.Errorf("DescribeMirrors = %q, missing %q", line, want)
		}
	}
	set, _ := ResolveMirrorsFrom("eu", "", "", "", "")
	if !strings.Contains(DescribeMirrors(set), "(set by GUIX_REGION=eu)") {
		t.Errorf("DescribeMirrors(set) = %q", DescribeMirrors(set))
	}
	none, _ := ResolveMirrorsFrom("", "", "", "", "")
	if !strings.Contains(DescribeMirrors(none), "region=global (detected, no timezone found)") {
		t.Errorf("DescribeMirrors(no tz) = %q", DescribeMirrors(none))
	}
	for _, text := range []string{line, DescribeMirrors(set), DescribeMirrors(none)} {
		for _, r := range text {
			if r > 127 {
				t.Errorf("non-ASCII rune %q in %q", r, text)
			}
		}
	}
}

func TestMirrorEnvironmentLines(t *testing.T) {
	resolution, _ := ResolveMirrorsFrom("asia", "", "", "", "")
	lines := strings.Join(MirrorEnvironmentLines(resolution), "\n")
	for _, want := range []string{"GUIX_REGION     - asia (set)", "GUIX_GIT_URL    - " + SJTUGuixGitURL,
		"NONGUIX_GIT_URL - " + DefaultNonguixGitURL, "GUIX_SUBSTITUTE_URLS - " + SJTUSubstituteURL} {
		if !strings.Contains(lines, want) {
			t.Errorf("MirrorEnvironmentLines missing %q:\n%s", want, lines)
		}
	}
	detected, _ := ResolveMirrorsFrom("", "", "", "", "")
	if !strings.Contains(MirrorEnvironmentLines(detected)[0], "auto, detected from no timezone found") {
		t.Errorf("detected row = %q", MirrorEnvironmentLines(detected)[0])
	}
}

// Test 8: nonguix first, then the asia list in order.
func TestSubstituteURLsArg_NonguixFirst(t *testing.T) {
	asia := MirrorsFor(RegionAsia)
	expected := "https://substitutes.nonguix.org https://mirror.sjtu.edu.cn/guix " +
		"https://mirrors.tuna.tsinghua.edu.cn/guix https://ci.guix.gnu.org https://bordeaux.guix.gnu.org"
	if got := SubstituteURLsArg(asia, true); got != expected {
		t.Errorf("SubstituteURLsArg(asia, true) = %q, want %q", got, expected)
	}
	if got := SubstituteURLsArg(asia, false); got != strings.Join(asia.SubstituteURLs, " ") {
		t.Errorf("SubstituteURLsArg(asia, false) = %q", got)
	}
	// Default sets reproduce the strings that were hard-coded before.
	global := MirrorsFor(RegionGlobal)
	if got := SubstituteURLsArg(global, true); got != "https://substitutes.nonguix.org https://ci.guix.gnu.org https://bordeaux.guix.gnu.org" {
		t.Errorf("global with nonguix = %q", got)
	}
	if got := SubstituteURLsArg(global, false); got != "https://ci.guix.gnu.org https://bordeaux.guix.gnu.org" {
		t.Errorf("global without nonguix = %q", got)
	}
}

func TestUsesDefaultHelpers(t *testing.T) {
	if !UsesDefaultGuixURL(MirrorsFor(RegionGlobal)) || UsesDefaultGuixURL(MirrorsFor(RegionAsia)) {
		t.Error("UsesDefaultGuixURL wrong")
	}
	if !UsesDefaultSubstitutes(MirrorsFor(RegionAmericas)) || UsesDefaultSubstitutes(MirrorsFor(RegionEurope)) ||
		UsesDefaultSubstitutes(MirrorsFor(RegionAsia)) {
		t.Error("UsesDefaultSubstitutes wrong")
	}
	if NonguixChannelURL(MirrorsFor(RegionGlobal)) != "https://gitlab.com/nonguix/nonguix" {
		t.Error("default nonguix channel URL must keep its historical spelling")
	}
	custom := ApplyMirrorOverrides(MirrorsFor(RegionGlobal), "", "https://example.org/n.git", "")
	if NonguixChannelURL(custom) != "https://example.org/n.git" {
		t.Error("overridden nonguix URL not used")
	}
	if got := SchemeStringList([]string{"a", "b"}); got != `(list "a" "b")` {
		t.Errorf("SchemeStringList = %q", got)
	}
}

func TestTimeMachineHelperCommand(t *testing.T) {
	expectedDefault := "guix time-machine -C /root/channels.scm -- system init --fallback -v6 /mnt/etc/config.scm /mnt --substitute-urls=\"https://substitutes.nonguix.org https://ci.guix.gnu.org https://bordeaux.guix.gnu.org\"\n"
	if got := TimeMachineHelperCommand("/root/channels.scm", MirrorsFor(RegionGlobal)); got != expectedDefault {
		t.Errorf("default helper command changed:\n got %q\nwant %q", got, expectedDefault)
	}
	if got := TimeMachineHelperCommand("/c.scm", MirrorsFor(RegionAsia)); !strings.Contains(got, "\"https://substitutes.nonguix.org https://mirror.sjtu.edu.cn/guix ") {
		t.Errorf("asia helper command = %q", got)
	}
}

func TestReceiptSubstituteLines(t *testing.T) {
	resolution, _ := ResolveMirrorsFrom("global", "", "", "", "")
	expected := []string{"- https://substitutes.nonguix.org", "- https://ci.guix.gnu.org", "- https://bordeaux.guix.gnu.org"}
	if got := ReceiptSubstituteLines(resolution); !reflect.DeepEqual(got, expected) {
		t.Errorf("default receipt lines = %v, want %v", got, expected)
	}
	asia, _ := ResolveMirrorsFrom("asia", "", "", "", "")
	if got := ReceiptSubstituteLines(asia); len(got) != 5 || got[1] != "- "+SJTUSubstituteURL {
		t.Errorf("asia receipt lines = %v", got)
	}
}

// Pre-change channel texts, captured as literals from the functions at
// 6898276 (SetupNonguixChannel unpinned branch, SetupDefaultChannels).
const preChangeNonguixUnpinned = `(cons* (channel
        (name 'nonguix)
        (url "https://gitlab.com/nonguix/nonguix")
        (introduction
         (make-channel-introduction
          "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
          (openpgp-fingerprint
           "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))))
       %default-channels)`

const preChangeDefaultUserChannels = `(cons* (channel
        (name 'nonguix)
        (url "https://gitlab.com/nonguix/nonguix")
        (branch "master")
        (introduction
         (make-channel-introduction
          "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
          (openpgp-fingerprint
           "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"))))
       %default-channels)`

// Pre-change framework-dual pinned template (format string), from 6898276.
const preChangePinnedTemplate = `(list
  (channel
    (name 'guix)
    (url "https://git.savannah.gnu.org/git/guix.git")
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
    (url "https://gitlab.com/nonguix/nonguix")
    (branch "master")
    ;; Channel HEAD as resolved on %s
    (commit "%s")
    (introduction
     (make-channel-introduction
      "897c1a470da759236cc11798f4e0a5f7d4d59fbc"
      (openpgp-fingerprint
       "2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5")))))`

// Test 6: default mirrors produce byte-identical channel text.
func TestChannelsContent_DefaultMirrorsByteIdentical(t *testing.T) {
	for _, region := range []Region{RegionGlobal, RegionAmericas, RegionEurope} {
		mirrors := MirrorsFor(region)
		if got := NonguixChannelsContent("framework", mirrors); got != preChangeNonguixUnpinned {
			t.Errorf("%s: unpinned nonguix channels changed:\n%s", region, got)
		}
		if got := NonguixChannelsContent("cloudzy", mirrors); got != preChangeNonguixUnpinned {
			t.Errorf("%s: unpinned (cloudzy) channels changed", region)
		}
		if got := DefaultUserChannelsContent(mirrors); got != preChangeDefaultUserChannels {
			t.Errorf("%s: default user channels changed:\n%s", region, got)
		}
		expectedPinned := fmt.Sprintf(preChangePinnedTemplate,
			FrameworkDualPinDate, FrameworkDualGuixCommit, FrameworkDualPinDate, FrameworkDualNonguixCommit)
		if got := NonguixChannelsContent("framework-dual", mirrors); got != expectedPinned {
			t.Errorf("%s: pinned channels changed:\n%s", region, got)
		}
	}
}

// Test 7: asia swaps only the guix URL; pin and introductions unchanged.
func TestChannelsContent_AsiaPinnedKeepsCommitsAndIntroductions(t *testing.T) {
	asia := NonguixChannelsContent("framework-dual", MirrorsFor(RegionAsia))
	if !strings.Contains(asia, `(url "https://mirror.sjtu.edu.cn/git/guix.git")`) {
		t.Errorf("asia pinned channels do not use the SJTU URL:\n%s", asia)
	}
	for _, want := range []string{
		`(commit "` + FrameworkDualGuixCommit + `")`,
		`(commit "` + FrameworkDualNonguixCommit + `")`,
		`"9edb3f66fd807b096b48283debdcddccfea34bad"`,
		`"BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"`,
		`"897c1a470da759236cc11798f4e0a5f7d4d59fbc"`,
		`"2A39 3FFF 68F4 EF7A 3D29  12AF 6F51 20A0 22FB B2D5"`,
	} {
		if !strings.Contains(asia, want) {
			t.Errorf("asia pinned channels lost %s", want)
		}
	}
	// Exactly the URL differs from the default text: nothing else moved.
	defaultText := NonguixChannelsContent("framework-dual", MirrorsFor(RegionGlobal))
	if strings.Replace(defaultText, DefaultGuixGitURL, SJTUGuixGitURL, 1) != asia {
		t.Error("asia pinned channels differ from default by more than the guix URL")
	}
}

// Non-default guix URL on the unpinned path: explicit guix channel with the
// same introduction, and the Scheme stays balanced.
func TestChannelsContent_AsiaUnpinnedExplicitGuixChannel(t *testing.T) {
	for name, text := range map[string]string{
		"nonguix-unpinned": NonguixChannelsContent("framework", MirrorsFor(RegionAsia)),
		"default-user":     DefaultUserChannelsContent(MirrorsFor(RegionAsia)),
	} {
		if strings.Contains(text, "%default-channels") {
			t.Errorf("%s: still uses %%default-channels with a mirror URL", name)
		}
		for _, want := range []string{"(name 'guix)", `(url "` + SJTUGuixGitURL + `")`,
			`"9edb3f66fd807b096b48283debdcddccfea34bad"`, `"BBB0 2DDF 2CEA F6A8 0D1D  E643 A2A0 6DF2 A33A 54FA"`} {
			if !strings.Contains(text, want) {
				t.Errorf("%s: missing %s:\n%s", name, want, text)
			}
		}
		if strings.Count(text, "(") != strings.Count(text, ")") {
			t.Errorf("%s: unbalanced parentheses:\n%s", name, text)
		}
	}
}

// Dry demonstration for the report: prints resolved sets, installs nothing.
// Run: go test ./lib/ -run TestMirrorResolutionDemo -v
func TestMirrorResolutionDemo(t *testing.T) {
	scenarios := []struct {
		name string
		env  map[string]string
	}{
		{"GUIX_REGION=asia", map[string]string{"GUIX_REGION": "asia"}},
		{"GUIX_REGION=auto TIMEZONE=Europe/Paris", map[string]string{"GUIX_REGION": "auto", "TIMEZONE": "Europe/Paris"}},
		{"no variables set", map[string]string{}},
	}
	for _, scenario := range scenarios {
		for _, key := range []string{"GUIX_REGION", "TIMEZONE", "GUIX_GIT_URL", "NONGUIX_GIT_URL", "GUIX_SUBSTITUTE_URLS"} {
			t.Setenv(key, scenario.env[key])
		}
		resolution, err := ResolveMirrors()
		if err != nil {
			t.Fatalf("%s: %v", scenario.name, err)
		}
		t.Logf("%s => [INFO] %s", scenario.name, DescribeMirrors(resolution))
	}
}

// Sanity: the doc for the purpose file exists alongside the code.
func TestMirrorsPurposeFileExists(t *testing.T) {
	if _, err := os.Stat(filepath.Join(".", "mirrors_purpose.txt")); err != nil {
		t.Errorf("lib/mirrors_purpose.txt missing: %v", err)
	}
}
