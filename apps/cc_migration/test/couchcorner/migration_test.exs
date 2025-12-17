defmodule CouchCorner.MigrationTest do
  use ExUnit.Case, async: false

  import CouchCorner.Migration.TestSupport

  alias CouchCorner.Core.Error
  alias CouchCorner.KV
  alias CouchCorner.Migration.{Export, Import}
  alias CouchCorner.Storage.Pools

  setup do
    reset!()
    directory = Path.join(System.tmp_dir!(), "cc-export-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(directory) end)
    {:ok, directory: directory}
  end

  test "a round trip preserves bytes, flags, datatype and expiry", %{directory: directory} do
    ns = ns()
    # A body that is not valid UTF-8: KV clients may write binary documents, and the export must
    # not decode them into something else.
    binary = <<0xFF, 0xFE, 0x00, 0x01>>

    {:ok, _} = KV.upsert(ns, "text", ~s|{"name": "Ada"}|, flags: 3, datatype: 1)
    {:ok, _} = KV.upsert(ns, "binary", binary, flags: 0, datatype: 0)
    {:ok, _} = KV.upsert(ns, "expiring", ~s|{"n": 1}|, expiry: 3_600)

    assert {:ok, exported} = Export.export(ns, directory)
    assert exported["records"] == 3
    assert {:ok, %{"records" => 3}} = Import.verify(directory)

    # The collection is emptied first: this is a real migration, not a same-database copy.
    :ok = reset!()
    assert {:error, %Error{kind: :key_not_found}} = KV.get(ns, "text")

    assert {:ok, imported} = Import.import(directory, ns)
    assert imported["written"] == 3

    {:ok, text} = KV.get(ns, "text")
    assert text.value == ~s|{"name": "Ada"}|
    assert text.flags == 3
    assert text.datatype == 1

    {:ok, restored_binary} = KV.get(ns, "binary")
    assert restored_binary.value == binary
    assert restored_binary.flags == 0

    {:ok, expiring} = KV.get(ns, "expiring")
    assert expiring.cas > 0

    # Expiry is absolute: the document is still alive, but not immortal.
    %Postgrex.Result{rows: [[ms]]} =
      Pools.query!(
        :admin,
        "SELECT floor(extract(epoch FROM expires_at) * 1000)::bigint FROM cc_data.documents WHERE collection_id = $1 AND document_key = 'expiring'",
        [ns.collection_id]
      )

    assert ms > System.os_time(:millisecond)
    assert ms - System.os_time(:millisecond) <= 3_600_000
  end

  test "an expiry in the past imports as an expired document", %{directory: directory} do
    ns = ns()
    {:ok, _} = KV.upsert(ns, "gone", ~s|{"n": 1}|)
    assert {:ok, _} = Export.export(ns, directory)

    # Rewrite the record with an absolute expiry before the epoch of the import.
    rewrite_chunk(directory, fn record ->
      Map.put(record, "expires_at_ms", System.os_time(:millisecond) - 60_000)
    end)

    assert {:ok, _} = Import.import(directory, ns, on_conflict: :replace)
    assert {:error, %Error{kind: :key_not_found}} = KV.get(ns, "gone")
  end

  test "a damaged chunk is detected at the chunk that is damaged", %{directory: directory} do
    ns = ns()

    for n <- 1..5 do
      {:ok, _} = KV.upsert(ns, "k#{n}", ~s|{"n": #{n}}|)
    end

    assert {:ok, _} = Export.export(ns, directory, chunk_records: 2)
    assert {:ok, %{"chunks" => 3}} = Import.verify(directory)

    chunk = Path.join(directory, "chunk-0001.ndjson")
    data = File.read!(chunk)
    # A single field changes while the file stays valid JSON: the hash, not the parser, is what
    # detects this.
    File.write!(chunk, String.replace(data, ~s|"datatype":0|, ~s|"datatype":1|))

    assert {:error, %Error{kind: :verification_failed}} = Import.verify(directory)

    :ok = reset!()
    assert {:error, %Error{kind: :verification_failed}} = Import.import(directory, ns)

    # Chunk 0 was written before the damage was found; records from later chunks were not.
    assert {:ok, _} = KV.get(ns, "k1")
    assert {:error, %Error{kind: :key_not_found}} = KV.get(ns, "k5")
  end

  test "re-running an import is idempotent and reports what it skipped", %{directory: directory} do
    ns = ns()
    {:ok, _} = KV.upsert(ns, "a", ~s|{"n": 1}|)
    {:ok, _} = KV.upsert(ns, "b", ~s|{"n": 2}|)
    assert {:ok, _} = Export.export(ns, directory)
    :ok = reset!()

    assert {:ok, %{"written" => 2}} = Import.import(directory, ns)
    assert {:ok, %{"written" => 0, "skipped" => 2}} = Import.import(directory, ns)

    # The second run really did not touch the documents.
    {:ok, before} = KV.get(ns, "a")
    assert {:ok, %{"written" => 0}} = Import.import(directory, ns)
    {:ok, after_second} = KV.get(ns, "a")
    assert after_second.cas == before.cas
  end

  test "an interrupted import resumes after the last verified chunk", %{directory: directory} do
    ns = ns()

    for n <- 1..6 do
      {:ok, _} = KV.upsert(ns, "k#{n}", ~s|{"n": #{n}}|)
    end

    assert {:ok, _} = Export.export(ns, directory, chunk_records: 2)
    :ok = reset!()

    # Simulate an import that verified chunk 0 and then stopped.
    File.write!(Path.join(directory, "import.checkpoint"), "1")

    assert {:ok, imported} = Import.import(directory, ns)
    assert imported["resumed_from"] == 1
    assert imported["written"] == 4

    assert {:error, %Error{kind: :key_not_found}} = KV.get(ns, "k1")
    assert {:ok, _} = KV.get(ns, "k3")
  end

  test "a manifest with another format is refused instead of half-imported", %{directory: directory} do
    ns = ns()
    {:ok, _} = KV.upsert(ns, "a", ~s|{"n": 1}|)
    assert {:ok, _} = Export.export(ns, directory)

    manifest_path = Path.join(directory, "manifest.json")
    manifest = manifest_path |> File.read!() |> Jason.decode!()
    File.write!(manifest_path, Jason.encode!(%{manifest | "format" => "something-else/9"}))

    assert {:error, %Error{kind: :verification_failed}} = Import.verify(directory)
    assert {:error, %Error{kind: :verification_failed}} = Import.import(directory, ns)
  end

  test "an imported collection verifies against the export it came from", %{directory: directory} do
    ns = ns()
    binary = <<0xFF, 0xFE, 0x00, 0x01>>

    {:ok, _} = KV.upsert(ns, "text", ~s|{"name": "Ada"}|, flags: 3, datatype: 1)
    {:ok, _} = KV.upsert(ns, "binary", binary)
    {:ok, _} = KV.upsert(ns, "expiring", ~s|{"n": 1}|, expiry: 3_600)

    assert {:ok, _} = Export.export(ns, directory, chunk_records: 2)
    :ok = reset!()
    assert {:ok, _} = Import.import(directory, ns)

    assert {:ok, report} = Import.verify_imported(directory, ns)
    assert report["match"]
    assert report["checked"] == 3
    assert report["imported"] == 3 and report["exported"] == 3

    # A body changed after the import is a fidelity failure, and the report names the field.
    Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET body_raw = '{}' WHERE collection_id = $1 AND document_key = 'text'",
      [ns.collection_id]
    )

    assert {:ok, report} = Import.verify_imported(directory, ns)
    refute report["match"]
    assert [%{"key" => key, "fields" => ["body"]}] = report["mismatched"]
    assert Base.decode64!(key) == "text"

    # A key that is gone is reported separately: it is missing, not mismatched.
    Pools.query!(
      :admin,
      "DELETE FROM cc_data.documents WHERE collection_id = $1 AND document_key = 'binary'",
      [ns.collection_id]
    )

    assert {:ok, report} = Import.verify_imported(directory, ns)
    refute report["match"]
    assert Enum.map(report["missing"], &Base.decode64!/1) == ["binary"]
  end

  test "a lost expiry is a fidelity failure even though the body matches", %{directory: directory} do
    ns = ns()
    {:ok, _} = KV.upsert(ns, "expiring", ~s|{"n": 1}|, expiry: 3_600)
    assert {:ok, _} = Export.export(ns, directory)

    # Simulate an importer that dropped the TTL: the document content is untouched, so only the
    # expiry comparison can catch it.
    Pools.query!(
      :admin,
      "UPDATE cc_data.documents SET expires_at = NULL WHERE collection_id = $1 AND document_key = 'expiring'",
      [ns.collection_id]
    )

    assert {:ok, report} = Import.verify_imported(directory, ns)
    refute report["match"]
    assert [%{"fields" => ["expires_at_ms"]}] = report["mismatched"]
  end

  test "a document that is not in the export is counted but not listed", %{directory: directory} do
    ns = ns()
    {:ok, _} = KV.upsert(ns, "a", ~s|{"n": 1}|)
    assert {:ok, _} = Export.export(ns, directory)

    :ok = reset!()
    assert {:ok, _} = Import.import(directory, ns)
    {:ok, _} = KV.upsert(ns, "stranger", ~s|{"n": 2}|)

    assert {:ok, report} = Import.verify_imported(directory, ns)
    refute report["match"]
    assert report["extra_count"] == 1
    assert report["missing"] == [] and report["mismatched"] == []
  end

  defp rewrite_chunk(directory, fun) do
    [chunk] = Path.wildcard(Path.join(directory, "chunk-*.ndjson"))
    records = chunk |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&Jason.decode!/1)
    data = Enum.map_join(records, "\n", fn record -> Jason.encode!(fun.(record)) end) <> "\n"
    File.write!(chunk, data)

    # The manifest has to follow, or the change is indistinguishable from corruption.
    manifest_path = Path.join(directory, "manifest.json")
    manifest = manifest_path |> File.read!() |> Jason.decode!()

    chunks =
      Enum.map(manifest["chunks"], fn meta ->
        if Path.join(directory, meta["file"]) == chunk do
          Map.put(meta, "sha256", Export.sha256(data))
        else
          meta
        end
      end)

    File.write!(manifest_path, Jason.encode!(%{manifest | "chunks" => chunks}, pretty: true))
  end
end
