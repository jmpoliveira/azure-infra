// Identity of a GitHub Actions deployment pipeline (ADR 0006): a user-assigned managed identity that
// a GitHub environment can use without any secret (OpenID Connect federation), with the least
// privilege to deliver one workload: push images, read the cluster's power state, and write in one
// managed namespace.

@description('Azure region.')
param location string

@description('Managed identity name.')
param identityName string

@description('Subject of the GitHub OIDC token to trust, for example repo:<owner>@<owner id>/<repo>@<repo id>:environment:<name>.')
param federatedSubject string

@description('Registry the pipeline pushes images to.')
param registryName string

@description('AKS cluster the pipeline deploys to.')
param clusterName string

@description('Managed namespace the pipeline deploys into.')
param namespaceName string

@description('Tags applied to the identity.')
param tags object = {}

// Built-in role ids, the same in every tenant. Check with:
//   az role definition list --name "<role name>" --query "[].name" -o tsv
var roles = {
  // Push and pull images; no delete.
  acrPush: '8311e382-0749-4cb8-b61a-304f252e45ec'
  // Read the cluster resource (power state). No kubeconfig, no Kubernetes access.
  reader: 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
  // Read the managed namespace and list its credentials (az aks namespace get-credentials).
  namespaceUser: 'c9f76ca8-b262-4b10-8ed2-09cf0948aa35'
  // Read/write most objects in the namespace through the Kubernetes API; no roles or bindings.
  rbacWriter: 'a7ffa36f-339b-4b5c-8bdf-e2c188b2c0eb'
}

resource identity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' = {
  name: identityName
  location: location
  tags: tags
}

// Trust tokens from GitHub Actions for exactly one repository (by id) and one environment.
resource github 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2024-11-30' = {
  parent: identity
  name: 'github-actions'
  properties: {
    issuer: 'https://token.actions.githubusercontent.com'
    subject: federatedSubject
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: registryName
}

resource cluster 'Microsoft.ContainerService/managedClusters@2025-07-01' existing = {
  name: clusterName
}

resource namespace 'Microsoft.ContainerService/managedClusters/managedNamespaces@2025-09-01' existing = {
  parent: cluster
  name: namespaceName
}

resource acrPush 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, identity.id, roles.acrPush)
  scope: registry
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.acrPush)
  }
}

resource clusterReader 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(cluster.id, identity.id, roles.reader)
  scope: cluster
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.reader)
  }
}

resource namespaceUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(namespace.id, identity.id, roles.namespaceUser)
  scope: namespace
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.namespaceUser)
  }
}

resource namespaceWriter 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(namespace.id, identity.id, roles.rbacWriter)
  scope: namespace
  properties: {
    principalId: identity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', roles.rbacWriter)
  }
}

// Not secret: goes into the GitHub environment as AZURE_CLIENT_ID.
output clientId string = identity.properties.clientId
