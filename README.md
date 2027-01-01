# p6-gh-workflow-distribute

Distributes managed workflow files to target repositories across multiple GitHub
orgs, creating PRs with `auto-approve` and `auto-merge` labels.

## Structure

```text
flavors.txt          # owner/repo or owner/* to a flavor, plus omit= options
exclude.txt          # owner/repo never distributed to, never regenerated
workflow_files/
├── common/          # created or updated in every target
├── flavors/<flavor>/  # created or replaced in targets of that flavor
├── overrides/<owner>/<repo>/  # whole-file refinements over the flavor
└── <org>/           # legacy org template, UPDATE-ONLY, targets with no flavor

repos/
└── <org>.txt        # one owner/repo per line

bin/
├── distribute.sh    # clone → copy → signed commit → PR → label
└── generate-repos.sh  # refresh repos/*.txt from GitHub API
```

## Flavors

`flavors.txt` gives each target a flavor, a directory under
`workflow_files/flavors/`; an exact `owner/repo` entry wins over an `owner/*`
default. A flavor owns its files: each is **created when missing** and replaced
when present, then `workflow_files/overrides/<owner>/<repo>/` is copied on top.
`omit=<file>[,<file>]` keeps those `common/` files out of the target and deletes
copies an earlier run left. A target with no entry falls back to the legacy org
template below.

Startup validation exits 2 before any clone on an unknown flavor, a repeated
key, an unknown option, an override for a repo with no flavor, or a flavor or
override `build.yml` without both `merge_group` and the `push` trigger on
`gh-readonly-queue/**`, without which `build` never reports on the queue ref.

`DRY_RUN=true` (input `dry-run`; `dry_run` on the Distribute dispatch) prints
each target's flavor and files, overrides marked `*`, then counts per flavor,
legacy targets per org, excluded repos, and targets with no flavor. It needs no
token, touches no repo, and exits 1 if any target resolves to nothing:
`GH_TOKEN=unused ROOT_DIR=. DRY_RUN=true bin/distribute.sh`.

A failing target is logged and the run continues; the job fails at the end
naming every failed repo, and the job summary has a result line per target.
`exclude.txt` entries are dropped from `orgs` and default runs, rejected in
`repos`, and left out of `repos/*.txt` by `generate-repos.sh`.

| Flavor | build.yml | deploy.yml | upgrade-main.yml |
| --- | --- | --- | --- |
| `minimal` | `p6-repo-build` plus `Lint PR title` | | |
| `p6df` | `p6df-build`, shellcheck off | | |
| `construct` | `p6-cdk-construct-build` in jsii/superchain | | `p6-cdk-construct-upgrade` |
| `cdk-app` | `p6-cdk-build` | `p6-cdk-deploy` | `p6-cdk-upgrade` |
| `next` | `p6-next-build` | `p6-next-deploy` | `p6-next-upgrade` |
| `uv` | `uv run pre-commit`, also on push to main | | `p6-uv-upgrade`, Python 3.14 |
| `rust` | rustup, cargo fmt, clippy, test | | |

`deploy.yml` skips cleanly when the `AWS_ROLE` secret is unset. `test/template-policy.sh`
allows only live `p6m7g8-actions` repos (a pre-rename name fails) and v tag pins in any template `uses:`;
`ludeeus/action-shellcheck@2.0.0` is the documented exception, since upstream publishes no v tags.

## Common versus org-specific (legacy, targets with no flavor)

The two directories have deliberately different creation semantics.

Files in `common/` are **created or updated** unconditionally. Every repo needs
them regardless of what it builds: approval, enqueue, labelling, title lint,
stale, release.

Files in `<org>/` are **update-only**, and `build.yml` is additionally
**skipped on archetype mismatch**.

The pack holds one `build.yml` per org naming one build action. That does not
survive the fleet: `p6m7g8` spans five archetypes across 30 repos, and
`pgollucci` and `luckydoganimalrescue` disagree with their own template in 3 of
their 4 targets. A straight copy rewrites a correct `p6-cdk-construct-build` to
`p6-repo-build` and breaks that repo's CI.

