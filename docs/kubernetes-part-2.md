# ShopLite Kubernetes Part 2

This document covers the Part 2 additions on the local Minikube cluster:

- MetalLB and Traefik as the only external entry point
- Horizontal Pod Autoscaling for the four application Deployments
- A ConfigMap-driven load generator
- Nightly PostgreSQL backups to a dedicated PVC, with retention and a restore check
- NetworkPolicies for every workload
- An optional Helm chart that packages the same objects

The recorded run of every acceptance test is in
[`docs/evidence/part2-tests.md`](evidence/part2-tests.md).

## Architecture

```text
hosts file: shoplite.test -> 192.168.49.200 (MetalLB VIP)
        |
        v
  Traefik (namespace traefik, Service type LoadBalancer)
        |
        v  Ingress shoplite: shoplite.test/ -> frontend:80
  frontend (ClusterIP, 2-5 Pods)
     |            |             |
     v            v             v
  catalog      inventory      orders       (ClusterIP, 2-5 Pods each)
     |            |             |
     +------------+-------------+
                  v
             postgres (ClusterIP, 1 Pod)

  loadgen (0 or 1 Pod) -> frontend:80 -> the selected backend
  db-backup CronJob  -> postgres:5432 -> db-backups PVC
```

Only Traefik and the load generator may reach the frontend on port 80. The
backends are never exposed outside the namespace.

## Prerequisites

```powershell
kubectl config current-context      # must be "shoplite"
kubectl get nodes
minikube status -p shoplite
```

The profile must use Calico so NetworkPolicies are enforced:

```bash
minikube start -p shoplite --cni=calico
```

All commands below run from the repository root.

## 1. MetalLB

MetalLB gives the Traefik Service an address on the node network. The Helm
release is installed once; the pool is declared in Git.

```bash
helm repo add metallb https://metallb.github.io/metallb
helm repo update
helm upgrade --install metallb metallb/metallb \
  --namespace metallb-system --create-namespace \
  --version 0.16.2

kubectl -n metallb-system rollout status deployment/metallb-controller --timeout=180s
kubectl apply -f k8s/metallb/
```

| Object | Value |
|--------|-------|
| `IPAddressPool/shoplite-pool` | `192.168.49.200-192.168.49.210` |
| `L2Advertisement/shoplite-l2` | advertises `shoplite-pool` |

The range is inside minikube's Docker subnet. An address outside the nodes'
network is assigned but cannot be reached.

```bash
kubectl get ipaddresspool -A
kubectl get l2advertisement -A
```

## 2. Traefik and metrics-server

```bash
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm upgrade --install traefik traefik/traefik \
  --namespace traefik --create-namespace \
  --version 42.3.0 \
  --set service.type=LoadBalancer

minikube addons enable metrics-server -p shoplite
```

| Setting | Value |
|---------|-------|
| Chart | `traefik` `42.3.0` (app `v3.7.17`) |
| Service type | `LoadBalancer` |
| External address | from the MetalLB pool, `192.168.49.200` |
| IngressClass | `traefik` |
| Ingress host | `shoplite.test` |
| Ingress path | `/` (`Prefix`) -> `frontend:80` |

```bash
kubectl -n traefik get svc traefik
LB=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "$LB"
```

### Access from the host

Add the VIP to the hosts file (Administrator on Windows):

```text
192.168.49.200  shoplite.test
```

Then:

```powershell
ipconfig /flushdns
Start-Process http://shoplite.test
```

If the VIP is not routable from the host, keep an elevated
`minikube tunnel -p shoplite` running. The verified fallback is the Traefik
port-forward:

```powershell
kubectl port-forward -n traefik svc/traefik 18080:80 --address 127.0.0.1
# hosts file: 127.0.0.1  shoplite.test
# browse:     http://shoplite.test:18080
```

Test without the hosts file:

```powershell
curl.exe -I -H "Host: shoplite.test" http://192.168.49.200
curl.exe -i http://192.168.49.200                         # 404 from Traefik
curl.exe -H "Host: shoplite.test" http://192.168.49.200/api/catalog/health
```

