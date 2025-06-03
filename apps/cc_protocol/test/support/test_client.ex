defmodule CouchCorner.Protocol.TestClient do
  @moduledoc false

  # An independent binary-protocol client for the socket tests. It deliberately does not use
  # CouchCorner.Protocol.Codec: if the client and the server shared an encoder, a framing bug
  # would cancel out and the test would pass against itself.

  defstruct socket: nil, buffer: <<>>, opaque: 0

  @request_magic 0x80
  @flex_request_magic 0x08

  def connect(port) do
    {:ok, socket} =
      :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, packet: :raw, nodelay: true])

    %__MODULE__{socket: socket}
  end

  def close(%__MODULE__{socket: socket}), do: :gen_tcp.close(socket)

  def hello(client, features) do
    value = for feature <- features, into: <<>>, do: <<feature::unsigned-big-16>>
    request(client, 0x1F, key: "cc-test-client", value: value)
  end

  def request(client, opcode, opts \\ []) do
    client = %{client | opaque: client.opaque + 1}
    frame = encode(opcode, client.opaque, opts)
    :ok = :gen_tcp.send(client.socket, frame)
    receive_response(client)
  end

  def send_only(client, opcode, opts \\ []) do
    client = %{client | opaque: client.opaque + 1}
    :ok = :gen_tcp.send(client.socket, encode(opcode, client.opaque, opts))
    client
  end

  def receive_response(client) do
    {header, client} = recv_exact(client, 24)

    case header do
      <<0x81, opcode, key_len::unsigned-big-16, extras_len, datatype, status::unsigned-big-16,
        body_len::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>> ->
        {body, client} = recv_exact(client, body_len)
        {extras, key, value} = split_body(body, extras_len, key_len)

        {%{
           flexible: false,
           opcode: opcode,
           status: status,
           datatype: datatype,
           cas: cas,
           opaque: opaque,
           extras: extras,
           key: key,
           value: value,
           framing_extras: []
         }, client}

      <<0x18, opcode, framing_len, key_len, extras_len, datatype, status::unsigned-big-16,
        body_len::unsigned-big-32, opaque::unsigned-big-32, cas::unsigned-big-64>> ->
        {body, client} = recv_exact(client, body_len)

        <<framing::binary-size(framing_len), rest::binary>> = body
        {extras, key, value} = split_body(rest, extras_len, key_len)

        {%{
           flexible: true,
           opcode: opcode,
           status: status,
           datatype: datatype,
           cas: cas,
           opaque: opaque,
           extras: extras,
           key: key,
           value: value,
           framing_extras: decode_framing(framing)
         }, client}

      other ->
        raise "unexpected response header: #{inspect(other)}"
    end
  end

  def encode(opcode, opaque, opts) do
    key = Keyword.get(opts, :key, "")
    extras = Keyword.get(opts, :extras, "")
    value = Keyword.get(opts, :value, "")
    datatype = Keyword.get(opts, :datatype, 0)
    vbucket = Keyword.get(opts, :vbucket, 0)
    cas = Keyword.get(opts, :cas, 0)
    framing = encode_framing(Keyword.get(opts, :framing_extras, []))

    if Keyword.get(opts, :flexible, false) do
      body_len = byte_size(framing) + byte_size(extras) + byte_size(key) + byte_size(value)

      <<@flex_request_magic, opcode, byte_size(framing), byte_size(key), byte_size(extras),
        datatype, vbucket::unsigned-big-16, body_len::unsigned-big-32, opaque::unsigned-big-32,
        cas::unsigned-big-64, framing::binary, extras::binary, key::binary, value::binary>>
    else
      body_len = byte_size(extras) + byte_size(key) + byte_size(value)

      <<@request_magic, opcode, byte_size(key)::unsigned-big-16, byte_size(extras), datatype,
        vbucket::unsigned-big-16, body_len::unsigned-big-32, opaque::unsigned-big-32,
        cas::unsigned-big-64, extras::binary, key::binary, value::binary>>
    end
  end

  # durability framing extra (type 1)
  def durability_frame(level, timeout_ms \\ nil)

  def durability_frame(level, nil) do
    [<<0x11, level>>]
  end

  def durability_frame(level, timeout_ms) do
    [<<0x13, level, timeout_ms::unsigned-big-16>>]
  end

  defp encode_framing(extras) do
    Enum.map_join(extras, & &1)
  end

  defp decode_framing(<<>>), do: []

  defp decode_framing(<<header, rest::binary>>) do
    type = Bitwise.bsr(header, 4)
    length = Bitwise.band(header, 0x0F)

    {type, length, rest} =
      if type == 15 do
        <<extra, rest::binary>> = rest
        {15 + extra, length, rest}
      else
        {type, length, rest}
      end

    {length, rest} =
      if length == 15 do
        <<extra, rest::binary>> = rest
        {15 + extra, rest}
      else
        {length, rest}
      end

    <<data::binary-size(length), tail::binary>> = rest
    [{type, data} | decode_framing(tail)]
  end

  defp split_body(body, extras_len, key_len) do
    <<extras::binary-size(extras_len), rest::binary>> = body
    <<key::binary-size(key_len), value::binary>> = rest
    {extras, key, value}
  end

  defp recv_exact(%__MODULE__{buffer: buffer} = client, size) when byte_size(buffer) >= size do
    <<data::binary-size(size), rest::binary>> = buffer
    {data, %{client | buffer: rest}}
  end

  defp recv_exact(%__MODULE__{socket: socket, buffer: buffer} = client, size) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, bytes} -> recv_exact(%{client | buffer: buffer <> bytes}, size)
      {:error, reason} -> raise "recv failed: #{inspect(reason)}"
    end
  end
end
