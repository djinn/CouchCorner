defmodule CouchCorner.IndexTest do
  # The index lifecycle needs PostgreSQL: a fake table would not have partitions, a planner or
  # statistics, and the invariance claim is about none of those changing the answer.
  use ExUnit.Case, async: false

  import CouchCorner.Index.TestSupport

  alias CouchCorner.Core.Error
  alias CouchCorner.Index
  alias CouchCorner.SQLPP.Executor

  setup do
    reset!()
    seed!(ns())
    :ok
  end

  test "CREATE INDEX leaves an online catalog row and a physical index" do
    assert {:ok, _} = execute!(~s|CREATE INDEX by_city ON default (city)|)

    assert {:ok, [row]} = Index.list(ns())
    assert row["name"] == "by_city"
    assert row["state"] == "online"
    assert row["is_primary"] == false
    assert row["definition"] =~ "CREATE INDEX by_city ON default._default._default"
    assert row["normalized"]["keys"] == [%{"expression" => "city", "direction" => "asc"}]
    assert row["physical"]["bytes"] > 0

    assert {:ok, %{results: []}} = execute!(~s|DROP INDEX default.by_city|)
    assert {:ok, []} = Index.list(ns())
  end

  test "results are identical before, during and after the index lifecycle" do
    statements = [
      ~s|SELECT name, city FROM default WHERE city = "Melbourne" ORDER BY name|,
      ~s|SELECT RAW name FROM default WHERE age > 30 ORDER BY name|,
      ~s|SELECT city, COUNT(*) AS n FROM default GROUP BY city ORDER BY city|,
      ~s|SELECT RAW name FROM default WHERE nickname IS NULL ORDER BY name|
    ]

    before = Enum.map(statements, &query!/1)

    assert {:ok, _} = execute!(~s|CREATE INDEX by_city ON default (city)|)
    during = Enum.map(statements, &query!/1)
    assert during == before

    # A mutation between builds must be visible through the index.
    assert {:ok, _} = execute!(~s|UPDATE default SET city = "Melbourne" WHERE name = "Bob"|)
    after_mutation = Enum.map(statements, &query!/1)
    refute after_mutation == before

    assert List.first(after_mutation) ==
             for(name <- ["Alice", "Bob", "Carol"], do: %{"name" => name, "city" => "Melbourne"})

    assert {:ok, _} = execute!(~s|DROP INDEX default.by_city|)
    after_drop = Enum.map(statements, &query!/1)
    assert after_drop == after_mutation
  end

  test "an equality predicate can use the index" do
    assert {:ok, _} = execute!(~s|CREATE INDEX by_city ON default (city)|)
    plan = explain!(~s|SELECT RAW name FROM default WHERE city = "Melbourne"|)

    # The exact comparison is a CASE expression, which no index can satisfy. The filter also
    # carries a plain equality, and that is what the planner uses. The plan names the index of
    # each partition rather than the partitioned parent, so the assertion is on the indexed
    # expression and the index condition, which is what eligibility actually means.
    assert plan =~ "Index Cond"
    assert plan =~ "body_json -> 'city'"
  end

  test "a conditional index covers only the documents its condition matches" do
    assert {:ok, _} =
             execute!(~s|CREATE INDEX melbourne_by_age ON default (age) WHERE city = "Melbourne"|)

    assert {:ok, [row]} = Index.list(ns())
    assert row["normalized"]["condition"] == "(city = 'Melbourne')"
    assert row["generated_sql"] =~ "WHERE"

    assert query!(~s|SELECT RAW name FROM default WHERE city = "Melbourne" AND age > 30|) ==
             ["Alice"]
  end

  test "a primary index is the collection's document-key access path" do
    assert {:ok, _} = execute!(~s|CREATE PRIMARY INDEX ON default|)

    assert {:ok, [row]} = Index.list(ns())
    assert row["name"] == "#primary"
    assert row["is_primary"] == true
    assert row["generated_sql"] =~ "(document_key)"
  end

  test "a duplicate name is refused rather than silently replaced" do
    assert {:ok, _} = execute!(~s|CREATE INDEX by_city ON default (city)|)

    assert {:error, %Error{kind: :index_exists}} =
             execute!(~s|CREATE INDEX by_city ON default (age)|)

    assert {:ok, [row]} = Index.list(ns())
    assert row["normalized"]["keys"] == [%{"expression" => "city", "direction" => "asc"}]
  end

  test "an index expression may not contain a parameter" do
    assert {:error, %Error{kind: :invalid_argument}} =
             execute!(~s|CREATE INDEX by_x ON default ($1)|)

    assert {:ok, []} = Index.list(ns())
  end

  test "creating an index requires the index administrator role" do
    user = %{id: 1, name: "reader", roles: ["data_reader"]}

    assert {:error, %Error{kind: :forbidden}} =
             Index.create(
               %{name: "x", keyspace: ["default"], fields: [], where: nil, primary: false},
               user: user
             )

    assert {:ok, []} = Index.list(ns())
  end

  test "an index on an unknown keyspace is a typed error" do
    assert {:error, %Error{kind: :keyspace_not_found}} =
             Index.create(
               %{name: "x", keyspace: ["no_such_bucket"], fields: [], where: nil, primary: false},
               query_context: %{}
             )
  end

  test "dropping an unknown index is index_not_found" do
    assert {:error, %Error{kind: :index_not_found}} = execute!(~s|DROP INDEX default.never_made|)
  end

  test "rebuild recreates an index from its catalog definition" do
    assert {:ok, _} = execute!(~s|CREATE INDEX by_city ON default (city)|)
    assert {:ok, [before]} = Index.list(ns())

    # Dropping only the physical index leaves the definition; a rebuild must restore both.
    assert {:ok, _} =
             CouchCorner.Storage.Pools.query(
               :admin,
               "DROP INDEX cc_data.#{before["physical_name"]}"
             )

    assert {:ok, %{}} = Index.rebuild(ns(), "by_city")

    assert {:ok, [after_rebuild]} = Index.list(ns())
    assert after_rebuild["state"] == "online"
    assert after_rebuild["physical"]["bytes"] > 0

    assert query!(~s|SELECT RAW name FROM default WHERE city = "Melbourne" ORDER BY name|) ==
             ["Alice", "Carol"]
  end

  defp execute!(statement, opts \\ []), do: Executor.execute(statement, opts)

  defp query!(statement, opts \\ []) do
    {:ok, result} = Executor.execute(statement, opts)
    result.results
  end

  defp explain!(statement) do
    {:ok, result} = Executor.execute("EXPLAIN " <> statement)
    Jason.encode!(result.results)
  end
end
