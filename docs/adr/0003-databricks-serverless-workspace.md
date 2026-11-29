# ADR 0003: An Azure Databricks serverless workspace for the account-manager PoC

Status: accepted

## Context

The next proof of concept is an agent in Microsoft Teams that calls an MCP server, which reads
customer data from Azure Databricks. Each account manager must see only their own customers.
The design pushes that guarantee down to the data: the MCP server exchanges the user's token
On-Behalf-Of for Azure Databricks, and a Unity Catalog row filter compares `current_user()` with
an account-manager-to-customer mapping table. That needs a Databricks workspace with Unity
Catalog and a SQL warehouse.

Azure Databricks has two workspace types. A **classic (hybrid)** workspace puts compute and
storage in the subscription: a managed resource group, a VNet, a storage account, and an access
connector for Unity Catalog storage. A **serverless** workspace runs compute and default storage
in the Databricks service; managed catalogs and tables need no storage account. Sweden Central,
where the other resources are, supports serverless workspaces and serverless SQL warehouses.

## Decision

1. **Serverless workspace, Premium plan**, in the same resource group and region as Foundry,
   described in `infra/modules/databricks.bicep`. Premium is required for Unity Catalog. The
   compute mode cannot change after creation.
2. **Optional**: `databricksWorkspaceName` empty skips the module, like the developer role
   assignments, so the template still serves a subscription without the PoC.
3. **Only the Azure resource lives here.** Catalogs, schemas, tables, row filters, grants and SQL
   warehouses are Databricks objects, not Azure Resource Manager resources, so Bicep cannot
   describe them. For the PoC they are SQL scripts kept with the PoC code; the Databricks
   Terraform provider or Databricks Asset Bundles are the options if they need to be repeatable.
4. **Identities come from Entra ID** through automatic identity management (the default for new
   Databricks accounts): no SCIM application to configure.

## Consequences

- Nothing in the subscription costs money while idle; cost is the DBUs of a SQL warehouse while
  it runs, so warehouses get the shortest auto-stop.
- The first Databricks account admin must be established by an Entra ID Global Administrator
  signing in to the account console once; this is a manual step outside Bicep.
- Serverless gives up classic features this PoC does not need: custom VNet, customer-managed
  keys for managed disks, and private connectivity to on-premises sources.
- A Databricks workspace is the first resource here that is not shared by ai-agent-service and
  rag-ingestion-service; if more PoC-only resources follow, a separate parameters file or
  resource group per PoC should be considered.
