# Supply-chain pins

Every third-party dependency in the Terraform layer, what it is pinned to, and how that pin was
resolved. The rule is simple: a version that can move is a version that will, so nothing floats
unless there is a reason written down here.

Resolved on **2026-11-27**.

## Toolchain

| What | Pin | Where |
| --- | --- | --- |
| Terraform | `= 1.11.4` | `tf/versions.tf`, `.terraform-version` |

Exact, not a range. Terraform itself is a build input: a minor version difference changes plan
output, and in 1.11 it also changed what the S3 backend accepts.

## Providers

| Provider | Pin | Notes |
| --- | --- | --- |
| `hashicorp/aws` | `= 6.74.0` | exact. Was `= 5.100.0`, which **could not initialise**: the pinned public modules require `>= 6.28` (vpc v6.9.0) and `>= 6.59` (eks v21.30.2), so the two halves of the pin set contradicted each other and no version satisfied both. Moved the provider rather than the modules, because `modules/network` and `modules/cluster` are written against v6/v21 input names that do not exist in the 5.x line. The note this row used to carry — that 6.x *renames* `data.aws_region.name` — was also wrong: read out of 6.74.0's own schema, `name` is still a string, merely **deprecated** alongside the `region` attribute that supersedes it |
| `cloudflare/cloudflare` | `= 5.29.0` | exact; v5 is a generated rewrite of v4 — `cloudflare_record` became `cloudflare_dns_record`, ruleset rules became a list-nested attribute, zone settings became one resource per setting. v4 examples do not work |
| `hashicorp/helm` | `= 2.17.0` | the last 2.x, deliberately. 3.x reworked provider configuration and release values; that migration should be tested against a throwaway cluster rather than ride along with everything else |

Modules declare compatible **ranges** (`>= 5.80.0, < 6.0.0`), the root pins **exactly**. A module
that pins exactly cannot be composed; a root that does not pin exactly is not reproducible.

### Closed: the lock files exist

`.terraform.lock.hcl` is the actual hash pin — `h1:`/`zh:` digests per platform — and it can only be
produced by running Terraform. That has now happened, for **both** roots, with the two commands this
section used to prescribe:

```bash
terraform -chdir=tf           providers lock -platform=linux_amd64 -platform=darwin_arm64
terraform -chdir=tf/s3_state  providers lock -platform=linux_amd64 -platform=darwin_arm64
```

The multi-platform form matters: a lock file generated on one platform fails on CI's. Each provider
carries two `h1:` hashes, one per platform, plus the registry's `zh:` set. `validate.yml` fails if
either file goes missing, and `terraform.yml` runs `init -lockfile=readonly`, which is what actually
refuses a provider whose hashes do not match.

`tf/.terraform.lock.hcl` holds seven providers, and the split is the interesting part:

| Provider | Version | How it got here |
| --- | --- | --- |
| `hashicorp/aws` | 6.74.0 | declared |
| `cloudflare/cloudflare` | 5.29.0 | declared |
| `hashicorp/helm` | 2.17.0 | declared |
| `hashicorp/tls` | 4.4.2 | transitive, via the EKS module |
| `hashicorp/time` | 0.14.2 | transitive, via the EKS module |
| `hashicorp/cloudinit` | 2.4.1 | transitive, via the EKS module's user data |
| `hashicorp/null` | 3.3.2 | transitive, via the EKS module |

`tf/s3_state/.terraform.lock.hcl` holds `hashicorp/aws` 6.74.0 alone.

**The four transitive providers are what this actually bought.** They were never pinned anywhere in
this repository — only floored by an upstream `>=` — so until the lock files existed they were the
loosest dependency in the entire Terraform layer, looser than any action, image or chart. A document
that pinned three providers by hand while four arrived unpinned through a module was describing a
control it did not have.

## Public Terraform modules

Pinned by **commit SHA**, not by registry version. A registry version pin trusts the registry to keep
that version immutable; a commit pin does not have to trust anything.

| Module | Version | Commit |
| --- | --- | --- |
| `terraform-aws-modules/terraform-aws-vpc` | v6.9.0 | `de96717ffa9ef9315ea14687055c0d53f85db5c6` |
| `terraform-aws-modules/terraform-aws-eks` | v21.30.2 | `25c846a384bc66d16cc801d2f851431deb38de5d` |

Resolved read-only, and reproducible:

```bash
git ls-remote --tags https://github.com/terraform-aws-modules/terraform-aws-vpc.git refs/tags/v6.9.0
git ls-remote --tags https://github.com/terraform-aws-modules/terraform-aws-eks.git refs/tags/v21.30.2
```

Both modules' input names were read from the pinned tag rather than from documentation, because v6
and v21 are both majors: `az_count`/`intra_subnets` on one, `kubernetes_version`/`compute_config`/
`addons` on the other.

## Charts

| Chart | Pin | Notes |
| --- | --- | --- |
| `argo-cd` (argoproj) | `10.20.0` | exact, in `modules/gitops`. The one component that cannot self-manage, since it manages everything else |

