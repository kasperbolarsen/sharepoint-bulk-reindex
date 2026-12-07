[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $FunctionAppName
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '..\src')).Path
$staging = Join-Path ([System.IO.Path]::GetTempPath()) "reindex-operator-$([guid]::NewGuid())"
$previousLocation = (Get-Location).Path
$stagingCreated = $false
try {
    New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
    $stagingCreated = $true
    Copy-Item -Path (Join-Path $root 'operator-functions\*') -Destination $staging -Recurse -ErrorAction Stop
    Copy-Item -Path (Join-Path $root 'functions\Shared\*') -Destination (Join-Path $staging 'Shared') -Recurse -ErrorAction Stop
    $startPath = Join-Path $staging 'StartReindexRun'
    New-Item -ItemType Directory -Path $startPath -ErrorAction Stop | Out-Null
    Copy-Item -LiteralPath (Join-Path $root 'functions\StartReindexRun\run.ps1') -Destination $startPath -ErrorAction Stop
    $modulePath = Join-Path $staging 'Modules'
    New-Item -ItemType Directory -Path $modulePath -ErrorAction Stop | Out-Null
    Save-Module -Name PnP.PowerShell -RequiredVersion '3.5.0' -Path $modulePath -ErrorAction Stop
    Set-Location $staging
    func azure functionapp publish $FunctionAppName --powershell
    if ($LASTEXITCODE -ne 0) { throw "Operator function deployment failed with exit code $LASTEXITCODE." }
} finally {
    Set-Location $previousLocation
    if ($stagingCreated -and (Test-Path -LiteralPath $staging)) {
        Remove-Item -LiteralPath $staging -Recurse -Force
    }
}
