# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Migration.Export do
  @moduledoc """
  Offline export of one collection to a directory.

  The export is deliberately boring: a manifest and one newline-delimited JSON file. Every value
  is base64 so that a document body which is not UTF-8 — which KV clients may legitimately
  write — survives without the exporter deciding that it is "invalid". Expiry is stored as an
  absolute Unix time in milliseconds, not as a relative TTL, because a relative value would mean
  something different by the time the file is imported.

  The file is verified in chunks. Each chunk's SHA-256 is recorded in the manifest, so a damaged
  file is detected at the chunk that is damaged, and an interrupted import can resume after the
  last verified chunk instead of starting again.
  """

  alias CouchCorner.Core.{Error, Namespace}
  alias CouchCorner.Storage.Pools

  @format "couchcorner-export/1"
  @chunk_records 500

  @doc """
  Export every document of a collection.

  Options: `:chunk_records` (default 500).
  """
  @spec export(Namespace.t(), Path.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def export(%Namespace{} = namespace, directory, opts \\ []) do
    chunk_size = Keyword.get(opts, :chunk_records, @chunk_records)

    with {:ok, records} <- read(namespace),
         :ok <- File.mkdir_p(directory),
         {:ok, result} <- write(directory, namespace, records, chunk_size) do
      {:ok, result}
    end
  rescue
    error in File.Error ->
      {:error, Error.new(:migration_error, message: "Cannot write export: #{error.reason}")}
  end

  @doc "Read the exportable representation of every document in a collection, ordered by key."
  @spec read(Namespace.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def read(%Namespace{collection_id: collection_id}) do
    sql = """
    SELECT document_key, body_raw, datatype, flags, cas::text,
           floor(extract(epoch FROM expires_at) * 1000)::bigint
    FROM cc_data.documents
    WHERE collection_id = $1
    ORDER BY document_key
    """

    case Pools.query(:kv, sql, [collection_id]) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        {:ok, Enum.map(rows, &record/1)}

      {:error, error} ->
        {:error, Error.from_reason(error)}
    end
  end

  defp record([key, body, datatype, flags, cas, expires_ms]) do
    %{
      "key" => Base.encode64(key),
      "body" => Base.encode64(body || ""),
      "datatype" => datatype,
      "flags" => flags,
      "cas" => cas,
      "expires_at_ms" => expires_ms
    }
  end

  defp write(directory, namespace, records, chunk_size) do
    chunks =
      records
      |> Enum.chunk_every(chunk_size)
      |> Enum.with_index()
      |> Enum.map(fn {chunk, index} ->
        lines = Enum.map(chunk, fn record -> Jason.encode!(record) end)
        data = Enum.map_join(lines, "\n", & &1) <> "\n"

        %{
          "index" => index,
          "records" => length(chunk),
          "sha256" => sha256(data),
          "file" => "chunk-#{pad(index)}.ndjson"
        }
      end)

    with :ok <- write_chunks(directory, records, chunk_size, chunks) do
      manifest = %{
        "format" => @format,
        "created_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "bucket" => namespace.bucket,
        "scope" => namespace.scope,
        "collection" => namespace.collection,
        "records" => length(records),
        "expiry" => "absolute_ms",
        "chunks" => chunks
      }

      path = Path.join(directory, "manifest.json")
      :ok = File.write(path, Jason.encode!(manifest, pretty: true))

      {:ok,
       %{
         "manifest" => path,
         "records" => length(records),
         "chunks" => length(chunks),
         "bytes" => Enum.sum(Enum.map(records, fn r -> byte_size(r["body"]) end))
       }}
    end
  end

  defp write_chunks(directory, records, chunk_size, chunks) do
    records
    |> Enum.chunk_every(chunk_size)
    |> Enum.zip(chunks)
    |> Enum.reduce_while(:ok, fn {chunk, meta}, :ok ->
      data = Enum.map_join(chunk, "\n", &Jason.encode!/1) <> "\n"

      # The manifest is computed from the same bytes that are written; if they ever disagree the
      # verification pass finds it, because it hashes the file rather than the data structure.
      case File.write(Path.join(directory, meta["file"]), data) do
        :ok ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, {:error, Error.new(:migration_error, message: "Write failed: #{reason}")}}
      end
    end)
  end

  @doc "SHA-256 of a binary, hex encoded."
  @spec sha256(binary()) :: String.t()
  def sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(4, "0")
end
