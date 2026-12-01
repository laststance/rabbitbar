#!/bin/bash
# Waits until the CodeRabbit CLI may run a review in the current folder's repository, so that a coding agent's review
# loop waits for capacity instead of failing on the CLI's hourly limit (issue #2). It runs `coderabbit usage --agent`,
# exits 0 as soon as a review is left, and otherwise asks again until one is, or until the timeout.
# Standard output carries only the number of reviews left; notes and errors go to stderr, each error with its code.
set -euo pipefail

usage_line="usage: ./Scripts/wait-for-coderabbit-review.sh [--timeout <seconds>] [--help]"
name="wait-for-coderabbit-review"

print_help() {
    cat <<EOF
$usage_line

Runs "coderabbit usage --agent" in the current folder and exits as soon as the
CodeRabbit CLI has a review left in this repository. Until then it waits and
asks again: never longer than the CLI says its window needs to be full again,
and at most 60 s at a time.

Options:
  --timeout <seconds>  How long to wait in all. Default: 3600. With 0 it asks
                       once. The timeout is checked between two runs of the CLI.
  --help               Print this help and exit.

The CLI is the first "coderabbit" on PATH.

Output:
  When a review is available, standard output is one line: the number of CLI
  reviews left. Notes and errors go to standard error. Each error names one of
  the codes below and ends with "fix:" and what to do next.

Exit status:
  0  A CLI review is available.
  1  TIMED_OUT            No review became available within the timeout.
  2  CLI_NOT_FOUND        No coderabbit command is on PATH.
     REVIEWS_UNAVAILABLE  The CLI says its reviews are not available here, for
                          example outside a git repository. The message names
                          the CLI's reason.
     CLI_FAILED           The CLI failed, or printed no answer this script can
                          read.
     UNKNOWN_OPTION       An argument this script does not know. Nothing was run.
EOF
}

timeout=3600
while (( $# )); do
    case "$1" in
        --timeout)
            timeout="${2:-}"
            if [[ ! "$timeout" =~ ^[0-9]+$ ]]; then
                echo "$name: --timeout needs a whole number of seconds; nothing was run (UNKNOWN_OPTION). fix: rerun with, for example, --timeout 600. $usage_line" >&2
                exit 2
            fi
            # Read in base 10: bash takes a leading zero for octal, and 08 would end the script with status 0.
            timeout=$(( 10#$timeout ))
            shift ;;
        --help) print_help; exit 0 ;;
        *) echo "$name: unknown option '$1'; nothing was run (UNKNOWN_OPTION). fix: rerun with an option from this line. $usage_line" >&2; exit 2 ;;
    esac
    shift
done

if ! cli="$(type -P coderabbit)"; then
    echo "$name: no coderabbit command is on PATH (CLI_NOT_FOUND). fix: install the CodeRabbit CLI, or add its folder to PATH." >&2
    exit 2
fi

output="$(mktemp)"
trap 'rm -f "$output"' EXIT

# Prints one field of includedReviews in the CLI's answer, of the plist type $2 ("string" or "integer"). Fails, and
# prints nothing, when the field is missing or of another type.
field() {
    plutil -extract "includedReviews.$1" raw -expect "$2" -o - - <<<"$answer" 2>/dev/null
}

deadline=$(( $(date +%s) + timeout ))
while :; do
    status=0
    "$cli" usage --agent </dev/null >"$output" 2>/dev/null || status=$?
    # The answer is the last line that is a JSON object; a notice before it is passed over.
    answer="$(grep -E '^[[:space:]]*\{' "$output" | tail -n 1 || true)"
    state="$(field state string || true)"
    remaining="$(field remaining integer || true)"
    limit="$(field limit integer || true)"
    if [[ "$state" == unavailable ]]; then
        reason="$(field reason string || true)"
        # Only a code of the CLI's own form is printed.
        [[ "$reason" =~ ^[a-z0-9_]{1,64}$ ]] || reason="no reason given"
        echo "$name: the CLI says its reviews are not available here: $reason (REVIEWS_UNAVAILABLE). fix: run this inside a git repository of your CodeRabbit organization, or run 'coderabbit usage --agent' to see the CLI's answer." >&2
        exit 2
    fi
    if [[ "$state" != available || -z "$remaining" || -z "$limit" ]] || (( remaining < 0 || limit < 0 )); then
        echo "$name: the CLI ended with status $status and no answer this script can read (CLI_FAILED). fix: run 'coderabbit usage --agent' in this folder to see what it says." >&2
        exit 2
    fi
    if (( remaining > 0 )); then
        echo "$name: $remaining of $limit CLI reviews left." >&2
        echo "$remaining"
        exit 0
    fi
    left=$(( deadline - $(date +%s) ))
    if (( left <= 0 )); then
        echo "$name: no CLI review was left (0 of $limit) within $timeout s (TIMED_OUT). fix: rerun with a longer --timeout, or wait until the CLI's window refills." >&2
        exit 1
    fi
    # Not longer than the window needs to be full again, at most 60 s, and never past the deadline. A CLI that does
    # not say how long its window needs is asked again after the longest pause.
    full_ms="$(field fullCapacityInMs integer || true)"
    pause=60
    if [[ -n "$full_ms" ]] && (( full_ms > 0 && full_ms < 60000 )); then
        pause=$(( (full_ms + 999) / 1000 ))
    fi
    if (( pause > left )); then
        pause=$left
    fi
    echo "$name: 0 of $limit CLI reviews left; asking again in $pause s." >&2
    sleep "$pause"
done
