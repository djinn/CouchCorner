# Build stage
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

# Runtime stage
FROM debian:bookworm-slim AS runtime

ENV LANG=C.UTF-8 \
    RELEASE_DISTRIBUTION=none \
    HOME=/opt/couchcorner

RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++6 openssl libncurses6 locales ca-certificates \
    && rm -rf /var/lib/apt/lists/* \
    && groupadd -r couchcorner \
    && useradd -r -g couchcorner -d /opt/couchcorner -s /usr/sbin/nologin couchcorner

WORKDIR /opt/couchcorner
COPY --from=build --chown=couchcorner:couchcorner /src/_build/prod/rel/couchcorner ./

USER couchcorner
EXPOSE 11207 11210 18091 8091 18093 8093 9090

HEALTHCHECK --interval=15s --timeout=3s --start-period=30s \
  CMD ["/opt/couchcorner/bin/couchcorner", "rpc", "CouchCorner.Health.ready?()"]

ENTRYPOINT ["/opt/couchcorner/bin/couchcorner"]
CMD ["start"]
