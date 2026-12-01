#!/bin/bash
# Builds, signs and installs MyUsage.app. stdout carries only the installed path; everything else goes to stderr.
set -euo pipefail

usage_line="usage: ./Scripts/install.sh [--open] [--carry-over-from <identifier>] [--help]"
app_identifier="io.laststance.MyUsage"

print_help() {
    cat <<EOF
$usage_line

Builds MyUsage, signs it and installs MyUsage.app. A running MyUsage from the
install folder is quit before the swap and started again afterwards. A new
build that is started and does not run gives way to the MyUsage it replaced,
except after --carry-over-from.

Options:
  --open   Start the new build and show its popover when the install finishes.
  --carry-over-from <identifier>
           Replace a MyUsage that has this earlier bundle identifier. Its
           sign-ins, settings and last reading are copied and read back before
           anything is replaced, and removed under the earlier identifier
           afterwards. macOS asks once for each stored sign-in.
  --help   Print this help and exit.

Environment:
  MYUSAGE_SIGN_IDENTITY    Signing identity for codesign. Default: the first
                           "Developer ID Application:" identity, otherwise ad hoc.
                           Set it to "-" to sign ad hoc on purpose.
  MYUSAGE_INSTALL_DIR      Folder that receives MyUsage.app. Default: ~/Applications.

Output:
  Standard output is one line, the installed path. Everything else goes to
  standard error. Each error ends with "fix:" and what to do next.

Exit status:
  0  Installed. A warning may have been printed (ADHOC_SIGNING, or
     PREVIOUS_LEFT_BEHIND: some data is still stored under the earlier
     identifier).
  1  Failed. The message names one of these codes, or is the build's own error:
       DESTINATION_OCCUPIED  Something that is not MyUsage is at the install
                             path. Nothing was replaced.
       STILL_RUNNING         MyUsage did not quit within 5 s. Nothing was
                             replaced.
       PROCESS_CHECK_FAILED  pgrep or lsof failed, so whether MyUsage runs is
                             not known. Before the swap nothing was replaced;
                             after it the new build stays and the MyUsage it
                             replaced is kept where the message says.
       CARRY_OVER_FAILED     The data of the earlier identifier was not moved.
                             Nothing of it was changed and the earlier app is in
                             place.
       RELAUNCH_FAILED       The new build is installed but did not start.
                             Nothing was installed before it, or
                             --carry-over-from moved the earlier app's data to
                             it.
       PREVIOUS_RESTORED     The new build did not start within 5 s, so the
                             MyUsage it replaced is back in place, and opened
                             again if it was running.
       RESTORE_FAILED        The new build did not start, and the MyUsage it
                             replaced could not be put back. The message says
                             where it is kept.
  2  UNKNOWN_OPTION: an argument this script does not know. Nothing was done.
EOF
}

# Whether $1 can be an earlier identifier of MyUsage: another name beside the current one, under the same owner. It
# names a folder and a preferences domain, where a difference in the letters' case is none.
is_earlier_identifier() {
    local owner="${app_identifier%.*}."
    [[ "$1" == "$owner"* && "${1#"$owner"}" =~ ^[A-Za-z0-9-]+$ ]] \
        && [[ "$(tr '[:upper:]' '[:lower:]' <<<"$1")" != "$(tr '[:upper:]' '[:lower:]' <<<"$app_identifier")" ]]
}

# Arguments are parsed before the lock re-exec so that a bad flag fails without touching anything.
locked=0
open_after=0
if [[ "${1:-}" == "--locked-install" ]]; then
    locked=1
    shift
