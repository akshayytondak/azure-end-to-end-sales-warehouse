// ADLS Gen2 + Data Factory + Azure SQL (serverless), joined by a managed identity. No passwords or keys.
targetScope = 'resourceGroup'

@description('Azure region for all resources.')
param location string = resourceGroup().location

@description('Short prefix used in resource names.')
@minLength(3)
@maxLength(8)
param prefix string = 'saleswh'

@description('Base URL that the file paths given to the pipeline are added to.')
param sourceBaseUrl string = 'https://raw.githubusercontent.com/'

@description('Use the free monthly Azure SQL Database allowance. The database pauses when it is used up. Set to false if your subscription or region does not offer it.')
param useFreeLimit bool = true

@description('Display name stored for the SQL administrator (you). Sign-in uses your object ID, not this text.')
param sqlAdminName string = deployer().userPrincipalName

var suffix = take(uniqueString(resourceGroup().id), 10)
var blobDataContributor = subscriptionResourceId('Microsoft.Authorization/roleDefinitions', 'ba92f5b4-2d11-453d-a403-e96b0029c9fe')

resource sqlServer 'Microsoft.Sql/servers@2023-08-01' = {
  name: 'sql-${prefix}-${suffix}'
  location: location
  properties: {
    minimalTlsVersion: '1.2'
    administrators: {
      administratorType: 'ActiveDirectory'
      principalType: 'User'
      login: sqlAdminName
      sid: deployer().objectId
      tenantId: tenant().tenantId
      azureADOnlyAuthentication: true // SQL logins with passwords are switched off
    }
  }
}

// Lets Azure services (Data Factory, Cloud Shell) reach the server. They must still sign in with Entra ID.
resource allowAzure 'Microsoft.Sql/servers/firewallRules@2023-08-01' = {
  parent: sqlServer
  name: 'AllowAllWindowsAzureIps'
  properties: { startIpAddress: '0.0.0.0', endIpAddress: '0.0.0.0' }
}

resource database 'Microsoft.Sql/servers/databases@2023-08-01' = {
  parent: sqlServer
  name: 'warehouse'
  location: location
  sku: { name: 'GP_S_Gen5', tier: 'GeneralPurpose', family: 'Gen5', capacity: 1 }
  properties: union({
    minCapacity: json('0.5')
    autoPauseDelay: useFreeLimit ? 60 : 15 // idle minutes before compute pauses; the free offer accepts only 60
    maxSizeBytes: 34359738368
    requestedBackupStorageRedundancy: 'Local'
  }, useFreeLimit ? {
    useFreeLimit: true
    freeLimitExhaustionBehavior: 'AutoPause'
  } : {})
}

resource storage 'Microsoft.Storage/storageAccounts@2023-05-01' = {
  name: toLower('${prefix}${suffix}')
  location: location
  sku: { name: 'Standard_LRS' }
  kind: 'StorageV2'
  properties: {
    isHnsEnabled: true
    allowSharedKeyAccess: false
    allowBlobPublicAccess: false
    minimumTlsVersion: 'TLS1_2'
    supportsHttpsTrafficOnly: true
  }
}

resource blob 'Microsoft.Storage/storageAccounts/blobServices@2023-05-01' = {
  parent: storage
  name: 'default'
}

resource bronze 'Microsoft.Storage/storageAccounts/blobServices/containers@2023-05-01' = {
  parent: blob
  name: 'bronze'
}

resource factory 'Microsoft.DataFactory/factories@2018-06-01' = {
  name: 'adf-${prefix}-${suffix}'
  location: location
  identity: { type: 'SystemAssigned' }
}

resource factoryRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: storage
  name: guid(storage.id, factory.id, blobDataContributor)
  properties: {
    roleDefinitionId: blobDataContributor
    principalId: factory.identity.principalId
    principalType: 'ServicePrincipal'
  }
}

