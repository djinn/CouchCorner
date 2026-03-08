# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Topology do
  @moduledoc """
  The logical cluster CouchCorner presents, independent of PostgreSQL's physical layout.

  Clients see one cluster, a set of buckets, the `_default` scope and collection, a manifest UID
  and a 1,024-entry vBucket map. None of that is a PostgreSQL concept: a bucket is a catalog row,
  a collection is a catalog row, and a vBucket is a CRC-32 range of the key space.

  Configuration is served from two places: the management API (`/pools/default/b/<bucket>`) for
  bootstrap, and `GET_CLUSTER_CONFIG` over the KV protocol for refreshes. Both are generated here
  from the same data, which is why a client cannot observe different topologies depending on how
  it asked.
  """

  alias CouchCorner.Storage.{Catalog, Pools}
  alias CouchCorner.Topology.{Cache, Node, VBucketMap}

  @manifest_ttl_ms 1_000
  @config_ttl_ms 1_000

  # Capabilities are advertised only for features that are implemented end to end. Snappy and
  # sync replication are deliberately absent.
  @bucket_capabilities [
    "couchapi",
    "cbhello",
    "touch",
    "couchapi",
    "xattr",
    "collections",
    "durabinim",
    "nodesExt"
  ]

  @doc """
  The collection manifest for a bucket, cached briefly. Errors are not cached: a bucket created a
  moment ago must become visible immediately, not after the TTL.
  """
  @spec manifest(String.t()) :: {:ok, map()} | {:error, CouchCorner.Core.Error.t()}
  def manifest(bucket_name) do
    Cache.fetch({:manifest, bucket_name}, @manifest_ttl_ms, fn ->
      Catalog.manifest(bucket_name)
    end)
    |> tap(fn
      {:error, _} -> Cache.invalidate({:manifest, bucket_name})
      _ -> :ok
    end)
  end

  @doc "Manifest in the protocol JSON shape returned by `GET_COLLECTIONS_MANIFEST`."
  @spec manifest_json(String.t()) :: {:ok, map()} | {:error, CouchCorner.Core.Error.t()}
  def manifest_json(bucket_name) do
    with {:ok, manifest} <- manifest(bucket_name) do
      {:ok,
       %{
         "uid" => Integer.to_string(manifest.uid),
         "scopes" =>
           Enum.map(manifest.scopes, fn scope ->
             %{
               "uid" => Integer.to_string(scope.uid),
               "name" => scope.name,
               "collections" =>
                 Enum.map(scope.collections, fn collection ->
                   %{"uid" => Integer.to_string(collection.uid), "name" => collection.name}
                 end)
             }
           end)
       }}
    end
  end

  @doc """
  Bucket configuration as served to SDKs. `opts` may set `:nodes` (a list of `Node`), `:scheme`
  and `:replicas`; defaults describe a single-gateway development deployment.
  """
  @spec bucket_config(String.t(), keyword()) ::
          {:ok, map()} | {:error, CouchCorner.Core.Error.t()}
  def bucket_config(bucket_name, opts \\ []) do
    Cache.fetch(
      {:bucket_config, bucket_name, Keyword.get(opts, :scheme, :plain)},
      @config_ttl_ms,
      fn ->
        with {:ok, bucket} <- Catalog.get_bucket(bucket_name),
             {:ok, manifest} <- manifest(bucket_name) do
          build_bucket_config(bucket, manifest, opts)
        end
      end
    )
    |> tap(fn
      {:error, _} ->
        Cache.invalidate({:bucket_config, bucket_name, Keyword.get(opts, :scheme, :plain)})

      _ ->
        :ok
    end)
  end

  defp build_bucket_config(bucket, manifest, opts) do
    nodes = Keyword.get(opts, :nodes, [Node.local()])
    scheme = Keyword.get(opts, :scheme, :plain)
    replicas = Keyword.get(opts, :replicas, 0)

    {:ok,
     %{
       "rev" => bucket.manifest_uid,
       "name" => bucket.name,
       "uuid" => bucket_uuid(bucket.id),
       "uri" => "/pools/default/buckets/#{bucket.name}",
       "streamingUri" => "/pools/default/bucketsStreaming/#{bucket.name}",
       "bucketType" => "membase",
       "nodeLocator" => "vbucket",
       "bucketCapabilitiesVer" => "",
       "bucketCapabilities" => @bucket_capabilities,
       "nodes" => Enum.map(nodes, &Node.to_management_json/1),
       "nodesExt" => Enum.map(nodes, &Node.to_nodes_ext_json/1),
       "vBucketServerMap" => VBucketMap.server_map(nodes, scheme: scheme, replicas: replicas),
       "collectionsManifestUid" => Integer.to_string(manifest.uid),
       "scopeMap" => scope_map(manifest),
       "maxTTL" => bucket.max_ttl_seconds,
       "tls" => %{"enabled" => scheme == :tls}
     }}
  end

  @doc "The `scopeMap` shape used inside bucket configuration."
  @spec scope_map(map()) :: [map()]
  def scope_map(manifest) do
    Enum.map(manifest.scopes, fn scope ->
      %{
        "uid" => Integer.to_string(scope.uid),
        "name" => scope.name,
        "collections" =>
          Enum.map(scope.collections, fn collection ->
            %{"uid" => Integer.to_string(collection.uid), "name" => collection.name}
          end)
      }
    end)
  end

  @doc "The `pools` document, the first thing an SDK fetches."
  @spec pools_json() :: map()
  def pools_json do
    %{
      "isDeveloperPreview" => false,
      "name" => "default",
      "uuid" => cluster_uuid(),
      "implementationVersion" => Node.version(),
      "nodes" => [Node.local() |> Node.to_management_json()]
    }
  end

  @doc "The `pools/default` document: nodes, buckets and services."
  @spec pools_default_json() :: map()
  def pools_default_json do
    buckets =
      case Catalog.list_buckets(:kv) do
        {:ok, buckets} -> Enum.map(buckets, &bucket_summary/1)
        _ -> []
      end

    node = Node.local()

    %{
      "name" => "default",
      "uuid" => cluster_uuid(),
      "implementationVersion" => Node.version(),
      "nodes" => [Node.to_management_json(node)],
      "nodesExt" => [Node.to_nodes_ext_json(node)],
      "bucketNames" => %{"buckets" => Enum.map(buckets, & &1["name"])},
      "buckets" => buckets,
      "services" => %{"kv" => node.kv_port, "n1ql" => node.query_port, "mgmt" => node.mgmt_port},
      "rev" => Cache.revision()
    }
  end

  @doc """
  The compact bucket document served in `pools/default` and in the bucket list. It is public so
  that the management layer serves exactly this shape rather than a second, drifting copy.
  """
  @spec bucket_summary(map()) :: map()
  def bucket_summary(bucket) do
    %{
      "name" => bucket.name,
      "bucketName" => bucket.name,
      "bucketType" => "membase",
      "uuid" => bucket_uuid(bucket.id),
      "uri" => "/pools/default/buckets/#{bucket.name}",
      "streamingUri" => "/pools/default/bucketsStreaming/#{bucket.name}",
      "nodes" => [Node.local() |> Node.to_management_json()],
      "nodeLocator" => "vbucket",
      "vBucketServerMap" => VBucketMap.server_map([Node.local()], scheme: :plain),
      "replicaNumber" => 0,
      "maxTTL" => bucket.max_ttl_seconds,
      "manifestUid" => bucket.manifest_uid,
      "quota" => %{"ram" => bucket.quota_bytes || 0}
    }
  end

  @doc """
  A stable cluster UUID. Generated once and stored in `cc_system.settings`, so SDK caches and
  diagnostics refer to the same cluster across gateway restarts.
  """
  @spec cluster_uuid() :: String.t()
  def cluster_uuid do
    Cache.fetch(:cluster_uuid, :timer.hours(1), fn ->
      case Pools.query(
             :kv,
             "SELECT value #>> '{}' FROM cc_system.settings WHERE key = 'cluster_uuid'"
           ) do
        {:ok, %Postgrex.Result{rows: [[uuid]]}} ->
          uuid

        _ ->
          uuid = CouchCorner.Core.UUID.token(16)

          Pools.query(
            :kv,
            "INSERT INTO cc_system.settings (key, value) VALUES ('cluster_uuid', to_jsonb($1::text)) ON CONFLICT (key) DO NOTHING",
            [uuid]
          )

          uuid
      end
    end)
  end

  @doc "Stable per-bucket UUID, derived from the catalog identity."
  @spec bucket_uuid(integer()) :: String.t()
  def bucket_uuid(bucket_id) do
    :crypto.hash(:md5, "couchcorner-bucket-#{bucket_id}")
    |> Base.encode16(case: :lower)
  end

  @doc "Invalidate every cached artefact for a bucket (called after catalog mutations)."
  @spec invalidate(String.t()) :: :ok
  def invalidate(bucket_name) do
    Cache.invalidate({:manifest, bucket_name})
    Cache.invalidate({:bucket_config, bucket_name, :plain})
    Cache.invalidate({:bucket_config, bucket_name, :tls})
    :ok
  end

  @doc "Bump the cluster-wide revision; used when node or bucket membership changes."
  @spec invalidate_all() :: :ok
  def invalidate_all, do: Cache.invalidate_all()

  defmodule Revision do
    @moduledoc false

    @doc "Current cluster configuration revision."
    def current, do: Cache.revision()
  end
end
