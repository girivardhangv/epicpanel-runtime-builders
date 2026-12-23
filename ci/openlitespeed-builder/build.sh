#!/usr/bin/env bash
set -euo pipefail

[[ "${OLS_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "OLS_VERSION must be an x.y.z version" >&2; exit 2; }
[[ "${OLS_SHA256:-}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "OLS_SHA256 must be the official source SHA-256" >&2; exit 2; }
[[ "${TARGET_OS:-}" =~ ^[a-z0-9.-]+$ ]] || { echo "TARGET_OS is invalid" >&2; exit 2; }
[[ "${TARGET_ARCH:-}" == amd64 || "${TARGET_ARCH:-}" == arm64 ]] || { echo "TARGET_ARCH must be amd64 or arm64" >&2; exit 2; }
target_os="${TARGET_OS}"
target_arch="${TARGET_ARCH}"
# GNU Make appends $(TARGET_ARCH) to compiler invocations in implicit rules.
unset TARGET_OS TARGET_ARCH

work_dir="${WORK_DIR:-/work}"
ols_tar="${work_dir}/openlitespeed-${OLS_VERSION}.tar.gz"
lsquic_tar="${work_dir}/lsquic.tar.gz"
thirdparty_tar="${work_dir}/third-party.tar.gz"
build_dir="${work_dir}/ols-build"
artifact_root="${work_dir}/artifact-root"
output_dir="${work_dir}/out"

configure_flags=(
    "-DCMAKE_BUILD_TYPE=RelWithDebInfo"
    "-DMOD_PAGESPEED=OFF"
    "-DMOD_SECURITY=OFF"
    "-DMOD_LUA=OFF"
    "-DWITH_ZSTD=OFF"
)

case "$(. /etc/os-release; printf '%s' "${ID}")" in
    ubuntu|debian)
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        pkgs=(
            build-essential ca-certificates curl wget bzip2 git cmake patch libtool autoconf automake
            pkg-config clang libexpat1-dev libcap-dev libaio-dev zlib1g-dev libssl-dev
            golang-go patchelf python3 tar gzip xz-utils gettext-base
        )
        [[ "${target_arch}" == arm64 ]] && pkgs+=(libatomic1)
        apt-get install -y -qq "${pkgs[@]}"
        ;;
    rocky|almalinux)
        dnf install -y epel-release
        dnf install -y \
            gcc gcc-c++ make wget bzip2 git cmake patch libtool autoconf automake pkgconfig clang \
            expat-devel libcap-devel libaio-devel zlib-devel openssl-devel libxcrypt-devel \
            golang patchelf python3 tar gzip xz gettext
        [[ "${target_arch}" == arm64 ]] && dnf install -y libatomic
        ;;
    amzn)
        dnf install -y \
            gcc gcc-c++ make wget bzip2 git cmake patch libtool autoconf automake pkgconfig clang \
            expat-devel libcap-devel libaio-devel zlib-devel openssl-devel libxcrypt-devel \
            golang patchelf python3 tar gzip xz gettext
        [[ "${target_arch}" == arm64 ]] && dnf install -y libatomic
        ;;
    *) echo "Unsupported OpenLiteSpeed build image $(. /etc/os-release; printf '%s' "${ID}")" >&2; exit 2 ;;
esac

printf '%s  %s\n' "${OLS_SHA256,,}" "${ols_tar}" | sha256sum --check --status

rm -rf "${build_dir}" "${artifact_root}"
mkdir -p "${build_dir}" "${artifact_root}/bin" "${artifact_root}/conf" "${artifact_root}/lib" "${output_dir}"

# Extract third-party as sibling of openlitespeed source (CMakeLists resolves ../third-party)
mkdir -p "${build_dir}/third-party" "${build_dir}/src"
tar --no-same-owner --strip-components=1 -xzf "${thirdparty_tar}" -C "${build_dir}/third-party"
tar --no-same-owner --strip-components=1 -xzf "${ols_tar}" -C "${build_dir}/src"
rm -rf "${build_dir}/src/lsquic"
mkdir -p "${build_dir}/src/lsquic"
tar --no-same-owner -xzf "${lsquic_tar}" -C "${build_dir}/src/lsquic"

