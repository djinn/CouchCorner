# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.MutationToken do
  @moduledoc """
  The logical metadata Couchbase SDKs receive from `HELLO` mutation-token negotiation and use
  for `at_plus` consistency.

  A token identifies a mutation without exposing storage internals: bucket, vBucket, vBucket
  UUID and sequence number. Tokens are produced by `cc_consistency`; this module only defines
  the shape and its wire encoding (16 bytes: 8-byte sequence, 8-byte vBucket UUID).
  """

  @enforce_keys [:bucket, :vbucket, :vbucket_uuid, :sequence]
  defstruct [:bucket, :vbucket, :vbucket_uuid, :sequence]

  @type t :: %__MODULE__{
          bucket: String.t(),
          vbucket: 0..1023,
          vbucket_uuid: non_neg_integer(),
          sequence: non_neg_integer()
        }

  @doc "Protocol representation of the token (sequence then vBucket UUID, big endian)."
  @spec to_wire(t()) :: <<_::128>>
  def to_wire(%__MODULE__{sequence: sequence, vbucket_uuid: uuid}) do
    <<sequence::unsigned-big-64, uuid::unsigned-big-64>>
  end

  @doc "Parse a token received from a client (for example in a scan vector)."
  @spec from_wire(binary(), String.t(), 0..1023) :: {:ok, t()} | {:error, :invalid_token}
  def from_wire(<<sequence::unsigned-big-64, uuid::unsigned-big-64>>, bucket, vbucket) do
    {:ok, %__MODULE__{bucket: bucket, vbucket: vbucket, vbucket_uuid: uuid, sequence: sequence}}
  end

  def from_wire(_, _, _), do: {:error, :invalid_token}

  @doc "Human-readable form used in diagnostics: `vb:uuid:seq`."
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = token) do
    "#{token.vbucket}:#{token.vbucket_uuid}:#{token.sequence}"
  end
end
