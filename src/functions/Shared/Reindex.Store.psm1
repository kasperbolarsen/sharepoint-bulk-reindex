Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop

$script:TerminalSiteStatuses = @('RequestAccepted', 'Skipped', 'Failed', 'Preview')

function Get-ReindexTableHeaders {
    param([hashtable] $Client)
    return @{
        Authorization = "Bearer $($Client.AccessToken)"
        'x-ms-version' = '2023-11-03'
        'x-ms-date' = [DateTime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
        Accept = 'application/json;odata=nometadata'
        DataServiceVersion = '3.0'
        MaxDataServiceVersion = '3.0;NetFx'
    }
}

function Get-ReindexTableEndpoint {
    param([hashtable] $Client)
    return $Client.Endpoint -replace '\.queue\.', '.table.'
}

function Get-ReindexEntityUri {
    param([hashtable] $Client, [string] $Table, [string] $PartitionKey, [string] $RowKey)
    $partition = [uri]::EscapeDataString($PartitionKey.Replace("'", "''"))
    $row = [uri]::EscapeDataString($RowKey.Replace("'", "''"))
    return "$(Get-ReindexTableEndpoint $Client)/$Table(PartitionKey='$partition',RowKey='$row')"
}

function Get-ReindexHttpStatus {
    param([System.Management.Automation.ErrorRecord] $ErrorRecord)
    $response = $ErrorRecord.Exception.PSObject.Properties['Response']
    if ($null -ne $response -and $null -ne $response.Value) { return [int]$response.Value.StatusCode }
    return 0
}

function Get-ReindexTableEntity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $PartitionKey,
        [Parameter(Mandatory)][string] $RowKey
    )

    $response = Invoke-WebRequest -Uri (Get-ReindexEntityUri $Client $Table $PartitionKey $RowKey) `
        -Headers (Get-ReindexTableHeaders $Client) -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop
    if ($response.StatusCode -eq 404) {
        $body = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if ($body.ContainsKey('odata.error') -and $body['odata.error'].code -eq 'ResourceNotFound') { return $null }
    }
    if ($response.StatusCode -ne 200) {
        throw "$Table entity lookup failed with HTTP $($response.StatusCode)."
    }
    $entity = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
    $headers = $response.PSObject.Properties['Headers']
    $etag = if ($headers -and $headers.Value -and $headers.Value['ETag']) { @($headers.Value['ETag'])[0] } else { '' }
    $entity.ETag = [string]$etag
    return $entity
}

function Set-ReindexTableEntity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $PartitionKey,
        [Parameter(Mandatory)][string] $RowKey,
        [Parameter(Mandatory)][hashtable] $Values,
        [ValidateSet('Put', 'Merge')][string] $Method = 'Merge',
        # Optimistic concurrency: the update fails if the entity changed since it was read.
        [string] $IfMatch
    )

    $body = $Values.Clone()
    foreach ($name in @('ETag', 'Timestamp', 'odata.etag')) { $body.Remove($name) }
    $body.PartitionKey = $PartitionKey
    $body.RowKey = $RowKey
    $headers = Get-ReindexTableHeaders $Client
    if ($PSBoundParameters.ContainsKey('IfMatch')) {
        if ([string]::IsNullOrWhiteSpace($IfMatch)) { throw 'A nonempty ETag is required for a conditional update.' }
        $headers['If-Match'] = $IfMatch
    }
    try {
        Invoke-RestMethod -Method $Method -Uri (Get-ReindexEntityUri $Client $Table $PartitionKey $RowKey) `
            -Headers $headers -ContentType application/json `
            -Body ($body | ConvertTo-Json -Compress -Depth 5) -TimeoutSec 30 -ErrorAction Stop | Out-Null
    } catch {
        if ($IfMatch -and (Get-ReindexHttpStatus $_) -in @(404, 412)) {
            throw [InvalidOperationException]::new("Concurrency conflict: $Table entity changed or was removed.")
        }
        throw
    }
}

function Remove-ReindexTableEntity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $PartitionKey,
        [Parameter(Mandatory)][string] $RowKey
    )

    $headers = Get-ReindexTableHeaders $Client
    $headers['If-Match'] = '*'
    $response = Invoke-WebRequest -Method Delete -Uri (Get-ReindexEntityUri $Client $Table $PartitionKey $RowKey) `
        -Headers $headers -SkipHttpErrorCheck -TimeoutSec 30 -ErrorAction Stop
    if ($response.StatusCode -eq 204) { return }
    if ($response.StatusCode -eq 404 -and $response.Content -match '"ResourceNotFound"') { return }
    throw "$Table entity delete failed with HTTP $($response.StatusCode)."
}

