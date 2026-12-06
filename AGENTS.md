# Working on EscalateIQ

Keep resource names, Lambda environment variables, Terraform outputs, request/response shapes, and script references aligned with the shared contract in README.md. Target Ubuntu 24.04 or WSL2 with Bash and Python 3.12. Keep Bash files in LF format.

Do local verification without AWS credentials. Tests mock AWS calls with the standard library and must run offline. Use synthetic tickets. Do not log descriptions, model response bodies, raw SDK exceptions, Guardrails traces, or secrets.

Do not run Terraform apply or destroy, live AWS write commands, or a live drill during local development verification. Run those only under an explicit deployment or drill request. Keep backend coordinates and credentials out of version control.

## Verification

    bash scripts/setup.sh
    .venv/bin/ruff check .
    .venv/bin/ruff format --check .
    .venv/bin/python -m pytest -q
    shellcheck scripts/*.sh
    bash scripts/package.sh
    terraform -chdir=infra fmt -check -recursive
    terraform -chdir=infra init -backend=false -input=false -lockfile=readonly
    terraform -chdir=infra validate
    trivy config --severity HIGH,CRITICAL --exit-code 1 infra

For shell syntax, run **bash -n** against each script. If a tool or download is unavailable, record the exact failure and continue with the remaining checks.
