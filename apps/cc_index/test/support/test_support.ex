defmodule CouchCorner.Index.TestSupport do
  @moduledoc false

  alias CouchCorner.Core.Namespace
  alias CouchCorner.KV
  alias CouchCorner.Storage.{Catalog, Pools}

  @doc """
  Clear document and index state between integration tests.

  Physical indexes outlive a catalog truncate, and a stale index on a near-empty table changes
  the plan a test observes. Dropping the parents first removes their partition indexes too.
  """
  def reset! do
    for [physical] <- catalog_indexes() do
      Pools.query(:admin, "DROP INDEX IF EXISTS cc_data.#{physical}", [])
    end

    Pools.query!(
      :admin,
      "TRUNCATE cc_data.documents, cc_data.mutations, cc_system.mutation_sequences, " <>
        "cc_catalog.index_definitions RESTART IDENTITY"
    )
  end

  defp catalog_indexes do
    case Pools.query(
           :admin,
           "SELECT physical_name FROM cc_catalog.index_definitions WHERE physical_name IS NOT NULL",
           []
         ) do
      {:ok, %Postgrex.Result{rows: rows}} -> rows
      _ -> []
    end
  end

  @doc "The default `default._default._default` namespace."
  def ns do
    {:ok, ns} = Catalog.resolve(%Namespace{bucket: "default"}, :kv)
    ns
  end

  @doc "Seed a small, deliberately mixed-type corpus."
  def seed!(ns) do
    documents = [
      {"alice",
       %{
         "name" => "Alice",
         "city" => "Melbourne",
         "age" => 34,
         "tags" => ["a", "b"],
         "score" => 1.5
       }},
      {"bob", %{"name" => "Bob", "city" => "Sydney", "age" => 28, "tags" => ["b"], "score" => 2}},
      {"carol", %{"name" => "Carol", "city" => "Melbourne", "nickname" => nil, "tags" => []}},
      {"dan", %{"name" => "Dan", "city" => "Hobart", "age" => "unknown", "tags" => ["c"]}}
    ]

    Enum.each(documents, fn {key, value} ->
      {:ok, _} = KV.upsert(ns, key, Jason.encode!(value), datatype: 1)
    end)
  end
end
