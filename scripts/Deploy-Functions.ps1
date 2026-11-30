[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $FunctionAppName
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path (Join-Path $PSScriptRoot '..\src\functions')).Path
$staging = Join-Path ([System.IO.Path]::GetTempPath()) "reindex-functions-$([guid]::NewGuid())"
$previousLocation = (Get-Location).Path
$stagingCreated = $false
try {
    New-Item -ItemType Directory -Path $staging -ErrorAction Stop | Out-Null
    $stagingCreated = $true
    Copy-Item -Path (Join-Path $source '*') -Destination $staging -Recurse
    $modulePath = Join-Path $staging 'Modules'
    New-Item -ItemType Directory -Path $modulePath -ErrorAction Stop | Out-Null
    Save-Module -Name PnP.PowerShell -RequiredVersion '3.5.0' -Path $modulePath -ErrorAction Stop
    Set-Location $staging
    func azure functionapp publish $FunctionAppName --powershell
    if ($LASTEXITCODE -ne 0) {
        throw "Function deployment failed with exit code $LASTEXITCODE."
    }
} finally {
    Set-Location $previousLocation
    if ($stagingCreated -and (Test-Path -LiteralPath $staging)) {
        Remove-Item -LiteralPath $staging -Recurse -Force
    }
}
