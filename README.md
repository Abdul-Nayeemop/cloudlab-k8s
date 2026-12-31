# CloudLab on Kubernetes (kind)

The same ASP.NET Core API + PostgreSQL application as my [aws-cloud-lab](https://github.com/Abdul-Nayeemop/aws-cloud-lab) (EC2), [cloudlab-terraform](https://github.com/Abdul-Nayeemop/cloudlab-terraform) (Terraform) and [cloudlab-ecs](https://github.com/Abdul-Nayeemop/cloudlab-ecs) (ECS Fargate) projects, now running on **Kubernetes**. The repo has two ways to deploy it: plain YAML manifests applied with `kubectl`, and a **Helm chart** (`helm/cloudlab`) that installs the same app per environment from values files.

The cluster is a local [kind](https://kind.sigs.k8s.io/) cluster (Kubernetes in Docker), so the whole stack runs on one laptop at no cost. The same manifests work on Amazon EKS; only the image location and the storage class would change.

## Architecture

```
Namespace: cloudlab
│
├── Secret      postgres-secret       (DB password, created with kubectl, never stored in Git)
├── ConfigMap   api-config            (DB host, port, name, user, ASPNETCORE_ENVIRONMENT)
│
├── PVC         pgdata (1Gi)           → PV created by the default StorageClass (local-path in kind, EBS on EKS)
├── Deployment  db   (1 replica, Recreate)  ── postgres:17, readiness probe: pg_isready
├── Service     db   :5432             → finds the Postgres pod by label app=db
│
├── Deployment  api  (2 replicas, RollingUpdate) ── cloudlabapi:nonroot
│                     readiness + liveness probes on GET /version
│                     requests 100m CPU / 128Mi, limits 500m CPU / 256Mi
├── Service     api  :8080             → spreads traffic across the API pods
├── Ingress     api  (class traefik)   → routes "/" to Service api
└── HPA         api  (2–5 replicas)    → adds API pods when average CPU > 50% of the request

Namespace: traefik
└── Traefik ingress controller (Helm chart), listening on the node's port 80

Namespace: kube-system
└── metrics-server                     (live CPU/memory per pod, used by kubectl top and the HPA)
```

Request path, with no port-forward:

```
localhost:8081 (Windows) → kind node port 80 → Traefik → Ingress rule "/" → Service api → API pod
                                                              → "db" (CoreDNS) → Service db → Postgres pod → PVC pgdata
```

Windows port 80 was already in use on my PC, so `kind-config.yaml` publishes the node's port 80 as 8081.

## From Docker Compose to Kubernetes

| docker-compose.yml | Kubernetes (this repo) |
|---|---|
| `db:` service, `image: postgres:17` | Deployment `db` (`01-postgres.yaml`) |
| `volumes: pgdata` | PersistentVolumeClaim `pgdata` |
| `healthcheck: pg_isready` | `readinessProbe` running `pg_isready` |
| `.env` file with `POSTGRES_PASSWORD` | Secret `postgres-secret`, read with `secretKeyRef` |
| Container name `db` on the compose network | Service `db`, resolved by CoreDNS |
| `api:` service, `ports: 8080:8080` | Deployment `api` (2 replicas) + Service `api` (`02-api.yaml`) |
| `depends_on: service_healthy` | Not needed: the API restarts until `db` is ready; readiness probes gate traffic |

## Manifests

| File | Objects |
|---|---|
| `00-namespace.yaml` | Namespace `cloudlab` |
| `01-postgres.yaml` | PersistentVolumeClaim `pgdata`, Deployment `db` (`strategy: Recreate`, so two Postgres pods never share the disk), Service `db` |
| `02-api.yaml` | Deployment `api` (2 replicas, `imagePullPolicy: IfNotPresent`, readiness and liveness probes on `/version`, CPU/memory requests and limits, settings from ConfigMap `api-config`), Service `api` |
| `03-configmap.yaml` | ConfigMap `api-config`: `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER`, `ASPNETCORE_ENVIRONMENT` |
| `04-ingress.yaml` | Ingress `api` (`ingressClassName: traefik`): path `/` (Prefix) → Service `api` port 8080 |
| `05-hpa.yaml` | HorizontalPodAutoscaler `api` (`autoscaling/v2`): min 2, max 5 replicas, target 50% average CPU utilization |
| `metrics-server-kind-patch.json` | Adds `--kubelet-insecure-tls` to metrics-server (kind's kubelet certificates are self-signed) |
| `06-rbac.yaml` | ServiceAccount `viewer`, Role `pod-reader` (read-only: pods, pod logs, Services, Deployments; **no Secrets**), RoleBinding `viewer-pod-reader` |
| `07-rbac-test-pod.yaml` | Test pod (`curlimages/curl`) that runs as ServiceAccount `viewer` and calls the Kubernetes API with its mounted token |
| `08-statefulset.yaml` | StatefulSet practice in namespace `cloudlab-sts`: headless Service `pg` + StatefulSet `pg` (Postgres 17) with `volumeClaimTemplates` |
| `debug/` | Four broken manifests used for troubleshooting practice (see *Debugging labs*) |
| `helm/cloudlab/` | Helm chart for the whole app (see *Helm chart*) |
| `kind-config.yaml` | kind cluster with `extraPortMappings`: node port 80 → Windows 8081, 443 → 8443 |
| `traefik-values.yaml` | Helm values: Traefik binds `hostPort` 80/443 on the node and is the default IngressClass |

Non-secret settings come from the ConfigMap (`envFrom`) and the password from the Secret. Kubernetes builds the connection string at start-up from those variables, so no password appears in any file:

```yaml
envFrom:
  - configMapRef:
      name: api-config
env:
  - name: POSTGRES_PASSWORD
    valueFrom:
      secretKeyRef: { name: postgres-secret, key: POSTGRES_PASSWORD }
  - name: ConnectionStrings__Default
    value: "Host=$(DB_HOST);Port=$(DB_PORT);Database=$(DB_NAME);Username=$(DB_USER);Password=$(POSTGRES_PASSWORD);SSL Mode=Disable"
```

## Run it

```powershell
kind create cluster --name cloudlab --config kind-config.yaml
kind load docker-image cloudlabapi:nonroot --name cloudlab   # image built from the aws-cloud-lab Dockerfile

kubectl apply -f 00-namespace.yaml
kubectl config set-context --current --namespace=cloudlab

$s  = Read-Host "Postgres password" -AsSecureString   # hidden while typing
$pw = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=$pw
Remove-Variable s, pw

kubectl apply -f 01-postgres.yaml
kubectl apply -f 03-configmap.yaml   # before the API, which reads it at start-up
kubectl apply -f 02-api.yaml
kubectl get pods -o wide

# Ingress controller (Traefik) and the Ingress rule
helm repo add traefik https://traefik.github.io/charts
helm repo update
helm install traefik traefik/traefik -n traefik --create-namespace -f traefik-values.yaml
kubectl apply -f 04-ingress.yaml

curl.exe http://localhost:8081/api/visits

# metrics-server and autoscaling
kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml
kubectl patch deployment metrics-server -n kube-system --type=json --patch-file metrics-server-kind-patch.json
kubectl top pods
kubectl apply -f 05-hpa.yaml
kubectl get hpa
```

`postgres:17` is pulled by the node from Docker Hub (`kind load` fails on multi-platform images).

## What I tested

| Test | Result |
|---|---|
| End to end | `/api/visits` returned `{"totalVisits":1,"server":"api-8b5b997f4-hrkkc",...}`; the count increased on each refresh |
| **Data persistence** | Deleted the Postgres pod (`kubectl delete pod -l app=db`). The Deployment created a new pod in about 10 s, it re-attached PVC `pgdata`, and the visit count continued from the previous value |
| **Self-healing** | Deleted pods were recreated automatically by their ReplicaSet |
| **Readiness probes** | New pods showed `0/1 Running` until the probe passed, and were only then added to the Service endpoints |
| **Scaling** | `kubectl scale deployment api --replicas=4` added 2 pods (ready in about 9 s); scaling back to 2 terminated the two newest pods cleanly |
| **Rolling update** | `kubectl set image deployment/api api=cloudlabapi:1.0` created a new ReplicaSet and replaced pods one at a time with no drop below 2 ready pods |
| **Rollback** | `kubectl rollout undo deployment/api` scaled the previous ReplicaSet back up; `kubectl rollout history` showed the revisions |
| **Liveness probe** | Pointed the liveness probe at a path that does not exist (`/broken`). The rollout still succeeded (readiness was fine), then each container failed 3 checks and was restarted after about 40 s (`RESTARTS 1`). Re-applying the correct YAML fixed it |
| **Requests and limits** | `kubectl describe node` showed the CPU/memory reserved by all pods (system pods + API). Raising the API request to 50 CPUs left the new pod `Pending` with `0/1 nodes are available: 1 Insufficient cpu` while the old pods kept serving. A request larger than the limit was rejected by the API server |
| **Ingress** | Recreated the cluster with port mappings, installed Traefik with Helm and added an Ingress for `/`. `http://localhost:8081/api/visits` returned `{"totalVisits":1,"server":"api-6fcdb46cb7-cw7sq",...}` with no port-forward, and repeated requests were spread across both API pods |
| **ConfigMap** | Moved DB settings into `api-config`; `/api/visits` still worked with the existing data. Changing a ConfigMap value did not change running pods (`printenv` still showed the old value) until `kubectl rollout restart deployment/api` |

## Autoscaling (HPA)

metrics-server reads CPU and memory from each node's kubelet; the HPA checks it every 15 seconds and sets the Deployment's replica count:

```
desired replicas = ceil(current replicas × current CPU% / target CPU%)
```

CPU % is measured against the pod's **request** (100m), not the limit. At idle each API pod used about 1m (1%).

| Test | Result |
|---|---|
| Load | A busybox pod calling `/api/visits` in a loop pushed CPU above 50%; the HPA scaled `api` from **2 → 5** pods within about a minute |
| Cool-down | After stopping the load, the HPA waited the default 5-minute stabilization window, then scaled back to **2** |
| Liveness under load | One API pod restarted during the test: `describe` showed `Liveness probe failed: ... Client.Timeout exceeded` (default `timeoutSeconds: 1`). The busy pod answered too slowly and was killed even though it was healthy. Fixed with `timeoutSeconds: 3` on liveness and `2` on readiness |

## Debugging labs (`debug/`)

Each file deploys something broken on purpose. Method used every time: `kubectl get pods` → `kubectl describe pod` (read **Events**) → `kubectl logs` (`--previous` for a crashed container) → `kubectl get endpoints`.

| File | Symptom | Cause found with | Fix |
|---|---|---|---|
| `debug-1-imagepull.yaml` | `ErrImagePull` → `ImagePullBackOff` | `describe`: image tag not found | Use an existing tag (`nginx:1.27-alpine`) |
| `debug-2-crashloop.yaml` | `CrashLoopBackOff`, restarts increasing | `logs`: app exits because `DATABASE_URL` is not set | `debug-2-fixed.yaml` adds the variable |
| `debug-3-pending.yaml` | `Pending`, no node assigned | `describe`: `didn't match Pod's node affinity/selector` (`nodeSelector` for a label no node has) | Remove the selector or label a node |
| `debug-4-service.yaml` | Pods Running but requests refused | `get endpoints`: none, the Service selector did not match the pod labels | Selector fixed to `app: shop` |

## Helm chart (`helm/cloudlab`)

The same objects as the YAML files, written as templates. Values that differ per environment come from values files instead of being typed into each manifest, so one chart serves every environment.

```
helm/cloudlab/
├── Chart.yaml          name, chart version 0.1.0, appVersion "nonroot"
├── values.yaml         defaults (prod-like): 2 replicas, Production, 1Gi storage, HPA on
├── values-dev.yaml     overrides for dev: 1 replica, Development, 512Mi, host dev.localhost, HPA off
└── templates/
    ├── _helpers.tpl    common labels
    ├── configmap.yaml  <release>-config
    ├── db.yaml         PVC, Deployment and Service <release>-db
    ├── api.yaml        Deployment and Service <release>-api (checksum/config annotation)
    ├── ingress.yaml    only if ingress.enabled
    ├── hpa.yaml        only if hpa.enabled
    └── NOTES.txt       message printed after install
```

- Every name starts with the **release name** (`{{ .Release.Name }}`), so several copies can run side by side.
- The DB password is not in the chart: it reads an existing Secret (`db.existingSecret`), created with `kubectl` beforehand.
- A `checksum/config` annotation on the API pods changes whenever the ConfigMap changes, so `helm upgrade` restarts the pods automatically (no manual `rollout restart`).
- When the HPA is enabled the Deployment leaves out `replicas`, so Helm and the HPA don't fight over the count.

```powershell
helm lint helm\cloudlab
helm template dev helm\cloudlab -f helm\cloudlab\values-dev.yaml -n cloudlab-dev   # preview the YAML

kubectl create namespace cloudlab-dev
$s  = Read-Host "Dev postgres password" -AsSecureString
$pw = [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($s))
kubectl create secret generic postgres-secret -n cloudlab-dev --from-literal=POSTGRES_PASSWORD=$pw
Remove-Variable s, pw

helm install dev helm\cloudlab -f helm\cloudlab\values-dev.yaml -n cloudlab-dev
curl.exe http://dev.localhost:8081/api/visits
```

| Test | Result |
|---|---|
| Install | Release `dev` in namespace `cloudlab-dev`: 1 API pod + its own Postgres and PVC, running next to the main app in the same cluster |
| Host routing | One Traefik: `dev.localhost:8081` → dev copy (`totalVisits: 1`), `localhost:8081` → main app (`totalVisits: 10423`). Separate databases |
| Upgrade | `helm upgrade ... --set api.replicaCount=2 --set api.environment=Staging` → revision 2: 2 pods, `printenv` showed `Staging`; pods restarted automatically because of the checksum annotation |
| Rollback | `helm rollback dev 1` → revision 3 ("Rollback to 1"): back to 1 pod with `Development`, the same pod-template hash as the first install. Postgres was not touched |
| Uninstall | `helm uninstall dev` removed everything the chart created (including the PVC); the manually created Secret stayed until the namespace was deleted |

## RBAC (`06-rbac.yaml`, `07-rbac-test-pod.yaml`)

A read-only identity for the `cloudlab` namespace: ServiceAccount `viewer` (who) + Role `pod-reader` (what: `get`, `list`, `watch` on pods, `pods/log`, Services and Deployments) + RoleBinding (connects them). Secrets are deliberately left out.

```powershell
kubectl apply -f 06-rbac.yaml
$v = "system:serviceaccount:cloudlab:viewer"
kubectl auth can-i list pods   -n cloudlab    --as $v   # yes
kubectl auth can-i delete pods -n cloudlab    --as $v   # no
kubectl auth can-i get secrets -n cloudlab    --as $v   # no
kubectl auth can-i list pods   -n kube-system --as $v   # no (a Role only covers its namespace)
```

| Test | Result |
|---|---|
| `kubectl get pods` / `logs` as `viewer` | Worked |
| `kubectl get secrets` / `delete pod` as `viewer` | `Error from server (Forbidden): ... cannot list resource "secrets"` / `cannot delete resource "pods"`; nothing was deleted |
| Pod running as `viewer` (`serviceAccountName: viewer`) | Kubernetes mounted a short-lived token (about 1 h, rotated automatically) at `/var/run/secrets/kubernetes.io/serviceaccount/`. `curl --oauth2-bearer` to `https://kubernetes.default.svc` returned a `PodList` for pods and **HTTP 403 Forbidden** for secrets |

No token is stored in any file: the pod spec only names the ServiceAccount.

## StatefulSet (`08-statefulset.yaml`)

Postgres as a StatefulSet in a separate namespace (`cloudlab-sts`), so the main app's data was not touched.

| Test | Result |
|---|---|
| Create | Pod `pg-0` (fixed name, no random hash) and PVC `data-pg-0` created from `volumeClaimTemplates` |
| Delete `pg-0` after inserting a row | Came back as **`pg-0`** in about 7 s, re-attached **`data-pg-0`**; `SELECT` still returned the row |
| Scale to 2 | `pg-1` started only after `pg-0` was ready, with its own new PVC `data-pg-1`. The table did **not** exist on `pg-1`: a StatefulSet gives each pod its own disk but does not replicate data |
| Headless Service | `pg_isready -h pg-0.pg` from `pg-1` → accepting connections (per-pod DNS names) |
| Scale to 1 | `pg-1` (highest number) removed first; PVC `data-pg-1` **kept** |

## What I learned

- **Kubernetes vs ECS:** Deployment ≈ ECS service, pod template ≈ task definition, ReplicaSet ≈ task definition revision, Service ≈ ALB target group, readiness probe ≈ ALB health check, `rollout undo` ≈ redeploying the previous revision.
- **Nodes are not created by Kubernetes.** The scheduler places pods on existing nodes; on EKS the nodes come from a node group (Auto Scaling group), with Cluster Autoscaler or Karpenter adding nodes for pending pods.
- **Secrets are base64-encoded, not encrypted.** Create them outside Git; on EKS use envelope encryption or AWS Secrets Manager.
- **Declarative vs imperative:** `kubectl scale`, `set image` and `rollout undo` change the cluster directly and can drift from the YAML. In a team the image tag is changed in Git and applied by CI/CD or GitOps (Argo CD).
- **Readiness vs liveness:** a failing readiness probe only removes the pod from the Service; a failing liveness probe restarts the container. A successful rollout does not prove the liveness probe is correct.
- **Requests vs limits:** the scheduler places pods using requests (reserved capacity); limits cap usage at run time (CPU is throttled, memory over the limit is `OOMKilled`). On EKS a `Pending` pod with `Insufficient cpu` is what makes Cluster Autoscaler or Karpenter add a node.
- **ConfigMap vs Secret:** non-secret settings go in a ConfigMap and in Git; secrets stay out of Git. Environment variables are read only at container start, so a ConfigMap change needs a `rollout restart`.
- **Ingress:** an Ingress resource is only a routing rule; an ingress controller (here Traefik) does the actual proxying. On EKS the AWS Load Balancer Controller turns the same kind of Ingress into an ALB. I used Traefik because the community ingress-nginx controller was retired in March 2026 (no more releases or security fixes); the Ingress API itself is still supported.
- **HPA:** scales on usage as a percentage of the **request**, so requests must be set. On EKS the HPA adds pods and Cluster Autoscaler or Karpenter adds nodes when those pods are `Pending`.
- **Probe timeouts:** the default `timeoutSeconds: 1` is too short for an app under load; a liveness timeout causes needless restarts, so give liveness more slack than readiness.
- **Debugging order:** status → Events (`describe`) → logs → endpoints. Most failures are named in the Events or the logs.
- **Helm vs copied folders vs `kubectl apply`:** a chart keeps one copy of the templates and only the differences per environment; Helm also records every release revision, and `helm rollback` restores all objects of the release together, while `kubectl rollout undo` covers only one Deployment.
- **RBAC:** permissions are allow-only (nothing is allowed unless a Role grants it), like IAM's implicit deny. A Role/RoleBinding is per namespace; ClusterRole/ClusterRoleBinding cover the whole cluster. On EKS, people get access through EKS access entries (IAM → Kubernetes), and pods get AWS permissions through EKS Pod Identity or IRSA (ServiceAccount → IAM role), so no access keys are needed.
- **StatefulSet vs Deployment:** a StatefulSet gives each pod a fixed name, its own PVC and its own DNS name, and starts/stops pods in order. It does not replicate the data itself; real Postgres replication needs Postgres configuration or an operator, which is why I would use Amazon RDS in production.
- **Namespaces vs clusters:** namespaces separate objects inside one cluster but share its nodes; production usually gets its own cluster.
- **Stateful workloads:** for practice Postgres runs as a pod with a PVC; in production I would keep the database in Amazon RDS and run only the stateless API in Kubernetes.

## Next steps

- Deploy the Helm chart to Amazon EKS (with the AWS Load Balancer Controller)
- TLS on the Ingress (cert-manager) and the Gateway API
