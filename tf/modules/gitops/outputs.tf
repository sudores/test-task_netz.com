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
