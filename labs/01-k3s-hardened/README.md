# Lab 01 · Hardened k3s + caddy-waf

Benchmark and chaos evaluation of a hardened 3-node k3s cluster (`nftables` + Flannel `wireguard-native`) fronting `sos-animales` with `caddy-waf` (Coraza CRS), running locally on KVM/libvirt.

## Topology & Environment

| VM | vCPU | RAM | Disk | Role | Idle RAM (`used / total MiB`) |
| --- | --- | --- | --- | --- | --- |
| `lab1-server` | 2 | 3072 MiB | 20 GB | k3s control-plane, PostgreSQL 17, Valkey 8 | `1164 / 2919` |
| `lab1-agent-1` | 2 | 2560 MiB | 20 GB | `caddy-waf` (ingress), `sos-animales`, `coredns` | `691 / 2480` |
| `lab1-agent-2` | 2 | 2560 MiB | 20 GB | `caddy-waf`, `sos-animales` | `591 / 2480` |

- **Host** ([env.txt](results/2026-12-16/env.txt)): AMD Ryzen 7 7445HS (12 threads), 15238 MiB RAM, kernel `7.3.8-1-cachyos`, QEMU `11.1.4`, libvirt `12.10.0`, CPU governor `performance`, zram `/dev/zram0`.
- **Network**: `lab1net` (`10.77.0.0/24`), fixed DHCP IPs, `memoryBacking` `immediate`, balloon disabled.
- **Kubelet Reservations**: `system-reserved` + `kube-reserved` + `eviction-hard=memory.available<200Mi` to trigger pod eviction before kernel OOM; node memory requests stay within 80% allocatable.

### Pinned Versions

| Component | Version / Reference |
| --- | --- |
| k3s | `v1.37.3+k3s1` |
| hardened | `v8.1.0` (`729de45e1ed3f5c88358dc196b87d05cc3643d70`) |
| kube-bench | `v0.17.0` (`k3s-cis-1.11`, host binary) |
| caddy-waf | manifests `3030920`, image `ghcr.io/developmi/caddy-waf:v3.8.0@sha256:43bbf8f9e5251ddc53197ff09e596042b2d20d313436ccc371c6cce920d7e9e0` |
| sos-animales | `v1.3.1` (`sha256:b04dc1e89f903aec79bedaeb40b5d157fe1e127a6369cde198639c3802d2e260`) |
| PostgreSQL / Valkey | `postgres:17-alpine@sha256:69bacad2...` / `valkey/valkey:8-alpine@sha256:bed06242...` |
| OpenTofu / libvirt provider | `1.13.11` / `dmacvicar/libvirt 0.9.9` |
| k6 / kubectl | `2.4.0` / `1.37.4` |

---

## CIS Hardening & `kube-bench` (`k3s-cis-1.11`)

| Node | Before (`PASS / FAIL / WARN`) | After (`PASS / FAIL / WARN`) |
| --- | --- | --- |
| `lab1-server` | `63 / 2 / 53` | `75 / 1 / 42` |
| `lab1-agent-1` | `17 / 0 / 3` | `19 / 0 / 1` |
| `lab1-agent-2` | `17 / 0 / 3` | `19 / 0 / 1` |

- **Closed**: `1.2.30` (`--service-account-extend-token-expiration=false`).
- **Remaining FAIL (`1.2.26` `--etcd-cafile`)**: Not applicable to k3s with embedded Kine/SQLite (`unix://kine.sock`).
- **Section `5.x` (`WARN` / Manual)**: `kube-bench` marks all `5.x` controls Manual; runtime enforcement (PSA `restricted` on `sos-animales`/`caddy-waf`, `default-deny` NetworkPolicies, zero `privileged`/`hostNetwork` pods outside `kube-system`) is verified in [k8s-security-verify.txt](results/2026-12-15/raw/k8s-security-verify.txt).
- **Invalid initial runs**: `results/2026-12-15/raw/kube-bench-*-invalid-no-journalctl.json` came from an Alpine Job lacking `journalctl`/`libsystemd-shared-252.so` and are excluded from `summary.json`.

---

## Functional Verification

- `GET /` via WAF returns `200` with security headers ([caddy-waf-headers.txt](results/2026-12-15/raw/caddy-waf-headers.txt)).
- SQLi and XSS payloads return `403` through WAF and `200` when sent directly to the app pod.
- Client source IP `10.77.0.1` is preserved in `caddy-waf` JSON logs ([caddy-waf-client-ip.log](results/2026-12-15/raw/caddy-waf-client-ip.log)).
- Rate limit burst (150 requests after 61 s cooldown): `100` HTTP `200`, `50` HTTP `429`.

---

## Benchmark (`k6`, 1 min warmup + 5 min measured, median of 3 runs)

