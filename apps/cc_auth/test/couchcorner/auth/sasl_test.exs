defmodule CouchCorner.Auth.SaslTest do
  use ExUnit.Case, async: false

  @moduletag :integration

  alias CouchCorner.Auth.{Limiter, Sasl, Scram, TestSupport, Users}

  @client_nonce "clientnonce1234"

  setup do
    TestSupport.reset!()
    Limiter.reset_all()
    :ok
  end

  describe "PLAIN" do
    test "is not advertised and not accepted without TLS" do
      refute "PLAIN" in Sasl.mechanisms(tls: false)
      assert "PLAIN" in Sasl.mechanisms(tls: true)

      TestSupport.user!("application", "hunter2")

      assert {:error, %{kind: :not_supported}} =
               Sasl.start("PLAIN", plain("application", "hunter2"), tls: false)
    end

    test "authenticates over TLS in a single step" do
      TestSupport.user!("application", "hunter2", roles: ["data_reader"])

      assert {:ok, user} = Sasl.start("PLAIN", plain("application", "hunter2"), tls: true)
      assert user.username == "application"
      assert user.roles == ["data_reader"]
    end

    test "rejects a wrong password and an authzid mismatch" do
      TestSupport.user!("application", "hunter2")

      assert {:error, %{kind: :auth_failure}} =
               Sasl.start("PLAIN", plain("application", "wrong"), tls: true)

      assert {:error, %{kind: :auth_failure}} =
               Sasl.start("PLAIN", plain("root", "hunter2", "application"), tls: true)
    end

    test "rejects malformed responses instead of treating them as empty credentials" do
      assert {:error, %{kind: :auth_failure}} = Sasl.start("PLAIN", "no-nul-bytes", tls: true)
      assert {:error, %{kind: :auth_failure}} = Sasl.start("PLAIN", <<0, 0, 0>>, tls: true)
    end
  end

  describe "SCRAM" do
    test "completes the exchange and returns the user" do
      TestSupport.user!("application", "hunter2", roles: ["query_select"])

      assert {:continue, state, server_first} =
               Sasl.start("SCRAM-SHA-256", client_first("application"), remote: "10.0.0.1")

      assert server_first =~ "r=" <> @client_nonce

      assert {:ok, user, server_final} = Sasl.step(state, client_final(state, "hunter2"))
      # A SCRAM client verifies the server, so the server-final signature is part of the
      # contract rather than optional decoration.
      assert server_final == "v=" <> Base.encode64(server_signature(state, "hunter2"))
      assert user.username == "application"
      assert user.roles == ["query_select"]
      assert {:ok, reloaded} = Users.get("application")
      refute is_nil(reloaded.last_login_at)
    end

    test "supports SCRAM-SHA-512" do
      TestSupport.user!("application", "hunter2")

      assert {:continue, state, _server_first} =
               Sasl.start("SCRAM-SHA-512", client_first("application"))

      assert {:ok, user, server_final} = Sasl.step(state, client_final(state, "hunter2", :sha512))
      assert server_final == "v=" <> Base.encode64(server_signature(state, "hunter2", :sha512))
      assert user.username == "application"
    end

    test "a wrong password fails at the second step" do
      TestSupport.user!("application", "hunter2")

      {:continue, state, _server_first} = Sasl.start("SCRAM-SHA-256", client_first("application"))

      assert {:error, %{kind: :auth_failure}} = Sasl.step(state, client_final(state, "wrong"))
    end

    test "an unknown user gets the same shape of exchange and the same failure" do
      assert {:continue, state, server_first} =
               Sasl.start("SCRAM-SHA-256", client_first("ghost"))

      assert server_first =~ ",i="
      assert {:error, %{kind: :auth_failure}} = Sasl.step(state, client_final(state, "hunter2"))
    end

    test "a disabled user is refused even with the correct password" do
      TestSupport.user!("application", "hunter2")
      {:ok, _} = Users.set_disabled("application", true)

      {:continue, state, _} = Sasl.start("SCRAM-SHA-256", client_first("application"))
      assert {:error, %{kind: :auth_failure}} = Sasl.step(state, client_final(state, "hunter2"))
    end

    test "an unimplemented mechanism fails before parsing the response" do
      assert {:error, %{kind: :auth_failure}} = Sasl.start("SCRAM-SHA-1", "garbage")
      refute Sasl.supported?("SCRAM-SHA-1")
    end

    test "a malformed client-first message is an authentication failure" do
      assert {:error, %{kind: :auth_failure}} = Sasl.start("SCRAM-SHA-256", "not-scram")
    end

    test "attempts are rate limited per remote address" do
      TestSupport.user!("application", "hunter2")
      opts = [remote: "10.0.0.9", limit: 1, window_ms: 60_000]

      assert {:continue, _state, _} = Sasl.start("SCRAM-SHA-256", client_first("application"), opts)

      assert {:error, %{kind: :busy, retryable: true}} =
               Sasl.start("SCRAM-SHA-256", client_first("application"), opts)
    end
  end

  test "advertised mechanisms are implemented" do
    for name <- Sasl.mechanisms(tls: true), do: assert(Sasl.supported?(name, tls: true))

    assert Sasl.mechanisms(tls: false) == ["SCRAM-SHA-512", "SCRAM-SHA-256"]
  end

  # -- a minimal client -------------------------------------------------------

  defp plain(username, password, authzid \\ ""),
    do: authzid <> <<0>> <> username <> <<0>> <> password

  defp client_first(username), do: "n,,n=#{username},r=#{@client_nonce}"

  defp client_final(state, password, mechanism \\ :sha256) do
    server_first = state.scram.server_first
    without_proof = "c=biws,r=" <> state.scram.combined_nonce
    bare = "n=" <> state.username <> ",r=" <> @client_nonce
    auth_message = bare <> "," <> server_first <> "," <> without_proof

    hash = if mechanism == :sha512, do: :sha512, else: :sha256
    key_bytes = Scram.key_bytes(mechanism)

    salted =
      :crypto.pbkdf2_hmac(hash, password, state.scram.salt, state.scram.iterations, key_bytes)

    client_key = :crypto.mac(:hmac, hash, salted, "Client Key")
    stored_key = :crypto.hash(hash, client_key)
    signature = :crypto.mac(:hmac, hash, stored_key, auth_message)
    proof = :crypto.exor(client_key, signature)

    without_proof <> ",p=" <> Base.encode64(proof)
  end

  defp server_signature(state, password, mechanism \\ :sha256) do
    hash = if mechanism == :sha512, do: :sha512, else: :sha256

    salted =
      :crypto.pbkdf2_hmac(
        hash,
        password,
        state.scram.salt,
        state.scram.iterations,
        Scram.key_bytes(mechanism)
      )

    server_key = :crypto.mac(:hmac, hash, salted, "Server Key")

    without_proof = "c=biws,r=" <> state.scram.combined_nonce
    bare = "n=" <> state.username <> ",r=" <> @client_nonce
    auth_message = bare <> "," <> state.scram.server_first <> "," <> without_proof

    :crypto.mac(:hmac, hash, server_key, auth_message)
  end
end
