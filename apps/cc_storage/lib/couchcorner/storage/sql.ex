# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.SQL do
  @moduledoc """
  Split a SQL script into statements.

  The PostgreSQL wire protocol's extended query mode accepts one statement per message, and the
  driver uses that mode for every parameterised query. Migration files contain many statements,
  dollar-quoted function bodies and comments, so they cannot be split on `;` naively.

  This splitter understands single quotes (including doubled quotes), double quotes, line and
  block comments, and dollar quoting with arbitrary tags.
  """

  @doc "Split a script into trimmed, non-empty statements."
  @spec split(binary()) :: [binary()]
  def split(sql) when is_binary(sql) do
    {statements, current, _state} = scan(sql, [], [], :code)
    statements = flush(statements, current)
    Enum.reverse(statements)
  end

  defp scan(<<>>, statements, current, _state), do: {statements, current, :code}

  defp scan(<<"--", rest::binary>>, statements, current, :code),
    do: scan(rest, statements, current, :line_comment)

  defp scan(<<"/*", rest::binary>>, statements, current, :code),
    do: scan(rest, statements, current, :block_comment)

  defp scan(<<?', rest::binary>>, statements, current, :code),
    do: scan(rest, statements, [current, "'"], :single_quote)

  defp scan(<<?", rest::binary>>, statements, current, :code),
    do: scan(rest, statements, [current, "\""], :double_quote)

  defp scan(<<?$, rest::binary>>, statements, current, :code) do
    case dollar_tag(rest) do
      {:ok, tag, tail} -> scan(tail, statements, [current, tag], {:dollar_quote, tag})
      :error -> scan(rest, statements, [current, "$"], :code)
    end
  end

  defp scan(<<?;, rest::binary>>, statements, current, :code) do
    scan(rest, flush(statements, current), [], :code)
  end

  defp scan(<<char::utf8, rest::binary>>, statements, current, :code),
    do: scan(rest, statements, [current, <<char::utf8>>], :code)

  # Line comment: ends at newline, and the comment is kept (harmless to PostgreSQL).
  defp scan(<<?\n, rest::binary>>, statements, current, :line_comment),
    do: scan(rest, statements, [current, "\n"], :code)

  defp scan(<<_char::utf8, rest::binary>>, statements, current, :line_comment),
    do: scan(rest, statements, current, :line_comment)

  defp scan(<<"*/", rest::binary>>, statements, current, :block_comment),
    do: scan(rest, statements, current, :code)

  defp scan(<<_char::utf8, rest::binary>>, statements, current, :block_comment),
    do: scan(rest, statements, current, :block_comment)

  defp scan(<<"''", rest::binary>>, statements, current, :single_quote),
    do: scan(rest, statements, [current, "''"], :single_quote)

  defp scan(<<?', rest::binary>>, statements, current, :single_quote),
    do: scan(rest, statements, [current, "'"], :code)

  defp scan(<<char::utf8, rest::binary>>, statements, current, :single_quote),
    do: scan(rest, statements, [current, <<char::utf8>>], :single_quote)

  defp scan(<<"\"\"", rest::binary>>, statements, current, :double_quote),
    do: scan(rest, statements, [current, "\"\""], :double_quote)

  defp scan(<<?", rest::binary>>, statements, current, :double_quote),
    do: scan(rest, statements, [current, "\""], :code)

  defp scan(<<char::utf8, rest::binary>>, statements, current, :double_quote),
    do: scan(rest, statements, [current, <<char::utf8>>], :double_quote)

  defp scan(rest, statements, current, {:dollar_quote, tag}) do
    case :binary.match(rest, tag) do
      {index, length} ->
        <<body::binary-size(index), _tag::binary-size(length), tail::binary>> = rest
        scan(tail, statements, [current, body, tag], :code)

      :nomatch ->
        scan(<<>>, statements, [current, rest], :code)
    end
  end

  # `$tag$` where tag is empty or an identifier.
  defp dollar_tag(binary), do: dollar_tag(binary, "")

  defp dollar_tag(<<?$, rest::binary>>, tag), do: {:ok, "$" <> tag <> "$", rest}

  defp dollar_tag(<<char, rest::binary>>, tag)
       when char in ?a..?z or char in ?A..?Z or char in ?0..?9 or char == ?_ do
    if byte_size(tag) < 64, do: dollar_tag(rest, tag <> <<char>>), else: :error
  end

  defp dollar_tag(_binary, _tag), do: :error

  defp flush(statements, current) do
    statement = current |> IO.iodata_to_binary() |> String.trim()

    if meaningful?(statement), do: [statement | statements], else: statements
  end

  # A statement consisting only of whitespace and comments is not sent.
  defp meaningful?(statement) do
    statement
    |> String.replace(~r/--[^\n]*/, "")
    |> String.replace(~r{/\*.*?\*/}s, "")
    |> String.trim()
    |> Kernel.!=("")
  end
end
