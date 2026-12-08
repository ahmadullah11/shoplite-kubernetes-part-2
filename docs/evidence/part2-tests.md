# ShopLite Kubernetes Part 2 — Acceptance Test Evidence

Recorded on the local `shoplite` minikube profile (Kubernetes v1.34.0, Calico
CNI). Commands were run from the repository root on 2026-12-07 (Asia/Karachi).

> Host routing note: the MetalLB VIP `192.168.49.200` is assigned to Traefik but
> is not routable from this Windows host, even with `minikube tunnel` running.
> Tests 2, 3 and 5 therefore use a port-forward to the Traefik Service:
>
> ```powershell
> kubectl port-forward -n traefik svc/traefik 18080:80 --address 127.0.0.1
> ```
>
> The request still enters through Traefik and the `shoplite` Ingress; only the
> last network hop differs.

## 1. Traefik has an external address

```console
$ kubectl get svc -n traefik traefik
NAME      TYPE           CLUSTER-IP      EXTERNAL-IP      PORT(S)                      AGE
traefik   LoadBalancer   10.101.86.152   192.168.49.200   80:31283/TCP,443:30755/TCP   4d7h
```

MetalLB assigned `192.168.49.200` from `IPAddressPool/shoplite-pool`.

## 2. The application responds through Traefik

```console
$ curl.exe -s -o NUL -w "with-host=%{http_code}\n" -H "Host: shoplite.test" http://127.0.0.1:18080/
with-host=200
```

## 3. An unknown host is refused

```console
$ curl.exe -s -o NUL -w "no-host=%{http_code}\n" http://127.0.0.1:18080/
no-host=404
```

Traefik returns its own `404 page not found`; no ShopLite Service is exposed
without the Ingress host.

## 4. No ShopLite Service uses NodePort or LoadBalancer

```console
$ kubectl get svc -n shoplite
NAME                TYPE        CLUSTER-IP      EXTERNAL-IP   PORT(S)    AGE
catalog             ClusterIP   10.98.213.180   <none>        3000/TCP   4d5h
frontend            ClusterIP   10.102.48.117   <none>        80/TCP     4d5h
inventory           ClusterIP   10.102.64.112   <none>        8081/TCP   4d5h
orders              ClusterIP   10.96.170.213   <none>        8082/TCP   4d5h
postgres            ClusterIP   10.106.176.79   <none>        5432/TCP   4d5h
postgres-headless   ClusterIP   None            <none>        5432/TCP   4d5h
```

The only external entry point is Traefik.

## 5. Traffic is spread across frontend Pods

Fifty requests were sent through Traefik, then each frontend Pod's access log
was counted over the same window:

```console
$ 1..50 | ForEach-Object { curl.exe -s -o NUL -H "Host: shoplite.test" http://127.0.0.1:18080/ }
$ kubectl get pods -n shoplite -l app.kubernetes.io/name=frontend -o name | ForEach-Object { ... }
frontend-8fb8574d5-d5s7d requests=26
frontend-8fb8574d5-shdvn requests=25
```

Both Pods served traffic; the extra line is a readiness probe.

## 6. Metrics are available

```console
$ kubectl top pods -n shoplite
NAME                         CPU(cores)   MEMORY(bytes)
catalog-7587f987cf-mtpqg     1m           57Mi
catalog-7587f987cf-wls67     1m           55Mi
frontend-8fb8574d5-d5s7d     1m           8Mi
frontend-8fb8574d5-shdvn     1m           9Mi
inventory-6b457d5c94-jnsht   16m          5Mi
inventory-6b457d5c94-lctvq   15m          8Mi
orders-64c7fcf9d8-lggpb      4m           120Mi
orders-64c7fcf9d8-zvvft      4m           120Mi
postgres-0                   30m          77Mi
```

## 7. All four HPAs are watching CPU

```console
$ kubectl get hpa -n shoplite
NAME        REFERENCE              TARGETS        MINPODS   MAXPODS   REPLICAS   AGE
catalog     Deployment/catalog     cpu: 1%/60%    2         5         2          3d23h
frontend    Deployment/frontend    cpu: 2%/60%    2         5         2          3d23h
inventory   Deployment/inventory   cpu: 10%/60%   2         5         2          3d23h
orders      Deployment/orders      cpu: 1%/60%    2         5         2          3d23h
```

Each HPA is `autoscaling/v2`, minimum 2, maximum 5, target 60% CPU, with a
60-second scale-down stabilization window.

## 8. Scale up under load

The live ConfigMap was set to
`TARGET_URL=http://frontend/api/catalog/products`, `CONCURRENCY=150`,
`DURATION=600s`, and the generator was started with:

```console
$ kubectl -n shoplite scale deployment/loadgen --replicas=1
deployment.apps/loadgen scaled
```

HPA samples (20-second interval):

