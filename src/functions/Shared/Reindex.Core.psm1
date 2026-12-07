Set-StrictMode -Version Latest

function Test-ReindexContentStorageUrl {
    param([Parameter(Mandatory)][uri] $Uri, [Parameter(Mandatory)][string] $TenantHost)

    return $Uri.IsAbsoluteUri -and $Uri.Scheme -eq 'https' -and $Uri.Host -ieq $TenantHost -and
        $Uri.IsDefaultPort -and -not $Uri.UserInfo -and -not $Uri.Query -and -not $Uri.Fragment -and
        ($Uri.AbsolutePath -ieq '/contentstorage' -or
            $Uri.AbsolutePath.StartsWith('/contentstorage/', [StringComparison]::OrdinalIgnoreCase))
}

function Get-ReindexSiteSelection {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]] $Sites,

        [Parameter(Mandatory)]
        [string] $TenantHost,

        [Parameter(Mandatory)]
        [string] $IncludePattern,

        [string] $ExcludePattern
    )

    if ([string]::IsNullOrWhiteSpace($IncludePattern)) {
        throw 'An explicit site inclusion pattern is required.'
    }

    $include = [regex]::new($IncludePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromSeconds(1))
    $exclude = if ([string]::IsNullOrWhiteSpace($ExcludePattern)) {
        $null
    } else {
        [regex]::new($ExcludePattern, [System.Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromSeconds(1))
    }

    $seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $selected = [System.Collections.Generic.List[object]]::new()
    foreach ($site in $Sites) {
        if ([string]::IsNullOrWhiteSpace([string] $site.Template)) {
            throw 'Discovery returned a site without a template.'
        }
        if ($site.Template -eq 'RedirectSite#0') {
            continue
        }

        $url = [string] $site.Url
        $uri = $null
        if (-not [uri]::TryCreate($url, [UriKind]::Absolute, [ref] $uri) -or
            $uri.Scheme -ne 'https' -or
            -not $uri.IsDefaultPort -or
            $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
            throw "Discovery returned an invalid or unexpected site URL: $url"
        }

        $oneDriveHost = $TenantHost -replace '^([^.]+)\.', '$1-my.'
        if ($uri.Host -ieq $oneDriveHost) {
            Write-Warning "Excluded OneDrive site from selection: $url"
            continue
        }
        if ($uri.Host -ine $TenantHost) {
            throw "Discovery returned an invalid or unexpected site URL: $url"
        }
        if (Test-ReindexContentStorageUrl -Uri $uri -TenantHost $TenantHost) {
            Write-Warning "Excluded SharePoint content storage site from selection: $url"
            continue
        }

        $normalized = $uri.AbsoluteUri.TrimEnd('/')
        if (-not $include.IsMatch($normalized) -or
            ($null -ne $exclude -and $exclude.IsMatch($normalized)) -or
            -not $seen.Add($normalized)) {
            continue
        }

        $selected.Add($site)
    }
    return $selected.ToArray()
}

function Get-ReindexSiteKey {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Url)

    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Url.TrimEnd('/').ToLowerInvariant())
    return [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}

function Get-ReindexTargetKey {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $SiteUrl, [string] $WebUrl, [string] $ListId)

    if ([string]::IsNullOrWhiteSpace($ListId)) { return Get-ReindexSiteKey $SiteUrl }
    $id = [guid]::Empty
    if (-not [guid]::TryParse($ListId, [ref]$id) -or $id -eq [guid]::Empty -or
        [string]::IsNullOrWhiteSpace($WebUrl)) {
        throw 'A list target requires an owning web URL and a nonempty list GUID.'
    }
    $value = "$($WebUrl.TrimEnd('/').ToLowerInvariant())|$($id.ToString())"
    return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($value))).ToLowerInvariant()
}

