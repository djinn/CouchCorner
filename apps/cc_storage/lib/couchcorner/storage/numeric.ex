# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Numeric do
  @moduledoc """
  Unsigned 64-bit values that exceed `bigint`.

  CAS tokens and mutation sequences are unsigned 64-bit. PostgreSQL's `NUMERIC(20,0)` holds them
  without sign ambiguity, but drivers decode NUMERIC into a decimal struct. Every statement in
  the storage layer therefore selects these columns with `::text`, and this module is the only
  place that turns them back into integers.
  """

  @max 18_446_744_073_709_551_615

  @doc "Parse a decimal string into an unsigned 64-bit integer."
  @spec parse!(binary() | integer()) :: non_neg_integer()
  def parse!(value) when is_integer(value) and value >= 0 and value <= @max, do: value

  def parse!(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int >= 0 and int <= @max -> int
      _ -> raise ArgumentError, "value out of unsigned 64-bit range: #{inspect(value)}"
    end
  end

  @doc "Render an unsigned integer for a NUMERIC parameter."
  @spec to_string(non_neg_integer()) :: String.t()
  def to_string(value) when is_integer(value) and value >= 0, do: Integer.to_string(value)
end
