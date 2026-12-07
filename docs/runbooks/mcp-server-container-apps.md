# Runbook: mcp-server on Azure Container Apps

Deploys mcp-server in `DATA_ACCESS_MODE=service` (mcp-server ADR 0003) on Azure Container Apps, with a
managed identity for Databricks and an OpenTelemetry Collector sidecar for the traces
([ADR 0004](../adr/0004-container-apps-for-mcp-server.md)).

```
Foundry agent / test script ──HTTPS + Entra token──► ca-mcp-server-dev (Container Apps)
  ├─ mcp-server      validates the token; Databricks as id-mcp-server-dev-swc (managed identity)
  └─ otel-collector  localhost:4318 ──► Application Insights (appi-ai-dev-swc)
```

Names below are the `env/dev.bicepparam` values. `RG` is the resource group of the shared resources.

## 0. Before you start

- mcp-server with the service mode merged (or at least committed: the image is built from your
  working copy).
- `az login` as the subscription owner, `make check` passes here.
- `ACR=craidevswc`. Registry names are global: if stage 1 says the name is taken, change
  `containerRegistryName` in `env/dev.bicepparam`.

## 1. Stage 1: registry and identity

```bash
cd azure-infra
make what-if RG=$RG          # expect + registry, + identity, + role assignment (AcrPull)
make deploy  RG=$RG CONFIRM=yes
az acr show -n $ACR --query loginServer -o tsv
az identity show -g $RG -n id-mcp-server-dev-swc --query clientId -o tsv    # identityClientId
```

Keep `identityClientId`: it is the **application id** of the identity in Databricks (also printed as
the deployment output `mcpServerIdentityClientId`).

## 2. Images

```bash
# Collector: imported once into our registry (no Docker Hub pulls at runtime)
az acr import --name $ACR \
  --source docker.io/otel/opentelemetry-collector-contrib:0.164.0 \
  --image otel/opentelemetry-collector-contrib:0.164.0

# mcp-server: built in Azure from your working copy (.dockerignore keeps .env and tests out)
cd ../mcp-server
TAG=$(git rev-parse --short HEAD)
az acr build --registry $ACR --image mcp-server:$TAG .
az acr repository show-tags --name $ACR --repository mcp-server -o table
```

`az acr build` runs on **ACR Tasks**. Subscriptions on free trial or credits (Azure free account, Azure for
Students, some sponsored plans) get `TasksOperationsNotAllowed`: Tasks are paused for them. Build
locally with Docker instead (Docker Desktop with WSL integration); the push uses your Entra sign-in,
not a registry password:

```bash
az acr login --name $ACR
docker build --platform linux/amd64 -t $ACR.azurecr.io/mcp-server:$TAG .
docker push $ACR.azurecr.io/mcp-server:$TAG
```

Later, the CI pipeline can build and push the image itself (GitHub Actions with OIDC federation and
`AcrPush`), so no image is ever built on a laptop.

## 3. Databricks: the managed identity as service principal

Same steps as the spike's `SERVICE_PRINCIPAL_MODE.md` (steps 1 to 3), with the managed identity
instead of `mcp-am-customers`:

1. Account console → **User management** → **Service principals** → **Add** → **Microsoft Entra ID
   managed** → application id = `identityClientId`, name `id-mcp-server-dev-swc`.
2. Workspace permission **User**; entitlement **Databricks SQL access** only; warehouse **Can use**.
3. SQL editor, as dbadmin:

```sql
GRANT USE CATALOG ON CATALOG crm TO `<identityClientId>`;
GRANT USE SCHEMA ON SCHEMA crm.am_serving TO `<identityClientId>`;
GRANT SELECT ON VIEW crm.am_serving.customers_by_am TO `<identityClientId>`;
SHOW GRANTS ON VIEW crm.am_serving.customers_by_am;
```

The local setup (`mcp-am-customers` with its secret) keeps working: both principals have the same
grants until you remove the local one.

