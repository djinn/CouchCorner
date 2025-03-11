defmodule CouchCorner.KV.TestSupport do
  @moduledoc false

  alias CouchCorner.Core.Namespace
  alias CouchCorner.Storage.{Catalog, Pools}

  @doc "Clear document state between integration tests."
  def reset! do
    Pools.query!(
      :admin,
      "TRUNCATE cc_data.documents, cc_data.mutations, cc_system.mutation_sequences"
    )
  end

  @doc "The default `default._default._default` namespace."
  def ns do
    {:ok, ns} = Catalog.resolve(%Namespace{bucket: "default"}, :kv)
    ns
  end
end
