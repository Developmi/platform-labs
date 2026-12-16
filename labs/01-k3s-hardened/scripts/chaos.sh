#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
K6="$ROOT_DIR/tools/bin/k6"
UV="$ROOT_DIR/tools/bin/uv"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
KNOWN_HOSTS="$LAB_DIR/.secrets/known_hosts"
SSH_KEY="${SSH_PRIVATE_KEY_PATH:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-automation}"
AGENT1_IP="10.77.0.11"

MODE="all"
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
TARGET_URL="http://${AGENT1_IP}"

while [[ $# -gt 0 ]]; do
    case "$1" in
    --mode)
        MODE="${2:?--mode requires graceful|abrupt|all}"
        shift 2
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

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
    for _ in $(seq 1 60); do
        local rdy
        rdy="$(kc -n caddy-waf get deploy caddy-waf -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        [[ "${rdy:-0}" -ge 2 ]] && return 0
        sleep 2
    done
    echo "WARN: caddy-waf readyReplicas did not reach 2 within timeout" >&2
}

# Wait until a pod on lab1-agent-1 with UID!=old_uid OR containerID!=old_cid is Ready=True
measure_pod_recovery() {
    local t_start="$1"
    local old_uid="$2"
    local old_cid="$3"
    while true; do
        local info uid cid rdy
        info="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 \
            -o jsonpath='{.items[0].metadata.uid}{"\t"}{.items[0].status.containerStatuses[0].containerID}{"\t"}{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        IFS=$'\t' read -r uid cid rdy <<<"$info"
        if [[ -n "$uid" && -n "$cid" && "$rdy" == "True" && ("$uid" != "$old_uid" || "$cid" != "$old_cid") ]]; then
            echo $(( $(date +%s) - t_start ))
            return 0
        fi
        sleep 1
    done
}

measure_node_and_2of2_recovery() {
    local t_start="$1"
    while true; do
        local rdy_waf rdy_app a2_ready
        rdy_waf="$(kc -n caddy-waf get deploy caddy-waf -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        rdy_app="$(kc -n sos-animales get deploy sos-animales -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo 0)"
        a2_ready="$(kc get node lab1-agent-2 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo False)"
        if [[ "${rdy_waf:-0}" -ge 2 && "${rdy_app:-0}" -ge 2 && "$a2_ready" == "True" ]]; then
            echo $(( $(date +%s) - t_start ))
            return 0
        fi
        sleep 1
    done
}

