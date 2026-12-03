@description('Azure region supporting Flex Consumption and PowerShell 7.6.')
param location string = resourceGroup().location

@description('A globally unique lowercase storage account name.')
@minLength(3)
@maxLength(24)
param storageAccountName string

@description('A globally unique Function App name.')
param functionAppName string

@description('Email address for operational alerts.')
@minLength(5)
param alertEmail string

@description('Entra object ID of the human operator who needs read-only access to queue messages.')
@minLength(36)
@maxLength(36)
param queueReaderObjectId string

@description('Six-field NCRONTAB schedule for worker ticks, in UTC.')
param processingSchedule string = '0 * * * * *'

@description('SharePoint tenant host, for example contoso.sharepoint.com.')
param tenantHost string

@description('SharePoint tenant admin URL.')
param tenantAdminUrl string

@description('Required regular expression selecting sites; empty means no sites can be selected.')
param siteIncludePattern string = ''

@description('Optional regular expression excluding sites.')
param siteExcludePattern string = ''

@description('Maximum number of sites that a run may select.')
@minValue(1)
param maxSites int = 100

@description('Maximum sites the worker starts per tick. Start with 1 and increase cautiously to avoid SharePoint throttling.')
@minValue(1)
@maxValue(100)
param sitesPerTick int = 1

@description('Seconds after which a worker tick starts no further sites. Keep below the tick interval.')
@minValue(10)
@maxValue(240)
param tickBudgetSeconds int = 45

var suffix = uniqueString(resourceGroup().id, functionAppName)
var deploymentContainerName = 'function-deployments'
var storageRoles = [
  'b7e6dc6d-f1e8-4753-8033-0f276bb0955b' // Storage Blob Data Owner
  '974c5e8b-45b9-4653-ba55-5f855dd0fb88' // Storage Queue Data Contributor
  '0a9a7e1f-b9d0-4cc4-a60d-0319b160aaa3' // Storage Table Data Contributor
]

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-reindex-${suffix}'
  location: location
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: storageAccountName
  location: location
  kind: 'StorageV2'
  sku: {
    name: 'Standard_LRS'
  }
  properties: {
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }

  resource blobs 'blobServices' = {
    name: 'default'
    resource deployments 'containers' = {
      name: deploymentContainerName
      properties: {
        publicAccess: 'None'
      }
    }
  }

  resource queues 'queueServices' = {
    name: 'default'
    resource discovery 'queues' = {
      name: 'reindex-discovery'
    }
    resource discoveryPoison 'queues' = {
      name: 'reindex-discovery-poison'
    }
  }

  resource tables 'tableServices' = {
    name: 'default'
    resource runs 'tables' = {
      name: 'ReindexRuns'
    }
    resource sites 'tables' = {
      name: 'ReindexSites'
    }
    resource work 'tables' = {
      name: 'ReindexWork'
    }
  }
}

resource storageRoleAssignments 'Microsoft.Authorization/roleAssignments@2022-04-01' = [for roleId in storageRoles: {
  scope: storage
  name: guid(storage.id, identity.id, roleId)
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roleId)
  }
}]

resource queueReaderRoleAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: storage
  name: guid(storage.id, queueReaderObjectId, 'Storage Queue Data Reader')
  properties: {
    principalId: queueReaderObjectId
    principalType: 'User'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '19e7f393-937e-4f77-808e-94535e297925')
  }
}

resource workspace 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-reindex-${suffix}'
  location: location
  properties: {
    retentionInDays: 30
    sku: {
      name: 'PerGB2018'
    }
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-reindex-${suffix}'
  location: location
  kind: 'web'
  properties: {
    Application_Type: 'web'
    WorkspaceResourceId: workspace.id
    DisableLocalAuth: true
  }
}

resource monitoringRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: insights
  name: guid(insights.id, identity.id, 'monitoring-metrics-publisher')
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', '3913510d-42f4-4e42-8a64-420c390055eb')
  }
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: 'plan-reindex-${suffix}'
  location: location
  kind: 'functionapp'
  sku: {
    name: 'FC1'
    tier: 'FlexConsumption'
  }
  properties: {
    reserved: true
  }
}

