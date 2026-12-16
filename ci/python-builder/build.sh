#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:?exact CPython release version required (e.g. 3.14.11)}"
TARGET="${2:?target required (linux-x86_64-glibc234 or linux-aarch64-glibc234)}"
OUT_DIR="${3:-/build/out}"

[[ "${VERSION}" =~ ^3\.[0-9]+\.[0-9]+([a-zA-Z0-9.-]+)?$ ]] || {
  echo "invalid exact Python version: ${VERSION}" >&2
  exit 2
}

case "${TARGET}" in
  linux-x86_64-glibc234) ARCH=amd64; MACHINE=x86_64; CFLAGS="-O2 -pipe -march=x86-64 -mtune=generic" ;;
  linux-aarch64-glibc234) ARCH=arm64; MACHINE=aarch64; CFLAGS="-O2 -pipe -march=armv8-a" ;;
  *) echo "unsupported Python build target: ${TARGET}" >&2; exit 2 ;;
esac

SERIES="$(printf '%s' "${VERSION}" | cut -d. -f1,2)"
BUILD_ID="${VERSION}-${GITHUB_RUN_NUMBER:-local}.1"
SOURCE_ARCHIVE="Python-${VERSION}.tar.xz"
SOURCE_URL="https://www.python.org/ftp/python/${VERSION}/${SOURCE_ARCHIVE}"
SRC_ROOT="/build/src"
SOURCE_DIR="${SRC_ROOT}/Python-${VERSION}"
STAGE="/build/stage"
PREFIX="${STAGE}/opt/epicpanel/runtime"
OUT_PATH="${OUT_DIR}/runtimes/v1/python/${SERIES}/${TARGET}/${BUILD_ID}"
ARCHIVE="python-v${VERSION}-linux-${ARCH}.tar.zst"

mkdir -p "${SRC_ROOT}" "${PREFIX}" "${OUT_PATH}" "${OUT_DIR}"
trap 'rm -rf "${SRC_ROOT}" "${STAGE}"' EXIT

if [[ -n "${PREFETCHED_SOURCE:-}" && -f "${PREFETCHED_SOURCE}" ]]; then
  cp -f "${PREFETCHED_SOURCE}" "${SRC_ROOT}/${SOURCE_ARCHIVE}"
else
  curl -fL --retry 5 --retry-all-errors --retry-delay 2 -o "${SRC_ROOT}/${SOURCE_ARCHIVE}" "${SOURCE_URL}"
fi

SOURCE_SHA256="$(sha256sum "${SRC_ROOT}/${SOURCE_ARCHIVE}" | awk '{print $1}')"
if [[ -n "${EXPECTED_SOURCE_SHA256:-}" ]]; then
  if [[ "${SOURCE_SHA256,,}" != "${EXPECTED_SOURCE_SHA256,,}" ]]; then
    echo "Python source SHA-256 mismatch: expected ${EXPECTED_SOURCE_SHA256}, got ${SOURCE_SHA256}" >&2
    exit 1
  fi
fi

tar -xJf "${SRC_ROOT}/${SOURCE_ARCHIVE}" -C "${SRC_ROOT}"

SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-$(find "${SOURCE_DIR}" -type f -printf '%T@\n' | sort -n | sed -n '1s/\..*//p')}"
[[ "${SOURCE_DATE_EPOCH}" =~ ^[0-9]+$ ]] || SOURCE_DATE_EPOCH=1765000000
export CFLAGS SOURCE_DATE_EPOCH

CONFIGURE_FLAGS=(
  "--prefix=/opt/epicpanel/runtime"
  "--enable-shared"
  "--enable-ipv6"
  "--enable-loadable-sqlite-extensions"
  "--with-ensurepip=install"
  "--with-system-expat"
  "--with-system-ffi"
  "--with-openssl=/usr"
)

