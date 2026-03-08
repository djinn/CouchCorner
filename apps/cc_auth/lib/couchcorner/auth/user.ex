# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.User do
  @moduledoc """
  A user record as loaded from `cc_security.users`, with its resource-scoped grants attached.

  Password and SCRAM verifiers are part of the struct because authentication needs them, but
  `__struct__` is the only place they exist: nothing serialises this struct to HTTP or to the
  wire. The management API builds its own view (see `CouchCorner.Auth.Users.to_json/1`).
  """

  @type grant :: %{
          id: integer() | nil,
          role: String.t(),
          bucket: String.t() | nil,
          scope: String.t() | nil,
          collection: String.t() | nil
        }

  @type t :: %__MODULE__{
          id: integer() | nil,
          username: String.t(),
          display_name: String.t() | nil,
          roles: [String.t()],
          grants: [grant()],
          disabled: boolean(),
          password_verifier: String.t() | nil,
          scram_sha256_verifier: String.t() | nil,
          scram_sha512_verifier: String.t() | nil,
          last_login_at: DateTime.t() | nil,
          failed_login_count: non_neg_integer()
        }

  defstruct [
    :id,
    :username,
    :display_name,
    :password_verifier,
    :scram_sha256_verifier,
    :scram_sha512_verifier,
    :last_login_at,
    roles: [],
    grants: [],
    disabled: false,
    failed_login_count: 0
  ]

  @doc "Build a user from a `Postgrex.Result` row."
  @spec from_row(list()) :: t()
  def from_row([
        id,
        username,
        display_name,
        password_verifier,
        scram_sha256_verifier,
        scram_sha512_verifier,
        roles,
        disabled,
        last_login_at,
        failed_login_count
      ]) do
    %__MODULE__{
      id: id,
      username: username,
      display_name: display_name,
      password_verifier: password_verifier,
      scram_sha256_verifier: scram_sha256_verifier,
      scram_sha512_verifier: scram_sha512_verifier,
      roles: roles || [],
      disabled: disabled,
      last_login_at: last_login_at,
      failed_login_count: failed_login_count
    }
  end

  @doc "Stored SCRAM verifier for a mechanism."
  @spec scram_verifier(t(), atom()) :: String.t() | nil
  def scram_verifier(%__MODULE__{} = user, :sha256), do: user.scram_sha256_verifier
  def scram_verifier(%__MODULE__{} = user, :sha512), do: user.scram_sha512_verifier
end
