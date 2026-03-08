# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Management.Listener do
  @moduledoc """
  Ranch listener for the management HTTP endpoint.

    * plaintext on `8091` for development and tests (refused by production configuration unless
      `CC_ALLOW_PLAINTEXT` is set);
    * TLS on `18091`.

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

    protocol_opts = [handler: Keyword.get(opts, :handler, CouchCorner.Management.Service)]

    :ranch.child_spec(
      ref,
      transport,
      transport_opts,
      CouchCorner.Management.HTTP.Connection,
      protocol_opts
    )
  end

  @doc "Start a listener under its own supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link([child_spec(opts)], strategy: :one_for_one)

  @doc "The bound port (useful when the requested port was 0)."
  @spec port(atom()) :: :inet.port_number()
  def port(ref), do: :ranch.get_port(ref)

  @doc "Stop the listener."
  @spec stop(atom()) :: :ok | {:error, term()}
  def stop(ref), do: :ranch.stop_listener(ref)

  defp socket_opts(opts, false) do
    [port: Keyword.get(opts, :port, 8_091), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})] ++
      Keyword.get(opts, :socket_opts, [])
  end

  defp socket_opts(opts, true) do
    base = [port: Keyword.get(opts, :port, 18_091), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})]

    tls_opts =
      case {Keyword.get(opts, :certfile), Keyword.get(opts, :keyfile)} do
        {certfile, keyfile} when is_binary(certfile) and is_binary(keyfile) ->
          [certfile: String.to_charlist(certfile), keyfile: String.to_charlist(keyfile)]

        _ ->
          []
      end

    base ++ tls_opts ++ Keyword.get(opts, :socket_opts, [])
  end
end