cd "${SOURCE_DIR}"
# shellcheck disable=SC2016
./configure "${CONFIGURE_FLAGS[@]}" LDFLAGS="-Wl,-rpath,'\$\$ORIGIN/../lib'"
make -j"$(nproc)"
make install DESTDIR="${STAGE}"

# Ensure canonical symlinks exist inside the runtime prefix.
ln -sf "python${SERIES}" "${PREFIX}/bin/python3"
ln -sf "python3" "${PREFIX}/bin/python"
if [[ -x "${PREFIX}/bin/pip${SERIES}" && ! -e "${PREFIX}/bin/pip3" ]]; then
  ln -sf "pip${SERIES}" "${PREFIX}/bin/pip3"
fi
if [[ -x "${PREFIX}/bin/pip3" ]]; then
  ln -sf "pip3" "${PREFIX}/bin/pip"
fi

# Strip debug symbols where safe to keep the runtime archive compact.
find "${PREFIX}/bin" "${PREFIX}/lib" -maxdepth 4 -type f -name '*.so*' -exec strip --strip-unneeded {} + 2>/dev/null || true
strip --strip-unneeded "${PREFIX}/bin/python${SERIES}" 2>/dev/null || true

# Bundle every non-glibc shared library dependency privately under ${PREFIX}/lib
# and rewrite RPATHs to $ORIGIN-relative paths so the archive is portable across
# Ubuntu 22.04+, Debian 12+, Rocky Linux 9+, AlmaLinux 9+, and Amazon Linux 2023.
shared_libraries_json="$(python3 - "${PREFIX}" "${SERIES}" <<'PY'
import json
import os
import re
import shutil
import subprocess
import sys

prefix, series = sys.argv[1], sys.argv[2]
lib_dir = os.path.join(prefix, "lib")
dynload_dir = os.path.join(lib_dir, f"python{series}", "lib-dynload")
py_bin = os.path.join(prefix, "bin", f"python{series}")

system_prefixes = (
    "linux-vdso.so",
    "linux-gate.so",
    "ld-linux",
    "libc.so.",
    "libm.so.",
    "libdl.so.",
    "libpthread.so.",
    "librt.so.",
    "libresolv.so.",
    "libutil.so.",
    "libnsl.so.",
    "libanl.so.",
)

def is_system_lib(soname: str) -> bool:
    return any(soname.startswith(p) for p in system_prefixes)

def parse_ldd(path: str):
    env = os.environ.copy()
    env.pop("LD_LIBRARY_PATH", None)
    env["LD_LIBRARY_PATH"] = lib_dir
    out = subprocess.check_output(["ldd", path], env=env, text=True, stderr=subprocess.STDOUT)
    deps = []
    for line in out.splitlines():
        m = re.match(r"\s*(\S+)\s+=>\s+(\S+)", line)
        if m:
            soname, resolved = m.groups()
            if resolved == "not":
                raise SystemExit(f"unresolved dependency {soname} in {path}:\n{out}")
            deps.append((soname, resolved))
        else:
            m2 = re.match(r"\s*(\S+)\s+\((?:0x[0-9a-fA-F]+)\)", line)
            if m2:
                soname = m2.group(1)
                if not soname.startswith("linux-vdso"):
                    deps.append((soname, ""))
    return deps

targets = [py_bin]
for entry in sorted(os.listdir(lib_dir)):
    full = os.path.join(lib_dir, entry)
    if entry.startswith(f"libpython{series}.so") and os.path.isfile(full):
        targets.append(full)
if os.path.isdir(dynload_dir):
    for entry in sorted(os.listdir(dynload_dir)):
        if entry.endswith(".so"):
            targets.append(os.path.join(dynload_dir, entry))

queue = list(targets)
visited = set()
bundled = {}
recorded = {}

