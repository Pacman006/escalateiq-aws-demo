#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
: "${TF_STATE_BUCKET:?Set TF_STATE_BUCKET to the deployed S3 backend bucket}"
export TF_VAR_state_bucket="$TF_STATE_BUCKET"
export TF_VAR_state_key="${TF_STATE_KEY:-escalateiq/terraform.tfstate}"
export TF_VAR_aws_region="${AWS_REGION:-us-east-1}"
if [[ -v ALERT_EMAIL ]]; then
  export TF_VAR_alert_email="$ALERT_EMAIL"
fi

if [[ "${1:-}" != --destroy || $# != 1 ]]; then
  printf 'Usage: %s --destroy\n' "$0" >&2
  exit 2
fi
if [[ ! -f build/ingest.zip || ! -f build/worker.zip ]]; then
  bash scripts/package.sh
fi
terraform -chdir=infra init -input=false \
  -backend-config="bucket=$TF_VAR_state_bucket" \
  -backend-config="key=$TF_VAR_state_key" \
  -backend-config="region=${TF_STATE_REGION:-$TF_VAR_aws_region}"

umask 077
terraform -chdir=infra plan -destroy -input=false -lock-timeout=2m -out=../build/destroy.tfplan \
  -var="aws_region=$TF_VAR_aws_region" \
  -var="state_bucket=$TF_VAR_state_bucket" -var="state_key=$TF_VAR_state_key"
printf 'Destroy the listed EscalateIQ resources in s3://%s/%s? Type destroy: ' \
  "$TF_VAR_state_bucket" "$TF_VAR_state_key"
read -r confirmation
[[ "$confirmation" == destroy ]] || exit 1
terraform -chdir=infra apply -input=false -lock-timeout=2m ../build/destroy.tfplan
printf 'Workload destroyed. The external state bucket and its version history still exist.\n'
