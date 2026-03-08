# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Parser do
  @moduledoc """
  Recursive-descent parser with precedence climbing for expressions.

  The parser accepts the documented grammar subset and rejects everything else with a positioned
  error. It does not "recover" or skip tokens: a statement is either understood completely or
  refused, because a partially understood mutation is worse than a rejected one.

  Grammar note on `BETWEEN`: its bounds are parsed at comparison precedence so that the `AND`
  inside `x BETWEEN 1 AND 3` belongs to the range, while `x BETWEEN 1 AND 3 AND y` still parses
  as two predicates. This is the one place where a precedence table alone is not enough.

  Function names are folded to upper case here, because SQL++ function names are
  case-insensitive. Identifiers are *not* folded: `name` and `Name` are different document
  fields, and folding them would silently read the wrong one.
  """

  alias CouchCorner.Core.Error
  alias CouchCorner.SQLPP.{Ast, Lexer}
  alias CouchCorner.SQLPP.Lexer.Token

  defmodule Failure do
    @moduledoc false
    defexception [:error]

    @impl true
    def message(%{error: %{message: message}}), do: message
  end

  @comparison_operators ["=", "==", "!=", "<>", "<", "<=", ">", ">="]

  @doc "Parse a statement from text."
  @spec parse(String.t()) :: {:ok, term()} | {:error, Error.t()}
  def parse(statement) when is_binary(statement) do
    with {:ok, tokens} <- Lexer.tokenize(statement) do
      parse_tokens(tokens)
    end
  end

  @doc "Parse a statement from tokens produced by `Lexer.tokenize/1`."
  @spec parse_tokens([Token.t()]) :: {:ok, term()} | {:error, Error.t()}
  def parse_tokens(tokens) do
    {statement, rest} = statement(tokens)

    case rest do
      [%Token{type: :eof}] -> {:ok, statement}
      [] -> {:ok, statement}
      [%Token{} = token | _] -> fail!(token, "unexpected #{describe(token)} after the statement")
    end
  rescue
    error in Failure -> {:error, error.error}
  end

  @doc "Fingerprint a parsed statement for the prepared-statement cache."
  @spec fingerprint(term()) :: String.t()
  def fingerprint(ast), do: Ast.fingerprint(ast)

  # -- statements -------------------------------------------------------------------------

  defp statement([%Token{type: :keyword, value: "SELECT"} | _] = tokens), do: select(tokens)

  defp statement([%Token{type: :keyword, value: "WITH"} | rest]) do
    {bindings, rest} = with_bindings(rest, [])
    {inner, rest} = statement(rest)
    {{:with, %{bindings: bindings, statement: inner}}, rest}
  end

  defp statement([%Token{type: :keyword, value: keyword} | rest])
       when keyword in ["INSERT", "UPSERT"] do
    {keyspace, rest} = into(rest)
    {rows, rest} = key_values(rest)
    {{if(keyword == "INSERT", do: :insert, else: :upsert), %{keyspace: keyspace, rows: rows}}, rest}
  end

  defp statement([%Token{type: :keyword, value: "UPDATE"} | rest]) do
    {keyspace, rest} = keyspace(rest)
    {use_keys, rest} = use_keys(rest)
    rest = expect_keyword(rest, "SET")
    {assignments, rest} = assignments(rest)
    {unset, rest} = optional_unset(rest)
    {where, rest} = optional_where(rest)
    {limit, rest} = optional_limit(rest)

    {{:update,
      %{
        keyspace: keyspace,
        use_keys: use_keys,
        assignments: assignments,
        unset: unset,
        where: where,
        limit: limit
      }}, rest}
  end

  defp statement([%Token{type: :keyword, value: "DELETE"} | rest]) do
    rest = expect_keyword(rest, "FROM")
    {keyspace, rest} = keyspace(rest)
    {use_keys, rest} = use_keys(rest)
    {where, rest} = optional_where(rest)
    {limit, rest} = optional_limit(rest)
    {{:delete, %{keyspace: keyspace, use_keys: use_keys, where: where, limit: limit}}, rest}
  end

  defp statement([%Token{type: :keyword, value: "CREATE"} | rest]) do
    {primary, rest} =
      case rest do
        [%Token{type: :keyword, value: "PRIMARY"} | rest] -> {true, rest}
        rest -> {false, rest}
      end

    rest = expect_keyword(rest, "INDEX")

    {name, rest} =
      case rest do
        [%Token{type: :ident, value: {_, name}} | rest] -> {name, rest}
        [%Token{type: :keyword, value: "ON"} | _] when primary -> {"#primary", rest}
        [%Token{} = token | _] -> fail!(token, "expected an index name")
      end

    rest = expect_keyword(rest, "ON")
    {keyspace, rest} = keyspace(rest)

    {fields, rest} =
      if primary do
        {[], rest}
      else
        rest = expect_op(rest, "(")
        {fields, rest} = index_fields(rest, [])
        {fields, expect_op(rest, ")")}
      end

    {where, rest} = optional_where(rest)

    {{:create_index,
      %{name: name, keyspace: keyspace, fields: fields, where: where, primary: primary}}, rest}
  end

  # DROP INDEX names the index as the last part of a keyspace path:
  #   DROP INDEX default.by_city
  #   DROP INDEX bucket.scope.collection.by_city
  #   DROP INDEX by_city              (the query context supplies the keyspace)
  defp statement([%Token{type: :keyword, value: "DROP"} | rest]) do
    rest = expect_keyword(rest, "INDEX")
    {path, rest} = keyspace(rest)
    {keyspace, name} = split_index_path(path)
    {{:drop_index, %{keyspace: keyspace, name: name}}, rest}
  end

  defp statement([%Token{type: :keyword, value: "PREPARE"} | rest]) do
    {name, rest} =
      case rest do
        [%Token{type: :ident, value: {_, name}} | tail] ->
          if match?([%Token{type: :keyword, value: "AS"} | _], tail),
            do: {name, tail},
            else: {nil, rest}

        _ ->
          {nil, rest}
      end

    rest = expect_keyword(rest, "AS")
    {inner, rest} = statement(rest)
    {{:prepare, %{name: name, statement: inner}}, rest}
  end

  defp statement([%Token{type: :keyword, value: "EXECUTE"} | rest]) do
    {name, rest} = expect_ident(rest, "a prepared statement name")

    {args, rest} =
      case rest do
        [%Token{type: :op, value: "("} | _] ->
          rest = expect_op(rest, "(")
          {args, rest} = expression_list(rest, ")")
          {args, expect_op(rest, ")")}

        rest ->
          {[], rest}
      end

    {{:execute, %{name: name, args: args}}, rest}
  end

  defp statement([%Token{type: :keyword, value: "EXPLAIN"} | rest]) do
    {inner, rest} = statement(rest)
    {{:explain, %{statement: inner}}, rest}
  end

  defp statement([%Token{} = token | _]), do: fail!(token, "expected a statement")
  defp statement([]), do: fail!(eof_token(), "expected a statement")

  # -- SELECT -----------------------------------------------------------------------------

  defp select([%Token{type: :keyword, value: "SELECT"} | rest]) do
    {distinct, rest} =
      case rest do
        [%Token{type: :keyword, value: "DISTINCT"} | rest] -> {true, rest}
        [%Token{type: :keyword, value: "ALL"} | rest] -> {false, rest}
        rest -> {false, rest}
      end

    {raw, rest} =
      case rest do
        [%Token{type: :keyword, value: word} | rest] when word in ["RAW", "VALUE", "ELEMENT"] ->
          {String.downcase(word) |> String.to_atom(), rest}

        rest ->
          {nil, rest}
      end

    {projections, rest} = projections(rest, [])
    {from, rest} = optional_from(rest)
    {let_bindings, rest} = optional_let(rest)
    {where, rest} = optional_where(rest)
    {group_by, rest, letting} = optional_group_by(rest)
    {having, rest} = optional_having(rest)
    {order_by, rest} = optional_order_by(rest)
    {limit, rest} = optional_limit(rest)
    {offset, rest} = optional_offset(rest)

    {{:select,
      %{
        distinct: distinct,
        raw: raw,
        projections: projections,
        from: from,
        let: let_bindings,
        letting: letting,
        where: where,
        group_by: group_by,
        having: having,
        order_by: order_by,
        limit: limit,
        offset: offset
      }}, rest}
  end

  defp projections([%Token{type: :op, value: "*"} | rest], _acc), do: {[{:star}], rest}

  defp projections(
         [
           %Token{type: :ident, value: {_, name}},
           %Token{type: :op, value: "."},
           %Token{type: :op, value: "*"} | rest
         ],
         _acc
       ),
       do: {[{:star, name}], rest}

  defp projections(tokens, acc) do
    {expression, rest} = expression(tokens, 0)
    {alias, rest} = optional_alias(rest)
    acc = [{expression, alias} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> projections(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp optional_from([%Token{type: :keyword, value: "FROM"} | rest]) do
    {from, rest} = from_item(rest)
    from_tail(from, rest)
  end

  defp optional_from(rest), do: {nil, rest}

  defp from_item([
         %Token{type: :keyword, value: "LEFT"},
         %Token{type: :keyword, value: "UNNEST"} | rest
       ]) do
    {expression, rest} = expression(rest, 0)
    {alias, rest} = required_alias(rest, "an UNNEST alias")
    {{:unnest, expression, alias, :left}, rest}
  end

  defp from_item([%Token{type: :keyword, value: "UNNEST"} | rest]) do
    {expression, rest} = expression(rest, 0)
    {alias, rest} = required_alias(rest, "an UNNEST alias")
    {{:unnest, expression, alias, :inner}, rest}
  end

  defp from_item(
         [%Token{type: :op, value: "("}, %Token{type: :keyword, value: "SELECT"} | _] = tokens
       ) do
    tokens = expect_op(tokens, "(")
    {inner, rest} = select(tokens)
    rest = expect_op(rest, ")")
    {alias, rest} = required_alias(rest, "a subquery alias")
    {{:subquery, inner, alias}, rest}
  end

  defp from_item(tokens) do
    {keyspace, rest} = keyspace(tokens)
    {alias, rest} = optional_alias(rest)
    {use_keys, rest} = use_keys(rest)
    {{:keyspace, keyspace, alias, use_keys}, rest}
  end

  defp from_tail(left, tokens) do
    case tokens do
      [%Token{type: :op, value: ","} | rest] ->
        {right, rest} = from_item(rest)
        from_tail({:join, :inner, left, right, {:literal, true}}, rest)

      [%Token{type: :keyword, value: "JOIN"} | rest] ->
        join_tail(:inner, left, rest)

      [%Token{type: :keyword, value: "INNER"}, %Token{type: :keyword, value: "JOIN"} | rest] ->
        join_tail(:inner, left, rest)

      [%Token{type: :keyword, value: "LEFT"}, %Token{type: :keyword, value: "JOIN"} | rest] ->
        join_tail(:left, left, rest)

      [%Token{type: :keyword, value: "LEFT"}, %Token{type: :keyword, value: "NEST"} | rest] ->
        join_tail(:left_nest, left, rest)

      [%Token{type: :keyword, value: "NEST"} | rest] ->
        join_tail(:nest, left, rest)

      [%Token{type: :keyword, value: "LEFT"}, %Token{type: :keyword, value: "UNNEST"} | rest] ->
        {expression, rest} = expression(rest, 0)
        {alias, rest} = required_alias(rest, "an UNNEST alias")
        from_tail({:join, :left, left, {:unnest, expression, alias, :left}, {:literal, true}}, rest)

      [%Token{type: :keyword, value: "UNNEST"} | rest] ->
        {expression, rest} = expression(rest, 0)
        {alias, rest} = required_alias(rest, "an UNNEST alias")

        from_tail(
          {:join, :inner, left, {:unnest, expression, alias, :inner}, {:literal, true}},
          rest
        )

      rest ->
        {left, rest}
    end
  end

  defp join_tail(kind, left, tokens) do
    {right, rest} = from_item(tokens)
    rest = expect_keyword(rest, "ON")
    {condition, rest} = expression(rest, 0)
    from_tail({:join, kind, left, right, condition}, rest)
  end

  defp use_keys([
         %Token{type: :keyword, value: "USE"},
         %Token{type: :keyword, value: "KEYS"} | rest
       ]) do
    {expression, rest} = expression(rest, 0)
    {expression, rest}
  end

  defp use_keys(rest), do: {nil, rest}

  defp optional_let([%Token{type: :keyword, value: "LET"} | rest]), do: bindings(rest, [])
  defp optional_let(rest), do: {[], rest}

  defp bindings(tokens, acc) do
    {name, rest} = expect_ident(tokens, "a name")
    rest = expect_op(rest, "=")
    {value, rest} = expression(rest, 0)
    acc = [{name, value} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> bindings(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp with_bindings(tokens, acc) do
    {name, rest} = expect_ident(tokens, "a common table expression name")
    rest = expect_keyword(rest, "AS")
    rest = expect_op(rest, "(")
    {inner, rest} = statement(rest)
    rest = expect_op(rest, ")")
    acc = [{name, inner} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> with_bindings(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp optional_group_by([
         %Token{type: :keyword, value: "GROUP"},
         %Token{type: :keyword, value: "BY"} | rest
       ]) do
    {expressions, rest} = expression_list(rest, nil)
    {letting, rest} = optional_letting(rest)
    {expressions, rest, letting}
  end

  defp optional_group_by(rest), do: {nil, rest, []}

  defp optional_letting([%Token{type: :keyword, value: "LETTING"} | rest]), do: bindings(rest, [])
  defp optional_letting(rest), do: {[], rest}

  defp optional_having([%Token{type: :keyword, value: "HAVING"} | rest]) do
    {expression, rest} = expression(rest, 0)
    {expression, rest}
  end

  defp optional_having(rest), do: {nil, rest}

  defp optional_order_by([
         %Token{type: :keyword, value: "ORDER"},
         %Token{type: :keyword, value: "BY"} | rest
       ]) do
    order_items(rest, [])
  end

  defp optional_order_by(rest), do: {nil, rest}

  defp order_items(tokens, acc) do
    {expression, rest} = expression(tokens, 0)

    {direction, rest} =
      case rest do
        [%Token{type: :keyword, value: "ASC"} | rest] -> {:asc, rest}
        [%Token{type: :keyword, value: "DESC"} | rest] -> {:desc, rest}
        rest -> {:asc, rest}
      end

    acc = [{expression, direction} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> order_items(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp optional_limit([%Token{type: :keyword, value: "LIMIT"} | rest]) do
    {expression, rest} = expression(rest, 0)
    {expression, rest}
  end

  defp optional_limit(rest), do: {nil, rest}

  defp optional_offset([%Token{type: :keyword, value: "OFFSET"} | rest]) do
    {expression, rest} = expression(rest, 0)
    {expression, rest}
  end

  defp optional_offset(rest), do: {nil, rest}

  defp optional_where([%Token{type: :keyword, value: "WHERE"} | rest]) do
    {expression, rest} = expression(rest, 0)
    {expression, rest}
  end

  defp optional_where(rest), do: {nil, rest}

  # -- mutations --------------------------------------------------------------------------

  defp into([%Token{type: :keyword, value: "INTO"} | rest]), do: keyspace(rest)
  defp into([%Token{} = token | _]), do: fail!(token, "expected INTO")

  # INSERT/UPSERT accept both spellings, and the `VALUES` form takes any number of rows:
  #
  #   INSERT INTO ks (KEY, VALUE) VALUES ($k, $v)
  #   INSERT INTO ks (KEY, VALUE) VALUES ("a", {"n": 1}), ("b", {"n": 2})
  #   INSERT INTO ks (KEY $k, VALUE $v)
  #
  # Every row is a (key, value) pair, so `rows` is a list even when it holds one element. Several
  # rows are one statement and one mutation count: a caller cannot observe half of them.
  defp key_values(tokens) do
    rest = expect_op(tokens, "(")
    rest = expect_keyword(rest, "KEY")

    case rest do
      [%Token{type: :op, value: ","}, %Token{type: :keyword, value: "VALUE"} | rest] ->
        rest = expect_op(rest, ")")
        rest = expect_keyword(rest, "VALUES")
        value_rows(rest, [])

      rest ->
        {key, rest} = expression(rest, 0)
        rest = expect_op(rest, ",")
        rest = expect_keyword(rest, "VALUE")
        {value, rest} = expression(rest, 0)
        rest = expect_op(rest, ")")
        {[{key, value}], rest}
    end
  end

  defp value_rows(tokens, acc) do
    rest = expect_op(tokens, "(")
    {key, rest} = expression(rest, 0)
    rest = expect_op(rest, ",")
    {value, rest} = expression(rest, 0)
    rest = expect_op(rest, ")")
    acc = [{key, value} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> value_rows(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp assignments(tokens, acc \\ []) do
    {path, rest} = field_path(tokens)
    rest = expect_op(rest, "=")
    {value, rest} = expression(rest, 0)
    acc = [{path, value} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> assignments(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp optional_unset([%Token{type: :keyword, value: "UNSET"} | rest]) do
    unset_paths(rest, [])
  end

  defp optional_unset(rest), do: {[], rest}

  defp unset_paths(tokens, acc) do
    {path, rest} = field_path(tokens)
    acc = [path | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> unset_paths(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp field_path(tokens) do
    {name, rest} = expect_ident(tokens, "a field name")
    field_segments(rest, [{:field, name}])
  end

  defp field_segments(
         [%Token{type: :op, value: "."}, %Token{type: :ident, value: {_, name}} | rest],
         acc
       ) do
    field_segments(rest, acc ++ [{:field, name}])
  end

  defp field_segments([%Token{type: :op, value: "["} | rest], acc) do
    {index, rest} = expression(rest, 0)
    field_segments(expect_op(rest, "]"), acc ++ [{:index, index}])
  end

  defp field_segments(rest, acc), do: {acc, rest}

  defp split_index_path([name]), do: {[], name}
  defp split_index_path(path), do: {Enum.drop(path, -1), List.last(path)}

  defp index_fields(tokens, acc) do
    {expression, rest} = expression(tokens, 0)

    {direction, rest} =
      case rest do
        [%Token{type: :keyword, value: "ASC"} | rest] -> {:asc, rest}
        [%Token{type: :keyword, value: "DESC"} | rest] -> {:desc, rest}
        rest -> {:asc, rest}
      end

    acc = [{expression, direction} | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> index_fields(rest, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  # -- expressions ------------------------------------------------------------------------

  @precedence %{"OR" => 1, "AND" => 2, "||" => 4, "+" => 5, "-" => 5, "*" => 6, "/" => 6, "%" => 6}

  defp expression(tokens, min_precedence) do
    {left, rest} = unary(tokens)
    climb(left, rest, min_precedence)
  end

  defp climb(left, [%Token{type: :keyword, value: keyword} | rest] = tokens, min_precedence)
       when keyword in ["OR", "AND"] do
    precedence = Map.fetch!(@precedence, keyword)

    if precedence <= min_precedence do
      {left, tokens}
    else
      {right, rest} = expression(rest, precedence)
      climb({:binary, if(keyword == "AND", do: :and, else: :or), left, right}, rest, min_precedence)
    end
  end

  defp climb(left, [%Token{type: :op, value: operator} | rest] = tokens, min_precedence)
       when operator in ["||", "+", "-", "*", "/", "%"] do
    precedence = Map.fetch!(@precedence, operator)

    if precedence <= min_precedence do
      {left, tokens}
    else
      {right, rest} = expression(rest, precedence)
      climb({:binary, operator_atom(operator), left, right}, rest, min_precedence)
    end
  end

  defp climb(left, tokens, min_precedence) do
    if min_precedence < 3 do
      case comparison(left, tokens) do
        {:ok, node, rest} -> climb(node, rest, min_precedence)
        :none -> {left, tokens}
      end
    else
      {left, tokens}
    end
  end

  defp comparison(left, tokens) do
    case tokens do
      [%Token{type: :op, value: operator} | rest] when operator in @comparison_operators ->
        {right, rest} = expression(rest, 3)

        case rest do
          [%Token{type: :op, value: next} | _] when next in @comparison_operators ->
            fail!(token_or_eof(rest), "comparison chains are not allowed")

          _ ->
            {:ok, {:binary, comparison_atom(operator), left, right}, rest}
        end

      [
        %Token{type: :keyword, value: "IS"},
        %Token{type: :keyword, value: "NOT"},
        %Token{type: :keyword, value: kind} | rest
      ]
      when kind in ["NULL", "MISSING", "VALUED"] ->
        {:ok, {:is, is_kind(kind), left, true}, rest}

      [%Token{type: :keyword, value: "IS"}, %Token{type: :keyword, value: kind} | rest]
      when kind in ["NULL", "MISSING", "VALUED"] ->
        {:ok, {:is, is_kind(kind), left, false}, rest}

      [%Token{type: :keyword, value: "NOT"}, %Token{type: :keyword, value: "IN"} | rest] ->
        {list, rest} = in_list(rest)
        {:ok, {:in, left, list, true}, rest}

      [%Token{type: :keyword, value: "IN"} | rest] ->
        {list, rest} = in_list(rest)
        {:ok, {:in, left, list, false}, rest}

      [%Token{type: :keyword, value: "NOT"}, %Token{type: :keyword, value: "BETWEEN"} | rest] ->
        {low, rest} = expression(rest, 3)
        rest = expect_keyword(rest, "AND")
        {high, rest} = expression(rest, 3)
        {:ok, {:between, left, low, high, true}, rest}

      [%Token{type: :keyword, value: "BETWEEN"} | rest] ->
        {low, rest} = expression(rest, 3)
        rest = expect_keyword(rest, "AND")
        {high, rest} = expression(rest, 3)
        {:ok, {:between, left, low, high, false}, rest}

      [%Token{type: :keyword, value: "NOT"}, %Token{type: :keyword, value: "LIKE"} | rest] ->
        {pattern, rest} = expression(rest, 3)
        {:ok, {:like, left, pattern, true}, rest}

      [%Token{type: :keyword, value: "LIKE"} | rest] ->
        {pattern, rest} = expression(rest, 3)
        {:ok, {:like, left, pattern, false}, rest}

      _ ->
        :none
    end
  end

  defp in_list([%Token{type: :op, value: "["} | rest]) do
    {elements, rest} = array_elements(rest, [])
    {elements, expect_op(rest, "]")}
  end

  defp in_list([%Token{type: :op, value: "("} | rest]) do
    {elements, rest} = expression_list(rest, ")")
    {elements, expect_op(rest, ")")}
  end

  defp in_list([%Token{type: :op, value: _} = token | _]),
    do: fail!(token, "expected a list after IN")

  defp unary([%Token{type: :keyword, value: "NOT"} | rest]) do
    {value, rest} = expression(rest, 7)
    {{:unary, :not, value}, rest}
  end

  defp unary([%Token{type: :op, value: "-"} | rest]) do
    {value, rest} = unary(rest)
    {{:unary, :neg, value}, rest}
  end

  defp unary([%Token{type: :op, value: "+"} | rest]) do
    {value, rest} = unary(rest)
    {{:unary, :pos, value}, rest}
  end

  defp unary([%Token{type: :keyword, value: "EXISTS"} | rest]) do
    rest = expect_op(rest, "(")
    {inner, rest} = select(rest)
    rest = expect_op(rest, ")")
    {{:exists, {:subquery, inner}}, rest}
  end

  defp unary(tokens) do
    {primary, rest} = primary(tokens)
    postfix(primary, rest)
  end

  defp postfix(value, [%Token{type: :op, value: "."}, %Token{type: :op, value: "*"} | rest]) do
    postfix({:star, path_root(value)}, rest)
  end

  defp postfix({:path, segments}, [
         %Token{type: :op, value: "."},
         %Token{type: :ident, value: {_, name}} | rest
       ]) do
    postfix({:path, segments ++ [{:field, name}]}, rest)
  end

  defp postfix({:field_of, parent, _}, [
         %Token{type: :op, value: "."},
         %Token{type: :ident, value: {_, name}} | rest
       ]) do
    postfix({:field_of, parent, name}, rest)
  end

  defp postfix(other, [%Token{type: :op, value: "."}, %Token{type: :ident, value: {_, name}} | rest]) do
    postfix({:field_of, other, name}, rest)
  end

  defp postfix(value, [%Token{type: :op, value: "["} | rest]) do
    {index, rest} = expression(rest, 0)
    rest = expect_op(rest, "]")

    case value do
      {:path, segments} -> postfix({:path, segments ++ [{:index, index}]}, rest)
      other -> postfix({:index_of, other, index}, rest)
    end
  end

  defp postfix(value, rest), do: {value, rest}

  defp path_root({:path, [{:field, name} | _]}), do: name
  defp path_root(_), do: nil

  defp primary([%Token{type: :number, value: text} | rest]), do: {{:literal, number(text)}, rest}
  defp primary([%Token{type: :string, value: value} | rest]), do: {{:literal, value}, rest}
  defp primary([%Token{type: :param, value: param} | rest]), do: {{:param, param}, rest}
  defp primary([%Token{type: :keyword, value: "NULL"} | rest]), do: {{:literal, nil}, rest}
  defp primary([%Token{type: :keyword, value: "MISSING"} | rest]), do: {{:literal, :missing}, rest}
  defp primary([%Token{type: :keyword, value: "TRUE"} | rest]), do: {{:literal, true}, rest}
  defp primary([%Token{type: :keyword, value: "FALSE"} | rest]), do: {{:literal, false}, rest}
  defp primary([%Token{type: :keyword, value: "CASE"} | rest]), do: case_expression(rest)

  defp primary([%Token{type: :keyword, value: quantifier} | rest])
       when quantifier in ["ANY", "EVERY"] do
    quantifier_expression(String.downcase(quantifier) |> String.to_atom(), rest)
  end

  defp primary([%Token{type: :keyword, value: "ARRAY"} | rest]) do
    {elements, rest} = array_elements(rest, [])
    {{:array, elements}, expect_op(rest, "]")}
  end

  defp primary([%Token{type: :keyword, value: "OBJECT"} | rest]) do
    {pairs, rest} = object_pairs(rest, [])
    {{:object, pairs}, expect_op(rest, "}")}
  end

  defp primary([%Token{type: :op, value: "["} | rest]) do
    {elements, rest} = array_elements(rest, [])
    {{:array, elements}, expect_op(rest, "]")}
  end

  defp primary([%Token{type: :op, value: "{"} | rest]) do
    {pairs, rest} = object_pairs(rest, [])
    {{:object, pairs}, expect_op(rest, "}")}
  end

  defp primary(
         [%Token{type: :op, value: "("}, %Token{type: :keyword, value: "SELECT"} | _] = tokens
       ) do
    tokens = expect_op(tokens, "(")
    {inner, rest} = select(tokens)
    {{:subquery, inner}, expect_op(rest, ")")}
  end

  defp primary([%Token{type: :op, value: "("} | rest]) do
    {inner, rest} = expression(rest, 0)
    {{:parenthesised, inner}, expect_op(rest, ")")}
  end

  defp primary([%Token{type: :ident, value: {_, "META"}}, %Token{type: :op, value: "("} | rest]) do
    rest =
      case rest do
        [%Token{type: :op, value: ")"} | rest] -> rest
        [%Token{type: :ident, value: {_, _alias}} | rest] -> expect_op(rest, ")")
        [%Token{} = token | _] -> fail!(token, "expected ')' after META(")
      end

    rest = expect_op(rest, ".")
    {field, rest} = expect_ident(rest, "a META() field")

    case String.downcase(field) do
      "id" -> {{:meta, :id}, rest}
      "cas" -> {{:meta, :cas}, rest}
      "expiry" -> {{:meta, :expiry}, rest}
      "flags" -> {{:meta, :flags}, rest}
      "type" -> {{:meta, :type}, rest}
      other -> fail!(token_or_eof(rest), "unsupported META() field #{other}")
    end
  end

  defp primary([%Token{type: :ident, value: {_, name}}, %Token{type: :op, value: "("} | rest]) do
    {distinct, rest} =
      case rest do
        [%Token{type: :keyword, value: "DISTINCT"} | rest] -> {true, rest}
        rest -> {false, rest}
      end

    {arguments, rest} =
      case rest do
        [%Token{type: :op, value: "*"} | rest] -> {[{:star}], rest}
        rest -> expression_list(rest, ")")
      end

    rest = expect_op(rest, ")")
    {{:call, String.upcase(name), arguments, %{distinct: distinct}}, rest}
  end

  defp primary([%Token{type: :ident, value: {_, name}} | rest]) do
    {{:path, [{:field, name}]}, rest}
  end

  defp primary([%Token{} = token | _]), do: fail!(token, "expected an expression")
  defp primary([]), do: fail!(eof_token(), "unexpected end of statement")

  defp case_expression(tokens) do
    {base, rest} =
      case tokens do
        [%Token{type: :keyword, value: "WHEN"} | _] -> {nil, tokens}
        _ -> expression(tokens, 0)
      end

    if match?([%Token{type: :keyword, value: "WHEN"} | _], rest) do
      {clauses, rest} = when_clauses(rest, [], base)

      clauses =
        if base, do: Enum.map(clauses, fn {c, v} -> {{:binary, :eq, base, c}, v} end), else: clauses

      {default, rest} = optional_else(rest)
      rest = expect_keyword(rest, "END")
      {{:case, clauses, default}, rest}
    else
      fail!(token_or_eof(rest), "CASE requires WHEN")
    end
  end

  defp when_clauses([%Token{type: :keyword, value: "WHEN"} | rest], acc, base) do
    {condition, rest} = expression(rest, 0)
    rest = expect_keyword(rest, "THEN")
    {value, rest} = expression(rest, 0)
    acc = [{condition, value} | acc]

    case rest do
      [%Token{type: :keyword, value: "WHEN"} | rest] -> when_clauses(rest, acc, base)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  defp when_clauses(tokens, _acc, _base), do: fail!(token_or_eof(tokens), "CASE requires WHEN")

  defp optional_else([%Token{type: :keyword, value: "ELSE"} | rest]) do
    {value, rest} = expression(rest, 0)
    {value, rest}
  end

  defp optional_else(rest), do: {nil, rest}

  defp quantifier_expression(quantifier, tokens) do
    # Two documented forms:
    #   ANY <expr> SATISFIES <cond> END
    #   ANY <var> IN <expr> SATISFIES <cond> END
    case tokens do
      [%Token{type: :ident, value: {_, var}}, %Token{type: :keyword, value: "IN"} | rest] ->
        {source, rest} = expression(rest, 0)
        rest = expect_keyword(rest, "SATISFIES")
        {body, rest} = expression(rest, 0)
        rest = expect_keyword(rest, "END")
        {{:any, quantifier, {var, source}, body}, rest}

      _ ->
        {source, rest} = expression(tokens, 0)
        rest = expect_keyword(rest, "SATISFIES")
        {body, rest} = expression(rest, 0)
        rest = expect_keyword(rest, "END")
        {{:any, quantifier, {nil, source}, body}, rest}
    end
  end

  defp array_elements(tokens, acc) do
    case tokens do
      [%Token{type: :op, value: "]"}] ->
        {Enum.reverse(acc), tokens}

      _ ->
        {element, rest} = expression(tokens, 0)
        acc = [element | acc]

        case rest do
          [%Token{type: :op, value: ","} | rest] -> array_elements(rest, acc)
          rest -> {Enum.reverse(acc), rest}
        end
    end
  end

  defp object_pairs(tokens, acc) do
    case tokens do
      [%Token{type: :op, value: "}"}] ->
        {Enum.reverse(acc), tokens}

      _ ->
        {key, rest} =
          case tokens do
            [%Token{type: :string, value: key} | rest] -> {{:literal, key}, rest}
            [%Token{type: :ident, value: {_, key}} | rest] -> {{:literal, key}, rest}
            [%Token{} = token | _] -> fail!(token, "expected an object key")
          end

        rest = expect_op(rest, ":")
        {value, rest} = expression(rest, 0)
        acc = [{key, value} | acc]

        case rest do
          [%Token{type: :op, value: ","} | rest] -> object_pairs(rest, acc)
          rest -> {Enum.reverse(acc), rest}
        end
    end
  end

  # `terminator` is the closing token; a nil terminator stops at the first token that is not a
  # comma (used by GROUP BY, whose list is not parenthesised).
  defp expression_list(tokens, terminator) do
    case tokens do
      [%Token{type: :op, value: value} | _] when value == terminator ->
        {[], tokens}

      _ ->
        do_expression_list(tokens, terminator, [])
    end
  end

  defp do_expression_list(tokens, terminator, acc) do
    {expression, rest} = expression(tokens, 0)
    acc = [expression | acc]

    case rest do
      [%Token{type: :op, value: ","} | rest] -> do_expression_list(rest, terminator, acc)
      rest -> {Enum.reverse(acc), rest}
    end
  end

  # -- terminals --------------------------------------------------------------------------

  defp keyspace(tokens) do
    {first, rest} = quoted_or_plain_ident(tokens)
    keyspace_tail(rest, [first])
  end

  defp keyspace_tail(
         [%Token{type: :op, value: "."}, %Token{type: :ident, value: {_, name}} | rest],
         acc
       )
       when length(acc) < 3 do
    keyspace_tail(rest, acc ++ [name])
  end

  defp keyspace_tail(rest, acc), do: {acc, rest}

  defp quoted_or_plain_ident([%Token{type: :ident, value: {_, name}} | rest]), do: {name, rest}
  defp quoted_or_plain_ident([%Token{} = token | _]), do: fail!(token, "expected a keyspace name")
  defp quoted_or_plain_ident([]), do: fail!(eof_token(), "expected a keyspace name")

  defp optional_alias([
         %Token{type: :keyword, value: "AS"},
         %Token{type: :ident, value: {_, alias}} | rest
       ]),
       do: {alias, rest}

  defp optional_alias([%Token{type: :ident, value: {_, alias}} | rest]), do: {alias, rest}
  defp optional_alias(rest), do: {nil, rest}

  defp required_alias(tokens, what) do
    case optional_alias(tokens) do
      {nil, [%Token{} = token | _]} -> fail!(token, "expected #{what}")
      {alias, rest} -> {alias, rest}
    end
  end

  defp expect_ident([%Token{type: :ident, value: {_, name}} | rest], _what), do: {name, rest}
  defp expect_ident([%Token{} = token | _], what), do: fail!(token, "expected #{what}")
  defp expect_ident([], what), do: fail!(eof_token(), "expected #{what}")

  defp expect_keyword([%Token{type: :keyword, value: value} | rest], value), do: rest
  defp expect_keyword([%Token{} = token | _], value), do: fail!(token, "expected #{value}")
  defp expect_keyword([], value), do: fail!(eof_token(), "expected #{value}")

  defp expect_op([%Token{type: :op, value: value} | rest], value), do: rest
  defp expect_op([%Token{} = token | _], value), do: fail!(token, "expected '#{value}'")
  defp expect_op([], value), do: fail!(eof_token(), "expected '#{value}'")

  defp token_or_eof([token | _]), do: token
  defp token_or_eof([]), do: eof_token()

  defp eof_token, do: %Token{type: :eof, value: nil, line: 0, column: 0}

  defp describe(%Token{type: :keyword, value: value}), do: "keyword #{value}"
  defp describe(%Token{type: :ident, value: {_, name}}), do: "identifier #{name}"
  defp describe(%Token{type: :string, value: _}), do: "string literal"
  defp describe(%Token{type: :number, value: text}), do: "number #{text}"
  defp describe(%Token{type: :param, value: _}), do: "parameter"
  defp describe(%Token{type: :op, value: value}), do: "'#{value}'"
  defp describe(%Token{type: :eof}), do: "end of statement"

  defp fail!(%Token{line: line, column: column}, message) do
    raise Failure,
      error:
        Error.new(:syntax_error,
          message: "Syntax error at line #{line}, column #{column}: #{message}",
          details: %{line: line, column: column}
        )
  end

  defp number("0x" <> hex) do
    {value, ""} = Integer.parse(hex, 16)
    value
  end

  defp number(text) do
    if String.contains?(text, [".", "e", "E"]) do
      {value, ""} = Float.parse(text)
      value
    else
      {value, ""} = Integer.parse(text)
      value
    end
  end

  defp operator_atom("+"), do: :add
  defp operator_atom("-"), do: :sub
  defp operator_atom("*"), do: :mul
  defp operator_atom("/"), do: :div
  defp operator_atom("%"), do: :mod
  defp operator_atom("||"), do: :concat

  defp comparison_atom("="), do: :eq
  defp comparison_atom("=="), do: :eq
  defp comparison_atom("!="), do: :ne
  defp comparison_atom("<>"), do: :ne
  defp comparison_atom("<"), do: :lt
  defp comparison_atom("<="), do: :le
  defp comparison_atom(">"), do: :gt
  defp comparison_atom(">="), do: :ge

  defp is_kind("NULL"), do: :null
  defp is_kind("MISSING"), do: :missing
  defp is_kind("VALUED"), do: :valued
end
