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
