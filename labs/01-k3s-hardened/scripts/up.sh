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

RAW_DIR="${RAW_DIR:-$LAB_DIR/results/$(date +%Y-%m-%d)/raw}"
mkdir -p "$RAW_DIR"
TIMINGS_CSV="$RAW_DIR/up-timings.csv"
if [[ ! -f "$TIMINGS_CSV" ]]; then
    echo "phase,start_utc,end_utc,duration_s" >"$TIMINGS_CSV"
fi

run_phase() {
    local phase="$1"
    shift
    local t0 t1 s_utc e_utc
    t0="$(date +%s)"
    s_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    "$@"
    t1="$(date +%s)"
    e_utc="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '%s,%s,%s,%s\n' "$phase" "$s_utc" "$e_utc" "$((t1 - t0))" >>"$TIMINGS_CSV"
}

wait_ssh_vms() {
    echo "==> [Stage 1] Waiting for SSH on VMs and refreshing $KNOWN_HOSTS"
    : >"$KNOWN_HOSTS"
    chmod 600 "$KNOWN_HOSTS"
    local VM_IPS=("10.77.0.10" "10.77.0.11" "10.77.0.12")
    local ip ready key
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
}

tofu_apply_phase() {
    echo "==> [Stage 1] OpenTofu init & apply (infra/local)"
    "$TOOLS/tofu" -chdir="$INFRA_DIR" init -input=false
    "$TOOLS/tofu" -chdir="$INFRA_DIR" apply -auto-approve -input=false
    wait_ssh_vms
}

hardened_l1_l2_phase() {
    echo "==> [Stage 1] Running hardened L1 baseline"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$HARDENED_DIR/playbooks/l1/baseline.yml"
    echo "==> [Stage 1] Running hardened L2 hardening (l2_tailscale_enabled=false)"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$HARDENED_DIR/playbooks/l2/hardening.yml" \
        -e '{"l2_tailscale_enabled": false, "bootstrap_mode": true, "controller_ip": "10.77.0.1"}'
}

k3s_install_phase() {
    if [[ ! -f "$SECRETS_DIR/k3s_token" ]]; then
        openssl rand -hex 32 >"$SECRETS_DIR/k3s_token"
        chmod 600 "$SECRETS_DIR/k3s_token"
    fi
    echo "==> [Stage 2] Installing k3s base (pre-CIS)"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/k3s_install.yml"
    echo "==> [Stage 2] Waiting for all k3s nodes to be Ready"
    "$TOOLS/kubectl" --kubeconfig "$SECRETS_DIR/kubeconfig" wait --for=condition=Ready nodes --all --timeout=120s
    echo "==> [Stage 2] Installing kube-bench binary on nodes"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/kube_bench_install.yml"
}

cis_hardening_phase() {
    echo "==> [Stage 2] Applying k3s CIS hardening"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/k3s_harden.yml"
    echo "==> [Stage 2] Waiting for all k3s nodes to be Ready after CIS hardening"
    "$TOOLS/kubectl" --kubeconfig "$SECRETS_DIR/kubeconfig" wait --for=condition=Ready nodes --all --timeout=120s
}

idempotency_l2_phase() {
    echo "==> [Stage 2] Re-running hardened L2 for idempotency check"
    "$UV" run --locked ansible-playbook -i "$INVENTORY" "$HARDENED_DIR/playbooks/l2/hardening.yml" \
        -e '{"l2_tailscale_enabled": false, "bootstrap_mode": true, "controller_ip": "10.77.0.1"}'
    "$TOOLS/kubectl" --kubeconfig "$SECRETS_DIR/kubeconfig" wait --for=condition=Ready nodes --all --timeout=120s
}

run_phase "tofu_apply" tofu_apply_phase

export ANSIBLE_CONFIG="$HARDENED_DIR/ansible.cfg"
export ANSIBLE_COLLECTIONS_PATH="$ROOT_DIR/vendor/ansible_collections:${HOME}/.ansible/collections:/usr/share/ansible/collections"
export ANSIBLE_ROLES_PATH="$HARDENED_DIR/roles"

run_phase "hardened_l1_l2" hardened_l1_l2_phase
run_phase "sysctl" "$UV" run --locked ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/k3s_cis_sysctl.yml"
run_phase "k3s" k3s_install_phase
run_phase "kube_bench_before" "$SCRIPT_DIR/kube-bench.sh" before "$RAW_DIR"
run_phase "cis_hardening" cis_hardening_phase
run_phase "kube_bench_after" "$SCRIPT_DIR/kube-bench.sh" after "$RAW_DIR"
run_phase "idempotency_l2" idempotency_l2_phase
echo "==> [Stage 3] Deploying sos-animales + caddy-waf"
run_phase "apps" env ENV_FILE="${ENV_FILE:-$LAB_DIR/results/$(date +%Y-%m-%d)/env.txt}" "$SCRIPT_DIR/deploy_apps.sh"

echo "==> [Stage 2-3] k3s installation, CIS hardening, and app deployment complete."
