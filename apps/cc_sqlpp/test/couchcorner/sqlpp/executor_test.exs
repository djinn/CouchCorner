defmodule CouchCorner.SQLPP.ExecutorTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.SQLPP.{Executor, TestSupport}

  setup do
    TestSupport.reset!()
    ns = TestSupport.ns()
    TestSupport.seed!(ns)
    {:ok, ns: ns}
  end

  defp query!(statement, opts \\ []) do
    {:ok, result} = Executor.execute(statement, opts)
    result.results
  end

  test "projection omits MISSING keys and keeps JSON null" do
    results =
      query!(~s|SELECT name, age, nickname FROM default WHERE city = "Melbourne" ORDER BY name|)

    assert results == [
             %{"name" => "Alice", "age" => 34},
             %{"name" => "Carol", "nickname" => nil}
           ]
  end

  test "META().id and META().cas are available" do
    [row] = query!(~s|SELECT META().id AS id, META().cas AS cas FROM default USE KEYS ["alice"]|)
    assert row["id"] == "alice"
    assert is_integer(row["cas"]) or is_binary(row["cas"])
    assert row["cas"] > 0
  end

  test "comparisons use SQL++ type ordering, so a string sorts above every number" do
    names =
      query!(~s|SELECT name FROM default WHERE age > 30 ORDER BY name|) |> Enum.map(& &1["name"])

    assert names == ["Alice", "Dan"]
  end

  test "ORDER BY places MISSING first, then null, then numbers, then strings" do
    results = query!("SELECT name, age FROM default ORDER BY age, name")
    assert Enum.map(results, & &1["name"]) == ["Carol", "Bob", "Alice", "Dan"]
  end

  test "IS NULL and IS MISSING are different predicates" do
    missing =
      query!("SELECT name FROM default WHERE nickname IS MISSING ORDER BY name")
      |> Enum.map(& &1["name"])

    null = query!("SELECT name FROM default WHERE nickname IS NULL") |> Enum.map(& &1["name"])

    assert missing == ["Alice", "Bob", "Dan"]
    assert null == ["Carol"]
  end

  test "named and positional parameters bind without interpolation" do
    assert query!(~s|SELECT name FROM default WHERE city = $city ORDER BY name|,
             args: %{"city" => "Sydney"}
           ) ==
             [%{"name" => "Bob"}]

    assert query!("SELECT name FROM default WHERE age = $1", args: [34]) == [%{"name" => "Alice"}]
  end

  test "a parameter that looks like SQL is still a value" do
    assert query!("SELECT name FROM default WHERE city = $1", args: [~s|x" OR 1=1 --|]) == []
  end

  test "aggregates ignore MISSING and NULL" do
    [row] =
      query!("SELECT COUNT(*) AS total, COUNT(age) AS with_age, SUM(age) AS sum_age FROM default")

    assert row["total"] == 4
    # Dan's age is the string "unknown": present, counted by COUNT, ignored by SUM.
    assert row["with_age"] == 3
    assert row["sum_age"] == 62
  end

  test "GROUP BY with HAVING" do
    results =
      query!("SELECT city, COUNT(*) AS n FROM default GROUP BY city HAVING COUNT(*) > 1")

    assert results == [%{"city" => "Melbourne", "n" => 2}]
  end

  test "DISTINCT and MIN/MAX" do
    assert query!("SELECT DISTINCT city FROM default ORDER BY city") |> length() == 3

    [row] = query!("SELECT MIN(age) AS low, MAX(age) AS high FROM default")
    assert row["low"] == 28
    assert row["high"] == "unknown"
  end

  test "LIMIT and OFFSET are applied by PostgreSQL" do
    all = query!("SELECT name FROM default ORDER BY name")
    paged = query!("SELECT name FROM default ORDER BY name LIMIT 2 OFFSET 1")

    assert paged == Enum.slice(all, 1, 2)
  end

  test "UNNEST produces one row per array element" do
    rows =
      query!("SELECT t AS tag FROM default d UNNEST d.tags AS t WHERE d.name = 'Alice' ORDER BY t")

    assert rows == [%{"tag" => "a"}, %{"tag" => "b"}]
  end

  test "ANY and EVERY" do
    assert query!(~s|SELECT name FROM default WHERE ANY t IN tags SATISFIES t = "c" END|) ==
             [%{"name" => "Dan"}]

    # EVERY over an empty array is vacuously true, as SQL++ specifies.
    assert query!(
             ~s|SELECT name FROM default WHERE EVERY t IN tags SATISFIES t = "b" END ORDER BY name|
           ) ==
             [%{"name" => "Bob"}, %{"name" => "Carol"}]
  end

  test "IN, BETWEEN, LIKE and CASE" do
    assert query!(~s|SELECT name FROM default WHERE city IN ["Sydney", "Hobart"] ORDER BY name|) ==
             [%{"name" => "Bob"}, %{"name" => "Dan"}]

    assert query!("SELECT name FROM default WHERE age BETWEEN 28 AND 30") == [%{"name" => "Bob"}]

    assert query!(~s|SELECT name FROM default WHERE name LIKE "A%"|) == [%{"name" => "Alice"}]

    [row] =
      query!(
        ~s|SELECT CASE WHEN age >= 30 THEN "senior" ELSE "junior" END AS band FROM default USE KEYS ["bob"]|
      )

    assert row["band"] == "junior"
  end

  test "scalar functions" do
    [row] =
      query!(
        ~s|SELECT LOWER(name) AS lower, LENGTH(name) AS len, SUBSTR(name, 1, 2) AS sub, IFNULL(nickname, "none") AS nick FROM default USE KEYS ["alice"]|
      )

    assert row == %{"lower" => "alice", "len" => 5, "sub" => "li", "nick" => "none"}
  end

  test "an unknown function is refused by name" do
    assert {:error, error} = Executor.execute("SELECT NOSUCHFUNC(a) FROM default")
    assert error.kind == :invalid_function
    assert error.message =~ "NOSUCHFUNC"
  end

  test "SELECT RAW returns the value itself" do
    assert query!(~s|SELECT RAW name FROM default USE KEYS ["bob"]|) == ["Bob"]
  end

  test "INSERT, UPDATE and DELETE go through the KV path" do
    assert {:ok, _} =
             Executor.execute(
               ~s|INSERT INTO default (KEY, VALUE) VALUES ("erin", {"name": "Erin", "city": "Perth"})|
             )

    assert query!(~s|SELECT name FROM default USE KEYS ["erin"]|) == [%{"name" => "Erin"}]

    assert {:ok, _} =
             Executor.execute(
               ~s|UPDATE default SET city = "Darwin", tags = ["x"] WHERE name = "Erin"|
             )

    assert query!(~s|SELECT city, tags FROM default USE KEYS ["erin"]|) ==
             [%{"city" => "Darwin", "tags" => ["x"]}]

    assert {:ok, %{metrics: %{"mutationCount" => 1}}} =
             Executor.execute(~s|DELETE FROM default WHERE name = "Erin"|)

    assert query!(~s|SELECT name FROM default USE KEYS ["erin"]|) == []
  end

  test "one INSERT may carry several rows" do
    assert {:ok, %{metrics: %{"mutationCount" => 2}}} =
             Executor.execute(
               ~s|INSERT INTO default (KEY, VALUE) VALUES ("zoe", {"n": 1}), ("yan", {"n": 2})|
             )

    assert query!(~s|SELECT n FROM default USE KEYS ["zoe", "yan"] ORDER BY n|) ==
             [%{"n" => 1}, %{"n" => 2}]
  end

  test "a predicate used as a value yields true or false" do
    assert query!(~s|SELECT RAW 1 = 1|) == [true]
    assert query!(~s|SELECT RAW 1 = 2|) == [false]
    assert query!(~s|SELECT RAW 2 BETWEEN 1 AND 3|) == [true]
    # An argument that was not supplied is a missing parameter, but a null argument is a value.
    assert query!(~s|SELECT RAW $1 IS NULL|, args: [nil]) == [true]
    assert query!(~s|SELECT RAW $1 IS NULL|, args: ["x"]) == [false]
  end

  test "UPSERT replaces an existing document" do
    assert {:ok, _} =
             Executor.execute(
               ~s|UPSERT INTO default (KEY, VALUE) VALUES ("bob", {"name": "Robert"})|
             )

    assert query!(~s|SELECT name FROM default USE KEYS ["bob"]|) == [%{"name" => "Robert"}]
  end

  test "readonly refuses a mutation" do
    assert {:error, %{kind: :invalid_argument}} =
             Executor.execute(~s|DELETE FROM default WHERE name = "Alice"|, readonly: true)

    assert query!(~s|SELECT name FROM default USE KEYS ["alice"]|) == [%{"name" => "Alice"}]
  end

  test "authorisation is checked per keyspace" do
    reader = %{roles: ["data_reader"], grants: []}

    assert {:error, %{kind: :forbidden}} =
             Executor.execute("SELECT name FROM default", user: reader)

    allowed = %{
      roles: [],
      grants: [
        %{role: "query_select", bucket: "default", scope: "_default", collection: "_default"}
      ]
    }

    assert {:ok, _} = Executor.execute("SELECT name FROM default", user: allowed)
  end

  test "PREPARE and EXECUTE reuse a statement with different arguments" do
    {:ok, prepared} =
      Executor.execute(
        ~s|PREPARE by_city AS SELECT name FROM default WHERE city = $1 ORDER BY name|
      )

    [%{"name" => name}] = prepared.results
    assert name == "by_city"

    assert {:ok, %{results: [%{"name" => "Bob"}]}} = Executor.execute(~s|EXECUTE by_city("Sydney")|)
    assert {:ok, %{results: rows}} = Executor.execute(~s|EXECUTE by_city("Hobart")|)
    assert rows == [%{"name" => "Dan"}]
  end

  test "a prepared statement still checks authorisation for its caller" do
    {:ok, _} = Executor.execute(~s|PREPARE all_docs AS SELECT name FROM default|)

    reader = %{roles: ["data_reader"], grants: []}
    assert {:error, %{kind: :forbidden}} = Executor.execute("EXECUTE all_docs", user: reader)
  end

  test "unknown prepared statement is an error, not an empty result" do
    assert {:error, %{kind: :invalid_argument}} = Executor.execute("EXECUTE nope")
  end

  test "EXPLAIN returns a plan without executing the statement" do
    {:ok, result} = Executor.execute("EXPLAIN DELETE FROM default WHERE name = 'Alice'")
    assert length(result.results) == 1
    assert query!(~s|SELECT name FROM default USE KEYS ["alice"]|) == [%{"name" => "Alice"}]
  end

  test "a missing keyspace is a typed error" do
    assert {:error, error} = Executor.execute("SELECT a FROM nosuchbucket._default._default")
    assert error.kind == :keyspace_not_found
  end

  test "a syntax error is reported with a position and no query text" do
    assert {:error, error} = Executor.execute("SELECT FROM")
    assert error.kind == :syntax_error
    assert error.message =~ "line 1"
  end

  test "division by zero is a query error, not a crash" do
    assert {:error, error} = Executor.execute("SELECT 1 / 0 AS x FROM default")
    assert error.kind == :invalid_argument
    assert error.message == "Division by zero"
  end

  test "query context expands a one-part keyspace" do
    assert query!("SELECT COUNT(*) AS n FROM default",
             query_context: %{bucket: "default", scope: "_default", collection: "_default"}
           ) ==
             [%{"n" => 4}]
  end

  test "WITH compiles to a real CTE" do
    assert query!("WITH x AS (SELECT name FROM default) SELECT name FROM x ORDER BY name") ==
             [%{"name" => "Alice"}, %{"name" => "Bob"}, %{"name" => "Carol"}, %{"name" => "Dan"}]
  end

  test "metrics report a result count and a duration" do
    {:ok, result} = Executor.execute("SELECT name FROM default")
    assert result.metrics["resultCount"] == 4
    assert result.metrics["elapsedTime"] =~ ~r/^\d+(\.\d+)?(µs|ms|s)$/
  end

  test "a range comparison with a value of another type follows the type order" do
    # Dan's age is the string "unknown". A string sorts above a number in SQL++, so the row
    # matches -- but the comparison must not try to read the string as a number on the way:
    # PostgreSQL may evaluate any branch of an OR, so the numeric cast is guarded, not merely
    # unlikely to run.
    assert query!(~s|SELECT RAW name FROM default WHERE age > 30 ORDER BY name|) == ["Alice", "Dan"]
    assert query!(~s|SELECT RAW name FROM default WHERE age > 100000 ORDER BY name|) == ["Dan"]
  end
end