Every other chart is an ArgoCD Application, pinned in `charts/platform/values.yaml`. On a chart
source, `targetRevision` *is* the chart version, so these are the pins:

| Chart | Version | Repository |
| --- | --- | --- |
| `gatekeeper` | `3.23.1` | `https://open-policy-agent.github.io/gatekeeper/charts` |
| `ratify` | `1.4.9` | `ghcr.io/ratify-project/ratify-chart` (OCI) |
| `external-secrets` | `2.15.0` | `https://charts.external-secrets.io` |
| `argo-rollouts` | `2.43.12` | `https://argoproj.github.io/argo-helm` |
| `trivy-operator` | `0.38.1` | `https://aquasecurity.github.io/helm-charts` |
| `victoria-metrics-k8s-stack` | `0.99.1` | `https://victoriametrics.github.io/helm-charts` |
| `opentelemetry-collector` | `0.183.2` | `https://open-telemetry.github.io/opentelemetry-helm-charts` |

Resolved from each repository's own `index.yaml`, which is authoritative for chart versions in a way
a GitHub release tag is not — several of these projects version the chart independently of the
application:

```bash
curl -s https://charts.external-secrets.io/index.yaml \
  | yq '.entries.external-secrets[].version' | head
```

Pre-release versions were excluded, and the latest stable taken. Each is also listed in the
AppProject's `sourceRepos`, so an Application pointing at an unlisted repository fails to sync —
adding a chart means adding its publisher deliberately.

**One exception, and it is a real one.** The `ratify` chart version could not be verified against a
chart index: it is published only to an OCI registry, and anonymous tag listing on
`ghcr.io/ratify-project/ratify-chart` was refused. `1.4.9` is the project's latest GitHub **release**
tag, and this project publishes chart and application under the same version — which is an inference,
not a verification. Confirm with `helm show chart oci://ghcr.io/ratify-project/ratify-chart/ratify
--version 1.4.9` before the first install.

## Platform versions

| What | Pin | Why this one |
| --- | --- | --- |
| Kubernetes | `1.35` | standard support until 2027-03-27. 1.34 leaves standard support on 2026-12-02, which would put a new cluster onto extended support — and its higher control-plane rate — within days of being built |

## Deliberate exceptions

Each of these floats, with a reason.

**EKS add-on versions (`most_recent = true`).** Add-on versions are gated per Kubernetes version by
AWS, so a static pin breaks on a cluster upgrade and a correct pin needs an
`aws eks describe-addon-versions` lookup per version. The honest trade: these are AWS-published
artifacts in an AWS-operated control plane, and the alternative is a lookup step whose output is
itself unpinned. Revisit if an add-on upgrade ever causes an incident.

**GitHub OIDC thumbprints as literals.** `modules/cicd-identity` hardcodes GitHub's two well-known
intermediate fingerprints rather than fetching them with `data.tls_certificate`. Fetching means the
trust anchor is whatever the network returned during the last plan — the opposite of a pin. AWS has
validated this specific provider against its own trust store since 2023 and ignores the list, but
the argument is still required.

**Cloudflare WAF ruleset ids.** The Cloudflare Managed Ruleset id
(`efb7b8c949ac4650a09736fc376e9aee`) is documented by Cloudflare and is the default. The OWASP Core
Ruleset id is **not** pinned: it could not be verified against Cloudflare's own documentation, and an
unverified id in an `execute` action is exactly the sort of thing that silently does nothing. It
should be read from the account's own ruleset listing — and it needs a paranoia and scoring pass
before it sits in front of a JSON checkout API anyway.

**Placeholders, not pins.** Account ids, the Cloudflare zone and account ids, the GitHub org/repo and
the merchant hostname are `PLACEHOLDER` values. They are listed in the README's Mock &
Non-Execution Register.

## GitHub Actions

Every `uses:` is a 40-character commit SHA with the version in a trailing comment. No tags, no
major-version aliases: a tag is a pointer the publisher can move, and an action runs with the
permissions of the job that calls it.

| Action | Version | Commit |
| --- | --- | --- |
| `actions/checkout` | v7.0.1 | `3d3c42e5aac5ba805825da76410c181273ba90b1` |
| `actions/setup-go` | v7.1.0 | `d8cbb8045d7f43706b9177cceb36c1f91a6644d5` |
| `actions/upload-artifact` | v7.0.2 | `cf430e030ddbb5b0abf93d22962f4752f3646cd9` |
| `actions/download-artifact` | v8.0.2 | `9000827ccba6bdab643e8b6fd33ac0654aef8333` |
| `aws-actions/configure-aws-credentials` | v6.3.1 | `45666896f5d8e0f10ae255413f3a4cdd03bdc8f5` |
| `docker/setup-buildx-action` | v4.4.1 | `f87e5991a6d7451dcb8d9637bfbc97413f497069` |
| `aquasecurity/trivy-action` | v0.36.0 | `ed142fd0673e97e23eac54620cfb913e5ce36c25` |
| `sigstore/cosign-installer` | v4.1.4 | `881c63bd87e38389154debd8331404ce7ca8a3ab` |
| `hashicorp/setup-terraform` | v4.0.1 | `dfe3c3f87815947d99a8997f908cb6525fc44e9e` |
| `github/codeql-action` (init, analyze) | codeql-bundle-v2.27.6 | `38112626f97ac1fd7acf3df7ebca51f4677c1b38` |
| `golangci/golangci-lint-action` | v9.3.0 | `ba0d7d2ec06a0ea1cb5fa41b2e4a3ab91d21278a` |
| `zaproxy/action-baseline` | v0.15.0 | `de8ad967d3548d44ef623df22cf95c3b0baf8b25` |

