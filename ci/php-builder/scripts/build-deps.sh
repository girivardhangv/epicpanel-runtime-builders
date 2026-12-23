#!/usr/bin/env bash
set -euo pipefail

# Builds private isolated dependencies into ${PREFIX}/lib while keeping libc,
# libm, libpthread, libdl, librt, libstdc++, libgcc_s, zlib, and OpenSSL 3.x
# linked against the host OS.
SERIES="${1:?php series required (e.g. 8.4)}"
PREFIX="${2:-/opt/epicpanel/runtimes/php/${SERIES}}"
DEPS_SRC="/build/deps-src"
mkdir -p "${DEPS_SRC}" "${PREFIX}/lib" "${PREFIX}/lib/pkgconfig" "${PREFIX}/include" "${PREFIX}/bin"

JOBS="${BUILD_JOBS:-$(nproc)}"
ARCH="$(uname -m)"
ARCH_CFLAGS=""
ARGON_OPT="native"
GMP_ARCH_FLAGS=()
if [[ "${ARCH}" == "x86_64" ]]; then
  ARCH_CFLAGS="-march=x86-64-v2 -mtune=generic"
  ARGON_OPT="x86-64-v2"
  GMP_ARCH_FLAGS=("--enable-fat")
elif [[ "${ARCH}" == "aarch64" ]]; then
  ARCH_CFLAGS="-march=armv8-a"
  ARGON_OPT="armv8-a"
  GMP_ARCH_FLAGS=("--disable-assembly")
fi

export CFLAGS="-O2 -pipe -fPIC ${ARCH_CFLAGS}"
export CXXFLAGS="${CFLAGS}"
export PKG_CONFIG_PATH="${PREFIX}/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
export CPPFLAGS="-I${PREFIX}/include ${CPPFLAGS:-}"
export LDFLAGS="-L${PREFIX}/lib -Wl,-rpath,\$ORIGIN -Wl,-rpath,${PREFIX}/lib"

OPENSSL_SYSROOT="/opt/openssl-30-sysroot"
CMAKE_OPENSSL_ARGS=()
CURL_SSL_FLAG="--with-openssl"
if [[ -d "${OPENSSL_SYSROOT}/lib/pkgconfig" ]]; then
  export PKG_CONFIG_PATH="${OPENSSL_SYSROOT}/lib/pkgconfig:${PKG_CONFIG_PATH}"
  export CPPFLAGS="${CPPFLAGS} -I${OPENSSL_SYSROOT}/include"
  export CFLAGS="${CFLAGS} -I${OPENSSL_SYSROOT}/include"
  export CXXFLAGS="${CXXFLAGS} -I${OPENSSL_SYSROOT}/include"
  export LDFLAGS="-L${OPENSSL_SYSROOT}/lib ${LDFLAGS}"
  CMAKE_OPENSSL_ARGS=("-DOPENSSL_ROOT_DIR=${OPENSSL_SYSROOT}" "-DOPENSSL_INCLUDE_DIR=${OPENSSL_SYSROOT}/include")
  CURL_SSL_FLAG="--with-openssl=${OPENSSL_SYSROOT}"
fi

build_autotools_dep() {
  local name="$1" url="$2" marker="$3"
  shift 3
  local cfg_flags=("$@")
  [[ -f "${marker}" ]] && return 0
  echo "Building private ${name} into ${PREFIX}..."
  local arc="${DEPS_SRC}/${name}.tar"
  curl -fsSL --retry 3 -o "${arc}" "${url}"
  local work="${DEPS_SRC}/work-${name}"
  rm -rf "${work}"
  mkdir -p "${work}"
  tar -xf "${arc}" -C "${work}"
  local src
  src="$(find "${work}" -maxdepth 1 -mindepth 1 -type d | head -n1)"
  pushd "${src}" >/dev/null
  ./configure --prefix="${PREFIX}" --libdir="${PREFIX}/lib" "${cfg_flags[@]}"
  make -j"${JOBS}"
  make install
  popd >/dev/null
  rm -rf "${work}"
}

