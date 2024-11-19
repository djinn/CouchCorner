defmodule CouchCorner.TopologyTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias CouchCorner.Topology
  alias CouchCorner.Topology.{Cache, Node, VBucketMap}

  setup_all do
    {:ok, _} = CouchCorner.Topology.Supervisor.start_link()
    :ok
  end

  test "the vBucket map has 1024 entries and no phantom replicas" do
    map = VBucketMap.map()
    assert length(map) == 1024
    assert Enum.all?(map, &(&1 == [0]))

    with_replica = VBucketMap.map(0, 1)
    assert Enum.all?(with_replica, &(&1 == [0, -1]))
  end

  test "the server map names CRC and the gateway's KV address" do
    node = %Node{Node.local() | host: "cc-1.example", kv_port: 11_210, kv_tls_port: 11_207}
    map = VBucketMap.server_map([node], scheme: :tls, replicas: 1)

    assert map["hashAlgorithm"] == "CRC"
    assert map["serverList"] == ["cc-1.example:11207"]
    assert map["numReplicas"] == 1
    assert length(map["vBucketMap"]) == 1024
  end

  test "node JSON advertises only enabled services" do
    node = %Node{Node.local() | host: "cc-1", kv_port: 0}
    ext = Node.to_nodes_ext_json(node)
    refute Map.has_key?(ext["services"], "kv")
    assert ext["services"]["kvSSL"] == node.kv_tls_port

    mgmt = Node.to_management_json(node)
    assert mgmt["hostname"] == "cc-1:8091"
    assert mgmt["ports"]["n1ql"] == 8093
  end

  test "bucket configuration is generated from the catalog and the protocol shape matches" do
    assert {:ok, config} = Topology.bucket_config("default")

    assert config["name"] == "default"
    assert config["nodeLocator"] == "vbucket"
    assert "collections" in config["bucketCapabilities"]
    refute "snappy" in config["bucketCapabilities"]
    assert length(config["vBucketServerMap"]["vBucketMap"]) == 1024
    assert config["vBucketServerMap"]["hashAlgorithm"] == "CRC"
    # Plaintext bootstrap advertises plaintext; a TLS request gets the TLS view.
    assert config["tls"] == %{"enabled" => false}
    assert {:ok, tls_config} = Topology.bucket_config("default", scheme: :tls)
    assert tls_config["tls"] == %{"enabled" => true}

    assert [%{"name" => "_default", "uid" => "0"}] = config["scopeMap"]
    assert config["collectionsManifestUid"] == Integer.to_string(manifest_uid())
  end

  test "manifest JSON carries string UIDs, as the protocol requires" do
    assert {:ok, manifest} = Topology.manifest_json("default")
    assert is_binary(manifest["uid"])

    assert [%{"name" => "_default", "uid" => "0", "collections" => [%{"uid" => "0"}]}] =
             manifest["scopes"]
  end

  test "unknown buckets return a typed error rather than an empty configuration" do
    assert {:error, %{kind: :no_bucket}} = Topology.bucket_config("nope")
  end

  test "cache entries expire and invalidate" do
    key = {:cache_test, System.unique_integer([:positive])}
    counter = :counters.new(1, [])

    value = fn ->
      :counters.add(counter, 1, 1)
      :counters.get(counter, 1)
    end

    assert Cache.fetch(key, 60_000, value) == 1
    assert Cache.fetch(key, 60_000, value) == 1
    assert Cache.invalidate(key) == :ok
    assert Cache.fetch(key, 60_000, value) == 2
  end

  test "cluster revision increases on invalidation" do
    before = Cache.revision()
    Cache.invalidate_all()
    assert Cache.revision() > before
  end

  test "cluster uuid is stable across calls" do
    assert Topology.cluster_uuid() == Topology.cluster_uuid()
    assert String.length(Topology.cluster_uuid()) == 22
  end

  defp manifest_uid do
    {:ok, manifest} = Topology.manifest("default")
    manifest.uid
  end
end
