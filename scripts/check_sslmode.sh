#!/usr/bin/env bash
# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# Does sslmode mean what it says?
#
# Run against a PostgreSQL that is serving TLS with the Debian/Ubuntu self-signed "snakeoil"
# certificate, which is the hardest case to reason about: a self-signed leaf that is not a CA.
#
# What this demonstrates:
#   require     connects, and pg_stat_ssl says the session is encrypted, without verifying the
#               certificate (libpq semantics);
#   prefer      never falls back to plaintext;
#   disable     connects without TLS;
#   verify-ca   refuses the self-signed leaf, so chain verification is genuinely on;
#   verify-full refuses a name that is not in the certificate, and refuses to run with no CA.
#
# It cannot demonstrate a *successful* verified connection: that needs a certificate signed by a
# CA the client was given, which is what RDS and a properly configured private CA provide.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

DB=postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test
ROOT=/etc/ssl/certs/ssl-cert-snakeoil.pem
CN=$(openssl x509 -in "$ROOT" -noout -subject 2>/dev/null | sed 's/.*CN *= *//')

try() {
  local label=$1 url=$2
  local out full
  full=$(mktemp)
  out=$(DATABASE_URL=$DB timeout 45 mix run --no-start -e "
{:ok, _} = Application.ensure_all_started(:cc_storage)
{:ok, _} =
  CouchCorner.Storage.Pools.child_specs(url: \"$url\", sizes: %{kv: 1, query: 1, admin: 1, migration: 1})
  |> Supervisor.start_link(strategy: :one_for_one)
case CouchCorner.Storage.Pools.query(:admin, \"SELECT ssl FROM pg_stat_ssl WHERE pid = pg_backend_pid()\", [], timeout: 3_000) do
  {:ok, result} -> IO.puts(\"CONNECTED ssl=#{inspect(hd(result.rows))}\")
  {:error, error} -> IO.puts(\"REFUSED   #{error.kind}\")
end
" 2>&1 | tee "$full" | grep -E "^(CONNECTED|REFUSED)" | tail -1)
  if [ -z "$out" ] && grep -q "requires sslrootcert" "$full"; then
    out="REFUSED   config (sslmode=$label needs sslrootcert)"
  fi
  rm -f "$full"
  printf '%-18s %s\n' "$label" "${out:-no answer}"
}

echo "server certificate: CN=$CN (self-signed, no CA bit)"
try "require" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=require"
try "prefer" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=prefer"
try "disable" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=disable"
try "verify-ca" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=verify-ca&sslrootcert=$ROOT"
try "verify-full(ip)" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=verify-full&sslrootcert=$ROOT"
try "verify-full(no CA)" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=verify-full"
try "verify-ca(missing)" "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner_test?sslmode=verify-ca&sslrootcert=/nonexistent/ca.pem"
