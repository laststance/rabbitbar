#!/bin/bash
# Checks the contract of Scripts/wait-for-coderabbit-review.sh: its options, its output, how long it pauses, and each
# error code with its exit status.
# A fake `coderabbit` first on PATH answers with scripted lines, the CLI's answers of 2026-12-01 among them, and fake
# `sleep` and `date` keep a clock that moves only when the script pauses. No real CLI runs and no check waits.
set -euo pipefail
cd "$(dirname "$0")/../.."
script="$PWD/Scripts/wait-for-coderabbit-review.sh"
in_repository="$(cat Tests/MyUsageTests/Fixtures/cli_usage_in_repository.json)"
outside_repository="$(cat Tests/MyUsageTests/Fixtures/cli_usage_outside_repository.json)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

fail() {
    echo "::error::wait-for-review contract: $1" >&2
    for file in "$work"/out "$work"/err "$work"/cli.log "$work"/sleep.log; do
        [[ -f "$file" ]] && { echo "--- $file" >&2; cat "$file" >&2; }
    done
    exit 1
}

mkdir -p "$work/bin" "$work/repository" "$work/nothing"
# The fake CLI records where and how it was run, prints the next line of $FAKE_ANSWERS (the last one again once they
# are used up) and ends with $FAKE_CLI_STATUS.
cat >"$work/bin/coderabbit" <<'EOF'
#!/bin/sh
echo "$(/bin/pwd -P) $*" >>"$FAKE_CLI_LOG"
run=$(/usr/bin/wc -l <"$FAKE_CLI_LOG" | /usr/bin/tr -d ' ')
total=$(/usr/bin/wc -l <"$FAKE_ANSWERS" | /usr/bin/tr -d ' ')
[ "$run" -le "$total" ] || run=$total
/usr/bin/sed -n "${run}p" "$FAKE_ANSWERS"
exit "${FAKE_CLI_STATUS:-0}"
EOF
# The fake sleep records each pause and moves the fake clock on by it, at once.
cat >"$work/bin/sleep" <<'EOF'
#!/bin/sh
echo "$1" >>"$FAKE_SLEEP_LOG"
echo $(( $(/bin/cat "$FAKE_CLOCK") + $1 )) >"$FAKE_CLOCK"
EOF
# The fake date tells the fake clock's time for +%s and leaves anything else to the real one.
cat >"$work/bin/date" <<'EOF'
#!/bin/sh
[ "$1" = "+%s" ] && exec /bin/cat "$FAKE_CLOCK"
exec /bin/date "$@"
EOF
chmod +x "$work/bin/coderabbit" "$work/bin/sleep" "$work/bin/date"
export FAKE_CLI_LOG="$work/cli.log" FAKE_SLEEP_LOG="$work/sleep.log" FAKE_CLOCK="$work/clock" FAKE_ANSWERS="$work/answers"
export FAKE_CLI_STATUS=0
# The fakes and the system's own tools, and no other folder, so that no real coderabbit can be reached.
with_fakes="$work/bin:/usr/bin:/bin:/usr/sbin:/sbin"
without_cli="$work/nothing:/usr/bin:/bin:/usr/sbin:/sbin"
if PATH="$without_cli" type -P coderabbit >/dev/null; then
    fail "a coderabbit is in a system folder, so the checks would run it; nothing was checked"
fi
repository="$(cd "$work/repository" && /bin/pwd -P)"

# The in-repository answer with no review left and the window full again in $1 milliseconds.
none_left() {
    local answer="${in_repository/\"remaining\":3/\"remaining\":0}"
    echo "${answer/\"fullCapacityInMs\":0/\"fullCapacityInMs\":$1}"
}

# Runs the script in the fake repository with PATH $1, the answers $2 (one per line) and the arguments that follow;
# sets status, stdout in $work/out and stderr in $work/err. The fake clock starts at 1000.
run_wait() {
    local path="$1" answers="$2"
    shift 2
    printf '%s\n' "$answers" >"$FAKE_ANSWERS"
    echo 1000 >"$FAKE_CLOCK"
    rm -f "$FAKE_CLI_LOG" "$FAKE_SLEEP_LOG"
    status=0
    (cd "$work/repository" && PATH="$path" "$script" "$@") >"$work/out" 2>"$work/err" || status=$?
}

# Prints the pauses of the last run on one line, or nothing.
pauses() { [[ -f "$FAKE_SLEEP_LOG" ]] && tr '\n' ' ' <"$FAKE_SLEEP_LOG" | sed 's/ $//'; true; }
# Prints how often the last run started the CLI.
runs() { if [[ -f "$FAKE_CLI_LOG" ]]; then wc -l <"$FAKE_CLI_LOG" | tr -d ' '; else echo 0; fi; }