export CFLAGS="-O2 -pipe -Wno-error -Wno-implicit-function-declaration -Wno-incompatible-pointer-types"
export CXXFLAGS="-O2 -pipe -Wno-error"
export CMAKE_POLICY_VERSION_MINIMUM="3.5"

# Build required static third-party libraries cleanly (lib is a symlink to lib64/ in third-party)
tp_script_dir="${build_dir}/third-party/script"
mkdir -p "${build_dir}/third-party/lib64" "${build_dir}/third-party/include" "${build_dir}/third-party/src"
if [[ ! -e "${build_dir}/third-party/lib" && ! -L "${build_dir}/third-party/lib" ]]; then
    ln -s lib64 "${build_dir}/third-party/lib"
fi
cd "${tp_script_dir}"
sed -i -E 's/^BUILD_LIBS=.*/BUILD_LIBS="brotli zlib bssl bcrypt expat ip2loc libmaxminddb pcre pcre2 udns lmdb libxml2"/' build_ols.sh
sed -i 's/git submodule update --init/true/' build_ols.sh
# Ensure C compilers tolerate modern GCC diagnostics inside third-party scripts
nproc_val="$(nproc)"
for s in build_*.sh; do
    if grep -q "cmake " "$s"; then
        sed -i 's/cmake /cmake -DCMAKE_POLICY_VERSION_MINIMUM=3.5 /g' "$s"
    fi
done
# Skip BoringSSL unit tests/benchmarks (9+ min/build unused binaries) and parallelize CMake/autotools builds.
if [[ -f build_bssl.sh ]]; then
    sed -i -E "s|cmake (.*)\.\./|cmake -DBUILD_TESTING=OFF \1../|g; s|^make -j[0-9]+|make -j${nproc_val} crypto ssl decrepit|" build_bssl.sh
fi
for s in build_brotli.sh build_expat.sh build_pcre.sh build_pcre2.sh build_libxml2.sh; do
    if [[ -f "$s" ]]; then
        sed -i -E "s|^([[:space:]]*)make( install)?[[:space:]]*$|\1make -j${nproc_val}\2|" "$s"
    fi
done
# Pre-populate boringssl inside third-party/src if cloned in prepare-sources, otherwise clone normally
if [[ -d "${work_dir}/boringssl" ]]; then
    cp -a "${work_dir}/boringssl" "${build_dir}/third-party/src/boringssl"
fi
if [[ -d "${work_dir}/libbcrypt" ]]; then
    cp -a "${work_dir}/libbcrypt" "${build_dir}/third-party/src/libbcrypt"
fi
bash ./build_ols.sh
for req_lib in libssl.a libcrypto.a libdecrepit.a libbcrypt.a libexpat.a libpcre2-8.a libxml2.a libbrotlidec.a libudns.a libIP2Location.a libmaxminddb.a liblmdb.a; do
    if [[ ! -f "${build_dir}/third-party/lib/${req_lib}" ]]; then
        echo "Missing required OpenLiteSpeed third-party library: ${req_lib}" >&2
        ls -la "${build_dir}/third-party/lib/" >&2 || true
        exit 1
    fi
done

cd "${build_dir}/src"
for pat in \
    's/^add_definitions(-DRUN_TEST)/#add_definitions(-DRUN_TEST)/g' \
    's/^add_definitions(-DPOOL_TESTING)/#add_definitions(-DPOOL_TESTING)/g' \
    's/^add_definitions(-DTEST_OUTPUT_PLAIN_CONF)/#add_definitions(-DTEST_OUTPUT_PLAIN_CONF)/g' \
    's/^add_definitions(-DDEBUG_POOL)/#add_definitions(-DDEBUG_POOL)/g' \
    's/^set(libUnitTest/#set(libUnitTest/g' \
    's/^find_package(ZLIB/#find_package(ZLIB/g' \
    's/^find_package(PCRE/#find_package(PCRE/g' \
    's/^add_subdirectory(test)/#add_subdirectory(test)/g'; do
    sed -i "${pat}" CMakeLists.txt
