{{- define "exchange-common.service" -}}
apiVersion: v1
kind: Service
metadata:
  {{- include "exchange-common.metadata" . | nindent 2 }}
spec:
  type: ClusterIP
  selector:
    {{- include "exchange-common.selector" . | nindent 4 }}
    {{- if eq .Chart.Name "trading" }}
    exchange/role: leader
    {{- end }}
  ports:
    - name: http
      appProtocol: http
      port: 80
      targetPort: http
{{- end -}}
