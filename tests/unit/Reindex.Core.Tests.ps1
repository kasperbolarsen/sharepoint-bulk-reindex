BeforeAll {
    Import-Module "$PSScriptRoot\..\..\src\functions\Shared\Reindex.Core.psm1" -Force
}

Describe 'Library preview metadata' {
    It 'builds a clickable library URL from the owning web and root folder, including special characters' {
        $metadata = Get-ReindexLibraryMetadata -WebUrl 'https://contoso.sharepoint.com/sites/a/sub' -List @{
            Title = 'Project documents'
            RootFolder = @{ ServerRelativeUrl = '/sites/a/sub/Project documents #1' }
        }
        $metadata.LibraryTitle | Should -Be 'Project documents'
        $metadata.LibraryUrl | Should -Be 'https://contoso.sharepoint.com/sites/a/sub/Project%20documents%20%231'
    }

    It 'does not return success-shaped metadata for missing or unsafe folder paths' -ForEach @(
        @{ Path = '' }
        @{ Path = 'https://evil.example/library' }
        @{ Path = '//evil.example/library' }
        @{ Path = '/sites/a/other/Documents' }
        @{ Path = '/sites/a/sub/../other/Documents' }
    ) {
        { Get-ReindexLibraryMetadata -WebUrl 'https://contoso.sharepoint.com/sites/a/sub' -List @{
            Title = 'Documents'; RootFolder = @{ ServerRelativeUrl = $Path }
        } } | Should -Throw
    }
}

