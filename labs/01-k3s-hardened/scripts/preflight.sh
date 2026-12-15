#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VARS_FILE="$LAB_DIR/infra/local/variables.tf"

MODE="up"
ENV_FILE=""

while [[ $# -gt 0 ]]; do
    case "$1" in
    --mode)
        MODE="${2:?--mode requires a value (up|bench|chaos)}"
        shift 2
        ;;
    --env-file)
        ENV_FILE="${2:?--env-file requires a path}"
        shift 2
        ;;
    *)
        echo "Unknown argument: $1" >&2
        exit 2
        ;;
    esac
done

HOST_RESERVE_MIB="${HOST_RESERVE_MIB:-3072}"
K6_THREADS="${K6_THREADS:-4}"
LAB_BRIDGE="lab1br0"
LAB_VMS=("lab1-server" "lab1-agent-1" "lab1-agent-2")

FAILURES=0

pass() {
    printf '[PASS] %s\n' "$1"
}

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    FAILURES=$((FAILURES + 1))
}

warn() {
    printf '[WARN] %s\n' "$1"
}

tf_default_num() {
    local var_name="$1"
    awk -v var="$var_name" '
        $0 ~ "variable \"" var "\"" { in_var = 1; next }
        in_var && $1 == "default" {
            gsub(/[^0-9]/, "", $NF)
            print $NF
            exit
        }
        in_var && $1 == "}" { in_var = 0 }
    ' "$VARS_FILE"
}

