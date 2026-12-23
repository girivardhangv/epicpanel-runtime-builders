#!/usr/bin/env bash
set -euo pipefail

# Verifies ELF/ABI cleanliness, checks no forbidden libc or build-host paths leaked,
# enforces strict Tier-1 vs bundled-private shared library boundaries across binaries
# AND shared extensions, queries Zend Module API, and runtime-loads every shared extension.
PREFIX="${1:?php runtime prefix required}"
TARGET="${2:-${TARGET:-}}"
PHP_BIN="${PREFIX}/bin/php"
FPM_BIN="${PREFIX}/sbin/php-fpm"

IS_MUSL=0
if [[ "${TARGET}" == *musl* ]] \
  || find /lib /usr/lib -maxdepth 1 -name 'ld-musl-*' 2>/dev/null | grep -q . \
  || ldd "${PHP_BIN}" 2>&1 | grep -qi musl; then
  IS_MUSL=1
fi

is_tier1_system_lib() {
  local lib="$1"
  if [[ "${IS_MUSL}" -eq 1 ]]; then
    case "${lib}" in
      libc.musl-*.so.*|ld-musl-*.so.*|libgcc_s.so.*|libstdc++.so.*|libz.so.*|libssl.so.*|libcrypto.so.*)
        return 0 ;;
      *) return 1 ;;
    esac
  else
    case "${lib}" in
      libc.so.6|libm.so.6|libpthread.so.0|libdl.so.2|librt.so.1|libresolv.so.2|libgcc_s.so.1|libstdc++.so.6|libz.so.1|libssl.so.3|libcrypto.so.3|ld-linux-x86-64.so.2|ld-linux-aarch64.so.1)
        return 0 ;;
      *) return 1 ;;
    esac
  fi
}

check_elf_deps() {
  local elf="$1"
  if command -v readelf >/dev/null 2>&1; then
    local rpath
    rpath="$(readelf -d "${elf}" 2>/dev/null | grep -E 'RPATH|RUNPATH' || true)"
    if echo "${rpath}" | grep -qE '/build/|/opt/openssl-30-sysroot|(^|[:\[])RIGIN'; then
      echo "FATAL: invalid or temporary build path leaked into RUNPATH of ${elf}: ${rpath}" >&2
      exit 1
    fi

    local needed_list soname
    needed_list="$(readelf -d "${elf}" 2>/dev/null | sed -n 's/.*Shared library: \[\(.*\)\].*/\1/p' || true)"
    for soname in ${needed_list}; do
      if [[ -e "${PREFIX}/lib/${soname}" ]]; then
        continue
      fi
      if is_tier1_system_lib "${soname}"; then
        continue
      fi
      echo "FATAL: ${elf} requires non-Tier-1 external library '${soname}' that is NOT bundled in ${PREFIX}/lib" >&2
      exit 1
    done
  fi
  if command -v ldd >/dev/null 2>&1; then
    if ldd "${elf}" 2>&1 | grep -q 'not found'; then
      echo "FATAL: unresolved shared library in ${elf}:" >&2
      ldd "${elf}" >&2
      exit 1
    fi
  fi
}

for bin in "${PHP_BIN}" "${FPM_BIN}"; do
  if [[ ! -x "${bin}" ]]; then
    echo "FATAL: missing executable ${bin}" >&2
    exit 1
  fi
  check_elf_deps "${bin}"
done

for so in "${PREFIX}/lib"/*.so* "${PREFIX}/extensions"/*.so; do
  [[ -f "${so}" && ! -L "${so}" ]] || continue
  check_elf_deps "${so}"
done

# On glibc builds, ensure binaries and private libraries never require OpenSSL > 3.0.0 symbols
# (e.g. OPENSSL_3.2.0 from RHEL 9 breaks Ubuntu 22.04/24.04 & Debian 12).
if [[ "${IS_MUSL}" -eq 0 ]] && command -v readelf >/dev/null 2>&1; then
  for elf in "${PHP_BIN}" "${FPM_BIN}" "${PREFIX}/lib"/*.so* "${PREFIX}/extensions"/*.so; do
    [[ -f "${elf}" && ! -L "${elf}" ]] || continue
    bad_ossl="$(readelf -V "${elf}" 2>/dev/null | grep -oE 'OPENSSL_3\.(0\.([3-9]|[1-9][0-9]+)|[1-9][0-9]*\.[0-9]+)' | sort -u || true)"
    if [[ -n "${bad_ossl}" ]]; then
      echo "FATAL: ${elf} requires newer host OpenSSL symbol versions incompatible with Ubuntu 22.04/Debian 12: ${bad_ossl}" >&2
      exit 1
    fi
  done
fi

# Ensure glibc and OpenSSL were NOT accidentally copied into ${PREFIX}/lib.
for forbidden in "libc.so" "ld-linux" "libpthread.so" "libdl.so" "libssl.so" "libcrypto.so"; do
  if find "${PREFIX}/lib" -maxdepth 1 -name "${forbidden}*" 2>/dev/null | grep -q .; then
    echo "FATAL: forbidden system library ${forbidden} found inside bundled ${PREFIX}/lib" >&2
    exit 1
  fi
done

# Verify CLI execution and print Zend Module API for manifest verification.
PHP_VER="$("${PHP_BIN}" -n -r 'echo PHP_VERSION;')"
ZEND_API="$("${PHP_BIN}" -n -i | awk '/^PHP Extension => /{val=$4} END{print val}')"
if [[ -z "${ZEND_API}" ]]; then
  echo "FATAL: unable to query Zend Module API version from ${PHP_BIN} -n -i" >&2
  exit 1
fi

# Verify every compiled shared extension actually loads cleanly in PHP.
for so in "${PREFIX}/extensions"/*.so; do
  [[ -f "${so}" ]] || continue
  ext_name="$(basename "${so}" .so)"
  load_args=("-n" "-d" "extension_dir=${PREFIX}/extensions")
  case "${ext_name}" in
    opcache)
      load_args+=("-d" "zend_extension=opcache.so")
      check_expr="extension_loaded('Zend OPcache') || extension_loaded('opcache')"
      ;;
    xdebug)
      load_args+=("-d" "zend_extension=xdebug.so")
      check_expr="extension_loaded('xdebug')"
      ;;
    redis|memcached)
      load_args+=("-d" "extension=igbinary.so" "-d" "extension=${ext_name}.so")
      check_expr="extension_loaded('${ext_name}')"
      ;;
    *)
      load_args+=("-d" "extension=${ext_name}.so")
      check_expr="extension_loaded('${ext_name}')"
      ;;
  esac
  "${PHP_BIN}" "${load_args[@]}" -r "exit((${check_expr}) ? 0 : 1);"
done

echo "ABI & Extension Load Check Passed: PHP=${PHP_VER}, ZEND_MODULE_API_NO=${ZEND_API}"
