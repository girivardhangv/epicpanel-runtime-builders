#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?exact Node.js release version required}"
TARGET="${2:?target required}"
OUT_DIR="${3:-/build/out}"
[[ "${VERSION}" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]] || { echo "invalid exact Node.js semantic version: ${VERSION}" >&2; exit 2; }

case "${TARGET}" in
  linux-x86_64-glibc234) ARCH=amd64; MACHINE=x86_64; CFLAGS="-O2 -pipe -march=x86-64 -mtune=generic" ;;
  linux-aarch64-glibc234) ARCH=arm64; MACHINE=aarch64; CFLAGS="-O2 -pipe -march=armv8-a" ;;
  *) echo "unsupported Node.js build target: ${TARGET}" >&2; exit 2 ;;
esac

SERIES="${VERSION%%.*}"
BUILD_ID="${VERSION}-${GITHUB_RUN_NUMBER:-local}.1"
SOURCE_URL="https://nodejs.org/dist/v${VERSION}/node-v${VERSION}.tar.xz"
SOURCE_DIR="/build/src/node-v${VERSION}"
STAGE="/build/stage"
PREFIX="${STAGE}/opt/epicpanel/runtime"
OUT_PATH="${OUT_DIR}/runtimes/v1/nodejs/${SERIES}/${TARGET}/${BUILD_ID}"
ARCHIVE="nodejs-v${VERSION}-linux-${ARCH}.tar.zst"

mkdir -p /build/src "${PREFIX}" "${OUT_PATH}" "${OUT_DIR}"
cd /build/src
curl -fL --retry 4 --retry-delay 2 -o SHASUMS256.txt "https://nodejs.org/dist/v${VERSION}/SHASUMS256.txt"
curl -fL --retry 4 --retry-delay 2 -o SHASUMS256.txt.asc "https://nodejs.org/dist/v${VERSION}/SHASUMS256.txt.asc"

# Node.js publishes a signed checksum index. Import only currently authorized
# release keys whose primary fingerprints are pinned from nodejs/node README.
GNUPGHOME="$(mktemp -d)"
export GNUPGHOME
trap 'rm -rf "${GNUPGHOME}" /build/src /build/stage' EXIT
trusted_keys=(
  5BE8A3F6C8A5C01D106C0AD820B1A390B168D356
  DD792F5973C6DE52C432CBDAC77ABFA00DDBF2B7
  CC68F5A3106FF448322E48ED27F5E38D5B0A215F
  890C08DB8579162FEE0DF9DB8BEAB4DFCF555EF4
  C82FA3AE1CBEDC6BE46B9360C43CEC45C17AB93C
  108F52B48DB57BB0CC439B2997B01419BD92F80A
  655F3B5C1FB3FA8D1A0CA6BDE4A7D232B936D2FD
  A363A499291CBBC940DD62E41F10027AF002F8B0
)
for fingerprint in "${trusted_keys[@]}"; do
  gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys "${fingerprint}" || \
    gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "${fingerprint}"
done
gpg --batch --export "${trusted_keys[@]}" > nodejs-release-keys.gpg
gpgv --keyring ./nodejs-release-keys.gpg --output SHASUMS256.verified.txt SHASUMS256.txt.asc

source_name="node-v${VERSION}.tar.xz"
expected_sha="$(awk -v file="${source_name}" '$2 == file || $2 == "*"file {print $1}' SHASUMS256.verified.txt)"
[[ "${expected_sha}" =~ ^[0-9a-fA-F]{64}$ ]] || { echo "signed checksum missing for ${source_name}" >&2; exit 1; }
curl -fL --retry 4 --retry-delay 2 -o "${source_name}" "${SOURCE_URL}"
printf '%s  %s\n' "${expected_sha}" "${source_name}" | sha256sum --check --status
SOURCE_SHA256="$(sha256sum "${source_name}" | awk '{print $1}')"
tar -xJf "${source_name}"

# Official source archives preserve the source-tree timestamps. Use the earliest
# timestamp as the stable build epoch so generated binaries and archive metadata
# do not inherit the CI runner's wall clock.
SOURCE_DATE_EPOCH="$(find "${SOURCE_DIR}" -type f -printf '%T@\n' | sort -n | sed -n '1s/\..*//p')"
[[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]] || { echo "could not derive a stable source build epoch" >&2; exit 1; }
# shellcheck disable=SC1090
if [[ -f "${GCC_TOOLSET_ENABLE:-/opt/rh/gcc-toolset-13/enable}" ]]; then
  source "${GCC_TOOLSET_ENABLE:-/opt/rh/gcc-toolset-13/enable}"
elif [[ -f /opt/rh/gcc-toolset-12/enable ]]; then
  source /opt/rh/gcc-toolset-12/enable
fi
export CC=gcc CXX=g++ CFLAGS CXXFLAGS="${CFLAGS}" SOURCE_DATE_EPOCH
PYTHON_BIN="$(command -v python3.12 || command -v python3.11 || command -v python3)"
export PYTHON="${PYTHON_BIN}"
cd "${SOURCE_DIR}"
"${PYTHON_BIN}" ./configure --prefix=/opt/epicpanel/runtime --with-intl=full-icu
make -j"$(nproc)"
make install DESTDIR="${STAGE}"

