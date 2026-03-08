# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Response do
  @moduledoc """
  Response construction and error mapping.

  A response always echoes the request's opcode and opaque value. Getting the opaque value wrong
  breaks pipelining in a way that is very hard to debug from the client side, so it is set in one
  place rather than at each call site.
  """

  alias CouchCorner.Core.{Error, Status}
  alias CouchCorner.Protocol.Frame

  @doc "A response frame correlated with `request`."
  @spec new(Frame.t(), keyword()) :: Frame.t()
  def new(%Frame{} = request, opts \\ []) do
    %Frame{
      magic: :response,
      flexible: request.flexible,
      opcode: request.opcode,
      opaque: request.opaque,
      vbucket: request.vbucket,
      datatype: Keyword.get(opts, :datatype, 0),
      status: Keyword.get(opts, :status, 0),
      cas: Keyword.get(opts, :cas, 0),
      extras: Keyword.get(opts, :extras, ""),
      key: Keyword.get(opts, :key, ""),
      value: Keyword.get(opts, :value, ""),
      framing_extras: Keyword.get(opts, :framing_extras, [])
    }
  end

  @doc "A successful response."
  @spec success(Frame.t(), keyword()) :: Frame.t()
  def success(%Frame{} = request, opts \\ []) do
    new(request, Keyword.put(opts, :status, Status.code(:success)))
  end

  @doc "An error response carrying a protocol status."
  @spec error(Frame.t(), Error.t() | atom(), binary()) :: Frame.t()
  def error(request, status, message \\ "")

  def error(%Frame{} = request, %Error{status: status, message: message}, _default) do
    build_error(request, status, message)
  end

  def error(%Frame{} = request, status, message) when is_atom(status) do
    build_error(request, status, message)
  end

  defp build_error(request, status, message) do
    new(request,
      status: Status.code(status),
      value: message,
      datatype: if(message == "", do: 0, else: 1)
    )
  end

  @doc "A quiet operation's error response, or `nil` on success."
  @spec quiet(Frame.t(), :ok | {:error, Error.t()}) :: Frame.t() | nil
  def quiet(%Frame{} = _request, :ok), do: nil
  def quiet(%Frame{} = request, {:error, %Error{} = error}), do: error(request, error)

  @doc "Attach a server duration frame (microseconds), if the client negotiated flexible framing."
  @spec with_duration(Frame.t(), non_neg_integer()) :: Frame.t()
  def with_duration(%Frame{flexible: false} = frame, _us), do: frame

  def with_duration(%Frame{} = frame, us) when is_integer(us) and us >= 0 do
    encoded = encode_srv_dura16(us)
    %{frame | framing_extras: [{0, <<encoded::unsigned-big-16>>} | frame.framing_extras]}
  end

  # Inverse of FramingExtras.decode_srv_dura16.
  defp encode_srv_dura16(us) when us < 1024, do: us

  defp encode_srv_dura16(us) do
    exponent = min(max(trunc(:math.log2(us)) - 10, 0), 15)
    mantissa = min(round(us / :math.pow(2, exponent)), 2047)
    Bitwise.bsl(mantissa, 0) + Bitwise.bsl(exponent, 11)
  end
end
