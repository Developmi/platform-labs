#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
K6="$ROOT_DIR/tools/bin/k6"
UV="$ROOT_DIR/tools/bin/uv"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
RAW_DIR="${RAW_DIR:-$LAB_DIR/results/$(date +%Y-%m-%d)/raw}"
CHAOS_DIR="$RAW_DIR/chaos"
LEVELS_FILE="$LAB_DIR/bench/levels.env"
SCENARIOS_JS="$LAB_DIR/bench/scenarios.js"

# shellcheck source=/dev/null
[[ -f "$LEVELS_FILE" ]] && source "$LEVELS_FILE"
K6_CPUS="${K6_CPUS:-0-3}"
RPS="${LEVEL_MED_RPS:-20}"
REPS="${CHAOS_REPS:-3}"
DURATION="${CHAOS_DURATION:-5m}"
TARGET_URL="http://10.77.0.11"

mkdir -p "$CHAOS_DIR"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

cleanup_chaos() {
    echo "==> Restoring caddy-waf service (externalTrafficPolicy: Local) and production overlay"
    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null 2>&1 || true
    "$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf" | kc apply -f - >/dev/null 2>&1 || true
    if [[ "$(LC_ALL=C virsh -c qemu:///system domstate lab1-agent-2 2>/dev/null || true)" != "running" ]]; then
        virsh -c qemu:///system start lab1-agent-2 >/dev/null 2>&1 || true
    fi
}
trap cleanup_chaos EXIT

wait_cluster_ready() {
    kc wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
    kc -n caddy-waf rollout status deployment/caddy-waf --timeout=180s >/dev/null
    kc -n sos-animales rollout status deployment/sos-animales --timeout=180s >/dev/null
    # Ensure 2/2 ready replicas on caddy-waf
    for _ in $(seq 1 60); do
        local rdy
        rdy="$(kc -n caddy-waf get deploy caddy-waf -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        if [[ "${rdy:-0}" -ge 2 ]]; then
            return 0
        fi
        sleep 2
    done
    echo "WARN: caddy-waf readyReplicas did not reach 2 within timeout" >&2
}

measure_recovery_2of2() {
    local t_start="$1"
    while true; do
        local rdy_waf rdy_app a2_ready
        rdy_waf="$(kc -n caddy-waf get deploy caddy-waf -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        rdy_app="$(kc -n sos-animales get deploy sos-animales -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        a2_ready="$(kc get node lab1-agent-2 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo False)"
        if [[ "${rdy_waf:-0}" -ge 2 && "${rdy_app:-0}" -ge 2 && "$a2_ready" == "True" ]]; then
            local t_now
            t_now="$(date +%s)"
            echo $((t_now - t_start))
            return 0
        fi
        sleep 1
    done
}

run_experiment() {
    local exp="$1"
    local rep="$2"
    local tag="${exp}-r${rep}"
    local k6_json="${CHAOS_DIR}/${tag}-k6.json"
    local k6_csv="${CHAOS_DIR}/${tag}-k6.csv"
    local err_csv="${CHAOS_DIR}/${tag}-errors-1s.csv"
    local events_txt="${CHAOS_DIR}/${tag}-events.txt"

    wait_cluster_ready
    echo "==> [${tag}] Starting k6 (${DURATION} @ ${RPS} RPS, Scenario C) -> ${TARGET_URL}"

    taskset -c "$K6_CPUS" "$K6" run --quiet \
        -e TARGET_URL="$TARGET_URL" -e RPS="$RPS" -e DURATION="$DURATION" -e ATTACK_RATE="0" \
        --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
        --summary-export="$k6_json" \
        --out "csv=${k6_csv}" \
        "$SCENARIOS_JS" >/dev/null &
    local k6_pid=$!

    # Wait 30s of steady load before injecting chaos
    sleep 30
    local t_event_start t_chaos rec_s
    t_event_start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    t_chaos="$(date +%s)"

    case "$exp" in
    exp1_pod_delete_local | exp2_pod_delete_cluster)
        local pod_a1
        pod_a1="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 -o jsonpath='{.items[0].metadata.name}')"
        echo "==> [${tag}] Deleting caddy-waf pod on lab1-agent-1: ${pod_a1}"
        kc -n caddy-waf delete pod "$pod_a1" --wait=false
        rec_s="$(measure_recovery_2of2 "$t_chaos")"
        ;;
    exp3_destroy_agent2)
        echo "==> [${tag}] Destroying lab1-agent-2 (virsh destroy)"
        virsh -c qemu:///system destroy lab1-agent-2
        sleep 45
        echo "==> [${tag}] Starting lab1-agent-2 (virsh start)"
        virsh -c qemu:///system start lab1-agent-2
        rec_s="$(measure_recovery_2of2 "$t_chaos")"
        ;;
    esac

    echo "==> [${tag}] Recovered 2/2 replicas in ${rec_s}s; waiting for k6 to finish (${DURATION})"
    wait "$k6_pid" || true

    # Collect Kubernetes events
    kc get events -A --sort-by='.lastTimestamp' >"$events_txt" 2>&1 || true

    # Extract 1-second error timestamps and counts from k6 CSV
    local metrics_out failed_reqs err_secs
    metrics_out="$("$UV" run --locked python3 - "$k6_csv" "$err_csv" <<'PYEOF'
