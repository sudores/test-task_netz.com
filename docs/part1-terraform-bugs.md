# Part 1 — the broken `modules/assets` module

The module as supplied is in git history (`feat(assets): import the module as supplied, bugs intact`),
so every claim below is a diff you can read rather than a story. The brief says it contains *at least*
three bugs — one that breaks `plan`, one silent misconfiguration, one a scanner flags — and asks for
everything found. I found eight defects worth naming, in those three categories plus a fourth
(missing baseline) that any Trivy run would also raise.

| # | Defect | Category | Severity |
| --- | --- | --- | --- |
| 1 | `aws_iam_role.reader` does not exist | breaks `plan` | blocker |
| 2 | `data.aws_iam_policy_document.irsa` never declared | breaks `plan` | blocker |
| 3 | `acl = "public-read"` on a bucket documented as private | silent **and** scanner | critical |
| 4 | No `required_providers` in the module | silent | high |
| 5 | IRSA trust policy with no `sub`/`aud` conditions | silent | critical |
| 6 | No public-access block | scanner | high |
| 7 | No TLS enforcement on the bucket | scanner | medium |
| 8 | `s3:*` on `*` in the role policy | scanner | critical |

Plus the missing baseline the extension adds: no encryption, no versioning, no lifecycle, no access
logging, no tags, no input validation.

---

## 1. `aws_iam_role.reader` — the one that breaks `plan`

**What it was.** `aws_iam_role_policy.assets_read` set `role = aws_iam_role.reader.id`. The role in
this module is `aws_iam_role.assets_reader`. There is no `reader`.

**What it caused.** `terraform plan` fails during configuration decoding with
`Error: Reference to undeclared resource` — before any provider is configured, so nothing about AWS,
credentials or state matters. Nothing can be planned, let alone applied.

**Fix.** `role = aws_iam_role.assets_reader.id`.

**Why it is worth more than a typo note.** Terraform caught this only because the reference was
*undeclared*. Had the module contained some other role — say a leftover `aws_iam_role.reader` from an
earlier iteration — the configuration would have parsed happily and attached an S3 read policy to the
wrong role: a working apply, a non-working service, and a stray permission grant. The lesson is to
keep one role per module boundary, which is what the fixed module does.

## 2. `data.aws_iam_policy_document.irsa` — the second blocker

**What it was.** `assume_role_policy = data.aws_iam_policy_document.irsa.json` referenced a data
source the module never declared.

**What it caused.** Same class of failure as #1, `Reference to undeclared data resource`. Worth
listing separately because fixing #1 alone still leaves `plan` broken — a detail that matters if you
are working through the errors one at a time rather than reading the whole file first.

**Fix.** Declared the document, with the trust scoping described in #5.

## 3. `acl = "public-read"` — silent misconfiguration *and* a scanner finding

This is the interesting one, because it belongs in both of the brief's categories depending on the
account it lands in.

**What it was.** An inline `acl` argument on `aws_s3_bucket`, granting world-readable access to a
bucket whose stated purpose is to be private.

**What it caused — two different outcomes, neither good.**

- *As a security finding*: a public-read ACL on an asset bucket means every object is world-readable
  by URL. Trivy's `aws-s3-no-public-access-with-acl` check fires on exactly this.
- *As a silent misconfiguration*: the inline `acl` argument has been deprecated since AWS provider
  v4 in favour of the separate `aws_s3_bucket_acl` resource, and since April 2023 new buckets are
  created with S3 Object Ownership set to `BucketOwnerEnforced`, under which **S3 rejects ACLs
  entirely**. So depending on provider version and account defaults you get either a hard
  `AccessControlListNotSupported` at apply, or a plan that shows the ACL being set and an apply that
  does not durably grant anything. In the second case the code claims an access model the bucket does
  not have — and the next engineer "fixes" the broken public access by adding a bucket policy, which
  *does* work, and now the bucket really is public.