```console
=== 22:57:52 ===
catalog     Deployment/catalog     cpu: 86%/60%   2     5     2
frontend    Deployment/frontend    cpu: 77%/60%   2     5     2
inventory   Deployment/inventory   cpu: 17%/60%   2     5     2
orders      Deployment/orders      cpu: 2%/60%    2     5     2
=== 22:58:13 ===
catalog     Deployment/catalog     cpu: 86%/60%   2     5     3
frontend    Deployment/frontend    cpu: 77%/60%   2     5     3
inventory   Deployment/inventory   cpu: 17%/60%   2     5     2
orders      Deployment/orders      cpu: 2%/60%    2     5     2
```

Final state while the load continued:

```console
$ kubectl get hpa -n shoplite
NAME        REFERENCE              TARGETS        MINPODS   MAXPODS   REPLICAS
catalog     Deployment/catalog     cpu: 70%/60%   2         5         3
frontend    Deployment/frontend    cpu: 58%/60%   2         5         3
inventory   Deployment/inventory   cpu: 16%/60%   2         5         2
orders      Deployment/orders      cpu: 2%/60%    2         5         2

$ kubectl get deploy -n shoplite
NAME        READY   UP-TO-DATE   AVAILABLE
catalog     3/3     3            3
frontend    3/3     3            3
inventory   2/2     2            2
loadgen     1/1     1            1
orders      2/2     2            2
```

The targeted backend and the frontend scaled to three replicas; the two
backends that received no traffic stayed at their minimum of two. The
generator used about 695m CPU after its limit was raised from 200m to 1 CPU.

## 9. Scale down when the load stops

```console
$ kubectl -n shoplite scale deployment/loadgen --replicas=0
deployment.apps/loadgen scaled
```

Samples after the generator stopped:

```console
=== 23:01:47 ===
catalog     Deployment/catalog     cpu: 1%/60%   2     5     3
frontend    Deployment/frontend    cpu: 2%/60%   2     5     3
inventory   Deployment/inventory   cpu: 7%/60%   2     5     2
orders      Deployment/orders      cpu: 1%/60%   2     5     2
=== 23:02:48 ===
catalog     Deployment/catalog     cpu: 1%/60%   2     5     2
frontend    Deployment/frontend    cpu: 2%/60%   2     5     2
inventory   Deployment/inventory   cpu: 6%/60%   2     5     2
orders      Deployment/orders      cpu: 1%/60%   2     5     2
```

Both Deployments returned to the minimum of two replicas after the 60-second
stabilization window.

## 10. A backup runs

Two orders were inserted through `psql` so the restore comparison would have
non-zero data:

```console
$ kubectl exec -n shoplite postgres-0 -- psql -U shop -d shopdb -c \
    "insert into orders (product_id, quantity, total) values (1,1,49.99),(2,2,39.98);"
INSERT 0 2
```

Manual run of the CronJob's Job template:

```console
$ kubectl create job -n shoplite --from=cronjob/db-backup db-backup-manual-2
job.batch/db-backup-manual-2 created
$ kubectl wait -n shoplite --for=condition=complete job/db-backup-manual-2 --timeout=180s
job.batch/db-backup-manual-2 condition met
$ kubectl logs -n shoplite job/db-backup-manual-2
Creating PostgreSQL backup: /backups/shopdb-2026-12-07-2304.sql.gz
Backup complete: /backups/shopdb-2026-12-07-2304.sql.gz (1151 bytes)
Backups on volume: 2
```

The file is plain SQL compressed with gzip (`.sql.gz`) on the dedicated
`db-backups` PVC.

### 10b. The CronJob schedule fires automatically

The 02:00 run on 2026-12-08 did not fire because the laptop was suspended
overnight; `startingDeadlineSeconds: 600` correctly prevents a very late
catch-up. To verify the controller and time zone independently, the schedule
was temporarily set to every minute:

```console
$ kubectl patch cronjob db-backup -n shoplite --type merge \
    --patch-file cronjob-every-minute.json
cronjob.batch/db-backup patched

$ kubectl get cronjob -n shoplite db-backup
NAME        SCHEDULE      TIMEZONE       SUSPEND   ACTIVE   LAST SCHEDULE   AGE
db-backup   */1 * * * *   Asia/Karachi   False     1        9s              11h

$ kubectl logs -n shoplite job/db-backup-29945128
Creating PostgreSQL backup: /backups/shopdb-2026-12-08-1028.sql.gz
Backup complete: /backups/shopdb-2026-12-08-1028.sql.gz (1149 bytes)
Removing old backup: /backups/shopdb-2026-12-07-2304.sql.gz
Backups on volume: 7

$ kubectl get cronjob -n shoplite db-backup -o jsonpath='{.status}'
{"lastScheduleTime":"2026-12-08T05:28:00Z","lastSuccessfulTime":"2026-12-08T05:28:15Z"}
```

The schedule was then restored to `0 2 * * *`:

```console
$ kubectl get cronjob -n shoplite db-backup
NAME        SCHEDULE    TIMEZONE       SUSPEND   ACTIVE   LAST SCHEDULE
db-backup   0 2 * * *   Asia/Karachi   False     0        24s
```

