# 0001 — One stack, environment derived from credentials

**Status:** accepted · **Date:** 2026-11-27

## Context

A stack is reproducible only to the extent that it is a **finite machine**: a fixed set of inputs,
every one of them determined and versioned, and nothing that can differ between the run that was
reviewed and the run that was applied. Everything else in this repository is held to that standard —
no root variables, no `.tfvars`, provider versions pinned, module sources pinned by commit.

The environment is the awkward input, because it is the one thing that *must* differ between two
otherwise identical runs. So the question is not whether to parameterise it, but which channel it
can arrive through without stopping the machine from being finite.

Two facts constrain the answer. The platform runs in two AWS accounts, and the brief suggests
`envs/{staging,prod}` as two root modules:

1. **Backend configuration accepts no interpolation.** No variables, no locals, no module outputs,
   and there is no `terraform.backend.*` reference to read it back. So a root module cannot be
   parameterised by environment, and the environment cannot be *read* from where state lives.
2. **Duplicated roots are an unversioned input.** Two copies of a stack stay similar for exactly as
   long as review discipline holds. The difference between them is real, affects what gets built,
   and is recorded nowhere — which is the definition of the input this design is trying not to
   have.

## Decision

One root stack in `tf/`, re-initialised against a different backend file per environment:

```bash
terraform -chdir=tf init -reconfigure -lockfile=readonly -backend-config=envs/main/main.hcl
```

The environment is **derived, not passed**. The authenticated account is looked up in a map in
`tf/main.tf`:

```hcl
accounts = { "200000000002" = "prod", "300000000003" = "staging" }
env      = local.accounts[data.aws_caller_identity.current.account_id]
```

Every other channel — a variable, a workspace name, a marker file, a CI environment variable — is an
*assertion about* the environment that can be wrong. The account you authenticated to **is** the
environment. An account not in the map fails the lookup, so the run stops before anything is read.

There are no root variables and no `.tfvars` anywhere. Per-environment values are two-entry maps at
the call site that needs them.

Two interlocks bind state location to that identity, because they are still separate channels:

- **The account itself.** State lives in the account it describes
  ([0004](0004-state-in-each-account.md)), so staging credentials cannot reach production's bucket:
  different account, no grant, nothing to misconfigure. Cross-wiring a backend file with the wrong
  credentials fails at `init` on AccessDenied, before a single resource is read. The binding is a
  property of where the bucket lives rather than a trust policy somebody has to keep correct.
- **State remembers its environment.** `terraform_data.env_lock` in `modules/guardrails` keys on the
  derived environment with `prevent_destroy`, so state written as one environment and planned as
  another is a hard error rather than a very bad apply.

## Consequences

Good:

- Staging mirrors production **by construction** — one code path, and the only differences that
  exist are the ones written as maps in `tf/main.tf`. The whole delta is readable in one screen.
- No input can differ between what was reviewed and what was applied.
- Wrong-account applies are impossible rather than unlikely.

Costs, accepted knowingly:

- **One state per environment holds everything** — network, cluster, registry, edge. A Cloudflare
  tweak plans the whole environment, and apply permissions cannot be scoped per layer.
- **`.terraform/` caches the last backend**, so every environment switch needs `-reconfigure`, and
  `-migrate-state`/`-force-copy` would copy one environment's state onto another's key. Neither flag
  appears in this repository, and CI starts from a clean checkout.
- **No offline plan artifacts.** Reviewed down from a stronger claim, because the stronger one was
  wrong: a plan against AWS needs credentials regardless of how the environment is chosen, so
  "needs real credentials" is not a cost this decision introduces. What it *does* remove is the
  dummy-credential plan. A configuration whose data sources are all local can be planned offline
  with a fake key and a local backend; deriving identity from `aws_caller_identity` makes an STS
  call on every plan, so there is no such mode here and no module can be excepted from it either
  (`modules/assets` derives its bucket name the same way). `fmt` and `validate` are the ceiling
  without an account.
- **A from-scratch apply is two-phase**, because the Helm provider's host and CA come from the
  cluster module's outputs, which are unknown before the cluster exists. Written up in full, with
  the sequence and the blocker that stops phase two on a private endpoint, in
  [`tf/README.md`](../../tf/README.md).

## Alternatives considered

| Option | Why not |
| --- | --- |
| Root module per environment (the brief's shape) | duplicates the stack and makes parity a review task; the backend literals it is supposed to solve still have to be written per directory anyway |
| `terraform.workspace` | selection lives in CLI-local state, which is the classic wrong-environment apply; one backend means one bucket, so no per-account state isolation; the diff no longer says which environment changed, so CI cannot gate on a path |
| Terragrunt | the mainstream answer to exactly this, and it adds a second binary and DSL to a supply chain we are otherwise pinning by hash — to save about 25 lines per root |
| Thin per-env roots calling one stack module | still N roots to keep in step, and the backend literals remain |

## Revisit when

A third environment or a second region appears, or when the two-phase apply starts hurting — that is
the signal to split cluster from add-ons into separate states, and the seam is already where
`modules/gitops` begins.