Resolved read-only, and reproducible:

```bash
gh api repos/actions/checkout/git/ref/tags/v7.0.1 --jq '.object.sha'
```

Three of these publish **annotated** tags — `aquasecurity/trivy-action`,
`golangci/golangci-lint-action` and `zaproxy/action-baseline` — so `refs/tags/<v>` names a tag
object, not a commit. Pinning the tag object's SHA pins something `uses:` cannot resolve, which is a
confusing failure, so the dereferenced commit is what the table holds. `git ls-remote` shows both
and is the least surprising way to get it right:

```bash
git ls-remote --tags https://github.com/aquasecurity/trivy-action.git | grep v0.36.0
# a9c7b0f...  refs/tags/v0.36.0        <- the annotated tag object
# ed142fd...  refs/tags/v0.36.0^{}     <- the commit, which is what gets pinned
```

Actions are also kept to the smallest set that does the job. `crane` is installed from its release
archive against a published checksum rather than through a third-party setup action: one fewer
third party with access to a job that holds a cloud session, and the thing trusted is a hash.

## Container images

| Image | Tag shown | Digest |
| --- | --- | --- |
| Dockerfile frontend | `docker/dockerfile:1.20` | `sha256:26147acbda4f14c5add9946e2fd2ed543fc402884fd75146bd342a7f6271dc1d` |
| builder | `golang:1.26-alpine` | `sha256:ecb67f987aa1a57794c91d19ade7ae0209f2f0f5496aaef9e6ae85ddf92d02ab` |
| runtime | `gcr.io/distroless/static-debian12:nonroot` | `sha256:afa5c872c891853ca7fcf1f12c3edb23f7eeef36189728842dd51042ff57f7ab` |

The tag column is for humans; the digest selects the bytes. Resolved read-only against the registry
API, which is also how a renewal is done:

```bash
# Docker Hub needs an anonymous token first
token=$(curl -s "https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/golang:pull" | jq -r .token)
curl -sI -H "Authorization: Bearer $token" \
  -H 'Accept: application/vnd.oci.image.index.v1+json' \
  https://registry-1.docker.io/v2/library/golang/manifests/1.26-alpine | grep -i docker-content-digest
```

The service image itself is never referenced by tag anywhere that matters: the GitOps overlay pins
`@sha256:`, and the pipeline asserts the digest it pushed is the digest it built.

## CI tooling

| Tool | Pin | How it is verified |
| --- | --- | --- |
| `crane` (google/go-containerregistry) | v0.22.1 | release archive checked against `sha256:0ab7a1d6932a213aed964ce97666c3077fe691c8606413674a8b3e0b9ec4cda0`, published in that release's `checksums.txt` |
| Trivy | via `trivy-action` v0.36.0 | the action pins the Trivy version it installs |
| cosign | via `cosign-installer` v4.1.4 | the installer verifies its own download |
| golangci-lint | v2.15.0, named in `validate.yml` | the action verifies the checksum of the release it downloads |
| CodeQL | bundle v2.27.6 | pinned by the action's commit, which pins the bundle |
| ZAP | the image the baseline action ships | pinned by the action's commit |

## Still open

Not yet written, so not yet pinned. Listed here so the gap is visible rather than discovered:

- **Add-on chart digests.** The charts are pinned by version, which trusts each repository to keep a
  published version immutable — the same trust the Terraform registry gets, and the same reason
  `.terraform.lock.hcl` matters. ArgoCD has no chart-digest equivalent to a Terraform lock file; the
  closest real control is to mirror the charts into our own OCI registry and pin digests there.
- **Add-on container images.** Each chart references its own images by tag, not digest, so the
  digest-only admission constraint is scoped to the `checkout` namespace. The reasoning and the
  compensating controls are in `policy/README.md` — this is the largest remaining supply-chain gap.
- **The Terraform runner image** in `terraform.yml`, by digest.
- **`.terraform.lock.hcl`**, as above: the one pin that cannot be written by hand.

## Verifying the pins

```bash
# every action pinned to a SHA (expect no output). Anchored, so it does not
# match the copy of this pattern inside validate.yml's own pin check.
grep -rnE '^[[:space:]]*-?[[:space:]]*uses:' .github/ | grep -vE '@[0-9a-f]{40}|uses: \./'

# every module source pinned to a SHA
grep -rn 'source *= *"git::' tf/ | grep -vE '\?ref=[0-9a-f]{40}'

# every image pinned to a digest
grep -rnE '^(# syntax=|FROM|  *image:)' app/ gitops/ | grep -v '@sha256:'
```
