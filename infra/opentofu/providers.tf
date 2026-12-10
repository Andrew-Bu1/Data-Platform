provider "kubernetes" {
  config_path    = "~/.kube/config"
  config_context = "kind-dataplatform"
}

data "kubernetes_secret_v1" "rustfs" {
  metadata {
    name      = "rustfs-secret"
    namespace = "data"
  }
}

provider "aws" {
  region                      = "us-east-1"
  access_key                  = data.kubernetes_secret_v1.rustfs.data["RUSTFS_ACCESS_KEY"]
  secret_key                  = data.kubernetes_secret_v1.rustfs.data["RUSTFS_SECRET_KEY"]
  s3_use_path_style           = true
  skip_credentials_validation = true
  skip_metadata_api_check     = true
  skip_requesting_account_id  = true
  skip_region_validation      = true

  endpoints {
    s3 = "http://s3.localhost"
  }
}

provider "vault" {
  address = "http://openbao.localhost"
  token   = var.openbao_token
}

data "kubernetes_secret_v1" "pg_superuser" {
  metadata {
    name      = "pg-cluster-superuser"
    namespace = "data"
  }
}

provider "postgresql" {
  host            = "127.0.0.1"
  port            = 5432
  database        = "polaris"
  username        = data.kubernetes_secret_v1.pg_superuser.data["username"]
  password        = data.kubernetes_secret_v1.pg_superuser.data["password"]
  sslmode         = "disable"
  connect_timeout = 10
}

provider "polaris" {
  alias           = "management"
  endpoint        = "http://polaris.localhost/api/management/v1"
  realm           = "POLARIS"
  oauth_token_url = "http://polaris.localhost/api/catalog/v1/oauth/tokens"
  oauth_scope     = "PRINCIPAL_ROLE:ALL"
  client_id       = var.polaris_client_id
  client_secret   = var.polaris_client_secret
}
