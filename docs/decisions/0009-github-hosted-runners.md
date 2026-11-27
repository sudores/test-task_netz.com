# 0009 — GitHub-hosted runners, deliberately, and no self-hosted ones

**Status:** accepted · **Date:** 2026-11-27

## Context

CI is usually the weakest part of a platform's security, and it is weakest in a specific way: it is
the one system that is *designed* to execute code it has not reviewed, holds credentials for
everything it deploys to, and is maintained by whoever is least busy. Every major supply-chain
incident of the last few years went through it.

So the question is not "how do we harden CI" but "where do we put the thing that runs untrusted code
with credentials". There are two answers, and the self-hosted one is the default assumption for a
platform that cares about security — which is exactly why it is worth writing down that it was
rejected.

A self-hosted runner is attractive for the usual reasons: it can reach private subnets, it is
cheaper at volume, and the hardware is yours. Those are the same sentence as its risks:

- **It lives inside the blast radius.** A runner in the VPC that can reach the EKS API, RDS and the
  metadata endpoint turns "a malicious dependency ran during a build" into "an attacker is inside
  the production network". A GitHub-hosted runner has no network path to either account; everything
  it can reach, it reaches over the public internet through an identity that is pinned to it.
- **It is persistent, and persistence is the whole prize.** Self-hosted runners accumulate: a
  `~/.docker/config.json`, a cached assumed-role session, a layer cache, a `.terraform` directory
  with provider binaries, a `GITHUB_TOKEN` in a log. The *next* job inherits all of it. GitHub's
  runners are a fresh VM per job, destroyed afterwards, so cross-job contamination is not something
  to defend against — it is structurally absent.
- **It is ours to patch.** A self-hosted fleet is a second production estate: kernel updates, runner
  agent updates, Docker daemon, the base image. Unpatched CI is the standard way in.
- **Ephemeral mode is the fix and it is easy to get wrong.** Ephemeral runners in a disposable
  sandbox do close most of this. They are also a build-and-operate project, and this platform has
  two accounts and one service.

Nothing in this repository needs a private network path from CI. That is not luck: it is a
consequence of the other decisions. Terraform talks to public AWS APIs
([0008](0008-terraform-runs-only-in-ci.md)), deployment is ArgoCD *pulling* from Git rather than CI
pushing to a cluster ([0007](0007-two-helm-releases-then-gitops.md)), and the health gate probes the
public hostname. There is no step that would benefit from being inside the VPC.

## Decision

Every job runs on a **GitHub-hosted `ubuntu-24.04` runner**. No self-hosted runners, no runner
groups, no larger runners, and no `runs-on` label that points at infrastructure we operate.

The label is pinned to a version rather than `ubuntu-latest`, for the same reason everything else
here is pinned: `ubuntu-latest` moves, and when it moves it changes the toolchain under a pipeline
whose output is signed.

What makes this safe rather than merely convenient — because "trust GitHub" is not an argument — is
that the runner is never the thing being trusted:

- **It holds no credentials.** Every cloud session is an OIDC exchange, minted per job, expiring
  with it, and the role's trust policy pins `aud`, `sub` (repository + environment) and
  `job_workflow_ref` to an exact file. A token lifted off a runner is useless from anywhere else.
- **The jobs that execute untrusted code hold nothing at all.** `validate.yml` runs pull-request
  code and is read-only throughout: no `id-token`, no write access, no registry. The jobs with
  credentials (`deploy.yml`) only ever run code from `main`.
- **Each job holds the least it can.** AWS credentials and repository write access are never in the
  same job — publish has one, promote has the other, and the health gate has neither.
- **The artifact is verified downstream of the runner.** The image is signed with cosign keyless and
  verified at admission by Gatekeeper and Ratify, and the commit ArgoCD syncs is signature-verified
  against a key database in the cluster. A compromised runner would have to defeat controls that do
  not run on it.

## Consequences

Good:

- The system that executes unreviewed code is not in the network it deploys to.
- No runner fleet to patch, scale or forget about. The CI attack surface we own is the workflow
  files and the actions they pin.
- Compromise of a job is bounded by what that job's OIDC role allows, which is written down in
  `tf/modules/cicd-identity` and reviewable.

Costs, accepted knowingly:

- **No private network access from CI, ever.** Anything CI must reach has to be reachable publicly
  and authenticated properly. That is a constraint on future work, not just a property of today: a
  smoke test against a private endpoint, a database migration run from a pipeline, or a `kubectl`
  step would all need a different answer. The honest shape of that answer is a short-lived job in
  the account (CodeBuild, or a Step Function) triggered by CI and holding its own role — not a
  runner in the VPC.
- **GitHub is in the trust boundary** for the integrity of the build, and the controls above reduce
  that to "GitHub could sign something we did not ask for", which is also true of the OIDC issuer,
  the API that hosts the code and the registry of actions. It is one trust anchor rather than two.
- **Egress cannot be restricted.** A malicious dependency in a build can exfiltrate whatever is in
  that job. The mitigation is the same as above — the build job holds nothing worth exfiltrating —
  plus a service whose dependency graph is deliberately empty.
- Minutes are billed, and a large matrix on a busy repository is not free.

## Alternatives considered

| Option | Why not |
| --- | --- |
| Self-hosted runners in the platform account | puts arbitrary code execution inside the blast radius, and makes CI a second estate to patch, for benefits this pipeline does not need |
| Ephemeral self-hosted runners (ARC, or a per-job sandbox account) | the genuinely good answer at scale, and the correct thing to revisit when CI needs private network access. A project in itself, for two accounts and one service |
| Larger GitHub-hosted runners | performance, not security; revisit if build time becomes the constraint |
| A mix: GitHub-hosted for pull requests, self-hosted for deploys | two runner platforms to secure instead of one, and the deploy path — the one with credentials — would be the one on the weaker platform |

## Revisit when

CI needs to reach something private, or build minutes become a real cost. The first is the one that
matters: the answer is a job in the account triggered by CI, not a runner in the VPC.
