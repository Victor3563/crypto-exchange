param(
  [string]$Terraform = "terraform",
  [string]$Helm = "helm",
  [string]$OutputDirectory = (Join-Path $PSScriptRoot "../tmp/platform-rendered"),
  [switch]$SkipTerraform
)

$ErrorActionPreference = "Stop"
$platform = Join-Path $PSScriptRoot "../infra/platform"
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $OutputDirectory "cache") | Out-Null

if (-not $SkipTerraform) {
  & $Terraform "-chdir=$platform" fmt -check -recursive
  if ($LASTEXITCODE -ne 0) { throw "terraform fmt failed" }
  & $Terraform "-chdir=$platform" init -backend=false -input=false
  if ($LASTEXITCODE -ne 0) { throw "terraform init failed" }
  & $Terraform "-chdir=$platform" validate
  if ($LASTEXITCODE -ne 0) { throw "terraform validate failed" }
}

foreach ($chart in @("base", "istiod", "gateway", "kube-prometheus-stack")) {
  $monitoring = $chart -eq "kube-prometheus-stack"
  $repository = if ($monitoring) { "https://prometheus-community.github.io/helm-charts" } else { "https://blob.istio.io/istio-release/charts" }
  $version = if ($monitoring) { "96.2.1" } else { "1.32.1" }
  $release = @{base = "istio-base"; istiod = "istiod"; gateway = "istio-ingressgateway"; "kube-prometheus-stack" = "monitoring" }[$chart]
  $namespace = if ($monitoring) { "monitoring" } elseif ($chart -eq "gateway") { "istio-ingress" } else { "istio-system" }
  $cache = Join-Path $OutputDirectory "cache"
  $pull = @(
    "pull", $chart, "--repo", $repository, "--version", $version, "--destination", $cache,
    "--repository-config", (Join-Path $OutputDirectory "repositories.yaml"),
    "--repository-cache", $cache
  )
  & $Helm @pull
  if ($LASTEXITCODE -ne 0) { throw "helm pull failed: $chart" }
  $package = Join-Path $cache "$chart-$version.tgz"
  foreach ($environment in @("dev", "prod")) {
    $arguments = @("--namespace", $namespace, "--kube-version", "1.34.0")
    if ($chart -eq "base") {
      $arguments += @("--set", "defaultRevision=default")
    } else {
      $prefix = if ($monitoring) { "monitoring" } else { $chart }
      $arguments += @("-f", (Join-Path $platform "$prefix-values-$environment.yaml"))
    }
    & $Helm lint $package --strict @arguments
    if ($LASTEXITCODE -ne 0) { throw "helm lint failed: $chart/$environment" }
    if ($monitoring) { $arguments += "--include-crds" }
    $rendered = & $Helm template $release $package @arguments
    if ($LASTEXITCODE -ne 0) { throw "helm template failed: $chart/$environment" }
    $rendered | Set-Content -LiteralPath (Join-Path $OutputDirectory "$chart-$environment.yaml") -Encoding utf8
    if ($monitoring) {
      foreach ($kind in @("prometheuses", "servicemonitors", "podmonitors", "prometheusrules")) {
        if (-not ($rendered -match "^  name: $kind\.monitoring\.coreos\.com$")) {
          throw "Required CRD missing: $kind/$environment"
        }
      }
      if (-not (($rendered -join "`n") -match '(?m)^kind: Deployment\nmetadata:\n  name: monitoring-kube-prometheus-operator$')) {
        throw "Prometheus Operator deployment missing: $environment"
      }
      foreach ($kind in @("Deployment", "Prometheus")) {
        if (-not ($rendered -match "^kind: $kind$")) { throw "Required kind missing: $kind/$environment" }
      }
    }
    Write-Output "Rendered $chart/$environment"
  }
}
