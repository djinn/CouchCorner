# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Schema do
  @moduledoc """
  Schema migrations.

  Properties that matter more than speed:

    * a migration is applied at most once across concurrently starting gateways, enforced with a
      transaction-scoped advisory lock;
    * an applied migration's checksum is verified on every start; editing history is an error,
      not a silent difference between environments;
    * failed migrations roll back completely, because PostgreSQL DDL is transactional.

  `mix cc.migrate` and the release application both call `migrate!/1`.
  """

  require Logger

  alias CouchCorner.Storage.{Pools, SQL}

  @bootstrap [
    "CREATE SCHEMA IF NOT EXISTS cc_system",
    """
    CREATE TABLE IF NOT EXISTS cc_system.schema_migrations (
        version     TEXT PRIMARY KEY,
        checksum    TEXT NOT NULL,
        applied_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
        duration_ms INTEGER NOT NULL
    )
    """
  ]

  # Arbitrary but fixed key for `pg_advisory_xact_lock`. Changing it would allow two different
  # CouchCorner versions to migrate the same database simultaneously; do not change it.
  @lock_key 4_844_848_916_445_510_221

  @doc "Directory containing migration files."
  @spec migrations_dir() :: Path.t()
  def migrations_dir do
    Application.app_dir(:cc_storage, "priv/migrations")
  end

  @doc "Migration files in apply order."
  @spec migration_files() :: [Path.t()]
  def migration_files do
    migrations_dir()
    |> Path.join("*.sql")
    |> Path.wildcard()
    |> Enum.sort()
  end

  @doc """
  Apply all pending migrations. Returns the list of versions applied in this call (empty when
  the schema is current).
  """
  @spec migrate!(keyword()) :: [String.t()]
  def migrate!(opts \\ []) do
    url = Keyword.get_lazy(opts, :url, fn -> Application.fetch_env!(:cc_storage, :database_url) end)

    {:ok, conn} =
      Postgrex.start_link(
        CouchCorner.Storage.URL.parse(url) ++
          [
            types: CouchCorner.Storage.Types,
            timeout: :timer.minutes(5),
            show_sensitive_data_on_connection_error: false,
            parameters: [application_name: "couchcorner-migrate"]
          ]
      )

    try do
      case Postgrex.transaction(
             conn,
             fn tx ->
               Postgrex.query!(tx, "SELECT pg_advisory_xact_lock($1)", [@lock_key])
               Enum.each(@bootstrap, &Postgrex.query!(tx, &1, []))

               applied_versions = applied(tx)
               Enum.flat_map(migration_files(), &apply_file(tx, &1, applied_versions))
             end,
             timeout: :timer.minutes(10)
           ) do
        {:ok, versions} ->
          if versions != [] do
            Logger.info("applied migrations: #{Enum.join(versions, ", ")}")
          end

          maybe_add_partitions!(conn, Keyword.get(opts, :partitions))
          versions

        {:error, reason} ->
          raise "migration failed: #{inspect(reason)}"
      end
    after
      GenServer.stop(conn)
    end
  end

  defp applied(tx) do
    %Postgrex.Result{rows: rows} =
      Postgrex.query!(tx, "SELECT version, checksum FROM cc_system.schema_migrations", [])

    Map.new(rows, fn [version, checksum] -> {version, checksum} end)
  end

  defp apply_file(tx, path, applied) do
    version = Path.basename(path)
    contents = File.read!(path)
    checksum = :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)

    case Map.fetch(applied, version) do
      {:ok, ^checksum} ->
        []

      {:ok, other} ->
        raise """
        migration #{version} has changed after being applied
          recorded checksum: #{other}
          current checksum:  #{checksum}
        Migrations are immutable. Add a new migration instead of editing history.
        """

      :error ->
        started = System.monotonic_time(:millisecond)

        for statement <- SQL.split(contents) do
          Postgrex.query!(tx, statement, [], timeout: :timer.minutes(5))
        end

        duration = System.monotonic_time(:millisecond) - started

        Postgrex.query!(
          tx,
          "INSERT INTO cc_system.schema_migrations (version, checksum, duration_ms) VALUES ($1, $2, $3)",
          [version, checksum, duration]
        )

        Logger.debug("migration applied", version: version, duration_ms: duration)
        [version]
    end
  end

  @doc """
  Create document partitions up to `count`. The default layout has 16; a deployment that
  changes `storage.initial_partitions` gets the larger layout, never a smaller one (removing
  partitions would move data).
  """
  @spec maybe_add_partitions!(Postgrex.conn(), non_neg_integer() | nil) :: :ok
  def maybe_add_partitions!(_conn, nil), do: :ok

  def maybe_add_partitions!(conn, count) when is_integer(count) and count > 0 do
    Enum.each(0..(count - 1), fn i ->
      try do
        Postgrex.query!(
          conn,
          """
          CREATE TABLE IF NOT EXISTS cc_data.documents_p#{i}
          PARTITION OF cc_data.documents
          FOR VALUES WITH (MODULUS #{count}, REMAINDER #{i})
          """,
          [],
          timeout: :timer.minutes(5)
        )
      rescue
        # An existing table with a different modulus cannot be attached; that is a deployment
        # error that must be fixed explicitly rather than papered over.
        error in Postgrex.Error ->
          Logger.warning("partition p#{i} not created: #{Exception.message(error)}")
      end
    end)

    :ok
  end

  @doc "True when the schema has every migration applied."
  @spec up_to_date?() :: boolean()
  def up_to_date? do
    with {:ok, %Postgrex.Result{rows: [[count]]}} <-
           Pools.query(:admin, "SELECT count(*) FROM cc_system.schema_migrations") do
      count >= length(migration_files())
    else
      _ -> false
    end
  end
end
