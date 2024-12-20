defmodule CouchCorner.Protocol.CodecTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias CouchCorner.Protocol.{Codec, Frame, FramingExtras, Opcode, Response}

  defp request(opcode, opts \\ []) do
    struct(
      %Frame{magic: :request, opcode: Opcode.code(opcode)},
      opts
    )
  end

  test "standard request round trips every header field" do
    frame =
      request(:set,
        key: "customer-1",
        extras: <<0::32>>,
        value: ~s({"a":1}),
        opaque: 0xDEADBEEF,
        cas: 123,
        vbucket: 5,
        datatype: 1
      )

    {:ok, encoded} = Codec.encode(frame)
    encoded = IO.iodata_to_binary(encoded)

    assert {:ok, decoded, <<>>} = Codec.decode(encoded)
    assert decoded.magic == :request
    assert decoded.opcode == Opcode.code(:set)
    assert decoded.key == "customer-1"
    assert decoded.extras == <<0::32>>
    assert decoded.value == ~s({"a":1})
    assert decoded.opaque == 0xDEADBEEF
    assert decoded.cas == 123
    assert decoded.vbucket == 5
    assert decoded.datatype == 1
    refute decoded.flexible
  end

  test "flexible request uses the framing-extras header layout" do
    frame =
      request(:get,
        flexible: true,
        key: "k",
        opaque: 7,
        framing_extras: [FramingExtras.barrier(), FramingExtras.durability(1)]
      )

    binary = Codec.encode!(frame)

    # magic, opcode, framing length, key length, extras length
    assert <<0x08, 0x00, 3, 1, 0, _rest::binary>> = binary

    assert {:ok, decoded, <<>>} = Codec.decode(binary)
    assert decoded.flexible
    assert decoded.key == "k"
    assert decoded.framing_extras == [{0, ""}, {1, <<1>>}]
    assert {:ok, :majority, nil} = FramingExtras.durability_requirement(decoded.framing_extras)
  end

  test "the two header layouts must not be confused" do
    # A standard header whose key length is 300 (0x012C). Reading it as flexible would give a
    # framing-extras length of 1 and a key length of 44, and misparse the whole frame.
    standard =
      <<0x80, 0x00, 300::16, 0, 0, 0::16, 302::32, 42::32, 0::64>> <> :binary.copy("x", 300) <> "ab"

    assert {:ok, frame, ""} = Codec.decode(standard)
    assert byte_size(frame.key) == 300
    assert frame.value == "ab"
  end

  test "incomplete frames report how many bytes are needed" do
    binary = Codec.encode!(request(:get, key: "key", value: "value"))

    assert {:incomplete, needed} = Codec.decode(binary_part(binary, 0, 10))
    assert needed == 14

    partial = binary_part(binary, 0, 24 + 3)
    assert {:incomplete, needed} = Codec.decode(partial)
    assert needed == byte_size(binary) - byte_size(partial)
  end

  test "pipelined frames decode in order from one buffer" do
    a = Codec.encode!(request(:get, key: "a", opaque: 1))
    b = Codec.encode!(request(:get, key: "b", opaque: 2))

    assert {:ok, first, rest} = Codec.decode(a <> b)
    assert first.opaque == 1
    assert {:ok, second, ""} = Codec.decode(rest)
    assert second.opaque == 2
  end

  test "malformed body lengths are rejected, not clamped" do
    header = <<0x80, 0x00, 100::16, 10, 0, 0::16, 50::32, 0::32, 0::64>>
    assert {:error, :body_length_mismatch} = Codec.decode(header <> :binary.copy("x", 50))
  end

  test "oversized frames are rejected before allocation" do
    header = <<0x80, 0x01, 10::16, 0, 0, 0::16, 99_999_999::32, 0::32, 0::64>>
    assert {:error, :frame_too_large} = Codec.decode(header, max_frame_bytes: 1024)
  end

  test "unknown magic closes only this connection" do
    assert {:error, :unsupported_magic} = Codec.decode(<<0xFF>> <> :binary.copy(<<0>>, 23))
  end

  test "flexible framing cannot carry a key longer than 255 bytes" do
    frame = request(:get, flexible: true, key: String.duplicate("k", 256))
    assert {:error, :key_too_long_for_flexible_framing} = Codec.encode(frame)
  end

  test "responses carry status, opcode and opaque" do
    req = request(:get, opaque: 99, flexible: true)
    response = Response.success(req, cas: 5, value: "body")
    binary = Codec.encode!(response)

    assert <<0x18, 0x00, _::binary>> = binary
    assert {:ok, decoded, ""} = Codec.decode(binary)
    assert decoded.magic == :response
    assert decoded.status == 0
    assert decoded.opaque == 99
    assert decoded.cas == 5
    assert decoded.value == "body"
  end

  test "quiet operations only answer on failure" do
    req = request(:setq)
    assert Response.quiet(req, :ok) == nil

    error = CouchCorner.Core.Error.new(:key_not_found)
    frame = Response.quiet(req, {:error, error})
    assert frame.status == CouchCorner.Core.Status.code(:key_enoent)
    assert frame.value == "Document not found"
  end

  property "random standard frames round trip" do
    check all(
            opaque <- integer(0..4_294_967_295),
            key <- binary(min_length: 1, max_length: 200),
            value <- binary(max_length: 2_000),
            cas <- integer(0..18_446_744_073_709_551_615)
          ) do
      frame = request(:set, key: key, value: value, opaque: opaque, cas: cas)
      binary = Codec.encode!(frame)
      assert {:ok, decoded, ""} = Codec.decode(binary)
      assert decoded.key == key
      assert decoded.value == value
      assert decoded.opaque == opaque
      assert decoded.cas == cas
    end
  end

  property "arbitrary fragmentation preserves frames" do
    check all(chunk_size <- integer(1..9)) do
      frames =
        for i <- 1..3 do
          Codec.encode!(request(:get, key: "key-#{i}", value: :binary.copy("v", 40), opaque: i))
        end

      {decoded, pending} =
        frames
        |> Enum.join()
        |> chunks(chunk_size)
        |> Enum.reduce({[], ""}, fn chunk, {decoded, pending} ->
          {new_frames, rest} = drain(pending <> chunk, [])
          {decoded ++ new_frames, rest}
        end)

      assert pending == ""
      assert Enum.map(decoded, & &1.opaque) == [1, 2, 3]
    end
  end

  defp drain(buffer, acc) do
    case Codec.decode(buffer) do
      {:ok, frame, rest} -> drain(rest, [frame | acc])
      {:incomplete, _} -> {Enum.reverse(acc), buffer}
    end
  end

  defp chunks(binary, size), do: chunks(binary, size, [])

  defp chunks("", _size, acc), do: Enum.reverse(acc)
  defp chunks(binary, size, acc) when byte_size(binary) <= size, do: Enum.reverse([binary | acc])

  defp chunks(binary, size, acc) do
    <<head::binary-size(size), rest::binary>> = binary
    chunks(rest, size, [head | acc])
  end
end
