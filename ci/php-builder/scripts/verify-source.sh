#!/usr/bin/env bash
set -euo pipefail

# Usage: verify-source.sh <version> <source_url> <workdir> [expected_sha256]
VERSION="${1:?php release version required}"
SOURCE_URL="${2:?source url required}"
WORKDIR="${3:-/build/src}"
EXPECTED_SHA256="${4:-}"

mkdir -p "${WORKDIR}"
TARBALL="${WORKDIR}/php-${VERSION}.tar.xz"
ASC_FILE="${TARBALL}.asc"

if [[ ! -f "${TARBALL}" ]]; then
  curl -fsSL --retry 3 --retry-delay 2 -o "${TARBALL}" "${SOURCE_URL}"
fi

ACTUAL_SHA256="$(sha256sum "${TARBALL}" | awk '{print $1}')"
if [[ -n "${EXPECTED_SHA256}" ]]; then
  if [[ "${ACTUAL_SHA256}" != "${EXPECTED_SHA256}" ]]; then
    echo "FATAL: SHA-256 mismatch for ${TARBALL}: expected ${EXPECTED_SHA256}, got ${ACTUAL_SHA256}" >&2
    exit 1
  fi
  echo "Verified SHA-256 checksum for php-${VERSION}: ${ACTUAL_SHA256}"
fi

if [[ -n "${PHP_GPG_FINGERPRINTS:-}" ]]; then
  GNUPGHOME="$(mktemp -d)"
  export GNUPGHOME
  trap 'rm -rf "${GNUPGHOME}"' EXIT
  curl -fsSL --retry 3 -o "${ASC_FILE}" "${SOURCE_URL}.asc"
  for fp in ${PHP_GPG_FINGERPRINTS}; do
    gpg --batch --keyserver hkps://keys.openpgp.org --recv-keys "${fp}" || \
      gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys "${fp}"
  done
  gpg --batch --verify "${ASC_FILE}" "${TARBALL}"
  echo "Verified OpenPGP signature for php-${VERSION}"
fi

rm -rf "${WORKDIR}/php-${VERSION}"
tar -xf "${TARBALL}" -C "${WORKDIR}"
echo "${ACTUAL_SHA256}" > "${WORKDIR}/php-${VERSION}.sha256"