## 4. Stage 2: environment and app

```bash
cd ../azure-infra
export MCP_SERVER_IMAGE=mcp-server:$TAG
export MCP_API_CLIENT_ID=<mcp-am-customers app id>        # token audience, as ENTRA_CLIENT_ID locally
export DATABRICKS_WAREHOUSE_ID=<warehouse id>
make what-if RG=$RG          # expect + environment, + container app; nothing else changes
make deploy  RG=$RG CONFIRM=yes
az containerapp show -g $RG -n ca-mcp-server-dev --query properties.configuration.ingress.fqdn -o tsv
```

If `MCP_SERVER_IMAGE` is set but `MCP_API_CLIENT_ID` or `DATABRICKS_WAREHOUSE_ID` is empty, the what-if
already fails with a message naming the missing variable (`fail()` in `main.bicep`), instead of creating a
revision whose server refuses to start. Without `MCP_SERVER_IMAGE` the app is left unchanged.

A new image later: build with a new tag, `export MCP_SERVER_IMAGE=mcp-server:<new tag>`, deploy again
(a new revision replaces the old one).

## 5. Tests

```bash
FQDN=<the fqdn above>
curl -s https://$FQDN/health                                   # 200
curl -si -X POST https://$FQDN/mcp -H "Content-Type: application/json" -d '{}' | head -5
# 401 with WWW-Authenticate: Bearer ... resource_metadata="https://$FQDN/.well-known/..."

# from mcp-server, as each account manager (same variables as locally, another URL)
export MCP_URL=https://$FQDN/mcp BROWSER=wslview
export ENTRA_TENANT_ID=<tenant-id> TEST_CLIENT_ID=<spike-test-client app id>
export MCP_SCOPE=api://<mcp-am-customers app id>/Customers.Read
python scripts/call_as_account_manager.py --login-hint am1@<domain> --check C-001 C-004
python scripts/call_as_account_manager.py --login-hint am2@<domain> --check C-004 C-001
```

| Check | Expected |
|---|---|
| am1 / am2 portfolios | C-001..C-003 / C-004..C-006; the other's customer "not found" |
| Application Insights → **Transaction search** (wait 2 to 5 minutes) | `tools/call ...` with children `entra.service_token` (`entra.credential.kind = managed identity`) and `databricks.sql.statement` |
| Databricks **Query history** | statements run by `id-mcp-server-dev-swc`, with `WHERE am_oid = :am_oid` |
| Logs | `az containerapp logs show -g $RG -n ca-mcp-server-dev --container mcp-server --follow` |

The first request after a pause can take several seconds (scale from zero).

## 6. Foundry end to end

In the spike, `foundry-agent/README.md` section 6: a connection and an agent version with
`--target mcp-server`, then `call_agent.py` as am1 and am2.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `TasksOperationsNotAllowed` on `az acr build` | ACR Tasks are paused for trial/credit subscriptions: build locally with Docker (section 2) |
| Revision fails, image pull error | `AcrPull` not yet effective (wait a few minutes), or the tag does not exist in the registry |
| 401 for a valid token | `MCP_API_CLIENT_ID` is not the audience of the token (must be the mcp-am-customers app id) |
| Tool error, log `Service token (managed identity) refused` | the identity is not added to Databricks, or its grants are missing |
| `INSUFFICIENT_PERMISSIONS` in the statement | grants of step 3, or the warehouse permission |
| No traces | collector logs: `az containerapp logs show ... --container otel-collector`; Application Insights local authentication must stay enabled |

## Cost and clean up

Idle cost: the registry (Basic) and the Log Analytics ingestion. The app costs only while a replica
runs. To remove the app: `az containerapp delete -g $RG -n ca-mcp-server-dev`; the environment, the
identity and the registry are separate resources (delete them in the portal or with `az`; incremental
deployments never delete).
