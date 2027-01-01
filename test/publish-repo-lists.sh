#!/usr/bin/env bash
# publish-repo-lists.sh against a scratch git repo and a stub `gh`. No token, no
# network: unchanged lists do nothing, changed lists send one signed-commit
# payload and reuse an existing PR, and DRY_RUN writes nothing.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SCRIPT="$PWD/bin/publish-repo-lists.sh"
fails=0

ok() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

t=$(mktemp -d); mkdir -p "$t/w/repos" "$t/bin" "$t/out"
echo o/a > "$t/w/repos/o.txt"
git -C "$t/w" init -q
git -C "$t/w" -c user.name=t -c user.email=t@t add -A
git -C "$t/w" -c user.name=t -c user.email=t@t commit -qm base
cat > "$t/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$OUT/calls.log"
case "$1 $2" in
  "api graphql") cp "$4" "$OUT/payload.json"; echo 0123abc ;;
  "pr create") touch "$OUT/created" ;;
  "pr list") if [[ -n "${PR:-}" ]]; then echo "$PR"; elif [[ -f "$OUT/created" ]]; then echo 9; fi ;;
esac
exit 0
STUB
chmod +x "$t/bin/gh"
run() {
  : > "$t/out/calls.log"; rm -f "$t/out/payload.json" "$t/out/created"
  out=$(env PATH="$t/bin:$PATH" OUT="$t/out" GH_TOKEN=unused ROOT_DIR="$t/w" \
    GITHUB_REPOSITORY=own/repo "$@" bash "$SCRIPT" 2>&1)
  rc=$?
}

run
if [[ "$rc" == 0 && ! -s "$t/out/calls.log" && "$out" == *"unchanged"* ]]; then ok "unchanged lists make no API call"
else fail "unchanged lists make no API call: $rc $out"; fi

printf 'o/a\no/b\n' > "$t/w/repos/o.txt"
echo n/x > "$t/w/repos/n.txt"
run DRY_RUN=true
if [[ "$rc" == 0 && ! -s "$t/out/calls.log" && "$out" == *"Dry run"* ]]; then ok "dry run writes nothing"
else fail "dry run writes nothing: $rc $out"; fi

run
adds=$(jq -r '.variables.input.fileChanges.additions[].path' "$t/out/payload.json" 2>/dev/null | sort | tr '\n' ' ')
body=$(jq -r '.variables.input.fileChanges.additions[]|select(.path=="repos/o.txt").contents' "$t/out/payload.json" 2>/dev/null | base64 -d)
if [[ "$rc" == 0 && "$adds" == "repos/n.txt repos/o.txt " && "$body" == $'o/a\no/b' ]]; then ok "changed and new lists go in one signed commit payload"
else fail "changed and new lists go in one signed commit payload: $rc adds=$adds $out"; fi
if grep -q '^pr create ' "$t/out/calls.log" && grep -q 'labels\[\]=auto-approve' "$t/out/calls.log"; then ok "a PR is opened and labeled"
else fail "a PR is opened and labeled: $(cat "$t/out/calls.log")"; fi

run PR=5
if [[ "$rc" == 0 ]] && ! grep -q '^pr create ' "$t/out/calls.log" && grep -q 'issues/5/labels' "$t/out/calls.log"; then ok "an open PR is reused, not duplicated"
else fail "an open PR is reused, not duplicated: $(cat "$t/out/calls.log")"; fi
rm -rf "$t"

(( fails == 0 )) || { echo "$fails check(s) failed"; exit 1; }
echo "all publish-repo-lists checks passed"
