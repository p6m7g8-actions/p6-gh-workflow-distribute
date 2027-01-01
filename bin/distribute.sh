#!/usr/bin/env bash
set -euo pipefail

# Distributes workflow_files/ to target repos, creating PRs with auto-approve + auto-merge labels.
#
# Environment:
#   GH_TOKEN      - GitHub token (required)
#   ROOT_DIR      - path to the p6-gh-workflow-distribute repo root (required)
#   BRANCH        - branch name in target repos (default: github-actions/file-distribution)
#   COMMIT_MSG    - commit message (default: chore: distribute managed files)
#   PR_TITLE      - PR title (default: chore: distribute managed files)
#   PR_BODY       - PR body
#   BOT           - reviewer username (default: p6m7g8-automation)
#   ORGS          - space-separated org list override (default: all repos/*.txt)
#   REPOS         - space-separated owner/name list, processed in the order given and
#                   overriding ORGS. Every entry must be listed in some repos/*.txt
#                   or the run exits 2 before any repo is touched (for batched runs)
#   LIST_ONLY     - "true" prints the resolved targets and exits 0 without touching repos
#   DRY_RUN       - "true" prints each target's flavor and files, then counts per
#                   flavor; exits 1 if any target resolves to nothing. No token needed

BRANCH="${BRANCH:-github-actions/file-distribution}"
COMMIT_MSG="${COMMIT_MSG:-chore: distribute managed files}"
PR_TITLE="${PR_TITLE:-chore: distribute managed files}"
PR_BODY="${PR_BODY:-Distributes managed workflow files from p6m7g8-actions/p6-gh-workflow-distribute.}"
BOT="${BOT:-p6m7g8-automation}"
RETIRED_FILE="$ROOT_DIR/workflow_files/retired.txt"
FLAVOR_MAP="$ROOT_DIR/flavors.txt"
FLAVOR_DIR="$ROOT_DIR/workflow_files/flavors"
OVERRIDE_DIR="$ROOT_DIR/workflow_files/overrides"
EXCLUDE_FILE="$ROOT_DIR/exclude.txt"