process_k6_windows() {
    local k6_csv="$1"
    local win_csv="$2"
    local err_csv="$3"
    "$UV" run --locked python3 - "$k6_csv" "$win_csv" "$err_csv" <<'PYEOF'
import csv, datetime, math, sys
from collections import defaultdict

k6_csv, win_csv, err_csv = sys.argv[1], sys.argv[2], sys.argv[3]

def pct(vals, p):
    if not vals: return 0.0
    s = sorted(vals)
    k = (len(s) - 1) * p
    f, c = math.floor(k), math.ceil(k)
    if f == c: return s[int(k)]
    return s[f] * (c - k) + s[c] * (k - f)

buckets = defaultdict(lambda: {"dur": [], "err": 0, "reqs": 0})
total_failed = 0
err_secs = 0

with open(k6_csv, newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        m = r.get("metric_name")
        ts = int(float(r["timestamp"]))
        val = float(r["metric_value"])
        if m == "http_req_duration":
            buckets[ts]["dur"].append(val)
            buckets[ts]["reqs"] += 1
        elif m == "http_req_failed" and val == 1.0:
            buckets[ts]["err"] += 1
            total_failed += 1

peak_p95, peak_p99, peak_max = 0.0, 0.0, 0.0
with open(win_csv, "w", newline="", encoding="utf-8") as wf, open(err_csv, "w", newline="", encoding="utf-8") as ef:
    ww = csv.writer(wf)
    ew = csv.writer(ef)
    ww.writerow(["epoch_s", "iso_utc", "reqs", "errors", "p95_ms", "p99_ms", "max_ms"])
    ew.writerow(["epoch_s", "iso_utc", "error_count"])
    for ts in sorted(buckets):
        iso = datetime.datetime.fromtimestamp(ts, tz=datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        d = buckets[ts]["dur"]
        p95 = round(pct(d, 0.95), 2)
        p99 = round(pct(d, 0.99), 2)
        mx = round(max(d) if d else 0.0, 2)
        peak_p95 = max(peak_p95, p95)
        peak_p99 = max(peak_p99, p99)
        peak_max = max(peak_max, mx)
        ww.writerow([ts, iso, buckets[ts]["reqs"], buckets[ts]["err"], p95, p99, mx])
        if buckets[ts]["err"] > 0:
            err_secs += 1
            ew.writerow([ts, iso, buckets[ts]["err"]])

print(f"{total_failed},{err_secs},{peak_p95},{peak_p99},{peak_max}")
PYEOF
}

ensure_clean_waf_pod() {
    local pod_old new_pod ready restarts
    pod_old="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
    if [[ -n "$pod_old" ]]; then
        echo "==> Resetting WAF pod ${pod_old} on lab1-agent-1 for clean restartCount=0..."
        kc -n caddy-waf delete pod "$pod_old" --wait=true >/dev/null
    fi
    local deadline=$(( $(date +%s) + 120 ))
    while [[ $(date +%s) -lt $deadline ]]; do
        new_pod="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)"
        ready="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 -o jsonpath='{.items[0].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
        restarts="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 -o jsonpath='{.items[0].status.containerStatuses[0].restartCount}' 2>/dev/null || echo 99)"
        if [[ -n "$new_pod" && "$new_pod" != "$pod_old" && "$ready" == "True" && "$restarts" == "0" ]]; then
            echo "==> Clean WAF pod ${new_pod} Ready=True restartCount=0; waiting 60s stability..."
            sleep 60
            return 0
        fi
        sleep 2
    done
    echo "ERROR: Clean WAF pod on lab1-agent-1 did not become ready with restartCount=0" >&2
    return 1
}

run_experiment() {
    local exp="$1"
    local rep="$2"
    local runs_csv="$3"
    local tag="${exp}-r${rep}"
    local k6_json="${CHAOS_DIR}/${tag}-k6.json"
    local k6_csv="${CHAOS_DIR}/${tag}-k6.csv"
    local win_csv="${CHAOS_DIR}/${tag}-window-1s.csv"
    local err_csv="${CHAOS_DIR}/${tag}-errors-1s.csv"
    local events_txt="${CHAOS_DIR}/${tag}-events.txt"
    local ep_txt="${CHAOS_DIR}/${tag}-endpointslices.txt"

    wait_cluster_ready
    if [[ "$exp" == "exp1_pod_delete_local" || "$exp" == "exp2_pod_delete_cluster" || "$exp" == "exp1b_kill9_local" || "$exp" == "exp2b_kill9_cluster" ]]; then
        ensure_clean_waf_pod
    fi
    echo "==> [${tag}] Starting k6 (${DURATION} @ ${RPS} RPS, Scenario C) -> ${TARGET_URL}"

    taskset -c "$K6_CPUS" "$K6" run --quiet \
        -e TARGET_URL="$TARGET_URL" -e RPS="$RPS" -e DURATION="$DURATION" -e ATTACK_RATE="0" \
        --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
        --summary-export="$k6_json" \
        --out "csv=${k6_csv}" \
        "$SCENARIOS_JS" >/dev/null &
    local k6_pid=$!

    sleep 30
    local t_event_start t_chaos rec_s
    t_event_start="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    t_chaos="$(date +%s)"

    case "$exp" in
    exp1_pod_delete_local | exp2_pod_delete_cluster)
        local info pod_a1 old_uid old_cid
        info="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 \
            -o jsonpath='{.items[0].metadata.name}{"\t"}{.items[0].metadata.uid}{"\t"}{.items[0].status.containerStatuses[0].containerID}')"
        IFS=$'\t' read -r pod_a1 old_uid old_cid <<<"$info"
        echo "==> [${tag}] Graceful delete pod ${pod_a1} (uid=${old_uid})"
        kc -n caddy-waf delete pod "$pod_a1" --wait=false
        sleep 2
        kc -n caddy-waf get endpointslices -o wide >"$ep_txt" 2>&1 || true
        rec_s="$(measure_pod_recovery "$t_chaos" "$old_uid" "$old_cid")"
        ;;
    exp1b_kill9_local | exp2b_kill9_cluster)
        local info pod_a1 old_uid old_cid cid_short
        info="$(kc -n caddy-waf get pods -l app.kubernetes.io/name=caddy-waf --field-selector spec.nodeName=lab1-agent-1 \
            -o jsonpath='{.items[0].metadata.name}{"\t"}{.items[0].metadata.uid}{"\t"}{.items[0].status.containerStatuses[0].containerID}')"
        IFS=$'\t' read -r pod_a1 old_uid old_cid <<<"$info"
        cid_short="${old_cid#containerd://}"
        echo "==> [${tag}] Abrupt kill -9 caddy process in ${pod_a1} (cid=${cid_short:0:12})"
        ssh -i "$SSH_KEY" -o UserKnownHostsFile="$KNOWN_HOSTS" -o BatchMode=yes "${SSH_USER}@${AGENT1_IP}" \
            "pid=\$(sudo k3s crictl inspect ${cid_short} | jq -r '.info.pid'); echo \"Killing PID=\$pid\"; sudo kill -9 \"\$pid\""
        sleep 2
        kc -n caddy-waf get endpointslices -o wide >"$ep_txt" 2>&1 || true
        rec_s="$(measure_pod_recovery "$t_chaos" "$old_uid" "$old_cid")"
        ;;
    exp3_destroy_agent2 | exp3b_destroy_agent2_120s)
        local down_sec=45
        [[ "$exp" == "exp3b_destroy_agent2_120s" ]] && down_sec=120
        echo "==> [${tag}] Destroying lab1-agent-2 (virsh destroy) for ${down_sec}s"
        : >"$ep_txt"
        virsh -c qemu:///system destroy lab1-agent-2
        local notready_s="not_reached"
        for i in $(seq 1 "$down_sec"); do
            if [[ "$notready_s" == "not_reached" ]]; then
                local st
                st="$(kc get node lab1-agent-2 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo False)"
                [[ "$st" != "True" ]] && notready_s="$i"
            fi
            if [[ "$i" -eq 30 || "$i" -eq 60 || "$i" -eq 90 || "$i" -eq "$down_sec" ]]; then
                {
                    echo "=== EndpointSlices @ +${i}s (NotReady at +${notready_s}s) ==="
                    for ns in caddy-waf sos-animales; do
                        echo "--- ns=${ns} ---"
                        kc -n "$ns" get endpointslices -o json | jq -c '.items[] | {slice: .metadata.name, endpoints: [.endpoints[]? | {ip: .addresses[0], node: .nodeName, ready: .conditions.ready, serving: .conditions.serving, terminating: .conditions.terminating}]}'
                    done
                } >>"$ep_txt" 2>&1 || true
            fi
            sleep 1
        done
        echo "==> [${tag}] Starting lab1-agent-2 (virsh start); node NotReady observed at +${notready_s}s"
        virsh -c qemu:///system start lab1-agent-2
        rec_s="$(measure_node_and_2of2_recovery "$t_chaos")"
        ;;
    esac

    echo "==> [${tag}] Recovered in ${rec_s}s; waiting for k6 to finish (${DURATION})"
    wait "$k6_pid" || true

    kc get events -A --sort-by='.lastTimestamp' >"$events_txt" 2>&1 || true

    if [[ "$exp" == "exp3_destroy_agent2" || "$exp" == "exp3b_destroy_agent2_120s" ]]; then
        local dist_txt="${CHAOS_DIR}/${tag}-app-distribution.txt"
        {
            echo "=== App request counts since ${t_event_start} ==="
            while IFS=$'\t' read -r pname nname; do
                local cnt
                cnt="$(kc -n sos-animales logs "$pname" --since-time="$t_event_start" 2>/dev/null | grep -cE '"GET /(animals/list|sterilization/campaigns)? HTTP' || true)"
                printf '%-38s node=%-14s requests=%s\n' "$pname" "$nname" "$cnt"
            done < <(kc -n sos-animales get pods -l app.kubernetes.io/name=sos-animales -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.spec.nodeName}{"\n"}{end}')
        } >"$dist_txt"
    fi

    local metrics_out failed_reqs err_secs p95_pk p99_pk max_pk
    metrics_out="$(process_k6_windows "$k6_csv" "$win_csv" "$err_csv")"
    IFS=',' read -r failed_reqs err_secs p95_pk p99_pk max_pk <<<"$metrics_out"
    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$exp" "$rep" "$t_event_start" "$failed_reqs" "$err_secs" "$rec_s" "$p95_pk" "$p99_pk" "$max_pk" >>"$runs_csv"
    echo "==> [${tag}] failed=${failed_reqs}, err_s=${err_secs}, rec=${rec_s}s, peak_p95=${p95_pk}ms, peak_p99=${p99_pk}ms, peak_max=${max_pk}ms"
}

