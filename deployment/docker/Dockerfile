# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# CouchCorner release image.
#
#   docker build -f deployment/docker/Dockerfile -t couchcorner:0.13.0 .
#   docker run -e DATABASE_URL=... -e CC_ALLOW_PLAINTEXT=true -p 11210:11210 -p 8091:8091 \
#     -p 8093:8093 couchcorner:0.13.0
#
# The image contains the OTP release, not a source checkout: no Mix, no Erlang toolchain, no
# compiler. TLS certificates are mounted, never baked in.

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
FROM debian:bookworm-slim AS runtime

ENV LANG=C.UTF-8 \
    HOME=/opt/couchcorner \
    CC_AUTO_MIGRATE=true

RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++6 openssl libncurses6 locales ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -r couchcorner \
    && useradd -r -g couchcorner -d /opt/couchcorner -s /usr/sbin/nologin couchcorner

WORKDIR /opt/couchcorner
COPY --from=build --chown=couchcorner:couchcorner /src/_build/prod/rel/couchcorner ./

USER couchcorner

LABEL org.opencontainers.image.title="couchcorner" \
      org.opencontainers.image.description="The CouchCorner gateway: Couchbase-compatible KV, SQL++ and management on PostgreSQL" \
      org.opencontainers.image.source="https://github.com/djinn/CouchCorner" \
      org.opencontainers.image.licenses="MIT"

EXPOSE 11207 11210 18091 8091 18093 8093

# The probe is the unauthenticated health endpoint. It falls back to TLS because a production
# container may have no plaintext listener at all.
HEALTHCHECK --interval=15s --timeout=5s --start-period=45s --retries=3 \
  CMD curl -fs "http://127.0.0.1:${CC_MANAGEMENT_PLAINTEXT_PORT:-8091}/couchcorner/v1/health" \
      || curl -fsk "https://127.0.0.1:${CC_MANAGEMENT_PORT:-18091}/couchcorner/v1/health" \
      || exit 1

ENTRYPOINT ["/opt/couchcorner/bin/couchcorner"]
CMD ["start"]
