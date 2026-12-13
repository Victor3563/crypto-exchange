variable "environment" {
  type        = string
  description = "Окружение dev или prod."

  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Допустимы только dev и prod."
  }
}

variable "kubeconfig_path" {
  type        = string
  description = "Файл kubeconfig с региональными контекстами EKS."
  default     = "~/.kube/config"
}

variable "kube_contexts" {
  type        = map(string)
  description = "Регион AWS и имя контекста готового кластера."

  validation {
    condition = (
      toset(keys(var.kube_contexts)) == toset(var.environment == "dev" ? [
        "ap-northeast-1"
      ] : ["ap-northeast-1", "ap-southeast-1", "eu-central-1", "us-east-1", "sa-east-1"]) &&
      alltrue([for region, context in var.kube_contexts : context == "exchange-${var.environment}-${region}"])
    )
    error_message = "В dev используется только Токио, в prod нужны все пять регионов. Формат имени контекста exchange-<env>-<region>."
  }
}

variable "monitoring_values_file" {
  type        = string
  description = "Файл настроек мониторинга относительно infra/platform."

  validation {
    condition     = var.monitoring_values_file == "monitoring-values-${var.environment}.yaml"
    error_message = "Файл мониторинга должен соответствовать окружению."
  }
}
