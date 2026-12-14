#!/usr/bin/env bash
set -euo pipefail

[[ "${MARIADB_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "MARIADB_VERSION must be an x.y.z version" >&2
    exit 2
}
[[ "${MARIADB_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || {
    echo "MARIADB_SHA256 must be the official source SHA-256" >&2
    exit 2
}
[[ "${TARGET_OS:-}" =~ ^[a-z0-9.-]+$ ]] || { echo "TARGET_OS is invalid" >&2; exit 2; }
[[ "${TARGET_ARCH:-}" == amd64 || "${TARGET_ARCH:-}" == arm64 ]] || {
    echo "TARGET_ARCH must be amd64 or arm64" >&2
    exit 2
}
target_os="${TARGET_OS}"
target_arch="${TARGET_ARCH}"
# GNU Make appends $(TARGET_ARCH) to compiler invocations in implicit rules.
unset TARGET_OS TARGET_ARCH

work_dir="${WORK_DIR:-/work}"
scratch_dir="$(mktemp -d /tmp/ep-mdb-build.XXXXXX)"
chmod 0755 "${scratch_dir}"
trap 'rm -rf "${scratch_dir}"' EXIT
source_tar="${work_dir}/mariadb-${MARIADB_VERSION}.tar.gz"
src_root="${scratch_dir}/mariadb-src"
build_dir="${scratch_dir}/mariadb-build"
stage_dir="${scratch_dir}/mariadb-stage"
artifact_root="${scratch_dir}/artifact-root"
output_dir="${work_dir}/out"

prefix="/opt/epicpanel/runtimes/mariadb/current"
configure_flags=(
    "-DCMAKE_BUILD_TYPE=Release"
    "-DCMAKE_INSTALL_PREFIX=${prefix}"
    "-DINSTALL_BINDIR=bin"
    "-DINSTALL_SBINDIR=bin"
    "-DINSTALL_SCRIPTDIR=bin"
    "-DINSTALL_LIBDIR=lib"
    "-DINSTALL_PLUGINDIR=lib/plugin"
    "-DINSTALL_SHAREDIR=share"
    "-DINSTALL_MYSQLSHAREDIR=share"
    "-DINSTALL_SYSCONFDIR=/opt/epicpanel/config/mariadb"
    "-DWITH_SSL=system"
    "-DWITH_ZLIB=system"
    "-DWITH_PCRE=system"
    "-DWITH_UNIT_TESTS=OFF"
    "-DWITH_EMBEDDED_SERVER=OFF"
    "-DCONC_WITH_UNITTEST=OFF"
    "-DWITH_WSREP=OFF"
    "-DWITH_SYSTEMD=no"
    "-DPLUGIN_AUTH_SOCKET=STATIC"
    "-DPLUGIN_ROCKSDB=NO"
    "-DPLUGIN_MROONGA=NO"
    "-DPLUGIN_SPIDER=NO"
    "-DPLUGIN_TOKUDB=NO"
    "-DPLUGIN_CONNECT=NO"
    "-DPLUGIN_OQGRAPH=NO"
    "-DPLUGIN_COLUMNSTORE=NO"
    "-DPLUGIN_S3=NO"
    "-DPLUGIN_GSSAPI=NO"
    "-DPLUGIN_AUTH_PAM=NO"
    "-DPLUGIN_AUTH_PAM_V1=NO"
    "-DPLUGIN_CRACKLIB_PASSWORD_CHECK=NO"
)

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq \
            build-essential ca-certificates curl cmake bison flex pkg-config \
            libssl-dev zlib1g-dev libncurses-dev libpcre2-dev libaio-dev \
            libxml2-dev liblz4-dev libzstd-dev libfmt-dev patchelf python3 \
            tar gzip xz-utils perl unzip
        apt-get install -y -qq liburing-dev >/dev/null 2>&1 || true
        ;;
    rocky|almalinux)
        dnf install -y dnf-plugins-core epel-release
        dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
        dnf install -y \
            gcc gcc-c++ make cmake bison flex pkgconfig \
            openssl-devel zlib-devel ncurses-devel pcre2-devel libaio-devel \
            libxml2-devel lz4-devel libzstd-devel libxcrypt-devel patchelf \
            python3 tar gzip xz perl unzip binutils
        dnf install -y fmt-devel liburing-devel >/dev/null 2>&1 || true
        ;;
    amzn)
        dnf install -y \
            gcc gcc-c++ make cmake bison flex pkgconfig \
            openssl-devel zlib-devel ncurses-devel pcre2-devel libaio-devel \
            libxml2-devel lz4-devel libzstd-devel libxcrypt-devel patchelf \
            python3 tar gzip xz perl unzip binutils
        dnf install -y fmt-devel liburing-devel >/dev/null 2>&1 || true
        ;;
    *)
        echo "Unsupported MariaDB build image $(. /etc/os-release; printf '%s' "${ID}")" >&2
        exit 2
        ;;
