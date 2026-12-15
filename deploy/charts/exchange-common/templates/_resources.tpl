{{- define "exchange-common.resources" -}}
{{- $coreApp := has .Chart.Name (list "trading" "wallet") -}}
{{- $coreRegion := has .Values.global.region (list "ap-northeast-1" "ap-southeast-1") -}}
{{- if and .Values.enabled (or (not $coreApp) $coreRegion) }}
{{ include "exchange-common.access" . }}
---
{{ include "exchange-common.configMap" . }}
---
{{ include "exchange-common.deployment" . }}
---
{{ include "exchange-common.service" . }}
{{- if .Values.pdb.enabled }}
---
{{ include "exchange-common.pdb" . }}
{{- end }}
{{- if .Values.autoscaling.enabled }}
---
{{ include "exchange-common.hpa" . }}
{{- end }}
{{- end }}
{{- end -}}
