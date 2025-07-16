defmodule CouchCorner.Storage.DocumentsTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias CouchCorner.Storage.{Documents, Expiration, TestSupport}

  setup do
    TestSupport.reset!()
    {:ok, ns: TestSupport.default_ns()}
  end

  test "insert then get returns the exact bytes and a cas", %{ns: ns} do
    value = ~s({"name":"Alice"})
    assert {:ok, %{cas: cas, token: token}} = Documents.insert(ns, "customer-1", value, datatype: 1)
    assert cas > 0
    assert token.vbucket == CouchCorner.Core.VBucket.vbucket("customer-1")

    assert {:ok, doc} = Documents.get(ns, "customer-1")
    assert doc.value == value
    assert doc.json == %{"name" => "Alice"}
    assert doc.cas == cas
  end

  test "insert over an existing document fails with key_exists", %{ns: ns} do
    assert {:ok, _} = Documents.insert(ns, "k", ~s({"a":1}), datatype: 1)
    assert {:error, error} = Documents.insert(ns, "k", ~s({"a":2}), datatype: 1)
    assert error.kind == :key_exists
  end

  test "insert over an expired document takes the row over", %{ns: ns} do
    assert {:ok, _} = Documents.insert(ns, "k", ~s({"a":1}), datatype: 1, expiry: 1)

    # Move the row into the past without waiting, using the same predicate the queries use.
    CouchCorner.Storage.Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET expires_at = clock_timestamp() - interval '1 second' WHERE document_key = $1",
      ["k"]
    )

    assert {:error, %{kind: :key_not_found}} = Documents.get(ns, "k")
    assert {:ok, _} = Documents.insert(ns, "k", ~s({"a":2}), datatype: 1)
    assert {:ok, doc} = Documents.get(ns, "k")
    assert doc.json == %{"a" => 2}
  end

  test "replace respects cas and leaves the document unchanged on failure", %{ns: ns} do
    assert {:ok, %{cas: cas1}} = Documents.upsert(ns, "k", ~s({"v":1}), datatype: 1)
    assert {:ok, %{cas: cas2}} = Documents.replace(ns, "k", ~s({"v":2}), datatype: 1, cas: cas1)
    assert cas2 != cas1

    assert {:error, %{kind: :cas_mismatch}} =
             Documents.replace(ns, "k", ~s({"v":3}), datatype: 1, cas: cas1)

    assert {:ok, doc} = Documents.get(ns, "k")
    assert doc.json == %{"v" => 2}
    assert doc.cas == cas2
  end

  test "replace and remove classify missing versus cas mismatch", %{ns: ns} do
    assert {:error, %{kind: :key_not_found}} =
             Documents.replace(ns, "absent", ~s({}), datatype: 1, cas: 42)

    assert {:ok, %{cas: cas}} = Documents.upsert(ns, "k", ~s({}), datatype: 1)

    assert {:error, %{kind: :cas_mismatch}} = Documents.remove(ns, "k", cas: cas + 1)
    assert {:ok, _} = Documents.get(ns, "k")

    assert {:ok, _} = Documents.remove(ns, "k", cas: cas)
    assert {:error, %{kind: :key_not_found}} = Documents.get(ns, "k")
  end

  test "touch updates expiry without changing the payload", %{ns: ns} do
    assert {:ok, %{cas: cas1}} = Documents.upsert(ns, "k", ~s({"v":1}), datatype: 1)
    assert {:ok, %{cas: cas2}} = Documents.touch(ns, "k", 60)
    assert cas2 != cas1

    assert {:ok, doc} = Documents.get(ns, "k")
    assert doc.json == %{"v" => 1}
    assert DateTime.diff(doc.expires_at, DateTime.utc_now()) > 30
  end

  test "get_and_touch returns the payload and a new cas", %{ns: ns} do
    assert {:ok, %{cas: original}} = Documents.upsert(ns, "k", ~s({"v":1}), datatype: 1)
    assert {:ok, doc, %{cas: cas}} = Documents.get_and_touch(ns, "k", 120)
    assert doc.json == %{"v" => 1}
    assert cas > original
    assert doc.cas == cas
  end

  test "counters are atomic, create with initial and reject non-counters", %{ns: ns} do
    assert {:ok, %{value: 10, mutation: m1}} = Documents.increment(ns, "c", 10, 10, 0)
    assert {:ok, %{value: 15}} = Documents.increment(ns, "c", 5, 10, 0)

    assert {:ok, %{value: 14}} =
             Documents.increment(ns, "c", CouchCorner.Core.Counter.negate(1), 10, 0)

    assert m1.cas > 0

    assert {:ok, doc} = Documents.get(ns, "c")
    assert doc.value == CouchCorner.Core.Counter.encode(14)
    assert doc.json == nil

    assert {:ok, _} = Documents.upsert(ns, "text", ~s("hello"), datatype: 1)
    assert {:error, %{kind: :delta_badval}} = Documents.increment(ns, "text", 1, 0, 0)
  end

  test "mutate_in locks, mutates and journals atomically", %{ns: ns} do
    assert {:ok, _} = Documents.upsert(ns, "k", ~s({"n":1}), datatype: 1)

    assert {:ok, %{value: new, mutation: mutation}} =
             Documents.mutate_in(ns, "k", fn doc ->
               {:ok, CouchCorner.Core.JSON.encode!(%{"n" => doc.json["n"] + 1}), datatype: 1}
             end)

    assert CouchCorner.Core.JSON.decode!(new) == %{"n" => 2}
    assert mutation.cas > 0

    # A planner may create a document by returning a value for `nil` (subdocument mkdoc); it may
    # also refuse, in which case the transaction rolls back with a typed error.
    assert {:ok, %{value: "{}"}} =
             Documents.mutate_in(ns, "created-by-plan", fn _ -> {:ok, "{}", datatype: 1} end)

    assert {:error, %{kind: :key_not_found}} =
             Documents.mutate_in(ns, "absent", fn _ ->
               {:error, CouchCorner.Core.Error.new(:key_not_found)}
             end)
  end

  test "mutations allocate increasing sequence numbers per vBucket and journal entries", %{ns: ns} do
    {:ok, _} = Documents.upsert(ns, "a", ~s({}), datatype: 1)
    first = TestSupport.last_mutation("a")

    {:ok, _} = Documents.upsert(ns, "a", ~s({"v":2}), datatype: 1)
    second = TestSupport.last_mutation("a")

    assert first.vbucket == second.vbucket
    assert second.sequence > first.sequence
    assert second.operation == "u"
    assert second.cas != first.cas
  end

  test "expiration sweep removes only expired documents and journals them", %{ns: ns} do
    {:ok, _} = Documents.upsert(ns, "live", ~s({}), datatype: 1)
    {:ok, _} = Documents.upsert(ns, "dead", ~s({}), datatype: 1, expiry: 1)

    CouchCorner.Storage.Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET expires_at = clock_timestamp() - interval '1 second' WHERE document_key = $1",
      ["dead"]
    )

    assert Expiration.backlog() >= 1
    assert Expiration.sweep(10) >= 1
    assert Expiration.backlog() == 0
    assert {:ok, _} = Documents.get(ns, "live")
    assert TestSupport.last_mutation("dead").operation == "e"
  end

  test "append and prepend concatenate raw bytes and preserve flags and expiry", %{ns: ns} do
    {:ok, _} = Documents.upsert(ns, "log", "start", flags: 7, expiry: 3600)
    {:ok, before} = Documents.get(ns, "log")

    assert {:ok, _} = Documents.concat(ns, "log", "-end", :append)
    assert {:ok, doc} = Documents.get(ns, "log")
    assert doc.value == "start-end"
    assert doc.flags == 7
    assert doc.datatype == 0
    assert doc.expires_at == before.expires_at
    assert doc.cas > before.cas

    assert {:ok, _} = Documents.concat(ns, "log", ">>", :prepend)
    assert {:ok, %{value: ">>start-end"}} = Documents.get(ns, "log")

    assert TestSupport.last_mutation("log").operation == "u"
  end

  test "append with a stale CAS is rejected and leaves the document alone", %{ns: ns} do
    # Found by the conformance suite: APPEND/PREPEND accept a CAS on the wire, so the CAS must be
    # enforced. Without this predicate a concurrent writer's append silently overwrites nothing
    # but still invalidates the CAS the caller thought it held.
    {:ok, _} = Documents.upsert(ns, "guarded", "one")
    {:ok, before} = Documents.get(ns, "guarded")

    assert {:ok, _} = Documents.concat(ns, "guarded", "-two", :append, cas: before.cas)

    assert {:error, %{kind: :cas_mismatch}} =
             Documents.concat(ns, "guarded", "-stale", :append, cas: before.cas)

    assert {:ok, current} = Documents.get(ns, "guarded")
    assert current.value == "one-two"
    refute current.cas == before.cas
  end

  test "append to a missing or expired document is key_not_found", %{ns: ns} do
    assert {:error, %{kind: :key_not_found}} = Documents.concat(ns, "absent", "x", :append)

    {:ok, _} = Documents.upsert(ns, "gone", "x", expiry: 1)

    CouchCorner.Storage.Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET expires_at = clock_timestamp() - interval '1 second' WHERE document_key = $1",
      ["gone"]
    )

    assert {:error, %{kind: :key_not_found}} = Documents.concat(ns, "gone", "x", :append)
  end

  test "collection purge deletes in batches and leaves other collections alone", %{ns: ns} do
    other = TestSupport.bucket!("purge-other")

    for i <- 1..25 do
      {:ok, _} = Documents.upsert(ns, "p-#{i}", ~s({}), datatype: 1)
      {:ok, _} = Documents.upsert(other, "o-#{i}", ~s({}), datatype: 1)
    end

    assert Documents.purge_collection(other.collection_id) == 25
    assert Documents.count(other) == 0
    assert Documents.count(ns) == 25
  end
end
