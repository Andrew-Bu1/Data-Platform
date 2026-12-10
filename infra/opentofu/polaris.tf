resource "polaris_rest_resource" "catalog" {
  provider = polaris.management

  create_operation_id = "createCatalog"
  read_operation_id   = "getCatalog"
  delete_operation_id = "deleteCatalog"

  path_params = {
    catalogName = "polaris"
  }

  depends_on = [
    kubernetes_job_v1.polaris_bootstrap,
    aws_s3_bucket.lakehouse
  ]

  body = jsonencode({
    catalog = {
      name = "polaris"
      type = "INTERNAL"
      properties = {
        "default-base-location" = "s3://lakehouse-raw"
      }
      storageConfigInfo = {
        storageType = "S3"
        allowedLocations = [
          "s3://lakehouse-raw",
          "s3://lakehouse-staging",
          "s3://lakehouse-curated",
          "s3://lakehouse-mart"
        ]
        endpoint        = "http://rustfs-svc.data.svc.cluster.local:9000"
        pathStyleAccess = true
        stsUnavailable  = true
      }
    }
  })

  id_attribute = "name"
}
