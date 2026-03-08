# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Prepared do
  @moduledoc """
  Bounded cache of prepared statements.

  Three properties matter:

    * **Bounded.** A client that prepares a million distinct statements must not be able to
      exhaust the gateway's memory. The cache evicts expired entries first, then the oldest.
    * **Authorisation is not cached.** The stored value is the AST and its keyspaces; every
      execution re-checks the caller's roles, so a plan prepared by an administrator cannot be
      executed by a read-only user.
    * **Invalidation is honest.** A cached plan is dropped when its keyspace is dropped (the
      catalog revision changes) and when it expires. A stale plan can therefore never address a
      collection id that has been reallocated.

  Statements are keyed by their textual name, not by fingerprint: `PREPARE` names are the
  client's identity for a statement, and two names for the same text are two entries, as they
  are in the reference.
  """

  use GenServer

  @max_entries 1_024
  @default_ttl_ms :timer.minutes(15)

  @doc "Start the cache."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Store a prepared statement under `name`."
  @spec put(String.t(), map()) :: :ok
  def put(name, entry) when is_binary(name) and is_map(entry) do
    ensure_started()
    GenServer.call(__MODULE__, {:put, name, entry})
  end

  @doc "Fetch a prepared statement, or a typed error when it is unknown or expired."
  @spec fetch(String.t()) :: {:ok, map()} | {:error, CouchCorner.Core.Error.t()}
  def fetch(name) when is_binary(name) do
    ensure_started()
    GenServer.call(__MODULE__, {:fetch, name})
  end

  @doc "Drop every entry (used when a catalog revision change invalidates keyspace ids)."
  @spec clear() :: :ok
  def clear do
    ensure_started()
    GenServer.call(__MODULE__, :clear)
  end

  @doc "Current entry count (tests and diagnostics)."
  @spec size() :: non_neg_integer()
  def size do
    ensure_started()
    GenServer.call(__MODULE__, :size)
  end

  defp ensure_started do
    if Process.whereis(__MODULE__) == nil do
      case start_link() do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       entries: %{},
       sequence: 0,
       max: Keyword.get(opts, :max_entries, @max_entries),
       ttl_ms: Keyword.get(opts, :ttl_ms, @default_ttl_ms)
     }}
  end

  @impl true
  def handle_call({:put, name, entry}, _from, state) do
    sequence = state.sequence + 1
    entry = Map.merge(entry, %{stored_at: now(), sequence: sequence})
    entries = Map.put(state.entries, name, entry)
    {:reply, :ok, %{state | entries: evict(entries, state.max, state.ttl_ms), sequence: sequence}}
  end

  def handle_call({:fetch, name}, _from, state) do
    case Map.fetch(state.entries, name) do
      :error ->
        {:reply,
         {:error,
          CouchCorner.Core.Error.new(:invalid_argument,
            message: "Prepared statement #{name} not found"
          )}, state}

      {:ok, entry} ->
        if expired?(entry, state.ttl_ms) do
          {:reply,
           {:error,
            CouchCorner.Core.Error.new(:invalid_argument,
              message: "Prepared statement #{name} has expired"
            )}, %{state | entries: Map.delete(state.entries, name)}}
        else
          {:reply, {:ok, entry}, state}
        end
    end
  end

  def handle_call(:clear, _from, state), do: {:reply, :ok, %{state | entries: %{}}}
  def handle_call(:size, _from, state), do: {:reply, map_size(state.entries), state}

  defp evict(entries, max, ttl_ms) do
    entries
    |> Enum.reject(fn {_name, entry} -> expired?(entry, ttl_ms) end)
    |> Map.new()
    |> then(fn entries ->
      if map_size(entries) <= max do
        entries
      else
        entries
        |> Enum.sort_by(fn {_name, entry} -> entry.sequence end)
        |> Enum.drop(map_size(entries) - max)
        |> Map.new()
      end
    end)
  end

  defp expired?(entry, ttl_ms), do: now() - entry.stored_at > ttl_ms

  defp now, do: System.monotonic_time(:millisecond)
end
