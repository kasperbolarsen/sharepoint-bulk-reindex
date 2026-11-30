BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Store.psm1" -Force
}

Describe 'Table progress store' {
    BeforeEach {
        $script:client = @{ Endpoint = 'https://test.queue.core.windows.net'; AccessToken = 'test' }
    }

    It 'follows continuation headers until every page is read' {
        $script:pages = [Collections.Generic.List[string]]::new()
        Mock Invoke-WebRequest -ModuleName Reindex.Store {
            $pages.Add(([uri]$Uri).OriginalString)
            if ($pages.Count -eq 1) {
                @{ Content = '{"value":[{"RowKey":"a"}]}'
                    Headers = @{ 'x-ms-continuation-NextPartitionKey' = @('p 1'); 'x-ms-continuation-NextRowKey' = @('r1') } }
            } else {
                @{ Content = '{"value":[{"RowKey":"b"}]}'; Headers = @{} }
            }
        }
        $result = @(Get-ReindexTableEntities -Client $client -Table ReindexSites -Filter "PartitionKey eq 'x'")
        $result.RowKey | Should -Be @('a', 'b')
        $pages[0] | Should -Be "https://test.table.core.windows.net/ReindexSites()?`$filter=PartitionKey%20eq%20%27x%27"
        $pages[1] | Should -BeLike '*&NextPartitionKey=p%201&NextRowKey=r1'
    }

    It 'treats only a missing entity as absent, not a missing table' {
        Mock Invoke-WebRequest -ModuleName Reindex.Store { @{ StatusCode = 404; Content = '{"odata.error":{"code":"ResourceNotFound"}}' } }
        Get-ReindexTableEntity -Client $client -Table ReindexRuns -PartitionKey System -RowKey Worker | Should -BeNullOrEmpty
        Mock Invoke-WebRequest -ModuleName Reindex.Store { @{ StatusCode = 404; Content = '{"odata.error":{"code":"TableNotFound"}}' } }
        { Get-ReindexTableEntity -Client $client -Table ReindexRuns -PartitionKey System -RowKey Worker } | Should -Throw '*lookup failed*'
    }

    It 'bumps the run report version after a site update unless bulk registration skips it' {
        $runId = [guid]::NewGuid()
        Mock Invoke-RestMethod -ModuleName Reindex.Store {}
        Set-ReindexSiteProgress -Client $client -RunId $runId -SiteUrl 'https://contoso.sharepoint.com/sites/a' -Status Skipped -Reason ReadOnly
        Should -Invoke Invoke-RestMethod -ModuleName Reindex.Store -Times 1 -Exactly -ParameterFilter {
            $Uri -like '*/ReindexRuns(*' -and ($Body | ConvertFrom-Json).ReportVersion
        }
        Set-ReindexSiteProgress -Client $client -RunId $runId -SiteUrl 'https://contoso.sharepoint.com/sites/b' -Status Pending -Template 'STS#3' -SkipReportVersion
        Should -Invoke Invoke-RestMethod -ModuleName Reindex.Store -Times 1 -Exactly -ParameterFilter { $Uri -like '*/ReindexRuns(*' }
    }

    It 'preserves the recorded reason and error unless new values are supplied' {
        Mock Invoke-RestMethod -ModuleName Reindex.Store {}
        Set-ReindexSiteProgress -Client $client -RunId ([guid]::NewGuid()) -SiteUrl 'https://contoso.sharepoint.com/sites/a' -Status Processing -SkipReportVersion
        Should -Invoke Invoke-RestMethod -ModuleName Reindex.Store -Times 1 -Exactly -ParameterFilter {
            $Method -eq 'Merge' -and -not ($Body | ConvertFrom-Json -AsHashtable).ContainsKey('Reason') -and
            -not ($Body | ConvertFrom-Json -AsHashtable).ContainsKey('ErrorMessage')
        }
    }
}
