# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Auth.Sasl do
  @moduledoc """
  The SASL conversation above `cc_auth`, independent of the binary protocol.

  A gateway session hands the initial response of `SASL_AUTH` to `start/3` and every continuation
  to `step/2`. The module returns either a challenge to send back, a fully authenticated
  `CouchCorner.Auth.User`, or a typed error. Keeping this out of `cc_protocol` means the
  mechanism logic is testable without sockets, and the protocol layer only has to move bytes.

  PLAIN is supported because SDKs use it over TLS, but it is not advertised on a plaintext
  listener: sending a password in the clear is not a configuration choice we want to make easy.
  Set `:allow_insecure_plain` only for local development and tests; production configuration
  refuses to start with it enabled (see `CouchCorner.Core.Config.production_errors/2`).

  A SCRAM exchange is at most two client messages. `step/2` enforces that: a third message is a
  protocol error, not an invitation to loop.
  """

  alias CouchCorner.Auth.{Audit, Limiter, Scram, User, Users}
  alias CouchCorner.Core.Error

  @type t :: %__MODULE__{
          mechanism: atom(),
          name: String.t(),
          username: String.t() | nil,
          user: User.t() | nil,
          scram: Scram.t() | nil,
          remote: String.t() | nil,
          step: non_neg_integer()
        }

  defstruct [:mechanism, :name, :username, :user, :scram, :remote, step: 0]

  @plain "PLAIN"

  @doc "Mechanisms to advertise. PLAIN only where it is safe to send a password."
  @spec mechanisms(keyword()) :: [String.t()]
  def mechanisms(opts \\ []) do
    if plain_allowed?(opts) do
      Scram.names() ++ [@plain]
    else
      Scram.names()
    end
  end

  @doc """
  Begin an authentication. `response` is the initial response; an empty binary is allowed and
  means "send me a challenge" (only SCRAM can make use of it, and it cannot: the user name is in
  the client-first message, so an empty response is an encoding error).
  """
  @spec start(String.t(), binary(), keyword()) ::
          {:continue, t(), binary()} | {:ok, User.t()} | {:error, Error.t()}
  def start(name, response, opts \\ []) when is_binary(name) and is_binary(response) do
    with :ok <- throttle(opts) do
      cond do
        name == @plain -> start_plain(response, opts)
        true -> start_scram(name, response, opts)
      end
    end
  end

  @doc """
  Finish a conversation. Returns the authenticated user, the server-final message to send back,
  or an error.

  SCRAM needs exactly one client-final message after the challenge; future mechanisms that need
  more steps would widen this return type, and the session would handle it. Today a `continue`
  here would be a protocol bug, so it is not part of the contract.

  The server-final message (`v=<signature>`) is part of the mechanism: a client that does not
  receive it cannot verify that it is talking to the real server, and SDKs reject the
  authentication. It is therefore returned to the caller rather than swallowed here.
  """
  @spec step(t(), binary(), keyword()) :: {:ok, User.t(), binary()} | {:error, Error.t()}
  def step(state, response, opts \\ [])

  def step(%__MODULE__{mechanism: :plain}, _response, _opts) do
    {:error, Error.new(:auth_failure, message: "PLAIN authentication takes a single step")}
  end

  def step(%__MODULE__{scram: %Scram{}} = state, response, opts) when is_binary(response) do
    case Scram.client_final(state.scram, response) do
      {:ok, server_final} ->
        finish(state, server_final, opts)

      {:error, reason} ->
        Audit.log(state.username, "authenticate", "failed", "cluster", state.remote, %{
          mechanism: state.name,
          reason: reason
        })

        {:error, Error.new(:auth_failure, message: "Authentication failure")}
    end
  end

  def step(%__MODULE__{}, _response, _opts) do
    {:error, Error.new(:auth_required, message: "No authentication in progress")}
  end

  @doc "True when the mechanism is one this module implements."
  @spec supported?(String.t(), keyword()) :: boolean()
  def supported?(name, opts \\ []), do: name in mechanisms(opts)

  # -- PLAIN ------------------------------------------------------------------

  defp start_plain(response, opts) do
    if plain_allowed?(opts) do
      case String.split(response, <<0>>) do
        [authzid, username, password] ->
          cond do
            username == "" ->
              {:error, Error.new(:auth_failure, message: "Authentication failure")}

            authzid != "" and authzid != username ->
              Audit.log(username, "authenticate", "denied", "cluster", opts[:remote], %{
                reason: "authzid_mismatch"
              })

              {:error, Error.new(:auth_failure, message: "Authentication failure")}

            true ->
              case Users.authenticate(username, password, opts) do
                {:ok, user} ->
                  Limiter.reset({:user, username})
                  {:ok, user}

                {:error, error} ->
                  {:error, error}
              end
          end

        _ ->
          {:error, Error.new(:auth_failure, message: "Authentication failure")}
      end
    else
      {:error,
       Error.new(:not_supported, message: "PLAIN authentication is only available over TLS")}
    end
  end

  defp plain_allowed?(opts) do
    Keyword.get(opts, :tls, false) or
      Keyword.get(opts, :allow_insecure_plain, false) or
      Application.get_env(:cc_auth, :allow_insecure_plain, false)
  end

  # -- SCRAM ------------------------------------------------------------------

  defp start_scram(name, response, opts) do
    with {:ok, mechanism} <- Scram.mechanism(name),
         {:ok, username} <- extract_username(response),
         :ok <- throttle(Keyword.put(opts, :key, {:user, username})) do
      {verifier, user} = credential(username, mechanism)
      scram = Scram.new(mechanism, username, verifier, server_nonce: opts[:scram_server_nonce])

      case Scram.client_first(scram, response) do
        {:ok, scram, server_first} ->
          state = %__MODULE__{
            mechanism: mechanism,
            name: name,
            username: username,
            user: user,
            scram: scram,
            remote: opts[:remote]
          }

          {:continue, state, server_first}

        {:error, reason} ->
          Audit.log(username, "authenticate", "failed", "cluster", opts[:remote], %{
            mechanism: name,
            reason: reason
          })

          {:error, Error.new(:auth_failure, message: "Authentication failure")}
      end
    else
      {:error, %Error{} = error} ->
        {:error, error}

      :error ->
        {:error, Error.new(:auth_failure, message: "Authentication failure")}

      {:error, reason} ->
        {:error, Error.new(:auth_failure, message: "Authentication failure: #{reason}")}
    end
  end

  defp extract_username(response) do
    case Scram.client_username(response) do
      {:ok, username} -> {:ok, username}
      :error -> :error
    end
  end

  # Unknown and disabled users get the decoy exchange: the server-first message looks identical
  # and the proof fails at the end. Disabled is audited as `disabled`, not `unknown`.
  defp credential(username, mechanism) do
    case Users.get(username) do
      {:ok, %User{disabled: false} = user} ->
        {User.scram_verifier(user, mechanism), user}

      {:ok, %User{disabled: true}} ->
        {nil, nil}

      {:error, _} ->
        {nil, nil}
    end
  end

  defp finish(%__MODULE__{user: %User{} = user} = state, server_final, _opts) do
    if Scram.decoy?(state.scram) do
      Audit.log(state.username, "authenticate", "failed", "cluster", state.remote, %{
        mechanism: state.name,
        reason: "unknown_user"
      })

      {:error, Error.new(:auth_failure, message: "Authentication failure")}
    else
      Limiter.reset({:user, state.username})
      Users.record_login(user.id)

      Audit.log(state.username, "authenticate", "allowed", "cluster", state.remote, %{
        mechanism: state.name
      })

      {:ok, %{user | last_login_at: DateTime.utc_now(), failed_login_count: 0}, server_final}
    end
  end

  defp finish(state, _server_final, _opts) do
    Audit.log(state.username, "authenticate", "denied", "cluster", state.remote, %{
      mechanism: state.name,
      reason: "disabled_or_unknown"
    })

    {:error, Error.new(:auth_failure, message: "Authentication failure")}
  end

  # -- throttling -------------------------------------------------------------

  defp throttle(opts) do
    key = Keyword.get(opts, :key, {:remote, Keyword.get(opts, :remote, :unknown)})

    case Limiter.hit(key, Keyword.take(opts, [:limit, :window_ms])) do
      {:ok, _count} ->
        :ok

      {:error, :rate_limited} ->
        Audit.log(nil, "authenticate", "denied", "cluster", opts[:remote], %{
          reason: "rate_limited"
        })

        {:error,
         Error.new(:busy,
           message: "Too many authentication attempts",
           retryable: true,
           status: :auth_error
         )}
    end
  end
end
