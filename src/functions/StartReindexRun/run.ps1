<#
.SYNOPSIS
Starts a SharePoint reindex run or returns a search-only preview CSV.

.DESCRIPTION
Runs once per authenticated HTTP POST to /api/reindex-runs.
PreviewMode=true executes SearchQuery and returns one representative search row
per distinct owning-web/list identity as a CSV attachment (HTTP 200).
No run, storage, queue, SharePoint report, or library metadata lookup is involved.
Server-side collapse is temporarily disabled, including when a legacy
CollapseSpecification is supplied. OneDrive, content-storage containers,
subsite lists, and site-only (empty GUID ListId) rows are excluded with warnings.
When SPWebUrl is missing, the list GUID is verified in the site collection's
root web. Per-result failures appear in CSV and processing continues; page
failures, including the StartRow limit, yield an explicitly incomplete CSV.
CSV formulas are neutralized. Large previews remain subject to the HTTP response timeout.
Preview uses REST postquery with a Modern Search-style fixed QueryTemplate,
Local SharePoint Results and the configured tenant-root managed-identity context.
Full-run search discovery uses the same requests, connection context and pager:
500-row uncollapsed pages, local hash-set deduplication, no query rewriting and
the same StartRow limit. Title/Path describe the first matching row per target.

When PreviewMode is false or omitted, validates configuration and the required
ReportDestinationUrl, registers a run, publishes an initial report, enqueues
discovery and returns 202. Supply SearchQuery for search-selected runs, or omit
search criteria for site discovery. Legacy CollapseSpecification is ignored.
REINDEX_TEST_MODE=true keeps those runs in dry-run mode independently of the
search-only preview option. This function never requests reindexing itself.

.NOTES
Deploy with Deploy-Functions.ps1 to include PnP.PowerShell 3.5.0. Configure
REINDEX_MANAGED_IDENTITY_CLIENT_ID, REINDEX_TENANT_ADMIN_URL, REINDEX_TENANT_HOST,
REINDEX_SITE_INCLUDE_PATTERN, REINDEX_TEST_MODE, and REINDEX_STORAGE_ACCOUNT.
The identity requires SharePoint Sites.FullControl.All, queue and table access.

Enable AzureWebJobs.StartReindexRun.Disabled=false to allow starts. POST with the
function key in x-functions-key and a JSON object. Search-only preview requires
just SearchQuery and PreviewMode=true; the
managed identity connects to the configured tenant root site.
Other requests require ReportDestinationUrl, an HTTPS library/folder URL in the
configured tenant, and return RunId, TestMode, Status and report URLs.
Invalid input returns 400. Only non-preview requests create runs.
Failures after a run is recorded mark it Failed and are rethrown for monitoring.
#>
param($Request)

$ErrorActionPreference = 'Stop'
$runId = [guid]::NewGuid().ToString()
$operation = 'Configuration validation'
$runRegistered = $false
$discoverySubmitted = $false
$storageClient = $null

function Write-ReindexResponse {
    param([int] $StatusCode, [hashtable] $Body)
    Push-OutputBinding -Name Response -Value @{
        StatusCode = $StatusCode
        ContentType = 'application/json'
        Body = ($Body | ConvertTo-Json -Compress)
    } -ErrorAction Stop
}

