#!/bin/bash
# Checks the contract of Scripts/install.sh: flags, stdout, each error code with its exit status, and the move from
# an earlier bundle identifier.
# Every install goes into a fresh temporary folder, and quit, relaunch and the move use stand-in processes, a fake
# `open` and a fake `arch`, so no real MyUsage is ever started.
set -euo pipefail
cd "$(dirname "$0")/../.."
unset MYUSAGE_INSTALL_DIR
export MYUSAGE_SIGN_IDENTITY="-"

work="$(mktemp -d)"
standin_pid=""
finish() {
    [[ -n "$standin_pid" ]] && kill -KILL "$standin_pid" 2>/dev/null || true
    # A check may have left an install folder read-only.
    chmod -R u+w "$work" 2>/dev/null || true
    rm -rf "$work"
}
trap finish EXIT

fail() {
    echo "::error::installer contract: $1" >&2
    for file in "$work"/out "$work"/err; do
        [[ -f "$file" ]] && { echo "--- $file" >&2; cat "$file" >&2; }
    done
    exit 1
}

# Runs the installer with the given arguments; sets status, stdout in $work/out, stderr in $work/err.
run_install() {
    status=0
    ./Scripts/install.sh "$@" >"$work/out" 2>"$work/err" || status=$?
}

# A fake `open`, placed first on PATH, that starts nothing. For each call it records what is at the path it was given,
# a stand-in or the new build, then each argument on a line of its own, so that "--args --show" passed as one argument
# and as two differ. It ends with the status the check chose. A check can have it make the install folder read-only, so
# that nothing can be moved back, or send it Ctrl-C and a closed terminal's signals as the fake `arch` below does.
mkdir -p "$work/bin"
cat >"$work/bin/open" <<'EOF'
#!/bin/sh
if [ ! -e "$1/Contents/MacOS/MyUsage" ]; then found=nothing
elif cmp -s "$1/Contents/MacOS/MyUsage" "$STANDIN_EXE"; then found=stand-in
else found="new build"; fi
{ echo "open: $found"; for argument in "$@"; do printf '%s\n' "$argument"; done; } >>"$FAKE_OPEN_LOG"
[ -n "$FAKE_OPEN_READ_ONLY" ] && chmod a-w "$MYUSAGE_INSTALL_DIR"
[ -n "$FAKE_INTERRUPT" ] && for s in INT HUP QUIT TERM PIPE; do kill -"$s" "$PPID"; done
exit "${FAKE_OPEN_STATUS:-0}"
EOF
chmod +x "$work/bin/open"
# A fake `arch` in front of the real one. Instead of running a MyUsage it records the step it was asked for, which
# identifier the app at the install path has at that moment and whether MyUsage is running there, and ends with the
# status the check chose. Anything else goes to the real `arch`.
cat >"$work/bin/arch" <<'EOF'
#!/bin/sh
case "$2" in
*/MyUsage.app/Contents/MacOS/MyUsage) ;;
*) exec /usr/bin/arch "$@" ;;
esac
at="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$MYUSAGE_INSTALL_DIR/MyUsage.app/Contents/Info.plist" 2>/dev/null)"
runs=no
[ -n "$STANDIN_PID" ] && kill -0 "$STANDIN_PID" 2>/dev/null && case "$(ps -o stat= -p "$STANDIN_PID")" in Z*) ;; *) runs=yes ;; esac
echo "$3 $4 installed=$at running=$runs" >>"$FAKE_ARCH_LOG"
# Ctrl-C and a closed terminal reach the installer while the step runs.
[ -n "$FAKE_INTERRUPT" ] && for s in INT HUP QUIT TERM PIPE; do kill -"$s" "$PPID"; done
case "$3" in
--carry-over-from) exit "${FAKE_COPY_STATUS:-0}" ;;
--erase-previous) exit "${FAKE_ERASE_STATUS:-0}" ;;
*) exit 99 ;;
esac
EOF
chmod +x "$work/bin/arch"
export FAKE_ARCH_LOG="$work/arch.log" STANDIN_PID="" FAKE_INTERRUPT="" FAKE_OPEN_STATUS="" FAKE_OPEN_READ_ONLY=""
export STANDIN_EXE="$work/standin"
export PATH="$work/bin:$PATH"

