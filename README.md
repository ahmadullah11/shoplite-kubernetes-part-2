# ShopLite

A tiny online shop split into five containers. The application is deliberately
minimal; the real work in this project is the Docker / Kubernetes / AWS / CI
side.

| Service   | Folder               | Stack                  | Port | Table      | Endpoints                                                     |
|-----------|----------------------|------------------------|------|------------|---------------------------------------------------------------|
| frontend  | `frontend/`          | React (Vite)           | 80   | –          | UI; calls `/api/<service>/...`                                |
| catalog   | `catalog-service/`   | Node.js + Express      | 3000 | `products` | `GET /health`, `GET /products`, `GET /products/:id`, `POST /products` |
| inventory | `inventory-service/` | Go, `net/http`         | 8081 | `stock`    | `GET /health`, `GET /stock/:productId`, `POST /stock/reserve` |
| orders    | `order-service/`     | Java 21, Spring Boot   | 8082 | `orders`   | `GET /health`, `GET /orders`, `POST /orders`                  |
| postgres  | –                    | `postgres:17-alpine`   | 5432 | all three  | –                                                             |

`POST /orders {"productId":1,"quantity":2}` → orders asks catalog for the price
(unknown product → `400`), asks inventory to reserve stock (not enough → `409`),
then saves the order with `total = price × quantity` and returns `201`.

![ShopLite storefront deployed on Kubernetes](docs/screenshots/shoplite-ui.png)

## Configuration

Every value comes from the environment; see [`.env.example`](.env.example).
Copy it to `.env` (git-ignored) and set real values.

## Running without Docker (for app development only)

Needs Postgres, Node 22+, Go 1.26, Java 21 + Maven.

```bash
# 1. database
createdb shopdb && psql -d shopdb -f db/init.sql

# 2. backends (each in its own terminal, with DB_* exported)
cd catalog-service && npm install && npm start            # :3000
cd inventory-service && go run .                           # :8081
cd order-service && mvn spring-boot:run                    # :8082

# 3. frontend: Vite proxies /api/* to the backends like nginx will
cd frontend && npm install && npm run dev                  # :5173
```

The inventory binary also supports `inventory-service -healthcheck`, which
calls its own `/health` and exits 0/1, for use in a distroless `HEALTHCHECK`.

## ShopLite on Kubernetes, Part 2

Part 2 makes the local deployment production-shaped:

- **Traefik is the only way in.** MetalLB gives the Traefik Service an external
  address, the Ingress routes `shoplite.test` to the frontend, and every
  ShopLite Service is `ClusterIP`.
- **Every workload has requests and limits**, and `frontend`, `catalog`,
  `inventory` and `orders` each have a `HorizontalPodAutoscaler`
  (2–5 replicas, 60% CPU, 60-second scale-down).
- **A load generator** sends traffic to the frontend Service from inside the
  cluster and can target any backend path.
- **`db-backup`** dumps PostgreSQL to a dedicated `db-backups` PVC every night
  at 02:00 Asia/Karachi and keeps the newest seven files.
- **NetworkPolicies** restrict each workload to the traffic it actually needs.
- **`charts/shoplite`** packages the same objects as a bonus Helm chart.

The full operating notes, test commands and expected output are in
[`docs/kubernetes-part-2.md`](docs/kubernetes-part-2.md). The recorded test run
is in [`docs/evidence/part2-tests.md`](docs/evidence/part2-tests.md).

### Prerequisites

- Docker Desktop (or another Docker daemon) running.
- `minikube`, `kubectl`, `helm` and `bash` on `PATH`.
- A minikube profile named `shoplite`, started with Calico so NetworkPolicies
  are enforced:

  ```bash
  minikube start -p shoplite --cni=calico
  kubectl config current-context      # must print "shoplite"
  ```

### 1. Install MetalLB

MetalLB hands out LoadBalancer addresses on a cluster with no cloud provider.
The Helm release is already used in this repository; the pool objects live in
`k8s/metallb/`.

```bash
helm repo add metallb https://metallb.github.io/metallb
helm repo update
helm upgrade --install metallb metallb/metallb \
  --namespace metallb-system --create-namespace \
  --version 0.16.2

# Wait for the controller and speaker, then apply the pool.
kubectl -n metallb-system rollout status deployment/metallb-controller --timeout=180s
kubectl apply -f k8s/metallb/
```

`k8s/metallb/ipaddresspool.yaml` uses `192.168.49.200-192.168.49.210`, which is
inside minikube's Docker subnet (`minikube ip -p shoplite` is `192.168.49.2`).
`l2advertisement.yaml` advertises that pool on layer 2.

> If you prefer the addon, `minikube addons enable metallb -p shoplite` also
> works, but the IP pool must still be configured. This repository uses the
> Helm release plus the two objects in `k8s/metallb/`.

### 2. Install Traefik and metrics-server

Traefik chart `42.3.0`, with its Service left as `LoadBalancer`:

