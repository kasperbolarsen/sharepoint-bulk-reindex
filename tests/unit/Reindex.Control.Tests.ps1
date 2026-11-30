BeforeDiscovery {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Control.psm1" -Force
}

Describe 'Persisted worker control' {
    InModuleScope Reindex.Control {
        BeforeEach {
            $client = @{ Endpoint = 'https://test.queue.core.windows.net'; AccessToken = 'test' }
        }

        It 'allows processing when the control entity has not been created' {
            Mock Get-ReindexTableEntity { $null }
            Get-ReindexWorkerControl -Client $client | Should -BeNullOrEmpty
        }

        It 'rejects an invalid backoff timestamp' {
            Mock Get-ReindexTableEntity { @{ Status = 'Backoff'; NotBeforeUtc = 'bad' } }
            { Get-ReindexWorkerControl -Client $client } | Should -Throw '*backoff timestamp*'
        }

        It 'persists suspension in the system worker record without storing a token' {
            Mock Set-ReindexTableEntity {}
            Set-ReindexWorkerControl -Client $client -Status Suspended -Reason 'Tenant authentication failed.'
            Should -Invoke Set-ReindexTableEntity -Times 1 -Exactly -ParameterFilter {
                $Method -eq 'Put' -and $Table -eq 'ReindexRuns' -and $PartitionKey -eq 'System' -and $RowKey -eq 'Worker' -and
                $Values.Status -eq 'Suspended' -and -not $Values.ContainsKey('AccessToken')
            }
        }
    }
}
