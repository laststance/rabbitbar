#!/bin/bash
# Fails when the name the app had first is anywhere it should no longer be: in a tracked file, in its path or in a
# built app.
#
# No file of this repository may hold that name, this script included. It is read from the commit that first packaged
# the app: the history keeps it and is never rewritten. A checkout without that commit fails the check.
set -euo pipefail

usage_line="usage: ./Scripts/first-name.sh [--app <MyUsage.app>] [--self-test]"
first_package=52cec63a89ee5ac98d09b88111c445c40934ea24

print_help() {
    cat <<EOT
$usage_line

Looks for the name the app had first, in any letter case, and fails if it finds one.

  (always)      the tracked files and their paths
  --app <path>  a built MyUsage.app: every file in it and its code signature
  --self-test   plant the name in a copy, once per place, and check that each
                one is found

Exit status: 0 the name is nowhere, 1 it was found, 2 the check could not run.
EOT
}

app="" self_test=0
while (( $# )); do
    case "$1" in
        --app) app="${2:-}"; [[ -d "$app" ]] || { echo "first-name: --app needs a bundle. $usage_line" >&2; exit 2; }; shift ;;
        --self-test) self_test=1 ;;
        --help) print_help; exit 0 ;;
        *) echo "first-name: unknown option '$1'. $usage_line" >&2; exit 2 ;;
    esac
    shift
done
[[ -n "$app" ]] && app="$(cd "$app" && pwd)"

cd "$(dirname "$0")/.."
first_plist="$(git show "$first_package:Packaging/Info.plist" 2>/dev/null || true)"
name="$(sed -n 's:.*<key>CFBundleName</key><string>\([A-Za-z]*\)</string>.*:\1:p' <<<"$first_plist")"
identifier="$(sed -n 's:.*<key>CFBundleIdentifier</key><string>\([A-Za-z.]*\)</string>.*:\1:p' <<<"$first_plist")"
if [[ -z "$name" || "$identifier" != *".$name" ]]; then
    echo "first-name: commit $first_package is not in this checkout, so the name is not known. fix: fetch the whole history (git fetch --unshallow)" >&2
    exit 2
fi

failed=0
# Prints how often the name was found in one place, and lists the first places. $1 is the place, $2 one hit a line.
# The hits are an argument and not standard input: at the end of a pipe the failure would be lost with the subshell.
report() {
    local count=0
    [[ -n "$2" ]] && count="$(wc -l <<<"$2" | tr -d ' ')"
    printf '%6d  %s\n' "$count" "$1"
    if (( count )); then
        failed=1
        head -n 5 <<<"$2" | sed 's/^/          /'
    fi
}

check_repository() {
    report "tracked files with the name in them" "$(git grep -a -i -l -F -e "$name" -- . || true)"
    report "tracked paths with the name" "$(git ls-files | grep -i -F "$name" || true)"
}

# $1 is the bundle, $2 what to call it.
check_app() {
    report "files of $2 with the name in them" "$(cd "$1" && grep -r -a -i -l -F -e "$name" . || true)"
    report "paths in $2 with the name" "$(cd "$1" && find . | grep -i -F "$name" || true)"
    # The line that names the executable's path says where the bundle lies, not what it is.
    report "lines of the signature of $2 with the name" \
        "$({ codesign -d -r- "$1" 2>&1; codesign -d --verbose=2 "$1" 2>&1; } | grep -v '^Executable=' | grep -i -F "$name" || true)"
}

# Plants the name in a copy of the repository, once per place, and checks that each copy fails.
run_self_test() {
    local work bundle case_name lower
    work="$(mktemp -d)"
    # shellcheck disable=SC2064 # the folder is fixed now
    trap "rm -rf '$work'" EXIT
    lower="$(tr '[:upper:]' '[:lower:]' <<<"$name")"
    git clone -q --no-hardlinks . "$work/copy"
    # The copy checks the script and the files of the working tree, not only what is committed.
    git diff --name-only HEAD -- . | while IFS= read -r case_name; do
        if [[ -e "$case_name" ]]; then mkdir -p "$work/copy/$(dirname "$case_name")"; cp -p "$case_name" "$work/copy/$case_name"
        else rm -f "$work/copy/$case_name"; fi
    done
    cp -p Scripts/first-name.sh "$work/copy/Scripts/first-name.sh"
    expect() {
        local wanted="$1" what="$2" status=0
        shift 2
        (cd "$work/copy" && ./Scripts/first-name.sh "$@") >"$work/out" 2>&1 || status=$?
        if [[ "$status" -ne "$wanted" ]]; then
            echo "::error::first-name self-test: $what ended with $status, expected $wanted" >&2
            cat "$work/out" >&2
            exit 1
        fi
        echo "self-test: $what: exit $status" >&2
    }
    expect 0 "nothing planted"
    for case_name in "a line of README.md|README.md|$name" "lower case in a source file|Sources/MyUsage/App.swift|// $lower" \
        "a part of a longer word|Packaging/Info.plist|<!-- x${name}x -->"; do
        IFS='|' read -r what file text <<<"$case_name"
        printf '%s\n' "$text" >>"$work/copy/$file"
        expect 1 "$what"
        git -C "$work/copy" show "HEAD:$file" >"$work/copy/$file"
        [[ -e "$file" ]] && cp -p "$file" "$work/copy/$file"
    done
    printf '\0\1%s\2' "$name" >"$work/copy/binary.dat"
    git -C "$work/copy" add binary.dat
    expect 1 "a binary file"
    git -C "$work/copy" rm -q -f binary.dat
    : >"$work/copy/$name.txt"
    git -C "$work/copy" add "$name.txt"
    expect 1 "a path"
    git -C "$work/copy" rm -q -f "$name.txt"
    bundle="$work/MyUsage.app"
    mkdir -p "$bundle/Contents/MacOS"
    cp /usr/bin/true "$bundle/Contents/MacOS/MyUsage"
    cp -p Packaging/Info.plist "$bundle/Contents/Info.plist"
    codesign --force --sign - "$bundle" 2>/dev/null
    expect 0 "a clean app" --app "$bundle"
    codesign --force --sign - --identifier "$identifier" "$bundle" 2>/dev/null
    expect 1 "the name in a signature" --app "$bundle"
    codesign --force --sign - "$bundle" 2>/dev/null
    printf '%s' "$lower" >>"$bundle/Contents/MacOS/MyUsage"
    expect 1 "the name in an executable" --app "$bundle"
    # A checkout that does not know the name must not pass.
    git clone -q --depth 1 "file://$work/copy" "$work/shallow"
    cp -p Scripts/first-name.sh "$work/shallow/Scripts/first-name.sh"
    (cd "$work/shallow" && ./Scripts/first-name.sh) >"$work/out" 2>&1 && status=0 || status=$?
    [[ "$status" -eq 2 ]] || { echo "::error::first-name self-test: a checkout without the history ended with $status, expected 2" >&2; exit 1; }
    echo "self-test: a checkout without the history: exit $status" >&2
}

if (( self_test )); then
    run_self_test
fi
check_repository
[[ -n "$app" ]] && check_app "$app" "the app"
if (( failed )); then
    echo "FAIL: the first name is still there" >&2
    exit 1
fi
echo "PASS: the first name is nowhere" >&2