function Get-ReindexLibraryMetadata {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $List, [Parameter(Mandatory)][string] $WebUrl)

    $title = [string]$List.Title
    $path = [string]$List.RootFolder.ServerRelativeUrl
    if ([string]::IsNullOrWhiteSpace($title) -or [string]::IsNullOrWhiteSpace($path) -or
        -not $path.StartsWith('/') -or $path.StartsWith('//') -or $path.Contains('\')) {
        throw 'List metadata is missing a title or valid server-relative library URL.'
    }
    $web = [uri]$WebUrl
    $encodedPath = ($path.Split('/') | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $url = [uri]::new($web.GetLeftPart([UriPartial]::Authority) + $encodedPath)
    if (-not $url.AbsoluteUri.StartsWith($web.AbsoluteUri.TrimEnd('/') + '/', [StringComparison]::OrdinalIgnoreCase)) {
        throw 'List metadata returned a library URL outside its owning web.'
    }
    return @{ LibraryTitle = $title; LibraryUrl = $url.AbsoluteUri }
}

function ConvertTo-ReindexCsvCell {
    param([string] $Value)
    if ($Value -match '^\s*[=+\-@]' -or $Value -match '^[\t\r\n]') { return "'$Value" }
    return $Value
}

function Get-ReindexRunTransition {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Requested', 'Discovering', 'Running', 'Paused', 'Stopped', 'Completed', 'Failed')]
        [string] $CurrentStatus,

        [Parameter(Mandatory)]
        [ValidateSet('Pause', 'Resume', 'Stop')]
        [string] $Action
    )

    switch ("$CurrentStatus/$Action") {
        'Running/Pause' { return 'Paused' }
        'Paused/Resume' { return 'Running' }
        { $_ -in @('Requested/Stop', 'Discovering/Stop', 'Running/Stop', 'Paused/Stop') } { return 'Stopped' }
        default { throw "Cannot $Action a run in state $CurrentStatus." }
    }
}

function Get-ReindexSiteCandidates {
    <#
    Returns the URLs that could be the site collection containing a library or
    folder URL, most specific first, so each can be checked with an exact lookup.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Destination)

    $uri = [uri]$Destination
    $segments = @($uri.AbsolutePath.Trim('/').Split('/') | Where-Object { $_ })
    $root = "$($uri.Scheme)://$($uri.Host)"
    $candidates = for ($count = $segments.Count - 1; $count -ge 1; $count--) {
        "$root/$($segments[0..($count - 1)] -join '/')"
    }
    return @($candidates) + "$root/"
}

function Get-ReindexFailureKind {
    [CmdletBinding()]
    param(
        [Nullable[int]] $HttpStatusCode,
        [bool] $IsArchived = $false
    )

    if ($IsArchived) { return 'Archived' }
    if ($HttpStatusCode -in @(401, 403, 404)) { return 'Inaccessible' }
    if ($HttpStatusCode -in @(408, 429, 500, 502, 503, 504)) { return 'Transient' }
    return 'Unknown'
}

function Get-ReindexSiteDisposition {
    [CmdletBinding()]
    param([Parameter(Mandatory)][object] $Site, [Parameter(Mandatory)][string] $RequestedUrl)

    if ([string]::IsNullOrWhiteSpace([string] $Site.Url)) { throw 'Current site URL is unavailable.' }
    if ((Get-ReindexSiteKey $Site.Url) -ne (Get-ReindexSiteKey $RequestedUrl) -or $Site.Template -eq 'RedirectSite#0') {
        return 'RenamedOrRedirected'
    }
    switch ([string] $Site.ArchiveStatus) {
        'NotArchived' {}
        { $_ -in @('RecentlyArchived', 'FullyArchived', 'Reactivating') } { return 'Archived' }
        default { throw "Unknown or unavailable archive status: $($Site.ArchiveStatus)" }
    }
    switch ([string] $Site.LockState) {
        'Unlock' { return 'Eligible' }
        'ReadOnly' { return 'ReadOnly' }
        'NoAccess' { return 'NoAccess' }
        default { throw "Unknown or unavailable lock state: $($Site.LockState)" }
    }
}

