Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop
Import-Module "$PSScriptRoot\Reindex.Store.psm1" -ErrorAction Stop

$script:HtmlRowLimit = 500
$script:LargeRunSites = 5000
$script:LargeRunInterval = [TimeSpan]::FromMinutes(30)

function Get-ReindexReportSite {
    <#
    Finds the site collection containing the destination with exact URL lookups,
    so the tenant never has to be enumerated before a run starts.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Destination, [Parameter(Mandatory)] $Connection)

    foreach ($candidate in (Get-ReindexSiteCandidates -Destination $Destination)) {
        $filter = "Url -eq '$($candidate.Replace("'", "''"))'"
        $sites = @(Get-PnPTenantSite -Filter $filter -Detailed -Connection $Connection -ErrorAction Stop |
            Where-Object { (Get-ReindexSiteKey $_.Url) -eq (Get-ReindexSiteKey $candidate) })
        if ($sites.Count -eq 0) { continue }
        if ($sites.Count -gt 1) { throw 'Report destination site lookup returned more than one site.' }
        $state = Get-ReindexSiteDisposition -Site $sites[0] -RequestedUrl $sites[0].Url
        if ($state -ne 'Eligible') { throw [ArgumentException]::new("Report destination site is not writable: $state.") }
        return ([string]$sites[0].Url).TrimEnd('/')
    }
    throw [ArgumentException]::new('Report destination does not belong to a site collection in the tenant.')
}

function Get-ReindexReportStatus {
    param([Parameter(Mandatory)][hashtable] $Run, [int] $FailedSites = 0)
    switch ([string]$Run.Status) {
        { $_ -in @('Requested', 'Discovering') } { return 'Discovering' }
        { $_ -in @('Running', 'Paused', 'Stopped', 'Failed') } { return $_ }
        'Completed' { if ($FailedSites -gt 0) { return 'CompletedWithFailures' } return 'Completed' }
        default { throw "Unknown run status: $($Run.Status)" }
    }
}

function Get-ReindexReportSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Run,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Sites
    )

    $counts = @{ Pending = 0; Processing = 0; RequestAccepted = 0; Skipped = 0; Failed = 0; Preview = 0 }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $siteKeys = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($site in $Sites) {
        if (-not $counts.ContainsKey([string]$site.Status)) { throw "Unknown site progress status: $($site.Status)" }
        $listId = Get-ReindexField $site ListId
        if ((Get-ReindexField $site TargetType) -eq 'List' -and -not $listId) {
            throw 'Report contains a list target without a ListId.'
        }
        $key = Get-ReindexTargetKey -SiteUrl $site.SiteUrl -WebUrl (Get-ReindexField $site WebUrl) -ListId $listId
        if (-not $seen.Add($key)) { throw 'Report contains duplicate target records.' }
        [void]$siteKeys.Add((Get-ReindexSiteKey $site.SiteUrl))
        $counts[$site.Status]++
    }
    $completed = $counts.RequestAccepted + $counts.Skipped + $counts.Failed + $counts.Preview
    return @{
        RunId = $Run.RowKey
        Status = Get-ReindexReportStatus -Run $Run -FailedSites $counts.Failed
        SelectedSites = $siteKeys.Count
        SelectedTargets = $Sites.Count
        CompletedTargets = $completed
        CompletedSites = $completed
        Counts = $counts
        Sites = @($Sites | Sort-Object { [string]$_.SiteUrl }, { Get-ReindexField $_ WebUrl }, { Get-ReindexField $_ ListId })
        GeneratedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    }
}