import csv, datetime, sys
from collections import Counter

k6_csv, err_csv = sys.argv[1], sys.argv[2]
counts = Counter()
total_failed = 0

with open(k6_csv, newline="", encoding="utf-8") as f:
    reader = csv.DictReader(f)
    for row in reader:
        if row.get("metric_name") == "http_req_failed" and row.get("metric_value") == "1":
            ts_s = int(float(row["timestamp"]))
            counts[ts_s] += 1
            total_failed += 1

with open(err_csv, "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(["epoch_s", "iso_utc", "error_count"])
    for ts_s in sorted(counts):
        iso = datetime.datetime.fromtimestamp(ts_s, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        w.writerow([ts_s, iso, counts[ts_s]])

print(f"{total_failed},{len(counts)}")
PYEOF
)"
    IFS=',' read -r failed_reqs err_secs <<<"$metrics_out"
    printf '%s,%s,%s,%s,%s,%s\n' "$exp" "$rep" "$t_event_start" "$failed_reqs" "$err_secs" "$rec_s" >>"${CHAOS_DIR}/chaos-runs.csv"
    echo "==> [${tag}] failed_requests=${failed_reqs}, error_seconds=${err_secs}, recovery_seconds=${rec_s}s"
}

# Ensure Scenario C (SecRuleEngine On, no rate limit) is active
"$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf-bench" | kc apply -f - >/dev/null
kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s >/dev/null

echo "experiment,rep,chaos_start_utc,failed_requests,error_seconds,recovery_seconds" >"${CHAOS_DIR}/chaos-runs.csv"

# Experiment 1: delete WAF pod on entry node (externalTrafficPolicy: Local)
kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null
for rep in $(seq 1 "$REPS"); do
    run_experiment "exp1_pod_delete_local" "$rep"
done

# Experiment 2: delete WAF pod on entry node (externalTrafficPolicy: Cluster)
kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Cluster"}}' >/dev/null
for rep in $(seq 1 "$REPS"); do
    run_experiment "exp2_pod_delete_cluster" "$rep"
done
kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null

# Experiment 3: virsh destroy lab1-agent-2 (non-entry node) and restart
for rep in $(seq 1 "$REPS"); do
    run_experiment "exp3_destroy_agent2" "$rep"
done

# Compute medians
"$UV" run --locked python3 - "${CHAOS_DIR}/chaos-runs.csv" "${CHAOS_DIR}/chaos-summary.csv" <<'PYEOF'
import csv, statistics, sys
from collections import defaultdict

in_csv, out_csv = sys.argv[1], sys.argv[2]
groups = defaultdict(lambda: {"failed": [], "err_s": [], "rec_s": []})
with open(in_csv, newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        groups[r["experiment"]]["failed"].append(int(r["failed_requests"]))
        groups[r["experiment"]]["err_s"].append(int(r["error_seconds"]))
        groups[r["experiment"]]["rec_s"].append(int(r["recovery_seconds"]))

with open(out_csv, "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(["experiment", "failed_requests_median", "error_seconds_median", "recovery_seconds_median", "runs_failed", "runs_err_s", "runs_rec_s"])
    for exp in ("exp1_pod_delete_local", "exp2_pod_delete_cluster", "exp3_destroy_agent2"):
        g = groups[exp]
        w.writerow([
            exp,
            int(statistics.median(g["failed"])),
            int(statistics.median(g["err_s"])),
            int(statistics.median(g["rec_s"])),
            "|".join(map(str, g["failed"])),
            "|".join(map(str, g["err_s"])),
            "|".join(map(str, g["rec_s"])),
        ])
PYEOF

echo ""
echo "=== Stage 5 Chaos Medians ==="
column -t -s',' "${CHAOS_DIR}/chaos-summary.csv"
