terraform {
  required_providers {
    helm = {
      source = "hashicorp/helm"
    }
    kubernetes = {
      source = "hashicorp/kubernetes"
    }
  }
}

variable "region" {
  type = string
}

variable "istiod_values" {
  type = string
}

variable "gateway_values" {
  type = string
}

variable "monitoring_values" {
  type = string
}

resource "kubernetes_storage_class_v1" "gp3" {
  metadata {
    name = "gp3"
  }
  storage_provisioner    = "ebs.csi.aws.com"
  reclaim_policy         = "Retain"
  volume_binding_mode    = "WaitForFirstConsumer"
  allow_volume_expansion = true
  parameters = {
    type      = "gp3"
    encrypted = "true"
  }
}

resource "helm_release" "base" {
  name             = "istio-base"
  repository       = "https://blob.istio.io/istio-release/charts"
  chart            = "base"
  version          = "1.32.1"
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
  timeout          = 600
  values           = [yamlencode({ defaultRevision = "default" })]
}

resource "helm_release" "istiod" {
  name             = "istiod"
  repository       = helm_release.base.repository
  chart            = "istiod"
  version          = helm_release.base.version
  namespace        = "istio-system"
  create_namespace = true
  wait             = true
  timeout          = 600
  values           = [var.istiod_values]
  depends_on       = [helm_release.base]
}

resource "helm_release" "gateway" {
  name             = "istio-ingressgateway"
  repository       = helm_release.base.repository
  chart            = "gateway"
  version          = helm_release.base.version
  namespace        = "istio-ingress"
  create_namespace = true
  wait             = true
  timeout          = 600
  values           = [var.gateway_values]
  depends_on       = [helm_release.istiod]
}

resource "helm_release" "monitoring" {
  name             = "monitoring"
  repository       = "https://prometheus-community.github.io/helm-charts"
  chart            = "kube-prometheus-stack"
  version          = "96.2.1"
  namespace        = "monitoring"
  create_namespace = true
  wait             = true
  timeout          = 600
  values           = [var.monitoring_values]
  depends_on       = [kubernetes_storage_class_v1.gp3]
}

output "region" {
  value = var.region
}

output "releases" {
  value = {
    base       = helm_release.base.name
    istiod     = helm_release.istiod.name
    gateway    = helm_release.gateway.name
    monitoring = helm_release.monitoring.name
  }
}
