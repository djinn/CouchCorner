defmodule CouchCorner.KV.SubdocTest do
  use ExUnit.Case, async: true

  alias CouchCorner.KV.Subdoc
  alias CouchCorner.KV.Subdoc.Path

  @doc_json %{
    "user" => %{"name" => "Ada", "roles" => ["admin", "dev"]},
    "items" => [%{"sku" => "a"}, %{"sku" => "b"}],
    "count" => 3
  }

  describe "path parsing" do
    test "parses fields and positions" do
      assert {:ok, [{:field, "a"}, {:field, "b"}, {:index, 0}, {:field, "c"}]} =
               Path.parse("a.b[0].c")

      assert {:ok, [{:index, 0}, {:index, 1}]} = Path.parse("[0][1]")
      assert {:ok, []} = Path.parse("")
    end

    test "quoted fields may contain dots and brackets" do
      assert {:ok, [{:field, "a.b"}, {:field, "c[0]"}]} = Path.parse("`a.b`.`c[0]`")
      assert {:ok, [{:field, "with`tick"}]} = Path.parse("`with\\`tick`")
    end

    test "malformed paths are rejected rather than reinterpreted" do
      for path <- ["a..b", ".a", "a.", "a[x]", "a[-1]", "a[0]b", "`unterminated", "a]", "a[0"] do
        assert {:error, :subdoc_path_invalid} = Path.parse(path), path
      end
    end

    test "render round-trips a parsed path" do
      for path <- ["a.b[0].c", "`a.b`.c", "[0].id"] do
        {:ok, parsed} = Path.parse(path)
        assert {:ok, ^parsed} = Path.parse(Path.render(parsed))
      end
    end
  end

  describe "lookups" do
    test "get returns the value at a nested path" do
      assert [{:ok, "Ada"}] = Subdoc.lookup(@doc_json, [%{op: :get, path: "user.name"}])
      assert [{:ok, %{"sku" => "b"}}] = Subdoc.lookup(@doc_json, [%{op: :get, path: "items[1]"}])
      assert [{:ok, @doc_json}] = Subdoc.lookup(@doc_json, [%{op: :get, path: ""}])
    end

    test "missing paths and type mismatches are path errors" do
      assert [{:error, :subdoc_path_not_found}] =
               Subdoc.lookup(@doc_json, [%{op: :get, path: "user.email"}])

      assert [{:error, :subdoc_path_not_found}] =
               Subdoc.lookup(@doc_json, [%{op: :get, path: "user.name.first"}])

      assert [{:error, :subdoc_path_not_found}] =
               Subdoc.lookup(@doc_json, [%{op: :get, path: "items[9]"}])
    end

    test "exists reports presence without a value" do
      assert [{:ok, nil}] = Subdoc.lookup(@doc_json, [%{op: :exists, path: "user.name"}])

      assert [{:error, :subdoc_path_not_found}] =
               Subdoc.lookup(@doc_json, [%{op: :exists, path: "user.email"}])
    end

    test "get_count counts dictionary entries and array elements" do
      assert [{:ok, 2}] = Subdoc.lookup(@doc_json, [%{op: :get_count, path: "user"}])
      assert [{:ok, 2}] = Subdoc.lookup(@doc_json, [%{op: :get_count, path: "items"}])

      assert [{:error, :subdoc_path_mismatch}] =
               Subdoc.lookup(@doc_json, [%{op: :get_count, path: "count"}])
    end

    test "a multi-lookup reports one result per path" do
      results =
        Subdoc.lookup(@doc_json, [
          %{op: :get, path: "user.name"},
          %{op: :get, path: "missing"},
          %{op: :exists, path: "items"}
        ])

      assert [{:ok, "Ada"}, {:error, :subdoc_path_not_found}, {:ok, nil}] = results
    end

    test "unknown lookups are rejected as a combination error" do
      assert [{:error, :subdoc_invalid_combo}] =
               Subdoc.lookup(@doc_json, [%{op: :dict_upsert, path: "x"}])
    end
  end

  describe "dictionary mutations" do
    test "dict_add creates a missing entry and refuses an existing one" do
      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{op: :dict_add, path: "user.email", value: "a@b"})

      assert updated["user"]["email"] == "a@b"

      assert {:error, :subdoc_path_exists} =
               Subdoc.mutate_one(@doc_json, %{op: :dict_add, path: "user.name", value: "Grace"})

      assert {:error, :subdoc_path_not_found} =
               Subdoc.mutate_one(@doc_json, %{op: :dict_add, path: "user.contact.email", value: "x"})
    end

    test "mkdir_p creates intermediate dictionaries but never array elements" do
      assert {:ok, updated, _} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :dict_upsert,
                 path: "user.contact.email",
                 value: "a@b",
                 flags: 0x01
               })

      assert updated["user"]["contact"] == %{"email" => "a@b"}

      assert {:error, :subdoc_path_not_found} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :dict_upsert,
                 path: "user.roles[4]",
                 value: "x",
                 flags: 0x01
               })
    end

    test "dict_upsert replaces an existing value" do
      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{op: :dict_upsert, path: "user.name", value: "Grace"})

      assert updated["user"]["name"] == "Grace"
    end

    test "replace and delete require the path to exist" do
      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{op: :replace, path: "count", value: 9})

      assert updated["count"] == 9

      assert {:error, :subdoc_path_not_found} =
               Subdoc.mutate_one(@doc_json, %{op: :replace, path: "missing", value: 1})

      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{op: :delete, path: "user.roles[1]"})

      assert updated["user"]["roles"] == ["admin"]

      assert {:error, :subdoc_path_not_found} =
               Subdoc.mutate_one(@doc_json, %{op: :delete, path: "user.email"})
    end
  end

  describe "array mutations" do
    test "push first and last" do
      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_push_last,
                 path: "user.roles",
                 value: "ops"
               })

      assert updated["user"]["roles"] == ["admin", "dev", "ops"]

      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_push_first,
                 path: "user.roles",
                 value: "root"
               })

      assert updated["user"]["roles"] == ["root", "admin", "dev"]

      assert {:error, :subdoc_path_mismatch} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_push_last,
                 path: "user.name",
                 value: "x"
               })
    end

    test "array_insert takes its position from the path" do
      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_insert,
                 path: "items[1]",
                 value: %{"sku" => "new"}
               })

      assert Enum.map(updated["items"], & &1["sku"]) == ["a", "new", "b"]

      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_insert,
                 path: "items[2]",
                 value: %{"sku" => "end"}
               })

      assert Enum.map(updated["items"], & &1["sku"]) == ["a", "b", "end"]

      assert {:error, :subdoc_invalid_path} =
               Subdoc.mutate_one(@doc_json, %{op: :array_insert, path: "items", value: 1})
    end

    test "array_add_unique rejects duplicates and non-primitive values" do
      assert {:error, :subdoc_path_exists} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_add_unique,
                 path: "user.roles",
                 value: "dev"
               })

      assert {:ok, updated, nil} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_add_unique,
                 path: "user.roles",
                 value: "ops"
               })

      assert updated["user"]["roles"] == ["admin", "dev", "ops"]

      assert {:error, :subdoc_path_mismatch} =
               Subdoc.mutate_one(@doc_json, %{
                 op: :array_add_unique,
                 path: "user.roles",
                 value: %{"not" => "primitive"}
               })
    end
  end

  describe "counter" do
    test "adds to an existing integer" do
      assert {:ok, updated, "5"} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "count", value: "2"})

      assert updated["count"] == 5
    end

    test "creates a missing final path when the parent exists" do
      assert {:ok, updated, "-3"} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "tally", value: "-3"})

      assert updated["tally"] == -3

      assert {:error, :subdoc_path_not_found} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "deep.tally", value: 1})
    end

    test "rejects a non-integer delta, zero and a non-numeric target" do
      assert {:error, :subdoc_delta_invalid} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "count", value: "0"})

      assert {:error, :subdoc_delta_invalid} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "count", value: "abc"})

      assert {:error, :subdoc_delta_invalid} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "count", value: 1.5})

      assert {:error, :subdoc_path_mismatch} =
               Subdoc.mutate_one(@doc_json, %{op: :counter, path: "user.name", value: 1})
    end

    test "reports overflow rather than wrapping" do
      doc = %{"big" => 9_223_372_036_854_775_807}

      assert {:error, :subdoc_number_too_big} =
               Subdoc.mutate_one(doc, %{op: :counter, path: "big", value: 1})
    end
  end

  describe "multi-path atomicity" do
    test "a failing operation prevents every earlier operation from being applied" do
      assert {:error, 1, :subdoc_path_not_found} =
               Subdoc.mutate(@doc_json, [
                 %{op: :dict_upsert, path: "user.name", value: "Grace"},
                 %{op: :replace, path: "missing", value: 1}
               ])

      # The input document is immutable; the engine never returns a partially applied result.
      assert @doc_json["user"]["name"] == "Ada"
    end

    test "a successful plan returns the updated document and per-operation results" do
      assert {:ok, updated, [nil, nil, "4"]} =
               Subdoc.mutate(@doc_json, [
                 %{op: :dict_upsert, path: "user.name", value: "Grace"},
                 %{op: :array_push_last, path: "user.roles", value: "ops"},
                 %{op: :counter, path: "count", value: 1}
               ])

      assert updated["user"]["name"] == "Grace"
      assert updated["user"]["roles"] == ["admin", "dev", "ops"]
      assert updated["count"] == 4
    end
  end
end
