// User-assigned managed identity for one workload (ADR 0004), with pull access to the registry.
// User-assigned (not system-assigned) so the identity exists before the app: Databricks grants and
// role assignments can be prepared first, and the identity survives if the app is recreated. The
// same identity can later be federated to an AKS service account (workload identity).

@description('Azure region.')
param location string

@description('Managed identity name.')
param identityName string

@description('Registry the workload pulls its images from.')
param registryName string

@description('Tags applied to the identity.')
param tags object = {}

// Built-in role id, the same in every tenant: pull images, nothing else.
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: identityName
  location: location
  tags: tags
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: registryName
}

resource acrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, identity.id, acrPullRoleId)
  scope: registry
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
  }
}

output identityId string = identity.id
output identityName string = identity.name
// The client id is also the application id Databricks uses for this service principal.
output clientId string = identity.properties.clientId
output principalId string = identity.properties.principalId