fi
previous=""
while (( $# )); do
    case "$1" in
        --open) open_after=1 ;;
        --carry-over-from)
            previous="${2:-}"
            if ! is_earlier_identifier "$previous"; then
                echo "install: --carry-over-from needs the bundle identifier of an earlier MyUsage; nothing was done (UNKNOWN_OPTION). fix: rerun with that identifier. $usage_line" >&2
                exit 2
            fi
            shift ;;
        --help) print_help; exit 0 ;;
        *) echo "install: unknown option '$1'; nothing was done (UNKNOWN_OPTION). fix: rerun with an option from this line. $usage_line" >&2; exit 2 ;;
    esac
    shift
done

cd "$(dirname "$0")/.."
dest_dir="${MYUSAGE_INSTALL_DIR:-$HOME/Applications}"
mkdir -p "$dest_dir"
# A kernel lock covers the identity check, quit, replacement and rollback across simultaneous installs.
if (( ! locked )); then
    again=(--locked-install)
    (( open_after )) && again+=(--open)
    [[ -n "$previous" ]] && again+=(--carry-over-from "$previous")
    exec /usr/bin/lockf -k "$dest_dir/.myusage-install.lock" "$PWD/Scripts/install.sh" "${again[@]}"
fi

dest="$dest_dir/MyUsage.app"
# The path as the disk has it, symlinks resolved and in the stored letter case, is what a running executable
# reports. Both sides of the comparison in pids_to_quit go through realpath for that reason.
real_dest_dir="$(realpath "$dest_dir")"
dest_exe="$real_dest_dir/MyUsage.app/Contents/MacOS/MyUsage"

# Prints the pids of the MyUsage in the install folder: processes of that name whose executable is exactly $dest_exe.
# Returns 2 when the check itself failed, so that a pgrep or lsof error never passes for "MyUsage has quit".
pids_to_quit() {
    local pid exe pids listing status=0
    pids="$(pgrep -x MyUsage)" || status=$?
    # pgrep exits 1 when no process matches; 2 and 3 are its own errors, which say nothing about MyUsage.
    (( status <= 1 )) || return 2
    for pid in $pids; do
        if ! listing="$(lsof -a -p "$pid" -d txt -Fn 2>/dev/null)"; then
            # A process that quit in between has nothing to list. One that still runs could not be checked.
            if kill -0 "$pid" 2>/dev/null; then return 2; fi
            continue
        fi
        while IFS= read -r exe; do
            # lsof prefixes each name with "n"; other processes of that name (debug builds) do not match.
            [[ "$exe" == n* ]] || continue
            exe="${exe#n}"
            exe="$(realpath "$exe" 2>/dev/null || echo "$exe")"
            if [[ "$exe" == "$dest_exe" ]]; then
                echo "$pid"
                break
            fi
        done <<<"$listing"
    done
}

# Prints what pids_to_quit finds, or explains why the install stops and fails. Each caller adds `|| exit 1`: some
# run where bash ignores set -e, and a check that failed must never let the running app be replaced under it.
running_pids() {
    local pids
    if ! pids="$(pids_to_quit)"; then
        check_failed_before_swap
        return 1
    fi
    printf '%s' "$pids"
}

# Says that whether MyUsage runs could not be checked while nothing has been replaced yet. Called by running_pids and
# quit_running; relaunch, which runs after the swap, says it in its own words.
check_failed_before_swap() {
    echo "install: could not check whether MyUsage is running; nothing was replaced (PROCESS_CHECK_FAILED). fix: quit MyUsage from its … menu, check that pgrep and lsof run in Terminal, then rerun ./Scripts/install.sh" >&2
}

# Polls every 0.2 s for up to 5 s until nothing is left to quit ("gone") or the new build runs ("running"). Returns 1
# when the time ran out and 2 when the check itself failed. What a failed check means depends on whether the new build
# has already taken the earlier app's place, so each caller says it.
wait_for() {
    local want="$1" tries=0
    local pids
    while (( tries < 25 )); do
        pids="$(pids_to_quit)" || return 2
        [[ "$want" == gone && -z "$pids" ]] && return 0
        [[ "$want" == running && -n "$pids" ]] && return 0
        sleep 0.2
        tries=$((tries + 1))
    done
    return 1
}

