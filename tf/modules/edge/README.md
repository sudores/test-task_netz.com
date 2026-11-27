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
fallback origin, and everything else still applies.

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

## What is deliberately not here

- **The OWASP Core Ruleset.** Its id is not hardcoded, because the id should be
  read from the account's own ruleset listing, and because deploying the CRS at
  default paranoia in front of a JSON checkout API blocks legitimate requests.
  It belongs behind a tuning pass with real traffic, not behind a default.
- **Per-merchant rate limits.** The rule here keys on client IP, which is right
  for scripted abuse and wrong for a merchant behind one corporate NAT. Keying
  per merchant (custom hostname or a header) needs traffic data to choose
  thresholds that do not break a legitimate burst.
