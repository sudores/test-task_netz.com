# 0008 — Terraform runs only in CI

**Status:** accepted · **Date:** 2026-11-27

## Context

Humans are removed from the path that changes infrastructure. Not discouraged from it — removed.

The question is not how people should run Terraform conveniently, it is who is able to change
production at all. A standing human credential that can apply to the production account is the
largest single piece of blast radius in a platform this size: it is long-lived, it sits on a laptop,
it survives the person leaving the room, and when it is used there is no diff, no review and no
record beyond CloudTrail.

## Decision

Terraform runs **only** in `.github/workflows/terraform.yml`: plan on pull request, apply on merge
behind GitHub environment protection.

This is enforced, not merely intended: the exec role's trust policy pins `sub` to
`repo:<org>/<repo>:environment:<env>`, `job_workflow_ref` to the exact workflow file at the default
branch, and optionally `job_workflow_sha` to that file's exact bytes
([`modules/cicd-identity`](../../tf/modules/cicd-identity)). A laptop cannot assume the role at all,
whatever credentials it has.

The operational guards live in the workflow, where they cannot be skipped:

- always `init -reconfigure -lockfile=readonly -backend-config=envs/<env>/main.hcl`
- a clean checkout per job, so no `.terraform/` backend cache can leak between environments
- `-migrate-state` and `-force-copy` appear nowhere in the repository
- an assertion that the resolved caller account matches the environment the backend file names,
  before `plan` runs, so a cross-wired job fails loudly rather than on an S3 403

## Consequences

Good:

- No standing human credential can change infrastructure. The audit question "who applied this"
  always has a commit as the answer.
- The approval gate is an IAM boundary, not a UI setting: a job that does not declare
  `environment: main` receives a token whose `sub` does not match.

Costs:

- **No local `plan` for humans**, which is a real loss when debugging. The pull-request plan is the
  substitute, and it is posted by the workflow.
- **Break-glass needs to be designed, not improvised.** A role assumable by a human under MFA, whose
  use alerts, is the right shape; it is not built yet and is listed as a gap in the README. Until it
  exists, a broken pipeline means fixing the pipeline — which is the correct default, and still
  needs a documented way out before this platform carries real traffic.
- Pinning `job_workflow_sha` creates a two-phase rotation: the workflow change must merge, then IAM
  must be updated by a role that is itself pinned. That is why it defaults to `null`, with the
  reasoning in the variable's own description.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Atlantis / Spacelift / Terraform Cloud | solves the same problem well, and adds a system to run, patch and trust for a two-account platform that already has GitHub Actions |
| Humans may apply staging, CI applies production | the interesting mistakes happen in the environment where nobody is careful, and two paths means two sets of guards |
