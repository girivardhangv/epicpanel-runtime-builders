#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?exact Go release version required (e.g. 1.27.5)}"
TARGET="${2:?target required (linux-x86_64-glibc234 or linux-aarch64-glibc234)}"
OUT_DIR="${3:-/build/out}"

[[ "${VERSION}" =~ ^1\.[0-9]+\.[0-9]+([a-zA-Z0-9.-]+)?$ ]] || {
  echo "invalid exact Go version: ${VERSION}" >&2
  exit 2
}

case "${TARGET}" in
  linux-x86_64-glibc234) ARCH=amd64; MACHINE=x86_64 ;;
  linux-aarch64-glibc234) ARCH=arm64; MACHINE=aarch64 ;;
  *) echo "unsupported Go build target: ${TARGET}" >&2; exit 2 ;;
esac

SERIES="$(printf '%s' "${VERSION}" | cut -d. -f1,2)"
BUILD_ID="${VERSION}-${GITHUB_RUN_NUMBER:-local}.1"
UPSTREAM_FILENAME="go${VERSION}.linux-${ARCH}.tar.gz"
SOURCE_URL="https://go.dev/dl/${UPSTREAM_FILENAME}"
OUT_PATH="${OUT_DIR}/runtimes/v1/golang/${SERIES}/${TARGET}/${BUILD_ID}"
ARCHIVE="golang-v${VERSION}-linux-${ARCH}.tar.zst"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${OUT_PATH}" "${OUT_DIR}"

# Fetch official checksum metadata from go.dev and confirm against optional pinned input.
curl -fsSL --retry 5 --retry-all-errors "https://go.dev/dl/?mode=json&include=all" -o "${WORK}/go-dl.json"
official_sha="$(python3 - "${WORK}/go-dl.json" "${UPSTREAM_FILENAME}" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
fname = sys.argv[2]
for rel in data:
    for f in rel.get("files", []):
        if f.get("filename") == fname and f.get("sha256"):
            print(f["sha256"].lower().strip())
            raise SystemExit(0)
raise SystemExit(f"official SHA-256 not found for {fname} in go.dev/dl/?mode=json&include=all")
PY
)"

if [[ -n "${EXPECTED_SOURCE_SHA256:-}" && "${official_sha,,}" != "${EXPECTED_SOURCE_SHA256,,}" ]]; then
  echo "Official go.dev SHA-256 (${official_sha}) does not match EXPECTED_SOURCE_SHA256 (${EXPECTED_SOURCE_SHA256})" >&2
  exit 1
fi

curl -fL --retry 5 --retry-all-errors --retry-delay 2 "${SOURCE_URL}" -o "${WORK}/${UPSTREAM_FILENAME}"
printf '%s  %s\n' "${official_sha}" "${WORK}/${UPSTREAM_FILENAME}" | sha256sum --check --status

mkdir -p "${WORK}/extract"
tar -xzf "${WORK}/${UPSTREAM_FILENAME}" -C "${WORK}/extract"
GO_ROOT="${WORK}/extract/go"
test -x "${GO_ROOT}/bin/go"
test -x "${GO_ROOT}/bin/gofmt"

"${GO_ROOT}/bin/go" version | grep -Fq "go version go${VERSION} linux/${ARCH}"
"${GO_ROOT}/bin/gofmt" -h >/dev/null 2>&1 || true

SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(find "${GO_ROOT}" -type f -printf '%T@\n' | sort -n | sed -n '1s/\..*//p')}"
[[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]] || SOURCE_DATE_EPOCH=1765000000

tar --sort=name --mtime="@${SOURCE_DATE_EPOCH}" --owner=0 --group=0 --numeric-owner \
  -C "${GO_ROOT}" -cf - . | zstd -19 -T0 -o "${OUT_PATH}/${ARCHIVE}"
archive_sha="$(sha256sum "${OUT_PATH}/${ARCHIVE}" | awk '{print $1}')"
archive_size="$(stat -c%s "${OUT_PATH}/${ARCHIVE}")"
revision="${GITHUB_RUN_NUMBER:-1}"

printf '%s  %s\n' "${archive_sha}" "${ARCHIVE}" > "${OUT_PATH}/${ARCHIVE}.sha256"
cp -f "${OUT_PATH}/${ARCHIVE}" "${OUT_DIR}/${ARCHIVE}"
cp -f "${OUT_PATH}/${ARCHIVE}.sha256" "${OUT_DIR}/${ARCHIVE}.sha256"

built_at="$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
cpu_baseline="x86-64"
if [[ "${MACHINE}" == "aarch64" ]]; then
  cpu_baseline="armv8-a"
fi

cat > "${OUT_PATH}/runtime.unsigned.json" <<EOF
{
  "schema_version": 1,
  "runtime_type": "golang",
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
    "cpu_baseline": "${cpu_baseline}"
  },
  "shared_libraries": [],
  "install_layout": {
    "cli_path": "bin/go",
    "gofmt_path": "bin/gofmt"
  },
  "artifact": {
    "path": "v1/golang/${SERIES}/${TARGET}/${BUILD_ID}/${ARCHIVE}",
    "filename": "${ARCHIVE}",
    "format": "tar.zst",
    "size_bytes": ${archive_size},
    "sha256": "${archive_sha}"
  },
  "build_metadata": {
    "built_at": "${built_at}",
    "builder_image": "official go.dev release repackaged in clean-room ubuntu:24.04",
    "source_url": "${SOURCE_URL}",
    "source_sha256": "${official_sha}",
    "configure_flags": [],
    "compiler": "go${VERSION}"
  },
  "security": {
    "status": "${SECURITY_STATUS:-active}",
    "eol_date": "${EOL_DATE:-}"
  }
}
EOF

cp -f "${OUT_PATH}/runtime.unsigned.json" "${OUT_DIR}/golang-${VERSION}-${TARGET}.runtime.unsigned.json"
echo "Packaged Go ${VERSION} for ${TARGET}; sha256=${archive_sha}; size=${archive_size}"
