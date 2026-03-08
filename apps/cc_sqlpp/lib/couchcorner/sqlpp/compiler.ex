# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Compiler do
  @moduledoc """
  SQL++ to SQL translation.

  The compiler produces one PostgreSQL statement whose single output column is `result`:

      SELECT <jsonb expression> AS result FROM cc_data.documents AS d0 ... WHERE ...

  PostgreSQL performs filtering, joining, grouping, sorting and limiting. Elixir shapes rows
  into response objects afterwards; it does not evaluate predicates.

  Every collection reference contributes two predicates that are never optional:

    * `collection_id = $n`, resolved through the catalog and bound as a parameter - a keyspace
      name is never interpolated into SQL;
    * the logical-expiry predicate, because an expired document must be invisible to SQL++ for
      exactly the reason it is invisible to KV.

  Bindings are returned as a list parallel to `$1..$n`. Each entry is either a request parameter
  (`{:positional, n}` / `{:named, name}`) or a fixed value (`{:value, v}`) such as a resolved
  collection id. The executor turns that list into query arguments, so a prepared statement can
  be re-executed with different arguments without recompiling.

  Index DDL is parsed but refused here: creating an index without the index catalog would
  produce an index that cannot be explained, dropped or validated. That belongs to the index
  layer.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.SQLPP.Ast
  alias CouchCorner.SQLPP.Compiler.Expressions
  alias CouchCorner.SQLPP.Functions

  defmodule Failure do
    @moduledoc false
    defexception [:error]

    @impl true
    def message(%{error: %{message: message}}), do: message
  end

  @doc """
  Compile a statement.

  Options:

    * `:resolve` - `(path :: [String.t()]) -> {:ok, Namespace.t()} | {:error, Error.t()}`,
      required for any statement that names a keyspace;
    * `:query_context` - `%{bucket:, scope:, collection:}` used to expand one-part keyspace
      paths.
  """
  @spec compile(term(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def compile(statement, opts \\ []) do
    state = %{params: [], gen: 0}

    context = %{
      resolve: Keyword.get(opts, :resolve),
      query_context: Keyword.get(opts, :query_context, %{}),
      ctes: %{}
    }

    {compiled, _state} = compile_statement(statement, context, state)
    {:ok, compiled}
  rescue
    failure in Failure -> {:error, failure.error}
    error in Error -> {:error, error}
  end

  defp compile_statement({:select, select}, context, state) do
    compile_select(select, context, state, false)
  end

  defp compile_statement({:with, %{bindings: bindings, statement: inner}}, context, state) do
    {ctes, context, state} =
      Enum.reduce(bindings, {[], context, state}, fn {name, statement}, {ctes, context, state} ->
        {compiled, state} = compile_statement(statement, context, state)

        {ctes ++ [{name, compiled.sql, compiled.keyspaces}],
         %{context | ctes: Map.put(context.ctes, name, compiled.sql)}, state}
      end)

    {compiled, state} = compile_statement(inner, context, state)

    sql =
      "WITH " <>
        Enum.map_join(ctes, ", ", fn {name, sql, _} -> "#{quote_ident(name)} AS (#{sql})" end) <>
        " " <> compiled.sql

    keyspaces = compiled.keyspaces ++ Enum.flat_map(ctes, fn {_, _, keyspaces} -> keyspaces end)
    {%{compiled | sql: sql, keyspaces: keyspaces}, state}
  end

  defp compile_statement({:insert, insert}, context, state) do
    {compiled, state, keyspaces} = compile_write(insert, context, state)
    {Map.merge(compiled, %{kind: :mutation, action: :insert, keyspaces: keyspaces}), state}
  end

  defp compile_statement({:upsert, upsert}, context, state) do
    {compiled, state, keyspaces} = compile_write(upsert, context, state)
    {Map.merge(compiled, %{kind: :mutation, action: :upsert, keyspaces: keyspaces}), state}
  end

  defp compile_statement({:update, update}, context, state) do
    {compiled, state, keyspaces} = compile_update(update, context, state)
    {Map.merge(compiled, %{kind: :mutation, action: :update, keyspaces: keyspaces}), state}
  end

  defp compile_statement({:delete, delete}, context, state) do
    {compiled, state, keyspaces} = compile_delete(delete, context, state)
    {Map.merge(compiled, %{kind: :mutation, action: :delete, keyspaces: keyspaces}), state}
  end

  defp compile_statement({:create_index, _}, _context, _state) do
    raise_unsupported("CREATE INDEX is executed by the index layer, not the query compiler")
  end

  defp compile_statement({:drop_index, _}, _context, _state) do
    raise_unsupported("DROP INDEX is executed by the index layer, not the query compiler")
  end

  defp compile_statement({kind, _}, _context, _state) when kind in [:prepare, :execute, :explain] do
    raise %Error{kind: :invalid_argument, message: "#{kind} is handled by the executor"}
  end

  # -- SELECT -----------------------------------------------------------------------------

  defp compile_select(select, context, state, _nested?) do
    {from_sql, scope, state, keyspaces, predicates} = compile_from(select[:from], context, state)

    {scope, state} = compile_let(select[:let], scope, state)
    {where_sql, state} = compile_where(select[:where], scope, state)
    predicates = predicates ++ List.wrap(where_sql)

    {projection_sql, aliases, state} = compile_projections(select, scope, state)
    {group_sql, state} = compile_group_by(select[:group_by], scope, state)
    {having_sql, state} = compile_having(select[:having], scope, state)
    {order_sql, state} = compile_order_by(select[:order_by], scope, state, aliases)
    {limit_sql, state} = compile_limit(select[:limit], :limit, scope, state)
    {offset_sql, state} = compile_limit(select[:offset], :offset, scope, state)

    inner =
      [
        "SELECT",
        if(select[:distinct], do: "DISTINCT", else: nil),
        projection_sql,
        "AS result",
        if(from_sql, do: "FROM " <> from_sql, else: nil),
        where_clause(predicates),
        group_sql,
        having_sql
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    # PostgreSQL requires ORDER BY expressions under SELECT DISTINCT to appear in the select
    # list. Projecting a single jsonb value makes them invisible outside the SELECT, so the
    # statement is wrapped and ordered on the projected object instead. Ordering by a field
    # that is not projected is refused rather than silently ignored.
    sql =
      cond do
        select[:distinct] && order_sql ->
          {distinct_order, _state} =
            distinct_order_terms(select[:order_by], select[:projections], state)

          ["SELECT result FROM (#{inner}) AS q", distinct_order, limit_sql, offset_sql]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")

        true ->
          [inner, order_sql, limit_sql, offset_sql] |> Enum.reject(&is_nil/1) |> Enum.join(" ")
      end

    kind = if select[:raw], do: :select_raw, else: :select
    {%{kind: kind, sql: sql, params: Enum.reverse(state.params), keyspaces: keyspaces}, state}
  end

  defp compile_from(nil, _context, state), do: {nil, empty_scope(), state, [], []}

  defp compile_from(from, context, state), do: from_item(from, context, state, empty_scope())

  defp empty_scope, do: %{aliases: %{}, default: nil, bindings: %{}}

  defp from_item({:keyspace, path, alias_name, use_keys}, context, state, _scope) do
    case cte_name(path, context) do
      {:ok, name} ->
        {ref, state} = Expressions.next_name("c", state)
        alias_name = alias_name || name

        scope = %{
          aliases: %{alias_name => %{base: "#{ref}.result", ref: nil}},
          default: alias_name,
          bindings: %{}
        }

        {"(#{Map.fetch!(context.ctes, name)}) AS #{ref}", scope, state, [], []}

      :error ->
        {namespace, state} = resolve_keyspace(path, context, state)
        {ref, state} = Expressions.next_name("d", state)
        alias_name = alias_name || default_alias(path)

        {placeholder, state} = Expressions.add_param({:value, namespace.collection_id}, state)

        predicates = [
          "#{ref}.collection_id = ((#{placeholder}::text)::bigint)",
          "(#{ref}.expires_at IS NULL OR #{ref}.expires_at > statement_timestamp())"
        ]

        scope = %{
          aliases: %{alias_name => %{base: "#{ref}.body_json", ref: ref}},
          default: alias_name,
          bindings: %{}
        }

        {predicates, state} = use_keys_predicate(use_keys, ref, predicates, scope, state)

        {"cc_data.documents AS #{ref}", scope, state, [namespace], predicates}
    end
  end

  defp from_item({:unnest, expression, alias_name, kind}, _context, state, scope) do
    {expression_sql, state} = Expressions.value(expression, scope, state)
    {element_ref, state} = Expressions.next_name("u", state)
    join = if kind == :left, do: "LEFT JOIN LATERAL", else: "CROSS JOIN LATERAL"
    on = if kind == :left, do: " ON TRUE", else: ""

    sql = "#{join} jsonb_array_elements(#{expression_sql}) AS #{element_ref}(value)#{on}"

    scope = %{scope | bindings: Map.put(scope.bindings, alias_name, "#{element_ref}.value")}
    {sql, scope, state, [], []}
  end

  defp from_item({:subquery, {:select, select}, alias_name}, context, state, _scope) do
    {compiled, state} = compile_select(select, context, state, true)
    {ref, state} = Expressions.next_name("s", state)
    sql = "(#{compiled.sql}) AS #{ref}"

    scope = %{
      aliases: %{alias_name => %{base: "#{ref}.result", ref: nil}},
      default: alias_name,
      bindings: %{}
    }

    {sql, scope, state, compiled.keyspaces, []}
  end

  defp from_item({:subquery, _other, _alias}, _context, _state, _scope) do
    raise_unsupported("a FROM subquery must be a SELECT")
  end

  defp from_item({:join, kind, left, right, condition}, context, state, scope) do
    {left_sql, left_scope, state, left_keyspaces, left_predicates} =
      from_item(left, context, state, scope)

    combined = merge_scope(scope, left_scope)

    {right_sql, right_scope, state, right_keyspaces, right_predicates} =
      from_item(right, context, state, combined)

    merged = merge_scope(combined, right_scope)
    {condition_sql, state} = Expressions.predicate(condition, merged, state)

    join =
      case kind do
        :inner -> "INNER JOIN"
        :left -> "LEFT JOIN"
        :nest -> "INNER JOIN LATERAL"
        :left_nest -> "LEFT JOIN LATERAL"
      end

    # An UNNEST item already renders its own LATERAL join; adding "INNER JOIN ... ON" would
    # produce invalid SQL ("INNER JOIN CROSS JOIN LATERAL").
    sql =
      if match?({:unnest, _, _, _}, right) do
        "#{left_sql} #{right_sql}"
      else
        "#{left_sql} #{join} #{right_sql} ON #{condition_sql}"
      end

    {sql, merged, state, left_keyspaces ++ right_keyspaces, left_predicates ++ right_predicates}
  end

  defp merge_scope(left, right) do
    %{
      aliases: Map.merge(left.aliases, right.aliases),
      default: left.default || right.default,
      bindings: Map.merge(left.bindings, right.bindings)
    }
  end

  defp cte_name([name], %{ctes: ctes}) when is_map(ctes) do
    if Map.has_key?(ctes, name), do: {:ok, name}, else: :error
  end

  defp cte_name(_path, _context), do: :error

  defp default_alias(path) when is_list(path), do: List.last(path)
  defp default_alias(_), do: "d"

  defp use_keys_predicate(nil, _ref, predicates, _scope, state), do: {predicates, state}

  defp use_keys_predicate(expression, ref, predicates, scope, state) do
    {keys_sql, state} = Expressions.value(expression, scope, state)

    predicate =
      "#{ref}.document_key = ANY (ARRAY(SELECT convert_to(k, 'UTF8') FROM jsonb_array_elements_text(#{keys_sql}) AS k))"

    {predicates ++ [predicate], state}
  end

  defp resolve_keyspace(path, context, state) do
    resolve =
      context.resolve ||
        fn _ -> {:error, Error.new(:keyspace_error, message: "no keyspace resolver configured")} end

    result =
      case length(path) do
        1 ->
          resolve.(expand_path(path, context.query_context))

        2 ->
          resolve.(path)

        3 ->
          resolve.(path)

        _ ->
          {:error, Error.new(:keyspace_error, message: "invalid keyspace #{Enum.join(path, ".")}")}
      end

    case result do
      {:ok, %Namespace{} = namespace} -> {namespace, state}
      {:error, %Error{} = error} -> raise error
    end
  end

  defp expand_path([bucket], %{scope: scope, collection: collection})
       when is_binary(scope) and is_binary(collection),
       do: [bucket, scope, collection]

  defp expand_path([bucket], _context), do: [bucket, "_default", "_default"]
  defp expand_path(path, _context), do: path

  defp compile_let(bindings, scope, state) do
    Enum.reduce(bindings || [], {scope, state}, fn {name, expression}, {scope, state} ->
      {sql, state} = Expressions.value(expression, scope, state)
      {%{scope | bindings: Map.put(scope.bindings, name, sql)}, state}
    end)
  end

  defp compile_where(nil, _scope, state), do: {nil, state}

  defp compile_where(expression, scope, state) do
    {sql, state} = Expressions.predicate(expression, scope, state)
    {"(#{sql})", state}
  end

  defp compile_projections(%{raw: nil} = select, scope, state) do
    compile_object_projections(select[:projections], scope, state)
  end

  defp compile_projections(%{raw: _raw, projections: [{expression, _alias}]}, scope, state) do
    {sql, state} = Expressions.value(expression, scope, state)
    {sql, %{}, state}
  end

  defp compile_projections(%{projections: projections}, _scope, _state) do
    raise_unsupported("SELECT RAW with #{length(projections)} projections")
  end

  defp compile_object_projections(projections, scope, state) do
    {entries, aliases, state} =
      Enum.reduce(projections, {[], %{}, state}, fn
        {:star}, {entries, aliases, state} ->
          {[{:star, default_base!(scope)} | entries], aliases, state}

        {:star, alias_name}, {entries, aliases, state} ->
          {[{:star, base_for!(scope, alias_name)} | entries], aliases, state}

        {expression, alias_name}, {entries, aliases, state} ->
          {sql, state} = Expressions.value(expression, scope, state)
          name = alias_name || derive_name(expression)
          {[{:named, name, sql} | entries], Map.put(aliases, name, sql), state}
      end)

    sql =
      case Enum.reverse(entries) do
        [] ->
          "'{}'::jsonb"

        entries ->
          entries
          |> Enum.map(fn
            {:star, statement} ->
              statement

            {:named, name, statement} ->
              "CASE WHEN #{statement} IS NULL THEN '{}'::jsonb ELSE " <>
                "jsonb_build_object(#{Expressions.quote_string(name)}, #{statement}) END"
          end)
          |> Enum.join(" || ")
          |> then(&("(" <> &1 <> ")"))
      end

    {sql, aliases, state}
  end

  defp default_base!(scope) do
    case scope.default do
      nil -> raise_unsupported("SELECT * requires a keyspace in scope", :keyspace_error)
      alias_name -> base_for!(scope, alias_name)
    end
  end

  defp base_for!(scope, alias_name) do
    case Map.fetch(scope.aliases, alias_name) do
      {:ok, %{base: base}} -> base
      :error -> raise_unsupported("unknown alias #{alias_name}", :keyspace_error)
    end
  end

  defp derive_name({:path, segments}) do
    case List.last(segments) do
      {:field, name} -> name
      {:index, _} -> "$index"
    end
  end

  defp derive_name({:meta, field}), do: Atom.to_string(field)
  defp derive_name({:call, name, _args, _opts}), do: String.downcase(name)
  defp derive_name({:param, {:positional, n}}), do: "$#{n}"
  defp derive_name({:param, {:named, name}}), do: "$" <> name
  defp derive_name(_), do: "$expr"

  defp distinct_order_terms(items, projections, state) do
    terms =
      Enum.map(items, fn {expression, direction} ->
        name =
          case expression do
            {:path, [{:field, name}]} ->
              if projection_name?(projections, name, expression) do
                name
              else
                raise_unsupported(
                  "ORDER BY #{name} with SELECT DISTINCT must order by a projected field"
                )
              end

            _ ->
              case Enum.find(projections, fn {projected, _alias} -> projected == expression end) do
                {projected, alias_name} ->
                  alias_name || derive_name(projected)

                nil ->
                  raise_unsupported("ORDER BY with SELECT DISTINCT must order by a projected field")
              end
          end

        {name, direction}
      end)

    rendered =
      Enum.map_join(terms, ", ", fn {name, direction} ->
        value = "(q.result -> #{Expressions.quote_string(name)})"

        value
        |> Functions.sort_terms()
        |> Enum.map_join(", ", fn term ->
          if direction == :desc, do: term <> " DESC", else: term
        end)
      end)

    {"ORDER BY " <> rendered, state}
  end

  defp projection_name?(projections, name, expression) do
    Enum.any?(projections, fn
      {:star} ->
        false

      {:star, _} ->
        false

      {projected, alias_name} ->
        (alias_name || derive_name(projected)) == name or projected == expression
    end)
  end

  defp compile_group_by(nil, _scope, state), do: {nil, state}
  defp compile_group_by([], _scope, state), do: {nil, state}

  defp compile_group_by(expressions, scope, state) do
    {terms, state} = Enum.map_reduce(expressions, state, &Expressions.value(&1, scope, &2))
    {"GROUP BY " <> Enum.join(terms, ", "), state}
  end

  defp compile_having(nil, _scope, state), do: {nil, state}

  defp compile_having(expression, scope, state) do
    {sql, state} = Expressions.predicate(expression, scope, state)
    {"HAVING #{sql}", state}
  end

  defp compile_order_by(nil, _scope, state, _aliases), do: {nil, state}
  defp compile_order_by([], _scope, state, _aliases), do: {nil, state}

  defp compile_order_by(items, scope, state, aliases) do
    {terms, state} =
      Enum.map_reduce(items, state, fn {expression, direction}, state ->
        {sql, state} =
          case expression do
            {:path, [{:field, name}]} ->
              case Map.fetch(aliases, name) do
                {:ok, sql} -> {sql, state}
                :error -> Expressions.value(expression, scope, state)
              end

            other ->
              Expressions.value(other, scope, state)
          end

        {Enum.map(Functions.sort_terms(sql), &{&1, direction}), state}
      end)

    rendered =
      terms
      |> List.flatten()
      |> Enum.map_join(", ", fn {term, direction} ->
        if direction == :desc, do: term <> " DESC", else: term
      end)

    {"ORDER BY " <> rendered, state}
  end

  defp compile_limit(nil, _kind, _scope, state), do: {nil, state}

  defp compile_limit(expression, kind, scope, state) do
    {sql, state} = Expressions.value(expression, scope, state)
    keyword = if kind == :limit, do: "LIMIT", else: "OFFSET"
    {"#{keyword} ((#{sql} #>> '{}')::bigint)", state}
  end

  defp where_clause([]), do: nil
  defp where_clause(predicates), do: "WHERE " <> Enum.map_join(predicates, " AND ", &"(#{&1})")

  # -- mutations --------------------------------------------------------------------------

  # Every row of an INSERT/UPSERT becomes one SELECT. Several rows are combined with UNION ALL
  # and given an explicit ordinal, so the executor applies them in the order they were written:
  # CAS allocation and the mutation journal are observable, and must not depend on how the
  # planner chose to flatten a union.
  defp compile_write(%{keyspace: path, rows: rows}, context, state) do
    {namespace, state} = resolve_keyspace(path, context, state)
    scope = empty_scope()

    {selects, state} =
      rows
      |> Enum.with_index()
      |> Enum.map_reduce(state, fn {{key, value}, index}, state ->
        {key_sql, state} = Expressions.value(key, scope, state)
        {value_sql, state} = Expressions.value(value, scope, state)

        {"SELECT (#{key_sql} #>> '{}') AS key, #{value_sql} AS value, #{index} AS ord", state}
      end)

    sql =
      case selects do
        [single] -> String.replace_suffix(single, ", 0 AS ord", "")
        many -> "SELECT key, value FROM (#{Enum.join(many, " UNION ALL ")}) AS rows ORDER BY ord"
      end

    {%{kind: :write, sql: sql, params: Enum.reverse(state.params)}, state, [namespace]}
  end

  defp compile_update(update, context, state) do
    {from_sql, scope, state, keyspaces, predicates} =
      from_item({:keyspace, update.keyspace, nil, update.use_keys}, context, state, empty_scope())

    {where_sql, state} = compile_where(update.where, scope, state)
    predicates = predicates ++ List.wrap(where_sql)

    ref = scope.aliases |> Map.fetch!(scope.default) |> Map.fetch!(:ref)

    {body_sql, state} =
      apply_assignments("#{ref}.body_json", update.assignments, update.unset, scope, state)

    {limit_sql, state} = compile_limit(update.limit, :limit, scope, state)

    sql =
      [
        "SELECT document_key, #{body_sql} AS value, cas::text AS cas, flags FROM #{from_sql}",
        where_clause(predicates),
        limit_sql
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    {%{kind: :write, sql: sql, params: Enum.reverse(state.params)}, state, keyspaces}
  end

  defp apply_assignments(body_sql, assignments, unset, scope, state) do
    {sql, state} =
      Enum.reduce(assignments, {body_sql, state}, fn {path, expression}, {sql, state} ->
        {value_sql, state} = Expressions.value(expression, scope, state)
        {"jsonb_set(#{sql}, #{path_literal(path)}, #{value_sql}, true)", state}
      end)

    Enum.reduce(unset, {sql, state}, fn path, {sql, state} ->
      {"(#{sql} #- #{path_literal(path)})", state}
    end)
  end

  defp path_literal(path) do
    segments =
      Enum.map(path, fn
        {:field, name} -> name
        {:index, {:literal, index}} when is_integer(index) -> Integer.to_string(index)
        {:index, _} -> raise_unsupported("a dynamic array index in an assignment target")
      end)

    "'{" <> Enum.join(segments, ",") <> "}'::text[]"
  end

  defp compile_delete(delete, context, state) do
    {from_sql, scope, state, keyspaces, predicates} =
      from_item({:keyspace, delete.keyspace, nil, delete.use_keys}, context, state, empty_scope())

    {where_sql, state} = compile_where(delete.where, scope, state)
    predicates = predicates ++ List.wrap(where_sql)
    {limit_sql, state} = compile_limit(delete.limit, :limit, scope, state)

    sql =
      ["SELECT document_key FROM #{from_sql}", where_clause(predicates), limit_sql]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")

    {%{kind: :write, sql: sql, params: Enum.reverse(state.params)}, state, keyspaces}
  end

  # -- helpers ----------------------------------------------------------------------------

  defp quote_ident(name), do: "\"" <> String.replace(name, "\"", "\"\"") <> "\""

  defp raise_unsupported(construct, kind \\ :unsupported_feature) do
    raise Failure, error: Error.new(kind, message: "#{construct} is not supported")
  end

  @doc false
  def format_ast(ast), do: Ast.to_sqlpp(ast)
end
