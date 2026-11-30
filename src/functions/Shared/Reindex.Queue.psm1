Set-StrictMode -Version Latest

function New-ReindexQueueClient {
    [CmdletBinding()]
    param()

    foreach ($name in @('IDENTITY_ENDPOINT', 'IDENTITY_HEADER', 'REINDEX_MANAGED_IDENTITY_CLIENT_ID', 'REINDEX_STORAGE_ACCOUNT')) {
        if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($name))) {
            throw "Required setting $name is missing."
        }
    }
    if ($env:REINDEX_STORAGE_ACCOUNT -cnotmatch '^[a-z0-9]{3,24}$') {
        throw 'REINDEX_STORAGE_ACCOUNT must be a valid storage account name.'
    }

    $resource = [uri]::EscapeDataString('https://storage.azure.com/')
    $clientId = [uri]::EscapeDataString($env:REINDEX_MANAGED_IDENTITY_CLIENT_ID)
    $token = Invoke-RestMethod -Method Get `
        -Uri "$($env:IDENTITY_ENDPOINT)?resource=$resource&api-version=2019-08-01&client_id=$clientId" `
        -Headers @{ 'X-IDENTITY-HEADER' = $env:IDENTITY_HEADER } -TimeoutSec 30 -ErrorAction Stop
    if ([string]::IsNullOrWhiteSpace([string] $token.access_token)) {
        throw 'Managed identity returned no storage access token.'
    }

    return @{
        Endpoint = "https://$($env:REINDEX_STORAGE_ACCOUNT).queue.core.windows.net"
        AccessToken = [string] $token.access_token
    }
}

function Invoke-ReindexQueueRequest {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][ValidateSet('GET', 'POST', 'DELETE')][string] $Method,
        [Parameter(Mandatory)][string] $Path,
        [string] $Body
    )

    $parameters = @{
        Method = $Method
        Uri = "$($Client.Endpoint)/$Path"
        Headers = @{
            Authorization = "Bearer $($Client.AccessToken)"
            'x-ms-version' = '2023-11-03'
            'x-ms-date' = [DateTime]::UtcNow.ToString('R', [Globalization.CultureInfo]::InvariantCulture)
        }
        TimeoutSec = 30
        ErrorAction = 'Stop'
    }
    if ($PSBoundParameters.ContainsKey('Body')) {
        $parameters.Body = $Body
        $parameters.ContentType = 'application/xml; charset=utf-8'
    }
    return Invoke-RestMethod @parameters
}

function Receive-ReindexQueueMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client)

    $response = Invoke-ReindexQueueRequest -Client $Client -Method GET `
        -Path 'reindex-sites/messages?numofmessages=1&visibilitytimeout=600'
    $xml = if ($response -is [xml]) {
        $response
    } else {
        [xml] ([string] $response).TrimStart([char] 0xFEFF)
    }
    $node = $xml.SelectSingleNode('/QueueMessagesList/QueueMessage')
    if ($null -eq $node) {
        if ($null -eq $xml.SelectSingleNode('/QueueMessagesList')) {
            throw 'Queue service returned an unexpected response.'
        }
        return $null
    }
    $dequeueCount = 0
    if ([string]::IsNullOrWhiteSpace([string] $node.MessageId) -or
        [string]::IsNullOrWhiteSpace([string] $node.PopReceipt) -or
        -not [int]::TryParse([string] $node.DequeueCount, [ref] $dequeueCount) -or $dequeueCount -lt 1) {
        throw 'Queue service returned invalid message metadata.'
    }
    return @{
        MessageId = [string] $node.MessageId
        PopReceipt = [string] $node.PopReceipt
        DequeueCount = $dequeueCount
        EncodedText = [string] $node.MessageText
    }
}

function Remove-ReindexQueueMessage {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client, [Parameter(Mandatory)][hashtable] $Message)

    $id = [uri]::EscapeDataString($Message.MessageId)
    $receipt = [uri]::EscapeDataString($Message.PopReceipt)
    Invoke-ReindexQueueRequest -Client $Client -Method DELETE `
        -Path "reindex-sites/messages/$id`?popreceipt=$receipt" | Out-Null
}

function Copy-ReindexQueueMessageToPoison {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client, [Parameter(Mandatory)][hashtable] $Message)

    $text = [System.Security.SecurityElement]::Escape($Message.EncodedText)
    Invoke-ReindexQueueRequest -Client $Client -Method POST -Path 'reindex-sites-poison/messages?messagettl=-1' `
        -Body "<QueueMessage><MessageText>$text</MessageText></QueueMessage>" | Out-Null
}

function Move-ReindexQueueMessageToPoison {
    [CmdletBinding()]
    param([Parameter(Mandatory)][hashtable] $Client, [Parameter(Mandatory)][hashtable] $Message)
    Copy-ReindexQueueMessageToPoison -Client $Client -Message $Message
    Remove-ReindexQueueMessage -Client $Client -Message $Message
}

Export-ModuleMember -Function New-ReindexQueueClient, Receive-ReindexQueueMessage, Remove-ReindexQueueMessage, Copy-ReindexQueueMessageToPoison, Move-ReindexQueueMessageToPoison
