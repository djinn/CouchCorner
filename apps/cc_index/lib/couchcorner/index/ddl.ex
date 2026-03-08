# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Index.DDL do
  @moduledoc """
  PostgreSQL DDL for a normalised index definition.

  The documents table is partitioned by hash. A partitioned index has to be built one partition
  at a time if the build is not to block writes for its whole duration, and PostgreSQL cannot
  `CREATE INDEX CONCURRENTLY` on a partitioned table directly. The supported route is:

    1. `CREATE INDEX CONCURRENTLY` on each partition;
    2. `CREATE INDEX ... ON ONLY` the parent, which creates an invalid index immediately;
    3. `ALTER INDEX ... ATTACH PARTITION` for each partition index.

  Every step is idempotent, so a build interrupted half way is resumed rather than duplicated.

  The predicate is the collection, and only the collection. Logical expiry is not part of the
  index: a partial index predicate must be immutable, and `now()` is not. Expiry stays in the
  query predicate, where it already is.
  """

  alias CouchCorner.Index.Definition
  alias CouchCorner.Storage.Pools

  @table "cc_data.documents"
  @schema "cc_data"

  @doc """
  The single statement that describes the index on the parent table.

  Stored in the catalog so that an operator can read, audit, or reproduce what was built without
  re-running the compiler.
  """
  @spec parent_sql(Definition.t()) :: String.t()
  def parent_sql(%Definition{} = definition) do
    "CREATE INDEX #{definition.physical_name} ON #{@table} " <>
      "#{key_sql(definition)}#{predicate_sql(definition)}"
  end

  @doc "Statements that build the index, in order."
  @spec build_statements(Definition.t(), [String.t()]) :: [String.t()]
  def build_statements(%Definition{} = definition, partitions) do
    keys = key_sql(definition)
    predicate = predicate_sql(definition)

    case partitions do
      [] ->
        [
          "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{definition.physical_name} ON #{@table} #{keys}#{predicate}"
        ]

      partitions ->
        children =
          Enum.map(partitions, fn partition ->
            name = Definition.partition_name(definition, partition)

            # A CREATE INDEX cannot schema-qualify the index name: the index always lands in the
            # schema of its table. DROP INDEX and ALTER INDEX can qualify, and do.
            "CREATE INDEX CONCURRENTLY IF NOT EXISTS #{name} " <>
              "ON #{@schema}.#{partition} #{keys}#{predicate}"
          end)

        parent =
          "CREATE INDEX IF NOT EXISTS #{definition.physical_name} ON ONLY #{@table} #{keys}#{predicate}"

        attach =
          Enum.map(partitions, fn partition ->
            "ALTER INDEX #{@schema}.#{definition.physical_name} " <>
              "ATTACH PARTITION #{@schema}.#{Definition.partition_name(definition, partition)}"
          end)

        children ++ [parent | attach]
    end
  end

  @doc """
  Drop statements for a build that has no parent index but may have orphan partition indexes.

  A partitioned index cannot be dropped concurrently, so an online index is dropped through its
  parent in one statement; orphan children, which have no parent to cascade from, are dropped
  concurrently.
  """
  @spec drop_orphans(Definition.t(), [String.t()]) :: [String.t()]
  def drop_orphans(%Definition{} = definition, partitions) do
    Enum.map(partitions, fn partition ->
      "DROP INDEX CONCURRENTLY IF EXISTS #{@schema}.#{Definition.partition_name(definition, partition)}"
    end)
  end

  @doc """
  The partitions of the documents table, in a stable order.

  An empty list means the table is not partitioned in this deployment; the caller then builds a
  single ordinary index instead of failing.
  """
  @spec partitions() :: {:ok, [String.t()]} | {:error, term()}
  def partitions do
    sql = """
    SELECT c.relname
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    JOIN pg_class p ON p.oid = i.inhparent
    WHERE p.relname = 'documents' AND p.relnamespace = '#{@schema}'::regnamespace
    ORDER BY c.relname
    """

    case Pools.query(:admin, sql, []) do
      {:ok, %Postgrex.Result{rows: rows}} -> {:ok, Enum.map(rows, fn [name] -> name end)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Partition index names already attached to this index (empty when it does not exist)."
  @spec attached_partitions(Definition.t()) :: [String.t()]
  def attached_partitions(%Definition{physical_name: physical}) do
    sql = """
    SELECT c.relname
    FROM pg_inherits i
    JOIN pg_class c ON c.oid = i.inhrelid
    JOIN pg_class p ON p.oid = i.inhparent
    WHERE p.relname = $1 AND p.relnamespace = '#{@schema}'::regnamespace
    ORDER BY c.relname
    """

    case Pools.query(:admin, sql, [physical]) do
      {:ok, %Postgrex.Result{rows: rows}} -> Enum.map(rows, fn [name] -> name end)
      {:error, _error} -> []
    end
  end

  @doc "Size and scan statistics for each physical index of a definition."
  @spec usage(Definition.t(), [String.t()]) :: map()
  def usage(%Definition{} = definition, partitions) do
    names =
      [definition.physical_name | Enum.map(partitions, &Definition.partition_name(definition, &1))]

    sql = """
    SELECT c.relname, c.reltuples::bigint, pg_relation_size(c.oid),
           coalesce(s.idx_scan, 0)::bigint
    FROM pg_class c
    LEFT JOIN pg_stat_user_indexes s ON s.indexrelid = c.oid
    WHERE c.relname = ANY($1)
    """

    case Pools.query(:query, sql, [names]) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        %{
          indexes:
            Enum.map(rows, fn [name, tuples, bytes, scans] ->
              %{"name" => name, "rows" => tuples, "bytes" => bytes, "scans" => scans}
            end),
          bytes: rows |> Enum.map(fn [_, _, bytes, _] -> bytes end) |> Enum.sum(),
          scans: rows |> Enum.map(fn [_, _, _, scans] -> scans end) |> Enum.sum()
        }

      {:error, _error} ->
        %{indexes: [], bytes: 0, scans: 0}
    end
  end

  # A primary index is the collection's access path: the document key within the collection.
  defp key_sql(%Definition{primary: true}), do: "(document_key)"

  defp key_sql(%Definition{keys: keys}) do
    "(" <>
      Enum.map_join(keys, ", ", fn key ->
        "#{key.sql}#{if key.direction == :desc, do: " DESC", else: ""}"
      end) <> ")"
  end

  defp predicate_sql(%Definition{namespace: namespace, condition: condition}) do
    collection = "collection_id = #{namespace.collection_id}"

    case condition do
      nil -> " WHERE #{collection}"
      %{sql: sql} -> " WHERE (#{collection}) AND (#{sql})"
    end
  end
end
