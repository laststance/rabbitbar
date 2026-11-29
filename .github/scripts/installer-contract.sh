#!/bin/bash
# Checks the contract of Scripts/install.sh: flags, stdout, each error code with its exit status, the variables
# under both of their names, and the replacement of a RabbitBar.app, the app's previous name.
# Every install goes into a fresh temporary folder, and quit and relaunch use stand-in processes
# and a fake `open`, so no real MyUsage is ever started.
set -euo pipefail
cd "$(dirname "$0")/../.."
unset RABBITBAR_SIGN_IDENTITY RABBITBAR_INSTALL_DIR MYUSAGE_INSTALL_DIR
export MYUSAGE_SIGN_IDENTITY="-"

work="$(mktemp -d)"
standin_pid=""
finish() {
    [[ -n "$standin_pid" ]] && kill -KILL "$standin_pid" 2>/dev/null || true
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

# A fake `open` that only records its arguments, placed first on PATH.
mkdir -p "$work/bin"
cat >"$work/bin/open" <<'EOF'
#!/bin/sh
echo "$*" >>"$FAKE_OPEN_LOG"
exit 0
EOF
chmod +x "$work/bin/open"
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

# Creates <dir>/<name>.app holding the stand-in under that name, with the given bundle identifier
# (the app's own by default). <name> is MyUsage, or RabbitBar for the previous version.
make_standin_bundle() {
    local app="$1/$2.app" identifier="${3:-io.laststance.RabbitBar}"
    mkdir -p "$app/Contents/MacOS"
    cp "$work/standin" "$app/Contents/MacOS/$2"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIdentifier string $identifier" \
        -c "Add :CFBundleExecutable string $2" "$app/Contents/Info.plist" >/dev/null
}

# Prints a checksum list of every file in the bundle at $1.
bundle_fingerprint() {
    (cd "$1" && find . -type f -exec shasum {} + | sort)
}

echo "check: an unknown flag exits 2 with the usage line" >&2
run_install --bogus
[[ "$status" -eq 2 ]] || fail "--bogus exited $status, expected 2"
grep -q "usage:" "$work/err" || fail "--bogus printed no usage line on stderr"
grep -q "(UNKNOWN_OPTION)" "$work/err" || fail "--bogus did not name the code UNKNOWN_OPTION"
grep -q "fix: " "$work/err" || fail "--bogus did not say how to fix it"
[[ ! -s "$work/out" ]] || fail "--bogus printed on stdout"

echo "check: --help exits 0 and names the flags and the variables under both names" >&2
run_install --help
[[ "$status" -eq 0 ]] || fail "--help exited $status, expected 0"
for word in --open MYUSAGE_SIGN_IDENTITY MYUSAGE_INSTALL_DIR RABBITBAR_SIGN_IDENTITY RABBITBAR_INSTALL_DIR \
    UNKNOWN_OPTION DESTINATION_OCCUPIED STILL_RUNNING RELAUNCH_FAILED ADHOC_SIGNING; do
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
grep -q "RABBITBAR_" "$work/err" && fail "an install with the new variable names mentioned the earlier ones"

# Value: protects=an install command written for RabbitBar still installs into the folder it names, and says
#   the variable's new name; fails_when=the earlier variable is ignored and the app lands in ~/Applications;
#   why_new=the variables were renamed; seam=none; no_claim=a real install (temporary folder, stand-in build)
echo "check: RABBITBAR_INSTALL_DIR alone still decides the folder and says its new name" >&2
dir="$(mktemp -d "$work/legacyvar.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-legacyvar.log"
RABBITBAR_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 0 ]] || fail "install with RABBITBAR_INSTALL_DIR exited $status"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "RABBITBAR_INSTALL_DIR did not decide the install folder"
[[ "$(wc -l <"$work/out" | tr -d ' ')" -eq 1 ]] || fail "the note about the earlier variable went to stdout"
grep -q "RABBITBAR_INSTALL_DIR still works; its new name is MYUSAGE_INSTALL_DIR" "$work/err" \
    || fail "stderr does not name the new variable"

