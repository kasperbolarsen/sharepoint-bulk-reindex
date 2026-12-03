<#
.SYNOPSIS
Processes due site or list work from ReindexWork and requests SharePoint search reindexing.

.DESCRIPTION
Runs every minute by default, using REINDEX_PROCESSING_SCHEDULE in UTC. Each tick
takes up to REINDEX_SITES_PER_TICK due work rows (default 1, maximum 100) from
runs in Running status, oldest run first, and stops starting new sites after
REINDEX_TICK_BUDGET_SECONDS (default 45). Each site is revalidated against the
current tenant host and filters, its lock/archive state is checked, and
Request-PnPReIndexWeb is called with the managed identity. Acceptance means a
request was submitted, not that indexing has completed.
Search-selected work requests Request-PnPReIndexList by list GUID on the owning
web, never Request-PnPReIndexWeb. REINDEX_SITES_PER_TICK limits targets per tick
(one list/library is one target for search runs). Site lock/archive checks apply
to both modes; deleted lists are recorded as Skipped.

.NOTES
Deploy with Deploy-Functions.ps1 to include PnP.PowerShell 3.5.0. Configure
REINDEX_MANAGED_IDENTITY_CLIENT_ID, REINDEX_TENANT_ADMIN_URL, REINDEX_TENANT_HOST,
and the include/exclude filters. The identity requires SharePoint
Sites.FullControl.All and Storage Table Data Contributor on REINDEX_STORAGE_ACCOUNT.

Enable AzureWebJobs.ProcessIndexListsOrSites.Disabled=false. If REINDEX_TEST_MODE or
the run's TestMode is true, eligible targets are recorded as Preview without
reindex requests. The monitored timer is a singleton within this Function App.
Library previews perform read-only site and list lookups to verify the target
and save LibraryTitle/LibraryUrl for the reports. They never call a reindex
cmdlet. Site-only previews retain their selection-only behaviour.

A work row is deleted only after the site's outcome is recorded; already recorded
outcomes just delete the row. A request accepted before its outcome is saved can
still be repeated after a failure.
Unexpected failures reschedule the site with exponential backoff; the fifth
failure records it as Failed. Known deleted, renamed, locked, archived, missing
(404) and access-denied sites are recorded as Skipped. HTTP 429/503 stores a
worker-wide backoff (Retry-After or exponential) and ends the tick without
counting an attempt. Confirmed tenant-wide authentication failures suspend the
worker; see the deployment guide for recovery. Paused and Stopped runs are not
processed. A run with no remaining work is marked Completed.
#>
param($Timer)

$ErrorActionPreference = 'Stop'
$operation = 'Configuration validation'
$client = $null
$adminConnection = $null
$failures = [Collections.Generic.List[string]]::new()
$changedRuns = [Collections.Generic.HashSet[string]]::new()

function Complete-ReindexWorkItem {
    param([hashtable] $Item, [string] $Status, [int] $Attempts, [string] $Reason = '', [string] $ErrorMessage = '')
    Save-ReindexWorkProgress -Item $Item -Status $Status -Attempts $Attempts -Reason $Reason -ErrorMessage $ErrorMessage
    Remove-ReindexTableEntity -Client $client -Table ReindexWork -PartitionKey $Item.RunId -RowKey $Item.RowKey
    [void]$changedRuns.Add($Item.RunId)
}

function Save-ReindexWorkProgress {
    param([hashtable] $Item, [string] $Status, [int] $Attempts, [string] $Reason, [string] $ErrorMessage)
    $parameters = @{
        Client = $client; RunId = $Item.RunId; SiteUrl = $Item.SiteUrl
        Status = $Status; Attempts = $Attempts; SkipReportVersion = $true
    }
    foreach ($name in @('Reason', 'ErrorMessage')) {
        if ($PSBoundParameters.ContainsKey($name)) { $parameters[$name] = $PSBoundParameters[$name] }
    }
    if ($Item.TargetType -eq 'List') {
        $parameters.WebUrl = $Item.WebUrl
        $parameters.ListId = $Item.ListId
        foreach ($name in @('LibraryTitle', 'LibraryUrl')) {
            if ($Item.ContainsKey($name)) { $parameters[$name] = $Item[$name] }
        }
    }
    Set-ReindexSiteProgress @parameters
}

