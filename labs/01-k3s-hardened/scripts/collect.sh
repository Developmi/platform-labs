#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
JQ="$ROOT_DIR/tools/bin/jq"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

if [[ "${1:-}" == "--check-requests" ]]; then
    echo "=== Node Memory Requests vs 80% Allocatable ==="
    FAIL=0
    while IFS=$'\t' read -r node alloc_str; do
        # Convert Ki/Mi to MiB
        if [[ "$alloc_str" == *Ki ]]; then
            alloc_mib=$(( ${alloc_str%Ki} / 1024 ))
        elif [[ "$alloc_str" == *Mi ]]; then
            alloc_mib=$(( ${alloc_str%Mi} ))
        else
            alloc_mib=$(( alloc_str / 1024 / 1024 ))
        fi
        limit_80=$(( alloc_mib * 80 / 100 ))

        req_mib="$(kc get pods -A --field-selector "spec.nodeName=${node},status.phase=Running" -o json | "$JQ" -r '
            [ .items[].spec.containers[].resources.requests.memory // "0Mi" ] |
            map(
                if endswith("Mi") then (rtrimstr("Mi") | tonumber)
                elif endswith("Ki") then ((rtrimstr("Ki") | tonumber) / 1024)
                elif endswith("Gi") then ((rtrimstr("Gi") | tonumber) * 1024)
                else 0 end
            ) | add // 0 | floor
        ')"
        pct=$(( req_mib * 100 / alloc_mib ))
        printf '%-14s alloc=%d MiB  requests=%d MiB (%d%%)  max_80pct=%d MiB\n' \
            "$node" "$alloc_mib" "$req_mib" "$pct" "$limit_80"
        if [[ "$req_mib" -gt "$limit_80" ]]; then
            echo "FAIL: $node requests (${req_mib} MiB) > 80% allocatable (${limit_80} MiB)" >&2
            FAIL=1
        fi
    done < <(kc get nodes -o json | "$JQ" -r '.items[] | "\(.metadata.name)\t\(.status.allocatable.memory)"')
    exit "$FAIL"
fi

echo "collect.sh: use --check-requests now; full summary.json generation arrives in Stage 6."