done
# shellcheck disable=SC2016
sed -i 's/${unittest_STAT_SRCS}//g; s/libstdc++.a//g; s/-nodefaultlibs //g; s/c_nonshared//g' src/CMakeLists.txt
sed -i 's/ls_llmq\.c//g; s/ls_llxq\.c//g' src/lsr/CMakeLists.txt

mkdir -p cmake-build
cd cmake-build
cmake "${configure_flags[@]}" ..
make -j"$(nproc)" openlitespeed

install -m 0755 src/openlitespeed "${artifact_root}/bin/openlitespeed"
if [[ -f ../dist/conf/mime.properties ]]; then
    install -m 0644 ../dist/conf/mime.properties "${artifact_root}/conf/mime.properties"
fi

# Bundle any non-core dynamic libs as concrete files under $ORIGIN/../lib cleanly.
python3 - "${artifact_root}" <<'PY'
import os, re, shutil, subprocess, sys

art_root = sys.argv[1]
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

seen = {}
queue = [os.path.join(art_root, "bin", "openlitespeed")]
while queue:
    elf = queue.pop(0)
    out = subprocess.check_output(["ldd", elf], text=True)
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

subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN/../lib", os.path.join(art_root, "bin", "openlitespeed")])
for libname in sorted(seen):
    subprocess.check_call(["patchelf", "--set-rpath", "$ORIGIN", seen[libname]])
PY

if [[ -n "$(find "${artifact_root}" -type l)" ]]; then
    echo "Symlinks are forbidden in managed OpenLiteSpeed archives" >&2
    exit 1
fi

ldd_out="$(env -u LD_LIBRARY_PATH ldd "${artifact_root}/bin/openlitespeed")"
if grep -Fq 'not found' <<<"${ldd_out}"; then
    echo "OpenLiteSpeed has missing dynamic dependencies:" >&2
    printf '%s\n' "${ldd_out}" >&2
    exit 1
fi
"${artifact_root}/bin/openlitespeed" -v | grep -Fq "LiteSpeed/${OLS_VERSION}" || {
    echo "Unexpected OpenLiteSpeed version output: $("${artifact_root}/bin/openlitespeed" -v)" >&2
    exit 1
}

os_id="$(. /etc/os-release; printf '%s' "${ID}")"
case "${os_id}" in
    ubuntu|debian)
        deps='["libc6","libcrypt1"]'
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
    amzn|rocky|almalinux)
        deps='["glibc","libxcrypt"]'
        libc="$(getconf GNU_LIBC_VERSION | awk '{print $2}')"
        ;;
esac
build_image="${BUILD_IMAGE:-unknown}"
compiler="$(cc --version | head -n1)"
python3 - "${artifact_root}/build.json" "${OLS_VERSION}" "${target_os}" "${target_arch}" "${OLS_SHA256,,}" "${build_image}" "${compiler}" "${deps}" "${libc}" "${configure_flags[@]}" <<'PY'
import json, sys
out, version, target_os, arch, source_hash, image, compiler, deps, libc, *flags = sys.argv[1:]
with open(out, "w", encoding="utf-8") as fh:
    json.dump({
        "version": version,
        "os": target_os,
        "architecture": arch,
        "source_url": f"https://github.com/litespeedtech/openlitespeed/archive/refs/tags/v{version}.tar.gz",
        "source_sha256": source_hash,
        "builder_image": image,
        "compiler": compiler,
        "configure_flags": flags,
        "modules": ["quic", "http2", "http3", "brotli", "gzip", "fcgi", "lsapi", "proxy", "rewrite"],
        "required_dependencies": json.loads(deps),
        "libc_family": "glibc",
        "minimum_libc_version": libc,
    }, fh, sort_keys=True, indent=2)
    fh.write("\n")
PY

archive="${output_dir}/epicpanel-openlitespeed-${OLS_VERSION}-${target_os}-${target_arch}.tar.gz"
cp "${artifact_root}/build.json" "${output_dir}/epicpanel-openlitespeed-${OLS_VERSION}-${target_os}-${target_arch}.build.json"
rm -f "${artifact_root}/build.json"
tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner -czf "${archive}" -C "${artifact_root}" .
sha256sum "${archive}" > "${archive}.sha256"
echo "Built ${archive} (${target_os}/${target_arch})"
