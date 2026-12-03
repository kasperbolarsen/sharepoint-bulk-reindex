using '../main.bicep'

param storageAccountName = 'replacewithuniquestorage'
param functionAppName = 'replace-with-unique-function-app'
param alertEmail = 'operator@example.com'
// Replace with the operator's Entra object ID; see docs/deployment.md.
param queueReaderObjectId = '00000000-0000-0000-0000-000000000000'
param tenantHost = 'contoso.sharepoint.com'
param tenantAdminUrl = 'https://contoso-admin.sharepoint.com'
param siteIncludePattern = '^https://contoso\\.sharepoint\\.com/sites/test-'
// Throughput: start with one site per tick and raise cautiously while watching for throttling.
param sitesPerTick = 1
param tickBudgetSeconds = 45
