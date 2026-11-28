#!/bin/bash
# Builds, signs and installs RabbitBar.app. stdout carries only the installed path; everything else goes to stderr.
set -euo pipefail

usage_line="usage: ./Scripts/install.sh [--open] [--help]"

print_help() {
    cat <<EOF
$usage_line

Builds RabbitBar, signs it and installs RabbitBar.app. A running RabbitBar
from the install folder is quit before the swap and started again afterwards.

Options:
  --open   Start the new build and show its popover when the install finishes.
  --help   Print this help and exit.

Environment:
  RABBITBAR_SIGN_IDENTITY  Signing identity for codesign. Default: the first
                           "Developer ID Application:" identity, otherwise ad hoc.
                           Set it to "-" to sign ad hoc on purpose.
  RABBITBAR_INSTALL_DIR    Folder that receives RabbitBar.app. Default: ~/Applications.

Output:
  Standard output is one line, the installed path. Everything else goes to
  standard error. Each error ends with "fix:" and what to do next.

Exit status:
  0  Installed. A warning may have been printed (ADHOC_SIGNING).
  1  Failed. The message names one of these codes, or is the build's own error:
       DESTINATION_OCCUPIED  Something that is not RabbitBar is at the install
                             path. Nothing was replaced.
       STILL_RUNNING         RabbitBar did not quit within 5 s. Nothing was replaced.
       RELAUNCH_FAILED       The new build is installed but did not start.
  2  UNKNOWN_OPTION: an argument this script does not know. Nothing was done.
EOF
}

# Arguments are parsed before the lock re-exec so that a bad flag fails without touching anything.
locked=0
open_after=0
if [[ "${1:-}" == "--locked-install" ]]; then
    locked=1
    shift
fi
for arg in "$@"; do
    case "$arg" in
        --open) open_after=1 ;;
        --help) print_help; exit 0 ;;
        *) echo "install: unknown option '$arg' (UNKNOWN_OPTION). $usage_line" >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
dest_dir="${RABBITBAR_INSTALL_DIR:-$HOME/Applications}"
mkdir -p "$dest_dir"
# A kernel lock covers the identity check, quit, replacement and rollback across simultaneous installs.
if (( ! locked )); then
    open_flag=""
    (( open_after )) && open_flag="--open"
    # shellcheck disable=SC2086 # open_flag is either empty or one fixed word
    exec /usr/bin/lockf -k "$dest_dir/.rabbitbar-install.lock" "$PWD/Scripts/install.sh" --locked-install $open_flag
fi

dest="$dest_dir/RabbitBar.app"
# The path as the disk has it, symlinks resolved and in the stored letter case, is what a running executable
# reports. Both sides of the comparison in pids_in_dest go through realpath for that reason.
dest_exe="$(realpath "$dest_dir")/RabbitBar.app/Contents/MacOS/RabbitBar"

# Prints the pids of RabbitBar processes whose executable is exactly $dest_exe.
pids_in_dest() {
    local pid exe
    for pid in $(pgrep -x RabbitBar || true); do
        while IFS= read -r exe; do
            # lsof prefixes each name with "n"; other processes named RabbitBar (debug builds) do not match.
            [[ "$exe" == n* ]] || continue
            exe="${exe#n}"
            exe="$(realpath "$exe" 2>/dev/null || echo "$exe")"
            if [[ "$exe" == "$dest_exe" ]]; then
                echo "$pid"
                break
            fi
        done < <(lsof -a -p "$pid" -d txt -Fn 2>/dev/null || true)
    done
}

# Polls every 0.2 s for up to 5 s until pids_in_dest is empty ("gone") or not ("running").
wait_for() {
    local want="$1" tries=0 found
    while (( tries < 25 )); do
        found="$(pids_in_dest)"
        [[ "$want" == gone && -z "$found" ]] && return 0
        [[ "$want" == running && -n "$found" ]] && return 0
        sleep 0.2
        tries=$((tries + 1))
    done
    return 1
}

