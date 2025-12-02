defmodule CouchCorner.ConsistencyTest do
  use ExUnit.Case, async: false

  import CouchCorner.Consistency.TestSupport

  alias CouchCorner.Consistency
  alias CouchCorner.Core.{Error, MutationToken}
  alias CouchCorner.KV
  alias CouchCorner.Storage.{Pools, Sequencer}

  setup do
    reset!()
    :ok
  end

  test "every mutation returns a token, and sequences increase per vBucket" do
    tokens =
      for n <- 1..20 do
        {:ok, %{token: token}} = KV.upsert(ns(), "k#{n}", ~s|{"n": #{n}}|, datatype: 1)
        token
      end

    by_vbucket = Enum.group_by(tokens, & &1.vbucket)

    for {_vbucket, group} <- by_vbucket do
      sequences = Enum.map(group, & &1.sequence)
      assert sequences == Enum.sort(sequences)
      assert length(Enum.uniq(sequences)) == length(sequences)
      assert length(Enum.uniq_by(group, & &1.vbucket_uuid)) == 1
    end

    assert length(tokens) == 20
  end

  test "the token is visible after commit and its sequence matches the stored vector" do
    {:ok, %{token: token}} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)

    assert Consistency.satisfied?(token, ns())
    vectors = Consistency.marker(ns())
    assert vectors[token.vbucket].sequence >= token.sequence
    assert vectors[token.vbucket].uuid == token.vbucket_uuid
  end

  test "a token whose sequence does not exist yet is not satisfied" do
    {:ok, %{token: token}} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)
    ahead = %MutationToken{token | sequence: token.sequence + 1}

    refute Consistency.satisfied?(ahead, ns())

    assert {:error, %Error{kind: :timeout} = error} =
             Consistency.await(ahead, namespace: ns(), timeout_ms: 50)

    assert error.details.unseen =~ "#{ahead.vbucket}:"
  end

  test "a token from a previous vBucket incarnation is a mismatch, not a timeout" do
    {:ok, %{token: token}} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)
    stale = %MutationToken{token | vbucket_uuid: token.vbucket_uuid + 1}

    assert {:error, %Error{kind: :mutation_token_mismatch} = error} =
             Consistency.await(stale, namespace: ns(), timeout_ms: 50)

    assert error.details.expected_uuid == token.vbucket_uuid
  end

  test "an uncommitted mutation's token does not satisfy await until it commits" do
    # The sequence is allocated inside the mutation's transaction, so the row carrying it is
    # invisible until commit. That is the property at_plus relies on: waiting for the sequence
    # is waiting for visibility, not for an allocation counter. The test allocates a sequence in
    # an open transaction for the same reason a mutation would.
    test_pid = self()
    vbucket = 512

    writer =
      Task.async(fn ->
        Pools.transaction(:kv, fn conn ->
          %{sequence: sequence, uuid: uuid} = Sequencer.next!(conn, ns().bucket_id, vbucket)

          send(
            test_pid,
            {:token,
             %MutationToken{
               bucket: "default",
               vbucket: vbucket,
               vbucket_uuid: uuid,
               sequence: sequence
             }}
          )

          receive do: (:commit -> :ok)
          :ok
        end)
      end)

    assert_receive {:token, token}, 2_000

    refute Consistency.satisfied?(token, ns())

    assert {:error, %Error{kind: :timeout}} =
             Consistency.await(token, namespace: ns(), timeout_ms: 50)

    send(writer.pid, :commit)
    Task.await(writer, 5_000)

    assert :ok = Consistency.await(token, namespace: ns(), timeout_ms: 2_000)
    assert Consistency.satisfied?(token, ns())
  end

  test "await returns immediately for an already satisfied vector" do
    {:ok, %{token: token}} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)

    {elapsed_us, :ok} =
      :timer.tc(fn ->
        Consistency.await([token, token], namespace: ns(), timeout_ms: 5_000)
      end)

    assert elapsed_us < 500_000
  end

  test "a marker taken now is satisfied without waiting" do
    {:ok, _} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)
    marker = Consistency.marker(ns())

    assert :ok = Consistency.await(marker, namespace: ns(), timeout_ms: 0)
  end

  test "sequences live in PostgreSQL, so a different connection sees the same vector" do
    {:ok, %{token: token}} = KV.upsert(ns(), "a", ~s|{"n": 1}|, datatype: 1)

    # The allocation happened through the KV pool; the admin pool is a different set of
    # connections. There is no process-local sequence state to lose on restart, which is what
    # makes "the token survives a restart" true by construction rather than by a salvage step.
    %Postgrex.Result{rows: [[sequence, uuid]]} =
      Pools.query!(
        :admin,
        "SELECT last_seqno::text, vbucket_uuid FROM cc_system.mutation_sequences WHERE bucket_id = $1 AND vbucket = $2",
        [ns().bucket_id, token.vbucket]
      )

    assert String.to_integer(sequence) >= token.sequence
    assert uuid == token.vbucket_uuid

    # A fresh allocation for the same key continues from the persisted value: same vBucket,
    # same UUID, a higher sequence.
    {:ok, %{token: next}} = KV.upsert(ns(), "a", ~s|{"n": 2}|, datatype: 1)
    assert next.vbucket_uuid == token.vbucket_uuid
    assert next.sequence > token.sequence
  end

  test "visibility values parse, and an unknown one is refused" do
    assert {:ok, :none} = Consistency.visibility(nil)
    assert {:ok, :none} = Consistency.visibility("none")
    assert {:ok, :request_plus} = Consistency.visibility("request_plus")

    assert {:ok, {:at_plus, [token]}} =
             Consistency.visibility(%{"12:99" => 7})

    assert token.vbucket == 12
    assert token.vbucket_uuid == 99
    assert token.sequence == 7

    assert {:error, %Error{kind: :invalid_argument}} = Consistency.visibility("eventually")
    assert {:error, %Error{kind: :invalid_argument}} = Consistency.visibility(%{"nonsense" => 1})
  end

  test "ambiguous outcomes are classified, not guessed" do
    assert Consistency.classify(%Error{kind: :cas_mismatch}) == :not_applied
    assert Consistency.classify(:key_exists) == :not_applied
    assert Consistency.classify(:forbidden) == :not_applied
    assert Consistency.classify(:durability_impossible) == :not_applied
    assert Consistency.classify(:timeout) == :maybe_applied
    assert Consistency.classify(:temp_failure) == :maybe_applied
    assert Consistency.classify(:internal) == :maybe_applied
  end

  test "durability levels are checked against the deployment, not accepted on request" do
    assert :ok = Consistency.check_durability(:majority, durability_profile: "single-primary")

    assert {:error, %Error{kind: :durability_impossible}} =
             Consistency.check_durability(:persist_to_majority,
               durability_profile: "single-primary"
             )

    assert :ok =
             Consistency.check_durability(:persist_to_majority,
               durability_profile: "synchronous-replica"
             )

    assert {:error, %Error{kind: :durability_invalid_level}} =
             Consistency.check_durability(:some_new_level)
  end

  test "describe renders a vector the way an operator reads it" do
    assert Consistency.describe([
             %MutationToken{bucket: "b", vbucket: 3, vbucket_uuid: 9, sequence: 12}
           ]) ==
             "3:9:12"
  end
end
