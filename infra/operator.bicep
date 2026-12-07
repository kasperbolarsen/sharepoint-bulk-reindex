@description('Name of the separate operator Function App.')
param operatorFunctionAppName string

@description('Existing reindex storage account in this resource group.')
param storageAccountName string

@description('Existing user-assigned managed identity in this resource group.')
param managedIdentityName string

@description('Application (client) ID of the Entra API registration.')
param apiClientId string

@description('Application ID URI of the Entra API registration.')
param apiAudience string

@description('Microsoft Entra tenant ID.')
param tenantId string

@description('Origin of the SharePoint site hosting the web part.')
param sharePointOrigin string

@description('SharePoint tenant host.')
param tenantHost string

@description('SharePoint tenant administrator URL.')
param tenantAdminUrl string

@description('Existing site inclusion regular expression.')
param siteIncludePattern string

@description('Existing site exclusion regular expression.')
param siteExcludePattern string = ''

@description('Use true until live execution is explicitly approved.')
@allowed(['true', 'false'])
param testMode string = 'true'

param location string = resourceGroup().location

var suffix = uniqueString(resourceGroup().id, operatorFunctionAppName)
var deploymentContainerName = 'operator-function-deployments'

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' existing = {
  name: storageAccountName
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' existing = {
  parent: storage
  name: 'default'
}

resource deployments 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blobService
  name: deploymentContainerName
  properties: {
    publicAccess: 'None'
  }
}

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' existing = {
  name: managedIdentityName
}

resource plan 'Microsoft.Web/serverfarms@2024-04-01' = {
  name: 'plan-reindex-operator-${suffix}'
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
  name: operatorFunctionAppName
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
      cors: {
        allowedOrigins: [sharePointOrigin]
      }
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
        maximumInstanceCount: 10
        instanceMemoryMB: 2048
      }
    }
  }
  dependsOn: [
    deployments
  ]

  resource settings 'config' = {
    name: 'appsettings'
    properties: {
      AzureWebJobsStorage__accountName: storage.name
      AzureWebJobsStorage__credential: 'managedidentity'
      AzureWebJobsStorage__clientId: identity.properties.clientId
      REINDEX_STORAGE_ACCOUNT: storage.name
      REINDEX_MANAGED_IDENTITY_CLIENT_ID: identity.properties.clientId
      REINDEX_OPERATOR_TENANT_ID: tenantId
      REINDEX_TENANT_HOST: tenantHost
      REINDEX_TENANT_ADMIN_URL: tenantAdminUrl
      REINDEX_SITE_INCLUDE_PATTERN: siteIncludePattern
      REINDEX_SITE_EXCLUDE_PATTERN: siteExcludePattern
      REINDEX_TEST_MODE: testMode
      'AzureWebJobs.StartOperatorReindexRun.Disabled': 'true'
    }
  }

  resource auth 'config' = {
    name: 'authsettingsV2'
    properties: {
      platform: {
        enabled: true
      }
      globalValidation: {
        requireAuthentication: true
        unauthenticatedClientAction: 'Return401'
      }
      identityProviders: {
        azureActiveDirectory: {
          enabled: true
          registration: {
            clientId: apiClientId
            openIdIssuer: '${environment().authentication.loginEndpoint}${tenantId}/v2.0'
          }
          validation: {
            allowedAudiences: [
              apiAudience
              apiClientId
            ]
          }
        }
      }
    }
  }
}

output functionAppName string = app.name
output managedIdentityPrincipalId string = identity.properties.principalId
