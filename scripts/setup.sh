#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."

missing=()
for tool in python3.12 terraform aws; do
  command -v "$tool" >/dev/null || missing+=("$tool")
done
if (("${#missing[@]}")); then
  printf 'Missing prerequisites: %s\n' "${missing[*]}" >&2
  printf 'See README.md for Ubuntu installation links.\n' >&2
  exit 1
fi
python3.12 -m venv .venv
.venv/bin/python -m pip install -r src/requirements.txt 'pytest==9.2.0' 'ruff==0.17.6'
terraform version
aws --version
printf 'Activate the environment with source .venv/bin/activate\n'
