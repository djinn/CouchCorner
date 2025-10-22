defmodule CouchCorner.SQLPP.FunctionsTest do
  use ExUnit.Case, async: true

  alias CouchCorner.SQLPP.Functions

  test "the registry is the single source for names, arities and categories" do
    all = Functions.all()

    assert Functions.names() == Enum.sort(Map.keys(all))

    for {name, spec} <- all do
      assert spec.name == name
      assert spec.category in [:string, :number, :conditional, :array, :object, :time, :aggregate]
      assert spec.priority in [:p0, :p1, :p2]
      assert is_function(spec.sql, 1)
      assert spec.arity == :variadic or is_integer(spec.arity)
    end
  end

  test "arity checks distinguish variadic functions" do
    assert Functions.supported?("COUNT", 0)
    assert Functions.supported?("COUNT", 1)
    assert Functions.supported?("SUBSTR", 2)
    assert Functions.supported?("SUBSTR", 3)
    refute Functions.supported?("LOWER", 2)
    refute Functions.supported?("NOSUCHFUNCTION", 1)
  end

  test "calls compile to JSONB-valued SQL" do
    assert Functions.compile("LOWER", ["x"]) =~ "lower"
    assert Functions.compile("SUBSTR", ["x", "1", "2"]) =~ "substr"
    assert Functions.compile("ARRAY_LENGTH", ["x"]) =~ "jsonb_array_length"
    assert Functions.compile("NOW_MILLIS", []) =~ "clock_timestamp"
  end

  test "COUNT with and without a value have different semantics" do
    assert Functions.compile("COUNT", ["*"]) =~ "count(*)"
    assert Functions.compile("COUNT", ["v"]) =~ "FILTER"
    assert Functions.compile("COUNT", ["v"]) =~ "jsonb_typeof"
  end

  test "aggregates are marked so the compiler can require grouping" do
    assert Functions.aggregate?("COUNT")
    assert Functions.aggregate?("MIN")
    refute Functions.aggregate?("LOWER")
  end

  test "MIN and MAX order using the SQL++ type order, not PostgreSQL's jsonb order" do
    sql = Functions.compile("MIN", ["v"])
    assert sql =~ "array_agg"
    assert sql =~ "jsonb_typeof"
    assert sql =~ "collate" or sql =~ "COLLATE"
    assert sql =~ "::numeric"
  end

  test "documentation is generated from the registry" do
    described = Functions.describe()
    assert length(described) == map_size(Functions.all())
    assert Enum.all?(described, &Map.has_key?(&1, :name))

    categories = Functions.by_category()
    assert "COUNT" in categories[:aggregate]
    assert "LOWER" in categories[:string]
  end

  test "a wrong arity is an argument error, not a null" do
    assert_raise ArgumentError, fn -> Functions.compile("LOWER", ["a", "b"]) end
    assert_raise KeyError, fn -> Functions.compile("NOSUCH", ["a"]) end
  end

  test "IFNULL treats a JSON null as null" do
    assert Functions.compile("IFNULL", ["a", "b"]) =~ "jsonb_typeof"
  end

  test "TOTYPE distinguishes missing, null and the concrete types" do
    sql = Functions.compile("TOTYPE", ["v"])
    assert sql =~ "'missing'"
    assert sql =~ "'null'"
    assert sql =~ "'array'"
  end
end
