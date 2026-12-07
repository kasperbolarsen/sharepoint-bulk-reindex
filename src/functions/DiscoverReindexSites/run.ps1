<#
.SYNOPSIS
Discovers and registers the site collections for a requested reindex run.

.DESCRIPTION
Triggered by reindex-discovery messages ({"RunId": "<guid>"}) written by
StartReindexRun. Enumerates tenant sites once without -Detailed (URL and template
are enough for selection; the worker checks each site's lock and archive state
before requesting a reindex), applies REINDEX_SITE_INCLUDE_PATTERN and
REINDEX_SITE_EXCLUDE_PATTERN, and writes one ReindexSites
progress row and one ReindexWork row per site in batches of 100. The run then
moves to Running, or Completed when nothing was selected.
For TargetType=List, searches with the run's saved SearchQuery,
maps SPSiteUrl/SPWebUrl/ListId to distinct list targets using a local hash set,
and applies the same site filters. Search runs never
fall back to tenant enumeration or site-level reindexing if search fails.
Search uses the same tenant-root REST requests and 500-row uncollapsed pager as
preview, without query rewriting. Legacy CollapseSpecification is ignored.
Site-only rows with an empty GUID ListId, OneDrive rows, tenant /contentstorage/
containers and subsite lists are excluded with warnings in both modes. Missing
web URLs are checked using a root-web list lookup. Preview records individual
result failures and continues; any search paging failure makes its inventory
incomplete. Discovery fails before registering partial work. Exceeding
StartRow 50000 prevents work registration; tenant site enumeration is
unaffected by this search limit.

.NOTES
Registration uses idempotent upserts, so a retried message resumes safely. Runs
that are no longer Requested or Discovering (for example Stopped) are
acknowledged without work. Invalid selection settings fail the run without
retry. Other failures are retried by the queue trigger; the fifth failure marks
the run Failed and the host moves the message to reindex-discovery-poison.
Enable AzureWebJobs.DiscoverReindexSites.Disabled=false. host.json allows up to
one hour per invocation for very large tenants.
#>
param($QueueItem, $TriggerMetadata)

$ErrorActionPreference = 'Stop'
$runId = 'unavailable'
$operation = 'Message validation'
$client = $null
$run = $null

function Set-ReindexRunStatus {
    param([string] $Status, [hashtable] $Values = @{}, [string] $IfMatch)
    $values = $Values.Clone()
    $values.Status = $Status
    $values.ReportVersion = [guid]::NewGuid().ToString()
    $parameters = @{ Client = $client; RunId = $runId; Values = $values }
    if ($PSBoundParameters.ContainsKey('IfMatch')) { $parameters.IfMatch = $IfMatch }
    Set-ReindexRun @parameters
}

function Set-ReindexDiscoveryFailure {
    param([string] $Message)
    $current = Get-ReindexRun -Client $client -RunId $runId
    if ($null -eq $current -or $current.Status -notin @('Requested', 'Discovering')) {
        Write-Information "Run $runId is no longer awaiting discovery; its status was not changed."
        return
    }
    Set-ReindexRunStatus -Status Failed -IfMatch $current.ETag -Values @{ StatusError = $Message }
}