tf_default_str() {
    local var_name="$1"
    awk -v var="$var_name" '
        $0 ~ "variable \"" var "\"" { in_var = 1; next }
        in_var && $1 == "default" {
            gsub(/["[:space:]]/, "", $NF)
            print $NF
            exit
        }
        in_var && $1 == "}" { in_var = 0 }
    ' "$VARS_FILE"
}

if [[ ! -f "$VARS_FILE" ]]; then
    echo "ERROR: $VARS_FILE not found" >&2
    exit 1
fi

LAB_BRIDGE="$(tf_default_str network_bridge)"
SERVER_RAM_MIB="$(tf_default_num server_ram_mib)"
AGENT1_RAM_MIB="$(tf_default_num agent_1_ram_mib)"
AGENT2_RAM_MIB="$(tf_default_num agent_2_ram_mib)"
TOTAL_VM_RAM_MIB=$((SERVER_RAM_MIB + AGENT1_RAM_MIB + AGENT2_RAM_MIB))

SERVER_VCPU="$(tf_default_num server_vcpu)"
AGENT1_VCPU="$(tf_default_num agent_1_vcpu)"
AGENT2_VCPU="$(tf_default_num agent_2_vcpu)"
TOTAL_VM_VCPU=$((SERVER_VCPU + AGENT1_VCPU + AGENT2_VCPU))

SERVER_DISK_GB="$(tf_default_num server_disk_gb)"
AGENT1_DISK_GB="$(tf_default_num agent_1_disk_gb)"
AGENT2_DISK_GB="$(tf_default_num agent_2_disk_gb)"
TOTAL_VM_DISK_GB=$((SERVER_DISK_GB + AGENT1_DISK_GB + AGENT2_DISK_GB))

# 1. KVM
if [[ -c /dev/kvm && -r /dev/kvm && -w /dev/kvm ]]; then
    pass "KVM: /dev/kvm exists and is readable/writable"
else
    fail "KVM: /dev/kvm missing or lacks rw access (add user to 'kvm' group or check BIOS virtualization)"
fi

# 2. libvirt
LIBVIRT_OK=0
if virsh -c qemu:///system version >/dev/null 2>&1; then
    if grep -qw libvirt <<<"$(id -nG)" || grep -qw "$USER" <<<"$(getent group libvirt)"; then
        pass "libvirt: qemu:///system reachable and user '$USER' is in group 'libvirt'"
        LIBVIRT_OK=1
    else
        fail "libvirt: user '$USER' is not in group 'libvirt' (run: sudo usermod -aG libvirt $USER)"
    fi
else
    fail "libvirt: cannot connect to qemu:///system (ensure libvirtd is running)"
fi

# 3 & 4. RAM (MemAvailable only, never swap)
MEM_AVAIL_KIB="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
MEM_AVAIL_MIB=$((MEM_AVAIL_KIB / 1024))

NON_LAB_RAM_MIB=0
NON_LAB_LIST=()
LAB_RUNNING_RAM_MIB=0

if [[ "$LIBVIRT_OK" -eq 1 ]]; then
    while IFS= read -r dom; do
        [[ -z "$dom" ]] && continue
        dom_kib="$(virsh -c qemu:///system dominfo "$dom" 2>/dev/null | awk '/^Used memory:/ {print $3}')"
        dom_mib=$(( ${dom_kib:-0} / 1024 ))
        is_lab=0
        for lvm in "${LAB_VMS[@]}"; do
            if [[ "$dom" == "$lvm" ]]; then
                is_lab=1
                break
            fi
        done
        if [[ "$is_lab" -eq 1 ]]; then
            LAB_RUNNING_RAM_MIB=$((LAB_RUNNING_RAM_MIB + dom_mib))
        else
            NON_LAB_RAM_MIB=$((NON_LAB_RAM_MIB + dom_mib))
            NON_LAB_LIST+=("${dom}(${dom_mib}MiB)")
        fi
    done < <(virsh -c qemu:///system list --state-running --name 2>/dev/null)
fi

if [[ "${#NON_LAB_LIST[@]}" -gt 0 ]]; then
    warn "Non-lab libvirt domains running: ${NON_LAB_LIST[*]} (total ${NON_LAB_RAM_MIB} MiB counted as occupied)"
fi

if [[ "$MODE" == "up" ]]; then
    UNALLOCATED_LAB_MIB=$((TOTAL_VM_RAM_MIB - LAB_RUNNING_RAM_MIB))
    [[ "$UNALLOCATED_LAB_MIB" -lt 0 ]] && UNALLOCATED_LAB_MIB=0
    REQUIRED_MIB=$((UNALLOCATED_LAB_MIB + HOST_RESERVE_MIB + NON_LAB_RAM_MIB))
else
    REQUIRED_MIB=$((HOST_RESERVE_MIB + NON_LAB_RAM_MIB))
fi

if [[ "$MEM_AVAIL_MIB" -ge "$REQUIRED_MIB" ]]; then
    pass "RAM: MemAvailable=${MEM_AVAIL_MIB} MiB >= required=${REQUIRED_MIB} MiB (VMs=${TOTAL_VM_RAM_MIB} MiB, reserve=${HOST_RESERVE_MIB} MiB, non-lab=${NON_LAB_RAM_MIB} MiB; swap excluded)"
else
    fail "RAM: MemAvailable=${MEM_AVAIL_MIB} MiB < required=${REQUIRED_MIB} MiB (free memory or lower HOST_RESERVE_MIB; swap is never counted)"
fi

# 5. CPU
HOST_THREADS="$(nproc)"
REQUIRED_THREADS=$((TOTAL_VM_VCPU + K6_THREADS))
if [[ "$HOST_THREADS" -ge "$REQUIRED_THREADS" ]]; then
    pass "CPU: host_threads=${HOST_THREADS} >= required=${REQUIRED_THREADS} (VMs=${TOTAL_VM_VCPU} + k6=${K6_THREADS})"
else
    fail "CPU: host_threads=${HOST_THREADS} < required=${REQUIRED_THREADS} (VMs=${TOTAL_VM_VCPU} + k6=${K6_THREADS})"
fi

# 6. Disk
REQUIRED_DISK_GB=$((TOTAL_VM_DISK_GB + 5 + 5))
POOL_AVAIL_GB=0
if [[ "$LIBVIRT_OK" -eq 1 ]]; then
    POOL_AVAIL_BYTES="$(virsh -c qemu:///system pool-info default --bytes 2>/dev/null | awk '/^Available:/ {print $2}')"
    if [[ -n "$POOL_AVAIL_BYTES" ]]; then
        POOL_AVAIL_GB=$((POOL_AVAIL_BYTES / 1024 / 1024 / 1024))
    fi
fi
if [[ "$POOL_AVAIL_GB" -ge "$REQUIRED_DISK_GB" ]]; then
    pass "Disk: pool 'default' available=${POOL_AVAIL_GB} GB >= required=${REQUIRED_DISK_GB} GB (VMs=${TOTAL_VM_DISK_GB} GB + 5 GB base + 5 GB results/images)"
else
    fail "Disk: pool 'default' available=${POOL_AVAIL_GB} GB < required=${REQUIRED_DISK_GB} GB"
fi

# 7. Docker and FORWARD / DOCKER-USER
DOCKER_ACTIVE=0
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet docker 2>/dev/null; then
    DOCKER_ACTIVE=1
elif pgrep -x dockerd >/dev/null 2>&1; then
    DOCKER_ACTIVE=1
fi

if [[ "$DOCKER_ACTIVE" -eq 1 ]]; then
    IPT_CMD=""
    if iptables -S FORWARD >/dev/null 2>&1; then
        IPT_CMD="iptables"
    elif sudo -n iptables -S FORWARD >/dev/null 2>&1; then
        IPT_CMD="sudo -n iptables"
    elif [[ "${PREFLIGHT_SUDO:-0}" = "1" && -t 0 ]]; then
        IPT_CMD="sudo iptables"
    fi

    if [[ -z "$IPT_CMD" ]]; then
        fail "Docker/iptables: Docker is active and cannot read iptables non-interactively; verify DOCKER-USER allows ${LAB_BRIDGE}:
  sudo iptables -I DOCKER-USER -i ${LAB_BRIDGE} -j ACCEPT
  sudo iptables -I DOCKER-USER -o ${LAB_BRIDGE} -j ACCEPT"
    else
        FORWARD_POLICY="$($IPT_CMD -S FORWARD | awk '/^-P FORWARD / {print $3}')"
        if [[ "$FORWARD_POLICY" == "DROP" ]]; then
            DOCKER_USER_RULES="$($IPT_CMD -S DOCKER-USER 2>/dev/null || true)"
            HAS_IN=0
            HAS_OUT=0
            grep -qE -- "-i ${LAB_BRIDGE}\b.*-j ACCEPT" <<<"$DOCKER_USER_RULES" && HAS_IN=1
            grep -qE -- "-o ${LAB_BRIDGE}\b.*-j ACCEPT" <<<"$DOCKER_USER_RULES" && HAS_OUT=1
            if [[ "$HAS_IN" -eq 1 && "$HAS_OUT" -eq 1 ]]; then
                pass "Docker/iptables: FORWARD=DROP and DOCKER-USER allows in/out for ${LAB_BRIDGE}"
            else
                fail "Docker/iptables: FORWARD=DROP and DOCKER-USER lacks rules for ${LAB_BRIDGE}. Run manually:
  sudo iptables -I DOCKER-USER -i ${LAB_BRIDGE} -j ACCEPT
  sudo iptables -I DOCKER-USER -o ${LAB_BRIDGE} -j ACCEPT"
            fi
        else
            pass "Docker/iptables: FORWARD policy is ${FORWARD_POLICY:-unknown}"
        fi
    fi
else
    pass "Docker/iptables: Docker daemon is not active"
fi

# 7b. UFW on host (if active, must allow lab1br0 input & forwarding for DHCP/DNS/NAT)
if command -v ufw >/dev/null 2>&1 && systemctl is-active --quiet ufw 2>/dev/null; then
    UFW_STATUS=""
    if ufw status >/dev/null 2>&1; then
        UFW_STATUS="$(ufw status 2>/dev/null || true)"
    elif sudo -n ufw status >/dev/null 2>&1; then
        UFW_STATUS="$(sudo -n ufw status 2>/dev/null || true)"
    elif [[ "${PREFLIGHT_SUDO:-0}" = "1" && -t 0 ]]; then
        UFW_STATUS="$(sudo ufw status 2>/dev/null || true)"
    fi

    if [[ -z "$UFW_STATUS" ]]; then
        fail "UFW: ufw is active and cannot be read non-interactively; ensure ${LAB_BRIDGE} is allowed:
  sudo ufw allow in on ${LAB_BRIDGE}
  sudo ufw route allow in on ${LAB_BRIDGE}
  sudo ufw route allow out on ${LAB_BRIDGE}"
    elif grep -q "Status: active" <<<"$UFW_STATUS"; then
        if grep -q "${LAB_BRIDGE}" <<<"$UFW_STATUS"; then
            pass "UFW: active with rules for ${LAB_BRIDGE}"
        else
            fail "UFW: active without rules for ${LAB_BRIDGE} (blocks DHCP/DNS/NAT). Run manually:
  sudo ufw allow in on ${LAB_BRIDGE}
  sudo ufw route allow in on ${LAB_BRIDGE}
  sudo ufw route allow out on ${LAB_BRIDGE}"
        fi
    else
        pass "UFW: inactive"
    fi
fi

# 7c. Routing check: ensure lab subnet (10.77.0.0/24) is not hijacked by VPN/Tailscale exit node
if ip link show "$LAB_BRIDGE" >/dev/null 2>&1; then
    ROUTE_DEV="$(ip -o route get 10.77.0.10 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p')"
    if [[ "$ROUTE_DEV" == "$LAB_BRIDGE" ]]; then
        pass "Routing: 10.77.0.10 routes via ${LAB_BRIDGE}"
    else
        fail "Routing: 10.77.0.10 routes via '${ROUTE_DEV:-unknown}' instead of '${LAB_BRIDGE}' (e.g. Tailscale/VPN exit node). Run manually:
  sudo ip rule add to 10.77.0.0/24 lookup main priority 5268"
    fi
fi

# 8. CPU governor (bench mode only)
GOV_FILE="/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor"
GOVERNOR="unknown"
[[ -r "$GOV_FILE" ]] && GOVERNOR="$(<"$GOV_FILE")"

if [[ "$MODE" == "bench" ]]; then
    if [[ "$GOVERNOR" == "performance" ]]; then
        pass "CPU governor: performance"
    else
        warn "CPU governor is '${GOVERNOR}' (recommended 'performance' for benchmarks):
  sudo cpupower frequency-set -g performance"
    fi
fi

if [[ -n "$ENV_FILE" ]]; then
    mkdir -p "$(dirname "$ENV_FILE")"
    {
        printf 'cpu_governor=%s\n' "$GOVERNOR"
        printf 'swapon:\n'
        swapon --show 2>/dev/null || echo "none"
    } >>"$ENV_FILE"
fi

if [[ "$FAILURES" -gt 0 ]]; then
    echo "Preflight failed with ${FAILURES} error(s)." >&2
    exit 1
fi

echo "Preflight OK (mode=${MODE})."
