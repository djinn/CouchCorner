defmodule CouchCorner.Auth.ScramTest do
  use ExUnit.Case, async: true

  alias CouchCorner.Auth.Scram

  # RFC 7677, section 3: SCRAM-SHA-256 with username "user" and password "pencil".
  @rfc_password "pencil"
  @rfc_salt Base.decode64!("W22ZaJ0SNY7soEsUEjb6gQ==")
  @rfc_iterations 4_096
  @client_nonce "rOprNGfwEbeRWgbNEkqO"
  @server_nonce "%hvYDpWUa2RaTCAfuxFIlj)hNlF$k0"
  @combined_nonce @client_nonce <> @server_nonce
  @rfc_proof "dHzbZapWIk4jUhN+Ute9ytag9zjfMHgsqmmiz7AndVQ="
  @rfc_server_signature "6rriTRBi23WpRR/wtup+mMhUZUn/dB5nLTJRsjl95G4="

  describe "SHA-256" do
    test "reproduces the RFC 7677 exchange byte for byte" do
      verifier = Scram.salt_password(@rfc_password, :sha256, @rfc_salt, @rfc_iterations)
      state = Scram.new(:sha256, "user", verifier, server_nonce: @server_nonce)

      client_first = "n,,n=user,r=" <> @client_nonce
      assert {:ok, state, server_first} = Scram.client_first(state, client_first)

      assert server_first ==
               "r=" <>
                 @combined_nonce <> ",s=" <> Base.encode64(@rfc_salt) <> ",i=4096"

      without_proof = "c=biws,r=" <> @combined_nonce
      auth_message = "n=user,r=" <> @client_nonce <> "," <> server_first <> "," <> without_proof

      proof =
        client_proof(@rfc_password, :sha256, @rfc_salt, @rfc_iterations, auth_message)

      assert Base.encode64(proof) == @rfc_proof

      client_final = without_proof <> ",p=" <> Base.encode64(proof)

      assert {:ok, server_final} = Scram.client_final(state, client_final)
      assert server_final == "v=" <> @rfc_server_signature
    end

    test "round trip with a freshly generated verifier" do
      verifier = Scram.hash("correct horse battery staple", :sha256, iterations: 1_000)
      assert {:ok, "v=" <> _signature} = exchange(verifier, :sha256, "correct horse battery staple")
    end

    test "a wrong password fails the proof" do
      verifier = Scram.hash("right", :sha256, iterations: 1_000)
      assert exchange(verifier, :sha256, "wrong") == {:error, :invalid_proof}
    end

    test "an unknown user gets a decoy exchange and the same failure" do
      state = Scram.new(:sha256, "nobody", nil)
      assert Scram.decoy?(state)

      client_first = "n,,n=nobody,r=abcdefghij"
      assert {:ok, state, server_first} = Scram.client_first(state, client_first)
      assert server_first =~ "s="
      assert server_first =~ "i="

      with_proof = client_final_for("anything", :sha256, state, client_first, server_first)
      assert {:error, :invalid_proof} = Scram.client_final(state, with_proof)
    end

    test "the decoy salt is stable per user name and differs between users" do
      assert Scram.new(:sha256, "alice", nil).salt == Scram.new(:sha256, "alice", nil).salt
      refute Scram.new(:sha256, "alice", nil).salt == Scram.new(:sha256, "bob", nil).salt
    end

    test "channel binding is refused rather than ignored" do
      state = Scram.new(:sha256, "user", Scram.hash("pencil", :sha256, iterations: 1_000))

      assert {:error, :channel_binding_not_supported} =
               Scram.client_first(state, "p=tls-unique,,n=user,r=abcdefghij")
    end

    test "a nonce that does not echo the server nonce is rejected" do
      verifier = Scram.hash("pencil", :sha256, iterations: 1_000)
      state = Scram.new(:sha256, "user", verifier)

      client_first = "n,,n=user,r=abcdefghij"
      {:ok, state, server_first} = Scram.client_first(state, client_first)

      without_proof = "c=biws,r=not-the-nonce"
      client_final = without_proof <> ",p=" <> Base.encode64(:binary.copy(<<1>>, 32))
      assert {:error, :invalid_proof} = Scram.client_final(state, client_final)
      assert server_first =~ "r=abcdefghij"
    end

    test "a proof of the wrong length is rejected before any HMAC work" do
      state = Scram.new(:sha256, "user", Scram.hash("pencil", :sha256, iterations: 1_000))
      {:ok, state, _server_first} = Scram.client_first(state, "n,,n=user,r=abcdefghij")

      client_final = "c=biws,r=" <> state.combined_nonce <> ",p=" <> Base.encode64(<<1, 2, 3>>)
      assert {:error, :invalid_proof} = Scram.client_final(state, client_final)
    end

    test "a client-first message for another user is refused" do
      state = Scram.new(:sha256, "user", Scram.hash("pencil", :sha256, iterations: 1_000))

      assert {:error, :invalid_proof} =
               Scram.client_first(state, "n,,n=someone-else,r=abcdefghij")
    end

    test "the exchange cannot be finished out of order" do
      state = Scram.new(:sha256, "user", Scram.hash("pencil", :sha256, iterations: 1_000))
      assert {:error, :bad_sequence} = Scram.client_final(state, "c=biws,r=x,p=AAAA")
    end
  end

  describe "SHA-512" do
    test "round trip with a freshly generated verifier" do
      verifier = Scram.hash("pencil", :sha512, iterations: 1_000)
      assert {:ok, "v=" <> _signature} = exchange(verifier, :sha512, "pencil")
    end

    test "verifiers are not interchangeable between mechanisms" do
      verifier = Scram.hash("pencil", :sha512, iterations: 1_000)
      state = Scram.new(:sha256, "user", verifier)

      # A 64-byte SHA-512 verifier is not a valid SHA-256 verifier: the key length is part of
      # the contract, so it is treated as "no credential" and the exchange fails.
      assert Scram.decoy?(state)
      assert exchange_state(state, "pencil") == {:error, :invalid_proof}
    end
  end

  describe "verifier handling" do
    test "malformed verifiers fail closed" do
      for bad <- [
            nil,
            "",
            "not-a-verifier",
            "0$AAAA$AAAA$AAAA",
            "1000$!!!!$AAAA$AAAA",
            "lots$AAAA$AAAA$AAAA",
            "1000$AAAA$AAAA$AAAA$extra"
          ] do
        assert :error = Scram.parse_verifier(bad, :sha256)
      end
    end

    test "verify_password agrees with the exchange" do
      verifier = Scram.hash("pencil", :sha256, iterations: 1_000)
      assert Scram.verify_password("pencil", :sha256, verifier)
      refute Scram.verify_password("pencil ", :sha256, verifier)
      refute Scram.verify_password("pencil", :sha256, "garbage")
    end

    test "mechanism names are the wire names" do
      assert Scram.mechanism("SCRAM-SHA-256") == {:ok, :sha256}
      assert Scram.mechanism("SCRAM-SHA-512") == {:ok, :sha512}
      assert Scram.mechanism("SCRAM-SHA-1") == :error
      assert Scram.names() == ["SCRAM-SHA-512", "SCRAM-SHA-256"]
    end

    test "error messages never disclose whether a user exists" do
      for reason <- [:invalid_proof, :invalid_encoding, :bad_sequence, :whatever] do
        refute Scram.error_message(reason) =~ "unknown-user"
        assert Scram.error_message(reason) =~ "e="
      end
    end
  end

  # -- a minimal SCRAM client -------------------------------------------------

  defp exchange(verifier, mechanism, password) do
    exchange_state(Scram.new(mechanism, "user", verifier), password)
  end

  defp exchange_state(state, password) do
    client_first = "n,,n=user,r=abcdefghij"
    {:ok, state, server_first} = Scram.client_first(state, client_first)
    client_final = client_final_for(password, state.mechanism, state, client_first, server_first)
    Scram.client_final(state, client_final)
  end

  defp client_final_for(password, mechanism, state, client_first, server_first) do
    bare = client_first |> String.split(",", parts: 3) |> List.last()
    without_proof = "c=biws,r=" <> state.combined_nonce
    auth_message = bare <> "," <> server_first <> "," <> without_proof

    proof = client_proof(password, mechanism, state.salt, state.iterations, auth_message)
    without_proof <> ",p=" <> Base.encode64(proof)
  end

  defp client_proof(password, mechanism, salt, iterations, auth_message) do
    hash = if mechanism == :sha512, do: :sha512, else: :sha256
    key_bytes = Scram.key_bytes(mechanism)

    salted = :crypto.pbkdf2_hmac(hash, password, salt, iterations, key_bytes)
    client_key = :crypto.mac(:hmac, hash, salted, "Client Key")
    stored_key = :crypto.hash(hash, client_key)
    signature = :crypto.mac(:hmac, hash, stored_key, auth_message)
    :crypto.exor(client_key, signature)
  end
end
