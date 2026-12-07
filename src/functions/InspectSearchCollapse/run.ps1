param($Request)

$ErrorActionPreference = 'Stop'
if ($env:REINDEX_SEARCH_DIAGNOSTIC_ENABLED -cne 'true') {
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 403
        ContentType = 'application/json'
        Body = '{"Error":"Search diagnostics are disabled."}'
    } -ErrorAction Stop
    return
}

Import-Module "$PSScriptRoot\..\Shared\Reindex.Search.psm1" -Force -ErrorAction Stop
try {
    if ($null -eq $Request) { throw [ArgumentException]::new('A JSON request body is required.') }
    $body = $Request.Body
    if ($body -is [string]) {
        try { $body = $body | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
        catch { throw [ArgumentException]::new('The request body must be JSON.') }
    }
    if ($body -isnot [System.Collections.IDictionary]) {
        throw [ArgumentException]::new('The request body must be a JSON object.')
    }
    $criteria = Get-ReindexSearchCriteria -Body $body
    if ($null -eq $criteria) { throw [ArgumentException]::new('SearchQuery is required.') }
    if ($body.Contains('CollapseSpecification')) {
        throw [ArgumentException]::new('CollapseSpecification is fixed to ListId:1 for this diagnostic.')
    }
} catch [ArgumentException] {
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 400
        ContentType = 'application/json'
        Body = (@{ Error = $_.Exception.Message } | ConvertTo-Json -Compress)
    } -ErrorAction Stop
    return
}

foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_HOST')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
        throw "Required setting $name is missing."
    }
}
$searchUrl = Get-ReindexSearchSiteUrl -TenantHost $env:REINDEX_TENANT_HOST
Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
$connection = Connect-PnPOnline -Url $searchUrl -ManagedIdentity `
    -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
if ($null -eq $connection) { throw 'Connect-PnPOnline returned no search connection.' }
$result = Get-ReindexSearchCollapseDiagnostic -Query $criteria.SearchQuery -Connection $connection
Push-OutputBinding -Name Response -Value @{
    StatusCode = 200
    ContentType = 'application/json'
    Headers = @{ 'Cache-Control' = 'no-store' }
    Body = ($result | ConvertTo-Json -Depth 6 -Compress)
} -ErrorAction Stop
