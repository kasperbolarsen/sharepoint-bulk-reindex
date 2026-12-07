Import-Module "$PSScriptRoot\..\..\src\operator-functions\Shared\Reindex.OperatorAuth.psm1" -Force

Describe 'Operator authorization' {
    InModuleScope Reindex.OperatorAuth {
        BeforeEach {
            $script:oldTenant = $env:REINDEX_OPERATOR_TENANT_ID
            $env:REINDEX_OPERATOR_TENANT_ID = '22222222-2222-2222-2222-222222222222'
            $script:userId = '11111111-1111-1111-1111-111111111111'
            $script:claims = @(
                @{ typ = 'oid'; val = $script:userId }
                @{ typ = 'tid'; val = $env:REINDEX_OPERATOR_TENANT_ID }
                @{ typ = 'scp'; val = 'user_impersonation' }
                @{ typ = 'roles'; val = 'Reindex.Operator' }
            )
        }

        AfterEach { $env:REINDEX_OPERATOR_TENANT_ID = $script:oldTenant }

        It 'accepts a user with the delegated scope and operator role' {
            $json = @{ auth_typ = 'aad'; claims = $script:claims } | ConvertTo-Json -Depth 4 -Compress
            $header = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            $principal = Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = $header }
            $principal.ObjectId | Should -Be $script:userId
            $principal.IsOperator | Should -BeTrue
        }

        It 'recognizes the mapped app role claim' {
            $script:claims[3].typ = 'http://schemas.microsoft.com/ws/2008/06/identity/claims/role'
            $json = @{ auth_typ = 'aad'; claims = $script:claims } | ConvertTo-Json -Depth 4 -Compress
            $header = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            (Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = $header }).IsOperator | Should -BeTrue
        }

        It 'does not authorize a user without the exact operator role' {
            $script:claims[3].val = 'Reindex.Other'
            $json = @{ auth_typ = 'aad'; claims = $script:claims } | ConvertTo-Json -Depth 4 -Compress
            $header = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            (Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = $header }).IsOperator | Should -BeFalse
        }

        It 'rejects a principal without the delegated scope' {
            $json = @{ auth_typ = 'aad'; claims = @($script:claims[0], $script:claims[1], $script:claims[3]) } | ConvertTo-Json -Depth 4 -Compress
            $header = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            { Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = $header } } | Should -Throw
        }

        It 'rejects a principal from a different tenant' {
            $script:claims[1].val = '55555555-5555-5555-5555-555555555555'
            $json = @{ auth_typ = 'aad'; claims = $script:claims } | ConvertTo-Json -Depth 4 -Compress
            $header = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($json))
            { Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = $header } } | Should -Throw
        }

        It 'rejects a malformed platform principal' {
            { Get-ReindexOperatorPrincipal -Headers @{ 'X-MS-CLIENT-PRINCIPAL' = 'not-base64' } } | Should -Throw
        }
    }
}
