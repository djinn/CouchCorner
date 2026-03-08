# Copyright (c) 2024-2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Expiration do
  @moduledoc """
  Physical cleanup of expired documents.

  Logical expiry is already enforced by every read and write predicate; this worker exists only
  to stop expired rows accumulating. It is therefore safe for it to be down, slow or stopped
  during a migration - which is the property the reliability specification requires.

  Deletions are recorded in the mutation journal as expiration events so that a DCP consumer sees
  them, and each batch is bounded in rows and in time.
  """

  alias CouchCorner.Storage.{Numeric, Pools, Sequencer}

  @doc """
  Delete up to `limit` expired documents. Returns the number removed. Uses `SKIP LOCKED` so that
  concurrent workers, or a migration holding a row, do not block the sweep.
  """
  @spec sweep(pos_integer(), atom()) :: non_neg_integer()
  def sweep(limit, pool \\ :kv) when is_integer(limit) and limit > 0 do
    Pools.transaction(pool, fn conn ->
      rows =
        Postgrex.query!(
          conn,
          """
          SELECT d.collection_id, d.document_key, c.bucket_id, d.vbucket, d.cas::text
          FROM cc_data.documents d
          JOIN cc_catalog.collections c ON c.id = d.collection_id
          WHERE d.expires_at IS NOT NULL AND d.expires_at <= clock_timestamp()
          ORDER BY d.expires_at
          LIMIT $1
          FOR UPDATE OF d SKIP LOCKED
          """,
          [limit]
        ).rows

      Enum.each(rows, fn [collection_id, key, bucket_id, vbucket, cas] ->
        seq = Sequencer.next!(conn, bucket_id, vbucket)

        # Delete by key, not by ctid: ctid is only unique within a partition, and this table has
        # sixteen of them.
        Postgrex.query!(
          conn,
          "DELETE FROM cc_data.documents WHERE collection_id = $1 AND document_key = $2",
          [collection_id, key]
        )

        Postgrex.query!(
          conn,
          """
          INSERT INTO cc_data.mutations
              (bucket_id, vbucket, seqno, collection_id, document_key, operation, cas, expires_at)
          VALUES ($1, $2, $3::numeric, $4, $5, 'e', $6::numeric, NULL)
          """,
          [
            bucket_id,
            vbucket,
            seq.sequence,
            collection_id,
            key,
            Numeric.parse!(cas)
          ]
        )
      end)

      length(rows)
    end)
    |> case do
      {:ok, count} -> count
      {:error, _} -> 0
    end
  end

  @doc "Number of physically present, logically expired documents."
  @spec backlog(atom()) :: non_neg_integer()
  def backlog(pool \\ :kv) do
    case Pools.query(
           pool,
           "SELECT count(*) FROM cc_data.documents WHERE expires_at IS NOT NULL AND expires_at <= clock_timestamp()"
         ) do
      {:ok, %Postgrex.Result{rows: [[count]]}} -> count
      _ -> 0
    end
  end
end
