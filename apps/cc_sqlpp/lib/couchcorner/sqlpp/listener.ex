# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Listener do
  @moduledoc """
  Ranch listener for the query service.

    * plaintext on `8093` for development and tests (refused by production configuration unless
      `CC_ALLOW_PLAINTEXT` is set);
    * TLS on `18093`.

  The listener owns the transport and the acceptor pool, never application state.
  """

  @doc "Ranch child specification."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    ref = Keyword.fetch!(opts, :ref)
    tls = Keyword.get(opts, :tls, false)
    transport = if tls, do: :ranch_ssl, else: :ranch_tcp

    transport_opts = %{
      socket_opts: socket_opts(opts, tls),
      num_acceptors: Keyword.get(opts, :num_acceptors, 10),
      max_connections: Keyword.get(opts, :max_connections, 5_000)
    }

    protocol_opts = [handler: Keyword.get(opts, :handler, CouchCorner.SQLPP.HTTP.Service)]

    :ranch.child_spec(
      ref,
      transport,
      transport_opts,
      CouchCorner.SQLPP.HTTP.Connection,
      protocol_opts
    )
  end

  @doc "Start a listener under its own supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Supervisor.start_link([child_spec(opts)], strategy: :one_for_one)
  end

  @doc "The bound port (useful when the requested port was 0)."
  @spec port(atom()) :: :inet.port_number()
  def port(ref), do: :ranch.get_port(ref)

  @doc "Stop the listener."
  @spec stop(atom()) :: :ok | {:error, term()}
  def stop(ref), do: :ranch.stop_listener(ref)

  defp socket_opts(opts, false) do
    [port: Keyword.get(opts, :port, 8_093), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})] ++
      Keyword.get(opts, :socket_opts, [])
  end

  defp socket_opts(opts, true) do
    base = [port: Keyword.get(opts, :port, 18_093), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})]
    certfile = Keyword.get(opts, :certfile)
    keyfile = Keyword.get(opts, :keyfile)

    tls_opts =
      if certfile && keyfile do
        [certfile: String.to_charlist(certfile), keyfile: String.to_charlist(keyfile)]
      else
        []
      end

    base ++ tls_opts ++ Keyword.get(opts, :socket_opts, [])
  end
end
