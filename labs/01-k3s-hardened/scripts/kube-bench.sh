#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
JQ="$ROOT_DIR/tools/bin/jq"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
KUBE_BENCH_VERSION="${KUBE_BENCH_VERSION:-v0.17.0}"
BENCHMARK="${KUBE_BENCH_PROFILE:-k3s-cis-1.11}"

OUT_JSON="${1:?Usage: $0 <output-json-path>}"
mkdir -p "$(dirname "$OUT_JSON")"

if [[ ! -f "$KUBECONFIG_PATH" ]]; then
    echo "ERROR: kubeconfig not found at $KUBECONFIG_PATH" >&2
    exit 1
fi

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

echo "==> Preparing kube-bench (${KUBE_BENCH_VERSION}, benchmark=${BENCHMARK})"
kc create namespace kube-bench --dry-run=client -o yaml | kc apply -f -
kc label namespace kube-bench pod-security.kubernetes.io/enforce=privileged --overwrite

kc -n kube-bench delete job kube-bench --ignore-not-found --wait=true

JOB_YAML="$(mktemp)"
trap 'rm -f "$JOB_YAML"' EXIT

curl -fsSL "https://raw.githubusercontent.com/aquasecurity/kube-bench/${KUBE_BENCH_VERSION}/job.yaml" -o "$JOB_YAML"

# Patch command to run the pinned k3s benchmark with JSON output, pin to lab1-server,
# and mount /var/lib/rancher/k3s + /etc/rancher/k3s so k3s-cis-1.11 checks can read configs.
"$ROOT_DIR/tools/bin/uv" run --locked python3 - "$JOB_YAML" "$BENCHMARK" <<'PYEOF'
import sys, yaml
path, bench = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8") as f:
    doc = yaml.safe_load(f)
spec = doc["spec"]["template"]["spec"]
spec["nodeSelector"] = {"kubernetes.io/hostname": "lab1-server"}
c = spec["containers"][0]
c["command"] = ["kube-bench", "run", "--benchmark", bench, "--json"]
c["volumeMounts"].extend([
    {"name": "var-lib-rancher-k3s", "mountPath": "/var/lib/rancher/k3s", "readOnly": True},
    {"name": "etc-rancher-k3s", "mountPath": "/etc/rancher/k3s", "readOnly": True},
])
spec["volumes"].extend([
    {"name": "var-lib-rancher-k3s", "hostPath": {"path": "/var/lib/rancher/k3s"}},
    {"name": "etc-rancher-k3s", "hostPath": {"path": "/etc/rancher/k3s"}},
])
with open(path, "w", encoding="utf-8") as f:
    yaml.safe_dump(doc, f, sort_keys=False)
PYEOF

kc -n kube-bench apply -f "$JOB_YAML"
kc -n kube-bench wait --for=condition=complete --timeout=180s job/kube-bench

kc -n kube-bench logs job/kube-bench >"$OUT_JSON"
kc -n kube-bench delete job kube-bench --ignore-not-found

echo "==> kube-bench summary (${OUT_JSON}):"
"$JQ" -r '.Totals | "PASS=\(.total_pass) FAIL=\(.total_fail) WARN=\(.total_warn) INFO=\(.total_info)"' "$OUT_JSON"
