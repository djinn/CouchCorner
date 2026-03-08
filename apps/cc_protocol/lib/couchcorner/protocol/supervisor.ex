# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Supervisor do
  @moduledoc """
  Starts the KV listeners this gateway is configured to expose.

  Listener configuration is a deployment decision:

    * a TLS listener is started when both `CC_TLS_CERTFILE` and `CC_TLS_KEYFILE` are set;
    * a plaintext listener is started only when `CC_ALLOW_PLAINTEXT` is true.

  If neither is configured, the supervisor starts with no children and the gateway serves no KV
  traffic. That is a legitimate state for a query-only node and it is visible in the logs at
  boot, rather than a port quietly listening on a production host.
  """

  use Supervisor

  alias CouchCorner.Protocol.Listener

  require Logger

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    Supervisor.init(listener_specs(opts), strategy: :one_for_one)
  end

  @doc "Listener child specs derived from configuration."
  @spec listener_specs(keyword()) :: [Supervisor.child_spec()]
  def listener_specs(opts \\ []) do
    config = Keyword.get_lazy(opts, :config, fn -> Application.get_env(:cc_protocol, []) end)

    max_frame = Keyword.get(config, :max_frame_bytes, 33_554_432)
    max_connections = Keyword.get(config, :max_connections, 10_000)

    tls =
      case {Keyword.get(config, :tls_certfile), Keyword.get(config, :tls_keyfile)} do
        {certfile, keyfile} when is_binary(certfile) and is_binary(keyfile) ->
          [
            Listener.child_spec(
              ref: :cc_kv_tls,
              port: Keyword.get(config, :kv_port, 11_207),
              tls: true,
              certfile: certfile,
              keyfile: keyfile,
              max_connections: max_connections,
              max_frame_bytes: max_frame
            )
          ]

        _ ->
          []
      end

    plaintext =
      if Keyword.get(config, :allow_plaintext, false) do
        [
          Listener.child_spec(
            ref: :cc_kv_plaintext,
            port: Keyword.get(config, :kv_plaintext_port, 11_210),
            tls: false,
            max_connections: max_connections,
            max_frame_bytes: max_frame
          )
        ]
      else
        []
      end

    specs = tls ++ plaintext

    if specs == [] do
      Logger.info(
        "no KV listener configured (set CC_TLS_CERTFILE/CC_TLS_KEYFILE or CC_ALLOW_PLAINTEXT)"
      )
    end

    specs
  end
end
