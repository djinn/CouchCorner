# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Codec do
  @moduledoc """
  Binary protocol framing.

  Handles the standard header (magic `0x80`/`0x81`) and flexible framing (`0x08`/`0x18`). The two
  are not variants of each other: for both flexible magics the second byte pair is
  `framing extras length | key length`, while the standard header has a 16-bit key length. The
  decoder therefore establishes the layout from the magic before reading anything else
  (`docs/decisions/0003-flexible-framing.md`).

  Decoding is incremental and bounded:

      case Codec.decode(buffer, max_frame_bytes: 32 * 1024 * 1024) do
        {:ok, frame, rest} -> ...
        {:incomplete, bytes} -> ... wait for more bytes ...
        {:error, reason} -> ... close this connection ...
      end

  A malformed frame never traps: it returns an error that the session uses to close only its own
  connection.
  """

  alias CouchCorner.Protocol.{FramingExtras, Frame}

  @header_size 24
  @request_magic 0x80
  @response_magic 0x81
  @flex_request_magic 0x08
  @flex_response_magic 0x18

  @default_max_frame_bytes 33_554_432
  @max_standard_key 65_535
  @max_flex_key 255

  @type decode_error ::
          :frame_too_large
          | :malformed_header
          | :malformed_framing_extras
          | :body_length_mismatch
          | :unsupported_magic

  @doc """
  Decode one frame from `buffer`. Returns the frame and any remaining bytes, which may contain
  further pipelined frames.
  """
  @spec decode(binary(), keyword()) ::
          {:ok, Frame.t(), binary()} | {:incomplete, non_neg_integer()} | {:error, decode_error()}
  def decode(buffer, opts \\ []) when is_binary(buffer) do
    max = Keyword.get(opts, :max_frame_bytes, @default_max_frame_bytes)

    if byte_size(buffer) < @header_size do
      {:incomplete, @header_size - byte_size(buffer)}
    else
      <<header::binary-size(@header_size), rest::binary>> = buffer

      with {:ok, layout} <- layout(header),
           :ok <- check_size(layout.body_length, max),
           :ok <- check_parts(layout),
           {:ok, extras, key, value, framing_extras} <- split_body(rest, layout) do
        frame = %Frame{
          magic: layout.magic,
          flexible: layout.flexible,
          opcode: layout.opcode,
          datatype: layout.datatype,
          vbucket: layout.vbucket,
          status: layout.status,
          opaque: layout.opaque,
          cas: layout.cas,
          extras: extras,
          key: key,
          value: value,
          framing_extras: framing_extras,
          server_duration_us: FramingExtras.server_duration_us(framing_extras)
        }

        consumed = @header_size + layout.body_length
        {:ok, frame, binary_part(buffer, consumed, byte_size(buffer) - consumed)}
      end
    end
  end

  defp layout(
         <<magic, opcode, keylen::unsigned-big-16, extlen, datatype, vbucket::unsigned-big-16,
           bodylen::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>>
       )
       when magic == @request_magic do
    {:ok,
     %{
       magic: :request,
       flexible: false,
       opcode: opcode,
       key_length: keylen,
       extras_length: extlen,
       datatype: datatype,
       vbucket: vbucket,
       status: 0,
       body_length: bodylen,
       opaque: opaque,
       cas: cas,
       framing_length: 0
     }}
  end

  defp layout(
         <<magic, opcode, flexlen, keylen, extlen, datatype, vbucket::unsigned-big-16,
           bodylen::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>>
       )
       when magic == @flex_request_magic do
    {:ok,
     %{
       magic: :request,
       flexible: true,
       opcode: opcode,
       key_length: keylen,
       extras_length: extlen,
       datatype: datatype,
       vbucket: vbucket,
       status: 0,
       body_length: bodylen,
       opaque: opaque,
       cas: cas,
       framing_length: flexlen
     }}
  end

  defp layout(
         <<magic, opcode, keylen::unsigned-big-16, extlen, datatype, status::unsigned-big-16,
           bodylen::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>>
       )
       when magic == @response_magic do
    {:ok,
     %{
       magic: :response,
       flexible: false,
       opcode: opcode,
       key_length: keylen,
       extras_length: extlen,
       datatype: datatype,
       vbucket: 0,
       status: status,
       body_length: bodylen,
       opaque: opaque,
       cas: cas,
       framing_length: 0
     }}
  end

  defp layout(
         <<magic, opcode, flexlen, keylen, extlen, datatype, status::unsigned-big-16,
           bodylen::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>>
       )
       when magic == @flex_response_magic do
    {:ok,
     %{
       magic: :response,
       flexible: true,
       opcode: opcode,
       key_length: keylen,
       extras_length: extlen,
       datatype: datatype,
       vbucket: 0,
       status: status,
       body_length: bodylen,
       opaque: opaque,
       cas: cas,
       framing_length: flexlen
     }}
  end

  defp layout(<<magic, _::binary>>)
       when magic not in [
              @request_magic,
              @response_magic,
              @flex_request_magic,
              @flex_response_magic
            ] do
    {:error, :unsupported_magic}
  end

  defp layout(_header), do: {:error, :malformed_header}

  defp check_size(body_length, max) when body_length > max, do: {:error, :frame_too_large}
  defp check_size(_body_length, _max), do: :ok

  defp check_parts(layout) do
    cond do
      layout.framing_length + layout.extras_length + layout.key_length > layout.body_length ->
        {:error, :body_length_mismatch}

      not layout.flexible and layout.key_length > @max_standard_key ->
        {:error, :malformed_header}

      true ->
        :ok
    end
  end

  defp split_body(rest, layout) do
    needed = layout.body_length

    if byte_size(rest) < needed do
      {:incomplete, needed - byte_size(rest)}
    else
      <<body::binary-size(needed), _tail::binary>> = rest

      <<framing::binary-size(layout.framing_length), extras::binary-size(layout.extras_length),
        key::binary-size(layout.key_length), value::binary>> = body

      case FramingExtras.decode(framing) do
        {:ok, framing_extras} ->
          {:ok, extras, key, value, framing_extras}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # -- encoding --------------------------------------------------------------

  @doc """
  Encode a frame. The magic is derived from `frame.magic` and `frame.flexible`; a response never
  omits its status.
  """
  @spec encode(Frame.t(), keyword()) :: {:ok, iodata()} | {:error, term()}
  def encode(%Frame{} = frame, _opts \\ []) do
    framing = FramingExtras.encode(frame.framing_extras || [])
    framing_length = IO.iodata_length(framing)
    key_length = byte_size(frame.key)
    extras_length = byte_size(frame.extras)

    body_length = framing_length + extras_length + key_length + byte_size(frame.value)

    cond do
      frame.flexible and key_length > @max_flex_key ->
        {:error, :key_too_long_for_flexible_framing}

      frame.flexible and framing_length > 255 ->
        {:error, :framing_extras_too_long}

      not frame.flexible and key_length > @max_standard_key ->
        {:error, :key_too_long}

      extras_length > 255 ->
        {:error, :extras_too_long}

      true ->
        {:ok, do_encode(frame, framing, framing_length, body_length)}
    end
  end

  defp do_encode(frame, framing, framing_length, body_length) do
    magic = magic(frame)

    header =
      if frame.flexible do
        <<magic, frame.opcode, framing_length, byte_size(frame.key), byte_size(frame.extras),
          frame.datatype, status_or_vbucket(frame)::unsigned-big-16, body_length::unsigned-big-32,
          frame.opaque::unsigned-big-32, frame.cas::unsigned-big-64>>
      else
        <<magic, frame.opcode, byte_size(frame.key)::unsigned-big-16, byte_size(frame.extras),
          frame.datatype, status_or_vbucket(frame)::unsigned-big-16, body_length::unsigned-big-32,
          frame.opaque::unsigned-big-32, frame.cas::unsigned-big-64>>
      end

    [header, framing, frame.extras, frame.key, frame.value]
  end

  defp magic(%Frame{magic: :request, flexible: true}), do: @flex_request_magic
  defp magic(%Frame{magic: :request, flexible: false}), do: @request_magic
  defp magic(%Frame{magic: :response, flexible: true}), do: @flex_response_magic
  defp magic(%Frame{magic: :response, flexible: false}), do: @response_magic

  defp status_or_vbucket(%Frame{magic: :response, status: status}), do: status
  defp status_or_vbucket(%Frame{vbucket: vbucket}), do: vbucket

  @doc "Convenience: encode to a binary."
  @spec encode!(Frame.t()) :: binary()
  def encode!(%Frame{} = frame) do
    case encode(frame) do
      {:ok, iodata} -> IO.iodata_to_binary(iodata)
      {:error, reason} -> raise ArgumentError, "cannot encode frame: #{inspect(reason)}"
    end
  end
end