# Value: protects=with both variables set the new name decides the folder; fails_when=the earlier name wins,
#   or both folders receive an app; why_new=two names for one setting; seam=none; no_claim=a real install
echo "check: MYUSAGE_INSTALL_DIR wins when both variables are set" >&2
dir="$(mktemp -d "$work/both-new.XXXXXX")"
other="$(mktemp -d "$work/both-old.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-both.log"
MYUSAGE_INSTALL_DIR="$dir" RABBITBAR_INSTALL_DIR="$other" run_install
[[ "$status" -eq 0 ]] || fail "install with both variables exited $status"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "MYUSAGE_INSTALL_DIR did not win"
[[ -z "$(ls -A "$other")" ]] || fail "the folder named by the earlier variable was touched"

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

# Value: protects=an upgrade leaves one app, MyUsage.app, and says that RabbitBar.app was replaced;
#   fails_when=two apps with one identifier stay side by side; why_new=the app's name changed; seam=none;
#   no_claim=the owner's real RabbitBar.app (a stand-in bundle with the same identifier)
echo "check: a previous RabbitBar.app is replaced by MyUsage.app and removed" >&2
dir="$(mktemp -d "$work/legacyapp.XXXXXX")"
make_standin_bundle "$dir" RabbitBar
export FAKE_OPEN_LOG="$work/open-legacyapp.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 0 ]] || fail "install over a previous RabbitBar.app exited $status"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "stdout is not the path of MyUsage.app"
[[ ! -e "$dir/RabbitBar.app" ]] || fail "the previous RabbitBar.app is still there"
[[ "$(ls -1A "$dir" | grep -v '^\.rabbitbar-install\.lock$')" == "MyUsage.app" ]] \
    || fail "the install folder holds something besides MyUsage.app"
grep -q "install: replaced RabbitBar.app, the app's previous name, with MyUsage.app" "$work/err" \
    || fail "stderr does not say that RabbitBar.app was replaced"
codesign --verify --strict "$dir/MyUsage.app" || fail "the new build is not in place"
[[ ! -e "$FAKE_OPEN_LOG" ]] || fail "replacing a RabbitBar.app that was not running called open"

# Value: protects=another app that happens to be named RabbitBar.app is never removed; fails_when=the
#   installer deletes a bundle by its name alone; why_new=the installer now removes a bundle it did not build;
#   seam=none; no_claim=bundles without an Info.plist
echo "check: a RabbitBar.app with another identifier is left alone" >&2
dir="$(mktemp -d "$work/foreign.XXXXXX")"
make_standin_bundle "$dir" RabbitBar com.example.other
before="$(bundle_fingerprint "$dir/RabbitBar.app")"
export FAKE_OPEN_LOG="$work/open-foreign.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 0 ]] || fail "install beside a foreign RabbitBar.app exited $status"
[[ -d "$dir/MyUsage.app" ]] || fail "MyUsage.app was not installed beside the foreign bundle"
after="$(bundle_fingerprint "$dir/RabbitBar.app")"
[[ "$before" == "$after" ]] || fail "the foreign RabbitBar.app was changed"
grep -q "install: left $dir/RabbitBar.app alone: it is not the previous RabbitBar" "$work/err" \
    || fail "stderr does not say that the foreign bundle was left alone"

echo "check: a MyUsage that ignores SIGTERM stops the install with STILL_RUNNING" >&2
dir="$(mktemp -d "$work/still.XXXXXX")"
make_standin_bundle "$dir" MyUsage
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

# Value: protects=a RabbitBar that will not quit stops the install before anything is replaced, and the
#   error names RabbitBar; fails_when=the bundle of a running app is swapped, or the error names MyUsage;
#   why_new=the installer now quits an app under its earlier name; seam=none; no_claim=a real RabbitBar
#   process (a stand-in that ignores SIGTERM)
echo "check: a previous RabbitBar that ignores SIGTERM stops the install and is named in the error" >&2
dir="$(mktemp -d "$work/legacystill.XXXXXX")"
make_standin_bundle "$dir" RabbitBar
before="$(bundle_fingerprint "$dir/RabbitBar.app")"
"$dir/RabbitBar.app/Contents/MacOS/RabbitBar" ignore-term &
standin_pid=$!
export FAKE_OPEN_LOG="$work/open-legacystill.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 1 ]] || fail "STILL_RUNNING case of a previous RabbitBar exited $status, expected 1"
grep -q "install: RabbitBar (pid $standin_pid) did not quit within 5 s; nothing was replaced (STILL_RUNNING)" "$work/err" \
    || fail "STILL_RUNNING does not name RabbitBar and its pid"
