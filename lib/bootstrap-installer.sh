#!/run/current-system/profile/bin/bash
set -euo pipefail

# Bootstrap forwarder.  The documented entry point stays this URL:
#   curl -fsSL https://raw.githubusercontent.com/durantschoon/guix-platform-install/main/lib/bootstrap-installer.sh | bash -s -- <platform>
# It downloads lib/bootstrap-installer.scm from the same repository and ref
# (GUIX_INSTALL_REPO, GUIX_INSTALL_REF) and runs it with guile, passing the
# arguments and environment through.  All the logic lives in the .scm, which
# also checks its own SHA-256 against the SOURCE_MANIFEST.txt the user
# confirms.  See lib/bootstrap-installer_purpose.txt.
#
# Everything is inside main, called on the last line, so that under
# `curl | bash` bash has read the whole script before any child runs.
# guile runs as a child, not with exec (CLAUDE.md, Common Pitfalls 6).

main() {
    local owner="${GUIX_INSTALL_REPO:-durantschoon/guix-platform-install}"
    local ref="${GUIX_INSTALL_REF:-main}"
    local url="https://raw.githubusercontent.com/${owner}/${ref}/lib/bootstrap-installer.scm"
    local guile=/run/current-system/profile/bin/guile status=0
    tmp=$(mktemp)
    trap 'rm -f "$tmp"' EXIT
    curl -fsSL "$url" -o "$tmp" || { echo "Error: Failed to download ${url}"; exit 1; }
    if { : </dev/tty; } 2>/dev/null; then
        "$guile" --no-auto-compile -s "$tmp" "$@" </dev/tty || status=$?
    else
        "$guile" --no-auto-compile -s "$tmp" "$@" || status=$?
    fi
    exit "$status"
}

main "$@"
