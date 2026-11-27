# 0010 — The Organization and its SCPs are out of scope, and must exist anyway

**Status:** accepted
**Date:** 2026-11-27

## Context

This repository provisions two AWS accounts — prod and staging — plus, in each of those accounts, a bootstrap stack
(`tf/s3_state`) holding the Terraform state bucket, the CloudTrail evidence bucket and the
break-glass role — applied by a human, never by the pipeline, which is the point. It assumes those accounts sit inside an AWS
Organization, and it manages none of it: no `aws_organizations_organization`, no
`aws_organizations_organizational_unit`, no `aws_organizations_policy`. `organizations:*` is denied
outright to the role that applies this stack
([`tf/modules/cicd-identity/main.tf`](../../tf/modules/cicd-identity/main.tf),
`DenyAccountAndOrganizationChanges`).

That absence is a decision, not an omission, and the reasoning is the whole point of this record.

## Decision

**Service Control Policies are deliberately not managed by this code, and the platform is not
correct without them.** Both halves matter.

### Why this code cannot manage them

An SCP is a ceiling on what every principal in an account may do — including the principal applying
this stack. So a stack that manages its own SCP has the authority to raise its own ceiling, and a
ceiling you can raise is not a ceiling. Every control in this repository would become advisory:

- The permissions boundary in `cicd-identity` is the strongest preventive control here, and it
  works because the pipeline cannot detach or rewrite it. An SCP that the pipeline could edit sits
  *above* that boundary; editing the SCP is a shorter path than defeating the boundary.
- The `DenyStoppingOrErasingDetection` statements stop the pipeline deleting a trail or stopping
  logging. An SCP is the control that stops it *in the account at all*, independent of which role is used. If
  the pipeline writes the SCP, the deny is decoration.
- The whole design argument in [0008](0008-terraform-runs-only-in-ci.md) is that no human holds
  Terraform access, so CI is the only principal. That makes CI the most privileged identity in the
  account, which is exactly the identity that must not be able to widen the account's own limits.

The general rule, and it is worth stating plainly because it recurs: **a boundary may not be
managed by the thing it bounds.** The same sentence explains why the ArgoCD `AppProject` being
synced by the root Application it constrains is recorded as a residual risk
([`charts/platform/README.md`](../../charts/platform/README.md)), and why the CloudTrail evidence
bucket lives in a stack this pipeline cannot apply. SCPs are that rule applied to the account
itself.

There is also a mechanical reason, which on its own would be enough: SCPs are an Organizations API
in the **management account**, and nothing in this design has credentials there. Adding them would
mean giving this pipeline a role in the management account — the single most consequential
credential in an AWS estate — to configure the limits on itself.

### Where they belong instead

A separate configuration, applied from the management account, by a different principal, with its
own review path and its own state. Changing an SCP should be a deliberate act by someone who cannot
deploy, in the same way that deploying is an act by a principal that cannot change SCPs. That
separation *is* the control.

### What must be in place

Recorded here because "out of scope" must not read as "not needed". At minimum, on the OU holding
the workload accounts:

| Guardrail | Why it cannot live in this repository |
| --- | --- |
| Deny leaving the Organization, and deny disabling/deleting CloudTrail, GuardDuty, Config and Access Analyzer | The account-level denies here are scoped to the roles this stack creates. An escalated principal that creates a *new* role outside the boundary is stopped by an SCP and by nothing in this code. This is the gap [`tf/modules/detection`](../../tf/modules/detection/) names explicitly: an account trail can be reconfigured by the account it watches. |
| Deny `s3:DeleteBucket`, `s3:PutBucketPolicy` and `s3:DeleteObjectVersion` on the evidence and state buckets | The boundary already denies these to the pipeline. An SCP denies them to *everyone*, including a role created five minutes ago by a compromised pipeline, and including the account's own administrator. |
| Deny `iam:DeleteRolePermissionsBoundary` and `iam:CreateUser`/`iam:CreateAccessKey` account-wide | The platform's claim is that there are no long-lived credentials anywhere. Today that is enforced for the roles this stack creates. Account-wide, it needs an SCP. |
| Require a permissions boundary on `iam:CreateRole` | The same condition exists in the boundary, where it binds the pipeline. As an SCP it binds every principal, which is what makes "every role in this account is bounded" a true statement rather than a convention. |
| Restrict to approved regions | Nothing here prevents a principal creating resources in an unmonitored region, where the trail, the detector and the budget do not reach. A region deny is the cheapest control in this table and the one most often missing. |
| Deny disabling EBS default encryption, and deny public S3 access account-wide | Per-resource settings are enforced in code; the account-level defaults are not reachable from here. |

