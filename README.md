# SharePoint bulk reindex

> **Work in progress:** Discovery and queue processing are implemented but both
> functions are disabled by default. Persistent run status, pause/stop controls,
> duplicate handling, and
> run summaries still need implementation. Do not enable live bulk processing
> until these safeguards are in place.

The system discovers SharePoint site collections when a user starts a run,
assigns a run ID and queues selected sites, then requests reindexing one site at
a time. A successful request means SharePoint accepted the request, not that
the search index has finished updating.

See the [solution architecture diagrams](docs/architecture.md) for the deployed
design and the scalability redesign in progress.

## Search-selected lists and libraries (redesign)

The asynchronous redesign supports optional search criteria on
`POST /api/reindex-runs`:

```json
{
  "ReportDestinationUrl": "https://contoso.sharepoint.com/sites/portal/Shared%20Documents",
  "SearchQuery": "RefinableString08:*",
  "CollapseSpecification": "ListId:1"
}
```

Supply both search fields or omit both. Search runs return `202 Accepted` with
`TargetType=List`, a run ID and report URLs. Discovery executes the saved query
asynchronously, pages results, and uses `SPSiteUrl`, `SPWebUrl` and `ListId` to
identify each affected list/library. Matching documents identify their owning
list; the document `Path` is not used as a list identity. The worker calls
`Request-PnPReIndexList` on the owning web, not a site-level reindex request.
Omitting search criteria retains site discovery and `Request-PnPReIndexWeb`.
Search failure never falls back to a broader site reindex.

Preview and full-run search discovery share the same REST requests, tenant-root
connection and pager. Full runs no longer rewrite the query for DocId paging.
They still validate and deduplicate list identities and apply the safety filters
below; preview preserves the raw search rows instead.

The existing site inclusion/exclusion filters and `REINDEX_MAX_SITES` still
apply; the limit counts distinct site collections, not lists.
`REINDEX_SITES_PER_TICK` limits targets per tick in either mode. Progress,
retries and reports distinguish lists within the same site by owning web and
list GUID. Reports include `TargetType`, `WebUrl` and `ListId`; selected and
processed target counts can exceed the site count.

### Verify the query with a search-only preview

**REST search-only preview with 50-row collapsed pages is deployed and verified.**
The example below returned HTTP 200 with two rows, one per matching list ID,
using managed identity. The earlier uncollapsed comparison returned 37 rows
for the same two list IDs. The CSV preserves SharePoint's returned rows without
additional deduplication.

```json
{
  "SearchQuery": "RefinableString08:*",
  "CollapseSpecification": "ListId:1",
  "PreviewMode": true
}
```

`StartReindexRun` executes the query and returns `200` with a downloadable CSV
containing one row per search result. `CollapseSpecification` may be omitted.
There is no extra grouping, list-ID normalization, deduplication, regex filtering,
site-state validation, or library-name lookup. Search-result `Title` and `Path`
can describe matching documents rather than the library itself.
The CSV columns are `Title`, `Path`, `SPSiteUrl`, `SPWebUrl`, `ListId`, and
`DocId`. Spreadsheet formula values are neutralized when exporting.

Preview uses managed identity search at the configured tenant root site. It
posts to `/_api/search/postquery` with the Modern Search client properties and
Local SharePoint Results source. KQL is sent in `QueryTemplate` as
`{searchTerms} <SearchQuery>`, with empty `Querytext`, matching the fixed-query
web part request shape. It does not inherit a web part's user or page context.
It requires no report destination, storage client, discovery/worker execution,
run registration, queue message or SharePoint report. Only the start function
needs enabling, and the app settings are not changed.

Collapsed searches in both modes use 50-row pages; previews without collapse retain 500-row
pages. Larger pages were observed to bypass SharePoint's collapse processing.
All pages are requested with the same query and collapse specification, using
`StartRow` pagination and SharePoint's default result ordering, continuing to an
empty page even after short collapsed pages. SharePoint's maximum `StartRow` of
50,000 applies to both modes. Exceeding it fails without partial CSV or work
registration; the full run does not switch to a different query. This search
limit does not affect tenant-wide site discovery without search criteria.
Large previews remain subject to Azure's 230-second HTTP response timeout.
Search results can change during paging or between a preview and a later run.

