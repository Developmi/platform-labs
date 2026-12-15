#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C.UTF-8

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

TOOLS="$ROOT_DIR/tools/bin"
UV="$TOOLS/uv"
INFRA_DIR="$LAB_DIR/infra/local"
ANSIBLE_DIR="$LAB_DIR/ansible"
SECRETS_DIR="$LAB_DIR/.secrets"
KNOWN_HOSTS="$SECRETS_DIR/known_hosts"
INVENTORY="$ANSIBLE_DIR/inventory.ini"
HARDENED_DIR="$ROOT_DIR/vendor/hardened"

mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

echo "==> [Stage 1] OpenTofu init & apply (infra/local)"
"$TOOLS/tofu" -chdir="$INFRA_DIR" init -input=false
"$TOOLS/tofu" -chdir="$INFRA_DIR" apply -auto-approve -input=false

echo "==> [Stage 1] Waiting for SSH on VMs and refreshing $KNOWN_HOSTS"
: >"$KNOWN_HOSTS"
chmod 600 "$KNOWN_HOSTS"
VM_IPS=("10.77.0.10" "10.77.0.11" "10.77.0.12")
for ip in "${VM_IPS[@]}"; do
    ready=0
    for _ in $(seq 1 60); do
        key="$(ssh-keyscan -T 3 -t ed25519 "$ip" 2>/dev/null || true)"
        if grep -q "ssh-ed25519" <<<"$key"; then
            printf '%s\n' "$key" >>"$KNOWN_HOSTS"
            ready=1
            break
        fi
        sleep 2
    done
    if [[ "$ready" -ne 1 ]]; then
        echo "ERROR: SSH did not become ready on $ip within 120s" >&2
        exit 1
    fi
    echo "SSH key scanned: $ip"
done

export ANSIBLE_CONFIG="$HARDENED_DIR/ansible.cfg"
export ANSIBLE_COLLECTIONS_PATH="$ROOT_DIR/vendor/ansible_collections:${HOME}/.ansible/collections:/usr/share/ansible/collections"
export ANSIBLE_ROLES_PATH="$HARDENED_DIR/roles"

echo "==> [Stage 1] Running hardened L1 baseline"
"$UV" run --locked ansible-playbook -i "$INVENTORY" "$HARDENED_DIR/playbooks/l1/baseline.yml"

echo "==> [Stage 1] Running hardened L2 hardening (l2_tailscale_enabled=false)"
"$UV" run --locked ansible-playbook -i "$INVENTORY" "$HARDENED_DIR/playbooks/l2/hardening.yml" \
    -e '{"l2_tailscale_enabled": false, "bootstrap_mode": true, "controller_ip": "10.77.0.1"}'

echo "==> [Stage 1] Applying k3s CIS sysctl & br_netfilter"
"$UV" run --locked ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/k3s_cis_sysctl.yml"

echo "==> [Stage 1] VM provisioning and hardening complete."
