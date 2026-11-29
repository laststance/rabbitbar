#!/bin/bash
# Builds, signs and installs MyUsage.app. stdout carries only the installed path; everything else goes to stderr.
# The app was called RabbitBar before 1.3: a RabbitBar.app in the install folder is replaced, and the RABBITBAR_*
# variables are still read.
set -euo pipefail

usage_line="usage: ./Scripts/install.sh [--open] [--help]"

print_help() {
    cat <<EOF
$usage_line

Builds MyUsage, signs it and installs MyUsage.app. A running MyUsage from the
install folder is quit before the swap and started again afterwards. A
RabbitBar.app in the install folder, the app's previous name, is replaced the
same way and removed.

Options:
  --open   Start the new build and show its popover when the install finishes.
  --help   Print this help and exit.

Environment:
  MYUSAGE_SIGN_IDENTITY    Signing identity for codesign. Default: the first
                           "Developer ID Application:" identity, otherwise ad hoc.
                           Set it to "-" to sign ad hoc on purpose.
  MYUSAGE_INSTALL_DIR      Folder that receives MyUsage.app. Default: ~/Applications.
  RABBITBAR_SIGN_IDENTITY, RABBITBAR_INSTALL_DIR
                           The earlier names. Each is still read when its
                           MYUSAGE_ name is unset; when both are set the
                           MYUSAGE_ name wins.

Output:
  Standard output is one line, the installed path. Everything else goes to
  standard error. Each error ends with "fix:" and what to do next.

Exit status:
  0  Installed. A warning may have been printed (ADHOC_SIGNING).
  1  Failed. The message names one of these codes, or is the build's own error:
       DESTINATION_OCCUPIED  Something that is not MyUsage is at the install
                             path. Nothing was replaced.
       STILL_RUNNING         MyUsage, or the RabbitBar it replaces, did not quit
                             within 5 s. Nothing was replaced.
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
        *) echo "install: unknown option '$arg'; nothing was done (UNKNOWN_OPTION). fix: rerun with an option from this line. $usage_line" >&2; exit 2 ;;
    esac
done

cd "$(dirname "$0")/.."
# The MYUSAGE_ name wins; the RABBITBAR_ name is the fallback, so notes and rules written before 1.3 still
# send an install where they say.
dest_dir="${MYUSAGE_INSTALL_DIR:-${RABBITBAR_INSTALL_DIR:-$HOME/Applications}}"
mkdir -p "$dest_dir"
# A kernel lock covers the identity check, quit, replacement and rollback across simultaneous installs. The lock
# file keeps its first name, so an install from a checkout older than 1.3 waits for this one and the reverse.
if (( ! locked )); then
    open_flag=""
    (( open_after )) && open_flag="--open"
    # shellcheck disable=SC2086 # open_flag is either empty or one fixed word
    exec /usr/bin/lockf -k "$dest_dir/.rabbitbar-install.lock" "$PWD/Scripts/install.sh" --locked-install $open_flag
fi

# One note per earlier variable that decided something, so the owner learns the new name.
if [[ -z "${MYUSAGE_INSTALL_DIR:-}" && -n "${RABBITBAR_INSTALL_DIR:-}" ]]; then
    echo "install: RABBITBAR_INSTALL_DIR still works; its new name is MYUSAGE_INSTALL_DIR" >&2
fi
if [[ -z "${MYUSAGE_SIGN_IDENTITY:-}" && -n "${RABBITBAR_SIGN_IDENTITY:-}" ]]; then
    echo "install: RABBITBAR_SIGN_IDENTITY still works; its new name is MYUSAGE_SIGN_IDENTITY" >&2
fi

app_identifier="io.laststance.RabbitBar"
dest="$dest_dir/MyUsage.app"
legacy="$dest_dir/RabbitBar.app"
# The path as the disk has it, symlinks resolved and in the stored letter case, is what a running executable
# reports. Both sides of the comparison in pids_of go through realpath for that reason.
real_dest_dir="$(realpath "$dest_dir")"
dest_exe="$real_dest_dir/MyUsage.app/Contents/MacOS/MyUsage"
legacy_exe="$real_dest_dir/RabbitBar.app/Contents/MacOS/RabbitBar"
# Set to 1 once the RabbitBar.app in the install folder is known to be the previous version of this app.
legacy_ours=0

# Prints the pids of processes named $1 whose executable is exactly $2.
pids_of() {
    local name="$1" wanted="$2" pid exe
    for pid in $(pgrep -x "$name" || true); do
        while IFS= read -r exe; do
            # lsof prefixes each name with "n"; other processes of that name (debug builds) do not match.
            [[ "$exe" == n* ]] || continue
            exe="${exe#n}"
            exe="$(realpath "$exe" 2>/dev/null || echo "$exe")"
            if [[ "$exe" == "$wanted" ]]; then
                echo "$pid"
                break
            fi
        done < <(lsof -a -p "$pid" -d txt -Fn 2>/dev/null || true)
    done
}

# Prints the pids this install has to quit: MyUsage from the install folder, and the RabbitBar it replaces.
pids_to_quit() {
    pids_of MyUsage "$dest_exe"
    if (( legacy_ours )); then
        pids_of RabbitBar "$legacy_exe"
    fi
}

