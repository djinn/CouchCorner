# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Scram do
  @moduledoc """
  Server side of SCRAM-SHA-256 and SCRAM-SHA-512 (RFC 5802, RFC 7677).

  The module is a two-step state machine. `new/3` binds a mechanism, a user name and the stored
  verifier; `client_first/2` consumes the client-first message and produces the server-first
  message; `client_final/2` verifies the client proof and produces the server-final message.

      state = Scram.new(:sha256, "application", verifier)
      {:ok, state, server_first} = Scram.client_first(state, client_first_message)
      {:ok, server_final} = Scram.client_final(state, client_final_message)

  Two decisions are worth recording.

  **Unknown users are not distinguished.** If there is no verifier, `new/3` derives a decoy
  verifier from the user name so the server-first message has the same shape and the exchange
  costs the same. The proof then fails, and the caller answers `invalid-proof` — never
  `unknown-user`. Couchbase's own error for this is also deliberately uninformative, and a
  login endpoint that enumerates users is a vulnerability, not a feature.

  **Channel binding is not implemented, and it is not advertised.** We accept the `n` and `y`
  GS2 flags (a client that *could* bind but believes the server cannot), and reject `p=` with
  `channel-binding-not-supported`. Accepting `y` is correct here: we do not advertise
  `-PLUS` mechanisms, so a client is entitled to fall back.

  Verifier storage format, one row per mechanism:

      <iterations>$<salt-base64>$<stored-key-base64>$<server-key-base64>

  `StoredKey = H(ClientKey)` and `ServerKey = HMAC(SaltedPassword, "Server Key")`, which is
  exactly what RFC 5802 section 3 requires and what per-user salts buy us: two users with the
  same password do not share a verifier, and a dump of the users table cannot be replayed
  against another CouchCorner installation without also knowing the plaintext.
  """

  @type mechanism :: :sha256 | :sha512

  @type t :: %__MODULE__{
          mechanism: mechanism(),
          hash: :sha256 | :sha512,
          username: String.t(),
          iterations: pos_integer(),
          salt: binary(),
          stored_key: binary(),
          server_key: binary(),
          decoy?: boolean(),
          client_first_bare: binary() | nil,
          server_first: binary() | nil,
          combined_nonce: binary() | nil,
          gs2_header: binary() | nil,
          server_nonce: binary() | nil
        }

  defstruct [
    :mechanism,
    :hash,
    :username,
    :iterations,
    :salt,
    :stored_key,
    :server_key,
    :client_first_bare,
    :server_first,
    :combined_nonce,
    :gs2_header,
    :server_nonce,
    decoy?: false
  ]

  @default_iterations 15_000
  @max_iterations 1_000_000
  @nonce_bytes 18
  @min_nonce_length 8

  @mechanisms %{
    sha256: %{name: "SCRAM-SHA-256", hash: :sha256, key_bytes: 32},
    sha512: %{name: "SCRAM-SHA-512", hash: :sha512, key_bytes: 64}
  }

  @doc "Mechanism names in the order they are advertised by SASL_LIST_MECHS."
  @spec names() :: [String.t()]
  def names, do: Enum.map([:sha512, :sha256], &mechanism_name/1)

  @doc "Wire name for a mechanism atom."
  @spec mechanism_name(mechanism()) :: String.t()
  def mechanism_name(mechanism) when is_map_key(@mechanisms, mechanism) do
    @mechanisms[mechanism].name
  end

  @doc "Parse a wire mechanism name. Returns `:error` for anything not implemented."
  @spec mechanism(String.t()) :: {:ok, mechanism()} | :error
  def mechanism(name) when is_binary(name) do
    case Enum.find(@mechanisms, fn {_key, spec} -> spec.name == name end) do
      {key, _spec} -> {:ok, key}
      nil -> :error
    end
  end

  @doc "Number of key bytes for a mechanism (32 for SHA-256, 64 for SHA-512)."
  @spec key_bytes(mechanism()) :: pos_integer()
  def key_bytes(mechanism), do: @mechanisms[mechanism].key_bytes

  @doc "Default iteration count for new verifiers."
  @spec default_iterations() :: pos_integer()
  def default_iterations, do: @default_iterations

  @doc """
  Produce a stored verifier for `password`. Options: `:iterations`, `:salt` (both mostly for
  tests and for rotation, where the same salt must be reused across mechanisms).
  """
  @spec hash(String.t(), mechanism(), keyword()) :: String.t()
  def hash(password, mechanism, opts \\ []) when is_binary(password) do
    iterations = Keyword.get(opts, :iterations, @default_iterations)
    salt = Keyword.get(opts, :salt, :crypto.strong_rand_bytes(16))
    salt_password(password, mechanism, salt, iterations)
  end

  @doc "Build a verifier from an explicit salt and iteration count."
  @spec salt_password(String.t(), mechanism(), binary(), pos_integer()) :: String.t()
  def salt_password(password, mechanism, salt, iterations)
      when is_binary(password) and is_binary(salt) and is_integer(iterations) and iterations > 0 do
    spec = Map.fetch!(@mechanisms, mechanism)

    salted = :crypto.pbkdf2_hmac(spec.hash, password, salt, iterations, spec.key_bytes)
    client_key = :crypto.mac(:hmac, spec.hash, salted, "Client Key")
    stored_key = :crypto.hash(spec.hash, client_key)
    server_key = :crypto.mac(:hmac, spec.hash, salted, "Server Key")

    Enum.join(
      [
        Integer.to_string(iterations),
        Base.encode64(salt),
        Base.encode64(stored_key),
        Base.encode64(server_key)
      ],
      "$"
    )
  end

  @doc """
  Start a server exchange. `verifier` is the stored string for this user and mechanism, or `nil`
  when the user does not exist (or has no SCRAM credential).
  """
  @spec new(mechanism(), String.t(), String.t() | nil) :: t()
  def new(mechanism, username, verifier \\ nil, opts \\ [])
      when is_map_key(@mechanisms, mechanism) and is_binary(username) do
    case parse_verifier(verifier, mechanism) do
      {:ok, iterations, salt, stored_key, server_key} ->
        %__MODULE__{
          mechanism: mechanism,
          hash: @mechanisms[mechanism].hash,
          username: username,
          iterations: iterations,
          salt: salt,
          stored_key: stored_key,
          server_key: server_key,
          server_nonce: Keyword.get(opts, :server_nonce)
        }

      :error ->
        # Deterministic decoy: the same user name always produces the same salt, so an observer
        # cannot tell a retry against a missing user from a retry against a real one.
        salt = :crypto.hash(:sha256, "couchcorner-scram-decoy:" <> username)
        salt = binary_part(salt, 0, 16)

        %__MODULE__{
          mechanism: mechanism,
          hash: @mechanisms[mechanism].hash,
          username: username,
          iterations: @default_iterations,
          salt: salt,
          stored_key: :crypto.strong_rand_bytes(key_bytes(mechanism)),
          server_key: :crypto.strong_rand_bytes(key_bytes(mechanism)),
          server_nonce: Keyword.get(opts, :server_nonce),
          decoy?: true
        }
    end
  end

  @doc """
  Extract the claimed user name from a client-first message, without verifying anything.

  The caller needs it to load the right verifier. A malformed message returns `:error`; it must
  not be treated as an empty user name.
  """
  @spec client_username(binary()) :: {:ok, String.t()} | :error
  def client_username(message) when is_binary(message) do
    with {:ok, _gs2_header, bare} <- split_gs2_header(message),
         {:ok, attrs} <- parse_attributes(bare),
         {:ok, username} <- fetch_attr(attrs, "n") do
      {:ok, username}
    else
      _ -> :error
    end
  end

  @doc "Parse a stored verifier. Anything malformed is treated as 'no credential'."
  @spec parse_verifier(String.t() | nil, mechanism()) ::
          {:ok, pos_integer(), binary(), binary(), binary()} | :error
  def parse_verifier(verifier, mechanism)
      when is_binary(verifier) and is_map_key(@mechanisms, mechanism) do
    case String.split(verifier, "$") do
      [iterations, salt, stored_key, server_key] ->
        with {iterations, ""} <- Integer.parse(iterations),
             true <- iterations > 0 and iterations <= @max_iterations,
             {:ok, salt} <- Base.decode64(salt),
             true <- byte_size(salt) >= 8,
             {:ok, stored_key} <- Base.decode64(stored_key),
             {:ok, server_key} <- Base.decode64(server_key),
             size = key_bytes(mechanism),
             true <- byte_size(stored_key) == size and byte_size(server_key) == size do
          {:ok, iterations, salt, stored_key, server_key}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end

  def parse_verifier(_verifier, _mechanism), do: :error

  @doc """
  Consume the client-first message and return the server-first message.

  Errors are returned as atoms that map onto RFC error codes through `error_message/1`.
  """
  @spec client_first(t(), binary()) :: {:ok, t(), binary()} | {:error, atom()}
  def client_first(%__MODULE__{} = state, message) when is_binary(message) do
    with {:ok, gs2_header, bare} <- split_gs2_header(message),
         {:ok, attrs} <- parse_attributes(bare),
         {:ok, username} <- fetch_attr(attrs, "n"),
         {:ok, client_nonce} <- fetch_attr(attrs, "r"),
         :ok <- check_nonce(client_nonce) do
      # The user name in the client-first message must agree with the verifier we loaded.
      # SASLprep is not applied: we compare the exact bytes the client will repeat in the
      # AuthMessage, and the store keys users by the same exact bytes.
      if username == state.username do
        combined_nonce = client_nonce <> (state.server_nonce || server_nonce())
        server_first = server_first(state, combined_nonce)

        {:ok,
         %{
           state
           | client_first_bare: bare,
             server_first: server_first,
             combined_nonce: combined_nonce,
             gs2_header: gs2_header
         }, server_first}
      else
        {:error, :invalid_proof}
      end
    end
  end

  @doc """
  Consume the client-final message, verify the proof and return the server-final message.
  """
  @spec client_final(t(), binary()) :: {:ok, binary()} | {:error, atom()}
  def client_final(%__MODULE__{server_first: server_first} = state, message)
      when is_binary(server_first) and is_binary(message) do
    with {:ok, without_proof, binding, nonce, proof} <- split_client_final(message),
         :ok <- check_binding(state, binding),
         :ok <- check_nonce_echo(state, nonce),
         :ok <- check_proof_length(state, proof) do
      auth_message =
        state.client_first_bare <> "," <> server_first <> "," <> without_proof

      client_signature = :crypto.mac(:hmac, state.hash, state.stored_key, auth_message)
      client_key = :crypto.exor(proof, client_signature)

      if secure_compare(:crypto.hash(state.hash, client_key), state.stored_key) and
           not state.decoy? do
        server_signature = :crypto.mac(:hmac, state.hash, state.server_key, auth_message)
        {:ok, "v=" <> Base.encode64(server_signature)}
      else
        {:error, :invalid_proof}
      end
    end
  end

  def client_final(%__MODULE__{}, _message), do: {:error, :bad_sequence}

  @doc "RFC 5802 error message for an exchange failure. Never says `unknown-user`."
  @spec error_message(atom()) :: binary()
  def error_message(:invalid_proof), do: "e=invalid-proof"
  def error_message(:invalid_encoding), do: "e=invalid-encoding"
  def error_message(:channel_binding_not_supported), do: "e=channel-binding-not-supported"
  def error_message(:extensions_not_supported), do: "e=extensions-not-supported"
  def error_message(:bad_sequence), do: "e=other-error"
  def error_message(_reason), do: "e=other-error"

  @doc "True when the exchange used a decoy verifier (i.e. the user is unknown)."
  @spec decoy?(t()) :: boolean()
  def decoy?(%__MODULE__{decoy?: decoy}), do: decoy

  # -- message construction ---------------------------------------------------

  defp server_first(state, nonce) do
    "r=" <>
      nonce <>
      ",s=" <>
      Base.encode64(state.salt) <>
      ",i=" <> Integer.to_string(state.iterations)
  end

  defp server_nonce do
    @nonce_bytes
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  # -- parsing ----------------------------------------------------------------

  # gs2-header = gs2-cbind-flag "," [ authzid ] ","
  defp split_gs2_header(<<"n,", rest::binary>>), do: split_authzid("n,", rest)
  defp split_gs2_header(<<"y,", rest::binary>>), do: split_authzid("y,", rest)
  defp split_gs2_header(<<"p=", _rest::binary>>), do: {:error, :channel_binding_not_supported}
  defp split_gs2_header(_message), do: {:error, :invalid_encoding}

  defp split_authzid(prefix, rest) do
    case String.split(rest, ",", parts: 2) do
      [_authzid, bare] -> {:ok, prefix <> ",", bare}
      _ -> {:error, :invalid_encoding}
    end
  end

  defp parse_attributes(message) do
    message
    |> String.split(",")
    |> Enum.reduce_while({:ok, %{}}, fn attribute, {:ok, acc} ->
      case String.split(attribute, "=", parts: 2) do
        [key, value] when key != "" -> {:cont, {:ok, Map.put(acc, key, value)}}
        _ -> {:halt, {:error, :invalid_encoding}}
      end
    end)
  end

  defp fetch_attr(attrs, key) do
    case Map.fetch(attrs, key) do
      {:ok, value} when value != "" -> {:ok, value}
      _ -> {:error, :invalid_encoding}
    end
  end

  defp check_nonce(nonce) when byte_size(nonce) >= @min_nonce_length do
    if String.contains?(nonce, ","), do: {:error, :invalid_encoding}, else: :ok
  end

  defp check_nonce(_nonce), do: {:error, :invalid_encoding}

  # client-final-message = channel-binding "," nonce ["," extensions] "," proof
  defp split_client_final(message) do
    case :binary.matches(message, ",p=") do
      [] ->
        {:error, :invalid_encoding}

      matches ->
        {start, _length} = List.last(matches)
        without_proof = binary_part(message, 0, start)
        proof = binary_part(message, start + 3, byte_size(message) - start - 3)

        with {:ok, attrs} <- parse_attributes(without_proof),
             {:ok, binding} <- fetch_attr(attrs, "c"),
             {:ok, nonce} <- fetch_attr(attrs, "r"),
             {:ok, proof} <- Base.decode64(proof) do
          {:ok, without_proof, binding, nonce, proof}
        else
          _ -> {:error, :invalid_encoding}
        end
    end
  end

  defp check_binding(%__MODULE__{gs2_header: header}, binding) when is_binary(header) do
    if secure_compare(binding, Base.encode64(header)),
      do: :ok,
      else: {:error, :invalid_proof}
  end

  defp check_nonce_echo(%__MODULE__{combined_nonce: expected}, nonce) when is_binary(expected) do
    if secure_compare(nonce, expected), do: :ok, else: {:error, :invalid_proof}
  end

  defp check_proof_length(%__MODULE__{mechanism: mechanism}, proof) do
    if byte_size(proof) == key_bytes(mechanism), do: :ok, else: {:error, :invalid_proof}
  end

  defp secure_compare(left, right) when byte_size(left) == byte_size(right),
    do: :crypto.hash_equals(left, right)

  defp secure_compare(_left, _right), do: false

  @doc """
  Authorise a SCRAM verifier rotation: a new verifier must still accept the password. Used by
  the `doctor` path so a rotation cannot silently lock an operator out.
  """
  @spec verify_password(String.t(), mechanism(), String.t()) :: boolean()
  def verify_password(password, mechanism, verifier) when is_binary(password) do
    case parse_verifier(verifier, mechanism) do
      {:ok, iterations, salt, stored_key, _server_key} ->
        spec = Map.fetch!(@mechanisms, mechanism)

        salted = :crypto.pbkdf2_hmac(spec.hash, password, salt, iterations, spec.key_bytes)
        client_key = :crypto.mac(:hmac, spec.hash, salted, "Client Key")
        secure_compare(:crypto.hash(spec.hash, client_key), stored_key)

      :error ->
        false
    end
  end
end
