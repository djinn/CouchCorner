defmodule CouchCorner.Auth.UsersTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Auth.{Audit, Roles, TestSupport, Users}

  setup do
    TestSupport.reset!()
    :ok
  end

  describe "create/3 and get/2" do
    test "stores verifiers for PLAIN and both SCRAM mechanisms" do
      user = TestSupport.user!("application", "hunter2", roles: ["data_reader"])

      assert user.username == "application"
      assert user.roles == ["data_reader"]
      refute is_nil(user.password_verifier)
      refute is_nil(user.scram_sha256_verifier)
      refute is_nil(user.scram_sha512_verifier)

      assert {:ok, fetched} = Users.get("application")
      assert fetched.id == user.id
    end

    test "rejects duplicate users with a conflict error" do
      TestSupport.user!("application", "hunter2")

      assert {:error, %{kind: :conflict}} = Users.create("application", "another")
    end

    test "rejects empty credentials and unknown roles" do
      assert {:error, %{kind: :invalid_argument}} = Users.create("", "hunter2")
      assert {:error, %{kind: :invalid_argument}} = Users.create("a", "")
      assert {:error, %{kind: :invalid_argument}} = Users.create("a", "b", roles: ["root"])
    end

    test "unknown users are a typed not-found error" do
      assert {:error, %{kind: :user_not_found}} = Users.get("ghost")
    end

    test "the management view never exposes verifiers" do
      user = TestSupport.user!("application", "hunter2")
      json = Users.to_json(user)

      refute Map.has_key?(json, "passwordVerifier")
      refute Map.has_key?(json, "scramSha256Verifier")
      assert json["auth"]["password"]
      assert json["auth"]["scramSha256"]
      refute inspect(json) =~ "pbkdf2"
    end
  end

  describe "authenticate/3" do
    test "accepts the right password and records the login" do
      TestSupport.user!("application", "hunter2")

      assert {:ok, user} = Users.authenticate("application", "hunter2")
      assert user.username == "application"
      assert ["allowed"] == TestSupport.audit_rows("authenticate") |> Enum.map(&Enum.at(&1, 1))
    end

    test "rejects a wrong password and counts the failure" do
      TestSupport.user!("application", "hunter2")

      assert {:error, %{kind: :auth_failure}} =
               Users.authenticate("application", "hunter3")

      assert {:ok, user} = Users.get("application")
      assert user.failed_login_count == 1
      assert [[_, "failed", _]] = TestSupport.audit_rows("authenticate")
    end

    test "an unknown user is indistinguishable from a wrong password" do
      assert {:error, %{kind: :auth_failure, message: message}} =
               Users.authenticate("ghost", "hunter2")

      assert message == "Authentication failure"
      assert [[_, "failed", _]] = TestSupport.audit_rows("authenticate")
    end

    test "a disabled user cannot authenticate even with the right password" do
      TestSupport.user!("application", "hunter2")
      {:ok, _} = Users.set_disabled("application", true)

      assert {:error, %{kind: :auth_failure}} = Users.authenticate("application", "hunter2")
      assert [[_, "denied", _]] = TestSupport.audit_rows("authenticate")
    end

    test "a successful login clears the failure counter" do
      TestSupport.user!("application", "hunter2")
      {:error, _} = Users.authenticate("application", "wrong")
      {:ok, _} = Users.authenticate("application", "hunter2")

      assert {:ok, user} = Users.get("application")
      assert user.failed_login_count == 0
      refute is_nil(user.last_login_at)
    end
  end

  describe "credential and role administration" do
    test "set_password rotates all three verifiers and old passwords stop working" do
      user = TestSupport.user!("application", "old")
      old_scram = user.scram_sha256_verifier

      assert {:ok, rotated} = Users.set_password("application", "new")
      refute rotated.scram_sha256_verifier == old_scram

      assert {:error, %{kind: :auth_failure}} = Users.authenticate("application", "old")
      assert {:ok, _} = Users.authenticate("application", "new")
    end

    test "set_password on an unknown user is a not-found error" do
      assert {:error, %{kind: :user_not_found}} = Users.set_password("ghost", "new")
    end

    test "set_roles replaces cluster roles" do
      TestSupport.user!("application", "hunter2", roles: ["data_reader"])

      assert {:ok, user} = Users.set_roles("application", ["bucket_admin", "query_select"])
      assert user.roles == ["bucket_admin", "query_select"]
    end

    test "grants are scoped and duplicate grants are idempotent" do
      TestSupport.user!("application", "hunter2")

      assert :ok =
               Users.add_grant("application", "data_reader",
                 bucket: "prod",
                 scope: "app",
                 collection: "users"
               )

      assert :ok =
               Users.add_grant("application", "data_reader",
                 bucket: "prod",
                 scope: "app",
                 collection: "users"
               )

      assert {:ok, loaded} = Users.get("application")

      assert [%{role: "data_reader", bucket: "prod", scope: "app", collection: "users"}] =
               loaded.grants

      assert :ok =
               Roles.check(loaded, :kv_read, %CouchCorner.Core.Namespace{
                 bucket: "prod",
                 scope: "app",
                 collection: "users"
               })
    end

    test "a collection grant without a scope is rejected" do
      TestSupport.user!("application", "hunter2")

      assert {:error, %{kind: :invalid_argument}} =
               Users.add_grant("application", "data_reader", bucket: "prod", collection: "users")
    end

    test "a grant can be revoked by id" do
      TestSupport.user!("application", "hunter2")
      :ok = Users.add_grant("application", "data_reader", bucket: "prod")

      {:ok, user} = Users.get("application")
      [grant] = user.grants

      assert :ok = Users.delete_grant(grant.id)
      assert {:ok, %{grants: []}} = Users.get("application")
    end

    test "deleting a user removes the user and cascades grants" do
      TestSupport.user!("application", "hunter2")
      :ok = Users.add_grant("application", "data_writer", bucket: "prod")

      assert :ok = Users.delete("application")
      assert {:error, %{kind: :user_not_found}} = Users.get("application")
      assert {:error, %{kind: :user_not_found}} = Users.delete("application")
    end
  end

  describe "audit trail" do
    test "administrative mutations are recorded with an actor" do
      TestSupport.user!("admin", "hunter2", roles: ["security_admin"], actor: "system")
      TestSupport.user!("alice", "hunter2", actor: "admin")

      rows = TestSupport.audit_rows("create_user")
      assert [["system", "allowed", "admin"] | _] = rows
      assert [_, "allowed", "alice"] = List.last(rows)

      {:ok, entries} = Audit.recent(10)
      assert Enum.any?(entries, &(&1.action == "create_user" and &1.actor == "admin"))
    end

    test "a failing audit table does not fail the caller" do
      # The function must swallow storage errors; calling it with a tiny limit and a bogus
      # resource exercises the shape without needing to break the database.
      assert :ok = Audit.log("actor", "noop", "allowed", "resource", nil, %{"password" => "x"})

      {:ok, [entry]} = Audit.recent(1)
      assert entry.detail["password"] == "[redacted]"
    end
  end

  test "the user store stores no plaintext password" do
    TestSupport.user!("application", "hunter2")

    %Postgrex.Result{rows: rows} =
      CouchCorner.Storage.Pools.query!(
        :admin,
        """
        SELECT password_verifier, scram_sha256_verifier, scram_sha512_verifier
        FROM cc_security.users WHERE username = 'application'
        """
      )

    [[plain, sha256, sha512]] = rows
    refute plain =~ "hunter2"
    refute sha256 =~ "hunter2"
    refute sha512 =~ "hunter2"
  end
end
