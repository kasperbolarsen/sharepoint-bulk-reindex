BeforeAll {
    $script:startScript = "$PSScriptRoot\..\..\src\functions\StartReindexRun\run.ps1"
    $script:discoveryScript = "$PSScriptRoot\..\..\src\functions\DiscoverReindexSites\run.ps1"
    $script:workerScript = "$PSScriptRoot\..\..\src\functions\ProcessIndexListsOrSites\run.ps1"
    foreach ($name in @('Core', 'Queue', 'Store', 'Control', 'Report', 'Search')) {
        Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.$name.psm1" -Force
    }
    function Connect-PnPOnline {
        [CmdletBinding()]
        param($Url, [switch]$ManagedIdentity, $UserAssignedManagedIdentityClientId, [switch]$ReturnConnection, [switch]$ValidateConnection)
    }
    function Get-PnPTenantSite { [CmdletBinding()] param($Connection, $Filter, [switch]$Detailed) }
    function Get-PnPTenant { [CmdletBinding()] param($Connection) }
    function Get-PnPList { [CmdletBinding()] param($Identity, $Connection) }
    function Request-PnPReIndexList { [CmdletBinding()] param($Identity, $Connection) }
    function Request-PnPReIndexWeb { [CmdletBinding()] param($Connection) }
    function Push-OutputBinding { [CmdletBinding()] param($Name, $Value) }
}

