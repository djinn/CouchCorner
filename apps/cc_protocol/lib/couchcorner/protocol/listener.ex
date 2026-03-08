# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Listener do
  @moduledoc """
  Ranch listener for the KV protocol.

  Two listeners are possible, on the same session code:

    * plaintext (`:ranch_tcp`) for local development and tests — refused by production
      configuration unless `CC_ALLOW_PLAINTEXT` is set;
    * TLS (`:ranch_ssl`) for everything else.

  The listener owns the transport and the acceptor pool; it never owns application state. A
  session that crashes takes down one connection, not the listener.
  """

  @doc """
  Child specification for one listener.

  Options: `:ref` (Ranch reference, required), `:port`, `:ip`, `:tls`, `:certfile`,
  `:keyfile`, `:num_acceptors`, `:max_connections`, `:max_frame_bytes`.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    ref = Keyword.fetch!(opts, :ref)
    tls = Keyword.get(opts, :tls, false)

    transport = if tls, do: :ranch_ssl, else: :ranch_tcp

    transport_opts = %{
      socket_opts: socket_opts(opts, tls),
      num_acceptors: Keyword.get(opts, :num_acceptors, 10),
      max_connections: Keyword.get(opts, :max_connections, 10_000)
    }

    protocol_opts = [
      tls: tls,
      max_frame_bytes: Keyword.get(opts, :max_frame_bytes, 33_554_432)
    ]

    :ranch.child_spec(ref, transport, transport_opts, CouchCorner.Protocol.Session, protocol_opts)
  end

  @doc "Start a listener under its own supervisor. Returns the supervisor pid."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Supervisor.start_link([child_spec(opts)], strategy: :one_for_one)
  end

  @doc "The port a listener is actually bound to (useful when the requested port was 0)."
  @spec port(atom()) :: :inet.port_number()
  def port(ref), do: :ranch.get_port(ref)

  @doc "Stop a listener and wait for its acceptors to exit."
  @spec stop(atom()) :: :ok | {:error, term()}
  def stop(ref), do: :ranch.stop_listener(ref)

  defp socket_opts(opts, false) do
    [port: Keyword.get(opts, :port, 11_210), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})] ++
      Keyword.get(opts, :socket_opts, [])
  end

  defp socket_opts(opts, true) do
    base = [port: Keyword.get(opts, :port, 11_207), ip: Keyword.get(opts, :ip, {127, 0, 0, 1})]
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
