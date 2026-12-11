# ADR 0005: A small AKS cluster with Entra ID, Azure RBAC and workload identity

Status: accepted (2026-12-09).

## Context

mcp-server runs on Azure Container Apps (ADR 0004) and is validated end to end with a Microsoft Foundry
agent. The next goal is learning Kubernetes as most companies run it, with the same image: nodes, pods,
service accounts, manifests, ingress, and the OpenTelemetry agent and gateway pattern. Container Apps
hides all of that.

Constraints of this subscription (credit based): 4 vCPU per region in total, ACR Tasks unavailable. The
Microsoft.Compute and Microsoft.ContainerService resource providers had to be registered first.

## Decision

1. **AKS, Free control plane tier, one system node `Standard_D2s_v5`** (2 vCPU, 8 GiB) running both the
   system pods and the workloads. 4 vCPU of quota leave room for one surge node during upgrades
   (`maxSurge: 1`). Automatic patch upgrades of Kubernetes and of the node image.
2. **People: Microsoft Entra ID + Azure RBAC, local accounts disabled.** No shared admin certificate; the
   developer gets *Azure Kubernetes Service Cluster User Role* (download the kubeconfig) and *Azure
   Kubernetes Service RBAC Cluster Admin* (full Kubernetes access). `kubectl` signs in through `kubelogin`.
3. **Images: the kubelet identity gets `AcrPull`** on the existing registry. No image pull secrets.
4. **Pods: Microsoft Entra Workload ID.** The OIDC issuer and the workload identity webhook are enabled.
   The existing user-assigned identity `id-mcp-server-*` gets a federated credential for the service
   account `mcp-server` in namespace `mcp-server`. The pod exchanges its projected Kubernetes token for an
   Entra token of that identity: the same Databricks service principal as on Container Apps, no new
   grants, no secret.
5. **Networking: Azure CNI overlay.** Pods get addresses from a private overlay range; the VNet is not
   sized per pod.
6. **Access to the app, in order:** `kubectl port-forward` first (nothing exposed to the internet); public
   HTTPS later and optional. The managed NGINX add-on is out of support since November 2026 and the
   application routing Gateway API implementation does not yet manage DNS and TLS, so public HTTPS needs a
   domain, Key Vault and the Secrets Store CSI driver. Foundry keeps calling the Container Apps endpoint.
7. **Manifests live with the application** (`mcp-server/deploy/kubernetes`, Kustomize); the cluster lives
   here.

## Consequences

- **Cost:** the node is a VM billed while it runs. Stop the cluster when idle (`az aks stop`), start it
  again with `az aks start`; stopped, only the disks are billed.
- **One identity, two hosts:** the managed identity is assigned to the container app and federated to the
  service account. Simple (one Databricks principal), but compromising either host yields the same
  identity; in production use one identity per environment and host.
- **Single node:** no high availability; an upgrade or a node failure means downtime. Acceptable for
  learning.
- **No user node pool:** workloads share the system pool. Production separates them (system pool tainted
  for critical add-ons only).
- **mcp-server needs a third token flow** (workload identity: MSAL client assertion read from the
  projected token file), next to client credentials and managed identity.

## References

- AKS overview: https://learn.microsoft.com/azure/aks/what-is-aks
- Free and Standard tiers: https://learn.microsoft.com/azure/aks/free-standard-pricing-tiers
- Entra ID integration and Azure RBAC: https://learn.microsoft.com/azure/aks/manage-azure-rbac
- Disable local accounts: https://learn.microsoft.com/azure/aks/manage-local-accounts-managed-azure-ad
- Workload identity: https://learn.microsoft.com/azure/aks/workload-identity-overview
- Azure CNI overlay: https://learn.microsoft.com/azure/aks/azure-cni-overlay
- Attach a registry: https://learn.microsoft.com/azure/aks/cluster-container-registry-integration
- Start and stop a cluster: https://learn.microsoft.com/azure/aks/start-stop-cluster
- Ingress options: https://learn.microsoft.com/azure/aks/concepts-network-ingress
