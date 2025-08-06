defmodule CouchCorner.KVTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.KV
  alias CouchCorner.KV.TestSupport

  setup do
    TestSupport.reset!()
    {:ok, ns: TestSupport.ns()}
  end

  test "insert then get is byte exact", %{ns: ns} do
    value = <<0, 1, 2, 255, "text">>

    assert {:ok, %{cas: cas, token: token}} = KV.insert(ns, "binary-key", value)
    assert cas > 0
    assert token.sequence > 0

    assert {:ok, doc} = KV.get(ns, "binary-key")
    assert doc.value == value
    assert doc.cas == cas
  end

  test "add fails on an existing document while set replaces it", %{ns: ns} do
    {:ok, _} = KV.insert(ns, "k", "one")

    assert {:error, %{kind: :key_exists, status: :key_eexists}} = KV.insert(ns, "k", "two")
    assert {:ok, _} = KV.upsert(ns, "k", "two")
    assert {:ok, %{value: "two"}} = KV.get(ns, "k")
  end

  test "replace honours CAS and leaves the document untouched on mismatch", %{ns: ns} do
    {:ok, %{cas: cas}} = KV.insert(ns, "k", "one")

    assert {:error, %{kind: :cas_mismatch}} = KV.replace(ns, "k", "two", cas: cas + 1)
    assert {:ok, %{value: "one"}} = KV.get(ns, "k")

    assert {:ok, %{cas: new_cas}} = KV.replace(ns, "k", "two", cas: cas)
    assert new_cas > cas
    assert {:ok, %{value: "two"}} = KV.get(ns, "k")
  end

  test "exactly one of two concurrent CAS replacements wins", %{ns: ns} do
    {:ok, %{cas: cas}} = KV.insert(ns, "raced", "initial")

    results =
      1..2
      |> Enum.map(fn i ->
        Task.async(fn -> KV.replace(ns, "raced", "writer-#{i}", cas: cas) end)
      end)
      |> Task.await_many(10_000)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, %{kind: :cas_mismatch}}, &1)) == 1

    assert {:ok, doc} = KV.get(ns, "raced")
    assert doc.value in ["writer-1", "writer-2"]
  end

  test "creating a counter stores the initial value, not initial plus delta", %{ns: ns} do
    # Reference behaviour: when the counter is absent, `initial` is the value, and the delta is
    # not applied. A caller that wants "start at zero, add one" sends initial 0 twice.
    assert {:ok, %{value: 0}} = KV.increment(ns, "created", 1, 0, 0)
    assert {:ok, %{value: 1}} = KV.increment(ns, "created", 1, 0, 0)
  end

  test "counters are atomic under concurrency", %{ns: ns} do
    {:ok, _} = KV.increment(ns, "hits", 0, 0, 0)

    tasks =
      for _ <- 1..25 do
        Task.async(fn -> KV.increment(ns, "hits", 1, 0, 0) end)
      end

    results = Task.await_many(tasks, 15_000)
    assert Enum.all?(results, &match?({:ok, _}, &1))

    assert {:ok, %{value: 25}} = KV.increment(ns, "hits", 0, 0, 0)
  end

  test "decrement wraps unsigned rather than going negative", %{ns: ns} do
    {:ok, _} = KV.increment(ns, "c", 0, 0, 0)

    assert {:ok, %{value: value}} = KV.decrement(ns, "c", 1, 0, 0)
    assert value == 18_446_744_073_709_551_615
  end

  test "append and prepend keep the bytes in order", %{ns: ns} do
    {:ok, _} = KV.upsert(ns, "log", "b")
    {:ok, _} = KV.append(ns, "log", "c")
    {:ok, _} = KV.prepend(ns, "log", "a")

    assert {:ok, %{value: "abc"}} = KV.get(ns, "log")
    assert {:error, %{kind: :key_not_found}} = KV.append(ns, "missing", "x")
  end

  test "get_and_touch extends expiry and returns the token", %{ns: ns} do
    {:ok, _} = KV.upsert(ns, "session", "data", expiry: 1)
    assert {:ok, doc, %{cas: cas, token: token}} = KV.get_and_touch(ns, "session", 3_600)

    assert doc.value == "data"
    assert cas == doc.cas
    assert token.sequence > 0
    assert DateTime.diff(doc.expires_at, DateTime.utc_now()) > 3_000
  end

  test "key bounds are enforced before storage", %{ns: ns} do
    assert {:error, %{kind: :invalid_argument}} = KV.get(ns, "")
    assert {:error, %{kind: :invalid_argument}} = KV.insert(ns, :binary.copy("k", 251), "x")
  end

  test "an impossible durability level is rejected and nothing is written", %{ns: ns} do
    assert {:error, %{kind: :durability_impossible}} =
             KV.upsert(ns, "durable", "x", durability: 3)

    assert {:error, %{kind: :key_not_found}} = KV.get(ns, "durable")
  end

  test "an invalid durability level is a different error from an impossible one", %{ns: ns} do
    assert {:error, %{kind: :durability_invalid_level}} =
             KV.upsert(ns, "k", "x", durability: 9)
  end

  test "majority durability is accepted on the default profile", %{ns: ns} do
    assert {:ok, _} = KV.upsert(ns, "k", "x", durability: 1)
  end

  describe "subdocuments" do
    setup %{ns: ns} do
      body = Jason.encode!(%{"user" => %{"name" => "Ada"}, "roles" => ["admin"], "count" => 1})
      {:ok, _} = KV.upsert(ns, "subdoc", body, datatype: 1, flags: 42, expiry: 3_600)
      :ok
    end

    test "lookups return the value, flags and CAS", %{ns: ns} do
      assert {:ok, [{:ok, "Ada"}], 42, cas} =
               KV.subdoc_lookup(ns, "subdoc", [%{op: :get, path: "user.name"}])

      assert is_integer(cas) and cas > 0

      assert {:ok, [{:ok, nil}, {:ok, 1}], 42, _cas} =
               KV.subdoc_lookup(ns, "subdoc", [
                 %{op: :exists, path: "user.name"},
                 %{op: :get_count, path: "roles"}
               ])
    end

    test "a mutation is atomic and preserves flags and expiry", %{ns: ns} do
      {:ok, before} = KV.get(ns, "subdoc")

      assert {:ok, [nil, "2"], mutation} =
               KV.subdoc_mutate(ns, "subdoc", [
                 %{op: :dict_upsert, path: "user.name", value: "Grace"},
                 %{op: :counter, path: "count", value: "1"}
               ])

      assert mutation.cas > before.cas

      {:ok, doc} = KV.get(ns, "subdoc")
      assert doc.flags == 42
      assert doc.expires_at == before.expires_at

      assert Jason.decode!(doc.value) == %{
               "user" => %{"name" => "Grace"},
               "roles" => ["admin"],
               "count" => 2
             }
    end

    test "a failed multi-mutation changes nothing and reports the index", %{ns: ns} do
      {:ok, before} = KV.get(ns, "subdoc")

      assert {:error, %{kind: :subdoc_path_not_found, details: %{index: 1}}} =
               KV.subdoc_mutate(ns, "subdoc", [
                 %{op: :dict_upsert, path: "user.name", value: "Grace"},
                 %{op: :replace, path: "missing", value: 1}
               ])

      {:ok, after_doc} = KV.get(ns, "subdoc")
      assert after_doc.value == before.value
      assert after_doc.cas == before.cas
    end

    test "a stale CAS is rejected", %{ns: ns} do
      {:ok, doc} = KV.get(ns, "subdoc")

      {:ok, _, _} =
        KV.subdoc_mutate(ns, "subdoc", [%{op: :dict_upsert, path: "user.name", value: "A"}])

      assert {:error, %{kind: :cas_mismatch}} =
               KV.subdoc_mutate(
                 ns,
                 "subdoc",
                 [%{op: :dict_upsert, path: "user.name", value: "B"}],
                 cas: doc.cas
               )
    end

    test "a non-JSON document cannot be mutated", %{ns: ns} do
      {:ok, _} = KV.upsert(ns, "raw-doc", "not json")

      assert {:error, %{kind: :subdoc_doc_not_json}} =
               KV.subdoc_lookup(ns, "raw-doc", [%{op: :get, path: "a"}])

      assert {:error, %{kind: :subdoc_doc_not_json}} =
               KV.subdoc_mutate(ns, "raw-doc", [%{op: :dict_upsert, path: "a", value: 1}])
    end

    test "a missing document is a document error, not a path error", %{ns: ns} do
      assert {:error, %{kind: :key_not_found}} =
               KV.subdoc_lookup(ns, "absent", [%{op: :get, path: "a"}])

      assert {:error, %{kind: :key_not_found}} =
               KV.subdoc_mutate(ns, "absent", [%{op: :dict_add, path: "a", value: 1}])
    end
  end

  test "oversized values are rejected by the configured limit", %{ns: ns} do
    previous = Application.get_env(:cc_kv, :max_value_bytes)
    Application.put_env(:cc_kv, :max_value_bytes, 8)
    on_exit(fn -> Application.put_env(:cc_kv, :max_value_bytes, previous) end)

    assert {:error, %{kind: :value_too_large}} = KV.upsert(ns, "k", "123456789")
    assert {:error, %{kind: :key_not_found}} = KV.get(ns, "k")
  end
end
