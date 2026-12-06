@description('Azure region for identity and backup storage resources.')
param location string

@description('Naming prefix for resources.')
param namePrefix string

@description('Deterministic unique suffix (e.g., uniqueString(resourceGroup().id)) for globally unique storage account naming.')
@minLength(3)
param uniqueSuffix string

@description('Tags applied to identity and storage resources.')
param tags object = {}

@description('Resource ID of the Minecraft VM subnet (used when VNet storage firewall restriction is enabled).')
param vmSubnetId string

@description('Name of the Blob container holding off-VM Minecraft world backups.')
param backupContainerName string = 'backups'

@description('Number of days to retain automated world backup archives in Azure Blob Storage.')
@minValue(1)
@maxValue(365)
param backupRetentionDays int = 14

@description('When true, locks the Storage Account network firewall to the Minecraft VM subnet only (blocks browsing backups from local IP until whitelisted). Keyless Entra RBAC is always enforced.')
param restrictStorageToVnet bool = false

var sanitizedPrefix = replace(replace(toLower(namePrefix), '-', ''), '_', '')
var storageAccountName = take('${sanitizedPrefix}bk${toLower(uniqueSuffix)}', 24)

// Built-in Azure RBAC Role: Storage Blob Data Contributor
var storageBlobDataContributorRoleId = subscriptionResourceId(
  'Microsoft.Authorization/roleDefinitions',
  'ba92f5b4-2d11-453d-a403-e96b0029c9fe'
)

resource uami 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: '${namePrefix}-mc-uami'
  location: location
  tags: tags
}

resource storageAccount 'Microsoft.Storage/storageAccounts@2025-06-01' = {
  name: storageAccountName
  location: location
  tags: tags
  sku: {
    name: 'Standard_LRS'
  }
  kind: 'StorageV2'
  properties: {
    accessTier: 'Hot'
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
    allowBlobPublicAccess: false
    allowSharedKeyAccess: false
    defaultToOAuthAuthentication: true
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      bypass: 'AzureServices'
      defaultAction: restrictStorageToVnet ? 'Deny' : 'Allow'
      virtualNetworkRules: restrictStorageToVnet
        ? [
            {
              id: vmSubnetId
              action: 'Allow'
            }
          ]
        : []
    }
  }
}

resource blobService 'Microsoft.Storage/storageAccounts/blobServices@2025-06-01' = {
  parent: storageAccount
  name: 'default'
  properties: {
    deleteRetentionPolicy: {
      enabled: true
      days: 7
    }
  }
}

resource backupContainer 'Microsoft.Storage/storageAccounts/blobServices/containers@2025-06-01' = {
  parent: blobService
  name: backupContainerName
  properties: {
    publicAccess: 'None'
  }
}

resource lifecyclePolicy 'Microsoft.Storage/storageAccounts/managementPolicies@2025-06-01' = {
  parent: storageAccount
  name: 'default'
  properties: {
    policy: {
      rules: [
        {
          enabled: true
          name: 'prune-expired-minecraft-backups'
          type: 'Lifecycle'
          definition: {
            actions: {
              baseBlob: {
                delete: {
                  daysAfterModificationGreaterThan: backupRetentionDays
                }
              }
            }
            filters: {
              blobTypes: [
                'blockBlob'
              ]
              prefixMatch: [
                '${backupContainerName}/'
              ]
            }
          }
        }
      ]
    }
  }
}

resource blobDataContributorAssignment 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(backupContainer.id, uami.id, storageBlobDataContributorRoleId)
  scope: backupContainer
  properties: {
    roleDefinitionId: storageBlobDataContributorRoleId
    principalId: uami.properties.principalId
    principalType: 'ServicePrincipal'
  }
}

output uamiId string = uami.id
output uamiClientId string = uami.properties.clientId
output storageAccountName string = storageAccount.name
output backupContainerName string = backupContainer.name
