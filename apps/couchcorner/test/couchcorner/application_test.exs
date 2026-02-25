defmodule CouchCorner.ApplicationTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Core.Namespace
  alias CouchCorner.Health
  alias CouchCorner.KV
  alias CouchCorner.Management.Listener
  alias CouchCorner.Storage.{Catalog, ExpirationWorker, Pools}

  test "the expiration worker removes documents that expired physically" do
    {:ok, namespace} = Catalog.resolve(%Namespace{bucket: "default"})
    key = "expiry-worker-#{System.unique_integer([:positive])}"

    {:ok, _} = KV.upsert(namespace, key, ~s|{"n": 1}|, expiry: 60)

    # Force the row into the past rather than waiting a minute: the worker's job is the sweep,
    # not the clock.
    Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET expires_at = now() - interval '1 minute' " <>
        "WHERE collection_id = $1 AND document_key = $2",
      [namespace.collection_id, key]
    )

    # The application may already have started the default worker; this one runs with a short
    # interval and its own name.
    {:ok, worker} = ExpirationWorker.start_link(interval_ms: 50, batch: 100, name: nil)

    try do
      assert eventually(fn ->
               Pools.query!(
                 :admin,
                 "SELECT count(*) FROM cc_data.documents WHERE collection_id = $1 AND document_key = $2",
                 [namespace.collection_id, key]
               ).rows == [[0]]
             end)
    after
      GenServer.stop(worker)
    end
  end

  test "readiness needs both a database pool and a bound listener" do
    ref = :cc_management_plaintext

    refute Health.ready?()

    {:ok, _listener} = Listener.start_link(ref: ref, port: 0, ip: {127, 0, 0, 1})

    try do
      assert Health.ready?()
      port = Listener.port(ref)
      assert {ref, port} in Health.listeners()
      assert Health.info().ready
    after
      Listener.stop(ref)
    end

    refute Health.ready?()
  end

  defp eventually(fun, attempts \\ 40) do
    cond do
      fun.() -> true
      attempts == 0 -> false
      true -> Process.sleep(50) && eventually(fun, attempts - 1)
    end
  end
end
