# Local Infrastructure (`kind` + Kustomize + Helm + OpenTofu)

Provisions the local M2 Lakehouse foundation on Kubernetes:
- **`infra/kind/kind-cluster.yaml`**: Single-node `kind` cluster (`dataplatform`) with `ingress-ready=true` and ports `80`/`443` mapped to localhost.
- **`infra/kustomize/`**: Namespaces (`ingress`, `cnpg`, `data`), `apps/engine` (`engine-worker` ServiceAccount), and Helm `values-dev.yaml` overrides (`nginx`, `postgres`, `rustfs`, `openbao`, `polaris`).
- **`infra/opentofu/`**: Declarative state for RustFS buckets, OpenBao Kubernetes auth + policies + dev secrets, Postgres `polaris_schema`, `polaris-bootstrap`, and the `polaris` Iceberg catalog.

---

## 1. Prerequisites

- `docker`, `kind`, `kubectl`, `helm`, and `tofu` (OpenTofu)
- Helm repositories added:
  ```bash
  helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx
  helm repo add cnpg https://cloudnative-pg.github.io/charts
  helm repo add rustfs https://charts.rustfs.com
  helm repo add openbao https://openbao.github.io/openbao-helm
  helm repo add polaris https://downloads.apache.org/polaris/helm-chart
  helm repo update
  ```

---

## 2. Create Cluster & Base Kustomize Resources

```bash
kind create cluster --config infra/kind/kind-cluster.yaml

kubectl apply -f infra/kustomize/namespaces/
kubectl apply -k infra/kustomize/apps/engine/overlays/dev
```

---

## 3. Deploy Core Services via Helm

```bash
helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
  -n ingress -f infra/kustomize/helm/nginx/values-dev.yaml --wait

helm upgrade --install cnpg cnpg/cloudnative-pg -n cnpg --wait

helm upgrade --install pg cnpg/cluster \
  -n data -f infra/kustomize/helm/postgres/values-dev.yaml --wait

helm upgrade --install rustfs rustfs/rustfs \
  -n data -f infra/kustomize/helm/rustfs/values-dev.yaml --wait

helm upgrade --install openbao openbao/openbao \
  -n data -f infra/kustomize/helm/openbao/values-dev.yaml --wait

helm upgrade --install polaris polaris/polaris \
  -n data -f infra/kustomize/helm/polaris/values-dev.yaml --wait
```

---

## 4. Configure Platform State with OpenTofu

1. Copy the example variables file and fill in dev values (keep `dev.tfvars` out of Git):
   ```bash
   cp infra/opentofu/dev.tfvars.example infra/opentofu/dev.tfvars
   ```
2. Forward Postgres `5432` briefly in another terminal (HTTP Ingress only routes `80`/`443`):
   ```bash
   kubectl port-forward -n data svc/pg-cluster-rw 5432:5432
   ```
3. Initialize and apply:
   ```bash
   cd infra/opentofu
   tofu init -upgrade
   tofu apply -var-file=dev.tfvars
   ```
   *(If `polaris` started before `polaris-bootstrap` completed and needs a cache refresh, run `kubectl rollout restart deployment/polaris -n data && kubectl rollout status deployment/polaris -n data`, then re-run `tofu apply -var-file=dev.tfvars`.)*

---

## 5. Local Endpoints (`ingress-nginx`)

- **RustFS Console UI:** `http://rustfs.localhost`
- **RustFS S3 API:** `http://s3.localhost`
- **OpenBao UI (token `root`):** `http://openbao.localhost`
- **Apache Polaris REST API:** `http://polaris.localhost`

Get RustFS UI login credentials from Kubernetes:
```bash
kubectl get secret rustfs-secret -n data -o jsonpath='{.data.RUSTFS_ACCESS_KEY}' | base64 -d; echo
kubectl get secret rustfs-secret -n data -o jsonpath='{.data.RUSTFS_SECRET_KEY}' | base64 -d; echo
```

*(If `tofu` or `curl` hits IPv6 `::1` connection refused on `*.localhost`, add `127.0.0.1 rustfs.localhost s3.localhost openbao.localhost polaris.localhost` to `/etc/hosts`.)*