# A stand-in for the app: "ignore-term" ignores SIGTERM, otherwise SIGTERM ends it.
cat >"$work/standin.c" <<'EOF'
#include <signal.h>
#include <string.h>
#include <unistd.h>
int main(int argc, char **argv) {
    if (argc > 1 && strcmp(argv[1], "ignore-term") == 0) signal(SIGTERM, SIG_IGN);
    for (;;) pause();
}
EOF
cc -o "$work/standin" "$work/standin.c"

# Creates <dir>/MyUsage.app holding the stand-in, with the given bundle identifier (the app's own by default).
make_standin_bundle() {
    local app="$1/MyUsage.app" identifier="${2:-io.laststance.MyUsage}"
    mkdir -p "$app/Contents/MacOS"
    cp "$work/standin" "$app/Contents/MacOS/MyUsage"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $identifier" \
        -c "Add :CFBundleExecutable string MyUsage" "$app/Contents/Info.plist" >/dev/null
}

# Prints the bundle identifier of <dir>/MyUsage.app.
identifier_in() {
    /usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$1/MyUsage.app/Contents/Info.plist"
}

# Prints a checksum list of every file in the bundle at $1.
bundle_fingerprint() {
    (cd "$1" && find . -type f -exec shasum {} + | sort)
}

# Whether the fake open's log holds exactly the given lines: for each call, what was at the path, then its arguments.
open_log_is() {
    printf '%s\n' "$@" | diff - "$FAKE_OPEN_LOG" >&2
}

echo "check: an unknown flag exits 2 with the usage line" >&2
run_install --bogus
[[ "$status" -eq 2 ]] || fail "--bogus exited $status, expected 2"
grep -q "usage:" "$work/err" || fail "--bogus printed no usage line on stderr"
grep -q "(UNKNOWN_OPTION)" "$work/err" || fail "--bogus did not name the code UNKNOWN_OPTION"
grep -q "fix: " "$work/err" || fail "--bogus did not say how to fix it"
[[ ! -s "$work/out" ]] || fail "--bogus printed on stdout"

echo "check: --help exits 0 and names the flags, the variables and the codes" >&2
run_install --help
[[ "$status" -eq 0 ]] || fail "--help exited $status, expected 0"
for word in --open --carry-over-from MYUSAGE_SIGN_IDENTITY MYUSAGE_INSTALL_DIR UNKNOWN_OPTION DESTINATION_OCCUPIED \
    STILL_RUNNING PROCESS_CHECK_FAILED CARRY_OVER_FAILED RELAUNCH_FAILED PREVIOUS_RESTORED RESTORE_FAILED ADHOC_SIGNING \
    PREVIOUS_LEFT_BEHIND; do
    grep -q -- "$word" "$work/out" || fail "--help does not name $word"
done

echo "check: a plain install prints exactly the installed path and launches nothing" >&2
dir="$(mktemp -d "$work/plain.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-plain.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 0 ]] || fail "plain install exited $status"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "stdout is not exactly the installed path"
[[ "$(wc -l <"$work/out" | tr -d ' ')" -eq 1 ]] || fail "stdout has more than one line"
grep -q "install: signed ad hoc" "$work/err" || fail "stderr does not say which signing was used"
codesign --verify --strict "$dir/MyUsage.app" || fail "the installed bundle does not verify"
[[ "$(ls -1 "$dir")" == "MyUsage.app" ]] || fail "the install folder holds something besides MyUsage.app"
[[ ! -e "$FAKE_OPEN_LOG" ]] || fail "a plain install with nothing running called open"
[[ ! -e "$FAKE_ARCH_LOG" ]] || fail "a plain install ran the new build"

echo "check: a bundle that is not MyUsage stops the install with DESTINATION_OCCUPIED" >&2
dir="$(mktemp -d "$work/occupied.XXXXXX")"
mkdir -p "$dir/MyUsage.app/Contents"
/usr/libexec/PlistBuddy -c 'Add :CFBundleIdentifier string com.example.other' \
    "$dir/MyUsage.app/Contents/Info.plist" >/dev/null
