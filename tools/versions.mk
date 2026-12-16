# Pinned tool versions and official SHA256 checksums.
# Every checksum is taken verbatim from the official upstream release asset
# (never computed locally).

UV_VERSION          := 0.13.15
TOFU_VERSION        := 1.13.11
KUBECTL_VERSION     := 1.37.4
K6_VERSION          := 2.4.0
KUBECONFORM_VERSION := 0.8.0
KUBELINTER_VERSION  := 0.8.3
SHELLCHECK_VERSION  := 0.12.0
ACTIONLINT_VERSION  := 1.7.12
ZIZMOR_VERSION      := 1.33.1
JQ_VERSION          := 1.8.2

# SHA256 of official release assets, named <TOOL>_SHA256_<OS>_<ARCH>.
# Sources (verified 2026-12-15):
#   uv          0.13.15   github.com/astral-sh/uv/releases/download/0.13.15/sha256.sum
#   tofu        1.13.11   GitHub release asset digest (opentofu/opentofu v1.13.11)
#   kubectl     v1.37.4   dl.k8s.io/release/v1.37.4/bin/<os>/<arch>/kubectl.sha256
#   k6          v2.4.0    github.com/grafana/k6/releases/download/v2.4.0/k6-v2.4.0-checksums.txt
#   kubeconform v0.8.0    github.com/yannh/kubeconform/releases/download/v0.8.0/CHECKSUMS
#   kube-linter v0.8.3    GitHub release asset digest (stackrox/kube-linter v0.8.3)
#   shellcheck  v0.12.0   GitHub release asset digest (koalaman/shellcheck v0.12.0)
#   actionlint  v1.7.12   github.com/rhysd/actionlint/releases/download/v1.7.12/actionlint_1.7.12_checksums.txt
#   zizmor      v1.33.1   GitHub release asset digest (zizmorcore/zizmor v1.33.1)
#   jq          jq-1.8.2  github.com/jqlang/jq/releases/download/jq-1.8.2/sha256sum.txt

UV_SHA256_LINUX_AMD64           := 0bfe1e1319fcf977189b2cae1e39de6525f9412714a580b5c6d209d03e7dceab
UV_SHA256_LINUX_ARM64           := 9c7ffc5ef480251577f6388ef1c09b5d717a61df5b23bdbd03ebf63ee9102767

TOFU_SHA256_LINUX_AMD64         := a1a6709a90d0e83a8ad8108df9a1aeec7e9d33127670e5a4ccbe244125a79e44
TOFU_SHA256_LINUX_ARM64         := f161e2190a1b1c743748bc73acb2a0d9f139e01334d10fbf5213ced0cf7484aa

KUBECTL_SHA256_LINUX_AMD64      := dbb78632a3ce9f64c5dbe98bf4200d3063ef67f806745cdf95caf0e1497f4ca8
KUBECTL_SHA256_LINUX_ARM64      := 266da77a984d697e61062c7e37ddfee81b95804913ea7e564a9188a04784d871

K6_SHA256_LINUX_AMD64           := 5a5ecf23529ccf93135bc7e5b0c1cd5126ecf5f2672e22eed1556a0ab74abb87
K6_SHA256_LINUX_ARM64           := 7bb415f59d81ad649a86f6da6b3e1bd2e4e64e84909deef13e9bca70608abccb

KUBECONFORM_SHA256_LINUX_AMD64  := 9bc2bffbf71f261128533edaf912153948b7ff238f9a531ae6d34466ec287883
KUBECONFORM_SHA256_LINUX_ARM64  := 1f53fc8e81258197a35e8603054162a5af1de8c5af13746c71ab680d9534ed87

KUBELINTER_SHA256_LINUX_AMD64   := 1a6d8419b11971372971fdbc22682b684ebfb7cf1c39591662d1b6ca736c41df
KUBELINTER_SHA256_LINUX_ARM64   := 802e1b09eabd08f6f0a060a6b8ab2bf7bc7e6bf4f673bb2692303704c84b3e22

