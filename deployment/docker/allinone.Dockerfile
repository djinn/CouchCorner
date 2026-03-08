# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# CouchCorner all-in-one: PostgreSQL 17 and one gateway in a single image.
#
#   podman build -f deployment/docker/allinone.Dockerfile -t couchcorner-allinone:0.13.0 .
#   podman run -d -p 11210:11210 -p 8091:8091 -p 8093:8093 couchcorner-allinone:0.13.0
#   curl http://127.0.0.1:8091/couchcorner/v1/health
#
# What this is for: seeing a working Couchbase-compatible endpoint in one command, and running the
# conformance suite or an application's smoke tests against something that is not the source tree.
#
# What this is not: a production shape. One container holds the database and the gateway, so a
# restart of either is a restart of both, the data volume is the only state, and nothing can be
# scaled independently. `docs/deployment.md` describes the shapes to run when it matters.
#
# The gateway runs as the `postgres` user (the base image's unprivileged account) and the database
# runs exactly as the official image runs it.

# -- build ---------------------------------------------------------------------------------
FROM elixir:1.18.3-otp-27-slim AS build

ENV MIX_ENV=prod LANG=C.UTF-8

RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential git ca-certificates libssl-dev \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src
RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
COPY config ./config
COPY apps ./apps

RUN mix deps.get --only prod \
    && mix compile \
    && mix release --overwrite

# -- runtime -------------------------------------------------------------------------------
FROM docker.io/library/postgres:17.2-bookworm

ENV LANG=C.UTF-8 \
    HOME=/opt/couchcorner \
    CC_ALLOW_PLAINTEXT=true \
    CC_AUTO_MIGRATE=true \
    CC_AUTO_SEED=true \
    RELEASE_DISTRIBUTION=none

# curl for the health probe; the rest of the release's runtime dependencies are already in the
# PostgreSQL image (libstdc++, openssl, ncurses).
RUN apt-get update && apt-get install -y --no-install-recommends \
      curl ca-certificates libncurses6 \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /etc/postgresql/conf.d \
    && printf "\n# CouchCorner: drop-in settings\ninclude_dir = '/etc/postgresql/conf.d'\n" \
         >> /usr/share/postgresql/postgresql.conf.sample

COPY deployment/postgres/00-couchcorner-container.conf /etc/postgresql/conf.d/00-couchcorner.conf

COPY --from=build /src/_build/prod/rel/couchcorner /opt/couchcorner
COPY deployment/docker/allinone-entrypoint.sh /usr/local/bin/couchcorner-allinone

RUN chmod 0755 /usr/local/bin/couchcorner-allinone \
    && chown -R postgres:postgres /opt/couchcorner

LABEL org.opencontainers.image.title="couchcorner-allinone" \
      org.opencontainers.image.description="PostgreSQL 17 and a CouchCorner gateway in one container, for evaluation" \
      org.opencontainers.image.source="https://github.com/djinn/CouchCorner" \
      org.opencontainers.image.licenses="MIT"

EXPOSE 11210 8091 8093

# The probe is the gateway's own unauthenticated health endpoint, not `pg_isready`: what matters
# is that a client can be served, which requires both processes.
HEALTHCHECK --interval=10s --timeout=5s --start-period=60s --retries=12 \
  CMD curl -fs "http://127.0.0.1:${CC_MANAGEMENT_PLAINTEXT_PORT:-8091}/couchcorner/v1/health" || exit 1

ENTRYPOINT ["/usr/local/bin/couchcorner-allinone"]
