#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

TOOLS="$ROOT_DIR/tools/bin"
INFRA_DIR="$LAB_DIR/infra/local"

echo "==> Destroying Lab 01 VMs, network, and pool volumes (preserving results/)"
if [[ -f "$INFRA_DIR/terraform.tfstate" ]]; then
    "$TOOLS/tofu" -chdir="$INFRA_DIR" init -input=false >/dev/null
    "$TOOLS/tofu" -chdir="$INFRA_DIR" destroy -auto-approve -input=false
else
    echo "No terraform.tfstate found in $INFRA_DIR; skipping tofu destroy."
fi

rm -rf "$LAB_DIR/.secrets" "$LAB_DIR/ansible/inventory.ini"
echo "==> Teardown complete. results/ preserved."
