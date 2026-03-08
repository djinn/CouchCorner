# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Roles do
  @moduledoc """
  Namespace-aware role resolution.

  Two sources of authority are merged:

    * the `roles` array on the user row — cluster-wide roles, with no resource attached;
    * rows in `cc_security.grants` — the same role names, scoped to a bucket, scope or
      collection by *name*.

  Resources are matched by name rather than by surrogate id, deliberately. Couchbase grants
  survive a collection being dropped and re-created under the same name; if we keyed grants on
  `collection_id`, the same sequence of management calls would silently drop permissions.

  Role implication is explicit (`@implies`). It is tempting to let `bucket_admin` imply every
  current and future action; we only imply the actions listed here, so adding a new action in a
  later release cannot silently widen existing grants. That is a denial-of-service on new
  features rather than a privilege escalation, which is the correct way round.
  """

  alias CouchCorner.Core.{Error, Namespace}

  @roles [
    "data_reader",
    "data_writer",
    "data_dcp_reader",
    "query_select",
    "query_insert",
    "query_update",
    "query_delete",
    "query_manage_index",
    "query_system_catalog",
    "bucket_admin",
    "scope_admin",
    "collection_admin",
    "cluster_admin",
    "read_only_admin",
    "security_admin",
    "migration_admin",
    "replication_admin"
  ]

  @actions [
    :kv_read,
    :kv_write,
    :dcp_read,
    :query_select,
    :query_insert,
    :query_update,
    :query_delete,
    :query_manage_index,
    :query_system_catalog,
    :bucket_admin,
    :scope_admin,
    :collection_admin,
    :cluster_admin,
    :security_admin,
    :migration_admin,
    :replication_admin
  ]

  # role => actions granted directly
  @direct %{
    "data_reader" => [:kv_read],
    "data_writer" => [:kv_write],
    "data_dcp_reader" => [:dcp_read],
    "query_select" => [:query_select],
    "query_insert" => [:query_insert],
    "query_update" => [:query_update],
    "query_delete" => [:query_delete],
    "query_manage_index" => [:query_manage_index],
    "query_system_catalog" => [:query_system_catalog],
    "bucket_admin" => [:bucket_admin],
    "scope_admin" => [:scope_admin],
    "collection_admin" => [:collection_admin],
    "cluster_admin" => [:cluster_admin],
    "read_only_admin" => [],
    "security_admin" => [:security_admin],
    "migration_admin" => [:migration_admin],
    "replication_admin" => [:replication_admin]
  }

  # role => roles implied (transitively expanded by expand/1)
  @implies %{
    "cluster_admin" => [
      "bucket_admin",
      "scope_admin",
      "collection_admin",
      "data_reader",
      "data_writer",
      "data_dcp_reader",
      "query_select",
      "query_insert",
      "query_update",
      "query_delete",
      "query_manage_index",
      "query_system_catalog",
      "security_admin",
      "migration_admin",
      "replication_admin"
    ],
    "bucket_admin" => [
      "scope_admin",
      "collection_admin",
      "data_reader",
      "data_writer",
      "data_dcp_reader",
      "query_select",
      "query_insert",
      "query_update",
      "query_delete",
      "query_manage_index",
      "query_system_catalog"
    ],
    "scope_admin" => [
      "collection_admin",
      "data_reader",
      "data_writer",
      "query_select",
      "query_insert",
      "query_update",
      "query_delete"
    ],
    "collection_admin" => ["data_reader", "data_writer"],
    "read_only_admin" => [
      "data_reader",
      "query_select",
      "query_system_catalog"
    ]
  }

  @doc "All role names accepted by the schema."
  @spec roles() :: [String.t()]
  def roles, do: @roles

  @doc "All authorisation actions understood by the gateway."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "Validate a role name from an untrusted surface (management API, SQL++ GRANT)."
  @spec cast_role(term()) :: {:ok, String.t()} | :error
  def cast_role(role) when role in @roles, do: {:ok, role}
  def cast_role(_role), do: :error

  @doc "Validate a list of roles, reporting the first unknown one."
  @spec validate_roles([term()]) :: {:ok, [String.t()]} | {:error, Error.t()}
  def validate_roles(roles) when is_list(roles) do
    Enum.reduce_while(roles, {:ok, []}, fn role, {:ok, acc} ->
      case cast_role(role) do
        {:ok, role} ->
          {:cont, {:ok, [role | acc]}}

        :error ->
          {:halt, {:error, Error.new(:invalid_argument, message: "Unknown role #{inspect(role)}")}}
      end
    end)
    |> case do
      {:ok, roles} -> {:ok, Enum.reverse(roles)}
      error -> error
    end
  end

  def validate_roles(_roles),
    do: {:error, Error.new(:invalid_argument, message: "Roles must be a list of role names")}

  @doc "Expand a role into the transitive closure of its actions."
  @spec expand(String.t()) :: MapSet.t(atom())
  def expand(role) do
    role
    |> implied_roles(MapSet.new())
    |> Enum.reduce(MapSet.new(), fn name, acc ->
      acc |> MapSet.union(MapSet.new(Map.get(@direct, name, [])))
    end)
  end

  defp implied_roles(role, seen) do
    if MapSet.member?(seen, role) do
      seen
    else
      seen = MapSet.put(seen, role)
      Enum.reduce(Map.get(@implies, role, []), seen, &implied_roles/2)
    end
  end

  @doc """
  True when a grant (a role plus optional resource names) applies to a namespace.

  A grant with no bucket is cluster-wide. A grant with a bucket but no scope covers every scope
  in that bucket, and so on. A namespace may be partial (`%Namespace{bucket: "default"}`) when
  the action is bucket-level, in which case scope/collection comparisons are skipped.
  """
  @spec applies?(map(), Namespace.t()) :: boolean()
  def applies?(%{} = grant, %Namespace{} = ns) do
    matches?(Map.get(grant, :bucket), ns.bucket, :bucket) and
      matches?(Map.get(grant, :scope), ns.scope, :scope) and
      matches?(Map.get(grant, :collection), ns.collection, :collection)
  end

  defp matches?(nil, _value, _level), do: true
  defp matches?(_grant_value, nil, _level), do: true
  defp matches?(value, value, _level), do: true
  defp matches?(_grant_value, _value, _level), do: false

  @doc """
  Authorise an action against a namespace.

  `user` is a `CouchCorner.Auth.User`; `grants` is the list loaded with it. Passing a plain map
  with `:roles` and `:grants` also works, which keeps this function usable from tests and from
  the query compiler without constructing a user record.
  """
  @spec authorised?(map(), atom(), Namespace.t()) :: boolean()
  def authorised?(user, action, %Namespace{} = ns) when action in @actions do
    cluster_roles = Map.get(user, :roles, []) |> List.wrap()

    cluster_allowed? =
      Enum.any?(cluster_roles, fn role -> MapSet.member?(expand(role), action) end)

    cluster_allowed? or
      user
      |> Map.get(:grants, [])
      |> Enum.any?(fn grant ->
        applies?(grant, ns) and MapSet.member?(expand(grant.role), action)
      end)
  end

  def authorised?(_user, _action, _ns), do: false

  @doc "Authorise or return a typed error. Denials are indistinguishable from each other."
  @spec check(map(), atom(), Namespace.t()) :: :ok | {:error, Error.t()}
  def check(user, action, ns) do
    if authorised?(user, action, ns) do
      :ok
    else
      {:error,
       Error.new(:forbidden,
         message: "User is not authorized to perform #{action} on #{Namespace.path(ns)}"
       )}
    end
  end

  @doc "Require a cluster-wide administrative role."
  @spec check_admin(map(), atom()) :: :ok | {:error, Error.t()}
  def check_admin(user, action) when action in @actions do
    roles = Map.get(user, :roles, []) |> List.wrap()

    if Enum.any?(roles, fn role -> MapSet.member?(expand(role), action) end) do
      :ok
    else
      {:error, Error.new(:forbidden, message: "Administrative role required")}
    end
  end
end
