#!/usr/bin/env bash
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

#
# Entrypoint for the all-in-one evaluation image: PostgreSQL and one CouchCorner gateway in a
# single container.
#
# This exists so that "what does CouchCorner look like" is one command with no orchestration, and
# it is not the recommended production shape. In production the database is a database — managed,
# backed up, failed over by people or by a provider — and the gateway is a stateless process
# scaled beside it. See docs/deployment.md.
#
# Behaviour:
#   * PostgreSQL starts under the image's own entrypoint (initdb on first run, then the server);
#   * the gateway starts once `pg_isready` succeeds, and only then binds its listeners;
#   * SIGTERM stops the gateway first (so its pools close), then PostgreSQL in fast mode.
set -euo pipefail

: "${POSTGRES_USER:=couchcorner}"
: "${POSTGRES_PASSWORD:=couchcorner}"
: "${POSTGRES_DB:=couchcorner}"
: "${PGDATA:=/var/lib/postgresql/data}"

export POSTGRES_USER POSTGRES_PASSWORD POSTGRES_DB

# Everything below can be overridden; these are the values that make a bare `podman run` work.
export CC_ALLOW_PLAINTEXT="${CC_ALLOW_PLAINTEXT:-true}"
export CC_AUTO_MIGRATE="${CC_AUTO_MIGRATE:-true}"
export CC_AUTO_SEED="${CC_AUTO_SEED:-true}"
export CC_SEED_USERNAME="${CC_SEED_USERNAME:-application}"
export CC_SEED_PASSWORD="${CC_SEED_PASSWORD:-${POSTGRES_PASSWORD}}"
export CC_ADVERTISED_HOST="${CC_ADVERTISED_HOST:-127.0.0.1}"
export CC_NODE_NAME="${CC_NODE_NAME:-couchcorner-allinone}"
export CC_POOL_KV="${CC_POOL_KV:-8}"
export CC_POOL_QUERY="${CC_POOL_QUERY:-4}"
export CC_POOL_ADMIN="${CC_POOL_ADMIN:-2}"
export CC_POOL_MIGRATION="${CC_POOL_MIGRATION:-2}"
export RELEASE_DISTRIBUTION="${RELEASE_DISTRIBUTION:-none}"
export HOME="${HOME:-/opt/couchcorner}"

export DATABASE_URL="${DATABASE_URL:-postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@127.0.0.1:5432/${POSTGRES_DB}}"

log() { printf '[couchcorner-allinone] %s\n' "$*"; }

gateway_pid=""
postgres_pid=""
stopping=0

shutdown() {
  [ "$stopping" = 1 ] && return
  stopping=1
  log "shutting down"
  if [ -n "$gateway_pid" ] && kill -0 "$gateway_pid" 2>/dev/null; then
    kill -TERM "$gateway_pid" 2>/dev/null || true
    wait "$gateway_pid" 2>/dev/null || true
  fi
  # Fast mode: roll back open transactions and exit. The gateway is already gone, so nothing is
  # holding a session open by this point.
  gosu postgres pg_ctl -D "$PGDATA" -m fast -w stop >/dev/null 2>&1 || true
  if [ -n "$postgres_pid" ] && kill -0 "$postgres_pid" 2>/dev/null; then
    kill -TERM "$postgres_pid" 2>/dev/null || true
    wait "$postgres_pid" 2>/dev/null || true
  fi
  log "stopped"
}

# A `podman stop` / `docker stop` is a request to stop, not a crash: exit 0 so that orchestration
# and `podman inspect` do not read a normal shutdown as a failure.
trap 'shutdown; exit 0' TERM INT

log "starting PostgreSQL"
/usr/local/bin/docker-entrypoint.sh postgres &
postgres_pid=$!

for _ in $(seq 1 240); do
  if pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
    break
  fi
  if ! kill -0 "$postgres_pid" 2>/dev/null; then
    log "PostgreSQL exited before it was ready"
    exit 1
  fi
  sleep 0.5
done

if ! pg_isready -h 127.0.0.1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" >/dev/null 2>&1; then
  log "PostgreSQL did not become ready"
  exit 1
fi

log "starting CouchCorner at $DATABASE_URL"
gosu postgres /opt/couchcorner/bin/couchcorner start &
gateway_pid=$!

# If either process exits, the container is no longer a working deployment: stop both and let the
# container exit with the failure, rather than serving half of a stack.
set +e
wait -n "$gateway_pid" "$postgres_pid"
status=$?
set -e

if [ "$stopping" = 1 ]; then
  exit 0
fi

log "a process exited (status $status)"
shutdown
exit "$status"