```bash
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm upgrade --install traefik traefik/traefik \
  --namespace traefik --create-namespace \
  --version 42.3.0 \
  --set service.type=LoadBalancer

minikube addons enable metrics-server -p shoplite
```

Wait for the external address:

```bash
kubectl -n traefik get svc traefik
# NAME      TYPE           CLUSTER-IP     EXTERNAL-IP      PORT(S)
# traefik   LoadBalancer   10.96.x.x      192.168.49.200   80:3xxxx/TCP,443:3xxxx/TCP

LB=$(kubectl -n traefik get svc traefik -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
echo "$LB"
```

### 3. Build and load the images

The manifests use locally built images named `shoplite-*:local` with
`imagePullPolicy: IfNotPresent`. Minikube cannot see Docker Desktop's image
store, so every image must be loaded into the cluster:

```bash
docker build -t shoplite-catalog:local   ./catalog-service
docker build -t shoplite-inventory:local ./inventory-service
docker build -t shoplite-orders:local    ./order-service
docker build -t shoplite-frontend:local  ./frontend

minikube image load shoplite-catalog:local
minikube image load shoplite-inventory:local
minikube image load shoplite-orders:local
minikube image load shoplite-frontend:local
```

### 4. Create the database Secret

The Secret is intentionally not in Git. This script creates the namespace if
needed, generates a random hex password, writes `k8s/database/secret.yaml`
(mode `600`, git-ignored) and applies it:

```bash
bash scripts/k8s-secret.sh
```

It refuses to rotate the password while the `postgres-data` PVC exists,
because PostgreSQL only reads `POSTGRES_PASSWORD` on first initialisation.

### 5. Deploy

```bash
kubectl apply -k k8s/
```

Wait for the database first, then the application:

```bash
kubectl -n shoplite rollout status statefulset/postgres --timeout=180s
kubectl -n shoplite rollout status deployment/catalog --timeout=180s
kubectl -n shoplite rollout status deployment/inventory --timeout=180s
kubectl -n shoplite rollout status deployment/orders --timeout=240s
kubectl -n shoplite rollout status deployment/frontend --timeout=180s
```

The four application Deployments deliberately have no `replicas` field; the
HPAs own their size and start them at the minimum of two. `loadgen` is at zero
replicas in Git.

### 6. Open the shop through Traefik

The MetalLB VIP is reachable only from the machine that runs minikube. On the
same machine, add the address to the hosts file:

```text
192.168.49.200  shoplite.test
```

On Windows, edit `C:\Windows\System32\drivers\etc\hosts` as Administrator, then:

```powershell
ipconfig /flushdns
Start-Process http://shoplite.test
```

If the VIP is not routable from your host, run an elevated
`minikube tunnel -p shoplite` and keep it open. The verified fallback is a
port-forward through Traefik; use `127.0.0.1 shoplite.test` and browse
`http://shoplite.test:18080`:

```powershell
kubectl port-forward -n traefik svc/traefik 18080:80 --address 127.0.0.1
```

Test without editing hosts:

```bash
curl -I -H 'Host: shoplite.test' "http://${LB}"
curl -i  "http://${LB}"                 # 404 from Traefik: unknown host
curl -H 'Host: shoplite.test' "http://${LB}/api/catalog/health"
```

### 7. Run the load test

`k8s/loadgen/configmap.yaml` holds `TARGET_URL`, `CONCURRENCY` and `DURATION`.
Change the path to choose the backend under pressure:

| Backend   | `TARGET_URL`                              |
|-----------|-------------------------------------------|
| catalog   | `http://frontend/api/catalog/products`    |
| inventory | `http://frontend/api/inventory/stock/1`   |
| orders    | `http://frontend/api/orders/orders`       |

```bash
kubectl -n shoplite edit configmap loadgen-config
kubectl -n shoplite rollout restart deployment/loadgen

kubectl -n shoplite scale deployment/loadgen --replicas=1
kubectl -n shoplite get hpa -w
```

The frontend scales too, because every request passes through it. Stop the load
and watch the HPAs return to two replicas within a few minutes:

```bash
kubectl -n shoplite scale deployment/loadgen --replicas=0
kubectl -n shoplite get hpa -w
```

### 8. Back up and restore PostgreSQL

The CronJob runs at 02:00 `Asia/Karachi`, writes
`/backups/shopdb-YYYY-MM-DD-HHMM.sql.gz` to the `db-backups` PVC, and deletes
all but the newest seven files.

```bash
# Trigger one backup now.
kubectl create job --from=cronjob/db-backup dbbackup-now -n shoplite
kubectl -n shoplite wait --for=condition=complete job/dbbackup-now --timeout=300s
kubectl -n shoplite logs job/dbbackup-now

# List the dump files on the PVC (postgres-0 does not mount it).
kubectl -n shoplite run backup-ls --rm -it --restart=Never \
  --image=postgres:17-alpine \
  --overrides='{"spec":{"containers":[{"name":"backup-ls","image":"postgres:17-alpine","command":["sh","-c","ls -lh /backups"],"volumeMounts":[{"name":"backups","mountPath":"/backups"}]}],"volumes":[{"name":"backups","persistentVolumeClaim":{"claimName":"db-backups"}}]}}'
```