# Keep the compiler C++ runtime private to this runtime build. This avoids
# requiring the newer GCC toolchain on customer hosts; libc remains a documented
# host dependency at the Rocky 9 (glibc 2.34) baseline.
mkdir -p "${PREFIX}/lib"
cp -L "$(g++ -print-file-name=libstdc++.so.6)" "${PREFIX}/lib/libstdc++.so.6"
cp -L "$(gcc -print-file-name=libgcc_s.so.1)" "${PREFIX}/lib/libgcc_s.so.1"
# shellcheck disable=SC2016
patchelf --set-rpath '$ORIGIN/../lib' "${PREFIX}/bin/node"
# shellcheck disable=SC2016
patchelf --set-rpath '$ORIGIN' "${PREFIX}/lib/libstdc++.so.6"
# shellcheck disable=SC2016
patchelf --set-rpath '$ORIGIN' "${PREFIX}/lib/libgcc_s.so.1"
cp "${SOURCE_DIR}/LICENSE" "${PREFIX}/LICENSE"

node_bin="${PREFIX}/bin/node"
npm_bin="${PREFIX}/bin/npm"
npx_bin="${PREFIX}/bin/npx"
for required in "${node_bin}" "${npm_bin}" "${npx_bin}"; do
  [[ -x "${required}" ]] || { echo "missing expected runtime executable: ${required}" >&2; exit 1; }
done
export PATH="${PREFIX}/bin:${PATH}"
"${node_bin}" --version | grep -Fx "v${VERSION}"
"${npm_bin}" --version
"${npx_bin}" --version
"${node_bin}" -e 'if (process.versions.node !== process.argv[1]) process.exit(1)' "${VERSION}"
ldd_output="$(env -u LD_LIBRARY_PATH ldd "${node_bin}")"
if grep -q "not found" <<<"${ldd_output}"; then
  printf 'unresolved shared runtime dependency:\n%s\n' "${ldd_output}" >&2
  exit 1
fi
shared_libraries_json="$(python3 - "${ldd_output}" "${PREFIX}" <<'PY'
import json, re, sys
ldd_output, prefix = sys.argv[1:]
deps = {}
for line in ldd_output.splitlines():
    match = re.match(r"\s*(\S+)\s+=>\s+(\S+)", line)
    if match:
        soname, path = match.groups()
    else:
        match = re.match(r"\s*(\S+)\s+\((?:0x[0-9a-fA-F]+)\)", line)
        if not match or match.group(1).startswith("linux-vdso"):
            continue
        soname, path = match.group(1), ""
    deps[soname] = {"soname": soname, "source": "bundled_private" if path.startswith(prefix) else "system"}
print(json.dumps([deps[key] for key in sorted(deps)]))
PY
)"

mkdir -p "${OUT_PATH}"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH}" --owner=0 --group=0 --numeric-owner \
  -C "${PREFIX}" -cf - . | zstd -19 -T0 -o "${OUT_PATH}/${ARCHIVE}"
archive_sha="$(sha256sum "${OUT_PATH}/${ARCHIVE}" | awk '{print $1}')"
archive_size="$(stat -c%s "${OUT_PATH}/${ARCHIVE}")"
revision="${GITHUB_RUN_NUMBER:-1}"

cat > "${OUT_PATH}/runtime.unsigned.json" <<EOF
{
  "schema_version": 1,
  "runtime_type": "nodejs",
  "channel": "${RELEASE_CHANNEL:-stable}",
  "series": "${SERIES}",
  "release_version": "${VERSION}",
  "build_id": "${BUILD_ID}",
  "revision": ${revision},
  "target": "${TARGET}",
  "arch": "${ARCH}",
  "distro_compatibility": ["ubuntu-22.04+", "debian-12+", "rocky-9+", "almalinux-9+", "amzn-2023+"],
  "abi": {
    "libc_family": "glibc",
    "min_libc_version": "2.34",
    "openssl_series": "3.x",
    "min_openssl_version": "3.0.0",
    "cpu_baseline": "$( [[ "${MACHINE}" == "x86_64" ]] && echo x86-64 || echo armv8-a )"
  },
  "shared_libraries": ${shared_libraries_json},
  "install_layout": {
    "cli_path": "bin/node",
    "npm_path": "bin/npm",
    "npx_path": "bin/npx"
  },
  "artifact": {
    "path": "v1/nodejs/${SERIES}/${TARGET}/${BUILD_ID}/${ARCHIVE}",
    "filename": "${ARCHIVE}",
    "format": "tar.zst",
    "size_bytes": ${archive_size},
    "sha256": "${archive_sha}"
  },
  "build_metadata": {
    "built_at": "$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)",
    "source_date_epoch": ${SOURCE_DATE_EPOCH},
    "builder_image": "rockylinux:9 + gcc-toolset-13",
    "source_url": "${SOURCE_URL}",
    "source_sha256": "${SOURCE_SHA256}",
    "configure_flags": ["--prefix=/opt/epicpanel/runtime", "--with-intl=full-icu"],
    "compiler": "$(gcc --version | head -n1)",
    "source_revision": "node-v${VERSION}"
  },
  "security": {
    "status": "${SECURITY_STATUS:-supported}",
    "eol_date": "${EOL_DATE:-}"
  }
}
EOF

echo "Built Node.js ${VERSION} for ${TARGET}; sha256=${archive_sha}; size=${archive_size}"