Scenarios: **A** direct `NodePort` (`externalTrafficPolicy: Cluster`), **B** `caddy-waf` (`DetectionOnly`), **C** `caddy-waf` (`SecRuleEngine On`), **C'** `caddy-waf` (`On` + `SecResponseBodyAccess Off`), **C-attack** (`C` + 5% `go-ftw` CRS payloads). Rate limiting is disabled in the benchmark overlay (`k8s/caddy-waf-bench`).

| Scenario | Level (RPS) | RPS achieved | p50 (ms) | p95 (ms) | p99 (ms) | Err % | WAF CPU-ms/req | WAF thr % | App CPU (mCPU) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| A | low (10) | 10.0 | 4.09 | 5.14 | 6.13 | 0.0 | — | — | 28.87 |
| A | med (20) | 20.0 | 3.89 | 5.02 | 6.08 | 0.0 | — | — | 52.11 |
| A | high (30) | 30.0 | 3.73 | 4.93 | 6.19 | 0.0 | — | — | 74.30 |
| A | extra (200) | 200.0 | 2.77 | 4.27 | 8.55 | 0.0 | — | — | 400.91 |
| B | low (10) | 10.0 | 12.87 | 47.14 | 58.58 | 0.0 | 21.74 | 0.0 | 28.03 |
| B | med (20) | 20.0 | 39.10 | 46.08 | 55.71 | 0.0 | 20.85 | 0.0 | 49.81 |
| B | high (30) | 30.0 | 41.16 | 81.14 | 112.01 | 0.0 | 21.10 | 0.52 | 71.54 |
| C | low (10) | 10.0 | 10.61 | 47.16 | 54.45 | 0.0 | 21.34 | 0.0 | 28.08 |
| C | med (20) | 20.0 | 38.79 | 46.27 | 56.11 | 0.0 | 21.71 | 0.0 | 51.41 |
| C | high (30) | 30.0 | 40.69 | 77.34 | 110.37 | 0.0 | 20.60 | 0.17 | 69.94 |
| C' | low (10) | 10.0 | 5.62 | 7.14 | 9.72 | 0.0 | 1.86 | 0.0 | 28.08 |
| C' | med (20) | 20.0 | 5.01 | 6.55 | 9.01 | 0.0 | 1.70 | 0.0 | 48.48 |
| C' | high (30) | 30.0 | 4.88 | 6.60 | 8.87 | 0.0 | 1.60 | 0.0 | 67.82 |
| C' | extra (200) | 200.0 | 3.73 | 7.04 | 12.12 | 0.0 | 1.29 | 0.0 | 384.21 |
| C-attack | low (10) | 10.0 | 9.23 | 46.94 | 56.08 | 0.0 | 20.06 | 0.0 | 26.51 |
| C-attack | med (20) | 20.0 | 7.93 | 45.67 | 55.30 | 0.0 | 19.79 | 0.0 | 48.12 |
| C-attack | high (30) | 30.0 | 29.34 | 68.46 | 93.79 | 0.0 | 19.86 | 0.16 | 67.74 |

- **Why B/C have a ~47 ms `p95` floor even at 10 RPS**: Coraza inspects the ~27.5 KB HTML response of `GET /` (`SecResponseBodyAccess On`), consuming `20.6–21.7 CPU-ms/req`. Disabling response-body inspection (`C'`) drops WAF cost to `1.29–1.86 CPU-ms/req` and `p95` to `6.55–7.14 ms` (reaching `200 RPS` with `0%` throttling vs `4.27 ms` in `A`).
- **`C-attack`**: `100%` of malicious requests blocked with `benign_403=0`. Because payloads come from `go-ftw` CRS rules (`941`/`942`), this proves blocking holds under load without false positives on legitimate traffic; it does **not** measure detection coverage against novel attacks.

---

## Chaos Under Load (Scenario C @ 20 RPS, 300 s, median of 3 runs)

| Experiment | Mode | Failed med (`runs`) | Err s med | Recovery med (`runs`) | Peak p95 med | Peak p99 med | Peak max med |
| --- | --- | --- | --- | --- | --- | --- | --- |
| `exp1_pod_delete_local` | Graceful (`Local`) | 0 (`0\|0\|0`) | 0 s | 6 s (`6\|7\|4`) | 159.11 ms | 161.90 ms | 162.60 ms |
| `exp2_pod_delete_cluster` | Graceful (`Cluster`) | 0 (`0\|0\|0`) | 0 s | 6 s (`6\|6\|6`) | 84.20 ms | 92.07 ms | 101.86 ms |
| `exp1b_kill9_local` | Abrupt `kill -9` (`Local`) | 14 (`14\|16\|13`) | 2 s | 5 s (`4\|5\|5`) | 84.43 ms | 100.56 ms | 106.31 ms |
| `exp2b_kill9_cluster` | Abrupt `kill -9` (`Cluster`) | 3 (`4\|3\|0`) | 1 s | 4 s (`4\|5\|4`) | 142.11 ms | 163.89 ms | 169.33 ms |
| `exp3_destroy_agent2` | Node power-off 45 s | 0 (`0\|0\|0`) | 0 s | 47 s (`47\|47\|46`) | 119.05 ms | 153.79 ms | 155.33 ms |
| `exp3b_destroy_agent2_120s` | Node power-off 120 s | 1 (`1\|0\|1`) | 1 s | 141 s (`141\|143\|141`) | 107.11 ms | 48009.13 ms | 60000.17 ms |

