#!/usr/bin/env bash
# Flavor engine: flavors.txt validation, resolution (DRY_RUN), exclude.txt, and
# the apply path against a stub `gh`. No token, no network.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
SCRIPT="$PWD/bin/distribute.sh"
REAL="$PWD"
fails=0

ok() { echo "ok    $1"; }
fail() { echo "FAIL  $1"; fails=$((fails + 1)); }

GOOD='on:
  push: {branches: [gh-readonly-queue/**]}
  merge_group: {}
jobs: {build: {steps: [{uses: p6m7g8-actions/p6-repo-build@main}]}}
'

# pack <flavors.txt body>: a scratch pack with flavors f1 and f2, an override
# for own/r2, and targets own/r1 own/r2 own/r3 plus other/x (no org template).
pack() {
  local t
  t=$(mktemp -d)
  mkdir -p "$t/repos" "$t/workflow_files/common" "$t/workflow_files/flavors/f1" \
    "$t/workflow_files/flavors/f2" "$t/workflow_files/overrides/own/r2"
  cp "$REAL"/workflow_files/common/* "$t/workflow_files/common/" || exit 1
  printf '%s' "$GOOD" > "$t/workflow_files/flavors/f1/build.yml"
  printf '%s' "$GOOD" > "$t/workflow_files/flavors/f2/build.yml"
  echo 'on: {}' > "$t/workflow_files/flavors/f2/deploy.yml"
  printf '%s' "$GOOD" > "$t/workflow_files/overrides/own/r2/build.yml"
  printf 'own/r1\nown/r2\nown/r3\n' > "$t/repos/own.txt"
  printf 'other/x\n' > "$t/repos/other.txt"
  printf '%s\n' "$1" > "$t/flavors.txt"
  printf '%s' "$t"
}

# run <pack> <env...>: dry run, sets out and rc
run() { out=$(env GH_TOKEN=unused ROOT_DIR="$1" DRY_RUN=true "${@:2}" bash "$SCRIPT" 2>&1); rc=$?; }

# check <name> <expected rc> <expected substring> <flavors.txt> [env...]
check() {
  local name="$1" want="$2" expect="$3" t
  t=$(pack "$4"); shift 4
  run "$t" "$@"
  rm -rf "$t"
  if [[ "$rc" != "$want" ]]; then fail "$name: exit $rc, want $want: $out"
  elif [[ "$out" != *"$expect"* ]]; then fail "$name: output lacks '$expect': $out"
  else ok "$name"; fi
}

MAP=$'own/* f1\nown/r2 f2 omit=auto-queue.yml\nother/x f1'
check "exact entry beats the owner default" 0 "f2         build.yml* deploy.yml omit=auto-queue.yml" "$MAP" REPOS=own/r2
check "owner default applies" 0 "f1         build.yml" "$MAP" REPOS=own/r1
check "counts per flavor" 0 "flavor f1            3" "$MAP"
check "no entry and no org template fails the dry run" 1 "no flavor: 1 other/x" $'own/* f1\nown/r2 f2'
check "unknown flavor is rejected" 2 "flavor 'nope' has no" 'own/* nope'
check "duplicate key is rejected" 2 "listed twice" $'own/* f1\nown/* f2'
check "bad key is rejected" 2 "not owner/name or owner/*" 'own f1'
check "unknown option is rejected" 2 "unknown option 'keep=x'" 'own/* f1 keep=x'
check "omit of a non-common file is rejected" 2 "omit names 'nope.yml'" 'own/* f1 omit=nope.yml'
check "override without a flavor is rejected" 2 "override own/r2 is dead" 'other/x f1'

t=$(pack "$MAP"); sed -i.bak '/merge_group/d' "$t/workflow_files/flavors/f2/build.yml"; run "$t"; rm -rf "$t"
if [[ "$rc" == 2 && "$out" == *"lacks merge_group"* ]]; then ok "flavor build.yml without merge_group is rejected"
else fail "flavor build.yml without merge_group is rejected: merge_group guard: $rc $out"; fi
t=$(pack "$MAP"); sed -i.bak 's/^  push/  # push/' "$t/workflow_files/overrides/own/r2/build.yml"; run "$t"; rm -rf "$t"
if [[ "$rc" == 2 && "$out" == *"lacks merge_group"* ]]; then ok "override build.yml with the queue push commented out is rejected"
else fail "override build.yml with the queue push commented out is rejected: queue push guard: $rc $out"; fi

t=$(pack "$MAP"); echo 'own/r3' > "$t/exclude.txt"
run "$t" ORGS=own
if [[ "$rc" == 0 && "$out" == *"excluded: 1 own/r3"* && "$out" != *"own/r3   "* ]]; then ok "excluded repo is dropped from ORGS"
else fail "excluded repo is dropped from ORGS: exclude ORGS: $rc $out"; fi
run "$t" REPOS=own/r3
if [[ "$rc" == 2 && "$out" == *"listed in exclude.txt"* ]]; then ok "excluded repo in REPOS exits 2"
else fail "excluded repo in REPOS exits 2: exclude REPOS: $rc $out"; fi
rm -rf "$t"

# Apply path: a stub gh clones fixtures and records the commit payload. own/r1
# has no fixture, so its clone fails; the run must go on to own/r2 and fail at
# the end. own/r2 has no build.yml (must be created) and an auto-queue.yml that
# omit= must delete.
t=$(pack "$MAP"); stub="$t/bin"; mkdir -p "$stub" "$t/fix/own_r2/.github/workflows" "$t/out"
echo x > "$t/fix/own_r2/README.md"
echo stale > "$t/fix/own_r2/.github/workflows/auto-queue.yml"
cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "repo clone")
    src="$FIX/${3//\//_}"; [[ -d "$src" ]] || exit 1
    cp -R "$src/." "$4/" && git -C "$4" init -q && git -C "$4" add -A &&
      git -C "$4" -c user.name=t -c user.email=t@t commit -qm base ;;
  "api graphql") cp "$4" "$OUT/payload.json"; echo 0123abc ;;
  "pr view") echo 7 ;;
esac
exit 0
STUB
chmod +x "$stub/gh"
out=$(env PATH="$stub:$PATH" FIX="$t/fix" OUT="$t/out" GH_TOKEN=unused ROOT_DIR="$t" \
  REPOS="own/r1 own/r2" GITHUB_STEP_SUMMARY="$t/out/summary.md" bash "$SCRIPT" 2>&1)
rc=$?
adds=$(jq -r '.variables.input.fileChanges.additions[].path' "$t/out/payload.json" 2>/dev/null | sort | tr '\n' ' ')
dels=$(jq -r '.variables.input.fileChanges.deletions[].path' "$t/out/payload.json" 2>/dev/null | tr '\n' ' ')
if [[ "$rc" == 1 && "$out" == *"1 target(s) failed: own/r1"* ]]; then ok "a failed repo does not stop the run, and fails it at the end"
else fail "a failed repo does not stop the run, and fails it at the end: failure tolerance: $rc $out"; fi
if [[ "$adds" == *".github/workflows/build.yml "* && "$adds" == *"deploy.yml "* ]]; then ok "flavor files are created when missing"
else fail "flavor files are created when missing: create: $adds"; fi
if [[ "$adds" != *"auto-queue.yml"* && "$dels" == *".github/workflows/auto-queue.yml"* ]]; then ok "omit= deletes the common file"
else fail "omit= deletes the common file: omit: adds=$adds dels=$dels"; fi
if grep -q '| own/r1 | FAILED (exit 1) |' "$t/out/summary.md" && grep -q '| own/r2 | PR #7 |' "$t/out/summary.md"; then ok "job summary lists every result"
else fail "job summary lists every result: summary: $(cat "$t/out/summary.md")"; fi
rm -rf "$t"

# The gate: every repo in the real lists resolves to a flavor or the legacy
# org template.
out=$(GH_TOKEN=unused ROOT_DIR="$REAL" DRY_RUN=true bash "$SCRIPT" 2>&1); rc=$?
if [[ "$rc" == 0 ]]; then ok "every listed repo resolves"
else fail "every listed repo resolves: real pack dry run: $(printf '%s\n' "$out" | tail -3)"; fi

(( fails == 0 )) || { echo "$fails check(s) failed"; exit 1; }
echo "all flavor-engine checks passed"
