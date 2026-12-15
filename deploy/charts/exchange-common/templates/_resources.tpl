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

{{- define "exchange-common.resources" -}}
{{- $name := include "exchange-common.name" . -}}
{{- $coreApp := has .Chart.Name (list "trading" "wallet") -}}
{{- $coreRegion := has .Values.global.region (list "ap-northeast-1" "ap-southeast-1") -}}
{{- $active := eq .Values.global.region .Values.global.activeRegion -}}
{{- if and .Values.enabled (or (not $coreApp) $coreRegion) }}
apiVersion: v1
kind: ServiceAccount
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
automountServiceAccountToken: {{ eq .Chart.Name "trading" }}
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
data:
  APP_NAME: {{ .Chart.Name | quote }}
  APP_ENV: {{ .Values.global.environment | quote }}
  AWS_REGION: {{ .Values.global.region | quote }}
  ACTIVE_REGION: {{ .Values.global.activeRegion | quote }}
  HTTP_ADDR: ":8080"
  ADMIN_ADDR: ":8081"
  METRICS_ADDR: ":9090"
  SHUTDOWN_TIMEOUT: "5s"
  DRAIN_TIMEOUT: "20s"
  TRADING_URL: {{ printf "http://%s-trading" .Release.Name | quote }}
  {{- if eq .Chart.Name "trading" }}
  ALLOW_LEADER_ELECTION: {{ $active | quote }}
  INITIAL_ROLE: "standby"
  LEADER_POD_LABEL: "exchange/role"
  {{- end }}
  {{- if eq .Chart.Name "wallet" }}
  RUN_WALLET_WORKERS: {{ $active | quote }}
  {{- end }}
  {{- if eq .Chart.Name "read-api" }}
  RUN_PROJECTION_WORKERS: {{ $active | quote }}
  {{- end }}
  {{- range $key, $value := .Values.config }}
  {{ $key }}: {{ $value | quote }}
  {{- end }}
---
apiVersion: apps/v1
kind: Deployment
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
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
        checksum/config: {{ toJson (dict "global" .Values.global "config" .Values.config) | sha256sum }}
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
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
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
{{- if .Values.pdb.enabled }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
spec:
  maxUnavailable: 1
  unhealthyPodEvictionPolicy: AlwaysAllow
  selector:
    matchLabels:
      {{- include "exchange-common.selector" . | nindent 6 }}
{{- end }}
{{- if .Values.autoscaling.enabled }}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata:
  name: {{ $name }}
  namespace: {{ .Release.Namespace }}
  labels:
    {{- include "exchange-common.labels" . | nindent 4 }}
spec:
  scaleTargetRef:
    apiVersion: apps/v1
    kind: Deployment
    name: {{ $name }}
  minReplicas: {{ .Values.autoscaling.minReplicas }}
  maxReplicas: {{ .Values.autoscaling.maxReplicas }}
  metrics:
    - type: ContainerResource
      containerResource:
        name: cpu
        container: {{ .Chart.Name }}
        target:
          type: Utilization
          averageUtilization: {{ .Values.autoscaling.targetCPUUtilizationPercentage }}
  behavior:
    scaleDown:
      stabilizationWindowSeconds: 300
      policies:
        - type: Pods
          value: 1
          periodSeconds: 60
    scaleUp:
      stabilizationWindowSeconds: 0
      policies:
        - type: Pods
          value: 3
          periodSeconds: 60
{{- end }}
{{- if eq .Chart.Name "trading" }}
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
{{- end }}
{{- end }}
