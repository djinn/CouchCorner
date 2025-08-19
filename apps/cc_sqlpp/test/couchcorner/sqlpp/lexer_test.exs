defmodule CouchCorner.SQLPP.LexerTest do
  use ExUnit.Case, async: true

  alias CouchCorner.SQLPP.Lexer

  defp tokens(statement) do
    {:ok, tokens} = Lexer.tokenize(statement)
    Enum.reject(tokens, &(&1.type == :eof))
  end

  defp of_type(statement, type) do
    statement |> tokens() |> Enum.filter(&(&1.type == type)) |> Enum.map(& &1.value)
  end

  test "keywords are recognised case-insensitively and folded" do
    assert of_type("select Distinct RAW from", :keyword) == ["SELECT", "DISTINCT", "RAW", "FROM"]
  end

  test "unquoted identifiers keep their spelling" do
    assert of_type("SELECT Name, name FROM b", :ident) ==
             [{:plain, "Name"}, {:plain, "name"}, {:plain, "b"}]
  end

  test "quoted identifiers are exact and support an escaped backtick" do
    assert of_type("SELECT `Name`, `a``b` FROM `Bucket`", :ident) ==
             [{:quoted, "Name"}, {:quoted, "a`b"}, {:quoted, "Bucket"}]
  end

  test "string literals support both quote styles and doubled escapes" do
    assert of_type(~s|SELECT 'it''s', "a""b"|, :string) == ["it's", "a\"b"]
  end

  test "numbers keep their textual form, including exponent and hex" do
    assert of_type("SELECT 1, 1.50, 2e3, 1.5E-2, 0x1F", :number) ==
             ["1", "1.50", "2e3", "1.5E-2", "0x1F"]
  end

  test "parameters are positional or named" do
    assert of_type("SELECT $1, $city, $2", :param) ==
             [{:positional, 1}, {:named, "city"}, {:positional, 2}]
  end

  test "line comments and block comments are skipped" do
    assert tokens("SELECT a -- trailing\n/* block\ncomment */ FROM b") |> Enum.map(& &1.type) ==
             [:keyword, :ident, :keyword, :ident]
  end

  test "operators use the longest match" do
    assert of_type("a <= b <> c || d -> e", :op) ==
             ["<=", "<>", "||", "->"]
  end

  test "an unterminated string is an error with a position" do
    assert {:error, error} = Lexer.tokenize("SELECT\n  'unterminated")
    assert error.kind == :syntax_error
    assert error.message =~ "unterminated string literal"
  end

  test "an unexpected character is an error, not a token" do
    assert {:error, error} = Lexer.tokenize("SELECT #")
    assert error.message =~ "unexpected character"
  end

  test "every token carries a line and column" do
    assert tokens("SELECT a\nFROM b") |> Enum.map(&{&1.line, &1.column}) ==
             [{1, 1}, {1, 8}, {2, 1}, {2, 6}]
  end
end
