#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
UV="$ROOT_DIR/tools/bin/uv"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"

OUT_CSV=""
OUT_JSON=""
DONE_FILE=""
INTERVAL_SEC="${SAMPLE_INTERVAL_SEC:-15}"

while [[ $# -gt 0 ]]; do
    case "$1" in
    --out-csv)
        OUT_CSV="${2:?}"
        shift 2
        ;;
    --out-json)
        OUT_JSON="${2:?}"
        shift 2
        ;;
    --done-file)
        DONE_FILE="${2:?}"
        shift 2
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

if [[ -z "$OUT_CSV" || -z "$OUT_JSON" || -z "$DONE_FILE" ]]; then
    echo "Usage: $0 --out-csv <csv> --out-json <json> --done-file <path>" >&2
    exit 2
fi

mkdir -p "$(dirname "$OUT_CSV")" "$(dirname "$OUT_JSON")"
echo "timestamp,epoch_s,node,namespace,pod,container,cpu_seconds_total,mem_working_set_bytes,cfs_periods_total,cfs_throttled_periods_total" >"$OUT_CSV"

sample_once() {
    local ts epoch
    ts="$(date -Iseconds)"
    epoch="$(date +%s)"
    for node in lab1-agent-1 lab1-agent-2; do
        local metrics_raw
        metrics_raw="$("$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" get --raw "/api/v1/nodes/${node}/proxy/metrics/cadvisor" 2>/dev/null || true)"
        "$UV" run --locked python3 -c '
import re, sys

ts, epoch, node = sys.argv[1], sys.argv[2], sys.argv[3]
metrics = {}
pat = re.compile(r"^(container_cpu_usage_seconds_total|container_memory_working_set_bytes|container_cpu_cfs_periods_total|container_cpu_cfs_throttled_periods_total)\{([^}]+)\}\s+([0-9eE.+\-]+)")

for line in sys.stdin:
    m = pat.match(line)
    if not m:
        continue
    metric, labels_str, val = m.group(1), m.group(2), m.group(3)
    labels = dict(re.findall(r"(\w+)=\"([^\"]*)\"", labels_str))
    ns = labels.get("namespace", "")
    container = labels.get("container", "")
    pod = labels.get("pod", "")
    if ns not in ("caddy-waf", "sos-animales") or container not in ("caddy-waf", "sos-animales"):
        continue
    key = (ns, pod, container)
    metrics.setdefault(key, {})[metric] = val

for (ns, pod, container), vals in sorted(metrics.items()):
    cpu = vals.get("container_cpu_usage_seconds_total", "0")
    mem = vals.get("container_memory_working_set_bytes", "0")
    per = vals.get("container_cpu_cfs_periods_total", "0")
    thr = vals.get("container_cpu_cfs_throttled_periods_total", "0")
    print(f"{ts},{epoch},{node},{ns},{pod},{container},{cpu},{mem},{per},{thr}")
' "$ts" "$epoch" "$node" <<<"$metrics_raw" >>"$OUT_CSV"
    done
}

sample_once
while [[ ! -f "$DONE_FILE" ]]; do
    sleep "$INTERVAL_SEC"
    sample_once
done

"$UV" run --locked python3 - "$OUT_CSV" "$OUT_JSON" <<'PYEOF'
import csv, json, sys
from collections import defaultdict

csv_path, json_path = sys.argv[1], sys.argv[2]
rows_by_pod = defaultdict(list)

with open(csv_path, newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        key = (r["namespace"], r["pod"], r["container"])
        rows_by_pod[key].append({
            "t": float(r["epoch_s"]),
            "cpu": float(r["cpu_seconds_total"]),
            "mem": float(r["mem_working_set_bytes"]),
            "per": float(r["cfs_periods_total"]),
            "thr": float(r["cfs_throttled_periods_total"]),
        })

summary = {}
for ns in ("caddy-waf", "sos-animales"):
    pods = [v for (n, _, _), v in rows_by_pod.items() if n == ns and len(v) >= 2]
    if not pods:
        summary[ns] = {"cpu_avg_mcpu": None, "mem_avg_mib": None, "mem_peak_mib": None, "cfs_periods_delta": None, "cfs_throttled_delta": None, "throttle_pct": None}
        continue
    total_mcpu = 0.0
    mem_avgs = []
    mem_peaks = []
    per_delta = 0.0
    thr_delta = 0.0
    for pts in pods:
        dt = max(1.0, pts[-1]["t"] - pts[0]["t"])
        dcpu = max(0.0, pts[-1]["cpu"] - pts[0]["cpu"])
        total_mcpu += (dcpu / dt) * 1000.0
        mems = [p["mem"] / (1024 * 1024) for p in pts]
        mem_avgs.append(sum(mems) / len(mems))
        mem_peaks.append(max(mems))
        per_delta += max(0.0, pts[-1]["per"] - pts[0]["per"])
        thr_delta += max(0.0, pts[-1]["thr"] - pts[0]["thr"])
    throttle_pct = (thr_delta / per_delta * 100.0) if per_delta > 0 else 0.0
    summary[ns] = {
        "pods": len(pods),
        "cpu_total_avg_mcpu": round(total_mcpu, 2),
        "mem_total_avg_mib": round(sum(mem_avgs), 2),
        "mem_total_peak_mib": round(sum(mem_peaks), 2),
        "cfs_periods_delta": int(per_delta),
        "cfs_throttled_delta": int(thr_delta),
        "throttle_pct": round(throttle_pct, 2),
    }

with open(json_path, "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)
PYEOF