while queue:
    item = queue.pop(0)
    if item in visited or not os.path.isfile(item):
        continue
    visited.add(item)
    for soname, resolved in parse_ldd(item):
        if is_system_lib(soname):
            recorded[soname] = {"soname": soname, "source": "system"}
            continue
        if resolved and not os.path.realpath(resolved).startswith(os.path.realpath(prefix)):
            dest = os.path.join(lib_dir, soname)
            if not os.path.exists(dest):
                shutil.copy2(os.path.realpath(resolved), dest)
                os.chmod(dest, 0o755)
                bundled[soname] = dest
                queue.append(dest)
            recorded[soname] = {"soname": soname, "source": "bundled_private"}
        elif resolved:
            recorded[soname] = {"soname": soname, "source": "bundled_private"}

# Rewrite RPATHs to $ORIGIN-relative locations.
subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN/../lib", py_bin])
for entry in sorted(os.listdir(lib_dir)):
    full = os.path.join(lib_dir, entry)
    if os.path.isfile(full) and not os.path.islink(full) and ".so" in entry:
        subprocess.run(["patchelf", "--set-rpath", "$ORIGIN", full], check=False)
if os.path.isdir(dynload_dir):
    for entry in sorted(os.listdir(dynload_dir)):
        if entry.endswith(".so"):
            subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN/../..", os.path.join(dynload_dir, entry)])

print(json.dumps([recorded[k] for k in sorted(recorded)]))
PY
)"

# Install a minimal sitecustomize.py so bundled OpenSSL discovers host OS CA
# certificate bundles across Debian/Ubuntu, RHEL/Rocky/Alma/Amazon, and Alpine
# unless the operator explicitly sets SSL_CERT_FILE / SSL_CERT_DIR.
cat > "${PREFIX}/lib/python${SERIES}/sitecustomize.py" <<'PY'
import os

if "SSL_CERT_FILE" not in os.environ:
    for _cand in (
        "/etc/ssl/certs/ca-certificates.crt",
        "/etc/pki/tls/certs/ca-bundle.crt",
        "/etc/ssl/ca-bundle.pem",
        "/etc/ssl/cert.pem",
    ):
        if os.path.isfile(_cand):
            os.environ["SSL_CERT_FILE"] = _cand
            break

if "SSL_CERT_DIR" not in os.environ:
    for _cand in ("/etc/ssl/certs", "/etc/pki/tls/certs"):
        if os.path.isdir(_cand):
            os.environ["SSL_CERT_DIR"] = _cand
            break
PY

# Rewrite hardcoded prefix shebangs in bin/* scripts (e.g. pip3) into portable
# POSIX exec wrappers so the archive works regardless of install path.
python3 - "${PREFIX}/bin" "${SERIES}" <<'PY'
import os
import sys

bin_dir, series = sys.argv[1], sys.argv[2]
wrapper = (
    "#!/bin/sh\n"
    f"'''exec' \"$(dirname -- \"$(readlink -f -- \"$0\")\")/python{series}\" \"$0\" \"$@\"\n"
    "' '''\n"
)
for name in sorted(os.listdir(bin_dir)):
    path = os.path.join(bin_dir, name)
    if os.path.islink(path) or not os.path.isfile(path):
        continue
    with open(path, "rb") as fh:
        data = fh.read()
    if data.startswith(b"#!/opt/epicpanel/runtime/bin/python"):
        idx = data.find(b"\n")
        if idx != -1:
            updated = wrapper.encode("utf-8") + data[idx + 1:]
            with open(path, "wb") as fh:
                fh.write(updated)
            os.chmod(path, 0o755)
PY

cp "${SOURCE_DIR}/LICENSE" "${PREFIX}/LICENSE"

# Remove large test suite trees to keep runtime tarballs slim for hosting servers.
rm -rf "${PREFIX}/lib/python${SERIES}/test" "${PREFIX}/lib/python${SERIES}/idlelib" "${PREFIX}/lib/python${SERIES}/tkinter" "${PREFIX}/lib/python${SERIES}/turtledemo"

