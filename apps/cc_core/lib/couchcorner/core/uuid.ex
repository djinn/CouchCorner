# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.UUID do
  @moduledoc """
  Time-ordered identifiers for requests, jobs and migration runs.

  Version 7 layout (48-bit Unix milliseconds, version, random). Not a cryptographic identifier;
  it is designed to sort by creation time so that request IDs and migration records scan in
  insertion order.
  """

  import Bitwise

  @doc "Generate a UUIDv7 string."
  @spec v7() :: String.t()
  def v7 do
    <<_a::48, _::4, b::12, _::2, c::62>> = :crypto.strong_rand_bytes(16)
    ms = System.system_time(:millisecond) |> Bitwise.band((1 <<< 48) - 1)

    <<ms::48, 0x7::4, b::12, 0b10::2, c::62>>
    |> format()
  end

  @doc "Format 16 bytes as a UUID string."
  @spec format(<<_::128>>) :: String.t()
  def format(<<a::32, b::16, c::16, d::16, e::48>>) do
    Enum.join(
      [
        hex(a, 8),
        hex(b, 4),
        hex(c, 4),
        hex(d, 4),
        hex(e, 12)
      ],
      "-"
    )
  end

  @doc "Generate a short opaque token (for opaque fields, nonces, ids)."
  @spec token(non_neg_integer()) :: String.t()
  def token(bytes \\ 16) when is_integer(bytes) and bytes > 0 do
    :crypto.strong_rand_bytes(bytes) |> Base.url_encode64(padding: false)
  end

  defp hex(value, width) do
    value
    |> Integer.to_string(16)
    |> String.downcase()
    |> String.pad_leading(width, "0")
  end
end
