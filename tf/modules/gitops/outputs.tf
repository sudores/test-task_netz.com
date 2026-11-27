output "namespace" {
  description = "Namespace ArgoCD was installed into."
  value       = var.namespace
}

output "argocd_chart_version" {
  description = "Installed argo-cd chart version."
  value       = helm_release.argocd.version
}

output "platform_release_name" {
  description = "Name of the one-time platform release. ArgoCD owns it after install."
  value       = helm_release.platform.name
}

output "commit_signature_verification" {
  description = <<-EOT
    What this install asserts about signature verification, and the key ids
    ArgoCD can satisfy it with. Enforcement itself is the AppProject's
    signatureKeys in Git, so a caller holding both halves can tell whether the
    boundary is whole -- which is the one thing neither half can tell alone.
  EOT
  value = {
    required = var.require_signed_revisions
    key_ids  = keys(var.gpg_public_keys)
  }
}