An organisation trail in the management account also replaces the account trail this stack creates,
and is the only version of that control the watched account cannot reconfigure.

## Why an Organization at all

The brief asks for prod and staging. Two accounts and an Organization, rather than one account with
tags or two unrelated accounts, for reasons that compound:

1. **An account is the only hard blast-radius boundary AWS has.** IAM is a deny-by-default
   permission system inside one trust domain; an account is a separate trust domain. A mistake in
   staging — a too-broad policy, a deleted role, an exhausted service quota, a compromised runner —
   cannot reach prod, and no amount of policy care inside a single account buys that.
2. **It makes the parity claim checkable.** The central promise of this pipeline is that staging
   runs the identical image digest as prod. Identical bytes in the same account would share
   registries, roles and secrets, so "it worked in staging" would partly be measuring prod's
   configuration. Separate accounts with one code path
   ([0001](0001-one-stack-env-from-credentials.md)) mean every difference is declared in
   `tf/main.tf`'s locals, and the environment is *derived* from credentials rather than asserted — which is
   only possible because the account id is the environment's identity.
3. **It is what makes SCPs available at all.** SCPs attach to OUs and accounts. Without an
   Organization the guardrails in the table above have no home, and the strongest preventive
   controls in this design are unavailable on any terms.
4. **Quotas, billing and the audit story follow the account.** Per-account service quotas stop
   staging consuming prod's limits; cost allocation needs no tagging discipline to answer "what
   does prod cost"; and CloudTrail, GuardDuty and Config are per-account products whose findings
   are unambiguous when an account means one environment.

Two accounts rather than four (no separate security/log archive beyond the state account, no
shared-services account) is a size judgement: at this scale the extra accounts would be
configuration with no occupant. The seam is named in
[0004](0004-state-in-each-account.md) — the state/evidence account is where a log-archive account
would grow from.

## Questions this will be asked, answered here

**"Why is there no `aws_organizations_*` resource if the design depends on an Organization?"**
Because this stack runs with credentials in a workload account, by design, and Organizations is a
management-account API. Modelling it here would require exactly the credential the design exists to
avoid.

**"Then how do you know the SCPs are there?"** We do not, from here, and nothing in this code checks
it. That is the honest answer and it is a real gap, recorded in README's register. A `check` block
asserting an SCP's presence is not possible — a principal cannot read the policies that constrain
it without Organizations read access. The detection layer is the compensating control: if an SCP is
missing and something exploits the gap, the trail and the detector are what notice.

**"Is this not just passing the problem to someone else?"** Yes, deliberately. Separation of duties
is the mechanism, not a side effect. The alternative — one configuration that provisions the
platform and sets the limits on the platform — is a single principal with no ceiling.

**"Why deny `organizations:*` to the pipeline rather than leaving it unspecified?"**
`PowerUserAccess` grants it. Left unspecified, the pipeline could invite accounts, move them between
OUs (changing which SCPs apply), or detach a policy — each a way to raise its own ceiling without
touching an SCP's contents. The deny closes the indirect paths as well as the direct one.

**"The management account is now the single most privileged thing in the estate. Is that better?"**
It is more defensible, because it is small, rarely changed, and has no workload in it. The failure
mode being traded away is "the thing that deploys daily can remove its own limits", which is
exercised on every deploy. Rarely-used privilege with a review path beats constantly-used privilege
with none.

**"What if there is only one account, as in a take-home?"** Then the guardrails in the table are
unavailable and the platform runs with account-level controls only — the permissions boundary, the
deny statements and the detection layer. That is the state this repository is actually in, and it is
why each of those is written to fail closed rather than to rely on a ceiling above it.

## Consequences

- The platform as committed is **incomplete by design**: it is correct for the layer it owns and
  depends on a layer it deliberately does not own. README's register says so in those words.
- `tf/modules/detection` creates an account trail and documents that an organisation trail is the
  control it cannot build. If an Organization arrives, that resource should be replaced rather than
  supplemented — two trails bill twice for the same events.
- Nothing in CI can verify the Organization layer. Reviewing this platform means reviewing two
  configurations, and this record exists so the second one is not discovered by its absence.
