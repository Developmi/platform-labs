#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

JQ="$ROOT_DIR/tools/bin/jq"
KNOWN_HOSTS="$LAB_DIR/.secrets/known_hosts"
SSH_KEY="${SSH_PRIVATE_KEY_PATH:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-automation}"
BENCHMARK="${KUBE_BENCH_PROFILE:-k3s-cis-1.11}"

PHASE="${1:?Usage: $0 <before|after> <raw-dir>}"
RAW_DIR="${2:?Usage: $0 <before|after> <raw-dir>}"
mkdir -p "$RAW_DIR"

if [[ ! -f "$KNOWN_HOSTS" ]]; then
    echo "ERROR: known_hosts not found at $KNOWN_HOSTS" >&2
    exit 1
fi

run_node_bench() {
    local host="$1"
    local ip="$2"
    local targets="$3"
    local out_json="$RAW_DIR/kube-bench-${PHASE}-${host}.json"

    echo "==> Running kube-bench (${PHASE}, benchmark=${BENCHMARK}, targets=${targets}) on ${host} (${ip})"
    ssh -i "$SSH_KEY" -o UserKnownHostsFile="$KNOWN_HOSTS" -o BatchMode=yes "${SSH_USER}@${ip}" \
        "sudo /opt/kube-bench/kube-bench run --config-dir /opt/kube-bench/cfg --benchmark ${BENCHMARK} --targets ${targets} --json" \
        >"$out_json"

    # shellcheck disable=SC2016
    "$JQ" -r --arg h "$host" '.Totals | "\($h): PASS=\(.total_pass) FAIL=\(.total_fail) WARN=\(.total_warn) INFO=\(.total_info)"' "$out_json"
}

run_node_bench "lab1-server" "10.77.0.10" "master,controlplane,etcd,policies,node"
run_node_bench "lab1-agent-1" "10.77.0.11" "node"
run_node_bench "lab1-agent-2" "10.77.0.12" "node"
