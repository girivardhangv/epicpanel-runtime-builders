#!/usr/bin/env bash
set -euo pipefail

# Orchestrates reproducible PHP build, ABI audit, SBOM emission, tarball compression,
# and optional signing via php-signer.
# Usage: package.sh <series> <release_version> <target> <source_url> [out_dir]
SERIES="${1:?php series required (e.g. 8.4)}"
RELEASE_VERSION="${2:?release version required (e.g. 8.4.15)}"
TARGET="${3:-linux-x86_64-glibc234}"
SOURCE_URL="${4:-https://www.php.net/distributions/php-${RELEASE_VERSION}.tar.xz}"
OUT_DIR="${5:-/build/out}"

BUILD_ID="${BUILD_ID:-${RELEASE_VERSION}-$(date -u +%Y%m%d).1}"
PREFIX="/opt/epicpanel/runtimes/php/${SERIES}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

"${SCRIPT_DIR}/verify-source.sh" "${RELEASE_VERSION}" "${SOURCE_URL}" "/build/src" "${SOURCE_SHA256:-}"
"${SCRIPT_DIR}/build-deps.sh" "${SERIES}" "${PREFIX}"
"${SCRIPT_DIR}/build-php.sh" "${SERIES}" "${RELEASE_VERSION}" "${PREFIX}" "/build/src/php-${RELEASE_VERSION}"
"${SCRIPT_DIR}/build-extensions.sh" "${SERIES}" "${BUILD_ID}" "${TARGET}" "${PREFIX}" "${OUT_DIR}/extensions/${SERIES}/${TARGET}/${BUILD_ID}"
"${SCRIPT_DIR}/check-abi.sh" "${PREFIX}" "${TARGET}"

RUNTIME_REL_DIR="${OUT_DIR}/runtimes/v1/php/${SERIES}/${TARGET}/${BUILD_ID}"
mkdir -p "${RUNTIME_REL_DIR}"
ARCHIVE_NAME="php-${RELEASE_VERSION}-${TARGET}.tar.zst"
ARCHIVE_PATH="${RUNTIME_REL_DIR}/${ARCHIVE_NAME}"

tar --sort=name \
    --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" \
    --owner=0 --group=0 --numeric-owner \
    -C "${PREFIX}" -cf - . | zstd -19 -T0 -o "${ARCHIVE_PATH}"

ARCHIVE_SHA256="$(sha256sum "${ARCHIVE_PATH}" | awk '{print $1}')"
ARCHIVE_SIZE="$(stat -c%s "${ARCHIVE_PATH}")"
ZEND_API="$("${PREFIX}/bin/php" -n -i | awk '/^PHP Extension => /{val=$4} END{print val}')"
SOURCE_SHA="$(cat "/build/src/php-${RELEASE_VERSION}.sha256")"

if [[ -z "${SECURITY_STATUS:-}" || -z "${EOL_DATE:-}" ]]; then
  case "${SERIES}" in
    8.2) SECURITY_STATUS="${SECURITY_STATUS:-security_only}"; EOL_DATE="${EOL_DATE:-2026-12-31}" ;;
    8.3) SECURITY_STATUS="${SECURITY_STATUS:-security_only}"; EOL_DATE="${EOL_DATE:-2027-12-31}" ;;
    8.4) SECURITY_STATUS="${SECURITY_STATUS:-supported}"; EOL_DATE="${EOL_DATE:-2028-12-31}" ;;
    8.5) SECURITY_STATUS="${SECURITY_STATUS:-supported}"; EOL_DATE="${EOL_DATE:-2029-12-31}" ;;
    8.6) SECURITY_STATUS="${SECURITY_STATUS:-supported}"; EOL_DATE="${EOL_DATE:-2030-12-31}" ;;
    *) SECURITY_STATUS="${SECURITY_STATUS:-supported}"; EOL_DATE="${EOL_DATE:-2028-12-31}" ;;
  esac
fi

