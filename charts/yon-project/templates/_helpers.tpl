{{- define "project.name" -}}
{{- required "project.name is required" .Values.project.name -}}
{{- end }}

{{- define "project.labels" -}}
yon.dev/project: {{ include "project.name" . }}
app.kubernetes.io/managed-by: yon
{{- end }}
