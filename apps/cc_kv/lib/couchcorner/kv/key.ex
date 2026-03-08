# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.KV.Key do
  @moduledoc """
  Key and value validation for the KV surface.

  Couchbase keys are opaque bytes, one to 250 bytes; they are not required to be UTF-8 and we
  do not pretend otherwise. Values are bounded by configuration with a 20 MiB default, matching
  the reference server's maximum item size.

  Both checks happen before storage. A key of 251 bytes must not reach PostgreSQL: the error a
  client sees should be `EINVAL` with a clear message, not a storage failure after a round trip.
  """

  alias CouchCorner.Core.Error

  @max_key_bytes 250
  @default_max_value_bytes 20 * 1024 * 1024

  @doc "Maximum key length in bytes."
  @spec max_key_bytes() :: pos_integer()
  def max_key_bytes, do: @max_key_bytes

  @doc "Maximum value length in bytes for this deployment."
  @spec max_value_bytes() :: pos_integer()
  def max_value_bytes do
    Application.get_env(:cc_kv, :max_value_bytes, @default_max_value_bytes)
  end

  @doc "Validate a document key."
  @spec validate(binary()) :: :ok | {:error, Error.t()}
  def validate(key) when is_binary(key) do
    size = byte_size(key)

    if size >= 1 and size <= @max_key_bytes do
      :ok
    else
      {:error,
       Error.new(:invalid_argument,
         message: "Document key must be between 1 and #{@max_key_bytes} bytes, got #{size}"
       )}
    end
  end

  def validate(_key),
    do: {:error, Error.new(:invalid_argument, message: "Document key must be a binary")}

  @doc "Validate a document value."
  @spec validate_value(binary()) :: :ok | {:error, Error.t()}
  def validate_value(value) when is_binary(value) do
    max = max_value_bytes()

    if byte_size(value) <= max do
      :ok
    else
      {:error,
       Error.new(:value_too_large,
         message: "Document value exceeds the #{max}-byte limit"
       )}
    end
  end

  def validate_value(_value),
    do: {:error, Error.new(:invalid_argument, message: "Document value must be a binary")}

  @doc "Validate a subdocument path's container (used by the subdocument surface later)."
  @spec validate_path(binary()) :: :ok | {:error, Error.t()}
  def validate_path(path) when is_binary(path) and byte_size(path) <= 1_024, do: :ok

  def validate_path(_path),
    do: {:error, Error.new(:subdoc_invalid_path, message: "Subdocument path is too long")}
end
