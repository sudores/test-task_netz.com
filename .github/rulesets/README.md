# Rulesets

The repository's own protections, as files rather than as settings somebody clicked.

Rulesets are the layer underneath everything else in `.github/`. A workflow can be skipped by a
workflow change, and CODEOWNERS only *requests* a review — the ruleset is what makes them
requirements. Keeping the JSON in the repository means a change to the protections is a reviewable
diff with an author, which a settings page is not.

JSON has no comments, so this file carries the reasoning.

## Applying them

```bash
# create
gh api --method POST "/repos/$OWNER/$REPO/rulesets" --input .github/rulesets/main.json
gh api --method POST "/repos/$OWNER/$REPO/rulesets" --input .github/rulesets/release-tags.json

# list, with ids
gh api "/repos/$OWNER/$REPO/rulesets" --jq '.[] | "\(.id)\t\(.name)\t\(.enforcement)"'

# update in place (the id is not in the file, because it is assigned by GitHub)
gh api --method PUT "/repos/$OWNER/$REPO/rulesets/$ID" --input .github/rulesets/main.json

# what a ruleset actually blocked, which is the only honest way to know it works
gh api "/repos/$OWNER/$REPO/rulesets/rule-suites?rule_suite_result=fail"
```

Applying them is a one-time act by a human with admin on the repository, and it is deliberately not
automated: a pipeline that can rewrite the rules that constrain it is not constrained. The same
reasoning as [0008](../../docs/decisions/0008-terraform-runs-only-in-ci.md), in the other direction.

## `main.json`

| Rule | What it buys |
| --- | --- |
| `deletion`, `non_fast_forward` | main cannot be deleted or force-pushed. Without these, every other rule is advisory: history can simply be replaced |
| `required_linear_history` | merge commits are refused, so `git log main` is the deploy history and a bisect means something |
| `required_signatures` | every commit on main is signed. Enforced at the platform level, *in addition* to the workflow check — see the bypass note below for why both exist |
| `pull_request` | nothing reaches main except through a reviewed pull request |
| `required_status_checks` | and not until every check has passed |

Four details inside `pull_request` that are each there for a reason:

- **`require_code_owner_review`** — this is what makes `.github/CODEOWNERS` load-bearing rather than
  decorative. Without it, the pipeline and the policy directories can be changed by anyone with
  write access.
- **`dismiss_stale_reviews_on_push`** — an approval applies to the commits that were reviewed.
  Without this, "approve, then push" is an unreviewed merge with an approval attached.
- **`require_last_push_approval`** — the author of the most recent push cannot be the person who
  approves it. This is the rule that stops the single most convenient self-merge.
- **`allowed_merge_methods: ["squash"]`** — one commit per pull request, which is what keeps linear
  history readable and makes a revert a single, obvious operation during an incident.

And `strict_required_status_checks_policy: true` requires the branch to be up to date before
merging, so the checks that passed ran against the code that is about to be on main — not against a
version of it from before three other merges.

### The status-check contexts are job names, matched as strings

Each `context` is the display name of a job. They map to:

| Context | Workflow | Job |
| --- | --- | --- |
| `signed by an allowed account` | `commit-signatures.yml` | `verify` |
| `codeowners` | `validate.yml` | `codeowners` |
| `go` | `validate.yml` | `go` |
| `sast (codeql)` | `validate.yml` | `sast` |
| `supply chain` | `validate.yml` | `supply-chain` |
| `terraform and helm` | `validate.yml` | `iac` |
| `image` | `validate.yml` | `image` |
| `dast` | `validate.yml` | `dast` |

This coupling is brittle in a specific, quiet way: **renaming a job silently un-requires its check.**
GitHub does not warn, and the pull request goes green because the required context simply never
reports. Both ends carry a comment saying so. If a check ever appears to have stopped running, this
is the first thing to look at.

The `codeowners` job in `validate.yml` is required, and it was not until recently. It resolves every
owner in `.github/CODEOWNERS` against the API and fails on one it cannot confirm — which used to be
all four of them, because `zenith-ai` was a placeholder organisation and GitHub silently ignores an
entry it cannot resolve. So `require_code_owner_review` above requested review from nobody on
exactly the paths that matter most, and making the job required while it failed for that known
reason would have blocked every pull request. The fix was to stop the file lying rather than to
waive the check: `.github/CODEOWNERS` now names `@sudores`, the account this repository actually
belongs to, the API resolves it, and `{ "context": "codeowners" }` is in `required_status_checks`
above.