SHELLCHECK_SHA256_LINUX_AMD64   := 11b3672390576d2dc9d7172d52d51a90f917100b07e0f840a1a96bcc6bc9294e
SHELLCHECK_SHA256_LINUX_ARM64   := 67c620344c90f87fe229844d537bc45499c9e6bb93efeb136d0ccf05b6f51aed

ACTIONLINT_SHA256_LINUX_AMD64   := 8aca8db96f1b94770f1b0d72b6dddcb1ebb8123cb3712530b08cc387b349a3d8
ACTIONLINT_SHA256_LINUX_ARM64   := 325e971b6ba9bfa504672e29be93c24981eeb1c07576d730e9f7c8805afff0c6

ZIZMOR_SHA256_LINUX_AMD64       := 3e6a301c7a820a2501915f5a9de8c0486da82bdec7965f068477538a98743d43
ZIZMOR_SHA256_LINUX_ARM64       := aa487c792a7cbbe86e4f8dccd3b66de33b3b51813c090aaa0842d7ea08a3fc35

JQ_SHA256_LINUX_AMD64           := b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f
JQ_SHA256_LINUX_ARM64           := 8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309

# Upstream repositories cloned by `make deps` into vendor/
HARDENED_REPO     := https://github.com/Developmi/hardened.git
HARDENED_REF      := v8.1.0
HARDENED_COMMIT   := 729de45e1ed3f5c88358dc196b87d05cc3643d70

# Lab 01 pinned component versions (verified 2026-12-15)
LIBVIRT_PROVIDER_VERSION := 0.9.9
# Source: https://cloud.debian.org/images/cloud/bookworm/latest/SHA512SUMS (verified 2026-12-15)
DEBIAN12_IMAGE_URL    := https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2
DEBIAN12_IMAGE_SHA512 := b2d62a18c4b9101f7c554b23488933d8bd7dffcfc5c0da3126b541601381bab4cd63fd12c75b25dd1cd3fbbcc43a98f796815daedd8f0e73c96e504c047292ab

K3S_VERSION            := v1.37.3+k3s1
# Sources (verified 2026-12-15):
#   k3s binary     github.com/k3s-io/k3s/releases/download/v1.37.3+k3s1/sha256sum-amd64.txt
#   k3s install.sh raw.githubusercontent.com/k3s-io/k3s/v1.37.3+k3s1/install.sh
K3S_BIN_SHA256_AMD64   := 08ff1663d3e1aa392785c3d8928a33b296ccb6753037e00b490ce35a9810ec3c
K3S_INSTALL_SH_SHA256  := ed01f89fd977bf20ac1516bbebf8370bf3ddbaa55dac8aba610956a4c78cc00b
KUBE_BENCH_VERSION     := v0.17.0
# Source: github.com/aquasecurity/kube-bench/releases/tag/v0.17.0 (verified 2026-12-15)
KUBE_BENCH_TAR_SHA256_AMD64 := 6cdba6e4a191beca209270b4ff8d4f49405a865532b648f29c3b97ab110567ff
CADDY_WAF_REPO     := https://github.com/Developmi/caddy-waf.git
CADDY_WAF_REF      := 3030920
SOS_ANIMALES_REPO  := https://github.com/Developmi/sos-animales.git
SOS_ANIMALES_REF   := v1.3.1
SOS_ANIMALES_COMMIT_PREFIX := 0bb546c
# Sources (verified 2026-12-15 via docker pull/inspect):
POSTGRES_IMAGE     := postgres:17-alpine@sha256:69bacad2d537e24ac7f3e54cf875c3f0c2e8a985a40db3f63d27ab777748cd67
VALKEY_IMAGE       := valkey/valkey:8-alpine@sha256:bed06242130285d540e3ab29a3a4128b72a05aeef0753d89320d5c1bd9a3998f
CADDY_WAF_REF     := 3030920
SOS_ANIMALES_REF  := v1.3.1
