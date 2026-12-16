#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
K6="$ROOT_DIR/tools/bin/k6"
JQ="$ROOT_DIR/tools/bin/jq"
UV="$ROOT_DIR/tools/bin/uv"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
RAW_DIR="${RAW_DIR:-$LAB_DIR/results/$(date +%Y-%m-%d)/raw}"
BENCH_DIR="$RAW_DIR/bench"
SCENARIOS_JS="$LAB_DIR/bench/scenarios.js"
K6_CPUS="${K6_CPUS:-0-3}"
TARGET_URL="http://10.77.0.11"

mkdir -p "$BENCH_DIR"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

restore_waf() {
    echo "==> Restoring production lab caddy-waf overlay"
    "$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf" | kc apply -f - >/dev/null
    kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s >/dev/null
}
trap restore_waf EXIT

apply_custom_caddyfile() {
    local name="$1"
    local content="$2"
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    ln -s "$ROOT_DIR/vendor" "$tmp_dir/vendor"
    ln -s "$LAB_DIR/k8s/caddy-waf" "$tmp_dir/caddy-waf"
    cat >"$tmp_dir/Caddyfile" <<<"$content"
    cat >"$tmp_dir/kustomization.yaml" <<'EOF'
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - vendor/caddy-waf/deploy/kubernetes/base
  - caddy-waf/networkpolicy-egress-sos.yaml
configMapGenerator:
  - name: caddyfile
    namespace: caddy-waf
    behavior: replace
    files:
      - Caddyfile=Caddyfile
patches:
  - path: caddy-waf/deployment-patch.yaml
EOF
    echo "==> Applying diagnostic Caddyfile (${name})"
    "$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$tmp_dir" | kc apply -f - >/dev/null
    kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s
    rm -rf "$tmp_dir"
}