function Get-ReindexTableEntities {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $Filter,
        # Stops after this many entities; 0 returns every match.
        [ValidateRange(0, 1000000)][int] $Top = 0
    )

    $base = "$(Get-ReindexTableEndpoint $Client)/$Table()?`$filter=$([uri]::EscapeDataString($Filter))"
    $next = ''
    $returned = 0
    do {
        $page = if ($Top -gt 0) { "&`$top=$([Math]::Min(1000, $Top - $returned))" } else { '' }
        $response = Invoke-WebRequest -Uri "$base$page$next" -Headers (Get-ReindexTableHeaders $Client) `
            -TimeoutSec 30 -ErrorAction Stop
        $body = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if (-not $body.ContainsKey('value')) { throw "$Table query returned an invalid response." }
        foreach ($entity in $body.value) {
            Write-Output $entity
            $returned++
        }
        if ($Top -gt 0 -and $returned -ge $Top) { return }
        $partition = $response.Headers['x-ms-continuation-NextPartitionKey'] -join ''
        $row = $response.Headers['x-ms-continuation-NextRowKey'] -join ''
        $next = ''
        if ($partition -or $row) {
            $next = "&NextPartitionKey=$([uri]::EscapeDataString($partition))&NextRowKey=$([uri]::EscapeDataString($row))"
        }
    } while ($next)
}

function Set-ReindexTableEntityBatch {
    <#
    Upserts entities of one partition as entity group transactions of at most
    100 operations, so large registrations need one request per 100 entities.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $PartitionKey,
        [Parameter(Mandatory)][AllowEmptyCollection()][hashtable[]] $Entities
    )

    for ($offset = 0; $offset -lt $Entities.Count; $offset += 100) {
        $chunk = $Entities[$offset..([Math]::Min($offset + 100, $Entities.Count) - 1)]
        $batch = "batch_$([guid]::NewGuid())"
        $changeset = "changeset_$([guid]::NewGuid())"
        $text = [Text.StringBuilder]::new()
        [void]$text.Append("--$batch`r`nContent-Type: multipart/mixed; boundary=$changeset`r`n`r`n")
        foreach ($entity in $chunk) {
            $body = $entity.Clone()
            $body.PartitionKey = $PartitionKey
            [void]$text.Append("--$changeset`r`nContent-Type: application/http`r`nContent-Transfer-Encoding: binary`r`n`r`n")
            [void]$text.Append("PUT $(Get-ReindexEntityUri $Client $Table $PartitionKey $entity.RowKey) HTTP/1.1`r`n")
            [void]$text.Append("Content-Type: application/json`r`nAccept: application/json;odata=nometadata`r`nDataServiceVersion: 3.0`r`n`r`n")
            [void]$text.Append(($body | ConvertTo-Json -Compress -Depth 5))
            [void]$text.Append("`r`n")
        }
        [void]$text.Append("--$changeset--`r`n--$batch--`r`n")
        $response = Invoke-WebRequest -Method Post -Uri "$(Get-ReindexTableEndpoint $Client)/`$batch" `
            -Headers (Get-ReindexTableHeaders $Client) -ContentType "multipart/mixed; boundary=$batch" `
            -Body ([Text.Encoding]::UTF8.GetBytes($text.ToString())) -SkipHttpErrorCheck -TimeoutSec 60 -ErrorAction Stop
        $content = if ($response.Content -is [byte[]]) { [Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
        $statuses = @([regex]::Matches($content, 'HTTP/1\.1 (\d{3})') | ForEach-Object { [int]$_.Groups[1].Value })
        if ($response.StatusCode -ne 202 -or $statuses.Count -ne $chunk.Count -or
            @($statuses | Where-Object { $_ -lt 200 -or $_ -ge 300 }).Count -gt 0) {
            $detail = [regex]::Match($content, '"message"\s*:\s*\{[^}]*"value"\s*:\s*"([^"]*)"').Groups[1].Value
            throw "$Table batch write failed with HTTP $($response.StatusCode) $($statuses -join ','): $detail"
        }
    }
}

function Get-ReindexRun {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client, [Parameter(Mandatory)][guid] $RunId)
    return Get-ReindexTableEntity -Client $Client -Table ReindexRuns -PartitionKey Run -RowKey $RunId.ToString()
}

function Set-ReindexRun {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][guid] $RunId,
        [Parameter(Mandatory)][hashtable] $Values,
        [string] $IfMatch
    )
    $parameters = @{ Client = $Client; Table = 'ReindexRuns'; PartitionKey = 'Run'; RowKey = $RunId.ToString(); Values = $Values }
    if ($PSBoundParameters.ContainsKey('IfMatch')) { $parameters.IfMatch = $IfMatch }
    Set-ReindexTableEntity @parameters
}

function Get-ReindexSiteProgress {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][guid] $RunId,
        [Parameter(Mandatory)][string] $SiteUrl,
        [string] $WebUrl,
        [string] $ListId
    )
    return Get-ReindexTableEntity -Client $Client -Table ReindexSites -PartitionKey $RunId.ToString() `
        -RowKey (Get-ReindexTargetKey -SiteUrl $SiteUrl -WebUrl $WebUrl -ListId $ListId)
}

