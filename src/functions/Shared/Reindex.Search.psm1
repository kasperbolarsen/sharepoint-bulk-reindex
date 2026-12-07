Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop

$script:searchColumns = @('Title', 'Path', 'SPSiteUrl', 'SPWebUrl', 'ListId', 'DocId')
$script:previewColumns = $script:searchColumns + @('Outcome', 'Error')

function Get-ReindexSearchCriteria {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Collections.IDictionary] $Body)

    $hasQuery = $Body.Contains('SearchQuery')
    $hasCollapse = $Body.Contains('CollapseSpecification')
    if (-not $hasQuery -and -not $hasCollapse) { return $null }
    if (-not $hasQuery -or
        $Body['SearchQuery'] -isnot [string] -or
        ($hasCollapse -and $Body['CollapseSpecification'] -isnot [string]) -or
        [string]::IsNullOrWhiteSpace($Body['SearchQuery']) -or
        ($hasCollapse -and [string]::IsNullOrWhiteSpace($Body['CollapseSpecification']))) {
        throw [ArgumentException]::new('SearchQuery must be a nonempty string; the legacy CollapseSpecification may be omitted or supplied as a nonempty string (ignored).')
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

function New-ReindexSearchRequest {
    param(
        [Parameter(Mandatory)][string] $Query,
        [Parameter(Mandatory)][int] $StartRow,
        [Parameter(Mandatory)][int] $PageSize,
        [string] $CollapseSpecification
    )

    $request = @{
        __metadata = @{ type = 'Microsoft.Office.Server.Search.REST.SearchRequest' }
        Querytext = ''; QueryTemplate = "{searchTerms} $Query"; StartRow = $StartRow; RowLimit = $PageSize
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
        $request.CollapseSpecification = $CollapseSpecification
    }
    return $request
}

function Get-ReindexSearchCollapseDiagnostic {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Query, [Parameter(Mandatory)] $Connection)

    $pages = [Collections.Generic.List[object]]::new()
    foreach ($pageSize in @(200, 500)) {
        $previousIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
        foreach ($startRow in @(0, $pageSize)) {
            $request = New-ReindexSearchRequest -Query $Query -StartRow $startRow `
                -PageSize $pageSize -CollapseSpecification 'ListId:1'
            [string] $content = @{ request = $request } | ConvertTo-Json -Depth 5 -Compress
            [string] $response = Invoke-PnPSPRestMethod -Url '/_api/search/postquery' -Method Post `
                -Content $content -ContentType 'application/json;odata=verbose' `
                -Accept 'application/json;odata=nometadata' -Raw -Connection $Connection -ErrorAction Stop
            $node = $response | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            foreach ($name in @('PrimaryQueryResult', 'RelevantResults', 'Table', 'Rows')) {
                if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($name)) {
                    throw "Search REST response is missing $name for page size $pageSize, start row $startRow."
                }
                $node = $node[$name]
            }
            if ($node -isnot [array]) { throw 'Search REST response Rows must be an array.' }
            $pageIds = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $validIds = 0
            $missingOrInvalidIds = 0
            $previousPageDuplicates = 0
            foreach ($row in $node) {
                if ($row -isnot [System.Collections.IDictionary] -or $row['Cells'] -isnot [array]) {
                    throw 'Search REST result must contain a Cells array.'
                }
                $listCells = @($row['Cells'] | Where-Object {
                    $_ -is [System.Collections.IDictionary] -and $_['Key'] -eq 'ListId'
                })
                $id = [guid]::Empty
                if ($listCells.Count -ne 1 -or -not $listCells[0].Contains('Value') -or
                    -not [guid]::TryParse([string]$listCells[0]['Value'], [ref]$id) -or $id -eq [guid]::Empty) {
                    $missingOrInvalidIds++
                    continue
                }
                $idString = $id.ToString()
                $validIds++
                if ($previousIds.Contains($idString)) { $previousPageDuplicates++ }
                [void]$pageIds.Add($idString)
            }
            foreach ($id in $pageIds) { [void]$previousIds.Add($id) }
            $pages.Add(@{
                PageSize = $pageSize
                StartRow = $startRow
                RowCount = $node.Count
                DistinctListIds = $pageIds.Count
                DuplicateListIdRows = $validIds - $pageIds.Count
                RowsSeenOnPreviousPage = $previousPageDuplicates
                MissingOrInvalidListIds = $missingOrInvalidIds
                RawResponse = $response
            })
        }
    }
    return @{ SearchQuery = $Query; CollapseSpecification = 'ListId:1'; Pages = $pages.ToArray() }
}

function Get-ReindexSearchResults {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Query,
        [string] $CollapseSpecification,
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)][string] $TenantHost,
        [switch] $ContinueOnError
    )

    if (-not [string]::IsNullOrWhiteSpace($CollapseSpecification)) {
        Write-Warning 'CollapseSpecification is temporarily disabled and is not sent to SharePoint; results are deduplicated locally by owning web and list ID.'
    }
    $records = [Collections.Generic.List[object]]::new()
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $resolved = @{}
    $lookupFailures = @{}
    $reportedErrors = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $excludedSubsites = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $excludedContentStorage = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $oneDriveHost = $TenantHost -replace '^([^.]+)\.', '$1-my.'
    $pageSize = 500
    $startRow = 0
    do {
        try {
            if ($startRow -gt 50000) {
                throw 'Search exceeded the SharePoint StartRow paging limit of 50000; no work was registered.'
            }
            $searchRequest = New-ReindexSearchRequest -Query $Query -StartRow $startRow -PageSize $pageSize
            # PnP's object parameter must receive JSON text, not a PSObject wrapper.
            [string] $content = @{ request = $searchRequest } | ConvertTo-Json -Depth 5 -Compress
            $response = Invoke-PnPSPRestMethod -Url '/_api/search/postquery' -Method Post `
                -Content $content -ContentType 'application/json;odata=verbose' `
                -Accept 'application/json;odata=nometadata' -Raw -Connection $Connection -ErrorAction Stop
            $node = $response | ConvertFrom-Json -AsHashtable -ErrorAction Stop
            foreach ($name in @('PrimaryQueryResult', 'RelevantResults', 'Table', 'Rows')) {
                if ($node -isnot [System.Collections.IDictionary] -or -not $node.Contains($name)) {
                    throw "Search REST response is missing $name; no work was registered."
                }
                $node = $node[$name]
            }
            if ($node -isnot [array]) { throw 'Search REST response Rows must be an array.' }
            $rows = $node
        } catch {
            if (-not $ContinueOnError) { throw }
            $message = "Inventory incomplete: search page starting at row $startRow failed: $($_.Exception.Message)"
            Write-Warning $message
            $records.Add(@{ Outcome = 'Incomplete'; Error = $message })
            break
        }
        $rowNumber = $startRow
        foreach ($row in $rows) {
            $rowNumber++
            $properties = @{}
            try {
                if ($row -isnot [System.Collections.IDictionary] -or $row['Cells'] -isnot [array]) {
                    throw 'Search REST result must contain a Cells array.'
                }
                $invalidCell = $false
                foreach ($cell in $row.Cells) {
                    if ($cell -isnot [System.Collections.IDictionary] -or
                        $cell['Key'] -isnot [string] -or [string]::IsNullOrWhiteSpace($cell['Key']) -or
                        -not $cell.Contains('Value')) {
                        $invalidCell = $true
                        continue
                    }
                    $properties[$cell.Key] = [string]$cell.Value
                }
                if ($invalidCell) { throw 'Search REST result contains an invalid cell.' }
                $siteUrl = [string]$properties['SPSiteUrl']
                $siteUri = $null
                if ([uri]::TryCreate($siteUrl, [UriKind]::Absolute, [ref]$siteUri) -and $siteUri.Host -ieq $oneDriveHost) {
                    Write-Warning "Excluded OneDrive search result: $siteUrl"
                    continue
                }
                if ($null -ne $siteUri -and (Test-ReindexContentStorageUrl -Uri $siteUri -TenantHost $TenantHost)) {
                    if ($excludedContentStorage.Add($siteUri.AbsoluteUri.TrimEnd('/'))) {
                        Write-Warning "Excluded SharePoint content storage search results: $siteUrl"
                    }
                    continue
                }
                $listId = [guid]::Empty
                if ([guid]::TryParse([string]$properties['ListId'], [ref]$listId) -and $listId -eq [guid]::Empty) {
                    Write-Warning "Excluded site-only search result with an empty ListId: $siteUrl"
                    continue
                }
                if ([string]::IsNullOrWhiteSpace([string]$properties['SPWebUrl'])) {
                    $candidate = ConvertTo-ReindexListTarget -Result @{
                        SPSiteUrl = $siteUrl; SPWebUrl = $siteUrl; ListId = $properties['ListId']
                    } -TenantHost $TenantHost
                    $lookupKey = Get-ReindexTargetKey -SiteUrl $candidate.SiteUrl -WebUrl $candidate.WebUrl -ListId $candidate.ListId
                    if ($lookupFailures.ContainsKey($lookupKey)) {
                        throw $lookupFailures[$lookupKey]
                    }
                    if (-not $resolved.ContainsKey($lookupKey)) {
                        $lookupUrl = "$($candidate.SiteUrl)/_api/web/lists(guid'$($candidate.ListId)')?`$select=Id,ParentWeb/Url&`$expand=ParentWeb"
                        try {
                            $lookupResponse = Invoke-PnPSPRestMethod -Url $lookupUrl -Method Get `
                                -Accept 'application/json;odata=nometadata' -Raw -Connection $Connection -ErrorAction Stop
                            $list = $lookupResponse | ConvertFrom-Json -AsHashtable -ErrorAction Stop
                            $actualId = [guid]::Empty
                            if ($list -isnot [System.Collections.IDictionary] -or
                                -not [guid]::TryParse([string]$list['Id'], [ref]$actualId) -or
                                $actualId -ne [guid]$candidate.ListId -or
                                $list['ParentWeb'] -isnot [System.Collections.IDictionary]) {
                                throw 'Root-web list lookup returned an invalid list identity; no work was registered.'
                            }
                            $verified = ConvertTo-ReindexListTarget -Result @{
                                SPSiteUrl = $candidate.SiteUrl; SPWebUrl = $list['ParentWeb']['Url']; ListId = $candidate.ListId
                            } -TenantHost $TenantHost
                            if ($verified.WebUrl -ine $candidate.SiteUrl) {
                                throw 'Root-web list lookup returned a different owning web; no work was registered.'
                            }
                            $resolved[$lookupKey] = $verified.WebUrl
                        } catch {
                            $failure = [InvalidOperationException]::new(
                                "Root-web lookup failed for site $($candidate.SiteUrl), list $($candidate.ListId): $($_.Exception.Message)",
                                $_.Exception)
                            $lookupFailures[$lookupKey] = $failure
                            throw $failure
                        }
                    }
                    $properties['SPWebUrl'] = $resolved[$lookupKey]
                }
                $target = ConvertTo-ReindexListTarget -Result $properties -TenantHost $TenantHost
                $key = Get-ReindexTargetKey -SiteUrl $target.SiteUrl -WebUrl $target.WebUrl -ListId $target.ListId
                if ($target.WebUrl -ine $target.SiteUrl) {
                    if ($excludedSubsites.Add($key)) {
                        Write-Warning "Excluded subsite search target: $($target.WebUrl) (list $($target.ListId))."
                    }
                    continue
                }
                if ($seen.Add($key)) {
                    $properties.SPSiteUrl = $target.SiteUrl
                    $properties.SPWebUrl = $target.WebUrl
                    $properties.ListId = $target.ListId
                    $properties.Outcome = 'Matched'
                    $properties.Error = ''
                    $records.Add($properties)
                }
            } catch {
                if (-not $ContinueOnError) { throw }
                $message = $_.Exception.Message
                $errorKey = "$($properties['SPSiteUrl'])|$($properties['SPWebUrl'])|$($properties['ListId'])|$message"
                if (-not $properties['SPSiteUrl'] -and -not $properties['ListId']) { $errorKey = "row:$rowNumber|$message" }
                if ($reportedErrors.Add($errorKey)) {
                    $detail = "Search result at row ${rowNumber}: $message"
                    Write-Warning $detail
                    $properties['Outcome'] = 'Error'
                    $properties['Error'] = $detail
                    $records.Add($properties)
                }
            }
        }
        $startRow += $pageSize
    } while ($rows.Count -gt 0)
    return $records.ToArray()
}

