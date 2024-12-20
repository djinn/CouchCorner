defmodule CouchCorner.Protocol.OpcodeTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Protocol.Opcode

  test "known opcodes map both ways" do
    assert Opcode.code(:get) == 0x00
    assert Opcode.name(0x00) == :get
    assert Opcode.code(:subdoc_multi_mutation) == 0xD1
    assert Opcode.name(0xD1) == :subdoc_multi_mutation
  end

  test "unknown opcodes never create atoms" do
    assert Opcode.name(0x42) == :unknown_command
    assert Opcode.family(0x42) == :unknown
    refute Opcode.supported?(0x42)
    assert Opcode.code(:not_a_real_opcode) == nil
  end

  test "quiet opcodes map to their base operation" do
    assert Opcode.quiet?(Opcode.code(:getq))
    assert Opcode.base(Opcode.code(:getq)) == Opcode.code(:get)
    assert Opcode.base(Opcode.code(:subdoc_get)) == Opcode.code(:subdoc_get)
  end

  test "unsupported operations are explicitly not claimed" do
    refute Opcode.supported?(Opcode.code(:dcp_mutation))
    refute Opcode.supported?(Opcode.code(:set_with_meta))
    assert Opcode.supported?(Opcode.code(:dcp_open))
    assert Opcode.supported?(Opcode.code(:subdoc_multi_lookup))
  end

  test "the table is internally consistent" do
    for {code, name, family} <- Opcode.all() do
      assert Opcode.name(code) == name
      assert Opcode.code(name) == code
      assert Opcode.family(code) == family
      assert code in 0..255
    end
  end
end
