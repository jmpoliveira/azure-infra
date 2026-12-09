# ADR 0004: mcp-server on Azure Container Apps, with a managed identity and a collector sidecar

Status: accepted (2026-12-05).

## Context

The account-manager PoC needs mcp-server reachable from Microsoft Foundry: a Foundry agent calls it as
a remote MCP tool, on behalf of the signed-in account manager. Foundry runs in Azure, so the server
needs a public HTTPS endpoint with a trusted certificate. Until now the server only ran on a developer
machine.

In the chosen data access mode (mcp-server ADR 0003, `DATA_ACCESS_MODE=service`) account managers are
not Databricks users: the server reads Databricks as its own service principal. Locally that identity
is an app registration with a client secret. In Azure it should be an identity with no secret at all.

The server already exports OpenTelemetry traces over OTLP/HTTP (to Jaeger locally). In Azure the traces
should land in the existing Application Insights (`appi-ai-dev-swc`), without changing the server.

A second goal is learning: Azure Kubernetes Service (AKS) is planned as a later, separate target for the
same image.

## Options considered

### Hosting

- **Azure Container Apps (chosen for this stage).** Serverless containers on a managed Kubernetes
  (KEDA, Envoy): HTTPS ingress with a managed certificate on `*.azurecontainerapps.io`, managed
  identities, scale to zero, per-second billing, sidecars, revisions.
- **AKS.** Full Kubernetes: more control and the standard platform in many companies, but a public
  HTTPS endpoint needs an ingress (the managed NGINX add-on lost Azure support after November 2026;
  the Gateway API implementation does not yet manage DNS and TLS), a domain and a certificate, plus
  node costs. Kept as the next stage, for learning, with the same image.
- **App Service / Functions.** Possible, but Container Apps is the closer path to Kubernetes concepts
  and runs the existing image unchanged.

### Identity for Databricks

- **User-assigned managed identity (chosen).** Exists before the app, so the Databricks service
  principal and its grants can be prepared before the first revision runs; survives if the app is
  recreated; can later be federated to an AKS service account (workload identity), so both targets
  share one Databricks principal. MSAL already supports it in mcp-server (`DATABRICKS_SERVICE_CLIENT_ID`
  without a secret).
- **System-assigned.** Tied to the app's lifetime; grants would have to wait for the first deployment.
- **The app registration with its secret.** Rejected: a secret to store and rotate in Azure.

### Traces to Application Insights

- **Collector sidecar (chosen).** An OpenTelemetry Collector (contrib) container in the same replica:
  the server exports OTLP/HTTP to `localhost:4318` exactly as on a laptop, and the collector sends to
  Application Insights with the `azuremonitor` exporter. Vendor-neutral, the same pattern works on AKS,
  and batching, filtering or sampling change in one YAML file.
- **The managed OpenTelemetry agent of Container Apps.** No container to run, but it accepts gRPC only,
  while the server exports OTLP/HTTP (project standard).
- **Azure Monitor exporter inside the server.** Couples the code to one vendor.

## Decision

1. **Stage 1 resources:** an Azure Container Registry (Basic, admin user off, anonymous pull off) and a
   user-assigned managed identity `id-mcp-server-*` with `AcrPull` on the registry
   (`container-registry.bicep`, `workload-identity.bicep`).
2. **Images in our registry:** mcp-server built with `az acr build` (no local Docker needed); the
   collector image imported with `az acr import` instead of pulled from Docker Hub at runtime (rate
   limits, supply chain).
3. **Stage 2 resources:** a Container Apps environment (Consumption profile, logs to the existing Log
   Analytics workspace) and the app (`container-apps-environment.bicep`, `mcp-server-app.bicep`). The
   app is deployed only when `MCP_SERVER_IMAGE` is set, so stage 1 can run before an image exists.
4. **App configuration:** external HTTPS ingress on port 3000 (no HTTP); `AUTH_MODE=entra`,
   `DATA_ACCESS_MODE=service`; `MCP_PUBLIC_URL` built from the environment's default domain; liveness
   and readiness probes on `/health`; scale 0 to 1 replicas (the server is stateless, so more replicas
   are possible).
