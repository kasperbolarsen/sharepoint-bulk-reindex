Set-StrictMode -Version Latest
Import-Module "$PSScriptRoot\Reindex.Store.psm1" -ErrorAction Stop

function Get-ReindexWorkerControl {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client)

    $control = Get-ReindexTableEntity -Client $Client -Table ReindexRuns -PartitionKey System -RowKey Worker
    if ($null -eq $control) { return $null }
    if ($control.Status -notin @('Ready', 'Backoff', 'Suspended')) { throw 'Invalid worker control status.' }
    if ($control.Status -eq 'Backoff') {
        $date = [DateTimeOffset]::MinValue
        if (-not [DateTimeOffset]::TryParse([string] $control.NotBeforeUtc, [ref] $date)) {
            throw 'Invalid worker control backoff timestamp.'
        }
    }
    return $control
}

function Set-ReindexWorkerControl {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][ValidateSet('Backoff', 'Suspended')][string] $Status,
        [Parameter(Mandatory)][string] $Reason,
        [DateTimeOffset] $NotBeforeUtc = [DateTimeOffset]::UtcNow
    )

    $body = @{
        PartitionKey = 'System'
        RowKey = 'Worker'
        Status = $Status
        Reason = $Reason
        NotBeforeUtc = $NotBeforeUtc.ToUniversalTime().ToString('o')
    }
    Set-ReindexTableEntity -Client $Client -Table ReindexRuns -PartitionKey System -RowKey Worker -Values $body -Method Put
}

Export-ModuleMember -Function Get-ReindexWorkerControl, Set-ReindexWorkerControl
