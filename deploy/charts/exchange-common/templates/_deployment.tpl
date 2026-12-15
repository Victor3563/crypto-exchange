{{- define "exchange-common.deployment" -}}
{{- $name := include "exchange-common.name" . -}}
apiVersion: apps/v1
kind: Deployment
metadata:
  {{- include "exchange-common.metadata" . | nindent 2 }}
spec:
  {{- if not .Values.autoscaling.enabled }}
  replicas: {{ .Values.replicaCount }}
  {{- end }}
  revisionHistoryLimit: 3
  minReadySeconds: 10
  progressDeadlineSeconds: 1800
  strategy:
    type: RollingUpdate
    rollingUpdate:
      {{- if eq .Chart.Name "trading" }}
      maxSurge: 1
      maxUnavailable: 0
      {{- else }}
      maxSurge: 0
      maxUnavailable: 1
      {{- end }}
  selector:
    matchLabels:
      {{- include "exchange-common.selector" . | nindent 6 }}
  template:
    metadata:
      labels:
        {{- include "exchange-common.selector" . | nindent 8 }}
        sidecar.istio.io/inject: "true"
        {{- if eq .Chart.Name "trading" }}
        exchange/role: standby
        {{- end }}
      annotations:
        checksum/config: {{ include "exchange-common.configData" . | sha256sum }}
        sidecar.istio.io/nativeSidecar: "true"
        prometheus.istio.io/merge-metrics: "false"
        sidecar.istio.io/proxyCPU: "100m"
        sidecar.istio.io/proxyMemory: "128Mi"
    spec:
      serviceAccountName: {{ $name }}
      automountServiceAccountToken: {{ eq .Chart.Name "trading" }}
      terminationGracePeriodSeconds: 60
      securityContext:
        fsGroup: 10001
        seccompProfile:
          type: RuntimeDefault
      {{- with .Values.nodeSelector }}
      nodeSelector:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- with .Values.tolerations }}
      tolerations:
        {{- toYaml . | nindent 8 }}
      {{- end }}
      {{- if .Values.topologySpread.enabled }}
      topologySpreadConstraints:
        - maxSkew: 1
          topologyKey: topology.kubernetes.io/zone
          whenUnsatisfiable: DoNotSchedule
          nodeAffinityPolicy: Honor
          nodeTaintsPolicy: Honor
          labelSelector:
            matchLabels:
              {{- include "exchange-common.selector" . | nindent 14 }}
      {{- end }}
      containers:
        - name: {{ .Chart.Name }}
          image: {{ printf "%s/%s:%s" .Values.global.imageRegistry .Chart.Name .Values.global.imageTag | quote }}
          imagePullPolicy: IfNotPresent
          ports:
            - name: http
              containerPort: 8080
            - name: admin
              containerPort: 8081
            - name: metrics
              containerPort: 9090
          envFrom:
            - configMapRef:
                name: {{ $name }}
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
            - name: POD_NAMESPACE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.namespace
            {{- range .Values.databaseConnections }}
            - name: {{ .env }}
              valueFrom:
                secretKeyRef:
                  name: {{ $.Values.global.connectionsSecret }}
                  key: {{ .key }}
            {{- end }}
          resources:
            {{- toYaml .Values.resources | nindent 12 }}
          startupProbe:
            httpGet:
              path: /startupz
              port: admin
            periodSeconds: 5
            timeoutSeconds: 2
            failureThreshold: 300
          readinessProbe:
            httpGet:
              path: /readyz
              port: admin
            periodSeconds: 2
            timeoutSeconds: 1
            failureThreshold: 2
            successThreshold: 1
          livenessProbe:
            httpGet:
              path: /livez
              port: admin
            periodSeconds: 10
            timeoutSeconds: 2
            failureThreshold: 3
          lifecycle:
            preStop:
              httpGet:
                path: /drain
                port: admin
          securityContext:
            runAsNonRoot: true
            runAsUser: 10001
            runAsGroup: 10001
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: [ALL]
          volumeMounts:
            - name: tmp
              mountPath: /tmp
      volumes:
        - name: tmp
          emptyDir:
            sizeLimit: 256Mi
{{- end -}}