CONFIGURE_OPTS="$("${PREFIX}/bin/php-config" --configure-options 2>/dev/null || true)"
BUILTIN_MODS="$("${PREFIX}/bin/php" -n -m 2>/dev/null || true)"
LDD_OUT="$(ldd "${PREFIX}/bin/php" "${PREFIX}/sbin/php-fpm" 2>/dev/null || true)"
SHARED_EXT_LIST="$(find "${PREFIX}/extensions" -maxdepth 1 -name '*.so' -exec basename {} .so \; 2>/dev/null | sort || true)"

LIBC_FAMILY="glibc"
MIN_LIBC="2.34"
DISTRO_COMPAT_JSON='["ubuntu>=22.04", "debian>=12", "rocky>=9", "almalinux>=9", "amzn>=2023"]'
if echo "${TARGET}" | grep -q musl; then
  LIBC_FAMILY="musl"
  MIN_LIBC="1.2.4"
  DISTRO_COMPAT_JSON='["alpine>=3.19"]'
fi
HOST_ARCH="amd64"
CPU_BASELINE="x86-64-v2"
if echo "${TARGET}" | grep -qE 'aarch64|arm64'; then
  HOST_ARCH="arm64"
  CPU_BASELINE="armv8-a"
fi

METADATA_EXTRA_JSON="$(python3 - "${CONFIGURE_OPTS}" "${BUILTIN_MODS}" "${SHARED_EXT_LIST}" "${LDD_OUT}" "${PREFIX}" <<'PY'
import json, re, sys

cfg_raw, mods_raw, ext_raw, ldd_raw, prefix = sys.argv[1:6]
cfg_flags = [tok.strip("'\"") for tok in cfg_raw.split() if tok.strip("'\"")]

builtins = []
in_php_mods = False
for line in mods_raw.splitlines():
    s = line.strip()
    if s == "[PHP Modules]":
        in_php_mods = True
        continue
    if s.startswith("["):
        in_php_mods = False
        continue
    if in_php_mods and s:
        low = s.lower()
        if low not in builtins:
            builtins.append(low)

shared_exts = [s.strip() for s in ext_raw.splitlines() if s.strip()]

libs = {}
for line in ldd_raw.splitlines():
    m = re.match(r"^\s*([^\s=>]+)\s*(?:=>\s*(\S+))?", line)
    if not m:
        continue
    soname, resolved = m.group(1), m.group(2) or ""
    if not ".so" in soname or soname.startswith("linux-vdso"):
        continue
    src = "bundled_private" if resolved.startswith(prefix) else "system"
    libs[soname] = {"soname": soname, "source": src}

print(json.dumps({
    "configure_flags": cfg_flags,
    "builtin_extensions": builtins,
    "included_shared_extensions": shared_exts,
    "shared_libraries": [libs[k] for k in sorted(libs)],
}))
PY
)"

CFG_FLAGS_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["configure_flags"]))' "${METADATA_EXTRA_JSON}")"
BUILTIN_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["builtin_extensions"]))' "${METADATA_EXTRA_JSON}")"
INCLUDED_EXT_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["included_shared_extensions"]))' "${METADATA_EXTRA_JSON}")"
SHARED_LIBS_JSON="$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])["shared_libraries"]))' "${METADATA_EXTRA_JSON}")"

SBOM_PATH="${RUNTIME_REL_DIR}/php-${RELEASE_VERSION}-${TARGET}.sbom.spdx.json"
if command -v syft >/dev/null 2>&1; then
  syft "${PREFIX}" -o spdx-json="${SBOM_PATH}"
else
  cat > "${SBOM_PATH}" <<EOF
{
  "spdxVersion": "SPDX-2.3",
  "dataLicense": "CC0-1.0",
  "SPDXID": "SPDXRef-DOCUMENT",
  "name": "epicpanel-php-${RELEASE_VERSION}-${TARGET}",
  "creationInfo": {
    "created": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "creators": ["Tool: epicpanel-php-builder"]
  },
  "packages": [
    {
      "name": "php",
      "versionInfo": "${RELEASE_VERSION}",
      "downloadLocation": "${SOURCE_URL}",
      "checksums": [{"algorithm": "SHA256", "checksumValue": "${SOURCE_SHA}"}]
    }
  ]
}
EOF
fi
SBOM_SHA256="$(sha256sum "${SBOM_PATH}" | awk '{print $1}')"
SBOM_SIZE="$(stat -c%s "${SBOM_PATH}")"

