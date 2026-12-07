BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Search.psm1" -Force
    function global:Invoke-PnPSPRestMethod {
        [CmdletBinding()]
        param($Url, $Method, $Content, $ContentType, $Accept, [switch]$Raw, $Connection)
    }
    function New-TestSearchRow {
        param(
            [int] $Number = 1,
            [string] $WebUrl = 'https://contoso.sharepoint.com/sites/a',
            [string] $ListId = "00000000-0000-0000-0000-$($Number.ToString('000000000000'))"
        )
        @{
            Title = "Result $Number"; Path = "$WebUrl/Documents/$Number.docx"
            SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; SPWebUrl = $WebUrl
            ListId = $ListId; DocId = [string]$Number
        }
    }
    function New-TestSearchResponse {
        param([object[]] $Rows = @())
        @{
            PrimaryQueryResult = @{
                RelevantResults = @{
                    Table = @{
                        Rows = @(foreach ($row in $Rows) {
                            @{ Cells = @(foreach ($key in $row.Keys) { @{ Key = $key; Value = $row[$key] } }) }
                        })
                    }
                }
            }
        } | ConvertTo-Json -Depth 10 -Compress
    }
}

Describe 'ListId collapse diagnostic' {
    It 'requests two pages for each page size and preserves raw responses and duplicate counts' {
        $script:diagnosticRequests = [Collections.Generic.List[object]]::new()
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $request = ($Content | ConvertFrom-Json -AsHashtable).request
            $diagnosticRequests.Add($request)
            if ($request.StartRow -eq 0) {
                New-TestSearchResponse -Rows @((New-TestSearchRow), (New-TestSearchRow))
            } else {
                New-TestSearchResponse -Rows @((New-TestSearchRow), (New-TestSearchRow -ListId 'invalid'))
            }
        }
        $result = Get-ReindexSearchCollapseDiagnostic -Query 'RefinableString00:*' -Connection 'connection'
        $result.CollapseSpecification | Should -Be 'ListId:1'
        $result.Pages.Count | Should -Be 4
        $result.Pages.PageSize | Should -Be @(200, 200, 500, 500)
        $result.Pages.StartRow | Should -Be @(0, 200, 0, 500)
        foreach ($page in $result.Pages) {
            $page.RowCount | Should -Be 2
            $page.DistinctListIds | Should -Be 1
            @((($page.RawResponse | ConvertFrom-Json -AsHashtable).PrimaryQueryResult.RelevantResults.Table.Rows)).Count | Should -Be 2
        }
        $result.Pages[0].DuplicateListIdRows | Should -Be 1
        $result.Pages[1].RowsSeenOnPreviousPage | Should -Be 1
        $result.Pages[1].MissingOrInvalidListIds | Should -Be 1
        foreach ($request in $diagnosticRequests) {
            $request.CollapseSpecification | Should -Be 'ListId:1'
            $request.QueryTemplate | Should -Be '{searchTerms} RefinableString00:*'
            $request.TrimDuplicates | Should -BeFalse
        }
    }

    It 'fails explicitly on a malformed search response' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search { '{}' }
        { Get-ReindexSearchCollapseDiagnostic -Query '*' -Connection 'connection' } |
            Should -Throw '*missing PrimaryQueryResult*'
    }
}