Restore the newest dump into a separate `restore_check` database and compare
the order counts:

```bash
kubectl apply -f k8s/backup/restore-test-job.yaml
kubectl -n shoplite wait --for=condition=complete job/db-restore-check --timeout=300s
kubectl -n shoplite logs job/db-restore-check
kubectl -n shoplite delete job/db-restore-check
```

The restore Job never writes to `shopdb` or the `postgres-data` PVC.

### 9. Bonus: Helm chart

The chart in `charts/shoplite` installs the same objects except the Secret.
`values-local.yaml` holds the cluster-specific settings (local images, existing
PVCs, Traefik host, backup schedule and retention, load-generator target).

```bash
helm lint charts/shoplite
helm template shoplite charts/shoplite \
  --namespace shoplite -f charts/shoplite/values-local.yaml

# Adopt the running native objects instead of deleting them. Helm 4 applies
# with server-side apply, so also pass --force-conflicts when a field is still
# owned by a previous "kubectl apply".
helm upgrade --install shoplite charts/shoplite \
  --namespace shoplite -f charts/shoplite/values-local.yaml \
  --take-ownership --force-conflicts

helm list -n shoplite
helm upgrade shoplite charts/shoplite -n shoplite \
  -f charts/shoplite/values-local.yaml --set hpa.maxReplicas=6
helm history shoplite -n shoplite
helm rollback shoplite 1 -n shoplite
```

### Verify

```bash
kubectl -n traefik get svc traefik           # LoadBalancer + EXTERNAL-IP
kubectl -n shoplite get svc                  # every Service ClusterIP
kubectl -n shoplite get hpa                  # 4 HPAs, TARGETS not <unknown>
kubectl -n shoplite top pods                 # CPU/memory for every Pod
kubectl -n shoplite get cronjob db-backup
kubectl -n shoplite get pvc                  # postgres-data, db-backups Bound
```

### Update a service

Rebuild the image, reload it, and restart the Deployment. Reloading an image
with the same tag is not enough on its own, because existing Pods keep the
image they started with:

```bash
docker build -t shoplite-catalog:local ./catalog-service
minikube image load shoplite-catalog:local
kubectl -n shoplite rollout restart deployment/catalog
kubectl -n shoplite rollout status deployment/catalog
```

### Troubleshooting

| Symptom | Likely cause and fix |
|---------|----------------------|
| `ErrImageNeverPull` / `ImagePullBackOff` | The image is not inside Minikube, or the name/tag does not match. Re-run `docker build` and `minikube image load`, then `kubectl rollout restart`. |
| `CrashLoopBackOff` | Check `kubectl -n shoplite logs deploy/<name> --previous` and `kubectl -n shoplite describe pod <pod>`. |
| `Pending` Pod after scaling | The node is full. Lower the requests or the HPA maximum; the default orders request is 512Mi. |
| HPA shows `<unknown>` | metrics-server is not ready, or the target container has no CPU request. Check `kubectl top pods -n shoplite`. |
| Traefik `EXTERNAL-IP` stays `<pending>` | MetalLB is not running, the pool has no free address, or there is no `L2Advertisement`. Check `kubectl -n metallb-system get pods` and `kubectl get ipaddresspool -A`. |
| `http://shoplite.test` does not open | The MetalLB VIP is not routable from the host. Run `minikube tunnel -p shoplite` or use the port-forward fallback. |
| Catalog/orders return `503` | PostgreSQL is not ready. Check `kubectl -n shoplite logs postgres-0`. |
| Backup Job fails | Check that the `shoplite-db` Secret exists and that `db-backups` is `Bound`; inspect `kubectl -n shoplite logs job/<job>`. |
| Pods cannot resolve Service names | The NetworkPolicies allow DNS to `kube-system/kube-dns`. If you renamed CoreDNS labels, update `k8s/networkpolicies/networkpolicies.yaml`. |
| All Pods are `Error` after Docker Desktop restarts | The container sandbox is stale. Run `minikube stop -p shoplite` and `minikube start -p shoplite`; PVC data is preserved. |

### Clean up

Stop the workloads but keep the database volume and Secret:

```bash
kubectl -n shoplite scale deployment/loadgen --replicas=0
kubectl -n shoplite delete deployment frontend catalog inventory orders
kubectl -n shoplite delete statefulset postgres
kubectl -n shoplite delete service --all
```

Delete the whole deployment, including the PVCs and **all database and backup
data**:

```bash
kubectl delete -k k8s/
```

> **Warning:** `kubectl delete -k k8s/` includes the namespace, so the PVCs and
> every order/product/stock row are deleted with it. The generated
> `k8s/database/secret.yaml` stays on disk (git-ignored).

To remove everything, including the local cluster:

```bash
minikube delete -p shoplite
```
