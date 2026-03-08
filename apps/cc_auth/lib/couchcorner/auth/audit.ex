# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Audit do
  @moduledoc """
  Audit trail for authentication and administrative changes (specification §16.3, §17).

  `log/6` never raises and never blocks a request on an audit failure. That is a deliberate
  trade-off: an audit table that can take the management API down becomes an audit table that
  operators disable. The failure is logged at error level instead, which is a signal the
  monitoring stack already watches.

  Nothing here accepts a credential. Callers pass a detail map; the detail map is stored as
  JSONB. `detail` goes through `CouchCorner.Core.Error.Redact` like any other map, so a caller
  that accidentally passes a `password` key still does not put it on disk.
  """

  alias CouchCorner.Core.Error.Redact
  alias CouchCorner.Storage.Pools

  require Logger

  @outcomes ["allowed", "denied", "failed"]

  @doc """
  Record an audit entry. `actor` may be `nil` for unauthenticated attempts; `resource` is a
  human-readable name, never a surrogate id alone.
  """
  @spec log(String.t() | nil, String.t(), String.t(), String.t() | nil, String.t() | nil, map()) ::
          :ok
  def log(actor, action, outcome, resource, remote, detail) when is_map(detail) do
    outcome = if outcome in @outcomes, do: outcome, else: "failed"

    case Pools.query(
           :admin,
           """
           INSERT INTO cc_security.audit_log (actor, action, outcome, resource, remote, detail)
           VALUES ($1, $2, $3, $4, $5, $6)
           """,
           [actor, action, outcome, resource, remote, Redact.term(detail)]
         ) do
      {:ok, _} -> :ok
      {:error, error} -> log_failure(action, error)
    end
  rescue
    exception -> log_failure(action, exception)
  end

  def log(actor, action, outcome, resource, remote, _detail) do
    log(actor, action, outcome, resource, remote, %{})
  end

  @doc "Most recent entries, newest first. Bounded by `limit`."
  @spec recent(pos_integer(), atom()) :: {:ok, [map()]} | {:error, term()}
  def recent(limit \\ 50, pool \\ :admin) when is_integer(limit) and limit > 0 do
    case Pools.query(
           pool,
           """
           SELECT at, actor, action, outcome, resource, remote, detail
           FROM cc_security.audit_log
           ORDER BY id DESC
           LIMIT $1
           """,
           [limit]
         ) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [at, actor, action, outcome, resource, remote, detail] ->
           %{
             at: at,
             actor: actor,
             action: action,
             outcome: outcome,
             resource: resource,
             remote: remote,
             detail: detail
           }
         end)}

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Entries for one actor, newest first."
  @spec for_actor(String.t(), pos_integer(), atom()) :: {:ok, [map()]} | {:error, term()}
  def for_actor(actor, limit \\ 50, pool \\ :admin) when is_binary(actor) do
    case Pools.query(
           pool,
           """
           SELECT at, actor, action, outcome, resource, remote, detail
           FROM cc_security.audit_log
           WHERE actor = $1
           ORDER BY id DESC
           LIMIT $2
           """,
           [actor, limit]
         ) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        {:ok,
         Enum.map(rows, fn [at, actor, action, outcome, resource, remote, detail] ->
           %{
             at: at,
             actor: actor,
             action: action,
             outcome: outcome,
             resource: resource,
             remote: remote,
             detail: detail
           }
         end)}

      {:error, error} ->
        {:error, error}
    end
  end

  defp log_failure(action, error) do
    Logger.error("audit log write failed for #{action}: #{inspect(error, limit: 5)}")
    :ok
  end
end