Describe 'Site selection' {
    It 'excludes the tenant content-storage URL namespace without excluding similarly named sites' {
        $sites = @(
            @{ Url = 'https://contoso.sharepoint.com/contentstorage'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/contentstorage/container'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/contentstorage-other'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/sites/alpha'; Template = 'STS#3' }
        )
        $result = @(Get-ReindexSiteSelection -Sites $sites -TenantHost 'contoso.sharepoint.com' `
            -IncludePattern '.' -WarningAction SilentlyContinue)
        $result.Count | Should -Be 2
        $result.Url | Should -Contain 'https://contoso.sharepoint.com/contentstorage-other'
        $result.Url | Should -Contain 'https://contoso.sharepoint.com/sites/alpha'
    }

    It 'applies inclusion and exclusion and removes duplicate URLs' {
        $sites = @(
            @{ Url = 'https://contoso.sharepoint.com/sites/alpha'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/sites/ALPHA/'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/sites/beta'; Template = 'STS#3' }
            @{ Url = 'https://contoso.sharepoint.com/teams/gamma'; Template = 'STS#3' }
        )
        $result = @(Get-ReindexSiteSelection -Sites $sites -TenantHost 'contoso.sharepoint.com' `
            -IncludePattern '/sites/' -ExcludePattern '/beta$')
        $result.Count | Should -Be 1
        $result[0].Url | Should -Be 'https://contoso.sharepoint.com/sites/alpha'
    }

    It 'rejects unexpected hosts and unsafe URL forms' -ForEach @(
        @{ Url = 'https://evil.example/sites/alpha' }
        @{ Url = 'http://contoso.sharepoint.com/sites/alpha' }
        @{ Url = 'https://contoso.sharepoint.com/sites/alpha?x=1' }
        @{ Url = 'https://contoso.sharepoint.com:444/sites/alpha' }
    ) {
        { Get-ReindexSiteSelection -Sites @(@{ Url = $Url; Template = 'STS#3' }) -TenantHost 'contoso.sharepoint.com' -IncludePattern '.' } |
            Should -Throw
    }

    It 'selects all matching sites without an implicit count cap' {
        $sites = @(1..101 | ForEach-Object {
            @{ Url = "https://contoso.sharepoint.com/sites/site$_"; Template = 'STS#3' }
        })
        $result = @(Get-ReindexSiteSelection -Sites $sites -TenantHost 'contoso.sharepoint.com' -IncludePattern '.')
        $result.Count | Should -Be 101
    }

    It 'excludes redirect sites while retaining team channel sites' {
        $sites = @(
            @{ Url = 'https://contoso.sharepoint.com/sites/old'; Template = 'RedirectSite#0' }
            @{ Url = 'https://contoso.sharepoint.com/sites/team-channel'; Template = 'TEAMCHANNEL#0' }
        )
        $result = @(Get-ReindexSiteSelection -Sites $sites -TenantHost 'contoso.sharepoint.com' -IncludePattern '/sites/')
        $result.Count | Should -Be 1
        $result[0].Url | Should -Be 'https://contoso.sharepoint.com/sites/team-channel'
    }

    It 'fails if the site template is unavailable' {
        { Get-ReindexSiteSelection -Sites @(@{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = '' }) `
            -TenantHost 'contoso.sharepoint.com' -IncludePattern '.' } | Should -Throw '*without a template*'
    }

    It 'excludes the tenant OneDrive host root and personal sites without failing discovery' {
        $sites = @(
            @{ Url = 'https://contoso-my.sharepoint.com/'; Template = 'SPSMSITEHOST#0' }
            @{ Url = 'https://contoso-my.sharepoint.com/personal/test'; Template = 'SPSPERS#10' }
            @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3' }
        )
        $result = @(Get-ReindexSiteSelection -Sites $sites -TenantHost 'contoso.sharepoint.com' `
            -IncludePattern '.' -WarningAction SilentlyContinue)
        $result.Count | Should -Be 1
        $result[0].Url | Should -Be 'https://contoso.sharepoint.com/sites/a'
    }
}

Describe 'Run state and deduplication' {
    It 'accepts valid pause, resume, and stop transitions' {
        Get-ReindexRunTransition -CurrentStatus Running -Action Pause | Should -Be 'Paused'
        Get-ReindexRunTransition -CurrentStatus Paused -Action Resume | Should -Be 'Running'
        Get-ReindexRunTransition -CurrentStatus Paused -Action Stop | Should -Be 'Stopped'
    }

    It 'rejects changes to finished runs' {
        { Get-ReindexRunTransition -CurrentStatus Completed -Action Resume } | Should -Throw
    }

    It 'uses the same key for URL casing and trailing slash differences' {
        Get-ReindexSiteKey 'https://contoso.sharepoint.com/sites/A/' |
            Should -Be (Get-ReindexSiteKey 'https://contoso.sharepoint.com/sites/a')
    }
}

Describe 'Failure classification' {
    It 'classifies known conditions' -ForEach @(
        @{ Code = 429; Archived = $false; Expected = 'Transient' }
        @{ Code = 503; Archived = $false; Expected = 'Transient' }
        @{ Code = 403; Archived = $false; Expected = 'Inaccessible' }
        @{ Code = 404; Archived = $true; Expected = 'Archived' }
        @{ Code = 400; Archived = $false; Expected = 'Unknown' }
    ) {
        Get-ReindexFailureKind -HttpStatusCode $Code -IsArchived $Archived | Should -Be $Expected
    }

    Describe 'Current site eligibility' {
        It 'does not reindex locked or archived sites' -ForEach @(
            @{ Lock = 'ReadOnly'; Archive = 'NotArchived'; Expected = 'ReadOnly' }
            @{ Lock = 'NoAccess'; Archive = 'NotArchived'; Expected = 'NoAccess' }
            @{ Lock = 'Unlock'; Archive = 'RecentlyArchived'; Expected = 'Archived' }
            @{ Lock = 'Unlock'; Archive = 'FullyArchived'; Expected = 'Archived' }
            @{ Lock = 'Unlock'; Archive = 'Reactivating'; Expected = 'Archived' }
        ) {
            $site = @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; LockState = $Lock; ArchiveStatus = $Archive }
            Get-ReindexSiteDisposition -Site $site -RequestedUrl $site.Url | Should -Be $Expected
        }

        It 'does not follow renamed site URLs' {
            $site = @{ Url = 'https://contoso.sharepoint.com/sites/new'; Template = 'STS#3' }
            Get-ReindexSiteDisposition -Site $site -RequestedUrl 'https://contoso.sharepoint.com/sites/old' |
                Should -Be 'RenamedOrRedirected'
        }

        It 'fails closed if current archive status is unavailable' {
            $site = @{ Url = 'https://contoso.sharepoint.com/sites/a'; Template = 'STS#3'; LockState = 'Unlock'; ArchiveStatus = '' }
            { Get-ReindexSiteDisposition -Site $site -RequestedUrl $site.Url } | Should -Throw '*archive status*'
        }
    }

    Describe 'SharePoint error and retry metadata' {
        It 'preserves HTTP status and Retry-After from a wrapped exception' {
            $inner = [Exception]::new('Throttled')
            $inner | Add-Member -NotePropertyName Response -NotePropertyValue ([pscustomobject] @{
                StatusCode = 429; Headers = @{ 'Retry-After' = '1200' }
            })
            $outer = [Exception]::new('PnP request failed', $inner)
            $errorRecord = [System.Management.Automation.ErrorRecord]::new($outer, 'test', 'NotSpecified', $null)
            $info = Get-ReindexErrorInfo $errorRecord
            $info.StatusCode | Should -Be 429
            $info.RetryAfter | Should -Be '1200'
        }

        It 'recognizes CSOM access-denied errors' {
            $exception = [Exception]::new('Access denied')
            $exception | Add-Member -NotePropertyName ServerErrorCode -NotePropertyValue (-2147024891)
            $errorRecord = [System.Management.Automation.ErrorRecord]::new($exception, 'test', 'NotSpecified', $null)
            (Get-ReindexErrorInfo $errorRecord).AuthenticationFailure | Should -BeTrue
        }

        It 'reads Retry-After from .NET HTTP response headers' {
            $response = [Net.Http.HttpResponseMessage]::new([Net.HttpStatusCode]::ServiceUnavailable)
            try {
                $response.Headers.RetryAfter = [Net.Http.Headers.RetryConditionHeaderValue]::new([TimeSpan]::FromMinutes(30))
                $exception = [Exception]::new('Service unavailable')
                $exception | Add-Member -NotePropertyName Response -NotePropertyValue $response
                $errorRecord = [System.Management.Automation.ErrorRecord]::new($exception, 'test', 'NotSpecified', $null)
                $info = Get-ReindexErrorInfo $errorRecord
                $info.StatusCode | Should -Be 503
                $info.RetryAfter | Should -Be '1800'
            } finally {
                $response.Dispose()
            }
        }

        It 'honors both delta-seconds and HTTP-date Retry-After values' {
            $now = [DateTimeOffset]::Parse('2026-11-28T12:00:00Z')
            Get-ReindexRetryTime -RetryAfter '1200' -Now $now | Should -Be $now.AddMinutes(20)
            Get-ReindexRetryTime -RetryAfter 'Sat, 28 Nov 2026 12:30:00 GMT' -Now $now | Should -Be $now.AddMinutes(30)
        }

        It 'backs off exponentially when the server provides no retry delay' {
            $now = [DateTimeOffset]::Parse('2026-11-28T12:00:00Z')
            $first = Get-ReindexRetryTime -Attempt 1 -Now $now
            $later = Get-ReindexRetryTime -Attempt 4 -Now $now
            ($later - $now).TotalSeconds | Should -BeGreaterThan ($first - $now).TotalSeconds
            Get-ReindexRetryTime -Attempt 100 -Now $now | Should -Be $now.AddHours(1)
    }

    It 'falls back explicitly when Retry-After exceeds the timestamp range' {
            $now = [DateTimeOffset]::Parse('2026-11-28T12:00:00Z')
            Mock Write-Warning {} -ModuleName Reindex.Core
            Get-ReindexRetryTime -RetryAfter '9223372036854775807' -Now $now | Should -Be $now.AddMinutes(1)
            Should -Invoke Write-Warning -Times 1 -Exactly -ModuleName Reindex.Core
        }
    }
}
