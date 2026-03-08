# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Health do
  @moduledoc """
  Storage readiness.

  Readiness is stricter than liveness: the pools must be running *and* the catalog must be
  readable. A gateway that can accept TCP connections but cannot read a bucket would answer
  requests with false negatives, which is worse than being removed from rotation.
  """

  alias CouchCorner.Storage.Pools

  @spec ready?() :: boolean()
  def ready? do
    Pools.up?(:kv) and Pools.up?(:query) and Pools.up?(:admin) and catalog_readable?()
  end

  defp catalog_readable? do
    case Pools.query(:admin, "SELECT 1 FROM cc_catalog.buckets LIMIT 1") do
      {:ok, _} -> true
      _ -> false
    end
  end

  @doc "Round-trip latency in microseconds for the admin pool."
  @spec ping_latency_us() :: non_neg_integer() | nil
  def ping_latency_us do
    started = System.monotonic_time(:microsecond)

    case Pools.query(:admin, "SELECT 1") do
      {:ok, _} -> System.monotonic_time(:microsecond) - started
      _ -> nil
    end
  end
end
