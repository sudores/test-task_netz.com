output "fqdn" {
  description = "Public hostname of the checkout API."
  value       = var.fqdn
}

output "origin_fqdn" {
  description = "Fallback origin hostname used by every merchant custom hostname."
  value       = local.origin_fqdn
}

output "merchant_hostname_status" {
  description = "Certificate/validation status per merchant hostname. Pending is normal until the merchant points DNS at us."
  value       = { for host, ch in cloudflare_custom_hostname.merchant : host => ch.status }
}

output "waf_enabled" {
  description = "Whether managed rules are deployed in this environment."
  value       = var.waf_enabled
}

output "origin_lock" {
  description = <<-EOT
    What the origin needs in order to stop being reachable without going through
    Cloudflare. This module can only do the Cloudflare half, so this output is
    the other half's input.

    allowed_ipv4_cidrs / allowed_ipv6_cidrs are Cloudflare's published ranges,
    read from their API, plus anything named in
    additional_origin_allowed_cidrs. They are what belongs on the load
    balancer's inbound restriction -- alb.ingress.kubernetes.io/inbound-cidrs
    and inbound-ipv6-cidrs, or the rules of a security group the ingress names.
    A list this long is a reason to prefer the security group: Terraform can
    refresh its rules from this output on every apply, where an annotation
    committed to Git is a snapshot that silently ages.

    authenticated_origin_pull says whether Cloudflare is presenting a client
    certificate. It is a prerequisite for the load balancer requiring one, not a
    control by itself.
  EOT
  value = {
    authenticated_origin_pull = var.authenticated_origin_pull
    allowed_ipv4_cidrs        = local.origin_allowed_ipv4_cidrs
    allowed_ipv6_cidrs        = local.origin_allowed_ipv6_cidrs
  }
}
