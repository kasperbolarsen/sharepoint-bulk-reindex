BeforeAll {
    foreach ($name in @('Core', 'Queue', 'Store', 'Report', 'Search')) {
        Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.$name.psm1" -Force
    }
    Import-Module "$PSScriptRoot\..\..\src\operator-functions\Shared\Reindex.OperatorAuth.psm1" -Force
    function Connect-PnPOnline {
        [CmdletBinding()]
        param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection)
    }
    function Push-OutputBinding { [CmdletBinding()] param($Name, $Value) }

    $script:stage = Join-Path $TestDrive 'operator'
    New-Item -ItemType Directory -Path "$stage\StartOperatorReindexRun", "$stage\StartReindexRun" -Force | Out-Null
    Copy-Item "$PSScriptRoot\..\..\src\operator-functions\StartOperatorReindexRun\run.ps1" "$stage\StartOperatorReindexRun\run.ps1"
    Copy-Item "$PSScriptRoot\..\..\src\functions\StartReindexRun\run.ps1" "$stage\StartReindexRun\run.ps1"
}

Describe 'Authorized operator flow' {
    BeforeEach {
        $script:previous = @{}
        $settings = @{
            REINDEX_TEST_MODE = 'true'
            REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test'
            REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
            REINDEX_TENANT_ADMIN_URL = 'https://contoso-admin.sharepoint.com'
            REINDEX_SITE_INCLUDE_PATTERN = '/sites/'
        }
        foreach ($name in $settings.Keys) {
            $script:previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name])
        }
        $script:responses = [Collections.Generic.List[object]]::new()
        Mock Import-Module {}
        Mock Push-OutputBinding { $responses.Add($Value) }
        Mock Get-ReindexOperatorPrincipal { @{ ObjectId = '11111111-1111-1111-1111-111111111111'; IsOperator = $true } }
        Mock Connect-PnPOnline { 'connection' }
        Mock Get-ReindexSearchPreviewCsv { @{ Csv = '"Title","ListId"'; ResultCount = 1; ErrorCount = 0 } }
        Mock Get-ReindexReportSite { 'https://contoso.sharepoint.com/sites/portal' }
        Mock New-ReindexQueueClient { @{ Endpoint = 'https://example.test'; AccessToken = 'test' } }
        Mock Set-ReindexRun {}
        Mock Publish-ReindexReport {}
        Mock Send-ReindexQueueMessage {}
    }

    AfterEach {
        foreach ($name in $script:previous.Keys) {
            [Environment]::SetEnvironmentVariable($name, $script:previous[$name])
        }
    }

    It 'uses the existing preview path without creating a run' {
        $request = @{ Headers = @{}; Body = @{ SearchQuery = 'RefinableString02:*'; PreviewMode = $true } }
        & "$script:stage\StartOperatorReindexRun\run.ps1" $request
        $script:responses[0].StatusCode | Should -Be 200
        $script:responses[0].ContentType | Should -Be 'text/csv; charset=utf-8'
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'submits an authorized list run through the existing start path' {
        $request = @{ Headers = @{}; Body = @{
            SearchQuery = 'RefinableString02:*'
            ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents'
        } }
        & "$script:stage\StartOperatorReindexRun\run.ps1" $request
        $script:responses[0].StatusCode | Should -Be 202
        ($script:responses[0].Body | ConvertFrom-Json).TargetType | Should -Be 'List'
        Should -Invoke Send-ReindexQueueMessage -Times 1 -Exactly
    }
}
