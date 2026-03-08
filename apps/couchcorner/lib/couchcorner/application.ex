# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Application do
  @moduledoc """
  The release application: the supervision tree a deployment starts.

  Everything a gateway needs is here and nothing else is:

    * the PostgreSQL pools, the CAS allocator, authentication state and the topology cache;
    * the listeners that the configuration says should exist, and no others;
    * optional schema migration and first administrator seeding, for single-container
      deployments where there is no separate operator step.

  Listener selection is explicit rather than "start everything and hope". A TLS listener is
  started only when a certificate and key are configured; a plaintext listener only when
  `CC_ALLOW_PLAINTEXT` is true. If neither is available for KV, the application refuses to
  start instead of coming up unreachable, because a gateway that cannot accept a connection is
  not a degraded gateway, it is a failed one.

  Migration-on-boot (`CC_AUTO_MIGRATE`) is safe under concurrency: `cc.migrate` takes a
  transaction-scoped advisory lock, so several replicas starting at once apply the schema once.
  Seeding (`CC_AUTO_SEED`) is idempotent for the same reason and never rotates an existing
  password.
  """

  use Application
  require Logger

  alias CouchCorner.Storage.{CASAllocator, Pools, Schema}

  @impl true
  def start(_type, _args) do
    if test_mode?() do
      # A unit test suite must not need a database. The release application is the thing a
      # deployment starts; under `mix test` it stays inert unless CC_START_TREE=true, and the
      # suites that do need storage start the pools they need.
      Supervisor.start_link([], strategy: :one_for_one, name: CouchCorner.Supervisor)
    else
      start_tree()
    end
  end

  # Order matters here, and the order is a deployment promise:
  #
  #   storage and supervisors -> seeding -> listeners
  #
  # A listener that is bound before the administrator exists accepts a connection, answers 401
  # and looks broken to whoever is watching a first boot. Binding last means the health probe
  # only turns green when the gateway can actually serve the credential the operator configured.
  defp start_tree do
    with :ok <- migrate(),
         {:ok, supervisor} <- start_supervisor() do
      case start_listeners(supervisor) do
        :ok ->
          Logger.info("CouchCorner started: #{summary()}")
          {:ok, supervisor}

        {:error, reason} ->
          Supervisor.stop(supervisor)
          {:error, reason}
      end
    end
  end

  defp start_supervisor do
    case Supervisor.start_link(children(), strategy: :one_for_one, name: CouchCorner.Supervisor) do
      {:ok, supervisor} ->
        case seed() do
          :ok ->
            {:ok, supervisor}

          {:error, reason} ->
            Supervisor.stop(supervisor)
            {:error, reason}
        end

      error ->
        error
    end
  end

  defp start_listeners(supervisor) do
    Enum.reduce_while(listener_specs(), :ok, fn spec, :ok ->
      case Supervisor.start_child(supervisor, spec) do
        {:ok, _} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, {:listener_failed, reason}}}
      end
    end)
  end

  @doc """
  The child specifications that run before any listener is bound.

  Listeners are started separately, after seeding, by `start/2`; a supervisor restarted by the
  release's own supervision must not come back accepting connections for a user that is not
  there yet.
  """
  @spec children() :: [Supervisor.child_spec() | {module(), term()} | module()]
  def children do
    Pools.child_specs(
      url: database_url!(),
      sizes: Application.get_env(:cc_storage, :pool_sizes, %{})
    ) ++
      [
        {CASAllocator, [block_size: env_int("CC_CAS_BLOCK", 10_000)]},
        CouchCorner.Auth.Supervisor,
        CouchCorner.Topology.Supervisor
      ] ++
      expiration_specs()
  end

  # -- listeners ---------------------------------------------------------------------------

  # Physical expiry cleanup. Logical expiry does not depend on it; it exists so expired rows do
  # not accumulate. It can be disabled on a replica-style deployment that has no business
  # deleting rows.
  defp expiration_specs do
    if env_bool("CC_EXPIRATION_ENABLED", true) do
      [
        {CouchCorner.Storage.ExpirationWorker,
         [
           interval_ms: env_int("CC_EXPIRATION_INTERVAL_MS", 5_000),
           batch: env_int("CC_EXPIRATION_BATCH", 1_000)
         ]}
      ]
    else
      []
    end
  end

  defp listener_specs do
    if env_bool("CC_START_LISTENERS", true) do
      kv_specs() ++ query_specs() ++ management_specs()
    else
      []
    end
  end

  defp kv_specs do
    tls =
      if tls?() do
        [
          CouchCorner.Protocol.Listener.child_spec(
            ref: :cc_kv_tls,
            tls: true,
            port: env_int("CC_KV_PORT", 11_207),
            ip: bind_address(),
            certfile: tls_certfile(),
            keyfile: tls_keyfile(),
            num_acceptors: env_int("CC_ACCEPTORS", 10),
            max_connections: env_int("CC_MAX_CONNECTIONS", 10_000),
            max_frame_bytes: env_int("CC_MAX_FRAME_BYTES", 33_554_432)
          )
        ]
      else
        []
      end

    plaintext =
      if plaintext?() do
        [
          CouchCorner.Protocol.Listener.child_spec(
            ref: :cc_kv_plaintext,
            port: env_int("CC_KV_PLAINTEXT_PORT", 11_210),
            ip: bind_address(),
            num_acceptors: env_int("CC_ACCEPTORS", 10),
            max_connections: env_int("CC_MAX_CONNECTIONS", 10_000),
            max_frame_bytes: env_int("CC_MAX_FRAME_BYTES", 33_554_432)
          )
        ]
      else
        []
      end

    if tls == [] and plaintext == [] and production?() do
      raise """
      No KV transport is enabled. Either configure TLS (CC_TLS_CERTFILE and CC_TLS_KEYFILE) or
      set CC_ALLOW_PLAINTEXT=true for a development or trusted-network deployment.
      """
    end

    tls ++ plaintext
  end

  defp query_specs do
    tls =
      if tls?() do
        [
          CouchCorner.SQLPP.Listener.child_spec(
            ref: :cc_query_tls,
            tls: true,
            port: env_int("CC_QUERY_PORT", 18_093),
            ip: bind_address(),
            certfile: tls_certfile(),
            keyfile: tls_keyfile(),
            num_acceptors: env_int("CC_ACCEPTORS", 10)
          )
        ]
      else
        []
      end

    plaintext =
      if plaintext?() do
        [
          CouchCorner.SQLPP.Listener.child_spec(
            ref: :cc_query_plaintext,
            port: env_int("CC_QUERY_PLAINTEXT_PORT", 8_093),
            ip: bind_address(),
            num_acceptors: env_int("CC_ACCEPTORS", 10)
          )
        ]
      else
        []
      end

    tls ++ plaintext
  end

  defp management_specs do
    tls =
      if tls?() do
        [
          CouchCorner.Management.Listener.child_spec(
            ref: :cc_management_tls,
            tls: true,
            port: env_int("CC_MANAGEMENT_PORT", 18_091),
            ip: bind_address(),
            certfile: tls_certfile(),
            keyfile: tls_keyfile(),
            num_acceptors: env_int("CC_ACCEPTORS", 10)
          )
        ]
      else
        []
      end

    plaintext =
      if plaintext?() do
        [
          CouchCorner.Management.Listener.child_spec(
            ref: :cc_management_plaintext,
            port: env_int("CC_MANAGEMENT_PLAINTEXT_PORT", 8_091),
            ip: bind_address(),
            num_acceptors: env_int("CC_ACCEPTORS", 10)
          )
        ]
      else
        []
      end

    tls ++ plaintext
  end

  @doc "The listener references that were started from this configuration."
  @spec listener_refs() :: [atom()]
  def listener_refs do
    [
      :cc_kv_tls,
      :cc_kv_plaintext,
      :cc_query_tls,
      :cc_query_plaintext,
      :cc_management_tls,
      :cc_management_plaintext
    ]
    |> Enum.filter(fn ref -> bound_port(ref) != :undefined end)
  end

  @doc """
  The bound port of a listener, or `:undefined` if it was never started.

  `:ranch.get_port/1` raises for an unknown reference rather than returning `undefined`, so every
  caller that inspects a possibly-absent listener must go through this.
  """
  @spec bound_port(atom()) :: :inet.port_number() | :undefined
  def bound_port(ref) do
    :ranch.get_port(ref)
  catch
    :error, _ -> :undefined
  end

  defp summary do
    ports = Enum.map(listener_refs(), fn ref -> "#{ref}=#{bound_port(ref)}" end)

    "database=#{redact(database_url!())} listeners=[#{Enum.join(ports, ", ")}]"
  end

  defp redact(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host, port: port, path: path} when is_binary(scheme) ->
        "#{scheme}://#{host}:#{port}#{path}"

      _ ->
        "(configured)"
    end
  end

  # -- startup tasks -----------------------------------------------------------------------

  defp migrate do
    if env_bool("CC_AUTO_MIGRATE", false) do
      Logger.info("applying storage migrations")
      Schema.migrate!(url: database_url!())
      :ok
    else
      :ok
    end
  rescue
    error ->
      Logger.error("migration failed: #{Exception.message(error)}")
      {:error, {:migration_failed, Exception.message(error)}}
  end

  defp seed do
    if env_bool("CC_AUTO_SEED", false) do
      CouchCorner.Application.Seed.run()
    else
      :ok
    end
  end

  # -- configuration -----------------------------------------------------------------------

  defp database_url! do
    System.get_env("DATABASE_URL") ||
      Application.get_env(:cc_storage, :database_url) ||
      raise "DATABASE_URL is required"
  end

  defp plaintext?, do: env_bool("CC_ALLOW_PLAINTEXT", false)

  # A listener bound to loopback is unreachable from outside the host, which is exactly what a
  # container and a load balancer cannot work with, so the release binds all addresses by
  # default. A single-host install that only serves local clients can set CC_BIND_ADDRESS.
  defp bind_address do
    value = System.get_env("CC_BIND_ADDRESS") || "0.0.0.0"

    case :inet.parse_address(String.to_charlist(value)) do
      {:ok, address} ->
        address

      {:error, _} ->
        raise ArgumentError,
              "CC_BIND_ADDRESS must be an IP address, got: #{inspect(value)}"
    end
  end

  # A production release with no transport is a broken deployment and must say so. In a test
  # run the application starts before any listener exists, so the same rule would make every
  # test fail for the wrong reason.
  defp production? do
    if Code.ensure_loaded?(Mix), do: Mix.env() == :prod, else: true
  end

  defp test_mode? do
    Code.ensure_loaded?(Mix) and Mix.env() == :test and not env_bool("CC_START_TREE", false)
  end

  defp tls? do
    is_binary(tls_certfile()) and is_binary(tls_keyfile())
  end

  defp tls_certfile, do: System.get_env("CC_TLS_CERTFILE")
  defp tls_keyfile, do: System.get_env("CC_TLS_KEYFILE")

  defp env_bool(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> value in ["1", "true", "TRUE", "yes", "on"]
    end
  end

  defp env_int(name, default) do
    case System.get_env(name) do
      nil -> default
      value -> String.to_integer(value)
    end
  end
end
