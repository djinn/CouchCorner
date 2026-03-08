# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.VBucket do
  @moduledoc """
  Key to vBucket mapping.

  Couchbase routes every key to a logical vBucket using CRC-32 of the key, masked by the number
  of vBuckets. The default topology has 1,024 vBuckets. The mapping is part of what clients see
  in the cluster configuration, so it must be stable across releases and gateway restarts.

  Logical vBuckets are a protocol concern only. They do not determine PostgreSQL partitions
  (`docs/decisions/0001-native-postgres-no-extensions.md`, specification §9.1).
  """

  @default_count 1024

  @doc "Default vBucket count advertised to clients."
  @spec default_count() :: pos_integer()
  def default_count, do: @default_count

  @doc "CRC-32 of the key bytes, as used by the reference implementation."
  @spec hash(binary()) :: non_neg_integer()
  def hash(key) when is_binary(key), do: :erlang.crc32(key)

  @doc """
  Map a key to a vBucket. `count` must be a power of two; anything else is rejected rather than
  silently producing a skewed map.
  """
  @spec vbucket(binary(), pos_integer()) :: pos_integer()
  def vbucket(key, count \\ @default_count) when is_binary(key) and is_integer(count) do
    unless power_of_two?(count) do
      raise ArgumentError, "vBucket count must be a power of two, got #{count}"
    end

    rem(hash(key), count)
  end

  @doc "True when `count` is a power of two."
  @spec power_of_two?(integer()) :: boolean()
  def power_of_two?(count) when is_integer(count) and count > 0 do
    Bitwise.band(count, count - 1) == 0
  end

  def power_of_two?(_), do: false
end
