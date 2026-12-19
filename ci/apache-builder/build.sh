#!/usr/bin/env bash
set -euo pipefail

[[ "${HTTPD_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "HTTPD_VERSION must be an x.y.z version" >&2; exit 2; }
[[ "${HTTPD_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "HTTPD_SHA256 must be the official source SHA-256" >&2; exit 2; }
[[ "${APR_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "APR_VERSION must be an x.y.z version" >&2; exit 2; }
[[ "${APR_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "APR_SHA256 must be valid SHA-256" >&2; exit 2; }
[[ "${APRUTIL_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "APRUTIL_VERSION must be an x.y.z version" >&2; exit 2; }
[[ "${APRUTIL_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "APRUTIL_SHA256 must be valid SHA-256" >&2; exit 2; }
[[ "${TARGET_OS:-}" =~ ^[a-z0-9.-]+$ ]] || { echo "TARGET_OS is invalid" >&2; exit 2; }
[[ "${TARGET_ARCH:-}" == amd64 || "${TARGET_ARCH:-}" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 2; }
target_os="${TARGET_OS}"
target_arch="${TARGET_ARCH}"
# GNU Make appends $(TARGET_ARCH) to compiler invocations in implicit rules.
unset TARGET_OS TARGET_ARCH

work_dir="${WORK_DIR:-/work}"
httpd_tar="${work_dir}/httpd-${HTTPD_VERSION}.tar.gz"
apr_tar="${work_dir}/apr-${APR_VERSION}.tar.gz"
aprutil_tar="${work_dir}/apr-util-${APRUTIL_VERSION}.tar.gz"
build_dir="${work_dir}/httpd-build"
stage_dir="${work_dir}/httpd-stage"
artifact_root="${work_dir}/artifact-root"
output_dir="${work_dir}/out"

prefix="/opt/epicpanel/runtimes/apache/current"
configure_flags=(
    "--prefix=${prefix}"
    "--sysconfdir=/opt/epicpanel/config/apache"
    "--with-included-apr"
    "--with-pcre"
    "--with-ssl"
    "--with-nghttp2"
    "--with-z"
    "--with-expat=/usr"
    "--enable-so"
    "--enable-mpms-shared=all"
    "--with-mpm=event"
    "--enable-ssl"
    "--enable-http2"
    "--enable-proxy"
    "--enable-proxy-fcgi"
    "--enable-proxy-http"
    "--enable-proxy-wstunnel"
    "--enable-rewrite"
    "--enable-headers"
    "--enable-logio"
    "--enable-remoteip"
    "--enable-setenvif"
    "--enable-alias"
    "--enable-deflate"
    "--enable-expires"
    "--enable-reqtimeout"
    "--enable-socache-shmcb"
)

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq \
            build-essential ca-certificates curl pkg-config libssl-dev libpcre2-dev zlib1g-dev \
            libexpat1-dev libnghttp2-dev libbrotli-dev patchelf python3 tar xz-utils bzip2
        ;;
    rocky|almalinux)
        dnf install -y dnf-plugins-core epel-release
        dnf config-manager --set-enabled crb >/dev/null 2>&1 || true
        dnf install -y \
            gcc gcc-c++ make pkgconfig openssl-devel pcre2-devel zlib-devel \
            expat-devel libnghttp2-devel brotli-devel patchelf python3 tar xz bzip2
        ;;
    amzn)
        dnf install -y \
            gcc gcc-c++ make pkgconfig openssl-devel pcre2-devel zlib-devel \
            expat-devel libnghttp2-devel brotli-devel patchelf python3 tar gzip xz bzip2
        ;;
    *) echo "Unsupported Apache build image $(. /etc/os-release; printf '%s' "${ID}")" >&2; exit 2 ;;
esac

printf '%s  %s\n' "${HTTPD_SHA256,,}" "${httpd_tar}" | sha256sum --check --status
printf '%s  %s\n' "${APR_SHA256,,}" "${apr_tar}" | sha256sum --check --status
printf '%s  %s\n' "${APRUTIL_SHA256,,}" "${aprutil_tar}" | sha256sum --check --status

rm -rf "${build_dir}" "${stage_dir}" "${artifact_root}"
mkdir -p "${build_dir}" "${stage_dir}" "${artifact_root}" "${output_dir}"

tar --no-same-owner -xzf "${httpd_tar}" -C "${build_dir}"
src_dir="${build_dir}/httpd-${HTTPD_VERSION}"
mkdir -p "${src_dir}/srclib/apr" "${src_dir}/srclib/apr-util"
tar --no-same-owner --strip-components=1 -xzf "${apr_tar}" -C "${src_dir}/srclib/apr"
tar --no-same-owner --strip-components=1 -xzf "${aprutil_tar}" -C "${src_dir}/srclib/apr-util"

cd "${src_dir}"
export CFLAGS="-O2 -pipe"
./configure "${configure_flags[@]}"
make -j"$(nproc)"
make install DESTDIR="${stage_dir}"

installed_prefix="${stage_dir}${prefix}"
mkdir -p "${artifact_root}/bin" "${artifact_root}/modules" "${artifact_root}/conf" "${artifact_root}/lib"
install -m 0755 "${installed_prefix}/bin/httpd" "${artifact_root}/bin/httpd"
install -m 0644 "${stage_dir}/opt/epicpanel/config/apache/mime.types" "${artifact_root}/conf/mime.types"
for mod in "${installed_prefix}"/modules/*.so; do
    [[ -f "${mod}" ]] && install -m 0755 "${mod}" "${artifact_root}/modules/$(basename "${mod}")"
done

# Bundle non-base shared libraries (apr, apr-util, expat, pcre2, nghttp2, brotli, etc.)
# as concrete regular files (zero symlinks) and point RPATH to $ORIGIN/../lib.
python3 - "${artifact_root}" "${installed_prefix}/lib" <<'PY'
import os, re, shutil, subprocess, sys

art_root, built_lib_dir = sys.argv[1:3]
dest_lib = os.path.join(art_root, "lib")
base_prefixes = (
    "linux-vdso.so",
    "ld-linux",
    "libc.so.",
    "libm.so.",
    "libpthread.so.",
    "librt.so.",
    "libdl.so.",
    "libcrypt.so.",
    "libssl.so.",
    "libcrypto.so.",
    "libz.so.",
    "libgcc_s.so.",
    "libstdc++.so.",
)

def is_base(soname):
    return any(soname.startswith(p) for p in base_prefixes)

targets = [os.path.join(art_root, "bin", "httpd")] + [
    os.path.join(art_root, "modules", m)
    for m in sorted(os.listdir(os.path.join(art_root, "modules")))
    if m.endswith(".so")
]

seen = {}
queue = list(targets)
env = os.environ.copy()
env["LD_LIBRARY_PATH"] = built_lib_dir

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

subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN/../lib", os.path.join(art_root, "bin", "httpd")])
for m in sorted(os.listdir(os.path.join(art_root, "modules"))):
    if m.endswith(".so"):
        subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN/../lib", os.path.join(art_root, "modules", m)])
for libname in sorted(seen):
    subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN", seen[libname]])
PY

[[ -f "${artifact_root}/modules/mod_logio.so" ]] || {
    echo "managed Apache build is missing mod_logio.so required for HTTP byte accounting" >&2
    exit 1
}
validation_conf="${work_dir}/apache-logio-validation.conf"
cat >"${validation_conf}" <<EOF
ServerRoot "${artifact_root}"
ServerName localhost
PidFile "${work_dir}/apache-logio-validation.pid"
ErrorLog /dev/null
Listen 127.0.0.1:8080
LoadModule mpm_event_module modules/mod_mpm_event.so
LoadModule unixd_module modules/mod_unixd.so
LoadModule authz_core_module modules/mod_authz_core.so
LoadModule log_config_module modules/mod_log_config.so
LoadModule logio_module modules/mod_logio.so
User "#65534"
Group "#65534"
<IfModule logio_module>
    LogFormat "%I %O %>s" epicpanel_http_accounting
</IfModule>
<IfModule !logio_module>
    LogFormat "%b %>s" epicpanel_http_accounting
</IfModule>
<VirtualHost 127.0.0.1:8080>
    ErrorLog /dev/null
    CustomLog /dev/null epicpanel_http_accounting
</VirtualHost>
EOF
"${artifact_root}/bin/httpd" -t -f "${validation_conf}"
fallback_conf="${work_dir}/apache-logio-fallback-validation.conf"
sed '/LoadModule logio_module /d' "${validation_conf}" >"${fallback_conf}"
"${artifact_root}/bin/httpd" -t -f "${fallback_conf}"

if [[ -n "$(find "${artifact_root}" -type l)" ]]; then
    echo "Symlinks are forbidden in managed Apache archives" >&2
    exit 1
fi

ldd_out="$(env -u LD_LIBRARY_PATH ldd "${artifact_root}/bin/httpd")"
if grep -Fq 'not found' <<<"${ldd_out}"; then
    echo "Apache httpd has missing dynamic dependencies:" >&2
    printf '%s\n' "${ldd_out}" >&2
    exit 1
fi
"${artifact_root}/bin/httpd" -v | grep -Fq "Apache/${HTTPD_VERSION}" || {
    echo "Unexpected Apache version output: $("${artifact_root}/bin/httpd" -v)" >&2
    exit 1
}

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
python3 - "${artifact_root}/build.json" "${HTTPD_VERSION}" "${target_os}" "${target_arch}" "${HTTPD_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
modules = ["mpm_event", "ssl", "http2", "proxy", "proxy_fcgi", "proxy_http", "proxy_wstunnel", "rewrite", "headers", "logio", "remoteip", "setenvif", "alias", "deflate", "expires", "socache_shmcb"]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://downloads.apache.org/httpd/httpd-{version}.tar.gz",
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

archive="${output_dir}/epicpanel-apache-${HTTPD_VERSION}-${target_os}-${target_arch}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-apache-${HTTPD_VERSION}-${target_os}-${target_arch}.build.json"
rm -f "${artifact_root}/build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
echo "Built ${archive} (${target_os}/${target_arch})"
