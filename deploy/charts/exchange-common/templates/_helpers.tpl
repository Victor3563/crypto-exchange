{{- define "exchange-common.name" -}}
{{- printf "%s-%s" .Release.Name .Chart.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "exchange-common.selector" -}}
app.kubernetes.io/name: {{ .Chart.Name }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end -}}

{{- define "exchange-common.labels" -}}
{{ include "exchange-common.selector" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: exchange
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | quote }}
{{- end -}}

{{- define "exchange-common.metadata" -}}
name: {{ include "exchange-common.name" . }}
namespace: {{ .Release.Namespace }}
labels:
  {{- include "exchange-common.labels" . | nindent 2 }}
{{- end -}}
