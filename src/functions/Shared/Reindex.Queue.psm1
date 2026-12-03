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

function Send-ReindexQueueMessage {
    <#
    Adds a message and returns only after the queue service confirms it, unlike
    an output binding whose delivery happens after the function returns.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][hashtable] $Client,
        [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{3,63}$')][string] $Queue,
        [Parameter(Mandatory)][string] $Text
    )

    # The Functions host decodes queue triggers as base64 (host.json messageEncoding).
    $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text))
    Invoke-ReindexQueueRequest -Client $Client -Method POST -Path "$Queue/messages" `
        -Body "<QueueMessage><MessageText>$encoded</MessageText></QueueMessage>" | Out-Null
}

Export-ModuleMember -Function New-ReindexQueueClient, Send-ReindexQueueMessage