## 3. Deploy

```bash
bash scripts/k8s-secret.sh
kubectl apply -k k8s/
```

Wait for the database, then the application:

```bash
kubectl -n shoplite rollout status statefulset/postgres --timeout=180s
kubectl -n shoplite rollout status deployment/catalog --timeout=180s
kubectl -n shoplite rollout status deployment/inventory --timeout=180s
kubectl -n shoplite rollout status deployment/orders --timeout=240s
kubectl -n shoplite rollout status deployment/frontend --timeout=180s
```

Expected:

- `postgres-0` is `Running`, `postgres-data` and `db-backups` are `Bound`.
- The four application Deployments run two Pods each; they have no `replicas`
  field because the HPAs own their size.
- `loadgen` is at zero replicas.
- Every ShopLite Service is `ClusterIP`; the only external address is Traefik.

## 4. Requests, limits and autoscaling

Every container has CPU and memory requests and limits. The brief's starting
sizes are used, with one measured adjustment: the Go inventory service's idle
usage varied up to about 55m on this node, so its CPU request is 150m instead
of 50m. At 50m the HPA stayed at maximum with no traffic; at 150m normal idle
sits well below the 60% target.

| Workload | CPU request / limit | Memory request / limit |
|----------|---------------------|------------------------|
| frontend | 50m / 200m | 64Mi / 128Mi |
| catalog | 100m / 500m | 128Mi / 256Mi |
| inventory | 150m / 250m | 32Mi / 64Mi |
| orders | 250m / 1000m | 512Mi / 768Mi |
| postgres | 250m / 500m | 256Mi / 512Mi |
| loadgen | 100m / 1 CPU | 32Mi / 128Mi |
| db-backup | 50m / 500m | 64Mi / 256Mi |

The `wait-for-postgres` init containers also have requests and limits. Use
`kubectl top pods -n shoplite` to compare real usage and tune the values.

All four HPAs use `autoscaling/v2`:

| Setting | Value |
|---------|-------|
| Minimum replicas | 2 |
| Maximum replicas | 5 |
| Target | 60% average CPU utilization |
| Scale-down stabilization | 60 seconds |
| Orders scale-up stabilization | 60 seconds (Java startup) |

```bash
kubectl get hpa -n shoplite
kubectl top pods -n shoplite
kubectl describe hpa catalog -n shoplite
```

An HPA shows `<unknown>` until metrics-server has scraped the Pods, or if the
target container has no CPU request. The scale-down window is deliberately
short so the return to two replicas is visible during a demo.

## 5. Load generator

Files: `k8s/loadgen/configmap.yaml`, `k8s/loadgen/deployment.yaml`.

The Deployment is at `replicas: 0` in Git. Starting and stopping it by hand is
the only manual change allowed in this project:

```bash
kubectl -n shoplite scale deployment/loadgen --replicas=1
kubectl -n shoplite scale deployment/loadgen --replicas=0
```

It reads three keys from the `loadgen-config` ConfigMap:

| Key | Meaning |
|-----|---------|
| `TARGET_URL` | Full URL through the frontend Service |
| `CONCURRENCY` | Number of parallel request workers |
| `DURATION` | Length of one burst (`s`, `m`, `h`, or plain seconds) |

Choose the backend by changing the path:

| Backend | `TARGET_URL` |
|---------|--------------|
| catalog | `http://frontend/api/catalog/products` |
| inventory | `http://frontend/api/inventory/stock/1` |
| orders | `http://frontend/api/orders/orders` |

The image is pinned to `busybox:1.36`. Requests go to the frontend ClusterIP
Service, so they pass through Nginx to the backend exactly like user traffic.

The generator is CPU bound because each worker is a `wget` process. With a
200m limit the Pod itself throttled at roughly 130 requests per 10 seconds and
could not push the catalog past its 60% target. The Deployment now requests
100m and allows 1 CPU, which was enough to take catalog and frontend to three
replicas on this single-node cluster.