esac

printf '%s  %s\n' "${MARIADB_SHA256,,}" "${source_tar}" | sha256sum --check --status

rm -rf "${src_root}" "${build_dir}" "${stage_dir}" "${artifact_root}"
mkdir -p "${src_root}" "${build_dir}" "${stage_dir}" "${artifact_root}/bin" "${artifact_root}/lib/plugin" "${artifact_root}/share" "${output_dir}"

tar --no-same-owner --strip-components=1 -xzf "${source_tar}" -C "${src_root}"

# MariaDB's internal header preprocessor diff (abi_check) breaks across differing distro GCC/glibc headers.
if [[ -f "${src_root}/cmake/abi_check.cmake" ]]; then
    sed -i -E 's/SET[[:space:]]*\([[:space:]]*RUN_ABI_CHECK[[:space:]]+1[[:space:]]*\)/SET(RUN_ABI_CHECK 0)/gi' "${src_root}/cmake/abi_check.cmake"
fi
if [[ -f "${src_root}/cmake/do_abi_check.cmake" ]]; then
    sed -i '1i return()' "${src_root}/cmake/do_abi_check.cmake"
fi

# Limit C++ concurrency based on available RAM (~1.6 GB/job + 1.5 GB reserve) to prevent OOM on smaller runners.
export CFLAGS="-O2 -g0 -pipe"
export CXXFLAGS="-O2 -g0 -pipe"
avail_kb="$(awk '/MemAvailable:/ {print $2; exit} /MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 3145728)"
cpus="$(nproc)"
mem_jobs=$(( (avail_kb > 1500000 ? avail_kb - 1500000 : 1600000) / 1600000 ))
(( mem_jobs < 1 )) && mem_jobs=1
build_jobs=$(( cpus < mem_jobs ? cpus : mem_jobs ))

cmake -S "${src_root}" -B "${build_dir}" "${configure_flags[@]}" \
    "-DCMAKE_C_FLAGS_RELEASE=-O2 -g0 -DNDEBUG" \
    "-DCMAKE_CXX_FLAGS_RELEASE=-O2 -g0 -DNDEBUG"
cmake --build "${build_dir}" -j"${build_jobs}"
DESTDIR="${stage_dir}" cmake --install "${build_dir}"

installed_prefix="${stage_dir}${prefix}"
[[ -x "${installed_prefix}/bin/mariadbd" ]] || { echo "Missing compiled mariadbd binary" >&2; exit 1; }
[[ -x "${installed_prefix}/bin/mariadb" ]] || { echo "Missing compiled mariadb client" >&2; exit 1; }
[[ -x "${installed_prefix}/bin/mariadb-dump" ]] || { echo "Missing compiled mariadb-dump binary" >&2; exit 1; }
[[ -f "${installed_prefix}/bin/mariadb-install-db" ]] || { echo "Missing mariadb-install-db helper" >&2; exit 1; }

# Stage concrete executables (no symlinks), plugin modules, required SQL/charset/errmsg assets,
# and bundled non-base shared libraries with relative $ORIGIN RPATHs.
python3 - "${installed_prefix}" "${artifact_root}" <<'PY'
import os
import re
import shutil
import subprocess
import sys

src_prefix, art_root = sys.argv[1:3]
src_bin = os.path.join(src_prefix, "bin")
src_lib = os.path.join(src_prefix, "lib")
src_share = os.path.join(src_prefix, "share")
dest_bin = os.path.join(art_root, "bin")
dest_lib = os.path.join(art_root, "lib")
dest_share = os.path.join(art_root, "share")

