<#
.SYNOPSIS
Consumes queued site work and requests SharePoint search reindexing.

.DESCRIPTION
Runs every minute by default, using REINDEX_PROCESSING_SCHEDULE in UTC.
Reads at most one message from reindex-sites using managed identity.
Expects JSON containing RunId (nonempty GUID), SiteUrl, Template, and TestMode
(boolean). Revalidates each site against the current tenant host and filters,
then uses managed identity and Request-PnPReIndexWeb to submit the request.
Acceptance means a request was submitted, not that indexing has completed.

.NOTES
Deploy with Deploy-Functions.ps1 to include PnP.PowerShell 3.5.0. Configure
REINDEX_MANAGED_IDENTITY_CLIENT_ID, REINDEX_TENANT_ADMIN_URL, REINDEX_TENANT_HOST,
and the include/exclude filters. The identity requires SharePoint
Sites.FullControl.All, queue access, and Storage Table Data Contributor using
REINDEX_STORAGE_ACCOUNT.

Enable AzureWebJobs.ProcessReindexSite.Disabled=false to consume queued work.
Keep REINDEX_TEST_MODE=true for previews: if either the app setting or message
TestMode is true, the message is consumed without requesting reindexing.
Live work requires both to be false. Both functions are disabled by default.

Invoke through the Azure Functions host. The monitored timer is singleton
within this Function App. Messages are hidden for ten minutes while processing
and deleted only after success, preview, or an explicit filter skip. Failures
are logged and rethrown; the message becomes visible again after ten minutes.
Known deleted, renamed, locked, and archived sites are logged as skipped.
HTTP 429/503 uses Retry-After or exponential backoff; throttling never causes
poison transfer. Confirmed tenant-wide authentication failures suspend the
worker. Backoff/suspension is stored in ReindexRuns (System/Worker); see the
deployment guide for recovery. Other failures are moved to reindex-sites-poison
on the fifth failed dequeue. New runs persist progress before acknowledgement;
already recorded terminal outcomes are acknowledged without another request.
Legacy untracked work still processes without a report. A request accepted before
a failed status write can still repeat; do not run another consumer.
#>
param($Timer)

$ErrorActionPreference = 'Stop'
$runId = 'unavailable'
$siteUrl = $null
$operation = 'Configuration validation'
$queueMessage = $null
$queueClient = $null
$acknowledging = $false
$sharePointOperation = $false
$adminConnection = $null
$tracking = $false

function Save-ReindexMessageProgress {
    param([string] $Status, [string] $Reason, [string] $ErrorMessage)
    if (-not $tracking) { return }
    $parameters = @{
        Client = $queueClient
        RunId = $runId
        SiteUrl = $siteUrl
        Status = $Status
        Attempts = $queueMessage.DequeueCount
    }
    if ($PSBoundParameters.ContainsKey('Reason')) { $parameters.Reason = $Reason }
    if ($PSBoundParameters.ContainsKey('ErrorMessage')) { $parameters.ErrorMessage = $ErrorMessage }
    Set-ReindexSiteProgress @parameters
}

