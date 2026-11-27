# ---------------------------------------------------------------------------
# Cloudflare edge: TLS posture, WAF, rate limiting, cache policy, and
# Cloudflare for SaaS custom hostnames for merchant domains.
#
# Everything here is authorised by one zone-scoped Cloudflare API token, which
# is the one long-lived credential in a platform that otherwise holds none:
# Cloudflare has no OIDC federation for API tokens, so there is no short-lived
# equivalent to ask for. What the token must be scoped to, how it reaches CI,
# and why rotation is a calendar entry rather than a pipeline step are in
# README.md under "The Cloudflare credential this module implies" -- next to the
# resources that decide how much authority it needs.
#
# Written against provider v5, which is a generated rewrite of v4: records are
# cloudflare_dns_record (not cloudflare_record), ruleset rules are a
# list-nested attribute rather than repeated blocks, and zone settings are one
# resource per setting. Verified against the provider schema rather than
# copied from v4 examples, which do not work here.
# ---------------------------------------------------------------------------

locals {
  # Cloudflare for SaaS needs a hostname in this zone to use as the fallback
  # origin for every custom hostname. Derived from the public hostname by
  # prefixing its first label, so the two cannot end up in different zones:
  # api.staging.example -> origin-api.staging.example
  fqdn_labels = split(".", var.fqdn)
  origin_fqdn = "${var.origin_label}-${local.fqdn_labels[0]}.${join(".", slice(local.fqdn_labels, 1, length(local.fqdn_labels)))}"

  manage_origin_records = var.origin_hostname != null
  enable_saas           = length(var.merchant_hostnames) > 0 && local.manage_origin_records

  # The ranges the origin should accept connections from, read from Cloudflare's
  # own API rather than written down here. A hardcoded list is a list that is
  # wrong on the day Cloudflare adds a range, and the failure is a hostname that
  # answers for some of the internet and not the rest.
  origin_allowed_ipv4_cidrs = concat(
    data.cloudflare_ip_ranges.cloudflare.ipv4_cidrs,
    var.additional_origin_allowed_cidrs,
  )
  origin_allowed_ipv6_cidrs = data.cloudflare_ip_ranges.cloudflare.ipv6_cidrs
}

# ---------------------------------------------------------------------------
# Origin lock
#
# ssl = "strict" below protects Cloudflare -> origin. Nothing protected
# origin -> world, and the origin is an internet-facing ALB: one DNS lookup, or
# a certificate-transparency search for the hostnames the ALB serves, and the
# WAF, the rate limit and HSTS are all behind a door that nobody is standing in
# front of. The repository's own README calls this the largest exposure in the
# design, and this is the half of it that belongs to this module.
#
# Two controls, and they are not alternatives -- the first authenticates
# Cloudflare, the second is what makes bypassing Cloudflare impossible rather
# than merely detectable.
# ---------------------------------------------------------------------------

# Cloudflare's published IP ranges, from the API. This is a data source rather
# than a variable on purpose: the list changes, and Cloudflare is the only
# authority on it.
data "cloudflare_ip_ranges" "cloudflare" {}

# Authenticated Origin Pulls: Cloudflare presents a client certificate on every
# connection to the origin.
#
# What it buys, precisely: the origin can require a client certificate and
# refuse anything that does not present one, which turns "reachable from the
# internet" into "reachable from something holding Cloudflare's certificate".
# What it does not buy, equally precisely:
#
#   - It is inert until the origin verifies the certificate. Turning this on
#     while the ALB accepts anything changes nothing at all -- the ALB needs
#     mutual authentication configured against Cloudflare's CA, which is an
#     ingress annotation and therefore a GitOps change, not one this module can
#     make. Until that exists this setting is a prerequisite, not a control, and
#     calling it a control would be the kind of claim this repository avoids.
#   - The zone-level form uses Cloudflare's shared certificate, which every
#     Cloudflare customer's traffic presents. It proves "arrived via Cloudflare",
#     not "arrived via our account". The per-zone form with our own certificate
#     is the stronger version; it needs a certificate and private key that do
#     not exist yet, so it is not written here as a half-configured resource.
#
# Managed with count rather than a value of "off", because this is a zone-wide
# setting and both environments' stacks point at the same zone: an environment
# that does not want it should leave the zone alone rather than turn it off for
# the environment that does.
resource "cloudflare_zone_setting" "authenticated_origin_pulls" {
  count = var.authenticated_origin_pull ? 1 : 0

  zone_id    = var.zone_id
  setting_id = "tls_client_auth"
  value      = "on"
}

# ---------------------------------------------------------------------------
# TLS posture
# ---------------------------------------------------------------------------

# "strict" means Cloudflare validates the origin's certificate. The weaker
# "full" mode encrypts to the origin but accepts any certificate, which makes
# the hop to the origin authenticated-looking rather than authenticated.
resource "cloudflare_zone_setting" "ssl" {
  zone_id    = var.zone_id
  setting_id = "ssl"
  value      = "strict"
}

resource "cloudflare_zone_setting" "always_use_https" {
  zone_id    = var.zone_id
  setting_id = "always_use_https"
  value      = "on"
}

resource "cloudflare_zone_setting" "min_tls_version" {
  zone_id    = var.zone_id
  setting_id = "min_tls_version"
  value      = "1.2"
}

resource "cloudflare_zone_setting" "tls_1_3" {
  zone_id    = var.zone_id
  setting_id = "tls_1_3"
  value      = "on"
}

