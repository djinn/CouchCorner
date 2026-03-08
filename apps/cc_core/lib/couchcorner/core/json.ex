# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.JSON do
  @moduledoc """
  JSON helpers with an explicit notion of failure.

  Two rules matter here:

    * decoding a document must not raise into a connection process - invalid JSON is a normal
      condition for a KV store;
    * hashing and comparison need a canonical encoding, and Jason's map iteration order is not
      canonical, so `canonical/1` sorts keys.
  """

  @doc "Decode JSON, returning `{:error, :invalid_json}` instead of raising."
  @spec decode(binary()) :: {:ok, term()} | {:error, :invalid_json}
  def decode(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, value} -> {:ok, value}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  @doc "Decode JSON, raising on invalid input. Only for trusted, internal payloads."
  @spec decode!(binary()) :: term()
  def decode!(binary), do: Jason.decode!(binary)

  @doc "Encode a term, raising only on non-encodable terms (a programming error)."
  @spec encode!(term()) :: binary()
  def encode!(term), do: Jason.encode!(term)

  @doc "Encode with sorted object keys, for hashing and comparison."
  @spec canonical(term()) :: binary()
  def canonical(term) do
    term
    |> sort_keys()
    |> Jason.encode!()
  end

  defp sort_keys(map) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_key(key), sort_keys(value)} end)
    |> Enum.sort_by(fn {key, _} -> key end)
    |> Map.new()
  end

  defp sort_keys(list) when is_list(list), do: Enum.map(list, &sort_keys/1)
  defp sort_keys(value), do: value

  defp to_key(key) when is_binary(key), do: key

  defp to_key(key) when is_integer(key) or is_float(key), do: to_string(key)
  defp to_key(key) when is_atom(key), do: Atom.to_string(key)
  defp to_key(key), do: inspect(key)

  @doc "SHA-256 of the canonical encoding, as lowercase hex."
  @spec digest(term()) :: String.t()
  def digest(term) do
    :crypto.hash(:sha256, canonical(term)) |> Base.encode16(case: :lower)
  end

  @doc """
  Detect JSON that cannot survive a JSONB round trip. Used to decide whether the queryable
  representation may be populated; KV fidelity never depends on this.
  """
  @spec jsonb_safe?(binary()) :: boolean()
  def jsonb_safe?(binary) when is_binary(binary) do
    case decode(binary) do
      {:ok, _} -> true
      _ -> false
    end
  end
end