try {
    $message = $QueueItem
    if ($message -is [string]) { $message = $message | ConvertFrom-Json -AsHashtable -ErrorAction Stop }
    $parsedRunId = [guid]::Empty
    if ($message -isnot [System.Collections.IDictionary] -or
        -not [guid]::TryParse([string] $message['RunId'], [ref] $parsedRunId) -or $parsedRunId -eq [guid]::Empty) {
        throw 'Discovery message must contain a valid RunId.'
    }
    $runId = $parsedRunId.ToString()

    $operation = 'Configuration validation'
    foreach ($name in @('REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_TENANT_HOST', 'REINDEX_TENANT_ADMIN_URL', 'REINDEX_SITE_INCLUDE_PATTERN')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }

    $operation = 'Module loading'
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Core.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Queue.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Store.psm1" -Force -ErrorAction Stop
    Import-Module "$PSScriptRoot\..\Shared\Reindex.Search.psm1" -Force -ErrorAction Stop

    $operation = 'Run lookup'
    $client = New-ReindexQueueClient
    $run = Get-ReindexRun -Client $client -RunId $runId
    if ($null -eq $run) {
        Write-Warning "Run $runId has no run record; discovery message discarded."
        return
    }
    if ($run.Status -notin @('Requested', 'Discovering')) {
        Write-Information "Run $runId is $($run.Status); discovery is not needed."
        return
    }
    if ($run.Status -eq 'Requested') {
        $operation = 'Run status update'
        Set-ReindexRunStatus -Status Discovering -IfMatch $run.ETag -Values @{ DiscoveryStartedUtc = [DateTimeOffset]::UtcNow.ToString('o') }
    }

    $operation = 'PnP module loading'
    Import-Module PnP.PowerShell -RequiredVersion '3.5.0' -ErrorAction Stop
    $operation = 'Admin connection'
    $connection = Connect-PnPOnline -Url $env:REINDEX_TENANT_ADMIN_URL -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
    if ($null -eq $connection) { throw 'Connect-PnPOnline returned no admin connection.' }
    $operation = 'Target type validation'
    if ($run.ContainsKey('TargetType') -and $run.TargetType -notin @('List', 'Site')) {
        throw 'Run has an invalid target type; discovery cannot safely continue.'
    }
    $listMode = $run.ContainsKey('TargetType') -and $run.TargetType -eq 'List'
    if (-not $listMode -and ($run.ContainsKey('SearchQuery') -or $run.ContainsKey('CollapseSpecification'))) {
        throw 'A run with search criteria must have TargetType=List.'
    }
    $targets = @()
    if ($listMode) {
        $operation = 'Search criteria validation'
        $criteria = Get-ReindexSearchCriteria -Body $run
        if ($null -eq $criteria) { throw 'List discovery requires saved search criteria.' }
        $operation = 'Search connection'
        $searchUrl = Get-ReindexSearchSiteUrl -TenantHost $env:REINDEX_TENANT_HOST
        $searchConnection = Connect-PnPOnline -Url $searchUrl -ManagedIdentity `
            -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
        if ($null -eq $searchConnection) { throw 'Connect-PnPOnline returned no search connection.' }
        $operation = 'Search discovery'
        $targets = @(Get-ReindexSearchTargets -Query $criteria.SearchQuery -CollapseSpecification $criteria.CollapseSpecification `
            -Connection $searchConnection -TenantHost $env:REINDEX_TENANT_HOST)
        $operation = 'Search site lookup'
        $siteUrls = @($targets | ForEach-Object { $_.SiteUrl } | Sort-Object -Unique)
        $sites = @(foreach ($url in $siteUrls) {
            $lookupUrl = if (([uri]$url).AbsolutePath -eq '/') { "$url/" } else { $url }
            $matches = @(Get-PnPTenantSite -Filter "Url -eq '$($lookupUrl.Replace("'", "''"))'" -Connection $connection -ErrorAction Stop)
            if ($matches.Count -gt 1) { throw 'Search site lookup returned more than one site.' }
            if ($matches.Count -eq 0) {
                Write-Warning "Search matched a deleted or renamed site $url; its lists were excluded."
                continue
            }
            if ((Get-ReindexSiteKey $matches[0].Url) -ne (Get-ReindexSiteKey $url)) {
                throw 'Search site lookup returned a different site collection.'
            }
            $matches[0]
        })
    } else {
        $operation = 'Site discovery'
        $sites = @(Get-PnPTenantSite -Connection $connection -ErrorAction Stop)
    }

    $operation = 'Site selection'
    try {
        $selected = @(Get-ReindexSiteSelection -Sites $sites -TenantHost $env:REINDEX_TENANT_HOST `
            -IncludePattern $env:REINDEX_SITE_INCLUDE_PATTERN -ExcludePattern $env:REINDEX_SITE_EXCLUDE_PATTERN)
    } catch {
        # Settings or tenant data that fail selection will fail again on retry.
        Write-Error -Message "Run $runId site selection failed; run marked Failed. $($_.Exception.Message)" -ErrorAction Continue
        Set-ReindexDiscoveryFailure -Message "Site selection failed: $($_.Exception.Message)"
        return
    }
    Write-Information "Run $runId discovered $($sites.Count) sites and selected $($selected.Count)."
    $selectedByKey = @{}
    foreach ($site in $selected) { $selectedByKey[(Get-ReindexSiteKey $site.Url)] = $site }
    if ($listMode) {
        $targets = @($targets | Where-Object { $selectedByKey.ContainsKey((Get-ReindexSiteKey $_.SiteUrl)) })
    } else {
        $targets = @($selected | ForEach-Object { @{ SiteUrl = [string]$_.Url; TargetType = 'Site' } })
    }

    $operation = 'Site registration'
    $now = [DateTimeOffset]::UtcNow.ToString('o')
    $siteRows = [Collections.Generic.List[hashtable]]::new()
    $workRows = [Collections.Generic.List[hashtable]]::new()
    foreach ($target in $targets) {
        $site = $selectedByKey[(Get-ReindexSiteKey $target.SiteUrl)]
        $url = [string] $site.Url
        $key = if ($listMode) { Get-ReindexTargetKey -SiteUrl $url -WebUrl $target.WebUrl -ListId $target.ListId }
            else { Get-ReindexSiteKey $url }
        $progress = @{ RowKey = $key; SiteUrl = $url; Template = [string] $site.Template; TargetType = $target.TargetType; Status = 'Pending'; Attempts = 0; Reason = ''; ErrorMessage = ''; UpdatedUtc = $now }
        $work = @{ RowKey = $key; SiteUrl = $url; Template = [string] $site.Template; TargetType = $target.TargetType; Attempts = 0; NotBeforeUtc = $now }
        if ($listMode) {
            $progress.WebUrl = $work.WebUrl = $target.WebUrl
            $progress.ListId = $work.ListId = $target.ListId
        }
        $siteRows.Add($progress)
        $workRows.Add($work)
    }
    # Progress rows first: every work row must have a matching progress row.
    Set-ReindexTableEntityBatch -Client $client -Table ReindexSites -PartitionKey $runId -Entities $siteRows.ToArray()
    Set-ReindexTableEntityBatch -Client $client -Table ReindexWork -PartitionKey $runId -Entities $workRows.ToArray()

    $operation = 'Run activation'
    $current = Get-ReindexRun -Client $client -RunId $runId
    if ($null -eq $current -or $current.Status -ne 'Discovering') {
        Write-Information "Run $runId changed or was removed during discovery; it is not activated."
        return
    }
    $nextStatus = if ($targets.Count -eq 0) { 'Completed' } else { 'Running' }
    $values = @{ SelectedSites = $selected.Count; SelectedTargets = $targets.Count; DiscoveredUtc = [DateTimeOffset]::UtcNow.ToString('o') }
    if ($nextStatus -eq 'Completed') { $values.CompletedUtc = $values.DiscoveredUtc }
    try {
        Set-ReindexRunStatus -Status $nextStatus -IfMatch $current.ETag -Values $values
    } catch [InvalidOperationException] {
        Write-Information "Run $runId changed during activation; it is not activated."
        return
    }
    Write-Information "Run $runId is $nextStatus with $($targets.Count) targets across $($selected.Count) sites."
} catch {
    $failure = $_
    $dequeueCount = 0
    if ($TriggerMetadata -is [System.Collections.IDictionary] -and $TriggerMetadata.Contains('DequeueCount')) {
        [void][int]::TryParse([string] $TriggerMetadata['DequeueCount'], [ref] $dequeueCount)
    }
    Write-Error -Message "Run $runId discovery failed during $operation (attempt $dequeueCount). $($failure.Exception.Message)" -ErrorAction Continue
    if ($dequeueCount -ge 5 -and $null -ne $client -and $runId -ne 'unavailable') {
        try {
            Set-ReindexDiscoveryFailure -Message "Discovery failed during ${operation}: $($failure.Exception.Message)"
        } catch {
            Write-Error -Message "Run $runId could not persist its discovery failure. $($_.Exception.Message)" -ErrorAction Continue
        }
    }
    throw $failure
}
