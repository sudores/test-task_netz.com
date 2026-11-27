# `modules/detection` — the only control in this platform that does not work by refusing

Every other control here is preventive. A permissions boundary, a bucket policy,
an OIDC trust condition and a Gatekeeper constraint all work by saying no, which
means that when one of them is bypassed — a role created before its module
carried the boundary, a policy edited by an identity nobody expected to exist —
**the bypass is silent**. This module is what makes it audible.

It is also the module that was missing: before it, the deny boundary in
`modules/cicd-identity` protected CloudTrail, GuardDuty and AWS Config, and a
`grep` for any of the three found nothing. It was defending empty space.

## What it creates

| Resource | Why |
| --- | --- |
| An account CloudTrail, multi-region, with log-file validation and SSE-KMS | The record of who did what, including global service events |
| Management event selector (read and write) | Reconnaissance is all reads, and management events are not charged |
| S3 object-level data events, excluding the trail's own bucket | A `GetObject` leaves no management event, so without this the trail says the assets bucket was never read |
| Lambda invocation data events | This account runs no functions, so an invocation event means somebody deployed one |
| A GuardDuty detector, with features chosen per environment | Behavioural detection on top of the raw record |
| An SNS topic per region, and four EventBridge rules | Somebody is told, rather than the event merely being stored |

## What it deliberately does not create

**The bucket and the key.** Those are in `tf/s3_state`, the stack a human
applies. A trail whose bucket belongs to the stack the trail is watching is not
evidence — the escalation chain in `modules/cicd-identity` is three API calls
long and emptying a bucket is one more. The collectors are here, because what
they watch changes when the platform changes and that change should arrive as a
reviewed diff; the record is not, because it must survive the pipeline.

**AWS Config.** Omitted on cost, with the reasoning in `main.tf` rather than
here so it sits next to the code that would have created it. Short version: it
would answer "what did this security group look like last Tuesday" without
reconstructing it from API calls, and it bills per configuration item recorded —
on a cluster whose Auto Mode capacity replaces nodes, ENIs and volumes
continuously, that is a plausible double-digit monthly line against a daily
budget of 250 USD in production, for information this platform would consult
during an incident and never otherwise. The trail already answers who did what.
The trigger for reversing the decision is written down: a compliance obligation
that asks for configuration history, or drift that is not reconstructible from
one stack's state.

**A CloudWatch Logs destination for the trail.** It would make history queryable
with Logs Insights and alarmable with metric filters, and it bills per GB for
everything the trail logs — including the S3 data events, which are the
high-volume part and the reason the trail exists. There is no way to send only
management events to Logs without a second trail, and a second trail is charged
per event. Investigating something that already happened therefore means Athena
over the bucket.

**Any IAM role.** The rules target SNS, which is authorised by the topic policy,
so this is the one module in the stack that needs no permissions boundary wired
into it.

## The us-east-1 provider, which is not a style choice

IAM, STS and Organizations are global services. Their CloudTrail events are
delivered to EventBridge **in us-east-1 only**, and EventBridge sees only events
emitted in its own region. An alarm on `CreateRole` created in this platform's
region is well-formed, deploys cleanly, and never fires once.

So this module takes a second provider configuration (`aws.global_events`) and
creates the identity rules — the escalation chain, and `AssumeRole` against the
break-glass role — there, with their own SNS topic, because an EventBridge target
must live in its rule's region. The trail itself already captures these events
through `include_global_service_events`: this is about alerting, not recording.
Remove these rules and nothing is missing from the audit history; what is
missing is anybody being told.

## What the alarms claim, and what they do not

The pipeline's deny boundary refuses `DeleteTrail`, `StopLogging`,
`DeleteDetector` and `ArchiveFindings`. It cannot refuse `UpdateTrail`,
`PutEventSelectors` or `UpdateDetector` without also refusing to *create* the
trail and its features — which is exactly how the previous deny boundary ended
up protecting nothing at all.

So those three calls are watched instead of blocked, and the honest claim is
narrow:

- detection here **cannot be switched off quietly**;
- the history up to the moment somebody tries **is not editable by anybody in
  this account**, including the break-glass role, because delivered objects are
  undeletable from the resource side;
- it **can** still be switched off by a compromised pipeline, loudly, and the
  events it would have caught after that moment are gone.

Closing that last gap needs an organisation trail in a management account whose
member accounts cannot reconfigure it. There is no Organization here and
`organizations:*` is denied, so it is recorded as the remaining gap rather than
claimed as solved.

The one dependency Terraform cannot express is declared by hand with
`depends_on`: EventBridge delivers `AWS API Call via CloudTrail` events only
while the account has a trail logging them, and a rule created without a trail
is valid, silent and error-free.

## Cost

Management events are free for the first copy, which this is. The two paid lines
are S3 object-level data events (charged per event, and this platform's object
traffic is merchant asset reads plus registry pulls) and GuardDuty, where EKS
audit log monitoring and runtime monitoring are the expensive features —
runtime monitoring is per node-hour and malware protection is per GB scanned.
Production enables all five; staging keeps object access, cluster audit and
Lambda network logs, and drops the two that bill per node-hour and per GB.
`COST_NOTES.md` has the pricing models and which features dominate. It does
not quote rates, deliberately: nothing here has an account or usage data behind
it, so a total would be a fabrication presented as an estimate.
