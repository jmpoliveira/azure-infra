// mcp-server on Azure Container Apps (ADR 0004), in DATA_ACCESS_MODE=service (mcp-server ADR 0003):
// account managers are not Databricks users; the server reads Databricks as its managed identity
// and filters by the caller's object id. An OpenTelemetry Collector sidecar sends the traces to
// Application Insights. No secret is passed to the server itself.

@description('Azure region.')
param location string

@description('Container app name; also the first label of its public host name.')
@minLength(2)
@maxLength(32)
param appName string

@description('Container Apps environment id.')
param environmentId string

@description('Default domain of the environment, used to build the public URL.')
param environmentDefaultDomain string

@description('User-assigned managed identity: pulls the images and is the Databricks service principal.')
param identityId string

@description('Client id of that identity (DATABRICKS_SERVICE_CLIENT_ID: a user-assigned managed identity).')
param identityClientId string

@description('Registry login server, for example myregistry.azurecr.io.')
param registryLoginServer string

@description('mcp-server image in the registry, for example mcp-server:1a2b3c4.')
param image string

@description('OpenTelemetry Collector contrib image imported into the registry.')
param collectorImage string

@description('Application id of the mcp-server app registration: the audience of the tokens it accepts.')
param apiClientId string

@description('Azure Databricks workspace host name, without https://.')
param databricksHost string

@description('Id of the SQL warehouse the server queries.')
param databricksWarehouseId string

@description('Application Insights that receives the traces.')
param appInsightsName string

@description('Maximum replicas. The server is stateless (stateless_http), so any replica can answer.')
@minValue(1)
@maxValue(10)
param maxReplicas int = 1

@description('Tags applied to the app.')
param tags object = {}

var port = 3000
var publicUrl = 'https://${appName}.${environmentDefaultDomain}/mcp'

resource appInsights 'Microsoft.Insights/components@2020-02-02' existing = {
  name: appInsightsName
}

resource app 'Microsoft.App/containerApps@2025-07-01' = {
  name: appName
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${identityId}': {}
    }
  }
  properties: {
    environmentId: environmentId
    workloadProfileName: 'Consumption'
    configuration: {
      activeRevisionsMode: 'Single'
      ingress: {
        external: true
        targetPort: port
        transport: 'http'
        allowInsecure: false
      }
      registries: [
        {
          server: registryLoginServer
          identity: identityId
        }
      ]
      secrets: [
        {
          // Only the collector container reads it (see its env below).
          name: 'appinsights-connection-string'
          value: appInsights.properties.ConnectionString
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'mcp-server'
          image: '${registryLoginServer}/${image}'
          resources: {
            cpu: json('0.5')
            memory: '1Gi'
          }
          env: [
            { name: 'MCP_HOST', value: '0.0.0.0' }
            { name: 'MCP_PORT', value: string(port) }
            { name: 'APP_ENV', value: 'production' }
            { name: 'AUTH_MODE', value: 'entra' }
            { name: 'DATA_ACCESS_MODE', value: 'service' }
            { name: 'ENTRA_TENANT_ID', value: tenant().tenantId }
            { name: 'ENTRA_CLIENT_ID', value: apiClientId }
            { name: 'MCP_PUBLIC_URL', value: publicUrl }
            { name: 'DATABRICKS_HOST', value: databricksHost }
            { name: 'DATABRICKS_WAREHOUSE_ID', value: databricksWarehouseId }
            // Client id without a secret: the user-assigned managed identity (no secret anywhere).
            { name: 'DATABRICKS_SERVICE_CLIENT_ID', value: identityClientId }
            { name: 'OTEL_ENABLED', value: 'true' }
            { name: 'OTEL_SERVICE_NAME', value: 'mcp-server' }
            { name: 'OTEL_EXPORTER_OTLP_ENDPOINT', value: 'http://localhost:4318' }
          ]
          probes: [
            {
              type: 'Liveness'
              httpGet: {
                path: '/health'
                port: port
              }
              periodSeconds: 30
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/health'
                port: port
              }
              periodSeconds: 10
            }
          ]
        }
        {
          name: 'otel-collector'
          image: '${registryLoginServer}/${collectorImage}'
          args: [
            '--config=env:OTEL_COLLECTOR_CONFIG'
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          env: [
            { name: 'OTEL_COLLECTOR_CONFIG', value: loadTextContent('../config/otel-collector-sidecar.yaml') }
            { name: 'APPLICATIONINSIGHTS_CONNECTION_STRING', secretRef: 'appinsights-connection-string' }
          ]
        }
      ]
      scale: {
        // Zero replicas while idle: the first request after a pause waits for a cold start.
        minReplicas: 0
        maxReplicas: maxReplicas
      }
    }
  }
}

output fqdn string = app.properties.configuration.ingress.fqdn
output mcpUrl string = publicUrl
