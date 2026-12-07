# Deployment guide

This guide uses **PowerShell on Windows** and the public Azure cloud. Start with
a test tenant/site. The project is still work in progress: do not enable live
bulk reindexing until duplicate handling and run controls are implemented.
Resources are billable even while the functions are disabled.

## 1. Install the tools

Install these on the computer from which you will deploy:

- [PowerShell 7.6](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)
  or later. Open `pwsh`, not Windows PowerShell 5.1.
- [Git](https://git-scm.com/downloads).
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli-windows),
  current release with Flex Consumption commands.
- [Azure Functions Core Tools](https://learn.microsoft.com/azure/azure-functions/functions-run-local),
  current version 4 release.

In PowerShell, check the tools and install Bicep through Azure CLI:

```powershell
$PSVersionTable.PSVersion
git --version
az version
func --version
Get-Command Save-Module
az bicep install
az bicep version
```

`Save-Module` is supplied by PowerShellGet and is needed to package PnP.PowerShell.
If a tool is missing, install it using the linked instructions and reopen the
terminal. If Bicep is already installed, update it with `az bicep upgrade`.

You need an Azure subscription in the **same Entra tenant as SharePoint** and:

- Permission to create a resource group, or a group supplied by your administrator.
- **Contributor** access to deploy resources and **Role Based Access Control
  Administrator**, or equivalent permission to create role assignments, at that
  group. Contributor alone cannot assign the managed identity's Azure roles.
- An authorized Entra administrator for the SharePoint permission grant in step 6.
  An Azure subscription Owner is not automatically an Entra administrator.
- Policies and network access that permit Flex Consumption, managed identities,
  Azure Storage, the PowerShell Gallery, and SharePoint.

## 2. Clone the repository and log in

Run the following in one PowerShell terminal. Replace every `<placeholder>`.
Keep the terminal open: the later steps reuse these variables.

```powershell
git clone https://github.com/kasperbolarsen/sharepoint-bulk-reindex.git
Set-Location .\sharepoint-bulk-reindex

$tenantId = '<Entra-tenant-ID>'
$subscriptionId = '<Azure-subscription-ID>'
az login --tenant $tenantId
az account set --subscription $subscriptionId
az account show --query '{subscription:name,subscriptionId:id,tenantId:tenantId}' --output table
```

**Confirm the displayed tenant and subscription before proceeding.** Both
deployment scripts use this Azure CLI login; they do not authenticate for you.
Stop whenever a command reports an error.

## 3. Choose a region and create a resource group

```powershell
az functionapp list-flexconsumption-locations --output table
$location = '<supported-location-name>'
az functionapp list-flexconsumption-runtimes --location $location --runtime powershell --output json
```

Select the location's CLI name, such as `northeurope`, only if supported.
Confirm PowerShell **7.6** is available there. If not, choose another location;
do not substitute the old Consumption plan or downgrade the runtime.
Subscription quota and organizational policies can also restrict deployment.

```powershell
$resourceGroup = 'rg-sharepoint-reindex-test'
az group create --name $resourceGroup --location $location --output table
```

If your administrator has already created a group, set `$resourceGroup` to its
name and skip `az group create`. Neither deployment script creates the group.

## 4. Prepare the parameters

From the repository root, copy the example **once**:

```powershell
Copy-Item .\infra\parameters\example.bicepparam .\infra\parameters\local.bicepparam
az ad signed-in-user show --query id --output tsv
```

Edit the new file before continuing. Keep it in this folder so its
`using '../main.bicep'` reference remains valid. For a first preview, target one
existing test site. Use the ID returned above for `queueReaderObjectId`:

```bicep
using '../main.bicep'

param storageAccountName = 'sporeindextest12345'
param functionAppName = 'spo-reindex-test-12345'
param alertEmail = 'operator@example.com'
param queueReaderObjectId = '00000000-0000-0000-0000-000000000000'
param tenantHost = 'contoso.sharepoint.com'
param tenantAdminUrl = 'https://contoso-admin.sharepoint.com'
param siteIncludePattern = '^https://contoso\\.sharepoint\\.com/sites/reindex-test$'
param processingSchedule = '0 * * * * *'
```

Replace **all example values** with your own:

| Parameter | Meaning |
| --- | --- |
| `storageAccountName` | Globally unique; 3-24 lowercase letters and digits, no hyphens |
| `functionAppName` | Globally unique; use letters, digits, and hyphens, within Azure's 2-60 character limit |
| `alertEmail` | A monitored operator email address |
| `queueReaderObjectId` | Required Entra object ID of the human operator; replace the zero GUID with `az ad signed-in-user show --query id --output tsv` output |
| `tenantHost` | SharePoint host only; no `https://` or path |
| `tenantAdminUrl` | Actual SharePoint admin endpoint, usually `https://<tenant>-admin.sharepoint.com`, not a regular site URL |
| `siteIncludePattern` | Required regular expression selecting site URLs |
| `siteExcludePattern` | Optional regular expression excluding sites; default is empty |
| `processingSchedule` | Six-field UTC NCRONTAB expression; default is one tick per minute |
| `location` | Optional; defaults to the resource group's location |

Filters are **regexes**, not wildcard patterns. Use `^` and `$` to match one
exact site first. In Bicep strings, write `\\.` for a literal dot in the regex.
Do not commit personal deployment parameters, credentials, or function keys.

## 5. Create the Azure resources, then deploy the code

Review the template before deploying. It creates:

- Linux **Flex Consumption (FC1)** hosting and a PowerShell 7.6 Function App.
- A user-assigned managed identity and Azure Storage/monitoring role assignments.
- Storage Queue Data Reader for the specified human operator, allowing portal
  inspection of both queues without permission to edit or delete messages.
- StorageV2 with shared-key access disabled.
- `reindex-sites` and `reindex-sites-poison` queues.
- A `function-deployments` blob container for the code package.
- `ReindexRuns` stores the global worker cooldown/suspension at partition
  `System`, row `Worker`; per-run progress and the `ReindexSites` table remain
  unimplemented.
- Application Insights, a Log Analytics workspace with 30-day retention,
  an email action group, and an exception alert.

The Flex instance size is 2,048 MB. The maximum on-demand instance count of 40
does not mean 40 always-running instances. The monitored processing timer is
coordinated across this Function App. Storage endpoints are public with
identity-based access; private networking is not included.

Compile and review proposed changes:

```powershell
az bicep build-params --file .\infra\parameters\local.bicepparam --stdout
az deployment group what-if --resource-group $resourceGroup `
    --template-file .\infra\main.bicep --parameters .\infra\parameters\local.bicepparam
```

Resolve errors or unexpected changes before deploying:

```powershell
.\scripts\Deploy-Infrastructure.ps1 -ResourceGroup $resourceGroup `
    -ParameterFile .\infra\parameters\local.bicepparam
```

Wait for this script to succeed. In the Azure portal, open Resource groups >
your group > Deployments > **main** > Outputs. `main` is the default deployment
name used by this wrapper. Record:

- `functionAppName`
- `storageAccountName`
- `managedIdentityPrincipalId` (used to grant permissions)
- `managedIdentityClientId` (used for runtime authentication)

The principal ID and client ID are different and must not be interchanged.
You can also retrieve the outputs from the same terminal:

```powershell
$outputs = az deployment group show --name main --resource-group $resourceGroup `
    --query properties.outputs --output json | ConvertFrom-Json
$functionAppName = $outputs.functionAppName.value
$storageAccountName = $outputs.storageAccountName.value
$identityPrincipalId = $outputs.managedIdentityPrincipalId.value
```

Now deploy the code separately. For an existing app, first follow the
[worker rename migration](#worker-rename) below.

```powershell
.\scripts\Deploy-Functions.ps1 -FunctionAppName $functionAppName
```

This downloads **PnP.PowerShell 3.5.0** into a temporary `Modules` folder,
publishes the complete package with Core Tools using the explicit `--powershell`
flag, and cleans up the staging folder.
It does not update your globally installed PnP module. **Flex does not support
managed dependencies:** `requirements.psd1` cannot install the module for you.

Confirm both functions appear in the portal under Function App > Functions.
Under Settings > Environment variables (or Configuration), verify:

- `REINDEX_TEST_MODE=true`.
- `AzureWebJobs.StartReindexRun.Disabled=true`.
- `AzureWebJobs.ProcessIndexListsOrSites.Disabled=true`.
- `AzureWebJobs.PublishReindexReports.Disabled=true`.
- The tenant, filters, identity client ID, and storage account are correct.

Under Settings > Identity > User assigned, confirm the generated identity is
attached. Check the plan is Flex Consumption and the runtime is PowerShell 7.6.

### Worker rename

The worker is now named `ProcessIndexListsOrSites`. The function folder determines
its Azure function name, so its disable setting must change too.

Before publishing the renamed code to an existing app, disable both names:

```powershell
az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
    --settings 'AzureWebJobs.ProcessReindexSite.Disabled=true' `
    'AzureWebJobs.ProcessIndexListsOrSites.Disabled=true' --output none
```

Wait for the app restart to finish, then deploy the function package and confirm
only `ProcessIndexListsOrSites` is registered as the worker. Do not rely on the
old disable setting to disable the renamed function. Fresh Bicep deployments
set the new disable setting to `true`; keep it disabled until intentionally
enabling processing. The timer schedule, work storage and reindex behavior are
unchanged.

On Windows, use `--settings @appsettings.json` for settings containing regular
expression metacharacters such as `^` and `|`; passing them inline through
`az.cmd` can alter the value. Read the settings back and verify exact values
before enabling processing.

## 6. Grant SharePoint access

**Azure RBAC does not grant SharePoint access.** An authorized Entra administrator
must separately assign **SharePoint Online** application permission
`Sites.FullControl.All` to the managed identity. This is broad tenant-wide
modification access: obtain approval before granting it. No runtime client secret
or certificate is required.

The following commands can be run by a **Privileged Role Administrator**.
Activate the role first if PIM is used. Run them in a separate PowerShell terminal
to keep administrator setup modules separate from PnP runtime dependencies:

```powershell
Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
Install-Module Microsoft.Graph.Applications -Scope CurrentUser
Import-Module Microsoft.Graph.Authentication
Import-Module Microsoft.Graph.Applications

$tenantId = '<SharePoint-Entra-tenant-ID>'
$identityPrincipalId = '<managedIdentityPrincipalId-from-step-5>'
Connect-MgGraph -TenantId $tenantId `
    -Scopes 'Application.Read.All', 'AppRoleAssignment.ReadWrite.All' -ContextScope Process

$sharePoint = Get-MgServicePrincipal `
    -Filter "appId eq '00000003-0000-0ff1-ce00-000000000000'" -ErrorAction Stop
if ($null -eq $sharePoint) { throw 'SharePoint Online service principal not found.' }
$role = $sharePoint.AppRoles | Where-Object {
    $_.Value -eq 'Sites.FullControl.All' -and $_.IsEnabled -and
    $_.AllowedMemberTypes -contains 'Application'
}
if ($null -eq $role) { throw 'SharePoint application role not found.' }

$existing = Get-MgServicePrincipalAppRoleAssignment `
    -ServicePrincipalId $identityPrincipalId -All -ErrorAction Stop | Where-Object {
        $_.ResourceId -eq $sharePoint.Id -and $_.AppRoleId -eq $role.Id
    }
if (-not $existing) {
    New-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $identityPrincipalId `
        -PrincipalId $identityPrincipalId -ResourceId $sharePoint.Id -AppRoleId $role.Id -ErrorAction Stop
}
Get-MgServicePrincipalAppRoleAssignment -ServicePrincipalId $identityPrincipalId -All |
    Where-Object { $_.ResourceId -eq $sharePoint.Id } |
    Select-Object ResourceDisplayName, AppRoleId
Disconnect-MgGraph
```

Confirm the assignment's `AppRoleId` matches `$role.Id`. Use the **SharePoint
Online resource**, not the similarly named Microsoft Graph permission.
Allow time for permission propagation before testing. Do not package the Graph
administrator modules with the Function App.

References: [SharePoint admin API authorization](https://learn.microsoft.com/sharepoint/dev/sp-add-ins/sharepoint-admin-apis-authentication-and-authorization)
and [PnP managed identities](https://pnp.github.io/powershell/articles/azurefunctions.html).

## Search-selected runs (redesign)

The asynchronous redesign adds list/library-level search selection. Its
infrastructure and code have been deployed to the test environment, with all
five functions disabled and `REINDEX_TEST_MODE=true`. Both discovery queues,
all three tables, function registration and host readiness were verified.
Search-only CSV preview has returned HTTP 200 without creating a run.
The shared preview/full-run search pager is deployed, and its preview returned
HTTP 200 with the same two list IDs as the previously verified preview.
The renamed worker and legacy report compatibility guard are deployed.
A live search-selected run subsequently completed with two library reindex
requests accepted, matching the preview identities. Final CSV/HTML reports were
published, and no work remained. Acceptance does not prove completed indexing.
All five functions were disabled again, with `REINDEX_TEST_MODE=true` and the
original site filter, tick limit and tick budget restored.
The local-deduplication update described below is deployed and verified.
An uncollapsed `RefinableString02:*` preview returned HTTP 200 with 159 distinct
list/library identities across 53 sites; the CSV contained no duplicate target
identities. The approved live run registered exactly the previewed identities
and processed one target per tick with a temporary 240-second budget.
An operator-monitor Storage token expired after 67 requests were accepted;
cleanup stopped the run with 92 targets pending and restored all original
settings. Its stopped-run report was published. A pending-only recovery query
matched 97 web/list identities, including five outside the pending identity
set, and was stopped before enabling the worker. Original safety settings were
restored after both attempts.
The user then explicitly approved a new full-set run, including repeating the
67 accepted targets. That rerun completed with all 159 requests accepted across
53 sites, zero skipped or failed targets, no remaining work, and final CSV/HTML
reports published. The exact original identities were verified before
processing. It ran for approximately three hours without stopping again.
The operator monitor now reacquires
credentials on every check and retries an unauthorized read once after refresh,
rather than retaining a cached token for a fixed 30-minute interval.
The one-target-per-tick limit was retained. All functions are disabled again,
`REINDEX_TEST_MODE=true`, and the original filters, tick limit and 45-second
tick budget are restored. This verifies reindex request acceptance,
not completed SharePoint indexing.
The 121 focused checks pass;
69 legacy redesign test failures remain unresolved.
The numbered preview instructions below describe the earlier site-queue
implementation. Do not mix the new function code with that older infrastructure.
The report publisher logs and skips legacy run records that contain
`ProducerStatus` but no asynchronous `Status`; their existing reports are
retained, and they do not block reporting for new runs.

**Tick budget:** the worker's budget includes module loading and connection
setup. In this environment, setup exceeded the default 45-second budget,
causing ticks to start no work. That attempt was stopped before any reindex
requests. Live verification used a temporary 240-second budget while retaining
one target per tick; the original 45-second setting was restored afterward.
Configure an adequate budget before enabling processing again and monitor
actual startup/connection time. Raising the budget does not increase worker
concurrency.

The new flow requires `reindex-discovery`, `reindex-discovery-poison`,
`ReindexWork`, and the `DiscoverReindexSites` function in addition to the worker
and report publisher. Deploy infrastructure and function code separately.
Keep `REINDEX_TEST_MODE=true` for the first validation run. Enable
`StartReindexRun`, `DiscoverReindexSites`, `ProcessIndexListsOrSites`, and
`PublishReindexReports` explicitly using their `AzureWebJobs.<name>.Disabled`
settings; the infrastructure defaults disable them.

Use this JSON body with the existing function-key-protected
`POST /api/reindex-runs` endpoint:

```json
{
  "ReportDestinationUrl": "https://contoso.sharepoint.com/sites/portal/Shared%20Documents",
  "SearchQuery": "RefinableString02:*"
}
```

The start returns `202`, `TargetType=List`, the run ID and both report URLs before
discovery finishes. It saves the criteria on the run and searches through a
managed-identity connection to the configured tenant root, just like preview.
Both paths use the same REST requests and pager; the report destination does not
change search context or scope. The full run no longer rewrites the query with
`IndexDocId` or adds DocId sorting. It still validates and deduplicates list
identities and applies site safety filters after search.
Supply a nonempty `SearchQuery` or omit search criteria for site-level discovery.
A legacy nonempty `CollapseSpecification` remains accepted but is ignored with
a warning and never included in the SharePoint request. Server-side collapse is
temporarily disabled; local hash-set deduplication replaces it in both modes.
Invalid input returns `400`.

### Search-only CSV preview

**Preview now deduplicates lists locally instead of relying on server collapse.**
The previous raw-row CSV behavior and 50-row collapse workaround are superseded.
One representative row is retained per normalized owning-web/list GUID, across
all pages, using the same hash set as full-run discovery. OneDrive,
tenant `/contentstorage/` containers, subsite lists and site-only rows (empty
GUID ListId) are excluded with warnings. Missing web URLs are checked using a
read-only root-web list lookup. Individual result errors are included in the
CSV; paging or connection failures make the inventory explicitly incomplete.
Full runs additionally apply site eligibility filters after search.

Enable only `StartReindexRun` for a query-checking preview. The discovery,
worker and publisher can remain disabled. Use this body:

```json
{
  "SearchQuery": "RefinableString02:*",
  "PreviewMode": true
}
```

`CollapseSpecification` should be omitted and `ReportDestinationUrl` is not required.
The start queries through a managed-identity connection to the configured tenant
root site and returns `200`, `Content-Type: text/csv`, and
`Content-Disposition: attachment; filename="search-preview.csv"`.
`X-Reindex-Result-Count` gives the distinct successfully matched list/library
count. `X-Reindex-Error-Count` and `X-Reindex-Inventory-Status` expose errors
and whether the inventory is complete.
The request uses `/_api/search/postquery`, the Local SharePoint Results source
and Modern Search client properties. `Querytext` is empty and `QueryTemplate`
contains `{searchTerms} <SearchQuery>`. Page-specific user, culture and time-zone
settings are not copied from a web part; the configured root connection is used.
Save the response locally, keeping the function key in memory:

```powershell
$functionKey = Read-Host 'Paste the StartReindexRun function key' -MaskInput
$body = @{
    SearchQuery = 'RefinableString02:*'
    PreviewMode = $true
} | ConvertTo-Json
try {
    Invoke-WebRequest -Method Post `
        -Uri "https://$functionAppName.azurewebsites.net/api/reindex-runs" `
        -Headers @{ 'x-functions-key' = $functionKey } -ContentType 'application/json' `
        -Body $body -OutFile .\search-preview.csv -ErrorAction Stop
} finally {
    $functionKey = $null
}
```

The CSV contains `Title`, `Path`, `SPSiteUrl`, `SPWebUrl`, `ListId`, `DocId`,
`Outcome` and `Error` for each distinct list/library or inventory issue. Site
URL, web URL and GUID are normalized. `Title`, `Path` and `DocId` come from the
first matching row and may refer to a document rather than library metadata.
No regex filters, site-state checks or library metadata lookups are applied in
preview. CSV formulas are neutralized.
No run, table updates, queue messages, report files or reindex requests are
created, and no app settings are changed.

Pagination keeps the query unchanged and uses SharePoint's default ordering.
Both modes request 500-row pages without `CollapseSpecification` and with
`TrimDuplicates=false`. Local deduplication uses a case-insensitive hash set
keyed by normalized owning web and list GUID. `StartRow` advances by 500 until
an empty page, even after short or duplicate-only pages.
SharePoint caps `StartRow` at 50,000 raw search rows in both modes;
exceeding it marks the preview CSV incomplete and prevents work registration.
Full discovery does not switch to a different query to bypass that limit. Tenant-wide site
discovery without search criteria is unaffected. Large previews
can also exceed Azure's 230-second HTTP response timeout. Results can change
during paging.

`PreviewMode` must be a JSON boolean; strings such as `"true"` return `400`.
False or omission selects the ordinary asynchronous run flow, where
`REINDEX_TEST_MODE=true` still prevents reindex requests. To reindex after review,
start a new ordinary run with the report destination and search criteria;
the query is executed again, so the selection may differ.

### Inspect ListId collapse responses

The separate `InspectSearchCollapse` function makes four read-only search
requests for `ListId:1`: page sizes 200 and 500, each with `StartRow` 0 and
the corresponding page size. It uses the same search request settings and
managed-identity context as discovery, except that it explicitly sends collapse.
It does not create a run or change the search behavior of preview or discovery.
The response contains the raw JSON from each SharePoint page as a string, plus
row, distinct-ID, within-page duplicate, prior-page duplicate and invalid-ID
counts. These are observations over two pages, not proof that all results are
collapsed or that every library was returned. Search ordering and results can
change between requests.

The endpoint is function-key protected and has two independent disabled-by-default
gates. Deploy the updated function code and, after reviewing access restrictions,
set `AzureWebJobs.InspectSearchCollapse.Disabled` to `false` and
`REINDEX_SEARCH_DIAGNOSTIC_ENABLED` to `true` in the existing worker Function
App. Restrict key access and network exposure. Do not enable the separate
operator app or other processing functions for this test. Bicep redeployment
resets all function settings to their template values; review its effects.
Use the function-specific key and a small query, for example:

```powershell
$functionKey = Read-Host 'Paste the InspectSearchCollapse function key' -MaskInput
try {
    $body = @{ SearchQuery = 'RefinableString00:*' } | ConvertTo-Json -Compress
    $result = Invoke-RestMethod -Method Post `
        -Uri "https://$functionAppName.azurewebsites.net/api/search-collapse-diagnostic" `
        -Headers @{ 'x-functions-key' = $functionKey } `
        -ContentType 'application/json' -Body $body -ErrorAction Stop
    $result.Pages | Select-Object PageSize, StartRow, RowCount, DistinctListIds, `
        DuplicateListIdRows, RowsSeenOnPreviousPage, MissingOrInvalidListIds
    # Inspect one raw response in memory:
    $result.Pages[0].RawResponse | ConvertFrom-Json
} finally {
    $functionKey = $null
}
```

Raw results can contain sensitive titles and URLs. They are returned to the
caller, not deliberately written to application logs or storage; protect the
response and avoid logging or sharing it. Large responses remain subject to the
HTTP timeout. After testing, set `REINDEX_SEARCH_DIAGNOSTIC_ENABLED` to `false`
and `AzureWebJobs.InspectSearchCollapse.Disabled` to `true`.

### Operator web part

The SPFx package also includes an operator-only discovery and run-start web part.
Its separate Function App must use App Service authentication and enforce the
API audience and `Reindex.Operator` app role; do not expose the anonymous
Functions trigger without that platform authentication boundary. See the
[operator deployment and security guide](operator-web-part.md) for Entra setup,
the separate Bicep deployment, deployment script, and frontend configuration.
The operator app shares the existing managed identity and storage account but
does not enable or modify the existing worker functions. Deploy the backend and
matching SPFx package together.

### Run reports and verification

For an in-page progress view, build and install the
[SPFx dashboard](../src/dashboard/README.md). Configure only the report library
URL (or destination folder). The run selector defaults to the newest run by
folder creation time and lets users inspect older runs. The updated publisher
writes `summary.json` alongside the existing
CSV/HTML; deploy the function code as well as the SPFx package. Existing
unchanged reports are not automatically backfilled. The dashboard is read-only
and does not require enabling live reindexing or granting users Azure access.

Confirm the reports show the intended `LibraryTitle`, clickable `LibraryUrl`,
`WebUrl` and `ListId` with `Preview`
outcomes before considering live processing. The existing site regex filters
still apply, but there is no total site-count cap. Search only discovers indexed,
permission-visible content, and repeated results across pages are deduplicated.
Lists in subwebs are reindexed on their owning web. Missing lists are skipped;
read-only, archived and inaccessible site safeguards still apply.
Reports count targets separately from site collections, with one target per
list/library for search runs. `REINDEX_SITES_PER_TICK` retains its setting name
but now caps targets per tick.
Dry-run HTML lists up to 500 matched targets; download CSV for the complete
selection. Missing or inaccessible libraries have explicit skip/error outcomes
and may not have resolved names or URLs.

## 7. Verify with a one-site preview

Return to your original deployment terminal. Enable discovery only:

```powershell
az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
    --settings 'REINDEX_TEST_MODE=true' 'AzureWebJobs.StartReindexRun.Disabled=false' `
    'AzureWebJobs.ProcessIndexListsOrSites.Disabled=true' --output none
```

Settings changes restart the app. Wait for it to become ready. In the portal,
open Functions > StartReindexRun > Function keys and create/copy a
**function-specific key**. Treat it as a secret; do not use the host master key.

```powershell
$functionKey = Read-Host 'Paste the StartReindexRun function key' -MaskInput
$body = @{
    ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/ProvisioningPortalA/Shared%20Documents'
} | ConvertTo-Json
try {
    $run = Invoke-RestMethod -Method Post `
        -Uri "https://$functionAppName.azurewebsites.net/api/reindex-runs" `
        -Headers @{ 'x-functions-key' = $functionKey } -ContentType 'application/json' -Body $body
    $run
} finally {
    $functionKey = $null
}
```

Replace the report URL with an existing library/folder in your configured
tenant. It must be in a writable site collection. Invalid URLs return HTTP 400
without queueing work. If the folder is missing or not writable, the run is
recorded as `Failed` and nothing is queued. The function creates
`<destination>/ReindexReports/<run-id>/report.csv` and `report.html` before
queueing.

Expect `RunId`, `SelectedSites=1`, `TestMode=true`, `ReportDestinationUrl`,
`HtmlReportUrl`, and `CsvReportUrl`. Open the destination library and confirm
both files exist with the site listed as `Pending`. Zero sites means the
filter or test-site URL needs checking. An HTTP error/timeout does not prove no
messages were queued: inspect logs before retrying. Every POST starts a new run.

Enable the worker and report publisher while keeping test mode:

```powershell
az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
    --settings 'AzureWebJobs.ProcessIndexListsOrSites.Disabled=false' `
    'AzureWebJobs.PublishReindexReports.Disabled=false' --output none
```

On the next minute tick, expect `Preview run <run-id> would request reindexing
for <site-url>`. It should consume the message **without** logging
`reindex request accepted`. Within about five minutes, download the report
again: the site should show `Preview` and the run status `Completed`.
SharePoint may download `report.html` rather than display it.

In the linked Application Insights > Logs, replace `<run-id>`:

```kusto
traces
| where timestamp > ago(1h)
| where message contains "<run-id>"
| project timestamp, message, severityLevel
| order by timestamp asc
```

Allow a few minutes for telemetry. Check `exceptions` for failures.
The linked Log Analytics workspace uses `AppTraces` and `AppExceptions` instead.
Restrict log access: site URLs are logged.

To inspect queues through Storage browser/Storage Explorer, sign in as the user
specified by `queueReaderObjectId`. Bicep assigns **Storage Queue Data Reader**
at the storage account as part of deployment. Contributor/Owner alone is not
data-plane access with shared keys disabled. Allow time for role propagation,
then refresh the portal. Monitor `reindex-sites-poison`; no dedicated
poison/backlog alert is deployed yet. Test the email action group using its
portal **Test** action.

## 8. Disable after testing and troubleshoot

```powershell
az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
    --settings 'AzureWebJobs.StartReindexRun.Disabled=true' `
    'AzureWebJobs.ProcessIndexListsOrSites.Disabled=true' `
    'AzureWebJobs.PublishReindexReports.Disabled=true' --output none
```

This is an app-level shutdown switch, not a per-run pause/stop control.
An in-flight request may already have been accepted. Pending messages remain
until consumed or expired; producer messages currently use the default
seven-day TTL. Consumed previews cannot later become live work.

| Failure | Check |
| --- | --- |
| Deployment authorization | Role-assignment rights as well as Contributor |
| Region/runtime/quota | Flex and PowerShell 7.6 availability; subscription quota |
| Name conflict | Globally unique storage and Function App names |
| Publish failure/functions missing | Core Tools v4 version, login/subscription, publish output |
| PnP import failure | Deploy with the packaging script, not scripts alone |
| SharePoint 401/403 | Identity attached, correct tenant, SharePoint app role, propagation |
| Storage 403 | Identity's Azure data roles, account settings, network policy, propagation |
| HTTP 401/403 | Function-specific key in `x-functions-key` and access restrictions |
| Timer not running | Worker enabled, valid schedule, healthy host storage, restart complete |
| Message reappears | Ten-minute invisibility elapsed; inspect errors and poison queue |
| Report missing/stale | `ReportError` on the run in `ReindexRuns`, publisher enabled, folder exists and site writable; reports refresh every five minutes |
| Worker backoff | `ReindexRuns` > `System` / `Worker` > `NotBeforeUtc`; wait for cooldown |
| Worker suspended | Resolve tenant-wide authentication and follow recovery below |

On a deployment failure, inspect Resource group > Deployments > failed
deployment > Operation details before retrying. Do not automatically delete
resources. Infrastructure redeployment resets functions to disabled and test
mode to `true`; review before intentionally restoring settings.

### Worker cooldown and authentication recovery

Before live reindexing, the worker checks tenant access and retrieves current
site properties with a server-side URL filter and `-Detailed`. An empty result
is logged as `DeletedOrRenamed`; a redirect or changed URL is
`RenamedOrRedirected`. `ReadOnly`, `NoAccess`, and archived/reactivating sites are
also skipped and removed from the queue. Unknown/missing state fails rather than
requesting reindexing. The worker does not restore, unlock, or reactivate sites.
Preview messages are consumed without these SharePoint checks.

HTTP 429/503 records `Status=Backoff` and `NotBeforeUtc` in the global worker
entity. `Retry-After` is respected; without a usable header, the delay starts at
60 seconds and increases exponentially to at most one hour. No more messages are
received during that cooldown. The failed message remains invisible for ten
minutes and is not poisoned because of throttling. Cooldowns expire automatically.

A tenant/admin probe returning an authentication/authorization error records
`Status=Suspended`. A site-specific denial is skipped only if a subsequent tenant
probe succeeds; if the probe fails ambiguously, work is retained. Suspension
persists across app restarts, affecting all runs in the queue, until explicitly
cleared. Pending queue messages still have their original seven-day TTL.
The producer is not controlled by this worker entity; do not start more runs
while investigating an authentication failure.

To recover from suspension:

1. Pause the worker, even if the control entity already says Suspended:

   ```powershell
   az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
       --settings 'AzureWebJobs.ProcessIndexListsOrSites.Disabled=true' --output none
   ```

2. Verify the attached managed identity, client ID, SharePoint tenant/admin URL,
   and the SharePoint `Sites.FullControl.All` application assignment from step 6.
   Correct the root cause and allow permission propagation before continuing.

3. Sign in to Azure as an authorized operator. Reading/clearing the control
   entity requires **Storage Table Data Contributor**, not Queue Data Reader,
   Contributor, or Owner alone. This operator role is **not** granted by the
   default deployment. An administrator with role-assignment rights can grant
   it when approved:

   ```powershell
   $operatorObjectId = az ad signed-in-user show --query id --output tsv
   $storageScope = az storage account show --name $storageAccountName `
       --resource-group $resourceGroup --query id --output tsv
   az role assignment create --assignee-object-id $operatorObjectId `
       --assignee-principal-type User --role 'Storage Table Data Contributor' `
       --scope $storageScope --output none
   ```

   This grants read/write/delete access to all tables in this account. Obtain
   approval, use the correct operator's object ID, and allow role propagation.

4. Inspect the entity, then delete **only this control entity** after confirming
   the cause is resolved. Do not delete the table or queue:

   ```powershell
   az storage entity show --account-name $storageAccountName --table-name ReindexRuns `
       --partition-key System --row-key Worker --auth-mode login --output json

   # Only after resolving the authentication failure:
   az storage entity delete --account-name $storageAccountName --table-name ReindexRuns `
       --partition-key System --row-key Worker --auth-mode login --output none
   ```

   An absent entity permits processing. Storage lookup errors do not. You can
   inspect/edit the same entity through Storage browser with equivalent access.

5. Review the current filters and test-mode setting, then re-enable the worker
   without starting another run:

   ```powershell
   az functionapp config appsettings set --name $functionAppName --resource-group $resourceGroup `
       --settings 'AzureWebJobs.ProcessIndexListsOrSites.Disabled=false' --output none
   ```

   Check telemetry on the next minute tick. If authentication still fails, the
   worker suspends again. This does not provide per-run pause/stop, deduplication,
   or a persistent run summary; skip reasons are currently telemetry only.

Delete a dedicated test resource group only after confirming its queues, logs,
and other data are no longer needed: deletion is permanent.

## Verified deployment scope

Infrastructure deployment, code publication, managed-identity SharePoint
discovery, operator queue read access, and one-site timer preview processing
were verified in Sweden Central using PowerShell 7.6 and PnP.PowerShell 3.5.0.
The preview message was consumed, the poison queue remained empty, and both
functions were disabled afterward with test mode still enabled.

Live reindex requests have subsequently been accepted for tenant sites.
Completed indexing, production-scale reliability, and alert email delivery
have not been verified. Retry/backoff, suspension, and skip tests are local unit
tests, not Azure failure-injection tests.
