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

RESULTS_DIR="${1:-$LAB_DIR/results/2026-12-16}"
if [[ "$RESULTS_DIR" == "--results-dir" ]]; then
    RESULTS_DIR="${2:?missing --results-dir value}"
fi
RAW_15="$LAB_DIR/results/2026-12-15/raw"
RAW_16="$RESULTS_DIR/raw"
mkdir -p "$RAW_16"

HOST_ENV_TXT="$RAW_16/host-env.txt"
{
    echo "date_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "cpu_model=$(LC_ALL=C lscpu | awk -F: '/Model name/{gsub(/^[ \t]+/,"",$2); print $2; exit}')"
    echo "cpu_threads=$(nproc)"
    echo "ram_total_mib=$(awk '/MemTotal:/{printf "%d", $2/1024}' /proc/meminfo)"
    echo "kernel=$(uname -r)"
    echo "qemu_version=$(qemu-system-x86_64 --version | head -n1)"
    echo "libvirt_version=$(virsh --version)"
    echo "cpu_governor=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo unknown)"
    echo "tofu_version=$("$ROOT_DIR"/tools/bin/tofu version | head -n1)"
    echo "kubectl_version=$($KUBECTL version --client -o json | $JQ -r '.clientVersion.gitVersion')"
    echo "k6_version=$("$ROOT_DIR"/tools/bin/k6 version)"
    echo "uv_version=$("$ROOT_DIR"/tools/bin/uv --version)"
    echo "sos_animales_image_id=sha256:b04dc1e89f903aec79bedaeb40b5d157fe1e127a6369cde198639c3802d2e260"
    echo "debian_base_image_cache=cold"
    echo "sos_animales_docker_cache=warm"
    echo "coredns_replicas=1"
    echo "coredns_nodes=lab1-agent-1"
    echo "--- swapon --show ---"
    swapon --show
} > "$HOST_ENV_TXT"

cp "$HOST_ENV_TXT" "$RESULTS_DIR/env.txt"

"$ROOT_DIR/tools/bin/uv" run --locked python3 - "$ROOT_DIR/tools/versions.mk" "$RAW_15" "$RAW_16" "$RESULTS_DIR/summary.json" <<'PYEOF'
import csv, json, re, sys
from pathlib import Path

versions_mk = Path(sys.argv[1]).read_text(encoding="utf-8")
raw15 = Path(sys.argv[2])
raw16 = Path(sys.argv[3])
out_json = Path(sys.argv[4])

def mk_var(name):
    m = re.search(rf"^{name}\s*:=\s*(.+)$", versions_mk, re.M)
    return m.group(1).strip() if m else None

host_env = {}
for line in (raw16 / "host-env.txt").read_text(encoding="utf-8").splitlines():
    if "=" in line and not line.startswith("---"):
        k, v = line.split("=", 1)
        host_env[k.strip()] = v.strip()

# Idle node RAM from raw/node-idle-mem.txt
idle_nodes = {}
cur_node = None
for line in (raw16 / "node-idle-mem.txt").read_text(encoding="utf-8").splitlines():
    m = re.match(r"^---\s+(lab1-\S+)\s+\(", line)
    if m:
        cur_node = m.group(1)
    elif cur_node and line.startswith("Mem:"):
        parts = line.split()
        idle_nodes[cur_node] = {
            "total_mib": int(parts[1]),
            "used_mib": int(parts[2]),
            "available_mib": int(parts[6]),
        }
        cur_node = None

# kube-bench before & after
kube_bench = {}
for phase in ("before", "after"):
    kube_bench[phase] = {}
    for node in ("lab1-server", "lab1-agent-1", "lab1-agent-2"):
        p = raw15 / f"kube-bench-{phase}-{node}.json"
        if p.exists():
            d = json.loads(p.read_text(encoding="utf-8"))
            kube_bench[phase][node] = d.get("Totals")

