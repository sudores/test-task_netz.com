# Decision records

Short records of the choices a reviewer is most likely to challenge, each with the alternatives that
were considered and the cost that was accepted. Written while deciding, not afterwards.

| # | Decision | One-line reason |
| --- | --- | --- |
| [0001](0001-one-stack-env-from-credentials.md) | One stack, environment derived from credentials | backend config takes no interpolation, and every other channel is an assertion that can be wrong |
| [0002](0002-auto-mode-over-karpenter.md) | EKS Auto Mode instead of self-installed Karpenter | it *is* Karpenter, minus ~200 lines of IAM and an interruption queue we would own |
| [0003](0003-default-tags-via-alias.md) | `default_tags` via an aliased identity provider | the provider↔data cycle is per configuration, not per type — **verified: a real plan graphs 149 resources with no cycle** |
| [0004](0004-state-in-each-account.md) | State in each environment's own account | AWS's shape: it removes a trust hub instead of creating one, and makes the state↔account binding inherent |
| [0005](0005-registry-per-account.md) | A registry per account | digests already guarantee the bytes; a shared registry only adds standing low-to-high trust |
| [0006](0006-interface-wrapper-modules.md) | Root orchestrates, modules own resources | a module earns its boundary by holding an opinion, not by wrapping a resource type |
| [0007](0007-two-helm-releases-then-gitops.md) | Exactly two Helm releases | anything more puts cluster state into Terraform state |
| [0008](0008-terraform-runs-only-in-ci.md) | Terraform runs only in CI | a standing human credential for production is the largest blast radius in the platform |
| [0009](0009-github-hosted-runners.md) | GitHub-hosted runners only | CI is the part of a platform most likely to be compromised, so it runs outside the blast radius rather than inside the VPC |
| [0010](0010-organization-scps-out-of-scope.md) | The Organization and its SCPs are out of scope, and must exist anyway | a boundary may not be managed by the thing it bounds, and an SCP this pipeline could edit is a ceiling it could raise |
| [0011](0011-workload-kustomize-is-interim.md) | The workload ships as a kustomize overlay, and that is interim | nobody chose it over Helm on merit — it fell out of how the pipeline writes a digest, and the target is one chart for everything |
