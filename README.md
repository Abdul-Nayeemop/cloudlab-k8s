# CloudLab on Kubernetes (kind)

The same ASP.NET Core API + PostgreSQL application as my [aws-cloud-lab](https://github.com/Abdul-Nayeemop/aws-cloud-lab) (EC2), [cloudlab-terraform](https://github.com/Abdul-Nayeemop/cloudlab-terraform) (Terraform) and [cloudlab-ecs](https://github.com/Abdul-Nayeemop/cloudlab-ecs) (ECS Fargate) projects, now running on **Kubernetes**, written as plain YAML manifests and applied with `kubectl`.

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
├── Service     api  :8080             → spreads traffic across both API pods
└── Ingress     api  (class traefik)   → routes "/" to Service api

Namespace: traefik
└── Traefik ingress controller (Helm chart), listening on the node's port 80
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

$pw = Read-Host "Postgres password"
kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=$pw
Remove-Variable pw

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

## What I learned

- **Kubernetes vs ECS:** Deployment ≈ ECS service, pod template ≈ task definition, ReplicaSet ≈ task definition revision, Service ≈ ALB target group, readiness probe ≈ ALB health check, `rollout undo` ≈ redeploying the previous revision.
- **Nodes are not created by Kubernetes.** The scheduler places pods on existing nodes; on EKS the nodes come from a node group (Auto Scaling group), with Cluster Autoscaler or Karpenter adding nodes for pending pods.
- **Secrets are base64-encoded, not encrypted.** Create them outside Git; on EKS use envelope encryption or AWS Secrets Manager.
- **Declarative vs imperative:** `kubectl scale`, `set image` and `rollout undo` change the cluster directly and can drift from the YAML. In a team the image tag is changed in Git and applied by CI/CD or GitOps (Argo CD).
- **Readiness vs liveness:** a failing readiness probe only removes the pod from the Service; a failing liveness probe restarts the container. A successful rollout does not prove the liveness probe is correct.
- **Requests vs limits:** the scheduler places pods using requests (reserved capacity); limits cap usage at run time (CPU is throttled, memory over the limit is `OOMKilled`). On EKS a `Pending` pod with `Insufficient cpu` is what makes Cluster Autoscaler or Karpenter add a node.
- **ConfigMap vs Secret:** non-secret settings go in a ConfigMap and in Git; secrets stay out of Git. Environment variables are read only at container start, so a ConfigMap change needs a `rollout restart`.
- **Ingress:** an Ingress resource is only a routing rule; an ingress controller (here Traefik) does the actual proxying. On EKS the AWS Load Balancer Controller turns the same kind of Ingress into an ALB. I used Traefik because the community ingress-nginx controller was retired in March 2026 (no more releases or security fixes); the Ingress API itself is still supported.
- **Stateful workloads:** for practice Postgres runs as a pod with a PVC; in production I would keep the database in Amazon RDS and run only the stateless API in Kubernetes.

## Next steps

- TLS on the Ingress (cert-manager) and host-based rules
- Try the Gateway API (the newer replacement for Ingress)
- Deploy the same manifests to Amazon EKS
