# Zenith AI — multi-tenant checkout platform (home assessment)

Platform slice for a commerce backend that serves many merchants from one shared cluster, each on
its own custom domain: AWS (EKS Auto Mode) behind Cloudflare, delivered by GitHub Actions + ArgoCD.

This README is filled in as the work lands; the final version carries the **Key Decisions** and the
**Mock & Non-Execution Register**. Until then, see `docs/` for the per-part write-ups.

## Layout

| Path | What lives there |
| --- | --- |
| `tf/` | the single root stack: wiring only, no resources |
| `tf/envs/` | per-environment backend configuration (not root modules — see `tf/envs/README.md`) |
| `tf/modules/` | internal modules; each owns resources behind a narrow typed interface |
| `tf/s3_state/` | one-time bootstrap of the state account, the only Terraform a human runs |
| `charts/platform/` | the one ArgoCD chart (AppProject + Application + ApplicationSet + RBAC) |
| `gitops/` | what ArgoCD syncs: platform add-ons and the checkout service |
| `policy/` | OPA Gatekeeper constraint templates and constraints |
| `app/` | containerised demo service exposing `/healthz` |
| `observability/` | OTel collector, alert rules, dashboard definitions |
| `docs/` | bug write-ups, pipeline debug, decisions, supply-chain pins |
