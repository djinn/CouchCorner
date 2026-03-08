# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Topology.Cache do
  @moduledoc """
  ETS cache for cluster configuration and collection manifests.

  Only metadata is cached. Documents are not cached in the initial release: a document cache
  introduces a consistency problem that this project has decided not to have yet.

  Entries expire. Configuration revisions come from PostgreSQL (`manifest_uid`), so a stale cache
  can only delay a manifest change by the TTL, never invent one. Explicit invalidation happens on
  every catalog mutation.
  """

  use GenServer

  @table :cc_topology_cache
  @revision_key :cluster_revision

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    table =
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        read_concurrency: true,
        write_concurrency: true
      ])

    :ets.insert(table, {@revision_key, 1})
    {:ok, %{table: table}}
  end

  @doc """
  Fetch `key`, computing it with `fun` on a miss. `ttl_ms` bounds staleness.
  """
  @spec fetch(term(), non_neg_integer(), (-> value)) :: value when value: term()
  def fetch(key, ttl_ms, fun) do
    case lookup(key) do
      {:ok, value} ->
        value

      :miss ->
        value = fun.()
        put(key, value, ttl_ms)
        value
    end
  end

  @doc "Look up without computing."
  @spec lookup(term()) :: {:ok, term()} | :miss
  def lookup(key) do
    now = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, value, expires_at}] when expires_at > now ->
        {:ok, value}

      [{^key, _value, _expired}] ->
        :ets.delete(@table, key)
        :miss

      [] ->
        :miss
    end
  rescue
    ArgumentError -> :miss
  end

  @doc "Store a value with a TTL."
  @spec put(term(), term(), non_neg_integer()) :: :ok
  def put(key, value, ttl_ms) do
    expires_at = System.monotonic_time(:millisecond) + ttl_ms
    GenServer.call(__MODULE__, {:put, key, value, expires_at})
  catch
    :exit, _ -> :ok
  end

  @doc "Drop one key."
  @spec invalidate(term()) :: :ok
  def invalidate(key) do
    GenServer.call(__MODULE__, {:invalidate, key})
  catch
    :exit, _ -> :ok
  end

  @doc "Drop everything and bump the cluster revision."
  @spec invalidate_all() :: :ok
  def invalidate_all do
    GenServer.call(__MODULE__, :invalidate_all)
  catch
    :exit, _ -> :ok
  end

  @doc "Monotonic configuration revision, bumped on every invalidation."
  @spec revision() :: pos_integer()
  def revision do
    case :ets.lookup(@table, @revision_key) do
      [{key, revision}] when key == @revision_key -> revision
      [] -> 1
    end
  rescue
    ArgumentError -> 1
  end

  @impl true
  def handle_call({:put, key, value, expires_at}, _from, state) do
    :ets.insert(@table, {key, value, expires_at})
    {:reply, :ok, state}
  end

  def handle_call({:invalidate, key}, _from, state) do
    :ets.delete(@table, key)
    {:reply, :ok, state}
  end

  def handle_call(:invalidate_all, _from, state) do
    :ets.delete_all_objects(@table)
    :ets.insert(@table, {@revision_key, revision() + 1})
    {:reply, :ok, state}
  end
end
