# The bucket is provisioned separately with versioning, encryption, and blocked public access.
# Supply bucket, key, and region via -backend-config. For local schema validation use
# terraform init -backend=false. Terraform stores the lock as <state key>.tflock.
terraform {
  backend "s3" {
    use_lockfile = true
    encrypt      = true
  }
}
