Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Core.psm1" -ErrorAction Stop

function Get-ReindexTableHeaders {
    param([hashtable] $Client)
    return @{
        Authorization = "Bearer $($Client.AccessToken)"
        'x-ms-version' = '2023-11-03'
        'x-ms-date' = [DateTime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
        Accept = 'application/json;odata=nometadata'
    }
}

function Get-ReindexEntityUri {
    param([hashtable] $Client, [string] $Table, [string] $PartitionKey, [string] $RowKey)
    $partition = [uri]::EscapeDataString($PartitionKey.Replace("'", "''"))
    $row = [uri]::EscapeDataString($RowKey.Replace("'", "''"))
    return "$($Client.Endpoint -replace '\.queue\.', '.table.')/$Table(PartitionKey='$partition',RowKey='$row')"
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
    return $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
}

function Set-ReindexTableEntity {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $PartitionKey,
        [Parameter(Mandatory)][string] $RowKey,
        [Parameter(Mandatory)][hashtable] $Values,
        [ValidateSet('Put', 'Merge')][string] $Method = 'Merge'
    )

    $body = $Values.Clone()
    $body.PartitionKey = $PartitionKey
    $body.RowKey = $RowKey
    Invoke-RestMethod -Method $Method -Uri (Get-ReindexEntityUri $Client $Table $PartitionKey $RowKey) `
        -Headers (Get-ReindexTableHeaders $Client) -ContentType application/json `
        -Body ($body | ConvertTo-Json -Compress -Depth 5) -TimeoutSec 30 -ErrorAction Stop | Out-Null
}

function Get-ReindexTableEntities {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][string] $Table,
        [Parameter(Mandatory)][string] $Filter
    )

    $base = "$($Client.Endpoint -replace '\.queue\.', '.table.')/$Table()?`$filter=$([uri]::EscapeDataString($Filter))"
    $next = ''
    do {
        $response = Invoke-WebRequest -Uri "$base$next" -Headers (Get-ReindexTableHeaders $Client) `
            -TimeoutSec 30 -ErrorAction Stop
        $body = $response.Content | ConvertFrom-Json -AsHashtable -ErrorAction Stop
        if (-not $body.ContainsKey('value')) { throw "$Table query returned an invalid response." }
        foreach ($entity in $body.value) { Write-Output $entity }
        $partition = $response.Headers['x-ms-continuation-NextPartitionKey'] -join ''
        $row = $response.Headers['x-ms-continuation-NextRowKey'] -join ''
        $next = ''
        if ($partition -or $row) {
            $next = "&NextPartitionKey=$([uri]::EscapeDataString($partition))&NextRowKey=$([uri]::EscapeDataString($row))"
        }
    } while ($next)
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
        [Parameter(Mandatory)][hashtable] $Values
    )
    Set-ReindexTableEntity -Client $Client -Table ReindexRuns -PartitionKey Run -RowKey $RunId.ToString() -Values $Values
}

function Get-ReindexSiteProgress {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][guid] $RunId,
        [Parameter(Mandatory)][string] $SiteUrl
    )
    return Get-ReindexTableEntity -Client $Client -Table ReindexSites -PartitionKey $RunId.ToString() `
        -RowKey (Get-ReindexSiteKey $SiteUrl)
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
        # Bulk registration bumps the run version once after all site records are written.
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
    Set-ReindexTableEntity -Client $Client -Table ReindexSites -PartitionKey $RunId.ToString() `
        -RowKey (Get-ReindexSiteKey $SiteUrl) -Values $values
    if ($SkipReportVersion) { return }
    # Version markers avoid lost updates when the publisher and worker overlap.
    Set-ReindexRun -Client $Client -RunId $RunId -Values @{ ReportVersion = [guid]::NewGuid().ToString() }
}

Export-ModuleMember -Function Get-ReindexTableEntity, Set-ReindexTableEntity, Get-ReindexTableEntities, Get-ReindexRun, Set-ReindexRun, Get-ReindexSiteProgress, Set-ReindexSiteProgress