build_cmake_dep() {
  local name="$1" url="$2" marker="$3"
  shift 3
  local cmake_flags=("$@")
  [[ -f "${marker}" ]] && return 0
  echo "Building private ${name} into ${PREFIX}..."
  local arc="${DEPS_SRC}/${name}.tar"
  curl -fsSL --retry 3 -o "${arc}" "${url}"
  local work="${DEPS_SRC}/work-${name}"
  rm -rf "${work}"
  mkdir -p "${work}"
  tar -xf "${arc}" -C "${work}"
  local src
  src="$(find "${work}" -maxdepth 1 -mindepth 1 -type d | head -n1)"
  cmake -S "${src}" -B "${work}/build" \
    -DCMAKE_INSTALL_PREFIX="${PREFIX}" \
    -DCMAKE_INSTALL_LIBDIR=lib \
    -DBUILD_SHARED_LIBS=ON \
    "${cmake_flags[@]}"
  cmake --build "${work}/build" -j"${JOBS}"
  cmake --install "${work}/build"
  rm -rf "${work}"
}

LIBZIP_VERSION="${LIBZIP_VERSION:-1.11.2}"
build_cmake_dep "libzip" \
  "https://libzip.org/download/libzip-${LIBZIP_VERSION}.tar.xz" \
  "${PREFIX}/lib/pkgconfig/libzip.pc" \
  -DENABLE_OPENSSL=ON \
  -DENABLE_BZIP2=OFF \
  -DENABLE_LZMA=OFF \
  -DENABLE_ZSTD=OFF \
  -DBUILD_TOOLS=OFF \
  -DBUILD_EXAMPLES=OFF \
  -DBUILD_DOC=OFF \
  "${CMAKE_OPENSSL_ARGS[@]}"

ARGON2_VERSION="${ARGON2_VERSION:-20190702}"
if [[ ! -f "${PREFIX}/lib/libargon2.so.1" ]]; then
  echo "Building private argon2 ${ARGON2_VERSION} into ${PREFIX}..."
  curl -fsSL --retry 3 -o "${DEPS_SRC}/argon2.tar.gz" \
    "https://github.com/P-H-C/phc-winner-argon2/archive/refs/tags/${ARGON2_VERSION}.tar.gz"
  rm -rf "${DEPS_SRC}/phc-winner-argon2-${ARGON2_VERSION}"
  tar -xf "${DEPS_SRC}/argon2.tar.gz" -C "${DEPS_SRC}"
  pushd "${DEPS_SRC}/phc-winner-argon2-${ARGON2_VERSION}" >/dev/null
  make -j"${JOBS}" OPTTARGET="${ARGON_OPT}" PREFIX="${PREFIX}" LIBRARY_REL=lib PKGCONFIG_REL=lib
  make PREFIX="${PREFIX}" LIBRARY_REL=lib PKGCONFIG_REL=lib install
  popd >/dev/null
fi

build_autotools_dep "libsodium" \
  "https://github.com/jedisct1/libsodium/releases/download/1.0.20-RELEASE/libsodium-1.0.20.tar.gz" \
  "${PREFIX}/lib/pkgconfig/libsodium.pc"

build_autotools_dep "oniguruma" \
  "https://github.com/kkos/oniguruma/releases/download/v6.9.10/onig-6.9.10.tar.gz" \
  "${PREFIX}/lib/pkgconfig/oniguruma.pc"

build_autotools_dep "sqlite" \
  "https://www.sqlite.org/2025/sqlite-autoconf-3480000.tar.gz" \
  "${PREFIX}/lib/pkgconfig/sqlite3.pc"

build_autotools_dep "libxml2" \
  "https://download.gnome.org/sources/libxml2/2.13/libxml2-2.13.6.tar.xz" \
  "${PREFIX}/lib/pkgconfig/libxml-2.0.pc" \
  --without-python --without-lzma --without-icu

build_autotools_dep "curl" \
  "https://curl.se/download/curl-8.12.1.tar.xz" \
  "${PREFIX}/lib/pkgconfig/libcurl.pc" \
  "${CURL_SSL_FLAG}" --with-zlib --without-libpsl --without-brotli --without-zstd \
  --without-libidn2 --without-nghttp2 --disable-ldap --disable-ldaps --disable-manual

