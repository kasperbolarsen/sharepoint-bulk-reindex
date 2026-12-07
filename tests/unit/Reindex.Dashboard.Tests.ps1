BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Report.psm1" -Force
    function global:Connect-PnPOnline { [CmdletBinding()] param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection) }
    function global:Get-PnPFolder { [CmdletBinding()] param($Url, $Connection) }
    function global:Resolve-PnPFolder { [CmdletBinding()] param($SiteRelativePath, $Connection) }
    function global:Add-PnPFile { [CmdletBinding()] param($Folder, $FileName, $Content, $Connection) }
}

AfterAll {
    Remove-Item Function:\Connect-PnPOnline, Function:\Get-PnPFolder, Function:\Resolve-PnPFolder, Function:\Add-PnPFile
}

Describe 'Dashboard summary publication' {
    BeforeEach {
        $script:oldTenant = $env:REINDEX_TENANT_HOST
        $script:oldIdentity = $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID
        $env:REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
        $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test'
        $script:run = @{
            RowKey = '7bcc9b60-f783-4046-bb52-d5b3e258f2cc'
            Status = 'Running'; ReportVersion = 'v3'; TestMode = $false
            ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/reports/Shared%20Documents'
            ReportSiteUrl = 'https://contoso.sharepoint.com/sites/reports'
        }
        Mock Get-ReindexTableEntities -ModuleName Reindex.Report {
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/a'; Status = 'RequestAccepted' }
        }
        Mock Set-ReindexRun -ModuleName Reindex.Report {}
        Mock Connect-PnPOnline -ModuleName Reindex.Report { 'connection' }
        Mock Get-PnPFolder -ModuleName Reindex.Report { 'folder' }
        Mock Resolve-PnPFolder -ModuleName Reindex.Report { 'folder' }
        Mock Add-PnPFile -ModuleName Reindex.Report {}
    }

    AfterEach {
        $env:REINDEX_TENANT_HOST = $oldTenant
        $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID = $oldIdentity
    }

    It 'uploads a summary beside the detailed reports before marking the version published' {
        Publish-ReindexReport -Client @{} -Run $run
        Should -Invoke Add-PnPFile -ModuleName Reindex.Report -Times 3 -Exactly
        Should -Invoke Add-PnPFile -ModuleName Reindex.Report -Times 1 -Exactly -ParameterFilter {
            $FileName -eq 'summary.json' -and
            $Folder -eq 'Shared Documents/ReindexReports/7bcc9b60-f783-4046-bb52-d5b3e258f2cc' -and
            ($Content | ConvertFrom-Json).counts.RequestAccepted -eq 1
        }
        Should -Invoke Set-ReindexRun -ModuleName Reindex.Report -Times 1 -Exactly -ParameterFilter {
            $Values.ReportPublishedVersion -eq 'v3'
        }
    }

    It 'surfaces summary upload failures and leaves the version unpublished for retry' {
        Mock Add-PnPFile -ModuleName Reindex.Report { throw 'Upload denied' } -ParameterFilter { $FileName -eq 'summary.json' }
        { Publish-ReindexReport -Client @{} -Run $run } | Should -Throw '*Upload denied*'
        Should -Invoke Set-ReindexRun -ModuleName Reindex.Report -Times 0
    }
}