What that does **not** buy is two independent reviewers. A single owner cannot satisfy
`required_approving_review_count: 1` on its own pull request — GitHub does not count an author's
review of their own — so on this repository `require_code_owner_review` is honest about *who* it
names and silent about *how many*. `.github/CODEOWNERS` states this at the top and carries the
team-per-path mapping to substitute in. Creating those teams is the change that makes the second
pair of eyes real; it does not change this ruleset.

`terraform.yml` contributes no required check, and the reason is in its own header: the plan needs
credentials, credentials need the GitHub Environment, and production's environment carries required
reviewers — so a required `plan prod` context cannot report until a human approves the run. A gate
that waits on an approval it does not request is a stalled merge, not a gate. `/tf/` is owned in
CODEOWNERS instead. The one-line change that makes it a real gate is a read-only plan role per
account whose environment carries no reviewers, and then adding `plan staging` and `plan prod` here.

`main-push-policy.yml` contributes no required check either, for a reason worth stating because the
mistake is tempting: it runs on `push` to main only, so it would never report on a pull request — and
a required context that cannot report does not gate anything, it blocks every merge forever. Its
failures are visible on main's commit list, which is where the thing it watches for happens.

`ci.yml` contributes no required checks, because it does not run on pull requests at all
(main and tags only). The artifact a pull request would produce is still built and scanned — by
`validate.yml`, through the same composite action — so "it builds and the scan is clean" is enforced
without ever running the deploy workflow on unreviewed code.

### The bypass actor: the decision, and the residual risk

The pipeline commits an image digest to `gitops/apps/checkout/overlays/<env>/` on main
(`deploy.yml` → `scripts/gitops-set-image.sh`, and `rollback.yml` on the way back out). main requires
a reviewed pull request and the pipeline does not open one, so with `bypass_actors` empty **every
deploy and every rollback fails** — the Contents API returns 409 "Changes must be made through a pull
request". That is not a theoretical gap: it is the whole pipeline, and the recovery path with it.

This file now carries the bypass:

```json
{ "actor_id": "PLACEHOLDER", "actor_type": "Integration", "bypass_mode": "always" }
```

`actor_id` is the GitHub Actions app's installation id on this repository, which is per-installation
and therefore cannot be written down here honestly. It is left as the string `PLACEHOLDER`
deliberately, so that applying the ruleset fails with a type error rather than silently installing a
bypass for an integration id nobody checked. Resolve it against the repository and substitute it:

```bash
gh api "/repos/$OWNER/$REPO/installations" \
  --jq '.installations[] | select(.app_slug == "github-actions") | .id'
```

`bypass_mode` is `always` rather than `pull_request`, because the thing being allowed *is* a push
that is not a pull request. There is no narrower mode that does this.

#### What this costs, precisely

**A bypass is all-or-nothing, and a bypass cannot be scoped to a path.** GitHub has no way to express
"this actor may write only under `gitops/apps/**/overlays/**`". So the entry above means: the GitHub
Actions app may push anything, anywhere in this repository, to main — bypassing the review
requirement, the code-owner requirement, the required status checks and `required_signatures` — and
main is what ArgoCD reconciles, with `selfHeal: true`.

Concretely, the residual risk is: **any workflow in this repository that is granted
`contents: write` can write arbitrary content to main and have it deployed, with no review.** Three
jobs have that grant today (`promote` and `confirm` in `deploy.yml`, `revert` in `rollback.yml`), and
adding a fourth is a one-line diff in a workflow file.

#### What stands in for the restriction GitHub cannot express

Each of these is real, and none of them is prevention:

| Control | What it catches | What it misses |
| --- | --- | --- |
| `scripts/lib.sh` → `assert_writable_path` | both committing scripts refuse any path outside `gitops/apps/*/overlays/{staging,prod}/{kustomization.yaml,known-good.json}`, anchored so no argument can walk out with `..` | a workflow with `contents: write` does not have to call those scripts |
| `main-push-policy.yml` | a push to main whose **committer** is the Actions app and whose diff leaves those paths; and any commit on main committed by neither GitHub (a squash merge) nor the pipeline | it runs *after* the push, and ArgoCD may have synced already |
| `commit-signatures.yml` on `push: main` | a commit on main that is unsigned or committed by an account outside `.github/allowed-signers`, including one that bypassed the platform's `required_signatures` rule | same: after the fact |
| CODEOWNERS on `/.github/` and `/scripts/` | the diff that would add a fourth job with `contents: write`, or widen the path allow-list | it names one account, so it catches the diff but cannot demand a reviewer other than its author. It used to catch nothing at all — the teams it named did not exist and GitHub silently ignores an unknown team — and the `codeowners` job in `validate.yml` is now required so that cannot recur silently |
| no AWS credentials in the writing jobs | a compromised write token cannot also touch infrastructure | nothing about what it can write |

