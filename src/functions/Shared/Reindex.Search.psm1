Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop

$script:searchColumns = @('Title', 'Path', 'SPSiteUrl', 'SPWebUrl', 'ListId', 'DocId')

function Get-ReindexSearchCriteria {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary] $Body, [switch] $OptionalCollapse)

    $hasQuery = $Body.Contains('SearchQuery')
    $hasCollapse = $Body.Contains('CollapseSpecification')
    if (-not $hasQuery -and -not $hasCollapse) { return $null }
    if (-not $hasQuery -or (-not $hasCollapse -and -not $OptionalCollapse) -or
        $Body['SearchQuery'] -isnot [string] -or
        ($hasCollapse -and $Body['CollapseSpecification'] -isnot [string]) -or
        [string]::IsNullOrWhiteSpace($Body['SearchQuery']) -or
        ($hasCollapse -and [string]::IsNullOrWhiteSpace($Body['CollapseSpecification']))) {
        if ($OptionalCollapse) {
            throw [ArgumentException]::new('SearchQuery must be a nonempty string; CollapseSpecification may be omitted or supplied as a nonempty string.')
        }
        throw [ArgumentException]::new('SearchQuery and CollapseSpecification must both be nonempty strings, or both omitted.')
    }
    if ($Body['SearchQuery'].Length -gt 8192 -or ($hasCollapse -and $Body['CollapseSpecification'].Length -gt 1024)) {
        throw [ArgumentException]::new('SearchQuery is limited to 8192 characters and CollapseSpecification to 1024 characters.')
    }
    return @{
        SearchQuery = $Body['SearchQuery']
        CollapseSpecification = if ($hasCollapse) { $Body['CollapseSpecification'] } else { '' }
    }
}

function Get-ReindexSearchSiteUrl {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $TenantHost)

    $uri = $null
    if (-not [uri]::TryCreate("https://$TenantHost/", [UriKind]::Absolute, [ref]$uri) -or
        $uri.Host -ine $TenantHost -or -not $uri.IsDefaultPort -or
        $uri.UserInfo -or $uri.Query -or $uri.Fragment -or $uri.AbsolutePath -ne '/') {
        throw 'REINDEX_TENANT_HOST must be a valid tenant hostname.'
    }
    return $uri.AbsoluteUri
}

function Get-ReindexSearchResults {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Query, [string] $CollapseSpecification, [Parameter(Mandatory)] $Connection)

    $records = [Collections.Generic.List[object]]::new()
    # Large RowLimit values can bypass SharePoint's collapse processing.
    $pageSize = if ([string]::IsNullOrWhiteSpace($CollapseSpecification)) { 500 } else { 50 }
    $startRow = 0
    do {
        if ($startRow -gt 50000) {
            throw 'Search exceeded the SharePoint StartRow paging limit of 50000; no partial CSV or work was registered.'
        }
        $searchRequest = @{
            __metadata = @{ type = 'Microsoft.Office.Server.Search.REST.SearchRequest' }
            Querytext = ''; QueryTemplate = "{searchTerms} $Query"; StartRow = $startRow; RowLimit = $pageSize
            ClientType = 'PnPModernSearch'; SelectProperties = @{ results = $script:searchColumns }
            SourceId = '8413cd39-2156-4e00-b54d-11efd9abdb89'
            EnableNicknames = $false; EnablePhonetic = $false
            Properties = @{
                results = @(
                    @{ Name = 'EnableDynamicGroups'; Value = @{ BoolVal = $true; QueryPropertyValueTypeIndex = 3 } }
                    @{ Name = 'EnableMultiGeoSearch'; Value = @{ BoolVal = $true; QueryPropertyValueTypeIndex = 3 } }
                    @{ Name = 'ClientFunction'; Value = @{ StrVal = 'PnPSearchWebPart'; QueryPropertyValueTypeIndex = 1 } }
                )
            }
            TrimDuplicates = $false; EnableQueryRules = $false
        }
        if (-not [string]::IsNullOrWhiteSpace($CollapseSpecification)) {
            $searchRequest.CollapseSpecification = $CollapseSpecification
        }
        # PnP's object parameter must receive JSON text, not a PSObject wrapper.
        [string] $content = @{ request = $searchRequest } | ConvertTo-Json -Depth 5 -Compress
        $response = Invoke-PnPSPRestMethod -Url '/_api/search/postquery' -Method Post `
            -Content $content -ContentType 'application/json;odata=verbose' `
            -Accept 'application/json;odata=nometadata' -Raw -Connection $Connection -ErrorAction Stop
        $node = $response | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        foreach ($name in @('PrimaryQueryResult', 'RelevantResults', 'Table', 'Rows')) {
            if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($name)) {
                throw "Search REST response is missing $name; no partial CSV or work was registered."
            }
            $node = $node[$name]
        }
        if ($node -isnot [array]) { throw 'Search REST response Rows must be an array.' }
        $rows = $node
        foreach ($row in $rows) {
            if ($row -isnot [System.Collections.IDictionary] -or $row['Cells'] -isnot [array]) {
                throw 'Search REST result must contain a Cells array.'
            }
            $properties = @{}
            foreach ($cell in $row.Cells) {
                if ($cell -isnot [System.Collections.IDictionary] -or
                    $cell['Key'] -isnot [string] -or [string]::IsNullOrWhiteSpace($cell['Key']) -or
                    -not $cell.Contains('Value')) {
                    throw 'Search REST result contains an invalid cell.'
                }
                $properties[$cell.Key] = [string]$cell.Value
            }
            $records.Add($properties)
        }
        $startRow += $pageSize
    } while ($rows.Count -gt 0)
    return $records.ToArray()
}