function Test-ReindexReportDue {
    <#
    Large runs publish at most every 30 minutes because each publication reads every
    site record; run status changes and small runs publish on every change.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Run, [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow)

    if (-not $Run.ContainsKey('Status') -and $Run.ContainsKey('ProducerStatus')) {
        Write-Warning "Legacy run $($Run.RowKey) has no asynchronous run status; its existing reports are retained."
        return $false
    }
    if ([string]$Run.Status -eq 'Requested') { return $false }
    if ((Get-ReindexField $Run ReportVersion) -eq (Get-ReindexField $Run ReportPublishedVersion)) { return $false }
    if ((Get-ReindexField $Run ReportRunStatus) -ne [string]$Run.Status) { return $true }
    $selected = 0
    $targetCount = Get-ReindexField $Run SelectedTargets
    if (-not $targetCount) { $targetCount = Get-ReindexField $Run SelectedSites }
    [void][int]::TryParse($targetCount, [ref]$selected)
    if ($selected -le $script:LargeRunSites) { return $true }
    $published = [DateTimeOffset]::MinValue
    if (-not [DateTimeOffset]::TryParse((Get-ReindexField $Run ReportPublishedUtc), [ref]$published)) { return $true }
    return ($Now - $published) -ge $script:LargeRunInterval
}
function Get-ReindexField {
    # Table storage omits unset properties, so absent fields must read as empty.
    param($Entity, [string] $Name)
    if ($Entity -is [System.Collections.IDictionary]) {
        if ($Entity.Contains($Name)) { return [string]$Entity[$Name] }
        return ''
    }
    if ($Entity.PSObject.Properties[$Name]) { return [string]$Entity.$Name }
    return ''
}

