#!/usr/bin/env bash
set -euo pipefail

[[ "${POSTGRESQL_VERSION:-}" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || {
    echo "POSTGRESQL_VERSION must be a valid x.y or x.y.z PostgreSQL version" >&2
    exit 2
}
[[ "${POSTGRESQL_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || {
    echo "POSTGRESQL_SHA256 must be the official source SHA-256" >&2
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
scratch_dir="$(mktemp -d /tmp/ep-pg-build.XXXXXX)"
chmod 0755 "${scratch_dir}"
trap 'rm -rf "${scratch_dir}"' EXIT
source_tar="${work_dir}/postgresql-${POSTGRESQL_VERSION}.tar.bz2"
build_dir="${scratch_dir}/postgresql-build"
stage_dir="${scratch_dir}/postgresql-stage"
artifact_root="${scratch_dir}/artifact-root"
output_dir="${work_dir}/out"

prefix="/opt/epicpanel/runtimes/postgresql/current"
configure_flags=(
    "--prefix=${prefix}"
    "--with-openssl"
    "--with-icu"
    "--with-readline"
    "--with-zlib"
    "--with-lz4"
    "--with-zstd"
    "--with-libxml"
    "--with-uuid=e2fs"
)

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq \
            build-essential ca-certificates curl bzip2 xz-utils tar gzip pkg-config \
            libssl-dev libreadline-dev zlib1g-dev libicu-dev libxml2-dev \
            liblz4-dev libzstd-dev uuid-dev bison flex patchelf python3 perl util-linux
        ;;
    rocky|almalinux)
        dnf install -y dnf-plugins-core epel-release
        dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
        dnf install -y \
            gcc gcc-c++ make pkgconfig tar bzip2 xz gzip \
            openssl-devel readline-devel zlib-devel libicu-devel libxml2-devel \
            lz4-devel libzstd-devel libuuid-devel bison flex patchelf python3 perl util-linux binutils
        ;;
    amzn)
        dnf install -y \
            gcc gcc-c++ make pkgconfig tar bzip2 xz gzip \
            openssl-devel readline-devel zlib-devel libicu-devel libxml2-devel \
            lz4-devel libzstd-devel libuuid-devel bison flex patchelf python3 perl util-linux binutils
        ;;
    *)
        echo "Unsupported PostgreSQL build image $(. /etc/os-release; printf '%s' "${ID}")" >&2
        exit 2
        ;;
esac

printf '%s  %s\n' "${POSTGRESQL_SHA256,,}" "${source_tar}" | sha256sum --check --status

rm -rf "${build_dir}" "${stage_dir}" "${artifact_root}"
mkdir -p "${build_dir}" "${stage_dir}" "${artifact_root}/bin" "${artifact_root}/lib" "${artifact_root}/share" "${output_dir}"

tar --no-same-owner -xjf "${source_tar}" -C "${build_dir}"
src_dir="${build_dir}/postgresql-${POSTGRESQL_VERSION}"
[[ -d "${src_dir}" ]] || { echo "Expected extracted PostgreSQL dir ${src_dir}" >&2; exit 1; }

cd "${src_dir}"
export CFLAGS="-O2 -g0 -pipe"
avail_kb="$(awk '/MemAvailable:/ {print $2; exit} /MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || echo 2097152)"
cpus="$(nproc)"
mem_jobs=$(( (avail_kb > 1000000 ? avail_kb - 1000000 : 700000) / 700000 ))
(( mem_jobs < 1 )) && mem_jobs=1
build_jobs=$(( cpus < mem_jobs ? cpus : mem_jobs ))
./configure "${configure_flags[@]}"
make -j"${build_jobs}"
make -C contrib -j"${build_jobs}"
make install DESTDIR="${stage_dir}"
make -C contrib install DESTDIR="${stage_dir}"

installed_prefix="${stage_dir}${prefix}"
[[ -x "${installed_prefix}/bin/postgres" ]] || { echo "Missing compiled postgres binary" >&2; exit 1; }
[[ -x "${installed_prefix}/bin/initdb" ]] || { echo "Missing compiled initdb binary" >&2; exit 1; }
[[ -x "${installed_prefix}/bin/psql" ]] || { echo "Missing compiled psql binary" >&2; exit 1; }

# Stage concrete executables (skip compiler metadata tools like ecpg/pg_config to keep archives lean),
# loadable extension modules (.so), share assets, and bundled non-base shared libraries without symlinks.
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

skip_bins = {"ecpg", "pg_config"}
skip_shared_prefixes = ("libpq.", "libecpg.", "libecpg_compat.", "libpgtypes.")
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
for name in sorted(os.listdir(src_bin)):
    if name in skip_bins:
        continue
    full = os.path.join(src_bin, name)
    if os.path.islink(full) or not os.path.isfile(full):
        continue
    dst = os.path.join(dest_bin, name)
    shutil.copy2(full, dst)
    os.chmod(dst, 0o755)
    strip_if_elf(dst)
    if is_elf(dst):
        targets.append(dst)

# Copy PostgreSQL extension / conversion shared modules (both lib/*.so and lib/<subdir>/*.so).
for dirpath, _, filenames in os.walk(src_lib):
    rel_dir = os.path.relpath(dirpath, src_lib)
    if rel_dir in ("pkgconfig", "pgxs") or rel_dir.startswith("pgxs" + os.sep):
        continue
    for fn in sorted(filenames):
        if not fn.endswith(".so") or fn.startswith(skip_shared_prefixes):
            continue
        full = os.path.join(dirpath, fn)
        if os.path.islink(full) or not os.path.isfile(full):
            continue
        out_dir = dest_lib if rel_dir == "." else os.path.join(dest_lib, rel_dir)
        os.makedirs(out_dir, exist_ok=True)
        dst = os.path.join(out_dir, fn)
        shutil.copy2(full, dst)
        os.chmod(dst, 0o755)
        strip_if_elf(dst)
        if is_elf(dst):
            targets.append(dst)

# Copy PostgreSQL share assets (postgres.bki, extensions, timezones, tsearch) without man/doc.
for dirpath, dirnames, filenames in os.walk(src_share, followlinks=True):
    rel_dir = os.path.relpath(dirpath, src_share)
    if rel_dir in ("man", "doc") or rel_dir.startswith(("man" + os.sep, "doc" + os.sep)):
        dirnames[:] = []
        continue
    dirnames[:] = [d for d in dirnames if d not in ("man", "doc")]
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
env["LD_LIBRARY_PATH"] = src_lib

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
    echo "Symlinks are forbidden in managed PostgreSQL archives" >&2
    exit 1
fi

for check_bin in postgres initdb psql pg_dump pg_restore pg_isready pg_ctl; do
    ldd_out="$(env -u LD_LIBRARY_PATH ldd "${artifact_root}/bin/${check_bin}")"
    if grep -Fq 'not found' <<<"${ldd_out}"; then
        echo "PostgreSQL binary ${check_bin} has missing dynamic dependencies:" >&2
        printf '%s\n' "${ldd_out}" >&2
        exit 1
    fi
done

# Verify extracted archive budget stays comfortably below updater extraction limits.
total_bytes="$(du -sb "${artifact_root}" | awk '{print $1}')"
total_files="$(find "${artifact_root}" | wc -l)"
if (( total_bytes > 900000000 )) || (( total_files > 40000 )); then
    echo "PostgreSQL archive exceeds safety budget: bytes=${total_bytes} files=${total_files}" >&2
    exit 1
fi

"${artifact_root}/bin/postgres" --version | grep -Fq "PostgreSQL) ${POSTGRESQL_VERSION}" || {
    echo "Unexpected PostgreSQL version output: $("${artifact_root}/bin/postgres" --version)" >&2
    exit 1
}
"${artifact_root}/bin/psql" --version | grep -Fq "${POSTGRESQL_VERSION}" || {
    echo "Unexpected psql version output: $("${artifact_root}/bin/psql" --version)" >&2
    exit 1
}

# Smoke-test initdb + ephemeral server startup + query as unprivileged nobody user.
smoke_data="/tmp/ep-pg-build-smoke-$$"
rm -rf "${smoke_data}"
install -d -m 0700 -o nobody "${smoke_data}"
chmod a+rx "${artifact_root}" "${artifact_root}/bin" "${artifact_root}/lib" "${artifact_root}/share"
su -s /bin/sh nobody -c "'${artifact_root}/bin/initdb' -L '${artifact_root}/share' -D '${smoke_data}' --username=postgres --encoding=UTF8 --locale=C --auth=trust >/dev/null"
su -s /bin/sh nobody -c "'${artifact_root}/bin/pg_ctl' -D '${smoke_data}' -l '${smoke_data}/pg.log' -o \"-k '${smoke_data}' -h '' -c shared_preload_libraries=''\" start >/dev/null"
su -s /bin/sh nobody -c "'${artifact_root}/bin/psql' -h '${smoke_data}' -U postgres -d postgres -tAc 'SELECT version();'" | grep -Fq "PostgreSQL ${POSTGRESQL_VERSION}"
su -s /bin/sh nobody -c "'${artifact_root}/bin/pg_ctl' -D '${smoke_data}' stop -m immediate >/dev/null"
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
python3 - "${artifact_root}/build.json" "${POSTGRESQL_VERSION}" "${target_os}" "${target_arch}" "${POSTGRESQL_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
modules = ["openssl", "icu", "readline", "zlib", "lz4", "zstd", "libxml", "uuid-e2fs", "contrib"]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://ftp.postgresql.org/pub/source/v{version}/postgresql-{version}.tar.bz2",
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

archive="${output_dir}/epicpanel-postgresql-${POSTGRESQL_VERSION}-${target_os}-${target_arch}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-postgresql-${POSTGRESQL_VERSION}-${target_os}-${target_arch}.build.json"
rm -f "${artifact_root}/build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
if [[ -n "${HOST_UID:-}" && -n "${HOST_GID:-}" ]]; then
    chown -R "${HOST_UID}:${HOST_GID}" "${output_dir}" 2>/dev/null || true
fi
echo "Built ${archive} (${target_os}/${target_arch})"
