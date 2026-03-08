# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Migration.Import do
  @moduledoc """
  Offline import of an exported collection, with per-chunk verification.

  The import never trusts the manifest: every chunk is hashed as it is read and compared with the
  hash the manifest claims. A mismatch stops the import at that chunk with the records already
  written intact — a partly imported collection is visible (and resumable), which is better than
  a silent mix of good and corrupt rows.

  Documents are written raw, so a body that is not UTF-8, a non-zero datatype and flags all
  survive. Expiry is absolute: an expiry in the past imports as an already expired document
  rather than being silently dropped or quietly made immortal.

  Writes are keyed by `(collection_id, document_key)` with `ON CONFLICT DO NOTHING` by default:
  re-running an import is a no-op for records that are already present, which is what makes a
  resumed import safe. `:on_conflict` may be `:replace` to overwrite.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Storage.{CASAllocator, Pools}
  alias CouchCorner.Migration.Export

  @format "couchcorner-export/1"

  @doc """
  Import an export directory into a collection.

  Options: `:on_conflict` (`:skip` default, or `:replace`), `:checkpoint` (a path; defaults to
  `<directory>/import.checkpoint`), `:resume` (default `true`).
  """
  @spec import(Path.t(), Namespace.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def import(directory, %Namespace{} = namespace, opts \\ []) do
    with {:ok, manifest} <- read_manifest(directory),
         :ok <- check_format(manifest),
         checkpoint = Keyword.get(opts, :checkpoint, Path.join(directory, "import.checkpoint")),
         {:ok, completed} <- resume_point(checkpoint, opts) do
      run(directory, namespace, manifest, checkpoint, completed, opts)
    end
  end

  @doc """
  Verify an export directory without importing it.

  Returns the record count and the chunk count when every hash matches. This is the check to run
  on the source machine before shipping the file, and on the target before importing it.
  """
  @spec verify(Path.t()) :: {:ok, map()} | {:error, Error.t()}
  def verify(directory) do
    with {:ok, manifest} <- read_manifest(directory),
         :ok <- check_format(manifest),
         {:ok, counts} <- verify_chunks(directory, manifest["chunks"] || []) do
      {:ok, %{"chunks" => counts, "records" => manifest["records"]}}
    end
  end

  @doc """
  Compare an imported collection with the export it came from.

  This is the second half of verification, and the one that matters after a cutover: the first
  half (`verify/1`) proves the files are intact, this proves the documents in the database are the
  documents in the files. Comparison is per chunk, so memory is bounded by the chunk size rather
  than by the collection size, which is the requirement for datasets that do not fit in memory.

  Expiry is compared as the absolute millisecond value that was exported: an import that turned a
  TTL into something relative, or dropped it, is exactly the kind of fidelity error this catches.
  Physical names are not compared — the CAS token is expected to differ, because an import is a
  new write, not a restore of the old identity.

  Returns `{:ok, report}` with `"match"` true or false and the differences. A difference is data
  to look at, not an exception: the report is the product of this function.
  """
  @spec verify_imported(Path.t(), Namespace.t()) :: {:ok, map()} | {:error, Error.t()}
  def verify_imported(directory, %Namespace{} = namespace) do
    with {:ok, manifest} <- read_manifest(directory),
         :ok <- check_format(manifest) do
      manifest
      |> Map.get("chunks", [])
      |> Enum.reduce_while({:ok, new_report()}, fn chunk, {:ok, report} ->
        with {:ok, data} <- read_chunk(directory, chunk),
             :ok <- reproduce_hash(chunk, data),
             {:ok, records} <- decode_chunk(chunk, data),
             {:ok, differences} <- compare(namespace, records) do
          {:cont, {:ok, collect(report, differences, length(records))}}
        else
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
      |> case do
        {:ok, report} -> {:ok, conclude(namespace, manifest, report)}
        {:error, _error} = error -> error
      end
    end
  end

  defp new_report do
    %{"checked" => 0, "missing" => [], "mismatched" => [], "extra" => []}
  end

  defp collect(report, differences, checked) do
    %{
      report
      | "checked" => report["checked"] + checked,
        "missing" => report["missing"] ++ differences.missing,
        "mismatched" => report["mismatched"] ++ differences.mismatched
    }
  end

  defp compare(namespace, records) do
    keys = Enum.map(records, fn record -> Base.decode64!(record["key"]) end)

    case Pools.query(
           :admin,
           """
           SELECT document_key, body_raw, datatype, flags,
                  floor(extract(epoch FROM expires_at) * 1000)::bigint
           FROM cc_data.documents
           WHERE collection_id = $1 AND document_key = ANY($2)
           """,
           [namespace.collection_id, keys]
         ) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        actual =
          Map.new(rows, fn [key, body, datatype, flags, expires] ->
            {key, {body, datatype, flags, expires}}
          end)

        {:ok, differences(records, actual)}

      {:error, error} ->
        {:error, Error.from_reason(error)}
    end
  end

  defp differences(records, actual) do
    Enum.reduce(records, %{missing: [], mismatched: []}, fn record, acc ->
      key = Base.decode64!(record["key"])
      body = Base.decode64!(record["body"])

      case Map.get(actual, key) do
        nil ->
          %{acc | missing: [encode_key(key) | acc.missing]}

        {stored, datatype, flags, expires} ->
          case fields(record, body, stored, datatype, flags, expires) do
            [] ->
              acc

            changed ->
              %{
                acc
                | mismatched: [%{"key" => encode_key(key), "fields" => changed} | acc.mismatched]
              }
          end
      end
    end)
  end

  defp fields(record, body, stored, datatype, flags, expires) do
    [
      if(sha(body) != sha(stored || ""), do: "body"),
      if(record["datatype"] != datatype, do: "datatype"),
      if(record["flags"] != flags, do: "flags"),
      if(record["expires_at_ms"] != expires, do: "expires_at_ms")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp sha(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  # Keys are bytes, not text. Base64 keeps a binary key printable in a report and unchanged by it.
  defp encode_key(key), do: Base.encode64(key)

  defp conclude(namespace, manifest, report) do
    expected = manifest["records"] || 0

    imported =
      case Pools.query!(
             :admin,
             "SELECT count(*)::bigint FROM cc_data.documents WHERE collection_id = $1",
             [namespace.collection_id]
           ) do
        %Postgrex.Result{rows: [[count]]} -> count
      end

    # An import can only add keys, so any surplus is reported by count; listing every surplus key
    # would require reading documents this export has never heard of.
    extra = max(imported - expected, 0)

    report
    |> Map.put("exported", expected)
    |> Map.put("imported", imported)
    |> Map.put("extra_count", extra)
    |> Map.put(
      "match",
      imported == expected and report["missing"] == [] and report["mismatched"] == []
    )
  end

  defp run(directory, namespace, manifest, checkpoint, completed, opts) do
    chunks = manifest["chunks"] || []
    on_conflict = Keyword.get(opts, :on_conflict, :skip)

    result =
      chunks
      |> Enum.filter(fn chunk -> chunk["index"] >= completed end)
      |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, written} ->
        with {:ok, data} <- read_chunk(directory, chunk),
             :ok <- reproduce_hash(chunk, data),
             {:ok, records} <- decode_chunk(chunk, data),
             {:ok, count} <- insert(namespace, records, on_conflict) do
          write_checkpoint(checkpoint, chunk["index"] + 1)
          {:cont, {:ok, written + count}}
        else
          {:error, error} -> {:halt, {:error, error}}
        end
      end)

    case result do
      {:ok, written} ->
        {:ok,
         %{
           "records" => manifest["records"],
           "written" => written,
           "skipped" => (manifest["records"] || 0) - written,
           "chunks" => length(chunks),
           "resumed_from" => completed
         }}

      {:error, error} ->
        {:error, error}
    end
  end

  defp insert(_namespace, [], _on_conflict), do: {:ok, 0}

  defp insert(namespace, records, on_conflict) do
    # One statement per chunk keeps the import fast enough to be useful and still reports the
    # exact records written by this chunk.
    %Postgrex.Result{num_rows: count} =
      Pools.query!(
        :admin,
        """
        INSERT INTO cc_data.documents
            (collection_id, document_key, vbucket, body_raw, body_json, datatype, flags, cas,
             expires_at)
        VALUES #{placeholders(records)}
        -- body_json is written as text and cast, so a body that is valid JSON is stored as
        -- JSONB by PostgreSQL's parser (one definition of "valid") and a body that is not stays
        -- NULL.
        ON CONFLICT (collection_id, document_key) DO #{conflict_clause(on_conflict)}
        """,
        Enum.flat_map(records, fn record ->
          [
            namespace.collection_id,
            Base.decode64!(record["key"]),
            CouchCorner.Core.VBucket.vbucket(Base.decode64!(record["key"])),
            Base.decode64!(record["body"]),
            json_or_nil(record),
            record["datatype"] || 0,
            record["flags"] || 0,
            # numeric is passed as an integer: the storage type extension encodes integers for
            # numeric and rejects binaries (the storage layer always passes integers).
            CASAllocator.next(),
            expires_at(record)
          ]
        end),
        timeout: 120_000
      )

    {:ok, count}
  rescue
    error in Postgrex.Error ->
      {:error,
       Error.new(:migration_error,
         message: "Import failed",
         details: %{pg_code: error.postgres.code, pg_message: error.postgres.message}
       )}
  end

  # `jsonb` input is validated by PostgreSQL. A body that is not JSON stays NULL, which is the
  # same representation KV uses for binary documents.
  defp json_or_nil(record) do
    case Base.decode64!(record["body"]) do
      "" ->
        nil

      body ->
        case Jason.decode(body) do
          {:ok, _decoded} -> body
          {:error, _} -> nil
        end
    end
  end

  defp expires_at(%{"expires_at_ms" => nil}), do: nil

  defp expires_at(%{"expires_at_ms" => ms}) when is_integer(ms) do
    DateTime.from_unix!(ms, :millisecond)
  end

  defp expires_at(_record), do: nil

  defp conflict_clause(:replace) do
    """
    UPDATE SET body_raw = EXCLUDED.body_raw, body_json = EXCLUDED.body_json,
                datatype = EXCLUDED.datatype, flags = EXCLUDED.flags, cas = EXCLUDED.cas,
                expires_at = EXCLUDED.expires_at, updated_at = clock_timestamp()
    """
  end

  defp conflict_clause(_skip), do: "NOTHING"

  defp placeholders(records) do
    records
    |> Enum.with_index()
    |> Enum.map_join(", ", fn {_record, index} ->
      base = index * 9

      "($#{base + 1}, $#{base + 2}, $#{base + 3}, $#{base + 4}, " <>
        "($#{base + 5}::text)::jsonb, $#{base + 6}, $#{base + 7}, $#{base + 8}::numeric, $#{base + 9})"
    end)
  end

  defp read_manifest(directory) do
    path = Path.join(directory, "manifest.json")

    with {:ok, raw} <- File.read(path),
         {:ok, manifest} <- Jason.decode(raw) do
      {:ok, manifest}
    else
      {:error, %Jason.DecodeError{}} -> {:error, mismatch("Manifest is not valid JSON")}
      {:error, reason} -> {:error, mismatch("Cannot read manifest: #{reason}")}
    end
  end

  defp check_format(%{"format" => @format}), do: :ok

  defp check_format(%{"format" => other}),
    do: {:error, mismatch("Unsupported export format #{other}")}

  defp check_format(_manifest), do: {:error, mismatch("Manifest has no format")}

  defp verify_chunks(_directory, []), do: {:ok, 0}

  defp verify_chunks(directory, chunks) do
    chunks
    |> Enum.reduce_while({:ok, 0}, fn chunk, {:ok, count} ->
      with {:ok, data} <- read_chunk(directory, chunk),
           :ok <- reproduce_hash(chunk, data),
           {:ok, _records} <- decode_chunk(chunk, data) do
        {:cont, {:ok, count + 1}}
      else
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp read_chunk(directory, %{"file" => file}) do
    case File.read(Path.join(directory, file)) do
      {:ok, data} -> {:ok, data}
      {:error, reason} -> {:error, mismatch("Cannot read chunk #{file}: #{reason}")}
    end
  end

  # The hash covers the file bytes as written. Re-reading them and hashing is the only check that
  # can catch corruption between the two machines.
  defp reproduce_hash(%{"sha256" => expected, "file" => file}, data) do
    if Export.sha256(data) == expected do
      :ok
    else
      {:error, mismatch("Chunk #{file} failed verification")}
    end
  end

  # The hash is over the file bytes; the records are decoded afterwards, so a chunk that hashes
  # correctly but does not parse is still refused.
  defp decode_chunk(%{"file" => file}, data) do
    data
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, record} when is_map(record) -> {:cont, {:ok, [record | acc]}}
        _ -> {:halt, {:error, mismatch("Chunk #{file} contains a malformed record")}}
      end
    end)
    |> case do
      {:ok, records} -> {:ok, Enum.reverse(records)}
      {:error, _error} = error -> error
    end
  end

  defp resume_point(checkpoint, opts) do
    if Keyword.get(opts, :resume, true) do
      case File.read(checkpoint) do
        {:ok, text} ->
          case Integer.parse(String.trim(text)) do
            {index, ""} when index >= 0 -> {:ok, index}
            _ -> {:ok, 0}
          end

        {:error, _} ->
          {:ok, 0}
      end
    else
      {:ok, 0}
    end
  end

  defp write_checkpoint(path, index) do
    File.mkdir_p(Path.dirname(path))
    File.write(path, Integer.to_string(index))
  end

  defp mismatch(message) do
    Error.new(:verification_failed, message: message)
  end
end
