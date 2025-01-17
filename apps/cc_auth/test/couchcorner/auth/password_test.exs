defmodule CouchCorner.Auth.PasswordTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Auth.Password

  test "hash and verify round trip" do
    verifier = Password.hash("swordfish", iterations: 1_000)
    assert Password.verify("swordfish", verifier)
    refute Password.verify("swordfish ", verifier)
    refute Password.verify("Swordfish", verifier)
  end

  test "the encoded verifier carries the algorithm, cost, salt and key" do
    verifier = Password.hash("swordfish", iterations: 1_000)
    assert [algorithm, "1000", salt, key] = String.split(verifier, "$")
    assert algorithm == "pbkdf2-sha256"
    assert {:ok, salt} = Base.decode64(salt)
    assert {:ok, key} = Base.decode64(key)
    assert byte_size(salt) == 16
    assert byte_size(key) == 32
  end

  test "the same password hashes differently every time" do
    assert Password.hash("same", iterations: 1_000) != Password.hash("same", iterations: 1_000)
  end

  test "unknown formats fail closed instead of raising" do
    for verifier <- [
          "",
          "plaintext",
          "pbkdf2-sha256$0$AAAA$AAAA",
          "pbkdf2-sha256$abc$AAAA$AAAA",
          "pbkdf2-sha256$1000$not-base64$AAAA",
          "argon2id$1000$AAAA$AAAA",
          "pbkdf2-sha256$1000$AAAA"
        ] do
      refute Password.verify("password", verifier)
    end

    refute Password.verify("password", nil)
  end

  test "a verifier truncated after the key is rejected" do
    verifier = Password.hash("swordfish", iterations: 1_000)
    truncated = binary_part(verifier, 0, byte_size(verifier) - 4)
    refute Password.verify("swordfish", truncated)
  end

  test "secure_compare rejects different lengths without raising" do
    assert Password.secure_compare("abc", "abc")
    refute Password.secure_compare("abc", "abcd")
    refute Password.secure_compare("", "a")
  end

  test "the documented production cost is 210,000 rounds" do
    assert Password.iterations() == 210_000
  end
end