`PreviewMode` must be a JSON boolean. If false or omitted, the existing
asynchronous reindex flow is used. The independent `REINDEX_TEST_MODE` setting
still prevents reindex requests for those runs, but does not choose the
search-only CSV endpoint behaviour. After reviewing the CSV, start a separate
reindex run; search will execute again and may select different libraries.

Search only sees indexed content accessible to the managed identity. Empty,
unindexed or security-trimmed lists may not be returned. For reindex runs,
OneDrive results are excluded, and deleted/renamed site results are excluded
with warnings.
Stale list results are checked by the worker and recorded as skipped if the
list no longer exists. Search collapse is not a guarantee of global uniqueness
across pages; discovery also deduplicates list identities.

**Deployment status:** the redesign's infrastructure and code have been deployed
to the test environment, including the shared preview/full-run search pager.
The updated preview returned HTTP 200 with the same two list IDs as the earlier
verified preview. The renamed worker subsequently completed a live search-selected
run with both library reindex requests accepted and final CSV/HTML reports
published. This confirms request acceptance, not completed SharePoint indexing.
All five functions are disabled again and `REINDEX_TEST_MODE` remains true.
The original site filter, site limit, tick limit and tick budget were restored.
The 126 focused checks pass,
but the legacy test suite still has 69 unresolved redesign failures.
The worker is now named `ProcessIndexListsOrSites`.
Before deploying renamed code to an existing app, follow the
[worker rename migration](docs/deployment.md#worker-rename) to keep the new function disabled.
The sections below describe the earlier site-queue implementation.
See [search-run deployment notes](docs/deployment.md#search-selected-runs-redesign),
including the tick-budget requirements observed during live verification.

## Functions

- [StartReindexRun](src/functions/StartReindexRun/run.ps1) runs once per
  function-key-protected HTTP POST to `/api/reindex-runs` and
  enumerates detailed site collections (excluding
OneDrive and redirect sites, but retaining matching team channel sites),
  applies the configured include/exclude regular expressions and site limit,
  and enqueues one JSON message per selected site in `reindex-sites`.
  Each message contains `RunId`, `SiteUrl`, `Template`, boolean `TestMode`, and
  the request's validated `ReportDestinationUrl`.
  A missing inclusion expression or an exceeded site limit fails selection
  before any messages are submitted. This function never requests reindexing.
- [ProcessIndexListsOrSites](src/functions/ProcessIndexListsOrSites/run.ps1) runs on a
  monitored UTC timer (`REINDEX_PROCESSING_SCHEDULE`, default `0 * * * * *`).
  Each execution reads at most one message, so it processes at most one site per
  minute under normal operation. It does not drain the queue in a single execution.
  It validates the message against the current filters, probes tenant access,
  and checks the site's current URL, lock state, and archive status before
  connecting using managed identity and calling `Request-PnPReIndexWeb`.
  Deleted/renamed, redirect, read-only, no-access, archived, and reactivating sites
  are logged as skipped and acknowledged; it never unlocks or reactivates sites.
  If either the message or the current app setting is in test mode, it logs
  the preview and consumes the message without requesting reindexing.
  Each outcome is written to the `ReindexSites` table before the message is
  acknowledged.
- [PublishReindexReports](src/functions/PublishReindexReports/run.ps1) runs
  every five minutes. It republishes the SharePoint report for each run whose
  progress has changed since the last publication. It never reads the queue
  or requests reindexing. It is disabled by default
  (`AzureWebJobs.PublishReindexReports.Disabled=true`).

Messages have at-least-once delivery. For runs started with report tracking, a
duplicate message whose site already has a recorded outcome (`RequestAccepted`,
`Skipped`, `Failed` or `Preview`) is acknowledged without another request. A
request can still repeat if SharePoint accepted it but the outcome could not be
saved or the message could not be deleted. The timer explicitly receives, processes, and
acknowledges messages using the Queue Storage REST API with managed identity.
A received message is invisible for ten minutes, longer than the five-minute
function timeout. Failures leave it in the queue for a later timer tick; on the
fifth failed dequeue for other errors the script copies it to `reindex-sites-poison` before
deleting the original. A poison-copy failure leaves the original untouched.
Acknowledgement failures can cause successful requests to be repeated.
SharePoint HTTP 429/503 instead sets a global cooldown using `Retry-After`
(seconds or HTTP date), or exponential backoff when absent. Throttling does not
move a message to poison, even after five dequeues. The message's ten-minute
invisibility can delay its retry beyond the cooldown.

Confirmed tenant-wide authentication/authorization failures suspend the worker
without consuming more messages. A site-specific 401/403 is skipped only after
a fresh tenant probe succeeds; an inconclusive probe retains the work.
The global cooldown/suspension is persisted in `ReindexRuns`, partition `System`,
row `Worker`, and checked before receiving a message. Storage/control errors
fail closed. See [recovery instructions](docs/deployment.md#worker-cooldown-and-authentication-recovery).

Azure's monitored timer coordinates a single active execution across instances
of this Function App using host storage. Do not deploy another consumer or invoke
the worker administratively against the same queue while processing is active.
## Run progress and reports

Azure Table Storage is the authoritative progress store (same storage account,
managed identity access):

- `ReindexRuns`, partition `Run`, row = run ID: producer status (`Preparing`,
  `Queued`, `Failed`), selected/submitted counts, report destination and URLs,
  and report publication markers (`ReportVersion`, `ReportPublishedVersion`,
  `ReportPublishedUtc`, `ReportStatus`, `ReportError`).
- `ReindexSites`, partition = run ID, row = site key: `SiteUrl`, `Template`,
  `Status` (`Pending`, `Processing`, `RequestAccepted`, `Skipped`, `Failed`,
  `Preview`), `Reason`, `ErrorMessage`, `Attempts`, `UpdatedUtc`.

Each run writes `report.csv` and `report.html` to
`<ReportDestinationUrl>/ReindexReports/<run-id>/`. Reports are created before any
work is queued, then refreshed by `PublishReindexReports` within about five
minutes of a change. The overall status is `Running`, `Completed`,
`CompletedWithFailures` or `StartFailed`. A run is complete only when every
selected site has a recorded outcome. Retries return a site to `Pending` with
the last error. On the fifth failed dequeue the message is copied to poison and
the site is marked `Failed`. CSV cells that start with `=`, `+`, `-` or `@` are
prefixed with `'` so spreadsheets don't run them as formulas, and HTML values
are encoded.

Who can read the reports is controlled by the destination library's SharePoint
permissions. SharePoint usually downloads HTML files instead of displaying them;
open the downloaded file locally. `RequestAccepted` means SharePoint accepted
the request, not that indexing has finished. Runs started before report
tracking existed, and their queued messages, are still processed but have no
report and are not backfilled.

Azure deployment and a one-site preview have been verified in Sweden Central
with PowerShell 7.6 and PnP.PowerShell 3.5.0. Live requests have also been accepted;
this does not verify completed indexing or production-scale reliability.
Alert email delivery has not been verified; see the [deployment guide](docs/deployment.md#verified-deployment-scope).

Both functions log failures with the run ID, operation, and site URL when
available, then rethrow the original exception. Configuration, module loading,
discovery, serialization, connection, and reindex failures are not silently
ignored. The host sends output-binding messages only after the producer finishes
successfully. A run recorded as `Failed` should therefore have no delivered
work. Host-side delivery failures are recorded by the Functions runtime rather
than by the script. If a `Queued` run's sites stay `Pending` long after
processing should have finished, check the runtime logs. The timer implements retry/poison handling;
unclassified failures retain the existing retry/poison behavior.

## Create and deploy the Azure resources

**Yes: log in to Azure before running either deployment script.** Neither script
logs you in, selects a subscription, or creates a resource group for you.
Use PowerShell 7.6 and run commands from the repository root in the same terminal.
Deployments create billable resources.

Follow the [complete setup guide](docs/deployment.md) for tool installation,
required permissions, region selection, parameter examples, SharePoint access,
and a safe first run. The deployment sequence is:

```powershell
# Replace these values before running.
$tenantId = '<Entra-tenant-ID>'
$subscriptionId = '<Azure-subscription-ID>'
$resourceGroup = 'rg-sharepoint-reindex-test'
$location = '<supported-Flex-location>'
$functionAppName = '<unique-name-from-your-parameter-file>'

az login --tenant $tenantId
az account set --subscription $subscriptionId
az account show --query '{subscription:name,tenantId:tenantId}' --output table

# Create the group unless your administrator has already provided one.
az group create --name $resourceGroup --location $location

# Copy once, then edit this file with your tenant, unique names, and site filter.
Copy-Item .\infra\parameters\example.bicepparam .\infra\parameters\local.bicepparam
# Put this human operator ID in the file's queueReaderObjectId parameter.
az ad signed-in-user show --query id --output tsv
# STOP here until you have edited and saved local.bicepparam.

.\scripts\Deploy-Infrastructure.ps1 -ResourceGroup $resourceGroup `
    -ParameterFile .\infra\parameters\local.bicepparam
.\scripts\Deploy-Functions.ps1 -FunctionAppName $functionAppName
```

Stop if any step fails; do not run the next command. Creating the resources and
publishing the code are separate steps. Afterward, grant the identity SharePoint
access as described in the [setup guide](docs/deployment.md#6-grant-sharepoint-access).
Both functions remain disabled until you explicitly enable them.
Bicep also grants the specified operator read-only access to queue messages;
the portal must be signed in as that user.

The Function App uses a user-assigned managed identity. An administrator must
grant it the SharePoint **application** permission `Sites.FullControl.All`
before discovery works; Azure RBAC permissions alone do not grant SharePoint
access. See [SharePoint admin API authorization](https://learn.microsoft.com/en-us/sharepoint/dev/sp-add-ins/sharepoint-admin-apis-authentication-and-authorization)
and [PnP managed identity setup](https://pnp.github.io/powershell/articles/azurefunctions.html).
Flex Consumption requires PnP PowerShell to be packaged with the app; the
deployment script downloads the pinned version into a temporary staging
directory. Flex Consumption does not support PowerShell managed dependencies,
so `requirements.psd1` is not used.

Once permissions and a restrictive site filter are configured, an operator
can enable a queued preview by setting both
`AzureWebJobs.StartReindexRun.Disabled` and
`AzureWebJobs.ProcessIndexListsOrSites.Disabled` to `false`, and set
`AzureWebJobs.PublishReindexReports.Disabled` to `false` to keep reports
updated. Keep `REINDEX_TEST_MODE`
set to `true`. The scripts reject missing or invalid test-mode settings.
Setting it to `false` allows live messages to request reindexing; previously
queued preview messages remain previews. Preview messages are consumed, so a
new run is needed to submit live work. URLs are logged, so restrict access and
configure retention appropriately.

## Start a run manually

After enabling the functions, submit one POST per intended run:

```powershell
$headers = @{ 'x-functions-key' = $env:REINDEX_FUNCTION_KEY }
$body = @{
    ReportDestinationUrl = 'https://contoso.sharepoint.com/sites/ProvisioningPortalA/Shared%20Documents'
} | ConvertTo-Json
Invoke-RestMethod -Method Post `
    -Uri 'https://<function-app>.azurewebsites.net/api/reindex-runs' -Headers $headers `
    -ContentType 'application/json' -Body $body
```

Supply the function key securely; do not commit it. The request does not accept
site filters in its body: configure filters in Function App settings beforehand.
The JSON body must contain `ReportDestinationUrl`, an HTTPS document library or
folder URL in the configured tenant, without credentials, a custom port, query,
or fragment. Missing/invalid destinations return HTTP 400 before SharePoint
discovery or queue submission. Existing callers must now supply this body.
The destination must be inside a discovered site collection that is not
read-only, archived or locked, and the folder must already exist. Otherwise the
run is marked `Failed` and nothing is queued. The `ReindexReports` subfolder is
created automatically.

The response contains `RunId`, `SelectedSites`, `TestMode`,
`ReportDestinationUrl`, `HtmlReportUrl`, and `CsvReportUrl`. Each repeated POST
creates a new run, so do not automatically retry an ambiguous HTTP timeout.
HTTP responses have an Azure platform timeout of approximately 230 seconds;
large tenant discovery may require an asynchronous start design in the future.
The worker begins processing queued work on its next scheduled tick.

## Validation

```powershell
Invoke-Pester -Path .\tests\unit -Output Detailed
az bicep build --file .\infra\main.bicep --stdout
az bicep build-params --file .\infra\parameters\example.bicepparam --stdout
```

The Bicep template compilation does not validate Azure deployment, identity
permissions, alert delivery, or PnP connectivity.
