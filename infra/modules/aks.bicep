// Azure Kubernetes Service cluster for learning and for running mcp-server as a second target
// (ADR 0005). Small on purpose: Free control plane tier, one node.
//
// Identity end to end, no secrets:
// - people sign in with Microsoft Entra ID and are authorised by Azure RBAC (local accounts off);
// - nodes pull images from the registry with the kubelet identity (AcrPull);
// - pods use Microsoft Entra Workload ID: a Kubernetes service account is federated to a
//   user-assigned managed identity, which can then get Entra tokens without any secret.

@description('Azure region.')
param location string

@description('Cluster name.')
param clusterName string

@description('VM size of the single node (2 vCPU minimum for a system node pool).')
param nodeVmSize string

@description('Number of nodes.')
@minValue(1)
@maxValue(3)
param nodeCount int = 1

@description('Registry the nodes pull images from.')
param registryName string

@description('User-assigned managed identity the mcp-server pods use (workload identity).')
param workloadIdentityName string

@description('Kubernetes namespace and service account federated to that identity.')
param workloadNamespace string = 'mcp-server'
param workloadServiceAccount string = 'mcp-server'

@description('Object id of the developer who administers the cluster; empty skips the role assignments.')
param developerPrincipalId string = ''

@description('Tags applied to the cluster.')
param tags object = {}

// Built-in role ids, the same in every tenant.
var acrPullRoleId = '7f951dda-4ed3-4680-a7ca-43fe172d538d'
// Read the cluster's user kubeconfig (az aks get-credentials).
var aksClusterUserRoleId = '4abbcc35-e782-43d8-92c5-2d3f1bd2253f'
// Full Kubernetes access through Azure RBAC (every namespace).
var aksRbacClusterAdminRoleId = 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'

resource cluster 'Microsoft.ContainerService/managedClusters@2025-07-01' = {
  name: clusterName
  location: location
  tags: tags
  sku: {
    name: 'Base'
    // Free: no uptime SLA on the control plane and no charge for it; fine for learning.
    tier: 'Free'
  }
  identity: {
    // Control plane identity (creates load balancers, disks, etc. in the node resource group).
    type: 'SystemAssigned'
  }
  properties: {
    dnsPrefix: clusterName
    agentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        count: nodeCount
        vmSize: nodeVmSize
        osType: 'Linux'
        type: 'VirtualMachineScaleSets'
        // One extra node during upgrades: needs spare vCPU quota while it runs.
        upgradeSettings: {
          maxSurge: '1'
        }
      }
    ]
    aadProfile: {
      managed: true
      enableAzureRBAC: true
    }
    // No shared admin certificate: every person signs in with Entra ID (kubelogin).
    disableLocalAccounts: true
    oidcIssuerProfile: {
      enabled: true
    }
    securityProfile: {
      workloadIdentity: {
        enabled: true
      }
    }
    networkProfile: {
      networkPlugin: 'azure'
      // Pods get addresses from a private overlay range, not from the VNet.
      networkPluginMode: 'overlay'
    }
    autoUpgradeProfile: {
      upgradeChannel: 'patch'
      nodeOSUpgradeChannel: 'NodeImage'
    }
  }
}

resource registry 'Microsoft.ContainerRegistry/registries@2025-04-01' existing = {
  name: registryName
}

// The kubelet (the node agent) pulls the images.
resource kubeletAcrPull 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  name: guid(registry.id, cluster.id, acrPullRoleId)
  scope: registry
  properties: {
    principalId: cluster.properties.identityProfile.kubeletidentity.objectId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', acrPullRoleId)
  }
}

resource workloadIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2024-11-30' existing = {
  name: workloadIdentityName
}

// Trust tokens that this cluster issues for exactly one service account.
resource federation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2024-11-30' = {
  parent: workloadIdentity
  name: 'aks-${clusterName}-${workloadServiceAccount}'
  properties: {
    issuer: cluster.properties.oidcIssuerProfile.issuerURL
    subject: 'system:serviceaccount:${workloadNamespace}:${workloadServiceAccount}'
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}

// The workload namespace as an Azure resource (ADR 0006): Azure RBAC can then grant a pipeline
// access to this namespace only, and the namespace itself (Pod Security, quota) is a platform object,
// not part of the application manifests. Adopts the namespace kubectl created; deleting this resource
// keeps the Kubernetes namespace. Deploying it needs the cluster running.
resource workloadNamespaceResource 'Microsoft.ContainerService/managedClusters/managedNamespaces@2025-09-01' = {
  parent: cluster
  name: workloadNamespace
  location: location
  properties: {
    adoptionPolicy: 'Always'
    deletePolicy: 'Keep'
    labels: {
      'app.kubernetes.io/name': workloadNamespace
      // Pod Security Admission: reject pods that do not meet the "restricted" profile.
      'pod-security.kubernetes.io/enforce': 'restricted'
      'pod-security.kubernetes.io/enforce-version': 'latest'
    }
    // The HPA maximum (3) plus one rollout surge pod, each requesting 100m / 128Mi with limits of
    // 500m / 512Mi, plus a little room for a debug pod.
    defaultResourceQuota: {
      cpuRequest: '600m'
      cpuLimit: '2500m'
      memoryRequest: '768Mi'
      memoryLimit: '2560Mi'
    }
    // No network policy engine in this cluster (ADR 0005): say so instead of creating policies that
    // nothing enforces.
    defaultNetworkPolicy: {
      ingress: 'AllowAll'
      egress: 'AllowAll'
    }
  }
}

resource developerClusterUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(developerPrincipalId)) {
  name: guid(cluster.id, developerPrincipalId, aksClusterUserRoleId)
  scope: cluster
  properties: {
    principalId: developerPrincipalId
    principalType: 'User'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aksClusterUserRoleId)
  }
}

resource developerClusterAdmin 'Microsoft.Authorization/roleAssignments@2022-04-01' = if (!empty(developerPrincipalId)) {
  name: guid(cluster.id, developerPrincipalId, aksRbacClusterAdminRoleId)
  scope: cluster
  properties: {
    principalId: developerPrincipalId
    principalType: 'User'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aksRbacClusterAdminRoleId)
  }
}

output clusterName string = cluster.name
output oidcIssuerUrl string = cluster.properties.oidcIssuerProfile.issuerURL
output nodeResourceGroup string = cluster.properties.nodeResourceGroup
output workloadNamespaceName string = workloadNamespaceResource.name