resource app 'Microsoft.Web/sites@2024-04-01' = {
  name: functionAppName
  location: location
  kind: 'functionapp,linux'
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identity.id}': {}
    }
  }
  properties: {
    serverFarmId: plan.id
    httpsOnly: true
    siteConfig: {
      minTlsVersion: '1.2'
    }
    functionAppConfig: {
      deployment: {
        storage: {
          type: 'blobContainer'
          value: '${storage.properties.primaryEndpoints.blob}${deploymentContainerName}'
          authentication: {
            type: 'UserAssignedIdentity'
            userAssignedIdentityResourceId: identity.id
          }
        }
      }
      runtime: {
        name: 'powershell'
        version: '7.6'
      }
      scaleAndConcurrency: {
        maximumInstanceCount: 40
        instanceMemoryMB: 2048
      }
    }
  }
  dependsOn: [
    storageRoleAssignments
    monitoringRole
  ]

  resource settings 'config' = {
    name: 'appsettings'
    properties: {
      AzureWebJobsStorage__accountName: storage.name
      AzureWebJobsStorage__credential: 'managedidentity'
      AzureWebJobsStorage__clientId: identity.properties.clientId
      ReindexQueue__queueServiceUri: storage.properties.primaryEndpoints.queue
      ReindexQueue__credential: 'managedidentity'
      ReindexQueue__clientId: identity.properties.clientId
      APPLICATIONINSIGHTS_CONNECTION_STRING: insights.properties.ConnectionString
      APPLICATIONINSIGHTS_AUTHENTICATION_STRING: 'ClientId=${identity.properties.clientId};Authorization=AAD'
      REINDEX_STORAGE_ACCOUNT: storage.name
      REINDEX_MANAGED_IDENTITY_CLIENT_ID: identity.properties.clientId
      REINDEX_TENANT_HOST: tenantHost
      REINDEX_TENANT_ADMIN_URL: tenantAdminUrl
      REINDEX_SITE_INCLUDE_PATTERN: siteIncludePattern
      REINDEX_SITE_EXCLUDE_PATTERN: siteExcludePattern
      REINDEX_MAX_SITES: string(maxSites)
      REINDEX_PROCESSING_SCHEDULE: processingSchedule
      REINDEX_SITES_PER_TICK: string(sitesPerTick)
      REINDEX_TICK_BUDGET_SECONDS: string(tickBudgetSeconds)
      REINDEX_TEST_MODE: 'true'
      'AzureWebJobs.StartReindexRun.Disabled': 'true'
      'AzureWebJobs.DiscoverReindexSites.Disabled': 'true'
      'AzureWebJobs.ControlReindexRun.Disabled': 'true'
      'AzureWebJobs.ProcessIndexListsOrSites.Disabled': 'true'
      'AzureWebJobs.PublishReindexReports.Disabled': 'true'
    }
  }
}

resource actionGroup 'Microsoft.Insights/actionGroups@2023-01-01' = {
  name: 'ag-reindex-${suffix}'
  location: 'global'
  properties: {
    groupShortName: 'reindex'
    enabled: true
    emailReceivers: [
      {
        name: 'operator'
        emailAddress: alertEmail
        useCommonAlertSchema: true
      }
    ]
  }
}

resource exceptionAlert 'Microsoft.Insights/metricAlerts@2018-03-01' = {
  name: 'reindex-exceptions-${suffix}'
  location: 'global'
  properties: {
    description: 'Function App exceptions require operator investigation.'
    severity: 2
    enabled: true
    scopes: [
      insights.id
    ]
    evaluationFrequency: 'PT5M'
    windowSize: 'PT5M'
    criteria: {
      'odata.type': 'Microsoft.Azure.Monitor.SingleResourceMultipleMetricCriteria'
      allOf: [
        {
          name: 'exceptions'
          metricNamespace: 'Microsoft.Insights/components'
          metricName: 'exceptions/count'
          operator: 'GreaterThan'
          threshold: 0
          timeAggregation: 'Count'
          criterionType: 'StaticThresholdCriterion'
        }
      ]
    }
    actions: [
      {
        actionGroupId: actionGroup.id
      }
    ]
  }
}

output functionAppName string = app.name
output managedIdentityPrincipalId string = identity.properties.principalId
output managedIdentityClientId string = identity.properties.clientId
output storageAccountName string = storage.name
