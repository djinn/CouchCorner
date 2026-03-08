#!/usr/bin/env bash
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

#
# Smoke tests for the packaged images.
#
#   # PostgreSQL and the gateway in one container
#   deployment/docker/smoke-test.sh allinone localhost/couchcorner-allinone:0.13.0
#
#   # The gateway image against the packaged PostgreSQL image
#   deployment/docker/smoke-test.sh gateway \
#       localhost/couchcorner:0.13.0 localhost/couchcorner-postgres:0.13.0
#
# Works with podman (the CI default) and with docker, because the commands used here are the same
# in both; set CC_CONTAINER_ENGINE to override the choice.
#
# What it asserts, in this order: the container reports healthy on the gateway's own probe, a
# document written over the binary protocol reads back, SQL++ sees it, and the management API
# answers an authenticated request. What it does not assert: performance, TLS, or anything a
# conformance run covers.
set -euo pipefail

ENGINE=${CC_CONTAINER_ENGINE:-$(command -v podman || command -v docker)}
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# The client checks below import the protocol clients from conformance/, so the script must know
# where the repository is however it was invoked (CI runs it from the root; a human may not).
export CC_ROOT="$ROOT"
KIND=${1:?usage: smoke-test.sh allinone|gateway IMAGE [POSTGRES_IMAGE]}
IMAGE=${2:?image reference}
POSTGRES_IMAGE=${3:-}

NAME_PREFIX="cc-smoke-$$"
NETWORK="${NAME_PREFIX}-net"
PASSWORD="smoke-secret-$$"
KV_PORT=${CC_SMOKE_KV_PORT:-21210}
QUERY_PORT=${CC_SMOKE_QUERY_PORT:-28093}
MGMT_PORT=${CC_SMOKE_MGMT_PORT:-28091}

cleanup() {
  "$ENGINE" rm -f "${NAME_PREFIX}-app" "${NAME_PREFIX}-db" >/dev/null 2>&1 || true
  "$ENGINE" network rm "$NETWORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

log() { printf '[smoke] %s\n' "$*"; }

wait_healthy() {
  local url=$1 deadline=$((SECONDS + 180))
  while [ $SECONDS -lt $deadline ]; do
    if curl -fsS --max-time 2 "$url" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  log "timed out waiting for $url"
  "$ENGINE" logs "${NAME_PREFIX}-app" 2>&1 | tail -40 || true
  return 1
}

check_client() {
  local host=$1 kv=$2 query=$3 mgmt=$4
  python3 - "$host" "$kv" "$query" "$mgmt" "$PASSWORD" <<'PY'
import base64
import json
import os
import sys
import urllib.request

sys.path.insert(0, os.path.join(os.environ["CC_ROOT"], "conformance"))
import memcached
import query as query_client

host, kv_port, query_port, mgmt_port, password = sys.argv[1:6]

kv = memcached.connect(host, int(kv_port), "application", password, "default")
assert kv.set(b"smoke-001", b'{"site":"smoke","bikes":3}', flags=0, expiry=0).status == 0, "set failed"
value = kv.get(b"smoke-001").value
assert value == b'{"site":"smoke","bikes":3}', value
print("[smoke] KV set/get ok")

q = query_client.Client(host, int(query_port), "application", password)
status, body = q.execute(
    "SELECT RAW d.bikes FROM `default`._default._default d WHERE d.site = 'smoke'"
)
assert status == 200 and body["results"] == [3], (status, body)
print("[smoke] SQL++ ok")

request = urllib.request.Request("http://%s:%s/pools/default" % (host, mgmt_port))
token = base64.b64encode(("application:%s" % password).encode()).decode()
request.add_header("Authorization", "Basic " + token)
with urllib.request.urlopen(request, timeout=10) as response:
    assert response.status == 200
    document = json.load(response)
assert document["nodes"][0]["thisNode"] is True
print("[smoke] management ok")
PY
}

case "$KIND" in
  allinone)
    log "running $IMAGE"
    "$ENGINE" run -d --name "${NAME_PREFIX}-app" \
      -p "127.0.0.1:${KV_PORT}:11210" \
      -p "127.0.0.1:${QUERY_PORT}:8093" \
      -p "127.0.0.1:${MGMT_PORT}:8091" \
      -e CC_SEED_PASSWORD="$PASSWORD" \
      "$IMAGE" >/dev/null

    wait_healthy "http://127.0.0.1:${MGMT_PORT}/couchcorner/v1/health"
    log "health ok"
    check_client 127.0.0.1 "$KV_PORT" "$QUERY_PORT" "$MGMT_PORT"
    ;;

  gateway)
    [ -n "$POSTGRES_IMAGE" ] || { log "gateway smoke needs the PostgreSQL image as the third argument"; exit 2; }

    "$ENGINE" network create "$NETWORK" >/dev/null
    log "running $POSTGRES_IMAGE and $IMAGE"

    "$ENGINE" run -d --name "${NAME_PREFIX}-db" --network "$NETWORK" --network-alias db \
      -e POSTGRES_USER=couchcorner -e POSTGRES_PASSWORD="$PASSWORD" -e POSTGRES_DB=couchcorner \
      "$POSTGRES_IMAGE" >/dev/null

    # Wait for the database before starting the gateway: the gateway would start anyway and retry,
    # but a smoke test that reports "unhealthy" during a normal boot is a bad smoke test.
    deadline=$((SECONDS + 120))
    until "$ENGINE" exec "${NAME_PREFIX}-db" pg_isready -U couchcorner -d couchcorner >/dev/null 2>&1; do
      [ $SECONDS -lt $deadline ] || { log "PostgreSQL did not become ready"; exit 1; }
      sleep 2
    done

    "$ENGINE" run -d --name "${NAME_PREFIX}-app" --network "$NETWORK" \
      -p "127.0.0.1:${KV_PORT}:11210" \
      -p "127.0.0.1:${QUERY_PORT}:8093" \
      -p "127.0.0.1:${MGMT_PORT}:8091" \
      -e DATABASE_URL="postgres://couchcorner:${PASSWORD}@db:5432/couchcorner" \
      -e CC_ALLOW_PLAINTEXT=true \
      -e CC_AUTO_MIGRATE=true \
      -e CC_AUTO_SEED=true \
      -e CC_SEED_PASSWORD="$PASSWORD" \
      -e CC_ADVERTISED_HOST=127.0.0.1 \
      "$IMAGE" >/dev/null

    wait_healthy "http://127.0.0.1:${MGMT_PORT}/couchcorner/v1/health"
    log "health ok"
    check_client 127.0.0.1 "$KV_PORT" "$QUERY_PORT" "$MGMT_PORT"
    ;;

  *)
    log "unknown kind: $KIND (expected allinone or gateway)"
    exit 2
    ;;
esac

log "PASS: $KIND image $IMAGE"