run_step() {
    local tag="$1"
    local rps="$2"
    local dur="60s"
    local warmup="10s"

    taskset -c "$K6_CPUS" "$K6" run --quiet \
        -e TARGET_URL="$TARGET_URL" -e RPS="$rps" -e DURATION="$warmup" -e ATTACK_RATE="0" \
        "$SCENARIOS_JS" >/dev/null

    local k6_json="${BENCH_DIR}/${tag}-k6.json"
    local pods_csv="${BENCH_DIR}/${tag}-pods.csv"
    local pods_json="${BENCH_DIR}/${tag}-pods.json"
    local done_dir done_file samp_pid k6_cpu_pct

    done_dir="$(mktemp -d)"
    done_file="${done_dir}/done"
    "$SCRIPT_DIR/sample_pods.sh" --out-csv "$pods_csv" --out-json "$pods_json" --done-file "$done_file" &
    samp_pid=$!

    k6_cpu_pct="$("$UV" run --locked python3 -c '
import os, subprocess, sys, time
t0 = time.monotonic()
p = subprocess.Popen(sys.argv[1:], stdout=subprocess.DEVNULL)
_, _, rusage = os.wait4(p.pid, 0)
dt = max(0.01, time.monotonic() - t0)
print(f"{((rusage.ru_utime + rusage.ru_stime) / (dt * 4.0)) * 100.0:.2f}")
if p.returncode != 0:
    sys.exit(p.returncode)
' taskset -c "$K6_CPUS" "$K6" run --quiet \
        -e TARGET_URL="$TARGET_URL" -e RPS="$rps" -e DURATION="$dur" -e ATTACK_RATE="0" \
        --summary-trend-stats="avg,min,med,max,p(90),p(95),p(99)" \
        --summary-export="$k6_json" \
        "$SCENARIOS_JS")"

    touch "$done_file"
    wait "$samp_pid" || true
    rm -rf "$done_dir"

    local row rps_ach p50 p95 p99 err_pct dropped waf_cpu waf_thr app_cpu app_thr cpu_ms_req
    row="$("$JQ" -r '
        .metrics |
        [
            ((.http_reqs.rate // 0) * 100 | round / 100),
            ((.http_req_duration.med // 0) * 100 | round / 100),
            ((.http_req_duration["p(95)"] // 0) * 100 | round / 100),
            ((.http_req_duration["p(99)"] // 0) * 100 | round / 100),
            (((.http_req_failed.value // 0) * 100) * 100 | round / 100),
            (.dropped_iterations.count // 0)
        ] | @tsv
    ' "$k6_json")"
    read -r rps_ach p50 p95 p99 err_pct dropped <<<"$row"
    waf_cpu="$("$JQ" -r '.["caddy-waf"].cpu_total_avg_mcpu // 0' "$pods_json")"
    waf_thr="$("$JQ" -r '.["caddy-waf"].throttle_pct // 0' "$pods_json")"
    app_cpu="$("$JQ" -r '.["sos-animales"].cpu_total_avg_mcpu // 0' "$pods_json")"
    app_thr="$("$JQ" -r '.["sos-animales"].throttle_pct // 0' "$pods_json")"
    cpu_ms_req="$("$UV" run --locked python3 -c 'import sys; c, r = float(sys.argv[1]), float(sys.argv[2]); print(f"{(c / r if r > 0 else 0):.2f}")' "$waf_cpu" "$rps_ach")"

    printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
        "$rps" "$rps_ach" "$p50" "$p95" "$p99" "$err_pct" "$dropped" "$k6_cpu_pct" \
        "$waf_cpu" "$waf_thr" "$cpu_ms_req" "$app_cpu" "$app_thr"
}

# 1. C knee ramp (10, 20, 30, 40, 50, 60 RPS)
"$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf-bench" | kc apply -f - >/dev/null
kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s >/dev/null

RAMP_CSV="${BENCH_DIR}/diag-C-ramp.csv"
echo "rps_target,rps_achieved,p50_ms,p95_ms,p99_ms,err_pct,dropped_iter,k6_cpu_pct,waf_cpu_mcpu,waf_thr_pct,waf_cpu_ms_per_req,app_cpu_mcpu,app_thr_pct,stop_reason" >"$RAMP_CSV"
p95_base=""
for rps in 10 20 30 40 50 60; do
    line="$(run_step "diag-C-${rps}" "$rps")"
    IFS=',' read -r _ rps_ach _ p95 _ err_pct dropped _ <<<"$line"
    [[ -z "$p95_base" ]] && p95_base="$p95"
    stop_reason="$("$UV" run --locked python3 -c '
import sys
rt, ra, p95, pb, err, drp = map(float, sys.argv[1:7])
r = []
if p95 > 2.0 * pb: r.append(f"p95>{2*pb:.2f}ms")
if err > 1.0: r.append("err>1%")
if ra < 0.95 * rt: r.append("rps<95%")
if drp > 0: r.append(f"dropped={int(drp)}")
print(";".join(r) if r else "ok")
' "$rps" "$rps_ach" "$p95" "$p95_base" "$err_pct" "$dropped")"
    printf '%s,%s\n' "$line" "$stop_reason" >>"$RAMP_CSV"
    echo "  [C-ramp @ ${rps}] ${line},${stop_reason}"
    [[ "$stop_reason" != "ok" ]] && break
done

# 2. Five diagnostic variants at 30 RPS
VAR_CSV="${BENCH_DIR}/diag-variants.csv"
echo "variant,rps_target,rps_achieved,p50_ms,p95_ms,p99_ms,err_pct,dropped_iter,k6_cpu_pct,waf_cpu_mcpu,waf_thr_pct,waf_cpu_ms_per_req,app_cpu_mcpu,app_thr_pct" >"$VAR_CSV"

BASE_HEAD='{
    order coraza_waf first
    admin 0.0.0.0:2019
    metrics
    log {
        output stdout
        level "info"
        format json {
            time_format "iso8601"
        }
    }
}'

SEC_HDRS='(security_headers) {
    header {
        -Server
        -X-Powered-By
        -X-AspNet-Version
        Strict-Transport-Security "max-age=31536000; includeSubDomains; preload"
        X-Content-Type-Options "nosniff"
        X-Frame-Options "DENY"
        Referrer-Policy "strict-origin-when-cross-origin"
        Permissions-Policy "camera=(), microphone=(), geolocation=(), payment=()"
        X-Permitted-Cross-Domain-Policies "none"
        Content-Security-Policy "'"default-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'; form-action 'self';"'"
    }
}'

# a) SecRuleEngine On (reuse diag-C-30 if present)
if [[ -f "${BENCH_DIR}/diag-C-30-k6.json" ]]; then
    line_a="$(grep '^30,' "$RAMP_CSV" | cut -d',' -f1-13)"
else
    line_a="$(run_step "diag-var-a" 30)"
fi
printf 'a_on_full,%s\n' "$line_a" >>"$VAR_CSV"

# b) On + SecResponseBodyAccess Off
apply_custom_caddyfile "b_on_no_resp_body" "${BASE_HEAD}
(waf) {
    coraza_waf {
        directives \`
            Include /etc/caddy/coraza.conf
            Include /etc/caddy/owasp-crs/crs-setup.conf
            Include /etc/caddy/owasp-crs/rules/*.conf
            SecRuleEngine On
            SecResponseBodyAccess Off
            SecAuditEngine RelevantOnly
            SecAuditLog /dev/stdout
            SecAuditLogFormat JSON
            SecAuditLogParts ABCDEFGHIJKZ
        \`
    }
}
${SEC_HDRS}
:80 {
    import waf
    import security_headers
    reverse_proxy sos-animales.sos-animales.svc:8000
}"
printf 'b_on_no_resp_body,%s\n' "$(run_step "diag-var-b" 30)" >>"$VAR_CSV"

# c) DetectionOnly (B)
"$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf-bench-detection" | kc apply -f - >/dev/null
kc -n caddy-waf rollout status deployment/caddy-waf --timeout=120s >/dev/null
printf 'c_detection_only,%s\n' "$(run_step "diag-var-c" 30)" >>"$VAR_CSV"

# d) Proxy only (no coraza_waf)
apply_custom_caddyfile "d_proxy_only" '{
    admin 0.0.0.0:2019
    metrics
    log {
        output stdout
        level "info"
        format json {
            time_format "iso8601"
        }
    }
}
'"${SEC_HDRS}"'
:80 {
    import security_headers
    reverse_proxy sos-animales.sos-animales.svc:8000
}'
printf 'd_proxy_only,%s\n' "$(run_step "diag-var-d" 30)" >>"$VAR_CSV"

# e) On + respond "OK" 200 (no backend, no response body)
apply_custom_caddyfile "e_on_static_ok" "${BASE_HEAD}
(waf) {
    coraza_waf {
        directives \`
            Include /etc/caddy/coraza.conf
            Include /etc/caddy/owasp-crs/crs-setup.conf
            Include /etc/caddy/owasp-crs/rules/*.conf
            SecRuleEngine On
            SecAuditEngine RelevantOnly
            SecAuditLog /dev/stdout
            SecAuditLogFormat JSON
            SecAuditLogParts ABCDEFGHIJKZ
        \`
    }
}
${SEC_HDRS}
:80 {
    import waf
    import security_headers
    respond \"OK\" 200
}"
printf 'e_on_static_ok,%s\n' "$(run_step "diag-var-e" 30)" >>"$VAR_CSV"

echo ""
echo "=== C Knee Ramp (10-60 RPS) ==="
column -t -s',' "$RAMP_CSV"
echo ""
echo "=== 5 WAF Variants @ 30 RPS (60s) ==="
column -t -s',' "$VAR_CSV"
