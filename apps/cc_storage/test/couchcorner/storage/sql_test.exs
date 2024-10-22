defmodule CouchCorner.Storage.SQLTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Storage.SQL

  test "splits simple statements and ignores trailing whitespace" do
    assert SQL.split("SELECT 1; SELECT 2;") == ["SELECT 1", "SELECT 2"]
    assert SQL.split("  \n -- only a comment\n") == []
  end

  test "keeps semicolons inside strings and identifiers" do
    assert SQL.split(~s{SELECT 'a;b'; SELECT "c;d"}) == [~s{SELECT 'a;b'}, ~s{SELECT "c;d"}]
  end

  test "handles escaped quotes" do
    assert SQL.split("SELECT 'it''s; fine'; SELECT 2") == ["SELECT 'it''s; fine'", "SELECT 2"]
  end

  test "does not split inside dollar quoted function bodies" do
    script = """
    CREATE FUNCTION f() RETURNS void LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM 1;
    END;
    $$;
    SELECT 1;
    """

    assert [function, "SELECT 1"] = SQL.split(script)
    assert function =~ "END;"
  end

  test "handles tagged dollar quotes and block comments" do
    script = "/* a ; comment */ SELECT $tag$ ; $tag$; -- done\nSELECT 2"
    assert [first, "SELECT 2"] = SQL.split(script)
    assert first =~ "$tag$"
  end
end