# GD image stack: libpng, libjpeg-turbo, libwebp, freetype (private in ${PREFIX}/lib)
build_autotools_dep "libpng" \
  "https://download.sourceforge.net/libpng/libpng-1.6.47.tar.xz" \
  "${PREFIX}/lib/pkgconfig/libpng16.pc" \
  --enable-shared --disable-static

build_cmake_dep "libjpeg-turbo" \
  "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.1.0/libjpeg-turbo-3.1.0.tar.gz" \
  "${PREFIX}/lib/pkgconfig/libjpeg.pc" \
  -DENABLE_SHARED=ON \
  -DENABLE_STATIC=OFF \
  -DWITH_TURBOJPEG=OFF \
  -DREQUIRE_SIMD=OFF

build_cmake_dep "libwebp" \
  "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.5.0.tar.gz" \
  "${PREFIX}/lib/pkgconfig/libwebp.pc" \
  -DWEBP_BUILD_ANIM_UTILS=OFF \
  -DWEBP_BUILD_CWEBP=OFF \
  -DWEBP_BUILD_DWEBP=OFF \
  -DWEBP_BUILD_GIF2WEBP=OFF \
  -DWEBP_BUILD_IMG2WEBP=OFF \
  -DWEBP_BUILD_VWEBP=OFF \
  -DWEBP_BUILD_WEBPINFO=OFF \
  -DWEBP_BUILD_LIBWEBPMUX=ON \
  -DWEBP_BUILD_WEBPMUX=OFF \
  -DWEBP_BUILD_EXTRAS=OFF

build_autotools_dep "freetype" \
  "https://download.savannah.gnu.org/releases/freetype/freetype-2.13.3.tar.xz" \
  "${PREFIX}/lib/pkgconfig/freetype2.pc" \
  --enable-shared --disable-static --with-zlib=yes --with-png=yes \
  --without-bzip2 --without-harfbuzz --without-brotli

# ICU for intl.so
if [[ ! -f "${PREFIX}/lib/pkgconfig/icu-uc.pc" ]]; then
  echo "Building private icu4c into ${PREFIX}..."
  curl -fsSL --retry 3 -o "${DEPS_SRC}/icu4c.tgz" \
    "https://github.com/unicode-org/icu/releases/download/release-76-1/icu4c-76_1-src.tgz"
  work="${DEPS_SRC}/work-icu4c"
  rm -rf "${work}"
  mkdir -p "${work}"
  tar -xf "${DEPS_SRC}/icu4c.tgz" -C "${work}"
  pushd "${work}/icu/source" >/dev/null
  ./configure --prefix="${PREFIX}" --libdir="${PREFIX}/lib" \
    --disable-samples --disable-tests --disable-extras --disable-rpath
  make -j"${JOBS}"
  make install
  popd >/dev/null
  rm -rf "${work}"
fi

# GMP for gmp.so (portable x86_64 fat binary / portable aarch64 C)
if [[ ! -f "${PREFIX}/lib/pkgconfig/gmp.pc" ]]; then
  (
    export CFLAGS="${CFLAGS} -std=gnu11"
    build_autotools_dep "gmp" \
      "https://ftp.gnu.org/gnu/gmp/gmp-6.3.0.tar.xz" \
      "${PREFIX}/lib/pkgconfig/gmp.pc" \
      --enable-shared --disable-static "${GMP_ARCH_FLAGS[@]}"
  )
fi

