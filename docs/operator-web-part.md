# Reindex discovery web part

The **Reindex discovery** SPFx web part lets an authorized operator
enter a SharePoint Search KQL query, download a preview CSV, and request a
list/library reindex run. It calls a separate operator Function App. Existing
function-key endpoints and callers are unchanged.

The preview searches using the operator Function App's managed identity, not
the viewer's SharePoint permissions. It returns representative rows for distinct
lists, not a frozen set of targets. The later run searches again and applies the
existing discovery filters and limits, so the results can differ. The preview
can also time out for large result sets. A run is asynchronous; use the existing
progress dashboard to follow it. Request acceptance does not mean SharePoint
indexing has completed.

Preview and run discovery exclude tenant `/contentstorage/` URLs, used by
SharePoint Embedded containers. This URL-based rule does not identify containers
under other URL paths.

Preview CSVs include `Outcome` and `Error` columns. Individual result errors
are recorded while inventory continues; page or connection failures produce an
`Incomplete` row. Download the CSV to review errors. The updated web part
disables run start unless the backend confirms a complete inventory. Discovery
for an independently submitted run also stops before registering partial work.
Deploy the updated operator backend and install the matching SPFx package
together; the web part treats a missing completeness header as incomplete.

## Security boundary

The operator endpoint's anonymous Functions trigger **must be protected by
App Service authentication**. The template requires Entra authentication,
validates the token audience, and rejects unauthenticated requests. Never deploy
or expose this endpoint with App Service authentication disabled or bypassed:
the function trusts the platform-provided identity header. The function also
requires the API's `user_impersonation` delegated scope, verifies the tenant,
and requires the `Reindex.Operator` app role in the authenticated user's token.
Being a SharePoint Administrator alone does not grant this app role. Role
assignment changes may not take effect until a new token is issued.

No Microsoft Graph directory-role permissions are needed for operator
authorization. The existing user-assigned managed identity needs SharePoint application
permission `Sites.FullControl.All` to execute search and publish reports.
Grant it only after security review. This permission belongs to the service
identity and is not a user role.

SPFx API permission grants are shared by the SharePoint client extensibility
principal, not isolated to this web part. The API must enforce authorization
for every request, even if the page itself is restricted.

## Prepare and deploy

1. Register a single-tenant Entra API application named **SharePoint Reindex
   API**. Configure it for v2 access tokens, set an Application ID URI, and
   expose the delegated scope `user_impersonation`. In **App roles**, create an
   enabled role with value `Reindex.Operator` and allowed member type
   **Users/Groups**. Under **Enterprise applications**, assign that role to
   approved users or a suitable group. Group assignment may require Entra
   licensing. The `user_impersonation` scope belongs to this API registration;
   it is not a Microsoft Graph permission. An administrator must approve the
   SPFx package's API permission request in SharePoint API access after package
   deployment. If the registration has a different display name, update the
   resource name in `src/dashboard/config/package-solution.json` before building.
   Reject the obsolete `Reindex.Run` request from the earlier package.
2. Deploy `infra/operator.bicep` to the same resource group as the existing
   storage account. Supply the API client ID, Application ID URI, tenant ID,
   SharePoint origin, and the existing tenant host, admin URL, site-filter
   settings and existing managed identity name. The new app shares
   the existing identity and uses a separate deployment container. The
   operator function is disabled by default.
   Copy `infra/parameters/operator.example.bicepparam` to
   `infra/parameters/operator.local.bicepparam` and replace every placeholder.
   The local file is ignored by Git. Confirm the subscription and resource
   group before previewing and deploying:

   ```powershell
   az account show --query "{subscription:name, id:id, tenant:tenantId}" -o table
   az deployment group what-if --resource-group <resource-group> `
       --parameters infra\parameters\operator.local.bicepparam
   az deployment group create --resource-group <resource-group> `
       --parameters infra\parameters\operator.local.bicepparam
   ```

   Review the what-if output before creating resources. Deployment creates a
   separate Function App, plan and storage container. Redeploying the template replaces the operator app settings
   and resets the operator endpoint to disabled; it does not change the
   existing worker app.
3. Verify that the existing identity already has the SharePoint application
   permission listed above and the required Blob, Queue and Table access on the
   storage account. Sharing an identity means both Function Apps have all its
   permissions; do not attach it to any other app without security review.
4. Publish using `scripts/Deploy-OperatorFunctions.ps1 -FunctionAppName <name>`.
   It packages the shared implementation and PnP.PowerShell dependency. This
   does not publish to or alter the existing worker Function App.
5. In `src/dashboard/src/webparts/reindexOperator/OperatorConfig.ts`, set
   `operatorApiUrl` to the new app's HTTPS
   `https://<app>.azurewebsites.net/api/operator/reindex-runs` endpoint and
   `operatorApiResource` to the API's Application ID URI. These are build-time
   values, not page properties, so a page editor cannot redirect access tokens.
   Build `sharepoint-reindex-management.sppkg` and deploy it as described in the
   dashboard README. The package built with blank settings is not configured
   for operator use.
6. Confirm the new app's authentication, audience and CORS configuration,
   permissions, and deployment. In a test tenant, enable only the operator
   function and test an unauthenticated caller, a signed-in user without the
   app role, and an assigned operator. Test group assignment if used. Confirm
   failures are denied and browser preflight succeeds. Do not rely solely on
   UI visibility. An HTTP 403 displays an access-denied message directing the
   user to the security group or app-role assignment; a new token may be needed
   after access changes.
7. Test a small KQL preview and a dry-run start. The operator app's
   `REINDEX_TEST_MODE` determines the new run's test-mode flag; the existing
   worker app's `REINDEX_TEST_MODE` independently prevents live requests when
   true. Discovery and worker filters and per-tick limits come from the **existing**
   Function App, so keep the two apps' settings aligned. The existing
   discovery, worker and publisher functions must be enabled separately for a
   run to progress.

There is no total site-count cap: every search-selected list in matching sites
can be registered, subject to the existing include/exclude filters and
per-tick processing limits. Search discovery still fails if SharePoint's
50,000 raw-result paging limit is exceeded, and preview results do not guarantee
that a later run will select the same targets.

The operator app defaults to test mode and its endpoint is disabled. Neither
deployment nor page installation enables the existing processing functions.
Avoid automatic retries of failed or timed-out start requests: the server may
already have created a run. Check reports before retrying.

The issuer configuration targets the commercial Microsoft cloud. The tenant
must validate authentication, CORS, app-role assignments and permission
propagation end to end before production use.
