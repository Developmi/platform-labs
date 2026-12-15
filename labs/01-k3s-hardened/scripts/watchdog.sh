#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

RAW_DIR=""
SUMMARY_FILE=""
TARGET_PGID=""
DONE_FILE=""
WATCHDOG_MIN_MIB="${WATCHDOG_MIN_MIB:-1024}"
if [[ -z "${SWAP_GROWTH_LIMIT_MIB:-}" ]]; then
    if grep -q '^/dev/zram' /proc/swaps 2>/dev/null; then
        # CachyOS zram (swappiness=100) compresses cold pages even with >5 GiB MemAvailable
        # (observed +540 MiB zram growth at MemAvailable=5207 MiB in host-mem.csv).
        SWAP_GROWTH_LIMIT_MIB=2048
    else
        SWAP_GROWTH_LIMIT_MIB=512
    fi
fi
INTERVAL_SEC="${WATCHDOG_INTERVAL_SEC:-5}"
ABORTED=0

while [[ $# -gt 0 ]]; do
    case "$1" in
    --raw-dir)
        RAW_DIR="${2:?--raw-dir requires a path}"
        shift 2
        ;;
    --summary)
        SUMMARY_FILE="${2:?--summary requires a path}"
        shift 2
        ;;
    --pgid)
        TARGET_PGID="${2:?--pgid requires a PGID}"
        shift 2
        ;;
    --done-file)
        DONE_FILE="${2:?--done-file requires a path}"
        shift 2
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

if [[ -z "$RAW_DIR" || -z "$TARGET_PGID" || -z "$DONE_FILE" ]]; then
    echo "ERROR: --raw-dir, --pgid, and --done-file are required" >&2
    exit 2
fi

mkdir -p "$RAW_DIR"
CSV_FILE="$RAW_DIR/host-mem.csv"
if [[ ! -f "$CSV_FILE" ]]; then
    echo "timestamp,mem_available_mib,swap_used_mib,lab1_server_rss_mib,lab1_agent_1_rss_mib,lab1_agent_2_rss_mib,total_qemu_rss_mib" >"$CSV_FILE"
fi

abort_run() {
    local reason="$1"
    [[ "$ABORTED" -eq 1 ]] && return 0
    ABORTED=1
    echo "[WATCHDOG] ABORTING: ${reason}" >&2
    if [[ -n "$TARGET_PGID" ]]; then
        kill -TERM -- "-${TARGET_PGID}" 2>/dev/null || true
    fi

    if [[ -n "$SUMMARY_FILE" ]]; then
        mkdir -p "$(dirname "$SUMMARY_FILE")"
        if [[ -f "$SUMMARY_FILE" ]] && command -v jq >/dev/null 2>&1; then
            local tmp
            tmp="$(mktemp)"
            jq --arg r "$reason" '.status = "aborted" | .abort_reason = $r' "$SUMMARY_FILE" >"$tmp" && mv "$tmp" "$SUMMARY_FILE"
        else
            printf '{"status":"aborted","abort_reason":"%s"}\n' "$reason" >"$SUMMARY_FILE"
        fi
    fi
}

on_err_or_exit() {
    local rc=$?
    if [[ ! -f "$DONE_FILE" && "$ABORTED" -eq 0 ]]; then
        abort_run "watchdog exited unexpectedly (rc=${rc}) while watched process group ${TARGET_PGID} was still active"
        exit 1
    fi
    exit "$rc"
}

trap on_err_or_exit ERR EXIT

read_mem_kib() {
    awk '/^MemAvailable:/ {avail=$2} /^SwapTotal:/ {st=$2} /^SwapFree:/ {sf=$2} END {printf "%d %d\n", avail, (st - sf)}' /proc/meminfo
}

qemu_rss_mib() {
    local vm="$1"
    local pid rss_kib
    pid="$(pgrep -f "qemu-system.*-name.*guest=${vm}(,| |$)" | head -n 1 || true)"
    if [[ -n "$pid" && -r "/proc/${pid}/status" ]]; then
        rss_kib="$(awk '/^VmRSS:/ {print $2}' "/proc/${pid}/status" 2>/dev/null || echo 0)"
        echo $(( ${rss_kib:-0} / 1024 ))
    else
        echo 0
    fi
}

read -r _ INIT_SWAP_KIB <<<"$(read_mem_kib)"
INIT_SWAP_MIB=$((INIT_SWAP_KIB / 1024))

while true; do
    if [[ -f "$DONE_FILE" ]]; then
        exit 0
    fi

    ts="$(date -Iseconds)"
    read -r avail_kib swap_used_kib <<<"$(read_mem_kib)"
    avail_mib=$((avail_kib / 1024))
    swap_mib=$((swap_used_kib / 1024))
    swap_delta=$((swap_mib - INIT_SWAP_MIB))

    rss_srv="$(qemu_rss_mib lab1-server)"
    rss_a1="$(qemu_rss_mib lab1-agent-1)"
    rss_a2="$(qemu_rss_mib lab1-agent-2)"
    rss_total=$((rss_srv + rss_a1 + rss_a2))

    printf '%s,%d,%d,%d,%d,%d,%d\n' "$ts" "$avail_mib" "$swap_mib" "$rss_srv" "$rss_a1" "$rss_a2" "$rss_total" >>"$CSV_FILE"

    if [[ "$avail_mib" -lt "$WATCHDOG_MIN_MIB" ]]; then
        abort_run "MemAvailable=${avail_mib} MiB < WATCHDOG_MIN_MIB=${WATCHDOG_MIN_MIB} MiB (VMs preserved for inspection)"
        exit 1
    fi
    if [[ "$swap_delta" -gt "$SWAP_GROWTH_LIMIT_MIB" ]]; then
        abort_run "Swap used grew by ${swap_delta} MiB (> ${SWAP_GROWTH_LIMIT_MIB} MiB; VMs preserved for inspection)"
        exit 1
    fi

    sleep "$INTERVAL_SEC"
done
