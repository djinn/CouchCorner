# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Index.Definition do
  @moduledoc """
  A normalised index definition.

  A Couchbase index is a SQL++ expression list plus an optional condition, scoped to one
  collection. PostgreSQL wants an expression list plus a partial-index predicate, so the
  normalised form keeps both descriptions of the same thing:

    * the AST, for diagnostics and for re-rendering the original statement;
    * the generated SQL, produced by the *query compiler's* expression generator.

  There is only one expression generator. An index whose expressions were built by a second
  implementation would silently disagree with the queries it is meant to serve -- on a path
  segment, on a type coercion, on anything -- and the disagreement would be invisible until a
  query returned different rows with the index present.

  Parameters are refused: an index expression must be a constant function of the document.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.SQLPP.Ast
  alias CouchCorner.SQLPP.Compiler.Expressions

  defstruct [
    :name,
    :primary,
    :keys,
    :condition,
    :namespace,
    :physical_name,
    :definition,
    :generated_sql
  ]

  @type key :: %{expression: term(), direction: :asc | :desc, sql: String.t()}
  @type t :: %__MODULE__{
          name: String.t(),
          primary: boolean(),
          keys: [key()],
          condition: %{expression: term(), sql: String.t()} | nil,
          namespace: Namespace.t(),
          physical_name: String.t(),
          definition: String.t(),
          generated_sql: String.t()
        }

  @doc """
  Normalise a parsed `CREATE INDEX` statement for one namespace.

  The keyspace in the statement has already been resolved by the caller, so a definition can
  never name a collection other than the one its rows will be checked against.
  """
  @spec new(map(), Namespace.t()) :: {:ok, t()} | {:error, Error.t()}
  def new(spec, %Namespace{} = namespace) do
    name = spec.name
    primary = spec.primary == true
    fields = Map.get(spec, :fields) || []
    where = Map.get(spec, :where)

    with {:ok, keys} <- keys(fields, primary),
         {:ok, condition} <- condition(where) do
      definition = render(name, primary, fields, where, namespace)

      {:ok,
       %__MODULE__{
         name: name,
         primary: primary,
         keys: keys,
         condition: condition,
         namespace: namespace,
         physical_name: physical_name(namespace, name),
         definition: definition
       }}
    end
  end

  @doc """
  The physical PostgreSQL identifier for an index.

  It is derived from the collection and the index name, so a rebuild after a catalog restore
  targets the same object instead of accumulating `_1`, `_2` variants. Thirty bytes, well inside
  PostgreSQL's 63-byte identifier limit.
  """
  @spec physical_name(Namespace.t(), String.t()) :: String.t()
  def physical_name(%Namespace{collection_id: collection_id}, name) do
    digest =
      :crypto.hash(:sha256, "#{collection_id}/#{name}")
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    "ccidx_" <> digest
  end

  @doc "The child index for one partition of the documents table."
  @spec partition_name(t(), String.t()) :: String.t()
  def partition_name(%__MODULE__{physical_name: physical}, partition) do
    digest =
      :crypto.hash(:sha256, physical <> "/" <> partition)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 24)

    "ccidx_" <> digest
  end

  defp keys([], true), do: {:ok, []}

  defp keys([], false) do
    {:error, Error.new(:invalid_argument, message: "A secondary index needs at least one key")}
  end

  defp keys(fields, _primary) do
    state = %{params: [], gen: 0}
    scope = document_scope()

    {keys, state} =
      Enum.map_reduce(fields, state, fn {expression, direction}, state ->
        {sql, state} = Expressions.value(expression, scope, state)
        {%{expression: expression, direction: direction, sql: sql}, state}
      end)

    case state.params do
      [] ->
        {:ok, keys}

      _ ->
        {:error,
         Error.new(:invalid_argument, message: "An index expression may not contain parameters")}
    end
  rescue
    error in Error -> {:error, error}
  end

  defp condition(nil), do: {:ok, nil}

  defp condition(where) do
    scope = document_scope()
    {sql, state} = Expressions.predicate(where, scope, %{params: [], gen: 0})

    case state.params do
      [] ->
        {:ok, %{expression: where, sql: sql}}

      _ ->
        {:error,
         Error.new(:invalid_argument, message: "An index condition may not contain parameters")}
    end
  rescue
    error in Error -> {:error, error}
  end

  # The path expressions of an index are evaluated against the document body, exactly as they
  # are inside a query. The alias is not nameable by the statement; it only gives the compiler a
  # base for the first path segment.
  defp document_scope do
    %{aliases: %{"doc" => %{base: "body_json", ref: "doc"}}, default: "doc", bindings: %{}}
  end

  defp render(name, primary, fields, where, namespace) do
    keys =
      if primary do
        "PRIMARY"
      else
        Enum.map_join(fields, ", ", fn {expression, direction} ->
          "#{Ast.expr(expression)} #{direction |> Atom.to_string() |> String.upcase()}"
        end)
      end

    condition = if where, do: " WHERE #{Ast.expr(where)}", else: ""

    "CREATE #{if primary, do: "PRIMARY ", else: ""}INDEX #{name} ON #{Namespace.path(namespace)} (#{keys})#{condition}"
  end
end
