defmodule CouchCorner.KV.KeyTest do
  use ExUnit.Case, async: true

  alias CouchCorner.KV.Key

  test "accepts keys from one to 250 bytes" do
    assert :ok = Key.validate("a")
    assert :ok = Key.validate(:binary.copy("k", 250))
    assert :ok = Key.validate(<<0, 255, 1>>)
  end

  test "rejects empty and oversized keys with EINVAL" do
    assert {:error, %{kind: :invalid_argument, status: :einval}} = Key.validate("")
    assert {:error, %{kind: :invalid_argument}} = Key.validate(:binary.copy("k", 251))
    assert {:error, %{kind: :invalid_argument}} = Key.validate(123)
  end

  test "value bounds come from configuration" do
    assert :ok = Key.validate_value(<<0>>)

    assert {:error, %{kind: :value_too_large}} =
             Key.validate_value(:binary.copy("v", 20 * 1024 * 1024 + 1))

    previous = Application.get_env(:cc_kv, :max_value_bytes)
    Application.put_env(:cc_kv, :max_value_bytes, 4)
    on_exit(fn -> Application.put_env(:cc_kv, :max_value_bytes, previous) end)

    assert :ok = Key.validate_value("1234")
    assert {:error, %{kind: :value_too_large}} = Key.validate_value("12345")
  end

  test "non-binary values are a caller bug, not a client error path" do
    assert {:error, %{kind: :invalid_argument}} = Key.validate_value(nil)
    assert {:error, %{kind: :subdoc_invalid_path}} = Key.validate_path(:binary.copy("p", 1_025))
  end
end
