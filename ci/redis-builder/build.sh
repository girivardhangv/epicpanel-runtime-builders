#!/usr/bin/env bash
set -euo pipefail

[[ "${REDIS_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "REDIS_VERSION must be an x.y.z version" >&2; exit 2; }
[[ "${REDIS_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "REDIS_SHA256 must be the official source SHA-256" >&2; exit 2; }
[[ "${TARGET_OS:-}" =~ ^[a-z0-9.-]+$ ]] || { echo "TARGET_OS is invalid" >&2; exit 2; }
[[ "${TARGET_ARCH:-}" == amd64 || "${TARGET_ARCH:-}" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 2; }
target_os="${TARGET_OS}"
target_arch="${TARGET_ARCH}"
# GNU Make appends $(TARGET_ARCH) to compiler invocations in implicit rules.
unset TARGET_OS TARGET_ARCH

work_dir="${WORK_DIR:-/work}"
source_tar="${work_dir}/redis-${REDIS_VERSION}.tar.gz"
artifact_root="${work_dir}/artifact-root"
output_dir="${work_dir}/out"
build_dir="${work_dir}/redis-build"
configure_flags=("BUILD_TLS=yes" "USE_SYSTEMD=no")

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq build-essential ca-certificates curl pkg-config libssl-dev python3 tar gzip
        ;;
    amzn|rocky|almalinux)
        dnf install -y gcc gcc-c++ make pkgconfig openssl-devel tar gzip python3
        ;;
    *) echo "Unsupported Redis build image $(. /etc/os-release; printf '%s' "${ID}")" >&2; exit 2 ;;
esac

actual_sha="$(sha256sum "${source_tar}" | awk '{print $1}')"
[[ "${actual_sha}" == "${REDIS_SHA256,,}" ]] || { echo "Redis source SHA-256 mismatch" >&2; exit 1; }

rm -rf "${build_dir}" "${artifact_root}"
mkdir -p "${build_dir}" "${artifact_root}/bin" "${output_dir}"
tar --no-same-owner -xzf "${source_tar}" -C "${build_dir}"
src_dir="${build_dir}/redis-${REDIS_VERSION}"
[[ -d "${src_dir}" ]] || { echo "Expected extracted Redis dir ${src_dir}" >&2; exit 1; }

make -C "${src_dir}" -j"$(nproc)" build core BUILD_TLS=yes USE_SYSTEMD=no

install -m 0755 "${src_dir}/src/redis-server" "${artifact_root}/bin/redis-server"
install -m 0755 "${src_dir}/src/redis-cli" "${artifact_root}/bin/redis-cli"

"${artifact_root}/bin/redis-server" --version | grep -Fq "v=${REDIS_VERSION}" || {
    echo "Unexpected redis-server version: $("${artifact_root}/bin/redis-server" --version)" >&2
    exit 1
}
"${artifact_root}/bin/redis-cli" --version | grep -Fq "${REDIS_VERSION}" || {
    echo "Unexpected redis-cli version: $("${artifact_root}/bin/redis-cli" --version)" >&2
    exit 1
}

ldd "${artifact_root}/bin/redis-server" > "${artifact_root}/ldd-server.txt"
ldd "${artifact_root}/bin/redis-cli" > "${artifact_root}/ldd-cli.txt"
if grep -Fq 'not found' "${artifact_root}/ldd-server.txt" "${artifact_root}/ldd-cli.txt"; then
    echo "Redis binary has missing shared library dependencies" >&2
    cat "${artifact_root}/ldd-server.txt" "${artifact_root}/ldd-cli.txt" >&2
    exit 1
fi
rm -f "${artifact_root}/ldd-server.txt" "${artifact_root}/ldd-cli.txt"

if [[ -n "$(find "${artifact_root}" -type l)" ]]; then
    echo "Symlinks are forbidden in managed runtime archives" >&2
    exit 1
fi

os_id="$(. /etc/os-release; printf '%s' "${ID}")"
case "${os_id}" in
    ubuntu|debian)
        if dpkg -s libssl3t64 >/dev/null 2>&1; then
            deps='["libc6","libssl3t64"]'
        else
            deps='["libc6","libssl3"]'
        fi
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
    amzn|rocky|almalinux)
        deps='["glibc","openssl-libs"]'
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
esac
build_image="${BUILD_IMAGE:-unknown}"
compiler="$(cc --version | head -n1)"
python3 - "${artifact_root}/build.json" "${REDIS_VERSION}" "${target_os}" "${target_arch}" "${REDIS_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://download.redis.io/releases/redis-{version}.tar.gz",
        "source_sha256": source_hash,
        "builder_image": image,
        "compiler": compiler,
        "configure_flags": flags,
        "modules": ["tls"],
        "required_dependencies": json.loads(deps),
        "libc_family": "glibc",
        "minimum_libc_version": libc,
    }, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY

archive="${output_dir}/epicpanel-redis-${REDIS_VERSION}-${target_os}-${target_arch}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-redis-${REDIS_VERSION}-${target_os}-${target_arch}.build.json"
rm -f "${artifact_root}/build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
echo "Built ${archive} (${target_os}/${target_arch})"
