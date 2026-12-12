# ADR 0006: Keyless, least-privilege delivery of mcp-server to AKS

Status: accepted (2026-12-12). The application side (configuration, image tag, workflow shape) is
mcp-server ADR 0004:
https://github.com/jmpoliveira/mcp-server/blob/main/docs/adr/0004-continuous-delivery-to-aks.md

## Context

mcp-server runs on AKS with Microsoft Entra Workload ID (ADR 0005). Delivery is manual today: the image is
built and pushed from the developer's machine (ACR Tasks is not available in this subscription), and the
developer applies a git-ignored Kustomize overlay with real tenant values (`kubectl apply -k`). CI in the
mcp-server repository only runs the checks and a `docker build`.

This ADR decides what the platform must provide so that a GitHub Actions workflow can deliver mcp-server:
who the pipeline is, what it may touch, and how changes reach the cluster.

Forces:

- **No secrets in GitHub.** No client secret, no registry password, no kubeconfig.
- **Least privilege.** The pipeline pushes one image and updates one namespace; nothing else.
- **Public repositories.** No real tenant, subscription, client or object ids in the repositories.
- **The cluster is usually stopped** (cost), so a delivery can find no API server.

## Decision

### 1. Pipeline identity: a user-assigned managed identity federated to one GitHub environment

A new user-assigned managed identity, `id-github-mcp-server-dev-swc`, separate from the runtime identity
`id-mcp-server-dev-swc`. It has one federated identity credential:

| Field    | Value                                                                 |
|----------|-----------------------------------------------------------------------|
| issuer   | `https://token.actions.githubusercontent.com`                         |
| subject  | `repo:jmpoliveira@46966387/mcp-server@1444285098:environment:dev`     |
| audience | `api://AzureADTokenExchange`                                          |

A job that declares `environment: dev` and has `permissions: id-token: write` asks GitHub for an OIDC token,
and `azure/login` exchanges it for a Microsoft Entra token of the identity. No secret exists anywhere; the
GitHub token lives for minutes and is bound to the repository, the environment and the run.

The subject uses GitHub's **immutable** format (owner and repository ids next to the names), the default
for repositories created after 2026-07-15, mcp-server included. A renamed, transferred, or deleted and
recreated repository with the same name gets a new id and cannot match (repojacking). GitHub ids are public,
so the subject is committed in `env/dev.bicepparam`.

Why a managed identity and not an app registration: it is declared in Bicep next to its role assignments
(an app registration needs the Microsoft Graph Bicep extension), it can never hold a client secret, and it
is deleted with the resource group. An app registration fits a pipeline that spans several subscriptions
or tenants; this one does not.

Why separate from the runtime identity: revoking or rotating the pipeline must not touch the workload, and
the runtime identity must never be able to push images or change the cluster.

### 2. GitHub environment `dev` as the gate

The `dev` environment in the mcp-server repository allows deployments from `main` only (deployment branch
policy). The subject names the environment, not the branch, so this policy is what stops a workflow on
another branch from getting a token. Pull requests from forks never get the token. A required reviewer is
optional for a single developer and can be added later without changing Azure.

### 3. Least privilege

| Scope                              | Role                                         | Why                                       |
|------------------------------------|----------------------------------------------|-------------------------------------------|
| Registry `craidevswc`              | AcrPush                                      | push and pull images; no delete           |
| Managed namespace `mcp-server`     | Azure Kubernetes Service Namespace User      | `az aks namespace get-credentials`        |
| Managed namespace `mcp-server`     | Azure Kubernetes Service RBAC Writer         | apply the app's objects (Kubernetes API)  |
| Cluster `aks-ai-dev-swc`           | Reader                                       | read the power state (Namespace User only reads the namespace) |