**Fix.** The `acl` argument is gone, and nothing in the module sets an ACL. Rather than only removing
the symptom, `aws_s3_bucket_ownership_controls` pins `object_ownership = "BucketOwnerEnforced"`, so
ACLs are disabled at the bucket and no later edit or external tool can reintroduce a public grant.

## 4. No `required_providers` — the version float

**What it was.** The module declared no `terraform` block, so it inherited whatever AWS provider the
root configuration resolved.

**What it caused.** Nothing, until it does. The `acl` behaviour in #3 is itself a provider-major
behaviour change; a module with no constraint silently rides those changes. The failure mode is an
unrelated `terraform init -upgrade` in the root changing what this module creates, with no diff in
this directory to explain it.

**Fix.** `versions.tf` pins `>= 6.0.0, < 7.0.0` and `required_version >= 1.9.0`. The root stack pins
the provider to an exact version with a committed lock file; the module's range states what it is
*compatible* with, which is the correct division of labour — ranges in modules, exact pins plus hashes
at the root.

## 5. IRSA trust policy with no conditions — the dangerous silent one

**What it was.** Once #2 is fixed the obvious minimal `irsa` document is a federated principal with
`sts:AssumeRoleWithWebIdentity` and no conditions. Everything plans, everything applies, the service
works.

**What it caused.** A role assumable by **any** service account in the cluster, and by any audience
the issuer will mint a token for. On a multi-tenant checkout platform that is the whole game: one
compromised or merely careless pod in any namespace reads every merchant's assets. No scanner reports
this, because an IAM role with a federated principal is entirely ordinary — the defect is in what the
policy *omits*.

**Fix.** `StringEquals` on `<issuer>:sub` for exactly one
`system:serviceaccount:<namespace>:<name>`, and `StringEquals` on `<issuer>:aud` for
`sts.amazonaws.com`. Two further guards in the interface: `service_account` is an object whose
validation rejects wildcards, and the issuer is **derived from the OIDC provider ARN** rather than
accepted as a second input — `arn:aws:iam::<acct>:oidc-provider/<issuer host and path>` already
contains it. That removes a whole class of mistake: an issuer passed with an `https://` scheme
produces an IAM condition key that can never match, i.e. a role nothing can assume, with no error
reported anywhere.

## 6. No public-access block

**What it was.** No `aws_s3_bucket_public_access_block`.

**What it caused.** The bucket's privacy depended on the account-level setting, which is outside this
module and outside this repo. A "private" module that is only private when the account happens to be
configured correctly is not private. Trivy raises `aws-s3-block-public-acls`,
`aws-s3-block-public-policy`, `aws-s3-ignore-public-acls`, `aws-s3-no-public-buckets`.

**Fix.** All four settings true at the bucket, so the guarantee is local to the resource.

## 7. No TLS enforcement

**What it was.** No bucket policy, so plaintext HTTP and TLS 1.0/1.1 requests were acceptable.

**What it caused.** Asset fetches could be downgraded or observed in transit; the brief asks for
HTTPS everywhere and this is the origin end of it.

**Fix.** A bucket policy with two `Deny` statements — `aws:SecureTransport = false`, and
`s3:TlsVersion < 1.2`. Deny statements, so they survive any future `Allow` added elsewhere.

## 8. `s3:*` on `*` — the least-privilege violation

**What it was.** `Statement = [{ Effect = "Allow", Action = "s3:*", Resource = "*" }]`.

**What it caused.** A role whose stated job is "read one asset bucket" could instead read, write and
**delete** every object in every bucket in the account, change bucket policies, and disable the very
public-access blocks added in #6. Trivy raises `aws-iam-no-policy-wildcards`.

