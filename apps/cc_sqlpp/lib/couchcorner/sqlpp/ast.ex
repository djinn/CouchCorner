# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Ast do
  @moduledoc """
  The SQL++ abstract syntax tree.

  Expressions are tagged tuples rather than structs: the compiler, the resolver and the
  diagnostics printer all pattern-match on them, and a tuple makes the shape of a node visible
  at every use site. Statements are maps so that optional clauses stay optional without a long
  list of `nil` fields.

  Two nodes deserve naming because the rest of the system depends on them:

    * `{:path, segments}` addresses a field of the current document. Segments are
      `{:field, name}` and `{:index, expression}`. A path is not a string: `a.b` and
      `` `a.b` `` are different paths, and the parser preserves that difference.
    * `{:param, {:positional, n} | {:named, name}}` is a bind marker. Parameters are resolved by
      the executor from the request, never by string substitution into SQL.

  The fingerprint is the identity of a statement for the prepared-statement cache and the
  diagnostics table. Parameter names and literal values are part of it: two statements that
  differ only in a literal are different statements, and reusing a cached plan across them would
  change results.
  """

  @doc "Compute the stable fingerprint of a parsed statement."
  @spec fingerprint(term()) :: String.t()
  def fingerprint(ast) do
    :crypto.hash(:sha256, :erlang.term_to_binary(ast))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Render a statement in a canonical single-line form for diagnostics.

  This exists so that an operator can see *what the parser understood* without reading a nested
  term. It is not a pretty-printer and not a round-trip guarantee.
  """
  @spec to_sqlpp(term()) :: String.t()
  def to_sqlpp({:select, select}) do
    parts = [
      "SELECT",
      if(select[:distinct], do: "DISTINCT", else: nil),
      raw_keyword(select[:raw]),
      Enum.map_join(select[:projections], ", ", &projection/1),
      from_clause(select[:from]),
      let_clause(select[:let]),
      clause("WHERE", select[:where]),
      raw_clause("GROUP BY", join_exprs(select[:group_by])),
      clause("HAVING", select[:having]),
      order_clause(select[:order_by]),
      clause("LIMIT", select[:limit]),
      clause("OFFSET", select[:offset])
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  def to_sqlpp({:insert, s}), do: write("INSERT", s)
  def to_sqlpp({:upsert, s}), do: write("UPSERT", s)

  def to_sqlpp({:update, s}),
    do:
      "UPDATE #{keyspace(s.keyspace)} SET " <>
        Enum.map_join(s.assignments, ", ", fn {path, value} ->
          expr({:path, path}) <> " = " <> expr(value)
        end) <> clause_suffix(" WHERE", s.where)

  def to_sqlpp({:delete, s}),
    do: "DELETE FROM #{keyspace(s.keyspace)}" <> clause_suffix(" WHERE", s.where)

  def to_sqlpp({:create_index, s}),
    do:
      "CREATE INDEX #{s.name} ON #{keyspace(s.keyspace)} (" <>
        Enum.map_join(s.fields, ", ", fn {e, dir} -> expr(e) <> " " <> direction(dir) end) <>
        ")" <> clause_suffix(" WHERE", s.where)

  def to_sqlpp({:drop_index, s}), do: "DROP INDEX #{keyspace(s.keyspace)}.#{s.name}"

  def to_sqlpp({:prepare, s}),
    do: "PREPARE" <> if(s.name, do: " " <> s.name, else: "") <> " AS " <> to_sqlpp(s.statement)

  def to_sqlpp({:execute, s}), do: "EXECUTE #{s.name}"

  def to_sqlpp({:explain, s}), do: "EXPLAIN " <> to_sqlpp(s.statement)

  @doc "Expression renderer."
  def expr({:literal, nil}), do: "NULL"
  def expr({:literal, :missing}), do: "MISSING"
  def expr({:literal, true}), do: "TRUE"
  def expr({:literal, false}), do: "FALSE"

  def expr({:literal, value}) when is_binary(value),
    do: "'" <> String.replace(value, "'", "''") <> "'"

  def expr({:literal, value}), do: to_string(value)

  def expr({:path, [first | rest]}) do
    first_segment(first) <> Enum.map_join(rest, "", &segment/1)
  end

  def expr({:field_of, parent, name}), do: expr(parent) <> "." <> name
  def expr({:index_of, parent, index}), do: expr(parent) <> "[" <> expr(index) <> "]"
  def expr({:parenthesised, inner}), do: "(" <> expr(inner) <> ")"
  def expr({:exists, inner}), do: "EXISTS " <> expr(inner)
  def expr({:meta, field}), do: "META()." <> Atom.to_string(field)
  def expr({:param, {:positional, n}}), do: "$" <> Integer.to_string(n)
  def expr({:param, {:named, name}}), do: "$" <> name

  def expr({:binary, op, left, right}),
    do: "(" <> expr(left) <> " " <> operator(op) <> " " <> expr(right) <> ")"

  def expr({:unary, :not, value}), do: "(NOT " <> expr(value) <> ")"
  def expr({:unary, :neg, value}), do: "(-" <> expr(value) <> ")"
  def expr({:unary, :pos, value}), do: "(+" <> expr(value) <> ")"

  def expr({:is, kind, value, negate}),
    do:
      expr(value) <>
        " IS " <> if(negate, do: "NOT ", else: "") <> String.upcase(Atom.to_string(kind))

  def expr({:between, value, low, high, negate}),
    do:
      expr(value) <>
        if(negate, do: " NOT", else: "") <> " BETWEEN " <> expr(low) <> " AND " <> expr(high)

  def expr({:in, value, list, negate}),
    do:
      expr(value) <>
        if(negate, do: " NOT", else: "") <> " IN [" <> Enum.map_join(list, ", ", &expr/1) <> "]"

  def expr({:like, value, pattern, negate}),
    do: expr(value) <> if(negate, do: " NOT", else: "") <> " LIKE " <> expr(pattern)

  def expr({:call, name, args, opts}),
    do:
      name <>
        "(" <>
        if(opts[:distinct], do: "DISTINCT ", else: "") <> Enum.map_join(args, ", ", &expr/1) <> ")"

  def expr({:case, clauses, default}) do
    body =
      Enum.map_join(clauses, " ", fn {when_expr, then_expr} ->
        "WHEN " <> expr(when_expr) <> " THEN " <> expr(then_expr)
      end)

    "CASE " <> body <> if(default, do: " ELSE " <> expr(default) <> " END", else: " END")
  end

  def expr({:any, quantifier, binding, body}),
    do:
      String.upcase(to_string(quantifier)) <>
        " " <> binding_render(binding) <> " SATISFIES " <> expr(body) <> " END"

  def expr({:array, elements}), do: "[" <> Enum.map_join(elements, ", ", &expr/1) <> "]"

  def expr({:object, pairs}),
    do: "{" <> Enum.map_join(pairs, ", ", fn {k, v} -> expr(k) <> ": " <> expr(v) end) <> "}"

  def expr({:subquery, statement}), do: "(" <> to_sqlpp(statement) <> ")"
  def expr({:star}), do: "*"
  def expr({:star, alias}), do: alias <> ".*"
  def expr({:unnest_value, alias}), do: alias

  defp binding_render({var, source}), do: var <> " IN " <> expr(source)

  defp projection({:star}), do: "*"
  defp projection({:star, alias}), do: alias <> ".*"
  defp projection({expression, nil}), do: expr(expression)
  defp projection({expression, alias}), do: expr(expression) <> " AS " <> alias

  defp from_clause(nil), do: nil
  defp from_clause(from), do: "FROM " <> from_render(from)

  defp from_render({:keyspace, path, alias, use_keys}) do
    keyspace(path) <>
      if(alias, do: " AS " <> alias, else: "") <>
      if(use_keys, do: " USE KEYS " <> expr(use_keys), else: "")
  end

  defp from_render({:unnest, expression, alias, kind}),
    do: if(kind == :left, do: "LEFT ", else: "") <> "UNNEST " <> expr(expression) <> " AS " <> alias

  defp from_render({:join, kind, left, right, condition}),
    do:
      from_render(left) <>
        " " <> join_kind(kind) <> " " <> from_render(right) <> " ON " <> expr(condition)

  defp from_render({:subquery, statement, alias}),
    do: "(" <> to_sqlpp(statement) <> ") AS " <> alias

  defp let_clause(nil), do: nil
  defp let_clause([]), do: nil

  defp let_clause(bindings),
    do:
      "LET " <> Enum.map_join(bindings, ", ", fn {name, value} -> name <> " = " <> expr(value) end)

  defp order_clause(nil), do: nil
  defp order_clause([]), do: nil

  defp order_clause(items),
    do:
      "ORDER BY " <> Enum.map_join(items, ", ", fn {e, dir} -> expr(e) <> " " <> direction(dir) end)

  defp clause(_keyword, nil), do: nil
  defp clause(_keyword, []), do: nil
  defp clause(keyword, value), do: keyword <> " " <> expr(value)
  defp raw_clause(_keyword, nil), do: nil
  defp raw_clause(keyword, text), do: keyword <> " " <> text

  defp clause_suffix(_keyword, nil), do: ""
  defp clause_suffix(keyword, value), do: keyword <> " " <> expr(value)

  defp join_exprs(nil), do: nil
  defp join_exprs(expressions), do: Enum.map_join(expressions, ", ", &expr/1)

  defp raw_keyword(nil), do: nil
  defp raw_keyword(:raw), do: "RAW"
  defp raw_keyword(:value), do: "VALUE"
  defp raw_keyword(:element), do: "ELEMENT"

  defp keyspace(path) when is_list(path), do: Enum.map_join(path, ".", &quote_ident/1)
  defp keyspace(%{path: path}), do: keyspace(path)
  defp keyspace(other), do: to_string(other)

  defp quote_ident(name) do
    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, name),
      do: name,
      else: "`" <> String.replace(name, "`", "``") <> "`"
  end

  defp first_segment({:field, name}) do
    if Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, name), do: name, else: quote_ident(name)
  end

  defp first_segment({:index, value}), do: "[" <> expr(value) <> "]"

  defp segment({:field, name}),
    do:
      if(Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*$/, name),
        do: "." <> name,
        else: "." <> quote_ident(name)
      )

  defp segment({:index, value}), do: "[" <> expr(value) <> "]"

  defp direction(:desc), do: "DESC"
  defp direction(_), do: "ASC"

  defp join_kind(:left), do: "LEFT JOIN"
  defp join_kind(:inner), do: "INNER JOIN"
  defp join_kind(:nest), do: "NEST"
  defp join_kind(:left_nest), do: "LEFT NEST"

  defp operator(:or), do: "OR"
  defp operator(:and), do: "AND"
  defp operator(:eq), do: "="
  defp operator(:ne), do: "!="
  defp operator(:lt), do: "<"
  defp operator(:le), do: "<="
  defp operator(:gt), do: ">"
  defp operator(:ge), do: ">="
  defp operator(:add), do: "+"
  defp operator(:sub), do: "-"
  defp operator(:mul), do: "*"
  defp operator(:div), do: "/"
  defp operator(:mod), do: "%"
  defp operator(:concat), do: "||"

  defp write(verb, s) do
    rows = Enum.map_join(s.rows, ", ", fn {key, value} -> "(#{expr(key)}, #{expr(value)})" end)
    "#{verb} INTO #{keyspace(s.keyspace)} (KEY, VALUE) VALUES #{rows}"
  end
end