```bash
kubectl -n shoplite edit configmap loadgen-config
kubectl -n shoplite rollout restart deployment/loadgen

kubectl -n shoplite scale deployment/loadgen --replicas=1
kubectl -n shoplite get hpa -w
kubectl -n shoplite logs deploy/loadgen --tail=20
```

The frontend scales as well as the targeted backend. `inventory` and `orders`
stay at two replicas when the load targets catalog. Stop the generator and the
HPAs return to two replicas after the 60-second stabilization window.

## 6. Nightly database backup

Files: `k8s/backup/pvc.yaml`, `k8s/backup/cronjob.yaml`.

| Setting | Value |
|---------|-------|
| CronJob | `db-backup` |
| Schedule | `0 2 * * *` |
| Time zone | `Asia/Karachi` |
| PostgreSQL client | `postgres:17-alpine` (matches the server major version) |
| Backup PVC | `db-backups`, 1 Gi, separate from `postgres-data` |
| Format | plain SQL compressed with gzip |
| Filename | `/backups/shopdb-YYYY-MM-DD-HHMM.sql.gz` |
| Retention | newest 7 files |
| Concurrency | `Forbid` |
| Backoff / history | `backoffLimit: 1`, 3 successful Jobs, 1 failed Job |
| Pod label | `app: db-backup` |
| Credentials | `shoplite-db` Secret, injected as `PGPASSWORD` |

```bash
kubectl -n shoplite get cronjob db-backup
kubectl -n shoplite describe cronjob db-backup
kubectl -n shoplite get pvc db-backups
```

The CronJob only starts a run within `startingDeadlineSeconds` (600) of the
scheduled time. On a laptop that is asleep at 02:00, that night's run is
skipped instead of starting hours late; trigger one by hand or wait for the
next night.

### Trigger a backup by hand

```bash
kubectl create job --from=cronjob/db-backup dbbackup-now -n shoplite
kubectl -n shoplite wait --for=condition=complete job/dbbackup-now --timeout=300s
kubectl -n shoplite logs job/dbbackup-now
```

The Job prints the file name and the number of dumps left on the volume.
`postgres-0` does not mount the backup PVC, so list the files with a temporary
Pod that does:

```bash
kubectl -n shoplite run backup-ls --rm -it --restart=Never \
  --image=postgres:17-alpine \
  --overrides='{"spec":{"containers":[{"name":"backup-ls","image":"postgres:17-alpine","command":["sh","-c","ls -lh /backups"],"volumeMounts":[{"name":"backups","mountPath":"/backups"}]}],"volumes":[{"name":"backups","persistentVolumeClaim":{"claimName":"db-backups"}}]}}'
```

Expected log lines:

```text
Creating PostgreSQL backup: /backups/shopdb-2026-12-02-0200.sql.gz
Backup complete: /backups/shopdb-2026-12-02-0200.sql.gz (<bytes> bytes)
Backups on volume: 1
```

The dump stays on `db-backups`. Delete only the manual Job:

```bash
kubectl -n shoplite delete job dbbackup-now
```

### Prove retention

Run the Job eight times. Each run writes one file and then trims the volume to
the newest seven:

```bash
for i in $(seq 1 8); do
  kubectl create job --from=cronjob/db-backup "dbbackup-retention-${i}" -n shoplite
  kubectl -n shoplite wait --for=condition=complete "job/dbbackup-retention-${i}" --timeout=300s
done
kubectl -n shoplite logs job/dbbackup-retention-8   # "Backups on volume: 7"
```

Expected: the last run reports `Backups on volume: 7`; use the `backup-ls` Pod
shown above if you also want the file list.

### Restore into `restore_check`

`k8s/backup/restore-test-job.yaml` is a temporary verification Job and is not
part of `kustomization.yaml`. It loads the newest dump into a new database
named `restore_check` and prints the order count in both databases.

```bash
kubectl apply -f k8s/backup/restore-test-job.yaml
kubectl -n shoplite wait --for=condition=complete job/db-restore-check --timeout=300s
kubectl -n shoplite logs job/db-restore-check
kubectl -n shoplite delete job/db-restore-check
```