# Sets sign_identity and prints which kind of identity is used, never its name or hash.
choose_identity() {
    local requested="${MYUSAGE_SIGN_IDENTITY:-}"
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
    local pids pid
    pids="$(running_pids)" || exit 1
    [[ -n "$pids" ]] || return 0
    was_running=1
    for pid in $pids; do
        kill -TERM "$pid" 2>/dev/null || true
    done
    local waited=0
    wait_for gone || waited=$?
    if (( waited == 0 )); then return 0; fi
    if (( waited == 2 )); then
        check_failed_before_swap
        exit 1
    fi
    pids="$(running_pids)" || exit 1
    pid="${pids%%$'\n'*}"
    echo "install: MyUsage (pid $pid) did not quit within 5 s; nothing was replaced (STILL_RUNNING). fix: quit MyUsage from its … menu, then rerun ./Scripts/install.sh" >&2
    exit 1
}

# Starts the new build through `open` on PATH (CI replaces it) and confirms that it runs. A new build that does not
# start gives way to the MyUsage it replaced (restore_previous). It stays when it replaced nothing, and after a move,
# which gave it the earlier app's data.
relaunch() {
    # Until the start is confirmed, what the new build replaced lies in the staging folder, which goes when this script
    # ends. Nothing cuts the script off before then, not Ctrl-C and not a closed terminal.
    trap '' HUP INT QUIT TERM PIPE
    if (( open_after )); then
        open "$dest" --args --show >&2 || true
    else
        open "$dest" >&2 || true
    fi
    local waited=0 kept="" fix="open \"$dest\""
    wait_for running || waited=$?
    if (( waited == 0 )); then return 0; fi
    if (( waited == 2 )); then
        # After the swap a failed check says nothing about the new build, which may be running: it stays in place, and
        # the MyUsage it replaced is kept beside it instead of going with the staging folder.
        if [[ -e "$stage/previous.app" ]]; then
            trap - EXIT
            kept=" The MyUsage it replaced is kept at $stage/previous.app."
            fix="open \"$dest\"; if it does not start, put the kept MyUsage in its place and open that"
        fi
        echo "install: installed, but whether MyUsage started could not be checked (PROCESS_CHECK_FAILED).$kept fix: $fix" >&2
        exit 1
    fi
    if [[ -e "$stage/previous.app" && -z "$previous" ]]; then restore_previous; fi
    echo "install: installed, but MyUsage did not start (RELAUNCH_FAILED). fix: open \"$dest\"" >&2
    exit 1
}

# Puts the MyUsage that the new build replaced back in place and opens it again if it was running. Called by relaunch
# when the new build did not start; it ends the script. An earlier app that cannot be put back keeps the staging
# folder, and the message names it.
restore_previous() {
    local reopened=""
    # The new build makes way first: it goes back into the staging folder, which goes when this script ends.
    if mv "$dest" "$app" && mv "$stage/previous.app" "$dest"; then
        # The message is last: writing to a closed terminal fails.
        if (( was_running )); then
            open "$dest" >&2 || true
            reopened=" and opened again"
        fi
        echo "install: the new build did not start within 5 s, so the MyUsage it replaced is back in place$reopened (PREVIOUS_RESTORED). fix: rerun ./Scripts/install.sh, and if this repeats, look in Console.app for a MyUsage crash report" >&2
        exit 1
    fi
    # The staging folder now holds the only copy of the earlier app, so nothing deletes it when the script ends.
    trap - EXIT
    echo "install: the new build did not start, and the MyUsage it replaced could not be put back; it is kept at $stage/previous.app (RESTORE_FAILED). fix: put it in place of \"$dest\" and open it, then delete \"$stage\"" >&2
    exit 1
}

