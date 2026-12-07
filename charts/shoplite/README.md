# ShopLite Helm chart

This chart packages everything in `k8s/` except the database Secret, which is
still created by hand:

- the ShopLite namespace contents (frontend, catalog, inventory, orders,
  PostgreSQL StatefulSet, Services, ConfigMaps)
- the Traefik Ingress for `shoplite.test`
- four HorizontalPodAutoscalers
- the load generator Deployment and ConfigMap
- the `db-backups` PVC and the `db-backup` CronJob
- the NetworkPolicies

It does **not** install Traefik, MetalLB or metrics-server; those are cluster
add-ons installed once, as described in the repository README.

## Validate

```bash
helm lint charts/shoplite
helm template shoplite charts/shoplite \
  --namespace shoplite \
  -f charts/shoplite/values-local.yaml
```

## Install locally

The database Secret and the two PVCs already exist from the native deployment.
`values-local.yaml` therefore sets `create: false` for both PVCs and adopts
them, so the database data is never recreated by Helm.

```bash
bash scripts/k8s-secret.sh          # only if the Secret does not exist yet
helm upgrade --install shoplite charts/shoplite \
  --namespace shoplite --create-namespace \
  -f charts/shoplite/values-local.yaml
```

If you are migrating from the native manifests, use Helm's ownership adoption
instead of deleting the running objects:

```bash
helm upgrade --install shoplite charts/shoplite \
  --namespace shoplite \
  -f charts/shoplite/values-local.yaml \
  --take-ownership
```

## Values

| Value | Default | Meaning |
|-------|---------|---------|
| `images.<service>.registry` | `""` | Image registry; empty means a local image |
| `images.<service>.repository` | `shoplite-*` | Image name |
| `images.<service>.tag` | `local` / `17-alpine` / `1.36` | Explicit version, never `latest` |
| `imagePullSecrets.enabled` / `.name` | `false` / `""` | Use an image pull Secret |
| `hpa.minReplicas` / `maxReplicas` | `2` / `5` | HPA bounds |
| `hpa.targetCPUUtilizationPercentage` | `60` | CPU target as a percentage of requests |
| `hpa.scaleDownStabilizationSeconds` | `60` | Scale-down window |
| `hpa.ordersScaleUpStabilizationSeconds` | `60` | Avoid Java startup scaling |
| `frontend.resources` etc. | brief defaults | Requests and limits per workload |
| `ingress.className` / `host` | `traefik` / `shoplite.test` | Ingress settings |
| `ingress.controllerNamespace` | `traefik` | Namespace allowed into the frontend |
| `loadgen.config.targetUrl` | catalog products URL | Which backend receives load |
| `loadgen.config.concurrency` / `duration` | `10` / `300s` | Load strength |
| `backup.schedule` / `timeZone` | `0 2 * * *` / `Asia/Karachi` | Nightly backup time |
| `backup.retention` | `7` | Number of dump files kept |
| `postgres.persistence.create` | `true` | Create the data PVC or adopt one |
| `backup.persistence.create` | `true` | Create the backup PVC or adopt one |
| `secret.existingSecret` | `shoplite-db` | Secret containing the DB password |

## Upgrade and rollback

```bash
helm upgrade shoplite charts/shoplite -n shoplite \
  -f charts/shoplite/values-local.yaml \
  --set hpa.maxReplicas=6
helm history shoplite -n shoplite
helm rollback shoplite 1 -n shoplite
```

The chart never contains a password. It references the existing Secret key
`password` and fails clearly if that Secret is absent.