Expected output includes two equal numbers:

```text
Order count in restore_check:
2
Order count in shopdb:
2
Restore check passed; shopdb was not modified.
```

The Job never writes to `shopdb` or the `postgres-data` PVC.

## 7. NetworkPolicies

`k8s/networkpolicies/networkpolicies.yaml` contains one policy per workload.
Calico enforces them.

| Source | Destination | Port |
|--------|-------------|------|
| `traefik` namespace | frontend | 80 |
| loadgen | frontend | 80 |
| frontend | catalog | 3000 |
| frontend | inventory | 8081 |
| frontend | orders | 8082 |
| orders | catalog | 3000 |
| orders | inventory | 8081 |
| catalog, inventory, orders | postgres | 5432 |
| `app: db-backup`, `app: db-restore-check` | postgres | 5432 |
| every selected Pod | CoreDNS | 53 |

```bash
kubectl -n shoplite get networkpolicy
kubectl -n shoplite describe networkpolicy frontend
```

The frontend policy allows port 80 only from the Traefik namespace and from
loadgen Pods. Everything else is denied.

## 8. Helm chart (bonus)

`charts/shoplite` packages everything in `k8s/` except the Secret. Cluster
settings live in `charts/shoplite/values-local.yaml`.

```bash
helm lint charts/shoplite
helm template shoplite charts/shoplite \
  --namespace shoplite -f charts/shoplite/values-local.yaml

helm upgrade --install shoplite charts/shoplite \
  --namespace shoplite -f charts/shoplite/values-local.yaml \
  --take-ownership --force-conflicts

helm list -n shoplite
helm upgrade shoplite charts/shoplite -n shoplite \
  -f charts/shoplite/values-local.yaml --set hpa.maxReplicas=6
helm history shoplite -n shoplite
helm rollback shoplite 1 -n shoplite
```

`values-local.yaml` sets `postgres.persistence.create: false` and
`backup.persistence.create: false`, so Helm adopts the existing PVCs instead of
recreating them. The chart never creates the database Secret.

Helm 4 applies resources with server-side apply. When the objects were first
created by `kubectl apply`, a plain adoption fails with a field-manager
conflict, so the command above adds `--take-ownership --force-conflicts`.
After the release owns the fields, later upgrades and rollbacks need no extra
flags. A fresh install into an empty namespace needs neither flag.

## 9. Acceptance tests

The full command/output transcript is in
[`docs/evidence/part2-tests.md`](evidence/part2-tests.md).

| # | What it proves | Command |
|---|----------------|---------|
| 1 | Traefik has an external address | `kubectl get svc -n traefik traefik` |
| 2 | The app loads through the load balancer | `curl -I -H 'Host: shoplite.test' http://$LB` |
| 3 | Other host names are refused | `curl -i http://$LB` |
| 4 | Nothing in ShopLite has a node port | `kubectl get svc -n shoplite` |
| 5 | Traffic is spread | 50 requests, then count frontend access logs |
| 6 | Metrics work | `kubectl top pods -n shoplite` |
| 7 | Autoscalers are watching | `kubectl get hpa -n shoplite` |
| 8 | Scale up under load | start loadgen, watch catalog/frontend grow |
| 9 | Scale down | stop loadgen, watch them return to 2 |
| 10 | A backup runs | `kubectl create job --from=cronjob/db-backup ...` |
| 11 | The backup restores | restore into `restore_check`, compare counts |
| 12 | Old backups are removed | run 8 times, count 7 files |
| 13 | Helm works | `helm list`, `helm upgrade`, `helm rollback` |

## 10. Cleanup

```bash
kubectl -n shoplite scale deployment/loadgen --replicas=0
kubectl -n shoplite delete job dbbackup-now db-restore-check --ignore-not-found
kubectl -n shoplite patch cronjob db-backup -p '{"spec":{"suspend":true}}'
```

Never delete `postgres-data`, `db-backups`, the `shoplite` namespace, the
MetalLB configuration or the Traefik release as part of test cleanup.