# PostgreSQL client library (libpq) for pgsql.so & pdo_pgsql.so
if [[ ! -f "${PREFIX}/lib/pkgconfig/libpq.pc" ]]; then
  echo "Building private postgresql libpq into ${PREFIX}..."
  curl -fsSL --retry 3 -o "${DEPS_SRC}/postgresql.tar.bz2" \
    "https://ftp.postgresql.org/pub/source/v16.8/postgresql-16.8.tar.bz2"
  work="${DEPS_SRC}/work-libpq"
  rm -rf "${work}"
  mkdir -p "${work}"
  tar -xf "${DEPS_SRC}/postgresql.tar.bz2" -C "${work}"
  src="$(find "${work}" -maxdepth 1 -mindepth 1 -type d | head -n1)"
  pushd "${src}" >/dev/null
  ./configure --prefix="${PREFIX}" --libdir="${PREFIX}/lib" \
    --with-openssl --without-readline --without-zlib --without-icu
  make -C src/common -j"${JOBS}"
  make -C src/port -j"${JOBS}"
  make -C src/interfaces/libpq -j"${JOBS}"
  make -C src/interfaces/libpq install
  make -C src/include install
  make -C src/bin/pg_config -j"${JOBS}"
  make -C src/bin/pg_config install
  popd >/dev/null
  rm -rf "${work}"
fi

# OpenLDAP client libraries (libldap/liblber) for ldap.so
if [[ ! -f "${PREFIX}/lib/pkgconfig/ldap.pc" ]]; then
  echo "Building private openldap into ${PREFIX}..."
  curl -fsSL --retry 3 -o "${DEPS_SRC}/openldap.tgz" \
    "https://www.openldap.org/software/download/OpenLDAP/openldap-release/openldap-2.6.9.tgz"
  work="${DEPS_SRC}/work-openldap"
  rm -rf "${work}"
  mkdir -p "${work}"
  tar -xf "${DEPS_SRC}/openldap.tgz" -C "${work}"
  src="$(find "${work}" -maxdepth 1 -mindepth 1 -type d | head -n1)"
  pushd "${src}" >/dev/null
  ./configure --prefix="${PREFIX}" --libdir="${PREFIX}/lib" \
    --enable-shared --disable-static --disable-slapd --disable-backends \
    --disable-overlays --with-tls=openssl --without-cyrus-sasl
  make depend
  make -C include -j"${JOBS}"
  make -C libraries -j"${JOBS}"
  make -C include install
  make -C libraries install
  popd >/dev/null
  rm -rf "${work}"
fi

# libmemcached-awesome for memcached.so
build_cmake_dep "libmemcached" \
  "https://github.com/awesomized/libmemcached/archive/refs/tags/1.1.4.tar.gz" \
  "${PREFIX}/lib/pkgconfig/libmemcached.pc" \
  -DBUILD_DOCS=OFF \
  -DBUILD_TESTING=OFF \
  -DENABLE_MEMASLAP=OFF \
  -DENABLE_SASL=OFF \
  -DENABLE_HASH_FNV64=ON \
  -DENABLE_HASH_HSIEH=ON \
  -DENABLE_HASH_MURMUR=ON

# ImageMagick (single-library without openmp/modules) for imagick.so
build_autotools_dep "ImageMagick" \
  "https://github.com/ImageMagick/ImageMagick/archive/refs/tags/7.1.1-44.tar.gz" \
  "${PREFIX}/lib/pkgconfig/MagickWand.pc" \
  --enable-shared --disable-static --disable-openmp --without-modules --disable-docs \
  --without-x --without-perl --without-magick-plus-plus \
  --with-png=yes --with-jpeg=yes --with-webp=yes --with-freetype=yes --with-zlib=yes --with-xml=yes \
  --without-bzlib --without-lzma --without-zstd --without-lcms --without-tiff --without-heic \
  --without-raw --without-lqr --without-pango --without-rsvg --without-djvu --without-openexr \
  --without-openjp2 --without-jxl --without-fontconfig --without-fftw --without-gslib \
  --without-wmf --without-raqm --without-umem --without-jemalloc --without-tcmalloc \
  --without-gvc --without-flif --without-zip

rm -f "${PREFIX}/lib"/*.la

if command -v patchelf >/dev/null 2>&1; then
  for so in "${PREFIX}/lib"/*.so*; do
    [[ -f "${so}" && ! -L "${so}" ]] || continue
    # shellcheck disable=SC2016
    patchelf --set-rpath '$ORIGIN' "${so}" 2>/dev/null || true
  done
fi

echo "Private dependency prefix prepared under ${PREFIX}/lib"