export FAKE_OPEN_LOG="$work/open-occupied.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 1 ]] || fail "DESTINATION_OCCUPIED case exited $status, expected 1"
grep -q "(DESTINATION_OCCUPIED)" "$work/err" || fail "stderr does not report DESTINATION_OCCUPIED"
[[ ! -s "$work/out" ]] || fail "DESTINATION_OCCUPIED case printed on stdout"
[[ ! -e "$dir/MyUsage.app/Contents/MacOS" ]] || fail "the other bundle was replaced"
# The hint to move its data would be an invitation to delete another app's.
grep -q -- "--carry-over-from" "$work/err" && fail "the installer offered to move the data of another app"

echo "check: a pgrep that fails stops the install with PROCESS_CHECK_FAILED and replaces nothing" >&2
dir="$(mktemp -d "$work/pgrep.XXXXXX")"
make_standin_bundle "$dir"
before="$(bundle_fingerprint "$dir/MyUsage.app")"
# pgrep's own error (status 3), not "no process": it must never pass for "MyUsage has quit".
printf '#!/bin/sh\nexit 3\n' >"$work/bin/pgrep"
chmod +x "$work/bin/pgrep"
export FAKE_OPEN_LOG="$work/open-pgrep.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
rm -f "$work/bin/pgrep"
[[ "$status" -eq 1 ]] || fail "PROCESS_CHECK_FAILED case exited $status, expected 1"
grep -q "(PROCESS_CHECK_FAILED)" "$work/err" || fail "stderr does not report PROCESS_CHECK_FAILED"
[[ "$(bundle_fingerprint "$dir/MyUsage.app")" == "$before" ]] || fail "the bundle was replaced although pgrep failed"
[[ ! -s "$work/out" ]] || fail "PROCESS_CHECK_FAILED case printed on stdout"

# Value: protects=a pgrep that fails after the swap neither deletes the MyUsage the new build replaced nor says that
#   nothing was replaced; fails_when=the earlier app goes with the staging folder, or the message is the one of the
#   first check; why_new=a failed check ended the launch wait with the first check's message, then the cleanup deleted
#   the earlier app; seam=pgrep (it fails once open was called); no_claim=a real pgrep error
echo "check: a pgrep that fails after the swap keeps the MyUsage it replaced and says where" >&2
dir="$(mktemp -d "$work/pgreplate.XXXXXX")"
make_standin_bundle "$dir"
before="$(bundle_fingerprint "$dir/MyUsage.app")"
export FAKE_OPEN_LOG="$work/open-pgrep-late.log"
# No MyUsage runs before the new build is opened; from then on pgrep fails with its own error.
printf '#!/bin/sh\n[ -e "$FAKE_OPEN_LOG" ] && exit 3\nexit 1\n' >"$work/bin/pgrep"
chmod +x "$work/bin/pgrep"
MYUSAGE_INSTALL_DIR="$dir" run_install --open
rm -f "$work/bin/pgrep"
[[ "$status" -eq 1 ]] || fail "a check that failed after the swap exited $status, expected 1"
grep -q "(PROCESS_CHECK_FAILED)" "$work/err" || fail "stderr does not report PROCESS_CHECK_FAILED after the swap"
grep -q "nothing was replaced" "$work/err" && fail "after the swap the message says that nothing was replaced"
kept="$(echo "$dir"/.myusage-install.*/previous.app)"
[[ -d "$kept" && "$before" == "$(bundle_fingerprint "$kept")" ]] || fail "the MyUsage it replaced was deleted"
grep -qF "kept at $kept." "$work/err" || fail "the message does not say where the MyUsage it replaced is kept"
codesign --verify --strict "$dir/MyUsage.app" || fail "the new build is not where the install left it"