try {
    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Search.psm1" -Force -ErrorAction Stop
    $operation = 'Request validation'
    if ($null -eq $Request) {
        throw [ArgumentException]::new('A JSON request body is required.')
    }
    $body = $Request.Body
    if ($body -is [string]) {
        try { $body = $body | ConvertFrom-Json -AsHashtable -ErrorAction Stop } catch { throw [ArgumentException]::new('The request body must be JSON.') }
    }
    if ($body -isnot [System.Collections.IDictionary]) {
        throw [ArgumentException]::new('The request body must be a JSON object.')
    }
    $operation = 'Preview mode validation'
    if ($body.Contains('PreviewMode') -and $body['PreviewMode'] -isnot [bool]) {
        throw [ArgumentException]::new('PreviewMode must be a JSON boolean when supplied.')
    }
    if ($body.Contains('PreviewMode') -and $body['PreviewMode']) {
        $operation = 'Search preview validation'
        $criteria = Get-ReindexSearchCriteria -Body $body
        if ($null -eq $criteria) { throw [ArgumentException]::new('SearchQuery is required for a search-only preview.') }
        foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_HOST')) {
            if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
                throw "Required setting $name is missing."
            }
        }
        $searchUrl = Get-ReindexSearchSiteUrl -TenantHost $env:REINDEX_TENANT_HOST
        $preview = $null
        try {
            $operation = 'PnP module loading'
            Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
            $operation = 'Search connection'
            $connection = Connect-PnPOnline -Url $searchUrl -ManagedIdentity `
                -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
            if ($null -eq $connection) { throw 'Connect-PnPOnline returned no search connection.' }
        } catch {
            $detail = "$operation failed: $($_.Exception.Message)"
            Write-Warning $detail
            $preview = New-ReindexSearchFailurePreview -Message $detail
        }
        if ($null -eq $preview) {
            $operation = 'Search preview'
            $preview = Get-ReindexSearchPreviewCsv -Query $criteria.SearchQuery `
                -CollapseSpecification $criteria.CollapseSpecification -Connection $connection -TenantHost $env:REINDEX_TENANT_HOST
        }
        $operation = 'CSV response'
        Push-OutputBinding -Name Response -Value @{
            StatusCode = 200
            ContentType = 'text/csv; charset=utf-8'
            Headers = @{
                'Content-Disposition' = 'attachment; filename="search-preview.csv"'
                'Cache-Control' = 'no-store'
                'X-Reindex-Result-Count' = [string]$preview.ResultCount
                'X-Reindex-Error-Count' = [string]$preview.ErrorCount
                'X-Reindex-Inventory-Status' = if ($preview.ErrorCount -gt 0) { 'Incomplete' } else { 'Complete' }
                'Access-Control-Expose-Headers' = 'X-Reindex-Result-Count, X-Reindex-Error-Count, X-Reindex-Inventory-Status'
            }
            Body = $preview.Csv
        } -ErrorAction Stop
        Write-Information "Search-only preview returned $($preview.ResultCount) distinct list targets and $($preview.ErrorCount) errors; no run was created."
        return
    }

    $operation = 'Configuration validation'
    if ($env:REINDEX_TEST_MODE -cnotin @('true', 'false')) {
        throw 'REINDEX_TEST_MODE must be explicitly set to true or false.'
    }
    foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_HOST', 'REINDEX_TENANT_ADMIN_URL', 'REINDEX_SITE_INCLUDE_PATTERN')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }
    $operation = 'Report destination validation'
    if ($body['ReportDestinationUrl'] -isnot [string] -or [string]::IsNullOrWhiteSpace($body['ReportDestinationUrl'])) {
        throw [ArgumentException]::new('A JSON object containing a nonempty string ReportDestinationUrl is required.')
    }
    try {
        $reportDestinationUrl = Get-ReindexReportDestination -Url $body['ReportDestinationUrl'] -TenantHost $env:REINDEX_TENANT_HOST
    } catch {
        throw [ArgumentException]::new($_.Exception.Message)
    }
    $criteria = Get-ReindexSearchCriteria -Body $body
    $testMode = $env:REINDEX_TEST_MODE -ceq 'true'
    if ($body.Contains('PreviewMode') -and -not $body['PreviewMode'] -and $env:REINDEX_TEST_MODE -ceq 'true') {
        Write-Warning 'REINDEX_TEST_MODE=true keeps this reindex run in dry-run mode; no reindex requests will be submitted.'
    }

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Report.psm1" -Force -ErrorAction Stop
    Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop

    $operation = 'Admin connection'
    $connection = Connect-PnPOnline -Url $env:REINDEX_TENANT_ADMIN_URL -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
    if ($null -eq $connection) { throw 'Connect-PnPOnline returned no admin connection.' }
    $operation = 'Report destination site lookup'
    $reportSiteUrl = Get-ReindexReportSite -Destination $reportDestinationUrl -Connection $connection

    $operation = 'Run registration'
    $storageClient = New-ReindexQueueClient
    $run = @{
        RowKey = $runId
        Status = 'Requested'
        StatusError = ''
        SelectedSites = 0
        TestMode = $testMode
        StartedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        ReportDestinationUrl = $reportDestinationUrl
        ReportSiteUrl = $reportSiteUrl
        HtmlReportUrl = "$reportDestinationUrl/ReindexReports/$runId/report.html"
        CsvReportUrl = "$reportDestinationUrl/ReindexReports/$runId/report.csv"
        ReportVersion = [guid]::NewGuid().ToString()
        ReportPublishedVersion = ''
        ReportError = ''
        TargetType = if ($null -ne $criteria) { 'List' } else { 'Site' }
        SelectedTargets = 0
    }
    if ($null -ne $criteria) {
        $run.SearchQuery = $criteria.SearchQuery
        if (-not [string]::IsNullOrWhiteSpace($criteria.CollapseSpecification)) {
            $run.CollapseSpecification = $criteria.CollapseSpecification
        }
    }
    Set-ReindexRun -Client $storageClient -RunId $runId -Values $run
    $runRegistered = $true
    $operation = 'Initial report publication'
    Publish-ReindexReport -Client $storageClient -Run $run
    $operation = 'Discovery submission'
    Send-ReindexQueueMessage -Client $storageClient -Queue 'reindex-discovery' -Text (@{ RunId = $runId } | ConvertTo-Json -Compress)
    $discoverySubmitted = $true
    Write-Information "Run $runId requested; discovery queued; test mode: $testMode; reports: $reportDestinationUrl."

    $operation = 'HTTP response'
    Write-ReindexResponse -StatusCode 202 -Body @{
        RunId = $runId
        Status = 'Requested'
        TestMode = $run.TestMode
        PreviewMode = $false
        TargetType = $run.TargetType
        ReportDestinationUrl = $reportDestinationUrl
        HtmlReportUrl = $run.HtmlReportUrl
        CsvReportUrl = $run.CsvReportUrl
    }
} catch {
    $failure = $_
    Write-Error -Message "Run $runId failed during $operation. $($failure.Exception.Message)" -ErrorAction Continue
    if ($runRegistered -and -not $discoverySubmitted) {
        try {
            Set-ReindexRun -Client $storageClient -RunId $runId -Values @{
                Status = 'Failed'
                StatusError = "$operation failed: $($failure.Exception.Message)"
                ReportVersion = [guid]::NewGuid().ToString()
            }
        } catch {
            Write-Error -Message "Run $runId could not persist its start failure. $($_.Exception.Message)" -ErrorAction Continue
        }
    }
    if ($failure.Exception -is [ArgumentException]) {
        Write-ReindexResponse -StatusCode 400 -Body @{ Error = $failure.Exception.Message }
        return
    }
    throw $failure
}
