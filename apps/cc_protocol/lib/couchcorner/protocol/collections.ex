# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Collections do
  @moduledoc """
  Collection-id key encoding.

  When the `collections` HELLO feature is negotiated, the SDK prefixes the key of every
  collection-aware command with the collection id as an unsigned LEB128 integer (gocbcore
  `AppendULEB128_32`). Collection id 0 is the bucket's `_default` collection and is still
  encoded as a single zero byte.

  Getting this wrong is subtle: a key `"user::1"` without the feature and `<<0, "user::1">>`
  with it address the same document, but a decoder that does not know the feature would store
  the prefix as part of the key. The session therefore keeps the negotiated state and calls
  `split/1` only for collection-aware opcodes.
  """

  import Bitwise

  @max_cid 0xFFFF_FFFF

  @doc "Decode a ULEB128 collection id from the front of a key."
  @spec split(binary()) :: {:ok, non_neg_integer(), binary()} | :error
  def split(key) when is_binary(key), do: decode(key, 0, 0)

  defp decode(<<>>, _value, _shift), do: :error

  defp decode(<<byte, rest::binary>>, value, shift) when shift <= 28 do
    value = value ||| band(byte, 0x7F) <<< shift

    if band(byte, 0x80) == 0 do
      if value <= @max_cid, do: {:ok, value, rest}, else: :error
    else
      decode(rest, value, shift + 7)
    end
  end

  defp decode(_key, _value, _shift), do: :error

  @doc "Encode a collection id as the key prefix (used by tests and tooling)."
  @spec prefix(non_neg_integer()) :: binary()
  def prefix(cid) when is_integer(cid) and cid >= 0 and cid <= @max_cid do
    encode(cid, <<>>)
  end

  defp encode(value, acc) do
    byte = band(value, 0x7F)
    rest = bsr(value, 7)

    if rest == 0 do
      acc <> <<byte>>
    else
      encode(rest, acc <> <<byte ||| 0x80>>)
    end
  end
end
