# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Pools do
  @moduledoc """
  Bounded PostgreSQL connection pools.

  Four pools, never one shared pool: a long-running query must not be able to starve KV
  mutations, and a migration job must not be able to starve the query service. Sizes are
  starting values (specification §18.2), and the aggregate is deliberately reported by
  `/couchcorner/v1/status` so that an operator can check it against `max_connections`.
  """

  alias CouchCorner.Core.Error

  @pools [:kv, :query, :admin, :migration]

  @doc "Pool names."
  def pools, do: @pools

  @doc "Named process for a pool."
  @spec name(atom()) :: atom()
  def name(pool) when pool in @pools do
    :"couchcorner.pool.#{pool}"
  end

  @doc """
  Child specs for all pools. Sizes come from configuration; a missing URL raises at boot
  because a gateway without storage must not accept connections.
  """
  @spec child_specs(keyword()) :: [Supervisor.child_spec() | {module(), term()} | module()]
  def child_specs(opts \\ []) do
    url = Keyword.get_lazy(opts, :url, &default_url!/0)

    sizes =
      Keyword.get_lazy(opts, :sizes, fn ->
        Application.get_env(:cc_storage, :pool_sizes, %{kv: 32, query: 16, admin: 4, migration: 8})
      end)

    Enum.map(@pools, fn pool ->
      size = Map.get(sizes, pool, 4)

      Supervisor.child_spec({Postgrex, pool_opts(pool, url, size)}, id: name(pool))
    end)
  end

  defp pool_opts(pool, url, size) do
    CouchCorner.Storage.URL.parse(url) ++
      [
        name: name(pool),
        pool_size: size,
        types: CouchCorner.Storage.Types,
        timeout: 15_000,
        queue_target: 50,
        queue_interval: 1_000,
        backoff_type: :exp,
        max_backoff: 5_000,
        show_sensitive_data_on_connection_error: false,
        parameters: [application_name: "couchcorner-#{pool}"]
      ]
  end

  defp default_url! do
    case Application.get_env(:cc_storage, :database_url) do
      nil -> raise ArgumentError, "cc_storage: database_url / DATABASE_URL is not configured"
      url -> url
    end
  end

  @doc "Run a query on a pool."
  @spec query(atom(), String.t(), list(), keyword()) ::
          {:ok, Postgrex.Result.t()} | {:error, Error.t()}
  def query(pool, sql, params \\ [], opts \\ []) do
    case Postgrex.query(name(pool), sql, params, opts) do
      {:ok, result} ->
        {:ok, result}

      {:error, %{postgres: %{code: code, message: message}}} ->
        {:error, Error.new(:internal, details: %{pg_code: code, message: message})}

      # A pool that cannot hand out a connection is not an internal error: the database is
      # unreachable, overloaded or still connecting. Saying `temp_failure` is what lets a caller
      # (and an operator reading the log) tell "try again" apart from "this statement is wrong".
      {:error, %DBConnection.ConnectionError{} = reason} ->
        {:error,
         Error.new(:temp_failure,
           message: "database unavailable: #{first_line(reason.message)}",
           details: %{reason: reason.reason}
         )}

      {:error, reason} ->
        {:error, Error.from_reason(reason)}
    end
  end

  defp first_line(message) when is_binary(message) do
    message |> String.split("\n", parts: 2) |> hd()
  end

  defp first_line(_), do: "no detail"

  @doc "Run a query and raise on failure. Only for internal, trusted statements."
  @spec query!(atom(), String.t(), list(), keyword()) :: Postgrex.Result.t()
  def query!(pool, sql, params \\ [], opts \\ []) do
    case query(pool, sql, params, opts) do
      {:ok, result} ->
        result

      {:error, error} ->
        detail = get_in(error.details, [:message]) || error.message
        raise RuntimeError, "storage query failed: #{detail}"
    end
  end

  @doc """
  Run `fun` inside a transaction on `pool`. Returning `{:error, %Error{}}` commits unless the
  caller rolls back explicitly; use `rollback/2` for business errors.
  """
  @spec transaction(atom(), (Postgrex.conn() -> result), keyword()) ::
          {:ok, result} | {:error, Error.t()}
        when result: term()
  def transaction(pool, fun, opts \\ []) do
    case Postgrex.transaction(name(pool), fun, opts) do
      # Transaction bodies commonly return `{:ok, value}`; flatten so callers see one layer of
      # result, never `{:ok, {:ok, value}}`.
      {:ok, {:ok, result}} -> {:ok, result}
      {:ok, {:ok, first, second}} -> {:ok, first, second}
      {:ok, {:ok, first, second, third}} -> {:ok, first, second, third}
      {:ok, {:error, %Error{} = error}} -> {:error, error}
      {:ok, result} -> {:ok, result}
      {:error, %Error{} = error} -> {:error, error}
      {:error, {:error, %Error{} = error}} -> {:error, error}
      {:error, reason} -> {:error, Error.from_reason(reason)}
    end
  end

  @doc "Abort the current transaction with a typed error."
  @spec rollback(Postgrex.conn(), Error.t()) :: no_return()
  def rollback(conn, %Error{} = error), do: Postgrex.rollback(conn, error)

  @doc "True when a pool's process is running (used by health checks and tests)."
  @spec up?(atom()) :: boolean()
  def up?(pool) do
    case Process.whereis(name(pool)) do
      nil -> false
      pid -> Process.alive?(pid)
    end
  end
end
