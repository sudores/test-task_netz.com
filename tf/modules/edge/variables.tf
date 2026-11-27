variable "zone_id" {
  description = "Cloudflare zone fronting the platform."
  type        = string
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
  description = "Rate limit applied to the API path. null disables it."
  type = object({
    requests_per_period = number
    period              = number
  })
  default = null

  validation {
    condition     = var.rate_limit == null || contains([10, 60, 120, 300, 600, 3600], try(var.rate_limit.period, 60))
    error_message = "Cloudflare accepts rate limit periods of 10, 60, 120, 300, 600 or 3600 seconds."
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
