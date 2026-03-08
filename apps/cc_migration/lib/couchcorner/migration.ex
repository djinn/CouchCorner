# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Migration do
  @moduledoc """
  Offline migration of one collection: export, import and verify.

      {:ok, _} = CouchCorner.Migration.export(ns, "/srv/export/customers")
      {:ok, _} = CouchCorner.Migration.verify("/srv/export/customers")
      {:ok, _} = CouchCorner.Migration.import("/srv/export/customers", ns)
      {:ok, report} = CouchCorner.Migration.verify_imported("/srv/export/customers", ns)

  The offline mode is the P0 migration mode: quiesce the source, export, import, verify. Online
  and shadow migration need a DCP consumer and are not part of this layer.

  Two properties are deliberate and worth stating once:

    * The export is a file format, not a snapshot of this server. It is base64 and absolute
      milliseconds precisely so that it can be produced by one system and consumed by another.

    * Verification has two halves. `verify/1` proves the files are intact; `verify_imported/2`
      proves the database holds what the files describe. Passing the first says nothing about the
      second, and a cutover needs both.
  """

  alias CouchCorner.Core.Namespace
  alias CouchCorner.Migration.{Export, Import}

  @doc "Export a collection to a directory. See `CouchCorner.Migration.Export.export/3`."
  defdelegate export(namespace, directory, opts \\ []), to: Export

  @doc "Import an export directory into a collection. See `CouchCorner.Migration.Import.import/3`."
  defdelegate import(directory, namespace, opts \\ []), to: Import

  @doc "Verify the chunks of an export directory. See `CouchCorner.Migration.Import.verify/1`."
  defdelegate verify(directory), to: Import

  @doc """
  Compare an imported collection with its export.

  See `CouchCorner.Migration.Import.verify_imported/2`.
  """
  @spec verify_imported(Path.t(), Namespace.t()) ::
          {:ok, map()} | {:error, CouchCorner.Core.Error.t()}
  defdelegate verify_imported(directory, namespace), to: Import
end
