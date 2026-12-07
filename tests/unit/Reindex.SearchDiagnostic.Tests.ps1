BeforeAll {
    $script:diagnosticScript = "$PSScriptRoot\..\..\src\functions\InspectSearchCollapse\run.ps1"
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Search.psm1" -Force
    function Connect-PnPOnline {
        [CmdletBinding()]
        param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection)
    }
    function Push-OutputBinding { [CmdletBinding()] param($Name, $Value) }
}

Describe 'Search collapse diagnostic endpoint' {
    BeforeEach {
        $script:previous = @{}
        $settings = @{
            REINDEX_SEARCH_DIAGNOSTIC_ENABLED = 'true'
            REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test'
            REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
        }
        foreach ($name in $settings.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name])
        }
        $script:responses = [Collections.Generic.List[object]]::new()
        Mock Import-Module {}
        Mock Push-OutputBinding { $responses.Add($Value) }
        Mock Connect-PnPOnline { 'connection' }
        Mock Get-ReindexSearchCollapseDiagnostic {
            @{ SearchQuery = $Query; CollapseSpecification = 'ListId:1'; Pages = @(@{ RawResponse = '{"Rows":[]}' }) }
        }
    }
    AfterEach {
        foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
    }

    It 'fails closed when the explicit diagnostic flag is not enabled' {
        $env:REINDEX_SEARCH_DIAGNOSTIC_ENABLED = 'false'
        & $diagnosticScript @{ Body = @{ SearchQuery = '*' } }
        $responses[0].StatusCode | Should -Be 403
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'returns raw diagnostic responses without starting a run' {
        & $diagnosticScript @{ Body = @{ SearchQuery = 'RefinableString00:*' } }
        $responses[0].StatusCode | Should -Be 200
        $responses[0].Headers['Cache-Control'] | Should -Be 'no-store'
        $result = $responses[0].Body | ConvertFrom-Json -AsHashtable
        $result.Pages[0].RawResponse | Should -Be '{"Rows":[]}'
        Should -Invoke Get-ReindexSearchCollapseDiagnostic -Times 1 -Exactly -ParameterFilter {
            $Query -eq 'RefinableString00:*' -and $Connection -eq 'connection'
        }
    }

    It 'rejects invalid input without connecting to SharePoint' -ForEach @(
        @{ Body = '{}' }
        @{ Body = '{bad json' }
        @{ Body = @{ SearchQuery = '*' ; CollapseSpecification = 'Other:1' } }
    ) {
        & $diagnosticScript @{ Body = $Body }
        $responses[0].StatusCode | Should -Be 400
        Should -Invoke Connect-PnPOnline -Times 0
    }
}
