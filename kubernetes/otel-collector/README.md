# OpenTelemetry Collector on AKS (platform)

The collectors are platform objects (ADR 0006): applied once per cluster by the cluster administrator,
not by an application pipeline. Applications only know the agent's OTLP endpoint,
`http://otel-agent.observability.svc.cluster.local:4318`.

```
app pod --OTLP/HTTP--> otel-agent (DaemonSet, one per node, adds k8s.* attributes)
        --OTLP/gRPC--> otel-gateway (Deployment, batches, holds the only credential)
        --> Application Insights
```

```
base/               namespace observability (Pod Security "restricted"), agent (DaemonSet, read-only
                    ClusterRole for k8s_attributes, Service with internalTrafficPolicy: Local),
                    gateway (Deployment + Service)
overlays/example/   placeholders: registry, connection string
overlays/local/     your copy with real values (git-ignored)
```

## Apply

```bash
# once per registry: import the collector image (no Docker Hub pulls at runtime)
az acr import -n <registry> --source docker.io/otel/opentelemetry-collector-contrib:<tag> \
  --image otel/opentelemetry-collector-contrib:<tag>

cp -r kubernetes/otel-collector/overlays/example kubernetes/otel-collector/overlays/local
# edit overlays/local/kustomization.yaml (registry), then write the connection string without printing it:
printf 'APPLICATIONINSIGHTS_CONNECTION_STRING=%s\n' "$(az resource show -g <rg> -n <app insights> \
  --resource-type Microsoft.Insights/components --query properties.ConnectionString -o tsv)" \
  > kubernetes/otel-collector/overlays/local/appinsights.env

kubectl kustomize kubernetes/otel-collector/overlays/local       # review
kubectl diff -k kubernetes/otel-collector/overlays/local         # what would change
kubectl apply -k kubernetes/otel-collector/overlays/local
kubectl -n observability rollout status daemonset/otel-agent
kubectl -n observability rollout status deployment/otel-gateway
```

## Notes

- The agent's ClusterRole reads pods, namespaces and ReplicaSets in every namespace: that is why an
  application pipeline, which may only write in its own namespace, cannot apply this.
- The connection string is a Kubernetes Secret (base64, not encrypted by Kustomize). Moving it to Key Vault
  with the Secrets Store CSI driver, and ingestion with Entra ID, are later hardening steps.
- Collector-contrib 0.161+ component names: `k8s_attributes`, `otlp_grpc` / `otlp_http`, `azure_monitor`.
