<#
.SYNOPSIS
Updates CSV and downloadable HTML reports in the configured SharePoint destinations.

.DESCRIPTION
Runs every five minutes on a monitored UTC timer. Reads Table-backed run/site
progress and publishes changed snapshots without requesting any reindexing.
Requested runs are owned by StartReindexRun, which creates their initial reports.
Runs over 5,000 sites publish at most every 30 minutes because each publication
reads every site record; run status changes and smaller runs publish promptly.
No public HTTP report endpoint is exposed.

.NOTES
Deploy with Deploy-Functions.ps1 for PnP.PowerShell 3.5.0. Configure
REINDEX_TENANT_HOST, REINDEX_MANAGED_IDENTITY_CLIENT_ID, and REINDEX_STORAGE_ACCOUNT.
The identity needs Table access and write access to the report libraries.
Enable AzureWebJobs.PublishReindexReports.Disabled=false to refresh reports.
Preview runs also write reports. SharePoint permissions govern report access;
HTML may download rather than render. Publication errors are logged, persisted
when possible, and rethrown for monitoring; unchanged publication markers cause
retry on the next tick. Queue messages are never consumed by this function.
Legacy producer-only run records are skipped with a warning; their existing
reports are retained rather than blocking publication for asynchronous runs.
#>
param($Timer)

$ErrorActionPreference = 'Stop'
$operation = 'Configuration validation'
try {
    foreach ($name in @('REINDEX_TENANT_HOST', 'REINDEX_MANAGED_IDENTITY_CLIENT_ID')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }
    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Report.psm1" -Force -ErrorAction Stop
    Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
    $operation = 'Run lookup'
    $client = New-ReindexQueueClient
    $runs = @(Get-ReindexTableEntities -Client $client -Table ReindexRuns -Filter "PartitionKey eq 'Run'")
    $errors = [Collections.Generic.List[Exception]]::new()
    foreach ($run in $runs) {
        if (-not (Test-ReindexReportDue -Run $run)) { continue }
        try {
            Publish-ReindexReport -Client $client -Run $run
            Write-Information "Run $($run.RowKey) reports published to $($run.ReportDestinationUrl)."
        } catch {
            $failure = $_
            $errors.Add($failure.Exception)
            Write-Error -Message "Run $($run.RowKey) report publication failed; destination: $($run.ReportDestinationUrl). $($failure.Exception.Message)" -ErrorAction Continue
            try {
                Set-ReindexRun -Client $client -RunId $run.RowKey -Values @{ ReportError = $failure.Exception.Message }
            } catch {
                $errors.Add($_.Exception)
                Write-Error -Message "Run $($run.RowKey) report error persistence failed. $($_.Exception.Message)" -ErrorAction Continue
            }
        }
    }
    if ($errors.Count -gt 0) { throw [AggregateException]::new('Report publication failures require investigation.', $errors.ToArray()) }
} catch {
    Write-Error -Message "Report publisher failed during $operation. $($_.Exception.Message)" -ErrorAction Continue
    throw
}
