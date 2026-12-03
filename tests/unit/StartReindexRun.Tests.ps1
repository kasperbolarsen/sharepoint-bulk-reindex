BeforeAll {
    $script:startScript = Join-Path $PSScriptRoot '..\..\src\functions\StartReindexRun\run.ps1'
    $script:workerScript = Join-Path $PSScriptRoot '..\..\src\functions\ProcessIndexListsOrSites\run.ps1'
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Queue.psm1" -Force
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Control.psm1" -Force
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Store.psm1" -Force
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Report.psm1" -Force
    function Connect-PnPOnline {
        [CmdletBinding()]
        param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection, [switch]$ValidateConnection)
    }
    function Get-PnPTenantSite {
        [CmdletBinding()]
        param($Connection, $Identity, $Filter, [switch]$Detailed)
    }
    function Get-PnPTenant {
        [CmdletBinding()]
        param($Connection)
    }
    function Request-PnPReIndexWeb {
        [CmdletBinding()]
        param($Connection)
    }
    function Push-OutputBinding {
        [CmdletBinding()]
        param($Name, $Value)
    }
}

Describe 'Producer and queue worker' {
    BeforeEach {
        $script:previousSettings = @{}
        $settings = @{
            REINDEX_TEST_MODE = 'true'
            REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test-identity'
            REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
            REINDEX_TENANT_ADMIN_URL = 'https://contoso-admin.sharepoint.com'
            REINDEX_SITE_INCLUDE_PATTERN = '/sites/'
            REINDEX_SITE_EXCLUDE_PATTERN = ''
            REINDEX_MAX_SITES = '100'
        }
        foreach ($name in $settings.Keys) {
            $previousSettings[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name])
        }
        Mock Import-Module {} -ParameterFilter { $Name -eq 'PnP.PowerShell' }
        Mock Import-Module {} -ParameterFilter { $Name -like '*Reindex.Queue.psm1' }
        Mock Import-Module {} -ParameterFilter { $Name -like '*Reindex.Control.psm1' }
        Mock Import-Module {} -ParameterFilter { $Name -like '*Reindex.Store.psm1' }
        Mock Import-Module {} -ParameterFilter { $Name -like '*Reindex.Report.psm1' }
        Mock Get-ReindexRun { $null }
        Mock Set-ReindexRun {}
        Mock Get-ReindexSiteProgress { $null }
        Mock Set-ReindexSiteProgress {}
        Mock Get-ReindexReportSite { 'https://contoso.sharepoint.com/sites/ProvisioningPortalA' }
        Mock Publish-ReindexReport {}
        Mock Copy-ReindexQueueMessageToPoison {}
        Mock Get-ReindexWorkerControl { $null }
        Mock Set-ReindexWorkerControl {}
        Mock New-ReindexQueueClient { @{ Endpoint = 'https://test.queue.core.windows.net'; AccessToken = 'test' } }
        Mock Receive-ReindexQueueMessage {
            @{
                MessageId = 'test-message'
                PopReceipt = 'test-receipt'
                DequeueCount = 1
                EncodedText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Compress)))
            }
        }
        Mock Remove-ReindexQueueMessage {}
        Mock Move-ReindexQueueMessageToPoison {}
        Mock Connect-PnPOnline { 'connection' }
        Mock Get-PnPTenant { @{ Name = 'test tenant' } }
        Mock Get-PnPTenantSite {
            @{ Url = $message.SiteUrl; Template = 'STS#3'; ArchiveStatus = 'NotArchived'; LockState = 'Unlock' }
        } -ParameterFilter { $Filter }
        Mock Get-PnPTenantSite {
            @(
                @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; ArchiveStatus = 'NotArchived' }
                @{ Url = 'https://contoso.sharepoint.com/sites/b'; Template = 'TEAMCHANNEL#0'; ArchiveStatus = 'NotArchived' }
                @{ Url = 'https://contoso.sharepoint.com/sites/old'; Template = 'RedirectSite#0'; ArchiveStatus = 'NotArchived' }
            )
        }
        $script:messages = [System.Collections.Generic.List[object]]::new()
        Mock Push-OutputBinding {
            if ($Name -eq 'SitesToReindex') { $messages.Add(($Value | ConvertFrom-Json -AsHashtable)) }
        }
        Mock Request-PnPReIndexWeb {}
        Mock Write-Error {}
        $script:message = @{
            RunId = [guid]::NewGuid().ToString()
            SiteUrl = 'https://contoso.sharepoint.com/sites/a'
            Template = 'STS#3'
            TestMode = $false
        }
        $script:request = @{
            Body = @{ ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/ProvisioningPortalA/Shared%20Documents' }
        }
    }

    AfterEach {
        foreach ($name in $previousSettings.Keys) {
            [Environment]::SetEnvironmentVariable($name, $previousSettings[$name])
        }
    }

    It 'queues one message per selected site with a shared run ID and never reindexes in the producer' {
        & $startScript $request
        $messages.Count | Should -Be 2
        $messages[0].SiteUrl | Should -Be 'https://contoso.sharepoint.com/sites/a'
        $messages[1].SiteUrl | Should -Be 'https://contoso.sharepoint.com/sites/b'
        $messages[0].RunId | Should -Be $messages[1].RunId
        $messages[0].TestMode | Should -BeTrue
        $messages[0].ReportDestinationUrl | Should -Be $request.Body.ReportDestinationUrl
        $messages[1].ReportDestinationUrl | Should -Be $request.Body.ReportDestinationUrl
        Should -Invoke Push-OutputBinding -Times 2 -Exactly -ParameterFilter { $Name -eq 'SitesToReindex' }
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Push-OutputBinding -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'Response' -and $Value.StatusCode -eq 200 -and
            ($Value.Body | ConvertFrom-Json).SelectedSites -eq 2 -and
            ($Value.Body | ConvertFrom-Json).ReportDestinationUrl -eq $request.Body.ReportDestinationUrl
        }
    }

    It 'does not enqueue anything if selection exceeds the limit' {
        $env:REINDEX_MAX_SITES = '1'
        { & $startScript $request } | Should -Throw '*exceeds*'
        Should -Invoke Push-OutputBinding -Times 0
    }

    It 'accepts a raw JSON body and preserves the encoded library URL' {
        $request.Body = $request.Body | ConvertTo-Json -Compress
        & $startScript $request
        $messages[0].ReportDestinationUrl |
            Should -Be 'https://contoso.sharepoint.com/sites/ProvisioningPortalA/Shared%20Documents'
    }

    It 'rejects missing or malformed report input before touching SharePoint' -ForEach @(
        @{ Body = $null }
        @{ Body = @{} }
        @{ Body = @{ ReportDestinationUrl = 123 } }
        @{ Body = '{invalid json' }
    ) {
        $request.Body = $Body
        & $startScript $request
        Should -Invoke Push-OutputBinding -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'Response' -and $Value.StatusCode -eq 400 -and
            -not [string]::IsNullOrWhiteSpace(($Value.Body | ConvertFrom-Json).Error)
        }
        Should -Invoke Push-OutputBinding -Times 0 -ParameterFilter { $Name -eq 'SitesToReindex' }
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*failed during Report destination validation*'
        }
    }

    It 'rejects unsafe destination URLs before queueing work' -ForEach @(
        @{ Url = 'https://evil.example/sites/portal/Shared%20Documents' }
        @{ Url = 'http://contoso.sharepoint.com/sites/portal/Shared%20Documents' }
        @{ Url = 'https://user@contoso.sharepoint.com/sites/portal/Shared%20Documents' }
        @{ Url = 'https://contoso.sharepoint.com:8443/sites/portal/Shared%20Documents' }
        @{ Url = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents?view=all' }
        @{ Url = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents#fragment' }
    ) {
        $request.Body.ReportDestinationUrl = $Url
        & $startScript $request
        Should -Invoke Push-OutputBinding -Times 1 -Exactly -ParameterFilter {
            $Name -eq 'Response' -and $Value.StatusCode -eq 400
        }
        Should -Invoke Push-OutputBinding -Times 0 -ParameterFilter { $Name -eq 'SitesToReindex' }
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'refuses a missing test mode setting' {
        $env:REINDEX_TEST_MODE = $null
        { & $startScript $request } | Should -Throw '*must be explicitly set*'
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'requests reindexing for a live message using managed identity' {
        $env:REINDEX_TEST_MODE = 'false'
        & $workerScript $null
        Should -Invoke Connect-PnPOnline -Times 1 -Exactly -ParameterFilter {
            $Url -eq 'https://contoso.sharepoint.com/sites/a' -and $ManagedIdentity -and
            $UserAssignedManagedIdentityClientId -eq 'test-identity' -and $ValidateConnection
        }
        Should -Invoke Request-PnPReIndexWeb -Times 1 -Exactly -ParameterFilter { $Connection -eq 'connection' }
        Should -Invoke Get-PnPTenantSite -Times 1 -Exactly -ParameterFilter {
            $Filter -eq "Url -eq 'https://contoso.sharepoint.com/sites/a'" -and $Detailed
        }
        Should -Invoke Receive-ReindexQueueMessage -Times 1 -Exactly
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'never requests reindexing when either the message or app is in test mode' -ForEach @(
        @{ AppMode = 'true'; MessageMode = $false }
        @{ AppMode = 'false'; MessageMode = $true }
    ) {
        $env:REINDEX_TEST_MODE = $AppMode
        $message.TestMode = $MessageMode
        & $workerScript $null
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'rejects malformed messages before connecting to SharePoint' {
        $message.TestMode = 'false'
        { & $workerScript $null } | Should -Throw '*boolean TestMode*'
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'rejects an unexpected tenant host before connecting to SharePoint' {
        $message.SiteUrl = 'https://evil.example/sites/a'
        { & $workerScript $null } | Should -Throw '*unexpected site URL*'
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'skips queued work removed from the current allowlist' {
        $env:REINDEX_SITE_EXCLUDE_PATTERN = '/a$'
        & $workerScript $null
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'propagates SharePoint failures for queue retry instead of reporting success' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Request-PnPReIndexWeb { throw 'SharePoint unavailable' }
        { & $workerScript $null } | Should -Throw '*SharePoint unavailable*'
        Should -Invoke Remove-ReindexQueueMessage -Times 0
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*failed during Reindex request*' -and
            $Message -like '*https://contoso.sharepoint.com/sites/a*' -and $ErrorAction -eq 'Continue'
        }
    }

    It 'logs discovery failures and never submits queue messages' {
        Mock Get-PnPTenantSite { throw 'Tenant enumeration failed' }
        { & $startScript $request } | Should -Throw '*Tenant enumeration failed*'
        Should -Invoke Push-OutputBinding -Times 0
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*failed during Site discovery*'
        }
    }

    It 'logs partial output submission without claiming delivery or continuing' {
        Mock Push-OutputBinding {
            if ($messages.Count -eq 1) { throw 'Queue output failed' }
            $messages.Add(($Value | ConvertFrom-Json -AsHashtable))
        }
        { & $startScript $request } | Should -Throw '*Queue output failed*'
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*failed during Queue output submission*' -and
            $Message -like '*site: https://contoso.sharepoint.com/sites/b*' -and
            $Message -like '*submitted to output binding: 1 (delivery not confirmed)*'
        }
    }

    It 'detects missing connections in both functions' {
        Mock Connect-PnPOnline { $null }
        { & $startScript $request } | Should -Throw '*no admin connection*'
        Should -Invoke Get-PnPTenantSite -Times 0

        $env:REINDEX_TEST_MODE = 'false'
        { & $workerScript $null } | Should -Throw '*no admin connection*'
        Should -Invoke Request-PnPReIndexWeb -Times 0
    }

    It 'logs malformed JSON without connecting to SharePoint' {
        Mock Receive-ReindexQueueMessage {
            @{ MessageId = 'bad-message'; PopReceipt = 'receipt'; DequeueCount = 1
                EncodedText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('{bad json')) }
        }
        { & $workerScript $null } | Should -Throw
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*Run unavailable failed during Queue message parsing*'
        }
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'returns without touching SharePoint when no work is visible' {
        Mock Receive-ReindexQueueMessage { $null }
        & $workerScript $null
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 0
    }

    It 'transfers a fifth failed message to poison and preserves the processing error' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Receive-ReindexQueueMessage {
            @{ MessageId = 'failed-message'; PopReceipt = 'receipt'; DequeueCount = 5
                EncodedText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Compress))) }
        }
        Mock Request-PnPReIndexWeb { throw 'SharePoint unavailable' }
        { & $workerScript $null } | Should -Throw '*SharePoint unavailable*'
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 1 -Exactly
    }

    It 'does not poison successfully processed work when acknowledgement fails' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Remove-ReindexQueueMessage { throw 'Delete failed' }
        { & $workerScript $null } | Should -Throw '*Delete failed*'
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'logs module loading failure and preserves its exception' {
        Mock Import-Module { throw 'PnP module missing' } -ParameterFilter { $Name -eq 'PnP.PowerShell' }
        { & $startScript $request } | Should -Throw '*PnP module missing*'
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter {
            $Message -like '*failed during Module loading*'
        }
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'does not dequeue work during global suspension or cooldown' -ForEach @(
        @{ Control = @{ Status = 'Suspended'; Reason = 'Authentication failed' } }
        @{ Control = @{ Status = 'Backoff'; NotBeforeUtc = [DateTimeOffset]::UtcNow.AddHours(1).ToString('o') } }
    ) {
        Mock Get-ReindexWorkerControl { $Control }
        & $workerScript $null
        Should -Invoke Receive-ReindexQueueMessage -Times 0
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'skips current read-only and archived sites without requesting reindexing' -ForEach @(
        @{ Lock = 'ReadOnly'; Archive = 'NotArchived' }
        @{ Lock = 'NoAccess'; Archive = 'NotArchived' }
        @{ Lock = 'Unlock'; Archive = 'FullyArchived' }
    ) {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenantSite {
            @{ Url = $message.SiteUrl; Template = 'STS#3'; LockState = $Lock; ArchiveStatus = $Archive }
        } -ParameterFilter { $Filter }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'retains a throttled message beyond five dequeues and persists Retry-After' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Receive-ReindexQueueMessage {
            @{ MessageId = 'throttled'; PopReceipt = 'receipt'; DequeueCount = 6
                EncodedText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Compress))) }
        }
        Mock Request-PnPReIndexWeb {
            $exception = [Exception]::new('Throttled')
            $exception | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject] @{
                StatusCode = 429; Headers = @{ 'Retry-After' = '1200' }
            })
            throw $exception
        }
        $before = [DateTimeOffset]::UtcNow
        { & $workerScript $null } | Should -Throw '*Throttled*'
        Should -Invoke Set-ReindexWorkerControl -Times 1 -Exactly -ParameterFilter {
            $Status -eq 'Backoff' -and $NotBeforeUtc -ge $before.AddSeconds(1200)
        }
        Should -Invoke Remove-ReindexQueueMessage -Times 0
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'retains work and reports failures when backoff cannot be persisted' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Throttled', $null, [Net.HttpStatusCode]::TooManyRequests) }
        Mock Set-ReindexWorkerControl { throw 'Table write failed' }
        { & $workerScript $null } | Should -Throw '*Throttled*'
        Should -Invoke Write-Error -Times 1 -Exactly -ParameterFilter { $Message -like '*failure handling failed*Table write failed*' }
        Should -Invoke Remove-ReindexQueueMessage -Times 0
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'suspends when site denial is confirmed by a failed tenant re-probe' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenant {
            if ($probeCount.Value++ -gt 0) {
                throw [Net.Http.HttpRequestException]::new('Tenant forbidden', $null, [Net.HttpStatusCode]::Forbidden)
            }
            @{ Name = 'test tenant' }
        }
        $script:probeCount = @{ Value = 0 }
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Site forbidden', $null, [Net.HttpStatusCode]::Forbidden) }
        { & $workerScript $null } | Should -Throw '*Site forbidden*'
        Should -Invoke Set-ReindexWorkerControl -Times 1 -Exactly -ParameterFilter { $Status -eq 'Suspended' }
        Should -Invoke Remove-ReindexQueueMessage -Times 0
    }

    It 'retains site-denied work if tenant access cannot be confirmed' {
        $env:REINDEX_TEST_MODE = 'false'
        $script:probeCount = @{ Value = 0 }
        Mock Get-PnPTenant {
            if ($probeCount.Value++ -gt 0) { throw 'Tenant probe network failure' }
            @{ Name = 'test tenant' }
        }
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Site forbidden', $null, [Net.HttpStatusCode]::Forbidden) }
        { & $workerScript $null } | Should -Throw '*Site forbidden*'
        Should -Invoke Remove-ReindexQueueMessage -Times 0
        Should -Invoke Set-ReindexWorkerControl -Times 0
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'does not reindex when current site state is unavailable' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenantSite {
            @{ Url = $message.SiteUrl; Template = 'STS#3'; LockState = 'Unlock'; ArchiveStatus = '' }
        } -ParameterFilter { $Filter }
        { & $workerScript $null } | Should -Throw '*archive status*'
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 0
    }

    It 'suspends globally when the tenant probe is forbidden' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenant { throw [Net.Http.HttpRequestException]::new('Tenant forbidden', $null, [Net.HttpStatusCode]::Forbidden) }
        { & $workerScript $null } | Should -Throw '*Tenant forbidden*'
        Should -Invoke Set-ReindexWorkerControl -Times 1 -Exactly -ParameterFilter { $Status -eq 'Suspended' }
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 0
    }

    It 'does not suspend the tenant for a site-specific denial' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Site forbidden', $null, [Net.HttpStatusCode]::Forbidden) }
        & $workerScript $null
        Should -Invoke Get-PnPTenant -Times 2 -Exactly
        Should -Invoke Set-ReindexWorkerControl -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'records a deleted site as skipped instead of retrying' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenantSite { @() } -ParameterFilter { $Filter }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'skips a site renamed into a redirect since it was queued' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Get-PnPTenantSite {
            @{ Url = $message.SiteUrl; Template = 'RedirectSite#0' }
        } -ParameterFilter { $Filter }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
    }

    It 'skips a site deleted between lookup and reindex submission' {
        $env:REINDEX_TEST_MODE = 'false'
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Site missing', $null, [Net.HttpStatusCode]::NotFound) }
        & $workerScript $null
        Should -Invoke Remove-ReindexQueueMessage -Times 1 -Exactly
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    It 'backs off instead of discarding denied work when tenant re-probing is throttled' {
        $env:REINDEX_TEST_MODE = 'false'
        $script:probeCount = @{ Value = 0 }
        Mock Get-PnPTenant {
            if ($probeCount.Value++ -gt 0) {
                throw [Net.Http.HttpRequestException]::new('Probe throttled', $null, [Net.HttpStatusCode]::ServiceUnavailable)
            }
            @{ Name = 'test tenant' }
        }
        Mock Request-PnPReIndexWeb { throw [Net.Http.HttpRequestException]::new('Site forbidden', $null, [Net.HttpStatusCode]::Forbidden) }
        { & $workerScript $null } | Should -Throw '*Site forbidden*'
        Should -Invoke Set-ReindexWorkerControl -Times 1 -Exactly -ParameterFilter { $Status -eq 'Backoff' }
        Should -Invoke Remove-ReindexQueueMessage -Times 0
        Should -Invoke Move-ReindexQueueMessageToPoison -Times 0
    }

    Context 'run progress and reports' {
        BeforeEach {
            $script:order = [Collections.Generic.List[string]]::new()
            $message.ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/ProvisioningPortalA/Shared%20Documents'
            Mock Get-ReindexRun { @{ RowKey = $message.RunId; ProducerStatus = 'Queued' } }
            Mock Get-ReindexSiteProgress { @{ SiteUrl = $message.SiteUrl; Status = $progressStatus } }
            $script:progressStatus = 'Pending'
            Mock Set-ReindexSiteProgress { $order.Add("progress:$Status") }
            Mock Remove-ReindexQueueMessage { $order.Add('remove') }
            Mock Copy-ReindexQueueMessageToPoison { $order.Add('poison') }
            Mock Publish-ReindexReport { $order.Add('publish') }
            Mock Push-OutputBinding { if ($Name -eq 'SitesToReindex') { $order.Add('queue') } }
        }

        It 'registers progress and publishes the initial report before queueing work' {
            Mock Set-ReindexRun { if ($Values.ProducerStatus) { $order.Add("run:$($Values.ProducerStatus)") } }
            & $startScript $request
            Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
                $Status -eq 'Pending' -and $SkipReportVersion -and $Template
            }
            ($order -join ',') | Should -Be 'run:Preparing,progress:Pending,progress:Pending,publish,queue,queue,run:Queued'
            Should -Invoke Push-OutputBinding -Times 1 -Exactly -ParameterFilter {
                $Name -eq 'Response' -and
                ($Value.Body | ConvertFrom-Json).HtmlReportUrl -like '*/Shared%20Documents/ReindexReports/*/report.html' -and
                ($Value.Body | ConvertFrom-Json).CsvReportUrl -like '*/Shared%20Documents/ReindexReports/*/report.csv'
            }
        }

        It 'records a start failure and queues nothing when the initial report cannot be written' {
            Mock Publish-ReindexReport { throw 'Access denied to library' }
            { & $startScript $request } | Should -Throw '*Access denied to library*'
            Should -Invoke Push-OutputBinding -Times 0 -ParameterFilter { $Name -eq 'SitesToReindex' }
            Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
                $Values.ProducerStatus -eq 'Failed' -and $Values.ProducerError -like '*Access denied*'
            }
        }

        It 'records processing and then the accepted request before acknowledging' {
            $env:REINDEX_TEST_MODE = 'false'
            Mock Request-PnPReIndexWeb { $order.Add('reindex') }
            & $workerScript $null
            ($order -join ',') | Should -Be 'progress:Processing,reindex,progress:RequestAccepted,remove'
        }

        It 'acknowledges a duplicate delivery of a recorded outcome without reindexing again' -ForEach @(
            @{ Recorded = 'RequestAccepted' }, @{ Recorded = 'Skipped' }, @{ Recorded = 'Failed' }
        ) {
            $env:REINDEX_TEST_MODE = 'false'
            $script:progressStatus = $Recorded
            & $workerScript $null
            Should -Invoke Request-PnPReIndexWeb -Times 0
            Should -Invoke Set-ReindexSiteProgress -Times 0
            ($order -join ',') | Should -Be 'remove'
        }

        It 'records skips with their reason' {
            $env:REINDEX_TEST_MODE = 'false'
            Mock Get-PnPTenantSite {
                @{ Url = $message.SiteUrl; Template = 'STS#3'; LockState = 'ReadOnly'; ArchiveStatus = 'NotArchived' }
            } -ParameterFilter { $Filter }
            & $workerScript $null
            Should -Invoke Set-ReindexSiteProgress -Times 1 -Exactly -ParameterFilter {
                $Status -eq 'Skipped' -and $Reason -eq 'ReadOnly'
            }
        }

        It 'returns a retried failure to Pending with its error' {
            $env:REINDEX_TEST_MODE = 'false'
            Mock Request-PnPReIndexWeb { throw 'SharePoint unavailable' }
            { & $workerScript $null } | Should -Throw '*SharePoint unavailable*'
            Should -Invoke Set-ReindexSiteProgress -Times 1 -Exactly -ParameterFilter {
                $Status -eq 'Pending' -and $ErrorMessage -like '*SharePoint unavailable*'
            }
            Should -Invoke Remove-ReindexQueueMessage -Times 0
        }

        It 'copies to poison before recording Failed and deleting the work message' {
            $env:REINDEX_TEST_MODE = 'false'
            Mock Receive-ReindexQueueMessage {
                @{ MessageId = 'failed-message'; PopReceipt = 'receipt'; DequeueCount = 5
                    EncodedText = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($message | ConvertTo-Json -Compress))) }
            }
            Mock Request-PnPReIndexWeb { throw 'SharePoint unavailable' }
            { & $workerScript $null } | Should -Throw '*SharePoint unavailable*'
            ($order -join ',') | Should -Be 'progress:Processing,poison,progress:Failed,remove'
        }

        It 'refuses report-enabled work whose run record is missing' {
            $env:REINDEX_TEST_MODE = 'false'
            Mock Get-ReindexRun { $null }
            { & $workerScript $null } | Should -Throw '*Run progress record is missing*'
            Should -Invoke Connect-PnPOnline -Times 0
            Should -Invoke Remove-ReindexQueueMessage -Times 0
        }
    }
}