# HSTS. max-age is a year and includes subdomains; preload is left off on
# purpose, because getting a domain out of the preload list is slow and this is
# a multi-tenant zone where a merchant subdomain could be served by something
# that is not ready for enforced HTTPS.
resource "cloudflare_zone_setting" "security_header" {
  zone_id    = var.zone_id
  setting_id = "security_header"

  value = {
    strict_transport_security = {
      enabled            = true
      max_age            = 31536000
      include_subdomains = true
      preload            = false
      nosniff            = true
    }
  }
}

# ---------------------------------------------------------------------------
# DNS
# ---------------------------------------------------------------------------

resource "cloudflare_dns_record" "app" {
  count = local.manage_origin_records ? 1 : 0

  zone_id = var.zone_id
  name    = var.fqdn
  type    = "CNAME"
  content = var.origin_hostname
  proxied = true

  # Required to be 1 ("automatic") when the record is proxied.
  ttl = 1

  comment = "Managed by Terraform (modules/edge)"
}

# The fallback origin for Cloudflare for SaaS. Proxied, because custom hostname
# traffic is routed through Cloudflare to this record.
resource "cloudflare_dns_record" "origin" {
  count = local.manage_origin_records ? 1 : 0

  zone_id = var.zone_id
  name    = local.origin_fqdn
  type    = "CNAME"
  content = var.origin_hostname
  proxied = true
  ttl     = 1

  comment = "Cloudflare for SaaS fallback origin (modules/edge)"
}

# ---------------------------------------------------------------------------
# Cloudflare for SaaS: merchant custom hostnames
# ---------------------------------------------------------------------------

resource "cloudflare_custom_hostname_fallback_origin" "this" {
  count = local.enable_saas ? 1 : 0

  zone_id = var.zone_id
  origin  = local.origin_fqdn

  depends_on = [cloudflare_dns_record.origin]
}

# One per merchant domain. Each gets its own DV certificate, issued and renewed
# by Cloudflare after the merchant points their domain at us -- which is why
# status is something to watch rather than something Terraform can wait for.
resource "cloudflare_custom_hostname" "merchant" {
  for_each = local.enable_saas ? toset(var.merchant_hostnames) : toset([])

  zone_id  = var.zone_id
  hostname = each.value

  ssl = {
    # HTTP validation: the merchant only has to point DNS at us, with no TXT
    # record to add. The cost is that issuance cannot complete before the DNS
    # change, so a hostname sits pending until the merchant acts.
    method = "http"
    type   = "dv"

    settings = {
      min_tls_version = "1.2"
    }
  }

  custom_metadata = {
    managed_by = "terraform"
  }

  depends_on = [cloudflare_custom_hostname_fallback_origin.this]
}

# ---------------------------------------------------------------------------
# WAF managed rules
# ---------------------------------------------------------------------------

resource "cloudflare_ruleset" "waf" {
  count = var.waf_enabled ? 1 : 0

  zone_id     = var.zone_id
  name        = "managed-rules"
  description = "Cloudflare managed rules for the checkout platform"
  kind        = "zone"
  phase       = "http_request_firewall_managed"

  rules = [
    for id in var.managed_ruleset_ids : {
      action     = "execute"
      expression = "true"
      enabled    = true

      action_parameters = {
        id = id
      }

      logging = {
        enabled = true
      }

      description = "Execute managed ruleset ${id}"
    }
  ]
}

# ---------------------------------------------------------------------------
# Rate limiting
# ---------------------------------------------------------------------------

resource "cloudflare_ruleset" "rate_limit" {
  count = var.rate_limit == null ? 0 : 1

  zone_id     = var.zone_id
  name        = "api-rate-limit"
  description = "Per-IP rate limit on the checkout API"
  kind        = "zone"
  phase       = "http_ratelimit"

  rules = [
    {
      action      = "block"
      expression  = "starts_with(http.request.uri.path, \"${var.api_path_prefix}\")"
      enabled     = true
      description = "Rate limit the API path per client IP"

      ratelimit = {
        # Per client IP. On a multi-tenant checkout API, keying on IP alone is
        # the blunt instrument: it is right for scripted abuse and wrong for a
        # merchant behind a corporate NAT. A per-merchant key (a header or the
        # custom hostname) is the refinement, and it needs real traffic data to
        # pick thresholds that do not break a legitimate burst.
        characteristics = ["ip.src", "cf.colo.id"]

        period              = var.rate_limit.period
        requests_per_period = var.rate_limit.requests_per_period
        mitigation_timeout  = var.rate_limit.period
      }
    }
  ]
}

# ---------------------------------------------------------------------------
# Cache policy
# ---------------------------------------------------------------------------

resource "cloudflare_ruleset" "cache" {
  zone_id     = var.zone_id
  name        = "cache-policy"
  description = "Cache assets hard, never cache the API"
  kind        = "zone"
  phase       = "http_request_cache_settings"

  rules = [
    {
      action      = "set_cache_settings"
      expression  = "starts_with(http.request.uri.path, \"${var.assets_path_prefix}\")"
      enabled     = true
      description = "Cache immutable assets at the edge"

      action_parameters = {
        cache = true

        edge_ttl = {
          # Trust the origin's Cache-Control, and fall back to a day for
          # anything that arrives without one.
          mode    = "respect_origin"
          default = 86400
        }

        browser_ttl = {
          mode    = "respect_origin"
          default = 86400
        }

        # Assets are versioned by content hash, so a stale object served during
        # an origin outage is a correct object, not a wrong one.
        serve_stale = {
          disable_stale_while_updating = false
        }
      }
    },
    {
      action      = "set_cache_settings"
      expression  = "starts_with(http.request.uri.path, \"${var.api_path_prefix}\")"
      enabled     = true
      description = "Never cache API responses"

      action_parameters = {
        cache = false
      }
    },
  ]
}