# Build output goes to stderr so that stdout carries only the installed path.
swift build -c release --arch arm64 --product MyUsage >&2
products="$(swift build -c release --arch arm64 --show-bin-path)"
stage="$(mktemp -d "$dest_dir/.myusage-install.XXXXXX")"
app="$stage/MyUsage.app"
cleanup() {
    # A failed replacement must leave the previous installation recoverable.
    if [[ -e "$stage/previous.app" && ! -e "$dest" ]]; then
        mv "$stage/previous.app" "$dest" || { echo "Previous MyUsage preserved at $stage/previous.app" >&2; return 1; }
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
elif [[ -e "$dest" ]]; then
    found="$(identifier_of "$dest")"
    # Only a previous MyUsage may be replaced: one with this identifier, or with the earlier one the owner named.
    if [[ "$found" != "$app_identifier" && ( -z "$previous" || "$found" != "$previous" ) ]]; then
        hint=""
        if is_earlier_identifier "$found" && [[ -x "$dest/Contents/MacOS/MyUsage" ]]; then
            hint=". If it is your MyUsage from before 1.4, rerun with --carry-over-from $found"
        fi
        echo "install: Another application occupies $dest; nothing was replaced (DESTINATION_OCCUPIED). fix: move that bundle away or set MYUSAGE_INSTALL_DIR, then rerun ./Scripts/install.sh$hint" >&2
        exit 1
    fi
fi

# Copies what the earlier identifier stored, before anything is replaced. The new build does it, because only an app
# with the new identifier can create Keychain items that the new identifier may read. `arch` is looked up on PATH:
# CI replaces it, so that no check ever runs the real build.
carry_over() {
    arch -arm64 "$app/Contents/MacOS/MyUsage" --carry-over-from "$previous" >&2 && return 0
    # The earlier app was quit for the copy, so it comes back. The message is last: writing to a closed terminal fails.
    if (( was_running )); then open "$dest" >&2 || true; fi
    echo "install: the data of $previous was not copied; nothing of it was changed and nothing was replaced (CARRY_OVER_FAILED). fix: do what the line above says; 'this' is ./Scripts/install.sh with the same options" >&2
    exit 1
}

# Removes what the earlier identifier stored. The new build refuses unless its copy was complete.
erase_previous() {
    local status=0
    arch -arm64 "$dest/Contents/MacOS/MyUsage" --erase-previous "$previous" >&2 || status=$?
    if (( status == 3 )); then
        # The earlier app was used after its data was copied, or the copies cannot be read. Nothing was erased and the
        # new build was never opened, so what was installed before goes back, and the next run copies what it finds.
        mv "$dest" "$app"
        if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest"; fi
        if (( was_running )); then open "$dest" >&2 || true; fi
        echo "install: the data of $previous could not be moved; nothing of it was changed and what was installed before is back in place (CARRY_OVER_FAILED). fix: do what the line above says; 'this' is ./Scripts/install.sh with the same options" >&2
        exit 1
    elif (( status )); then
        echo "warning: some data is still stored under $previous (PREVIOUS_LEFT_BEHIND). fix: do what the line above says; 'this' is ./Scripts/install.sh with the same options" >&2
    fi
}

was_running=0
quit_running
if [[ -n "$previous" ]]; then
    # Nothing cuts the move off from here to its end, not Ctrl-C and not a closed terminal: in between the earlier app
    # lies in the staging folder, which goes when this script ends.
    trap '' HUP INT QUIT TERM PIPE
    carry_over
fi
if [[ -e "$dest" ]]; then
    mv "$dest" "$stage/previous.app"
fi
mv "$app" "$dest"
if [[ -n "$previous" ]]; then
    erase_previous
    trap - HUP INT QUIT TERM PIPE
fi
# A terminal that was closed meanwhile takes no line, and what was running is started again all the same.
echo "$dest" || true
# Start the new build only when one was running before or the owner asked for it.
if (( was_running || open_after )); then
    relaunch
fi
