# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.CAS do
  @moduledoc """
  CAS arithmetic.

  Couchbase CAS is an opaque unsigned 64-bit token. In CouchCorner it is `epoch << 48 | value`,
  allocated durably (see `docs/decisions/0005-cas-allocation.md`). Clients compare tokens for
  equality, never for ordering, but the server must still guarantee that a token is never
  reissued. Both rules are encoded here so that no caller does their own bit twiddling.
  """

  import Bitwise

  @max_cas 18_446_744_073_709_551_615
  @epoch_bits 48
  @epoch_max 65_535

  @doc "Largest representable CAS."
  @spec max() :: pos_integer()
  def max, do: @max_cas

  @doc "Build a CAS from an epoch and a value."
  @spec compose(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def compose(epoch, value)
      when epoch >= 0 and epoch <= @epoch_max and value >= 0 and
             value <= (1 <<< @epoch_bits) - 1 do
    Bitwise.bsl(epoch, @epoch_bits) + value
  end

  @doc "Split a CAS into `{epoch, value}`."
  @spec decompose(non_neg_integer()) :: {non_neg_integer(), non_neg_integer()}
  def decompose(cas) when is_integer(cas) and cas >= 0 do
    {Bitwise.bsr(cas, @epoch_bits), Bitwise.band(cas, (1 <<< @epoch_bits) - 1)}
  end

  @doc """
  Parse a CAS supplied by a client (protocol header is already an unsigned 64-bit integer, but
  JSON and CLI inputs arrive as text). Returns `:error` for out-of-range or non-numeric input.
  """
  @spec parse(term()) :: {:ok, non_neg_integer()} | :error
  def parse(cas) when is_integer(cas) and cas >= 0 and cas <= @max_cas, do: {:ok, cas}

  def parse(cas) when is_binary(cas) do
    case Integer.parse(cas) do
      {int, ""} when int >= 0 and int <= @max_cas -> {:ok, int}
      _ -> :error
    end
  end

  def parse(_), do: :error

  @doc "Render a CAS for JSON responses. Always unsigned."
  @spec to_string(non_neg_integer()) :: String.t()
  def to_string(cas) when is_integer(cas) and cas >= 0, do: Integer.to_string(cas)

  @doc "True when the CAS is a valid token."
  @spec valid?(term()) :: boolean()
  def valid?(cas), do: is_integer(cas) and cas >= 0 and cas <= @max_cas
end