function New-ReindexReportContent {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Run, [Parameter(Mandatory)][hashtable] $Snapshot)

    $rows = foreach ($site in $Snapshot.Sites) {
        [pscustomobject]@{
            RunId = $Snapshot.RunId
            SiteUrl = ConvertTo-ReindexCsvCell (Get-ReindexField $site SiteUrl)
            TargetType = if ((Get-ReindexField $site ListId)) { 'List' } else { 'Site' }
            WebUrl = ConvertTo-ReindexCsvCell (Get-ReindexField $site WebUrl)
            ListId = Get-ReindexField $site ListId
            LibraryTitle = ConvertTo-ReindexCsvCell (Get-ReindexField $site LibraryTitle)
            LibraryUrl = ConvertTo-ReindexCsvCell (Get-ReindexField $site LibraryUrl)
            Template = ConvertTo-ReindexCsvCell (Get-ReindexField $site Template)
            Outcome = Get-ReindexField $site Status
            Reason = ConvertTo-ReindexCsvCell (Get-ReindexField $site Reason)
            Error = ConvertTo-ReindexCsvCell (Get-ReindexField $site ErrorMessage)
            Attempts = Get-ReindexField $site Attempts
            UpdatedUtc = Get-ReindexField $site UpdatedUtc
        }
    }
    $csv = if ($Snapshot.Sites.Count -eq 0) {
        '"RunId","SiteUrl","TargetType","WebUrl","ListId","LibraryTitle","LibraryUrl","Template","Outcome","Reason","Error","Attempts","UpdatedUtc"'
    } else {
        ($rows | ConvertTo-Csv -NoTypeInformation) -join "`r`n"
    }
    $html = [Text.StringBuilder]::new()
    [void]$html.AppendLine('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>SharePoint reindex report</title><style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccc;padding:.5rem;text-align:left;overflow-wrap:anywhere}th{background:#eee}</style></head><body>')
    [void]$html.AppendLine("<h1>SharePoint reindex report</h1><p>Run: $([Net.WebUtility]::HtmlEncode($Snapshot.RunId))</p>")
    $previewReport = (Get-ReindexField $Run TestMode) -eq 'True'
    if ($previewReport) {
        [void]$html.AppendLine('<p><strong>Preview run: no reindex requests are submitted.</strong> Library names and URLs are resolved when the worker checks each target. Pending targets have not been checked yet.</p>')
    }
    [void]$html.AppendLine("<p>Status: $($Snapshot.Status) | Processed targets: $($Snapshot.CompletedTargets) / $($Snapshot.SelectedTargets) | Site collections: $($Snapshot.SelectedSites)</p>")
    [void]$html.AppendLine("<p>Accepted: $($Snapshot.Counts.RequestAccepted) | Skipped: $($Snapshot.Counts.Skipped) | Failed: $($Snapshot.Counts.Failed) | Preview: $($Snapshot.Counts.Preview) | Pending: $($Snapshot.Counts.Pending) | Processing: $($Snapshot.Counts.Processing)</p>")
    [void]$html.AppendLine("<p>Generated (UTC): $($Snapshot.GeneratedUtc). Download again for updated progress.</p>")
    [void]$html.AppendLine('<p>An accepted request does not mean indexing has finished. Pending targets may be waiting for their turn, awaiting a retry, or held by a paused or stopped run.</p>')
    if ((Get-ReindexField $Run SearchQuery)) {
        [void]$html.AppendLine("<p>Search query: $([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run SearchQuery))) | Collapse: $([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run CollapseSpecification)))</p>")
    }
    if ($Snapshot.Status -eq 'Failed') {
        [void]$html.AppendLine("<p>Run failure: $([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run StatusError)))</p>")
    }
    # Preview reports show matched targets, not just problems. CSV always has every target.
    $listed = @($Snapshot.Sites)
    if ($listed.Count -gt $script:HtmlRowLimit) {
        $candidates = if ($previewReport) { $listed }
            else { @($listed | Where-Object { $_.Status -in @('Failed', 'Skipped') }) }
        $listed = @($candidates | Select-Object -First $script:HtmlRowLimit)
        $description = if ($previewReport) { 'matched targets' } else { 'failed or skipped targets' }
        [void]$html.AppendLine("<p>This run has $($Snapshot.Sites.Count) targets. Showing $($listed.Count) of $($candidates.Count) $description; download the CSV for every target.</p>")
    }
    [void]$html.AppendLine("<p><a href=`"$([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run CsvReportUrl)))`">Download CSV</a></p><table><thead><tr><th>Site URL</th><th>Owning web URL</th><th>List ID (blank for site targets)</th><th>Library name</th><th>Library URL</th><th>Template</th><th>Outcome</th><th>Reason</th><th>Error</th><th>Attempts</th><th>Updated (UTC)</th></tr></thead><tbody>")
    foreach ($site in $listed) {
        [void]$html.Append('<tr>')
        foreach ($field in @('SiteUrl', 'WebUrl', 'ListId', 'LibraryTitle', 'LibraryUrl', 'Template', 'Status', 'Reason', 'ErrorMessage', 'Attempts', 'UpdatedUtc')) {
            $value = Get-ReindexField $site $field
            if ($field -eq 'LibraryUrl' -and $value) {
                $url = Get-ReindexReportDestination -Url $value -TenantHost ([uri]$site.SiteUrl).Host
                $web = $null
                if (-not [uri]::TryCreate((Get-ReindexField $site WebUrl), [UriKind]::Absolute, [ref]$web) -or
                    -not $url.StartsWith($web.AbsoluteUri.TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)) {
                    throw 'Report contains a library URL outside its owning web.'
                }
                $encoded = [Net.WebUtility]::HtmlEncode($url)
                [void]$html.Append("<td><a href=`"$encoded`">$encoded</a></td>")
            } else {
                [void]$html.Append("<td>$([Net.WebUtility]::HtmlEncode($value))</td>")
            }
        }
        [void]$html.AppendLine('</tr>')
    }
    [void]$html.AppendLine('</tbody></table></body></html>')
    $summary = @{
        schemaVersion = 1
        runId = $Snapshot.RunId
        status = $Snapshot.Status
        testMode = $previewReport
        generatedUtc = $Snapshot.GeneratedUtc
        totalKnown = $Snapshot.Status -ne 'Discovering'
        selectedSites = $Snapshot.SelectedSites
        selectedTargets = $Snapshot.SelectedTargets
        completedTargets = $Snapshot.CompletedTargets
        counts = $Snapshot.Counts
        error = Get-ReindexField $Run StatusError
        publicationIntervalSeconds = if ($Snapshot.SelectedTargets -gt $script:LargeRunSites) {
            [int]$script:LargeRunInterval.TotalSeconds
        } else { 300 }
    } | ConvertTo-Json -Depth 3 -Compress
    return @{ Csv = $csv + "`r`n"; Html = $html.ToString(); Summary = $summary }
}

