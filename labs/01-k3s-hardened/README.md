# Lab 01 · Hardened k3s + caddy-waf

_Scaffold initialized in Stage 0. Results, kubelet reservation rationale, and Limits will be completed across Stages 1–6._

## Notas de validación (Etapa 2)

- Los archivos `results/2026-12-15/raw/kube-bench-*-invalid-no-journalctl.json` corresponden a la corrida inicial con `kube-bench` como Job en Alpine y **no son válidos** (ni se usan en `summary.json`): los controles `1.2.x`/`1.3.x`/`1.4.x` de `k3s-cis-1.11` ejecutan `journalctl -m -u k3s`, pero el contenedor Alpine falla al cargar `/usr/local/mount-from-host/bin/journalctl` por falta de `libsystemd-shared-252.so`. Se reemplazó por ejecución directa del binario oficial `kube-bench` `v0.17.0` en `/opt/kube-bench` sobre cada nodo.
