// Shared Azure resources for the AI projects (ai-agent-service, rag-ingestion-service):
// Microsoft Foundry with its model deployments, observability, and data-plane role assignments.
// Optionally: a Databricks workspace (ADR 0003), the mcp-server on Container Apps (ADR 0004), an
// AKS cluster (ADR 0005) and the identity of the mcp-server delivery pipeline (ADR 0006).
// Deployed to one resource group, in incremental mode (resources not described here are left alone).
targetScope = 'resourceGroup'

import { modelDeployment } from 'modules/foundry.bicep'

@description('Azure region. Sweden Central keeps the account in the EU; the deployments choose the data zone.')
param location string

@description('Short environment name used in tags, for example dev.')
param environmentName string

@description('Foundry (AI Services) account name.')
param foundryAccountName string

@description('Custom subdomain of the account endpoints; usually the account name.')
param foundryCustomSubDomainName string = foundryAccountName

@description('Foundry project name.')
param foundryProjectName string

@description('True disables API keys (Entra ID only). Turn on once every client is keyless.')
param foundryDisableLocalAuth bool = false

@description('Model deployments on the account.')
param modelDeployments modelDeployment[]

@description('Log Analytics workspace name.')
param logAnalyticsName string

@description('Application Insights name.')
param appInsightsName string

@description('Daily ingestion cap for the workspace, in GB.')
param logAnalyticsDailyQuotaGb int = 1

@description('Object id of the developer who gets keyless model access and trace read access; empty skips the role assignments.')
param developerPrincipalId string = ''

@description('Azure Databricks serverless workspace name (ADR 0003); empty skips the workspace.')
param databricksWorkspaceName string = ''

// ---- Workloads on Azure Container Apps (ADR 0004). Two stages: the registry and the identity
// first (to push the image and grant the identity in Databricks), then the app.

@description('Container registry name (ADR 0004); empty skips the registry, the identity and the app.')
param containerRegistryName string = ''

@description('User-assigned managed identity of mcp-server.')
param mcpServerIdentityName string = ''

@description('Container Apps environment name.')
param containerAppsEnvironmentName string = ''

@description('mcp-server container app name.')
param mcpServerAppName string = ''

@description('mcp-server image in the registry (name:tag); empty deploys stage 1 only (no environment, no app).')
param mcpServerImage string = ''

@description('OpenTelemetry Collector contrib image imported into the registry (name:tag).')
param otelCollectorImage string = ''

@description('Application id of the mcp-server app registration (token audience).')
param mcpApiClientId string = ''

@description('Id of the Databricks SQL warehouse mcp-server queries.')
param databricksWarehouseId string = ''

// ---- AKS (ADR 0005): needs the registry and the mcp-server identity above.

@description('AKS cluster name; empty skips the cluster.')
param aksClusterName string = ''

@description('VM size of the AKS node; check the regional vCPU quota first.')
param aksNodeVmSize string = 'Standard_D2s_v5'

// ---- Delivery pipeline of mcp-server (ADR 0006): needs the AKS cluster above.

@description('Managed identity of the mcp-server GitHub Actions pipeline; empty skips it.')
param mcpServerPipelineIdentityName string = ''

@description('GitHub OIDC subject the pipeline identity trusts (repository ids and environment).')
param mcpServerPipelineSubject string = ''

var tags = {
  environment: environmentName
  'managed-by': 'bicep'
  repository: 'azure-infra'
}

module observability 'modules/observability.bicep' = {
  name: 'observability'
  params: {
    location: location
    workspaceName: logAnalyticsName
    appInsightsName: appInsightsName
    dailyQuotaGb: logAnalyticsDailyQuotaGb
    tags: tags
  }
}

module foundry 'modules/foundry.bicep' = {
  name: 'foundry'
  params: {
    location: location
    accountName: foundryAccountName
    customSubDomainName: foundryCustomSubDomainName
    disableLocalAuth: foundryDisableLocalAuth
    projectName: foundryProjectName
    deployments: modelDeployments
    appInsightsName: observability.outputs.appInsightsName
    tags: tags
  }
}

module developerAccess 'modules/role-assignments.bicep' = if (!empty(developerPrincipalId)) {
  name: 'developer-access'
  params: {
    principalId: developerPrincipalId
    principalType: 'User'
    accountName: foundry.outputs.accountName
    workspaceName: observability.outputs.workspaceName
  }
}

module databricks 'modules/databricks.bicep' = if (!empty(databricksWorkspaceName)) {
  name: 'databricks'
  params: {
    location: location
    workspaceName: databricksWorkspaceName
    tags: tags
  }
}

module registry 'modules/container-registry.bicep' = if (!empty(containerRegistryName)) {
  name: 'container-registry'
  params: {
    location: location
    registryName: containerRegistryName
    tags: tags
  }
}

