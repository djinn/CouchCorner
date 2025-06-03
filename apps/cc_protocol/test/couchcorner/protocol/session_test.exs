defmodule CouchCorner.Protocol.SessionTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Core.{Counter, Namespace}
  alias CouchCorner.Protocol.{Collections, TestClient}
  alias CouchCorner.Storage.{Catalog, Documents, Pools}

  @op_sasl_auth 0x21
  @op_select_bucket 0x89
  @op_get 0x00
  @op_getk 0x0C
  @op_set 0x01
  @op_add 0x02
  @op_replace 0x03
  @op_delete 0x04
  @op_increment 0x05
  @op_decrement 0x06
  @op_noop 0x0A
  @op_version 0x0B
  @op_append 0x0E
  @op_prepend 0x0F
  @op_setq 0x11
  @op_touch 0x1C
  @op_gat 0x1D
  @op_get_error_map 0xFE
  @op_get_cluster_config 0xB5
  @op_get_random_key 0xB6

  setup_all do
    start_supervised!({CouchCorner.Protocol.Listener, [ref: :cc_test_kv, port: 0, tls: false]})
    port = CouchCorner.Protocol.Listener.port(:cc_test_kv)
    {:ok, port: port}
  end

  setup do
    Pools.query!(
      :admin,
      "TRUNCATE cc_data.documents, cc_data.mutations, cc_system.mutation_sequences"
    )

    :ok
  end

  test "HELLO advertises only implemented features", %{port: port} do
    client = TestClient.connect(port)
    {response, client} = TestClient.hello(client, [0x12, 0x0A, 0x01])

    assert response.status == 0
    features = for <<feature::unsigned-big-16 <- response.value>>, do: feature
    assert 0x12 in features
    assert 0x01 in features
    refute 0x0A in features

    {version, _client} = TestClient.request(client, @op_version)
    assert version.status == 0
    assert version.value =~ "7.6.6"
  end

  test "data operations require authentication", %{port: port} do
    client = TestClient.connect(port)
    {response, _client} = TestClient.request(client, @op_get, key: <<0, "k">>)
    assert response.status == 0x20
  end

  test "set, get and delete preserve bytes, flags and datatype", %{port: port} do
    client = bootstrap(port)
    value = <<0, 1, 2, 255, "json-ish">>

    {set, client} =
      TestClient.request(client, @op_set,
        key: k("doc"),
        extras: <<7::unsigned-big-32, 0::unsigned-big-32>>,
        value: value,
        datatype: 0
      )

    assert set.status == 0
    assert set.cas > 0

    {get, client} = TestClient.request(client, @op_get, key: k("doc"))
    assert get.status == 0
    assert get.value == value
    assert get.cas == set.cas
    assert <<7::unsigned-big-32>> == get.extras

    {getk, client} = TestClient.request(client, @op_getk, key: k("doc"))
    assert getk.status == 0
    assert getk.key == "doc"

    {delete, client} = TestClient.request(client, @op_delete, key: k("doc"))
    assert delete.status == 0

    {missing, _client} = TestClient.request(client, @op_get, key: k("doc"))
    assert missing.status == 0x01
  end

  test "add conflicts and replace honours CAS", %{port: port} do
    client = bootstrap(port)

    {add, client} = TestClient.request(client, @op_add, key: k("k"), value: "one")
    assert add.status == 0

    {duplicate, client} = TestClient.request(client, @op_add, key: k("k"), value: "two")
    assert duplicate.status == 0x02

    {mismatch, client} =
      TestClient.request(client, @op_replace, key: k("k"), value: "two", cas: add.cas + 1)

    assert mismatch.status == 0x02

    {replace, client} =
      TestClient.request(client, @op_replace, key: k("k"), value: "two", cas: add.cas)

    assert replace.status == 0
    assert replace.cas > add.cas

    {get, _client} = TestClient.request(client, @op_get, key: k("k"))
    assert get.value == "two"
  end

  test "counters return the new value as eight bytes", %{port: port} do
    client = bootstrap(port)
    extras = <<1::unsigned-big-64, 0::unsigned-big-64, 0::unsigned-big-32>>

    {created, client} = TestClient.request(client, @op_increment, key: k("hits"), extras: extras)
    assert created.status == 0
    assert {:ok, 0} = Counter.decode(created.value)

    {next, client} = TestClient.request(client, @op_increment, key: k("hits"), extras: extras)
    assert {:ok, 1} = Counter.decode(next.value)
    assert next.cas > created.cas

    {down, _client} = TestClient.request(client, @op_decrement, key: k("hits"), extras: extras)
    assert {:ok, 0} = Counter.decode(down.value)
  end

  test "append and prepend operate on raw bytes", %{port: port} do
    client = bootstrap(port)
    {_, client} = TestClient.request(client, @op_set, key: k("log"), value: "b")
    {_, client} = TestClient.request(client, @op_append, key: k("log"), value: "c")
    {_, client} = TestClient.request(client, @op_prepend, key: k("log"), value: "a")

    {get, _client} = TestClient.request(client, @op_get, key: k("log"))
    assert get.value == "abc"
  end

  test "touch and gat update expiry without losing the value", %{port: port} do
    client = bootstrap(port)

    {_, client} =
      TestClient.request(client, @op_set,
        key: k("session"),
        extras: <<0::unsigned-big-32, 1::unsigned-big-32>>,
        value: "data"
      )

    {touched, client} =
      TestClient.request(client, @op_touch, key: k("session"), extras: <<100::unsigned-big-32>>)

    assert touched.status == 0

    {gat, _client} =
      TestClient.request(client, @op_gat, key: k("session"), extras: <<3_600::unsigned-big-32>>)

    assert gat.status == 0
    assert gat.value == "data"
  end

  test "quiet set produces no response on success but errors are returned", %{port: port} do
    client = bootstrap(port)
    client = TestClient.send_only(client, @op_setq, key: k("quiet"), value: "x")
    client = TestClient.send_only(client, @op_noop, [])

    {noop, client} = TestClient.receive_response(client)
    assert noop.opcode == @op_noop

    {get, _client} = TestClient.request(client, @op_get, key: k("quiet"))
    assert get.value == "x"
  end

  test "pipelined requests are answered in order", %{port: port} do
    client = bootstrap(port)
    {_, client} = TestClient.request(client, @op_set, key: k("a"), value: "1")
    {_, client} = TestClient.request(client, @op_set, key: k("b"), value: "2")

    client = TestClient.send_only(client, @op_get, key: k("a"))
    client = TestClient.send_only(client, @op_get, key: k("b"))

    {first, client} = TestClient.receive_response(client)
    {second, _client} = TestClient.receive_response(client)
    assert first.value == "1"
    assert second.value == "2"
    assert first.opaque < second.opaque
  end

  test "flexible framing carries durability and a server duration", %{port: port} do
    client = bootstrap(port)

    {ok, client} =
      TestClient.request(client, @op_set,
        key: k("durable"),
        value: "x",
        flexible: true,
        framing_extras: TestClient.durability_frame(1)
      )

    assert ok.status == 0
    assert ok.flexible
    assert Enum.any?(ok.framing_extras, fn {type, _} -> type == 0 end)

    {impossible, _client} =
      TestClient.request(client, @op_set,
        key: k("durable"),
        value: "x",
        flexible: true,
        framing_extras: TestClient.durability_frame(3)
      )

    assert impossible.status == 0xA1
  end

  test "collection-encoded keys address the resolved collection", %{port: port} do
    client = bootstrap(port)
    bucket = "sess-#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}"

    {:ok, _} = Catalog.create_bucket(bucket, pool: :admin)
    {:ok, _} = Catalog.create_scope(bucket, "s", :admin)
    {:ok, _} = Catalog.create_collection(bucket, "s", "c", pool: :admin)

    {:ok, manifest} = Catalog.manifest(bucket)
    collection = manifest.scopes |> Enum.find(&(&1.name == "s")) |> Map.fetch!(:collections) |> hd()
    key = Collections.prefix(collection.uid) <> "doc"

    {_, client} = TestClient.request(client, @op_select_bucket, key: bucket)
    {set, client} = TestClient.request(client, @op_set, key: key, value: "in-collection")
    assert set.status == 0

    {get, client} = TestClient.request(client, @op_get, key: key)
    assert get.value == "in-collection"

    {:ok, ns} = Catalog.resolve(%Namespace{bucket: bucket, scope: "s", collection: "c"}, :kv)
    assert {:ok, %{value: "in-collection"}} = Documents.get(ns, "doc")

    {random, _client} =
      TestClient.request(client, @op_get_random_key, extras: <<collection.uid::unsigned-big-32>>)

    assert random.status == 0
    assert random.key == "doc"
  end

  test "authorisation is enforced per namespace", %{port: port} do
    ensure_reader!()
    client = bootstrap_as(port, "reader", "reader-pass")

    {denied, _client} = TestClient.request(client, @op_set, key: k("nope"), value: "x")
    assert denied.status == 0x24
  end

  test "cluster configuration and error map are served after bootstrap", %{port: port} do
    client = bootstrap(port)

    {config, client} = TestClient.request(client, @op_get_cluster_config)
    assert config.status == 0
    json = Jason.decode!(config.value)
    assert Map.has_key?(json["vBucketServerMap"], "vBucketMap")

    {error_map, _client} = TestClient.request(client, @op_get_error_map)
    assert error_map.status == 0
    map = Jason.decode!(error_map.value)
    assert map["0x0000"]
    assert map["0x0001"]["retriable"] == false
  end

  test "unknown opcodes are rejected without closing the connection", %{port: port} do
    client = bootstrap(port)
    {unknown, client} = TestClient.request(client, 0x7F)
    assert unknown.status == 0x81

    {noop, _client} = TestClient.request(client, @op_noop)
    assert noop.status == 0
  end

  # -- helpers ----------------------------------------------------------------

  defp k(key), do: <<0>> <> key

  defp bootstrap(port), do: bootstrap_as(port, "application", "hunter2")

  defp bootstrap_as(port, username, password) do
    client = TestClient.connect(port)

    {hello, client} =
      TestClient.hello(client, [
        0x01,
        0x03,
        0x04,
        0x06,
        0x07,
        0x08,
        0x0B,
        0x0F,
        0x10,
        0x11,
        0x12,
        0x14
      ])

    assert hello.status == 0

    {auth, client} =
      TestClient.request(client, @op_sasl_auth,
        key: "PLAIN",
        value: <<0>> <> username <> <<0>> <> password
      )

    assert auth.status == 0

    {bucket, client} = TestClient.request(client, @op_select_bucket, key: "default")
    assert bucket.status == 0
    client
  end

  defp ensure_reader! do
    case CouchCorner.Auth.Users.create("reader", "reader-pass", roles: ["data_reader"]) do
      {:ok, _} -> :ok
      {:error, %{kind: :conflict}} -> :ok
    end
  end
end
