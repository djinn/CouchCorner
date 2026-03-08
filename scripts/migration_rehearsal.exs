# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

# Rehearses an offline migration over the data a synthetic workload produced.
#
#   DATABASE_URL=... mix run scripts/migration_rehearsal.exs
#
# It exports one collection, verifies the files, imports into a second collection and compares
# the imported documents with the export. This is the same path a cutover would take; running it
# against a few thousand application-shaped documents is the point, because the format bugs that
# matter (binary bodies, absolute expiry, large chunks) do not appear in a three-document test.

url =
  System.get_env("DATABASE_URL") ||
    Application.get_env(:cc_storage, :database_url) ||
    "postgres://couchcorner:couchcorner@127.0.0.1:5432/couchcorner"

bucket = System.get_env("CC_BUCKET", "default")
scope = System.get_env("CC_MIGRATION_SCOPE", "app")
source = System.get_env("CC_MIGRATION_SOURCE", "profiles")
target = System.get_env("CC_MIGRATION_TARGET", "profiles_copy")
directory = System.get_env("CC_MIGRATION_DIR", "/tmp/couchcorner-rehearsal")

Application.put_env(:cc_storage, :database_url, url)

alias CouchCorner.Core.Namespace
alias CouchCorner.Migration
alias CouchCorner.Storage.{CASAllocator, Catalog, Pools, Schema}

Schema.migrate!(url: url)

unless Pools.up?(:kv) do
  children = Pools.child_specs(url: url, sizes: %{kv: 8, query: 2, admin: 2, migration: 1})
  {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
end

unless Process.whereis(CASAllocator) do
  {:ok, _} = CASAllocator.start_link(block_size: 1_000)
end

resolve = fn collection ->
  {:ok, ns} = Catalog.resolve(%Namespace{bucket: bucket, scope: scope, collection: collection})
  ns
end

case Catalog.create_collection(bucket, scope, target) do
  {:ok, _} -> :ok
  {:error, %{kind: :conflict}} -> :ok
  {:error, error} -> raise "could not create #{target}: #{inspect(error)}"
end

target_ns = resolve.(target)
source_ns = resolve.(source)

# A rehearsal repeats; the target must start empty or the import would skip everything.
Pools.query!(:admin, "DELETE FROM cc_data.documents WHERE collection_id = $1", [
  target_ns.collection_id
])

File.rm_rf!(directory)

timed = fn label, fun ->
  started = System.monotonic_time(:millisecond)
  result = fun.()
  IO.puts("#{label}: #{System.monotonic_time(:millisecond) - started}ms")
  result
end

{:ok, exported} = timed.("export", fn -> Migration.export(source_ns, directory) end)
IO.puts("exported #{exported["records"]} records in #{exported["chunks"]} chunks")

{:ok, verified} = timed.("verify files", fn -> Migration.verify(directory) end)
IO.puts("verified #{verified["chunks"]} chunks")

{:ok, imported} = timed.("import", fn -> Migration.import(directory, target_ns) end)
IO.puts("imported #{imported["written"]} records, skipped #{imported["skipped"]}")

{:ok, report} = timed.("verify imported", fn -> Migration.verify_imported(directory, target_ns) end)

IO.puts("""
checked:   #{report["checked"]}
exported:  #{report["exported"]}
imported:  #{report["imported"]}
missing:   #{length(report["missing"])}
mismatched: #{length(report["mismatched"])}
match:     #{report["match"]}
""")

# A re-run must be a no-op: this is what makes a resumed cutover safe.
{:ok, again} = Migration.import(directory, target_ns)
IO.puts("re-run wrote #{again["written"]} and skipped #{again["skipped"]}")

if report["match"] and again["written"] == 0 and imported["written"] == exported["records"] do
  IO.puts("migration rehearsal: OK")
else
  IO.puts("migration rehearsal: FAILED")
  System.halt(1)
end
