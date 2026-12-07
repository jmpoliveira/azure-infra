// Azure Container Registry for the workload images (ADR 0004).
// Pulls use Microsoft Entra ID (managed identities with AcrPull): the admin user stays off,
// so there is no registry password anywhere.

@description('Azure region.')
param location string

@description('Registry name: 5 to 50 alphanumeric characters, globally unique.')
@minLength(5)
@maxLength(50)
param registryName string

@description('Tags applied to the registry.')
param tags object = {}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' = {
  name: registryName
  location: location
  tags: tags
  sku: {
    // Basic: enough storage and throughput for a few images; no geo-replication or private link.
    name: 'Basic'
  }
  properties: {
    adminUserEnabled: false
    anonymousPullEnabled: false
    publicNetworkAccess: 'Enabled'
  }
}

output registryName string = registry.name
output loginServer string = registry.properties.loginServer
