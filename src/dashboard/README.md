# SharePoint reindex dashboard

SPFx web part for modern SharePoint pages. Reads `summary.json` directly from a
run's SharePoint report folder using the viewer's existing permissions. It has
no Azure API, function key, storage credential, or additional API permission
request. Report access is still governed by the document library's permissions.

The same package also contains the separate **Reindex discovery** operator web
part. It requires an Entra-protected API and administrator-approved permissions;
see the [operator deployment and security guide](../../docs/operator-web-part.md).
The progress web part continues to use SharePoint permissions without calling
that API.

## Build and install

Use Node.js 22.14 or newer within the 22 LTS line (or another version supported
by the `engines` field). This project uses SPFx 1.24.2 and its generated Heft
toolchain; keep the scaffold's compatible TypeScript version.

```powershell
Set-Location src\dashboard
npm ci
npm run build
```

The production build runs lint/type checks and tests, then creates
`sharepoint\solution\sharepoint-reindex-management.sppkg`. Upload the package to the tenant
or site collection app catalog and deploy it. Add **Reindex run progress** to a
modern page. No custom-script setting or Graph/Azure permission grant is needed.

The only property-pane setting is **Report library URL**, for example
`https://contoso.sharepoint.com/sites/reports/Shared%20Documents`. Use the direct
library URL, not a sharing link or library view. If the publisher's destination
is a folder within the library, use that folder's URL instead. The dashboard
looks for `ReindexReports` directly beneath this location and resolves the
owning SharePoint web automatically.

The page and reports must be on the same SharePoint host. Reports can be in a
different site collection on that host if the viewer can read them. The viewer
must also be able to enumerate the run folders. Existing web parts configured
with a run folder are migrated to that run's report destination.

The **Run history** selector defaults to **Newest run (automatic)**. Runs are
ordered by folder creation time, not report modification time: republishing an
old report must not make it the newest run. All history pages are read before
selection. Choose a dated run to inspect its details; that selection remains
pinned through refreshes. Switch back to automatic to follow new runs.
If the newest run has no summary yet, the dashboard reports that explicitly
instead of silently displaying an older run.

## Report publishing prerequisite

Deploy the updated Azure Function code separately. `Publish-ReindexReports`
now uploads `summary.json` after the existing CSV and HTML reports, and marks
the version published only after all three uploads succeed. The web part
does not start runs, enable functions, or change safety settings.

Existing report folders without `summary.json` show an explicit message, not
fabricated progress. Unchanged historical runs are not automatically backfilled
by enabling the timer: they require explicit republication with the updated
publisher. New runs use the new format automatically.

## What users see

- Run state, test-mode indicator, processed/total progress and site count.
- Accepted, pending, processing, skipped, failed and preview counts.
- Run-level failure details and links to the detailed CSV and HTML reports.
- Publication time and a stale-snapshot warning for nonterminal runs.
- Run-history selector, automatic checks every minute and a manual refresh button.

![Reindex run progress dashboard example](../../docs/images/reindex-run-progress.png)

The example shows a running 161-target reindex run with 102 processed targets:
102 accepted, 59 pending and no processing, skipped, failed or preview targets.
It also demonstrates the run-history selector, progress bar, report links,
automatic refresh description and publication status.

During discovery the denominator is unknown, so no percentage is shown.
Processed includes all terminal outcomes, not just accepted requests. Reports
normally publish about every five minutes; runs above 5,000 targets can publish
every 30 minutes. The dashboard cannot see worker cooldowns or determine
whether disabled functions caused a stale report. A stale warning is not
evidence that processing stopped. Refresh failures are visible; any retained
snapshot is explicitly labelled as old.

**Request acceptance is not SharePoint indexing completion.**

## Development

```powershell
npm run start
```

Set the hosted workbench URL in `config\serve.json` for your test tenant. The
workbench must have access to a real report folder. `npm run build` includes
focused tests for summary validation, discovery/empty runs, freshness, paginated
history, newest/pinned selection and SharePoint URL handling. Backend publication tests are in
[`Reindex.Dashboard.Tests.ps1`](../../tests/unit/Reindex.Dashboard.Tests.ps1).
