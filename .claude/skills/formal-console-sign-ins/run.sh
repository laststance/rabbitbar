#!/usr/bin/env bash
# Model-checks how MyUsage reads its Claude Console accounts, renews their cookies and removes them.
# SKILL.md beside this file says what is checked, when to run it and how to read the result.
#
#   run.sh             check the model of the code; exit 0 when every rule holds, 1 when one breaks
#   run.sh --mutants   check that each broken copy of the code breaks its rule; exit 0 when all do
#   run.sh --stale     list the changes to the covered files since the sync commit; exit 1 when there are any
#
# Exit 2 means the check itself could not run: no Java, a failed download, or a model TLC cannot parse.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
model="$here/model"
cache="${MYUSAGE_FORMAL_CACHE:-$HOME/Library/Caches/myusage-formal}"

# TLA+ tools 1.7.4, the latest stable release; the checksum pins the exact jar.
jar="$cache/tla2tools-1.7.4.jar"
jar_url="https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar"
jar_sha256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"

# The files the coverage record in SKILL.md names.
covered=(Sources/MyUsage/ClaudeConsole.swift Sources/MyUsage/ProviderModel.swift Sources/MyUsage/SiteAccess.swift)

# Broken copies of the code: the Variant, the rule it must break, and the change to the Swift code it stands for.
mutants=(
  "no-chains|FreshCookie|refresh(_:now:progress:) starts every account at once, not the accounts of one sign-in one after another"
  "keep-only-own|KeptCookieIsCurrent|keep(_:replacing:) writes a renewed cookie only to the account whose read got it"
  "label-after-removal|RemovedNotSent|read(_:) asks for the label without guard isStored(account.id)"
  "read-saves-own-session|RemovedNotRestored|read(_:) saves the sign-in it ends with to its own Keychain item, listed or not"
  "read-skips-join|FreshCookie|ProviderModel.read(_:) starts a read while another one runs, without if let task { return task }"
)

fail() { echo "run.sh: $*" >&2; exit 2; }

need_java() {
  command -v java >/dev/null 2>&1 || fail "no java on PATH; install one with: brew install openjdk"
  java -version >/dev/null 2>&1 || fail "java does not run; install one with: brew install openjdk"
}

# Downloads the pinned jar once and refuses any other bytes.
fetch_tools() {
  if [[ -f "$jar" ]] && [[ "$(shasum -a 256 "$jar" | cut -d' ' -f1)" == "$jar_sha256" ]]; then return; fi
  mkdir -p "$cache"
  rm -f "$jar" "$jar.part"
  echo "Downloading TLA+ tools 1.7.4 to $cache" >&2
  curl -fsSL -o "$jar.part" "$jar_url" || fail "the download of $jar_url failed"
  local got
  got="$(shasum -a 256 "$jar.part" | cut -d' ' -f1)"
  if [[ "$got" != "$jar_sha256" ]]; then
    rm -f "$jar.part"
    fail "the downloaded jar has SHA-256 $got, not $jar_sha256"
  fi
  mv "$jar.part" "$jar"
}

# Keeps the ten newest run folders. Each holds the model it checked and TLC's output.
prune_runs() {
  local runs=("$cache"/runs/*) old
  [[ -e "${runs[0]}" ]] || return 0
  while IFS= read -r old; do rm -rf "$old"; done < <(ls -1dt "$cache"/runs/* | tail -n +11)
}

# Runs TLC on a copy of the model with the given Variant. Prints the folder of the run.
check() {
  local variant="$1" dir
  dir="$cache/runs/$(date +%Y%m%d-%H%M%S)-$$-$variant"
  mkdir -p "$dir"
  cp "$model/ConsoleSignIns.tla" "$dir/"
  sed "s/Variant = \"code\"/Variant = \"$variant\"/" "$model/ConsoleSignIns.cfg" > "$dir/ConsoleSignIns.cfg"
  grep -q "Variant = \"$variant\"" "$dir/ConsoleSignIns.cfg" || fail "ConsoleSignIns.cfg has no line Variant = \"code\""
  # TLC's exit status says why it stopped; the verdict is read from its output instead.
  (cd "$dir" && java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -metadir "$dir/states" \
     -config ConsoleSignIns.cfg ConsoleSignIns.tla > "$dir/tlc.out" 2>&1) || true
  rm -rf "$dir/states"
  echo "$dir"
}

check_code() {
  local dir out
  dir="$(check code)"
  out="$dir/tlc.out"
  if grep -q "No error has been found" "$out"; then
    echo "PASS: every rule holds in the model of the code."
    grep -E "^[0-9]+ states generated|depth of the complete state graph" "$out"
    echo "TLC's output: $out"
    prune_runs
    exit 0
  fi
  if grep -qE "Invariant [A-Za-z]+ is violated" "$out"; then
    echo "FAIL: $(grep -Eo "Invariant [A-Za-z]+ is violated" "$out" | head -1)."
    echo "The steps that lead there, as TLC printed them:"
    sed -n '/is violated/,$p' "$out"
    echo "TLC's output: $out"
    prune_runs
    exit 1
  fi
  cat "$out" >&2
  fail "TLC stopped without a verdict; its output is above and in $out"
}

check_mutants() {
  local entry variant rule what dir out broke=0 total=0
  for entry in "${mutants[@]}"; do
    IFS='|' read -r variant rule what <<<"$entry"
    total=$((total + 1))
    dir="$(check "$variant")"
    out="$dir/tlc.out"
    if grep -q "Invariant $rule is violated" "$out"; then
      broke=$((broke + 1))
      echo "ok    $variant breaks $rule: $what"
    elif grep -qE "Invariant [A-Za-z]+ is violated" "$out"; then
      echo "WRONG $variant breaks $(grep -Eo "Invariant [A-Za-z]+" "$out" | head -1 | cut -d' ' -f2), not $rule ($out)"
    elif grep -q "No error has been found" "$out"; then
      echo "MISS  $variant breaks nothing, but it should break $rule: $what"
    else
      echo "ERROR $variant: TLC stopped without a verdict ($out)"
    fi
  done
  prune_runs
  if [[ "$broke" -eq "$total" ]]; then
    echo "PASS: each of the $total broken copies breaks its rule."
    exit 0
  fi
  echo "FAIL: $((total - broke)) of $total broken copies did not break their rule."
  exit 1
}

check_stale() {
  local repo sync changes
  repo="$(git -C "$here" rev-parse --show-toplevel)"
  sync="$(grep -Eo 'Sync commit: `[0-9a-f]{7,40}`' "$here/SKILL.md" | head -1 | grep -Eo '[0-9a-f]{7,40}')" \
    || fail "SKILL.md names no sync commit"
  changes="$(git -C "$repo" log --oneline "$sync..HEAD" -- "${covered[@]}")"
  changes+="$(git -C "$repo" diff --stat HEAD -- "${covered[@]}")"
  if [[ -z "$changes" ]]; then
    echo "The covered files have not changed since the sync commit $sync."
    exit 0
  fi
  echo "The covered files changed since the sync commit $sync:"
  git -C "$repo" log --oneline "$sync..HEAD" -- "${covered[@]}"
  git -C "$repo" diff --stat HEAD -- "${covered[@]}"
  echo "Check each change against the coverage record in SKILL.md."
  exit 1
}

case "${1:-}" in
  "") need_java; fetch_tools; check_code ;;
  --mutants) need_java; fetch_tools; check_mutants ;;
  --stale) check_stale ;;
  *) fail "unknown option $1; use no option, --mutants or --stale" ;;
esac
