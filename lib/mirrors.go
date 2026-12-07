package lib

// Region-aware mirror selection.
//
// Restores the behaviour of the deleted lib/mirrors.sh (removed in 289c2dd,
// recovered with `git show 289c2dd^:lib/mirrors.sh`) in Go. Everything in this
// file is pure except ResolveMirrors, the single entry point that reads the
// environment and /etc/timezone. See lib/mirrors_purpose.txt for why each
// region maps where it does, and lib/mirrors.md for the user-facing variables.

import (
	"fmt"
	"os"
	"strings"
)

// Region is one of a closed set of mirror regions.
type Region string

// The closed set of regions. Any other value is rejected by ParseRegion.
const (
	RegionGlobal   Region = "global"
	RegionAmericas Region = "americas"
	RegionEurope   Region = "europe"
	RegionAsia     Region = "asia"
)

// AllRegions lists every region, in the order they are documented.
var AllRegions = []Region{RegionGlobal, RegionAmericas, RegionEurope, RegionAsia}

// Default URLs. These are the global/americas values from the old
// mirrors.sh and equal the URLs that were hard-coded before mirrors returned.
const (
	DefaultGuixGitURL    = "https://git.savannah.gnu.org/git/guix.git"
	DefaultNonguixGitURL = "https://gitlab.com/nonguix/nonguix.git"
	NonguixSubstituteURL = "https://substitutes.nonguix.org"
	OfficialCISubstitute = "https://ci.guix.gnu.org"
	OfficialBordeauxSubs = "https://bordeaux.guix.gnu.org"
	SJTUGuixGitURL       = "https://mirror.sjtu.edu.cn/git/guix.git"
	SJTUSubstituteURL    = "https://mirror.sjtu.edu.cn/guix"
	TUNASubstituteURL    = "https://mirrors.tuna.tsinghua.edu.cn/guix"
)

// nonguixChannelURLSpelling is how the nonguix URL has always been written in
// generated channel files (no ".git"). mirrors.sh spelled the same repository
// with ".git". NonguixChannelURL maps one to the other so the default channel
// text stays byte-identical to what was generated before mirrors returned.
const nonguixChannelURLSpelling = "https://gitlab.com/nonguix/nonguix"

// MirrorSet is the set of URLs an install uses for one region.
type MirrorSet struct {
	GuixGitURL     string   // guix channel / guix pull --url
	NonguixGitURL  string   // nonguix channel
	SubstituteURLs []string // ordered; does NOT include the nonguix server
}

// MirrorResolution is what ResolveMirrors settled on, for use and for logging.
type MirrorResolution struct {
	Region   Region
	Detected bool   // true when the region came from a timezone, false when set
	Source   string // the timezone it was detected from, or the GUIX_REGION value
	Mirrors  MirrorSet
}

// ParseRegion parses a GUIX_REGION value. It accepts the old mirrors.sh
// spellings case-insensitively. "" and "auto" return auto=true. Any other
// value is an error naming the accepted values; there is no silent fallback.
func ParseRegion(value string) (region Region, auto bool, err error) {
	switch strings.ToLower(strings.TrimSpace(value)) {
	case "", "auto":
		return "", true, nil
	case "asia", "china", "cn":
		return RegionAsia, false, nil
	case "europe", "eu":
		return RegionEurope, false, nil
	case "americas", "us", "na":
		return RegionAmericas, false, nil
	case "global":
		return RegionGlobal, false, nil
	}
	return "", false, fmt.Errorf(
		"unknown GUIX_REGION %q: accepted values are auto, global, americas (us, na), europe (eu), asia (china, cn)",
		value)
}

// RegionFromTimezone is the old detect_region table, verbatim.
func RegionFromTimezone(timezone string) Region {
	switch {
	case timezone == "Asia/Shanghai", timezone == "Asia/Hong_Kong", timezone == "Asia/Tokyo",
		timezone == "Asia/Seoul", timezone == "Asia/Singapore":
		return RegionAsia
	case strings.HasPrefix(timezone, "Europe/"), strings.HasPrefix(timezone, "Africa/"):
		return RegionEurope
	case strings.HasPrefix(timezone, "America/"), strings.HasPrefix(timezone, "US/"):
		return RegionAmericas
	}
	return RegionGlobal
}

