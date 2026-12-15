#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

RAW_DIR=""
SUMMARY_FILE=""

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
    --)
        shift
        break
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

if [[ -z "$RAW_DIR" || -z "$SUMMARY_FILE" || $# -eq 0 ]]; then
    echo "Usage: $0 --raw-dir <dir> --summary <file> -- <command...>" >&2
    exit 2
fi

mkdir -p "$RAW_DIR"
DONE_DIR="$(mktemp -d)"
DONE_FILE="$DONE_DIR/done"
TARGET_PID=""
WD_PID=""

trap 'rm -rf "$DONE_DIR"' EXIT

setsid "$@" &
TARGET_PID=$!
PGID="$TARGET_PID"

"$SCRIPT_DIR/watchdog.sh" \
    --raw-dir "$RAW_DIR" \
    --summary "$SUMMARY_FILE" \
    --pgid "$PGID" \
    --done-file "$DONE_FILE" &
WD_PID=$!

# Fail closed: monitor both the watched process group and the watchdog.
while kill -0 "$TARGET_PID" 2>/dev/null; do
    if ! kill -0 "$WD_PID" 2>/dev/null; then
        echo "[WRAPPER] Watchdog died unexpectedly; terminating process group ${PGID}" >&2
        kill -TERM -- "-${PGID}" 2>/dev/null || true
        wait "$TARGET_PID" 2>/dev/null || true
        wait "$WD_PID" 2>/dev/null || true
        exit 1
    fi
    sleep 1
done

set +e
wait "$TARGET_PID"
CMD_RC=$?
set -e

touch "$DONE_FILE"
wait "$WD_PID" 2>/dev/null || true
exit "$CMD_RC"
