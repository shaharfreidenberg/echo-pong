{{- define "echo-pong.labels" -}}
app: {{ .Release.Name }}
{{- end -}}
