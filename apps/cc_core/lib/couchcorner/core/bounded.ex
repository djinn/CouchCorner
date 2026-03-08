# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Bounded do
  @moduledoc """
  Small helpers that make resource bounds explicit.

  The specification's invariant 8 forbids unbounded queues, caches, tasks and pools. These
  functions do not enforce anything by themselves; they exist so that "bounded" is a call site
  you can grep for, rather than an adjective in a comment.
  """

  @doc """
  Take at most `limit` elements and tell the caller whether more remain. Streams are not
  materialised beyond the limit plus one element.
  """
  @spec take_up_to(Enumerable.t(), non_neg_integer()) :: {list(), boolean()}
  def take_up_to(enum, limit) when is_integer(limit) and limit >= 0 do
    {acc, _count, more?} =
      Enum.reduce_while(enum, {[], 0, false}, fn element, {acc, count, _more?} ->
        if count < limit do
          {:cont, {[element | acc], count + 1, false}}
        else
          {:halt, {acc, count, true}}
        end
      end)

    {Enum.reverse(acc), more?}
  end

  @doc "Clamp an integer into a range."
  @spec clamp(integer(), integer(), integer()) :: integer()
  def clamp(value, min, max), do: value |> max(min) |> min(max)

  @doc """
  Per-key limiter backed by ETS, used for authentication rate limiting and per-user query
  concurrency. The table is owned by a supervised process; this module never creates it.
  """
  @spec hit(atom(), term(), pos_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, :rate_limited}
  def hit(table, key, limit, window_ms) do
    now = System.monotonic_time(:millisecond)
    window_start = div(now, window_ms) * window_ms

    count = :ets.update_counter(table, {key, window_start}, {2, 1}, {{key, window_start}, 0})

    :ets.select_delete(table, [
      {{{key, :"$1"}, :_}, [{:<, :"$1", window_start - window_ms}], [true]}
    ])

    if count <= limit, do: {:ok, count}, else: {:error, :rate_limited}
  end

  @doc "Run `fun` with a semaphore-style counter in ETS, releasing on completion."
  @spec with_slot(atom(), non_neg_integer(), (-> result)) :: {:ok, result} | {:error, :busy}
        when result: term()
  def with_slot(table, limit, fun) do
    current = :ets.update_counter(table, :slots, {2, 1}, {:slots, 0})

    try do
      if current > limit, do: {:error, :busy}, else: {:ok, fun.()}
    after
      :ets.update_counter(table, :slots, {2, -1}, {:slots, 0})
    end
  end
end