# Build-host verification before archiving.
"${PREFIX}/bin/python3" --version | grep -Fx "Python ${VERSION}"
"${PREFIX}/bin/python3" -m pip --version
"${PREFIX}/bin/python3" -c 'import ssl, sqlite3, ctypes, zlib, bz2, lzma, json, hashlib, xml.etree.ElementTree, uuid, readline; print("stdlib OK")'
env -u LD_LIBRARY_PATH ldd "${PREFIX}/bin/python3" | tee /tmp/py-ldd
if grep -q "not found" /tmp/py-ldd; then
  echo "unresolved dependency in bin/python3" >&2
  exit 1
fi

# Confirm zero unresolved deps across all dynload modules.
for so in "${PREFIX}/lib/python${SERIES}/lib-dynload/"*.so; do
  env -u LD_LIBRARY_PATH ldd "${so}" > /tmp/so-ldd
  if grep -q "not found" /tmp/so-ldd; then
    echo "unresolved dependency in ${so}:" >&2
    cat /tmp/so-ldd >&2
    exit 1
  fi
done
rm -f /tmp/py-ldd /tmp/so-ldd

# Deterministic tar.zst archive.
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH}" --owner=0 --group=0 --numeric-owner \
  -C "${PREFIX}" -cf - . | zstd -19 -T0 -o "${OUT_PATH}/${ARCHIVE}"
archive_sha="$(sha256sum "${OUT_PATH}/${ARCHIVE}" | awk '{print $1}')"
archive_size="$(stat -c%s "${OUT_PATH}/${ARCHIVE}")"
revision="${GITHUB_RUN_NUMBER:-1}"

printf '%s  %s\n' "${archive_sha}" "${ARCHIVE}" > "${OUT_PATH}/${ARCHIVE}.sha256"

# Also copy flat staging artifacts for easy upload from public builder releases.
cp -f "${OUT_PATH}/${ARCHIVE}" "${OUT_DIR}/${ARCHIVE}"
cp -f "${OUT_PATH}/${ARCHIVE}.sha256" "${OUT_DIR}/${ARCHIVE}.sha256"

configure_flags_json="$(python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${CONFIGURE_FLAGS[@]}")"
built_at="$(date -u -d "@${SOURCE_DATE_EPOCH}" +%Y-%m-%dT%H:%M:%SZ)"
cpu_baseline="x86-64"
if [[ "${MACHINE}" == "aarch64" ]]; then
  cpu_baseline="armv8-a"
fi

cat > "${OUT_PATH}/runtime.unsigned.json" <<EOF
{
  "schema_version": 1,
  "runtime_type": "python",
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
    "cpu_baseline": "${cpu_baseline}"
  },
  "shared_libraries": ${shared_libraries_json},
  "install_layout": {
    "cli_path": "bin/python3",
    "pip_path": "bin/pip3"
  },
  "artifact": {
    "path": "v1/python/${SERIES}/${TARGET}/${BUILD_ID}/${ARCHIVE}",
    "filename": "${ARCHIVE}",
    "format": "tar.zst",
    "size_bytes": ${archive_size},
    "sha256": "${archive_sha}"
  },
  "build_metadata": {
    "built_at": "${built_at}",
    "builder_image": "rockylinux:9",
    "source_url": "${SOURCE_URL}",
    "source_sha256": "${SOURCE_SHA256}",
    "configure_flags": ${configure_flags_json},
    "compiler": "$(gcc --version | head -n1)"
  },
  "security": {
    "status": "${SECURITY_STATUS:-active}",
    "eol_date": "${EOL_DATE:-}"
  }
}
EOF

cp -f "${OUT_PATH}/runtime.unsigned.json" "${OUT_DIR}/python-${VERSION}-${TARGET}.runtime.unsigned.json"
echo "Built Python ${VERSION} for ${TARGET}; sha256=${archive_sha}; size=${archive_size}"
