# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Frame do
  @moduledoc """
  A decoded protocol frame.

  Fields mirror the wire header exactly. `framing_extras` is a list of decoded frame entries for
  flexible framing; for standard framing it is `[]`. `value` is the body after extras and key,
  which is what the operation layer cares about.

  Construction goes through `CouchCorner.Protocol.response/3` so that magic, opcode, opaque and
  correlation are never assembled by hand at a call site.
  """

  @enforce_keys [:magic, :opcode]
  defstruct magic: :request,
            flexible: false,
            opcode: 0,
            key: "",
            extras: "",
            value: "",
            datatype: 0,
            vbucket: 0,
            status: 0,
            opaque: 0,
            cas: 0,
            framing_extras: [],
            server_duration_us: nil

  @type magic :: :request | :response
  @type t :: %__MODULE__{
          magic: magic(),
          flexible: boolean(),
          opcode: non_neg_integer(),
          key: binary(),
          extras: binary(),
          value: binary(),
          datatype: non_neg_integer(),
          vbucket: non_neg_integer(),
          status: non_neg_integer(),
          opaque: non_neg_integer(),
          cas: non_neg_integer(),
          framing_extras: [{non_neg_integer(), binary()}],
          server_duration_us: non_neg_integer() | nil
        }

  @doc "True when the frame carries a body at all."
  @spec body?(t()) :: boolean()
  def body?(%__MODULE__{extras: e, key: k, value: v}), do: e != "" or k != "" or v != ""

  @doc "Total body length this frame would encode to."
  @spec body_length(t()) :: non_neg_integer()
  def body_length(%__MODULE__{} = frame) do
    framing_length(frame.framing_extras) + byte_size(frame.extras) + byte_size(frame.key) +
      byte_size(frame.value)
  end

  defp framing_length(nil), do: 0

  defp framing_length(extras) do
    Enum.reduce(extras, 0, fn {_type, data}, acc ->
      acc + if byte_size(data) < 15, do: 1 + byte_size(data), else: 2 + byte_size(data)
    end)
  end
end
