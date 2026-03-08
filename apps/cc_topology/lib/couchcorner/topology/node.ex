# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Topology.Node do
  @moduledoc """
  A gateway endpoint as advertised to SDKs.

  Couchbase clients discover services through the management response (`nodesExt`) and then dial
  the KV or query port directly. The advertised host is deliberately separate from the bind
  address: containers and Kubernetes need to advertise a routable name while listening on
  `0.0.0.0`, and an SDK that receives `0.0.0.0` cannot connect.

  Only ports that are enabled are advertised. A TLS-only deployment does not publish a plaintext
  port, because doing so would invite clients into a downgrade.
  """

  @enforce_keys [
    :host,
    :kv_port,
    :kv_tls_port,
    :mgmt_port,
    :mgmt_tls_port,
    :query_port,
    :query_tls_port
  ]
  defstruct [
    :host,
    :kv_port,
    :kv_tls_port,
    :mgmt_port,
    :mgmt_tls_port,
    :query_port,
    :query_tls_port,
    :metrics_port,
    tls: true,
    version: "7.6.0"
  ]

  @type t :: %__MODULE__{}

  @doc "Build the node description from application configuration."
  @spec local() :: t()
  def local do
    %__MODULE__{
      host: get_env(:couchcorner, :advertised_host, "127.0.0.1"),
      kv_port: get_env(:cc_protocol, :kv_plaintext_port, 11_210),
      kv_tls_port: get_env(:cc_protocol, :kv_port, 11_207),
      mgmt_port: get_env(:cc_management, :management_plaintext_port, 8_091),
      mgmt_tls_port: get_env(:cc_management, :management_port, 18_091),
      query_port: get_env(:cc_sqlpp, :query_plaintext_port, 8_093),
      query_tls_port: get_env(:cc_sqlpp, :query_port, 18_093),
      metrics_port: get_env(:cc_management, :metrics_port, 9_090),
      tls: get_env(:cc_protocol, :tls, true),
      version: version()
    }
  end

  defp get_env(app, key, default), do: Application.get_env(app, key, default)

  @doc "The Couchbase-compatible implementation version reported to SDKs."
  @spec version() :: String.t()
  def version do
    Application.get_env(:couchcorner, :compat_version, "7.6.0")
  end

  @doc "`host:port` form used in `serverList`."
  @spec kv_address(t(), :plain | :tls) :: String.t()
  def kv_address(%__MODULE__{} = node, :plain), do: "#{node.host}:#{node.kv_port}"
  def kv_address(%__MODULE__{} = node, :tls), do: "#{node.host}:#{node.kv_tls_port}"

  @doc "`nodes` array entry from the management API."
  @spec to_management_json(t()) :: map()
  def to_management_json(%__MODULE__{} = node) do
    %{
      "hostname" => "#{node.host}:#{node.mgmt_port}",
      "status" => "healthy",
      "version" => node.version,
      "otpNode" => "ns_1@#{node.host}",
      "thisNode" => true,
      "clusterMembership" => "active",
      "ports" => %{
        "direct" => node.kv_port,
        "httpsMgmt" => node.mgmt_tls_port,
        "httpsCAPI" => node.mgmt_tls_port,
        "n1ql" => node.query_port,
        "n1qlSSL" => node.query_tls_port,
        "prometheus" => node.metrics_port
      }
    }
  end

  @doc "`nodesExt` array entry, which is what SDKs use to find service ports."
  @spec to_nodes_ext_json(t()) :: map()
  def to_nodes_ext_json(%__MODULE__{} = node) do
    %{
      "hostname" => node.host,
      "thisNode" => true,
      "services" =>
        %{
          "mgmt" => node.mgmt_port,
          "mgmtSSL" => node.mgmt_tls_port,
          "kv" => node.kv_port,
          "kvSSL" => node.kv_tls_port,
          "n1ql" => node.query_port,
          "n1qlSSL" => node.query_tls_port,
          "prometheus" => node.metrics_port
        }
        |> Enum.reject(fn {_k, v} -> is_nil(v) or v == 0 end)
        |> Map.new()
    }
  end
end