**Fix.** `s3:ListBucket` on the bucket ARN (with an optional `s3:prefix` condition when the caller
asks for narrower access), `s3:GetObject`/`s3:GetObjectVersion` on object ARNs only, and — because
the extension *can* encrypt with a customer-managed key — `kms:Decrypt` on that one key, conditioned
with `kms:ViaService = s3.<region>.amazonaws.com`. Stated conditionally on purpose: `var.kms_key_arn`
defaults to `null` and the root never passes it, so as wired the bucket is SSE-S3 and the `kms:Decrypt`
statement is not generated at all. An earlier version of this line asserted the CMK as fact for the
deployed configuration, which it is not. That last permission is the one the wildcard was hiding:
without it, `GetObject` on an SSE-KMS object fails with a misleading `AccessDenied`, which is exactly
the kind of thing that gets "fixed" by widening the policy again.

---

## What the extension adds beyond the fixes

Encryption (SSE-KMS when a key is supplied, SSE-S3 otherwise, with `bucket_key_enabled` to keep KMS
request costs sane) · versioning · a lifecycle policy expiring noncurrent versions and aborting
incomplete multipart uploads after 7 days · server access logging to the account's log bucket · tags
merged over the provider's `default_tags` · and the typed, validated interface in `variables.tf`.

The interface also shrank. The module no longer takes a bucket name or an OIDC issuer URL: the bucket
name is derived inside the module from the platform name and the account id, and the issuer is
derived from the OIDC provider ARN, which already contains it. Both changes remove a way for a caller
to pass two values that disagree — and the issuer one removes the silent failure in bug 5 entirely.

## Honest notes

- **Trivy check names, not AVD IDs — and now a measured correction.** The check names above are the
  ones these defects map to. The numeric `AVD-AWS-####` identifiers were deliberately not quoted,
  because Trivy had not been run and transcribing unverified IDs is how a document starts being
  wrong in a way nobody checks.

  Trivy **has** now been run, at the version the gate installs (v0.70.0), over `tf/` and over the
  whole repository. The useful result is a negative one: **no HIGH or CRITICAL finding it raises is
  in this module** — confirmed by re-running with `--ignorefile /dev/null`, so the answer is not an
  artefact of the suppressions, and separately against `tf/modules/assets` alone, which reports zero.
  That check was worth doing: `.trivyignore` has no path scope, so an accepted id is suppressed
  repository-wide, and this bucket resolves to SSE-S3 exactly like the one the `AVD-AWS-0132`
  acceptance was written for. If that rule fired here it would have been hidden.

  Two ids still fire and are accepted with reasons in `.trivyignore`: `AVD-AWS-0104` (unrestricted
  egress, inside the downloaded `terraform-aws-eks` module) and `AVD-AWS-0095` (an SNS topic in
  `modules/detection`). The third acceptance, `AVD-AWS-0132`, now raises **nothing at any severity**
  anywhere in `tf/` — so it is a dead suppression rather than an accepted finding, and it is flagged
  as such in `.trivyignore` rather than quietly deleted, because a suppression that stopped being
  needed is worth one line explaining why.

  So the defects described above are fixed as far as this scanner can tell, and the honest caveat is
  the one that was always there: a scanner agreeing with you is weaker evidence than it looks, since
  it only checks what it has a policy for. The IRSA trust-policy defect — a `sub`-unscoped trust
  assumable by every service account in the cluster — is the most serious bug in this file and no
  Trivy policy covers it.
- **Access logging needs a target bucket**, which is a platform-level concern rather than this
  module's, so it is an input and the root passes the account log bucket that `modules/guardrails`
  creates. Left `null` the logging resource is skipped and Trivy's `aws-s3-enable-bucket-logging`
  fires — a real finding, not suppressed with an inline ignore.
- **No `plan` artifact for this module, and the reason is a deliberate tradeoff.** Deriving the bucket
  name inside the module means reading `aws_caller_identity`, which is an STS call, so this module can
  no longer be planned offline against dummy credentials — it needs real ones, like the rest of the
  stack. The alternative was to keep `bucket_name` as an input purely so that one artifact stays
  producible, which is letting the test dictate the interface. `terraform validate` plus the
  interface cross-check in the README's verification section is what is offered instead.
