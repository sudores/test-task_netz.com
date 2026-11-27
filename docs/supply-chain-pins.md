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
| `hashicorp/aws` | `= 5.100.0` | exact; 6.x renames `data.aws_region.name` to `.region` among other breaks |
| `cloudflare/cloudflare` | `= 5.29.0` | exact; v5 is a generated rewrite of v4 — `cloudflare_record` became `cloudflare_dns_record`, ruleset rules became a list-nested attribute, zone settings became one resource per setting. v4 examples do not work |
| `hashicorp/helm` | `= 2.17.0` | the last 2.x, deliberately. 3.x reworked provider configuration and release values; that migration should be tested against a throwaway cluster rather than ride along with everything else |

Modules declare compatible **ranges** (`>= 5.80.0, < 6.0.0`), the root pins **exactly**. A module
that pins exactly cannot be composed; a root that does not pin exactly is not reproducible.

### Gap: the lock file does not exist yet

`.terraform.lock.hcl` is the actual hash pin — `h1:`/`zh:` digests per platform — and it can only be
produced by running Terraform, which has not happened in this environment. Until then the version
constraints above are the only pin, and they trust the registry to keep a published version
immutable.

Closing it is one command, as audit tier **T2**:

```bash
terraform -chdir=tf init -backend=false
terraform -chdir=tf providers lock -platform=linux_amd64 -platform=darwin_arm64
```

The multi-platform form matters: a lock file generated on one platform fails on CI's.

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

Add-on charts referenced by `charts/platform/values.yaml` are not pinned yet — they land with the
GitOps manifests. See *Still open* below.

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

## Still open

Not yet written, so not yet pinned. Listed here so the gap is visible rather than discovered:

- **GitHub Actions** — every `uses:` must be a 40-character commit SHA with the version in a trailing
  comment. No tags, no majors.
- **Container base images** — `FROM` by `@sha256:` digest, for both build and runtime stages.
- **Add-on charts** — Gatekeeper, Ratify, External Secrets, Argo Rollouts, trivy-operator,
  VictoriaMetrics: chart version plus OCI digest where the registry provides one.
- **CI tooling** — Trivy, cosign and the Terraform runner image, by digest.

## Verifying the pins

```bash
# every action pinned to a SHA (expect no output once workflows exist)
grep -rn 'uses:' .github/workflows/ | grep -vE '@[0-9a-f]{40}'

# every module source pinned to a SHA
grep -rn 'source *= *"git::' tf/ | grep -vE '\?ref=[0-9a-f]{40}'

# every image pinned to a digest
grep -rnE '^(FROM|  *image:)' app/ gitops/ | grep -v '@sha256:'
```
