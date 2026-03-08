# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Supervisor do
  @moduledoc """
  Supervises the state `cc_auth` owns.

  Almost everything in this application is a pure function over the security tables: password
  and SCRAM verifiers, role expansion, the user store. The one piece of in-memory state is the
  authentication rate limiter, and it is deliberately restartable and lossy.

  There is no credential cache. A cached verifier is a second copy of the material that must
  not leak, and a stale cache after `set_password` would keep an old password working. The
  database read per authentication is a single indexed row; PBKDF2 dominates the cost anyway.
  """

  use Supervisor

  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    default = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: default)
  end

  @impl true
  def init(_opts) do
    children = [
      CouchCorner.Auth.Limiter
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
