# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.KV do
  @moduledoc """
  The KV operation surface.

  `cc_storage` knows how to read and write a document; this module knows what a *protocol
  operation* means. Three things happen here consistently for every call:

    1. **Validation before storage.** Key and value bounds are checked without a round trip.
    2. **Durability resolution before the write.** A request that asks for a guarantee this
       deployment cannot provide is rejected instead of being silently downgraded (ADR 0010).
    3. **One place to change policy.** If a later release adds per-bucket value limits or
       namespaced quotas, they land here rather than in `cc_protocol` or `cc_storage`.

  The session passes a resolved `%Namespace{}` (so authorisation and storage agree on where the
  document lives) plus the key and options. Options are forwarded to storage, which understands
  `:pool`, `:flags`, `:datatype`, `:expiry`, `:xattrs` and `:now`.

  Nothing in this module logs a key or a value. KV keys are user data; a hot-key investigation
  reads telemetry, not logs.
  """

  alias CouchCorner.Core.{Counter, Error, Namespace}
  alias CouchCorner.KV.{Durability, Key, Subdoc}
  alias CouchCorner.Storage.Documents

  @type mutation :: %{cas: non_neg_integer(), token: CouchCorner.Core.MutationToken.t()}

  @doc "Read a document. Expired documents are `KEY_ENOENT`."
  @spec get(Namespace.t(), binary(), keyword()) ::
          {:ok, CouchCorner.Core.Document.t()} | {:error, Error.t()}
  def get(%Namespace{} = ns, key, opts \\ []) do
    with :ok <- Key.validate(key) do
      Documents.get(ns, key, opts)
    end
  end

  @doc "Read a document and update its expiry atomically."
  @spec get_and_touch(Namespace.t(), binary(), non_neg_integer(), keyword()) ::
          {:ok, CouchCorner.Core.Document.t(), mutation()} | {:error, Error.t()}
  def get_and_touch(%Namespace{} = ns, key, expiry_seconds, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- durability(opts) do
      Documents.get_and_touch(ns, key, expiry_seconds, opts)
    end
  end

  @doc "`ADD`: create a document, failing if a live one exists."
  @spec insert(Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def insert(%Namespace{} = ns, key, value, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- Key.validate_value(value),
         :ok <- durability(opts) do
      Documents.insert(ns, key, value, opts)
    end
  end

  @doc "`SET`: create or replace a document unconditionally."
  @spec upsert(Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def upsert(%Namespace{} = ns, key, value, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- Key.validate_value(value),
         :ok <- durability(opts) do
      Documents.upsert(ns, key, value, opts)
    end
  end

  @doc "`REPLACE`: replace, optionally conditioned on a non-zero CAS."
  @spec replace(Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def replace(%Namespace{} = ns, key, value, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- Key.validate_value(value),
         :ok <- durability(opts) do
      Documents.replace(ns, key, value, opts)
    end
  end

  @doc "`DELETE`: remove, optionally conditioned on a non-zero CAS."
  @spec remove(Namespace.t(), binary(), keyword()) :: {:ok, mutation()} | {:error, Error.t()}
  def remove(%Namespace{} = ns, key, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- durability(opts) do
      Documents.remove(ns, key, opts)
    end
  end

  @doc "`TOUCH`: update expiry only."
  @spec touch(Namespace.t(), binary(), non_neg_integer(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def touch(%Namespace{} = ns, key, expiry_seconds, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- durability(opts) do
      Documents.touch(ns, key, expiry_seconds, opts)
    end
  end

  @doc """
  `INCREMENT`: unsigned 64-bit addition with wraparound, creating the counter when absent.
  """
  @spec increment(
          Namespace.t(),
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, %{value: non_neg_integer(), mutation: mutation()}} | {:error, Error.t()}
  def increment(%Namespace{} = ns, key, delta, initial, expiry_seconds, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- validate_delta(delta),
         :ok <- Key.validate_value(Counter.encode(initial)),
         :ok <- durability(opts) do
      Documents.increment(ns, key, delta, initial, expiry_seconds, opts)
    end
  end

  @doc """
  `DECREMENT`: subtraction is addition with the two's-complement delta. The stored value stays
  an unsigned 64-bit number; `decrement` by 1 from 0 yields `2^64 - 1`.
  """
  @spec decrement(
          Namespace.t(),
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, %{value: non_neg_integer(), mutation: mutation()}} | {:error, Error.t()}
  def decrement(%Namespace{} = ns, key, delta, initial, expiry_seconds, opts \\ []) do
    with :ok <- validate_delta(delta),
         :ok <- durability(opts) do
      Documents.increment(ns, key, Counter.negate(delta), initial, expiry_seconds, opts)
    end
  end

  @doc "`APPEND`: concatenate raw bytes to an existing document."
  @spec append(Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def append(%Namespace{} = ns, key, value, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- Key.validate_value(value),
         :ok <- durability(opts) do
      Documents.concat(ns, key, value, :append, opts)
    end
  end

  @doc "`PREPEND`: concatenate raw bytes before an existing document."
  @spec prepend(Namespace.t(), binary(), binary(), keyword()) ::
          {:ok, mutation()} | {:error, Error.t()}
  def prepend(%Namespace{} = ns, key, value, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- Key.validate_value(value),
         :ok <- durability(opts) do
      Documents.concat(ns, key, value, :prepend, opts)
    end
  end

  @doc """
  Evaluate subdocument lookups. Returns one result per operation plus the document's flags,
  which the protocol returns in the response extras of a single-path lookup.

  A multi-lookup returns `SUCCESS` at the top level with per-path statuses, so the result list
  is where a missing path is reported; only a missing document or a non-JSON document fails the
  whole request.
  """
  @spec subdoc_lookup(Namespace.t(), binary(), [map()], keyword()) ::
          {:ok, [{:ok, term()} | {:error, atom()}], non_neg_integer(), non_neg_integer()}
          | {:error, Error.t()}
  def subdoc_lookup(%Namespace{} = ns, key, operations, opts \\ []) do
    with :ok <- Key.validate(key),
         {:ok, doc} <- Documents.get(ns, key, opts),
         {:ok, json} <- decode_json_document(doc) do
      {:ok, Subdoc.lookup(json, operations), doc.flags, doc.cas}
    end
  end

  @doc """
  Apply a plan of subdocument mutations atomically.

  The engine runs against a decoded copy; storage writes the result only if every operation
  succeeded. A failure carries the operation index in `details` so the session can return the
  multi-mutation error body.
  """
  @spec subdoc_mutate(Namespace.t(), binary(), [map()], keyword()) ::
          {:ok, [term()], mutation()} | {:error, Error.t()}
  def subdoc_mutate(%Namespace{} = ns, key, operations, opts \\ []) do
    with :ok <- Key.validate(key),
         :ok <- durability(opts) do
      plan = fn
        nil ->
          {:error, Error.new(:key_not_found)}

        doc ->
          with {:ok, json} <- decode_json_document(doc),
               {:ok, updated, results} <- apply_subdoc_plan(json, operations),
               {:ok, raw} <- encode_json_document(updated) do
            update = [datatype: 1, result: results] ++ expiry_option(opts)
            {:ok, raw, update}
          end
      end

      case Documents.mutate_in(ns, key, plan, opts) do
        {:ok, %{mutation: mutation, result: results}} -> {:ok, results, mutation}
        {:error, error} -> {:error, error}
      end
    end
  end

  defp apply_subdoc_plan(json, operations) do
    case Subdoc.mutate(json, operations) do
      {:ok, updated, results} ->
        {:ok, updated, results}

      {:error, index, status} ->
        {:error, Error.new(status, details: %{index: index})}
    end
  end

  defp decode_json_document(doc) do
    if Bitwise.band(doc.datatype, 1) == 1 do
      case Jason.decode(doc.value) do
        {:ok, json} -> {:ok, json}
        {:error, _} -> {:error, Error.new(:subdoc_doc_not_json)}
      end
    else
      {:error, Error.new(:subdoc_doc_not_json)}
    end
  end

  defp encode_json_document(json) do
    {:ok, Jason.encode!(json)}
  rescue
    _ -> {:error, Error.new(:subdoc_doc_not_json)}
  end

  defp expiry_option(opts) do
    if Keyword.has_key?(opts, :expiry), do: [expiry: Keyword.get(opts, :expiry)], else: []
  end

  @doc "`GET_RANDOM_KEY`: a live key from the collection, or `KEY_ENOENT` when empty."
  @spec random_key(Namespace.t(), keyword()) :: {:ok, binary()} | {:error, Error.t()}
  def random_key(%Namespace{} = ns, opts \\ []), do: Documents.random_key(ns, opts)

  @doc """
  Interpret the durability level carried by a request and check it against the profile.
  `opts[:durability]` is the protocol level; `opts[:durability_timeout_ms]` is advisory and is
  not used to shorten a commit. A timeout in the client's requested millisecond budget is the
  session's job, not the storage engine's.
  """
  @spec durability(keyword()) :: :ok | {:error, Error.t()}
  def durability(opts) do
    Durability.check(Keyword.get(opts, :durability, 0), opts)
  end

  defp validate_delta(delta) when is_integer(delta) and delta >= 0 do
    cond do
      delta > Counter.max() ->
        {:error, Error.new(:delta_badval, message: "Counter delta is out of range")}

      true ->
        :ok
    end
  end

  defp validate_delta(_delta),
    do: {:error, Error.new(:delta_badval, message: "Counter delta must be a non-negative integer")}
end