- **The namespace becomes an AKS managed namespace** (`Microsoft.ContainerService/managedClusters/managedNamespaces`,
  GA since November 2025), declared in Bicep: it gives Azure RBAC a namespace-scoped resource to assign
  roles on, and it moves the namespace itself (Pod Security labels, resource quota) from the application
  manifests to the platform. The existing namespace is adopted (`adoptionPolicy: Always`) and kept if the
  resource is deleted (`deletePolicy: Keep`). The quota fits the HPA maximum plus one surge pod
  (4 × the pod's requests and limits).
- **No cluster-scoped Kubernetes permission.** The pipeline cannot create namespaces, ClusterRoles or CRDs,
  and cannot touch `observability`. Consequence: the OpenTelemetry collectors (a DaemonSet with a
  ClusterRole) move to this repository and are applied once per cluster by the cluster administrator; the
  application manifests no longer contain any Namespace object.
- **Registry-wide AcrPush, not repository-scoped.** ACR repository permissions with Entra ABAC are GA, but
  switching the registry to "RBAC Registry + ABAC Repository Permissions" stops honouring AcrPull/AcrPush,
  so the kubelet and the runtime identity would need new roles at the same time. That is its own change.
- **Known limit of RBAC Writer:** it can read Secrets and run pods as any service account in the namespace,
  including `mcp-server`, which is federated to the Databricks service principal. Whoever controls the
  pipeline can therefore act as the workload. This is inherent to any deployer; the mitigations are the
  environment gate (main only, required checks before merge), minimal job permissions, actions pinned by
  commit SHA, and a separate identity that can be revoked alone.
- **The pipeline never starts or stops the cluster:** that would need `managedClusters/start/action` and
  would leave a billed node running. How the workflow handles a stopped cluster is in mcp-server ADR 0004.

### 4. Push-based deployment now, GitOps later

The pipeline applies the manifests to the cluster (push). GitOps (Flux or Argo CD running in the cluster and
pulling the desired state from git) is the documented next step, not adopted now.

| | Push (job applies) | GitOps (Flux / Argo CD) |
|---|---|---|
| Moving parts | one job, existing tools | controllers in the cluster (CPU on a 2 vCPU node), an AKS extension |
| Credentials | pipeline identity reaches the API server | nothing outside reaches the API server; the cluster pulls |
| Drift | corrected only on the next deploy | reconciled continuously |
| Stopped cluster | delivery must be retried after `az aks start` | catches up by itself on start |
| Desired state in git | the image tag lives in the run, not in git | the tag must be committed: with PR-only `main`, a bot PR or a separate config repository |
| Audit | workflow runs and deployments history | git history |

Push wins today because one cluster, one environment and a PR-only `main` make the GitOps write-back the
most expensive part, and the learning goal of this step is the identity chain. Revisit when there is a
second cluster or environment, when drift appears, or when the API server should stop being reachable from
the internet (private cluster). Expected path: Flux through the AKS GitOps extension. With GitOps the
pipeline identity loses its Kubernetes roles and keeps only AcrPush.

## Consequences

- No secret exists to leak or rotate; the trust is one federated credential that names one repository (by
  id) and one environment.
- Each environment gets its own pair of identities (runtime and pipeline), its own GitHub environment and its
  own federated credential; a token for `dev` is useless for `prod`.
- The namespace and the collectors are platform objects owned by this repository; the application
  repository only describes the application.
- Deploying the managed namespace needs the cluster running (ARM creates or adopts a Kubernetes object).
- The API server stays public (authorised by Entra ID and Azure RBAC). GitHub-hosted runners have no fixed
  addresses, so authorised IP ranges are not an option with them.

## Alternatives considered

- **Service principal with a client secret in GitHub secrets:** rejected; a long-lived secret to rotate and
  to leak.
- **One identity for runtime and pipeline:** rejected; see 1.
- **RBAC Writer on the whole cluster:** simpler, but every namespace becomes writable by the pipeline.
- **Role assignment at the plain `.../namespaces/<name>` scope (CLI) instead of a managed namespace:** works
  for Azure RBAC, but Bicep cannot express a scope that is not a resource, so it would live outside the
  templates.
- **Build in the cloud with ACR Tasks:** not available in this subscription (`TasksOperationsNotAllowed`).
- **Azure Pipelines (Azure DevOps):** supports the same keyless model (an Azure Resource Manager service
  connection with workload identity federation, subject `sc://<org>/<project>/<service connection>`) and
  environments with approvals and checks. Rejected here: the code, rulesets and required checks already live
  in GitHub, so it would add a second platform and an extra hop in the trust chain (GitHub to Azure DevOps to
  Azure). It fits an organisation that already runs Azure DevOps (Boards, formal approvals). Note: the Azure
  DevOps issuer for workload identity federation is retired on 2027-07-01; new connections use the Microsoft
  Entra issuer.
- **Jenkins:** self-hosted and very flexible (Jenkinsfile, plugins), but the server must run all the time,
  be patched (plugins are the usual source of vulnerabilities) and be secured as the most privileged
  component; keyless access to Azure would make it an OIDC issuer we publish and protect ourselves. Rejected:
  cost and operations on a 4 vCPU quota with a usually stopped cluster. It fits isolated networks or
  on-premises pipelines that cannot depend on a SaaS CI.

## References

- GitHub OIDC: https://docs.github.com/en/actions/reference/security/oidc
- Immutable subject claims: https://github.blog/changelog/2026-04-23-immutable-subject-claims-for-github-actions-oidc-tokens
- Entra federated credentials and immutable subjects: https://learn.microsoft.com/entra/workload-id/workload-identities-github-immutable-subjects
- Azure Login action: https://github.com/Azure/login
- AKS managed namespaces: https://learn.microsoft.com/azure/aks/concepts-managed-namespaces
- Azure RBAC for Kubernetes authorisation: https://learn.microsoft.com/azure/aks/manage-azure-rbac
- Azure Pipelines workload identity issuer change: https://learn.microsoft.com/azure/devops/pipelines/release/convert-service-connections
- ACR ABAC repository permissions: https://learn.microsoft.com/azure/container-registry/container-registry-rbac-abac-repository-permissions
