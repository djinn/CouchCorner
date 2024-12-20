defmodule CouchCorner.Protocol.FramingExtrasTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Protocol.FramingExtras

  test "short entries use a one-byte header" do
    entries = [FramingExtras.barrier(), FramingExtras.durability(2)]
    encoded = IO.iodata_to_binary(FramingExtras.encode(entries))

    assert encoded == <<0x00, 0x11, 0x02>>
    assert {:ok, ^entries} = FramingExtras.decode(encoded)
  end

  test "entries of 15 bytes or more use the extended length form" do
    user = String.duplicate("u", 20)
    entry = FramingExtras.impersonation(user)
    encoded = IO.iodata_to_binary(FramingExtras.encode([entry]))

    assert <<0x4F, 5, _::binary>> = encoded
    assert {:ok, decoded} = FramingExtras.decode(encoded)
    assert decoded == [{4, user}]
  end

  test "durability level and timeout decode in the reference order" do
    entry = FramingExtras.durability(3, 2_500)
    assert entry == {1, <<3, 2500::16>>}
    assert {:ok, :persist_to_majority, 2_500} = FramingExtras.durability_requirement([entry])
  end

  test "an unknown durability level is an error, not a default" do
    assert {:error, :invalid_durability_level} = FramingExtras.durability_requirement([{1, <<9>>}])
  end

  test "truncated extras are rejected" do
    assert {:error, :malformed_framing_extras} = FramingExtras.decode(<<0x13, 0x01>>)
  end

  test "unknown frame types survive a round trip" do
    entries = [{9, "future"}]
    encoded = IO.iodata_to_binary(FramingExtras.encode(entries))
    assert {:ok, ^entries} = FramingExtras.decode(encoded)
    assert FramingExtras.durability_requirement(entries) == :none
  end

  test "barrier and impersonation accessors" do
    extras = [FramingExtras.barrier(), FramingExtras.impersonation("alice")]
    assert FramingExtras.barrier?(extras)
    assert FramingExtras.impersonated_user(extras) == "alice"
    assert FramingExtras.stream_id(extras) == nil
  end

  test "server duration decoding matches the 16-bit encoding" do
    # mantissa 1024, exponent 0 => 1024 * 2^-10 = 1
    assert FramingExtras.decode_srv_dura16(1024) == 1
  end
end
