#!/usr/bin/env bash
set -euo pipefail

# Compiles curated PECL extensions against the built PHP prefix using its own phpize.
# Also stages standalone .so tarballs for independent extension installation.
SERIES="${1:?php series required}"
BUILD_ID="${2:?build_id required}"
TARGET="${3:?abi target required}"
PREFIX="${4:-/opt/epicpanel/runtimes/php/${SERIES}}"
OUT_EXT_DIR="${5:-/build/out/extensions/${SERIES}/${TARGET}/${BUILD_ID}}"
PECL_CACHE="/build/pecl-src"
JOBS="${BUILD_JOBS:-$(nproc)}"

mkdir -p "${PECL_CACHE}" "${OUT_EXT_DIR}"
export PATH="${PREFIX}/bin:${PATH}"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
export CPPFLAGS="-I${PREFIX}/include"
export LDFLAGS="-L${PREFIX}/lib -Wl,-rpath,\$ORIGIN/../lib"

build_pecl() {
  local name="$1"
  local ver="$2"
  local url="$3"
  shift 3
  local cfg_flags=("$@")

  local tgz="${PECL_CACHE}/${name}-${ver}.tgz"
  if [[ ! -f "${tgz}" ]]; then
    curl -fsSL --retry 3 -o "${tgz}" "${url}"
  fi

  local work
  work="$(mktemp -d)"
  tar -xzf "${tgz}" -C "${work}"
  local ext_src="${work}/${name}-${ver}"
  if [[ ! -d "${ext_src}" ]]; then
    ext_src="$(find "${work}" -maxdepth 1 -mindepth 1 -type d | head -n1)"
  fi

  pushd "${ext_src}" >/dev/null
  "${PREFIX}/bin/phpize"
  ./configure --with-php-config="${PREFIX}/bin/php-config" "${cfg_flags[@]}"
  make -j"${JOBS}"
  make install
  popd >/dev/null
  rm -rf "${work}"
}

if [[ "${SERIES}" == "8.5" || "${SERIES}" == "8.6" ]]; then
  build_pecl "igbinary" "3.2.17RC1" "https://pecl.php.net/get/igbinary-3.2.17RC1.tgz"
else
  build_pecl "igbinary" "3.2.16" "https://pecl.php.net/get/igbinary-3.2.16.tgz"
fi
if [[ "${SERIES}" == "8.6" ]]; then
  build_pecl "apcu" "5.2.0" "https://pecl.php.net/get/apcu-5.2.0.tgz"
  build_pecl "redis" "6.4.0" "https://pecl.php.net/get/redis-6.4.0.tgz" --enable-redis-igbinary
  build_pecl "imagick" "6e058f221ce6e51173608b99da6e47e45b621934" "https://github.com/Imagick/imagick/archive/6e058f221ce6e51173608b99da6e47e45b621934.tar.gz" \
    --with-imagick="${PREFIX}" ac_cv_func_omp_pause_resource_all=no
  build_pecl "memcached" "f9c47538335df2040a0c2fc2a838ca65e59084fa" "https://github.com/php-memcached-dev/php-memcached/archive/f9c47538335df2040a0c2fc2a838ca65e59084fa.tar.gz" \
    --with-libmemcached-dir="${PREFIX}" --disable-memcached-sasl --enable-memcached-igbinary
  build_pecl "xdebug" "3.6.0alpha1" "https://xdebug.org/files/xdebug-3.6.0alpha1.tgz"
else
  build_pecl "apcu" "5.1.28" "https://pecl.php.net/get/apcu-5.1.28.tgz"
  build_pecl "redis" "6.3.0" "https://pecl.php.net/get/redis-6.3.0.tgz" --enable-redis-igbinary
  build_pecl "imagick" "3.8.1" "https://pecl.php.net/get/imagick-3.8.1.tgz" \
    --with-imagick="${PREFIX}" ac_cv_func_omp_pause_resource_all=no
  build_pecl "memcached" "3.4.0" "https://pecl.php.net/get/memcached-3.4.0.tgz" \
    --with-libmemcached-dir="${PREFIX}" --disable-memcached-sasl --enable-memcached-igbinary
  build_pecl "xdebug" "3.5.0" "https://pecl.php.net/get/xdebug-3.5.0.tgz"
fi

# Normalize $ORIGIN/../lib rpath on compiled shared extensions.
if command -v patchelf >/dev/null 2>&1; then
  for so in "${PREFIX}/extensions"/*.so; do
    [[ -f "${so}" ]] || continue
    # shellcheck disable=SC2016
    patchelf --set-rpath '$ORIGIN/../lib' "${so}" || true
  done
fi

# Package each compiled .so independently so agents can fetch/install on demand.
for so in "${PREFIX}/extensions"/*.so; do
  [[ -f "${so}" ]] || continue
  ext_name="$(basename "${so}" .so)"
  pkg_file="${OUT_EXT_DIR}/${ext_name}-${BUILD_ID}-${TARGET}.tar.zst"
  tar --sort=name --mtime="@${SOURCE_DATE_EPOCH:-1765000000}" --owner=0 --group=0 --numeric-owner \
    -C "${PREFIX}/extensions" -cf - "$(basename "${so}")" | zstd -19 -T0 -o "${pkg_file}"
done

echo "Packaged shared extensions into ${OUT_EXT_DIR}"