# Retired managed files, validated once before any repo is touched. Only names
# listed here are ever deleted from a target, so a repo's own bespoke workflows
# cannot be removed by a typo in the pack.
RETIRED=()
if [[ -f "$RETIRED_FILE" ]]; then
  while IFS= read -r name; do
    name="${name%%#*}"
    name="$(printf '%s' "$name" | tr -d '[:space:]')"
    [[ -z "$name" ]] && continue

    # Reject anything that could escape .github/workflows/.
    case "$name" in
      */*|*..*)
        echo "::error::retired.txt entry must be a bare filename, got '$name'" >&2
        exit 2
        ;;
    esac

    # A file cannot be both distributed and deleted.
    if [[ -e "$ROOT_DIR/workflow_files/common/$name" ]]; then
      echo "::error::'$name' is listed in retired.txt but still exists in workflow_files/common/" >&2
      exit 2
    fi
    for org_dir in "$ROOT_DIR/workflow_files/"*/ "$FLAVOR_DIR/"*/ "$OVERRIDE_DIR/"*/*/; do
      [[ -d "$org_dir" ]] || continue
      if [[ -e "$org_dir$name" ]]; then
        echo "::error::'$name' is listed in retired.txt but still exists in $org_dir" >&2
        exit 2
      fi
    done

    RETIRED+=("$name")
  done < "$RETIRED_FILE"
fi
if (( ${#RETIRED[@]} > 0 )); then
  echo "Retired managed files to remove from targets: ${RETIRED[*]}"
fi

FAILED=()

# Prints the p6 build action NAMES referenced by a workflow file, one per line,
# deduped, WITHOUT the `@ref`.
#
# The ref is excluded on purpose. Comparing `action@ref` would report a target
# that agrees on the archetype but is pinned differently -- `p6-repo-build@v1`
# against a template's `p6-repo-build@main` -- as a mismatch, and skip a file it
# should have updated. Archetype is the action; the ref is the template's to set.
#
# The pattern is deliberately looser than `uses: <name>`: YAML allows any run of
# whitespace after the colon and permits the value to be quoted, and both forms
# would otherwise yield no match and be misreported as a bespoke build.
#
# `grep -E` rather than `rg`, because this runs on a GitHub runner where ripgrep
# is not a guaranteed part of the image; a missing binary would match nothing and
# silently skip every build.yml. stderr is NOT discarded, so a genuine read error
# surfaces instead of looking like "no match".
# Commented-out lines are dropped first: a target that left
# `# - uses: p6m7g8-actions/p6-cdk-build@main` in its build.yml would otherwise
# yield a spurious second action and be skipped for a reason nobody can explain.
build_actions_in() {
  grep -Ev '^[[:space:]]*#' "$1" \
    | grep -Eo "uses:[[:space:]]+['\"]?p6m7g8-actions/[a-z0-9-]*build[a-z0-9-]*" \
    | grep -Eo 'p6m7g8-actions/[a-z0-9-]+' \
    | sort -u || true
}

# An org template that does not resolve to EXACTLY ONE build action is a defect in
# THIS repo's pack, not a property of any target.
#
# Left to per-target handling both failure shapes look identical to a bespoke
# target: every repo in the org -- all 118 of p6m7g8-dotfiles, say -- silently
# stops receiving build.yml, each emitting a notice that blames the target. Zero
# actions happens when someone reformats a `uses:` line out of the pattern's
# reach; two happens on a second build job, a matrix step, or a bad merge, and
# then every target's single-line `have` mismatches the two-line `want`.
#
# Both are the failure this script refuses elsewhere: a broken matcher finding
# nothing, skipping everything, and reading as success. So validate once, before
# any repo is cloned, and fail hard -- the convention retired.txt validation
# above already sets.
for org_dir in "$ROOT_DIR/workflow_files/"*/; do
  [[ -d "$org_dir" ]] || continue
  case "$(basename "$org_dir")" in common|flavors|overrides) continue ;; esac
  org_build="${org_dir}build.yml"
  [[ -f "$org_build" ]] || continue
  org_actions="$(build_actions_in "$org_build")"
  org_count="$(printf '%s' "$org_actions" | grep -c . || true)"
  if [[ "$org_count" != 1 ]]; then
    echo "::error::$org_build resolves to $org_count p6m7g8-actions build actions, expected exactly 1: $(printf '%s' "$org_actions" | tr '\n' ' ')" >&2
    echo "::error::every target in $(basename "$org_dir") would be skipped as a mismatch; fix the template" >&2
    exit 2
  fi
done

