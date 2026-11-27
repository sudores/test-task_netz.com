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
