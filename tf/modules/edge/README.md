# `modules/edge`

Cloudflare in front of the platform: TLS posture, WAF managed rules, rate
limiting, cache policy, and Cloudflare for SaaS custom hostnames for merchant
domains.

## The origin hostname problem

This module needs the hostname of the load balancer at the origin. Terraform
does not know it: the ALB is created by the Kubernetes ingress, which ArgoCD
reconciles *after* this stack has applied. There is no ordering that makes that
value available during the first apply, so the module does not pretend
otherwise — `origin_hostname = null` skips the origin records and the SaaS
fallback origin -- and, because `enable_saas` depends on that same local, the
merchant custom hostname and its certificate too. What still applies is the zone
settings, the WAF, the rate limit and the cache rules; "everything else" was too
generous, since `cloudflare_dns_record.app` is the public API record and it is
one of the records skipped.

Two ways to close the loop, both legitimate:

1. **Two-phase apply.** The second apply supplies the ALB hostname, read from
   the cluster. Simple, and the plan shows exactly what changes.
2. **external-dns owns the records.** The controller runs in-cluster, watches
   the ingress and maintains `api.<domain>` and the origin record in Cloudflare
   itself. Terraform then owns only zone-level configuration — WAF, settings,
   cache rules, custom hostnames — and never contends with the controller over
   a record.

Option 2 is the one to run in production, because it reconciles on its own when
the ALB is replaced. It needs a Cloudflare API token scoped to DNS edits for
this zone, which is why `cloudflare` is one of the secret containers created by
`modules/secrets`.

## The origin lock

`ssl = "strict"` protects Cloudflare → origin. The hop that was unprotected is
origin → world: the ALB is internet-facing, so Cloudflare is a door with nobody
standing in front of it. One DNS lookup, or a certificate-transparency search
for the names the load balancer serves, and the WAF, the rate limit and HSTS are
all bypassed. The repository's README calls this the largest exposure in the
design; this module now carries the half of the fix that is Cloudflare's.

**Two controls, not two alternatives.**

1. **Authenticated Origin Pull** (`authenticated_origin_pull`, the zone's
   `tls_client_auth` setting). Cloudflare presents a client certificate on every
   connection to the origin. It is **inert until the origin verifies it** — the
   load balancer has to require mutual authentication against Cloudflare's CA,
   which is an ingress annotation and therefore a GitOps change. And the
   zone-level certificate is Cloudflare's shared one, so it proves "arrived via
   Cloudflare", not "arrived via our account". The stronger per-zone form needs
   a certificate and key that do not exist yet, and a half-configured version of
   it would be worse than none.
2. **Cloudflare-IP-only ingress.** `data.cloudflare_ip_ranges` reads the
   published ranges from Cloudflare's API — not a list written from memory,
   which would be wrong the day Cloudflare adds a range — and the `origin_lock`
   output carries them for whatever enforces them at the origin. Two ways to
   enforce, and the second is better:
   - `alb.ingress.kubernetes.io/inbound-cidrs` and `inbound-ipv6-cidrs`
     committed in the ingress overlay. Simple, reviewable, and a snapshot that
     silently ages.
   - A security group Terraform owns, named in
     `alb.ingress.kubernetes.io/security-groups`. The annotation holds a stable
     name, Terraform refreshes the rules from this output on every apply, and
     nothing ages. Note that naming a security group makes the load balancer
     controller stop managing one, so the backend rules to the node security
     group have to be requested explicitly
     (`alb.ingress.kubernetes.io/manage-backend-security-group-rules`).

Either way the enforcement is outside this module, and until it exists the
origin lock is one control (Cloudflare presenting a certificate nobody checks)
out of two.

**The fallback origin's name.** `origin_label` makes the `origin-api.` convention
an input instead of a literal, and it is worth saying plainly that this is not
the control: the record is in public DNS and the certificate for it is in
certificate transparency logs, so the name is discoverable whatever it is.
Changing it raises the cost of the first guess and nothing after it, and it is
not free — the ingress host rules and the ACM certificate must match. The origin
lock is what closes the exposure; the name is not a secret and should not be
treated as one.

**Unverified.** The attribute names on `data.cloudflare_ip_ranges`
(`ipv4_cidrs`, `ipv6_cidrs`) match Cloudflare's `/ips` API response and the v4
provider's data source, but could not be checked against the v5 provider schema
from here — `terraform providers schema` needs a provider download. It is in the
README register as such.

## Operational endpoints, and staging

`/metrics` and `/version` are internet-facing because they share a hostname with
the API, and the rate limit only ever covered the API prefix, so both were
unauthenticated and unlimited. `/metrics` labels its series with the running
image digest and `/version` returns the git revision: together they tell any
caller which build is live, and therefore which published CVEs to read.

`operational_paths` splits them by what can actually be refused:

- **`/metrics` is blocked.** It is scraped in-cluster
  (`gitops/apps/checkout/base/scrape.yaml`), so nothing legitimate reaches it
  from the internet.
- **`/version` is throttled, not blocked.** `scripts/healthgate.sh` probes it
  *through the edge* on every deploy to confirm the new digest is serving —
  deliberately, so the gate exercises a merchant's path. Blocking it would break
  every deploy and harden nothing, so the edge makes enumeration expensive and
  the disclosure itself stays an application concern: `/version` should answer
  "am I running what you expected" rather than "here is what I am running", and
  `/metrics` should not carry the digest as a label at all. Both are reported to
  the application lane rather than worked around here.

