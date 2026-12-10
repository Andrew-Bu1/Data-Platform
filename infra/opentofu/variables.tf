variable "openbao_token" {
  type      = string
  sensitive = true
}


variable "pii_key_b64" {
  type      = string
  sensitive = true
}

variable "polaris_client_id" {
  type      = string
  sensitive = true
}

variable "polaris_client_secret" {
  type      = string
  sensitive = true
}