The two detective checks are deliberately keyed on the **committer**, not the author: GitHub derives
the author from an email address that `git commit --author` sets to anything, so a check keyed on the
author is a check an attacker can satisfy by typing a flag. That bug was real in this repository and
is fixed in `commit-signatures.yml`.

#### What was rejected, and why

- **A deploy key as the bypass identity instead of the Actions app.** Rulesets accept
  `actor_type: "DeployKey"`, and it would separate "the thing that may push to main" from "every
  workflow's `GITHUB_TOKEN`". It was rejected because a deploy key pushes over Git, and commits made
  over Git are signed by whoever holds the key — not by GitHub. The entire design depends on the
  promotion commit being created through the Contents API so that it carries GitHub's web-flow
  signature, which is what the ArgoCD AppProject's `signatureKeys` check verifies against, with a
  trust root that is not GitHub's ruleset. A deploy key would mean either an unsigned commit ArgoCD
  refuses to sync, or a signing key on a runner — a private key to store, rotate and leak, which is
  the thing this platform does not have anywhere.
- **A dedicated GitHub App for the deploy commit.** This is the next-best option and it is genuinely
  better: its commits are still API commits and therefore still web-flow signed, and the bypass would
  name an identity that only the promote jobs can authenticate as. It was not taken because
  authenticating as an App needs its private key as a secret, and a repository secret is readable by
  any job that declares the environment holding it — so the narrowing is real but smaller than it
  looks, and it buys it at the cost of the one long-lived credential this platform currently does not
  have. Worth revisiting the moment there is a second writer.
- **Pointing ArgoCD at an unprotected branch** (`targetRevision: deploy`) so that main needs no
  bypass at all. It relocates the hole and makes it bigger: a branch with no pull-request rule is
  writable by *every* account with repository write access, not only by the Actions app, and ArgoCD
  would reconcile it with `selfHeal`. The bypass is strictly tighter against humans.
- **Having the pipeline open a pull request and auto-merge it.** `required_approving_review_count: 1`
  with `require_code_owner_review` cannot be satisfied by Actions: GitHub does not let the Actions app
  approve a pull request. Auto-merge would simply never fire.

#### The preventive answer, and when to take it

**Split the GitOps manifests into their own repository.** The pipeline's write access is then to a
repository that contains no workflows, no Terraform and no application code, and the bypass stops
being a hole because there is nothing else in that repository to reach. The path allow-list and
`main-push-policy.yml` both become redundant rather than load-bearing, which is the sign that it is
the right shape.

It is not done here because it is not a change to this repository: it is a second repository, a
second ruleset, ArgoCD's `repoURL` in `charts/platform/values.yaml`, a second `sourceRepos` entry in
the AppProject, and credentials for ArgoCD to read it. That is the first thing to do the moment there
is a second service — or the moment anything other than the two promotion jobs needs
`contents: write`.

## `release-tags.json`

Release tags are immutable. `deletion` and `non_fast_forward` mean a `v*` tag cannot be moved or
removed once pushed, and `required_signatures` means the thing it names was signed.

That matters because of how `ci.yml` treats a tag: a tag does not build anything, it adds a semver
tag to a digest that is already in both registries. If a Git tag could be moved, `v1.4.2` would stop
naming a fixed artifact — and the ECR side already refuses to move an image tag, so the two layers
agree.

Not included, and why: a `creation` rule would restrict *who* may cut a release, and it works by
blocking creation for everyone except bypass actors. That needs a repository-role bypass entry whose
id has to be resolved against the repository, for the same reason as above. Worth adding once the
org and its teams exist; until then the rule would either block everyone or be a number nobody
checked.

## What is not covered here

- **Organisation-level rulesets.** These are repository rulesets. In a real organisation the signed
  commits and the review requirement belong at the org level, where a new repository inherits them
  instead of being created unprotected.
- **Push rulesets** (file-path and file-size restrictions on push) are a separate target and would
  be the right place to refuse, say, a `.tfvars` file or a key by extension.