keep_bins = {
    "mariadbd",
    "mariadb",
    "mariadb-dump",
    "mariadb-admin",
    "mariadb-check",
    "mariadb-upgrade",
    "mariadb-install-db",
    "mariadb-secure-installation",
    "mariadb-binlog",
    "mariadb-show",
    "mariadb-import",
    "my_print_defaults",
    "resolveip",
    "aria_chk",
}
base_prefixes = (
    "linux-vdso.so",
    "ld-linux",
    "libc.so.",
    "libm.so.",
    "libpthread.so.",
    "librt.so.",
    "libdl.so.",
    "libcrypt.so.",
    "libresolv.so.",
    "libssl.so.",
    "libcrypto.so.",
    "libz.so.",
    "libgcc_s.so.",
    "libstdc++.so.",
)

def is_elf(path):
    with open(path, "rb") as fh:
        return fh.read(4) == b"\x7fELF"

def strip_if_elf(path):
    if is_elf(path):
        subprocess.run(["strip", "--strip-unneeded", path], check=False)

targets = []
for name in sorted(keep_bins):
    cand = os.path.join(src_bin, name)
    if not os.path.exists(cand):
        continue
    real = os.path.realpath(cand)
    if not os.path.isfile(real):
        continue
    dst = os.path.join(dest_bin, name)
    shutil.copy2(real, dst)
    os.chmod(dst, 0o755)
    strip_if_elf(dst)
    if is_elf(dst):
        targets.append(dst)

# Copy non-test plugin shared libraries (auth, functions, lightweight engines).
src_plugin_dir = os.path.join(src_lib, "plugin")
dest_plugin_dir = os.path.join(dest_lib, "plugin")
if os.path.isdir(src_plugin_dir):
    for fn in sorted(os.listdir(src_plugin_dir)):
        if not fn.endswith(".so"):
            continue
        if "test" in fn or fn.startswith(("debug_", "qa_", "adt_null")):
            continue
        real = os.path.realpath(os.path.join(src_plugin_dir, fn))
        if not os.path.isfile(real):
            continue
        dst = os.path.join(dest_plugin_dir, fn)
        shutil.copy2(real, dst)
        os.chmod(dst, 0o755)
        strip_if_elf(dst)
        if is_elf(dst):
            targets.append(dst)

# Copy MariaDB runtime share files (system table SQL scripts, charsets, error messages), excluding docs/man/tests.
for dirpath, dirnames, filenames in os.walk(src_share, followlinks=True):
    rel_dir = os.path.relpath(dirpath, src_share)
    if rel_dir in ("man", "doc", "mysql-test", "sql-bench") or rel_dir.startswith(("man" + os.sep, "doc" + os.sep, "mysql-test" + os.sep, "sql-bench" + os.sep)):
        dirnames[:] = []
        continue
    dirnames[:] = [d for d in dirnames if d not in ("man", "doc", "mysql-test", "sql-bench")]
    out_dir = dest_share if rel_dir == "." else os.path.join(dest_share, rel_dir)
    os.makedirs(out_dir, exist_ok=True)
    for fn in sorted(filenames):
        real = os.path.realpath(os.path.join(dirpath, fn))
        if not os.path.isfile(real):
            continue
        dst = os.path.join(out_dir, fn)
        shutil.copy2(real, dst)
        os.chmod(dst, 0o644)

def is_base(soname):
    return any(soname.startswith(p) for p in base_prefixes)

seen = {}
queue = list(targets)
env = os.environ.copy()
env["LD_LIBRARY_PATH"] = f"{src_lib}:{src_plugin_dir}"

while queue:
    elf = queue.pop(0)
    out = subprocess.check_output(["ldd", elf], env=env, text=True)
    for line in out.splitlines():
        m = re.match(r"^\s*(\S+)\s+=>\s+(\S+)\s+\(", line)
        if not m:
            continue
        soname, resolved = m.groups()
        if resolved == "not":
            raise SystemExit(f"missing shared library {soname} referenced by {elf}")
        if is_base(soname) or soname in seen:
            continue
        real = os.path.realpath(resolved)
        dst = os.path.join(dest_lib, soname)
        shutil.copy2(real, dst)
        os.chmod(dst, 0o755)
        seen[soname] = dst
        queue.append(dst)

for elf in targets + list(seen.values()):
    rel = os.path.relpath(dest_lib, os.path.dirname(elf))
    rpath = "$ORIGIN" if rel == "." else f"$ORIGIN/{rel}"
    subprocess.check_call(["patchelf", "--set-rpath", rpath, elf])
