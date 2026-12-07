param($Request)

$ErrorActionPreference = 'Stop'
Import-Module "$PSScriptRoot\..\Shared\Reindex.OperatorAuth.psm1" -Force -ErrorAction Stop

try {
    $principal = Get-ReindexOperatorPrincipal -Headers $Request.Headers
} catch [System.UnauthorizedAccessException] {
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 401
        ContentType = 'application/json'
        Body = '{"Error":"A valid delegated operator identity is required."}'
    }
    return
}

if ($principal.IsOperator -ne $true) {
    Write-Warning "Operator $($principal.ObjectId) does not have the required app role."
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 403
        ContentType = 'application/json'
        Body = '{"Error":"The Reindex.Operator app role is required."}'
    }
    return
}

$body = $Request.Body
if ($body -is [string]) {
    try { $body = $body | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    catch { $body = $null }
}
if ($body -isnot [System.Collections.IDictionary] -or
    $body['SearchQuery'] -isnot [string] -or
    [string]::IsNullOrWhiteSpace($body['SearchQuery'])) {
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 400
        ContentType = 'application/json'
        Body = '{"Error":"SearchQuery is required for list discovery."}'
    }
    return
}

Write-Information "Authorized operator $($principal.ObjectId) submitted a list discovery request."
& "$PSScriptRoot\..\StartReindexRun\run.ps1" $Request