# Bench summary
bench_rows = []
with open(raw15 / "bench/bench-summary.csv", newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        bench_rows.append({
            k: (int(v) if k in ("rps_target", "benign_403") else (float(v) if k not in ("scenario", "level") else v))
            for k, v in r.items()
        })

diag_variants = []
with open(raw15 / "bench/diag-variants.csv", newline="", encoding="utf-8") as f:
    for r in csv.DictReader(f):
        diag_variants.append({
            k: (int(v) if k in ("rps_target", "dropped_iter") else (float(v) if k != "variant" else v))
            for k, v in r.items()
        })

# Chaos summaries
def load_chaos(path):
    items = []
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            items.append({
                "experiment": r["experiment"],
                "failed_med": int(r["failed_med"]),
                "err_s_med": int(r["err_s_med"]),
                "rec_s_med": int(r["rec_s_med"]),
                "peak_p95_med_ms": float(r["peak_p95_med_ms"]),
                "peak_p99_med_ms": float(r["peak_p99_med_ms"]),
                "peak_max_med_ms": float(r["peak_max_med_ms"]),
                "runs_failed": [int(x) for x in r["runs_failed"].split("|")],
                "runs_rec_s": [int(x) for x in r["runs_rec_s"].split("|")],
            })
    return items

# Watchdog host_mem_min_mib across Stage 1-4 (2026-12-15) and Stage 5 (2026-12-16)
mem_mins = {}
for label, csv_p in (("2026-12-15", raw15 / "host-mem.csv"), ("2026-12-16", raw16 / "host-mem.csv")):
    if csv_p.exists():
        with open(csv_p, newline="", encoding="utf-8") as f:
            vals = [int(r["mem_available_mib"]) for r in csv.DictReader(f) if r.get("mem_available_mib")]
            if vals:
                mem_mins[label] = min(vals)

caddy_waf_img = None
dep_yaml = Path(sys.argv[1]).parent.parent / "vendor/caddy-waf/deploy/kubernetes/base/deployment.yaml"
if dep_yaml.exists():
    m = re.search(r"image:\s*(\S+)", dep_yaml.read_text(encoding="utf-8"))
    if m:
        caddy_waf_img = m.group(1)

make_up_phases = []
up_timings_p = raw16 / "up-timings.csv"
if up_timings_p.exists():
    with open(up_timings_p, newline="", encoding="utf-8") as f:
        for r in csv.DictReader(f):
            make_up_phases.append({
                "phase": r["phase"],
                "start_utc": r["start_utc"],
                "end_utc": r["end_utc"],
                "duration_s": int(r["duration_s"]),
            })

make_up_minutes = None
up_total_p = raw16 / "up-total.txt"
if up_total_p.exists():
    m = re.search(r"TOTAL_ELAPSED_S=(\d+)", up_total_p.read_text(encoding="utf-8"))
    if m:
        make_up_minutes = round(int(m.group(1)) / 60.0, 2)

summary = {
    "lab": "01-k3s-hardened",
    "status": "ok",
    "make_up_date": "2026-12-16" if make_up_minutes is not None else None,
    "make_up_minutes": make_up_minutes,
    "make_up_phases": make_up_phases,
    "host_mem_min_mib": min(mem_mins.values()) if mem_mins else None,
    "host_mem_min_by_date_mib": mem_mins,
    "versions": {
        "k3s": mk_var("K3S_VERSION"),
        "hardened_ref": mk_var("HARDENED_REF"),
        "hardened_commit": mk_var("HARDENED_COMMIT"),
        "kube_bench": mk_var("KUBE_BENCH_VERSION"),
        "caddy_waf_ref": mk_var("CADDY_WAF_REF"),
        "caddy_waf_image": caddy_waf_img,
        "sos_animales_ref": mk_var("SOS_ANIMALES_REF"),
        "sos_animales_image_id": host_env.get("sos_animales_image_id"),
        "postgres_image": mk_var("POSTGRES_IMAGE"),
        "valkey_image": mk_var("VALKEY_IMAGE"),
        "tofu": mk_var("TOFU_VERSION"),
        "libvirt_provider": mk_var("LIBVIRT_PROVIDER_VERSION"),
        "k6": mk_var("K6_VERSION"),
        "kubectl": mk_var("KUBECTL_VERSION"),
        "qemu": host_env.get("qemu_version"),
        "libvirt": host_env.get("libvirt_version"),
        "host_kernel": host_env.get("kernel"),
    },
    "idle_nodes_mem": idle_nodes,
    "kube_bench": kube_bench,
    "benchmark": {
        "levels_rps": {"low": 10, "med": 20, "high": 30, "extra": 200},
        "matrix_medians": bench_rows,
        "diagnostic_variants_30rps": diag_variants,
    },
    "chaos": {
        "rps": 20,
        "duration_s": 300,
        "graceful": load_chaos(raw16 / "chaos/chaos-summary-graceful.csv"),
        "abrupt": load_chaos(raw16 / "chaos/chaos-summary-abrupt.csv"),
    },
}

out_json.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
print(f"Wrote {out_json} (status={summary['status']}, host_mem_min_mib={summary['host_mem_min_mib']})")
PYEOF
