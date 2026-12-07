BeforeAll {
    $script:operatorScript = "$PSScriptRoot\..\..\src\operator-functions\StartOperatorReindexRun\run.ps1"
    Import-Module "$PSScriptRoot\..\..\src\operator-functions\Shared\Reindex.OperatorAuth.psm1" -Force
    function Push-OutputBinding { [CmdletBinding()] param($Name, $Value) }
}

Describe 'Operator endpoint authorization' {
    BeforeEach {
        $script:responses = [Collections.Generic.List[object]]::new()
        Mock Import-Module {}
        Mock Push-OutputBinding { $responses.Add($Value) }
        Mock Get-ReindexOperatorPrincipal { @{ ObjectId = '11111111-1111-1111-1111-111111111111'; IsOperator = $true } }
        $script:request = @{ Headers = @{}; Body = @{} }
    }

    It 'rejects invalid authentication' {
        Mock Get-ReindexOperatorPrincipal { throw [UnauthorizedAccessException]::new('Invalid') }
        & $script:operatorScript $script:request
        $script:responses[0].StatusCode | Should -Be 401
    }

    It 'rejects callers without the operator role' {
        Mock Get-ReindexOperatorPrincipal { @{ ObjectId = '11111111-1111-1111-1111-111111111111'; IsOperator = $false } }
        & $script:operatorScript $script:request
        $script:responses[0].StatusCode | Should -Be 403
    }

    It 'rejects an empty query instead of falling back to site discovery' {
        & $script:operatorScript $script:request
        $script:responses[0].StatusCode | Should -Be 400
    }

}
