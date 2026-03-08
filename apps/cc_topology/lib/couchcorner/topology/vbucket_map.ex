# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Topology.VBucketMap do
  @moduledoc """
  The logical vBucket map advertised to clients.

  The layout is the Couchbase one: `hashAlgorithm: "CRC"`, 1,024 vBuckets, each with one active
  server and `-1` for every absent replica. The first server in the map is the gateway the client
  connected to; with more gateways, additional entries would be active for their share of the
  map, and a requesting SDK would see `NOT_MY_VBUCKET` plus this configuration on the next
  request.

  Replicas are advertised only when the deployment actually has them. Claiming a replica that does
  not exist turns a durability guarantee into a lie the first time a node fails.
  """

  alias CouchCorner.Core.VBucket

  @doc "Number of vBuckets in the default topology."
  @spec count() :: pos_integer()
  def count, do: VBucket.default_count()

  @doc "The `vBucketMap` array: one entry per vBucket, each a server index followed by replica indexes."
  @spec map(non_neg_integer(), non_neg_integer()) :: [[integer()]]
  def map(active_server \\ 0, replicas \\ 0)
      when is_integer(active_server) and active_server >= 0 and replicas >= 0 do
    entry = [active_server | List.duplicate(-1, replicas)]
    List.duplicate(entry, count())
  end

  @doc "The `serverList` form used by `vBucketServerMap`."
  @spec server_list([CouchCorner.Topology.Node.t()], :plain | :tls) :: [String.t()]
  def server_list(nodes, scheme \\ :plain) do
    Enum.map(nodes, &CouchCorner.Topology.Node.kv_address(&1, scheme))
  end

  @doc "The complete `vBucketServerMap` object."
  @spec server_map([CouchCorner.Topology.Node.t()], keyword()) :: map()
  def server_map(nodes, opts \\ []) do
    %{
      "hashAlgorithm" => "CRC",
      "numReplicas" => Keyword.get(opts, :replicas, 0),
      "serverList" => server_list(nodes, Keyword.get(opts, :scheme, :plain)),
      "vBucketMap" => map(Keyword.get(opts, :active_server, 0), Keyword.get(opts, :replicas, 0))
    }
  end
end