function Get-ReindexErrorInfo {
    [CmdletBinding()]
    param([Parameter(Mandatory)][System.Management.Automation.ErrorRecord] $ErrorRecord)

    $status = $null
    $retryAfter = $null
    $authenticationFailure = $false
    for ($exception = $ErrorRecord.Exception; $null -ne $exception; $exception = $exception.InnerException) {
        if ($null -ne $exception.PSObject.Properties['StatusCode'] -and $null -ne $exception.StatusCode) {
            $status = [int] $exception.StatusCode
        }
        if ($null -ne $exception.PSObject.Properties['ServerErrorCode']) {
            switch ($exception.ServerErrorCode) {
                -2147024891 { $status = 403 }
                -2147024894 { $status = 404 }
            }
        }
        if ($null -ne $exception.PSObject.Properties['ErrorCode'] -and
            $exception.ErrorCode -in @('invalid_client', 'unauthorized_client', 'invalid_grant', 'interaction_required')) {
            $authenticationFailure = $true
        }
        if ($null -ne $exception.PSObject.Properties['Response'] -and $null -ne $exception.Response) {
            $response = $exception.Response
            if ($null -ne $response.PSObject.Properties['StatusCode']) { $status = [int] $response.StatusCode }
            if ($null -ne $response.PSObject.Properties['Headers']) {
                if ($response.Headers -is [System.Net.Http.Headers.HttpResponseHeaders]) {
                    $values = $null
                    if ($response.Headers.TryGetValues('Retry-After', [ref] $values)) {
                        $retryAfter = @($values)[0]
                    }
                } else {
                    $header = [string] $response.Headers['Retry-After']
                    if (-not [string]::IsNullOrWhiteSpace($header)) { $retryAfter = $header }
                }
            }
        }
    }
    return @{
        StatusCode = $status
        RetryAfter = $retryAfter
        AuthenticationFailure = ($authenticationFailure -or $status -in @(401, 403))
    }
}

function Get-ReindexRetryTime {
    [CmdletBinding()]
    param(
        [string] $RetryAfter,
        [ValidateRange(1, 2147483647)][int] $Attempt = 1,
        [DateTimeOffset] $Now = [DateTimeOffset]::UtcNow
    )

    $fallback = $Now.AddSeconds([Math]::Min(3600, 60 * [Math]::Pow(2, [Math]::Min($Attempt - 1, 6))))
    if ([string]::IsNullOrWhiteSpace($RetryAfter)) { return $fallback }
    $seconds = 0L
    if ([long]::TryParse($RetryAfter, [ref] $seconds) -and $seconds -ge 0 -and
        $seconds -le ([DateTimeOffset]::MaxValue - $Now).TotalSeconds) {
        return $Now.AddSeconds($seconds)
    }
    $date = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($RetryAfter, [Globalization.CultureInfo]::InvariantCulture,
        [Globalization.DateTimeStyles]::AssumeUniversal, [ref] $date)) {
        if ($date -gt $Now) { return $date }
        return $fallback
    }
    Write-Warning 'Invalid Retry-After header; using exponential backoff.'
    return $fallback
}

function Get-ReindexReportDestination {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string] $Url, [Parameter(Mandatory)][string] $TenantHost)

    $uri = $null
    if (-not [uri]::TryCreate($Url, [UriKind]::Absolute, [ref] $uri) -or
        $uri.Scheme -ne 'https' -or $uri.Host -ine $TenantHost -or
        -not $uri.IsDefaultPort -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or
        $uri.AbsolutePath -eq '/') {
        throw 'ReportDestinationUrl must be an HTTPS library/folder URL in the configured tenant, without credentials, a custom port, query, or fragment.'
    }
    return $uri.AbsoluteUri.TrimEnd('/')
}

Export-ModuleMember -Function Test-ReindexContentStorageUrl, Get-ReindexSiteSelection, Get-ReindexSiteKey, Get-ReindexTargetKey, Get-ReindexLibraryMetadata, ConvertTo-ReindexCsvCell, Get-ReindexRunTransition, Get-ReindexSiteCandidates, Get-ReindexFailureKind, Get-ReindexSiteDisposition, Get-ReindexErrorInfo, Get-ReindexRetryTime, Get-ReindexReportDestination