try {
    if ($env:REINDEX_TEST_MODE -cnotin @('true', 'false')) {
        throw 'REINDEX_TEST_MODE must be explicitly set to true or false.'
    }

    $operation = 'Queue connection'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    $queueClient = New-ReindexQueueClient
    $operation = 'Worker control lookup'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Control.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    $control = Get-ReindexWorkerControl -Client $queueClient
    if ($null -ne $control) {
        if ($control.Status -eq 'Suspended') {
            Write-Warning "Worker suspended: $($control.Reason). Fix authentication and clear the System/Worker control record before resuming."
            return
        }
        if ($control.Status -eq 'Backoff' -and [DateTimeOffset]::Parse($control.NotBeforeUtc) -gt [DateTimeOffset]::UtcNow) {
            Write-Information "Worker backoff until $($control.NotBeforeUtc); no message dequeued."
            return
        }
    }
    $operation = 'Queue receive'
    $queueMessage = Receive-ReindexQueueMessage -Client $queueClient
    if ($null -eq $queueMessage) {
        Write-Information 'No reindex work is currently visible in the queue.'
        return
    }
    $operation = 'Queue message parsing'
    $json = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($queueMessage.EncodedText))
    $message = $json | ConvertFrom-Json -AsHashtable -ErrorAction Stop

    $operation = 'Queue message validation'
    $parsedRunId = [guid]::Empty
    if ($null -eq $message -or
        -not [guid]::TryParse([string] $message.RunId, [ref] $parsedRunId) -or
        $parsedRunId -eq [guid]::Empty -or
        $message.TestMode -isnot [bool]) {
        throw 'Queue message must contain a valid RunId and a boolean TestMode.'
    }
    $runId = $parsedRunId.ToString()
    $siteUrl = [string] $message.SiteUrl

    $operation = 'Configuration validation'
    foreach ($name in @('REINDEX_TENANT_HOST', 'REINDEX_SITE_INCLUDE_PATTERN')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }

    # Revalidate queued work against the current allowlist before touching SharePoint.
    $operation = 'Site selection'
    $selected = @(Get-ReindexSiteSelection -Sites @(@{
        Url = $siteUrl
        Template = [string] $message.Template
    }) -TenantHost $env:REINDEX_TENANT_HOST -IncludePattern $env:REINDEX_SITE_INCLUDE_PATTERN `
        -ExcludePattern $env:REINDEX_SITE_EXCLUDE_PATTERN -MaxSites 1)

    $operation = 'Progress lookup'
    $run = Get-ReindexRun -Client $queueClient -RunId $runId
    if ($null -eq $run) {
        if ($message.ContainsKey('ReportDestinationUrl')) { throw 'Run progress record is missing for report-enabled work.' }
        Write-Information "Run $runId is legacy untracked work; no persistent report will be generated."
    } else {
        $progress = Get-ReindexSiteProgress -Client $queueClient -RunId $runId -SiteUrl $siteUrl
        if ($null -eq $progress -or (Get-ReindexSiteKey $progress.SiteUrl) -ne (Get-ReindexSiteKey $siteUrl) -or
            $progress.Status -notin @('Pending', 'Processing', 'RequestAccepted', 'Skipped', 'Failed', 'Preview')) {
            throw 'Site progress record is missing or invalid.'
        }
        $tracking = $true
        if ($progress.Status -in @('RequestAccepted', 'Skipped', 'Failed', 'Preview')) {
            $operation = 'Recorded outcome acknowledgement'
            $acknowledging = $true
            Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
            Write-Information "Run $runId acknowledged recorded outcome $($progress.Status) for $siteUrl without reindexing."
            return
        }
    }

    if ($selected.Count -eq 0) {
        Write-Warning "Run $runId skipped site ${siteUrl}: it no longer matches the site selection."
        $operation = 'Queue acknowledgement'
        $acknowledging = $true
        Save-ReindexMessageProgress -Status Skipped -Reason 'NoLongerSelected'
        Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
        return
    }

    if ($message.TestMode -or $env:REINDEX_TEST_MODE -ceq 'true') {
        Write-Information "Preview run $runId would request reindexing for $siteUrl."
        $operation = 'Queue acknowledgement'
        $acknowledging = $true
        Save-ReindexMessageProgress -Status Preview -Reason 'Preview mode'
        Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
        return
    }

    $operation = 'Configuration validation'
    foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_ADMIN_URL')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }

    $operation = 'Processing status persistence'
    Save-ReindexMessageProgress -Status Processing
    $operation = 'PnP module loading'
    Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
    $sharePointOperation = $true
    $operation = 'Admin connection'
    $adminConnection = Connect-PnPOnline -Url $env:REINDEX_TENANT_ADMIN_URL -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID `
        -ReturnConnection -ErrorAction Stop
    if ($null -eq $adminConnection) { throw 'Connect-PnPOnline returned no admin connection.' }
    $operation = 'Tenant access probe'
    $tenant = Get-PnPTenant -Connection $adminConnection -ErrorAction Stop
    if ($null -eq $tenant) { throw 'Tenant access probe returned no tenant.' }

    $operation = 'Site state lookup'
    # Filter avoids ambiguous SpoNoSiteException failures from the Identity lookup.
    $filter = "Url -eq '$($siteUrl.Replace("'", "''"))'"
    $currentSites = @(Get-PnPTenantSite -Filter $filter -Connection $adminConnection -Detailed -ErrorAction Stop)
    $disposition = if ($currentSites.Count -eq 0) {
        'DeletedOrRenamed'
    } elseif ($currentSites.Count -eq 1) {
        Get-ReindexSiteDisposition -Site $currentSites[0] -RequestedUrl $siteUrl
    } else {
        throw 'Current site lookup returned more than one site.'
    }
    if ($disposition -ne 'Eligible') {
        Write-Warning "Run $runId skipped site ${siteUrl}: $disposition."
        $operation = 'Queue acknowledgement'
        $acknowledging = $true
        $sharePointOperation = $false
        Save-ReindexMessageProgress -Status Skipped -Reason $disposition
        Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
        return
    }
    $operation = 'Site connection'
    $connection = Connect-PnPOnline -Url $siteUrl -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID `
        -ReturnConnection -ValidateConnection -ErrorAction Stop
    if ($null -eq $connection) {
        throw 'Connect-PnPOnline returned no site connection.'
    }

    $operation = 'Reindex request'
    Request-PnPReIndexWeb -Connection $connection -ErrorAction Stop
    Write-Information "Run $runId reindex request accepted for $siteUrl."
    $operation = 'Queue acknowledgement'
    $acknowledging = $true
    $sharePointOperation = $false
    Save-ReindexMessageProgress -Status RequestAccepted
    Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
} catch {
    $failure = $_
    if ($sharePointOperation -and -not $acknowledging -and $null -ne $queueMessage) {
        try {
            $info = Get-ReindexErrorInfo -ErrorRecord $failure
            if ($info.StatusCode -in @(429, 503)) {
                $retryTime = Get-ReindexRetryTime -RetryAfter $info.RetryAfter -Attempt $queueMessage.DequeueCount
                Set-ReindexWorkerControl -Client $queueClient -Status Backoff -NotBeforeUtc $retryTime `
                    -Reason "SharePoint throttling (HTTP $($info.StatusCode))."
                Write-Warning "Run $runId throttled; worker backoff until $($retryTime.ToString('o')). Message retained, not poisoned."
                throw $failure
            }
            if ($info.AuthenticationFailure) {
                $tenantFailure = $operation -in @('Admin connection', 'Tenant access probe')
                if (-not $tenantFailure) {
                    try {
                        $probe = Get-PnPTenant -Connection $adminConnection -ErrorAction Stop
                        if ($null -eq $probe) { throw 'Tenant access probe returned no tenant.' }
                    } catch {
                        $probeFailure = $_
                        $probeInfo = Get-ReindexErrorInfo -ErrorRecord $probeFailure
                        if ($probeInfo.AuthenticationFailure) {
                            $tenantFailure = $true
                        } elseif ($probeInfo.StatusCode -in @(429, 503)) {
                            $retryTime = Get-ReindexRetryTime -RetryAfter $probeInfo.RetryAfter -Attempt $queueMessage.DequeueCount
                            Set-ReindexWorkerControl -Client $queueClient -Status Backoff -NotBeforeUtc $retryTime -Reason 'Tenant access probe throttled.'
                            Write-Warning 'Tenant access probe throttled; message retained.'
                            throw $failure
                        } else {
                            Write-Error -Message "Tenant access probe failed; cannot classify site access denial. $($probeFailure.Exception.Message)" -ErrorAction Continue
                            throw $failure
                        }
                    }
                }
                if ($tenantFailure) {
                    Set-ReindexWorkerControl -Client $queueClient -Status Suspended `
                        -Reason 'Tenant-wide SharePoint authentication or authorization failed.'
                    Write-Warning "Run $runId suspended the worker after tenant-wide authentication failure; message retained."
                    throw $failure
                }
                Write-Warning "Run $runId skipped site ${siteUrl}: site-specific access denied; tenant access probe succeeded."
                $acknowledging = $true
                $sharePointOperation = $false
                Save-ReindexMessageProgress -Status Skipped -Reason 'SiteAccessDenied' -ErrorMessage $failure.Exception.Message
                Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
                return
            }
            if ($info.StatusCode -eq 404 -and $operation -in @('Site connection', 'Reindex request')) {
                Write-Warning "Run $runId skipped site ${siteUrl}: site not found (HTTP 404)."
                $acknowledging = $true
                $sharePointOperation = $false
                Save-ReindexMessageProgress -Status Skipped -Reason 'SiteNotFound' -ErrorMessage $failure.Exception.Message
                Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
                return
            }
        } catch {
            $handlingFailure = $_
            Write-Error -Message "Run $runId failed during $operation; site: $siteUrl. $($failure.Exception.Message)" -ErrorAction Continue
            if ($handlingFailure.Exception -ne $failure.Exception) {
                Write-Error -Message "Run $runId failure handling failed; message retained. $($handlingFailure.Exception.Message)" -ErrorAction Continue
            }
            if (-not $acknowledging) {
                try {
                    Save-ReindexMessageProgress -Status Pending -ErrorMessage $failure.Exception.Message
                } catch {
                    Write-Error -Message "Run $runId retry status persistence failed; message retained. $($_.Exception.Message)" -ErrorAction Continue
                }
            }
            throw $failure
        }
    }
    Write-Error -Message "Run $runId failed during $operation; site: $siteUrl. $($failure.Exception.Message)" -ErrorAction Continue
    if ($null -ne $queueMessage -and -not $acknowledging -and $queueMessage.DequeueCount -ge 5 -and $operation -ne 'Progress lookup') {
        try {
            if ($tracking) {
                Copy-ReindexQueueMessageToPoison -Client $queueClient -Message $queueMessage
                Save-ReindexMessageProgress -Status Failed -ErrorMessage $failure.Exception.Message
                Remove-ReindexQueueMessage -Client $queueClient -Message $queueMessage
            } else {
                Move-ReindexQueueMessageToPoison -Client $queueClient -Message $queueMessage
            }
            Write-Warning "Run $runId moved message $($queueMessage.MessageId) to reindex-sites-poison after $($queueMessage.DequeueCount) dequeues."
        } catch {
            Write-Error -Message "Run $runId poison transfer failed; work message was not safely acknowledged. $($_.Exception.Message)" -ErrorAction Continue
        }
    } elseif ($tracking -and -not $acknowledging) {
        try {
            Save-ReindexMessageProgress -Status Pending -ErrorMessage $failure.Exception.Message
        } catch {
            Write-Error -Message "Run $runId retry status persistence failed; message retained. $($_.Exception.Message)" -ErrorAction Continue
        }
    }
    throw $failure
}
