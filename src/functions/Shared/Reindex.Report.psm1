Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop
Import-Module "$PSScriptRoot\Reindex.Store.psm1" -ErrorAction Stop

function Get-ReindexReportSite {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Destination, [Parameter(Mandatory)][object[]] $Sites)

    $candidates = @($Sites | Where-Object {
        $_.Template -ne 'RedirectSite#0' -and
        $Destination.StartsWith(([string]$_.Url).TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)
    } | Sort-Object { ([string]$_.Url).Length } -Descending)
    if ($candidates.Count -eq 0) { throw 'Report destination does not belong to a discovered site collection.' }
    $site = $candidates[0]
    $state = Get-ReindexSiteDisposition -Site $site -RequestedUrl $site.Url
    if ($state -ne 'Eligible') { throw "Report destination site is not writable: $state." }
    return ([string]$site.Url).TrimEnd('/')
}

function Get-ReindexReportSnapshot {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Run,
        [Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Sites
    )

    $counts = @{ Pending = 0; Processing = 0; RequestAccepted = 0; Skipped = 0; Failed = 0; Preview = 0 }
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($site in $Sites) {
        if (-not $counts.ContainsKey([string]$site.Status)) { throw "Unknown site progress status: $($site.Status)" }
        if (-not $seen.Add((Get-ReindexSiteKey $site.SiteUrl))) { throw 'Report contains duplicate site records.' }
        $counts[$site.Status]++
    }
    $missing = [int]$Run.SelectedSites - $Sites.Count
    if ($missing -lt 0) { throw 'Report contains more sites than the run selected.' }
    $completed = $counts.RequestAccepted + $counts.Skipped + $counts.Failed + $counts.Preview
    $status = switch ($Run.ProducerStatus) {
        'Preparing' { 'Preparing' }
        'Failed' { 'StartFailed' }
        'Queued' {
            if ($completed -eq [int]$Run.SelectedSites -and $missing -eq 0) {
                if ($counts.Failed -gt 0) { 'CompletedWithFailures' } else { 'Completed' }
            } else { 'Running' }
        }
        default { throw "Unknown producer status: $($Run.ProducerStatus)" }
    }
    return @{
        RunId = $Run.RowKey
        Status = $status
        SelectedSites = [int]$Run.SelectedSites
        CompletedSites = $completed
        MissingRecords = $missing
        Counts = $counts
        Sites = @($Sites | Sort-Object { [string]$_.SiteUrl })
        GeneratedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    }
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

function ConvertTo-ReindexCsvCell {
    param([string] $Value)
    if ($Value -match '^\s*[=+\-@]' -or $Value -match '^[\t\r\n]') { return "'$Value" }
    return $Value
}

function New-ReindexReportContent {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Run, [Parameter(Mandatory)][hashtable] $Snapshot)

    $rows = foreach ($site in $Snapshot.Sites) {
        [pscustomobject]@{
            RunId = $Snapshot.RunId
            SiteUrl = ConvertTo-ReindexCsvCell (Get-ReindexField $site SiteUrl)
            Template = ConvertTo-ReindexCsvCell (Get-ReindexField $site Template)
            Outcome = Get-ReindexField $site Status
            Reason = ConvertTo-ReindexCsvCell (Get-ReindexField $site Reason)
            Error = ConvertTo-ReindexCsvCell (Get-ReindexField $site ErrorMessage)
            Attempts = Get-ReindexField $site Attempts
            UpdatedUtc = Get-ReindexField $site UpdatedUtc
        }
    }
    $csv = if ($Snapshot.Sites.Count -eq 0) {
        '"RunId","SiteUrl","Template","Outcome","Reason","Error","Attempts","UpdatedUtc"'
    } else {
        ($rows | ConvertTo-Csv -NoTypeInformation) -join "`r`n"
    }
    $html = [Text.StringBuilder]::new()
    [void]$html.AppendLine('<!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width"><title>SharePoint reindex report</title><style>body{font-family:Segoe UI,Arial,sans-serif;margin:2rem}table{border-collapse:collapse;width:100%}th,td{border:1px solid #ccc;padding:.5rem;text-align:left;overflow-wrap:anywhere}th{background:#eee}</style></head><body>')
    [void]$html.AppendLine("<h1>SharePoint reindex report</h1><p>Run: $([Net.WebUtility]::HtmlEncode($Snapshot.RunId))</p>")
    [void]$html.AppendLine("<p>Status: $($Snapshot.Status) | Processed: $($Snapshot.CompletedSites) / $($Snapshot.SelectedSites)</p>")
    [void]$html.AppendLine("<p>Accepted: $($Snapshot.Counts.RequestAccepted) | Skipped: $($Snapshot.Counts.Skipped) | Failed: $($Snapshot.Counts.Failed) | Preview: $($Snapshot.Counts.Preview) | Pending: $($Snapshot.Counts.Pending) | Processing: $($Snapshot.Counts.Processing) | Missing records: $($Snapshot.MissingRecords)</p>")
    [void]$html.AppendLine("<p>Generated (UTC): $($Snapshot.GeneratedUtc). Download again for updated progress.</p>")
    [void]$html.AppendLine('<p>An accepted request does not mean indexing has finished. Pending work may be paused, awaiting retry, or expired; an empty queue does not establish completion.</p>')
    if ($Run.ProducerStatus -eq 'Failed') {
        [void]$html.AppendLine("<p>Start failure: $([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run ProducerError)))</p>")
    }
    [void]$html.AppendLine("<p><a href=`"$([Net.WebUtility]::HtmlEncode((Get-ReindexField $Run CsvReportUrl)))`">Download CSV</a></p><table><thead><tr><th>Site URL</th><th>Template</th><th>Outcome</th><th>Reason</th><th>Error</th><th>Attempts</th><th>Updated (UTC)</th></tr></thead><tbody>")
    foreach ($site in $Snapshot.Sites) {
        [void]$html.Append('<tr>')
        foreach ($field in @('SiteUrl', 'Template', 'Status', 'Reason', 'ErrorMessage', 'Attempts', 'UpdatedUtc')) {
            [void]$html.Append("<td>$([Net.WebUtility]::HtmlEncode((Get-ReindexField $site $field)))</td>")
        }
        [void]$html.AppendLine('</tr>')
    }
    [void]$html.AppendLine('</tbody></table></body></html>')
    return @{ Csv = $csv + "`r`n"; Html = $html.ToString() }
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
    $folder = Get-PnPFolder -Url $destinationPath -Connection $connection -ErrorAction Stop
    if ($null -eq $folder) { throw 'Report destination folder does not exist.' }
    $relativePath = $destinationPath.Substring([uri]::UnescapeDataString($siteUri.AbsolutePath).TrimEnd('/').Length).TrimStart('/')
    $reportPath = "$relativePath/ReindexReports/$runId"
    $reportFolder = Resolve-PnPFolder -SiteRelativePath $reportPath -Connection $connection -ErrorAction Stop
    if ($null -eq $reportFolder) { throw 'Report output folder could not be resolved.' }
    Add-PnPFile -Folder $reportPath -FileName report.csv -Content $content.Csv -Connection $connection -ErrorAction Stop | Out-Null
    Add-PnPFile -Folder $reportPath -FileName report.html -Content $content.Html -Connection $connection -ErrorAction Stop | Out-Null
    Set-ReindexRun -Client $Client -RunId $runId -Values @{
        ReportPublishedVersion = $Run.ReportVersion
        ReportPublishedUtc = $snapshot.GeneratedUtc
        ReportStatus = $snapshot.Status
        ReportError = ''
    }
}

Export-ModuleMember -Function Get-ReindexReportSite, Get-ReindexReportSnapshot, New-ReindexReportContent, Publish-ReindexReport
