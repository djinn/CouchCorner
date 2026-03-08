# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Users do
  @moduledoc """
  User store and password authentication over `cc_security.users`.

  Three behaviours matter more than the CRUD:

    * **No user enumeration.** `authenticate/3` performs the same PBKDF2 work for an unknown
      user as for a known one, by verifying against a fixed dummy verifier. The result is always
      the catalogue's `auth_failure`, never "no such user".
    * **Failures are counted, not punished.** `failed_login_count` is incremented for operators
      and for rate-limit decisions at the caller; it does not lock the account. Couchbase does
      not lock accounts by default, and a lockout is an easy denial of service against a shared
      `application` user.
    * **Every mutation is audited.** `Audit.log/6` is best-effort: an audit failure is logged
      and swallowed. Losing an audit row is bad; failing an administrative request *because* an
      audit insert failed is worse, because it teaches operators to disable auditing.

  Verifiers are generated with one salt per user and reused across PBKDF2 and both SCRAM
  mechanisms. Sharing the salt does not weaken any of them (the salt is public in SCRAM) and it
  keeps rotation a single operation.
  """

  alias CouchCorner.Auth.{Audit, Password, Roles, Scram, User}
  alias CouchCorner.Core.Error
  alias CouchCorner.Storage.Pools

  @columns """
  id, username, display_name, password_verifier, scram_sha256_verifier,
  scram_sha512_verifier, roles, disabled, last_login_at, failed_login_count
  """

  @doc "Create a user. Options: `:roles`, `:display_name`, `:iterations`, `:actor`, `:remote`."
  @spec create(String.t(), String.t(), keyword()) :: {:ok, User.t()} | {:error, Error.t()}
  def create(username, password, opts \\ []) do
    with :ok <- validate_username(username),
         :ok <- validate_password(password),
         {:ok, roles} <- Roles.validate_roles(Keyword.get(opts, :roles, [])),
         {:ok, user} <- insert(username, password, roles, opts) do
      Audit.log(
        Keyword.get(opts, :actor, username),
        "create_user",
        "allowed",
        username,
        Keyword.get(opts, :remote),
        %{roles: roles}
      )

      {:ok, user}
    end
  end

  @doc "Fetch a user with its grants. Unknown users are a typed 404, not `nil`."
  @spec get(String.t(), atom()) :: {:ok, User.t()} | {:error, Error.t()}
  def get(username, pool \\ :admin) when is_binary(username) do
    case Pools.query(pool, "SELECT #{@columns} FROM cc_security.users WHERE username = $1", [
           username
         ]) do
      {:ok, %Postgrex.Result{rows: [row]}} ->
        user = User.from_row(row)
        {:ok, %{user | grants: grants(user.id, pool)}}

      {:ok, %Postgrex.Result{rows: []}} ->
        {:error, Error.new(:user_not_found, message: "User #{username} not found")}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Record a successful authentication. Called by password and SASL paths alike."
  @spec record_login(integer()) :: :ok
  def record_login(user_id) when is_integer(user_id) do
    Pools.query!(
      :admin,
      """
      UPDATE cc_security.users
      SET last_login_at = now(), failed_login_count = 0, updated_at = now()
      WHERE id = $1
      """,
      [user_id]
    )

    :ok
  end

  @doc "Count a failed authentication attempt."
  @spec record_failure(integer()) :: :ok
  def record_failure(user_id) when is_integer(user_id) do
    Pools.query!(
      :admin,
      """
      UPDATE cc_security.users
      SET failed_login_count = failed_login_count + 1, updated_at = now()
      WHERE id = $1
      """,
      [user_id]
    )

    :ok
  end

  @doc "List users, without verifiers. Used by the management API."
  @spec list(atom()) :: {:ok, [User.t()]} | {:error, Error.t()}
  def list(pool \\ :admin) do
    case Pools.query(pool, "SELECT #{@columns} FROM cc_security.users ORDER BY username") do
      {:ok, %Postgrex.Result{rows: rows}} ->
        {:ok, Enum.map(rows, &User.from_row/1)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc """
  Verify a password. Options: `:remote` (for the audit row) and `:audit` (defaults to true).
  """
  @spec authenticate(String.t(), String.t(), keyword()) :: {:ok, User.t()} | {:error, Error.t()}
  def authenticate(username, password, opts \\ [])
      when is_binary(username) and is_binary(password) do
    case get(username) do
      {:ok, %User{disabled: true}} ->
        burn_password(password)
        audit_auth(username, "denied", opts, %{reason: "disabled"})
        {:error, Error.new(:auth_failure)}

      {:ok, user} ->
        if Password.verify(password, user.password_verifier || dummy_verifier()) do
          record_login(user.id)
          audit_auth(username, "allowed", opts, %{})
          {:ok, user}
        else
          record_failure(user.id)
          audit_auth(username, "failed", opts, %{reason: "bad_password"})
          {:error, Error.new(:auth_failure)}
        end

      {:error, %Error{kind: :user_not_found}} ->
        burn_password(password)
        audit_auth(username, "failed", opts, %{reason: "unknown_user"})
        {:error, Error.new(:auth_failure)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Replace all credential material for a user. Returns the updated user."
  @spec set_password(String.t(), String.t(), keyword()) :: {:ok, User.t()} | {:error, Error.t()}
  def set_password(username, password, opts \\ []) do
    with :ok <- validate_password(password),
         {:ok, _} <- get(username) do
      result = update_password(username, password, opts)

      Audit.log(
        Keyword.get(opts, :actor, username),
        "set_password",
        "allowed",
        username,
        Keyword.get(opts, :remote),
        %{}
      )

      result
    end
  end

  @doc "Replace cluster-wide roles."
  @spec set_roles(String.t(), [String.t()], keyword()) :: {:ok, User.t()} | {:error, Error.t()}
  def set_roles(username, roles, opts \\ []) do
    with {:ok, roles} <- Roles.validate_roles(roles),
         {:ok, _} <- get(username) do
      case Pools.query(
             :admin,
             "UPDATE cc_security.users SET roles = $2, updated_at = now() WHERE username = $1",
             [username, roles]
           ) do
        {:ok, _} ->
          Audit.log(
            Keyword.get(opts, :actor, username),
            "set_roles",
            "allowed",
            username,
            Keyword.get(opts, :remote),
            %{roles: roles}
          )

          get(username)

        {:error, error} ->
          {:error, error}
      end
    end
  end

  @doc "Enable or disable a user. Disabled users keep their grants and credentials."
  @spec set_disabled(String.t(), boolean(), keyword()) ::
          {:ok, User.t()} | {:error, Error.t()}
  def set_disabled(username, disabled, opts \\ []) when is_boolean(disabled) do
    case Pools.query(
           :admin,
           "UPDATE cc_security.users SET disabled = $2, updated_at = now() WHERE username = $1",
           [username, disabled]
         ) do
      {:ok, %Postgrex.Result{num_rows: 1}} ->
        Audit.log(
          Keyword.get(opts, :actor, username),
          "set_disabled",
          "allowed",
          username,
          Keyword.get(opts, :remote),
          %{disabled: disabled}
        )

        get(username)

      {:ok, %Postgrex.Result{num_rows: 0}} ->
        {:error, Error.new(:user_not_found, message: "User #{username} not found")}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Delete a user. Grants cascade; audit history is retained."
  @spec delete(String.t(), keyword()) :: :ok | {:error, Error.t()}
  def delete(username, opts \\ []) do
    case Pools.query(:admin, "DELETE FROM cc_security.users WHERE username = $1", [username]) do
      {:ok, %Postgrex.Result{num_rows: 1}} ->
        Audit.log(
          Keyword.get(opts, :actor, username),
          "delete_user",
          "allowed",
          username,
          Keyword.get(opts, :remote),
          %{}
        )

        :ok

      {:ok, %Postgrex.Result{num_rows: 0}} ->
        {:error, Error.new(:user_not_found, message: "User #{username} not found")}

      {:error, error} ->
        {:error, error}
    end
  end

  # -- grants -----------------------------------------------------------------

  @doc "Add a resource-scoped grant. Options: `:bucket`, `:scope`, `:collection`, plus audit."
  @spec add_grant(String.t(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def add_grant(username, role, opts \\ []) do
    with {:ok, role} <- Roles.cast_role(role),
         {:ok, user} <- get(username) do
      bucket = Keyword.get(opts, :bucket)
      scope = Keyword.get(opts, :scope)
      collection = Keyword.get(opts, :collection)

      with :ok <- validate_grant_scope(bucket, scope, collection) do
        case Pools.query(
               :admin,
               """
               INSERT INTO cc_security.grants (user_id, role, bucket, scope, collection)
               VALUES ($1, $2, $3, $4, $5)
               ON CONFLICT (user_id, role, bucket, scope, collection) DO NOTHING
               """,
               [user.id, role, bucket, scope, collection]
             ) do
          {:ok, _} ->
            Audit.log(
              Keyword.get(opts, :actor, username),
              "add_grant",
              "allowed",
              username,
              Keyword.get(opts, :remote),
              %{role: role, bucket: bucket, scope: scope, collection: collection}
            )

            :ok

          {:error, error} ->
            {:error, error}
        end
      end
    end
  end

  @doc "Remove a grant by id."
  @spec delete_grant(integer(), keyword()) :: :ok | {:error, Error.t()}
  def delete_grant(grant_id, opts \\ []) when is_integer(grant_id) do
    case Pools.query(:admin, "DELETE FROM cc_security.grants WHERE id = $1 RETURNING role", [
           grant_id
         ]) do
      {:ok, %Postgrex.Result{rows: [[role]]}} ->
        Audit.log(Keyword.get(opts, :actor), "delete_grant", "allowed", "grant:#{grant_id}", nil, %{
          role: role
        })

        :ok

      {:ok, %Postgrex.Result{rows: []}} ->
        {:error, Error.new(:key_not_found, message: "Grant not found")}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Grants for a user id."
  @spec grants(integer(), atom()) :: [User.grant()]
  def grants(user_id, pool \\ :admin) do
    %Postgrex.Result{rows: rows} =
      Pools.query!(
        pool,
        """
        SELECT id, role, bucket, scope, collection
        FROM cc_security.grants
        WHERE user_id = $1
        ORDER BY role, bucket NULLS FIRST, scope NULLS FIRST, collection NULLS FIRST
        """,
        [user_id]
      )

    Enum.map(rows, fn [id, role, bucket, scope, collection] ->
      %{id: id, role: role, bucket: bucket, scope: scope, collection: collection}
    end)
  end

  @doc """
  A management-safe view of a user. Verifiers never leave the server, and neither do audit
  details. `:scram` reports which mechanisms have a credential, because an operator needs to
  know that after a rotation.
  """
  @spec to_json(User.t()) :: map()
  def to_json(%User{} = user) do
    %{
      "id" => user.username,
      "username" => user.username,
      "displayName" => user.display_name,
      "roles" => user.roles,
      "grants" => Enum.map(user.grants, &Map.drop(&1, [:id])),
      "disabled" => user.disabled,
      "auth" => %{
        "password" => not is_nil(user.password_verifier),
        "scramSha256" => not is_nil(user.scram_sha256_verifier),
        "scramSha512" => not is_nil(user.scram_sha512_verifier)
      },
      "lastLoginAt" => user.last_login_at,
      "failedLoginCount" => user.failed_login_count
    }
  end

  # -- internals --------------------------------------------------------------

  defp insert(username, password, roles, opts) do
    salt = :crypto.strong_rand_bytes(16)
    iterations = Keyword.get(opts, :iterations, Scram.default_iterations())

    params = [
      username,
      Keyword.get(opts, :display_name),
      Password.hash(password, salt: salt, iterations: password_iterations()),
      Scram.salt_password(password, :sha256, salt, iterations),
      Scram.salt_password(password, :sha512, salt, iterations),
      roles
    ]

    sql = """
    INSERT INTO cc_security.users
      (username, display_name, password_verifier, scram_sha256_verifier, scram_sha512_verifier, roles)
    VALUES ($1, $2, $3, $4, $5, $6)
    RETURNING #{@columns}
    """

    case Pools.query(:admin, sql, params) do
      {:ok, %Postgrex.Result{rows: [row]}} ->
        {:ok, User.from_row(row)}

      {:error, %Error{details: %{pg_code: code}}} when code in [:unique_violation, "23505"] ->
        {:error, Error.new(:conflict, message: "User #{username} already exists")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp update_password(username, password, opts) do
    salt = :crypto.strong_rand_bytes(16)
    iterations = Keyword.get(opts, :iterations, Scram.default_iterations())

    params = [
      username,
      Password.hash(password, salt: salt, iterations: password_iterations()),
      Scram.salt_password(password, :sha256, salt, iterations),
      Scram.salt_password(password, :sha512, salt, iterations)
    ]

    sql = """
    UPDATE cc_security.users
    SET password_verifier = $2,
        scram_sha256_verifier = $3,
        scram_sha512_verifier = $4,
        failed_login_count = 0,
        updated_at = now()
    WHERE username = $1
    RETURNING #{@columns}
    """

    case Pools.query(:admin, sql, params) do
      {:ok, %Postgrex.Result{rows: [row]}} ->
        {:ok, User.from_row(row)}

      {:ok, %Postgrex.Result{rows: []}} ->
        {:error, Error.new(:user_not_found, message: "User #{username} not found")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp audit_auth(username, outcome, opts, detail) do
    if Keyword.get(opts, :audit, true) do
      Audit.log(username, "authenticate", outcome, "cluster", Keyword.get(opts, :remote), detail)
    end
  end

  defp burn_password(password) do
    Password.verify(password, dummy_verifier())
  end

  # A fixed verifier for a random password, so an unknown-user attempt costs the same PBKDF2
  # work as a real one. Computed once and cached; races recompute the same value.
  defp dummy_verifier do
    case :persistent_term.get({__MODULE__, :dummy_verifier}, nil) do
      nil ->
        verifier =
          Password.hash("couchcorner-not-a-real-password",
            salt: :binary.copy(<<0x5C>>, 16),
            iterations: password_iterations()
          )

        :persistent_term.put({__MODULE__, :dummy_verifier}, verifier)
        verifier

      verifier ->
        verifier
    end
  end

  defp password_iterations do
    Application.get_env(:cc_auth, :password_iterations, Password.iterations())
  end

  defp validate_username(username) when is_binary(username) do
    cond do
      username == "" ->
        {:error, Error.new(:invalid_argument, message: "Username must not be empty")}

      byte_size(username) > 128 ->
        {:error, Error.new(:invalid_argument, message: "Username is longer than 128 bytes")}

      String.contains?(username, ["\n", "\r", "\0"]) ->
        {:error, Error.new(:invalid_argument, message: "Username contains control characters")}

      true ->
        :ok
    end
  end

  defp validate_username(_username),
    do: {:error, Error.new(:invalid_argument, message: "Username must be a string")}

  defp validate_password(password) when is_binary(password) do
    cond do
      password == "" ->
        {:error, Error.new(:invalid_argument, message: "Password must not be empty")}

      byte_size(password) > 1_024 ->
        {:error, Error.new(:invalid_argument, message: "Password is longer than 1024 bytes")}

      true ->
        :ok
    end
  end

  defp validate_password(_password),
    do: {:error, Error.new(:invalid_argument, message: "Password must be a string")}

  defp validate_grant_scope(nil, nil, nil), do: :ok

  # A scope or collection without a bucket is almost certainly a management-API bug; rejecting
  # it is better than storing a grant that can never match.
  defp validate_grant_scope(nil, _scope, _collection),
    do:
      {:error,
       Error.new(:invalid_argument, message: "A grant with a nested resource requires a bucket")}

  defp validate_grant_scope(_bucket, nil, collection) when not is_nil(collection),
    do:
      {:error, Error.new(:invalid_argument, message: "A grant with a collection requires a scope")}

  defp validate_grant_scope(_bucket, _scope, _collection), do: :ok
end