# Flavors (README.md). flavors.txt maps owner/name or owner/* to
# workflow_files/flavors/<flavor>/, whose files are CREATED or replaced, unlike
# the update-only org templates above, which now serve only unmapped targets.
#
# Prints "<flavor> [options...]" for a repo: its exact entry, else its owner's
# default, else nothing.
flavor_entry() {
  [[ -f "$FLAVOR_MAP" ]] || return 0
  awk -v r="$1" -v w="${1%%/*}/*" '
    { sub(/#.*/, "") }
    NF < 2 { next }
    $1 == r { $1 = ""; print substr($0, 2); found = 1; exit }
    $1 == w && dflt == "" { $1 = ""; dflt = substr($0, 2) }
    END { if (!found && dflt != "") print dflt }
  ' "$FLAVOR_MAP"
}

map_error() { echo "::error::flavors.txt:$1: $2" >&2; exit 2; }

# Validated once, before any repo is touched, like the checks above: a typo in
# the map must fail the run, not quietly drop a flavor across an org.
MAP_KEYS=" "
if [[ -f "$FLAVOR_MAP" ]]; then
  lineno=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    lineno=$((lineno + 1))
    read -r -a fields <<< "${line%%#*}"
    (( ${#fields[@]} > 0 )) || continue
    key="${fields[0]}" flavor="${fields[1]:-}"
    [[ "$key" =~ ^[A-Za-z0-9._-]+/([A-Za-z0-9._-]+|\*)$ ]] || map_error "$lineno" "'$key' is not owner/name or owner/*"
    [[ -n "$flavor" ]] || map_error "$lineno" "'$key' names no flavor"
    [[ -f "$FLAVOR_DIR/$flavor/build.yml" ]] || map_error "$lineno" "flavor '$flavor' has no workflow_files/flavors/$flavor/build.yml"
    [[ "$MAP_KEYS" != *" $key "* ]] || map_error "$lineno" "'$key' is listed twice"
    MAP_KEYS+="$key "
    for opt in "${fields[@]:2}"; do
      [[ "$opt" == omit=?* ]] || map_error "$lineno" "unknown option '$opt'"
      IFS=, read -r -a omits <<< "${opt#omit=}"
      for f in "${omits[@]}"; do
        [[ -f "$ROOT_DIR/workflow_files/common/$f" ]] || map_error "$lineno" "omit names '$f', which is not in workflow_files/common/"
      done
    done
  done < "$FLAVOR_MAP"
fi

# Every managed build.yml must report `build` on the merge queue: merge_group
# plus a push trigger on gh-readonly-queue/**, or a queued PR waits for a check
# that never arrives (p6-ai-agent-skills, 2027-01-01).
for f in "$FLAVOR_DIR/"*/build.yml "$OVERRIDE_DIR/"*/*/build.yml; do
  [[ -f "$f" ]] || continue
  # Comments stripped first, so a commented-out trigger cannot pass.
  code="$(sed -E 's/(^|[[:space:]])#.*$//' "$f")"
  if ! grep -Eq 'merge_group[[:space:]]*[]:,]' <<< "$code" || [[ "$code" != *'gh-readonly-queue/**'* ]]; then
    echo "::error::$f lacks merge_group or the push trigger on gh-readonly-queue/**" >&2
    exit 2
  fi
done
# An override for a repo with no flavor would never be applied.
for dir in "$OVERRIDE_DIR/"*/*/; do
  [[ -d "$dir" ]] || continue
  o="${dir%/}"; o="${o#"$OVERRIDE_DIR/"}"
  [[ -n "$(flavor_entry "$o")" ]] || { echo "::error::override $o is dead: $o has no flavor in flavors.txt" >&2; exit 2; }
done

# exclude.txt: owner/name entries never distributed to, and dropped by
# generate-repos.sh so a regenerated list cannot bring them back.
EXCLUDED=" "
if [[ -f "$EXCLUDE_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="$(printf '%s' "${line%%#*}" | tr -d '[:space:]')"
    [[ -z "$line" ]] && continue
    [[ "$line" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { echo "::error::exclude.txt entry '$line' is not owner/name" >&2; exit 2; }
    EXCLUDED+="$line "
  done < "$EXCLUDE_FILE"
fi
is_excluded() { [[ "$EXCLUDED" == *" $1 "* ]]; }

# Prints the workflow files a flavored target receives, overrides marked `*`.
flavor_files() {
  local repo="$1" flavor="$2" src base out=" "
  for src in "$FLAVOR_DIR/$flavor/"* "$OVERRIDE_DIR/$repo/"*; do
    [[ -f "$src" ]] || continue
    base="$(basename "$src")"
    [[ -f "$OVERRIDE_DIR/$repo/$base" ]] && base="$base*"
    [[ "$out" == *" $base "* ]] || out+="$base "
  done
  out="${out# }"
  printf '%s' "${out% }"
}

# "repo<TAB>result" per target; a file, since targets run in subshells.
record() { printf '%s\t%s\n' "$1" "$2" >> "$RESULTS_FILE"; }

distribute_to_repo() {
  local repo="$1"
  local org="${repo%%/*}"

  echo "::group::Processing $repo"

  local tmp
  tmp=$(mktemp -d)
  trap 'rm -rf "$tmp"' RETURN

  gh repo clone "$repo" "$tmp" -- --depth=1 --quiet

  pushd "$tmp" > /dev/null

  # The commit this distribution is based on. Captured before anything is
  # modified, and reused as both the branch base and the `expectedHeadOid`
  # optimistic-concurrency guard on the commit mutation.
  local base_sha
  base_sha=$(git rev-parse HEAD)

  local -a fields list omits=()
  local flavor opt src base
  read -r -a fields <<< "$(flavor_entry "$repo")"
  flavor="${fields[0]:-}"
  for opt in "${fields[@]:1}"; do
    IFS=, read -r -a list <<< "${opt#omit=}"
    omits+=("${list[@]}")
  done

  # Common files are created or updated in every target, regardless of what it
  # builds: approval, enqueue, labelling, title lint. The one exception is an
  # `omit=` in flavors.txt, which also deletes a copy left by an earlier run.
  mkdir -p .github/workflows
  for src in "$ROOT_DIR/workflow_files/common/"*; do
    base="$(basename "$src")"
    if [[ " ${omits[*]-} " == *" $base "* ]]; then
      if [[ -f ".github/workflows/$base" ]]; then
        rm -f ".github/workflows/$base"
        echo "Removed $base, omitted for $repo by flavors.txt"
      fi
      continue
    fi
    cp "$src" ".github/workflows/$base"
  done

  if [[ -n "$flavor" ]]; then
    # A flavor owns its files outright: created when missing, replaced when
    # present, then the repo's overrides on top.
    cp "$FLAVOR_DIR/$flavor/"* .github/workflows/
    if [[ -d "$OVERRIDE_DIR/$repo" ]]; then
      cp "$OVERRIDE_DIR/$repo/"* .github/workflows/
    fi
    echo "Flavor $flavor: $(flavor_files "$repo" "$flavor")"

  # No flavor: the legacy org template, UPDATE-ONLY, and build.yml is
  # additionally SKIP-ON-ARCHETYPE-MISMATCH.
  #
  # The pack holds one build.yml per org naming one build action, and that does
  # not survive the fleet: p6m7g8 spans five archetypes across 30 repos, and
  # pgollucci and luckydoganimalrescue disagree with their own template in 3 of
  # their 4 targets. A straight copy rewrites a correct `p6-cdk-construct-build` to
  # `p6-repo-build` and breaks that repo's CI.
  #
  # Substituting just the `uses:` line back is NOT sufficient and was tried:
  # the preserved action would then be invoked with the TEMPLATE's `with:` block.
  # Those genuinely differ per archetype -- pgollucci and luckydoganimalrescue
  # pass no inputs at all, p6m7g8-dotfiles passes `gh_token` plus
  # `credential_check: enforce` -- so a `p6-repo-build` target under pgollucci would lose
  # its `gh_token`, and a non-p6df target under p6m7g8-dotfiles would gain a
  # `credential_check` input its action may not declare. Preserving the action name
  # while replacing its invocation is worse than not touching the file.
  #
  # So build.yml is only written when the target already agrees with the template
  # about which build action to use. A mismatched target keeps its file verbatim
  # and forgoes template updates; that is the correct trade, because it is
  # currently working.
  #
  # What a mismatched target does forgo is real, and it is NOT nothing: anything
  # that lives in build.yml, including the `push` trigger on gh-readonly-queue/**
  # that lets `build` report on the queue ref. If such a target lacks that
  # trigger, distribution will not add it and the gap persists. Everything in
  # common/ still reaches it, including auto-queue.yml and claude-review.yml.
  #
  # Four cases, and only the last one writes:
  #   no build.yml           -> skip. Never create one; a library or data repo
  #                             may not want a build at all.
  #   0 p6 build refs        -> skip. Fully bespoke (p6-template-uv,
  #                             p6-template-sam-eslint-pnpm-ts-flatfile).
  #   action differs         -> skip. Would reassign the archetype.
  #   action matches         -> write the template.
  elif [[ -d "$ROOT_DIR/workflow_files/$org" ]]; then
    for src in "$ROOT_DIR/workflow_files/$org/"*; do
      [[ -f "$src" ]] || continue
      base="$(basename "$src")"

      if [[ ! -f ".github/workflows/$base" ]]; then
        # ::notice:: rather than a bare echo: this line is the only record that a
        # target was deliberately denied a build workflow, and a bare echo is
        # buried in the collapsed ::group:: for this repo. Include $repo so the
        # message stands alone in the run summary.
        echo "::notice::$repo: skipped $base, target has none and the archetype it wants is unknowable from here"
        continue
      fi

      if [[ "$base" != "build.yml" ]]; then
        cp "$src" ".github/workflows/$base"
        continue
      fi

      local have want
      have=$(build_actions_in ".github/workflows/$base")
      want=$(build_actions_in "$src")

      # `want` is guaranteed to be exactly one line: a template resolving to any
      # other count is rejected at startup. So an empty `have` is unambiguously a
      # bespoke target, and a multi-line `have` can only be the target's doing.
      if [[ -z "$have" ]]; then
        echo "::notice::$repo: kept its own $base verbatim (references no p6 build action; bespoke build)"
        continue
      fi
      if [[ "$have" != "$want" ]]; then
        # Flatten to one line: GitHub takes only the first line of an annotation
        # and dumps the remainder as raw log. Only `have` can be multi-line, from a
        # target with several build steps; `want` is single by startup guarantee.
        echo "::notice::$repo: kept its own $base verbatim (target uses $(printf '%s' "$have" | tr '\n' ' '), template would impose $(printf '%s' "$want" | tr '\n' ' '))"
        continue
      fi

      cp "$src" ".github/workflows/$base"
    done
  else
    echo "::warning::$repo: no flavor in flavors.txt and no org template; common files only"
  fi

  # Remove files that have been retired from the pack. Copying alone can never
  # do this, which is why a retired file would otherwise persist downstream
  # forever. Scoped to .github/workflows/ and to validated bare filenames.
  local retired
  for retired in ${RETIRED[@]+"${RETIRED[@]}"}; do
    if [[ -f ".github/workflows/$retired" ]]; then
      rm -f ".github/workflows/$retired"
      echo "Removed retired managed file: $retired"
    fi
  done

  # Stage BEFORE testing for changes. `git diff` is blind to untracked files, so
  # checking first meant a brand-new template, or any target missing a managed
  # file, reported "No changes" and was skipped unless some already-tracked file
  # happened to differ too.
  git add -A
  if git diff --cached --quiet; then
    echo "No changes for $repo, skipping."
    record "$repo" "unchanged"
    popd > /dev/null
    echo "::endgroup::"
    return
  fi

  # Commit through the API rather than `git commit` + `git push`.
  #
  # Every target repo enforces a `required_signatures` rule, and a commit made
  # by `git commit` on a runner has no key to sign with. Such a commit is
  # accepted by the push but can never be enqueued: the merge queue rejects it
  # with "Commits must have verified signatures". That is the second of the two
  # reasons no distribution PR had ever merged, and it is invisible from the PR
  # page, which shows every required check green.
  #
  # Commits created by `createCommitOnBranch` are signed by GitHub itself, so
  # they verify without provisioning or rotating a signing key on the runner.
  # The tradeoff is that the file set has to be sent explicitly, which is what
  # the diff below computes.
  local name_status additions deletions
  name_status=$(git diff --cached --name-status "$base_sha")

  # Renames arrive as `R100<TAB>old<TAB>new` and must become a delete plus an
  # add; the API has no rename operation.
  additions=$(
    printf '%s\n' "$name_status" | awk -F'\t' '
      $1 ~ /^[AM]/ { print $2 }
      $1 ~ /^R/    { print $3 }
    ' | while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      jq -n --arg path "$p" --arg contents "$(base64 < "$p" | tr -d '\n')" \
        '{path: $path, contents: $contents}'
    done | jq -s '.'
  )
  deletions=$(
    printf '%s\n' "$name_status" | awk -F'\t' '$1 ~ /^[DR]/ { print $2 }' \
      | jq -R 'select(length > 0) | {path: .}' | jq -s '.'
  )

  # Build the commit on a staging branch, then move the real branch to it in a
  # single ref update.
  #
  # The obvious version of this — reset $BRANCH to base, then commit onto it —
  # cannot be used. `createCommitOnBranch` requires an existing branch, so the
  # reset has to happen first, and that momentarily leaves $BRANCH pointing at
  # exactly the PR's base commit. GitHub sees an open PR with an empty diff and
  # closes it, and creating the commit a second later does not reopen it. Going
  # through staging means $BRANCH advances from its old commit straight to the
  # new one and is never equal to base.
  local staging="${BRANCH}-staging"
  if gh api "repos/${repo}/git/ref/heads/${staging}" > /dev/null 2>&1; then
    gh api -X PATCH "repos/${repo}/git/refs/heads/${staging}" \
      -f "sha=$base_sha" -F force=true > /dev/null
  else
    gh api -X POST "repos/${repo}/git/refs" \
      -f "ref=refs/heads/${staging}" -f "sha=$base_sha" > /dev/null
  fi

  # `--signoff` was previously passed to `git commit`; the trailer is now part
  # of the message body sent to the API.
  local commit_body commit_oid
  commit_body="Signed-off-by: github-actions <github-actions@github.com>"

  jq -n \
    --arg repo "$repo" \
    --arg branch "$staging" \
    --arg oid "$base_sha" \
    --arg headline "$COMMIT_MSG" \
    --arg body "$commit_body" \
    --argjson additions "$additions" \
    --argjson deletions "$deletions" \
    '{
      query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
      variables: {
        input: {
          branch: { repositoryNameWithOwner: $repo, branchName: $branch },
          expectedHeadOid: $oid,
          message: { headline: $headline, body: $body },
          fileChanges: { additions: $additions, deletions: $deletions }
        }
      }
    }' > "$tmp/commit-payload.json"

  commit_oid=$(gh api graphql --input "$tmp/commit-payload.json" \
    --jq '.data.createCommitOnBranch.commit.oid')
  if [[ -z "$commit_oid" ]]; then
    echo "::error::createCommitOnBranch returned no commit for $repo" >&2
    gh api -X DELETE "repos/${repo}/git/refs/heads/${staging}" > /dev/null 2>&1 || true
    return 1
  fi

  # Move the real branch onto the finished commit, then drop staging. Any open
  # PR follows the ref and stays open, because it never saw an empty diff.
  if gh api "repos/${repo}/git/ref/heads/${BRANCH}" > /dev/null 2>&1; then
    gh api -X PATCH "repos/${repo}/git/refs/heads/${BRANCH}" \
      -f "sha=$commit_oid" -F force=true > /dev/null
  else
    gh api -X POST "repos/${repo}/git/refs" \
      -f "ref=refs/heads/${BRANCH}" -f "sha=$commit_oid" > /dev/null
  fi
  gh api -X DELETE "repos/${repo}/git/refs/heads/${staging}" > /dev/null 2>&1 || true

  echo "Created signed commit $commit_oid on $BRANCH"

  # Create PR; fall back to fetching existing PR number if branch already has one
  local pr_number
  gh pr create \
    --title "$PR_TITLE" \
    --body "$PR_BODY" \
    --base main \
    --head "$BRANCH" \
    --repo "$repo" \
    --reviewer "$BOT" > /dev/null 2>&1 || true

  pr_number=$(gh pr view "$BRANCH" --repo "$repo" --json number -q '.number' 2>/dev/null) || true

  if [[ -n "$pr_number" ]]; then
    # Re-label with automation token (workaround: github.token can't add labels in some contexts)
    gh api -X DELETE "repos/${repo}/issues/${pr_number}/labels/auto-approve" 2>/dev/null || true
    gh api -X DELETE "repos/${repo}/issues/${pr_number}/labels/auto-merge"   2>/dev/null || true
    gh api "repos/${repo}/issues/${pr_number}/labels" \
      -f "labels[]=auto-approve" \
      -f "labels[]=auto-merge"
    record "$repo" "PR #$pr_number"
  else
    echo "::warning::$repo: committed $commit_oid to $BRANCH but found no PR for it"
    record "$repo" "committed, no PR"
  fi

  popd > /dev/null
  echo "::endgroup::"
}

# One target must not sink the run. Previously a single failure — a 403 pushing
# to an archived or unreachable repo, say — aborted the whole loop under
# `set -euo pipefail`, silently leaving every later repo undistributed. Now each
# target runs in a subshell that keeps errexit internally, so an intermediate
# failure still stops THAT repo before it can commit or push a bad state, while
# the run continues and reports every failure at the end.
process_repo() {
  local repo="$1" rc=0
  set +e
  ( set -e; distribute_to_repo "$repo" )
  rc=$?
  set -e
  if (( rc != 0 )); then
    echo "::warning::$repo failed (exit $rc); continuing with remaining targets"
    FAILED+=("$repo")
    record "$repo" "FAILED (exit $rc)"
  fi
}

# Read the non-blank, non-comment lines of a repos list file into TARGETS,
# dropping exclude.txt entries into SKIPPED.
read_list() {
  local repo
  while IFS= read -r repo; do
    [[ -z "$repo" || "$repo" == \#* ]] && continue
    if is_excluded "$repo"; then SKIPPED+=("$repo"); continue; fi
    TARGETS+=("$repo")
  done < "$1"
}

# Resolve the targets into TARGETS before any repo is touched. The repos/*.txt
# lists are the allowlist: REPOS may only pick entries that appear in them.
select_targets() {
  TARGETS=() SKIPPED=()
  local org repos_file repo listed
  if [[ -n "${REPOS:-}" ]]; then
    # Override: exactly these repos, in the order given. ORGS is ignored.
    listed=()
    for repos_file in "$ROOT_DIR/repos/"*.txt; do
      [[ -f "$repos_file" ]] || continue
      while IFS= read -r repo; do
        [[ -z "$repo" || "$repo" == \#* ]] && continue
        listed+=("$repo")
      done < "$repos_file"
    done
    for repo in $REPOS; do
      if [[ ! "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
        echo "::error::REPOS entry '$repo' is not exactly owner/name" >&2
        exit 2
      fi
      if [[ " ${listed[*]-} " != *" $repo "* ]]; then
        echo "::error::REPOS entry '$repo' is not listed in any repos/*.txt" >&2
        exit 2
      fi
      if is_excluded "$repo"; then
        echo "::error::REPOS entry '$repo' is listed in exclude.txt" >&2
        exit 2
      fi
      TARGETS+=("$repo")
    done
  elif [[ -n "${ORGS:-}" ]]; then
    # Override: specific orgs only
    for org in $ORGS; do
      repos_file="$ROOT_DIR/repos/$org.txt"
      [[ -f "$repos_file" ]] || { echo "Warning: $repos_file not found, skipping."; continue; }
      read_list "$repos_file"
    done
  else
    # Default: all repos/*.txt
    for repos_file in "$ROOT_DIR/repos/"*.txt; do
      read_list "$repos_file"
    done
  fi
}

# Resolves every target without touching any. "legacy" means no flavor but an
# org template; "no flavor" means common files only, and fails the dry run.
dry_run() {
  local repo flavor legacy=() none=() counts=""
  local -a fields
  for repo in ${TARGETS[@]+"${TARGETS[@]}"}; do
    read -r -a fields <<< "$(flavor_entry "$repo")"
    flavor="${fields[0]:-}"
    if [[ -n "$flavor" ]]; then
      printf '%-64s %-10s %s %s\n' "$repo" "$flavor" "$(flavor_files "$repo" "$flavor")" "${fields[*]:1}"
      counts+="$flavor"$'\n'
    elif [[ -d "$ROOT_DIR/workflow_files/${repo%%/*}" ]]; then
      printf '%-64s %s\n' "$repo" "legacy org template"
      legacy+=("$repo")
    else
      printf '%-64s %s\n' "$repo" "NO FLAVOR"
      none+=("$repo")
    fi
  done
  echo "== dry run: ${#TARGETS[@]} target(s)"
  printf '%s' "$counts" | sort | uniq -c | awk '{ printf "flavor %-10s %4d\n", $2, $1 }'
  echo "legacy org template: ${#legacy[@]}"
  if (( ${#legacy[@]} > 0 )); then
    printf '%s\n' "${legacy[@]%%/*}" | sort | uniq -c | awk '{ printf "  %-24s %4d\n", $2, $1 }'
  fi
  echo "excluded: ${#SKIPPED[@]} ${SKIPPED[*]-}"
  echo "no flavor: ${#none[@]} ${none[*]-}"
  (( ${#none[@]} == 0 ))
}

select_targets

if [[ "${LIST_ONLY:-}" == "true" ]]; then
  printf '%s\n' ${TARGETS[@]+"${TARGETS[@]}"}
  exit 0
fi

if [[ "${DRY_RUN:-}" == "true" ]]; then
  dry_run
  exit $?
fi

RESULTS_FILE="$(mktemp)"
for repo in ${TARGETS[@]+"${TARGETS[@]}"}; do
  process_repo "$repo"
done

# One line per target in the job summary, so failures need no log digging.
{
  echo "### Distribute: ${#TARGETS[@]} target(s), ${#FAILED[@]} failed, ${#SKIPPED[@]} excluded"
  echo
  echo "| Repo | Result |"
  echo "| --- | --- |"
  awk -F'\t' '{ printf "| %s | %s |\n", $1, $2 }' "$RESULTS_FILE"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
rm -f "$RESULTS_FILE"

if (( ${#FAILED[@]} > 0 )); then
  echo "::error::${#FAILED[@]} target(s) failed: ${FAILED[*]}"
  exit 1
fi
echo "All targets processed successfully."
