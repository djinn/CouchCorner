# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Index do
  @moduledoc """
  Secondary index lifecycle: create, drop, rebuild, list, usage.

  This module is also the `cc_sqlpp` index manager. The dependency runs one way --
  `cc_index` depends on the compiler because an index expression *is* a SQL++ expression -- so
  the executor calls this module through `:cc_sqlpp, :index_manager` rather than a compile-time
  reference. See `CouchCorner.Index.Definition` for why the expression generator is shared.

  Builds are synchronous and idempotent. A build that is interrupted leaves partition indexes
  and a catalog row in state `building`; running it again resumes from what exists. An
  `ALTER INDEX ... ATTACH PARTITION` on an already attached partition is not re-run because the
  attached set is read first.

  Compatibility is not claimed by creating an index. `CREATE INDEX` succeeding proves that the
  DDL parsed, and nothing else; the `index/` conformance suite is what demonstrates that results
  are identical before, during and after the lifecycle.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Index.{Catalog, DDL, Definition}
  alias CouchCorner.SQLPP.Parser
  alias CouchCorner.SQLPP.Semantic.Resolver
  alias CouchCorner.Storage.Pools

  @doc """
  Enter point used by `cc_sqlpp` for `CREATE INDEX` / `DROP INDEX`.
  """
  @spec execute(term(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def execute({:create_index, spec}, opts), do: create(spec, opts)
  def execute({:drop_index, spec}, opts), do: drop(spec, opts)

  @doc "Create the index a parsed `CREATE INDEX` statement describes."
  @spec create(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def create(spec, opts \\ []) do
    with {:ok, namespace} <- resolve(spec.keyspace, opts),
         :ok <- authorise(namespace, opts),
         {:ok, definition} <- Definition.new(spec, namespace),
         :ok <- absent(namespace, definition.name, opts),
         {:ok, partitions} <- DDL.partitions(),
         {:ok, _row} <- Catalog.put(definition, DDL.parent_sql(definition)),
         :ok <- build(definition, partitions) do
      _ = Catalog.mark_online(definition)
      {:ok, result()}
    end
  end

  @doc "Drop the index a parsed `DROP INDEX` statement describes."
  @spec drop(map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def drop(spec, opts \\ []) do
    with {:ok, namespace} <- resolve(spec.keyspace, opts),
         :ok <- authorise(namespace, opts),
         {:ok, partitions} <- DDL.partitions() do
      definition = %Definition{
        name: spec.name,
        namespace: namespace,
        physical_name: Definition.physical_name(namespace, spec.name)
      }

      attached = DDL.attached_partitions(definition)

      statements =
        if attached == [] do
          DDL.drop_orphans(definition, partitions)
        else
          ["DROP INDEX IF EXISTS cc_data.#{definition.physical_name}"]
        end

      with :ok <- run_all(statements),
           :ok <- Catalog.delete(namespace, spec.name) do
        {:ok, result()}
      end
    end
  end

  @doc "Rebuild an index from the definition stored in the catalog."
  @spec rebuild(Namespace.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def rebuild(%Namespace{} = namespace, name, opts \\ []) do
    with {:ok, row} <- Catalog.get(namespace, name),
         {:ok, statement} <- Parser.parse(row["definition"]),
         {:create_index, spec} <- statement do
      create(spec, opts |> Keyword.put(:query_context, %{}) |> Keyword.put(:rebuild, true))
    else
      {:error, %Error{} = error} ->
        {:error, error}

      other ->
        {:error,
         Error.new(:invalid_config,
           message: "Index definition cannot be rebuilt: #{inspect(other)}"
         )}
    end
  end

  @doc "Indexes of a collection with their build state and physical statistics."
  @spec list(Namespace.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(%Namespace{} = namespace) do
    with {:ok, partitions} <- DDL.partitions(),
         {:ok, rows} <- Catalog.list(namespace) do
      {:ok,
       Enum.map(rows, fn row ->
         definition = %Definition{
           name: row["name"],
           namespace: namespace,
           physical_name: row["physical_name"]
         }

         Map.put(row, "physical", DDL.usage(definition, partitions))
       end)}
    end
  end

  @doc "One index, or `:index_not_found`."
  @spec get(Namespace.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def get(%Namespace{} = namespace, name), do: Catalog.get(namespace, name)

  @doc """
  Record that a definition has been checked against the reference behaviour.

  The check itself lives in the conformance suite, which is the only place with both sides of
  the comparison. This function exists so the result of that check is visible in the catalog
  rather than in a CI log nobody reads.
  """
  @spec mark_compatibility(Namespace.t(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def mark_compatibility(%Namespace{} = namespace, name, status) do
    with {:ok, _row} <- Catalog.get(namespace, name) do
      Catalog.set_compatibility(%Definition{namespace: namespace, name: name}, status)
    end
  end

  # Couchbase refuses to create an index whose name is already used in the collection. Silently
  # replacing it would turn a typo into a rebuild of somebody else's index.
  defp absent(namespace, name, opts) do
    if Keyword.get(opts, :rebuild, false) do
      :ok
    else
      check_absent(namespace, name)
    end
  end

  defp check_absent(namespace, name) do
    case Catalog.get(namespace, name) do
      {:ok, _row} -> {:error, Error.new(:index_exists, message: "Index already exists: #{name}")}
      {:error, %Error{kind: :index_not_found}} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp build(definition, partitions) do
    attached = DDL.attached_partitions(definition)

    statements =
      if attached == [] do
        DDL.build_statements(definition, partitions)
      else
        # The parent exists: finish by attaching any partition that is still missing rather
        # than rebuilding indexes that are already valid.
        attached = MapSet.new(attached)

        missing =
          Enum.reject(partitions, fn partition ->
            MapSet.member?(attached, Definition.partition_name(definition, partition))
          end)

        Enum.map(missing, fn partition ->
          "ALTER INDEX cc_data.#{definition.physical_name} ATTACH PARTITION cc_data.#{Definition.partition_name(definition, partition)}"
        end)
      end

    case run_all(statements) do
      :ok ->
        :ok

      {:error, %Error{} = error} ->
        Catalog.mark_failed(definition, error)
        {:error, error}
    end
  end

  defp run_all(statements) do
    Enum.reduce_while(statements, :ok, fn sql, :ok ->
      case Pools.query(:admin, sql, [], timeout: 600_000) do
        {:ok, _result} -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, translate(error)}}
      end
    end)
  end

  defp resolve([], opts) do
    context = Keyword.get(opts, :query_context, %{})

    resolve(
      [
        Map.get(context, :bucket) || Map.get(context, "bucket") || "default",
        Map.get(context, :scope) || Map.get(context, "scope") || "_default",
        Map.get(context, :collection) || Map.get(context, "collection") || "_default"
      ],
      opts
    )
  end

  defp resolve(path, opts) do
    context = Keyword.get(opts, :query_context, %{})
    path = Resolver.expand(path, context)

    case Resolver.resolve(path) do
      {:ok, namespace} -> {:ok, namespace}
      {:error, error} -> {:error, error}
    end
  end

  defp authorise(namespace, opts) do
    case Keyword.get(opts, :user) do
      nil -> :ok
      user -> Resolver.authorise(user, [namespace], :query_manage_index)
    end
  end

  defp result, do: %{results: [], status: "success", warnings: []}

  # PostgreSQL's message can name tables and columns; the client gets a category.
  defp translate(%Error{} = error), do: error

  defp translate(%Postgrex.Error{postgres: %{code: code, message: message}}) do
    kind =
      case code do
        :duplicate_table -> :invalid_argument
        :duplicate_object -> :invalid_argument
        :insufficient_privilege -> :invalid_argument
        :undefined_table -> :keyspace_not_found
        :lock_not_available -> :temp_failure
        _ -> :internal
      end

    Error.new(kind, message: "Index build failed", details: %{pg_code: code, pg_message: message})
  end

  defp translate(error), do: Error.from_reason(error)
end
