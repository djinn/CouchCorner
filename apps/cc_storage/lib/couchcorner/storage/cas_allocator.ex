# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.CASAllocator do
  @moduledoc """
  Durable CAS token allocation in reserved blocks.

  A gateway reserves `block_size` tokens at a time in one transaction and hands them out from
  memory. A crash loses at most the unspent part of a block; the allocator has already advanced,
  so no token is ever reissued. That is the whole point: a reused CAS token lets a stale write
  win, which is silent data loss.

  Epoch handling: tokens are `epoch << 48 | value`. `couchcorner doctor --advance-cas-epoch`
  advances the epoch after a restore; gateways must then be restarted so they reserve from the
  new epoch.
  """

  use GenServer
  import Bitwise
  require Logger

  alias CouchCorner.Core.{CAS, Error}
  alias CouchCorner.Storage.{Numeric, Pools}

  @value_max (1 <<< 48) - 1

  defmodule State do
    @moduledoc false
    defstruct next: 1, max: 0, epoch: 0, block_size: 10_000, pool: :admin
  end

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Take the next CAS token. Falls back to a direct database reservation when the allocator is not
  running (CLI tasks, migration verification), which is slower but never wrong.
  """
  @spec next(atom()) :: non_neg_integer()
  def next(pool \\ :admin) do
    if Process.whereis(__MODULE__) do
      GenServer.call(__MODULE__, :next, 15_000)
    else
      {token, _state} = reserve(%State{pool: pool})
      token
    end
  end

  @doc "Advance the epoch. Refuses when gateways are attached to this database."
  @spec advance_epoch(atom()) :: {:ok, integer()} | {:error, Error.t()}
  def advance_epoch(pool \\ :admin) do
    Pools.transaction(pool, fn conn ->
      case Pools.query(
             pool,
             "SELECT count(*) FROM cc_system.gateways WHERE heartbeat_at > now() - interval '2 minutes'",
             []
           ) do
        {:ok, %Postgrex.Result{rows: [[count]]}} when count > 0 ->
          Pools.rollback(
            conn,
            Error.new(:conflict,
              message: "Cannot advance CAS epoch while #{count} gateway(s) are attached"
            )
          )

        {:ok, _} ->
          %Postgrex.Result{rows: [[epoch]]} =
            Pools.query!(
              pool,
              "UPDATE cc_system.cas_allocator SET epoch = epoch + 1, updated_at = now() WHERE id = 1 RETURNING epoch",
              []
            )

          epoch

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  @doc "Current allocator state, for diagnostics."
  @spec status(atom()) :: {:ok, map()} | {:error, Error.t()}
  def status(pool \\ :admin) do
    case Pools.query(
           pool,
           "SELECT last_cas::text, block_size, epoch FROM cc_system.cas_allocator WHERE id = 1"
         ) do
      {:ok, %Postgrex.Result{rows: [[last_cas, block_size, epoch]]}} ->
        {:ok, %{last_cas: Numeric.parse!(last_cas), block_size: block_size, epoch: epoch}}

      {:error, error} ->
        {:error, error}
    end
  end

  @impl true
  def init(opts) do
    pool = Keyword.get(opts, :pool, :admin)
    block_size = Keyword.get(opts, :block_size, 10_000)
    {:ok, %State{pool: pool, block_size: block_size}}
  end

  @impl true
  def handle_call(:next, _from, state) do
    if state.next <= state.max do
      {:reply, CAS.compose(state.epoch, state.next), %{state | next: state.next + 1}}
    else
      {token, new_state} = reserve(state)
      {:reply, token, new_state}
    end
  end

  defp reserve(%State{} = state) do
    %Postgrex.Result{rows: [[last_cas, _block_size, epoch]]} =
      Pools.query!(
        state.pool,
        """
        UPDATE cc_system.cas_allocator
        SET last_cas = last_cas + $1, updated_at = now()
        WHERE id = 1
        RETURNING last_cas::text, block_size, epoch
        """,
        [state.block_size]
      )

    last = Numeric.parse!(last_cas)
    size = state.block_size
    first = last - size + 1

    if first > @value_max or last > @value_max do
      raise Error.new(:internal,
              message:
                "CAS value space exhausted for epoch #{epoch}; run 'couchcorner doctor --advance-cas-epoch'"
            )
    end

    {CAS.compose(epoch, first), %State{state | next: first + 1, max: last, epoch: epoch}}
  end
end
