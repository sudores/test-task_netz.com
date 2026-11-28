# The Nix development shell

A `flake.nix` that hands a developer the same binaries the CI gates run, so that a check which
passes on a laptop passes in the pipeline for the same reason.

The failure mode it removes is ordinary and expensive: `terraform fmt` reflows HCL differently
between minor versions, `gofmt`'s output is a function of the toolchain that produced it, and a
golangci-lint release adds checks. A developer whose package manager gave them Terraform 1.12 will
reformat a file their editor shows as clean, push it, and watch `terraform fmt -check` fail on a
diff they cannot reproduce. The twenty minutes that follow are spent believing the gate is broken.

**This flake has never been evaluated.** No `nix` command has been run against it, by explicit
constraint — the same one that applies to Terraform, Docker and Go everywhere else in this
repository (README's [Mock & Non-Execution
Register](../README.md#mock--non-execution-register)). It is authored code, reviewed as code.

What that leaves open is narrower than it was. The nixpkgs revision and every release-artifact
checksum are **resolved**, and resolved from sources rather than from a build: the revision was
chosen by reading the Go derivation at that revision, and each checksum comes from the publisher's
own checksum file at the version this repository pins. What remains open is `flake.lock`, which
cannot be written without evaluating, and the internal layout of each archive. Both are below.

## Entering it

```bash
nix develop              # the shell
nix flake check          # does it actually provide the versions CI pins?
nix build .#terraform    # one tool, which is how a placeholder hash gets resolved
```

Flakes need `experimental-features = nix-command flakes` in `nix.conf`. `.envrc` is here for direnv
users and is optional; nothing in the repository depends on it.

## What it provides, and where each version comes from

The versions are **not written in the flake**. `nix/versions.nix` extracts them at evaluation time
from the files CI itself reads. That is the drift guard, and it is described in its own section
below.

| Tool | Version | Read from | How the flake gets it | Exact match |
| --- | --- | --- | --- | --- |
| `terraform` | 1.11.4 | `terraform_version` in `validate.yml`, cross-checked against `.terraform-version` and `tf/versions.tf` | publisher's release zip, `fetchurl` | **assumed** — hash is a placeholder |
| `go` + `gofmt` | 1.26.0 | the `go` line in `app/go.mod`, which is what `setup-go` installs | nixpkgs `go_1_26`, version asserted at eval | **assumed** — asserted, so a mismatch stops evaluation |
| `golangci-lint` | 2.15.0 | the `version:` input to `golangci-lint-action` in `validate.yml` | publisher's release tarball, `fetchurl` | **assumed** — hash is a placeholder |
| `crane` | 0.22.1 | `CRANE_VERSION` and `CRANE_SHA256` in `.github/actions/ecr-session/action.yml` | publisher's release tarball, `fetchurl` | **verified on `x86_64-linux`** — the sha256 is the one CI checks on every run; **placeholder** on `aarch64-darwin` |
| `trivy` | unknown | chosen inside `aquasecurity/trivy-action` at its pinned commit | nixpkgs | **unmatched** — see below |
| `cosign` | unknown | chosen inside `sigstore/cosign-installer` at its pinned commit | nixpkgs | **unmatched** |
| `helm` | unpinned | the `ubuntu-24.04` runner image | nixpkgs | **cannot match** |
| `shellcheck` | unpinned | the runner image | nixpkgs | **cannot match** |
| `python3` + PyYAML | unpinned | the runner image | nixpkgs `python3.withPackages` | **cannot match** |
| `yq-go` | unpinned | the runner image (mikefarah's Go yq) | nixpkgs `yq-go` | **cannot match** |
| `jq`, `gh`, `git`, `curl` | unpinned | the runner image | nixpkgs | **cannot match** |
| `kubectl` | not used by CI | — | nixpkgs | not a gate |
| GNU `coreutils`, `grep`, `sed` | unpinned | the runner image | nixpkgs | **cannot match** |

Each tool's reason for being in the shell is in a comment next to it in `nix/toolchain.nix`, naming
the CI step that needs it. A few of them are worth repeating here.

**`yq-go`, not `yq`.** There are two unrelated programs called `yq`: mikefarah's Go implementation,
whose expression language `scripts/` is written in, and python-yq, a jq wrapper. In nixpkgs the
attribute `yq` is the *wrong one*. This repository has already been bitten
(`scripts/lib.sh:require_yq`): `strenv()` and `del()` go to python-yq's jq, which fails per
expression, and in a pipeline that is a deploy writing nothing and then reporting success. Pinning
the wrong attribute here would put that bug back in the hardest place to notice — a shell that looks
right. `nix flake check` asserts the installed `yq` reports `mikefarah`.

**PyYAML is in the shell because `scripts/check-yaml.py` needs it.** Its docstring says "standard
library only", which is very nearly true: it imports `yaml`, which is PyYAML, which the runner image
ships preinstalled. That is why the gate passes in CI. A bare `python3` locally would exit with the
script's own "PyYAML is required" message on a check that is green in the pipeline.

**GNU userland is deliberate, for macOS.** `scripts/` is written for the runner's GNU tools:
`base64 -w0`, `sha256sum`, `date -u +%s`, `seq`. On macOS, `base64` has no `-w` and `sha256sum` does
not exist, so the scripts fail in ways that look like bugs in the scripts.

**`mkShell`, not `mkShellNoCC`.** `go test -race` needs cgo, so a shell without a C compiler fails
the race detector locally while CI passes it — and the race detector is the check most likely to
catch this service's worst class of bug (the metrics map and the readiness flag are touched by every
request at once).

**`GOTOOLCHAIN=local` is set.** At its default, the Go command *downloads* a different toolchain
when a `go.mod` asks for a newer one than the installed Go. A pinned shell would silently stop being
pinned, over the network, on the first bump of `app/go.mod`. `local` turns that into a plain error
naming the version it wanted, which is the signal to move the nixpkgs revision.

## Why three different mechanisms

A single nixpkgs revision will not simultaneously provide Terraform 1.11.4, Go 1.26.0 and
golangci-lint 2.15.0. Pretending otherwise is the obvious way to write this flake and it fails the
one requirement that matters, so the choice is made per tool on one question: **does a version
difference change the verdict?**

- **Publisher's release artifact** (`fetchurl` + unpack) for `terraform`, `golangci-lint` and
  `crane`. CI pins these exactly and their output *is* the gate. Taking the publisher's binary makes
  the version a property of this repository rather than of whichever nixpkgs revision is pinned, so
  bumping a workflow bumps the shell and nothing else moves. The cost is a hash per tool per
  platform, and no nixpkgs patching — what runs is upstream's bytes, which is also what CI runs.
- **nixpkgs with the version asserted at eval** for `go`. The nixpkgs package is not a repackaged
  tarball: it wires GOROOT, the cgo toolchain and cross-compilation into the rest of the shell, and
  `go test -race` needs that. Dropping in a go.dev tarball would buy an exact version and quietly
  lose the integration. So nixpkgs provides it, and `nix/toolchain.nix` compares its version with
  `app/go.mod` and **throws** if they differ. The shell refuses to open rather than hand over a
  near-miss `gofmt`; the remedy named in the error is to move the nixpkgs revision, or to switch Go
  to the `fetchurl` mechanism.
- **nixpkgs, version not asserted** for everything else. Not laziness: for most of these, CI states
  no version at all. They come from the `ubuntu-24.04` runner image, which GitHub rebuilds
  continuously, so "the version CI runs" is a moving target and **no pin can match it**. Asserting a
  version against a target that moves would be theatre. What the flake does instead is be explicit
  about which tools are in that category and have `nix flake check` print the versions it provides,
  so a disagreement is explainable in one command.

That last bullet is the honest limit of this whole exercise, and it is worth stating plainly: for
`shellcheck`, `helm` and `python3`, **CI is the thing that is unpinned**, not the flake. A newer
`shellcheck --severity=style` can fail a pull request that changed no shell. The fix is in the
workflow, not here.

### Terraform's licence

Terraform moved to the BUSL at 1.6, so nixpkgs marks it unfree and a consumer would need
`allowUnfree` in their own configuration — which a flake cannot set on somebody's behalf and should
not try to. This flake fetches HashiCorp's own release zip, declares `meta.license =
lib.licenses.bsl11` so the licence stays visible, and allows exactly that one package by name:

```nix
config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [ "terraform" ];
```

Narrow on purpose. A blanket `allowUnfree` would also silently permit anything else unfree a future
change pulled in. The BUSL question itself — it forbids offering the software as a competing
service, which internal platform use does not do — is one a legal review should see rather than
discover. OpenTofu is the alternative and is **not** a drop-in for this purpose: CI runs Terraform,
so a shell handing out `tofu fmt` would reintroduce exactly the disagreement this flake removes.

## The drift guard

The value of this shell collapses the first time somebody bumps a version in a workflow and not in
the flake. Two lists kept in sync by hand are one list and one lie, so there is only one list and
the workflows own it.

`nix/versions.nix` reads, at evaluation time:

| Fact | Source of truth |
| --- | --- |
| Terraform | `terraform_version:` in `.github/workflows/validate.yml` — the binary that runs the gate |
| Terraform, cross-check | `.terraform-version` and `required_version` in `tf/versions.tf`; all three must agree or evaluation stops |
| Go | the `go` line in `app/go.mod`, which is what `go-version-file:` makes `setup-go` install |
| golangci-lint | the `version:` input to `golangci-lint-action` |
| crane version **and** sha256 | `CRANE_VERSION` / `CRANE_SHA256` in `.github/actions/ecr-session/action.yml` |

Each extractor fails loudly — a named error saying which file and which pattern — on no match, and
on two files that disagree. That is deliberate and it is the better of the two failure modes: the
alternative is falling back to a stale literal, silently.

What this costs: flake evaluation is coupled to the *text* of files it does not own. Reformat
`validate.yml` enough and the parse breaks. That is a loud, five-minute fix in `nix/versions.nix`,
and it buys the property that no human has to remember this file exists.

What it does **not** cover, and what `nix flake check` is for: a derivation's `version` attribute is
a label this repository wrote, not an observation of the binary inside the tarball.
`checks.<system>.version-parity` runs the binaries and compares their own answers with the
manifest, which is the only statement of parity here that is evidence rather than assertion. It
also asserts
the two things that are not versions but break a gate the same way: that `yq` is mikefarah's, and
that `python3` can `import yaml`.

### The CI job that would close the loop

Not added, because `.github/**` is outside the scope of this change. It is specified in the
hand-off notes accompanying it, ready to paste. Two things to know before pasting: the Nix installer
action has to be pinned to a 40-character commit SHA like every other action here, or
`validate.yml`'s own "every third-party reference is pinned" step will fail the job; and the job
earns its runtime only if it is path-filtered to the files the manifest derives from, because there
is nothing for it to catch when none of them changed.

Until that job exists, the guard is one-directional: the flake cannot drift from CI, but nothing
tells CI when the flake stops evaluating.

## Placeholders a first evaluation has to fill

Nothing here was guessed. A checksum that looks real would be a claim that an artifact had been
verified when it had not, so each one below is either read from a publisher's checksum file (and
says which) or still marked open.

| Item | Where | State |
| --- | --- | --- |
| nixpkgs revision | `flake.nix`, `inputs.nixpkgs.url` | **Resolved**: `2786a2a72088ecf32aea5b3ec52099e6a7cff78f`. Chosen for its Go, not its date — `pkgs/development/compilers/go/1.26.nix` at that revision reads `version = "1.26.11"`, which is what `app/go.mod` declares and what the builder digest in `app/Dockerfile` contains. Read at the revision rather than inferred from a channel name, which is a moving pointer. Re-confirm with `nix eval --raw github:NixOS/nixpkgs/2786a2a72088ecf32aea5b3ec52099e6a7cff78f#go_1_26.version`. |
| `flake.lock` | does not exist | `nix flake lock` creates it; commit it. It records the input's `narHash`, which is what makes two people's shells the same shell. |
| `terraform` checksums | `nix/toolchain.nix`, `terraformArtifact` | **Resolved** for both platforms, from HashiCorp's `terraform_1.11.4_SHA256SUMS`. Kept as hex rather than SRI so the string in the file is the string in the published checksum file and cross-checking is a `grep`. |
| `golangci-lint` checksums | same, `golangciArtifact` | **Resolved** for both platforms, from that release's `golangci-lint-2.15.0-checksums.txt`. |
| `crane` checksums | same, `craneAsset` | **Resolved** for both platforms, from the release's `checksums.txt`. The Linux value is the strongest checksum in this file: it is also in `.github/actions/ecr-session/action.yml` and CI re-verifies it on every run — and the published file matched that pin exactly, which is the evidence the two agree. Nothing re-verifies the darwin value, since CI is `linux/amd64` only. |
| archive layout assumptions | `nix/toolchain.nix`, `sourceRoot` and each `installPhase` | Unverified: the terraform zip is assumed flat, the golangci-lint tarball is assumed to hold one top-level directory, the crane tarball is assumed flat. A wrong assumption fails the unpack or the install loudly — it cannot install the wrong binary silently, which is the property that matters when the claim cannot be checked. |
| dynamic linking assumption | `nix/toolchain.nix`, the comment on terraform's `installPhase` | These are assumed to be statically linked pure-Go binaries, so no `autoPatchelfHook`. If a release ever links against libc the symptom on Linux is `terraform: no such file or directory` on a binary that plainly exists, and the fix is to add the hook. |
| Trivy's version | **resolved: v0.70.0** | Somebody looked. `aquasecurity/setup-trivy` prints it in the workflow run log, and `gh api repos/aquasecurity/trivy-action/contents/action.yaml?ref=ed142fd0673e97e23eac54620cfb913e5ce36c25 --jq '.content' \| base64 -d \| grep -i version` resolves it without running anything. The scans recorded in README's register were run on that exact version, so the shell and the gate are the same scanner. Still unresolved for `cosign` via `sigstore/cosign-installer@881c63bd87e38389154debd8331404ce7ca8a3ab`. |

## What is deliberately not here

- **No Terraform wrapper, no `Makefile`, no `nix run` target that applies anything.** Terraform in
  this design runs in CI only ([0008](decisions/0008-terraform-runs-only-in-ci.md)). A convenience
  that ran it from a laptop would be a second path to production, and the one thing worse than no
  local Terraform is a local Terraform that works. The shell provides binaries; the gates stay in
  `.github/workflows/`, which is the authority.
- **No AWS credentials and nothing that acquires them.** No `aws` CLI either, although `deploy.yml`
  uses it: its two uses are the SSM pause switch and the ECR login, both of which need a session
  this shell has no way to get. A tool whose only purpose is to be unusable is clutter that implies
  a path that does not exist.
- **No `argocd` CLI.** Nothing in this repository invokes it, and `rollback.yml` explains at length
  why `argocd app rollback` is the wrong instinct here: ArgoCD self-heals, so Git is the only
  rollback that sticks.
- **No `conftest` or `opa`.** The Rego in `policy/templates/` is evaluated by Gatekeeper in-cluster;
  no CI job runs either tool, so neither is in the shell. It would be a reasonable thing to add —
  to the pipeline first, then here.
- **No `shfmt`.** No CI job runs it. `.editorconfig` covers indentation and `shellcheck` is the
  gate; adding a formatter to the shell that the gate does not run would create a third opinion.
- **No `docker`.** The daemon is host state, not something a development shell can provide, and the
  image build in CI goes through `docker/setup-buildx-action` on a runner. `crane` covers the
  read-only half (`crane digest`, `crane manifest`) that a laptop can genuinely do.
- **`kubectl` is here but is not a gate.** `kubectl kustomize` over both overlays is one of the
  three local renderers README's register discloses — and the one that found a real defect, the
  Rollout's unrewritten ConfigMap reference. It is in the shell so that disclosure is reproducible
  by a reviewer, not because CI runs it.

## Register rows

These belong in README's Mock & Non-Execution Register; they are reproduced here so this document
is self-contained.

- **The flake was never evaluated.** No `nix develop`, `nix build`, `nix flake check` or `nix flake
  lock` has been run. **`flake.lock` does not exist**, which is the one gap that still matters: the
  nixpkgs input is pinned by an immutable revision, but without the lock file its `narHash` is
  unrecorded, so this is an immutable pointer without a receipt rather than the reproducibility a
  locked flake gives. `nix flake lock` closes it and is the first thing to run.
- **The nixpkgs revision and every artifact checksum are resolved, from sources rather than from a
  build.** The revision (`2786a2a…`) was chosen by reading `pkgs/development/compilers/go/1.26.nix`
  at that revision and confirming `version = "1.26.11"`. Each `sha256` is the hex value in the
  publisher's own checksum file at the pinned version — HashiCorp's `SHA256SUMS`, golangci-lint's
  and go-containerregistry's `checksums.txt`. None was taken from a build, because a hash a build
  printed proves only what was downloaded.
- **Crane's Linux checksum is the one independently corroborated value.** The published
  `checksums.txt` matched the sha256 already pinned in `.github/actions/ecr-session/action.yml`,
  which CI re-verifies on every run. Nothing re-verifies the darwin value: CI is `linux/amd64` only.
- **Terraform, Go and golangci-lint version parity is derived, not executed.** The version
  *numbers* come from CI's own files and the *checksums* from the publishers, so both are right;
  what nobody has run is the evaluation that proves the derivations produce those binaries. The
  parity check (`nix flake check`) exists precisely to answer that, by running each binary and
  comparing its own `--version` output.
- **Archive layout is assumed.** `sourceRoot` and each `installPhase` assume the terraform zip is
  flat, the golangci-lint tarball holds one top-level directory and the crane tarball is flat. A
  wrong assumption fails the unpack or the install loudly; it cannot install the wrong binary
  quietly, which is the property that matters when the claim is unchecked.
- **Go is the one version this flake refuses to approximate, and the coupling runs both ways.**
  nixpkgs carries only the newest patch of a Go minor series, so moving the nixpkgs revision can
  move Go out from under the assertion — at which point the shell refuses to open and names both
  numbers. Resolving it means moving `app/go.mod` and `app/Dockerfile`'s builder digest to the same
  patch in the same commit. That is the honest cost of "the shell runs what CI runs", and it is
  cheaper than meeting it as a gofmt diff on an unrelated pull request.
- **cosign cannot be version-matched from this repository; Trivy now can.** Trivy is **v0.70.0** —
  `aquasecurity/setup-trivy` states it in the run log, so the shell and the gate can be the same
  scanner, and the local scans recorded in README's register were run on that version. The original
  claim stands for `cosign`, whose version is chosen inside `sigstore/cosign-installer` and has not
  been looked up.
- **`helm`, `shellcheck`, `python3`, `jq`, `yq`, `gh`, `git` and `curl` are matched to nothing**:
  CI takes them from the `ubuntu-24.04` runner image, which has no version pin.
