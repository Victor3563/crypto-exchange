variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.environment)
    error_message = "Укажите dev или prod."
  }
}

variable "regions" {
  type = map(object({
    cidr           = string
    zones          = list(string)
    node_type      = string
    nodes_per_zone = number
    databases      = set(string)
  }))
}

variable "storage" {
  type = map(object({
    instance   = string
    volumes    = number
    gib        = number
    iops       = number
    throughput = number
  }))
}

variable "kubernetes_version" {
  type = string
}

locals {
  name = "exchange-${var.environment}"
  subnets = merge([for region, config in var.regions : {
    for index, zone in config.zones : zone => {
      region  = region
      public  = cidrsubnet(config.cidr, 4, index)
      private = cidrsubnet(config.cidr, 4, index + 4)
    }
  }]...)
}
