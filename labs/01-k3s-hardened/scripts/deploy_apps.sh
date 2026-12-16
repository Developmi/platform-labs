#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$LAB_DIR/../.." && pwd)"

KUBECTL="$ROOT_DIR/tools/bin/kubectl"
KUBECONFIG_PATH="$LAB_DIR/.secrets/kubeconfig"
SECRETS_DIR="$LAB_DIR/.secrets"
KNOWN_HOSTS="$SECRETS_DIR/known_hosts"
SSH_KEY="${SSH_PRIVATE_KEY_PATH:-$HOME/.ssh/id_ed25519}"
SSH_USER="${SSH_USER:-automation}"
ENV_FILE="${ENV_FILE:-$LAB_DIR/results/$(date +%Y-%m-%d)/env.txt}"

kc() {
    "$KUBECTL" --kubeconfig "$KUBECONFIG_PATH" "$@"
}

echo "==> [Stage 3] Building sos-animales:v1.3.1 locally with docker"
docker build -t sos-animales:v1.3.1 "$ROOT_DIR/vendor/sos-animales"
SOS_DIGEST="$(docker image inspect --format='{{.Id}}' sos-animales:v1.3.1)"
echo "sos-animales:v1.3.1 local digest: ${SOS_DIGEST}"
mkdir -p "$(dirname "$ENV_FILE")"
if ! grep -q '^sos_animales_image_id=' "$ENV_FILE" 2>/dev/null; then
    printf 'sos_animales_image_id=%s\n' "$SOS_DIGEST" >>"$ENV_FILE"
fi

echo "==> [Stage 3] Importing sos-animales:v1.3.1 into k3s containerd on agents"
TMP_TAR="$(mktemp)"
trap 'rm -f "$TMP_TAR"' EXIT
docker save sos-animales:v1.3.1 -o "$TMP_TAR"
for ip in 10.77.0.11 10.77.0.12; do
    echo "Importing image to ${ip}..."
    ssh -i "$SSH_KEY" -o UserKnownHostsFile="$KNOWN_HOSTS" -o BatchMode=yes "${SSH_USER}@${ip}" \
        "sudo k3s ctr -n k8s.io images import -" <"$TMP_TAR"
done

echo "==> [Stage 3] Generating app secrets in .secrets/ (never in git)"
mkdir -p "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"
APP_ENV="$SECRETS_DIR/sos_animales.env"
if [[ ! -f "$APP_ENV" ]]; then
    PG_PASS="$(openssl rand -hex 24)"
    VK_PASS="$(openssl rand -hex 24)"
    SEC_KEY="$(openssl rand -hex 32)"
    JWT_SEC="$(openssl rand -hex 32)"
    ADMIN_HASH="$(openssl rand -hex 32)"
    cat >"$APP_ENV" <<EOF
POSTGRES_USER=sos_animales
POSTGRES_PASSWORD=${PG_PASS}
POSTGRES_DB=sos_animales
VALKEY_PASSWORD=${VK_PASS}
DATABASE_URL=postgresql+asyncpg://sos_animales:${PG_PASS}@postgres.sos-animales.svc:5432/sos_animales
VALKEY_URL=redis://:${VK_PASS}@valkey.sos-animales.svc:6379/0
SECRET_KEY=${SEC_KEY}
JWT_SECRET=${JWT_SEC}
ADMIN_PASSWORD_HASH=${ADMIN_HASH}
EOF
    chmod 600 "$APP_ENV"
fi

echo "==> [Stage 3] Applying sos-animales namespace, NetworkPolicies, Secret, Postgres, and Valkey"
kc apply -f "$LAB_DIR/k8s/sos-animales/namespace.yaml"
kc apply -f "$LAB_DIR/k8s/sos-animales/networkpolicy.yaml"
kc -n sos-animales create secret generic sos-animales-secrets \
    --from-env-file="$APP_ENV" --dry-run=client -o yaml | kc apply -f -
kc apply -f "$LAB_DIR/k8s/sos-animales/postgres.yaml"
kc apply -f "$LAB_DIR/k8s/sos-animales/valkey.yaml"

kc -n sos-animales rollout status statefulset/postgres --timeout=180s
kc -n sos-animales rollout status deployment/valkey --timeout=120s

echo "==> [Stage 3] Running sos-animales one-shot migration Job"
kc -n sos-animales delete job sos-animales-migrate --ignore-not-found --wait=true
kc apply -f "$LAB_DIR/k8s/sos-animales/migrate-job.yaml"
kc -n sos-animales wait --for=condition=complete job/sos-animales-migrate --timeout=180s

echo "==> [Stage 3] Deploying sos-animales (2 replicas, 1 per agent)"
kc apply -f "$LAB_DIR/k8s/sos-animales/deployment.yaml"
kc -n sos-animales rollout status deployment/sos-animales --timeout=180s

echo "==> [Stage 3] Deploying caddy-waf overlay"
"$KUBECTL" kustomize --load-restrictor=LoadRestrictionsNone "$LAB_DIR/k8s/caddy-waf" | kc apply -f -
kc -n caddy-waf rollout status deployment/caddy-waf --timeout=180s

echo "==> [Stage 3] Apps deployed."
