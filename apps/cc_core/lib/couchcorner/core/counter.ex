# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Counter do
  @moduledoc """
  Counter arithmetic with Couchbase semantics.

  Counters are unsigned 64-bit values stored as eight big-endian bytes, not as JSON numbers.
  Increment wraps at the top of the unsigned range in the reference implementation; decrement
  wraps below zero. Both are observable and therefore tested.
  """

  import Bitwise

  @max 18_446_744_073_709_551_615

  @doc "Largest counter value."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "Encode a counter value as eight big-endian bytes."
  @spec encode(non_neg_integer()) :: <<_::64>>
  def encode(value) when is_integer(value) and value >= 0 and value <= @max,
    do: <<value::unsigned-big-64>>

  @doc """
  Decode counter bytes. Anything other than exactly eight bytes is invalid; Couchbase does not
  treat a decimal string as a counter.
  """
  @spec decode(binary()) :: {:ok, non_neg_integer()} | {:error, :invalid_counter}
  def decode(<<value::unsigned-big-64>>), do: {:ok, value}
  def decode(_), do: {:error, :invalid_counter}

  @doc """
  Apply a delta with wrapping semantics. `delta` is a 64-bit unsigned increment amount;
  decrements pass the two's-complement negation, matching the protocol's use of an unsigned
  delta field.
  """
  @spec apply_delta(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def apply_delta(value, delta) when is_integer(value) and is_integer(delta) do
    band(value + delta, @max)
  end

  @doc "Negate a decrement amount into an unsigned delta."
  @spec negate(non_neg_integer()) :: non_neg_integer()
  def negate(amount) when is_integer(amount) and amount >= 0, do: band(-amount, @max)

  @doc """
  Validate the protocol's 20-byte counter extras: delta (u32), initial (u32), expiration (u32).
  Expiration follows the usual relative/absolute rule and is applied only when the counter is
  created.
  """
  @spec parse_extras(<<_::160>>) :: {:ok, map()} | {:error, :invalid_extras}
  def parse_extras(<<delta::unsigned-big-32, initial::unsigned-big-32, expiry::unsigned-big-32>>) do
    {:ok, %{delta: delta, initial: initial, expiry: expiry}}
  end

  def parse_extras(_), do: {:error, :invalid_extras}
end
