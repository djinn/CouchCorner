# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.KV.Subdoc.Path do
  @moduledoc """
  Parser for subdocument paths.

  A path is a sequence of dictionary components and array positions:

      user.name
      items[0].price
      `dotted.key`.value
      [0].id

  Backticks quote a dictionary key that contains `.`, `[` or `]`. Inside a quoted key a
  backslash escapes the next character, so a literal backtick is written as ``\\`` ``.
  The empty path refers to the document itself and is legal for the commands that accept it
  (`GET`, `REPLACE`, array operations at the root).

  Parsing is deliberately strict. A malformed path is `SUBDOC_PATH_INVALID`, never a lookup of a
  surprising key: a typo in a path must not mutate a different field.
  """

  @max_bytes 1_024
  @max_depth 64
  @max_index 4_294_967_295

  @type component :: {:field, String.t()} | {:index, non_neg_integer()}
  @type t :: [component]

  @spec parse(binary()) :: {:ok, t()} | {:error, :subdoc_path_invalid | :subdoc_path_too_big}
  def parse(path) when is_binary(path) do
    cond do
      byte_size(path) > @max_bytes -> {:error, :subdoc_path_too_big}
      true -> do_parse(path, [])
    end
  end

  defp do_parse("", []), do: {:ok, []}
  defp do_parse("", acc), do: finish(acc)
  defp do_parse("." <> _, _acc), do: {:error, :subdoc_path_invalid}
  defp do_parse("[" <> rest, acc), do: parse_index(rest, acc)
  defp do_parse("]" <> _, _acc), do: {:error, :subdoc_path_invalid}

  defp do_parse(binary, acc) do
    case take_field(binary) do
      {:ok, name, ""} -> finish([{:field, name} | acc])
      {:ok, _name, "."} -> {:error, :subdoc_path_invalid}
      {:ok, name, "." <> rest} -> do_parse(rest, [{:field, name} | acc])
      {:ok, name, "[" <> rest} -> parse_index(rest, [{:field, name} | acc])
      {:ok, _name, _rest} -> {:error, :subdoc_path_invalid}
      :error -> {:error, :subdoc_path_invalid}
    end
  end

  defp finish(acc) do
    if length(acc) > @max_depth do
      {:error, :subdoc_path_too_big}
    else
      {:ok, Enum.reverse(acc)}
    end
  end

  defp take_field("`" <> rest), do: take_quoted(rest, [])
  defp take_field(binary), do: take_bare(binary, [])

  defp take_bare("", acc), do: field_result(acc, "")
  defp take_bare(<<char, _::binary>> = rest, acc) when char in [?., ?[], do: field_result(acc, rest)
  defp take_bare(<<char, _::binary>>, _acc) when char in [?], ?`], do: :error
  defp take_bare(<<char, rest::binary>>, acc), do: take_bare(rest, [char | acc])

  defp field_result([], _rest), do: :error
  defp field_result(acc, rest), do: {:ok, acc |> Enum.reverse() |> List.to_string(), rest}

  defp take_quoted("", _acc), do: :error
  defp take_quoted(<<?`, rest::binary>>, acc), do: field_result(acc, rest)
  defp take_quoted(<<?\\, char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])
  defp take_quoted(<<char, rest::binary>>, acc), do: take_quoted(rest, [char | acc])

  defp parse_index(rest, acc) do
    case Integer.parse(rest) do
      {index, "]" <> tail} when index >= 0 and index <= @max_index ->
        continue_index(tail, [{:index, index} | acc])

      {_index, "]" <> _tail} ->
        {:error, :subdoc_path_invalid}

      _ ->
        {:error, :subdoc_path_invalid}
    end
  end

  defp continue_index("", acc), do: finish(acc)
  defp continue_index(".", _acc), do: {:error, :subdoc_path_invalid}
  defp continue_index("." <> rest, acc), do: do_parse(rest, acc)
  defp continue_index("[" <> rest, acc), do: parse_index(rest, acc)
  defp continue_index(_binary, _acc), do: {:error, :subdoc_path_invalid}

  @doc "Render a parsed path back to its canonical string form (used in diagnostics)."
  @spec render(t()) :: String.t()
  def render(components) do
    components
    |> Enum.reduce("", fn
      {:field, name}, "" -> field(name)
      {:field, name}, out -> out <> "." <> field(name)
      {:index, index}, out -> out <> "[#{index}]"
    end)
  end

  defp field(name) do
    if name =~ ~r/^[A-Za-z0-9_$-]+$/, do: name, else: "`" <> escape(name) <> "`"
  end

  defp escape(name), do: String.replace(name, "`", "\\`")
end
