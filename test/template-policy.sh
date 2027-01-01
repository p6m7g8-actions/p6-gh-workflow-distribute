#!/usr/bin/env bash
# Template `uses:` must name a live p6m7g8-actions repo (repos/p6m7g8-actions.txt,
# so a pre-rename name fails) or a v tag pin; ludeeus/action-shellcheck@2.0.0 is
# the documented exception. grep and find only: this runs on a bare runner.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
LIVE="$PWD/repos/p6m7g8-actions.txt"

# violations <dir>: prints one line per `uses:` that breaks the policy.
violations() {
  local hit file ref
  while IFS= read -r hit; do
    file="${hit%%:*}"
    ref=$(printf '%s' "${hit#*:}" | sed -E "s/^[[:space:]-]*uses:[[:space:]]*['\"]?([^'\" ]+).*/\1/")
    case "$ref" in
      p6m7g8-actions/*@*)
        grep -qxF "$(printf '%s' "${ref%@*}" | cut -d/ -f1-2)" "$LIVE" ||
          echo "$file: $ref is not a live p6m7g8-actions repo (old name?)" ;;
      ludeeus/action-shellcheck@2.0.0 | */*@v[0-9]*) ;;
      *) echo "$file: $ref is a bare third party ref; pin a v tag or wrap it" ;;
    esac
  done < <(find "$1" -name '*.yml' -exec grep -HE '^[[:space:]-]*uses:' {} +)
}

fails=0
t=$(mktemp -d)
printf '%s\n' 'steps:' '  - uses: actions/checkout@main' '  - uses: p6m7g8-actions/checkout@main' \
  '  - uses: "p6m7g8-actions/p6-repo-build@main"' '  - uses: Swatinem/rust-cache@v2' \
  '  # - uses: someone/else@main' '  - uses: ludeeus/action-shellcheck@2.0.0' > "$t/x.yml"
got=$(violations "$t" | sed 's/^[^:]*: //' | cut -d' ' -f1 | tr '\n' ' ')
rm -rf "$t"
if [[ "$got" == "actions/checkout@main p6m7g8-actions/checkout@main " ]]; then
  echo "ok    the policy flags a bare ref and an old name, and nothing else"
else
  echo "FAIL  the policy flagged '$got'"; fails=$((fails + 1))
fi

bad=$(violations workflow_files)
if [[ -z "$bad" ]]; then
  echo "ok    every template uses: is a live p6m7g8-actions repo or v tag pinned"
else
  printf 'FAIL  %s\n' "$bad"; fails=$((fails + 1))
fi

(( fails == 0 )) || { echo "$fails check(s) failed"; exit 1; }