Describe 'Shared local list selection for preview and discovery' {
    BeforeEach {
        $script:searchRequests = [Collections.Generic.List[string]]::new()
        Mock Write-Warning -ModuleName Reindex.Search {}
    }

    It 'excludes content storage before list lookup in preview and discovery' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if ($Method -eq 'Get') { throw 'Unexpected container list lookup' }
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                $row = New-TestSearchRow
                $row.SPSiteUrl = 'https://contoso.sharepoint.com/ContentStorage/container'
                $row.SPWebUrl = ''
                $row
                $row
                $row = New-TestSearchRow -Number 2 -WebUrl 'https://contoso.sharepoint.com/contentstorage/other'
                $row.SPSiteUrl = $row.SPWebUrl
                $row
                $row = New-TestSearchRow -Number 3 -WebUrl 'https://contoso.sharepoint.com/contentstorage-other'
                $row.SPSiteUrl = $row.SPWebUrl
                $row
                New-TestSearchRow -Number 4
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $targets = @(Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com')
        $preview.ResultCount | Should -Be 2
        $preview.ErrorCount | Should -Be 0
        $targets.ListId | Should -Be @($preview.Csv | ConvertFrom-Csv).ListId
        $targets.Count | Should -Be 2
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 0 -Exactly -ParameterFilter { $Method -eq 'Get' }
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times 4 -Exactly -ParameterFilter {
            $Message -like '*Excluded SharePoint content storage*'
        }
    }

    It 'does not hide an invalid content storage site URL as an exclusion' -ForEach @(
        @{ SiteUrl = 'https://evil.example/contentstorage/container' }
        @{ SiteUrl = 'http://contoso.sharepoint.com/contentstorage/container' }
        @{ SiteUrl = 'https://contoso.sharepoint.com/contentstorage/container?x=1' }
    ) {
        $script:invalidSiteUrl = $SiteUrl
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                $row = New-TestSearchRow
                $row.SPSiteUrl = $invalidSiteUrl
                $row.SPWebUrl = ''
                $row
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $preview.ErrorCount | Should -Be 1
        @($preview.Csv | ConvertFrom-Csv)[0].Error | Should -BeLike '*invalid or unexpected SPSiteUrl*'
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' } |
            Should -Throw '*invalid or unexpected SPSiteUrl*'
    }

    It 'omits server collapse and deduplicates all pages identically in preview and discovery' -ForEach @(
        @{ Collapse = '' }
        @{ Collapse = 'ListId:1' }
        @{ Collapse = 'Title:1,ListId:1' }
    ) {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $searchRequests.Add($Content)
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $pageRows = @(if ($start -eq 0) {
                foreach ($i in 1..500) { New-TestSearchRow -Number $i }
            } elseif ($start -eq 500) {
                New-TestSearchRow -Number 1 -WebUrl 'https://CONTOSO.sharepoint.com/sites/A/' `
                    -ListId '{00000000-0000-0000-0000-000000000001}'
                New-TestSearchRow -Number 501
                New-TestSearchRow -Number 501
                New-TestSearchRow -Number 1 -WebUrl 'https://contoso.sharepoint.com/sites/a/sub'
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query 'RefinableString02:*' -CollapseSpecification $Collapse `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com'
        $targets = @(Get-ReindexSearchTargets -Query 'RefinableString02:*' -CollapseSpecification $Collapse `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com')
        $csvRows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 501
        $targets.Count | Should -Be 501
        $targets.ListId | Should -Be $csvRows.ListId
        $targets.WebUrl | Should -Be $csvRows.SPWebUrl
        $csvRows[0].Title | Should -Be 'Result 1'
        $csvRows[0].SPWebUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
        $searchRequests.Count | Should -Be 6
        for ($i = 0; $i -lt 3; $i++) {
            $searchRequests[$i] | Should -Be $searchRequests[$i + 3]
        }
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 6 -Exactly -ParameterFilter {
            $requestBody = ($Content | ConvertFrom-Json -AsHashtable).request
            $Url -eq '/_api/search/postquery' -and $Method -eq 'Post' -and
            $ContentType -eq 'application/json;odata=verbose' -and $Accept -eq 'application/json;odata=nometadata' -and
            $Raw -and $Connection -eq 'connection' -and
            $requestBody.Querytext -eq '' -and $requestBody.QueryTemplate -eq '{searchTerms} RefinableString02:*' -and
            -not $requestBody.Contains('CollapseSpecification') -and $requestBody.RowLimit -eq 500 -and
            $requestBody.ClientType -eq 'PnPModernSearch' -and
            $requestBody.SourceId -eq '8413cd39-2156-4e00-b54d-11efd9abdb89' -and
            $requestBody.TrimDuplicates -eq $false -and $requestBody.EnableQueryRules -eq $false -and
            $requestBody.Properties.results[2].Value.StrVal -eq 'PnPSearchWebPart' -and
            $requestBody.SelectProperties.results -contains 'ListId'
        }
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 1000
        }
        $warningCount = if ($Collapse) { 2 } else { 0 }
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times $warningCount -Exactly -ParameterFilter {
            $Message -like '*CollapseSpecification*not sent*'
        }
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter {
            $Message -like '*Excluded subsite search target*'
        }
    }

    It 'resolves missing web URLs once per root-web list in preview and discovery' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if ($Method -eq 'Get') {
                return '{"Id":"00000000-0000-0000-0000-000000000001","ParentWeb":{"Url":"https://contoso.sharepoint.com/sites/a/"}}'
            }
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                $row = New-TestSearchRow
                $row.SPWebUrl = $null
                $row
                $row = New-TestSearchRow
                $row.Remove('SPWebUrl')
                $row
                New-TestSearchRow
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $targets = @(Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com')
        $preview.ResultCount | Should -Be 1
        @($preview.Csv | ConvertFrom-Csv)[0].SPWebUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
        $targets.Count | Should -Be 1
        $targets[0].WebUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter {
            $Method -eq 'Get' -and $Connection -eq 'connection' -and
            $Url -eq "https://contoso.sharepoint.com/sites/a/_api/web/lists(guid'00000000-0000-0000-0000-000000000001')?`$select=Id,ParentWeb/Url&`$expand=ParentWeb"
        }
    }

    It 'reports an unverified root-web list in preview and fails discovery' -ForEach @(
        @{ LookupResponse = '{"Id":"00000000-0000-0000-0000-000000000002","ParentWeb":{"Url":"https://contoso.sharepoint.com/sites/a"}}'; Expected = '*invalid list identity*' }
        @{ LookupResponse = '{"Id":"00000000-0000-0000-0000-000000000001","ParentWeb":{"Url":"https://contoso.sharepoint.com/sites/a/sub"}}'; Expected = '*different owning web*' }
        @{ LookupResponse = '{"Id":"00000000-0000-0000-0000-000000000001"}'; Expected = '*invalid list identity*' }
        @{ LookupResponse = '{"Id":"00000000-0000-0000-0000-000000000001","ParentWeb":{"Url":"https://evil.example/"}}'; Expected = '*invalid or unexpected SPWebUrl*' }
    ) {
        $script:lookupResponse = $LookupResponse
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if ($Method -eq 'Get') { return $lookupResponse }
            $row = New-TestSearchRow
            $row.SPWebUrl = ''
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchRow -Number 2
                $row
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $csvRows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 1
        $preview.ErrorCount | Should -Be 1
        $csvRows[1].Outcome | Should -Be 'Error'
        $csvRows[1].Error | Should -BeLike $Expected
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' |
            ForEach-Object { $emitted.Add($_) } } | Should -Throw $Expected
        $emitted.Count | Should -Be 0
    }

    It 'records a lookup failure once and continues with subsequent lists' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if ($Method -eq 'Get') { throw 'List lookup unavailable' }
            $row = New-TestSearchRow
            $row.SPWebUrl = ''
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                $row
                $row
                New-TestSearchRow -Number 2
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 1
        $preview.ErrorCount | Should -Be 1
        $rows[0].Outcome | Should -Be 'Error'
        $rows[0].Error | Should -BeLike '*List lookup unavailable*'
        $rows[1].Outcome | Should -Be 'Matched'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 1 -Exactly -ParameterFilter { $Method -eq 'Get' }
    }

    It 'validates the site URL before looking up a missing web URL' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $row = New-TestSearchRow
            $row.SPSiteUrl = 'https://evil.example/sites/a'
            $row.SPWebUrl = ''
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) { $row })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        @($preview.Csv | ConvertFrom-Csv)[0].Error | Should -BeLike '*invalid or unexpected SPSiteUrl*'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 0 -Exactly -ParameterFilter { $Method -eq 'Get' }
    }

    It 'continues across short pages containing only duplicates or site-only results' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $pageRows = @(if ($start -eq 0) { New-TestSearchRow }
                elseif ($start -eq 500) { New-TestSearchRow }
                elseif ($start -eq 1000) { New-TestSearchRow -ListId ([guid]::Empty.ToString()) }
                elseif ($start -eq 1500) { New-TestSearchRow -Number 2 })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $preview.ResultCount | Should -Be 2
        @($preview.Csv | ConvertFrom-Csv).DocId | Should -Be @('1','2')
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 5 -Exactly
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times 1 -Exactly -ParameterFilter {
            $Message -like '*site-only*empty ListId*'
        }
    }

    It 'excludes site-only and OneDrive rows with warnings in both modes' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchRow -ListId ([guid]::Empty.ToString())
                @{ SPSiteUrl = 'https://contoso-my.sharepoint.com/personal/test'; ListId = 'bad' }
                New-TestSearchRow -Number 2
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $targets = @(Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com')
        $preview.ResultCount | Should -Be 1
        $targets.ListId | Should -Be @($preview.Csv | ConvertFrom-Csv).ListId
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter { $Message -like '*site-only*' }
        Should -Invoke Write-Warning -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter { $Message -like '*OneDrive*' }
    }

    It 'returns header-only CSV and no work when no rows match' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search { New-TestSearchResponse }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $preview.ResultCount | Should -Be 0
        $preview.Csv | Should -Be ("`"Title`",`"Path`",`"SPSiteUrl`",`"SPWebUrl`",`"ListId`",`"DocId`",`"Outcome`",`"Error`"`r`n")
        @(Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com').Count | Should -Be 0
    }

    It 'escapes CSV and neutralizes formulas in the first representative result' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                $row = New-TestSearchRow
                $row.Title = '=HYPERLINK("test"),value'
                $row.Path = "line1`r`nline2"
                $row
                New-TestSearchRow
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $rows.Count | Should -Be 1
        $rows[0].Title | Should -Be "'=HYPERLINK(`"test`"),value"
        $rows[0].Path | Should -Be "line1`r`nline2"
    }

    It 'returns an incomplete CSV when a later page fails while discovery emits no work' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchResponse -Rows @((New-TestSearchRow))
            } else { throw 'Search unavailable' }
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 1
        $preview.ErrorCount | Should -Be 1
        $rows[1].Outcome | Should -Be 'Incomplete'
        $rows[1].Error | Should -BeLike '*starting at row 500*Search unavailable*'
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' |
            ForEach-Object { $emitted.Add($_) } } | Should -Throw '*Search unavailable*'
        $emitted.Count | Should -Be 0
    }

    It 'marks preview incomplete and prevents work beyond StartRow 50000' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search { New-TestSearchResponse -Rows @((New-TestSearchRow)) }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $rows[-1].Outcome | Should -Be 'Incomplete'
        $rows[-1].Error | Should -BeLike '*paging limit of 50000*'
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' |
            ForEach-Object { $emitted.Add($_) } } | Should -Throw '*paging limit of 50000*'
        $emitted.Count | Should -Be 0
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 2 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 50000
        }
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 0 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -gt 50000
        }
    }

    It 'reports malformed REST responses in preview and rejects them in discovery' -ForEach @(
        @{ Response = '{}' }
        @{ Response = '{"PrimaryQueryResult":{"RelevantResults":{"Table":{}}}}' }
        @{ Response = '{"PrimaryQueryResult":{"RelevantResults":{"Table":{"Rows":null}}}}' }
        @{ Response = '{"PrimaryQueryResult":{"RelevantResults":{"Table":{"Rows":[{"Cells":[{"Value":"missing key"}]}]}}}}' }
    ) {
        $script:badResponse = $Response
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) { $badResponse }
            else { New-TestSearchResponse }
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $preview.ErrorCount | Should -Be 1
        @($preview.Csv | ConvertFrom-Csv)[0].Error | Should -BeLike '*Search REST*'
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' } | Should -Throw '*Search REST*'
    }

    It 'reports malformed list identities in preview and fails discovery' -ForEach @(
        @{ ListId = ''; Web = 'https://contoso.sharepoint.com/sites/a' }
        @{ ListId = 'bad'; Web = 'https://contoso.sharepoint.com/sites/a' }
        @{ ListId = '00000000-0000-0000-0000-000000000001'; Web = 'https://evil.example/sites/a' }
        @{ ListId = '00000000-0000-0000-0000-000000000001'; Web = 'https://contoso.sharepoint.com/sites/ab' }
    ) {
        $script:invalidList = $ListId
        $script:invalidWeb = $Web
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchRow
                New-TestSearchRow -ListId $invalidList -WebUrl $invalidWeb
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com'
        $preview.ErrorCount | Should -Be 1
        @($preview.Csv | ConvertFrom-Csv)[1].Error | Should -BeLike '*no work was registered*'
        { Get-ReindexSearchTargets -Query '*' -Connection connection -TenantHost 'contoso.sharepoint.com' } | Should -Throw '*no work was registered*'
    }
}

Describe 'Search criteria and connection validation' {
    It 'retains tenant site discovery only when search criteria are absent' {
        Get-ReindexSearchCriteria -Body @{} | Should -BeNullOrEmpty
    }

    It 'accepts a query without collapse for ordinary runs' {
        $criteria = Get-ReindexSearchCriteria -Body @{ SearchQuery = 'RefinableString02:*' }
        $criteria.SearchQuery | Should -Be 'RefinableString02:*'
        $criteria.CollapseSpecification | Should -Be ''
    }

    It 'retains legacy criteria for compatibility without changing the saved query' {
        $criteria = Get-ReindexSearchCriteria -Body @{ SearchQuery = 'RefinableString02:*'; CollapseSpecification = 'ListId:1' }
        $criteria.SearchQuery | Should -Be 'RefinableString02:*'
        $criteria.CollapseSpecification | Should -Be 'ListId:1'
    }

    It 'rejects invalid search inputs' -ForEach @(
        @{ Body = @{ CollapseSpecification = 'ListId:1' } }
        @{ Body = @{ SearchQuery = '' } }
        @{ Body = @{ SearchQuery = 1 } }
        @{ Body = @{ SearchQuery = '*'; CollapseSpecification = $null } }
    ) {
        { Get-ReindexSearchCriteria -Body $Body } | Should -Throw '*nonempty string*'
    }

    It 'rejects oversized criteria' {
        { Get-ReindexSearchCriteria -Body @{ SearchQuery = 'x' * 8193 } } | Should -Throw '*limited*'
        { Get-ReindexSearchCriteria -Body @{ SearchQuery = '*'; CollapseSpecification = 'x' * 1025 } } | Should -Throw '*limited*'
    }

    It 'maps documents to owning subweb/list identity, not document Path' {
        $row = New-TestSearchRow -WebUrl 'https://contoso.sharepoint.com/sites/a/sub/' `
            -ListId '{11111111-1111-1111-1111-111111111111}'
        $target = ConvertTo-ReindexListTarget -Result $row -TenantHost 'contoso.sharepoint.com'
        $target.WebUrl | Should -Be 'https://contoso.sharepoint.com/sites/a/sub'
        $target.ListId | Should -Be '11111111-1111-1111-1111-111111111111'
    }

    It 'rejects malformed tenant hosts' -ForEach @(
        @{ TenantHost = 'contoso.sharepoint.com/sites/a' }
        @{ TenantHost = 'contoso.sharepoint.com@evil.example' }
        @{ TenantHost = 'contoso.sharepoint.com:443' }
    ) {
        { Get-ReindexSearchSiteUrl -TenantHost $TenantHost } | Should -Throw '*valid tenant hostname*'
    }
}

AfterAll {
    Remove-Item Function:\Invoke-PnPSPRestMethod -ErrorAction SilentlyContinue
}
