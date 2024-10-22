defmodule CouchCorner.Storage.TestSupport do
  @moduledoc false

  alias CouchCorner.Core.Namespace
  alias CouchCorner.Storage.{Catalog, Pools}

  @doc "Truncate document state between integration tests. The catalog is left intact."
  def reset! do
    Pools.query!(:admin, """
    TRUNCATE cc_data.documents, cc_data.mutations, cc_system.mutation_sequences
    """)
  end

  @doc "Resolve the default bucket/scope/collection."
  def default_ns do
    {:ok, ns} = Catalog.resolve(%Namespace{bucket: "default"}, :kv)
    ns
  end

  @doc "Create a bucket and return its `_default` namespace."
  def bucket!(name) do
    case Catalog.create_bucket(name, pool: :admin) do
      {:ok, _} -> :ok
      {:error, %{kind: :conflict}} -> :ok
    end

    {:ok, ns} = Catalog.resolve(%Namespace{bucket: name}, :kv)
    ns
  end

  @doc "Last journal row for a key."
  def last_mutation(key) do
    %Postgrex.Result{rows: rows} =
      Pools.query!(
        :admin,
        """
        SELECT vbucket, seqno::text, operation, cas::text
        FROM cc_data.mutations
        WHERE document_key = $1
        ORDER BY id DESC LIMIT 1
        """,
        [key]
      )

    case rows do
      [[vbucket, seqno, op, cas]] ->
        %{
          vbucket: vbucket,
          sequence: String.to_integer(seqno),
          operation: op,
          cas: String.to_integer(cas)
        }

      [] ->
        nil
    end
  end
end
