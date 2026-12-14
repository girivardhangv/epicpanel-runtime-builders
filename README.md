# EpicPanel Runtime Builders

Public clean-room container build recipes for open-source server runtimes distributed as verified, self-contained artifacts for EpicPanel:

- `ci/postgresql-builder/build.sh` — PostgreSQL server, contrib extensions, and client CLI (`psql`, `pg_dump`, `pg_restore`, `initdb`)
- `ci/mariadb-builder/build.sh` — MariaDB Server LTS and client tools (`mariadbd`, `mariadb`, `mariadb-dump`, `mariadb-admin`, `mariadb-install-db`)

All builds execute natively on `amd64` (`ubuntu-24.04`) and `arm64` (`ubuntu-24.04-arm`) runners without QEMU emulation across Ubuntu 22.04/24.04, Debian 12/13, Amazon Linux 2023, and Rocky Linux 9 containers. Built archives are subsequently verified, Ed25519-signed, and published through EpicPanel's private release pipeline.
