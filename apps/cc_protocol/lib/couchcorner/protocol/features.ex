# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Features do
  @moduledoc """
  HELLO feature negotiation.

  Features are a client list of wants and a server list of grants. We grant only what the
  server actually implements; the specification forbids advertising a mechanism or feature that
  is not complete. In particular `snappy` (0x0a) and `unordered execution` (0x0e) are not
  granted, even when a client asks for them.

  `collections` (0x12) changes the *key encoding* of every collection-aware operation: the key
  gains a ULEB128 collection-id prefix. It is therefore tracked on the session, not just
  answered in the HELLO response.
  """

  @features %{
    datatype: 0x01,
    tls: 0x02,
    tcp_nodelay: 0x03,
    seqno: 0x04,
    tcp_delay: 0x05,
    xattr: 0x06,
    xerror: 0x07,
    select_bucket: 0x08,
    snappy: 0x0A,
    json: 0x0B,
    duplex: 0x0C,
    cluster_map_notif: 0x0D,
    unordered_exec: 0x0E,
    durations: 0x0F,
    alt_requests: 0x10,
    sync_replication: 0x11,
    collections: 0x12,
    open_tracing: 0x13,
    preserve_expiry: 0x14
  }

  # `seqno` is deliberately not granted. The feature promises that mutation responses carry a
  # mutation token; cc_consistency can produce and wait on tokens, but they are not yet delivered
  # in a response framing extra, and a client that negotiated the feature would silently build
  # tokens that never arrive. It is granted again in the change that delivers them.
  @granted [
    :datatype,
    :tcp_nodelay,
    :xattr,
    :xerror,
    :select_bucket,
    :json,
    :durations,
    :alt_requests,
    :sync_replication,
    :collections,
    :preserve_expiry
  ]

  @doc "Feature id for a name, or `nil`."
  @spec id(atom()) :: non_neg_integer() | nil
  def id(name), do: Map.get(@features, name)

  @doc "Names the server grants when asked."
  @spec granted() :: [atom()]
  def granted, do: @granted

  @doc "Wire encoding of the server's granted feature list."
  @spec granted_wire() :: binary()
  def granted_wire do
    for name <- @granted, into: <<>>, do: <<Map.fetch!(@features, name)::unsigned-big-16>>
  end

  @doc """
  Parse a client feature list. Returns the requested ids. An odd-length value is malformed.
  """
  @spec parse(binary()) :: {:ok, [non_neg_integer()]} | :error
  def parse(<<>>), do: {:ok, []}

  def parse(value) when is_binary(value) do
    if rem(byte_size(value), 2) == 0 do
      {:ok, for(<<feature::unsigned-big-16 <- value>>, do: feature)}
    else
      :error
    end
  end

  @doc "True when the client asked for and the server grants a feature."
  @spec enabled?([non_neg_integer()], atom()) :: boolean()
  def enabled?(requested, name) do
    id = Map.get(@features, name)
    id != nil and id in requested and name in @granted
  end

  @doc "Decode a feature id to a name (diagnostics only)."
  @spec name(non_neg_integer()) :: atom() | :unknown
  def name(id) do
    case Enum.find(@features, fn {_name, value} -> value == id end) do
      {name, _} -> name
      nil -> :unknown
    end
  end
end
