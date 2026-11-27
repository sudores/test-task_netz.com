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

`ci.yml` contributes no required checks, because it does not run on pull requests at all
(main and tags only). The artifact a pull request would produce is still built and scanned — by
`validate.yml`, through the same composite action — so "it builds and the scan is clean" is enforced
without ever running the deploy workflow on unreviewed code.

### The bypass actor, and the honest gap

`bypass_actors` is **empty in this file**, and that is a decision rather than an omission.

The pipeline needs to commit an image digest to `gitops/apps/checkout/overlays/<env>/` on main
(`deploy.yml` → `scripts/gitops-set-image.sh`). With the ruleset as committed, that commit is
refused, because main requires a reviewed pull request and the pipeline does not open one.

So one of two things has to happen, deliberately:

1. **Add the GitHub Actions app as a bypass actor.** Its integration id is per-installation and is
   not written here because it would be a number nobody could verify in review. Resolve it, then
   add an entry of the form
   `{"actor_id": <id>, "actor_type": "Integration", "bypass_mode": "always"}`.

   The cost, stated plainly: **a bypass is all-or-nothing.** GitHub cannot express "this actor may
   only commit to `gitops/apps/**/overlays/**`" — so the Actions app would also be able to bypass
   `required_signatures` and the review requirement for *any* path. What stands in for the
   restriction we cannot express:

   - the promote job's token can only write, and holds no cloud credentials;
   - `scripts/gitops-set-image.sh` touches exactly one file and refuses anything that is not a
     digest;
   - `commit-signatures.yml` runs on **pushes to main as well as pull requests**, so a commit that
     bypassed the platform's signature rule is still checked — which is the reason that workflow
     exists alongside a rule that looks like it makes it redundant;
   - `/.github/` and `/scripts/` need a security review to change (CODEOWNERS).

   All of that is detective. None of it is preventive. It is written down here rather than
   discovered.

2. **Split the GitOps manifests into their own repository.** Then the pipeline's write access is to
   a repository that contains no workflows, no Terraform and no application code, and the bypass
   stops being a hole because there is nothing else in that repository to reach. This is the right
   answer and the one to take the moment there is a second service; it is listed in the README's
   register as a known gap.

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