// The person deploying needs data access too, to look at the raw files.
resource deployerRole 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: storage
  name: guid(storage.id, deployer().objectId, blobDataContributor)
  properties: {
    roleDefinitionId: blobDataContributor
    principalId: deployer().objectId
  }
}

resource lsSql 'Microsoft.DataFactory/factories/linkedservices@2018-06-01' = {
  parent: factory
  name: 'ls_sql'
  properties: {
    type: 'AzureSqlDatabase'
    typeProperties: {
      server: sqlServer.properties.fullyQualifiedDomainName
      database: database.name
      encrypt: 'mandatory'
      trustServerCertificate: false
      authenticationType: 'SystemAssignedManagedIdentity'
    }
  }
}

resource lsLake 'Microsoft.DataFactory/factories/linkedservices@2018-06-01' = {
  parent: factory
  name: 'ls_lake'
  properties: {
    type: 'AzureBlobFS'
    typeProperties: {
      url: storage.properties.primaryEndpoints.dfs // URL only = managed identity auth
    }
  }
}

resource lsHttp 'Microsoft.DataFactory/factories/linkedservices@2018-06-01' = {
  parent: factory
  name: 'ls_http'
  properties: {
    type: 'HttpServer'
    typeProperties: {
      url: sourceBaseUrl
      authenticationType: 'Anonymous'
      enableServerCertificateValidation: true
    }
  }
}

resource dsHttp 'Microsoft.DataFactory/factories/datasets@2018-06-01' = {
  parent: factory
  name: 'ds_http_file'
  properties: {
    type: 'Binary'
    linkedServiceName: { referenceName: lsHttp.name, type: 'LinkedServiceReference' }
    parameters: { path: { type: 'String' } }
    typeProperties: {
      location: {
        type: 'HttpServerLocation'
        relativeUrl: { value: '@dataset().path', type: 'Expression' }
      }
    }
  }
}

var bronzeLocation = {
  type: 'AzureBlobFSLocation'
  fileSystem: 'bronze'
  folderPath: { value: '@dataset().folder', type: 'Expression' }
  fileName: { value: '@dataset().file', type: 'Expression' }
}

resource dsBronzeRaw 'Microsoft.DataFactory/factories/datasets@2018-06-01' = {
  parent: factory
  name: 'ds_bronze_raw'
  properties: {
    type: 'Binary'
    linkedServiceName: { referenceName: lsLake.name, type: 'LinkedServiceReference' }
    parameters: { folder: { type: 'String' }, file: { type: 'String' } }
    typeProperties: { location: bronzeLocation }
  }
}

resource dsBronzeCsv 'Microsoft.DataFactory/factories/datasets@2018-06-01' = {
  parent: factory
  name: 'ds_bronze_csv'
  properties: {
    type: 'DelimitedText'
    linkedServiceName: { referenceName: lsLake.name, type: 'LinkedServiceReference' }
    parameters: { folder: { type: 'String' }, file: { type: 'String' } }
    typeProperties: {
      location: bronzeLocation
      columnDelimiter: ','
      quoteChar: '"'
      escapeChar: '"'
      firstRowAsHeader: false
    }
  }
}

resource dsStaging 'Microsoft.DataFactory/factories/datasets@2018-06-01' = {
  parent: factory
  name: 'ds_sql_staging'
  properties: {
    type: 'AzureSqlTable'
    linkedServiceName: { referenceName: lsSql.name, type: 'LinkedServiceReference' }
    typeProperties: { schema: 'stg', table: 'sales' }
  }
}

resource pipeline 'Microsoft.DataFactory/factories/pipelines@2018-06-01' = {
  parent: factory
  name: 'pl_sales_warehouse'
  properties: loadJsonContent('../adf/pl_sales_warehouse.json')
  dependsOn: [dsHttp, dsBronzeRaw, dsBronzeCsv, dsStaging]
}

output storageAccountName string = storage.name
output factoryName string = factory.name
output factoryId string = factory.id
output sqlServerName string = sqlServer.properties.fullyQualifiedDomainName
output databaseName string = database.name
