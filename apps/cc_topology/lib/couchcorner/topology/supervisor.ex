# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Topology.Supervisor do
  @moduledoc """
  Owns the topology caches. If this supervisor restarts, caches are lost and rebuilt from
  PostgreSQL; no durable state lives here.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [CouchCorner.Topology.Cache]
    Supervisor.init(children, strategy: :one_for_one)
  end
end
