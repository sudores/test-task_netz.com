variable "zone_id" {
  description = "Cloudflare zone fronting the platform."
  type        = string

  # The provider enforces this itself, and that is the problem: it enforces it
  # at plan time, per resource, after every data source in the stack has been
  # read. A malformed id therefore surfaced as three identical
  # "Invalid Attribute Value Match" errors several hundred resources into a
  # plan, which is where this repository's own placeholder spent its life --
  # it was 34 characters, `cf` followed by thirty-two 1s, and no gate in the
  # repository had an opinion about that.
  #
  # Checked here so it fails at `validate`, with no credentials and no network,
  # naming the variable rather than three rulesets that are only the first
  # resources to touch it.
  validation {
    condition     = can(regex("^[0-9a-f]{32}$", var.zone_id))
    error_message = "zone_id must be exactly 32 lowercase hexadecimal characters, as Cloudflare issues them."
  }
}

variable "fqdn" {
  description = "Hostname the checkout API is served on, e.g. api.zenith-ai.example. Must sit inside the zone above."
  type        = string

  validation {
    condition     = length(split(".", var.fqdn)) >= 3
    error_message = "fqdn must be a hostname inside the zone, not the apex itself."
  }
}

variable "origin_hostname" {
  description = <<-EOT
    Hostname of the load balancer that terminates traffic at the origin --
    typically the ALB that the ingress creates.

    null is the normal state on a first apply, and the module behaves
    accordingly: the origin records and the SaaS fallback origin are skipped.
    The ALB does not exist until the ingress is reconciled by ArgoCD, which
    happens after this stack has run, so pretending Terraform knows the
    hostname would only produce an apply that fails at the end. Either supply
    it on the second apply, or let external-dns own these records from inside
    the cluster -- both paths are described in README.md.
  EOT
  type        = string
  default     = null
}

variable "origin_label" {
  description = <<-EOT
    Label prefixed to the public hostname's first label to build the Cloudflare
    for SaaS fallback origin: "origin" gives api.example -> origin-api.example.

    An input because the convention is guessable, and worth being clear about
    what changing it does and does not buy. It does not hide the origin: the
    record is in public DNS, and the certificate the load balancer serves for it
    is published in certificate transparency logs, so a lookup finds it whatever
    it is called. What it buys is that the trivial guess -- prepend "origin-" to
    the name a merchant already knows -- stops working, which raises the cost of
    the first attempt and nothing after it.

    The control that actually matters is the origin lock below, not the name.
    Changing this label is also not free: the ingress host rules and the ACM
    certificate have to match it, and those live in GitOps.
  EOT
  type        = string
  default     = "origin"

  validation {
    condition     = can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?$", var.origin_label))
    error_message = "origin_label must be a single DNS label: lower-case letters, digits and hyphens, not starting or ending with a hyphen."
  }
}

