param(
  [string]$Helm = "helm",
  [string]$KubernetesVersion = "1.34.0",
  [string]$OutputDirectory = (Join-Path $PSScriptRoot "../tmp/exchange-rendered")
)

$ErrorActionPreference = "Stop"
$deploy = Join-Path $PSScriptRoot "../deploy"
$Helm = (Get-Command $Helm -ErrorAction Stop).Source
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$cache = Join-Path $OutputDirectory "cache"
New-Item -ItemType Directory -Force -Path $OutputDirectory, $cache | Out-Null
$repositoryArguments = @("--repository-config", (Join-Path $cache "repositories.yaml"), "--repository-cache", $cache)

$chart = Join-Path $deploy "exchange"
foreach ($lock in Get-ChildItem -Path "$deploy/charts/*/Chart.lock", "$chart/Chart.lock" -File) {
  & $Helm dependency build $lock.DirectoryName --skip-refresh @repositoryArguments
  if ($LASTEXITCODE -ne 0) { throw "Dependency build failed: $($lock.DirectoryName)" }
}

foreach ($environment in @("dev", "prod")) {
  $regions = & python "$PSScriptRoot/check-manifests.py" --regions $environment
  if ($LASTEXITCODE -ne 0) { throw "Cannot read platform regions: $environment" }
  foreach ($region in $regions) {
    $values = Join-Path $chart "values-$environment.yaml"
    $arguments = @("--namespace", "exchange", "--kube-version", $KubernetesVersion, "-f", $values, "--set", "global.region=$region")
    & $Helm lint $chart --strict @arguments
    if ($LASTEXITCODE -ne 0) { throw "Helm lint failed: $environment/$region" }
    $rendered = & $Helm template exchange $chart @arguments
    if ($LASTEXITCODE -ne 0) { throw "Helm template failed: $environment/$region" }
    $file = Join-Path $OutputDirectory "$environment-$region.yaml"
    [IO.File]::WriteAllText($file, ($rendered -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
    Write-Output "Rendered $environment/$region"
  }
}