# Value: protects=an agent can look up every option and code; fails_when=--help forgets one; why_new=the command is
#   new; seam=none; no_claim=that the explanations are right
echo "check: --help exits 0 and names the option and every code" >&2
run_wait "$with_fakes" "$in_repository" --help
[[ "$status" -eq 0 ]] || fail "--help exited $status, expected 0"
for word in --timeout TIMED_OUT CLI_NOT_FOUND REVIEWS_UNAVAILABLE CLI_FAILED UNKNOWN_OPTION; do
    grep -q -- "$word" "$work/out" || fail "--help does not name $word"
done
[[ "$(runs)" -eq 0 ]] || fail "--help ran the CLI"

# Value: protects=a mistyped call fails at once with a code instead of waiting; fails_when=an unknown option or a
#   timeout that is not a number is accepted or runs the CLI; why_new=the command is new; seam=none; no_claim=none
echo "check: an unknown option or a timeout that is not a number exits 2 with UNKNOWN_OPTION and runs nothing" >&2
for arguments in "--bogus" "--timeout soon" "--timeout"; do
    # shellcheck disable=SC2086 # the words of the case are separate arguments on purpose
    run_wait "$with_fakes" "$in_repository" $arguments
    [[ "$status" -eq 2 ]] || fail "'$arguments' exited $status, expected 2"
    grep -q "(UNKNOWN_OPTION)" "$work/err" || fail "'$arguments' did not name the code UNKNOWN_OPTION"
    grep -q "fix: " "$work/err" || fail "'$arguments' did not say how to fix it"
    [[ ! -s "$work/out" && "$(runs)" -eq 0 ]] || fail "'$arguments' printed on stdout or ran the CLI"
done

# Value: protects=a review loop goes on at once while the CLI has a review left; fails_when=the command waits, runs
#   the CLI elsewhere or otherwise, or prints more than the number; why_new=the command is new; seam=the fake CLI;
#   no_claim=the real CLI's answer
echo "check: with a review left it runs 'coderabbit usage --agent' here once, prints the number and exits 0" >&2
run_wait "$with_fakes" "$in_repository"
[[ "$status" -eq 0 ]] || fail "a review left exited $status, expected 0"
[[ "$(cat "$work/out")" == "3" ]] || fail "stdout is not exactly the number of reviews left"
[[ "$(cat "$FAKE_CLI_LOG")" == "$repository usage --agent" ]] || fail "the CLI was not run once, here, with usage --agent"
[[ -z "$(pauses)" ]] || fail "it paused although a review was left"

# Value: protects=the command waits no longer than the CLI says its window needs; fails_when=it pauses longer, or
#   shorter than a whole second, or exits before a review is free; why_new=the command is new; seam=the fake clock;
#   no_claim=how fast the real window refills
echo "check: with none left it pauses as long as the window needs, then exits 0 when one is free" >&2
run_wait "$with_fakes" "$(none_left 41500)"$'\n'"$in_repository"
[[ "$status" -eq 0 ]] || fail "a review freed after a pause exited $status, expected 0"
[[ "$(pauses)" == "42" ]] || fail "the pause for a window full in 41500 ms was not 42 s"
[[ "$(runs)" -eq 2 && "$(cat "$work/out")" == "3" ]] || fail "it did not ask again after the pause"

# Value: protects=a long refill is checked at least every minute and the timeout is kept; fails_when=a pause is longer
#   than 60 s or reaches past the timeout, or the command exits otherwise than 1 with TIMED_OUT; why_new=the command
#   is new; seam=the fake clock; no_claim=a CLI run that itself takes long (the timeout is checked between runs)
echo "check: a long refill pauses at most 60 s at a time and ends at the timeout with TIMED_OUT" >&2
run_wait "$with_fakes" "$(none_left 3600000)" --timeout 100
[[ "$status" -eq 1 ]] || fail "a timeout exited $status, expected 1"
grep -q "(TIMED_OUT)" "$work/err" || fail "stderr does not report TIMED_OUT"
[[ "$(pauses)" == "60 40" ]] || fail "the pauses were not 60 s and then the 40 s left"
[[ "$(runs)" -eq 3 && ! -s "$work/out" ]] || fail "it did not ask once more at the timeout, or printed on stdout"

