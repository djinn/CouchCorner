# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Password do
  @moduledoc """
  PLAIN-password verifiers.

  Format: `pbkdf2-sha256$<iterations>$<salt-base64>$<derived-key-base64>`.

  Why PBKDF2-HMAC-SHA-256: it is in `:crypto` (no NIF, no extra dependency), has no memory-hard
  parameter that operators can silently disable, and is accepted by security review. Argon2id
  would be better against GPUs, but adding a native dependency to a database release is a
  supply-chain and platform-packaging decision that has to be made deliberately.

  Comparison is constant-time: a byte-by-byte comparison on a password verifier leaks how much of
  the value was correct.
  """

  @algorithm "pbkdf2-sha256"
  @iterations 210_000
  @salt_bytes 16
  @key_bytes 32
  @max_iterations 10_000_000

  @doc "Hash a password into a storable verifier."
  @spec hash(String.t(), keyword()) :: String.t()
  def hash(password, opts \\ []) when is_binary(password) do
    iterations = Keyword.get(opts, :iterations, @iterations)
    salt = Keyword.get(opts, :salt, :crypto.strong_rand_bytes(@salt_bytes))

    key = :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, @key_bytes)

    Enum.join(
      [@algorithm, Integer.to_string(iterations), Base.encode64(salt), Base.encode64(key)],
      "$"
    )
  end

  @doc "Verify a password against a stored verifier. Unknown formats fail closed."
  @spec verify(String.t(), String.t()) :: boolean()
  def verify(password, verifier) when is_binary(password) and is_binary(verifier) do
    case String.split(verifier, "$") do
      [@algorithm, iterations, salt, key] ->
        with {iterations, ""} <- Integer.parse(iterations),
             true <- iterations > 0 and iterations <= @max_iterations,
             {:ok, salt} <- Base.decode64(salt),
             true <- byte_size(salt) >= 8,
             {:ok, expected} <- Base.decode64(key),
             # The key length is part of the verifier's contract. Without this check a
             # truncated verifier would be accepted: the derived key would simply be shorter.
             true <- byte_size(expected) == @key_bytes do
          actual = :crypto.pbkdf2_hmac(:sha256, password, salt, iterations, @key_bytes)
          secure_compare(actual, expected)
        else
          _ -> false
        end

      _ ->
        false
    end
  end

  def verify(_password, _verifier), do: false

  @doc "Constant-time comparison. Length differences are not secret in this context."
  @spec secure_compare(binary(), binary()) :: boolean()
  def secure_compare(left, right) when byte_size(left) == byte_size(right) do
    :crypto.hash_equals(left, right)
  end

  def secure_compare(_left, _right), do: false

  @doc "Iteration count used by new verifiers (exposed so tests and docs agree)."
  @spec iterations() :: pos_integer()
  def iterations, do: @iterations
end
