# Copyright (c) 2024-2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Catalog do
  @moduledoc """
  Buckets, scopes, collections and manifests.

  Catalog rows are cheap to read and expensive to get wrong, so the rules that matter live in the
  database: collection/bucket consistency is a trigger, names are unique per parent, protocol
  identifiers are allocated monotonically per bucket under a row lock.

  All functions take an optional pool (default `:kv`) so that management operations can use the
  admin pool and migrations can use their own connection without a second code path.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Storage.{Numeric, Pools}

  @doc """
  Resolve a bucket/scope/collection to identifiers and TTL ceilings. A missing keyspace is a
  typed `:keyspace_not_found` error - never an empty result that a caller might treat as "no
  documents".
  """
  @spec resolve(Namespace.t(), atom()) :: {:ok, Namespace.t()} | {:error, Error.t()}
  def resolve(%Namespace{} = ns, pool \\ :kv) do
    sql = """
    SELECT b.id, s.id, c.id,
           b.name, s.name, c.name,
           b.max_ttl_seconds, c.max_ttl_seconds
    FROM cc_catalog.collections c
    JOIN cc_catalog.scopes s ON s.id = c.scope_id
    JOIN cc_catalog.buckets b ON b.id = c.bucket_id
    WHERE b.name = $1 AND s.name = $2 AND c.name = $3
    """

    case Pools.query(pool, sql, [ns.bucket, ns.scope, ns.collection]) do
      {:ok,
       %Postgrex.Result{
         rows: [
           [
             bucket_id,
             scope_id,
             collection_id,
             bucket,
             scope,
             collection,
             bucket_ttl,
             collection_ttl
           ]
         ]
       }} ->
        {:ok,
         %Namespace{
           ns
           | bucket: bucket,
             scope: scope,
             collection: collection,
             bucket_id: bucket_id,
             scope_id: scope_id,
             collection_id: collection_id,
             bucket_max_ttl: bucket_ttl,
             collection_max_ttl: collection_ttl
         }}

      {:ok, %Postgrex.Result{rows: []}} ->
        {:error,
         Error.new(:keyspace_not_found,
           message: "Keyspace not found in CB datastore: #{Namespace.path(ns)}"
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Fetch a bucket by name."
  @spec get_bucket(String.t(), atom()) :: {:ok, map()} | {:error, Error.t()}
  def get_bucket(name, pool \\ :kv) do
    sql = """
    SELECT id, name, bucket_type, max_ttl_seconds, manifest_uid::text, quota_bytes, created_at
    FROM cc_catalog.buckets WHERE name = $1
    """

    case Pools.query(pool, sql, [name]) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, bucket_row(row)}
      {:ok, %Postgrex.Result{rows: []}} -> {:error, Error.new(:no_bucket)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "All buckets, ordered by name."
  @spec list_buckets(atom()) :: {:ok, [map()]} | {:error, Error.t()}
  def list_buckets(pool \\ :kv) do
    sql = """
    SELECT id, name, bucket_type, max_ttl_seconds, manifest_uid::text, quota_bytes, created_at
    FROM cc_catalog.buckets ORDER BY name
    """

    with {:ok, %Postgrex.Result{rows: rows}} <- Pools.query(pool, sql, []) do
      {:ok, Enum.map(rows, &bucket_row/1)}
    end
  end

  @doc """
  Create a bucket with its `_default` scope and collection in one transaction.
  """
  @spec create_bucket(String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def create_bucket(name, opts \\ []) when is_binary(name) do
    pool = Keyword.get(opts, :pool, :admin)
    max_ttl = Keyword.get(opts, :max_ttl_seconds, 0)

    Pools.transaction(pool, fn conn ->
      bucket =
        case query(
               conn,
               """
               INSERT INTO cc_catalog.buckets (name, bucket_type, max_ttl_seconds, quota_bytes)
               VALUES ($1, 'couchbase', $2, $3)
               ON CONFLICT (name) DO NOTHING
               RETURNING id, name, bucket_type, max_ttl_seconds, manifest_uid::text, quota_bytes, created_at
               """,
               [name, max_ttl, Keyword.get(opts, :quota_bytes)]
             ) do
          {:ok, %Postgrex.Result{rows: [row]}} ->
            bucket_row(row)

          {:ok, %Postgrex.Result{rows: []}} ->
            Pools.rollback(conn, Error.new(:conflict, message: "Bucket already exists"))

          {:error, error} ->
            Pools.rollback(conn, error)
        end

      {:ok, _} =
        query(
          conn,
          "INSERT INTO cc_catalog.scopes (bucket_id, protocol_uid, name) VALUES ($1, 0, '_default')",
          [bucket.id]
        )

      {:ok, _} =
        query(
          conn,
          """
          INSERT INTO cc_catalog.collections (scope_id, bucket_id, protocol_uid, name)
          SELECT id, $1, 0, '_default' FROM cc_catalog.scopes
          WHERE bucket_id = $1 AND name = '_default'
          """,
          [bucket.id]
        )

      bump_manifest!(conn, bucket.id)
      bucket
    end)
  end

  @doc "Delete a bucket and everything the catalog cascades to. Document rows are not cascaded; purge them first."
  @spec delete_bucket(String.t(), atom()) :: :ok | {:error, Error.t()}
  def delete_bucket(name, pool \\ :admin) do
    case Pools.query(pool, "DELETE FROM cc_catalog.buckets WHERE name = $1", [name]) do
      {:ok, %Postgrex.Result{num_rows: 1}} -> :ok
      {:ok, %Postgrex.Result{num_rows: 0}} -> {:error, Error.new(:no_bucket)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Create a scope. Its protocol ID is allocated under the bucket row lock."
  @spec create_scope(String.t(), String.t(), atom()) ::
          {:ok, %{id: integer(), protocol_uid: non_neg_integer()}} | {:error, Error.t()}
  def create_scope(bucket_name, scope_name, pool \\ :admin) do
    Pools.transaction(pool, fn conn ->
      bucket_id = lock_bucket!(conn, bucket_name)
      uid = allocate_protocol_uid!(conn, bucket_id)

      result =
        query(
          conn,
          """
          INSERT INTO cc_catalog.scopes (bucket_id, protocol_uid, name)
          VALUES ($1, $2, $3)
          ON CONFLICT (bucket_id, name) DO NOTHING
          RETURNING id, protocol_uid
          """,
          [bucket_id, uid, scope_name]
        )

      case result do
        {:ok, %Postgrex.Result{rows: [[id, protocol_uid]]}} ->
          bump_manifest!(conn, bucket_id)
          %{id: id, protocol_uid: protocol_uid}

        {:ok, %Postgrex.Result{rows: []}} ->
          Pools.rollback(conn, Error.new(:conflict, message: "Scope already exists"))

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  @doc "Create a collection inside a scope."
  @spec create_collection(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{id: integer(), protocol_uid: non_neg_integer()}} | {:error, Error.t()}
  def create_collection(bucket_name, scope_name, collection_name, opts \\ []) do
    pool = Keyword.get(opts, :pool, :admin)
    max_ttl = Keyword.get(opts, :max_ttl_seconds)

    Pools.transaction(pool, fn conn ->
      bucket_id = lock_bucket!(conn, bucket_name)

      scope_id =
        case query(
               conn,
               "SELECT id FROM cc_catalog.scopes WHERE bucket_id = $1 AND name = $2",
               [bucket_id, scope_name]
             ) do
          {:ok, %Postgrex.Result{rows: [[id]]}} ->
            id

          {:ok, %Postgrex.Result{rows: []}} ->
            Pools.rollback(conn, Error.new(:keyspace_not_found, message: "Scope not found"))

          {:error, error} ->
            Pools.rollback(conn, error)
        end

      uid = allocate_protocol_uid!(conn, bucket_id)

      result =
        query(
          conn,
          """
          INSERT INTO cc_catalog.collections (scope_id, bucket_id, protocol_uid, name, max_ttl_seconds)
          VALUES ($1, $2, $3, $4, $5)
          ON CONFLICT (scope_id, name) DO NOTHING
          RETURNING id, protocol_uid
          """,
          [scope_id, bucket_id, uid, collection_name, max_ttl]
        )

      case result do
        {:ok, %Postgrex.Result{rows: [[id, protocol_uid]]}} ->
          bump_manifest!(conn, bucket_id)
          %{id: id, protocol_uid: protocol_uid}

        {:ok, %Postgrex.Result{rows: []}} ->
          Pools.rollback(conn, Error.new(:conflict, message: "Collection already exists"))

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  @doc "Delete a scope. Fails if it still contains collections other than `_default`."
  @spec delete_scope(String.t(), String.t(), atom()) :: :ok | {:error, Error.t()}
  def delete_scope(bucket_name, scope_name, pool \\ :admin) do
    Pools.transaction(pool, fn conn ->
      bucket_id = lock_bucket!(conn, bucket_name)

      case query(
             conn,
             """
             DELETE FROM cc_catalog.scopes s
             WHERE s.bucket_id = $1 AND s.name = $2
               AND NOT EXISTS (SELECT 1 FROM cc_catalog.collections c WHERE c.scope_id = s.id AND c.name <> '_default')
             RETURNING s.id
             """,
             [bucket_id, scope_name]
           ) do
        {:ok, %Postgrex.Result{num_rows: 1}} ->
          bump_manifest!(conn, bucket_id)
          :ok

        {:ok, %Postgrex.Result{num_rows: 0}} ->
          Pools.rollback(
            conn,
            Error.new(:conflict, message: "Scope is not empty or does not exist")
          )

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      other -> other
    end
  end

  @doc "Delete a collection and bump the manifest. Document purge is the caller's responsibility."
  @spec delete_collection(String.t(), String.t(), String.t(), atom()) :: :ok | {:error, Error.t()}
  def delete_collection(bucket_name, scope_name, collection_name, pool \\ :admin) do
    Pools.transaction(pool, fn conn ->
      bucket_id = lock_bucket!(conn, bucket_name)

      case query(
             conn,
             """
             DELETE FROM cc_catalog.collections c
             USING cc_catalog.scopes s
             WHERE c.scope_id = s.id AND s.bucket_id = $1 AND s.name = $2 AND c.name = $3
               AND c.name <> '_default'
             RETURNING c.id
             """,
             [bucket_id, scope_name, collection_name]
           ) do
        {:ok, %Postgrex.Result{rows: [[collection_id]]}} ->
          bump_manifest!(conn, bucket_id)
          {:purged, collection_id}

        {:ok, %Postgrex.Result{rows: []}} ->
          Pools.rollback(
            conn,
            Error.new(:keyspace_not_found, message: "Collection not found or is _default")
          )

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
    |> case do
      {:ok, {:purged, _id}} -> :ok
      other -> other
    end
  end

  @doc """
  The collection manifest for a bucket: manifest UID plus scope and collection IDs. This is the
  protocol view (see `cc_topology`), not a filesystem listing.
  """
  @spec manifest(String.t(), atom()) :: {:ok, map()} | {:error, Error.t()}
  def manifest(bucket_name, pool \\ :kv) do
    sql = """
    SELECT b.id, b.name, b.manifest_uid::text,
           s.id, s.protocol_uid, s.name,
           c.id, c.protocol_uid, c.name
    FROM cc_catalog.buckets b
    JOIN cc_catalog.scopes s ON s.bucket_id = b.id
    JOIN cc_catalog.collections c ON c.scope_id = s.id
    WHERE b.name = $1
    ORDER BY s.protocol_uid, c.protocol_uid
    """

    case Pools.query(pool, sql, [bucket_name]) do
      {:ok, %Postgrex.Result{rows: []}} ->
        {:error, Error.new(:no_bucket)}

      {:ok, %Postgrex.Result{rows: rows}} ->
        [[bucket_id, name, uid | _] | _] = rows

        scopes_by_id =
          rows
          |> Enum.chunk_by(fn [_b, _bn, _uid, scope_id, _suid, _sn, _c, _cu, _cn] -> scope_id end)
          |> Enum.map(fn chunk ->
            [_, _, _, scope_id, scope_uid, scope_name | _] = hd(chunk)

            %{
              id: scope_id,
              uid: scope_uid,
              name: scope_name,
              collections:
                Enum.map(chunk, fn [_, _, _, _, _, _, cid, cuid, cname] ->
                  %{id: cid, uid: cuid, name: cname}
                end)
            }
          end)

        {:ok, %{bucket: name, bucket_id: bucket_id, uid: Numeric.parse!(uid), scopes: scopes_by_id}}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Look up a collection by its protocol ID within a bucket (used by the KV protocol path)."
  @spec collection_by_uid(String.t(), non_neg_integer(), atom()) ::
          {:ok, Namespace.t()} | {:error, Error.t()}
  def collection_by_uid(bucket_name, protocol_uid, pool \\ :kv) do
    sql = """
    SELECT b.id, s.id, c.id, b.name, s.name, c.name, b.max_ttl_seconds, c.max_ttl_seconds
    FROM cc_catalog.collections c
    JOIN cc_catalog.scopes s ON s.id = c.scope_id
    JOIN cc_catalog.buckets b ON b.id = c.bucket_id
    WHERE b.name = $1 AND c.protocol_uid = $2
    """

    case Pools.query(pool, sql, [bucket_name, protocol_uid]) do
      {:ok,
       %Postgrex.Result{
         rows: [
           [
             bucket_id,
             scope_id,
             collection_id,
             bucket,
             scope,
             collection,
             bucket_ttl,
             collection_ttl
           ]
         ]
       }} ->
        {:ok,
         %Namespace{
           bucket: bucket,
           scope: scope,
           collection: collection,
           bucket_id: bucket_id,
           scope_id: scope_id,
           collection_id: collection_id,
           bucket_max_ttl: bucket_ttl,
           collection_max_ttl: collection_ttl
         }}

      {:ok, %Postgrex.Result{rows: []}} ->
        {:error, Error.new(:unknown_collection)}

      {:error, error} ->
        {:error, error}
    end
  end

  # Catalog writes always run inside a transaction, and a statement inside a transaction must use
  # that transaction's connection. Going back to the pool here checks out a second connection
  # from a bounded pool and can deadlock a small admin pool under concurrent catalog changes.
  defp query(conn, sql, params), do: Postgrex.query(conn, sql, params)

  defp query!(conn, sql, params), do: Postgrex.query!(conn, sql, params)

  defp lock_bucket!(conn, bucket_name) do
    case query(conn, "SELECT id FROM cc_catalog.buckets WHERE name = $1 FOR UPDATE", [bucket_name]) do
      {:ok, %Postgrex.Result{rows: [[id]]}} -> id
      {:ok, %Postgrex.Result{rows: []}} -> Pools.rollback(conn, Error.new(:no_bucket))
      {:error, error} -> Pools.rollback(conn, error)
    end
  end

  defp allocate_protocol_uid!(conn, bucket_id) do
    query!(
      conn,
      "UPDATE cc_catalog.buckets SET next_protocol_uid = next_protocol_uid + 1 WHERE id = $1 RETURNING next_protocol_uid - 1",
      [bucket_id]
    ).rows
    |> then(fn [[uid]] -> uid end)
  end

  defp bump_manifest!(conn, bucket_id) do
    query!(
      conn,
      "UPDATE cc_catalog.buckets SET manifest_uid = manifest_uid + 1, updated_at = now() WHERE id = $1 RETURNING manifest_uid::text",
      [bucket_id]
    ).rows
    |> then(fn [[uid]] -> Numeric.parse!(uid) end)
  end

  defp bucket_row([id, name, type, max_ttl, uid, quota, created_at]) do
    %{
      id: id,
      name: name,
      bucket_type: type,
      max_ttl_seconds: max_ttl,
      manifest_uid: Numeric.parse!(uid),
      quota_bytes: quota,
      created_at: created_at
    }
  end
end
