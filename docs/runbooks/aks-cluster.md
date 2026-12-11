# Runbook: the AKS cluster

Creates the cluster of [ADR 0005](../adr/0005-aks-for-learning-and-mcp-server.md). The mcp-server
manifests and their deployment are in the mcp-server repository (`deploy/kubernetes`).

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
