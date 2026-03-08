# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.ExpirationWorker do
  @moduledoc """
  Periodic physical cleanup of expired documents.

  Logical expiry is already enforced by every read and write: an expired document is invisible
  whether or not this worker runs. The worker exists so expired rows do not accumulate forever,
  which means it may be stopped during maintenance without changing any answer a client sees.

  Each pass deletes a bounded batch through `Expiration.sweep/2`, which selects rows with
  `FOR UPDATE SKIP LOCKED` and deletes them by key. Failures are logged and retried on the next
  tick; a sweep that cannot run must not take the gateway down.
  """

  use GenServer
  require Logger

  alias CouchCorner.Storage.Expiration

  @default_interval_ms 5_000
  @default_batch 1_000

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    state = %{
      interval: Keyword.get(opts, :interval_ms, @default_interval_ms),
      batch: Keyword.get(opts, :batch, @default_batch),
      pool: Keyword.get(opts, :pool, :migration)
    }

    {:ok, schedule(state)}
  end

  @impl true
  def handle_info(:sweep, state) do
    removed = Expiration.sweep(state.batch, state.pool)

    if removed > 0 do
      Logger.debug("expiration sweep removed #{removed} documents")
    end

    {:noreply, schedule(state)}
  rescue
    error ->
      Logger.error("expiration sweep failed: #{Exception.message(error)}")
      {:noreply, schedule(state)}
  end

  defp schedule(state) do
    Process.send_after(self(), :sweep, state.interval)
    state
  end
end
