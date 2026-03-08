# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Limiter do
  @moduledoc """
  Authentication rate limiting (specification §16.3, "configurable authentication rate limits").

  A fixed window per key, backed by ETS. Keys are composed by the caller (`{:user, name}`,
  `{:remote, ip}`, or both), because the useful limit depends on the deployment: an internal
  service with a service account should not be limited per remote address, while a public
  gateway should.

  Limits are deliberately forgiving by default (60 attempts per minute per key). The purpose is
  to make online guessing expensive, not to lock out a client that restarts its connection pool
  in a tight loop. Both the budget and the window are configuration, and the process holds no
  durable state: a gateway restart clears the counters, which is acceptable because the
  expensive work (PBKDF2/SCRAM) still has to be done for every attempt.
  """

  use GenServer

  alias CouchCorner.Core.Bounded

  @table __MODULE__
  @default_limit 60
  @default_window_ms 60_000

  @doc "Start the ETS owner."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc false
  @impl true
  def init(_opts) do
    table = :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

    # Monitors do not matter here: if this process dies the table disappears and the supervisor
    # restarts it. Callers see `:ets.error`, which `hit/4` does not handle, so `safe_hit/4`
    # treats a missing table as "allow" and logs. Rate limiting must not become an outage.
    {:ok, %{table: table}}
  end

  @doc """
  Count an attempt. Returns `{:ok, count}` or `{:error, :rate_limited}`.

  A missing ETS table (supervisor restarting) fails open. Authentication itself still happens;
  only the throttle is briefly absent.
  """
  @spec hit(term(), keyword()) :: {:ok, non_neg_integer()} | {:error, :rate_limited}
  def hit(key, opts \\ []) do
    limit =
      Keyword.get(
        opts,
        :limit,
        Application.get_env(:cc_auth, :auth_attempts_per_window, @default_limit)
      )

    window =
      Keyword.get(
        opts,
        :window_ms,
        Application.get_env(:cc_auth, :auth_window_ms, @default_window_ms)
      )

    Bounded.hit(@table, key, limit, window)
  rescue
    ArgumentError -> {:ok, 0}
  end

  @doc "Peek without counting."
  @spec count(term(), keyword()) :: non_neg_integer()
  def count(key, opts \\ []) do
    window = Keyword.get(opts, :window_ms, @default_window_ms)
    now = System.monotonic_time(:millisecond)
    window_start = div(now, window) * window

    case :ets.lookup(@table, {key, window_start}) do
      [{_key, count}] -> count
      [] -> 0
    end
  rescue
    ArgumentError -> 0
  end

  @doc "Clear the counter for a key (used after a successful login)."
  @spec reset(term()) :: :ok
  def reset(key) do
    :ets.match_delete(@table, {{key, :_}, :_})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Clear every counter. Only the supervisor and tests should need this."
  @spec reset_all() :: :ok
  def reset_all do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "True when the table is present (health and diagnostics)."
  @spec ready?() :: boolean()
  def ready? do
    :ets.whereis(@table) != :undefined
  end
end
