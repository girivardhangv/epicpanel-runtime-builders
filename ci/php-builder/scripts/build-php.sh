#!/usr/bin/env bash
set -euo pipefail

# Builds PHP CLI, PHP-FPM, phpize, and php-config into an isolated prefix.
# Usage: build-php.sh <series> <release_version> <prefix> <src_dir>
SERIES="${1:?php series required (e.g. 8.4)}"
RELEASE_VERSION="${2:?php release version required (e.g. 8.4.15)}"
PREFIX="${3:-/opt/epicpanel/runtimes/php/${SERIES}}"
SRC_DIR="${4:-/build/src/php-${RELEASE_VERSION}}"
JOBS="${BUILD_JOBS:-$(nproc)}"
ARCH="$(uname -m)"

mkdir -p "${PREFIX}/etc/conf.d" "${PREFIX}/etc/php-fpm.d" "${PREFIX}/extensions"

ARCH_CFLAGS=""
if [[ "${ARCH}" == "x86_64" ]]; then
  ARCH_CFLAGS="-march=x86-64-v2 -mtune=generic"
elif [[ "${ARCH}" == "aarch64" ]]; then
  ARCH_CFLAGS="-march=armv8-a"
fi

export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig"
export CPPFLAGS="-I${PREFIX}/include"
export CFLAGS="-O2 -pipe -fstack-protector-strong -D_FORTIFY_SOURCE=2 ${ARCH_CFLAGS}"
export CXXFLAGS="${CFLAGS}"
export LDFLAGS="-Wl,-rpath,\$ORIGIN/../lib -Wl,-rpath,${PREFIX}/lib -L${PREFIX}/lib"
export EXTENSION_DIR="${PREFIX}/extensions"
export PATH="${PREFIX}/bin:${PATH}"

OPENSSL_SYSROOT="/opt/openssl-30-sysroot"
if [[ -d "${OPENSSL_SYSROOT}/lib/pkgconfig" ]]; then
  export PKG_CONFIG_PATH="${OPENSSL_SYSROOT}/lib/pkgconfig:${PKG_CONFIG_PATH}"
  export CPPFLAGS="${CPPFLAGS} -I${OPENSSL_SYSROOT}/include"
  export LDFLAGS="-L${OPENSSL_SYSROOT}/lib ${LDFLAGS}"
  export OPENSSL_CFLAGS="-I${OPENSSL_SYSROOT}/include"
  export OPENSSL_LIBS="-L${OPENSSL_SYSROOT}/lib -lssl -lcrypto"
fi

# PHP 8.5 compiles OPcache statically into core and removed --enable-opcache.
OPCACHE_FLAGS=()
SERIES_MAJOR="${SERIES%%.*}"
SERIES_MINOR="${SERIES#*.}"
if [[ "${SERIES_MAJOR}" -lt 8 ]] || [[ "${SERIES_MAJOR}" -eq 8 && "${SERIES_MINOR}" -lt 5 ]]; then
  OPCACHE_FLAGS+=("--enable-opcache")
fi

pushd "${SRC_DIR}" >/dev/null

./configure \
  --prefix="${PREFIX}" \
  --disable-rpath \
  --with-config-file-path="${PREFIX}/etc" \
  --with-config-file-scan-dir="${PREFIX}/etc/conf.d" \
  --enable-fpm \
  --with-fpm-user=www-data \
  --with-fpm-group=www-data \
  --with-fpm-systemd=no \
  --enable-cli \
  --disable-cgi \
  --disable-phpdbg \
  --enable-mysqlnd \
  --enable-pdo \
  --enable-mbstring \
  --enable-fileinfo \
  --with-openssl \
  --with-curl \
  --with-zlib \
  --with-sodium \
  --with-password-argon2 \
  --enable-bcmath=shared \
  --enable-gd=shared \
  --with-jpeg \
  --with-webp \
  --with-freetype \
  --enable-intl=shared \
  --enable-soap=shared \
  --with-zip=shared \
  --with-gmp=shared,"${PREFIX}" \
  --with-ldap=shared,"${PREFIX}" \
  --with-mysqli=shared,mysqlnd \
  --with-pdo-mysql=shared,mysqlnd \
  --with-pgsql=shared,"${PREFIX}" \
  --with-pdo-pgsql=shared,"${PREFIX}" \
  "${OPCACHE_FLAGS[@]}"

make -j"${JOBS}"
make install

# Normalize RPATH on installed binaries cleanly (avoids Make expanding $O into RIGIN
# and strips any build-time-only /opt/openssl-30-sysroot/lib path).
if command -v patchelf >/dev/null 2>&1; then
  # shellcheck disable=SC2016
  patchelf --set-rpath "\$ORIGIN/../lib:${PREFIX}/lib" "${PREFIX}/bin/php" "${PREFIX}/sbin/php-fpm"
fi

# Run quick sanity verification without touching host binaries.
"${PREFIX}/bin/php" -v
"${PREFIX}/sbin/php-fpm" -t -y "${PREFIX}/etc/php-fpm.conf.default" 2>/dev/null || "${PREFIX}/sbin/php-fpm" -v

popd >/dev/null
echo "Built PHP ${RELEASE_VERSION} into ${PREFIX}"
