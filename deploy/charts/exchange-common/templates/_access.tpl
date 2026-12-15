{{- define "exchange-common.access" -}}
apiVersion: v1
kind: ServiceAccount
metadata:
  {{- include "exchange-common.metadata" . | nindent 2 }}
automountServiceAccountToken: {{ eq .Chart.Name "trading" }}
{{- if eq .Chart.Name "trading" }}
{{- $name := include "exchange-common.name" . }}
---
apiVersion: rbac.authorization.k8s.io/v1
kind: Role
metadata:
  name: {{ $name }}-role-label
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
rules:
  - apiGroups: [""]
    resources: [pods]
    verbs: [get, patch]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: RoleBinding
metadata:
  name: {{ $name }}-role-label
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
roleRef:
  apiGroup: rbac.authorization.k8s.io
  kind: Role
  name: {{ $name }}-role-label
subjects:
  - kind: ServiceAccount
    name: {{ $name }}
    namespace: {{ .Release.Namespace }}
{{- end }}
{{- end -}}
