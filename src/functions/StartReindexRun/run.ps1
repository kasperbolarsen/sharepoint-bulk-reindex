<#
.SYNOPSIS
Discovers selected SharePoint site collections and submits reindex work to a queue.

.DESCRIPTION
Runs once per authenticated HTTP POST to /api/reindex-runs.
Uses the configured managed identity to enumerate tenant sites, excludes redirect
sites, and applies REINDEX_SITE_INCLUDE_PATTERN, REINDEX_SITE_EXCLUDE_PATTERN,
and REINDEX_MAX_SITES before submitting one message per site to reindex-sites.
This function never requests reindexing itself.

.NOTES
Deploy with Deploy-Functions.ps1 to include PnP.PowerShell 3.5.0. Configure
REINDEX_MANAGED_IDENTITY_CLIENT_ID, REINDEX_TENANT_ADMIN_URL, REINDEX_TENANT_HOST,
the site filters, and the site limit in Function App settings. The identity
requires SharePoint Sites.FullControl.All and queue access through ReindexQueue.

Enable AzureWebJobs.StartReindexRun.Disabled=false to allow manual discovery.
POST to https://<function-app>.azurewebsites.net/api/reindex-runs with the
function key in the x-functions-key header and a JSON body containing the required
ReportDestinationUrl (an HTTPS document library/folder URL in the configured
tenant). Selection is controlled by Function App settings. The response contains
the run ID, selected site count, test mode, and validated ReportDestinationUrl.
Run/site progress is stored in Tables. Initial CSV and downloadable HTML reports
are created under <destination>/ReindexReports/<run-id>/ before queue submission.
The response includes HtmlReportUrl and CsvReportUrl. Enable PublishReindexReports
to update those files every five minutes. Each POST starts a new run.
Use REINDEX_TEST_MODE=true for preview messages; false produces live messages.
Enable ProcessReindexSite separately to consume the queue. Both functions are
disabled by default.

Invoke through the Azure Functions host, not as a standalone script:
Push-OutputBinding requires the host. Queue messages are delivered by the host
only after this function completes successfully; a run recorded as Failed should
have no delivered work. A run marked Queued whose sites remain Pending for long
after processing should be investigated for host delivery failure. Failures are
logged with run and operation context, then rethrown.
#>
param($Request)

