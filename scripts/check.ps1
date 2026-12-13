param(
  [string]$SchemaDirectory = "",
  [string]$Bash = "bash"
)

$ErrorActionPreference = "Stop"
Push-Location (Join-Path $PSScriptRoot "..")
try {
  & $Bash -n infra/terraform/postgres/install.sh
  if ($LASTEXITCODE -ne 0) { throw "Invalid PostgreSQL bootstrap script" }

  terraform -chdir=infra/terraform fmt -check -recursive
  if ($LASTEXITCODE -ne 0) { throw "terraform fmt failed" }
  terraform -chdir=infra/terraform init -backend=false -input=false
  if ($LASTEXITCODE -ne 0) { throw "terraform init failed" }
  terraform -chdir=infra/terraform validate
  if ($LASTEXITCODE -ne 0) { throw "terraform validate failed" }

  & "$PSScriptRoot/check-apps.ps1" -SchemaDirectory $SchemaDirectory
  & "$PSScriptRoot/check-platform.ps1"
} finally {
  Pop-Location
}
