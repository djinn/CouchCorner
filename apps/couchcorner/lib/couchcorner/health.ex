# Copyright (c) 2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Health do
  @moduledoc """
  In-BEAM health information, for `bin/couchcorner rpc` and for the release's own checks.

  The unauthenticated HTTP equivalent is `GET /couchcorner/v1/health` on the management port.
  That is the endpoint a container probe should use, because it does not require a distributed
  node or a credential. This module exists for operators who already have a remote shell.
  """

  alias CouchCorner.Storage.Pools

  @doc """
  Ready means the database pool is up and at least one listener is bound.

  It does not mean "every dependency is perfect". A gateway whose database has gone away is not
  ready and should be taken out of rotation; a gateway that is merely busy still is.
  """
  @spec ready?() :: boolean()
  def ready? do
    Pools.up?(:kv) and listeners() != []
  end

  @doc "Bound listener references and their ports."
  @spec listeners() :: [{atom(), :inet.port_number()}]
  def listeners do
    CouchCorner.Application.listener_refs()
    |> Enum.map(fn ref ->
      case CouchCorner.Application.bound_port(ref) do
        :undefined -> nil
        port -> {ref, port}
      end
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc "A map suitable for logs or an operator's `rpc` call."
  @spec info() :: map()
  def info do
    %{
      ready: ready?(),
      version: CouchCorner.Topology.Node.version(),
      listeners: Map.new(listeners()),
      pools: Map.new([:kv, :query, :admin, :migration], fn pool -> {pool, Pools.up?(pool)} end)
    }
  end
end
