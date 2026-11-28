# Part 3 — the failing staging pipeline

Three error blocks, two root causes, one consequence masquerading as a third failure.

```
1  Run docker build -t $ECR_REGISTRY/$ECR_REPO:$IMAGE_TAG .
   ERROR: failed to solve: failed to read dockerfile:
   open Dockerfile: no such file or directory

2  Run trivy image --exit-code 1 --severity HIGH,CRITICAL \
     $ECR_REGISTRY/$ECR_REPO:$IMAGE_TAG
   FATAL image not found in local store

3  Run aws ecr get-login-password --region $AWS_REGION | \
     docker login --username AWS --password-stdin $ECR_REGISTRY
   Error: The security token included in the request is expired.
```

## The two causes

### A — the credentials had expired (block 3)

`The security token included in the request is expired` is STS telling you the session is over. It
is not a permissions problem, not a region problem and not an ECR problem: the call never reached
ECR's authorisation logic.

It happens for one of three reasons, and they are worth separating because they have different
fixes:

- **a long-lived key with a short-lived session** — `aws sts get-session-token` or an assumed-role
  session stored in repository secrets, which expires on a wall clock nobody is watching;
- **a session minted at the start of a long job** — credentials configured in step 1, used in step
  40, after a 60-minute build. The default assumed-role session is one hour;
- **a static access key belonging to a user whose temporary credentials were cached** somewhere in
  the runner image.

All three are the same mistake underneath: the pipeline holds a credential whose lifetime is
unrelated to the work it is doing.

**This is independent of the other two blocks.** It would have failed exactly this way with a
perfect Dockerfile.

### B — the build context had no Dockerfile (block 1)

`open Dockerfile: no such file or directory` is the builder reading the context root and finding no
`Dockerfile` there. The service's Dockerfile lives with the service — `app/Dockerfile` — and the
step ran `docker build .` from the repository root.

Nothing about the credentials affects this. A valid token would not make a file appear.

### C — block 2 is a consequence of B, not a cause

`FATAL image not found in local store` says Trivy was asked to scan an image that does not exist
locally. Of course it does not: the build that was supposed to produce it failed one step earlier.

