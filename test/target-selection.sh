#!/usr/bin/env bash
# Exercises distribute.sh target selection (ORGS, REPOS, LIST_ONLY) against the
# real repos/*.txt. LIST_ONLY exits before any repo is touched, so no token and
# no network are needed.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SCRIPT="$PWD/bin/distribute.sh"
fails=0

# run <env assignments...>: sets out and rc
run() {
  out=$(env GH_TOKEN=unused ROOT_DIR="$PWD" LIST_ONLY=true "$@" bash "$SCRIPT" 2>&1)
  rc=$?
  # Drop the startup chatter (retired file notice); keep targets and errors.
  out=$(printf '%s\n' "$out" | grep -E '^(::error|[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$)' || true)
}

expect() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then echo "ok    $name"; else
    echo "FAIL  $name: got '$got', want '$want'"; fails=$((fails + 1)); fi
}

first_of() { sed -n "${2}p" <(grep -Ev '^[[:space:]]*(#|$)' "repos/$1.txt"); }
A=$(first_of p6m7g8-actions 1)
B=$(first_of p6m7g8-actions 2)
C=$(first_of p6m7g8-dotfiles 1)

run
# shellcheck disable=SC2126  # grep -c would print one count per file
all=$(grep -hEv '^[[:space:]]*(#|$)' repos/*.txt | wc -l | tr -d ' ')
expect "default lists every repo" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "$all"

run ORGS=p6m7g8-actions
expect "ORGS lists that org" "$(printf '%s\n' "$out" | head -1)" "$A"

run "REPOS=$C $B $A"
expect "REPOS keeps the given order" "$out" "$(printf '%s\n%s\n%s' "$C" "$B" "$A")"

run ORGS=p6m7g8-dotfiles "REPOS=$A"
expect "REPOS overrides ORGS" "$out" "$A"

run REPOS=
expect "empty REPOS is the default" "$(printf '%s\n' "$out" | wc -l | tr -d ' ')" "$all"

run "REPOS=$A not-an-org/not-a-repo"
expect "unlisted entry exits 2" "$rc" 2
expect "unlisted entry prints nothing to process" "$out" "::error::REPOS entry 'not-an-org/not-a-repo' is not listed in any repos/*.txt"

run "REPOS=$A justaname"
expect "non owner/name exits 2" "$rc" 2

run "REPOS=$A/extra"
expect "three segments exits 2" "$rc" 2

(( fails == 0 )) || { echo "$fails check(s) failed"; exit 1; }