`/healthz` and `/readyz` remain reachable and unthrottled, which is a choice and
not an oversight: the same health gate polls `/healthz`, and they disclose
nothing but liveness.

The block rule is **not** gated on `waf_enabled`. Managed rules are a tunable
product an environment can reasonably go without; refusing a path that should
never have been public is a configuration line that costs nothing, and the
environment running production's exact bytes is the last place to leave it off.
The same reasoning is why `rate_limit` can no longer be null — staging passed
`null`, which made the byte-for-byte replica of a checkout API the one copy
without a throttle in front of it.

Which of staging's divergences are legitimate: **one NAT gateway** (saves real
money, risks only an environment whose job is to be rebuilt), **no ECR VPC
endpoints**, **smaller nodes and fewer replicas**, **shorter secret recovery
windows**. Which are not: **no rate limit** (fixed here), **no WAF managed
rules** (the zone is shared with production, so the ruleset is already paid for
— see below), and **no VPC flow logs**, which removes the only record of what
talked to what in the environment most likely to be compromised first. The flow
logs belong to `modules/network`, so they are reported rather than changed here.

### One zone, two stacks — a collision this module cannot fix

Worth reading before applying either environment. `tf/main.tf` passes the *same*
`zone_id` for production and staging, and a `cloudflare_ruleset` of
`kind = "zone"` is the single entrypoint for its phase on that zone. Two states
therefore manage one object per phase: whichever environment applies last owns
the rules, and the other keeps a state entry for rules that are no longer on the
zone. The cache ruleset has always been created unconditionally by both, so this
is not new, but the rate limit now is too, which makes the overlap wider rather
than narrower. The zone settings have the same shape: `ssl`, HSTS and
`tls_client_auth` are zone-wide, so one environment's value is the other's
value.

The fix is a zone per environment (or a stack that owns the zone and one that
does not), and it is a root change. Until then, `authenticated_origin_pull` is
dropped rather than set to `off` when it is false, so at least an environment
that opts out cannot disable it for the environment that opted in.

## The Cloudflare credential this module implies

`provider "cloudflare" {}` in `tf/providers.tf` means an API token in the
environment, and this module is what decides how much authority that token
needs. Since the platform's stated position is that no human holds a credential
that can change production and that there are no long-lived credentials
anywhere, the token deserves to be written down rather than discovered.

**Minimum scope.** Zone-scoped to the single zone this stack manages — never
account-scoped, because account scope includes creating zones and reading every
other zone. The permissions this module's resources actually require (as
Cloudflare's token UI groups them; confirm the exact group names in the
dashboard, they are renamed from time to time):

| Need | For |
| --- | --- |
| Zone → Zone Settings → Edit | `ssl`, `always_use_https`, `min_tls_version`, `tls_1_3`, `security_header`, `tls_client_auth` |
| Zone → DNS → Edit | the two `cloudflare_dns_record`s |
| Zone → Zone WAF → Edit | the managed-rules, rate-limit and custom-rules rulesets |
| Zone → Cache Rules → Edit | the cache-settings ruleset |
| Zone → SSL and Certificates → Edit | Cloudflare for SaaS custom hostnames and the fallback origin |

Nothing needs Zone → Zone → Edit, Account-level anything, or Cloudflare Tunnel.

**Delivery.** The token is read from AWS Secrets Manager by the CI job, which
reaches Secrets Manager through its OIDC-federated role. That is the best
available shape rather than a good one: the long-lived secret still exists, but
it exists in one account where access to it is an IAM decision with a CloudTrail
entry, instead of existing as a GitHub secret that every workflow in the
repository could read.

**Rotation.** Cloudflare tokens can carry an expiry date, and setting one is the
difference between rotation being a calendar reminder and rotation being
enforced: an expired token fails the apply, loudly, in CI. A quarterly expiry
with the rotation performed through the dashboard is the honest answer here —
rotating it from a pipeline needs a token that can create tokens, which is a
strictly more dangerous credential to hold in order to avoid holding a less
dangerous one.

**Is there anything better?** Not today. Cloudflare has no OIDC or STS-style
federation for API tokens, so there is no equivalent of the AWS path where CI
holds nothing at rest. The gap is therefore structural, not an oversight, and
the mitigations that remain are the ones above plus IP restriction — which does
not apply, because GitHub-hosted runners have no stable egress range (the same
reason `modules/cluster` cannot allowlist CI at the Kubernetes API). The only
real reduction left is to narrow what the token can do: `external-dns` owning
the records in-cluster (option 2 above) would leave Terraform a token without
DNS edit at all.

## What is deliberately not here

- **The OWASP Core Ruleset.** Its id is not hardcoded, because the id should be
  read from the account's own ruleset listing, and because deploying the CRS at
  default paranoia in front of a JSON checkout API blocks legitimate requests.
  It belongs behind a tuning pass with real traffic, not behind a default.
- **Per-merchant rate limits.** The rule here keys on client IP, which is right
  for scripted abuse and wrong for a merchant behind one corporate NAT. Keying
  per merchant (custom hostname or a header) needs traffic data to choose
  thresholds that do not break a legitimate burst.