cat > "${RUNTIME_REL_DIR}/runtime.unsigned.json" <<EOF
{
  "schema_version": 1,
  "runtime_type": "php",
  "channel": "${RELEASE_CHANNEL:-stable}",
  "series": "${SERIES}",
  "release_version": "${RELEASE_VERSION}",
  "build_id": "${BUILD_ID}",
  "revision": $(date -u +%Y%m%d%H),
  "target": "${TARGET}",
  "arch": "${HOST_ARCH}",
  "distro_compatibility": ${DISTRO_COMPAT_JSON},
  "abi": {
    "libc_family": "${LIBC_FAMILY}",
    "min_libc_version": "${MIN_LIBC}",
    "openssl_series": "3.x",
    "min_openssl_version": "3.0.0",
    "cpu_baseline": "${CPU_BASELINE}",
    "zend_module_api": "${ZEND_API}",
    "zend_extension_api": "4${ZEND_API}",
    "zts": false
  },
  "extension_compatibility": {
    "zend_module_api": "${ZEND_API}",
    "zend_extension_api": "4${ZEND_API}",
    "zts": false,
    "builtin_extensions": ${BUILTIN_JSON},
    "included_shared_extensions": ${INCLUDED_EXT_JSON}
  },
  "shared_libraries": ${SHARED_LIBS_JSON},
  "builtin_extensions": ${BUILTIN_JSON},
  "included_shared_extensions": ${INCLUDED_EXT_JSON},
  "install_layout": {
    "cli_path": "bin/php",
    "fpm_path": "sbin/php-fpm",
    "phpize_path": "bin/phpize",
    "php_config_path": "bin/php-config",
    "extension_dir_rel": "extensions"
  },
  "install_instructions": "Extract under /opt/epicpanel/runtimes/php/${SERIES} with RPATH=\$ORIGIN/../lib and configure epicpanel-php-${SERIES}-fpm systemd pools.",
  "artifact": {
    "path": "v1/php/${SERIES}/${TARGET}/${BUILD_ID}/${ARCHIVE_NAME}",
    "url": "${ARTIFACT_URL:-${DOWNLOAD_BASE_URL:+${DOWNLOAD_BASE_URL%/}/v1/php/${SERIES}/${TARGET}/${BUILD_ID}/${ARCHIVE_NAME}}}",
    "filename": "${ARCHIVE_NAME}",
    "format": "tar.zst",
    "size_bytes": ${ARCHIVE_SIZE},
    "sha256": "${ARCHIVE_SHA256}"
  },
  "sbom": {
    "path": "v1/php/${SERIES}/${TARGET}/${BUILD_ID}/php-${RELEASE_VERSION}-${TARGET}.sbom.spdx.json",
    "filename": "php-${RELEASE_VERSION}-${TARGET}.sbom.spdx.json",
    "format": "json",
    "size_bytes": ${SBOM_SIZE},
    "sha256": "${SBOM_SHA256}"
  },
  "build_metadata": {
    "built_at": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
    "builder_image": "${BUILDER_IMAGE:-epicpanel/php-builder}",
    "source_url": "${SOURCE_URL}",
    "source_sha256": "${SOURCE_SHA}",
    "configure_flags": ${CFG_FLAGS_JSON},
    "compiler": "$(gcc --version | head -n1)"
  },
  "security": {
    "status": "${SECURITY_STATUS}",
    "eol_date": "${EOL_DATE}"
  }
}
EOF

echo "Packaged ${ARCHIVE_PATH} (sha256=${ARCHIVE_SHA256}, size=${ARCHIVE_SIZE})"