function Get-ReindexFailureAction {
    param([System.Management.Automation.ErrorRecord] $Failure, [string] $Operation)
    $info = Get-ReindexErrorInfo -ErrorRecord $Failure
    if ($info.StatusCode -in @(429, 503)) {
        return @{ Action = 'Backoff'; RetryAfter = $info.RetryAfter; Reason = "SharePoint throttling (HTTP $($info.StatusCode))." }
    }
    if ($info.AuthenticationFailure) {
        if ($Operation -in @('Admin connection', 'Tenant access probe') -or $null -eq $adminConnection) { return @{ Action = 'Suspend' } }
        try {
            $probe = Get-PnPTenant -Connection $adminConnection -ErrorAction Stop
            if ($null -eq $probe) { throw 'Tenant access probe returned no tenant.' }
        } catch {
            $probeInfo = Get-ReindexErrorInfo -ErrorRecord $_
            if ($probeInfo.AuthenticationFailure) { return @{ Action = 'Suspend' } }
            if ($probeInfo.StatusCode -in @(429, 503)) {
                return @{ Action = 'Backoff'; RetryAfter = $probeInfo.RetryAfter; Reason = 'Tenant access probe throttled.' }
            }
            Write-Error -Message "Tenant access probe failed; cannot classify site access denial. $($_.Exception.Message)" -ErrorAction Continue
            return @{ Action = 'Retry' }
        }
        return @{ Action = 'SkipAccessDenied' }
    }
    if ($info.StatusCode -eq 404 -and $Operation -in @('Site connection', 'List lookup', 'Reindex request')) {
        return @{ Action = 'SkipNotFound' }
    }
    return @{ Action = 'Retry' }
}

function Get-ReindexIntSetting {
    param([string] $Name, [int] $Default, [int] $Minimum, [int] $Maximum)
    $text = [Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrWhiteSpace($text)) { return $Default }
    $value = 0
    if (-not [int]::TryParse($text, [ref] $value) -or $value -lt $Minimum -or $value -gt $Maximum) {
        throw "$Name must be an integer from $Minimum to $Maximum."
    }
    return $value
}

