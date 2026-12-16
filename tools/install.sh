#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN="$ROOT/tools/bin"

mkdir -p "$BIN"

: "${UV_VERSION:?}"
: "${TOFU_VERSION:?}"
: "${KUBECTL_VERSION:?}"
: "${K6_VERSION:?}"
: "${KUBECONFORM_VERSION:?}"
: "${KUBELINTER_VERSION:?}"
: "${SHELLCHECK_VERSION:?}"
: "${ACTIONLINT_VERSION:?}"
: "${ZIZMOR_VERSION:?}"
: "${JQ_VERSION:?}"

INSTALLED=0

OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
Linux) OS=linux ;;
*)
    echo "Unsupported OS: $OS (local labs target Linux)" >&2
    exit 1
    ;;
esac

case "$ARCH" in
x86_64 | amd64) ARCH=amd64 ;;
arm64 | aarch64) ARCH=arm64 ;;
*)
    echo "Unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

expected_sha() {
    local prefix="$1"
    local os_upper arch_upper var value
    case "$OS" in
    linux) os_upper=LINUX ;;
    esac
    case "$ARCH" in
    amd64) arch_upper=AMD64 ;;
    arm64) arch_upper=ARM64 ;;
    esac
    var="${prefix}_SHA256_${os_upper}_${arch_upper}"
    value="${!var:-}"
    if [[ -z "$value" ]]; then
        echo "ERROR: ${var} is not exported (run through 'make deps')." >&2
        exit 1
    fi
    printf '%s' "$value"
}

verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual
    actual="$(sha256sum "$file" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "ERROR: SHA256 mismatch for $(basename "$file")" >&2
        echo "  expected: ${expected}" >&2
        echo "  actual:   ${actual}" >&2
        exit 1
    fi
    echo "sha256 OK: $(basename "$file")"
}

download() {
    curl -fsSL "$1" -o "$2"
}

# Install a pinned single-file tool (or tarball member) with a version stamp:
# a missing stamp, a stamp that differs from the pin, a symlink or REINSTALL=1
# triggers a clean reinstall. Args: tool prefix version url [tar-member]
install_pinned() {
    local tool="$1" prefix="$2" version="$3" url="$4" member="${5:-}"
    local stamp="$BIN/.${tool}.version"
    [[ "${REINSTALL:-}" = "1" ]] && rm -f "$BIN/$tool" "$stamp"
    if [[ -L "$BIN/$tool" ]]; then
        rm -f "$BIN/$tool" "$stamp"
    elif [[ -x "$BIN/$tool" && -f "$stamp" && "$(head -1 "$stamp")" == "$version" ]]; then
        return
    fi
    rm -f "$BIN/$tool" "$stamp"

    INSTALLED=1
    echo "Installing ${tool} ${version}..."

    local tmp expected
    tmp="$(mktemp -d)"
    download "$url" "$tmp/asset"
    expected="$(expected_sha "$prefix")"
    verify_sha256 "$tmp/asset" "$expected"

    if [[ -n "$member" ]]; then
        tar -xz -C "$tmp" -f "$tmp/asset" "$member"
        install "$tmp/$member" "$BIN/$tool"
    else
        install "$tmp/asset" "$BIN/$tool"
    fi
    echo "$version" >"$stamp"
    rm -rf "$tmp"
}

install_uv() {
    local target
    case "$ARCH" in
    amd64) target=x86_64-unknown-linux-gnu ;;
    arm64) target=aarch64-unknown-linux-gnu ;;
    esac
    install_pinned uv UV "$UV_VERSION" \
        "https://github.com/astral-sh/uv/releases/download/${UV_VERSION}/uv-${target}.tar.gz" \
        "uv-${target}/uv"
}

install_tofu() {
    install_pinned tofu TOFU "$TOFU_VERSION" \
        "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_${OS}_${ARCH}.tar.gz" \
        tofu
}

install_kubectl() {
    install_pinned kubectl KUBECTL "$KUBECTL_VERSION" \
        "https://dl.k8s.io/release/v${KUBECTL_VERSION}/bin/${OS}/${ARCH}/kubectl"
}

install_k6() {
    install_pinned k6 K6 "$K6_VERSION" \
        "https://github.com/grafana/k6/releases/download/v${K6_VERSION}/k6-v${K6_VERSION}-${OS}-${ARCH}.tar.gz" \
        "k6-v${K6_VERSION}-${OS}-${ARCH}/k6"
}

install_kubeconform() {
    install_pinned kubeconform KUBECONFORM "$KUBECONFORM_VERSION" \
        "https://github.com/yannh/kubeconform/releases/download/v${KUBECONFORM_VERSION}/kubeconform-${OS}-${ARCH}.tar.gz" \
        kubeconform
}

install_kubelinter() {
    local suffix=""
    [[ "$ARCH" = "arm64" ]] && suffix="_arm64"
    install_pinned kube-linter KUBELINTER "$KUBELINTER_VERSION" \
        "https://github.com/stackrox/kube-linter/releases/download/v${KUBELINTER_VERSION}/kube-linter-${OS}${suffix}.tar.gz" \
        kube-linter
}

install_shellcheck() {
    local sc_arch
    case "$ARCH" in
    amd64) sc_arch=x86_64 ;;
    arm64) sc_arch=aarch64 ;;
    esac
    install_pinned shellcheck SHELLCHECK "$SHELLCHECK_VERSION" \
        "https://github.com/koalaman/shellcheck/releases/download/v${SHELLCHECK_VERSION}/shellcheck-v${SHELLCHECK_VERSION}.${OS}.${sc_arch}.tar.gz" \
        "shellcheck-v${SHELLCHECK_VERSION}/shellcheck"
}

install_actionlint() {
    install_pinned actionlint ACTIONLINT "$ACTIONLINT_VERSION" \
        "https://github.com/rhysd/actionlint/releases/download/v${ACTIONLINT_VERSION}/actionlint_${ACTIONLINT_VERSION}_${OS}_${ARCH}.tar.gz" \
        actionlint
}

install_zizmor() {
    local target
    case "$ARCH" in
    amd64) target=x86_64-unknown-linux-gnu ;;
    arm64) target=aarch64-unknown-linux-gnu ;;
    esac
    install_pinned zizmor ZIZMOR "$ZIZMOR_VERSION" \
        "https://github.com/zizmorcore/zizmor/releases/download/v${ZIZMOR_VERSION}/zizmor-${target}.tar.gz" \
        zizmor
}

install_jq() {
    install_pinned jq JQ "$JQ_VERSION" \
        "https://github.com/jqlang/jq/releases/download/jq-${JQ_VERSION}/jq-${OS}-${ARCH}"
}

install_uv
install_tofu
install_kubectl
install_k6
install_kubeconform
install_kubelinter
install_shellcheck
install_actionlint
install_zizmor
install_jq

if [[ "$INSTALLED" -eq 1 ]]; then
    echo
    echo "Development tools installed in $BIN"
fi
