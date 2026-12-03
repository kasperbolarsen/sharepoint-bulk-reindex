BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Search.psm1" -Force
    function global:Submit-PnPSearchQuery {
        [CmdletBinding()]
        param($Query, $CollapseSpecification, $MaxResults, $StartRow, $SortList, $SelectProperties,
            $TrimDuplicates, $EnableQueryRules, [switch]$RelevantResults, $Connection)
    }
    function global:Invoke-PnPSPRestMethod {
        [CmdletBinding()]
        param($Url, $Method, $Content, $ContentType, $Accept, [switch]$Raw, $Connection)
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

Describe 'Search-only CSV preview' {
    BeforeEach {
        Mock Submit-PnPSearchQuery -ModuleName Reindex.Search { throw 'Preview must use REST, not CSOM.' }
    }

    It 'uses 50-row collapsed pages and preserves short-page rows without deduplicating list IDs' {
        $script:previewList = [guid]::NewGuid().ToString()
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $searchRequest = ($Content | ConvertFrom-Json -AsHashtable).request
            $pageRows = @(if ($searchRequest.StartRow -eq 0) {
                @{ Title = 'First'; ListId = $previewList; SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; DocId = 10 }
            } elseif ($searchRequest.StartRow -eq 50) {
                @{ Title = 'Second'; ListId = $previewList; SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; DocId = 20 }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query 'RefinableString08:*' -CollapseSpecification 'ListId:1' -Connection 'connection'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 2
        $rows.Title | Should -Be @('First', 'Second')
        $rows.ListId | Should -Be @($previewList, $previewList)
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 3 -Exactly -ParameterFilter {
            $requestBody = ($Content | ConvertFrom-Json -AsHashtable).request
            $Url -eq '/_api/search/postquery' -and $Method -eq 'Post' -and
            $ContentType -eq 'application/json;odata=verbose' -and $Accept -eq 'application/json;odata=nometadata' -and
            $Raw -and $Connection -eq 'connection' -and
            $requestBody.Querytext -eq '' -and $requestBody.QueryTemplate -eq '{searchTerms} RefinableString08:*' -and
            $requestBody.CollapseSpecification -eq 'ListId:1' -and $requestBody.ClientType -eq 'PnPModernSearch' -and
            $requestBody.SourceId -eq '8413cd39-2156-4e00-b54d-11efd9abdb89' -and
            $requestBody.RowLimit -eq 50 -and $requestBody.TrimDuplicates -eq $false -and
            $requestBody.EnableQueryRules -eq $false -and
            $requestBody.Properties.results.Count -eq 3 -and
            $requestBody.Properties.results[2].Value.StrVal -eq 'PnPSearchWebPart' -and
            $requestBody.SelectProperties.results -contains 'ListId'
        }
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 1 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 100
        }
    }

    It 'exports collapsed results beyond the first 50-row page without skipping the next page' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $range = if ($start -eq 0) { 1..50 }
                elseif ($start -eq 50) { @(51) } else { @() }
            $pageRows = @(foreach ($i in $range) {
                @{ Title = "Result $i"; DocId = $i; ListId = "00000000-0000-0000-0000-$($i.ToString('000000000000'))" }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -CollapseSpecification 'ListId:1' -Connection 'connection'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $preview.ResultCount | Should -Be 51
        $rows.Count | Should -Be 51
        $rows[50].DocId | Should -Be '51'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 3 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.RowLimit -eq 50
        }
    }

    It 'keeps all 501 rows and leaves search URLs and list IDs unchanged' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $range = if ($start -eq 0) { 1..500 }
                elseif ($start -eq 500) { @(501) } else { @() }
            $pageRows = @(foreach ($i in $range) {
                @{
                    Title = "Result $i"; Path = "https://contoso-my.sharepoint.com/personal/test/document$i.docx"
                    SPSiteUrl = 'https://contoso-my.sharepoint.com/personal/test'
                    SPWebUrl = 'https://contoso-my.sharepoint.com/personal/test'
                    ListId = '{11111111-1111-1111-1111-111111111111}'; DocId = $i
                }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $rows.Count | Should -Be 501
        $rows[500].Path | Should -Be 'https://contoso-my.sharepoint.com/personal/test/document501.docx'
        $rows[0].ListId | Should -Be '{11111111-1111-1111-1111-111111111111}'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 3 -Exactly -ParameterFilter {
            $requestBody = ($Content | ConvertFrom-Json -AsHashtable).request
            $requestBody.QueryTemplate -eq '{searchTerms} *' -and $requestBody.RowLimit -eq 500 -and
            -not $requestBody.Contains('CollapseSpecification')
        }
    }

    It 'returns a valid empty CSV when the query finds no rows' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search { New-TestSearchResponse }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection'
        $preview.ResultCount | Should -Be 0
        $preview.Csv | Should -BeLike '"Title","Path","SPSiteUrl","SPWebUrl","ListId","DocId"*'
        @($preview.Csv | ConvertFrom-Csv).Count | Should -Be 0
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 1 -Exactly
    }

    It 'escapes CSV values and neutralizes spreadsheet formulas without dropping search rows' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                @{ Title = '=HYPERLINK("test"),value'; Path = "line1`r`nline2"; DocId = 1 }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection'
        $rows = @($preview.Csv | ConvertFrom-Csv)
        $rows.Count | Should -Be 1
        $rows[0].Title | Should -Be "'=HYPERLINK(`"test`"),value"
        $rows[0].Path | Should -Be "line1`r`nline2"
    }

    It 'fails instead of emitting a partial CSV when a later page fails' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchResponse -Rows @(@{ Title = 'First'; DocId = 1 })
            }
            else { throw 'Search unavailable' }
        }
        { Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection' } | Should -Throw '*Search unavailable*'
    }

    It 'fails explicitly rather than returning an incomplete CSV past the server paging limit' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            New-TestSearchResponse -Rows @(@{ Title = 'Result'; DocId = 1 })
        }
        { Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection' } | Should -Throw '*paging limit of 50000*'
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 0 -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -gt 50000
        }
    }

    It 'rejects malformed REST responses instead of reporting an empty successful preview' -ForEach @(
        @{ RestResponse = '{}' }
        @{ RestResponse = '{"PrimaryQueryResult":{"RelevantResults":{"Table":{}}}}' }
        @{ RestResponse = '{"PrimaryQueryResult":{"RelevantResults":{"Table":{"Rows":null}}}}' }
    ) {
        $script:invalidRestResponse = $RestResponse
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search { $invalidRestResponse }
        { Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection' } | Should -Throw '*REST response*'
    }

    It 'rejects malformed result cells instead of silently dropping their data' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            '{"PrimaryQueryResult":{"RelevantResults":{"Table":{"Rows":[{"Cells":[{"Value":"missing key"}]}]}}}}'
        }
        { Get-ReindexSearchPreviewCsv -Query '*' -Connection 'connection' } | Should -Throw '*invalid cell*'
    }

    It 'allows an omitted collapse specification for preview without weakening live-run validation' {
        $criteria = Get-ReindexSearchCriteria -Body @{ SearchQuery = 'RefinableString08:*' } -OptionalCollapse
        $criteria.SearchQuery | Should -Be 'RefinableString08:*'
        $criteria.CollapseSpecification | Should -BeNullOrEmpty
        { Get-ReindexSearchCriteria -Body @{ SearchQuery = 'RefinableString08:*' } } | Should -Throw '*both*'
    }
}

AfterAll {
    Remove-Item Function:\Submit-PnPSearchQuery -ErrorAction SilentlyContinue
    Remove-Item Function:\Invoke-PnPSPRestMethod -ErrorAction SilentlyContinue
}

Describe 'Search-based list selection' {
    BeforeEach {
        Mock Submit-PnPSearchQuery -ModuleName Reindex.Search { throw 'Discovery must use the shared REST pager, not CSOM.' }
    }

    It 'preserves optional site discovery when both search properties are omitted' {
        Get-ReindexSearchCriteria -Body @{ ReportDestinationUrl = 'https://contoso.sharepoint.com/reports' } |
            Should -BeNullOrEmpty
    }

    It 'rejects incomplete or invalid search criteria' -ForEach @(
        @{ Body = @{ SearchQuery = 'RefinableString08:*' } }
        @{ Body = @{ CollapseSpecification = 'ListId:1' } }
        @{ Body = @{ SearchQuery = ''; CollapseSpecification = 'ListId:1' } }
        @{ Body = @{ SearchQuery = 'RefinableString08:*'; CollapseSpecification = $null } }
        @{ Body = @{ SearchQuery = 1; CollapseSpecification = 'ListId:1' } }
    ) {
        { Get-ReindexSearchCriteria -Body $Body } | Should -Throw '*both*'
    }

    It 'retains the supplied query and collapse without rewriting them' {
        $criteria = Get-ReindexSearchCriteria -Body @{
            SearchQuery = 'RefinableString08:*'
            CollapseSpecification = 'ListId:1'
        }
        $criteria.SearchQuery | Should -Be 'RefinableString08:*'
        $criteria.CollapseSpecification | Should -Be 'ListId:1'
    }

    It 'rejects search criteria exceeding the input limits' {
        { Get-ReindexSearchCriteria -Body @{ SearchQuery = 'x' * 8193; CollapseSpecification = 'ListId:1' } } |
            Should -Throw '*limited*'
        { Get-ReindexSearchCriteria -Body @{ SearchQuery = '*'; CollapseSpecification = 'x' * 1025 } } |
            Should -Throw '*limited*'
    }

    It 'maps a matching document to its owning subweb and list, not its Path' {
        $id = [guid]::NewGuid()
        $target = ConvertTo-ReindexListTarget -Result ([pscustomobject]@{
            SPSiteUrl = 'https://contoso.sharepoint.com/sites/a/'
            SPWebUrl = 'https://contoso.sharepoint.com/sites/a/sub/'
            ListId = "{$id}"
            Path = 'https://contoso.sharepoint.com/sites/a/sub/Documents/file.docx'
        }) -TenantHost 'contoso.sharepoint.com'
        $target.SiteUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
        $target.WebUrl | Should -Be 'https://contoso.sharepoint.com/sites/a/sub'
        $target.ListId | Should -Be $id.ToString()
    }

    It 'rejects malformed identities and cross-site or foreign web URLs' -ForEach @(
        @{ ListId = ''; SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/a' }
        @{ ListId = '00000000-0000-0000-0000-000000000000'; SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/a' }
        @{ ListId = '11111111-1111-1111-1111-111111111111'; SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://evil.example/sites/a' }
        @{ ListId = '11111111-1111-1111-1111-111111111111'; SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/ab' }
        @{ ListId = '11111111-1111-1111-1111-111111111111'; SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = '' }
    ) {
        { ConvertTo-ReindexListTarget -Result @{ SPSiteUrl = $SiteUrl; SPWebUrl = $WebUrl; ListId = $ListId } `
            -TenantHost 'contoso.sharepoint.com' } | Should -Throw
    }

    It 'continues after short collapsed pages and deduplicates lists across pages' {
        $script:listA = [guid]::NewGuid().ToString()
        $script:listB = [guid]::NewGuid().ToString()
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $pageRows = @(if ($start -eq 0) {
                @{ SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; SPWebUrl = 'https://contoso.sharepoint.com/sites/a'; ListId = $listA; DocId = 10 }
            } elseif ($start -eq 50) {
                @{ SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; SPWebUrl = 'https://contoso.sharepoint.com/sites/a'; ListId = $listA; DocId = 20 }
                @{ SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'; SPWebUrl = 'https://contoso.sharepoint.com/sites/a/sub'; ListId = $listB; DocId = 30 }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $targets = @(Get-ReindexSearchTargets -Query 'RefinableString08:*' -CollapseSpecification 'ListId:1' `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com')
        $targets.Count | Should -Be 2
        $targets.ListId | Should -Be @($listA, $listB)
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 3 -Exactly -ParameterFilter {
            $requestBody = ($Content | ConvertFrom-Json -AsHashtable).request
            $requestBody.CollapseSpecification -eq 'ListId:1' -and $requestBody.RowLimit -eq 50 -and
            $requestBody.QueryTemplate -eq '{searchTerms} RefinableString08:*' -and
            -not $requestBody.TrimDuplicates -and -not $requestBody.EnableQueryRules
        }
    }

    It 'retrieves more than 500 distinct list targets' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $range = if ($start -lt 500) { ($start + 1)..($start + 50) }
                elseif ($start -eq 500) { @(501) } else { @() }
            $pageRows = @(foreach ($i in $range) {
                @{
                    SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'
                    SPWebUrl = 'https://contoso.sharepoint.com/sites/a'
                    ListId = "00000000-0000-0000-0000-$($i.ToString('000000000000'))"
                    DocId = $i
                }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $targets = @(Get-ReindexSearchTargets -Query '*' -CollapseSpecification 'ListId:1' `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com')
        $targets.Count | Should -Be 501
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 12 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.RowLimit -eq 50
        }
    }

    It 'excludes OneDrive results and still requests the next page' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $pageRows = @(if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                @{ SPSiteUrl = 'https://contoso-my.sharepoint.com/personal/test'; DocId = 10 }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $targets = @(Get-ReindexSearchTargets -Query '*' -CollapseSpecification 'ListId:1' `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com')
        $targets.Count | Should -Be 0
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 2 -Exactly
    }

    It 'fails before emitting targets if a later search page fails' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            if (($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 0) {
                New-TestSearchResponse -Rows @(@{
                    SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'
                    SPWebUrl = 'https://contoso.sharepoint.com/sites/a'
                    ListId = '11111111-1111-1111-1111-111111111111'
                })
            } else { throw 'Search unavailable' }
        }
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-ReindexSearchTargets -Query '*' -CollapseSpecification 'ListId:1' `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com' | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*Search unavailable*'
        $emitted.Count | Should -Be 0
    }

    It 'uses identical preview and discovery requests and selects the same 51 libraries across pages' -ForEach @(
        @{ Collapse = 'ListId:1' }
        @{ Collapse = 'Title:1,ListId:1' }
    ) {
        $script:searchRequests = [Collections.Generic.List[string]]::new()
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            $searchRequests.Add($Content)
            $start = ($Content | ConvertFrom-Json -AsHashtable).request.StartRow
            $range = if ($start -eq 0) { 1..50 } elseif ($start -eq 50) { @(51) } else { @() }
            $pageRows = @(foreach ($i in $range) {
                @{
                    Title = "Library $i"; DocId = '10'
                    SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'
                    SPWebUrl = 'https://contoso.sharepoint.com/sites/a'
                    ListId = "00000000-0000-0000-0000-$($i.ToString('000000000000'))"
                }
            })
            New-TestSearchResponse -Rows $pageRows
        }
        $preview = Get-ReindexSearchPreviewCsv -Query 'RefinableString08:*' -CollapseSpecification $Collapse -Connection 'connection'
        $targets = @(Get-ReindexSearchTargets -Query 'RefinableString08:*' -CollapseSpecification $Collapse `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com')
        $targets.Count | Should -Be 51
        $targets.ListId | Should -Be @($preview.Csv | ConvertFrom-Csv).ListId
        $searchRequests.Count | Should -Be 6
        for ($i = 0; $i -lt 3; $i++) {
            $searchRequests[$i] | Should -Be $searchRequests[$i + 3]
            $requestBody = $searchRequests[$i] | ConvertFrom-Json -AsHashtable
            $requestBody.request.StartRow | Should -Be ($i * 50)
            $requestBody.request.RowLimit | Should -Be 50
            $requestBody.request.CollapseSpecification | Should -Be $Collapse
            $requestBody.request.QueryTemplate | Should -Be '{searchTerms} RefinableString08:*'
        }
    }

    It 'fails at the collapsed paging limit before emitting any targets' {
        Mock Invoke-PnPSPRestMethod -ModuleName Reindex.Search {
            New-TestSearchResponse -Rows @(@{
                SPSiteUrl = 'https://contoso.sharepoint.com/sites/a'
                SPWebUrl = 'https://contoso.sharepoint.com/sites/a'
                ListId = '11111111-1111-1111-1111-111111111111'
            })
        }
        $emitted = [Collections.Generic.List[object]]::new()
        { Get-ReindexSearchTargets -Query '*' -CollapseSpecification 'ListId:1' `
            -Connection 'connection' -TenantHost 'contoso.sharepoint.com' | ForEach-Object { $emitted.Add($_) } } |
            Should -Throw '*paging limit of 50000*'
        $emitted.Count | Should -Be 0
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 1 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -eq 50000
        }
        Should -Invoke Invoke-PnPSPRestMethod -ModuleName Reindex.Search -Times 0 -Exactly -ParameterFilter {
            ($Content | ConvertFrom-Json -AsHashtable).request.StartRow -gt 50000
        }
    }
}

Describe 'Search connection context' {
    It 'rejects malformed tenant hosts before connecting' -ForEach @(
        @{ TenantHost = 'contoso.sharepoint.com/sites/a' }
        @{ TenantHost = 'contoso.sharepoint.com@evil.example' }
        @{ TenantHost = 'contoso.sharepoint.com:443' }
    ) {
        { Get-ReindexSearchSiteUrl -TenantHost $TenantHost } | Should -Throw '*valid tenant hostname*'
    }
}
