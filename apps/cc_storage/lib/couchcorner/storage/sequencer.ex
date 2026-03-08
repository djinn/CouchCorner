# Copyright (c) 2024-2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Sequencer do
  @moduledoc """
  Allocation of per-vBucket mutation sequence numbers.

  The sequence row is updated inside the caller's transaction, under a row lock. That makes
  sequence order agree with commit order for a vBucket, which is the property DCP checkpoints and
  `at_plus` scan vectors depend on (`docs/decisions/0007-mutation-sequences.md`).

  This module deliberately has no process state: sequence state belongs to PostgreSQL, and a
  gateway restart must not be able to rewind it.
  """

  alias CouchCorner.Storage.{Numeric, Pools}

  @type allocation :: %{sequence: non_neg_integer(), uuid: integer()}

  @doc """
  Allocate the next sequence number for `(bucket_id, vbucket)`. Must be called inside a
  transaction; the row lock is released at commit or rollback, together with the mutation.

  `conn` is either a checked-out `Postgrex` connection or a pool name. Callers inside a
  transaction **must** pass the connection: checking out a second connection from the same pool
  while holding one is how a pool deadlocks under load.
  """
  @spec next!(Postgrex.conn() | atom(), integer(), 0..1023) :: allocation()
  def next!(conn, bucket_id, vbucket) do
    %Postgrex.Result{rows: [[seqno, uuid]]} =
      Postgrex.query!(
        conn,
        """
        INSERT INTO cc_system.mutation_sequences (bucket_id, vbucket, last_seqno, vbucket_uuid)
        VALUES ($1, $2, 1, floor(random() * 9223372036854775806)::bigint + 1)
        ON CONFLICT (bucket_id, vbucket) DO UPDATE
          SET last_seqno = cc_system.mutation_sequences.last_seqno + 1,
              updated_at = now()
        RETURNING last_seqno::text, vbucket_uuid
        """,
        [bucket_id, vbucket]
      )

    %{sequence: Numeric.parse!(seqno), uuid: uuid}
  end

  @doc "Highest allocated sequence number for a vBucket (0 when no mutation has happened)."
  @spec current(atom(), integer(), 0..1023) :: non_neg_integer()
  def current(pool, bucket_id, vbucket) do
    case Pools.query(
           pool,
           "SELECT last_seqno::text FROM cc_system.mutation_sequences WHERE bucket_id = $1 AND vbucket = $2",
           [bucket_id, vbucket]
         ) do
      {:ok, %Postgrex.Result{rows: [[seqno]]}} -> Numeric.parse!(seqno)
      _ -> 0
    end
  end

  @doc """
  Sequence numbers and vBucket UUIDs for every vBucket of a bucket that has been written to.

  This is the shape a consistency marker and a scan vector share: `vbucket => %{uuid:, sequence:}`.
  """
  @spec vectors(atom(), integer()) :: %{optional(0..1023) => map()}
  def vectors(pool, bucket_id) do
    case Pools.query(
           pool,
           "SELECT vbucket, vbucket_uuid, last_seqno::text FROM cc_system.mutation_sequences WHERE bucket_id = $1",
           [bucket_id]
         ) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        Map.new(rows, fn [vbucket, uuid, seqno] ->
          {vbucket, %{uuid: uuid, sequence: Numeric.parse!(seqno)}}
        end)

      {:error, _error} ->
        %{}
    end
  end

  @doc "Current sequence numbers for every vBucket of a bucket that has been written to."
  @spec all(atom(), integer()) :: %{optional(0..1023) => non_neg_integer()}
  def all(pool, bucket_id) do
    %Postgrex.Result{rows: rows} =
      Pools.query!(
        pool,
        "SELECT vbucket, last_seqno::text FROM cc_system.mutation_sequences WHERE bucket_id = $1 ORDER BY vbucket",
        [bucket_id]
      )

    Map.new(rows, fn [vbucket, seqno] -> {vbucket, Numeric.parse!(seqno)} end)
  end
end
