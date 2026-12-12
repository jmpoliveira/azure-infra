// Development environment. Names and SKUs match the resources created in the portal, so that
// `make what-if` reports no changes to them (README, "Adopting existing resources").
using '../infra/main.bicep'

param location = 'swedencentral'
param environmentName = 'dev'

param foundryAccountName = 'jorgepratesoliveira-259-resource'
param foundryProjectName = 'jorgepratesoliveira-2594'

// Capacity is in units of 1,000 tokens per minute (TPM).
// All four are GlobalStandard: requests may be processed in any Azure region. Moving to
// DataZoneStandard (EU processing) needs Data Zone quota and new deployments; see ADR 0002.
param modelDeployments = [
  {
    // ai-agent-service default model (agent ADR 0007, E5 baseline)
    name: 'gpt-6-luna'
    model: {
      format: 'OpenAI'
      name: 'gpt-6-luna'
      version: '2026-09-22'
    }
    sku: {
      name: 'GlobalStandard'
      capacity: 125
    }
  }
  {
    // rag-ingestion-service embeddings (planned E3)
    name: 'text-embedding-3-small'
    model: {
      format: 'OpenAI'
      name: 'text-embedding-3-small'
      version: '1'
    }
    sku: {
      name: 'GlobalStandard'
      capacity: 500
    }
  }
  {
    // Not used by any repository yet: kept as found, to decide in a later change.
    name: 'gpt-5.2'
    model: {
      format: 'OpenAI'
      name: 'gpt-5.2'
      version: '2025-12-11'
    }
    sku: {
      name: 'GlobalStandard'
      capacity: 125
    }
  }
  {
    // Not used by any repository yet: kept as found, to decide in a later change.
    name: 'gpt-5'
    model: {
      format: 'OpenAI'
      name: 'gpt-5'
      version: '2025-08-07'
    }
    sku: {
      name: 'GlobalStandard'
      capacity: 125
    }
  }
]

param logAnalyticsName = 'log-ai-dev-swc'
param appInsightsName = 'appi-ai-dev-swc'

// Serverless workspace for the Teams account-manager PoC (ADR 0003).
param databricksWorkspaceName = 'dbw-ai-dev-swc'

// Read from the environment so no personal id is committed; the Makefile sets it from
// `az ad signed-in-user show`. Empty skips the role assignments.
param developerPrincipalId = readEnvironmentVariable('DEVELOPER_PRINCIPAL_ID', '')

// mcp-server on Azure Container Apps (ADR 0004). Stage 1 (MCP_SERVER_IMAGE unset): the registry and
// the managed identity. Stage 2: the environment and the app, once the image is in the registry.
param containerRegistryName = 'craidevswc'
param mcpServerIdentityName = 'id-mcp-server-dev-swc'
param containerAppsEnvironmentName = 'cae-ai-dev-swc'
param mcpServerAppName = 'ca-mcp-server-dev'
param otelCollectorImage = 'otel/opentelemetry-collector-contrib:0.164.0'
// From the environment, so no id is committed and the image tag changes without a commit:
//   MCP_SERVER_IMAGE=mcp-server:<git-sha>   MCP_API_CLIENT_ID=<mcp-am-customers app id>
//   DATABRICKS_WAREHOUSE_ID=<warehouse id>
param mcpServerImage = readEnvironmentVariable('MCP_SERVER_IMAGE', '')
param mcpApiClientId = readEnvironmentVariable('MCP_API_CLIENT_ID', '')
param databricksWarehouseId = readEnvironmentVariable('DATABRICKS_WAREHOUSE_ID', '')

// AKS for learning (ADR 0005): one node, 2 vCPU (the subscription allows 4 vCPU in the region, so
// one surge node fits during upgrades). Stop it when idle: az aks stop -g <rg> -n aks-ai-dev-swc
param aksClusterName = 'aks-ai-dev-swc'
param aksNodeVmSize = 'Standard_D2s_v5'

// Delivery pipeline of mcp-server (ADR 0006). The subject uses GitHub's immutable format: owner and
// repository ids (public, from `gh api repos/<owner>/<repo>`) and the GitHub environment.
param mcpServerPipelineIdentityName = 'id-github-mcp-server-dev-swc'
param mcpServerPipelineSubject = 'repo:jmpoliveira@46966387/mcp-server@1444285098:environment:dev'