Describe 'Search run lifecycle' {
    BeforeEach {
        $script:previous = @{}
        $settings = @{
            REINDEX_TEST_MODE = 'false'
            REINDEX_MANAGED_IDENTITY_CLIENT_ID = 'test-identity'
            REINDEX_TENANT_HOST = 'contoso.sharepoint.com'
            REINDEX_TENANT_ADMIN_URL = 'https://contoso-admin.sharepoint.com'
            REINDEX_SITE_INCLUDE_PATTERN = '/sites/'
            REINDEX_SITE_EXCLUDE_PATTERN = ''
            REINDEX_SITES_PER_TICK = '2'
            REINDEX_TICK_BUDGET_SECONDS = '240'
        }
        foreach ($name in $settings.Keys) {
            $previous[$name] = [Environment]::GetEnvironmentVariable($name)
            [Environment]::SetEnvironmentVariable($name, $settings[$name])
        }
        Mock Import-Module {}
        Mock Write-Error {}
        Mock New-ReindexQueueClient { @{ Endpoint = 'https://test.queue.core.windows.net'; AccessToken = 'test' } }
        Mock Get-ReindexWorkerControl { $null }
        Mock Set-ReindexWorkerControl {}
        Mock Connect-PnPOnline { 'connection' }
        Mock Get-PnPTenant { @{ Name = 'tenant' } }
        Mock Get-ReindexReportSite { 'https://contoso.sharepoint.com/sites/portal' }
        Mock Publish-ReindexReport {}
        Mock Send-ReindexQueueMessage {}
        Mock Set-ReindexRun {}
        Mock Set-ReindexTableEntityBatch {}
        Mock Set-ReindexTableEntity {}
        Mock Remove-ReindexTableEntity {}
        Mock Set-ReindexSiteProgress {}
        Mock Request-PnPReIndexWeb {}
        Mock Request-PnPReIndexList {}
        $script:storedRun = @{
            RowKey = [guid]::NewGuid().ToString(); Status = 'Running'; TargetType = 'List'; TestMode = $false
            ETag = 'W/"etag"'; StartedUtc = [DateTimeOffset]::UtcNow.ToString('o')
            ReportSiteUrl = 'https://contoso.sharepoint.com/sites/portal'
            SearchQuery = 'RefinableString08:*'; CollapseSpecification = 'ListId:1'
        }
        $script:listA = [guid]::NewGuid().ToString()
        $script:listB = [guid]::NewGuid().ToString()
        $script:searchTargets = @(
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/a/sub'; ListId = $listA; TargetType = 'List' }
            @{ SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/a/sub'; ListId = $listB; TargetType = 'List' }
        )
        $script:workRows = @($searchTargets | ForEach-Object {
            $row = $_.Clone()
            $row.RowKey = Get-ReindexTargetKey -SiteUrl $_.SiteUrl -WebUrl $_.WebUrl -ListId $_.ListId
            $row.Template = 'STS#3'
            $row.Attempts = 0
            $row
        })
        Mock Get-ReindexRun { $storedRun.Clone() }
        Mock Get-ReindexSearchTargets { $searchTargets }
        Mock Get-ReindexSearchPreviewCsv {
            @{ Csv = '"Title","ListId"' + "`r`n" + '"First","' + $listA + '"' + "`r`n" + '"Second","' + $listB + '"' + "`r`n"; ResultCount = 2; ErrorCount = 0 }
        }
        Mock Get-ReindexTableEntities {
            if ($Table -eq 'ReindexRuns') { $storedRun }
            elseif ($Table -eq 'ReindexWork') { $workRows }
        }
        Mock Get-ReindexSiteProgress {
            $row = @($workRows | Where-Object { $_.ListId -eq $ListId })[0].Clone()
            $row.Status = 'Pending'
            $row
        }
        Mock Get-PnPList {
            @{ Id = $Identity; Title = "Library $Identity"; RootFolder = @{ ServerRelativeUrl = "/sites/a/sub/Lists/$Identity" } }
        }
        Mock Get-PnPTenantSite {
            @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; LockState = 'Unlock'; ArchiveStatus = 'NotArchived' }
        }
        $script:responses = [Collections.Generic.List[object]]::new()
        Mock Push-OutputBinding { $responses.Add($Value) }
        $script:request = @{ Body = @{
            ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/portal/Shared%20Documents'
            SearchQuery = 'RefinableString08:*'
            CollapseSpecification = 'ListId:1'
        } }
    }

    AfterEach {
        foreach ($name in $previous.Keys) { [Environment]::SetEnvironmentVariable($name, $previous[$name]) }
    }

    It 'persists search criteria and returns 202 without running search in the HTTP function' {
        & $startScript $request
        $responses[0].StatusCode | Should -Be 202
        ($responses[0].Body | ConvertFrom-Json).TargetType | Should -Be 'List'
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.TargetType -eq 'List' -and $Values.SearchQuery -eq 'RefinableString08:*' -and
            $Values.CollapseSpecification -eq 'ListId:1' -and $Values.Status -eq 'Requested'
        }
        Should -Invoke Send-ReindexQueueMessage -Times 1 -Exactly -ParameterFilter {
            $Queue -eq 'reindex-discovery' -and ($Text | ConvertFrom-Json).RunId
        }
        Should -Invoke Get-ReindexSearchTargets -Times 0
        Should -Invoke Request-PnPReIndexList -Times 0
    }

    It 'returns 400 without creating work when collapse is supplied without a query' {
        $request.Body.Remove('SearchQuery')
        & $startScript $request
        $responses[0].StatusCode | Should -Be 400
        Should -Invoke Set-ReindexRun -Times 0
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Send-ReindexQueueMessage -Times 0
    }

    It 'starts search-selected runs without requiring a collapse specification' {
        $request.Body.Remove('CollapseSpecification')
        & $startScript $request
        $responses[0].StatusCode | Should -Be 202
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.TargetType -eq 'List' -and $Values.SearchQuery -eq 'RefinableString08:*' -and
            -not $Values.ContainsKey('CollapseSpecification')
        }
    }

    It 'keeps site discovery optional when search criteria are omitted' {
        $request.Body.Remove('SearchQuery')
        $request.Body.Remove('CollapseSpecification')
        & $startScript $request
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.TargetType -eq 'Site' -and -not $Values.ContainsKey('SearchQuery')
        }
    }

    It 'validates PreviewMode as a JSON boolean before creating a run' -ForEach @(
        @{ Value = 'true' }
        @{ Value = 1 }
        @{ Value = $null }
    ) {
        $request.Body.PreviewMode = $Value
        & $startScript $request
        $responses[0].StatusCode | Should -Be 400
        Should -Invoke Set-ReindexRun -Times 0
        Should -Invoke Send-ReindexQueueMessage -Times 0
        Should -Invoke Connect-PnPOnline -Times 0
    }

    It 'returns search-only CSV without creating a run or changing app settings' {
        $request.Body.PreviewMode = $true
        & $startScript $request
        $responses[0].StatusCode | Should -Be 200
        $responses[0].ContentType | Should -Be 'text/csv; charset=utf-8'
        @($responses[0].Body | ConvertFrom-Csv).ListId | Should -Be @($listA, $listB)
        $responses[0].Headers['Content-Disposition'] | Should -Be 'attachment; filename="search-preview.csv"'
        $responses[0].Headers['X-Reindex-Result-Count'] | Should -Be '2'
        $responses[0].Headers['X-Reindex-Error-Count'] | Should -Be '0'
        $responses[0].Headers['X-Reindex-Inventory-Status'] | Should -Be 'Complete'
        $env:REINDEX_TEST_MODE | Should -Be 'false'
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Get-PnPList -Times 0
        Should -Invoke Get-PnPTenantSite -Times 0
        Should -Invoke Get-ReindexSearchTargets -Times 0
        Should -Invoke Set-ReindexRun -Times 0
        Should -Invoke New-ReindexQueueClient -Times 0
        Should -Invoke Send-ReindexQueueMessage -Times 0
        Should -Invoke Publish-ReindexReport -Times 0
        Should -Invoke Get-ReindexSearchPreviewCsv -Times 1 -Exactly -ParameterFilter {
            $Query -eq 'RefinableString08:*' -and $CollapseSpecification -eq 'ListId:1' -and
            $TenantHost -eq 'contoso.sharepoint.com'
        }
        Should -Invoke Connect-PnPOnline -Times 1 -Exactly -ParameterFilter { $Url -eq 'https://contoso.sharepoint.com/' }
    }

    It 'marks an error-bearing preview as incomplete while returning its CSV' {
        $request.Body.PreviewMode = $true
        Mock Get-ReindexSearchPreviewCsv {
            @{ Csv = '"Outcome","Error"' + "`r`n" + '"Error","invalid result"' + "`r`n"; ResultCount = 0; ErrorCount = 1 }
        }
        & $startScript $request
        $responses[0].StatusCode | Should -Be 200
        $responses[0].Headers['X-Reindex-Error-Count'] | Should -Be '1'
        $responses[0].Headers['X-Reindex-Inventory-Status'] | Should -Be 'Incomplete'
        $responses[0].Body | Should -BeLike '*invalid result*'
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'returns an incomplete CSV when the search connection fails' {
        $request.Body.PreviewMode = $true
        Mock Connect-PnPOnline { throw 'Search connection failed' }
        & $startScript $request
        $responses[0].StatusCode | Should -Be 200
        $responses[0].Headers['X-Reindex-Error-Count'] | Should -Be '1'
        $responses[0].Headers['X-Reindex-Inventory-Status'] | Should -Be 'Incomplete'
        $responses[0].Body | Should -BeLike '*Search connection failed*'
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'does not require a report destination, collapse specification or reindex settings for search-only preview' {
        $request.Body = @{ SearchQuery = 'RefinableString08:*'; PreviewMode = $true }
        foreach ($name in @('REINDEX_TEST_MODE', 'REINDEX_TENANT_ADMIN_URL', 'REINDEX_SITE_INCLUDE_PATTERN')) {
            [Environment]::SetEnvironmentVariable($name, $null)
        }
        & $startScript $request
        $responses[0].StatusCode | Should -Be 200
        Should -Invoke Get-ReindexSearchPreviewCsv -Times 1 -Exactly -ParameterFilter { -not $CollapseSpecification }
        Should -Invoke Connect-PnPOnline -Times 1 -Exactly -ParameterFilter { $Url -eq 'https://contoso.sharepoint.com/' }
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'requires a query for search-only preview instead of falling back to site discovery' {
        $request.Body = @{ PreviewMode = $true }
        & $startScript $request
        $responses[0].StatusCode | Should -Be 400
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'does not return CSV or create work if a search page fails' {
        $request.Body.PreviewMode = $true
        Mock Get-ReindexSearchPreviewCsv { throw 'Search paging failed' }
        { & $startScript $request } | Should -Throw '*Search paging failed*'
        $responses.Count | Should -Be 0
        Should -Invoke Set-ReindexRun -Times 0
        Should -Invoke Send-ReindexQueueMessage -Times 0
    }

    It 'does not allow PreviewMode=false to override the app-wide preview safety switch' {
        $env:REINDEX_TEST_MODE = 'true'
        $request.Body.PreviewMode = $false
        & $startScript $request
        ($responses[0].Body | ConvertFrom-Json).TestMode | Should -BeTrue
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter { $Values.TestMode -eq $true }
    }

    It 'allows an explicitly live request only when the app-wide preview switch is off' {
        $request.Body.PreviewMode = $false
        & $startScript $request
        ($responses[0].Body | ConvertFrom-Json).PreviewMode | Should -BeFalse
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter { $Values.TestMode -eq $false }
    }

    It 'still obeys the global safety override if it changes during library verification' {
        Mock Get-PnPList {
            $env:REINDEX_TEST_MODE = 'true'
            @{ Id = $Identity; Title = "Library $Identity"; RootFolder = @{ ServerRelativeUrl = "/sites/a/sub/Lists/$Identity" } }
        }
        & $workerScript $null
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter { $Status -eq 'Preview' }
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
    }

    It 'registers two different lists in the same site as separate progress and work rows' {
        $storedRun.Status = 'Discovering'
        & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 }
        Should -Invoke Get-ReindexSearchTargets -Times 1 -Exactly -ParameterFilter {
            $Query -eq 'RefinableString08:*' -and $CollapseSpecification -eq 'ListId:1'
        }
        Should -Invoke Connect-PnPOnline -Times 1 -Exactly -ParameterFilter { $Url -eq 'https://contoso.sharepoint.com/' }
        Should -Invoke Connect-PnPOnline -Times 0 -Exactly -ParameterFilter { $Url -eq $storedRun.ReportSiteUrl }
        Should -Invoke Get-PnPTenantSite -Times 1 -Exactly -ParameterFilter { $Filter -and -not $Detailed }
        Should -Invoke Set-ReindexTableEntityBatch -Times 2 -Exactly -ParameterFilter {
            $Entities.Count -eq 2 -and $Entities[0].RowKey -ne $Entities[1].RowKey -and
            $Entities[0].WebUrl -eq 'https://contoso.sharepoint.com/sites/a/sub' -and $Entities[0].ListId -eq $listA
        }
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.Status -eq 'Running' -and $Values.SelectedSites -eq 1 -and $Values.SelectedTargets -eq 2 -and $IfMatch
        }
    }

    It 'discovers saved query-only runs without requiring a legacy collapse field' {
        $storedRun.Status = 'Discovering'
        $storedRun.Remove('CollapseSpecification')
        & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 }
        Should -Invoke Get-ReindexSearchTargets -Times 1 -Exactly -ParameterFilter {
            $Query -eq 'RefinableString08:*' -and -not $CollapseSpecification
        }
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.Status -eq 'Running' -and $Values.SelectedTargets -eq 2
        }
    }

    It 'keeps the regex safety filters after search and completes an empty selection' {
        $storedRun.Status = 'Discovering'
        $env:REINDEX_SITE_EXCLUDE_PATTERN = '/sites/a'
        & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 }
        Should -Invoke Set-ReindexTableEntityBatch -Times 2 -Exactly -ParameterFilter { $Entities.Count -eq 0 }
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.Status -eq 'Completed' -and $Values.SelectedTargets -eq 0
        }
    }

    It 'does not register partial work when search fails' {
        $storedRun.Status = 'Discovering'
        Mock Get-ReindexSearchTargets { throw 'Search unavailable' }
        { & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 } } | Should -Throw '*Search unavailable*'
        Should -Invoke Set-ReindexTableEntityBatch -Times 0
        Should -Invoke Set-ReindexRun -Times 0
    }

    It 'registers all selected sites without a site-count cap' {
        $storedRun.Status = 'Discovering'
        $searchTargets[1].SiteUrl = 'https://contoso.sharepoint.com/sites/b'
        $searchTargets[1].WebUrl = 'https://contoso.sharepoint.com/sites/b'
        Mock Get-PnPTenantSite {
            $url = if ($Filter -like "*'/sites/b'*" -or $Filter -like '*sharepoint.com/sites/b*') {
                'https://contoso.sharepoint.com/sites/b'
            } else { 'https://contoso.sharepoint.com/sites/a' }
            @{ Url = $url; Template = 'STS#3' }
        }
        & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 }
        Should -Invoke Set-ReindexTableEntityBatch -Times 2 -Exactly -ParameterFilter { $Entities.Count -eq 2 }
        Should -Invoke Set-ReindexRun -Times 1 -Exactly -ParameterFilter {
            $Values.Status -eq 'Running' -and $Values.SelectedSites -eq 2 -and $Values.SelectedTargets -eq 2
        }
    }

    It 'does not broaden discovery if saved search criteria have the wrong target type' {
        $storedRun.Status = 'Discovering'
        $storedRun.TargetType = 'Site'
        { & $discoveryScript @{ RunId = $storedRun.RowKey } @{ DequeueCount = 1 } } |
            Should -Throw '*must have TargetType=List*'
        Should -Invoke Get-PnPTenantSite -Times 0
        Should -Invoke Set-ReindexTableEntityBatch -Times 0
    }

    It 'requests list reindexing on the owning subweb and never requests a site reindex' {
        & $workerScript $null
        Should -Invoke Request-PnPReIndexList -Times 2 -Exactly
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Connect-PnPOnline -Times 2 -Exactly -ParameterFilter {
            $Url -eq 'https://contoso.sharepoint.com/sites/a/sub' -and $ValidateConnection
        }
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'RequestAccepted' -and $ListId -in @($listA, $listB) -and $WebUrl -eq 'https://contoso.sharepoint.com/sites/a/sub'
        }
        Should -Invoke Remove-ReindexTableEntity -Times 2 -Exactly -ParameterFilter { $Table -eq 'ReindexWork' }
    }

    It 'does not reindex a second list when the run is paused after the first' {
        Mock Request-PnPReIndexList { $storedRun.Status = 'Paused' }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexList -Times 1 -Exactly
    }

    It 'resolves library names and URLs in preview without requesting reindexing' {
        $env:REINDEX_TEST_MODE = 'true'
        & $workerScript $null
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Get-PnPList -Times 2 -Exactly
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Preview' -and $ListId -in @($listA, $listB) -and $LibraryTitle -eq "Library $ListId" -and
            $LibraryUrl -eq "https://contoso.sharepoint.com/sites/a/sub/Lists/$ListId"
        }
    }

    It 'records missing preview lists as skipped rather than verified' {
        $storedRun.TestMode = $true
        Mock Get-PnPList { $null }
        & $workerScript $null
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Skipped' -and $Reason -eq 'ListNotFound'
        }
        Should -Invoke Set-ReindexSiteProgress -Times 0 -ParameterFilter { $Status -eq 'Preview' }
        Should -Invoke Request-PnPReIndexList -Times 0
    }

    It 'does not claim a verified preview when library metadata is unavailable' {
        $storedRun.TestMode = $true
        Mock Get-PnPList { @{ Id = $Identity; Title = ''; RootFolder = @{ ServerRelativeUrl = '' } } }
        { & $workerScript $null } | Should -Throw '*site failures*'
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter { $Status -eq 'Pending' -and $ErrorMessage }
        Should -Invoke Set-ReindexSiteProgress -Times 0 -ParameterFilter { $Status -eq 'Preview' }
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Remove-ReindexTableEntity -Times 0
    }

    It 'removes only the already-recorded list work without reindexing it' {
        Mock Get-ReindexSiteProgress {
            $row = @($workRows | Where-Object { $_.ListId -eq $ListId })[0].Clone()
            $row.Status = if ($ListId -eq $listA) { 'RequestAccepted' } else { 'Pending' }
            $row
        }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexList -Times 1 -Exactly -ParameterFilter { $Identity -eq [guid]$listB }
        Should -Invoke Remove-ReindexTableEntity -Times 2 -Exactly
    }

    It 'records deleted lists as skipped without requesting site reindex' {
        Mock Get-PnPList { $null }
        & $workerScript $null
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Skipped' -and $Reason -eq 'ListNotFound' -and $ListId
        }
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
    }

    It 'skips list work on read-only or archived sites' -ForEach @(
        @{ LockState = 'ReadOnly'; ArchiveStatus = 'NotArchived'; Reason = 'ReadOnly' }
        @{ LockState = 'Unlock'; ArchiveStatus = 'FullyArchived'; Reason = 'Archived' }
    ) {
        $expectedSkipReason = $Reason
        Mock Get-PnPTenantSite {
            @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; LockState = $LockState; ArchiveStatus = $ArchiveStatus }
        }
        & $workerScript $null
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Skipped' -and $Reason -eq $expectedSkipReason -and $ListId
        }
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Get-PnPList -Times 0
    }

    It 'records the fifth failure for each list without deleting other progress' {
        foreach ($row in $workRows) { $row.Attempts = 4 }
        Mock Request-PnPReIndexList { throw 'Repeated failure' }
        { & $workerScript $null } | Should -Throw '*site failures*'
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Failed' -and $Attempts -eq 5 -and $ListId -in @($listA, $listB)
        }
        Should -Invoke Remove-ReindexTableEntity -Times 2 -Exactly
    }

    It 'halts the tick on list throttling without counting an attempt or deleting work' {
        foreach ($row in $workRows) { $row.Attempts = 4 }
        Mock Request-PnPReIndexList {
            $exception = [Exception]::new('Throttled')
            $exception | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject]@{
                StatusCode = 429; Headers = @{ 'Retry-After' = '1200' }
            })
            throw $exception
        }
        $beforeBackoff = [DateTimeOffset]::UtcNow
        { & $workerScript $null } | Should -Throw '*throttled*'
        Should -Invoke Set-ReindexWorkerControl -Times 1 -Exactly -ParameterFilter {
            $Status -eq 'Backoff' -and $NotBeforeUtc -ge $beforeBackoff.AddSeconds(1200)
        }
        Should -Invoke Request-PnPReIndexList -Times 1 -Exactly
        Should -Invoke Set-ReindexSiteProgress -Times 1 -Exactly -ParameterFilter {
            $Status -eq 'Pending' -and $Attempts -eq 4 -and $ListId -eq $listA
        }
        Should -Invoke Set-ReindexTableEntity -Times 0
        Should -Invoke Remove-ReindexTableEntity -Times 0
    }

    It 'skips list-specific access denial only after confirming tenant access' {
        Mock Request-PnPReIndexList {
            throw [Net.Http.HttpRequestException]::new('Denied', $null, [Net.HttpStatusCode]::Forbidden)
        }
        & $workerScript $null
        Should -Invoke Get-PnPTenant -Times 3 -Exactly
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Skipped' -and $Reason -eq 'ListOrWebAccessDenied' -and $ListId
        }
        Should -Invoke Set-ReindexWorkerControl -Times 0
    }

    It 'retains a recorded accepted list outcome if work deletion fails' {
        Mock Remove-ReindexTableEntity { throw 'Storage unavailable' }
        { & $workerScript $null } | Should -Throw '*could not safely persist*'
        Should -Invoke Request-PnPReIndexList -Times 1 -Exactly
        Should -Invoke Set-ReindexSiteProgress -Times 1 -Exactly -ParameterFilter {
            $Status -eq 'RequestAccepted' -and $ListId -eq $listA
        }
        Should -Invoke Set-ReindexSiteProgress -Times 0 -ParameterFilter { $Status -in @('Pending', 'Failed') }
    }

    It 'retains the list identity and increments only its retry work row on failure' {
        Mock Request-PnPReIndexList { throw 'Temporary failure' }
        { & $workerScript $null } | Should -Throw '*site failures*'
        Should -Invoke Set-ReindexTableEntity -Times 2 -Exactly -ParameterFilter {
            $Table -eq 'ReindexWork' -and $Values.Attempts -eq 1 -and $Values.NotBeforeUtc -and $RowKey -in $workRows.RowKey
        }
        Should -Invoke Set-ReindexSiteProgress -Times 2 -Exactly -ParameterFilter {
            $Status -eq 'Pending' -and $ErrorMessage -eq 'Temporary failure' -and $ListId -in @($listA, $listB)
        }
        Should -Invoke Remove-ReindexTableEntity -Times 0
    }

    It 'never falls back to site reindex when a list target has an invalid identity' {
        $workRows[0].ListId = ''
        { & $workerScript $null } | Should -Throw '*ListId*'
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
    }

    It 'never broadens list work into a site request if the work and run types disagree' {
        $storedRun.TargetType = 'Site'
        { & $workerScript $null } | Should -Throw '*target type*'
        Should -Invoke Request-PnPReIndexList -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
    }

    It 'preserves site-level requests for runs without search' {
        $storedRun.TargetType = 'Site'
        $storedRun.Remove('SearchQuery')
        $storedRun.Remove('CollapseSpecification')
        $script:workRows = @(@{
            SiteUrl = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; Attempts = 0
            RowKey = Get-ReindexSiteKey 'https://contoso.sharepoint.com/sites/a'
        })
        Mock Get-ReindexSiteProgress { $row = $workRows[0].Clone(); $row.Status = 'Pending'; $row }
        & $workerScript $null
        Should -Invoke Request-PnPReIndexWeb -Times 1 -Exactly
        Should -Invoke Request-PnPReIndexList -Times 0
    }

    It 'keeps site-only previews read-free without submitting reindex requests' {
        $storedRun.TargetType = 'Site'
        $storedRun.TestMode = $true
        $script:workRows = @(@{
            SiteUrl = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; Attempts = 0
            RowKey = Get-ReindexSiteKey 'https://contoso.sharepoint.com/sites/a'
        })
        Mock Get-ReindexSiteProgress { $row = $workRows[0].Clone(); $row.Status = 'Pending'; $row }
        & $workerScript $null
        Should -Invoke Connect-PnPOnline -Times 0
        Should -Invoke Request-PnPReIndexWeb -Times 0
        Should -Invoke Set-ReindexSiteProgress -Times 1 -Exactly -ParameterFilter { $Status -eq 'Preview' }
    }

    It 'reports each list separately while counting the site once' {
        $rows = @($workRows | ForEach-Object { $row = $_.Clone(); $row.Status = 'RequestAccepted'; $row })
        $snapshot = Get-ReindexReportSnapshot -Run $storedRun -Sites $rows
        $snapshot.SelectedSites | Should -Be 1
        $snapshot.SelectedTargets | Should -Be 2
        $snapshot.CompletedTargets | Should -Be 2
        $content = New-ReindexReportContent -Run $storedRun -Snapshot $snapshot
        $csvRows = @($content.Csv | ConvertFrom-Csv)
        $csvRows.Count | Should -Be 2
        $csvRows.ListId | Should -Be (@($listA, $listB) | Sort-Object)
        $content.Html | Should -BeLike "*$listA*"
        $content.Html | Should -BeLike '*RefinableString08:*'
    }

    It 'retains legacy producer-only reports without blocking new asynchronous runs' {
        $legacyRun = $storedRun.Clone()
        $legacyRun.Remove('Status')
        $legacyRun.ProducerStatus = 'Queued'
        Mock Write-Warning -ModuleName Reindex.Report {}
        Test-ReindexReportDue -Run $legacyRun | Should -BeFalse
        Should -Invoke Write-Warning -ModuleName Reindex.Report -Times 1 -Exactly -ParameterFilter {
            $Message -like "*$($storedRun.RowKey)*existing reports are retained*"
        }
    }

    It 'publishes a compact dashboard summary with the same target counts as the reports' {
        $rows = @($workRows | ForEach-Object { $row = $_.Clone(); $row.Status = 'RequestAccepted'; $row })
        $rows[1].Status = 'Pending'
        $snapshot = Get-ReindexReportSnapshot -Run $storedRun -Sites $rows
        $content = New-ReindexReportContent -Run $storedRun -Snapshot $snapshot
        $summary = $content.Summary | ConvertFrom-Json
        $summary.schemaVersion | Should -Be 1
        $summary.runId | Should -Be $storedRun.RowKey
        $summary.selectedSites | Should -Be 1
        $summary.selectedTargets | Should -Be 2
        $summary.completedTargets | Should -Be 1
        $summary.counts.RequestAccepted | Should -Be 1
        $summary.counts.Pending | Should -Be 1
        $summary.totalKnown | Should -BeTrue
        ([DateTimeOffset]$summary.generatedUtc).ToUniversalTime() |
            Should -Be ([DateTimeOffset]::Parse($snapshot.GeneratedUtc).ToUniversalTime())
        $summary.publicationIntervalSeconds | Should -Be 300
        $summary.PSObject.Properties.Name | Should -Not -Contain 'Sites'
    }

    It 'distinguishes discovering, paused and preview runs in the dashboard summary' {
        $storedRun.Status = 'Discovering'
        $storedRun.TestMode = $true
        $content = New-ReindexReportContent -Run $storedRun -Snapshot (Get-ReindexReportSnapshot -Run $storedRun -Sites @())
        $summary = $content.Summary | ConvertFrom-Json
        $summary.totalKnown | Should -BeFalse
        $summary.testMode | Should -BeTrue
        $summary.status | Should -Be 'Discovering'
        $storedRun.Status = 'Paused'
        $storedRun.StatusError = 'Operator paused processing'
        $content = New-ReindexReportContent -Run $storedRun -Snapshot (Get-ReindexReportSnapshot -Run $storedRun -Sites @())
        $summary = $content.Summary | ConvertFrom-Json
        $summary.status | Should -Be 'Paused'
        $summary.totalKnown | Should -BeTrue
        $summary.error | Should -Be 'Operator paused processing'
    }

    It 'does not hide a malformed asynchronous record without a run status' {
        $storedRun.Remove('Status')
        Mock Write-Warning -ModuleName Reindex.Report {}
        { Test-ReindexReportDue -Run $storedRun } | Should -Throw '*Status*'
        Should -Invoke Write-Warning -ModuleName Reindex.Report -Times 0
    }

    It 'uses target count rather than site count to throttle large list reports' {
        $storedRun.ReportVersion = 'new'
        $storedRun.ReportPublishedVersion = 'old'
        $storedRun.ReportRunStatus = 'Running'
        $storedRun.SelectedSites = 1
        $storedRun.SelectedTargets = 5001
        $storedRun.ReportPublishedUtc = [DateTimeOffset]::UtcNow.ToString('o')
        Test-ReindexReportDue -Run $storedRun | Should -BeFalse
        $storedRun.Status = 'Completed'
        Test-ReindexReportDue -Run $storedRun | Should -BeTrue
    }

    It 'includes clickable library URLs and protects library titles in preview reports' {
        $storedRun.TestMode = $true
        $rows = @($workRows | ForEach-Object {
            $row = $_.Clone()
            $row.Status = 'Preview'
            $row.LibraryTitle = '=HYPERLINK("test") <script>alert(1)</script>'
            $row.LibraryUrl = "$($_.WebUrl)/Shared%20Documents"
            $row
        })
        $content = New-ReindexReportContent -Run $storedRun -Snapshot (Get-ReindexReportSnapshot -Run $storedRun -Sites $rows)
        $csvRows = @($content.Csv | ConvertFrom-Csv)
        $csvRows[0].LibraryTitle | Should -BeLike "'=HYPERLINK*"
        $csvRows[0].LibraryUrl | Should -Be 'https://contoso.sharepoint.com/sites/a/sub/Shared%20Documents'
        $content.Html | Should -BeLike '*<a href="https://contoso.sharepoint.com/sites/a/sub/Shared%20Documents">*'
        $content.Html | Should -BeLike '*Preview run: no reindex requests*'
        $content.Html | Should -Not -BeLike '*<script>*'
        $content.Html | Should -BeLike '*&lt;script&gt;*'
    }

    It 'shows preview libraries in capped HTML and keeps every library in CSV' {
        $storedRun.TestMode = $true
        $rows = @(foreach ($i in 1..501) {
            @{
                SiteUrl = 'https://contoso.sharepoint.com/sites/a'; WebUrl = 'https://contoso.sharepoint.com/sites/a'
                ListId = "00000000-0000-0000-0000-$($i.ToString('000000000000'))"
                TargetType = 'List'; LibraryTitle = "Library $i"; Status = 'Preview'
            }
        })
        $content = New-ReindexReportContent -Run $storedRun -Snapshot (Get-ReindexReportSnapshot -Run $storedRun -Sites $rows)
        ([regex]::Matches($content.Html, '<tr>').Count - 1) | Should -Be 500
        @($content.Csv | ConvertFrom-Csv).Count | Should -Be 501
        $content.Html | Should -BeLike '*Showing 500 of 501 matched targets*'
        $content.Html | Should -BeLike '*download the CSV for every target*'
    }

    It 'refuses to create clickable links outside the owning web' {
        $row = $workRows[0].Clone()
        $row.Status = 'Preview'
        $row.LibraryUrl = 'https://evil.example/library'
        $snapshot = Get-ReindexReportSnapshot -Run $storedRun -Sites @($row)
        { New-ReindexReportContent -Run $storedRun -Snapshot $snapshot } | Should -Throw '*HTTPS library/folder URL*'
        $row.LibraryUrl = 'https://contoso.sharepoint.com/sites/other/Documents'
        { New-ReindexReportContent -Run $storedRun -Snapshot $snapshot } | Should -Throw '*outside its owning web*'
    }
}
