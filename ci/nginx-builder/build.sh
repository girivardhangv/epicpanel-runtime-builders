#!/usr/bin/env bash
set -euo pipefail

[[ "${NGINX_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "NGINX_VERSION must be a stable x.y.z version" >&2; exit 2; }
[[ "${NGINX_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "NGINX_SHA256 must be the official source SHA-256" >&2; exit 2; }
[[ "${TARGET_OS:-}" =~ ^[a-z0-9.-]+$ ]] || { echo "TARGET_OS is invalid" >&2; exit 2; }
[[ "${TARGET_ARCH:-}" == amd64 || "${TARGET_ARCH:-}" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 2; }

work_dir="${WORK_DIR:-/work}"
source_tar="${work_dir}/nginx-${NGINX_VERSION}.tar.gz"
artifact_root="${work_dir}/artifact-root"
output_dir="${work_dir}/out"
configure_flags=(
    "--prefix=/opt/epicpanel/runtimes/nginx/current"
    "--sbin-path=/opt/epicpanel/runtimes/nginx/current/sbin/nginx"
    "--modules-path=/opt/epicpanel/runtimes/nginx/current/modules"
    "--conf-path=/opt/epicpanel/config/nginx/nginx.conf"
    "--pid-path=/run/epicpanel/nginx/nginx.pid"
    "--error-log-path=/opt/epicpanel/logs/nginx/error.log"
    "--http-log-path=/opt/epicpanel/logs/nginx/access.log"
    "--http-client-body-temp-path=/opt/epicpanel/data/nginx/tmp/client_body"
    "--http-proxy-temp-path=/opt/epicpanel/data/nginx/tmp/proxy"
    "--http-fastcgi-temp-path=/opt/epicpanel/data/nginx/tmp/fastcgi"
    "--http-uwsgi-temp-path=/opt/epicpanel/data/nginx/tmp/uwsgi"
    "--http-scgi-temp-path=/opt/epicpanel/data/nginx/tmp/scgi"
    "--with-compat"
    "--with-file-aio"
    "--with-threads"
    "--with-http_ssl_module"
    "--with-http_v2_module"
    "--with-http_realip_module"
    "--with-http_stub_status_module"
    "--with-http_gzip_static_module"
    "--with-http_auth_request_module"
    "--with-http_secure_link_module"
    "--with-stream"
    "--with-stream_ssl_module"
    "--with-pcre-jit"
)

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq build-essential ca-certificates curl gnupg libpcre2-dev zlib1g-dev libssl-dev python3
        ;;
    amzn)
        dnf install -y --allowerasing gcc gcc-c++ make pcre2-devel zlib-devel openssl-devel tar gzip python3 gnupg2-full
        ;;
    rocky|almalinux)
        dnf install -y gcc gcc-c++ make pcre2-devel zlib-devel openssl-devel tar gzip python3 gnupg2
        ;;
    *) echo "Unsupported Nginx build image $(. /etc/os-release; printf '%s' "${ID}")" >&2; exit 2 ;;
esac

actual_sha="$(sha256sum "${source_tar}" | awk '{print $1}')"
[[ "${actual_sha}" == "${NGINX_SHA256,,}" ]] || { echo "Nginx source SHA-256 mismatch" >&2; exit 1; }
source_signature="${source_tar}.asc"
[[ -s "${source_signature}" ]] || { echo "Missing official Nginx source signature ${source_signature}" >&2; exit 1; }
gpg_home="$(mktemp -d)"
chmod 0700 "${gpg_home}"
trap 'rm -rf "${gpg_home}"' EXIT
declare -A approved_signers=(
    [43387825DDB1BB97EC36BA5D007C8D7C15D87369]=1
    [D6786CE303D9A9022998DC6CC8464D549AF75C0A]=1
    [7338973069ED3F443F4D37DFA64FD5B17ADB39A8]=1
    [13C82A63B603576156E30A4EA0EA981B66B0D967]=1
    [AC50DD4E7CD5D51FD00D1F4C4DB15B66AA75322B]=1
)
for key in arut.key pluknet.key sb.key thresh.key sai.key; do
    curl --fail --location --retry 3 "https://nginx.org/keys/${key}" -o "${gpg_home}/${key}"
    fingerprint="$(gpg --batch --with-colons --show-keys "${gpg_home}/${key}" | awk -F: '$1 == "fpr" {print $10; exit}')"
    [[ -n "${approved_signers[$fingerprint]:-}" ]] || { echo "Unapproved upstream Nginx signing key ${fingerprint}" >&2; exit 1; }
    gpg --batch --homedir "${gpg_home}" --import "${gpg_home}/${key}" >/dev/null 2>&1
done
signature_status="$(gpg --batch --homedir "${gpg_home}" --status-fd 1 --verify "${source_signature}" "${source_tar}" 2>&1)" || {
    echo "Official Nginx source signature verification failed" >&2
    printf '%s\n' "${signature_status}" >&2
    exit 1
}
signer_fingerprint="$(awk '/\[GNUPG:\] VALIDSIG/ { print $NF }' <<<"${signature_status}")"
[[ -n "${approved_signers[$signer_fingerprint]:-}" ]] || { echo "Nginx source signature uses an unapproved signer ${signer_fingerprint}" >&2; exit 1; }
rm -rf "${work_dir}/nginx-${NGINX_VERSION}" "${artifact_root}"
tar --no-same-owner -xzf "${source_tar}" -C "${work_dir}"
cd "${work_dir}/nginx-${NGINX_VERSION}"
./configure "${configure_flags[@]}"
make -j"$(nproc)"

binary="${PWD}/objs/nginx"
version_out="$("${binary}" -v 2>&1)"
[[ "${version_out}" == *"nginx/${NGINX_VERSION}"* ]] || { echo "Unexpected built binary version: ${version_out}" >&2; exit 1; }
for flag in --with-http_ssl_module --with-http_v2_module --with-http_realip_module --with-http_stub_status_module --with-stream; do
    "${binary}" -V 2>&1 | grep -Fq -- "${flag}" || { echo "Missing approved build flag ${flag}" >&2; exit 1; }
done

mkdir -p "${artifact_root}/sbin" "${artifact_root}/conf" "${output_dir}"
mkdir -p /opt/epicpanel/logs/nginx /opt/epicpanel/data/nginx/tmp/{client_body,proxy,fastcgi,uwsgi,scgi}
install -m 0755 "${binary}" "${artifact_root}/sbin/nginx"
install -m 0644 conf/mime.types conf/fastcgi_params conf/fastcgi.conf conf/uwsgi_params conf/scgi_params "${artifact_root}/conf/"

test_conf="${work_dir}/nginx-test.conf"
cat > "${test_conf}" <<EOF
worker_processes 1;
pid ${work_dir}/nginx-test.pid;
error_log stderr;
events { worker_connections 16; }
http { include ${artifact_root}/conf/mime.types; server { listen 127.0.0.1:18080; location / { return 200 'ok'; } } }
EOF
"${artifact_root}/sbin/nginx" -t -c "${test_conf}" -p "${work_dir}/"
ldd "${artifact_root}/sbin/nginx" > "${artifact_root}/ldd.txt"
if grep -Fq 'not found' "${artifact_root}/ldd.txt"; then echo "Nginx binary has missing dynamic library dependencies" >&2; exit 1; fi

os_id="$(. /etc/os-release; printf '%s' "${ID}")"
case "${os_id}" in
    ubuntu|debian)
        if dpkg -s libssl3t64 >/dev/null 2>&1; then
            deps='["libc6","libpcre2-8-0","libssl3t64","zlib1g"]'
        else
            deps='["libc6","libpcre2-8-0","libssl3","zlib1g"]'
        fi
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
    amzn|rocky|almalinux)
        deps='["glibc","pcre2","openssl-libs","zlib"]'
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
esac
build_image="${BUILD_IMAGE:-unknown}"
compiler="$(cc --version | head -n1)"
python3 - "${artifact_root}/build.json" "${NGINX_VERSION}" "${TARGET_OS}" "${TARGET_ARCH}" "${NGINX_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, os, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
modules = [flag.removeprefix("--with-").removesuffix("_module") for flag in flags if flag.startswith("--with-")]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://nginx.org/download/nginx-{version}.tar.gz",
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

archive="${output_dir}/epicpanel-nginx-${NGINX_VERSION}-${TARGET_OS}-${TARGET_ARCH}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-nginx-${NGINX_VERSION}-${TARGET_OS}-${TARGET_ARCH}.build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1700000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
echo "Built ${archive} (${TARGET_OS}/${TARGET_ARCH})"
