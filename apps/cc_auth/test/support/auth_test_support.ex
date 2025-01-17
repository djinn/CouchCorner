defmodule CouchCorner.Auth.TestSupport do
  @moduledoc false

  alias CouchCorner.Auth.Users
  alias CouchCorner.Storage.Pools

  @doc "Clear user state between integration tests."
  def reset! do
    Pools.query!(
      :admin,
      "TRUNCATE cc_security.audit_log, cc_security.grants, cc_security.users RESTART IDENTITY"
    )
  end

  @doc "Create a user or fail the test."
  def user!(username, password, opts \\ []) do
    {:ok, user} = Users.create(username, password, opts)
    user
  end

  @doc "Audit rows for an action, oldest first."
  def audit_rows(action) do
    %Postgrex.Result{rows: rows} =
      Pools.query!(
        :admin,
        """
        SELECT actor, outcome, resource
        FROM cc_security.audit_log
        WHERE action = $1
        ORDER BY id
        """,
        [action]
      )

    rows
  end
end