$ErrorActionPreference = 'Stop'
$runId = [guid]::NewGuid().ToString()
$operation = 'Configuration validation'
$siteUrl = $null
$submittedCount = 0
$runRegistered = $false
$storageClient = $null
try {
    if ($env:REINDEX_TEST_MODE -cnotin @('true', 'false')) {
        throw 'REINDEX_TEST_MODE must be explicitly set to true or false.'
    }

    $requiredSettings = @(
        'REINDEX_MANAGED_IDENTITY_CLIENT_ID'
        'REINDEX_TENANT_HOST'
        'REINDEX_TENANT_ADMIN_URL'
        'REINDEX_SITE_INCLUDE_PATTERN'
        'REINDEX_MAX_SITES'
    )
    foreach ($name in $requiredSettings) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }

    $maxSites = 0
    if (-not [int]::TryParse($env:REINDEX_MAX_SITES, [ref] $maxSites) -or $maxSites -lt 1) {
        throw 'REINDEX_MAX_SITES must be a positive integer.'
    }

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    $operation = 'Report destination validation'
    if ($null -eq $Request) {
        throw 'A JSON request body containing ReportDestinationUrl is required.'
    }
    $body = $Request.Body
    if ($body -is [string]) {
        $body = $body | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    }
    if ($body -isnot [System.Collections.IDictionary] -or
        $body['ReportDestinationUrl'] -isnot [string] -or
        [string]::IsNullOrWhiteSpace($body['ReportDestinationUrl'])) {
        throw 'A JSON object containing a nonempty string ReportDestinationUrl is required.'
    }
    $reportDestinationUrl = Get-ReindexReportDestination -Url $body['ReportDestinationUrl'] -TenantHost $env:REINDEX_TENANT_HOST

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Report.psm1" -Force -ErrorAction Stop
    Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop

    $operation = 'Admin connection'
    $connection = Connect-PnPOnline -Url $env:REINDEX_TENANT_ADMIN_URL -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
    if ($null -eq $connection) {
        throw 'Connect-PnPOnline returned no admin connection.'
    }

    $operation = 'Site discovery'
    $sites = @(Get-PnPTenantSite -Connection $connection -Detailed -ErrorAction Stop)
    $operation = 'Site selection'
    $selected = @(Get-ReindexSiteSelection -Sites $sites -TenantHost $env:REINDEX_TENANT_HOST `
        -IncludePattern $env:REINDEX_SITE_INCLUDE_PATTERN -ExcludePattern $env:REINDEX_SITE_EXCLUDE_PATTERN `
        -MaxSites $maxSites)

    Write-Information "Run $runId selected $($selected.Count) site collections; test mode: $env:REINDEX_TEST_MODE."
    $operation = 'Report destination site lookup'
    $reportSiteUrl = Get-ReindexReportSite -Destination $reportDestinationUrl -Sites $sites
    $operation = 'Progress registration'
    $storageClient = New-ReindexQueueClient
    $run = @{
        RowKey = $runId
        SelectedSites = $selected.Count
        SubmittedSites = 0
        ProducerStatus = 'Preparing'
        ProducerError = ''
        TestMode = ($env:REINDEX_TEST_MODE -ceq 'true')
        StartedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        ReportDestinationUrl = $reportDestinationUrl
        ReportSiteUrl = $reportSiteUrl
        HtmlReportUrl = "$reportDestinationUrl/ReindexReports/$runId/report.html"
        CsvReportUrl = "$reportDestinationUrl/ReindexReports/$runId/report.csv"
        ReportVersion = [guid]::NewGuid().ToString()
        ReportPublishedVersion = ''
        ReportError = ''
    }
    Set-ReindexRun -Client $storageClient -RunId $runId -Values $run
    $runRegistered = $true
    foreach ($site in $selected) {
        Set-ReindexSiteProgress -Client $storageClient -RunId $runId -SiteUrl $site.Url         -Status Pending `
                    -Template $site.Template -SkipReportVersion
    }
    $run.ReportVersion = [guid]::NewGuid().ToString()
    Set-ReindexRun -Client $storageClient -RunId $runId -Values @{ ReportVersion = $run.ReportVersion }
    $operation = 'Initial report publication'
    Publish-ReindexReport -Client $storageClient -Run $run
    foreach ($site in $selected) {
        $siteUrl = [string] $site.Url
        $operation = 'Message serialization'
        $message = @{
            RunId = $runId
            SiteUrl = $siteUrl
            Template = [string] $site.Template
            TestMode = ($env:REINDEX_TEST_MODE -ceq 'true')
            ReportDestinationUrl = $reportDestinationUrl
        } | ConvertTo-Json -Compress -ErrorAction Stop
        $operation = 'Queue output submission'
        Push-OutputBinding -Name SitesToReindex -Value $message -ErrorAction Stop
        $submittedCount++
        Write-Information "Run $runId submitted site to queue output: $siteUrl; template: $($site.Template); archive status: $($site.ArchiveStatus)"
    }
    $operation = 'Run queue submission status'
    Set-ReindexRun -Client $storageClient -RunId $runId -Values @{
        ProducerStatus = 'Queued'
        SubmittedSites = $submittedCount
        ReportVersion = [guid]::NewGuid().ToString()
    }
    $operation = 'HTTP response'
    Push-OutputBinding -Name Response -Value @{
        StatusCode = 200
        ContentType = 'application/json'
        Body = (@{
            RunId = $runId
            SelectedSites = $selected.Count
            TestMode = ($env:REINDEX_TEST_MODE -ceq 'true')
            ReportDestinationUrl = $reportDestinationUrl
            HtmlReportUrl = $run.HtmlReportUrl
            CsvReportUrl = $run.CsvReportUrl
        } | ConvertTo-Json -Compress)
    } -ErrorAction Stop
} catch {
    $failure = $_
    Write-Error -Message "Run $runId failed during $operation; site: $siteUrl; submitted to output binding: $submittedCount (delivery not confirmed). $($_.Exception.Message)" `
        -ErrorAction Continue
    if ($operation -eq 'Report destination validation') {
        Push-OutputBinding -Name Response -Value @{
            StatusCode = 400
            ContentType = 'application/json'
            Body = (@{ Error = $failure.Exception.Message } | ConvertTo-Json -Compress)
        } -ErrorAction Stop
        return
    }
    if ($runRegistered) {
        try {
            Set-ReindexRun -Client $storageClient -RunId $runId -Values @{
                ProducerStatus = 'Failed'
                ProducerError = $failure.Exception.Message
                SubmittedSites = $submittedCount
                ReportVersion = [guid]::NewGuid().ToString()
            }
        } catch {
            Write-Error -Message "Run $runId could not persist its start failure. $($_.Exception.Message)" -ErrorAction Continue
        }
    }
    throw $failure
}