function Get-ReindexSearchPreviewCsv {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string] $Query,
        [string] $CollapseSpecification,
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)][string] $TenantHost
    )

    $rows = @(Get-ReindexSearchResults -Query $Query -CollapseSpecification $CollapseSpecification -Connection $Connection -TenantHost $TenantHost -ContinueOnError)
    return ConvertTo-ReindexSearchPreviewCsv -Rows $rows
}

function ConvertTo-ReindexSearchPreviewCsv {
    param([Parameter(Mandatory)][AllowEmptyCollection()][object[]] $Rows)

    $records = @(foreach ($row in $rows) {
        $values = [ordered]@{}
        foreach ($column in $script:previewColumns) {
            $values[$column] = ConvertTo-ReindexCsvCell ([string]$row[$column])
        }
        [pscustomobject]$values
    })
    $csv = if ($records.Count -gt 0) { ($records | ConvertTo-Csv -NoTypeInformation) -join "`r`n" }
        else { '"' + ($script:previewColumns -join '","') + '"' }
    $errorCount = @($rows | Where-Object { $_.Outcome -ne 'Matched' }).Count
    return @{ Csv = $csv + "`r`n"; ResultCount = $records.Count - $errorCount; ErrorCount = $errorCount }
}

function New-ReindexSearchFailurePreview {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Message)

    return ConvertTo-ReindexSearchPreviewCsv -Rows @(@{ Outcome = 'Incomplete'; Error = "Inventory incomplete: $Message" })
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
        [string] $CollapseSpecification,
        [Parameter(Mandatory)] $Connection,
        [Parameter(Mandatory)][string] $TenantHost
    )

    $rows = @(Get-ReindexSearchResults -Query $Query -CollapseSpecification $CollapseSpecification -Connection $Connection -TenantHost $TenantHost)
    foreach ($row in $rows) {
        ConvertTo-ReindexListTarget -Result $row -TenantHost $TenantHost
    }
}

Export-ModuleMember -Function Get-ReindexSearchCriteria, Get-ReindexSearchSiteUrl, Get-ReindexSearchCollapseDiagnostic, Get-ReindexSearchPreviewCsv, New-ReindexSearchFailurePreview, ConvertTo-ReindexListTarget, Get-ReindexSearchTargets
