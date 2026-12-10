resource "vault_auth_backend" "kubernetes" {
  type = "kubernetes"
}

resource "vault_kubernetes_auth_backend_config" "k8s" {
  backend         = vault_auth_backend.kubernetes.path
  kubernetes_host = "https://kubernetes.default.svc:443"
}

resource "vault_policy" "engine_dev" {
  name = "engine-dev-policy"

  policy = <<-HCL
        path "secret/data/dev/*" {
          capabilities = ["read"]
        }
      HCL
}

resource "vault_kubernetes_auth_backend_role" "engine_worker" {
  backend                          = vault_auth_backend.kubernetes.path
  role_name                        = "engine-worker"
  bound_service_account_names      = ["engine-worker"]
  bound_service_account_namespaces = ["data"]
  token_policies                   = [vault_policy.engine_dev.name]
  token_ttl                        = 3600
}

resource "vault_kv_secret_v2" "pii-key" {
  mount = "secret"
  name  = "dev/keys/pii-key"

  data_json = jsonencode({
    key_b64 = var.pii_key_b64
  })
}

resource "vault_kv_secret_v2" "rustfs" {
  mount = "secret"
  name  = "dev/storage/rustfs"

  data_json = jsonencode({
    endpoint   = "http://rustfs-svc.data.svc.cluster.local:9000"
    access_key = data.kubernetes_secret_v1.rustfs.data["RUSTFS_ACCESS_KEY"]
    secret_key = data.kubernetes_secret_v1.rustfs.data["RUSTFS_SECRET_KEY"]
  })
}
