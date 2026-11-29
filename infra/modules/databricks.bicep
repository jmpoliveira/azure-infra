// Azure Databricks serverless workspace (ADR 0003).
// Serverless: Databricks runs the compute and the default storage, so there is no managed
// resource group, VNet or storage account here, and nothing costs money while idle except
// what a SQL warehouse uses while it runs.

@description('Azure region; must support serverless workspaces.')
param location string

@description('Workspace name, 3 to 64 characters.')
@minLength(3)
@maxLength(64)
param workspaceName string

@description('Tags applied to the workspace.')
param tags object = {}

resource workspace 'Microsoft.Databricks/workspaces@2026-01-01' = {
  name: workspaceName
  location: location
  tags: tags
  sku: {
    // Unity Catalog (row filters, grants) needs the Premium plan.
    name: 'premium'
  }
  properties: {
    // Fixed at creation: changing it later means a new workspace.
    computeMode: 'Serverless'
    publicNetworkAccess: 'Enabled'
  }
}

output workspaceName string = workspace.name
output workspaceUrl string = workspace.properties.workspaceUrl
