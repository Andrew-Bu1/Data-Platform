resource "postgresql_schema" "polaris" {
  name          = "polaris_schema"
  database      = "polaris"
  owner         = "polaris"
  if_not_exists = true
}

resource "kubernetes_job_v1" "polaris_bootstrap" {
  depends_on = [postgresql_schema.polaris]

  metadata {
    name      = "polaris-bootstrap"
    namespace = "data"
  }

  wait_for_completion = true
  timeouts {
    create = "5m"
  }

  spec {
    backoff_limit = 3

    template {
      metadata {}
      spec {
        restart_policy = "OnFailure"

        container {
          name  = "polaris-bootstrap"
          image = "apache/polaris-admin-tool:1.9.0"
          args = [
            "bootstrap",
            "--realm=POLARIS",
            "--credential=POLARIS,${var.polaris_client_id},${var.polaris_client_secret}",
          ]

          env {
            name  = "POLARIS_PERSISTENCE_TYPE"
            value = "relational-jdbc"
          }
          env {
            name  = "QUARKUS_DATASOURCE_DB_KIND"
            value = "postgresql"
          }
          env {
            name  = "QUARKUS_DATASOURCE_JDBC_URL"
            value = "jdbc:postgresql://pg-cluster-rw.data.svc.cluster.local:5432/polaris?currentSchema=polaris_schema"
          }
          env {
            name = "QUARKUS_DATASOURCE_USERNAME"
            value_from {
              secret_key_ref {
                name = "pg-cluster-app"
                key  = "username"
              }
            }
          }
          env {
            name = "QUARKUS_DATASOURCE_PASSWORD"
            value_from {
              secret_key_ref {
                name = "pg-cluster-app"
                key  = "password"
              }
            }
          }
        }
      }
    }
  }
}
