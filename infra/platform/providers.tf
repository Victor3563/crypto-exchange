provider "helm" {
  alias = "tokyo"
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = lookup(var.kube_contexts, "ap-northeast-1", "exchange-${var.environment}-ap-northeast-1")
  }
}

provider "helm" {
  alias = "singapore"
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = lookup(var.kube_contexts, "ap-southeast-1", "exchange-${var.environment}-ap-southeast-1")
  }
}

provider "helm" {
  alias = "frankfurt"
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = lookup(var.kube_contexts, "eu-central-1", "exchange-${var.environment}-eu-central-1")
  }
}

provider "helm" {
  alias = "virginia"
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = lookup(var.kube_contexts, "us-east-1", "exchange-${var.environment}-us-east-1")
  }
}

provider "helm" {
  alias = "sao_paulo"
  kubernetes = {
    config_path    = pathexpand(var.kubeconfig_path)
    config_context = lookup(var.kube_contexts, "sa-east-1", "exchange-${var.environment}-sa-east-1")
  }
}

provider "kubernetes" {
  alias          = "tokyo"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = lookup(var.kube_contexts, "ap-northeast-1", "exchange-${var.environment}-ap-northeast-1")
}

provider "kubernetes" {
  alias          = "singapore"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = lookup(var.kube_contexts, "ap-southeast-1", "exchange-${var.environment}-ap-southeast-1")
}

provider "kubernetes" {
  alias          = "frankfurt"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = lookup(var.kube_contexts, "eu-central-1", "exchange-${var.environment}-eu-central-1")
}

provider "kubernetes" {
  alias          = "virginia"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = lookup(var.kube_contexts, "us-east-1", "exchange-${var.environment}-us-east-1")
}

provider "kubernetes" {
  alias          = "sao_paulo"
  config_path    = pathexpand(var.kubeconfig_path)
  config_context = lookup(var.kube_contexts, "sa-east-1", "exchange-${var.environment}-sa-east-1")
}
