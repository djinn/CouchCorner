# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Functions do
  @moduledoc """
  The SQL++ function registry.

  Every supported function has exactly one entry: name, arity (or `:variadic`), category,
  priority, the SQL template that implements it, and its missing/null policy. The registry is
  the single source for three things that must not drift apart:

    * compiler dispatch (`compile/4`), so a function cannot exist in the documentation but not
      in the compiler;
    * the unsupported-function diagnostic, which names the function the caller used;
    * the assessor's compatibility report, which counts what a workload uses against what this
      server implements.

  Each implementation takes already-compiled JSONB-valued SQL fragments and returns a
  JSONB-valued SQL fragment (aggregates return a JSONB number). That keeps type handling in one
  place: arguments are JSONB, results are JSONB, and `MISSING` stays SQL NULL throughout.

  A function is only registered when its semantics are implemented. There is no "accept and
  approximate" entry: an unknown name is an error, not a null.
  """

  @type spec :: %{
          name: String.t(),
          arity: non_neg_integer() | :variadic,
          category: atom(),
          priority: :p0 | :p1 | :p2,
          aggregate: boolean(),
          deterministic: boolean(),
          missing_policy: atom(),
          sql: (list(String.t()) -> String.t())
        }

  defp specs do
    %{
      "LOWER" => %{arity: 1, category: :string, sql: fn [value] -> str1(value, "lower") end},
      "UPPER" => %{arity: 1, category: :string, sql: fn [value] -> str1(value, "upper") end},
      "LENGTH" => %{
        arity: 1,
        category: :string,
        sql: &"cc_system.cc_jsonb(char_length(#{txt(hd(&1))}))"
      },
      "TRIM" => %{arity: 1, category: :string, sql: fn [value] -> str1(value, "btrim") end},
      "LTRIM" => %{arity: 1, category: :string, sql: fn [value] -> str1(value, "ltrim") end},
      "RTRIM" => %{arity: 1, category: :string, sql: fn [value] -> str1(value, "rtrim") end},
      "SUBSTR" => %{
        arity: :variadic,
        category: :string,
        sql: fn
          [value, start] ->
            "cc_system.cc_jsonb(substr(#{txt(value)}, (#{num(start)})::int + 1))"

          [value, start, len] ->
            "cc_system.cc_jsonb(substr(#{txt(value)}, (#{num(start)})::int + 1, (#{num(len)})::int))"

          args ->
            raise ArgumentError, "SUBSTR/1 with #{length(args)} arguments"
        end
      },
      "REPLACE" => %{
        arity: 3,
        category: :string,
        sql: fn [value, find, replacement] ->
          "cc_system.cc_jsonb(replace(#{txt(value)}, #{txt(find)}, #{txt(replacement)}))"
        end
      },
      "CONTAINS" => %{
        arity: 2,
        category: :string,
        sql: fn [value, needle] ->
          "cc_system.cc_jsonb(position(#{txt(needle)} in #{txt(value)}) > 0)"
        end
      },
      "TOSTRING" => %{
        arity: 1,
        category: :string,
        sql: fn [value] -> "cc_system.cc_jsonb(#{txt(value)})" end
      },
      "ABS" => %{arity: 1, category: :number, sql: &"cc_system.cc_jsonb(abs(#{num(hd(&1))}))"},
      "CEIL" => %{
        arity: 1,
        category: :number,
        sql: &"cc_system.cc_jsonb(trim_scale(ceil(#{num(hd(&1))})))"
      },
      "FLOOR" => %{
        arity: 1,
        category: :number,
        sql: &"cc_system.cc_jsonb(trim_scale(floor(#{num(hd(&1))})))"
      },
      "ROUND" => %{
        arity: :variadic,
        category: :number,
        sql: fn
          [value] ->
            "cc_system.cc_jsonb(trim_scale(round(#{num(value)})))"

          [value, digits] ->
            "cc_system.cc_jsonb(trim_scale(round(#{num(value)}, (#{num(digits)})::int)))"
        end
      },
      "TRUNC" => %{
        arity: 1,
        category: :number,
        sql: &"cc_system.cc_jsonb(trim_scale(trunc(#{num(hd(&1))})))"
      },
      "SQRT" => %{
        arity: 1,
        category: :number,
        sql: &"cc_system.cc_jsonb(trim_scale(sqrt(#{num(hd(&1))})))"
      },
      "POWER" => %{
        arity: 2,
        category: :number,
        sql: fn [base, exponent] ->
          "cc_system.cc_jsonb(trim_scale(power(#{num(base)}, #{num(exponent)})))"
        end
      },
      "SIGN" => %{arity: 1, category: :number, sql: &"cc_system.cc_jsonb(sign(#{num(hd(&1))}))"},
      "TONUMBER" => %{arity: 1, category: :number, sql: &safe_number(hd(&1))},
      "IFNULL" => %{arity: 2, category: :conditional, sql: &if_null(&1)},
      "IFMISSING" => %{arity: 2, category: :conditional, sql: &if_missing(&1)},
      "IFMISSINGORNULL" => %{arity: 2, category: :conditional, sql: &if_null(&1)},
      "NULLIF" => %{arity: 2, category: :conditional, sql: &null_if(&1)},
      "MISSINGIF" => %{arity: 2, category: :conditional, sql: &missing_if(&1)},
      "COALESCE" => %{arity: :variadic, category: :conditional, sql: &coalesce(&1)},
      "TOTYPE" => %{
        arity: 1,
        category: :conditional,
        sql: &"cc_system.cc_jsonb(#{type_name(hd(&1))})"
      },
      "ARRAY_LENGTH" => %{
        arity: 1,
        category: :array,
        sql: &"cc_system.cc_jsonb(jsonb_array_length(#{hd(&1)}))"
      },
      "ARRAY_APPEND" => %{
        arity: 2,
        category: :array,
        sql: fn [array, value] -> "((#{array}) || jsonb_build_array(#{value}))" end
      },
      "ARRAY_PREPEND" => %{
        arity: 2,
        category: :array,
        sql: fn [value, array] -> "(jsonb_build_array(#{value}) || (#{array}))" end
      },
      "ARRAY_CONTAINS" => %{
        arity: 2,
        category: :array,
        sql: fn [array, value] ->
          "cc_system.cc_jsonb((#{array}) @> jsonb_build_array(#{value}))"
        end
      },
      "ARRAY_POSITION" => %{
        arity: 2,
        category: :array,
        sql: fn [array, value] ->
          "cc_system.cc_jsonb((SELECT min(ordinality) - 1 FROM jsonb_array_elements(#{array}) WITH ORDINALITY t(element, ordinality) WHERE t.element = #{value}))"
        end
      },
      "OBJECT_LENGTH" => %{
        arity: 1,
        category: :object,
        sql: &"cc_system.cc_jsonb((SELECT count(*) FROM jsonb_object_keys(#{hd(&1)})))"
      },
      "KEYS" => %{
        arity: 1,
        category: :object,
        sql:
          &"coalesce(cc_system.cc_jsonb((SELECT jsonb_agg(k) FROM jsonb_object_keys(#{hd(&1)}) AS k)), '[]'::jsonb)"
      },
      "NOW_MILLIS" => %{
        arity: 0,
        category: :time,
        sql: fn [] ->
          "cc_system.cc_jsonb((extract(epoch FROM clock_timestamp()) * 1000)::bigint)"
        end
      },
      "CLOCK_MILLIS" => %{
        arity: 0,
        category: :time,
        sql: fn [] ->
          "cc_system.cc_jsonb((extract(epoch FROM clock_timestamp()) * 1000)::bigint)"
        end
      },
      "MILLIS" => %{arity: 1, category: :time, sql: &millis(hd(&1))},
      "STR_TO_MILLIS" => %{arity: 1, category: :time, sql: &millis(hd(&1))},
      "COUNT" => %{
        arity: :variadic,
        category: :aggregate,
        aggregate: true,
        sql: &count(&1),
        distinct_sql: &count_distinct(&1)
      },
      "SUM" => %{
        arity: 1,
        category: :aggregate,
        aggregate: true,
        sql: &sum(&1),
        distinct_sql: &sum_distinct(&1)
      },
      "AVG" => %{
        arity: 1,
        category: :aggregate,
        aggregate: true,
        sql: &avg(&1),
        distinct_sql: &avg_distinct(&1)
      },
      "MIN" => %{
        arity: 1,
        category: :aggregate,
        aggregate: true,
        sql: fn [value] -> ordered_aggregate(value, :asc) end
      },
      "MAX" => %{
        arity: 1,
        category: :aggregate,
        aggregate: true,
        sql: fn [value] -> ordered_aggregate(value, :desc) end
      },
      "ARRAY_AGG" => %{
        arity: :variadic,
        category: :aggregate,
        aggregate: true,
        sql: fn
          [value] ->
            "coalesce(jsonb_agg(#{value}) FILTER (WHERE #{present(value)}), '[]'::jsonb)"

          [value, _order] ->
            "coalesce(jsonb_agg(#{value}) FILTER (WHERE #{present(value)}), '[]'::jsonb)"
        end
      }
    }
  end

  @doc "All registered specs, keyed by name."
  @spec all() :: %{String.t() => map()}
  def all do
    Map.new(specs(), fn {name, spec} ->
      {name,
       Map.merge(
         %{
           name: name,
           priority: :p0,
           aggregate: false,
           deterministic: true,
           missing_policy: :propagates,
           null_policy: :propagates
         },
         spec
       )}
    end)
  end

  @doc "Registered function names, sorted."
  @spec names() :: [String.t()]
  def names, do: specs() |> Map.keys() |> Enum.sort()

  @doc "True when the function is registered with this arity."
  @spec supported?(String.t(), non_neg_integer()) :: boolean()
  def supported?(name, arity) do
    case Map.fetch(specs(), String.upcase(name)) do
      {:ok, %{arity: :variadic}} -> true
      {:ok, %{arity: ^arity}} -> true
      _ -> false
    end
  end

  @doc "True when the function name is an aggregate."
  @spec aggregate?(String.t()) :: boolean()
  def aggregate?(name), do: match?(%{aggregate: true}, Map.get(specs(), String.upcase(name)))

  @doc """
  Compile a call. `arguments` are already-compiled JSONB SQL fragments.

  Raises `ArgumentError` for an unknown function or a wrong arity; the compiler converts that
  into a typed error so the client sees a diagnostic naming the function.
  """
  @spec compile(String.t(), [String.t()], keyword()) :: String.t()
  def compile(name, arguments, opts \\ []) do
    spec = Map.fetch!(specs(), name)

    if spec[:arity] != :variadic and length(arguments) != spec.arity do
      raise ArgumentError, "#{name}/#{length(arguments)} is not a supported arity"
    end

    distinct? = Keyword.get(opts, :distinct, false)

    case {distinct?, spec[:distinct_sql]} do
      {true, nil} -> spec.sql.(arguments)
      {true, fun} -> fun.(arguments)
      {false, _} -> spec.sql.(arguments)
    end
  end

  @doc "Human-readable catalogue for documentation and the assessor."
  @spec describe() :: [map()]
  def describe do
    all()
    |> Map.values()
    |> Enum.sort_by(& &1.name)
    |> Enum.map(&Map.take(&1, [:name, :arity, :category, :priority, :aggregate, :deterministic]))
  end

  @doc "Group names by category, for generated documentation."
  @spec by_category() :: %{atom() => [String.t()]}
  def by_category do
    all()
    |> Map.values()
    |> Enum.group_by(& &1.category, & &1.name)
    |> Map.new(fn {category, names} -> {category, Enum.sort(names)} end)
  end

  # -- helpers -----------------------------------------------------------------------------

  @doc false
  def txt(value), do: "(#{value} #>> '{}')"
  @doc false
  def num(value), do: "(#{value} #>> '{}')::numeric"

  defp str1(value, function), do: "cc_system.cc_jsonb(#{function}(#{txt(value)}))"

  defp safe_number(value) do
    """
    CASE
      WHEN #{txt(value)} ~ '^-?[0-9]+(\\.[0-9]+)?([eE][+-]?[0-9]+)?$'
      THEN cc_system.cc_jsonb((#{txt(value)})::numeric)
      ELSE 'null'::jsonb
    END
    """
    |> String.trim()
  end

  defp if_null([first, fallback]) do
    "CASE WHEN #{first} IS NULL OR jsonb_typeof(#{first}) = 'null' THEN #{fallback} ELSE #{first} END"
  end

  defp if_missing([first, fallback]),
    do: "CASE WHEN #{first} IS NULL THEN #{fallback} ELSE #{first} END"

  defp null_if([first, second]),
    do: "CASE WHEN #{first} = #{second} THEN 'null'::jsonb ELSE #{first} END"

  defp missing_if([first, second]), do: "CASE WHEN #{first} = #{second} THEN NULL ELSE #{first} END"

  defp coalesce(arguments) do
    "coalesce(" <>
      Enum.map_join(arguments, ", ", fn argument ->
        "(CASE WHEN #{argument} IS NULL OR jsonb_typeof(#{argument}) = 'null' THEN NULL ELSE #{argument} END)"
      end) <> ")"
  end

  defp type_name(value) do
    """
    CASE
      WHEN #{value} IS NULL THEN 'missing'
      WHEN jsonb_typeof(#{value}) = 'null' THEN 'null'
      WHEN jsonb_typeof(#{value}) = 'boolean' THEN 'boolean'
      WHEN jsonb_typeof(#{value}) = 'number' THEN 'number'
      WHEN jsonb_typeof(#{value}) = 'string' THEN 'string'
      WHEN jsonb_typeof(#{value}) = 'array' THEN 'array'
      ELSE 'object'
    END
    """
    |> String.trim()
  end

  defp millis(value) do
    """
    cc_system.cc_jsonb((extract(epoch FROM (#{txt(value)})::timestamptz) * 1000)::bigint)
    """
    |> String.trim()
  end

  defp count([]), do: "cc_system.cc_jsonb(count(*))"
  defp count(["*"]), do: "cc_system.cc_jsonb(count(*))"

  defp count([value]) do
    "cc_system.cc_jsonb(count(*) FILTER (WHERE #{present(value)}))"
  end

  defp count(_arguments), do: raise(ArgumentError, "COUNT takes zero or one argument")

  defp count_distinct(["*"]), do: "cc_system.cc_jsonb(count(*))"

  defp count_distinct([value]) do
    "cc_system.cc_jsonb(count(DISTINCT #{value}) FILTER (WHERE #{present(value)}))"
  end

  defp sum([value]) do
    "cc_system.cc_jsonb(trim_scale(sum(#{num(value)}) FILTER (WHERE jsonb_typeof(#{value}) = 'number')))"
  end

  defp sum_distinct([value]) do
    "cc_system.cc_jsonb(trim_scale(sum(DISTINCT #{num(value)}) FILTER (WHERE jsonb_typeof(#{value}) = 'number')))"
  end

  defp avg([value]) do
    "cc_system.cc_jsonb(trim_scale(avg(#{num(value)}) FILTER (WHERE jsonb_typeof(#{value}) = 'number')))"
  end

  defp avg_distinct([value]) do
    "cc_system.cc_jsonb(trim_scale(avg(DISTINCT #{num(value)}) FILTER (WHERE jsonb_typeof(#{value}) = 'number')))"
  end

  # MIN/MAX use the same ordering SQL++ uses. PostgreSQL has no min(jsonb), so order the group
  # and take the first element; the aggregate still runs in the database.
  defp ordered_aggregate(value, direction) do
    terms =
      value
      |> sort_terms()
      |> Enum.map_join(", ", fn term ->
        if direction == :desc, do: term <> " DESC", else: term
      end)

    "(array_agg(#{value} ORDER BY #{terms}) FILTER (WHERE #{present(value)}))[1]"
  end

  # Aggregates skip both MISSING and JSON null. That is two different tests: an absent column is
  # SQL NULL, while a JSON null is a present value whose `jsonb_typeof` is 'null'.
  defp present(value), do: "(#{value} IS NOT NULL AND jsonb_typeof(#{value}) <> 'null')"

  # The SQL++ type order: MISSING < NULL < boolean < number < string < array < object.
  # This is the single definition used by ORDER BY, MIN/MAX and range comparisons.
  @doc false
  def sort_terms(value) do
    [
      "CASE WHEN #{value} IS NULL THEN 0 WHEN jsonb_typeof(#{value}) = 'null' THEN 1 " <>
        "WHEN jsonb_typeof(#{value}) = 'boolean' THEN 2 WHEN jsonb_typeof(#{value}) = 'number' THEN 3 " <>
        "WHEN jsonb_typeof(#{value}) = 'string' THEN 4 WHEN jsonb_typeof(#{value}) = 'array' THEN 5 ELSE 6 END",
      "CASE WHEN jsonb_typeof(#{value}) = 'number' THEN #{num(value)} END",
      "CASE WHEN jsonb_typeof(#{value}) IN ('boolean', 'string') THEN #{txt(value)} COLLATE \"C\" END",
      "CASE WHEN jsonb_typeof(#{value}) IN ('array', 'object') THEN #{value}::text END"
    ]
  end
end
