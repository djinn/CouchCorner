# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# PostgreSQL 17 for CouchCorner.
#
#   podman build -f deployment/docker/postgres.Dockerfile -t couchcorner-postgres:0.13.0 .
#   podman run -d -e POSTGRES_PASSWORD=... -p 5432:5432 couchcorner-postgres:0.13.0
#
# The official image plus three things a CouchCorner deployment otherwise has to do by hand:
#
#   1. `conf.d` exists and is included, so settings can be mounted instead of appended to
#      postgresql.conf;
#   2. the container-sized tuning from deployment/postgres/00-couchcorner-container.conf is
#      active (the 8 GB host file is installed beside it as a sample, not applied);
#   3. `pg_isready` is the container health check.
#
# Nothing CouchCorner needs is an extension: no pg_cron, no pg_stat_statements, no event
# triggers. The image is stock PostgreSQL 17 with the storage settings a gateway expects.

FROM docker.io/library/postgres:17.2-bookworm

# Include a drop-in directory. The official image copies postgresql.conf.sample into PGDATA on
# first start, so appending here affects freshly initialised data directories and nothing else.
RUN mkdir -p /etc/postgresql/conf.d \
 && printf "\n# CouchCorner: drop-in settings (mounted or baked below)\ninclude_dir = '/etc/postgresql/conf.d'\n" \
      >> /usr/share/postgresql/postgresql.conf.sample

COPY deployment/postgres/00-couchcorner-container.conf /etc/postgresql/conf.d/00-couchcorner.conf

# The host-sized variant, for people who want it, plus the schema-free choice of mounting it:
#   podman run ... -v ./99-couchcorner.conf:/etc/postgresql/conf.d/99-couchcorner.conf:ro
COPY deployment/postgres/99-couchcorner.conf /opt/couchcorner/postgres/99-couchcorner.conf.sample

LABEL org.opencontainers.image.title="couchcorner-postgres" \
      org.opencontainers.image.description="PostgreSQL 17 with the storage settings a CouchCorner gateway expects" \
      org.opencontainers.image.source="https://github.com/djinn/CouchCorner" \
      org.opencontainers.image.licenses="MIT"

HEALTHCHECK --interval=10s --timeout=5s --start-period=20s --retries=10 \
  CMD pg_isready -U "${POSTGRES_USER:-postgres}" -d "${POSTGRES_DB:-postgres}" || exit 1

# The base image's entrypoint and default command are unchanged on purpose: this image must behave
# like the image everybody already knows how to run.