5. **No secret reaches the server.** The only secret is the Application Insights connection string, a
   Container App secret referenced by the collector container only.
6. **Collector configuration** in `infra/config/otel-collector-sidecar.yaml`, loaded into an environment
   variable (`--config=env:OTEL_COLLECTOR_CONFIG`): OTLP/HTTP receiver on `127.0.0.1:4318`,
   `memory_limiter` and `batch` processors, `azuremonitor` exporter.
7. **No ids in the repository:** the image tag, the API app id and the warehouse id come from the
   environment (`MCP_SERVER_IMAGE`, `MCP_API_CLIENT_ID`, `DATABRICKS_WAREHOUSE_ID`).

## Consequences

- **Public endpoint.** The server is reachable from the internet; every request without a valid Entra
  token is refused with 401 before any tool runs. Network restriction (private ingress, API Management
  in front) is a later step.
- **Cold start.** With zero replicas while idle, the first request after a pause waits for both
  containers to start (seconds). Set `minReplicas: 1` if that matters, at the cost of always-on billing.
- **Application Insights keeps local authentication** because the `azuremonitor` exporter uses the
  connection string. Production path: Azure Monitor OTLP ingestion with the collector's Azure
  authentication extension and a managed identity, then disable local authentication.
- **One identity for both future targets** (Container Apps now, AKS later): one Databricks principal and
  one set of grants. In production, one identity per environment limits the blast radius.
- **The delegated mode is not deployed to Azure.** It needs the client secret for On-Behalf-Of; it stays
  local until a secretless option (federated credential on the app registration) is set up.
- **Costs:** the registry (Basic) bills monthly; the app bills only while replicas run; logs and traces
  count against the workspace's daily cap.

## Validation

| Date | Check | Result |
|---|---|---|
| 2026-12-05 | Stage 1 what-if and deploy | Registry, managed identity and `AcrPull` created; the other changes were what-if noise (server-set and secret properties). |
| 2026-12-07 | Images | `az acr build` refused with `TasksOperationsNotAllowed` (ACR Tasks paused for subscriptions on credits); built locally with Docker and pushed with an Entra sign-in instead. Collector imported with `az acr import`. |
| 2026-12-07 | Stage 2 deploy | Environment and app healthy; `/health` 200; `/mcp` without a token 401. |
| 2026-12-07 | Account managers through the public endpoint | Correct portfolios; spans in Application Insights from the collector sidecar; Databricks statements run by the managed identity (MSAL managed identity flow works in Container Apps). |
| 2026-12-07 | Fail fast | With `MCP_SERVER_IMAGE` set and the ids empty, what-if stops with the list of missing values. A `fail()` inside module parameters had instead made what-if skip the nested deployment (`NestedDeploymentShortCircuited`); the check lives in the top-level condition. |
| 2026-12-09 | Microsoft Foundry agent → this app → Databricks | End-to-end as the account manager, through the Foundry `AgentOnBehalfOfUser` connection. |

Lessons: one request hung before any timeout existed in mcp-server (cause not captured: the replica was
gone when inspected); mcp-server now bounds every token request and every tool call. Logs of replicas that
no longer exist are in Log Analytics (`ContainerAppConsoleLogs_CL`, `ContainerAppSystemLogs_CL`).

## References

- Azure Container Apps: https://learn.microsoft.com/azure/container-apps/overview
- Managed identities in Container Apps: https://learn.microsoft.com/azure/container-apps/managed-identity
- Pull images with a managed identity: https://learn.microsoft.com/azure/container-apps/managed-identity-image-pull
- Containers and sidecars: https://learn.microsoft.com/azure/container-apps/containers
- Managed OpenTelemetry agent: https://learn.microsoft.com/azure/container-apps/opentelemetry-agents
- Azure Monitor exporter (collector contrib): https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/main/exporter/azuremonitorexporter
- Azure Monitor OTLP ingestion: https://learn.microsoft.com/azure/azure-monitor/containers/opentelemetry-protocol-ingestion
- AKS ingress options: https://learn.microsoft.com/azure/aks/concepts-network-ingress
- `az acr build`: https://learn.microsoft.com/azure/container-registry/container-registry-tutorial-quick-task
