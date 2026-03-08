# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Index.Catalog do
  @moduledoc """
  Index metadata in `cc_catalog.index_definitions`.

  The catalog keeps the original definition, the normalised form, the generated PostgreSQL
  identifiers and the build state. A definition is visible as soon as it is created, in state
  `building`, and becomes `online` only when its DDL has been applied. A failed build stays in
  the catalog in state `failed` with its last error, because an index that silently disappeared
  is worse than one that is visibly broken.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Index.Definition
  alias CouchCorner.Storage.Pools

  @columns """
  id, name, is_primary, definition, normalized, generated_sql, physical_name, state,
  compatibility, last_error, last_validated_at, created_at
  """

  @doc "Insert or replace a definition row in state `building`."
  @spec put(Definition.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def put(%Definition{namespace: namespace} = definition, generated_sql) do
    sql = """
    INSERT INTO cc_catalog.index_definitions
      (bucket_id, scope_id, collection_id, name, is_primary, definition, normalized,
       generated_sql, physical_name, state, compatibility)
    VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, 'building', 'unknown')
    ON CONFLICT (collection_id, name) DO UPDATE SET
      is_primary = EXCLUDED.is_primary,
      definition = EXCLUDED.definition,
      normalized = EXCLUDED.normalized,
      generated_sql = EXCLUDED.generated_sql,
      physical_name = EXCLUDED.physical_name,
      state = 'building',
      compatibility = 'unknown',
      last_error = NULL
    RETURNING #{@columns}
    """

    params = [
      namespace.bucket_id,
      namespace.scope_id,
      namespace.collection_id,
      definition.name,
      definition.primary,
      definition.definition,
      Jason.encode!(normalised(definition)),
      generated_sql,
      definition.physical_name
    ]

    case Pools.query(:admin, sql, params) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, to_map(row)}
      {:error, error} -> {:error, translate(error)}
    end
  end

  @doc "Mark a definition online, or failed with the error that stopped it."
  @spec mark_online(Definition.t()) :: {:ok, map()} | {:error, Error.t()}
  def mark_online(%Definition{namespace: namespace, name: name}) do
    sql = """
    UPDATE cc_catalog.index_definitions
    SET state = 'online', last_error = NULL, last_validated_at = now()
    WHERE collection_id = $1 AND name = $2
    RETURNING #{@columns}
    """

    case Pools.query(:admin, sql, [namespace.collection_id, name]) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, to_map(row)}
      {:ok, %Postgrex.Result{rows: []}} -> {:error, not_found(name)}
      {:error, error} -> {:error, translate(error)}
    end
  end

  @spec mark_failed(Definition.t(), Error.t()) :: :ok
  def mark_failed(%Definition{namespace: namespace, name: name}, %Error{} = error) do
    sql = """
    UPDATE cc_catalog.index_definitions
    SET state = 'failed', last_error = $3
    WHERE collection_id = $1 AND name = $2
    """

    _ = Pools.query(:admin, sql, [namespace.collection_id, name, error.message])
    :ok
  end

  @spec set_compatibility(Definition.t(), String.t()) :: :ok
  def set_compatibility(%Definition{namespace: namespace, name: name}, status) do
    sql = """
    UPDATE cc_catalog.index_definitions
    SET compatibility = $3, last_validated_at = now()
    WHERE collection_id = $1 AND name = $2
    """

    _ = Pools.query(:admin, sql, [namespace.collection_id, name, status])
    :ok
  end

  @doc "Fetch one definition by name."
  @spec get(Namespace.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def get(%Namespace{collection_id: collection_id}, name) do
    sql =
      "SELECT #{@columns} FROM cc_catalog.index_definitions WHERE collection_id = $1 AND name = $2"

    case Pools.query(:kv, sql, [collection_id, name]) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, to_map(row)}
      {:ok, %Postgrex.Result{rows: []}} -> {:error, not_found(name)}
      {:error, error} -> {:error, translate(error)}
    end
  end

  @doc "Every index of a collection, ordered by name."
  @spec list(Namespace.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(%Namespace{collection_id: collection_id}) do
    sql = """
    SELECT #{@columns} FROM cc_catalog.index_definitions
    WHERE collection_id = $1 ORDER BY name
    """

    case Pools.query(:kv, sql, [collection_id]) do
      {:ok, %Postgrex.Result{rows: rows}} -> {:ok, Enum.map(rows, &to_map/1)}
      {:error, error} -> {:error, translate(error)}
    end
  end

  @doc "Remove the catalog row."
  @spec delete(Namespace.t(), String.t()) :: :ok | {:error, Error.t()}
  def delete(%Namespace{collection_id: collection_id}, name) do
    sql = "DELETE FROM cc_catalog.index_definitions WHERE collection_id = $1 AND name = $2"

    case Pools.query(:admin, sql, [collection_id, name]) do
      {:ok, %Postgrex.Result{num_rows: 0}} -> {:error, not_found(name)}
      {:ok, _} -> :ok
      {:error, error} -> {:error, translate(error)}
    end
  end

  defp not_found(name) do
    Error.new(:index_not_found, message: "Index not found: #{name}")
  end

  defp normalised(%Definition{} = definition) do
    %{
      "primary" => definition.primary,
      "keys" =>
        Enum.map(definition.keys, fn key ->
          %{
            "expression" => CouchCorner.SQLPP.Ast.expr(key.expression),
            "direction" => key.direction
          }
        end),
      "condition" =>
        definition.condition && CouchCorner.SQLPP.Ast.expr(definition.condition.expression),
      "collection_id" => definition.namespace.collection_id,
      "physical_name" => definition.physical_name
    }
  end

  defp to_map([
         id,
         name,
         primary,
         definition,
         normalized,
         generated_sql,
         physical_name,
         state,
         compatibility,
         last_error,
         last_validated_at,
         created_at
       ]) do
    %{
      "id" => id,
      "name" => name,
      "is_primary" => primary,
      "definition" => definition,
      # The storage types module leaves JSONB as text on this path; decode it so callers see the
      # definition as data rather than as a string they have to parse themselves.
      "normalized" => decode_json(normalized),
      "generated_sql" => generated_sql,
      "physical_name" => physical_name,
      "state" => state,
      "compatibility" => compatibility,
      "last_error" => last_error,
      "last_validated_at" => last_validated_at,
      "created_at" => created_at
    }
  end

  defp decode_json(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      {:error, _} -> value
    end
  end

  defp decode_json(value), do: value

  defp translate(%Error{} = error), do: error
  defp translate(error), do: Error.from_reason(error)
end
