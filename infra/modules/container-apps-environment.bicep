// Azure Container Apps environment (ADR 0004): the shared boundary (network, logs) of the apps.
// Consumption only: replicas scale to zero and are billed per second while they run.

@description('Azure region.')
param location string

@description('Environment name.')
param environmentName string

@description('Log Analytics workspace that receives the container console and system logs.')
param workspaceName string

@description('Tags applied to the environment.')
param tags object = {}

resource workspace 'Microsoft.OperationalInsights/workspaces@2025-07-01' existing = {
  name: workspaceName
}

resource environment 'Microsoft.App/managedEnvironments@2025-07-01' = {
  name: environmentName
  location: location
  tags: tags
  properties: {
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        customerId: workspace.properties.customerId
        sharedKey: workspace.listKeys().primarySharedKey
      }
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
  }
}

output environmentId string = environment.id
output defaultDomain string = environment.properties.defaultDomain
