# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Document do
  @moduledoc """
  A document as the storage layer sees it.

  `value` is the byte-exact payload returned to KV clients. `json` is the queryable
  representation and is `nil` when the payload is not valid JSON (binary values, counters).
  `cas` is an unsigned 64-bit integer; it is never rendered as a signed integer on the wire.
  """

  defstruct collection_id: nil,
            key: nil,
            value: nil,
            json: nil,
            cas: 0,
            flags: 0,
            datatype: 0,
            expires_at: nil,
            xattrs: %{},
            vbucket: 0,
            created_at: nil,
            updated_at: nil

  @type t :: %__MODULE__{
          collection_id: integer(),
          key: binary(),
          value: binary(),
          json: term(),
          cas: non_neg_integer(),
          flags: non_neg_integer(),
          datatype: non_neg_integer(),
          expires_at: DateTime.t() | nil,
          xattrs: map(),
          vbucket: 0..1023,
          created_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @doc "True when the document has a queryable JSON representation."
  @spec json?(t()) :: boolean()
  def json?(%__MODULE__{json: nil}), do: false
  def json?(%__MODULE__{}), do: true

  @doc "True when the document is logically expired at `now`."
  @spec expired?(t(), DateTime.t()) :: boolean()
  def expired?(%__MODULE__{expires_at: nil}, _now), do: false

  def expired?(%__MODULE__{expires_at: expires_at}, now),
    do: DateTime.compare(expires_at, now) != :gt
end
