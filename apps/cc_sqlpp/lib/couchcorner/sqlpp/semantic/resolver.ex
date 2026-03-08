# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Semantic.Resolver do
  @moduledoc """
  Namespace resolution and authorisation for a compiled statement.

  Resolution goes through the topology cache, which is invalidated by every catalog mutation.
  The cache can only delay a manifest change by its TTL; it cannot invent a collection, because
  the value it holds is the resolved namespace from PostgreSQL.

  Authorisation happens after compilation, once per referenced keyspace, with the action
  derived from the statement kind. It happens on every execution - including for a prepared
  statement - so a cached plan can never grant a privilege its caller does not have.
  """

  alias CouchCorner.Auth.Roles
  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Storage.Catalog
  alias CouchCorner.Topology.Cache

  @cache_ttl_ms 5_000

  @doc "Resolve a three-part keyspace path to a namespace with identifiers."
  @spec resolve([String.t()]) :: {:ok, Namespace.t()} | {:error, Error.t()}
  def resolve([bucket, scope, collection]) do
    Cache.fetch({:query_keyspace, bucket, scope, collection}, @cache_ttl_ms, fn ->
      Catalog.resolve(%Namespace{bucket: bucket, scope: scope, collection: collection}, :query)
    end)
  end

  def resolve(path) do
    {:error, Error.new(:keyspace_error, message: "Invalid keyspace #{Enum.join(path, ".")}")}
  end

  @doc "The authorisation action a statement kind requires."
  @spec action(atom()) :: atom()
  def action(:select), do: :query_select
  def action(:select_raw), do: :query_select
  def action(:insert), do: :query_insert
  def action(:upsert), do: :query_insert
  def action(:update), do: :query_update
  def action(:delete), do: :query_delete
  def action(:create_index), do: :query_manage_index
  def action(:drop_index), do: :query_manage_index
  def action(_), do: :query_select

  @doc """
  Check every keyspace the statement touches. Returns the first denial.

  All keyspaces are checked even when an earlier one already failed, so that the set of
  collections a statement touches is not observable through the order of denials; the error
  itself names one namespace, as the reference does.
  """
  @spec authorise(map(), [Namespace.t()], atom()) :: :ok | {:error, Error.t()}
  def authorise(user, namespaces, action) do
    Enum.reduce_while(namespaces, :ok, fn namespace, :ok ->
      case Roles.check(user, action, namespace) do
        :ok -> {:cont, :ok}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  @doc "Apply the query context to a partial namespace (`bucket` or `bucket.scope`)."
  @spec expand([String.t()], map()) :: [String.t()]
  def expand([bucket], %{scope: scope, collection: collection})
      when is_binary(scope) and is_binary(collection),
      do: [bucket, scope, collection]

  def expand([bucket], _context), do: [bucket, "_default", "_default"]
  def expand(path, _context), do: path
end
