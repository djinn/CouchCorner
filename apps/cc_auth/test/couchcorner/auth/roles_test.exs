defmodule CouchCorner.Auth.RolesTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Auth.Roles
  alias CouchCorner.Core.Namespace

  @ns %Namespace{bucket: "prod", scope: "app", collection: "users"}
  @other_ns %Namespace{bucket: "prod", scope: "app", collection: "orders"}
  @other_bucket %Namespace{bucket: "staging", scope: "app", collection: "users"}

  defp user(roles, grants \\ []), do: %{roles: roles, grants: grants}

  defp grant(role, opts) do
    %{
      role: role,
      bucket: Keyword.get(opts, :bucket),
      scope: Keyword.get(opts, :scope),
      collection: Keyword.get(opts, :collection)
    }
  end

  test "a cluster role applies to every namespace" do
    alice = user(["data_reader"])
    assert Roles.authorised?(alice, :kv_read, @ns)
    assert Roles.authorised?(alice, :kv_read, @other_bucket)
  end

  test "roles do not grant actions outside their family" do
    reader = user(["data_reader"])
    refute Roles.authorised?(reader, :kv_write, @ns)
    refute Roles.authorised?(reader, :query_select, @ns)

    writer = user(["data_writer"])
    assert Roles.authorised?(writer, :kv_write, @ns)
    refute Roles.authorised?(writer, :kv_read, @ns)
  end

  test "cluster_admin implies the full action set" do
    admin = user(["cluster_admin"])
    for action <- Roles.actions(), do: assert(Roles.authorised?(admin, action, @ns))
  end

  test "bucket_admin is confined to its bucket" do
    admin = user([], [grant("bucket_admin", bucket: "prod")])
    assert Roles.authorised?(admin, :kv_read, @ns)
    assert Roles.authorised?(admin, :query_update, @other_ns)
    assert Roles.authorised?(admin, :bucket_admin, @ns)
    refute Roles.authorised?(admin, :kv_read, @other_bucket)
  end

  test "a collection grant does not leak to a sibling collection" do
    reader = user([], [grant("data_reader", bucket: "prod", scope: "app", collection: "users")])
    assert Roles.authorised?(reader, :kv_read, @ns)
    refute Roles.authorised?(reader, :kv_read, @other_ns)
    refute Roles.authorised?(reader, :kv_write, @ns)
  end

  test "a scope grant covers every collection in the scope" do
    reader = user([], [grant("data_reader", bucket: "prod", scope: "app")])
    assert Roles.authorised?(reader, :kv_read, @ns)
    assert Roles.authorised?(reader, :kv_read, @other_ns)
    refute Roles.authorised?(reader, :kv_read, @other_bucket)
  end

  test "read_only_admin reads but cannot write" do
    admin = user(["read_only_admin"])
    assert Roles.authorised?(admin, :kv_read, @ns)
    assert Roles.authorised?(admin, :query_select, @ns)
    refute Roles.authorised?(admin, :kv_write, @ns)
    refute Roles.authorised?(admin, :cluster_admin, @ns)
  end

  test "an empty grant list authorises nothing" do
    assert Roles.authorised?(user([]), :kv_read, @ns) == false
    assert Roles.authorised?(user([], []), :kv_read, @ns) == false
  end

  test "check returns a typed forbidden error without naming the grant" do
    assert {:error, %{kind: :forbidden, status: :eaccess}} =
             Roles.check(user(["data_reader"]), :kv_write, @ns)
  end

  test "check_admin requires a cluster-level role, not a bucket grant" do
    assert :ok = Roles.check_admin(user(["cluster_admin"]), :security_admin)
    assert :ok = Roles.check_admin(user(["security_admin"]), :security_admin)

    assert {:error, %{kind: :forbidden}} =
             Roles.check_admin(user([], [grant("bucket_admin", bucket: "prod")]), :security_admin)
  end

  test "resource matching treats nil scope and collection as wildcards" do
    ns = %Namespace{bucket: "prod", scope: nil, collection: nil}
    reader = user([], [grant("data_reader", bucket: "prod")])
    assert Roles.authorised?(reader, :kv_read, ns)
  end

  test "role validation rejects unknown names and non-lists" do
    assert {:ok, ["data_reader", "bucket_admin"]} =
             Roles.validate_roles(["data_reader", "bucket_admin"])

    assert {:error, %{kind: :invalid_argument}} = Roles.validate_roles(["root"])
    assert {:error, %{kind: :invalid_argument}} = Roles.validate_roles("data_reader")
  end

  test "every direct action is a known action" do
    for role <- Roles.roles() do
      for action <- MapSet.to_list(Roles.expand(role)) do
        assert action in Roles.actions(), "#{role} implies unknown action #{inspect(action)}"
      end
    end
  end

  test "expansion is closed over the action set" do
    for role <- Roles.roles() do
      expanded = Roles.expand(role)
      assert Enum.all?(expanded, &(&1 in Roles.actions()))
      assert expanded == Roles.expand(role)
    end

    assert Roles.expand("cluster_admin") == MapSet.new(Roles.actions())
  end
end
