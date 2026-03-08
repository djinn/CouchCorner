#!/usr/bin/env bash
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# A deployment rehearsal: two gateways, one PostgreSQL, no shared Erlang node.
#
# This is what a rolling deployment and a load-balanced pair both look like from PostgreSQL's
# point of view, and it is the shortest way to show that the gateway is stateless:
#
#   1. both gateways start at the same time and both run CC_AUTO_MIGRATE and CC_AUTO_SEED;
#   2. both answer the health probe;
#   3. a document written through the first is read through the second;
#   4. SQL++ agrees across both;
#   5. stopping one leaves the other serving;
#   6. restarting it on the same ports comes back healthy;
#   7. the schema was applied once and the administrator was created once.
#
# Requires: a release built with `MIX_ENV=prod mix release` and a PostgreSQL superuser-ish role
# that can create a database. Set CC_REHEARSAL_DB to point somewhere else.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
REL=$ROOT/_build/prod/rel/couchcorner/bin/couchcorner
PG=${CC_REHEARSAL_PG:-postgres://couchcorner:couchcorner@127.0.0.1:5432}
DB_NAME=${CC_REHEARSAL_DB:-couchcorner_deploy_test}
DB_URL=$PG/$DB_NAME
CONFORMANCE=$ROOT/conformance
LOG_DIR=$(mktemp -d)
PIDS=()

cleanup() {
  for pid in "${PIDS[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  sleep 1
  rm -rf "$LOG_DIR"
}
trap cleanup EXIT

start_gateway() {
  local name=$1 kv=$2 query=$3 mgmt=$4
  DATABASE_URL=$DB_URL \
  CC_ALLOW_PLAINTEXT=true \
  CC_AUTO_MIGRATE=true \
  CC_AUTO_SEED=true \
  CC_SEED_USERNAME=application \
  CC_SEED_PASSWORD=hunter2 \
  CC_ADVERTISED_HOST=127.0.0.1 \
  CC_NODE_NAME=$name \
  RELEASE_DISTRIBUTION=name \
  RELEASE_NODE=$name@127.0.0.1 \
  RELEASE_COOKIE=deployment-rehearsal \
  CC_KV_PLAINTEXT_PORT=$kv \
  CC_QUERY_PLAINTEXT_PORT=$query \
  CC_MANAGEMENT_PLAINTEXT_PORT=$mgmt \
  CC_POOL_KV=8 CC_POOL_QUERY=4 CC_POOL_ADMIN=2 CC_POOL_MIGRATION=2 \
  CC_EXPIRATION_INTERVAL_MS=1000 \
    nohup "$REL" start > "$LOG_DIR/$name.log" 2>&1 < /dev/null &
  PIDS+=($!)
}

wait_healthy() {
  local mgmt=$1
  for _ in $(seq 1 80); do
    if curl -fsS "http://127.0.0.1:$mgmt/couchcorner/v1/health" > /dev/null 2>&1; then return 0; fi
    sleep 0.5
  done
  echo "FAIL: gateway on $mgmt never became healthy" >&2
  cat "$LOG_DIR"/*.log >&2
  exit 1
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# A gateway left running from an earlier attempt holds both the ports and the database, and a
# rehearsal that silently talks to the previous attempt is worse than one that refuses.
for port in 8091 8092 8093 8094 11210 11211; do
  if ss -ltn "sport = :$port" | grep -q LISTEN; then
    fail "port $port is already in use; stop the gateway that owns it first (pgrep -af couchcorner)"
  fi
done

echo "== fresh database $DB_NAME"
psql "$PG/postgres" -q \
  -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE datname = '$DB_NAME'" \
  -c "DROP DATABASE IF EXISTS $DB_NAME" \
  -c "CREATE DATABASE $DB_NAME"

echo "== two gateways start concurrently, both asking for migrations and seeding"
start_gateway cc-a 11210 8093 8091
start_gateway cc-b 11211 8094 8092
wait_healthy 8091
wait_healthy 8092
echo "both healthy"

echo "== health"
curl -fsS http://127.0.0.1:8091/couchcorner/v1/health
echo
curl -fsS http://127.0.0.1:8092/couchcorner/v1/health
echo

echo "== both gateways report a cluster configuration"
for port in 8091 8092; do
  curl -fsS -u application:hunter2 "http://127.0.0.1:$port/pools/default" > /dev/null ||
    fail "pools/default on $port"
done
echo "pools/default readable on both"

echo "== write through cc-a, read through cc-b, query on both"
cd "$CONFORMANCE"
python3 - <<'PY'
import sys
sys.path.insert(0, ".")
import memcached, query

a = memcached.connect("127.0.0.1", 11210, "application", "hunter2", "default")
b = memcached.connect("127.0.0.1", 11211, "application", "hunter2", "default")

key = b"deployment-rehearsal"
assert a.set(key, b'{"site":"indiranagar","bikes":4}', flags=0, expiry=0).status == 0
assert b.get(key).value.startswith(b'{"site"'), "document written on cc-a is not on cc-b"
print("KV   written on cc-a:11210, read on cc-b:11211")

q_a = query.Client("127.0.0.1", 8093, "application", "hunter2")
q_b = query.Client("127.0.0.1", 8094, "application", "hunter2")

status, body = q_a.execute("SELECT RAW COUNT(*) FROM `default`._default._default")
assert status == 200 and body["results"] == [1], body

status, body = q_b.execute(
    "SELECT RAW d.bikes FROM `default`._default._default d WHERE d.site = 'indiranagar'"
)
assert status == 200 and body["results"] == [4], body
print("SQL++ same document counted and projected on both gateways")
PY

echo "== stop cc-a: cc-b keeps serving"
kill "${PIDS[0]}"
for _ in $(seq 1 40); do kill -0 "${PIDS[0]}" 2>/dev/null || break; sleep 0.5; done
curl -fsS http://127.0.0.1:8092/couchcorner/v1/health > /dev/null || fail "cc-b died with cc-a"
cd "$CONFORMANCE"
python3 - <<'PY'
import sys
sys.path.insert(0, ".")
import memcached

client = memcached.connect("127.0.0.1", 11211, "application", "hunter2", "default")
assert client.get(b"deployment-rehearsal").value.startswith(b'{"site"')
print("KV   still readable through the surviving gateway")
PY

echo "== restart cc-a on the same ports"
start_gateway cc-a 11210 8093 8091
wait_healthy 8091
echo "cc-a healthy again"

echo "== the schema was applied once and the administrator created once"
documents=$(psql "$DB_URL" -tAc "select count(*) from cc_data.documents")
users=$(psql "$DB_URL" -tAc "select count(*) from cc_security.users where username = 'application'")
echo "documents=$documents users=$users"
[ "$documents" = "1" ] || fail "expected exactly one document, found $documents"
[ "$users" = "1" ] || fail "expected exactly one administrator, found $users"

errors=$(grep -h "\[error\]" "$LOG_DIR"/*.log | wc -l)
echo "errors in gateway logs: $errors"
[ "$errors" = "0" ] || fail "gateways logged errors"

echo
echo "deployment rehearsal: OK (two gateways, one database, no shared node)"
