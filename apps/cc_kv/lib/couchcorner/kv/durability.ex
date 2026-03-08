# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.KV.Durability do
  @moduledoc """
  Durability levels, resolved against the deployment's replication profile.

  The binary protocol lets a client ask for `majority`, `majorityAndPersistActive` or
  `persistToMajority`. CouchCorner on stock PostgreSQL has exactly one durable primary and no
  synchronous replica unless the operator configured one. The specification's invariant is
  "never advertise a guarantee that is not implemented", so the profile decides:

  | Profile | Level 1 (`majority`) | Level 2 | Level 3 |
  | --- | --- | --- | --- |
  | `single-primary` (default) | accepted | `DURABILITY_IMPOSSIBLE` | `DURABILITY_IMPOSSIBLE` |
  | `synchronous-replica` | accepted | accepted | accepted |

  `majority` is accepted on a single primary because a commit is already acknowledged by the
  only node that holds the data. Levels 2 and 3 are about *replica* persistence; claiming them
  without a synchronous standby would be a lie that only shows up during a failover — the worst
  possible time to discover it.

  The profile is a deployment property, not a per-request one. `:durability_profile` on the
  request options exists for tests and for the management API's simulation endpoint; production
  callers use the configured profile.
  """

  alias CouchCorner.Core.Error

  @levels %{
    0 => :none,
    1 => :majority,
    2 => :majority_and_persist_active,
    3 => :persist_to_majority
  }

  @profiles %{
    "single-primary" => %{majority: true, persist_active: false, persist_majority: false},
    "synchronous-replica" => %{majority: true, persist_active: true, persist_majority: true}
  }

  @doc "Level names indexed by protocol value."
  @spec levels() :: %{non_neg_integer() => atom()}
  def levels, do: @levels

  @doc "Name for a protocol durability level."
  @spec level_name(integer()) :: atom() | :unknown
  def level_name(level), do: Map.get(@levels, level, :unknown)

  @doc "Configured profile name."
  @spec profile_name() :: String.t()
  def profile_name do
    Application.get_env(:couchcorner, :durability_profile, "single-primary")
  end

  @doc """
  Resolve the profile. Raises `invalid_config` for an unknown name: a server that silently
  downgrades a durability guarantee is worse than one that refuses to boot.
  """
  @spec profile(String.t()) :: map()
  def profile(name \\ profile_name()) do
    case Map.fetch(@profiles, name) do
      {:ok, profile} -> Map.put(profile, :name, name)
      :error -> raise Error.new(:invalid_config, message: "Unknown durability profile #{name}")
    end
  end

  @doc """
  Check a requested level. Options: `:durability_profile` (overrides configuration).

  Returns `:ok` for level 0 and for supported levels; typed errors otherwise.
  """
  @spec check(integer(), keyword()) :: :ok | {:error, Error.t()}
  def check(level, opts \\ [])

  def check(level, opts) when is_integer(level) do
    profile = profile(Keyword.get(opts, :durability_profile, profile_name()))

    case Map.get(@levels, level) do
      nil ->
        {:error,
         Error.new(:durability_invalid_level,
           message: "Invalid durability level #{level}",
           status: :durability_invalid_level
         )}

      :none ->
        :ok

      :majority ->
        if profile.majority, do: :ok, else: impossible(level)

      :majority_and_persist_active ->
        if profile.persist_active, do: :ok, else: impossible(level)

      :persist_to_majority ->
        if profile.persist_majority, do: :ok, else: impossible(level)
    end
  end

  def check(_level, _opts) do
    {:error,
     Error.new(:durability_invalid_level,
       message: "Durability level must be an integer",
       status: :durability_invalid_level
     )}
  end

  @doc "Levels this deployment can honour, for `/couchcorner/v1/status` and the assessor."
  @spec supported_levels(keyword()) :: [atom()]
  def supported_levels(opts \\ []) do
    Enum.flat_map(0..3, fn level ->
      case check(level, opts) do
        :ok -> [Map.fetch!(@levels, level)]
        _ -> []
      end
    end)
  end

  defp impossible(level) do
    {:error,
     Error.new(:durability_impossible,
       message:
         "Durability level #{level} (#{Map.fetch!(@levels, level)}) requires a synchronous replica; " <>
           "this deployment uses the #{profile_name()} profile"
     )}
  end
end