- **`exp1b` vs `exp2b` (clean pods, `restartCount=0`)**: Abrupt `kill -9` with `Local` fails `14` requests (median) during the ~2 s window before the replacement process is Ready. With `Cluster`, failures drop to `3` (median) with observed peak `p99` of `163.89 ms`.
- **`exp3b` (`virsh destroy lab1-agent-2` for 120 s)**:
  - `EndpointSlices` (`caddy-waf` & `sos-animales`): at `+30 s` `lab1-agent-2` endpoints remain `ready: true, serving: true, terminating: false` (blind window until `NotReady` at `+47–50 s`). At `+60 s`, `+90 s`, and `+120 s` they transition to `ready: false, serving: false, terminating: false`.
  - The `0` errors in `r2` (and `1` timeout in `r1`/`r3`) are **not** cluster resilience: `caddy-waf` HTTP keep-alive connections stayed pinned to the local `sos-animales` pod on `lab1-agent-1` (`r1`: `5398/0`, `r2`: `5412/0`, `r3`: `3996/1402`), and in `r3` an in-flight request to `agent-2` hung for `60 s` (`60000.23 ms` `request timeout`).

---

## Limits & Next Steps

- **No virtual IP (MetalLB / kube-vip)**: `lab1-agent-1` cannot be powered off without losing the ingress IP.
- **~48 s `NotReady` blind window & sticky keep-alive**: `caddy-waf` upstream connections stayed pinned locally and hung `60 s` when hitting a dead node. Next step: configure `dial_timeout`, passive health checks, and `lb_try_duration` in `caddy-waf`'s `reverse_proxy`, and re-measure with `exp3b`.
- **Single-replica stateful/DNS components**: PostgreSQL, Valkey, and `coredns` (`lab1-agent-1`) run with 1 replica.
- **Lab HTTP & benchmark overlay**: TLS is out of scope; the benchmark overlay disables rate limiting (`k8s/caddy-waf-bench`).
- **Shared host hardware**: `k6` and the 3 KVM VMs run on the same machine; latencies are valid for relative comparison, not absolute production SLAs.

---

## Reproduce, Bring-up Time & Cost

```bash
make deps
PREFLIGHT_SUDO=1 make preflight
make up
make verify
make bench
make chaos
make down
```

- **Timed bring-up from zero (`make up` → `make verify`, `2026-12-16`)**: **8.9 min** (`534 s`), zero manual intervention. Cache state recorded in [env.txt](results/2026-12-16/env.txt): Debian 12 base volume `cold` (deleted by prior `make down`), `sos-animales:v1.3.1` Docker build cache `warm`.

| Phase | Duration (s) |
| --- | --- |
| `preflight` | 0 |
| `tofu_apply` | 13 |
| `hardened_l1_l2` | 256 |
| `sysctl` | 2 |
| `k3s` | 20 |
| `kube_bench_before` | 14 |
| `cis_hardening` | 14 |
| `kube_bench_after` | 13 |
| `idempotency_l2` | 79 |
| `apps` | 56 |
| `verify` | 65 |

- **Cost**: `$0 USD` (local KVM/libvirt). Watchdog `host_mem_min_mib`: `1568 MiB` (`2026-12-16`), `4289 MiB` (`2026-12-15`).
- **Artifacts**: [summary.json](results/2026-12-16/summary.json), [env.txt](results/2026-12-16/env.txt).

## Raw data

All `raw/` outputs (`kube-bench` JSONs, `k6` JSON summaries, `1s` chaos windows, `EndpointSlices`, `up-timings.csv`, `host-mem.csv`) are committed in git except the per-request `k6` CSVs (`*-k6.csv`, all > 5 MB, ~1.4 GB total), which are excluded in `.gitignore` and archived outside git:

- **Archive**: `lab-01-2026-12-16-raw-k6.tar.zst`
- **Size**: `48496100 bytes` (`47 MiB`)
- **SHA256**: `db43aa5e14b2b381d18f5992d9657c32b5ffbd9bcc035e994a84fe3780db5764`
- **Distribution**: will be published as a release asset on `lab-01-2026-12-16` after merge.