try {
    if ($env:REINDEX_TEST_MODE -cnotin @('true', 'false')) {
        throw 'REINDEX_TEST_MODE must be explicitly set to true or false.'
    }
    foreach ($name in @('REINDEX_TENANT_HOST', 'REINDEX_SITE_INCLUDE_PATTERN')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }
    $sitesPerTick = Get-ReindexIntSetting -Name REINDEX_SITES_PER_TICK -Default 1 -Minimum 1 -Maximum 100
    $budgetSeconds = Get-ReindexIntSetting -Name REINDEX_TICK_BUDGET_SECONDS -Default 45 -Minimum 10 -Maximum 240
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($budgetSeconds)

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Control.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Search.psm1" -Force -ErrorAction Stop

    $operation = 'Worker control lookup'
    $client = New-ReindexQueueClient
    $control = Get-ReindexWorkerControl -Client $client
    if ($null -ne $control) {
        if ($control.Status -eq 'Suspended') {
            Write-Warning "Worker suspended: $($control.Reason). Fix authentication and clear the System/Worker control record before resuming."
            return
        }
        if ($control.Status -eq 'Backoff' -and [DateTimeOffset]::Parse($control.NotBeforeUtc) -gt [DateTimeOffset]::UtcNow) {
            Write-Information "Worker backoff until $($control.NotBeforeUtc); no work started."
            return
        }
    }

    $operation = 'Run lookup'
    $runs = @(Get-ReindexTableEntities -Client $client -Table ReindexRuns -Filter "PartitionKey eq 'Run' and Status eq 'Running'" |
        Sort-Object { [string] $_.StartedUtc })
    if ($runs.Count -eq 0) {
        Write-Information 'No run is in Running status.'
        return
    }

    $operation = 'Work lookup'
    $now = [DateTimeOffset]::UtcNow.ToString('o')
    $items = [Collections.Generic.List[hashtable]]::new()
    foreach ($run in $runs) {
        $remaining = $sitesPerTick - $items.Count
        if ($remaining -le 0) { break }
        $runId = [guid]::Parse($run.RowKey).ToString()
        $due = @(Get-ReindexTableEntities -Client $client -Table ReindexWork -Top $remaining `
            -Filter "PartitionKey eq '$runId' and NotBeforeUtc le '$now'")
        if ($due.Count -eq 0) {
            $pending = @(Get-ReindexTableEntities -Client $client -Table ReindexWork -Top 1 -Filter "PartitionKey eq '$runId'")
            if ($pending.Count -eq 0) {
                $operation = 'Run completion'
                $current = Get-ReindexRun -Client $client -RunId $runId
                if ($null -ne $current -and $current.Status -eq 'Running') {
                    try {
                        Set-ReindexRun -Client $client -RunId $runId -IfMatch $current.ETag -Values @{
                            Status = 'Completed'
                            CompletedUtc = [DateTimeOffset]::UtcNow.ToString('o')
                            ReportVersion = [guid]::NewGuid().ToString()
                        }
                        Write-Information "Run $runId completed: no work remains."
                    } catch [InvalidOperationException] {
                        Write-Information "Run $runId changed while completing; completion deferred."
                    }
                }
                $operation = 'Work lookup'
            }
            continue
        }
        foreach ($work in $due) {
            if (-not $run.ContainsKey('TestMode') -or $run.TestMode -isnot [bool]) {
                throw "Run $runId has no valid TestMode; refusing to process work."
            }
            $targetType = if ($run.ContainsKey('TargetType')) { [string]$run.TargetType } else { 'Site' }
            if ($targetType -notin @('Site', 'List') -or
                ($targetType -eq 'List' -and (-not $work.ContainsKey('TargetType') -or $work.TargetType -ne 'List')) -or
                ($work.ContainsKey('TargetType') -and $work.TargetType -ne $targetType) -or
                ($targetType -eq 'Site' -and $work.ContainsKey('ListId'))) {
                throw "Run $runId has an invalid work target type."
            }
            $item = @{
                RunId = $runId
                TestMode = $run.TestMode
                TargetType = $targetType
                RowKey = [string] $work.RowKey
                SiteUrl = [string] $work.SiteUrl
                Template = if ($work.ContainsKey('Template')) { [string] $work.Template } else { '' }
                Attempts = if ($work.ContainsKey('Attempts')) { [int] $work.Attempts } else { 0 }
            }
            if ($targetType -eq 'List') {
                $target = ConvertTo-ReindexListTarget -Result @{
                    SPSiteUrl = $item.SiteUrl
                    SPWebUrl = $work['WebUrl']
                    ListId = $work['ListId']
                } -TenantHost $env:REINDEX_TENANT_HOST
                $item.WebUrl = $target.WebUrl
                $item.ListId = $target.ListId
            }
            $key = if ($targetType -eq 'List') {
                Get-ReindexTargetKey -SiteUrl $item.SiteUrl -WebUrl $item.WebUrl -ListId $item.ListId
            } else { Get-ReindexSiteKey $item.SiteUrl }
            if ($key -ne $item.RowKey) { throw 'Work target identity does not match its row key.' }
            $items.Add($item)
        }
    }
    if ($items.Count -eq 0) {
        Write-Information 'No site work is currently due.'
        return
    }

    $sharePointItems = @($items | Where-Object {
        $_.TargetType -eq 'List' -or (-not $_.TestMode -and $env:REINDEX_TEST_MODE -ceq 'false')
    })
    if ($sharePointItems.Count -gt 0) {
        foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_ADMIN_URL')) {
            if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
                throw "Required setting $name is missing."
            }
        }
        $operation = 'PnP module loading'
        Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
        try {
            $operation = 'Admin connection'
            $adminConnection = Connect-PnPOnline -Url $env:REINDEX_TENANT_ADMIN_URL -ManagedIdentity `
                -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
            if ($null -eq $adminConnection) { throw 'Connect-PnPOnline returned no admin connection.' }
            $operation = 'Tenant access probe'
            $tenant = Get-PnPTenant -Connection $adminConnection -ErrorAction Stop
            if ($null -eq $tenant) { throw 'Tenant access probe returned no tenant.' }
        } catch {
            $failure = $_
            $action = Get-ReindexFailureAction -Failure $failure -Operation $operation
            if ($action.Action -eq 'Backoff') {
                $retryTime = Get-ReindexRetryTime -RetryAfter $action.RetryAfter
                Set-ReindexWorkerControl -Client $client -Status Backoff -NotBeforeUtc $retryTime -Reason $action.Reason
                Write-Warning "Worker throttled during $operation; backoff until $($retryTime.ToString('o'))."
            } elseif ($action.Action -eq 'Suspend') {
                Set-ReindexWorkerControl -Client $client -Status Suspended -Reason 'Tenant-wide SharePoint authentication or authorization failed.'
                Write-Warning 'Worker suspended after tenant-wide authentication failure.'
            }
            throw $failure
        }
    }

    $halt = $false
    $processed = 0
    foreach ($item in $items) {
        if ($halt) { break }
        if ([DateTimeOffset]::UtcNow -ge $deadline) {
            Write-Information "Tick budget of $budgetSeconds seconds reached after $processed sites."
            break
        }
        $processed++
        $runId = $item.RunId
        $siteUrl = $item.SiteUrl
        $targetLabel = if ($item.TargetType -eq 'List') { "$($item.WebUrl) (list $($item.ListId))" } else { $siteUrl }
        $attempt = $item.Attempts + 1
        $sharePointOperation = $false
        try {
            $operation = 'Run status lookup'
            $currentRun = Get-ReindexRun -Client $client -RunId $runId
            if ($null -eq $currentRun -or $currentRun.Status -ne 'Running') {
                Write-Information "Run $runId is no longer running; skipping its work."
                continue
            }
            $operation = 'Progress lookup'
            $progressParameters = @{ Client = $client; RunId = $runId; SiteUrl = $siteUrl }
            if ($item.TargetType -eq 'List') {
                $progressParameters.WebUrl = $item.WebUrl
                $progressParameters.ListId = $item.ListId
            }
            $progress = Get-ReindexSiteProgress @progressParameters
            if ($null -eq $progress -or $progress.RowKey -ne $item.RowKey -or
                (Get-ReindexSiteKey $progress.SiteUrl) -ne (Get-ReindexSiteKey $siteUrl) -or
                $progress.Status -notin @('Pending', 'Processing', 'RequestAccepted', 'Skipped', 'Failed', 'Preview')) {
                throw 'Site progress record is missing or invalid.'
            }
            if ($item.TargetType -eq 'List' -and
                ($progress['TargetType'] -ne 'List' -or
                 (Get-ReindexTargetKey -SiteUrl $progress.SiteUrl -WebUrl $progress['WebUrl'] -ListId $progress['ListId']) -ne $item.RowKey)) {
                throw 'List progress identity does not match the work item.'
            }
            if ($null -ne $progress -and (Test-ReindexTerminalSiteStatus $progress.Status)) {
                Remove-ReindexTableEntity -Client $client -Table ReindexWork -PartitionKey $runId -RowKey $item.RowKey
                Write-Information "Run $runId removed duplicate work for $siteUrl; outcome $($progress.Status) was already recorded."
                continue
            }

            # Revalidate against the current allowlist before touching SharePoint.
            $operation = 'Site selection'
            $selected = @(Get-ReindexSiteSelection -Sites @(@{ Url = $siteUrl; Template = $item.Template }) `
                -TenantHost $env:REINDEX_TENANT_HOST -IncludePattern $env:REINDEX_SITE_INCLUDE_PATTERN `
                -ExcludePattern $env:REINDEX_SITE_EXCLUDE_PATTERN -MaxSites 1)
            if ($selected.Count -eq 0) {
                Write-Warning "Run $runId skipped site ${siteUrl}: it no longer matches the site selection."
                $operation = 'Outcome persistence'
                Complete-ReindexWorkItem -Item $item -Status Skipped -Attempts $item.Attempts -Reason NoLongerSelected
                continue
            }
            if ($item.TargetType -eq 'Site' -and ($item.TestMode -or $env:REINDEX_TEST_MODE -ceq 'true')) {
                Write-Information "Preview run $runId would request reindexing for $targetLabel."
                $operation = 'Outcome persistence'
                Complete-ReindexWorkItem -Item $item -Status Preview -Attempts $item.Attempts -Reason 'Preview mode'
                continue
            }

            $operation = 'Processing status persistence'
            Save-ReindexWorkProgress -Item $item -Status Processing -Attempts $attempt
            $sharePointOperation = $true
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
                $sharePointOperation = $false
                $operation = 'Outcome persistence'
                Complete-ReindexWorkItem -Item $item -Status Skipped -Attempts $attempt -Reason $disposition
                continue
            }
            $operation = 'Site connection'
            $webUrl = if ($item.TargetType -eq 'List') { $item.WebUrl } else { $siteUrl }
            $connection = Connect-PnPOnline -Url $webUrl -ManagedIdentity `
                -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID `
                -ReturnConnection -ValidateConnection -ErrorAction Stop
            if ($null -eq $connection) { throw 'Connect-PnPOnline returned no site connection.' }
            if ($item.TargetType -eq 'List') {
                $operation = 'List lookup'
                $list = Get-PnPList -Identity ([guid]$item.ListId) -Connection $connection -ErrorAction Stop
                if ($null -eq $list) {
                    Write-Warning "Run $runId skipped ${targetLabel}: list no longer exists."
                    $sharePointOperation = $false
                    $operation = 'Outcome persistence'
                    Complete-ReindexWorkItem -Item $item -Status Skipped -Attempts $attempt -Reason ListNotFound
                    continue
                }
                if ([guid]$list.Id -ne [guid]$item.ListId) { throw 'List lookup returned a different list.' }
                $metadata = Get-ReindexLibraryMetadata -List $list -WebUrl $item.WebUrl
                $item.LibraryTitle = $metadata.LibraryTitle
                $item.LibraryUrl = $metadata.LibraryUrl
            }
            if ($item.TestMode -or $env:REINDEX_TEST_MODE -ceq 'true') {
                Write-Information "Preview run $runId verified $targetLabel without requesting reindexing."
                $sharePointOperation = $false
                $operation = 'Outcome persistence'
                Complete-ReindexWorkItem -Item $item -Status Preview -Attempts $attempt -Reason 'Preview mode'
                continue
            }
            $operation = 'Reindex request'
            if ($item.TargetType -eq 'List') {
                Request-PnPReIndexList -Identity ([guid]$item.ListId) -Connection $connection -ErrorAction Stop
            } else {
                Request-PnPReIndexWeb -Connection $connection -ErrorAction Stop
            }
            Write-Information "Run $runId reindex request accepted for $targetLabel."
            $sharePointOperation = $false
            $operation = 'Outcome persistence'
            Complete-ReindexWorkItem -Item $item -Status RequestAccepted -Attempts $attempt
        } catch {
            $failure = $_
            $message = $failure.Exception.Message
            Write-Error -Message "Run $runId failed during $operation; target: $targetLabel; attempt $attempt. $message" -ErrorAction Continue
            if ($operation -in @('Run status lookup', 'Progress lookup', 'Outcome persistence')) {
                $failures.Add("$siteUrl could not safely persist or verify progress")
                $halt = $true
                continue
            }
            try {
                $action = if ($sharePointOperation) { Get-ReindexFailureAction -Failure $failure -Operation $operation } else { @{ Action = 'Retry' } }
                switch ($action.Action) {
                    'Backoff' {
                        $retryTime = Get-ReindexRetryTime -RetryAfter $action.RetryAfter -Attempt $attempt
                        Set-ReindexWorkerControl -Client $client -Status Backoff -NotBeforeUtc $retryTime -Reason $action.Reason
                        Save-ReindexWorkProgress -Item $item -Status Pending -Attempts $item.Attempts -ErrorMessage $message
                        Write-Warning "Run $runId throttled; worker backoff until $($retryTime.ToString('o')). Attempt not counted."
                        $failures.Add("$siteUrl throttled")
                        [void]$changedRuns.Add($runId)
                        $halt = $true
                    }
                    'Suspend' {
                        Set-ReindexWorkerControl -Client $client -Status Suspended `
                            -Reason 'Tenant-wide SharePoint authentication or authorization failed.'
                        Save-ReindexWorkProgress -Item $item -Status Pending -Attempts $item.Attempts -ErrorMessage $message
                        Write-Warning "Run $runId suspended the worker after tenant-wide authentication failure."
                        $failures.Add("$siteUrl suspended the worker")
                        [void]$changedRuns.Add($runId)
                        $halt = $true
                    }
                    'SkipAccessDenied' {
                        Write-Warning "Run $runId skipped site ${siteUrl}: site-specific access denied; tenant access probe succeeded."
                        $reason = if ($item.TargetType -eq 'List') { 'ListOrWebAccessDenied' } else { 'SiteAccessDenied' }
                        Complete-ReindexWorkItem -Item $item -Status Skipped -Attempts $attempt -Reason $reason -ErrorMessage $message
                    }
                    'SkipNotFound' {
                        Write-Warning "Run $runId skipped site ${siteUrl}: site not found (HTTP 404)."
                        $reason = if ($item.TargetType -eq 'List') { 'ListOrWebNotFound' } else { 'SiteNotFound' }
                        Complete-ReindexWorkItem -Item $item -Status Skipped -Attempts $attempt -Reason $reason -ErrorMessage $message
                    }
                    default {
                        if ($attempt -ge 5) {
                            Complete-ReindexWorkItem -Item $item -Status Failed -Attempts $attempt -ErrorMessage $message
                            Write-Warning "Run $runId recorded $siteUrl as Failed after $attempt attempts."
                        } else {
                            $retryTime = Get-ReindexRetryTime -Attempt $attempt
                            Set-ReindexTableEntity -Client $client -Table ReindexWork -PartitionKey $runId -RowKey $item.RowKey -Values @{
                                Attempts = $attempt
                                NotBeforeUtc = $retryTime.ToUniversalTime().ToString('o')
                            }
                            Save-ReindexWorkProgress -Item $item -Status Pending -Attempts $attempt -ErrorMessage $message
                            [void]$changedRuns.Add($runId)
                        }
                        $failures.Add("$siteUrl failed attempt $attempt")
                    }
                }
            } catch {
                Write-Error -Message "Run $runId failure handling failed for $siteUrl; work row retained. $($_.Exception.Message)" -ErrorAction Continue
                $failures.Add("$siteUrl failure handling failed")
                $halt = $true
            }
        }
    }

    $operation = 'Report version update'
    foreach ($changedRun in $changedRuns) {
        Set-ReindexRun -Client $client -RunId $changedRun -Values @{ ReportVersion = [guid]::NewGuid().ToString() }
    }
    $operation = 'Tick summary'
    if ($failures.Count -gt 0) {
        throw "Worker tick finished with $($failures.Count) site failures: $($failures -join '; ')"
    }
} catch {
    Write-Error -Message "Worker failed during $operation. $($_.Exception.Message)" -ErrorAction Continue
    throw
}
