{{/* Common labels added to every object */}}
{{- define "cloudlab.labels" -}}
app.kubernetes.io/part-of: cloudlab
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ .Chart.Name }}-{{ .Chart.Version }}
{{- end -}}
