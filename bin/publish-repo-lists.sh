#!/usr/bin/env bash
set -euo pipefail

# Publishes regenerated repos/*.txt as a signed commit on a branch and a PR.
# Run after generate-repos.sh, from a checkout of this repo's main branch.
#
# The main ruleset requires signed commits and a PR, so a `git commit` +
# `git push` from a runner is rejected. Commits made by `createCommitOnBranch`
# are signed by GitHub, the same approach distribute.sh uses for target repos.
#
# Does nothing when repos/ is unchanged. If the branch already has an open PR
# from an earlier run, that PR is updated in place (the branch is moved to the
# new commit) rather than a second PR being opened.
#
# Environment:
#   GH_TOKEN           - token that can write this repo and its PRs (required)
#   ROOT_DIR           - path to the checkout of this repo (required)
#   GITHUB_REPOSITORY  - owner/name of this repo (required)
#   BRANCH             - branch to publish on (default: github-actions/repo-lists)
#   BASE_BRANCH        - PR base (default: main)
#   COMMIT_MSG         - commit message and PR title (default: chore: regenerate repo lists)
#   DRY_RUN            - "true" prints what would be committed and writes nothing

BRANCH="${BRANCH:-github-actions/repo-lists}"
BASE_BRANCH="${BASE_BRANCH:-main}"
COMMIT_MSG="${COMMIT_MSG:-chore: regenerate repo lists}"
repo="$GITHUB_REPOSITORY"

cd "$ROOT_DIR"

# Stage so untracked (new org) lists count; nothing is committed locally.
git add -- repos/
base_sha=$(git rev-parse HEAD)
name_status=$(git diff --cached --name-status "$base_sha" -- repos/)
if [[ -z "$name_status" ]]; then
  echo "Repo lists unchanged, nothing to publish."
  exit 0
fi
echo "Changed lists:"
printf '%s\n' "$name_status"

if [[ "${DRY_RUN:-}" == "true" ]]; then
  echo "Dry run: would commit the lists above to $BRANCH on $repo and open or update a PR."
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

additions=$(
  printf '%s\n' "$name_status" | awk -F'\t' '$1 ~ /^[AM]/ { print $2 }' \
    | while IFS= read -r p; do
      [[ -n "$p" ]] || continue
      jq -n --arg path "$p" --arg contents "$(base64 < "$p" | tr -d '\n')" \
        '{path: $path, contents: $contents}'
    done | jq -s '.'
)
deletions=$(
  printf '%s\n' "$name_status" | awk -F'\t' '$1 ~ /^D/ { print $2 }' \
    | jq -R 'select(length > 0) | {path: .}' | jq -s '.'
)

# Build on a staging branch, then move the real branch in one ref update, so an
# open PR on $BRANCH never sees an empty diff and is never closed (see
# distribute.sh). The base is this run's checkout commit, which is also the
# expectedHeadOid guard on the mutation.
staging="${BRANCH}-staging"
if gh api "repos/${repo}/git/ref/heads/${staging}" > /dev/null 2>&1; then
  gh api -X PATCH "repos/${repo}/git/refs/heads/${staging}" \
    -f "sha=$base_sha" -F force=true > /dev/null
else
  gh api -X POST "repos/${repo}/git/refs" \
    -f "ref=refs/heads/${staging}" -f "sha=$base_sha" > /dev/null
fi

jq -n \
  --arg repo "$repo" \
  --arg branch "$staging" \
  --arg oid "$base_sha" \
  --arg headline "$COMMIT_MSG" \
  --argjson additions "$additions" \
  --argjson deletions "$deletions" \
  '{
    query: "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { oid } } }",
    variables: {
      input: {
        branch: { repositoryNameWithOwner: $repo, branchName: $branch },
        expectedHeadOid: $oid,
        message: { headline: $headline },
        fileChanges: { additions: $additions, deletions: $deletions }
      }
    }
  }' > "$tmp/commit-payload.json"

commit_oid=$(gh api graphql --input "$tmp/commit-payload.json" \
  --jq '.data.createCommitOnBranch.commit.oid')
if [[ -z "$commit_oid" ]]; then
  echo "::error::createCommitOnBranch returned no commit for $repo" >&2
  gh api -X DELETE "repos/${repo}/git/refs/heads/${staging}" > /dev/null 2>&1 || true
  exit 1
fi

if gh api "repos/${repo}/git/ref/heads/${BRANCH}" > /dev/null 2>&1; then
  gh api -X PATCH "repos/${repo}/git/refs/heads/${BRANCH}" \
    -f "sha=$commit_oid" -F force=true > /dev/null
else
  gh api -X POST "repos/${repo}/git/refs" \
    -f "ref=refs/heads/${BRANCH}" -f "sha=$commit_oid" > /dev/null
fi
gh api -X DELETE "repos/${repo}/git/refs/heads/${staging}" > /dev/null 2>&1 || true
echo "Created signed commit $commit_oid on $BRANCH"

# An open PR from an earlier run follows the branch and is reused; otherwise
# open one.
pr_number=$(gh pr list --repo "$repo" --head "$BRANCH" --state open --json number -q '.[0].number // empty')
if [[ -z "$pr_number" ]]; then
  gh pr create \
    --repo "$repo" \
    --base "$BASE_BRANCH" \
    --head "$BRANCH" \
    --title "$COMMIT_MSG" \
    --body "Regenerated repos/*.txt from the GitHub API by the Generate Repo Lists workflow." > /dev/null
  pr_number=$(gh pr list --repo "$repo" --head "$BRANCH" --state open --json number -q '.[0].number // empty')
fi
if [[ -z "$pr_number" ]]; then
  echo "::error::committed $commit_oid to $BRANCH but found no PR for it" >&2
  exit 1
fi

# Re-label with the automation token so the approve and queue flow picks it up
# (same as distribute.sh).
gh api -X DELETE "repos/${repo}/issues/${pr_number}/labels/auto-approve" 2>/dev/null || true
gh api -X DELETE "repos/${repo}/issues/${pr_number}/labels/auto-merge"   2>/dev/null || true
gh api "repos/${repo}/issues/${pr_number}/labels" \
  -f "labels[]=auto-approve" \
  -f "labels[]=auto-merge" > /dev/null
echo "PR ${repo}#${pr_number} is ready for the approve and queue flow."
{
  echo "### Repo lists"
  echo
  echo "PR ${repo}#${pr_number}, commit ${commit_oid}"
} >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
