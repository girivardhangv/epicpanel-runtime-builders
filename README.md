# EpicPanel Runtime Builders

Public clean-room container build recipes for open-source server runtimes distributed as verified, self-contained artifacts for EpicPanel:

- `ci/apache-builder/build.sh` — Apache HTTPD with `mod_logio` for verified incoming and outgoing HTTP byte accounting
- `ci/nginx-builder/build.sh` — Nginx with HTTP/2, SSL, stream, realip, and PCRE JIT
- `ci/openlitespeed-builder/build.sh` — OpenLiteSpeed with QUIC/HTTP3 and LSAPI
- `ci/postgresql-builder/build.sh` — PostgreSQL server, contrib extensions, and client CLI (`psql`, `pg_dump`, `pg_restore`, `initdb`)
- `ci/mariadb-builder/build.sh` — MariaDB Server LTS and client tools (`mariadbd`, `mariadb`, `mariadb-dump`, `mariadb-admin`, `mariadb-install-db`)
- `ci/redis-builder/build.sh` — Redis server and CLI (`redis-server`, `redis-cli`) with TLS
- `ci/php-builder/scripts/package.sh` — Isolated PHP-FPM/CLI runtimes (8.2–8.6) with bundled private dependencies and PECL extensions
- `ci/nodejs-builder/build.sh` (`Containerfile.rocky9`) — Self-contained Node.js runtimes (including Node.js 26 LTS)
- `ci/python-builder/build.sh` (`Containerfile.rocky9`) — Self-contained CPython (`python3`, `pip3`, `venv`, bundled non-glibc shared libraries, portable POSIX wrappers, automatic host CA discovery)
- `ci/golang-builder/build.sh` — Verified official Go (`go`, `gofmt`) toolchains repackaged into deterministic `.tar.zst` archives

All builds execute natively on `amd64` (`ubuntu-24.04`) and `arm64` (`ubuntu-24.04-arm`) GitHub-hosted public runners without QEMU emulation or private self-hosted runners, and are smoke-tested across Ubuntu 22.04/24.04/26.04, Debian 12/13, Amazon Linux 2023, and Rocky Linux 9/10 containers. Built archives are subsequently verified, Ed25519-signed, and published through EpicPanel's private release pipeline.