echo "check: a MyUsage that ignores SIGTERM stops the install with STILL_RUNNING" >&2
dir="$(mktemp -d "$work/still.XXXXXX")"
make_standin_bundle "$dir"
before="$(bundle_fingerprint "$dir/MyUsage.app")"
"$dir/MyUsage.app/Contents/MacOS/MyUsage" ignore-term &
standin_pid=$!
export FAKE_OPEN_LOG="$work/open-still.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 1 ]] || fail "STILL_RUNNING case exited $status, expected 1"
grep -q "(STILL_RUNNING)" "$work/err" || fail "stderr does not report STILL_RUNNING"
grep -q "install: MyUsage (pid $standin_pid) did not quit" "$work/err" || fail "STILL_RUNNING does not name MyUsage and its pid"
[[ ! -s "$work/out" ]] || fail "STILL_RUNNING case printed on stdout"
after="$(bundle_fingerprint "$dir/MyUsage.app")"
[[ "$before" == "$after" ]] || fail "the stand-in bundle was changed"
kill -0 "$standin_pid" 2>/dev/null || fail "the stand-in is no longer running"

# The same folder spelled in another letter case must still find the running copy. This only means something
# on a volume that ignores case, which is where a differently typed path names the same folder.
other_case="$(printf '%s' "$dir" | tr '[:lower:]' '[:upper:]')"
if [[ "$other_case" != "$dir" && -d "$other_case/MyUsage.app" ]]; then
    echo "check: the running copy is found when the install folder is typed in another letter case" >&2
    MYUSAGE_INSTALL_DIR="$other_case" run_install
    [[ "$status" -eq 1 ]] || fail "other-case STILL_RUNNING case exited $status, expected 1"
    grep -q "(STILL_RUNNING)" "$work/err" || fail "the running copy was missed through a differently cased path"
    after="$(bundle_fingerprint "$dir/MyUsage.app")"
    [[ "$before" == "$after" ]] || fail "the stand-in bundle was changed through a differently cased path"
fi
kill -KILL "$standin_pid"
wait "$standin_pid" 2>/dev/null || true
standin_pid=""