Substituting just the `uses:` line back is **not** sufficient, and was tried and
rejected: the preserved action would then be invoked with the *template's*
`with:` block. Those differ per org — `pgollucci` and `luckydoganimalrescue` pass
no inputs at all, `p6m7g8-dotfiles` passes `gh_token` plus `shellcheck: false` —
so a `p6df-build` target under `pgollucci` would silently lose its `gh_token`.
Preserving the action name while replacing its invocation is worse than not
touching the file.

So `build.yml` is written only when the target already agrees with the template
about which build action to use. A mismatched target keeps its file verbatim and
forgoes template updates, which is the correct trade because it is currently
working.

| Target's `build.yml` | Behavior |
| --- | --- |
| absent | skipped, never created |
| no p6 build action | skipped, bespoke |
| build action differs from template | skipped verbatim |
| build action matches template | template written |

Everything in `common/` still reaches every target regardless of archetype,
including `auto-queue.yml` and `claude-review.yml`. What a mismatched target does
forgo is anything living in `build.yml` itself — see
[Known limitations](#known-limitations).

Six targets have no `build.yml` and will not receive one. Names are qualified
because `p6-ai-agent-skills` exists in two orgs and only the `pgollucci` one lacks
a build:

- `p6m7g8/p6-gh-manager`
- `p6m7g8/p6-sso-scim`
- `p6m7g8/rustenv`
- `p6m7g8-dotfiles/p6huggingface`
- `luckydoganimalrescue/p6-ldar-year-end-collage`
- `pgollucci/p6-ai-agent-skills`

`p6m7g8/p6-ai-agent-skills` does have a `build.yml`, on `p6-build`, so it counts
as a mismatch rather than a missing build. That is why `p6m7g8` shows 3 in the
`none` column, not 4.

**To onboard one of them**, commit a `build.yml` to the target by hand, choosing
the archetype that repo needs. If it matches the org template, distribution
maintains it from the next run onward.

Every skip is reported as a `::notice::` naming the repo and both actions, so it
appears in the run summary rather than only inside the collapsed per-repo log
group.

### Known limitations

**Matching targets still lose structural divergence.** When the build action
matches, the whole file is replaced. A target that shares the action but has an
extra job or extra steps loses them. The two fully bespoke targets are skipped
because they reference no p6 build action at all, but a *partially* diverged one
is not detected.

**Mismatched targets receive no `build.yml` updates at all**, including
merge-queue fixes to that file. Measured today that is 25 of 30 in `p6m7g8`, 3 of
4 in each of `pgollucci` and `luckydoganimalrescue`, and **35 of 35 in
`p6m7g8-actions`** — the largest set, and the one with real consequences, because
that org's template is the one carrying the concurrency and queue-ref handling.
Concretely, if such a target lacks the `push` trigger on `gh-readonly-queue/**`
that lets `build` report on the queue ref, distribution will not add it and the
gap persists. Everything shipped from `common/` still reaches them, including
`auto-queue.yml` and `claude-review.yml`.

**An action name outside `[a-z0-9-]` now aborts the whole run.** The extractor's
character class is also the pack's validator, so an org template naming an action
with an uppercase letter or an underscore no longer degrades to per-target skips —
it exits 2 before any repo is cloned, including for orgs whose templates are fine.
Failing loud on a pack defect is the intent; the blast radius is the whole run.

Some of these mismatches are only pre-rename names (`next-build` versus
`p6-next-build`) rather than genuine archetype differences. Those will start
matching once downstream `uses:` refs are updated to the renamed actions, which
shrinks this set without any change here.

## Orgs

Every org ships a `build.yml`. The action named below is the one a target must
**already** use for the template to be written; nothing is ever rewritten to it.
The mismatch counts are measured, not assumed, and are what a run today would
skip.

| Org | Targets | build action | Would write | Would skip |
| --- | --- | --- | --- | --- |
| `p6m7g8-dotfiles` | 118 | `p6df-build` | 117 | 1 (no `build.yml`) |
| `p6m7g8-actions` | 35 | `p6-repo-build` | 0 | 35, all pre-rename `p6-build` |
| `p6m7g8` | 30 | `p6-repo-build` | 0 | 25 mismatch, 3 none, 2 bespoke |
| `pgollucci` | 4 | `p6-next-build` | 0 | 3 mismatch, 1 none |
| `luckydoganimalrescue` | 4 | `p6-next-build` | 0 | 3 mismatch, 1 none |
| `continue-learning` | 0 | `p6-repo-build` | — | — (target list intentionally empty) |

Measured 2026-07-31 with the same extractor the script uses. Two things this makes
obvious that the previous prose did not:

- **`p6m7g8-actions` would gain nothing from a run today.** All 35 targets still
  say `p6-build` against a template naming `p6-repo-build` — the same archetype
  under its pre-rename name. The rename sweep missed `.github/workflows/` because
  `fd` skips hidden directories, so every one of them reads as a mismatch. Update
  those refs first, or the run delivers no `build.yml` changes to the org whose
  template carries the concurrency and queue-ref handling.
- **`p6m7g8-dotfiles` is the only org where a run does substantial work today**,
  117 of 118.

Pre-rename names currently misreported as mismatches include `p6-build`,
`next-build`, `cdk-build`, and `cdk-construct-build`. Those resolve to matches
once downstream refs are updated; genuine archetype differences (`p6df-build`
under `pgollucci`, for instance) remain.

## Usage

### Distribute (workflow_dispatch only)

```yaml
- uses: p6m7g8-actions/p6-gh-workflow-distribute@main
  with:
    gh_token: ${{ secrets.P6_A_GH_TOKEN }}
```

### Limit to specific orgs

```yaml
- uses: p6m7g8-actions/p6-gh-workflow-distribute@main
  with:
    gh_token: ${{ secrets.P6_A_GH_TOKEN }}
    orgs: "p6m7g8-dotfiles p6m7g8-actions"
```

### Limit to specific repos (batched runs)

`repos` is a space-separated list of `owner/name`. It overrides `orgs`, and the
repos are processed in the order given. Use it to send a large org out in batches
of about 20 so org runners and merge queue checks are not saturated. Every entry
must be listed in some `repos/*.txt`, and anything else exits 2 before any repo
is touched. Set `LIST_ONLY=true` in the environment of `bin/distribute.sh` to
print the resolved targets and exit 0 without touching any repo.

```yaml
- uses: p6m7g8-actions/p6-gh-workflow-distribute@main
  with:
    gh_token: ${{ secrets.P6_A_GH_TOKEN }}
    repos: "p6m7g8-dotfiles/p6common p6m7g8-dotfiles/p6df-core"
```

### Refresh repo lists

```bash
ROOT_DIR=. GH_TOKEN=<token> bin/generate-repos.sh
```

### Run the tests

```bash
./test/pack-validation.sh
./test/target-selection.sh
./test/flavor-engine.sh
./test/template-policy.sh
```

Exercises the startup validation of `workflow_files/<org>/build.yml`. It needs no
token and no network, because the validation runs before any repo is cloned. Also
run by `smoke.yml` on any PR touching `bin/`, `workflow_files/`, or `test/`.

## Commits are signed

Commits are created through the GraphQL `createCommitOnBranch` mutation rather
than `git commit` and `git push`. Every target enforces a `required_signatures`
rule, and a commit made by `git commit` on a runner has no key to sign with, so
the merge queue rejects it with `Commits must have verified signatures`. Commits
made by the mutation are signed by GitHub itself, so no signing key has to be
provisioned on the runner or rotated later.

The commit is built on a `<branch>-staging` ref and the real branch is then moved
onto it in one update. Resetting the PR branch to base first would momentarily
make it equal the PR's base commit; GitHub sees an empty diff, closes the PR, and
creating the commit a second later does not reopen it.

## Retiring a managed file

Add its bare filename to `workflow_files/retired.txt`. Only names listed there
are ever deleted from a target, so a typo in the pack cannot remove a repo's own
bespoke workflows. A name that is both retired and still present in the pack is a
hard startup error.