function Set-ReindexSiteProgress {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][guid] $RunId,
        [Parameter(Mandatory)][string] $SiteUrl,
        [Parameter(Mandatory)][ValidateSet('Pending', 'Processing', 'RequestAccepted', 'Skipped', 'Failed', 'Preview')][string] $Status,
        [int] $Attempts = 0,
        [string] $Reason = '',
        [string] $ErrorMessage = '',
        [string] $Template,
        [string] $WebUrl,
        [string] $ListId,
        [string] $LibraryTitle,
        [string] $LibraryUrl,
        # Bulk updates bump the run version once after all site records are written.
        [switch] $SkipReportVersion
    )

    $values = @{
        SiteUrl = $SiteUrl
        Status = $Status
        Attempts = $Attempts
        UpdatedUtc = [DateTimeOffset]::UtcNow.ToString('o')
    }
    if ($PSBoundParameters.ContainsKey('Reason') -or $PSBoundParameters.ContainsKey('Template')) { $values.Reason = $Reason }
    if ($PSBoundParameters.ContainsKey('ErrorMessage') -or $PSBoundParameters.ContainsKey('Template')) { $values.ErrorMessage = $ErrorMessage }
    if ($PSBoundParameters.ContainsKey('Template')) { $values.Template = $Template }
    if ($ListId) {
        $values.WebUrl = $WebUrl
        $values.ListId = ([guid]$ListId).ToString()
        $values.TargetType = 'List'
    }
    if ($PSBoundParameters.ContainsKey('LibraryTitle')) { $values.LibraryTitle = $LibraryTitle }
    if ($PSBoundParameters.ContainsKey('LibraryUrl')) { $values.LibraryUrl = $LibraryUrl }
    Set-ReindexTableEntity -Client $Client -Table ReindexSites -PartitionKey $RunId.ToString() `
        -RowKey (Get-ReindexTargetKey -SiteUrl $SiteUrl -WebUrl $WebUrl -ListId $ListId) -Values $values
    if ($SkipReportVersion) { return }
    # Version markers avoid lost updates when the publisher and worker overlap.
    Set-ReindexRun -Client $Client -RunId $RunId -Values @{ ReportVersion = [guid]::NewGuid().ToString() }
}

function Test-ReindexTerminalSiteStatus {
    param([string] $Status)
    return $Status -in $script:TerminalSiteStatuses
}

Export-ModuleMember -Function Get-ReindexTableEntity, Set-ReindexTableEntity, Remove-ReindexTableEntity, Get-ReindexTableEntities, Set-ReindexTableEntityBatch, Get-ReindexRun, Set-ReindexRun, Get-ReindexSiteProgress, Set-ReindexSiteProgress, Test-ReindexTerminalSiteStatus
