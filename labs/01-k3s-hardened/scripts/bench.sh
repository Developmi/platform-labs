#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
K6="$ROOT_DIR/tools/bin/k6"
JQ="$ROOT_DIR/tools/bin/jq"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
KNOWN_HOSTS="$LAB_DIR/.secrets/known_hosts"
SSH_KEY="${SSH_PRIVATE_KEY_PATH:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-automation}"

MODE="run"
RAW_DIR="${RAW_DIR:-$LAB_DIR/results/$(date +%Y-%m-%d)/raw}"
ENV_FILE="${ENV_FILE:-$LAB_DIR/results/$(date +%Y-%m-%d)/env.txt}"
BENCH_DIR="$RAW_DIR/bench"
LEVELS_FILE="$LAB_DIR/bench/levels.env"
SCENARIOS_JS="$LAB_DIR/bench/scenarios.js"

# shellcheck source=/dev/null
[[ -f "$LEVELS_FILE" ]] && source "$LEVELS_FILE"
K6_CPUS="${K6_CPUS:-0-3}"
AGENT1_IP="10.77.0.11"
NODEPORT=30080

while [[ $# -gt 0 ]]; do
    case "$1" in
    --mode)
        MODE="${2:?}"
        shift 2
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

mkdir -p "$BENCH_DIR"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

record_coredns() {
    local cdns_info
    cdns_info="$(kc -n kube-system get pod -l k8s-app=kube-dns -o json | "$JQ" -r '[.items[] | "\(.spec.nodeName)"] | "coredns_replicas=\(length)\ncoredns_nodes=\(join(","))"')"
    mkdir -p "$(dirname "$ENV_FILE")"
    if ! grep -q '^coredns_replicas=' "$ENV_FILE" 2>/dev/null; then
        printf '%s\n' "$cdns_info" >>"$ENV_FILE"
    fi
}

NODEPORT_ACTIVE=0
cleanup_bench() {
    if [[ "$NODEPORT_ACTIVE" -eq 1 ]]; then
        echo "==> Cleaning up temporary NodePort (${NODEPORT}), bench NetworkPolicy, and firewall rule on ${AGENT1_IP}"
        kc delete -f "$LAB_DIR/k8s/bench-scenario-a/" --ignore-not-found >/dev/null 2>&1 || true
        ssh -i "$SSH_KEY" -o UserKnownHostsFile="$KNOWN_HOSTS" -o BatchMode=yes "${SSH_USER}@${AGENT1_IP}" \
            "for h in \$(sudo nft -a list chain inet filter input | awk '/tcp dport ${NODEPORT} accept/ {print \$NF}'); do sudo nft delete rule inet filter input handle \$h; done" >/dev/null 2>&1 || true
        NODEPORT_ACTIVE=0
    fi
}
trap cleanup_bench EXIT

open_nodeport_a() {
    echo "==> Creating temporary NodePort ${NODEPORT} (externalTrafficPolicy: Cluster) and opening for 10.77.0.1 on ${AGENT1_IP}"
    kc apply -f "$LAB_DIR/k8s/bench-scenario-a/"
    ssh -i "$SSH_KEY" -o UserKnownHostsFile="$KNOWN_HOSTS" -o BatchMode=yes "${SSH_USER}@${AGENT1_IP}" \
        "if ! sudo nft list chain inet filter input | grep -q 'tcp dport ${NODEPORT} accept'; then sudo nft insert rule inet filter input ip saddr 10.77.0.1 tcp dport ${NODEPORT} accept; fi"
    NODEPORT_ACTIVE=1
    # Verify NodePort responds before starting load
    for _ in $(seq 1 15); do
        if [[ "$(curl -sS -o /dev/null -w '%{http_code}' "http://${AGENT1_IP}:${NODEPORT}/health/live" || true)" == "200" ]]; then
            return 0
        fi
        sleep 1
    done
    echo "ERROR: NodePort http://${AGENT1_IP}:${NODEPORT}/health/live did not respond 200" >&2
    exit 1
}

close_nodeport_a() {
    cleanup_bench
}

apply_waf_overlay() {
    local overlay="$1"
    echo "==> Switching caddy-waf to overlay: ${overlay}"
    "$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/${overlay}" | kc apply -f -
    kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s
}

run_k6_measured() {
    local tag="$1"
    local target_url="$2"
    local rps="$3"
    local attack_rate="$4"
    local warmup="${BENCH_WARMUP:-1m}"
    local duration="${BENCH_DURATION:-5m}"

    echo "==> [${tag}] Warmup (${warmup}, rps=${rps}, attack_rate=${attack_rate}) -> ${target_url}"
    taskset -c "$K6_CPUS" "$K6" run --quiet \
        -e TARGET_URL="$target_url" -e RPS="$rps" -e DURATION="$warmup" -e ATTACK_RATE="$attack_rate" \
        "$SCENARIOS_JS" >/dev/null

    local summary_json="${BENCH_DIR}/${tag}-k6.json"
    local raw_csv="${BENCH_DIR}/${tag}-k6.csv"
    local pods_csv="${BENCH_DIR}/${tag}-pods.csv"
    local pods_json="${BENCH_DIR}/${tag}-pods.json"

    local done_dir done_file samp_pid
    done_dir="$(mktemp -d)"
    done_file="${done_dir}/done"

    "$SCRIPT_DIR/sample_pods.sh" --out-csv "$pods_csv" --out-json "$pods_json" --done-file "$done_file" &
    samp_pid=$!

    echo "==> [${tag}] Measured run (${duration}, rps=${rps}) -> ${summary_json}"
    taskset -c "$K6_CPUS" "$K6" run \
        -e TARGET_URL="$target_url" -e RPS="$rps" -e DURATION="$duration" -e ATTACK_RATE="$attack_rate" \
        --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
        --summary-export="$summary_json" \
        --out "csv=${raw_csv}" \
        "$SCENARIOS_JS"

    touch "$done_file"
    wait "$samp_pid" || true
    rm -rf "$done_dir"
}

record_coredns

run_calibrate_scenario() {
    local scen="$1"
    local target_url="$2"
    local steps="100 200 300 400 600 800 1000 1200 1500"
    local step_dur="60s"
    local warmup_dur="10s"
    local out_csv="${BENCH_DIR}/calibrate-${scen}.csv"
    local p95_100=""

    echo "==> Running extended calibration on Scenario ${scen} (${target_url}, CPUs=${K6_CPUS}, step=${step_dur}, warmup=${warmup_dur})"
    echo "rps_target,rps_achieved,p50_ms,p95_ms,p99_ms,err_pct,dropped_iter,k6_cpu_4cores_pct,app_cpu_mcpu,app_thr_pct,waf_cpu_mcpu,waf_thr_pct,stop_reason" >"$out_csv"

    for rps in $steps; do
        taskset -c "$K6_CPUS" "$K6" run --quiet \
            -e TARGET_URL="$target_url" -e RPS="$rps" -e DURATION="$warmup_dur" -e ATTACK_RATE="0" \
            "$SCENARIOS_JS" >/dev/null

        local cal_json="${BENCH_DIR}/calibrate-${scen}-rps-${rps}.json"
        local pods_csv="${BENCH_DIR}/calibrate-${scen}-rps-${rps}-pods.csv"
        local pods_json="${BENCH_DIR}/calibrate-${scen}-rps-${rps}-pods.json"
        local done_dir done_file samp_pid k6_cpu_pct

        done_dir="$(mktemp -d)"
        done_file="${done_dir}/done"
        "$SCRIPT_DIR/sample_pods.sh" --out-csv "$pods_csv" --out-json "$pods_json" --done-file "$done_file" &
        samp_pid=$!

        k6_cpu_pct="$("$ROOT_DIR/tools/bin/uv" run --locked python3 -c '
import os, subprocess, sys, time
t0 = time.monotonic()
p = subprocess.Popen(sys.argv[1:], stdout=subprocess.DEVNULL)
_, _, rusage = os.wait4(p.pid, 0)
dt = max(0.01, time.monotonic() - t0)
cpu_s = rusage.ru_utime + rusage.ru_stime
pct_4 = (cpu_s / (dt * 4.0)) * 100.0
print(f"{pct_4:.2f}")
if p.returncode != 0:
    sys.exit(p.returncode)
' taskset -c "$K6_CPUS" "$K6" run --quiet \
            -e TARGET_URL="$target_url" -e RPS="$rps" -e DURATION="$step_dur" -e ATTACK_RATE="0" \
            --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
            --summary-export="$cal_json" \
            "$SCENARIOS_JS")"

        touch "$done_file"
        wait "$samp_pid" || true
        rm -rf "$done_dir"

        local metrics_row rps_ach p50 p95 p99 err_pct dropped app_cpu app_thr waf_cpu waf_thr
        metrics_row="$("$JQ" -r '
            .metrics |
            [
                ((.http_reqs.rate // 0) * 100 | round / 100),
                ((.http_req_duration.med // 0) * 100 | round / 100),
                ((.http_req_duration["p(95)"] // 0) * 100 | round / 100),
                ((.http_req_duration["p(99)"] // 0) * 100 | round / 100),
                (((.http_req_failed.value // 0) * 100) * 100 | round / 100),
                (.dropped_iterations.count // 0)
            ] | @tsv
        ' "$cal_json")"
        read -r rps_ach p50 p95 p99 err_pct dropped <<<"$metrics_row"

        app_cpu="$("$JQ" -r '.["sos-animales"].cpu_total_avg_mcpu // 0' "$pods_json")"
        app_thr="$("$JQ" -r '.["sos-animales"].throttle_pct // 0' "$pods_json")"
        if [[ "$scen" == "C" ]]; then
            waf_cpu="$("$JQ" -r '.["caddy-waf"].cpu_total_avg_mcpu // 0' "$pods_json")"
            waf_thr="$("$JQ" -r '.["caddy-waf"].throttle_pct // 0' "$pods_json")"
        else
            waf_cpu="-"
            waf_thr="-"
        fi

        [[ -z "$p95_100" ]] && p95_100="$p95"

        local stop_reason
        stop_reason="$("$ROOT_DIR/tools/bin/uv" run --locked python3 -c '
import sys
rps_t, rps_a, p95, p95_base, err, drop = map(float, sys.argv[1:7])
reasons = []
if p95 > 2.0 * p95_base:
    reasons.append(f"p95>{2*p95_base:.2f}ms")
if err > 1.0:
    reasons.append("err>1%")
if rps_a < 0.95 * rps_t:
    reasons.append("rps<95%")
if drop > 0:
    reasons.append(f"dropped={int(drop)}")
print(";".join(reasons) if reasons else "ok")
' "$rps" "$rps_ach" "$p95" "$p95_100" "$err_pct" "$dropped")"

        printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$rps" "$rps_ach" "$p50" "$p95" "$p99" "$err_pct" "$dropped" "$k6_cpu_pct" \
            "$app_cpu" "$app_thr" "$waf_cpu" "$waf_thr" "$stop_reason" >>"$out_csv"

        echo "  [Calibrate ${scen} @ ${rps} RPS] achieved=${rps_ach} p50=${p50}ms p95=${p95}ms p99=${p99}ms err=${err_pct}% dropped=${dropped} k6_cpu=${k6_cpu_pct}% app=${app_cpu}m(${app_thr}%thr) waf=${waf_cpu}m(${waf_thr}%thr) -> ${stop_reason}"

        if [[ "$stop_reason" != "ok" ]]; then
            echo "==> Stopping Scenario ${scen} calibration at ${rps} RPS (${stop_reason})"
            break
        fi
    done
}

if [[ "$MODE" == "calibrate" ]]; then
    open_nodeport_a
    run_calibrate_scenario "A" "http://${AGENT1_IP}:${NODEPORT}"
    close_nodeport_a

    apply_waf_overlay "caddy-waf-bench"
    run_calibrate_scenario "C" "http://${AGENT1_IP}"
    apply_waf_overlay "caddy-waf"

    echo ""
    echo "=== Calibration Table: Scenario A (Direct NodePort Cluster) ==="
    column -t -s',' "${BENCH_DIR}/calibrate-A.csv"
    echo ""
    echo "=== Calibration Table: Scenario C (caddy-waf SecRuleEngine On, no rate limit) ==="
    column -t -s',' "${BENCH_DIR}/calibrate-C.csv"
    echo ""
    echo "Set LEVEL_LOW_RPS, LEVEL_MED_RPS, LEVEL_HIGH_RPS in labs/01-k3s-hardened/bench/levels.env before running 'make bench'."
    exit 0
fi

if [[ -z "${LEVEL_LOW_RPS:-}" || -z "${LEVEL_MED_RPS:-}" || -z "${LEVEL_HIGH_RPS:-}" ]]; then
    echo "ERROR: LEVEL_LOW_RPS, LEVEL_MED_RPS, LEVEL_HIGH_RPS must be set in bench/levels.env. Run 'make bench-calibrate' first." >&2
    exit 1
fi

REPS="${BENCH_REPS:-3}"
EXTRA_RPS="${EXTRA_HIGH_RPS:-200}"

# Scenario A: direct to app (NodePort Cluster) across low/med/high + 200 RPS extra
open_nodeport_a
for level in low med high extra; do
    case "$level" in
    low) rps="$LEVEL_LOW_RPS" ;;
    med) rps="$LEVEL_MED_RPS" ;;
    high) rps="$LEVEL_HIGH_RPS" ;;
    extra) rps="$EXTRA_RPS" ;;
    esac
    for rep in $(seq 1 "$REPS"); do
        run_k6_measured "A-${level}-r${rep}" "http://${AGENT1_IP}:${NODEPORT}" "$rps" "0"
    done
done
close_nodeport_a

# Scenario B: caddy-waf SecRuleEngine DetectionOnly (no rate limit)
apply_waf_overlay "caddy-waf-bench-detection"
for level in low med high; do
    case "$level" in
    low) rps="$LEVEL_LOW_RPS" ;;
    med) rps="$LEVEL_MED_RPS" ;;
    high) rps="$LEVEL_HIGH_RPS" ;;
    esac
    for rep in $(seq 1 "$REPS"); do
        run_k6_measured "B-${level}-r${rep}" "http://${AGENT1_IP}" "$rps" "0"
    done
done

# Scenario C & C-attack: caddy-waf SecRuleEngine On (no rate limit)
apply_waf_overlay "caddy-waf-bench"
for level in low med high; do
    case "$level" in
    low) rps="$LEVEL_LOW_RPS" ;;
    med) rps="$LEVEL_MED_RPS" ;;
    high) rps="$LEVEL_HIGH_RPS" ;;
    esac
    for rep in $(seq 1 "$REPS"); do
        run_k6_measured "C-${level}-r${rep}" "http://${AGENT1_IP}" "$rps" "0"
        run_k6_measured "C-attack-${level}-r${rep}" "http://${AGENT1_IP}" "$rps" "0.05"
    done
done

# Scenario C': caddy-waf SecRuleEngine On + SecResponseBodyAccess Off (no rate limit) across low/med/high + 200 RPS extra
apply_waf_overlay "caddy-waf-bench-noresp"
for level in low med high extra; do
    case "$level" in
    low) rps="$LEVEL_LOW_RPS" ;;
    med) rps="$LEVEL_MED_RPS" ;;
    high) rps="$LEVEL_HIGH_RPS" ;;
    extra) rps="$EXTRA_RPS" ;;
    esac
    for rep in $(seq 1 "$REPS"); do
        run_k6_measured "C-prime-${level}-r${rep}" "http://${AGENT1_IP}" "$rps" "0"
    done