# Polls every 0.2 s for up to 5 s until nothing is left to quit ("gone") or the new build runs ("running").
wait_for() {
    local want="$1" tries=0
    while (( tries < 25 )); do
        [[ "$want" == gone && -z "$(pids_to_quit)" ]] && return 0
        [[ "$want" == running && -n "$(pids_of MyUsage "$dest_exe")" ]] && return 0
        sleep 0.2
        tries=$((tries + 1))
    done
    return 1
}

# Sets sign_identity and prints which kind of identity is used, never its name or hash.
choose_identity() {
    local requested="${MYUSAGE_SIGN_IDENTITY:-${RABBITBAR_SIGN_IDENTITY:-}}"
    if [[ -n "$requested" ]]; then
        sign_identity="$requested"
        if [[ "$sign_identity" == "-" ]]; then
            echo "install: signed ad hoc (requested by MYUSAGE_SIGN_IDENTITY)" >&2
        else
            echo "install: signed with the identity in MYUSAGE_SIGN_IDENTITY" >&2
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
        echo "warning: signed ad hoc, no Developer ID identity found; macOS will ask for Keychain permission again after every install (ADHOC_SIGNING). fix: set MYUSAGE_SIGN_IDENTITY to an identity listed by 'security find-identity -v -p codesigning', then rerun" >&2
    fi
}

# Sends SIGTERM to the running copies in the install folder and stops the install if one stays.
quit_running() {
    local pids pid name
    pids="$(pids_to_quit)"
    [[ -n "$pids" ]] || return 0
    was_running=1
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    wait_for gone && return 0
    pid="$(pids_to_quit | head -n 1)"
    # The message names the app that stayed, which is RabbitBar while the previous version is being replaced.
    name="$(basename "$(ps -o comm= -p "$pid" 2>/dev/null || echo MyUsage)")"
    echo "install: $name (pid $pid) did not quit within 5 s; nothing was replaced (STILL_RUNNING). fix: quit $name from its … menu, then rerun ./Scripts/install.sh" >&2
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
    echo "install: installed, but MyUsage did not start (RELAUNCH_FAILED). fix: open \"$dest\"" >&2
    exit 1
}

# Build output goes to stderr so that stdout carries only the installed path.
swift build -c release --arch arm64 --product MyUsage >&2
products="$(swift build -c release --arch arm64 --show-bin-path)"
stage="$(mktemp -d "$dest_dir/.myusage-install.XXXXXX")"
app="$stage/MyUsage.app"
installed=0
cleanup() {
    # A failed replacement must leave the previous installation recoverable, under whichever name it had.
    if [[ -e "$stage/previous.app" && ! -e "$dest" ]]; then
        mv "$stage/previous.app" "$dest" || { echo "Previous MyUsage preserved at $stage/previous.app" >&2; return 1; }
    fi
    if (( ! installed )) && [[ -e "$stage/legacy.app" && ! -e "$legacy" ]]; then
        mv "$stage/legacy.app" "$legacy" || { echo "Previous RabbitBar preserved at $stage/legacy.app" >&2; return 1; }
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
mkdir -p "$app/Contents/MacOS"
install -m 755 "$products/MyUsage" "$app/Contents/MacOS/MyUsage"
install -m 644 Packaging/Info.plist "$app/Contents/Info.plist"
choose_identity
# The app needs no entitlement: it sends no Apple events and runs outside the sandbox.
codesign --force --sign "$sign_identity" --options runtime --timestamp=none "$app" >&2
codesign --verify --strict "$app" >&2

# Prints the bundle identifier of the bundle at $1, or nothing.
identifier_of() {
    /usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/Contents/Info.plist" 2>/dev/null || true
}

if [[ -L "$dest" ]]; then
    echo "install: A symbolic link occupies $dest; nothing was replaced (DESTINATION_OCCUPIED). fix: remove that link or set MYUSAGE_INSTALL_DIR, then rerun ./Scripts/install.sh" >&2
    exit 1
elif [[ -e "$dest" && "$(identifier_of "$dest")" != "$app_identifier" ]]; then
    # Only a previous MyUsage may be replaced.
    echo "install: Another application occupies $dest; nothing was replaced (DESTINATION_OCCUPIED). fix: move that bundle away or set MYUSAGE_INSTALL_DIR, then rerun ./Scripts/install.sh" >&2
    exit 1
fi
# A RabbitBar.app beside it is this app under its previous name only when it carries the same identifier.
if [[ -e "$legacy" || -L "$legacy" ]]; then
    if [[ ! -L "$legacy" && "$(identifier_of "$legacy")" == "$app_identifier" ]]; then
        legacy_ours=1
    else
        echo "install: left $legacy alone: it is not the previous RabbitBar" >&2
    fi
fi
was_running=0
quit_running
if [[ -e "$dest" ]]; then
    mv "$dest" "$stage/previous.app"
fi
if (( legacy_ours )); then
    mv "$legacy" "$stage/legacy.app"
fi
mv "$app" "$dest"
installed=1
echo "$dest"
if (( legacy_ours )); then
    echo "install: replaced RabbitBar.app, the app's previous name, with MyUsage.app" >&2
fi
# Start the new build only when one was running before or the owner asked for it.
if (( was_running || open_after )); then
    relaunch
fi
