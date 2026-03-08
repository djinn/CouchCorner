# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.FramingExtras do
  @moduledoc """
  Flexible framing extras.

  Each entry is `(type:4, length:4)` followed by its body. When the length nibble is 15, a second
  byte carries `length - 15`; when the type nibble is 15, a byte carries `type - 15` (in that
  order: type extension first, then length extension).

  Known request types:

  | id | meaning | body |
  | --- | --- | --- |
  | 0 | barrier | empty |
  | 1 | synchronous durability | level (u8), optional timeout ms (u16) |
  | 2 | DCP stream id | u16 |
  | 3 | open tracing context | opaque |
  | 4 | user impersonation | username |
  | 5 | preserve expiry | empty |

  Unknown types are preserved and ignored: a client that sends a frame we do not understand still
  gets a correct answer to the operation it wrapped.
  """

  @barrier 0
  @durability 1
  @stream_id 2
  @open_tracing 3
  @impersonation 4
  @preserve_expiry 5

  @durability_levels %{
    1 => :majority,
    2 => :majority_and_persist_active,
    3 => :persist_to_majority
  }

  @doc "Decode the framing-extras block."
  @spec decode(binary()) ::
          {:ok, [{non_neg_integer(), binary()}]} | {:error, :malformed_framing_extras}
  def decode(binary) when is_binary(binary), do: do_decode(binary, [])

  defp do_decode("", acc), do: {:ok, Enum.reverse(acc)}

  defp do_decode(<<header, rest::binary>>, acc) do
    type_nibble = Bitwise.bsr(header, 4)
    length_nibble = Bitwise.band(header, 0x0F)

    with {:ok, type, rest} <- extended(type_nibble, rest, :type),
         {:ok, length, rest} <- extended(length_nibble, rest, :length),
         true <- byte_size(rest) >= length do
      <<data::binary-size(length), tail::binary>> = rest
      do_decode(tail, [{type, data} | acc])
    else
      _ -> {:error, :malformed_framing_extras}
    end
  end

  defp do_decode(_binary, _acc), do: {:error, :malformed_framing_extras}

  defp extended(15, <<extra, rest::binary>>, :type), do: {:ok, 15 + extra, rest}
  defp extended(15, <<extra, rest::binary>>, :length), do: {:ok, 15 + extra, rest}
  defp extended(nibble, rest, _kind), do: {:ok, nibble, rest}

  @doc "Encode framing extras."
  @spec encode([{non_neg_integer(), binary()}]) :: iodata()
  def encode(entries) when is_list(entries) do
    Enum.map(entries, fn {type, data} ->
      length = byte_size(data)
      type_ext = if type >= 15, do: [type - 15], else: []
      length_ext = if length >= 15, do: [length - 15], else: []

      [
        Bitwise.bsl(if(type >= 15, do: 15, else: type), 4) + if(length >= 15, do: 15, else: length),
        type_ext,
        length_ext,
        data
      ]
    end)
  end

  @doc "The barrier entry (empty body)."
  @spec barrier() :: {0, <<>>}
  def barrier, do: {@barrier, <<>>}

  @doc """
  A synchronous durability requirement entry. `level` is the protocol level 1..3; a nil timeout
  omits the timeout field, which is the reference behaviour for SDK defaults.
  """
  @spec durability(non_neg_integer(), non_neg_integer() | nil) ::
          {non_neg_integer(), binary()}
  def durability(level, timeout_ms \\ nil) when level in 1..3 do
    case timeout_ms do
      nil -> {@durability, <<level>>}
      ms when ms >= 0 and ms <= 65_535 -> {@durability, <<level, ms::unsigned-big-16>>}
    end
  end

  @doc "The user-impersonation entry."
  @spec impersonation(String.t()) :: {non_neg_integer(), binary()}
  def impersonation(user) when is_binary(user), do: {@impersonation, user}

  @doc "The preserve-expiry entry."
  @spec preserve_expiry() :: {non_neg_integer(), <<>>}
  def preserve_expiry, do: {@preserve_expiry, <<>>}

  @doc """
  Extract a durability requirement from decoded extras.

  Returns `{:ok, level, timeout_ms}` or `:none`. An unknown level is returned as
  `{:error, :invalid_durability_level}` so the caller can answer `DURABILITY_INVALID_LEVEL`
  instead of guessing.
  """
  @spec durability_requirement([{non_neg_integer(), binary()}]) ::
          {:ok, atom(), non_neg_integer() | nil} | :none | {:error, :invalid_durability_level}
  def durability_requirement(entries) do
    case Enum.find(entries, fn {type, _} -> type == @durability end) do
      nil ->
        :none

      {_, <<level>>} ->
        case Map.fetch(@durability_levels, level) do
          {:ok, name} -> {:ok, name, nil}
          :error -> {:error, :invalid_durability_level}
        end

      {_, <<level, timeout::unsigned-big-16>>} ->
        case Map.fetch(@durability_levels, level) do
          {:ok, name} -> {:ok, name, timeout}
          :error -> {:error, :invalid_durability_level}
        end

      {_, _} ->
        {:error, :invalid_durability_level}
    end
  end

  @doc "True when a barrier frame is present."
  @spec barrier?([{non_neg_integer(), binary()}]) :: boolean()
  def barrier?(entries), do: Enum.any?(entries, fn {type, _} -> type == @barrier end)

  @doc "The impersonated user, if any."
  @spec impersonated_user([{non_neg_integer(), binary()}]) :: String.t() | nil
  def impersonated_user(entries) do
    case Enum.find(entries, fn {type, _} -> type == @impersonation end) do
      nil -> nil
      {_, user} -> user
    end
  end

  @doc "The DCP stream id, if any."
  @spec stream_id([{non_neg_integer(), binary()}]) :: non_neg_integer() | nil
  def stream_id(entries) do
    case Enum.find(entries, fn {type, _} -> type == @stream_id end) do
      nil -> nil
      {_, <<id::unsigned-big-16>>} -> id
      {_, _} -> nil
    end
  end

  @doc "The server-duration response frame, in microseconds (nullable)."
  @spec server_duration_us([{non_neg_integer(), binary()}]) :: non_neg_integer() | nil
  def server_duration_us(entries) do
    case Enum.find(entries, fn {type, _} -> type == 0 end) do
      {_, <<encoded::unsigned-big-16>>} -> decode_srv_dura16(encoded)
      _ -> nil
    end
  end

  # 16-bit server-duration encoding from the reference protocol: 1 sign bit, 4 exponent bits,
  # 11 mantissa bits, in microseconds.
  @doc false
  def decode_srv_dura16(encoded) do
    mantissa = Bitwise.band(encoded, 0x07FF)
    exponent = Bitwise.band(Bitwise.bsr(encoded, 11), 0x0F)
    sign = Bitwise.bsr(encoded, 15)

    value = mantissa * :math.pow(2, exponent - 10)

    if sign == 1 do
      -round(value)
    else
      round(value)
    end
  end

  @doc "Types understood by the server, for diagnostics and tests."
  @spec known_types() :: [non_neg_integer()]
  def known_types,
    do: [@barrier, @durability, @stream_id, @open_tracing, @impersonation, @preserve_expiry]
end