# Ensure Scenario C (SecRuleEngine On, no rate limit) is active
"$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf-bench" | kc apply -f - >/dev/null
kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s >/dev/null

RUNS_CSV="${CHAOS_DIR}/chaos-runs-${MODE}.csv"
SUMMARY_CSV="${CHAOS_DIR}/chaos-summary-${MODE}.csv"
echo "experiment,rep,chaos_start_utc,failed_requests,error_seconds,recovery_seconds,peak_p95_ms,peak_p99_ms,peak_max_ms" >"$RUNS_CSV"

if [[ "$MODE" == "graceful" || "$MODE" == "graceful-pods" || "$MODE" == "all" ]]; then
    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null
    for rep in $(seq 1 "$REPS"); do run_experiment "exp1_pod_delete_local" "$rep" "$RUNS_CSV"; done

    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Cluster"}}' >/dev/null
    for rep in $(seq 1 "$REPS"); do run_experiment "exp2_pod_delete_cluster" "$rep" "$RUNS_CSV"; done
    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null

    if [[ "$MODE" != "graceful-pods" ]]; then
        for rep in $(seq 1 "$REPS"); do run_experiment "exp3_destroy_agent2" "$rep" "$RUNS_CSV"; done
    fi
fi

if [[ "$MODE" == "abrupt" || "$MODE" == "all" ]]; then
    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null
    for rep in $(seq 1 "$REPS"); do run_experiment "exp1b_kill9_local" "$rep" "$RUNS_CSV"; done

    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Cluster"}}' >/dev/null
    for rep in $(seq 1 "$REPS"); do run_experiment "exp2b_kill9_cluster" "$rep" "$RUNS_CSV"; done
    kc -n caddy-waf patch svc caddy-waf -p '{"spec":{"externalTrafficPolicy":"Local"}}' >/dev/null

    for rep in $(seq 1 "$REPS"); do run_experiment "exp3b_destroy_agent2_120s" "$rep" "$RUNS_CSV"; done