The giveaway is in the message itself. Trivy distinguishes *not found in the local store* (it looked
in the daemon's image store) from a registry error (`MANIFEST_UNKNOWN`, `unauthorized`). It never
reached a registry, so this block carries no information about credentials and no information about
ECR. It is block 1, restated one step later.

There is a second, nastier way to get this identical message even after B is fixed, which is worth
knowing because it looks like the same bug and is not: **with a buildx builder, `docker build` does
not put the result in the local image store unless you ask it to.** The build succeeds, the digest
is reported, and `trivy image <ref>` still says *not found in local store*, because the image is in
the builder's cache and not in the daemon's. The fix there is `--load`, or — better, and what
`ci.yml` does — never involve the local store at all and scan the archive the build produced.

## Which depends on which, and why the order matters

```
A  expired credentials ─────────────────► push fails          (independent)
B  wrong build context ──► no image ──►   C  scan fails        (C depends on B)
```

Fixing them in the wrong order fails in four distinct ways, and the fourth is the dangerous one:

| What you fix | What happens | Why |
| --- | --- | --- |
| A only | still fails at block 1 | the build never had a Dockerfile to read; you fixed the error at the *bottom* of the log and the run gets no further than before |
| B only | builds, scans, then fails at the push | the token is still expired; you have spent the build and published nothing |
| C only — "make Trivy find the image" | nothing to find | there is no image, because B is unfixed. Any workaround here is treating a symptom |
| C "fixed" by scanning the registry instead | **green pipeline, unscanned bytes in production** | `trivy image $ECR_REGISTRY/$ECR_REPO:$IMAGE_TAG` without `--input` pulls from the registry. That needs A fixed to authenticate, and with a mutable tag it scans *whatever is already under that tag* — the previous build. The scan passes, the new image was never examined, and the gate now certifies the wrong artifact |

So: **A and B in either order, and C disappears.** The only forbidden move is "fixing" C, because
every available fix for it either does nothing or converts a loud failure into a silent one.

The last row is the whole reason this part of the assessment exists. A derivative failure is not
just noise — it is an invitation to implement a workaround that defeats the control the step was
there to enforce.

## The corrected section

Two changes to the credentials, three to the build, and one that makes this class of confusion
impossible to repeat.

```yaml
# Before: the pipeline holds a credential.
# After:  the pipeline holds nothing, and mints a session per job.
permissions:
  id-token: write          # required to request the OIDC token
  contents: read

steps:
  - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
    with:
      persist-credentials: false

  # Cause A.
  #
  # The token is minted by GitHub for this job, exchanged for a session scoped
  # to one role, and expires with the job. There is no secret in the repository,
  # nothing to rotate, and -- the point here -- no way for a session to be older
  # than the work it is doing.
  #
  # The role's trust policy additionally pins aud, sub (repo + environment),
  # and job_workflow_ref, so this token is useless to any other workflow.
  - uses: aws-actions/configure-aws-credentials@45666896f5d8e0f10ae255413f3a4cdd03bdc8f5 # v6.3.1
    with:
      role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
      aws-region: ${{ vars.AWS_REGION }}
      role-duration-seconds: 1800
      role-session-name: gha-${{ github.run_id }}-${{ github.run_attempt }}

  # The registry hostname is derived from the identity that was just assumed,
  # not read from a variable. $ECR_REGISTRY in the broken run was a variable
  # that could point at the wrong account entirely and still "work".
  - id: registry
    run: |
      set -euo pipefail
      account="$(aws sts get-caller-identity --query Account --output text)"
      echo "ref=${account}.dkr.ecr.${AWS_REGION}.amazonaws.com/zenith/checkout" >> "$GITHUB_OUTPUT"

  # Cause B, three fixes in one step.
  #
  #   working-directory  the context is the directory that holds the Dockerfile
  #   --file             stated explicitly, so a future move of either one is a
  #                      loud failure rather than a mystery
  #   --output type=oci  the result is a file, so there is no "local store" for
  #                      the next step to miss
  - name: build
    working-directory: app
    run: |
      set -euo pipefail
      docker buildx build \
        --platform linux/amd64 \
        --provenance=false --sbom=false \
        --output "type=oci,dest=${RUNNER_TEMP}/image.tar" \
        --file Dockerfile \
        .

      # Unpacked, because the tar is an intermediate and the *directory* is
      # what both consumers want.
      #
      # An earlier version of this section scanned the tar and said the two
      # consumers wanted different shapes. That was wrong, and wrong in a way
      # worth keeping visible: Trivy cannot read an OCI-format tar at all. Its
      # `docker-archive` reader expects `manifest.json` at the tar root, which
      # an OCI export does not have, and its OCI reader expects a directory
      # containing `index.json`. Pointing it at `image.tar` fails both ways at
      # once -- so the "corrected" step reproduced a scan failure at the exact
      # step it was supposed to fix.
      mkdir -p "${RUNNER_TEMP}/layout"
      tar -xf "${RUNNER_TEMP}/image.tar" -C "${RUNNER_TEMP}/layout"

  # Cause C, structurally removed rather than fixed.
  #
  # Scanning the local layout means this step cannot fail for want of
  # credentials and cannot pass by scanning a stale image: there is no registry
  # involved and no tag to resolve. It can only scan the bytes this run
  # produced.
  - name: scan
    uses: aquasecurity/trivy-action@ed142fd0673e97e23eac54620cfb913e5ce36c25 # v0.36.0
    with:
      scan-type: image
      input: ${{ runner.temp }}/layout
      severity: HIGH,CRITICAL
      exit-code: "1"

  # Only now does anything leave the runner. Scan before publish, always: a
  # pipeline that pushes and then scans has already shipped the thing it was
  # deciding about.
  - name: publish
    env:
      REF: ${{ steps.registry.outputs.ref }}
    run: |
      set -euo pipefail
      aws ecr get-login-password --region "${AWS_REGION}" \
        | crane auth login --username AWS --password-stdin "${REF%%/*}"
      crane push "${RUNNER_TEMP}/layout" "${REF}:sha-${GITHUB_SHA}"
```

The live version of this is [`.github/workflows/ci.yml`](../.github/workflows/ci.yml), with the
credential and registry setup factored into
[`.github/actions/ecr-session`](../.github/actions/ecr-session/action.yml) so that every job which
touches a registry does it identically.

## What the broken run should have made obvious, and did not

Four properties this pipeline now has, each of which turns one of the above into something you
cannot get wrong again:

1. **No credential outlives a job.** OIDC, 30-minute sessions, no repository secrets. The expired
   token class of failure is gone, not mitigated.
2. **The build output is a file.** No local image store, so "the artifact the scanner looked at" and
   "the artifact the build produced" are the same object by construction.
3. **The scan is before the push, and the push is by digest.** The archive is scanned, pushed, and
   then the digest is asserted to be unchanged, so there is no window in which a tag could resolve
   to different bytes than the ones examined.
4. **Tags are immutable in the registry.** The false-pass in the last table row needs a mutable tag
   to be dangerous. `image_tag_mutability = "IMMUTABLE"` in `tf/modules/registry` removes the
   mechanism.

And one piece of hygiene that would have cut the debugging time in half: the run's three failures
were reported as three failures. A build step that cannot find its Dockerfile should fail the job
immediately, so the log ends with the cause rather than burying it above two derivative errors.
`set -euo pipefail` in every `run:` block and no `continue-on-error` is the whole fix.
