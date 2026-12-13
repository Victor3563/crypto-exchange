locals {
  istiod_values     = file("${path.module}/istiod-values-${var.environment}.yaml")
  gateway_values    = file("${path.module}/gateway-values-${var.environment}.yaml")
  monitoring_values = file("${path.module}/${var.monitoring_values_file}")
}

module "tokyo" {
  source = "./modules/cluster"
  count  = contains(keys(var.kube_contexts), "ap-northeast-1") ? 1 : 0
  providers = {
    helm       = helm.tokyo
    kubernetes = kubernetes.tokyo
  }
  region            = "ap-northeast-1"
  istiod_values     = local.istiod_values
  gateway_values    = local.gateway_values
  monitoring_values = local.monitoring_values
}

module "singapore" {
  source = "./modules/cluster"
  count  = contains(keys(var.kube_contexts), "ap-southeast-1") ? 1 : 0
  providers = {
    helm       = helm.singapore
    kubernetes = kubernetes.singapore
  }
  region            = "ap-southeast-1"
  istiod_values     = local.istiod_values
  gateway_values    = local.gateway_values
  monitoring_values = local.monitoring_values
}

module "frankfurt" {
  source = "./modules/cluster"
  count  = contains(keys(var.kube_contexts), "eu-central-1") ? 1 : 0
  providers = {
    helm       = helm.frankfurt
    kubernetes = kubernetes.frankfurt
  }
  region            = "eu-central-1"
  istiod_values     = local.istiod_values
  gateway_values    = local.gateway_values
  monitoring_values = local.monitoring_values
}

module "virginia" {
  source = "./modules/cluster"
  count  = contains(keys(var.kube_contexts), "us-east-1") ? 1 : 0
  providers = {
    helm       = helm.virginia
    kubernetes = kubernetes.virginia
  }
  region            = "us-east-1"
  istiod_values     = local.istiod_values
  gateway_values    = local.gateway_values
  monitoring_values = local.monitoring_values
}

module "sao_paulo" {
  source = "./modules/cluster"
  count  = contains(keys(var.kube_contexts), "sa-east-1") ? 1 : 0
  providers = {
    helm       = helm.sao_paulo
    kubernetes = kubernetes.sao_paulo
  }
  region            = "sa-east-1"
  istiod_values     = local.istiod_values
  gateway_values    = local.gateway_values
  monitoring_values = local.monitoring_values
}