## 11. The backup restores into `restore_check`

```console
$ kubectl apply -f k8s/backup/restore-test-job.yaml
job.batch/db-restore-check created
$ kubectl wait -n shoplite --for=condition=complete job/db-restore-check --timeout=300s
job.batch/db-restore-check condition met
$ kubectl logs -n shoplite job/db-restore-check
Using backup: /backups/shopdb-2026-12-07-2304.sql.gz
Recreating database restore_check
DROP DATABASE
CREATE DATABASE
Loading /backups/shopdb-2026-12-07-2304.sql.gz into restore_check
...
CREATE TABLE
COPY 2
...
Order count in restore_check:
2
Order count in shopdb:
2
Restore check passed; shopdb was not modified.
```

Both databases report two orders. The Job only writes to `restore_check`; it
never writes to `shopdb` or the `postgres-data` PVC.

## 12. Retention keeps the newest seven backups

The Job was run repeatedly (one run per minute, because the file name has
minute precision). The count grows until the eighth distinct file, then the
oldest file is removed:

```console
$ kubectl logs -n shoplite job/db-backup-manual-4
Creating PostgreSQL backup: /backups/shopdb-2026-12-07-2306.sql.gz
Backup complete: /backups/shopdb-2026-12-07-2306.sql.gz (1149 bytes)
Backups on volume: 3

$ kubectl logs -n shoplite job/db-backup-manual-8
Creating PostgreSQL backup: /backups/shopdb-2026-12-07-2310.sql.gz
Backup complete: /backups/shopdb-2026-12-07-2310.sql.gz (1149 bytes)
Backups on volume: 7

$ kubectl logs -n shoplite job/db-backup-manual-9
Creating PostgreSQL backup: /backups/shopdb-2026-12-07-2312.sql.gz
Backup complete: /backups/shopdb-2026-12-07-2312.sql.gz (1147 bytes)
Removing old backup: /backups/shopdb-2026-12-07-2303.sql.gz
Backups on volume: 7
```

A temporary Pod mounted the PVC read-only and listed the result:

```console
$ kubectl logs -n shoplite backup-ls
total 36K
-rw-------    1 postgres postgres    1.1K Dec  7 18:04 shopdb-2026-12-07-2304.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:06 shopdb-2026-12-07-2306.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:07 shopdb-2026-12-07-2307.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:08 shopdb-2026-12-07-2308.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:09 shopdb-2026-12-07-2309.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:10 shopdb-2026-12-07-2310.sql.gz
-rw-------    1 postgres postgres    1.1K Dec  7 18:12 shopdb-2026-12-07-2312.sql.gz
-rw-------    1 postgres postgres    6.2K Dec  3 19:31 shopdb-20261203-193133Z.dump
```

Exactly seven `shopdb-*.sql.gz` files remain. The older `.dump` file is a
Part 1 artifact with a different name; the retention glob deliberately matches
only the Part 2 `.sql.gz` files.

## 13. Helm install, upgrade and rollback

```console
$ helm lint charts/shoplite
==> Linting charts/shoplite
[INFO] Chart.yaml: icon is recommended

1 chart(s) linted, 0 chart(s) failed
```

Install:

```console
$ helm install shoplite charts/shoplite --namespace shoplite \
    -f charts/shoplite/values-local.yaml --wait
NAME: shoplite
LAST DEPLOYED: Mon Dec  7 23:19:37 2026
NAMESPACE: shoplite
STATUS: deployed
REVISION: 1
```

Upgrade with a changed value:

```console
$ helm upgrade shoplite charts/shoplite --namespace shoplite \
    -f charts/shoplite/values-local.yaml --set hpa.maxReplicas=6 --wait
Release "shoplite" has been upgraded. Happy Helming!
REVISION: 2

$ kubectl get hpa catalog -n shoplite -o jsonpath='{.spec.maxReplicas}'
6
```

Rollback to the install revision:

```console
$ helm rollback shoplite 1 --namespace shoplite --wait
Rollback was a success! Happy Helming!

$ kubectl get hpa catalog -n shoplite -o jsonpath='{.spec.maxReplicas}'
5

$ curl.exe -s -o NUL -w "rollback=%{http_code}\n" -H "Host: shoplite.test" http://127.0.0.1:18080/
rollback=200

$ helm history shoplite -n shoplite
REVISION  UPDATED                   STATUS      CHART           APP VERSION  DESCRIPTION
1         Mon Dec  7 23:19:37 2026  superseded  shoplite-0.2.0  1.0.0        Install complete
2         Mon Dec  7 23:21:07 2026  superseded  shoplite-0.2.0  1.0.0        Upgrade complete
3         Mon Dec  7 23:21:13 2026  deployed    shoplite-0.2.0  1.0.0        Rollback to 1
```

The chart adopts the existing `postgres-data` and `db-backups` PVCs because
`values-local.yaml` sets `persistence.create: false`; neither PVC nor the
`shoplite-db` Secret is part of the release manifest, so a reinstall does not
delete data.