module mcpServerIdentity 'modules/workload-identity.bicep' = if (!empty(containerRegistryName)) {
  name: 'mcp-server-identity'
  params: {
    location: location
    identityName: mcpServerIdentityName
    registryName: registry!.outputs.registryName
    tags: tags
  }
}

var mcpServerAppRequested = !empty(containerRegistryName) && !empty(mcpServerImage) && !empty(databricksWorkspaceName)
var mcpServerAppMissing = filter(
  [
    empty(mcpApiClientId) ? 'MCP_API_CLIENT_ID' : ''
    empty(databricksWarehouseId) ? 'DATABRICKS_WAREHOUSE_ID' : ''
    empty(otelCollectorImage) ? 'otelCollectorImage' : ''
  ],
  name => !empty(name)
)
// fail() in the top-level condition (not in module parameters) so that what-if evaluates it: an
// incomplete configuration stops here with a clear message instead of creating a revision whose
// server refuses to start.
var deployMcpServerApp = mcpServerAppRequested && !empty(mcpServerAppMissing)
  ? fail('MCP_SERVER_IMAGE is set but these values are empty: ${join(mcpServerAppMissing, ', ')}')
  : mcpServerAppRequested

module containerAppsEnvironment 'modules/container-apps-environment.bicep' = if (deployMcpServerApp) {
  name: 'container-apps-environment'
  params: {
    location: location
    environmentName: containerAppsEnvironmentName
    workspaceName: observability.outputs.workspaceName
    tags: tags
  }
}

module mcpServerApp 'modules/mcp-server-app.bicep' = if (deployMcpServerApp) {
  name: 'mcp-server-app'
  params: {
    location: location
    appName: mcpServerAppName
    environmentId: containerAppsEnvironment!.outputs.environmentId
    environmentDefaultDomain: containerAppsEnvironment!.outputs.defaultDomain
    identityId: mcpServerIdentity!.outputs.identityId
    identityClientId: mcpServerIdentity!.outputs.clientId
    registryLoginServer: registry!.outputs.loginServer
    image: mcpServerImage
    collectorImage: otelCollectorImage
    apiClientId: mcpApiClientId
    databricksHost: databricks!.outputs.workspaceUrl
    databricksWarehouseId: databricksWarehouseId
    appInsightsName: observability.outputs.appInsightsName
    tags: tags
  }
}

module aks 'modules/aks.bicep' = if (!empty(aksClusterName) && !empty(containerRegistryName)) {
  name: 'aks'
  params: {
    location: location
    clusterName: aksClusterName
    nodeVmSize: aksNodeVmSize
    registryName: registry!.outputs.registryName
    workloadIdentityName: mcpServerIdentity!.outputs.identityName
    developerPrincipalId: developerPrincipalId
    tags: tags
  }
}

var deployAks = !empty(aksClusterName) && !empty(containerRegistryName)

module mcpServerPipeline 'modules/github-deployment-identity.bicep' = if (deployAks && !empty(mcpServerPipelineIdentityName)) {
  name: 'mcp-server-pipeline'
  params: {
    location: location
    identityName: mcpServerPipelineIdentityName
    federatedSubject: empty(mcpServerPipelineSubject)
      ? fail('mcpServerPipelineIdentityName is set but mcpServerPipelineSubject is empty')
      : mcpServerPipelineSubject
    registryName: registry!.outputs.registryName
    clusterName: aks!.outputs.clusterName
    namespaceName: aks!.outputs.workloadNamespaceName
    tags: tags
  }
}

output foundryAccountEndpoint string = foundry.outputs.accountEndpoint
output foundryProjectName string = foundry.outputs.projectName
output modelDeploymentNames string[] = foundry.outputs.deploymentNames
output appInsightsName string = observability.outputs.appInsightsName
output databricksWorkspaceUrl string = empty(databricksWorkspaceName)
  ? ''
  : databricks!.outputs.workspaceUrl
output containerRegistryLoginServer string = empty(containerRegistryName)
  ? ''
  : registry!.outputs.loginServer
// Application id of the identity in Databricks (add it as a Microsoft Entra ID managed service principal).
output mcpServerIdentityClientId string = empty(containerRegistryName)
  ? ''
  : mcpServerIdentity!.outputs.clientId
output mcpServerUrl string = deployMcpServerApp ? mcpServerApp!.outputs.mcpUrl : ''
output aksClusterName string = empty(aksClusterName) || empty(containerRegistryName) ? '' : aks!.outputs.clusterName
// Client id of the pipeline identity: the AZURE_CLIENT_ID secret of the GitHub environment.
output mcpServerPipelineClientId string = deployAks && !empty(mcpServerPipelineIdentityName)
  ? mcpServerPipeline!.outputs.clientId
  : ''