# Sets sign_identity and prints which kind of identity is used, never its name or hash.
choose_identity() {
    if [[ -n "${RABBITBAR_SIGN_IDENTITY:-}" ]]; then
        sign_identity="$RABBITBAR_SIGN_IDENTITY"
        if [[ "$sign_identity" == "-" ]]; then
            echo "install: signed ad hoc (requested by RABBITBAR_SIGN_IDENTITY)" >&2
        else
            echo "install: signed with the identity in RABBITBAR_SIGN_IDENTITY" >&2
        fi
        return
    fi
    # The hash of the first valid "Developer ID Application:" identity; the hash avoids ambiguous names.
    sign_identity="$(security find-identity -v -p codesigning 2>/dev/null \
        | awk '/"Developer ID Application: / { print $2; exit }')"
    if [[ -n "$sign_identity" ]]; then
        echo "install: signed with Developer ID" >&2
    else
        sign_identity="-"
        echo "install: signed ad hoc" >&2
        echo "warning: signed ad hoc, no Developer ID identity found; macOS will ask for Keychain permission again after every install (ADHOC_SIGNING). fix: set RABBITBAR_SIGN_IDENTITY to an identity listed by 'security find-identity -v -p codesigning', then rerun" >&2
    fi
}

# Sends SIGTERM to the RabbitBar in the install folder and stops the install if it stays.
quit_running() {
    local pids pid
    pids="$(pids_in_dest)"
    [[ -n "$pids" ]] || return 0
    was_running=1
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    wait_for gone && return 0
    pid="$(pids_in_dest | head -n 1)"
    echo "install: RabbitBar (pid $pid) did not quit within 5 s; nothing was replaced (STILL_RUNNING). fix: quit RabbitBar from its … menu, then rerun ./Scripts/install.sh" >&2
    exit 1
}

# Starts the new build through `open` on PATH (CI replaces it) and confirms that it runs.
relaunch() {
    if (( open_after )); then
        open "$dest" --args --show >&2 || true
    else
        open "$dest" >&2 || true
    fi
    wait_for running && return 0
    echo "install: installed, but RabbitBar did not start (RELAUNCH_FAILED). fix: open \"$dest\"" >&2
    exit 1
}

# Build output goes to stderr so that stdout carries only the installed path.
swift build -c release --arch arm64 --product RabbitBar >&2
products="$(swift build -c release --arch arm64 --show-bin-path)"
stage="$(mktemp -d "$dest_dir/.rabbitbar-install.XXXXXX")"
app="$stage/RabbitBar.app"
cleanup() {
    # A failed replacement must leave the previous installation recoverable.
    if [[ -e "$stage/previous.app" && ! -e "$dest" ]]; then
        mv "$stage/previous.app" "$dest" || { echo "Previous RabbitBar preserved at $stage/previous.app" >&2; return 1; }
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
install -m 755 "$products/RabbitBar" "$app/Contents/MacOS/RabbitBar"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
choose_identity
# The app needs no entitlement: it sends no Apple events and runs outside the sandbox.
codesign --force --sign "$sign_identity" --options runtime --timestamp=none "$app" >&2
codesign --verify --strict "$app" >&2
if [[ -L "$dest" ]]; then
    echo "install: A symbolic link occupies $dest; nothing was replaced (DESTINATION_OCCUPIED). fix: remove that link or set RABBITBAR_INSTALL_DIR, then rerun ./Scripts/install.sh" >&2
    exit 1
elif [[ -e "$dest" ]]; then
    identifier="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/Contents/Info.plist" 2>/dev/null || true)"
    # Only a previous RabbitBar may be replaced.
    if [[ "$identifier" != io.laststance.RabbitBar ]]; then
        echo "install: Another application occupies $dest; nothing was replaced (DESTINATION_OCCUPIED). fix: move that bundle away or set RABBITBAR_INSTALL_DIR, then rerun ./Scripts/install.sh" >&2
        exit 1
    fi
    was_running=0
    quit_running
    mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
echo "$dest"
# Start the new build only when one was running before or the owner asked for it.
if (( ${was_running:-0} || open_after )); then
    relaunch
fi
