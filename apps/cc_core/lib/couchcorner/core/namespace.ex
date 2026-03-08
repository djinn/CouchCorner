# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Namespace do
  @moduledoc """
  A resolved collection namespace.

  Couchbase addresses data by bucket, scope and collection. The protocol addresses a collection
  by a 32-bit collection ID (with the bucket manifest providing the mapping) and the SDK often
  sends the collection-qualified key. Both forms resolve to this struct before any storage call,
  so authorisation and storage share one notion of "where".
  """

  @enforce_keys [:bucket]
  defstruct bucket: nil,
            scope: "_default",
            collection: "_default",
            bucket_id: nil,
            scope_id: nil,
            collection_id: nil,
            bucket_max_ttl: 0,
            collection_max_ttl: nil

  @type t :: %__MODULE__{
          bucket: String.t(),
          scope: String.t(),
          collection: String.t(),
          bucket_id: integer() | nil,
          scope_id: integer() | nil,
          collection_id: integer() | nil,
          bucket_max_ttl: non_neg_integer(),
          collection_max_ttl: non_neg_integer() | nil
        }

  @doc "The canonical `bucket.scope.collection` form used in SQL++ and diagnostics."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{bucket: bucket, scope: scope, collection: collection}) do
    "#{bucket}.#{scope}.#{collection}"
  end

  @doc "Resolved namespaces require a collection id before storage calls."
  @spec resolved?(t()) :: boolean()
  def resolved?(%__MODULE__{collection_id: nil}), do: false
  def resolved?(%__MODULE__{}), do: true

  @doc """
  Parse a keyspace path. Supports `bucket`, `bucket.scope.collection` and the escaped form
  `` `bucket`.`scope`.`collection` ``. Returns `{:error, :invalid_keyspace}` for malformed
  paths rather than guessing.
  """
  @spec parse(String.t()) :: {:ok, t()} | {:error, :invalid_keyspace}
  def parse(path) when is_binary(path) do
    case split_path(path) do
      {:ok, [bucket]} ->
        {:ok, %__MODULE__{bucket: bucket}}

      {:ok, [bucket, scope, collection]} ->
        {:ok, %__MODULE__{bucket: bucket, scope: scope, collection: collection}}

      _ ->
        {:error, :invalid_keyspace}
    end
  end

  def parse(_), do: {:error, :invalid_keyspace}

  defp split_path(path), do: do_split(path, [], "", false)

  defp do_split(<<>>, _acc, _current, true), do: :error

  defp do_split(<<>>, acc, current, false) do
    {:ok, Enum.reverse([current | acc]) |> Enum.reject(&(&1 == ""))}
  end

  defp do_split(<<?`, rest::binary>>, acc, current, false), do: do_split(rest, acc, current, true)
  defp do_split(<<?`, rest::binary>>, acc, current, true), do: do_split(rest, acc, current, false)

  defp do_split(<<?., rest::binary>>, acc, current, false),
    do: do_split(rest, [current | acc], "", false)

  defp do_split(<<char::utf8, rest::binary>>, acc, current, quoted),
    do: do_split(rest, acc, current <> <<char::utf8>>, quoted)
end
