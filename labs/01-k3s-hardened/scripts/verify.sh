#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
JQ="$ROOT_DIR/tools/bin/jq"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
RAW_DIR="${RAW_DIR:-$LAB_DIR/results/$(date +%Y-%m-%d)/raw}"
mkdir -p "$RAW_DIR"
VERIFY_T0="$(date +%s)"
VERIFY_S_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

WAF_HOST="${WAF_HOST:-10.77.0.11}"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

echo "==> [Verify] 1. GET / through caddy-waf (http://${WAF_HOST}/) -> 200 + security headers"
HEADERS_FILE="$(mktemp)"
trap 'rm -f "$HEADERS_FILE"' EXIT
CODE_HOME="$(curl -sS -o /dev/null -D "$HEADERS_FILE" -w '%{http_code}' "http://${WAF_HOST}/")"
cp "$HEADERS_FILE" "$RAW_DIR/caddy-waf-headers.txt"
echo "GET / -> HTTP ${CODE_HOME} (saved headers to $RAW_DIR/caddy-waf-headers.txt)"
cat "$RAW_DIR/caddy-waf-headers.txt"
[[ "$CODE_HOME" == "200" ]] || { echo "FAIL: expected 200 on GET /" >&2; exit 1; }
for hdr in "x-content-type-options" "x-frame-options" "referrer-policy" "content-security-policy"; do
    if ! grep -qi "^${hdr}:" "$HEADERS_FILE"; then
        echo "FAIL: missing security header ${hdr}" >&2
        exit 1
    fi
done
echo "Security headers OK."

echo "==> [Verify] 2. SQLi & XSS through caddy-waf -> 403"
SQLI_PATH="/?id=1%20UNION%20SELECT%201,2,3--"
XSS_PATH="/?q=%3Cscript%3Ealert(1)%3C/script%3E"
CODE_SQLI="$(curl -sS -o /dev/null -w '%{http_code}' "http://${WAF_HOST}${SQLI_PATH}")"
CODE_XSS="$(curl -sS -o /dev/null -w '%{http_code}' "http://${WAF_HOST}${XSS_PATH}")"
echo "WAF SQLi -> HTTP ${CODE_SQLI}, WAF XSS -> HTTP ${CODE_XSS}"
[[ "$CODE_SQLI" == "403" && "$CODE_XSS" == "403" ]] || { echo "FAIL: expected 403 from WAF for SQLi/XSS" >&2; exit 1; }

echo "==> [Verify] 3. Direct SQLi & XSS to sos-animales (bypassing WAF) -> NOT 403"
DIRECT_OUT="$(kc -n sos-animales exec deploy/sos-animales -- python -c "
import urllib.request
for path in ['${SQLI_PATH}', '${XSS_PATH}']:
    r = urllib.request.urlopen('http://127.0.0.1:8000' + path)
    print(path, r.status)
")"
echo "$DIRECT_OUT"
if grep -q ' 403$' <<<"$DIRECT_OUT"; then
    echo "FAIL: direct backend returned 403 (expected non-403 without WAF)" >&2
    exit 1
fi

echo "==> [Verify] 4. Client IP in caddy-waf JSON logs == 10.77.0.1"
sleep 2
LOG_LINE="$(kc -n caddy-waf logs -l app.kubernetes.io/name=caddy-waf --tail=100 | grep -E '"client_ip":"10\.77\.0\.1"|"remote_ip":"10\.77\.0\.1"' | tail -n 1 || true)"
if [[ -z "$LOG_LINE" ]]; then
    echo "FAIL: could not find client_ip/remote_ip 10.77.0.1 in caddy-waf logs" >&2
    exit 1
fi
printf '%s\n' "$LOG_LINE" >"$RAW_DIR/caddy-waf-client-ip.log"
echo "Saved client IP log line to $RAW_DIR/caddy-waf-client-ip.log"

echo "==> [Verify] 5. Rate limit: wait 61s for fresh window, then 150 requests -> 100x200 + 50x429"
sleep 61
RL_CODES="$(seq 1 150 | xargs -P 1 -I{} curl -sS -o /dev/null -w '%{http_code}\n' "http://${WAF_HOST}/health/live")"
COUNT_200="$(grep -c '^200$' <<<"$RL_CODES" || true)"
COUNT_429="$(grep -c '^429$' <<<"$RL_CODES" || true)"
echo "Rate limit burst (150 reqs): 200=${COUNT_200}, 429=${COUNT_429}"
if [[ "$COUNT_429" -lt 40 ]]; then
    echo "FAIL: expected >=40 HTTP 429 responses after 100 req/min limit" >&2
    exit 1
fi

echo "==> [Verify] 6. PSA labels, NetworkPolicy default-deny, and non-privileged pods -> raw/k8s-security-verify.txt"
{
    echo "=== Namespace PSA Labels ==="
    kc get ns caddy-waf sos-animales -o json | "$JQ" -r '.items[] | "\(.metadata.name)\t\(.metadata.labels | with_entries(select(.key | startswith("pod-security.kubernetes.io/"))))"'
    echo "=== NetworkPolicies ==="
    kc -n caddy-waf get networkpolicy -o wide
    kc -n sos-animales get networkpolicy -o wide
    echo "=== Privileged or hostNetwork pods outside kube-system ==="
    NON_KS_BAD="$(kc get pods -A -o json | "$JQ" -r '.items[] | select(.metadata.namespace != "kube-system") | select((.spec.hostNetwork == true) or ([.spec.containers[]? | select(.securityContext.privileged == true)] | length > 0)) | "\(.metadata.namespace)/\(.metadata.name)"')"
    if [[ -n "$NON_KS_BAD" ]]; then
        echo "FOUND_VIOLATIONS: $NON_KS_BAD"
        exit 1
    else
        echo "NONE"
    fi
} | tee "$RAW_DIR/k8s-security-verify.txt"

echo "==> [Verify] 7. Node requests <= 80% allocatable (collect.sh)"
"$SCRIPT_DIR/collect.sh" --check-requests

VERIFY_T1="$(date +%s)"
VERIFY_E_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
if [[ -f "$RAW_DIR/up-timings.csv" ]]; then
    printf 'verify,%s,%s,%s\n' "$VERIFY_S_UTC" "$VERIFY_E_UTC" "$((VERIFY_T1 - VERIFY_T0))" >>"$RAW_DIR/up-timings.csv"
fi

echo "==> All Stage 3 functional & security verifications PASSED."
