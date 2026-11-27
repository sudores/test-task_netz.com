{{/*
Shared sync policy, rendered from .Values.syncPolicy so every Application in
this chart behaves identically. Divergent sync behaviour between applications is
a debugging tax nobody budgets for.
*/}}
{{- define "platform.syncPolicy" -}}
syncPolicy:
  automated:
    prune: {{ .Values.syncPolicy.automated.prune }}
    selfHeal: {{ .Values.syncPolicy.automated.selfHeal }}
  syncOptions:
    - CreateNamespace=true
    # Server-side apply, so a field this chart does not manage is not deleted
    # by a client-side three-way merge.
    - ServerSideApply=true
    - PruneLast=true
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