[[ ! -s "$work/out" ]] || fail "STILL_RUNNING case of a previous RabbitBar printed on stdout"
[[ ! -e "$dir/MyUsage.app" ]] || fail "MyUsage.app was installed although the previous RabbitBar still runs"
after="$(bundle_fingerprint "$dir/RabbitBar.app")"
[[ "$before" == "$after" ]] || fail "the previous RabbitBar.app was changed"
kill -KILL "$standin_pid"
wait "$standin_pid" 2>/dev/null || true
standin_pid=""

# Value: protects=the owner who upgrades while RabbitBar runs ends with MyUsage running; fails_when=the menu
#   bar is empty after the upgrade; why_new=the running app has another name than the installed one;
#   seam=none; no_claim=a real launch (a fake open records the call)
echo "check: a running previous RabbitBar is quit, replaced, and the new build is started" >&2
dir="$(mktemp -d "$work/legacyrun.XXXXXX")"
make_standin_bundle "$dir" RabbitBar
"$dir/RabbitBar.app/Contents/MacOS/RabbitBar" &
standin_pid=$!
export FAKE_OPEN_LOG="$work/open-legacyrun.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
# The fake open starts nothing, so the install ends with RELAUNCH_FAILED after the bundle is in place.
[[ "$status" -eq 1 ]] || fail "replacing a running RabbitBar exited $status, expected 1 from RELAUNCH_FAILED"
grep -q "(RELAUNCH_FAILED)" "$work/err" || fail "the new build was not started after replacing a running RabbitBar"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "stdout is not the path of MyUsage.app"
[[ "$(cat "$FAKE_OPEN_LOG")" == "$dir/MyUsage.app" ]] || fail "open was not called once with the path of MyUsage.app"
[[ ! -e "$dir/RabbitBar.app" ]] || fail "the previous RabbitBar.app is still there"
state="$(ps -o stat= -p "$standin_pid" || true)"
[[ -z "$state" || "$state" == Z* ]] || fail "the previous RabbitBar did not quit on SIGTERM"
standin_pid=""

echo "check: a build that does not start ends with RELAUNCH_FAILED" >&2
dir="$(mktemp -d "$work/relaunch.XXXXXX")"
make_standin_bundle "$dir" MyUsage
"$dir/MyUsage.app/Contents/MacOS/MyUsage" &
standin_pid=$!
export FAKE_OPEN_LOG="$work/open-relaunch.log"
MYUSAGE_INSTALL_DIR="$dir" run_install
[[ "$status" -eq 1 ]] || fail "RELAUNCH_FAILED case exited $status, expected 1"
grep -q "(RELAUNCH_FAILED)" "$work/err" || fail "stderr does not report RELAUNCH_FAILED"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "RELAUNCH_FAILED case did not print the installed path"
[[ "$(cat "$FAKE_OPEN_LOG")" == "$dir/MyUsage.app" ]] || fail "open was not called once with the installed path"
codesign --verify --strict "$dir/MyUsage.app" || fail "the new build is not in place"
# A reaped process has no state and an unreaped one shows "Z"; anything else is still alive.
state="$(ps -o stat= -p "$standin_pid" || true)"
[[ -z "$state" || "$state" == Z* ]] || fail "the stand-in did not quit on SIGTERM"
standin_pid=""

echo "check: --open survives the lock re-exec and asks the new build to show its popover" >&2
dir="$(mktemp -d "$work/open.XXXXXX")"
export FAKE_OPEN_LOG="$work/open-flag.log"
MYUSAGE_INSTALL_DIR="$dir" run_install --open
# The fake open starts nothing, so the install ends with RELAUNCH_FAILED after the bundle is in place.
[[ "$status" -eq 1 ]] || fail "--open case exited $status, expected 1 from RELAUNCH_FAILED"
grep -q "(RELAUNCH_FAILED)" "$work/err" || fail "--open did not try to start the new build"
[[ "$(cat "$work/out")" == "$dir/MyUsage.app" ]] || fail "--open case did not print the installed path"
[[ "$(cat "$FAKE_OPEN_LOG")" == "$dir/MyUsage.app --args --show" ]] || fail "open was not asked to show the popover"

echo "installer contract: all checks passed" >&2
