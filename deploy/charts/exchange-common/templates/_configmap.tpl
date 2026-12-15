{{- define "exchange-common.configData" -}}
{{- $active := eq .Values.global.region .Values.global.activeRegion -}}
APP_NAME: {{ .Chart.Name | quote }}
APP_ENV: {{ .Values.global.environment | quote }}
AWS_REGION: {{ .Values.global.region | quote }}
ACTIVE_REGION: {{ .Values.global.activeRegion | quote }}
HTTP_ADDR: ":8080"
ADMIN_ADDR: ":8081"
METRICS_ADDR: ":9090"
SHUTDOWN_TIMEOUT: "5s"
DRAIN_TIMEOUT: "20s"
{{- if eq .Chart.Name "trading" }}
ALLOW_LEADER_ELECTION: {{ $active | quote }}
INITIAL_ROLE: "standby"
LEADER_POD_LABEL: "exchange/role"
{{- end }}
{{- if eq .Chart.Name "wallet" }}
TRADING_URL: {{ printf "http://%s-trading" .Release.Name | quote }}
RUN_WALLET_WORKERS: {{ $active | quote }}
{{- end }}
{{- if eq .Chart.Name "read-api" }}
RUN_PROJECTION_WORKERS: {{ $active | quote }}
{{- end }}
{{- range $key, $value := .Values.config }}
{{ $key }}: {{ $value | quote }}
{{- end }}
{{- end -}}

{{- define "exchange-common.configMap" -}}
apiVersion: v1
kind: ConfigMap
metadata:
  {{- include "exchange-common.metadata" . | nindent 2 }}
data:
  {{- include "exchange-common.configData" . | nindent 2 }}
{{- end -}}
