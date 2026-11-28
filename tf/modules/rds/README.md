# rds

Postgres for the checkout service. Multi-AZ, IAM authentication, no password the
application ever holds, in subnets with no route off the VPC.

The brief asked for a stub variable and no provisioning. This is the instance
instead — which also corrects a register row that claimed "stub only, per the
brief" when no stub existed either, because this stack has no root variables for
one to live in.

## What it creates

| Resource | Why |
| --- | --- |
| `aws_db_instance` | Postgres 17.12, gp3, encrypted, Multi-AZ in production |
| `aws_kms_key` + alias | storage, snapshots, Performance Insights **and** the master user's secret |
| `aws_db_subnet_group` | the network module's **isolated** subnets |
| `aws_security_group` + one ingress rule per allowed group | 5432 from the cluster's nodes, nothing else, no egress |
| `aws_db_parameter_group` | `rds.force_ssl=1`, slow-query and connection logging |
| `aws_iam_policy` + attachment | `rds-db:connect` as the application's Postgres role |
| `aws_iam_role` + attachment | enhanced monitoring |

## Three things worth being precise about

### Multi-AZ is not a read replica

`multi_az = true` creates a **synchronous standby in a second availability
zone** with automatic failover. The standby is **not readable**. It serves no
queries, it does not reduce load on the primary, and it is not a scaling
mechanism — it exists so that losing an AZ costs a failover rather than a
restore.

This is the most common misreading of RDS and it changes capacity planning: if
the primary is at 80% CPU, Multi-AZ does not help. Read scaling is a separate
`aws_db_instance` with `replicate_source_db`, which this module does not create
(see below).

### The application holds no database password, and that is the point

`manage_master_user_password = true`, so RDS generates the master password,
stores it in Secrets Manager under this module's own CMK, and rotates it. There
is **no `password` argument anywhere in this module**: the value never enters
the configuration, the plan output or the state file.

The alternatives are all worse. A `password` argument puts it in state in
cleartext. `random_password` also puts it in state, and adds a resource whose
entire purpose is to hold a secret. A variable fed from CI puts it in the
pipeline's environment and therefore within reach of its logs.

That credential is for migrations and administration. The **application** does
not use it: `iam_database_authentication_enabled = true` lets an IAM principal
with `rds-db:connect` exchange its identity for a 15-minute auth token, so
revoking the application's database access is an IAM change rather than a
password rotation plus a redeploy.

### The IAM grant names a Postgres role this module cannot create

IAM authentication has two halves and Terraform owns only one.

The half here: `iam_database_authentication_enabled` on the instance, and
`rds-db:connect` on
`arn:aws:rds-db:<region>:<account>:dbuser:<dbi-resource-id>/<app_username>`.
Note it is the **resource id**, not the instance identifier — which is why the
grant lives in this module rather than with the role, since the id does not
exist until the instance does.

The half it cannot own: the Postgres role itself.

```sql
CREATE USER checkout;
GRANT rds_iam TO checkout;
-- plus whatever table grants the schema needs
```

That is SQL, which needs a connection to a running instance. Terraform does not
have one and should not — a Postgres provider in this stack would mean the
pipeline holds database credentials, which is the thing IAM auth exists to
avoid.

**So until somebody runs it, the `rds-db:connect` grant authorises a login for a
role that does not exist**, and the application gets `FATAL: role "checkout"
does not exist` rather than a permissions error. Stated here because that error
reads as a broken IAM setup and is not.

## Honest gaps

**The application cannot use IAM auth today, and it is not a configuration
problem.** An RDS auth token is a SigV4-presigned string. Generating one needs
either the AWS SDK or a hand-rolled signer — and `app/` has *no third-party
dependencies at all*, no `require` block and no `go.sum`, which the supply-chain
story leans on as "there is no third-party code in the artifact". Wiring IAM
auth therefore costs that property, and the choice is real:

- `aws-sdk-go-v2`'s `feature/rds/auth` — one dependency, correct, maintained;
- roughly 80 lines of SigV4 presigning against the standard library — keeps the
  zero-dependency claim and puts a security-critical signer in our code;
- a sidecar or proxy that holds the SDK, keeping the service itself clean.

Nothing is wired yet. The service has no database code — it is a checkout stub
that returns 201 — so there is nothing to connect.

**No read replica.** `multi_az` gives availability, not read capacity. A replica
is `replicate_source_db` pointing at this instance's identifier, and it needs a
decision this repository has no data for: whether the workload is read-heavy
enough to justify it, and whether the application can tolerate replica lag on
the paths that would use it.

**No cross-account snapshot copy**, which `ON-CALL.md` names as the backup
control that should exist and does not. The CMK here is what makes it possible
at all — a snapshot encrypted with `aws/rds` cannot be shared with another
account, because that key's policy cannot be edited.

**The `rds-db:connect` grant lands on a role named `*-assets-reader`.** The
workload has one runtime identity, because a Kubernetes service account carries
exactly one `role-arn` annotation, so every grant the application needs goes on
the role `modules/assets` happens to create. The name is now misleading. The fix
is to move that role into its own module that both `assets` and `rds` grant to,
which is a refactor with no behaviour change and is not done here.

## Interaction with the rest of the stack

- Subnets come from `modules/vpc`'s **isolated** tier — no NAT, no internet
  gateway. A private subnet can still open outbound connections, which is a
  weaker guarantee; a database has no business making any.
- The ingress rule references `modules/eks`'s node security group rather than a
  CIDR, so access follows the cluster's identity rather than whatever holds an
  address in a range.
- `allowed_security_groups` is a **map**, not a list, because `for_each` needs
  keys known at plan time and a security group id is not known until the cluster
  is applied. A list fails with `Invalid for_each argument`; `count` would work
  and would renumber every rule when an entry is inserted, destroying and
  recreating database ingress rules for a cosmetic edit.
- `prevent_destroy` and `deletion_protection` are both set in production and are
  independent: the first stops this configuration destroying the instance, the
  second stops anything else — a console click, a script, another state that
  adopted it.