function Publish-ReindexReport {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client, [Parameter(Mandatory)][hashtable] $Run)

    $destination = Get-ReindexReportDestination -Url $Run.ReportDestinationUrl -TenantHost $env:REINDEX_TENANT_HOST
    $siteUri = $null
    if (-not [uri]::TryCreate($Run.ReportSiteUrl, [UriKind]::Absolute, [ref]$siteUri) -or
        $siteUri.Scheme -ne 'https' -or $siteUri.Host -ine $env:REINDEX_TENANT_HOST -or
        -not $siteUri.IsDefaultPort -or $siteUri.UserInfo -or $siteUri.Query -or $siteUri.Fragment -or
        -not $destination.StartsWith($siteUri.AbsoluteUri.TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Stored report site is not a valid ancestor of the report destination.'
    }
    $runId = [guid]::Parse($Run.RowKey).ToString()
    $sites = @(Get-ReindexTableEntities -Client $Client -Table ReindexSites -Filter "PartitionKey eq '$runId'")
    $snapshot = Get-ReindexReportSnapshot -Run $Run -Sites $sites
    $content = New-ReindexReportContent -Run $Run -Snapshot $snapshot
    $connection = Connect-PnPOnline -Url $Run.ReportSiteUrl -ManagedIdentity `
        -UserAssignedManagedIdentityClientId $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID -ReturnConnection -ErrorAction Stop
    if ($null -eq $connection) { throw 'Connect-PnPOnline returned no report connection.' }
    $destinationPath = [uri]::UnescapeDataString(([uri]$destination).AbsolutePath)
    try {
        $folder = Get-PnPFolder -Url $destinationPath -Connection $connection -ErrorAction Stop
    } catch {
        if ((Get-ReindexErrorInfo -ErrorRecord $_).StatusCode -eq 404) { $folder = $null } else { throw }
    }
    if ($null -eq $folder) { throw [ArgumentException]::new('Report destination folder does not exist.') }
    $relativePath = $destinationPath.Substring([uri]::UnescapeDataString($siteUri.AbsolutePath).TrimEnd('/').Length).TrimStart('/')
    $reportPath = "$relativePath/ReindexReports/$runId"
    $reportFolder = Resolve-PnPFolder -SiteRelativePath $reportPath -Connection $connection -ErrorAction Stop
    if ($null -eq $reportFolder) { throw 'Report output folder could not be resolved.' }
    Add-PnPFile -Folder $reportPath -FileName report.csv -Content $content.Csv -Connection $connection -ErrorAction Stop | Out-Null
    Add-PnPFile -Folder $reportPath -FileName report.html -Content $content.Html -Connection $connection -ErrorAction Stop | Out-Null
    Add-PnPFile -Folder $reportPath -FileName summary.json -Content $content.Summary -Connection $connection -ErrorAction Stop | Out-Null
    Set-ReindexRun -Client $Client -RunId $runId -Values @{
        ReportPublishedVersion = $Run.ReportVersion
        ReportPublishedUtc = $snapshot.GeneratedUtc
        ReportStatus = $snapshot.Status
        ReportRunStatus = [string]$Run.Status
        ReportError = ''
    }
}

Export-ModuleMember -Function Get-ReindexReportSite, Get-ReindexReportSnapshot, Test-ReindexReportDue, New-ReindexReportContent, Publish-ReindexReport
