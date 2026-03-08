# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Lexer do
  @moduledoc """
  SQL++ tokeniser.

  The lexer is deliberately total: every input either produces a token list ending in `:eof` or
  a positioned error. It does not guess. Identifiers are case-insensitive unless quoted with
  backticks, so `SELECT Name FROM `Bucket`.s.c` and `select NAME from \`Bucket\`.s.c` are the
  same statement; the quoted spelling is preserved because collection names are case-sensitive
  in the catalog.

  Numbers keep their textual form. SQL++ distinguishes integers from doubles and the compiler
  decides how a literal is typed; re-formatting here would lose `1.50` versus `1.5` before any
  semantic rule had a chance to look at it.

  Parameters are lexed as parameters, never as identifiers: `$1` is positional and `$name` is
  named. That distinction is exactly the one SDKs rely on when they send `args`.
  """

  alias CouchCorner.Core.Error

  defmodule Token do
    @moduledoc false
    @enforce_keys [:type, :value, :line, :column]
    defstruct [:type, :value, :line, :column]

    @type t :: %__MODULE__{
            type: :keyword | :ident | :string | :number | :param | :op | :eof,
            value: term(),
            line: pos_integer(),
            column: pos_integer()
          }
  end

  @keywords ~w(
    ALL AND ANY ARRAY AS ASC BETWEEN BY CASE COVER CREATE DELETE DESC DISTINCT DROP ELSE END
    WITH
    EVERY EXECUTE EXPLAIN FALSE FROM GROUP HAVING IF IN INDEX INNER INSERT INTO IS JOIN KEYS
    KEY LEFT LET LETTING LIKE LIMIT MATCHED MERGE MISSING NATURAL NEST NOT NULL OBJECT OFFSET ON OR
    ORDER OUTER OVER PARTITION PREPARE PRIMARY RAW RETURNING RIGHT SATISFIES SELECT SET THEN
    TRUE UNNEST UNSET UPDATE UPSERT USE USING VALUE VALUED VALUES WHEN WHERE WINDOW WITHIN
  )
            |> MapSet.new()

  @doc "Keywords reserved by the lexer."
  @spec keywords() :: MapSet.t()
  def keywords, do: @keywords

  @doc """
  Tokenise a statement.

  Returns tokens including a final `:eof` token, or `{:error, Error.t()}` with a message that
  names the byte position. The message never includes the whole statement: query text can carry
  literals that must not appear in logs.
  """
  @spec tokenize(String.t()) :: {:ok, [Token.t()]} | {:error, Error.t()}
  def tokenize(statement) when is_binary(statement) do
    case scan(statement, 1, 1, []) do
      {:ok, tokens} ->
        {:ok, Enum.reverse([%Token{type: :eof, value: nil, line: 0, column: 0} | tokens])}

      {:error, _} = error ->
        error
    end
  end

  defp scan(<<>>, _line, _col, acc), do: {:ok, acc}

  defp scan(<<c, rest::binary>>, line, col, acc) when c in [?\s, ?\t, ?\r] do
    scan(rest, line, col + 1, acc)
  end

  defp scan(<<"\n", rest::binary>>, line, _col, acc), do: scan(rest, line + 1, 1, acc)

  defp scan(<<"--", rest::binary>>, line, _col, acc) do
    {rest, column} = skip_line(rest)
    scan(rest, line, column, acc)
  end

  defp scan(<<"/*", rest::binary>>, line, col, acc) do
    case skip_block_comment(rest, line, col + 2) do
      {:ok, rest, line, col} -> scan(rest, line, col, acc)
      :error -> {:error, error(line, col, "unterminated comment")}
    end
  end

  defp scan(<<"`", rest::binary>>, line, col, acc) do
    case quoted_ident(rest, line, col + 1, []) do
      {:ok, name, rest, line, col} ->
        scan(rest, line, col, [
          %Token{type: :ident, value: {:quoted, name}, line: line, column: col} | acc
        ])

      {:error, message, line, col} ->
        {:error, error(line, col, message)}
    end
  end

  defp scan(<<q, rest::binary>>, line, col, acc) when q in [?', ?"] do
    case string_literal(rest, q, line, col + 1, []) do
      {:ok, value, rest, line, col} ->
        scan(rest, line, col, [%Token{type: :string, value: value, line: line, column: col} | acc])

      {:error, message, line, col} ->
        {:error, error(line, col, message)}
    end
  end

  defp scan(<<"$", rest::binary>>, line, col, acc) do
    case parameter(rest) do
      {:ok, param, rest} ->
        scan(rest, line, col + 1, [
          %Token{type: :param, value: param, line: line, column: col} | acc
        ])

      :error ->
        {:error, error(line, col, "malformed parameter name")}
    end
  end

  defp scan(<<c, _::binary>> = input, line, col, acc) when c in ?0..?9 do
    case number(input) do
      {:ok, text, rest} ->
        scan(rest, line, col + byte_size(text), [
          %Token{type: :number, value: text, line: line, column: col} | acc
        ])

      :error ->
        {:error, error(line, col, "malformed number")}
    end
  end

  defp scan(<<c, rest::binary>>, line, col, acc)
       when c in ?a..?z or c in ?A..?Z or c == ?_ do
    {name, rest} =
      take_while(rest, fn ch -> ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch == ?_ end)

    word = <<c>> <> name
    upper = String.upcase(word)

    token =
      if MapSet.member?(@keywords, upper) do
        %Token{type: :keyword, value: upper, line: line, column: col}
      else
        %Token{type: :ident, value: {:plain, word}, line: line, column: col}
      end

    scan(rest, line, col + byte_size(word), [token | acc])
  end

  defp scan(input, line, col, acc) do
    case operator(input) do
      {:ok, op, rest} ->
        scan(rest, line, col + byte_size(op), [
          %Token{type: :op, value: op, line: line, column: col} | acc
        ])

      :error ->
        <<char::utf8, _::binary>> = input

        {:error, error(line, col, "unexpected character #{inspect(<<char::utf8>>)}")}
    end
  end

  # -- scanning helpers -------------------------------------------------------------------

  defp skip_line(<<>>), do: {<<>>, 1}
  defp skip_line(<<"\n", rest::binary>>), do: {rest, 1}
  defp skip_line(<<_, rest::binary>>), do: skip_line(rest)

  defp skip_block_comment(<<>>, _line, _col), do: :error
  defp skip_block_comment(<<"*/", rest::binary>>, line, col), do: {:ok, rest, line, col + 2}

  defp skip_block_comment(<<"\n", rest::binary>>, line, _col),
    do: skip_block_comment(rest, line + 1, 1)

  defp skip_block_comment(<<_, rest::binary>>, line, col),
    do: skip_block_comment(rest, line, col + 1)

  defp quoted_ident(<<>>, _line, _col, _acc), do: {:error, "unterminated quoted identifier", 0, 0}

  # ``` `` ``` inside a quoted identifier is an escaped backtick.
  defp quoted_ident(<<"``", rest::binary>>, line, col, acc),
    do: quoted_ident(rest, line, col + 2, ["`" | acc])

  defp quoted_ident(<<"`", rest::binary>>, line, col, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest, line, col + 1}

  defp quoted_ident(<<"\n", rest::binary>>, line, _col, acc),
    do: quoted_ident(rest, line + 1, 1, ["\n" | acc])

  defp quoted_ident(<<c::utf8, rest::binary>>, line, col, acc),
    do: quoted_ident(rest, line, col + 1, [<<c::utf8>> | acc])

  defp string_literal(<<>>, _quote, _line, _col, _acc),
    do: {:error, "unterminated string literal", 0, 0}

  # A doubled quote is an escaped quote in both SQL single and double quoted strings.
  defp string_literal(<<q, q, rest::binary>>, q, line, col, acc),
    do: string_literal(rest, q, line, col + 2, [<<q>> | acc])

  defp string_literal(<<q, rest::binary>>, q, line, col, acc),
    do: {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), rest, line, col + 1}

  defp string_literal(<<"\n", rest::binary>>, q, line, _col, acc),
    do: string_literal(rest, q, line + 1, 1, ["\n" | acc])

  defp string_literal(<<c::utf8, rest::binary>>, q, line, col, acc),
    do: string_literal(rest, q, line, col + 1, [<<c::utf8>> | acc])

  defp parameter(digits) when digits != <<>> do
    case take_while(digits, fn ch -> ch in ?0..?9 end) do
      {"", _} ->
        case take_while(digits, fn ch ->
               ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch == ?_
             end) do
          {"", _} -> :error
          {name, rest} -> {:ok, {:named, name}, rest}
        end

      {digits, rest} ->
        case Integer.parse(digits) do
          {number, ""} -> {:ok, {:positional, number}, rest}
          _ -> :error
        end
    end
  end

  defp number(<<"0x", hex::binary>>) do
    {digits, rest} = take_while(hex, &hex_digit?/1)

    if digits == "" do
      :error
    else
      {:ok, "0x" <> digits, rest}
    end
  end

  defp number(binary) do
    {integer, rest} = take_while(binary, &digit?/1)

    {text, rest} =
      case rest do
        <<".", tail::binary>> ->
          {fraction, rest} = take_while(tail, &digit?/1)
          {integer <> "." <> fraction, rest}

        _ ->
          {integer, rest}
      end

    {text, rest} = exponent(text, rest)
    {:ok, text, rest}
  end

  defp exponent(text, <<e, rest::binary>>) when e in [?e, ?E] do
    {sign, rest} =
      case rest do
        <<s, tail::binary>> when s in [?+, ?-] -> {<<s>>, tail}
        _ -> {"", rest}
      end

    {digits, rest} = take_while(rest, &digit?/1)

    if digits == "" do
      {text, <<e>> <> rest}
    else
      {text <> <<e>> <> sign <> digits, rest}
    end
  end

  defp exponent(text, rest), do: {text, rest}

  defp digit?(ch), do: ch in ?0..?9

  defp hex_digit?(ch),
    do: ch in ?0..?9 or ch in ?a..?f or ch in ?A..?F

  defp take_while(binary, fun), do: take_while(binary, fun, [])

  defp take_while(<<c, rest::binary>>, fun, acc) do
    if fun.(c),
      do: take_while(rest, fun, [c | acc]),
      else: {acc |> Enum.reverse() |> List.to_string(), <<c>> <> rest}
  end

  defp take_while(<<>>, _fun, acc), do: {acc |> Enum.reverse() |> List.to_string(), <<>>}

  # Longest match first: `<=` must not become `<` followed by `=`.
  @operators [
    "||",
    "::",
    "<=",
    ">=",
    "!=",
    "<>",
    "==",
    "=>",
    "->",
    "+",
    "-",
    "*",
    "/",
    "%",
    "=",
    "<",
    ">",
    "(",
    ")",
    "[",
    "]",
    "{",
    "}",
    ",",
    ".",
    ":",
    ";",
    "?"
  ]

  defp operator(input) do
    case Enum.find(@operators, &String.starts_with?(input, &1)) do
      nil -> :error
      op -> {:ok, op, binary_part(input, byte_size(op), byte_size(input) - byte_size(op))}
    end
  end

  defp error(line, col, message) do
    Error.new(:syntax_error,
      message: "Syntax error at line #{line}, column #{col}: #{message}",
      details: %{line: line, column: col}
    )
  end
end
