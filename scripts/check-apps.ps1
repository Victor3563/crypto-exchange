param(
  [string]$Helm = "helm",
  [string]$Kubeconform = "kubeconform",
  [string]$KubernetesVersion = "1.34.0",
  [string]$SchemaDirectory = "",
  [string]$OutputDirectory = (Join-Path $PSScriptRoot "../tmp/exchange-rendered")
)

$ErrorActionPreference = "Stop"
$deploy = Join-Path $PSScriptRoot "../deploy"
$Helm = (Get-Command $Helm -ErrorAction Stop).Source
$Kubeconform = (Get-Command $Kubeconform -ErrorAction Stop).Source
$OutputDirectory = [IO.Path]::GetFullPath($OutputDirectory)
$cache = Join-Path $OutputDirectory "cache"
New-Item -ItemType Directory -Force -Path $OutputDirectory, $cache | Out-Null
$repositoryArguments = @("--repository-config", (Join-Path $cache "repositories.yaml"), "--repository-cache", $cache)

foreach ($application in @("trading", "feed", "read-api", "wallet", "identity")) {
  & $Helm dependency build (Join-Path $deploy "charts/$application") --skip-refresh @repositoryArguments
  if ($LASTEXITCODE -ne 0) { throw "Dependency build failed: $application" }
}
$chart = Join-Path $deploy "exchange"
& $Helm dependency build $chart --skip-refresh @repositoryArguments
if ($LASTEXITCODE -ne 0) { throw "Dependency build failed: exchange" }

foreach ($environment in @("dev", "prod")) {
  $regions = if ($environment -eq "dev") { @("ap-northeast-1") } else { @("ap-northeast-1", "ap-southeast-1", "eu-central-1", "us-east-1", "sa-east-1") }
  foreach ($region in $regions) {
    $values = Join-Path $chart "values-$environment.yaml"
    $arguments = @("--namespace", "exchange", "--kube-version", $KubernetesVersion, "-f", $values, "--set", "global.region=$region")
    & $Helm lint $chart --strict @arguments
    if ($LASTEXITCODE -ne 0) { throw "Helm lint failed: $environment/$region" }
    $rendered = & $Helm template exchange $chart @arguments
    if ($LASTEXITCODE -ne 0) { throw "Helm template failed: $environment/$region" }
    $file = Join-Path $OutputDirectory "$environment-$region.yaml"
    [IO.File]::WriteAllText($file, ($rendered -join "`n") + "`n", [Text.UTF8Encoding]::new($false))
    $schemaArguments = @()
    if ($SchemaDirectory) {
      $schemaRoot = ([IO.Path]::GetFullPath($SchemaDirectory)).Replace("\", "/")
      $schemaArguments = @("-schema-location", "$schemaRoot/{{.ResourceKind}}.json")
    }
    & $Kubeconform -strict -summary -kubernetes-version $KubernetesVersion -cache $cache @schemaArguments $file
    if ($LASTEXITCODE -ne 0) { throw "Kubeconform failed: $environment/$region" }
    Write-Output "Checked $environment/$region"
  }
}