PY

find "${artifact_root}" -type d -exec chmod 0755 {} +

if [[ -n "$(find "${artifact_root}" -type l)" ]]; then
    echo "Symlinks are forbidden in managed MariaDB archives" >&2
    exit 1
fi

for check_bin in mariadbd mariadb mariadb-dump mariadb-admin my_print_defaults; do
    ldd_out="$(env -u LD_LIBRARY_PATH ldd "${artifact_root}/bin/${check_bin}")"
    if grep -Fq 'not found' <<<"${ldd_out}"; then
        echo "MariaDB binary ${check_bin} has missing dynamic dependencies:" >&2
        printf '%s\n' "${ldd_out}" >&2
        exit 1
    fi
done

total_bytes="$(du -sb "${artifact_root}" | awk '{print $1}')"
total_files="$(find "${artifact_root}" | wc -l)"
if (( total_bytes > 900000000 )) || (( total_files > 40000 )); then
    echo "MariaDB archive exceeds safety budget: bytes=${total_bytes} files=${total_files}" >&2
    exit 1
fi

"${artifact_root}/bin/mariadbd" --version | grep -Fq "${MARIADB_VERSION}-MariaDB" || {
    echo "Unexpected mariadbd version output: $("${artifact_root}/bin/mariadbd" --version)" >&2
    exit 1
}
"${artifact_root}/bin/mariadb" --version | grep -Fq "MariaDB" || {
    echo "Unexpected mariadb client output: $("${artifact_root}/bin/mariadb" --version)" >&2
    exit 1
}
"${artifact_root}/bin/mariadb-dump" --version | grep -Fq "MariaDB" || {
    echo "Unexpected mariadb-dump output: $("${artifact_root}/bin/mariadb-dump" --version)" >&2
    exit 1
}

# Smoke-test data directory initialization with mariadb-install-db right inside the build container.
smoke_data="/tmp/ep-mdb-build-smoke-$$"
rm -rf "${smoke_data}"
mkdir -p "${smoke_data}"
chmod a+rx "${artifact_root}" "${artifact_root}/bin" "${artifact_root}/lib" "${artifact_root}/share"
"${artifact_root}/bin/mariadb-install-db" \
    --no-defaults \
    --user=nobody \
    --basedir="${artifact_root}" \
    --datadir="${smoke_data}" \
    --auth-root-authentication-method=normal >/dev/null
[[ -d "${smoke_data}/mysql" ]] || { echo "mariadb-install-db smoke test failed" >&2; exit 1; }
rm -rf "${smoke_data}"

os_id="$(. /etc/os-release; printf '%s' "${ID}")"
case "${os_id}" in
    ubuntu|debian)
        if [[ "${target_os}" == "debian-13" || "${target_os}" == "ubuntu-24.04" ]]; then
            deps='["libc6","libssl3t64","zlib1g"]'
        else
            deps='["libc6","libssl3","zlib1g"]'
        fi
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
    amzn|rocky|almalinux)
        deps='["glibc","openssl-libs","zlib"]'
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
esac
build_image="${BUILD_IMAGE:-unknown}"
compiler="$(cc --version | head -n1)"
python3 - "${artifact_root}/build.json" "${MARIADB_VERSION}" "${target_os}" "${target_arch}" "${MARIADB_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
modules = ["innodb", "aria", "unix_socket", "openssl", "pcre2", "zlib"]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://archive.mariadb.org/mariadb-{version}/source/mariadb-{version}.tar.gz",
        "source_sha256": source_hash,
        "builder_image": image,
        "compiler": compiler,
        "configure_flags": flags,
        "modules": modules,
        "required_dependencies": json.loads(deps),
        "libc_family": "glibc",
        "minimum_libc_version": libc,
    }, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY

archive="${output_dir}/epicpanel-mariadb-${MARIADB_VERSION}-${target_os}-${target_arch}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-mariadb-${MARIADB_VERSION}-${target_os}-${target_arch}.build.json"
rm -f "${artifact_root}/build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
if [[ -n "${HOST_UID:-}" && -n "${HOST_GID:-}" ]]; then
    chown -R "${HOST_UID}:${HOST_GID}" "${output_dir}" 2>/dev/null || true
fi
echo "Built ${archive} (${target_os}/${target_arch})"