# Value: protects=a CLI that does not say how long its window needs is asked again after the longest pause, not in a
#   tight loop; fails_when=a zero or missing time makes it pause less than 60 s; why_new=the command is new;
#   seam=the fake clock; no_claim=none
echo "check: with none left and no time to full capacity it pauses 60 s" >&2
run_wait "$with_fakes" "$(none_left 0)"$'\n'"$in_repository"
[[ "$status" -eq 0 && "$(pauses)" == "60" ]] || fail "a window without a time to full capacity did not pause 60 s ($status)"

echo "check: --timeout 0 asks once and exits 1 without pausing" >&2
run_wait "$with_fakes" "$(none_left 41500)" --timeout 0
[[ "$status" -eq 1 && "$(runs)" -eq 1 && -z "$(pauses)" ]] || fail "--timeout 0 did not ask once and stop ($status)"
grep -q "(TIMED_OUT)" "$work/err" || fail "--timeout 0 does not report TIMED_OUT"

# Value: protects=a timeout written with a leading zero is read in base 10; fails_when=bash reads 08 as octal, the
#   command stops on an unset deadline and exits 0 with no review left, so the agent's review runs into the limit;
#   why_new=found by the review of #38; seam=the fake clock; no_claim=none
echo "check: --timeout 08 waits 8 s and ends with TIMED_OUT, as --timeout 8 does" >&2
run_wait "$with_fakes" "$(none_left 3600000)" --timeout 08
[[ "$status" -eq 1 ]] || fail "--timeout 08 exited $status, expected 1"
grep -q "(TIMED_OUT)" "$work/err" || fail "--timeout 08 does not report TIMED_OUT"
[[ "$(pauses)" == "8" && ! -s "$work/out" ]] || fail "--timeout 08 did not pause 8 s, or printed on stdout"

# Value: protects=an agent learns at once that no CLI is installed; fails_when=the command waits, or exits otherwise
#   than 2 with CLI_NOT_FOUND; why_new=the command is new; seam=PATH; no_claim=a CLI installed off PATH
echo "check: without coderabbit on PATH it exits 2 with CLI_NOT_FOUND" >&2
run_wait "$without_cli" "$in_repository"
[[ "$status" -eq 2 ]] || fail "a missing CLI exited $status, expected 2"
grep -q "(CLI_NOT_FOUND)" "$work/err" || fail "stderr does not report CLI_NOT_FOUND"
grep -q "fix: " "$work/err" || fail "a missing CLI did not say how to fix it"
[[ ! -s "$work/out" ]] || fail "a missing CLI printed on stdout"

# Value: protects=outside a repository the command stops at once and says why, instead of waiting an hour;
#   fails_when=the unavailable state is waited out or loses the CLI's reason; why_new=the command is new; seam=the
#   fake CLI with the answer of 2026-12-01; no_claim=other reasons the CLI may give
echo "check: when the CLI says its reviews are unavailable it exits 2 with REVIEWS_UNAVAILABLE and the reason" >&2
run_wait "$with_fakes" "$outside_repository"
[[ "$status" -eq 2 ]] || fail "an unavailable state exited $status, expected 2"
grep -q "not_git_repository (REVIEWS_UNAVAILABLE)" "$work/err" || fail "stderr does not report the reason and REVIEWS_UNAVAILABLE"
[[ "$(runs)" -eq 1 && -z "$(pauses)" && ! -s "$work/out" ]] || fail "an unavailable state was waited out or printed on stdout"

# Value: protects=a CLI that fails or answers in a shape the command cannot read stops the command with a code, and
#   no number is guessed; fails_when=such an answer is waited out or read as a review left; why_new=the command is
#   new; seam=the fake CLI; no_claim=the real CLI's messages
echo "check: a CLI that fails or answers unreadably exits 2 with CLI_FAILED" >&2
missing_remaining="${in_repository/\"remaining\":3,/}"
text_remaining="${in_repository/\"remaining\":3/\"remaining\":\"3\"}"
for answers in "error: not signed in" "$missing_remaining" "$text_remaining"; do
    run_wait "$with_fakes" "$answers"
    [[ "$status" -eq 2 ]] || fail "an unreadable answer exited $status, expected 2"
    grep -q "(CLI_FAILED)" "$work/err" || fail "an unreadable answer does not report CLI_FAILED"
    [[ "$(runs)" -eq 1 && ! -s "$work/out" ]] || fail "an unreadable answer was asked again or printed on stdout"
done
FAKE_CLI_STATUS=1 run_wait "$with_fakes" ""
[[ "$status" -eq 2 ]] || fail "a failing CLI exited $status, expected 2"
grep -q "status 1 and no answer this script can read (CLI_FAILED)" "$work/err" || fail "a failing CLI does not name its status"

echo "wait-for-review contract: all checks passed" >&2