// MirrorsFor returns the per-region values from the old mirrors.sh, verbatim.
// Each call returns a fresh slice, so callers may not alias each other.
func MirrorsFor(region Region) MirrorSet {
	switch region {
	case RegionAsia:
		return MirrorSet{
			GuixGitURL:    SJTUGuixGitURL,
			NonguixGitURL: DefaultNonguixGitURL,
			SubstituteURLs: []string{
				SJTUSubstituteURL,
				TUNASubstituteURL,
				OfficialCISubstitute,
				OfficialBordeauxSubs,
			},
		}
	case RegionEurope:
		return MirrorSet{
			GuixGitURL:     DefaultGuixGitURL,
			NonguixGitURL:  DefaultNonguixGitURL,
			SubstituteURLs: []string{OfficialBordeauxSubs, OfficialCISubstitute},
		}
	}
	// americas and global are identical.
	return MirrorSet{
		GuixGitURL:     DefaultGuixGitURL,
		NonguixGitURL:  DefaultNonguixGitURL,
		SubstituteURLs: []string{OfficialCISubstitute, OfficialBordeauxSubs},
	}
}

// ApplyMirrorOverrides applies GUIX_GIT_URL, NONGUIX_GIT_URL and
// GUIX_SUBSTITUTE_URLS (space-separated) to a mirror set. Each override is
// per-field; an empty (or whitespace-only) value changes nothing. Pure: the
// caller passes the environment values in.
func ApplyMirrorOverrides(mirrors MirrorSet, guixGitURL, nonguixGitURL, substituteURLs string) MirrorSet {
	result := MirrorSet{
		GuixGitURL:     mirrors.GuixGitURL,
		NonguixGitURL:  mirrors.NonguixGitURL,
		SubstituteURLs: append([]string(nil), mirrors.SubstituteURLs...),
	}
	if trimmed := strings.TrimSpace(guixGitURL); trimmed != "" {
		result.GuixGitURL = trimmed
	}
	if trimmed := strings.TrimSpace(nonguixGitURL); trimmed != "" {
		result.NonguixGitURL = trimmed
	}
	if fields := strings.Fields(substituteURLs); len(fields) > 0 {
		result.SubstituteURLs = fields
	}
	return result
}

// ResolveMirrorsFrom is the pure core of ResolveMirrors: given the raw
// GUIX_REGION value, the timezone to use for auto detection, and the three
// override values, it returns the resolution or a GUIX_REGION error.
func ResolveMirrorsFrom(regionValue, timezone, guixGitURL, nonguixGitURL, substituteURLs string) (MirrorResolution, error) {
	region, auto, err := ParseRegion(regionValue)
	if err != nil {
		return MirrorResolution{}, err
	}
	resolution := MirrorResolution{Region: region, Source: strings.TrimSpace(regionValue)}
	if auto {
		resolution.Region = RegionFromTimezone(timezone)
		resolution.Detected = true
		resolution.Source = timezone
	}
	resolution.Mirrors = ApplyMirrorOverrides(MirrorsFor(resolution.Region), guixGitURL, nonguixGitURL, substituteURLs)
	return resolution, nil
}

// ResolveMirrors is the single impure entry point. It reads GUIX_REGION,
// the override variables, and for auto detection TIMEZONE, then
// /etc/timezone, then TZ.
func ResolveMirrors() (MirrorResolution, error) {
	return ResolveMirrorsFrom(
		os.Getenv("GUIX_REGION"),
		detectTimezone(),
		os.Getenv("GUIX_GIT_URL"),
		os.Getenv("NONGUIX_GIT_URL"),
		os.Getenv("GUIX_SUBSTITUTE_URLS"))
}

// detectTimezone returns the first non-empty of TIMEZONE, /etc/timezone, TZ.
func detectTimezone() string {
	if tz := strings.TrimSpace(os.Getenv("TIMEZONE")); tz != "" {
		return tz
	}
	if data, err := os.ReadFile("/etc/timezone"); err == nil {
		if tz := strings.TrimSpace(string(data)); tz != "" {
			return tz
		}
	}
	return strings.TrimSpace(os.Getenv("TZ"))
}

