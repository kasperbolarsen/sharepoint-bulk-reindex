<#
.SYNOPSIS
Pauses, resumes or stops a reindex run.

.DESCRIPTION
Runs once per authenticated HTTP POST to /api/reindex-runs/{runId}/{action},
where action is pause, resume or stop. Pause holds a Running run; resume returns
a Paused run to Running; stop ends a Requested, Discovering, Running or Paused
run permanently. The worker only processes Running runs, so a site already in
progress finishes, but no new site starts after the change.

.NOTES
Enable AzureWebJobs.ControlReindexRun.Disabled=false and call with the function
key in x-functions-key. Returns 200 with RunId and Status, 400 for an invalid run
ID or action, 404 for an unknown run, and 409 when the run's state does not allow
the action or changed concurrently. The update uses an ETag, so it never
overwrites a concurrent status change. Requires REINDEX_STORAGE_ACCOUNT and Table
access for the managed identity.
#>
param($Request)

$ErrorActionPreference = 'Stop'
$operation = 'Request validation'

function Write-ReindexResponse {
    param([int] $StatusCode, [hashtable] $Body)
    Push-OutputBinding -Name Response -Value @{
        StatusCode = $StatusCode
        ContentType = 'application/json'
        Body = ($Body | ConvertTo-Json -Compress)
    } -ErrorAction Stop
}

try {
    $runId = [guid]::Empty
    if (-not [guid]::TryParse([string] $Request.Params.runId, [ref] $runId) -or $runId -eq [guid]::Empty) {
        Write-ReindexResponse -StatusCode 400 -Body @{ Error = 'The run ID must be a GUID.' }
        return
    }
    $action = switch -Exact ([string] $Request.Params.action) {
        'pause' { 'Pause' }
        'resume' { 'Resume' }
        'stop' { 'Stop' }
        default { $null }
    }
    if ($null -eq $action) {
        Write-ReindexResponse -StatusCode 400 -Body @{ Error = 'The action must be pause, resume or stop.' }
        return
    }

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop

    $operation = 'Run lookup'
    $client = New-ReindexQueueClient
    $run = Get-ReindexRun -Client $client -RunId $runId
    if ($null -eq $run) {
        Write-ReindexResponse -StatusCode 404 -Body @{ Error = "Run $runId was not found." }
        return
    }
    $current = [string] $run.Status
    try {
        $next = Get-ReindexRunTransition -CurrentStatus $current -Action $action
    } catch {
        Write-ReindexResponse -StatusCode 409 -Body @{ Error = "Cannot $($action.ToLowerInvariant()) a run in state $current."; Status = $current }
        return
    }

    $operation = 'Run status update'
    try {
        Set-ReindexRun -Client $client -RunId $runId -IfMatch $run.ETag -Values @{
            Status = $next
            "$($action)RequestedUtc" = [DateTimeOffset]::UtcNow.ToString('o')
            ReportVersion = [guid]::NewGuid().ToString()
        }
    } catch [InvalidOperationException] {
        Write-ReindexResponse -StatusCode 409 -Body @{ Error = 'The run changed concurrently; read its status and retry.' }
        return
    }
    Write-Information "Run $runId changed from $current to $next by $action."
    Write-ReindexResponse -StatusCode 200 -Body @{ RunId = $runId.ToString(); Status = $next; PreviousStatus = $current }
} catch {
    Write-Error -Message "Run control failed during $operation. $($_.Exception.Message)" -ErrorAction Continue
    throw
}
