#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != --apply ]]; then
  printf 'Usage: %s [--apply]\n' "$0" >&2
  exit 2
fi

: "${TF_STATE_BUCKET:?Set TF_STATE_BUCKET to the existing S3 backend bucket}"
export TF_VAR_state_bucket="$TF_STATE_BUCKET"
export TF_VAR_state_key="${TF_STATE_KEY:-escalateiq/terraform.tfstate}"
export TF_VAR_aws_region="${AWS_REGION:-us-east-1}"
if [[ -v ALERT_EMAIL ]]; then
  export TF_VAR_alert_email="$ALERT_EMAIL"
fi

bash scripts/package.sh
terraform -chdir=infra init -input=false \
  -backend-config="bucket=$TF_VAR_state_bucket" \
  -backend-config="key=$TF_VAR_state_key" \
  -backend-config="region=${TF_STATE_REGION:-$TF_VAR_aws_region}"
umask 077
terraform -chdir=infra plan -input=false -lock-timeout=2m -out=../build/deploy.tfplan \
  -var="aws_region=$TF_VAR_aws_region" \
  -var="state_bucket=$TF_VAR_state_bucket" -var="state_key=$TF_VAR_state_key"

if [[ "${1:-}" == --apply ]]; then
  terraform -chdir=infra apply -input=false -lock-timeout=2m ../build/deploy.tfplan
else
  printf 'Plan saved to build/deploy.tfplan. Run with --apply to plan and deploy.\n'
fi
