# Copyright (c) 2024-2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Storage.Documents do
  @moduledoc """
  Document storage operations.

  Every mutation is one transaction that (a) changes the document, (b) allocates the vBucket
  sequence number and (c) appends the mutation journal row. Either all three happen or none do,
  which is what makes DCP checkpoints and mutation tokens trustworthy.

  Logical expiry is enforced in the SQL predicate, never by a background process. A physically
  present but expired document is invisible to reads, replace and delete, and insert treats it as
  absent by taking the row over.

  CAS allocation happens before the transaction. A burned token is harmless (CAS is opaque and
  only compared for equality); a reused token is not.
  """

  import Bitwise

  alias CouchCorner.Core.{Clock, Counter, Document, Error, JSON, MutationToken, VBucket}
  alias CouchCorner.Storage.{CASAllocator, Numeric, Pools, Sequencer}

  @max_document_bytes 20 * 1024 * 1024
  @purge_batch 5_000

  @type mutation :: %{cas: non_neg_integer(), token: MutationToken.t()}

  @doc "Read a document. Expired documents are reported as missing."
  @spec get(CouchCorner.Core.Namespace.t(), binary(), keyword()) ::
          {:ok, Document.t()} | {:error, Error.t()}
  def get(ns, key, opts \\ []) do
    pool = pool(opts)

    case Pools.query(pool, select_live_sql(), [ns.collection_id, key]) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, row_to_document(row)}
      {:ok, %Postgrex.Result{rows: []}} -> {:error, Error.new(:key_not_found)}
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Insert a document. Fails with `:key_exists` when a live document exists, including when another
  gateway won the race between our check and our write.
  """
  @spec insert(CouchCorner.Core.Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def insert(ns, key, value, opts \\ []) do
    payload = payload!(ns, key, value, opts)
    cas = CASAllocator.next()

    write(ns, key, payload.vbucket, :u, payload.expires_at, opts, fn conn ->
      result =
        Postgrex.query!(
          conn,
          """
          WITH existing AS (
              SELECT expires_at FROM cc_data.documents
              WHERE collection_id = $1 AND document_key = $2
              FOR UPDATE
          ), ins AS (
              INSERT INTO cc_data.documents AS d
                  (collection_id, document_key, vbucket, body_raw, body_json,
                   datatype, flags, cas, expires_at, xattrs)
              SELECT $1, $2, $3, $4, $5, $6, $7, $8::numeric, $9, $10
              WHERE NOT EXISTS (
                  SELECT 1 FROM existing e
                  WHERE e.expires_at IS NULL OR e.expires_at > clock_timestamp()
              )
              ON CONFLICT (collection_id, document_key) DO UPDATE
                  SET body_raw = EXCLUDED.body_raw,
                      body_json = EXCLUDED.body_json,
                      datatype = EXCLUDED.datatype,
                      flags = EXCLUDED.flags,
                      cas = EXCLUDED.cas,
                      expires_at = EXCLUDED.expires_at,
                      xattrs = EXCLUDED.xattrs,
                      created_at = clock_timestamp(),
                      updated_at = clock_timestamp()
                  WHERE d.expires_at IS NOT NULL AND d.expires_at <= clock_timestamp()
              RETURNING d.cas::text
          )
          SELECT cas FROM ins
          """,
          [
            ns.collection_id,
            key,
            payload.vbucket,
            value,
            payload.json,
            payload.datatype,
            payload.flags,
            cas,
            payload.expires_at,
            payload.xattrs
          ]
        )

      case result.rows do
        [[_]] -> {:ok, cas}
        [] -> {:error, Error.new(:key_exists)}
      end
    end)
  end

  @doc "Create or replace a document unconditionally."
  @spec upsert(CouchCorner.Core.Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def upsert(ns, key, value, opts \\ []) do
    payload = payload!(ns, key, value, opts)
    cas = CASAllocator.next()

    write(ns, key, payload.vbucket, :u, payload.expires_at, opts, fn conn ->
      %Postgrex.Result{rows: [_]} =
        Postgrex.query!(
          conn,
          """
          INSERT INTO cc_data.documents AS d
              (collection_id, document_key, vbucket, body_raw, body_json,
               datatype, flags, cas, expires_at, xattrs)
          VALUES ($1, $2, $3, $4, $5, $6, $7, $8::numeric, $9, $10)
          ON CONFLICT (collection_id, document_key) DO UPDATE
              SET body_raw = EXCLUDED.body_raw,
                  body_json = EXCLUDED.body_json,
                  datatype = EXCLUDED.datatype,
                  flags = EXCLUDED.flags,
                  cas = EXCLUDED.cas,
                  expires_at = EXCLUDED.expires_at,
                  xattrs = EXCLUDED.xattrs,
                  updated_at = clock_timestamp()
          RETURNING d.cas::text
          """,
          [
            ns.collection_id,
            key,
            payload.vbucket,
            value,
            payload.json,
            payload.datatype,
            payload.flags,
            cas,
            payload.expires_at,
            payload.xattrs
          ]
        )

      {:ok, cas}
    end)
  end

  @doc "Replace a document, optionally conditioned on CAS. `cas: 0` means unconditional."
  @spec replace(CouchCorner.Core.Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def replace(ns, key, value, opts \\ []) do
    payload = payload!(ns, key, value, opts)
    expected = Keyword.get(opts, :cas, 0)
    cas = CASAllocator.next()

    write(ns, key, payload.vbucket, :u, payload.expires_at, opts, fn conn ->
      result =
        Postgrex.query!(
          conn,
          """
          UPDATE cc_data.documents
          SET body_raw = $3, body_json = $4, datatype = $5, flags = $6,
              cas = $7::numeric, expires_at = $8, xattrs = $9,
              updated_at = clock_timestamp()
          WHERE collection_id = $1 AND document_key = $2
            AND (expires_at IS NULL OR expires_at > clock_timestamp())
            AND ($10::numeric = 0 OR cas = $10::numeric)
          RETURNING cas::text
          """,
          [
            ns.collection_id,
            key,
            value,
            payload.json,
            payload.datatype,
            payload.flags,
            cas,
            payload.expires_at,
            payload.xattrs,
            expected
          ]
        )

      case result.rows do
        [[_]] -> {:ok, cas}
        [] -> {:error, classify(conn, ns, key, expected)}
      end
    end)
  end

  @doc """
  Concatenate to an existing document (`APPEND`/`PREPEND`).

  The operation is on raw bytes, as the reference defines it: the result is not re-parsed as
  JSON, the datatype becomes raw and `body_json` is cleared. Flags and expiry are preserved; CAS
  and the vBucket sequence advance like any other mutation.

  A missing — or physically present but expired — document is `KEY_ENOENT`. A result that would
  exceed the value limit is `VALUE_TOO_LARGE`, decided in the same statement as the write.
  """
  @spec concat(Namespace.t(), binary(), binary(), :append | :prepend, keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def concat(ns, key, value, direction, opts \\ []) when direction in [:append, :prepend] do
    cond do
      byte_size(value) > @max_document_bytes ->
        {:error, Error.new(:value_too_large)}

      true ->
        cas = CASAllocator.next()
        vbucket = VBucket.vbucket(key)
        expected_cas = Keyword.get(opts, :cas, 0)

        expression =
          case direction do
            :append -> "body_raw || $3"
            :prepend -> "$3 || body_raw"
          end

        write(ns, key, vbucket, :u, :keep, opts, fn conn ->
          statement = """
          UPDATE cc_data.documents
          SET body_raw = #{expression},
              body_json = NULL,
              datatype = 0,
              cas = $4::numeric,
              updated_at = clock_timestamp()
          WHERE collection_id = $1 AND document_key = $2
            AND (expires_at IS NULL OR expires_at > clock_timestamp())
            AND octet_length(body_raw) + $5 <= #{@max_document_bytes}
            AND (($6::numeric = 0) OR cas = $6::numeric)
          RETURNING expires_at
          """

          case Postgrex.query(conn, statement, [
                 ns.collection_id,
                 key,
                 value,
                 cas,
                 byte_size(value),
                 expected_cas
               ]) do
            {:ok, %Postgrex.Result{rows: [[expires_at]]}} ->
              {:ok, cas, expires_at}

            {:ok, %Postgrex.Result{rows: []}} ->
              {:error, classify_concat(conn, ns, key, value, expected_cas)}

            {:error, error} ->
              {:error, error}
          end
        end)
    end
  end

  defp classify_concat(conn, ns, key, value, expected_cas) do
    case Postgrex.query(
           conn,
           """
           SELECT octet_length(body_raw)
           FROM cc_data.documents
           WHERE collection_id = $1 AND document_key = $2
             AND (expires_at IS NULL OR expires_at > clock_timestamp())
           """,
           [ns.collection_id, key]
         ) do
      {:ok, %Postgrex.Result{rows: []}} ->
        Error.new(:key_not_found)

      {:ok, %Postgrex.Result{rows: [[size]]}} ->
        cond do
          size + byte_size(value) > @max_document_bytes -> Error.new(:value_too_large)
          expected_cas != 0 -> Error.new(:cas_mismatch)
          true -> Error.new(:key_not_found)
        end

      {:error, error} ->
        error
    end
  end

  @doc "Delete a document, optionally conditioned on CAS."
  @spec remove(CouchCorner.Core.Namespace.t(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def remove(ns, key, opts \\ []) do
    expected = Keyword.get(opts, :cas, 0)
    cas = CASAllocator.next()
    vbucket = VBucket.vbucket(key)

    write(ns, key, vbucket, :d, nil, opts, fn conn ->
      result =
        Postgrex.query!(
          conn,
          """
          DELETE FROM cc_data.documents
          WHERE collection_id = $1 AND document_key = $2
            AND (expires_at IS NULL OR expires_at > clock_timestamp())
            AND ($3::numeric = 0 OR cas = $3::numeric)
          RETURNING cas::text
          """,
          [ns.collection_id, key, expected]
        )

      case result.rows do
        [[_]] -> {:ok, cas}
        [] -> {:error, classify(conn, ns, key, expected)}
      end
    end)
  end

  @doc "Update expiry only."
  @spec touch(CouchCorner.Core.Namespace.t(), binary(), non_neg_integer(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def touch(ns, key, expiry_seconds, opts \\ []) do
    expires_at = expiry(ns, expiry_seconds, opts)
    cas = CASAllocator.next()
    vbucket = VBucket.vbucket(key)

    write(ns, key, vbucket, :u, expires_at, opts, fn conn ->
      result =
        Postgrex.query!(
          conn,
          """
          UPDATE cc_data.documents
          SET expires_at = $3, cas = $4::numeric, updated_at = clock_timestamp()
          WHERE collection_id = $1 AND document_key = $2
            AND (expires_at IS NULL OR expires_at > clock_timestamp())
          RETURNING cas::text
          """,
          [ns.collection_id, key, expires_at, cas]
        )

      case result.rows do
        [[_]] -> {:ok, cas}
        [] -> {:error, Error.new(:key_not_found)}
      end
    end)
  end

  @doc "Read a document and update its expiry in one statement."
  @spec get_and_touch(CouchCorner.Core.Namespace.t(), binary(), non_neg_integer(), keyword()) ::
          {:ok, Document.t(), mutation()} | {:error, Error.t()}
  def get_and_touch(ns, key, expiry_seconds, opts \\ []) do
    expires_at = expiry(ns, expiry_seconds, opts)
    cas = CASAllocator.next()
    vbucket = VBucket.vbucket(key)
    pool = pool(opts)

    Pools.transaction(pool, fn conn ->
      result =
        Postgrex.query!(
          conn,
          """
          UPDATE cc_data.documents
          SET expires_at = $3, cas = $4::numeric, updated_at = clock_timestamp()
          WHERE collection_id = $1 AND document_key = $2
            AND (expires_at IS NULL OR expires_at > clock_timestamp())
          RETURNING body_raw, body_json, cas::text, flags, datatype, expires_at, xattrs
          """,
          [ns.collection_id, key, expires_at, cas]
        )

      case result.rows do
        [row] ->
          seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
          journal!(conn, ns, key, vbucket, :u, cas, seq, expires_at)
          {:ok, row_to_document(row), mutation(ns, cas, seq, vbucket)}

        [] ->
          Pools.rollback(conn, Error.new(:key_not_found))
      end
    end)
  end

  @doc """
  Atomic counter increment. Creates the counter with `initial` when absent (or expired) and
  applies `delta` otherwise. Wrapping is unsigned 64-bit, matching the reference semantics.
  """
  @spec increment(
          CouchCorner.Core.Namespace.t(),
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, %{value: non_neg_integer(), mutation: mutation()}} | {:error, Error.t()}
  def increment(ns, key, delta, initial, expiry_seconds, opts \\ []) do
    cas = CASAllocator.next()
    expires_at = expiry(ns, expiry_seconds, opts)
    vbucket = VBucket.vbucket(key)
    pool = pool(opts)

    Pools.transaction(pool, fn conn ->
      lock_key!(conn, ns, key)

      case lock_row(conn, ns, key) do
        {:ok, row} ->
          case Counter.decode(row.body_raw) do
            {:ok, current} ->
              value = Counter.apply_delta(current, delta)
              raw = Counter.encode(value)

              Postgrex.query!(
                conn,
                """
                UPDATE cc_data.documents
                SET body_raw = $3, body_json = NULL, datatype = 0, flags = 0,
                    cas = $4::numeric, updated_at = clock_timestamp()
                WHERE collection_id = $1 AND document_key = $2
                """,
                [ns.collection_id, key, raw, cas]
              )

              seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
              journal!(conn, ns, key, vbucket, :u, cas, seq, row.expires_at)
              {:ok, %{value: value, mutation: mutation(ns, cas, seq, vbucket)}}

            {:error, _} ->
              Pools.rollback(conn, Error.new(:delta_badval))
          end

        :missing ->
          raw = Counter.encode(initial)

          Postgrex.query!(
            conn,
            """
            INSERT INTO cc_data.documents AS d
                (collection_id, document_key, vbucket, body_raw, body_json,
                 datatype, flags, cas, expires_at, xattrs)
            VALUES ($1, $2, $3, $4, NULL, 0, 0, $5::numeric, $6, '{}'::jsonb)
            ON CONFLICT (collection_id, document_key) DO UPDATE
                SET body_raw = EXCLUDED.body_raw, body_json = NULL, datatype = 0, flags = 0,
                    cas = EXCLUDED.cas, expires_at = EXCLUDED.expires_at,
                    updated_at = clock_timestamp()
                WHERE d.expires_at IS NOT NULL AND d.expires_at <= clock_timestamp()
            RETURNING d.cas::text
            """,
            [ns.collection_id, key, vbucket, raw, cas, expires_at]
          )

          seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
          journal!(conn, ns, key, vbucket, :u, cas, seq, expires_at)
          {:ok, %{value: initial, mutation: mutation(ns, cas, seq, vbucket)}}

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  @doc """
  Apply an arbitrary atomic mutation.

  `fun` receives the live document (or `nil` when absent) and returns
  `{:ok, new_raw, opts}` or `{:error, Error.t()}`. Returning `{:ok, nil, _}` deletes. The row is
  locked for the duration, so plans built by the subdocument engine cannot interleave with other
  writers.
  """
  @spec mutate_in(
          CouchCorner.Core.Namespace.t(),
          binary(),
          (Document.t() | nil -> {:ok, binary() | nil, keyword()} | {:error, Error.t()}),
          keyword()
        ) :: {:ok, %{mutation: mutation(), value: binary() | nil}} | {:error, Error.t()}
  def mutate_in(ns, key, fun, opts \\ []) do
    pool = pool(opts)
    expected_cas = Keyword.get(opts, :cas, 0)
    cas = CASAllocator.next()
    vbucket = VBucket.vbucket(key)

    Pools.transaction(pool, fn conn ->
      lock_key!(conn, ns, key)

      case lock_row(conn, ns, key) do
        {:ok, row} ->
          if expected_cas != 0 and row.cas != expected_cas do
            Pools.rollback(conn, Error.new(:cas_mismatch))
          end

          case fun.(row_to_document(row)) do
            {:ok, nil, _update_opts} ->
              Postgrex.query!(
                conn,
                "DELETE FROM cc_data.documents WHERE collection_id = $1 AND document_key = $2",
                [ns.collection_id, key]
              )

              seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
              journal!(conn, ns, key, vbucket, :d, cas, seq, nil)
              {:ok, %{mutation: mutation(ns, cas, seq, vbucket), value: nil}}

            {:ok, new_raw, update_opts} when is_binary(new_raw) ->
              payload =
                payload!(
                  ns,
                  key,
                  new_raw,
                  Keyword.merge([expiry: 0, flags: row.flags], update_opts)
                )

              # Preserving expiry is the default: a subdocument mutation does not change the
              # document's TTL unless the request carried one.
              expires_at =
                if Keyword.has_key?(update_opts, :expiry),
                  do: payload.expires_at,
                  else: row.expires_at

              Postgrex.query!(
                conn,
                """
                UPDATE cc_data.documents
                SET body_raw = $3, body_json = $4, datatype = $5, flags = $6,
                    cas = $7::numeric, expires_at = $8, xattrs = $9,
                    updated_at = clock_timestamp()
                WHERE collection_id = $1 AND document_key = $2
                """,
                [
                  ns.collection_id,
                  key,
                  new_raw,
                  payload.json,
                  payload.datatype,
                  payload.flags,
                  cas,
                  expires_at,
                  payload.xattrs
                ]
              )

              seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
              journal!(conn, ns, key, vbucket, :u, cas, seq, expires_at)

              {:ok,
               %{
                 mutation: mutation(ns, cas, seq, vbucket),
                 value: new_raw,
                 result: Keyword.get(update_opts, :result)
               }}

            {:error, %Error{} = error} ->
              Pools.rollback(conn, error)
          end

        :missing ->
          case fun.(nil) do
            {:ok, nil, _} ->
              Pools.rollback(conn, Error.new(:key_not_found))

            {:ok, new_raw, update_opts} when is_binary(new_raw) ->
              payload = payload!(ns, key, new_raw, Keyword.merge([expiry: 0], update_opts))

              Postgrex.query!(
                conn,
                """
                INSERT INTO cc_data.documents
                    (collection_id, document_key, vbucket, body_raw, body_json,
                     datatype, flags, cas, expires_at, xattrs)
                VALUES ($1, $2, $3, $4, $5, $6, $7, $8::numeric, $9, $10)
                """,
                [
                  ns.collection_id,
                  key,
                  payload.vbucket,
                  new_raw,
                  payload.json,
                  payload.datatype,
                  payload.flags,
                  cas,
                  payload.expires_at,
                  payload.xattrs
                ]
              )

              seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
              journal!(conn, ns, key, vbucket, :u, cas, seq, payload.expires_at)

              {:ok,
               %{
                 mutation: mutation(ns, cas, seq, vbucket),
                 value: new_raw,
                 result: Keyword.get(update_opts, :result)
               }}

            {:error, %Error{} = error} ->
              Pools.rollback(conn, error)
          end

        {:error, error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  @doc "Delete documents for a removed collection in bounded batches. Returns the number deleted."
  @spec purge_collection(integer(), keyword()) :: non_neg_integer()
  def purge_collection(collection_id, opts \\ []) do
    do_purge(pool(opts), collection_id, 0)
  end

  defp do_purge(pool, collection_id, total) do
    result =
      Pools.query!(
        pool,
        """
        DELETE FROM cc_data.documents d
        WHERE (d.collection_id, d.document_key) IN (
            SELECT collection_id, document_key FROM cc_data.documents
            WHERE collection_id = $1
            LIMIT $2
        )
        """,
        [collection_id, @purge_batch]
      )

    total = total + result.num_rows
    if result.num_rows == @purge_batch, do: do_purge(pool, collection_id, total), else: total
  end

  @doc "A random live key in a collection, for `GET_RANDOM_KEY`."
  @spec random_key(CouchCorner.Core.Namespace.t(), keyword()) ::
          {:ok, binary()} | {:error, Error.t()}
  def random_key(ns, opts \\ []) do
    pool = pool(opts)

    case Pools.query(
           pool,
           """
           SELECT document_key FROM cc_data.documents
           WHERE collection_id = $1
             AND (expires_at IS NULL OR expires_at > clock_timestamp())
           ORDER BY random() LIMIT 1
           """,
           [ns.collection_id]
         ) do
      {:ok, %Postgrex.Result{rows: [[key]]}} -> {:ok, key}
      {:ok, %Postgrex.Result{rows: []}} -> {:error, Error.new(:key_not_found)}
      {:error, error} -> {:error, error}
    end
  end

  @doc "Count of live documents in a collection (diagnostics only; not on a request path)."
  @spec count(CouchCorner.Core.Namespace.t(), keyword()) :: non_neg_integer()
  def count(ns, opts \\ []) do
    %Postgrex.Result{rows: [[count]]} =
      Pools.query!(
        pool(opts),
        """
        SELECT count(*) FROM cc_data.documents
        WHERE collection_id = $1 AND (expires_at IS NULL OR expires_at > clock_timestamp())
        """,
        [ns.collection_id]
      )

    count
  end

  # -- internals -------------------------------------------------------------

  defp write(ns, key, vbucket, operation, expires_at, opts, fun) do
    pool = pool(opts)

    Pools.transaction(pool, fn conn ->
      case fun.(conn) do
        {:ok, cas} ->
          seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
          expires_at = if operation == :d, do: nil, else: expires_at
          journal!(conn, ns, key, vbucket, operation, cas, seq, expires_at)
          {:ok, mutation(ns, cas, seq, vbucket)}

        {:ok, cas, actual_expires_at} ->
          seq = Sequencer.next!(conn, ns.bucket_id, vbucket)
          journal!(conn, ns, key, vbucket, operation, cas, seq, actual_expires_at)
          {:ok, mutation(ns, cas, seq, vbucket)}

        {:error, %Error{} = error} ->
          Pools.rollback(conn, error)
      end
    end)
  end

  defp journal!(conn, ns, key, vbucket, operation, cas, seq, expires_at) do
    Postgrex.query!(
      conn,
      """
      INSERT INTO cc_data.mutations
          (bucket_id, vbucket, seqno, collection_id, document_key, operation, cas, expires_at)
      VALUES ($1, $2, $3::numeric, $4, $5, $6, $7::numeric, $8)
      """,
      [
        ns.bucket_id,
        vbucket,
        seq.sequence,
        ns.collection_id,
        key,
        Atom.to_string(operation),
        cas,
        expires_at
      ]
    )
  end

  defp mutation(ns, cas, seq, vbucket) do
    %{
      cas: cas,
      token: %MutationToken{
        bucket: ns.bucket,
        vbucket: vbucket,
        vbucket_uuid: seq.uuid,
        sequence: seq.sequence
      }
    }
  end

  # A row lock only protects a row that exists. For read-modify-write operations on an absent
  # key, two transactions can both see "missing" and both insert. A transaction-scoped advisory
  # lock keyed by (collection, key) serialises that window; the row lock then covers the rest.
  defp lock_key!(conn, ns, key) do
    Postgrex.query!(
      conn,
      "SELECT pg_advisory_xact_lock(hashtextextended($1, $2))",
      [key, ns.collection_id]
    )

    :ok
  end

  defp lock_row(conn, ns, key) do
    case Postgrex.query(
           conn,
           """
           SELECT body_raw, body_json, cas::text, flags, datatype, expires_at, vbucket
           FROM cc_data.documents
           WHERE collection_id = $1 AND document_key = $2
             AND (expires_at IS NULL OR expires_at > clock_timestamp())
           FOR UPDATE
           """,
           [ns.collection_id, key]
         ) do
      {:ok, %Postgrex.Result{rows: [row]}} -> {:ok, row_to_row(row)}
      {:ok, %Postgrex.Result{rows: []}} -> :missing
      {:error, error} -> {:error, error}
    end
  end

  defp row_to_row([body_raw, body_json, cas, flags, datatype, expires_at, vbucket]) do
    %{
      body_raw: body_raw,
      body_json: body_json,
      cas: Numeric.parse!(cas),
      flags: flags,
      datatype: datatype,
      expires_at: expires_at,
      vbucket: vbucket
    }
  end

  defp row_to_document([body_raw, body_json, cas, flags, datatype, expires_at, xattrs]) do
    %Document{
      value: body_raw,
      json: body_json,
      cas: Numeric.parse!(cas),
      flags: flags,
      datatype: datatype,
      expires_at: expires_at,
      xattrs: xattrs
    }
  end

  defp row_to_document(row) when is_map(row) do
    %Document{
      value: row.body_raw,
      json: row.body_json,
      cas: row.cas,
      flags: row.flags,
      datatype: row.datatype,
      expires_at: row.expires_at
    }
  end

  defp select_live_sql do
    """
    SELECT body_raw, body_json, cas::text, flags, datatype, expires_at, xattrs
    FROM cc_data.documents
    WHERE collection_id = $1 AND document_key = $2
      AND (expires_at IS NULL OR expires_at > clock_timestamp())
    """
  end

  defp classify(conn, ns, key, expected) do
    case Postgrex.query(
           conn,
           """
           SELECT cas::text,
                  (expires_at IS NOT NULL AND expires_at <= clock_timestamp()) AS expired
           FROM cc_data.documents
           WHERE collection_id = $1 AND document_key = $2
           """,
           [ns.collection_id, key]
         ) do
      {:ok, %Postgrex.Result{rows: []}} ->
        Error.new(:key_not_found)

      {:ok, %Postgrex.Result{rows: [[_cas, true]]}} ->
        Error.new(:key_not_found)

      {:ok, %Postgrex.Result{rows: [[_cas, false]]}} ->
        if expected == 0, do: Error.new(:key_not_found), else: Error.new(:cas_mismatch)

      {:error, error} ->
        Error.from_reason(error)
    end
  end

  defp payload!(ns, key, value, opts) when is_binary(value) do
    if byte_size(value) > @max_document_bytes do
      raise Error.new(:value_too_large)
    end

    datatype = Keyword.get(opts, :datatype, 0)
    json = Keyword.get(opts, :json, :auto)

    json =
      case json do
        :auto -> detect_json(value, datatype)
        explicit -> explicit
      end

    %{
      json: json,
      datatype: datatype,
      flags: Keyword.get(opts, :flags, 0),
      expires_at: expiry(ns, Keyword.get(opts, :expiry, 0), opts),
      xattrs: Keyword.get(opts, :xattrs, %{}),
      vbucket: VBucket.vbucket(key)
    }
  end

  defp detect_json(value, datatype) do
    if band(datatype, 1) == 1 do
      case JSON.decode(value) do
        {:ok, json} -> json
        {:error, _} -> nil
      end
    else
      case JSON.decode(value) do
        {:ok, json} when is_map(json) or is_list(json) -> json
        _ -> nil
      end
    end
  end

  defp expiry(ns, seconds, opts) do
    now = Keyword.get(opts, :now, Clock.now())

    seconds
    |> Clock.expiry_to_timestamp(now)
    |> Clock.cap_expiry([ns.bucket_max_ttl, ns.collection_max_ttl], now)
  end

  defp pool(opts), do: Keyword.get(opts, :pool, :kv)
end