// DescribeMirrors renders the one-line, ASCII-only summary logged at the start
// of system init, e.g.
//
//	Mirrors: region=asia (detected from Asia/Shanghai) guix=... nonguix=... substitutes=a b
func DescribeMirrors(resolution MirrorResolution) string {
	var how string
	switch {
	case resolution.Detected && resolution.Source == "":
		how = "detected, no timezone found"
	case resolution.Detected:
		how = "detected from " + resolution.Source
	default:
		how = "set by GUIX_REGION=" + resolution.Source
	}
	return fmt.Sprintf("Mirrors: region=%s (%s) guix=%s nonguix=%s substitutes=%s",
		resolution.Region, how,
		resolution.Mirrors.GuixGitURL, resolution.Mirrors.NonguixGitURL,
		strings.Join(resolution.Mirrors.SubstituteURLs, " "))
}

// SubstituteURLList returns the substitute URLs to pass to guix, with the
// nonguix server first when withNonguix is true.
func SubstituteURLList(mirrors MirrorSet, withNonguix bool) []string {
	urls := []string{}
	if withNonguix {
		urls = append(urls, NonguixSubstituteURL)
	}
	return append(urls, mirrors.SubstituteURLs...)
}

// SubstituteURLsArg returns SubstituteURLList joined by spaces, the form
// --substitute-urls= expects.
func SubstituteURLsArg(mirrors MirrorSet, withNonguix bool) string {
	return strings.Join(SubstituteURLList(mirrors, withNonguix), " ")
}

// UsesDefaultGuixURL reports whether the guix channel URL is the default, in
// which case unpinned channel files keep using %default-channels.
func UsesDefaultGuixURL(mirrors MirrorSet) bool {
	return mirrors.GuixGitURL == DefaultGuixGitURL
}

// UsesDefaultSubstitutes reports whether the substitute list equals the
// global default, in which case generated system configs keep using
// %default-substitute-urls.
func UsesDefaultSubstitutes(mirrors MirrorSet) bool {
	defaults := MirrorsFor(RegionGlobal).SubstituteURLs
	if len(mirrors.SubstituteURLs) != len(defaults) {
		return false
	}
	for index, url := range defaults {
		if mirrors.SubstituteURLs[index] != url {
			return false
		}
	}
	return true
}

// NonguixChannelURL returns the URL to write into a nonguix channel form. The
// default is written in its historical spelling, without ".git".
func NonguixChannelURL(mirrors MirrorSet) string {
	if mirrors.NonguixGitURL == DefaultNonguixGitURL {
		return nonguixChannelURLSpelling
	}
	return mirrors.NonguixGitURL
}

// SchemeStringList renders strings as a Scheme (list "a" "b" ...) expression.
func SchemeStringList(values []string) string {
	quoted := make([]string, len(values))
	for index, value := range values {
		quoted[index] = fmt.Sprintf("%q", value)
	}
	return "(list " + strings.Join(quoted, " ") + ")"
}

// MirrorEnvironmentLines renders the "Environment variables used by this
// step" rows for the mirror variables, showing the resolved values. Pure.
func MirrorEnvironmentLines(resolution MirrorResolution) []string {
	regionText := string(resolution.Region)
	if resolution.Detected {
		regionText += " (auto, detected from " + orNone(resolution.Source) + ")"
	} else {
		regionText += " (set)"
	}
	return []string{
		"  GUIX_REGION     - " + regionText,
		"  GUIX_GIT_URL    - " + resolution.Mirrors.GuixGitURL,
		"  NONGUIX_GIT_URL - " + resolution.Mirrors.NonguixGitURL,
		"  GUIX_SUBSTITUTE_URLS - " + strings.Join(resolution.Mirrors.SubstituteURLs, " "),
	}
}

// orNone returns value, or "no timezone found" when it is empty.
func orNone(value string) string {
	if value == "" {
		return "no timezone found"
	}
	return value
}

// PrintMirrorEnvironment prints MirrorEnvironmentLines for the current
// environment, or an [ERROR] row when GUIX_REGION is invalid. Used by the
// install steps' warnings listings.
func PrintMirrorEnvironment() {
	resolution, err := ResolveMirrors()
	if err != nil {
		fmt.Printf("  GUIX_REGION     - [ERROR] %v\n", err)
		return
	}
	for _, line := range MirrorEnvironmentLines(resolution) {
		fmt.Println(line)
	}
}
