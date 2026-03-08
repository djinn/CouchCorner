# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Compiler.Expressions do
  @moduledoc """
  Translation of SQL++ expressions into JSONB-valued PostgreSQL SQL.

  Representation rules:

    * a compiled *value* is a SQL expression of type `jsonb`;
    * `MISSING` is SQL `NULL`; JSON `null` is the jsonb value `'null'`. PostgreSQL's `->`
      operator already makes this distinction (absent key gives SQL NULL, a JSON null gives
      jsonb null), so no sentinel value is invented;
    * a compiled *predicate* is a SQL expression of type `boolean`. A bare value used as a
      predicate is true only when it is the boolean `true`; MISSING, NULL, `0` and `"true"` are
      all false, which is what SQL++ specifies.

  Ordering uses the SQL++ type order MISSING < NULL < boolean < number < string < array <
  object, defined once in `Functions.sort_terms/1` and reused by ORDER BY, MIN/MAX and range
  comparisons. PostgreSQL's own jsonb order is different (object > array > ...), so using it
  directly would sort a mixed-type result differently from the reference.

  Every parameter becomes a positional placeholder and is recorded in `state.params` in the
  same order. The executor binds values by that list, so a prepared statement can be re-executed
  with different arguments without recompiling.

  Unsupported constructs are refused here with `:unsupported_feature`, naming the construct,
  rather than compiled into something that happens to run.
  """

  alias CouchCorner.Core.Error
  alias CouchCorner.SQLPP.Functions

  @comparisons [:eq, :ne, :lt, :le, :gt, :ge]

  @doc "Compile a value expression. Returns `{sql, state}`."
  @spec value(term(), map(), map()) :: {String.t(), map()}
  def value(ast, scope, state)

  def value({:literal, :missing}, _scope, state), do: {"NULL", state}
  def value({:literal, nil}, _scope, state), do: {"'null'::jsonb", state}

  def value({:literal, value}, _scope, state) when is_boolean(value),
    do: {"cc_system.cc_jsonb(#{value})", state}

  def value({:literal, value}, _scope, state) when is_number(value),
    do: {"cc_system.cc_jsonb(#{value})", state}

  def value({:literal, value}, _scope, state) when is_binary(value),
    do: {"cc_system.cc_jsonb(#{quote_string(value)}::text)", state}

  def value({:param, param}, _scope, state) do
    {placeholder, state} = add_param(param, state)
    {"(#{placeholder}::text)::jsonb", state}
  end

  def value({:path, segments}, scope, state), do: path_value(segments, scope, state)

  def value({:meta, field}, scope, state) do
    reference = default_reference!(scope)
    sql = meta_sql(reference, field)
    {sql, state}
  end

  def value({:parenthesised, inner}, scope, state), do: value(inner, scope, state)

  def value({:field_of, parent, name}, scope, state) do
    {parent_sql, state} = value(parent, scope, state)
    {"(#{parent_sql} -> #{quote_string(name)})", state}
  end

  def value({:index_of, parent, index}, scope, state) do
    {parent_sql, state} = value(parent, scope, state)
    {index_sql, state} = value(index, scope, state)
    {"(#{parent_sql} -> ((#{index_sql} #>> '{}')::int))", state}
  end

  def value({:unary, :neg, inner}, scope, state) do
    {inner_sql, state} = value(inner, scope, state)
    {"cc_system.cc_jsonb(-#{number(inner_sql)})", state}
  end

  def value({:unary, :pos, inner}, scope, state), do: value(inner, scope, state)

  def value({:binary, op, left, right}, scope, state) when op in [:add, :sub, :mul, :div, :mod] do
    {left_sql, state} = value(left, scope, state)
    {right_sql, state} = value(right, scope, state)
    {arithmetic(op, left_sql, right_sql), state}
  end

  def value({:binary, :concat, left, right}, scope, state) do
    {left_sql, state} = value(left, scope, state)
    {right_sql, state} = value(right, scope, state)
    {"cc_system.cc_jsonb((#{text(left_sql)}) || (#{text(right_sql)}))", state}
  end

  # In SQL++ a predicate is a value: `SELECT RAW (1 = 1)` returns `true`, and `$x IS NULL` is a
  # legitimate way to ask whether an optional argument was supplied. An undecided comparison
  # (either side unknown) yields SQL NULL, which a raw projection reports as JSON null.
  def value({:binary, op, _left, _right} = ast, scope, state) when op in @comparisons do
    predicate_value(ast, scope, state)
  end

  def value({:is, _kind, _inner, _negate} = ast, scope, state),
    do: predicate_value(ast, scope, state)

  def value({:in, _inner, _list, _negate} = ast, scope, state),
    do: predicate_value(ast, scope, state)

  def value({:between, _inner, _low, _high, _negate} = ast, scope, state),
    do: predicate_value(ast, scope, state)

  def value({:like, _inner, _pattern, _negate} = ast, scope, state),
    do: predicate_value(ast, scope, state)

  def value({:any, _quantifier, _binding, _body} = ast, scope, state),
    do: predicate_value(ast, scope, state)

  def value({:exists, _} = ast, scope, state), do: predicate_value(ast, scope, state)

  def value({:case, clauses, default}, scope, state) do
    {clauses_sql, state} =
      Enum.map_reduce(clauses, state, fn {condition, result}, state ->
        {condition_sql, state} = predicate(condition, scope, state)
        {result_sql, state} = value(result, scope, state)
        {"WHEN #{condition_sql} THEN #{result_sql}", state}
      end)

    {default_sql, state} =
      case default do
        nil -> {"NULL", state}
        default -> value(default, scope, state)
      end

    {"(CASE #{Enum.join(clauses_sql, " ")} ELSE #{default_sql} END)", state}
  end

  def value({:array, elements}, scope, state) do
    {elements_sql, state} = Enum.map_reduce(elements, state, &value(&1, scope, &2))
    {"jsonb_build_array(#{Enum.join(elements_sql, ", ")})", state}
  end

  def value({:object, pairs}, scope, state) do
    {pairs_sql, state} =
      Enum.map_reduce(pairs, state, fn {key, value_ast}, state ->
        {key_sql, state} = value(key, scope, state)
        {value_sql, state} = value(value_ast, scope, state)
        {"(#{key_sql} #>> '{}'), #{value_sql}", state}
      end)

    {"jsonb_build_object(#{Enum.join(pairs_sql, ", ")})", state}
  end

  def value({:call, name, arguments, opts}, scope, state) do
    unless Functions.supported?(name, length(arguments)) do
      raise_unsupported("function #{name}/#{length(arguments)}", :invalid_function)
    end

    {arguments_sql, state} =
      Enum.map_reduce(arguments, state, fn
        {:star}, state -> {"*", state}
        argument, state -> value(argument, scope, state)
      end)

    sql =
      try do
        Functions.compile(name, arguments_sql, distinct: Map.get(opts, :distinct, false))
      rescue
        error in ArgumentError -> raise_unsupported(error.message, :invalid_function)
      end

    {"(#{sql})", state}
  end

  def value({:subquery, _statement}, _scope, _state) do
    raise_unsupported("scalar subquery", :unsupported_feature)
  end

  def value({:star}, _scope, _state), do: raise_unsupported("* is only valid in a projection")

  def value(other, _scope, _state), do: raise_unsupported("expression #{inspect(other)}")

  @doc "Compile a predicate. Returns `{sql, state}`."
  @spec predicate(term(), map(), map()) :: {String.t(), map()}
  def predicate(ast, scope, state)

  def predicate({:literal, true}, _scope, state), do: {"TRUE", state}
  def predicate({:literal, false}, _scope, state), do: {"FALSE", state}
  def predicate({:literal, nil}, _scope, state), do: {"NULL", state}
  def predicate({:literal, :missing}, _scope, state), do: {"NULL", state}

  def predicate({:parenthesised, inner}, scope, state), do: predicate(inner, scope, state)

  def predicate({:unary, :not, inner}, scope, state) do
    {inner_sql, state} = predicate(inner, scope, state)
    {"(NOT (#{inner_sql}))", state}
  end

  def predicate({:binary, :and, left, right}, scope, state) do
    {left_sql, state} = predicate(left, scope, state)
    {right_sql, state} = predicate(right, scope, state)
    {"(#{left_sql} AND #{right_sql})", state}
  end

  def predicate({:binary, :or, left, right}, scope, state) do
    {left_sql, state} = predicate(left, scope, state)
    {right_sql, state} = predicate(right, scope, state)
    {"(#{left_sql} OR #{right_sql})", state}
  end

  def predicate({:binary, op, left, right}, scope, state) when op in @comparisons do
    {left_sql, state} = value(left, scope, state)
    {right_sql, state} = value(right, scope, state)
    {filter_comparison(op, left_sql, right_sql), state}
  end

  def predicate({:is, kind, inner, negate}, scope, state) do
    {inner_sql, state} = value(inner, scope, state)

    sql =
      case kind do
        :null -> "(#{inner_sql} IS NOT NULL AND jsonb_typeof(#{inner_sql}) = 'null')"
        :missing -> "(#{inner_sql} IS NULL)"
        :valued -> "(#{inner_sql} IS NOT NULL)"
      end

    {if(negate, do: "(NOT #{sql})", else: sql), state}
  end

  def predicate({:in, inner, list, negate}, scope, state) do
    {inner_sql, state} = value(inner, scope, state)

    {alternatives, state} =
      Enum.map_reduce(list, state, fn
        {:subquery, _}, _state -> raise_unsupported("IN subquery", :unsupported_feature)
        element, state -> value(element, scope, state)
      end)

    membership =
      case alternatives do
        [] -> "FALSE"
        [single] -> "(#{inner_sql} = #{single})"
        many -> "(" <> Enum.map_join(many, " OR ", &"(#{inner_sql} = #{&1})") <> ")"
      end

    {if(negate, do: "(NOT #{membership})", else: membership), state}
  end

  def predicate({:between, inner, low, high, negate}, scope, state) do
    {inner_sql, state} = value(inner, scope, state)
    {low_sql, state} = value(low, scope, state)
    {high_sql, state} = value(high, scope, state)

    range = "(#{comparison(:ge, inner_sql, low_sql)} AND #{comparison(:le, inner_sql, high_sql)})"
    {if(negate, do: "(NOT #{range})", else: range), state}
  end

  def predicate({:like, inner, pattern, negate}, scope, state) do
    {inner_sql, state} = value(inner, scope, state)
    {pattern_sql, state} = value(pattern, scope, state)
    like = "(#{text(inner_sql)} LIKE #{text(pattern_sql)})"
    {if(negate, do: "(NOT #{like})", else: like), state}
  end

  def predicate({:any, quantifier, {variable, source}, body}, scope, state) do
    {source_sql, state} = value(source, scope, state)
    {alias_name, state} = next_name("e", state)

    binding_sql = "(#{alias_name}.value)"
    inner_scope = put_binding(scope, variable, binding_sql)

    {body_sql, state} = predicate(body, inner_scope, state)

    sql =
      case quantifier do
        :any ->
          "EXISTS (SELECT 1 FROM jsonb_array_elements(#{source_sql}) AS #{alias_name}(value) WHERE #{body_sql})"

        :every ->
          "NOT EXISTS (SELECT 1 FROM jsonb_array_elements(#{source_sql}) AS #{alias_name}(value) WHERE NOT (#{body_sql}))"
      end

    {sql, state}
  end

  def predicate({:exists, _}, _scope, _state),
    do: raise_unsupported("EXISTS subquery", :unsupported_feature)

  def predicate(ast, scope, state) do
    {value_sql, state} = value(ast, scope, state)
    {truthy(value_sql), state}
  end

  @doc """
  ORDER BY terms for one expression: `[{sql, :asc | :desc}, ...]`.

  One SQL++ value becomes up to four PostgreSQL sort terms so that mixed types order as SQL++
  orders them. All of them share the requested direction.
  """
  @spec order_terms(term(), map(), map()) :: {[{String.t(), :asc | :desc}], map()}
  def order_terms(ast, scope, state) do
    {sql, state} = value(ast, scope, state)
    {Enum.map(Functions.sort_terms(sql), &{&1, :asc}), state}
  end

  defp predicate_value({:binary, op, left, right}, scope, state) when op in @comparisons do
    {left_sql, state} = value(left, scope, state)
    {right_sql, state} = value(right, scope, state)
    {"cc_system.cc_jsonb(#{comparison(op, left_sql, right_sql)})", state}
  end

  defp predicate_value(ast, scope, state) do
    {sql, state} = predicate(ast, scope, state)
    {"cc_system.cc_jsonb(#{sql})", state}
  end

  # In a *filter* only truth matters, so an equality may travel with a redundant, sargable copy
  # of itself: `(exact) AND (left = right)`. The copy is false or NULL whenever the exact form
  # is NULL (a JSON null operand), and NULL is not true, so no row is gained or lost. PostgreSQL
  # can then use an expression index for the plain equality, which it could never do through the
  # CASE wrapper around the exact form. This is deliberately not done in a value position, where
  # the difference between false and null is visible.
  defp filter_comparison(:eq, left, right) do
    "(#{comparison(:eq, left, right)} AND (#{left} = #{right}))"
  end

  defp filter_comparison(op, left, right), do: comparison(op, left, right)

  @doc "JSONB boolean truth test: only the boolean true is true."
  @spec truthy(String.t()) :: String.t()
  def truthy(sql),
    do: "(#{sql} IS NOT NULL AND jsonb_typeof(#{sql}) = 'boolean' AND (#{sql} #>> '{}')::boolean)"

  @doc "SQL conditional for a range comparison under SQL++ ordering."
  @spec comparison(atom(), String.t(), String.t()) :: String.t()
  def comparison(op, left, right) do
    inner =
      case op do
        :eq ->
          "(#{left} = #{right})"

        :ne ->
          "(#{left} <> #{right})"

        order_op ->
          operator = operator_sql(order_op)
          # Rank uses a *strict* comparison: equal ranks mean "same type", not "already greater".
          rank_operator = if operator in [">", ">="], do: ">", else: "<"
          [left_rank | _] = Functions.sort_terms(left)
          [right_rank | _] = Functions.sort_terms(right)

          "((#{left_rank}) #{rank_operator} (#{right_rank}) OR " <>
            "((#{left_rank}) = (#{right_rank}) AND (#{same_type_compare(operator, left, right, left_rank)})))"
      end

    # SQL++ comparison with NULL yields NULL, never true or false. JSON null is a value in
    # PostgreSQL, so it must be excluded explicitly rather than relying on SQL NULL semantics.
    "(CASE WHEN #{is_null(left)} OR #{is_null(right)} THEN NULL ELSE #{inner} END)"
  end

  defp is_null(sql), do: "(#{sql} IS NOT NULL AND jsonb_typeof(#{sql}) = 'null')"

  defp same_type_compare(operator, left, right, rank) do
    # Both sides have the same rank here, so each branch is guarded by `jsonb_typeof` as well:
    # PostgreSQL may evaluate any branch of an OR, and a cast that only makes sense for one type
    # would otherwise raise on a row of another type. The guard makes the cast unreachable
    # rather than merely unlikely.
    Enum.join(
      [
        "((#{rank}) = 2 AND (CASE WHEN jsonb_typeof(#{left}) = 'boolean' AND jsonb_typeof(#{right}) = 'boolean' " <>
          "THEN (#{text(left)})::boolean #{operator} (#{text(right)})::boolean ELSE FALSE END))",
        "((#{rank}) = 3 AND (CASE WHEN jsonb_typeof(#{left}) = 'number' AND jsonb_typeof(#{right}) = 'number' " <>
          "THEN #{number(left)} #{operator} #{number(right)} ELSE FALSE END))",
        "((#{rank}) = 4 AND (#{text(left)} COLLATE \"C\" #{operator} #{text(right)} COLLATE \"C\"))",
        "((#{rank}) IN (5, 6) AND ((#{left})::text #{operator} (#{right})::text))"
      ],
      " OR "
    )
  end

  @doc "Meta accessor SQL for a document reference (`d0`)."
  @spec meta_sql(String.t(), atom()) :: String.t()
  def meta_sql(reference, :id),
    do: "cc_system.cc_jsonb(convert_from(#{reference}.document_key, 'UTF8'))"

  def meta_sql(reference, :cas), do: "cc_system.cc_jsonb(#{reference}.cas)"
  def meta_sql(reference, :flags), do: "cc_system.cc_jsonb(#{reference}.flags)"

  def meta_sql(reference, :expiry) do
    "coalesce(cc_system.cc_jsonb(extract(epoch FROM #{reference}.expires_at)::bigint), 'null'::jsonb)"
  end

  def meta_sql(_reference, :type), do: "'\"json\"'::jsonb"

  @doc "Render a text-valued SQL fragment from a JSONB fragment."
  @spec text(String.t()) :: String.t()
  def text(sql), do: "(#{sql} #>> '{}')"

  @doc "Render a numeric-valued SQL fragment from a JSONB fragment."
  @spec number(String.t()) :: String.t()
  def number(sql), do: "(#{sql} #>> '{}')::numeric"

  @doc "Quote a string as a PostgreSQL literal."
  @spec quote_string(String.t()) :: String.t()
  def quote_string(value), do: "'" <> String.replace(value, "'", "''") <> "'"

  @doc "Allocate a unique SQL alias."
  @spec next_name(String.t(), map()) :: {String.t(), map()}
  def next_name(prefix, state) do
    gen = Map.get(state, :gen, 0)
    {"#{prefix}#{gen}", %{state | gen: gen + 1}}
  end

  @doc "Record a parameter and return its placeholder."
  @spec add_param(term(), map()) :: {String.t(), map()}
  def add_param(param, state) do
    params = [param | state.params]
    state = %{state | params: params}
    {"$#{length(params)}", state}
  end

  # -- paths ------------------------------------------------------------------------------

  defp path_value([{:field, name} | rest], scope, state) do
    cond do
      Map.has_key?(scope.bindings, name) ->
        {base, scope_state} = {Map.fetch!(scope.bindings, name), state}
        apply_segments(base, rest, scope, scope_state)

      Map.has_key?(scope.aliases, name) ->
        apply_segments(Map.fetch!(scope.aliases, name).base, rest, scope, state)

      scope.default ->
        apply_segments(
          Map.fetch!(scope.aliases, scope.default).base,
          [{:field, name} | rest],
          scope,
          state
        )

      true ->
        raise_unsupported("identifier #{name}: no keyspace in scope", :keyspace_error)
    end
  end

  defp path_value([{:index, _} | _], _scope, _state),
    do: raise_unsupported("a path cannot start with an index")

  defp path_value([], _scope, _state), do: raise_unsupported("empty path")

  defp apply_segments(base, segments, scope, state) do
    Enum.reduce(segments, {base, state}, fn
      {:field, name}, {sql, state} ->
        {"(#{sql} -> #{quote_string(name)})", state}

      {:index, index}, {sql, state} ->
        {index_sql, state} = value(index, scope, state)
        {"(#{sql} -> ((#{index_sql} #>> '{}')::int))", state}
    end)
  end

  defp default_reference!(scope) do
    with alias_name when is_binary(alias_name) <- scope.default,
         %{ref: ref} when is_binary(ref) <- Map.get(scope.aliases, alias_name) do
      ref
    else
      _ -> raise_unsupported("META() requires a document keyspace in scope", :keyspace_error)
    end
  end

  defp put_binding(scope, nil, _sql), do: scope

  defp put_binding(scope, variable, sql) do
    %{scope | bindings: Map.put(scope.bindings, variable, sql)}
  end

  defp arithmetic(op, left, right) do
    case op do
      :add -> "cc_system.cc_jsonb(trim_scale(#{number(left)} + #{number(right)}))"
      :sub -> "cc_system.cc_jsonb(trim_scale(#{number(left)} - #{number(right)}))"
      :mul -> "cc_system.cc_jsonb(trim_scale(#{number(left)} * #{number(right)}))"
      :div -> "cc_system.cc_jsonb(trim_scale(#{number(left)} / #{number(right)}))"
      :mod -> "cc_system.cc_jsonb(trim_scale(mod(#{number(left)}, #{number(right)})))"
    end
  end

  defp operator_sql(:lt), do: "<"
  defp operator_sql(:le), do: "<="
  defp operator_sql(:gt), do: ">"
  defp operator_sql(:ge), do: ">="

  @doc false
  def raise_unsupported(construct, kind \\ :unsupported_feature) do
    raise Error.new(kind, message: "#{construct} is not supported")
  end
end
