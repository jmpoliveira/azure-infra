# Runbook: the AKS cluster

Creates the cluster of [ADR 0005](../adr/0005-aks-for-learning-and-mcp-server.md), its platform
objects (the `mcp-server` managed namespace and the OpenTelemetry collectors) and the keyless identity of
the mcp-server delivery pipeline ([ADR 0006](../adr/0006-mcp-server-delivery-to-aks.md)). The application
manifests live in the mcp-server repository (`deploy/kubernetes`) and reach the cluster through its `CD`
workflow.

## 0. Before you start

- Stage 1 of the Container Apps runbook is done (registry `craidevswc` and identity
  `id-mcp-server-dev-swc` exist).
- Resource providers registered (once per subscription):

```bash
for p in Microsoft.Compute Microsoft.ContainerService Microsoft.Network; do
  az provider show -n $p --query "[namespace, registrationState]" -o tsv
done
# NotRegistered -> az provider register -n <namespace>
```

- vCPU quota in the region (the node needs 2, an upgrade 2 more):

```bash
az vm list-usage -l swedencentral -o table | grep -iE "regional vcpus|DSv5 Family"
```

- Tools in WSL: `az aks install-cli` installs `kubectl` and `kubelogin`.

## 1. Deploy

The cluster is part of the same template. Keep the Container Apps variables exported (or the app
module is simply left unchanged).

```bash
make what-if RG=$RG     # expect + cluster, + 3 role assignments, + federated credential
make deploy  RG=$RG CONFIRM=yes   # about 5 to 10 minutes
```

## 2. Connect

```bash
az aks get-credentials -g $RG -n aks-ai-dev-swc       # writes ~/.kube/config
kubelogin convert-kubeconfig -l azurecli              # use your az login for the cluster
kubectl get nodes -o wide                             # one node, Ready
kubectl get pods -A                                   # system pods
kubectl auth whoami                                   # your Entra user
```

Role assignments can take a few minutes to apply: a `Forbidden` right after the deploy usually
clears by itself.

## 3. Check workload identity

```bash
az aks show -g $RG -n aks-ai-dev-swc \
  --query "{oidc:oidcIssuerProfile.issuerUrl, workloadIdentity:securityProfile.workloadIdentity.enabled}"
az identity federated-credential list -g $RG --identity-name id-mcp-server-dev-swc -o table
# subject: system:serviceaccount:mcp-server:mcp-server
kubectl get pods -n kube-system | grep -i workload    # the mutating webhook pods
```

## 4. Platform objects

**Managed namespace `mcp-server`** (ADR 0006): part of the template, so it is created or adopted by the
deploy of step 1, which needs the cluster **running**. It carries the Pod Security labels and the resource
quota. Never apply a Namespace object for it with `kubectl`: ARM owns it.

```bash
az aks namespace show -g $RG --cluster-name aks-ai-dev-swc -n mcp-server \
  --query "{state:properties.provisioningState, labels:properties.labels}" -o jsonc
kubectl get namespace mcp-server --show-labels           # kubernetes.azure.com/managedByArm=true
kubectl -n mcp-server describe resourcequota
```

**OpenTelemetry collectors** (agent DaemonSet + gateway Deployment, namespace `observability`): applied
once per cluster by the cluster administrator; see [`kubernetes/otel-collector`](../../kubernetes/otel-collector/README.md).

```bash
kubectl diff  -k kubernetes/otel-collector/overlays/local
kubectl apply -k kubernetes/otel-collector/overlays/local
```

## 5. Delivery pipeline (GitHub Actions, OIDC)

The template creates `id-github-mcp-server-dev-swc`, a federated credential for the mcp-server `dev`
environment (immutable subject, `mcpServerPipelineSubject` in `env/dev.bicepparam`) and four role
assignments: AcrPush on the registry, Reader on the cluster, Namespace User and RBAC Writer on the
`mcp-server` managed namespace.

```bash
PID=$(az identity show -g $RG -n id-github-mcp-server-dev-swc --query principalId -o tsv)
az role assignment list --assignee "$PID" --all --query "[].{role:roleDefinitionName, scope:scope}" -o table
```

The GitHub side, once (values from the Azure CLI, never typed into a file or the chat):

```bash
R=<owner>/mcp-server
gh api -X PUT repos/$R/environments/dev --input - <<'EOF2'
{"can_admins_bypass": false,
 "deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
EOF2
gh api -X POST repos/$R/environments/dev/deployment-branch-policies -f name=main -f type=branch
gh secret set AZURE_CLIENT_ID --env dev --repo $R \
  --body "$(az identity show -g $RG -n id-github-mcp-server-dev-swc --query clientId -o tsv)"
gh secret set AZURE_TENANT_ID       --env dev --repo $R --body "$(az account show --query tenantId -o tsv)"
gh secret set AZURE_SUBSCRIPTION_ID --env dev --repo $R --body "$(az account show --query id -o tsv)"
# plus ENTRA_CLIENT_ID, DATABRICKS_HOST, DATABRICKS_WAREHOUSE_ID, DATABRICKS_SERVICE_CLIENT_ID (secrets)
# and AZURE_RESOURCE_GROUP, AKS_CLUSTER_NAME, ACR_NAME, MCP_PUBLIC_URL (variables): mcp-server ADR 0004
```

With the cluster stopped, a delivery pushes the image and skips the rollout. After `az aks start`:
`gh workflow run cd.yml --repo $R --ref main`.

## Stop, start, clean up

```bash
az aks stop  -g $RG -n aks-ai-dev-swc     # nodes deallocated; disks still billed
az aks start -g $RG -n aks-ai-dev-swc
az aks show  -g $RG -n aks-ai-dev-swc --query powerState.code -o tsv
```

Deleting: `az aks delete -g $RG -n aks-ai-dev-swc` also removes the node resource group (`MC_...`). The
federated credential stays on the identity until it is deleted with
`az identity federated-credential delete`.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| Deploy error about quota (`OperationNotAllowed`, cores) | vCPU quota: pick a smaller size (`aksNodeVmSize`) or ask for more quota |
| `MissingSubscriptionRegistration` | a resource provider of step 0 is not registered |
| `kubectl` asks for a device code or fails to sign in | run `kubelogin convert-kubeconfig -l azurecli` again after `az login` |
| `Forbidden` on every `kubectl` call | the RBAC role assignments are still propagating, or `DEVELOPER_PRINCIPAL_ID` was empty |
| `azure/login` fails with "No matching federated identity record found" | the token's `sub` differs from the credential's subject: check `gh api repos/<owner>/<repo>/actions/oidc/customization/sub` (immutable ids?) and that the job declares `environment: dev` |
| CD `deploy` job: `forbidden` on an object | the application manifests contain something outside the namespace (a Namespace, a ClusterRole): those are platform objects (step 4) |
| CD run green but the pods did not change | the cluster was stopped: the job summary says the rollout was skipped; start it and run the workflow again |
| Managed namespace deploy fails or hangs | the cluster is stopped: `az aks start` first |
