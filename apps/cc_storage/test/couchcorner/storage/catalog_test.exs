defmodule CouchCorner.Storage.CatalogTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias CouchCorner.Core.Namespace
  alias CouchCorner.Storage.Catalog

  test "the default bucket, scope and collection always resolve" do
    assert {:ok, ns} = Catalog.resolve(%Namespace{bucket: "default"})
    assert ns.collection_id > 0
    assert ns.scope == "_default"
    assert ns.collection == "_default"
  end

  test "unknown keyspaces produce a typed error" do
    assert {:error, %{kind: :keyspace_not_found}} =
             Catalog.resolve(%Namespace{bucket: "default", scope: "nope", collection: "nope"})
  end

  test "scope and collection creation allocate distinct protocol ids and bump the manifest" do
    bucket = unique_name("catalog")
    assert {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)

    assert {:ok, %{id: scope_id, protocol_uid: scope_uid}} =
             Catalog.create_scope(bucket, "inventory", :admin)

    assert {:ok, %{protocol_uid: coll_uid}} =
             Catalog.create_collection(bucket, "inventory", "profiles", pool: :admin)

    assert scope_uid >= 8
    assert coll_uid > scope_uid
    assert scope_id > 0

    assert {:ok, manifest} = Catalog.manifest(bucket)
    assert manifest.uid > 0
    by_name = Map.new(manifest.scopes, &{&1.name, &1})

    assert %{collections: [%{name: "profiles", uid: profile_uid}]} = by_name["inventory"]
    assert %{collections: [%{name: "_default"}]} = by_name["_default"]
    assert profile_uid == coll_uid
  end

  test "duplicate scope and collection creation is a conflict, not a silent success" do
    bucket = unique_name("dupes")
    {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)
    {:ok, _} = Catalog.create_scope(bucket, "s", :admin)
    assert {:error, %{kind: :conflict}} = Catalog.create_scope(bucket, "s", :admin)

    {:ok, _} = Catalog.create_collection(bucket, "s", "c", pool: :admin)
    assert {:error, %{kind: :conflict}} = Catalog.create_collection(bucket, "s", "c", pool: :admin)
  end

  test "collections cannot be created in a missing scope" do
    bucket = unique_name("missing")
    {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)

    assert {:error, %{kind: :keyspace_not_found}} =
             Catalog.create_collection(bucket, "nope", "c", pool: :admin)
  end

  test "the database rejects a collection attached to a foreign bucket" do
    bucket = unique_name("trigger")
    {:ok, b1} = Catalog.create_bucket(bucket, pool: :admin)

    assert_raise RuntimeError, ~r/does not match scope bucket/, fn ->
      CouchCorner.Storage.Pools.query!(
        :admin,
        """
        INSERT INTO cc_catalog.collections (scope_id, bucket_id, protocol_uid, name)
        SELECT s.id, s.bucket_id + 1, 999, 'bad' FROM cc_catalog.scopes s WHERE s.bucket_id = $1 LIMIT 1
        """,
        [b1.id]
      )
    end
  end

  test "deleting a non-empty scope is refused" do
    bucket = unique_name("scope-del")
    {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)
    {:ok, _} = Catalog.create_scope(bucket, "s", :admin)
    {:ok, _} = Catalog.create_collection(bucket, "s", "c", pool: :admin)

    assert {:error, %{kind: :conflict}} = Catalog.delete_scope(bucket, "s", :admin)
    assert :ok = Catalog.delete_collection(bucket, "s", "c", :admin)
    assert :ok = Catalog.delete_scope(bucket, "s", :admin)
  end

  test "collection ids resolve back to a namespace" do
    bucket = unique_name("uid")
    {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)
    {:ok, _} = Catalog.create_scope(bucket, "s", :admin)
    {:ok, %{protocol_uid: uid}} = Catalog.create_collection(bucket, "s", "c", pool: :admin)

    assert {:ok, ns} = Catalog.collection_by_uid(bucket, uid)
    assert {ns.bucket, ns.scope, ns.collection} == {bucket, "s", "c"}
    assert {:error, %{kind: :unknown_collection}} = Catalog.collection_by_uid(bucket, 99_999)
  end

  # Buckets outlive the test run, so names must be unique across runs, not just within a VM.
  defp unique_name(prefix),
    do: "#{prefix}-#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}"
end