fi

"$UV" run --locked python3 - "$RUNS_CSV" "$SUMMARY_CSV" <<'PYEOF'
import csv, statistics, sys
from collections import defaultdict

in_csv, out_csv = sys.argv[1], sys.argv[2]
groups = defaultdict(lambda: {"failed": [], "err_s": [], "rec_s": [], "p95": [], "p99": [], "mx": []})
order = []
with open(in_csv, newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        e = r["experiment"]
        if e not in order: order.append(e)
        groups[e]["failed"].append(int(r["failed_requests"]))
        groups[e]["err_s"].append(int(r["error_seconds"]))
        groups[e]["rec_s"].append(int(r["recovery_seconds"]))
        groups[e]["p95"].append(float(r["peak_p95_ms"]))
        groups[e]["p99"].append(float(r["peak_p99_ms"]))
        groups[e]["mx"].append(float(r["peak_max_ms"]))

with open(out_csv, "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(["experiment", "failed_med", "err_s_med", "rec_s_med", "peak_p95_med_ms", "peak_p99_med_ms", "peak_max_med_ms", "runs_failed", "runs_rec_s"])
    for exp in order:
        g = groups[exp]
        w.writerow([
            exp,
            int(statistics.median(g["failed"])),
            int(statistics.median(g["err_s"])),
            int(statistics.median(g["rec_s"])),
            round(statistics.median(g["p95"]), 2),
            round(statistics.median(g["p99"]), 2),
            round(statistics.median(g["mx"]), 2),
            "|".join(map(str, g["failed"])),
            "|".join(map(str, g["rec_s"])),
        ])
PYEOF

echo ""
echo "=== Stage 5 Chaos Medians (${MODE}) ==="
column -t -s',' "$SUMMARY_CSV"
