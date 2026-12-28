# CloudLab on Kubernetes (kind)

The same ASP.NET Core API + PostgreSQL application as my [aws-cloud-lab](https://github.com/Abdul-Nayeemop/aws-cloud-lab) (EC2), [cloudlab-terraform](https://github.com/Abdul-Nayeemop/cloudlab-terraform) (Terraform) and [cloudlab-ecs](https://github.com/Abdul-Nayeemop/cloudlab-ecs) (ECS Fargate) projects, now running on **Kubernetes**, written as plain YAML manifests and applied with `kubectl`.

The cluster is a local [kind](https://kind.sigs.k8s.io/) cluster (Kubernetes in Docker), so the whole stack runs on one laptop at no cost. The same manifests work on Amazon EKS; only the image location and the storage class would change.

## Architecture

```
Namespace: cloudlab
│
├── Secret      postgres-secret       (DB password, created with kubectl, never stored in Git)
│
├── PVC         pgdata (1Gi)           → PV created by the default StorageClass (local-path in kind, EBS on EKS)
├── Deployment  db   (1 replica, Recreate)  ── postgres:17, readiness probe: pg_isready
├── Service     db   :5432             → finds the Postgres pod by label app=db
│
├── Deployment  api  (2 replicas, RollingUpdate) ── cloudlabapi:nonroot, readiness probe: GET /version
└── Service     api  :8080             → spreads traffic across both API pods
```

Request path (tested with `kubectl port-forward svc/api 8080:8080`):

```
localhost:8080 → Service api → API pod → "db" (CoreDNS) → Service db → Postgres pod → PVC pgdata
```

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
| `02-api.yaml` | Deployment `api` (2 replicas, `imagePullPolicy: IfNotPresent`, readiness probe on `/version`), Service `api` |

The connection string is built from the Secret at start-up using Kubernetes dependent environment variables, so no password appears in any file:

```yaml
- name: ConnectionStrings__Default
  value: "Host=db;Port=5432;Database=cloudlab;Username=postgres;Password=$(POSTGRES_PASSWORD);SSL Mode=Disable"
```

## Run it

```powershell
kind create cluster --name cloudlab
kind load docker-image cloudlabapi:nonroot --name cloudlab   # image built from the aws-cloud-lab Dockerfile

kubectl apply -f 00-namespace.yaml
kubectl config set-context --current --namespace=cloudlab

$pw = Read-Host "Postgres password"
kubectl create secret generic postgres-secret --from-literal=POSTGRES_PASSWORD=$pw
Remove-Variable pw

kubectl apply -f 01-postgres.yaml
kubectl apply -f 02-api.yaml
kubectl get pods -o wide

kubectl port-forward svc/api 8080:8080   # then open http://localhost:8080/api/visits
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

## What I learned

- **Kubernetes vs ECS:** Deployment ≈ ECS service, pod template ≈ task definition, ReplicaSet ≈ task definition revision, Service ≈ ALB target group, readiness probe ≈ ALB health check, `rollout undo` ≈ redeploying the previous revision.
- **Nodes are not created by Kubernetes.** The scheduler places pods on existing nodes; on EKS the nodes come from a node group (Auto Scaling group), with Cluster Autoscaler or Karpenter adding nodes for pending pods.
- **Secrets are base64-encoded, not encrypted.** Create them outside Git; on EKS use envelope encryption or AWS Secrets Manager.
- **Declarative vs imperative:** `kubectl scale`, `set image` and `rollout undo` change the cluster directly and can drift from the YAML. In a team the image tag is changed in Git and applied by CI/CD or GitOps (Argo CD).
- **Stateful workloads:** for practice Postgres runs as a pod with a PVC; in production I would keep the database in Amazon RDS and run only the stateless API in Kubernetes.

## Next steps

- Liveness probes, resource requests and limits
- ConfigMap for non-secret settings
- Ingress controller instead of port-forward
- Deploy the same manifests to Amazon EKS
