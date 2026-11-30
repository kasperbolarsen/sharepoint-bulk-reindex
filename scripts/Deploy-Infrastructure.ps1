[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string] $ResourceGroup,

    [Parameter(Mandatory)]
    [string] $ParameterFile
)

$ErrorActionPreference = 'Stop'
$template = Join-Path $PSScriptRoot '..\infra\main.bicep'
$resolvedParameters = (Resolve-Path $ParameterFile).Path
az deployment group create --resource-group $ResourceGroup --template-file $template --parameters $resolvedParameters
if ($LASTEXITCODE -ne 0) {
    throw "Infrastructure deployment failed with exit code $LASTEXITCODE."
}
