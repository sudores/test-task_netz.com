# `modules/gitops`

The two Helm releases Terraform owns — `argo-cd`, and the platform chart once —
and nothing else. Why only two, and why the handover is one-way, is
[0007](../../../docs/decisions/0007-two-helm-releases-then-gitops.md).

## The chart that is not content-addressed

Every other third-party dependency in this repository is pinned to bytes:
actions by commit SHA, base images by digest, public Terraform modules by
`?ref=<sha>`, the service image by digest in the GitOps overlay
(`docs/supply-chain-pins.md`). The `argo-cd` chart is pinned by **version**,
pulled over HTTPS from the publisher's chart repository. That is the weakest pin
in the platform attached to the component with the most authority — ArgoCD can
deploy anything to this cluster — so it is worth being exact about what the pin
covers.

What the current state actually guarantees: the chart repository served
`index.yaml` over TLS, and the entry for `10.20.0` resolved to a tarball whose
URL that index chose. If the publisher's bucket is compromised, or a published
version is replaced in place, the pin does not notice. Helm does not verify a
chart's contents against anything unless provenance is configured, and the
`hashicorp/helm` 2.x provider has no digest attribute to pin a chart tarball
with, so there is no "chart by digest" to write here — it is not a value that
was left out.

What is in place: an exact `x.y.z` version with a validation that refuses a
range, a repository that is an input so a mirror can be substituted without
touching this module, `verify`/`keyring` wired through
`argocd_chart_signature`, and a refusal to accept `verify = true` without a
keyring — because verifying against whatever keyring the runner happens to have
makes the result a property of the machine.

Three ways to close it properly, in increasing order of what they cost:

1. **Mirror into this platform's own OCI registry and pin the digest there.**
   `helm pull` once, `helm push` to ECR, then install from
   `oci://<account>.dkr.ecr.<region>.amazonaws.com/...`. The artifact becomes
   content-addressed, it is in an account this platform controls, and the same
   Ratify/cosign machinery that covers service images can cover it. This is the
   recommendation; it needs a network fetch, which is why it is not done here.
2. **Vendor the chart into this repository** the way `charts/platform` is
   vendored, so the chart is pinned by the repository's own commit and reviewed
   as a diff. Honest and simple; it also makes every upgrade a large diff and
   makes this repository the chart's maintainer.
3. **Helm provenance.** Set `argocd_chart_signature` once the publisher's
   `.prov` files and signing key are established. Cheapest if it is available —
   and whether this publisher publishes `.prov` files at all was **not verified
   from this environment**, which is exactly why the flag defaults to off rather
   than to a check that fails every install.

Until one of those happens, this is a disclosed gap, not a closed one.

## Commit-signature verification: the two halves and their order

The boundary has two halves, with different owners, and that is the whole
problem:

| Half | Lives in | Owned by |
| --- | --- | --- |
| The key database (`argocd-gpg-keys-cm`) | `configs.gpg.keys` in this module | Terraform |
| The requirement (`AppProject.signatureKeys`) | `charts/platform` | ArgoCD, from the first reconcile |

Enabling the requirement before the key exists is not a recoverable mistake
through the normal channel. An AppProject that requires a key the server does
not have refuses to sync **every** Application in the project, and the root
Application that manages the project is in the project. So the repair cannot
arrive by pull request, and the obvious thing to do at that point — delete
`signatureKeys` from the live object — removes the boundary permanently and
leaves no diff for anyone to notice.

`require_signed_revisions` exists so that the half this module owns refuses to
apply in that state rather than producing it. It does not turn enforcement on;
it makes the two halves disagreeing a plan-time failure.

### Bootstrap order

1. **Apply with the boundary off, deliberately.** `require_signed_revisions =
   false`, `gpg_public_keys = {}`, and `project.signatureKeys` **empty** in
   `charts/platform/values.yaml`. ArgoCD installs, the platform chart installs,
   the root Application syncs, the cluster comes up.
2. **Load the key, by apply.** Commit the armoured public key as a file (it is
   public; it belongs in review) and pass it at the call site together with
   `require_signed_revisions = true`:

   ```hcl
   require_signed_revisions = true
   gpg_public_keys          = { "<16-hex key id>" = file("${path.root}/keys/<key id>.asc") }
   ```

   After this apply the server can verify signatures and nothing yet requires
   them. This step is safe to do at any time and cannot break a sync.
3. **Turn the requirement on, by pull request.** Add the same key id to
   `project.signatureKeys` in `charts/platform/values.yaml`. ArgoCD applies the
   AppProject and starts refusing unsigned revisions — and the pull request that
   does it must itself be signed by that key, or the first thing enforcement
   rejects is the commit that introduced it.

Two properties of ArgoCD's check that decide which key to load: it applies only
when `targetRevision` is a branch or a tag, not a commit SHA; and the signature
it checks is the one on the commit at the tracked revision. The pipeline's own
commits to this repository are created through the GitHub API, so they are
signed by GitHub's web-flow key and there is no bot private key to manage —
which is why the key id in `charts/platform/values.yaml` is GitHub's. That id is
a `PLACEHOLDER` here: it was not verified against the published key in this
environment, and verifying it means fetching `https://github.com/web-flow.gpg`,
which is a network fetch this work did not make.

### If it is already bricked

The recovery that keeps the boundary is **step 2**: the key database is in the
Terraform-owned `argo-cd` release, so `terraform apply` can load the key into a
cluster whose Applications are all refusing to sync. ArgoCD picks it up and the
next reconcile succeeds. Nothing has to be deleted, and nothing silently stops
being enforced.

Only if that is impossible — no credentials, no pipeline — does the break-glass
form apply, and it should be recorded as an incident rather than a fix:

```bash
kubectl -n argocd patch appproject <project> --type=json \
  -p '[{"op": "remove", "path": "/spec/signatureKeys"}]'
```

That edit is drift against Git that ArgoCD will not self-heal, because the
object it would heal from is the one it cannot sync.