done

# Restore production lab caddy-waf overlay (with rate limiting)
apply_waf_overlay "caddy-waf"

# Compute medians across repetitions into raw/bench/bench-summary.csv
"$ROOT_DIR/tools/bin/uv" run --locked python3 - "$BENCH_DIR" "$REPS" "$LEVEL_LOW_RPS" "$LEVEL_MED_RPS" "$LEVEL_HIGH_RPS" "$EXTRA_RPS" <<'PYEOF'
import csv, json, os, statistics, sys

bench_dir, reps, low, med, high, extra = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
level_rps = {"low": low, "med": med, "high": high, "extra": extra}

runs = [
    ("A", ["low", "med", "high", "extra"]),
    ("B", ["low", "med", "high"]),
    ("C", ["low", "med", "high"]),
    ("C-prime", ["low", "med", "high", "extra"]),
    ("C-attack", ["low", "med", "high"]),
]

out_csv = os.path.join(bench_dir, "bench-summary.csv")
cols = ["scenario", "level", "rps_target", "rps_achieved", "p50_ms", "p95_ms", "p99_ms", "err_pct", "waf_cpu_ms_per_req", "waf_thr_pct", "app_cpu_mcpu", "app_thr_pct", "attack_blocked_pct", "benign_403"]

with open(out_csv, "w", newline="", encoding="utf-8") as f:
    w = csv.writer(f)
    w.writerow(cols)
    for scen, levels in runs:
        for lvl in levels:
            vals = {k: [] for k in cols[3:]}
            for r in range(1, reps + 1):
                tag = f"{scen}-{lvl}-r{r}"
                k6_path = os.path.join(bench_dir, f"{tag}-k6.json")
                pods_path = os.path.join(bench_dir, f"{tag}-pods.json")
                with open(k6_path, encoding="utf-8") as kf:
                    km = json.load(kf)["metrics"]
                with open(pods_path, encoding="utf-8") as pf:
                    pm = json.load(pf)

                rps_a = km["http_reqs"]["rate"]
                p50 = km["http_req_duration"]["med"]
                p95 = km["http_req_duration"]["p(95)"]
                p99 = km["http_req_duration"].get("p(99)", 0.0)
                err = (km.get("benign_error_rate", km["http_req_failed"])["value"]) * 100.0
                app_cpu = pm["sos-animales"]["cpu_total_avg_mcpu"] or 0.0
                app_thr = pm["sos-animales"]["throttle_pct"] or 0.0

                if scen == "A":
                    waf_ms_req = 0.0
                    waf_thr = 0.0
                else:
                    waf_cpu = pm["caddy-waf"]["cpu_total_avg_mcpu"] or 0.0
                    waf_thr = pm["caddy-waf"]["throttle_pct"] or 0.0
                    waf_ms_req = waf_cpu / rps_a if rps_a > 0 else 0.0

                att_tot = km.get("attack_requests_total", {}).get("count", 0)
                att_blk = km.get("attack_requests_blocked_403", {}).get("count", 0)
                att_pct = (att_blk / att_tot * 100.0) if att_tot > 0 else 0.0
                b403 = km.get("benign_requests_403", {}).get("count", 0)

                vals["rps_achieved"].append(rps_a)
                vals["p50_ms"].append(p50)
                vals["p95_ms"].append(p95)
                vals["p99_ms"].append(p99)
                vals["err_pct"].append(err)
                vals["waf_cpu_ms_per_req"].append(waf_ms_req)
                vals["waf_thr_pct"].append(waf_thr)
                vals["app_cpu_mcpu"].append(app_cpu)
                vals["app_thr_pct"].append(app_thr)
                vals["attack_blocked_pct"].append(att_pct)
                vals["benign_403"].append(b403)

            row = [scen, lvl, level_rps[lvl]]
            for k in cols[3:]:
                m = statistics.median(vals[k])
                row.append(int(m) if k == "benign_403" else round(m, 2))
            w.writerow(row)

print("=== Stage 4 Benchmark Medians ===")
PYEOF
column -t -s',' "${BENCH_DIR}/bench-summary.csv"
echo "==> Stage 4 benchmark suite complete. Raw files in ${BENCH_DIR}"
