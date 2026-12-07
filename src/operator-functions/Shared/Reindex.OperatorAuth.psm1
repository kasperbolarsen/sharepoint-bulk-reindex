Set-StrictMode -Version Latest

function Get-ReindexOperatorPrincipal {
    [CmdletBinding()]
    param([Parameter(Mandatory)] $Headers)

    $raw = $Headers['X-MS-CLIENT-PRINCIPAL']
    if ([string]::IsNullOrWhiteSpace([string] $raw)) {
        throw [UnauthorizedAccessException]::new('The App Service principal is missing.')
    }
    try {
        $principal = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String([string] $raw)) |
            ConvertFrom-Json -AsHashtable -ErrorAction Stop
    } catch {
        throw [UnauthorizedAccessException]::new('The App Service principal is invalid.')
    }
    if ($principal -isnot [System.Collections.IDictionary] -or $principal['auth_typ'] -ne 'aad' -or
        $principal['claims'] -isnot [array]) {
        throw [UnauthorizedAccessException]::new('A delegated Entra principal is required.')
    }
    $claims = $principal['claims']
    $objectIds = @($claims | Where-Object { $_.typ -in @('oid', 'http://schemas.microsoft.com/identity/claims/objectidentifier') } | ForEach-Object { $_.val } | Select-Object -Unique)
    $tenants = @($claims | Where-Object { $_.typ -in @('tid', 'http://schemas.microsoft.com/identity/claims/tenantid') } | ForEach-Object { $_.val } | Select-Object -Unique)
    $scopes = @($claims | Where-Object { $_.typ -in @('scp', 'http://schemas.microsoft.com/identity/claims/scope') } | ForEach-Object { $_.val -split ' ' })
    $oid = [guid]::Empty
    $tenant = [guid]::Empty
    if ($objectIds.Count -ne 1 -or -not [guid]::TryParse([string] $objectIds[0], [ref] $oid) -or $oid -eq [guid]::Empty -or
        $tenants.Count -ne 1 -or -not [guid]::TryParse([string] $tenants[0], [ref] $tenant) -or
        $tenant.ToString() -ne $env:REINDEX_OPERATOR_TENANT_ID -or 'user_impersonation' -cnotin $scopes) {
        throw [UnauthorizedAccessException]::new('The principal does not have the required tenant and delegated scope.')
    }
    $roles = @($claims | Where-Object { $_.typ -in @('roles', 'role', 'http://schemas.microsoft.com/ws/2008/06/identity/claims/role') } | ForEach-Object { $_.val })
    return @{ ObjectId = $oid.ToString(); IsOperator = ('Reindex.Operator' -cin $roles) }
}

Export-ModuleMember -Function Get-ReindexOperatorPrincipal
