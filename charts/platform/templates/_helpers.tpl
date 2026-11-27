{{/*
Shared sync policy, rendered from .Values.syncPolicy so every Application in
this chart behaves identically. Divergent sync behaviour between applications is
a debugging tax nobody budgets for.
*/}}
{{- define "platform.syncPolicy" -}}
syncPolicy:
  {{- if .Values.syncPolicy.automated.enabled }}
  automated:
    prune: {{ .Values.syncPolicy.automated.prune }}
    selfHeal: {{ .Values.syncPolicy.automated.selfHeal }}
  {{- end }}
  {{- /*
  With automation off the block is absent rather than set to false: ArgoCD reads
  an absent `automated` as "manual sync only", and there is no field that means
  "automated but not actually". That is also what `argocd app set --sync-policy
  none` writes, so the committed freeze and the live one produce the same object
  instead of two states a responder has to tell apart.
  */}}
  syncOptions:
    # Server-side apply, so a field this chart does not manage is not deleted
    # by a client-side three-way merge.
    - ServerSideApply=true
    - PruneLast=true
    # CreateNamespace is deliberately absent. gitops/platform/namespaces creates
    # every namespace this platform uses, at sync wave -2, because a namespace
    # created implicitly by a sync has no Pod Security labels -- and an
    # unlabelled namespace is an unenforced one, which that file says at length.
    # Leaving CreateNamespace on would mean a renamed or removed namespaces
    # application quietly produced unenforced namespaces instead of failing; and
    # it would need `Namespace` in the cluster whitelist of the two projects that
    # deliberately permit nothing cluster-scoped.
  retry:
    limit: {{ .Values.syncPolicy.retry.limit }}
    backoff:
      duration: {{ .Values.syncPolicy.retry.backoff.duration }}
      factor: {{ .Values.syncPolicy.retry.backoff.factor }}
      maxDuration: {{ .Values.syncPolicy.retry.backoff.maxDuration }}
{{- end -}}

{{/*
Labels carried by everything this chart creates, so it is always obvious what
installed a given object and which environment it belongs to.
*/}}
{{- define "platform.labels" -}}
app.kubernetes.io/managed-by: argocd
app.kubernetes.io/part-of: zenith-platform
zenith.ai/environment: {{ .Values.global.environment | quote }}
{{- end -}}
