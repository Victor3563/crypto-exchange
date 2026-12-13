output "releases" {
  description = "Установленные релизы по регионам."
  value = merge([
    for cluster in concat(module.tokyo, module.singapore, module.frankfurt, module.virginia, module.sao_paulo) : {
      (cluster.region) = cluster.releases
    }
  ]...)
}
