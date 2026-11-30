BeforeAll {
    $script:publisherScript = Join-Path $PSScriptRoot '..\..\src\functions\PublishReindexReports\run.ps1'
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Queue.psm1" -Force
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Store.psm1" -Force
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Report.psm1" -Force
}

Describe 'Report publisher timer' {
    BeforeEach {
        $script:previous = @{
            REINDEX_TENANT_HOST = $env:REINDEX_TENANT_HOST
            REINDEX_MANAGED_IDENTITY_CLIENT_ID = $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID
        }
        $env:REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
        $env:REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test-identity'
        Mock Import-Module {}
        Mock New-ReindexQueueClient { @{} }
        Mock Set-ReindexRun {}
        Mock Publish-ReindexReport {}
        Mock Write-Error {}
        $script:changedRun = [guid]::NewGuid().ToString()
        Mock Get-ReindexTableEntities {
            @(
                @{ RowKey = [guid]::NewGuid().ToString(); ProducerStatus = 'Queued'; ReportVersion = 'v1'; ReportPublishedVersion = 'v1' }
                @{ RowKey = [guid]::NewGuid().ToString(); ProducerStatus = 'Preparing'; ReportVersion = 'v2'; ReportPublishedVersion = '' }
                @{ RowKey = $changedRun; ProducerStatus = 'Queued'; ReportVersion = 'v3'; ReportPublishedVersion = 'v2' }
            )
        }
    }

    AfterEach {
        foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
    }

    It 'publishes only runs whose progress changed since the last publication' {
        & $publisherScript $null
        Should -Invoke Publish-ReindexReport -Times 1 -Exactly -ParameterFilter { $Run.RowKey -eq $changedRun }
    }

    It 'records publication errors on the run and fails the invocation for monitoring' {
        Mock Publish-ReindexReport { throw 'Library deleted' }
        { & $publisherScript $null } | Should -Throw '*Report publication failures*'
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $RunId -eq $changedRun -and $Values.ReportError -eq 'Library deleted'
        }
    }
}
