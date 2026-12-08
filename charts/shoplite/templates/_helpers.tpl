{{/*
Common labels. Resource names are intentionally fixed to match the native
manifests and the Nginx upstream names (catalog, inventory, orders).
*/}}
{{- define "shoplite.labels" -}}
app.kubernetes.io/part-of: shoplite
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end }}

{{- define "shoplite.selectorLabels" -}}
app.kubernetes.io/instance: shoplite
{{- end }}

{{/*
Build registry/repository:tag. An empty registry means a local image.
Usage: include "shoplite.image" .Values.images.frontend
*/}}
{{- define "shoplite.image" -}}
{{- $image := . -}}
{{- $registry := trimSuffix "/" ($image.registry | default "") -}}
{{- if $registry -}}
{{- printf "%s/%s:%s" $registry $image.repository (toString $image.tag) -}}
{{- else -}}
{{- printf "%s:%s" $image.repository (toString $image.tag) -}}
{{- end -}}
{{- end }}

{{/*
Optional imagePullSecrets block for pod specs.
*/}}
{{- define "shoplite.imagePullSecrets" -}}
{{- if .Values.imagePullSecrets.enabled }}
imagePullSecrets:
  - name: {{ required "imagePullSecrets.name is required when imagePullSecrets.enabled=true" .Values.imagePullSecrets.name }}
{{- end }}
{{- end }}

{{- define "shoplite.secretEnv" -}}
- name: DB_PASSWORD
  valueFrom:
    secretKeyRef:
      name: {{ .Values.secret.existingSecret }}
      key: {{ .Values.secret.passwordKey }}
{{- end }}