# Value: protects=a new build that does not start never takes the place of the MyUsage that worked, and what ran runs
#   again; fails_when=the new build stays, the earlier app is deleted or not opened again, or a failing open ends the
#   script first; why_new=#8 and #16 asked for the earlier app back after a failed first launch; seam=open (it starts
#   nothing and fails); no_claim=why a real build does not start
echo "check: a build that does not start gives way to the MyUsage it replaced, which starts again if it ran" >&2
for was_running in yes no; do
    dir="$(mktemp -d "$work/restore.XXXXXX")"
    make_standin_bundle "$dir"
    before="$(bundle_fingerprint "$dir/MyUsage.app")"
    option=""
    if [[ "$was_running" == yes ]]; then
        "$dir/MyUsage.app/Contents/MacOS/MyUsage" &
        standin_pid=$!
    else
        # Without a running copy only --open starts the new build.
        option=--open
    fi
    export FAKE_OPEN_LOG="$work/open-restore-$was_running.log"
    FAKE_OPEN_STATUS=1 MYUSAGE_INSTALL_DIR="$dir" run_install ${option:+"$option"}
    [[ "$status" -eq 1 ]] || fail "a build that did not start exited $status, expected 1"
    grep -q "(PREVIOUS_RESTORED)" "$work/err" || fail "stderr does not report PREVIOUS_RESTORED"
    [[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "stdout is not exactly the installed path"
    [[ "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] || fail "the MyUsage it replaced is not back in place"
    rm -f "$dir/.myusage-install.lock"
    [[ "$(ls -1A "$dir")" == "MyUsage.app" ]] || fail "the build that did not start was left in the install folder"
    if [[ "$was_running" == yes ]]; then
        open_log_is "open: new build" "$dir/MyUsage.app" "open: stand-in" "$dir/MyUsage.app" \
            || fail "the new build was not started first and the MyUsage it replaced after it"
        # A reaped process has no state and an unreaped one shows "Z"; anything else is still alive.
        state="$(ps -o stat= -p "$standin_pid" || true)"
        [[ -z "$state" || "$state" == Z* ]] || fail "the stand-in did not quit on SIGTERM"
    else
        open_log_is "open: new build" "$dir/MyUsage.app" --args --show \
            || fail "a MyUsage that was not running was started"
    fi
    standin_pid=""
done

# Value: protects=Ctrl-C or a closed terminal while the start is awaited never deletes the MyUsage the new build
#   replaced, which lies in a folder that goes with the script until then; fails_when=a signal ends the script before
#   the earlier app is back; why_new=the earlier app now waits in that folder for the start; seam=open (it sends the
#   signals); no_claim=SIGKILL and a power failure, after which the folder stays
echo "check: a build that does not start gives way to the MyUsage it replaced also when the install is interrupted" >&2
dir="$(mktemp -d "$work/restoreinterrupt.XXXXXX")"
make_standin_bundle "$dir"
before="$(bundle_fingerprint "$dir/MyUsage.app")"
export FAKE_OPEN_LOG="$work/open-restore-interrupt.log"
FAKE_INTERRUPT=yes FAKE_OPEN_STATUS=1 MYUSAGE_INSTALL_DIR="$dir" run_install --open
[[ "$status" -eq 1 ]] || fail "an interrupted restore exited $status, expected 1"
grep -q "(PREVIOUS_RESTORED)" "$work/err" || fail "an interrupted install did not report PREVIOUS_RESTORED"
[[ "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] || fail "the MyUsage it replaced is not back in place"
rm -f "$dir/.myusage-install.lock"
[[ "$(ls -1A "$dir")" == "MyUsage.app" ]] || fail "an interrupted restore left something in the install folder"

# Value: protects=a MyUsage that cannot be put back is never deleted, and the message says where it is;
#   fails_when=the staging folder goes with the script, or the message does not name the kept app; why_new=as above;
#   seam=open (it makes the install folder read-only); no_claim=a disk that fails in another way
echo "check: a MyUsage that cannot be put back stays where the message says" >&2
dir="$(mktemp -d "$work/norestore.XXXXXX")"
make_standin_bundle "$dir"
before="$(bundle_fingerprint "$dir/MyUsage.app")"
export FAKE_OPEN_LOG="$work/open-norestore.log"
FAKE_OPEN_READ_ONLY=yes FAKE_OPEN_STATUS=1 MYUSAGE_INSTALL_DIR="$dir" run_install --open
chmod u+w "$dir"
[[ "$status" -eq 1 ]] || fail "a restore that failed exited $status, expected 1"
grep -q "(RESTORE_FAILED)" "$work/err" || fail "stderr does not report RESTORE_FAILED"
kept="$(echo "$dir"/.myusage-install.*/previous.app)"
[[ -d "$kept" && "$before" == "$(bundle_fingerprint "$kept")" ]] || fail "the MyUsage it replaced was deleted"
grep -qF "kept at $kept " "$work/err" || fail "the message does not say where the MyUsage it replaced is kept"
codesign --verify --strict "$dir/MyUsage.app" || fail "the new build is not where the install left it"
open_log_is "open: new build" "$dir/MyUsage.app" --args --show || fail "open was not called once, for the new build"

echo "check: --open survives the lock re-exec and asks the new build to show its popover" >&2
dir="$(mktemp -d "$work/open.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-flag.log"
MYUSAGE_INSTALL_DIR="$dir" run_install --open
# The fake open starts nothing, and nothing was installed before, so the new build stays with RELAUNCH_FAILED.
[[ "$status" -eq 1 ]] || fail "--open case exited $status, expected 1 from RELAUNCH_FAILED"
grep -q "(RELAUNCH_FAILED)" "$work/err" || fail "--open did not try to start the new build"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "--open case did not print the installed path"
# One line for each argument: "--args --show" as one argument would not show the popover.
open_log_is "open: new build" "$dir/MyUsage.app" --args --show || fail "open was not asked to show the popover"
codesign --verify --strict "$dir/MyUsage.app" || fail "a new build that replaced nothing did not stay"

echo "check: --carry-over-from takes one bundle identifier that is not the app's own" >&2
export FAKE_OPEN_LOG="$work/open-badmove.log"
for value in "" before ../../Documents com.example.other io.laststance io.laststance. io.laststance./.. \
    io.laststance.a/b io.laststance.a.b io.laststance.MyUsage io.laststance.myusage io.laststance.MYUSAGE --open; do
    run_install --carry-over-from ${value:+"$value"}
    [[ "$status" -eq 2 ]] || fail "--carry-over-from '$value' exited $status, expected 2"
    grep -q "(UNKNOWN_OPTION)" "$work/err" || fail "--carry-over-from '$value' did not name the code UNKNOWN_OPTION"
    [[ ! -s "$work/out" && ! -e "$FAKE_ARCH_LOG" ]] || fail "--carry-over-from '$value' did something"
done

# Value: protects=an earlier MyUsage is never replaced by an install that would leave its sign-ins behind;
#   fails_when=the installer takes any identifier, or does not say what to run instead; why_new=the identifier
#   changed; seam=none; no_claim=the owner's real app (a stand-in bundle with another identifier)
echo "check: a MyUsage with an earlier identifier is replaced only when the owner names that identifier" >&2
for arguments in "" "--carry-over-from io.laststance.Another"; do
    dir="$(mktemp -d "$work/unnamed.XXXXXX")"
    make_standin_bundle "$dir" io.laststance.Before
    before="$(bundle_fingerprint "$dir/MyUsage.app")"
    export FAKE_OPEN_LOG="$work/open-unnamed.log"
    # shellcheck disable=SC2086 # the words of the case are two arguments on purpose
    MYUSAGE_INSTALL_DIR="$dir" run_install $arguments
    [[ "$status" -eq 1 ]] || fail "an earlier identifier exited $status, expected 1 (arguments: $arguments)"
    grep -q "(DESTINATION_OCCUPIED)" "$work/err" || fail "stderr does not report DESTINATION_OCCUPIED"
    grep -q -- "rerun with --carry-over-from io.laststance.Before" "$work/err" || fail "stderr does not say how to move"
    [[ "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] || fail "the earlier bundle was changed"
    [[ ! -e "$FAKE_ARCH_LOG" ]] || fail "data was moved although the install was refused"
done

# Value: protects=the earlier app's data is copied while that app is still installed and no longer running, and
#   removed only once the new build is in place; fails_when=the order changes, or the option is lost in the lock
#   re-exec; why_new=the move deletes the only copy of real sign-ins; seam=arch; no_claim=what the new build does
#   with the data (CarryOverTests)
echo "check: a move copies before the swap, erases after it, and starts the new build" >&2
dir="$(mktemp -d "$work/move.XXXXXX")"
make_standin_bundle "$dir" io.laststance.Before
"$dir/MyUsage.app/Contents/MacOS/MyUsage" &
standin_pid=$!
export STANDIN_PID="$standin_pid" FAKE_OPEN_LOG="$work/open-move.log"
MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before --open
# The fake open starts nothing, so the install ends with RELAUNCH_FAILED after the bundle is in place. A move never
# puts the earlier app back: its data now belongs to the new build.
[[ "$status" -eq 1 ]] || fail "a move exited $status, expected 1 from RELAUNCH_FAILED"
grep -q "(RELAUNCH_FAILED)" "$work/err" || fail "a move did not try to start the new build"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "a move did not print exactly the installed path"
open_log_is "open: new build" "$dir/MyUsage.app" --args --show || fail "open was not asked to show the popover"
printf '%s\n' "--carry-over-from io.laststance.Before installed=io.laststance.Before running=no" \
    "--erase-previous io.laststance.Before installed=io.laststance.MyUsage running=no" >"$work/expected"
diff "$work/expected" "$FAKE_ARCH_LOG" >&2 || fail "the steps of the move or their order changed"
[[ "$(identifier_in "$dir")" == io.laststance.MyUsage ]] || fail "the new build is not in place after a move"
[[ "$(ls -1 "$dir")" == "MyUsage.app" ]] || fail "the install folder holds something besides MyUsage.app"
standin_pid=""
export STANDIN_PID=""
rm -f "$FAKE_ARCH_LOG"

# Value: protects=a move that could not copy leaves the owner with the app and the data they had, running again if
#   it ran; fails_when=the app is swapped, or anything is erased, after a failed copy; why_new=as above; seam=arch;
#   no_claim=what the new build does with the data (CarryOverTests)
echo "check: a move whose copy fails replaces and erases nothing and starts the earlier app again" >&2
for was_running in yes no; do
    dir="$(mktemp -d "$work/nocopy.XXXXXX")"
    make_standin_bundle "$dir" io.laststance.Before
    before="$(bundle_fingerprint "$dir/MyUsage.app")"
    if [[ "$was_running" == yes ]]; then
        "$dir/MyUsage.app/Contents/MacOS/MyUsage" &
        standin_pid=$!
    fi
    export FAKE_OPEN_LOG="$work/open-nocopy-$was_running.log"
    FAKE_COPY_STATUS=1 MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before --open
    [[ "$status" -eq 1 ]] || fail "a failed copy exited $status, expected 1"
    grep -q "(CARRY_OVER_FAILED)" "$work/err" || fail "stderr does not report CARRY_OVER_FAILED"
    [[ ! -s "$work/out" ]] || fail "a failed copy printed on stdout"
    [[ "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] || fail "the earlier bundle was changed"
    [[ "$(wc -l <"$FAKE_ARCH_LOG" | tr -d ' ')" -eq 1 ]] || fail "something was erased after a failed copy"
    if [[ "$was_running" == yes ]]; then
        open_log_is "open: stand-in" "$dir/MyUsage.app" || fail "the earlier app was not started again"
    else
        [[ ! -e "$FAKE_OPEN_LOG" ]] || fail "an app that was not running was started"
    fi
    standin_pid=""
    rm -f "$FAKE_ARCH_LOG"
done

echo "check: a move that leaves something behind is installed and warns with PREVIOUS_LEFT_BEHIND" >&2
dir="$(mktemp -d "$work/left.XXXXXX")"
make_standin_bundle "$dir" io.laststance.Before
export FAKE_OPEN_LOG="$work/open-left.log"
FAKE_ERASE_STATUS=1 MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before
[[ "$status" -eq 0 ]] || fail "a move that left something behind exited $status, expected 0"
grep -q "warning: .*(PREVIOUS_LEFT_BEHIND)" "$work/err" || fail "stderr does not warn with PREVIOUS_LEFT_BEHIND"
[[ "$(identifier_in "$dir")" == io.laststance.MyUsage ]] || fail "the new build is not in place"
rm -f "$FAKE_ARCH_LOG"

# Value: protects=an earlier app that was used while its data was being moved goes back into place and nothing is
#   lost or stranded; fails_when=the new build stays and opens, after which its data and the earlier app's can no
#   longer be brought together; why_new=as above; seam=arch; no_claim=what the new build does with the data
echo "check: a move whose erase finds newer data puts the earlier app back and starts it again" >&2
for was_running in yes no; do
    dir="$(mktemp -d "$work/newer.XXXXXX")"
    make_standin_bundle "$dir" io.laststance.Before
    before="$(bundle_fingerprint "$dir/MyUsage.app")"
    if [[ "$was_running" == yes ]]; then
        "$dir/MyUsage.app/Contents/MacOS/MyUsage" &
        standin_pid=$!
    fi
    export FAKE_OPEN_LOG="$work/open-newer-$was_running.log"
    FAKE_ERASE_STATUS=3 MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before --open
    [[ "$status" -eq 1 ]] || fail "newer data exited $status, expected 1"
    grep -q "(CARRY_OVER_FAILED)" "$work/err" || fail "stderr does not report CARRY_OVER_FAILED"
    [[ ! -s "$work/out" ]] || fail "a move that was taken back printed on stdout"
    [[ "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] || fail "the earlier app is not back in place"
    [[ "$(ls -1 "$dir")" == "MyUsage.app" ]] || fail "the install folder holds something besides MyUsage.app"
    if [[ "$was_running" == yes ]]; then
        open_log_is "open: stand-in" "$dir/MyUsage.app" || fail "the earlier app was not started again"
    else
        [[ ! -e "$FAKE_OPEN_LOG" ]] || fail "an app that was not running was started"
    fi
    standin_pid=""
    rm -f "$FAKE_ARCH_LOG"
done

# Value: protects=as above, for a first install: there is no earlier app to put back, and the new build must not stay
#   over data that was not moved; fails_when=it stays and opens; why_new=as above; seam=arch; no_claim=as above
echo "check: a move whose erase finds newer data leaves no app where there was none" >&2
dir="$(mktemp -d "$work/absent.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-absent.log"
FAKE_ERASE_STATUS=3 MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before --open
[[ "$status" -eq 1 ]] || fail "newer data without an installed app exited $status, expected 1"
[[ -z "$(ls -1 "$dir")" ]] || fail "the new build stayed over data that was not moved"
[[ ! -s "$work/out" && ! -e "$FAKE_OPEN_LOG" ]] || fail "a move that was taken back started or reported an app"
rm -f "$FAKE_ARCH_LOG"

# Value: protects=Ctrl-C or a closed terminal during a step never ends the script between the swap and its end, when
#   the earlier app lies in a folder that goes with the script; fails_when=a signal ends it; why_new=as above;
#   seam=arch (it sends the signals); no_claim=SIGKILL and a power failure, after which the folder stays
echo "check: a move goes on to its end when it is interrupted, and takes newer data back even then" >&2
for erase in 0 3; do
    dir="$(mktemp -d "$work/interrupt.XXXXXX")"
    make_standin_bundle "$dir" io.laststance.Before
    before="$(bundle_fingerprint "$dir/MyUsage.app")"
    export FAKE_OPEN_LOG="$work/open-interrupt-$erase.log"
    FAKE_INTERRUPT=yes FAKE_ERASE_STATUS="$erase" MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before
    [[ "$(wc -l <"$FAKE_ARCH_LOG" | tr -d ' ')" -eq 2 ]] || fail "an interrupted move did not run both steps"
    if [[ "$erase" == 0 ]]; then
        [[ "$status" -eq 0 && "$(identifier_in "$dir")" == io.laststance.MyUsage ]] || fail "an interrupted move did not finish ($status)"
    else
        [[ "$status" -eq 1 && "$before" == "$(bundle_fingerprint "$dir/MyUsage.app")" ]] \
            || fail "an interrupted move did not put the earlier app back ($status)"
    fi
    rm -f "$dir/.myusage-install.lock"
    [[ "$(ls -1A "$dir")" == "MyUsage.app" ]] || fail "an interrupted move left something behind"
    rm -f "$FAKE_ARCH_LOG"
done

echo "check: a move whose terminal is gone by the end still starts the new build" >&2
dir="$(mktemp -d "$work/noterminal.XXXXXX")"
make_standin_bundle "$dir" io.laststance.Before
"$dir/MyUsage.app/Contents/MacOS/MyUsage" &
standin_pid=$!
export FAKE_OPEN_LOG="$work/open-noterminal.log"
# Standard output is closed, so the line with the installed path cannot be written.
MYUSAGE_INSTALL_DIR="$dir" ./Scripts/install.sh --carry-over-from io.laststance.Before >&- 2>"$work/err" || true
open_log_is "open: new build" "$dir/MyUsage.app" || fail "the new build was not started without a terminal"
standin_pid=""
rm -f "$FAKE_ARCH_LOG"

echo "check: the same command finishes a move that was interrupted after the swap" >&2
dir="$(mktemp -d "$work/resume.XXXXXX")"
make_standin_bundle "$dir"
export FAKE_OPEN_LOG="$work/open-resume.log"
MYUSAGE_INSTALL_DIR="$dir" run_install --carry-over-from io.laststance.Before
[[ "$status" -eq 0 ]] || fail "finishing a move exited $status, expected 0"
[[ "$(cut -d' ' -f1 "$FAKE_ARCH_LOG" | tr '\n' ' ')" == "--carry-over-from --erase-previous " ]] \
    || fail "finishing a move did not run both steps"

echo "installer contract: all checks passed" >&2
