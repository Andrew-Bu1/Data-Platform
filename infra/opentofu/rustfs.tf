resource "aws_s3_bucket" "lakehouse" {
  for_each = toset([
    "lakehouse-landing",
    "lakehouse-raw",
    "lakehouse-staging",
    "lakehouse-curated",
    "lakehouse-mart",
    "lakehouse-archive",
  ])

  bucket        = each.value
  force_destroy = true
}
