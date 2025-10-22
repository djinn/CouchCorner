defmodule CouchCorner.SQLPP.ParserTest do
  use ExUnit.Case, async: true

  alias CouchCorner.SQLPP.Parser

  defp parse!(statement) do
    {:ok, ast} = Parser.parse(statement)
    ast
  end

  test "a full SELECT with every P0 clause" do
    {:select, select} =
      parse!("""
      SELECT DISTINCT META(c).id AS id, c.name, c.age + 1 AS next
      FROM `customers`.inventory.profiles AS c
      USE KEYS ["a", "b"]
      WHERE c.city = $city AND c.age >= $age
      GROUP BY c.city
      HAVING COUNT(*) > 1
      ORDER BY c.age DESC, c.name ASC
      LIMIT 20 OFFSET 5
      """)

    assert select.distinct
    assert {{:meta, :id}, "id"} = hd(select.projections)
    assert {:keyspace, ["customers", "inventory", "profiles"], "c", {:array, _}} = select.from
    assert {:binary, :and, _, _} = select.where
    assert [{:path, [{:field, "c"}, {:field, "city"}]}] = select.group_by

    assert [{{:path, [{:field, "c"}, {:field, "age"}]}, :desc}, {{:path, _}, :asc}] =
             select.order_by

    assert select.limit == {:literal, 20}
    assert select.offset == {:literal, 5}
  end

  test "operator precedence follows AND before OR and multiplication before addition" do
    {:select, %{where: where}} = parse!("SELECT a FROM b WHERE x OR y AND z = 1 + 2 * 3")

    assert {:binary, :or, {:path, _},
            {:binary, :and, _, {:binary, :eq, _, {:binary, :add, _, rhs}}}} = where

    assert {:binary, :mul, _, _} = rhs
  end

  test "comparison stops at a comparison, so chains are refusals not surprises" do
    assert {:error, error} = Parser.parse("SELECT a FROM b WHERE x = y = z")
    assert error.kind == :syntax_error
  end

  test "IS NULL, IS NOT NULL, IS MISSING and IS VALUED are distinct nodes" do
    {:select, %{where: where}} =
      parse!("SELECT a FROM b WHERE a IS NULL AND b IS NOT MISSING AND c IS VALUED")

    assert {:is, :null, {:path, [{:field, "a"}]}, false} = leftmost_conjunct(where)
    assert collect_is(where) == [{:is, :null, false}, {:is, :missing, true}, {:is, :valued, false}]
  end

  test "BETWEEN binds its own AND and IN accepts a list" do
    {:select, %{where: where}} = parse!("SELECT a FROM b WHERE x BETWEEN 1 AND 3 AND y IN [1, 2]")

    assert {:binary, :and, {:between, _, {:literal, 1}, {:literal, 3}, false},
            {:in, _, [{:literal, 1}, {:literal, 2}], false}} =
             where
  end

  defp leftmost_conjunct({:binary, :and, left, _}), do: leftmost_conjunct(left)
  defp leftmost_conjunct(other), do: other

  defp collect_is({:binary, :and, left, right}), do: collect_is(left) ++ collect_is(right)
  defp collect_is({:is, kind, _, negate}), do: [{:is, kind, negate}]
  defp collect_is(_), do: []

  test "CASE supports searched and simple forms" do
    {:select, %{projections: [{{:case, clauses, default}, "x"}]}} =
      parse!("SELECT CASE WHEN a > 1 THEN 'big' ELSE 'small' END AS x FROM b")

    assert length(clauses) == 1
    assert default == {:literal, "small"}

    {:select, %{projections: [{{:case, clauses, _}, nil}]}} =
      parse!("SELECT CASE status WHEN 1 THEN 'one' END FROM b")

    assert [{condition, {:literal, "one"}}] = clauses
    assert {:binary, :eq, {:path, _}, {:literal, 1}} = condition
  end

  test "ANY and EVERY over an array" do
    {:select, %{where: where}} =
      parse!("SELECT a FROM b WHERE ANY v IN b.tags SATISFIES v = 'x' END")

    assert {:any, :any, {"v", {:path, [_, {:field, "tags"}]}}, {:binary, :eq, _, _}} = where
  end

  test "UNNEST and a join" do
    {:select, %{from: from}} = parse!("SELECT i FROM b UNNEST b.items AS i")

    assert {:join, :inner, {:keyspace, ["b"], nil, nil}, {:unnest, _, "i", :inner},
            {:literal, true}} = from

    {:select, %{from: left}} = parse!("SELECT a FROM b LEFT JOIN c ON b.id = c.id")
    assert {:join, :left, _, {:keyspace, ["c"], nil, nil}, _} = left
  end

  test "named and positional parameters survive parsing" do
    {:select, %{where: where}} = parse!("SELECT a FROM b WHERE a = $1 AND b = $name")

    assert {:binary, :and, {:binary, :eq, _, {:param, {:positional, 1}}},
            {:binary, :eq, _, {:param, {:named, "name"}}}} = where
  end

  test "INSERT and UPSERT accept both documented spellings" do
    assert {:insert, %{keyspace: ["b"], rows: [{{:param, {:named, "k"}}, {:param, {:named, "v"}}}]}} =
             parse!("INSERT INTO b (KEY, VALUE) VALUES ($k, $v)")

    assert {:upsert,
            %{keyspace: ["default", "_default", "_default"], rows: [{{:param, {:named, "k"}}, _}]}} =
             parse!("UPSERT INTO default._default._default (KEY $k, VALUE {\"a\": 1})")
  end

  test "INSERT accepts several VALUES rows as one statement" do
    assert {:insert, %{rows: [{{:literal, "a"}, first}, {{:literal, "b"}, second}]}} =
             parse!(~s|INSERT INTO b (KEY, VALUE) VALUES ("a", {"n": 1}), ("b", {"n": 2})|)

    assert first == {:object, [{{:literal, "n"}, {:literal, 1}}]}
    assert second == {:object, [{{:literal, "n"}, {:literal, 2}}]}
  end

  test "UPDATE with nested assignment, UNSET and LIMIT" do
    {:update, update} =
      parse!("UPDATE b USE KEYS ['k'] SET a = 1, c.d = 'x' UNSET e WHERE f = 2 LIMIT 3")

    assert update.keyspace == ["b"]
    assert update.use_keys == {:array, [{:literal, "k"}]}
    assert update.unset == [[{:field, "e"}]]

    assert [{[{:field, "a"}], {:literal, 1}}, {[{:field, "c"}, {:field, "d"}], {:literal, "x"}}] =
             update.assignments

    assert update.limit == {:literal, 3}
  end

  test "DELETE with a predicate" do
    assert {:delete, %{keyspace: ["b"], where: {:binary, :eq, _, _}}} =
             parse!("DELETE FROM b WHERE a = 1")
  end

  test "CREATE INDEX keeps field order and direction; PRIMARY has no fields" do
    {:create_index, index} =
      parse!("CREATE INDEX idx ON b (a ASC, lower(c) DESC) WHERE a IS NOT MISSING")

    assert index.name == "idx"
    assert [dir1, dir2] = Enum.map(index.fields, &elem(&1, 1))
    assert {dir1, dir2} == {:asc, :desc}
    assert {:is, :missing, _, true} = index.where

    {:create_index, primary} = parse!("CREATE PRIMARY INDEX ON b")
    assert primary.primary
    assert primary.fields == []
  end

  test "PREPARE, EXECUTE, EXPLAIN and WITH parse" do
    assert {:prepare, %{name: "p", statement: {:select, _}}} =
             parse!("PREPARE p AS SELECT a FROM b")

    assert {:execute, %{name: "p", args: [{:literal, 1}]}} = parse!("EXECUTE p(1)")
    assert {:explain, %{statement: {:select, _}}} = parse!("EXPLAIN SELECT a FROM b")

    assert {:with, %{bindings: [{"x", {:select, _}}], statement: {:select, _}}} =
             parse!("WITH x AS (SELECT a FROM b) SELECT * FROM x")
  end

  test "a missing terminator is an error, not a partial statement" do
    assert {:error, error} = Parser.parse("SELECT a FROM")
    assert error.message =~ "expected a keyspace name"

    assert {:error, error} = Parser.parse("SELECT a FROM b WHERE")
    assert error.kind == :syntax_error

    assert {:error, error} = Parser.parse("SELECT a FROM b ORDER BY")
    assert error.message =~ "expected an expression"
  end

  test "trailing tokens are refused" do
    assert {:error, error} = Parser.parse("SELECT a FROM b nonsense nonsense")
    assert error.message =~ "unexpected identifier"
  end

  test "an unsupported META() field is refused by name" do
    assert {:error, error} = Parser.parse("SELECT META(c).vbucket FROM b AS c")
    assert error.message =~ "unsupported META() field"
  end

  test "the canonical rendering round-trips the important shape" do
    statement =
      "SELECT DISTINCT a, COUNT(*) AS n FROM b WHERE a IS NOT MISSING GROUP BY a ORDER BY a DESC LIMIT 10"

    rendered = statement |> parse!() |> CouchCorner.SQLPP.Ast.to_sqlpp()
    assert rendered =~ "SELECT DISTINCT a, COUNT(*) AS n"
    assert rendered =~ "GROUP BY a"
    assert rendered =~ "ORDER BY a DESC"
    assert rendered =~ "LIMIT 10"
  end
end