variable "authenticated_origin_pull" {
  description = <<-EOT
    Have Cloudflare present a client certificate to the origin on every
    connection (the zone's tls_client_auth setting).

    On by default, and harmless if the origin ignores it -- which is also the
    reason it is not a control on its own: it becomes one when the load balancer
    is configured to require and verify that certificate, which is an ingress
    annotation in GitOps. See the comment on the resource for what the zone-level
    certificate does and does not prove.

    Off does not mean "turned off at Cloudflare": the resource is dropped rather
    than set to off, because the zone is shared by both environments and one
    environment should not be able to disable the other's.
  EOT
  type        = bool
  default     = true
}

variable "additional_origin_allowed_cidrs" {
  description = <<-EOT
    Extra CIDRs to publish alongside Cloudflare's own ranges in the
    origin_lock output, for whatever the origin must accept that is not
    Cloudflare.

    Expected to stay empty, and worth keeping empty: the deploy health gate and
    the DAST scan both reach the service through the public hostname, so they
    arrive from Cloudflare like any other client. An entry here is a documented
    hole in the origin lock, which is why it is a separate input rather than
    something merged quietly into the list read from Cloudflare's API.
  EOT
  type        = list(string)
  default     = []

  validation {
    condition = alltrue([
      for cidr in var.additional_origin_allowed_cidrs :
      can(regex("^([0-9]{1,3}\\.){3}[0-9]{1,3}/(1[6-9]|2[0-9]|3[0-2])$", cidr))
    ])
    error_message = "Each entry must be an IPv4 CIDR between /16 and /32. A hole in the origin lock should be small enough to name."
  }
}

variable "waf_enabled" {
  description = "Deploy WAF managed rules. Staging runs without them, deliberately; the risk is written up in SECURITY.md."
  type        = bool
  default     = true
}

variable "managed_ruleset_ids" {
  description = <<-EOT
    Cloudflare managed rulesets to execute, in order.

    Only verified ids belong here. The Cloudflare Managed Ruleset
    (efb7b8c949ac4650a09736fc376e9aee) is documented by Cloudflare. The OWASP
    Core Ruleset is deliberately NOT included by default: its id should be read
    from the account's own ruleset listing, and more importantly it needs a
    paranoia-level and scoring pass before it goes in front of a checkout API,
    or it starts blocking legitimate JSON payloads.
  EOT
  type        = list(string)
  default     = ["efb7b8c949ac4650a09736fc376e9aee"]

  validation {
    condition     = alltrue([for id in var.managed_ruleset_ids : can(regex("^[0-9a-f]{32}$", id))])
    error_message = "Managed ruleset ids are 32 hex characters."
  }
}

variable "rate_limit" {
  description = <<-EOT
    Rate limit applied to the API path, per client IP.

    There is deliberately no way to express "no rate limit". It used to be
    `null`, and staging passed `null`, which meant the environment running the
    identical image to production -- the platform's central promise -- ran it
    with the throttle removed. An unthrottled byte-for-byte replica of a
    checkout API is the best place in the world to develop an exploit before
    firing it at the real one, and it was a quiet default rather than a decision
    anybody made.

    `nullable = false` with a default means a caller passing null gets this
    limit rather than nothing. A deliberately permissive environment is still
    expressible -- a large requests_per_period says so in a number a reviewer
    can see -- and an absent one is not.
  EOT
  type = object({
    requests_per_period = number
    period              = number
  })

  nullable = false
  default = {
    requests_per_period = 300
    period              = 60
  }

  validation {
    condition     = contains([10, 60, 120, 300, 600, 3600], var.rate_limit.period)
    error_message = "Cloudflare accepts rate limit periods of 10, 60, 120, 300, 600 or 3600 seconds."
  }

  validation {
    condition     = var.rate_limit.requests_per_period >= 1
    error_message = "requests_per_period must be at least 1: a limit of zero blocks the API outright, which is a block rule rather than a rate limit."
  }
}

variable "operational_paths" {
  description = <<-EOT
    What the edge does with the service's operational endpoints, which are
    internet-facing because they share a hostname with the API.

    They are not harmless. /metrics carries the running image digest as a label
    and /version the git revision, so between them they tell an unauthenticated
    caller exactly which build is live and therefore which published CVEs to
    read -- and the rate limit only ever covered the API prefix, so neither was
    throttled either.

    `blocked` is refused at the edge outright. /metrics belongs here: it is
    scraped in-cluster, so nothing legitimate reaches it from the internet.

    `throttled` gets a tighter per-IP limit instead of a block, for the
    endpoints something outside the cluster genuinely needs. /version is one:
    scripts/healthgate.sh probes it through the edge on every deploy to confirm
    the new digest is serving, and blocking it would break the deploy gate
    rather than harden anything. Throttling it leaves the disclosure in place,
    which is the application's problem to fix and is reported as such.

    Matching is by prefix, not equality, so a trailing slash or an extra path
    segment is not a way around a block. The cost is that a future endpoint
    under the same prefix is caught too, which for operational endpoints is the
    right default.
  EOT
  type = object({
    blocked   = optional(list(string), ["/metrics"])
    throttled = optional(list(string), ["/version"])

    throttle = optional(object({
      requests_per_period = number
      period              = number
      }), {
      requests_per_period = 30
      period              = 60
    })
  })

  nullable = false
  default  = {}

  validation {
    condition = alltrue([
      for path in concat(var.operational_paths.blocked, var.operational_paths.throttled) :
      startswith(path, "/")
    ])
    error_message = "Every operational path must start with \"/\": these are matched against http.request.uri.path, which always does."
  }

  validation {
    condition     = length(setintersection(toset(var.operational_paths.blocked), toset(var.operational_paths.throttled))) == 0
    error_message = "A path cannot be both blocked and throttled. The block runs first, so the throttle would be unreachable configuration that looks like a control."
  }

  validation {
    condition     = contains([10, 60, 120, 300, 600, 3600], var.operational_paths.throttle.period)
    error_message = "Cloudflare accepts rate limit periods of 10, 60, 120, 300, 600 or 3600 seconds."
  }

  validation {
    condition     = var.operational_paths.throttle.requests_per_period >= 1
    error_message = "throttle.requests_per_period must be at least 1: zero is a block, and a block is the other field."
  }
}

variable "merchant_hostnames" {
  description = "Merchant custom domains served through Cloudflare for SaaS."
  type        = list(string)
  default     = []
}

variable "api_path_prefix" {
  description = "Path prefix that must never be cached and is rate limited."
  type        = string
  default     = "/api/"
}

variable "assets_path_prefix" {
  description = "Path prefix served from the asset bucket and cached hard at the edge."
  type        = string
  default     = "/assets/"
}
