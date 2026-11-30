BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Report.psm1" -Force
    function global:Connect-PnPOnline { param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection) }
    function global:Get-PnPFolder { param($Url, $Connection) }
    function global:Resolve-PnPFolder { param($SiteRelativePath, $Connection) }
    function global:Add-PnPFile { param($Folder, $FileName, $Content, $Connection) }
}

AfterAll {
    Remove-Item Function:\Connect-PnPOnline, Function:\Get-PnPFolder, Function:\Resolve-PnPFolder, Function:\Add-PnPFile -ErrorAction SilentlyContinue
}

Describe 'Run reports' {
    BeforeEach {
        $script:runId = [guid]::NewGuid().ToString()
        $script:run = @{
            RowKey = $runId
            ProducerStatus = 'Queued'
            SelectedSites = 3
            ReportVersion = 'v2'
            ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents'
            ReportSiteUrl = 'https://contoso.sharepoint.com/sites/portal'
            CsvReportUrl = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents/ReindexReports/x/report.csv'
        }
        $script:sites = @(
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/c'; Status = 'RequestAccepted' }
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/a'; Status = 'Skipped'; Reason = 'ReadOnly' }
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/b'; Status = 'Pending' }
        )
    }

    It 'reports a run as completed only when every selected site has an outcome' -ForEach @(
        @{ Last = 'Pending'; Expected = 'Running' }
        @{ Last = 'Preview'; Expected = 'Completed' }
        @{ Last = 'Failed'; Expected = 'CompletedWithFailures' }
    ) {
        $sites[2].Status = $Last
        $snapshot = Get-ReindexReportSnapshot -Run $run -Sites $sites
        $snapshot.Status | Should -Be $Expected
        $snapshot.Sites[0].SiteUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
    }

    It 'never reports completion while site records are missing' {
        $sites[2].Status = 'RequestAccepted'
        $run.SelectedSites = 4
        $snapshot = Get-ReindexReportSnapshot -Run $run -Sites $sites
        $snapshot.Status | Should -Be 'Running'
        $snapshot.MissingRecords | Should -Be 1
    }

    It 'rejects duplicate site records' {
        $sites[2].SiteUrl = 'https://contoso.sharepoint.com/sites/A'
        { Get-ReindexReportSnapshot -Run $run -Sites $sites } | Should -Throw '*duplicate*'
    }

    It 'neutralises spreadsheet formulas and HTML markup from site data' {
        $sites[1].Reason = '=HYPERLINK("http://evil")'
        $sites[2].ErrorMessage = '<script>alert(1)</script>'
        $content = New-ReindexReportContent -Run $run -Snapshot (Get-ReindexReportSnapshot -Run $run -Sites $sites)
        $content.Csv | Should -BeLike "*`"'=HYPERLINK(*"
        $content.Html | Should -Not -BeLike '*<script>*'
        $content.Html | Should -BeLike '*&lt;script&gt;*'
    }

    It 'selects the most specific writable site collection containing the destination' {
        $tenantSites = @(
            @{ Url = 'https://contoso.sharepoint.com/'; Template = 'SITEPAGEPUBLISHING#0'; LockState = 'Unlock'; ArchiveStatus = 'NotArchived' }
            @{ Url = 'https://contoso.sharepoint.com/sites/portal'; Template = 'STS#3'; LockState = 'Unlock'; ArchiveStatus = 'NotArchived' }
        )
        Get-ReindexReportSite -Destination $run.ReportDestinationUrl -Sites $tenantSites |
            Should -Be 'https://contoso.sharepoint.com/sites/portal'
        $tenantSites[1].LockState = 'ReadOnly'
        { Get-ReindexReportSite -Destination $run.ReportDestinationUrl -Sites $tenantSites } | Should -Throw '*not writable*'
    }

    It 'uploads both reports to the run folder and records the published version' {
        $env:REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
        $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test-identity'
        Mock Get-ReindexTableEntities -ModuleName Reindex.Report { $sites }
        Mock Set-ReindexRun -ModuleName Reindex.Report {}
        Mock Connect-PnPOnline -ModuleName Reindex.Report { 'connection' }
        Mock Get-PnPFolder -ModuleName Reindex.Report { 'folder' }
        Mock Resolve-PnPFolder -ModuleName Reindex.Report { 'folder' }
        Mock Add-PnPFile -ModuleName Reindex.Report {}
        Publish-ReindexReport -Client @{} -Run $run
        Should -Invoke Get-PnPFolder -ModuleName Reindex.Report -Times 1 -Exactly -ParameterFilter { $Url -eq '/sites/portal/Shared Documents' }
        Should -Invoke Add-PnPFile -ModuleName Reindex.Report -Times 2 -Exactly -ParameterFilter {
            $Folder -eq "Shared Documents/ReindexReports/$runId" -and $FileName -in @('report.csv', 'report.html')
        }
        Should -Invoke Set-ReindexRun -ModuleName Reindex.Report -Times 1 -Exactly -ParameterFilter {
            $Values.ReportPublishedVersion -eq 'v2' -and $Values.ReportStatus -eq 'Running'
        }
    }

    It 'refuses to publish when the stored report site is not an ancestor of the destination' {
        $env:REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
        $run.ReportSiteUrl = 'https://contoso.sharepoint.com/sites/other'
        Mock Connect-PnPOnline -ModuleName Reindex.Report {}
        { Publish-ReindexReport -Client @{} -Run $run } | Should -Throw '*not a valid ancestor*'
        Should -Invoke Connect-PnPOnline -ModuleName Reindex.Report -Times 0
    }
}