function Get-ReindexSearchPreviewCsv {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Query, [string] $CollapseSpecification, [Parameter(Mandatory)] $Connection)

    $rows = @(Get-ReindexSearchResults -Query $Query -CollapseSpecification $CollapseSpecification -Connection $Connection)
    $records = @(foreach ($row in $rows) {
        $values = [ordered]@{}
        foreach ($column in $script:searchColumns) {
            $values[$column] = ConvertTo-ReindexCsvCell ([string]$row[$column])
        }
        [pscustomobject]$values
    })
    $csv = if ($records.Count -gt 0) { ($records | ConvertTo-Csv -NoTypeInformation) -join "`r`n" }
        else { '"' + ($script:searchColumns -join '","') + '"' }
    return @{ Csv = $csv + "`r`n"; ResultCount = $records.Count }
}

function ConvertTo-ReindexListTarget {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Result, [Parameter(Mandatory)][string] $TenantHost)

    $values = @{}
    foreach ($name in @('SPSiteUrl', 'SPWebUrl', 'ListId')) {
        if ($Result -is [System.Collections.IDictionary]) { $values[$name] = [string]$Result[$name] }
        elseif ($Result.PSObject.Properties[$name]) { $values[$name] = [string]$Result.$name }
        else { $values[$name] = '' }
    }
    $id = [guid]::Empty
    if (-not [guid]::TryParse($values.ListId, [ref]$id) -or $id -eq [guid]::Empty) {
        throw 'Search returned a result without a valid ListId; no work was registered.'
    }
    $urls = @{}
    foreach ($name in @('SPSiteUrl', 'SPWebUrl')) {
        $uri = $null
        if (-not [uri]::TryCreate($values[$name], [UriKind]::Absolute, [ref]$uri) -or
            $uri.Scheme -ne 'https' -or $uri.Host -ine $TenantHost -or -not $uri.IsDefaultPort -or
            $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
            throw "Search returned an invalid or unexpected ${name}; no work was registered."
        }
        $urls[$name] = $uri.AbsoluteUri.TrimEnd('/')
    }
    if ($urls.SPWebUrl -ine $urls.SPSiteUrl -and
        -not $urls.SPWebUrl.StartsWith($urls.SPSiteUrl + '/', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'Search returned a web outside its site collection; no work was registered.'
    }
    return @{ SiteUrl = $urls.SPSiteUrl; WebUrl = $urls.SPWebUrl; ListId = $id.ToString(); TargetType = 'List' }
}

function Get-ReindexSearchTargets {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Query,
        [Parameter(Mandatory)][string] $CollapseSpecification,
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)][string] $TenantHost
    )

    $rows = @(Get-ReindexSearchResults -Query $Query -CollapseSpecification $CollapseSpecification -Connection $Connection)
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $oneDriveHost = $TenantHost -replace '^([^.]+)\.', '$1-my.'
    foreach ($row in $rows) {
        $siteUrl = [string]$row['SPSiteUrl']
        $siteUri = $null
        if ([uri]::TryCreate($siteUrl, [UriKind]::Absolute, [ref]$siteUri) -and $siteUri.Host -ieq $oneDriveHost) {
            Write-Warning "Excluded OneDrive search result: $siteUrl"
            continue
        }
        $target = ConvertTo-ReindexListTarget -Result $row -TenantHost $TenantHost
        $key = Get-ReindexTargetKey -SiteUrl $target.SiteUrl -WebUrl $target.WebUrl -ListId $target.ListId
        if ($seen.Add($key)) { Write-Output $target }
    }
}

Export-ModuleMember -Function Get-ReindexSearchCriteria, Get-ReindexSearchSiteUrl, Get-ReindexSearchPreviewCsv, ConvertTo-ReindexListTarget, Get-ReindexSearchTargets
