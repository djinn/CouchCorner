# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Consistency do
  @moduledoc """
  Mutation tokens, visibility levels and the honest classification of ambiguous outcomes.

  A mutation token is `(bucket, vBucket, vBucket UUID, sequence)`. The sequence is allocated by
  `CouchCorner.Storage.Sequencer` *inside* the mutation's transaction, so the row's visibility
  obeys commit visibility: a token whose sequence is not yet readable belongs to a transaction
  that has not committed. That single property is what makes `at_plus` implementable without a
  second, hand-maintained log — waiting for `last_seqno >= sequence` is waiting for the commit.

  Three visibility levels are distinguished:

    * `:none` — read what the primary sees when the statement runs;
    * `:request_plus` — observe every mutation that had been acknowledged before this request
      started. On a single primary that is the same as `:none`, because a statement begins after
      the previous commits; the marker is still taken so that a future replica-aware read has
      something to compare against;
    * `:at_plus` — observe at least the mutations named by a scan vector.

  `await/2` blocks until the tokens are satisfied or the deadline passes. It does not sleep in a
  tight loop: the poll interval is bounded and the timeout is reported with the tokens that were
  still unseen, so an operator can tell "the mutation was rolled back" from "the mutation is
  slow".

  Durability levels are checked by `CouchCorner.KV.Durability`; this module re-exports the check
  so that "impossible" is decided in one place and cannot be relaxed by a caller.
  """

  alias CouchCorner.Core.{Error, MutationToken, Namespace}
  alias CouchCorner.KV.Durability
  alias CouchCorner.Storage.Sequencer

  @poll_interval_ms 10
  @default_timeout_ms 10_000

  @doc """
  A marker for `request_plus`: every mutation acknowledged before this call.

  The marker is a map of vBucket vectors, exactly the shape `await/2` accepts.
  """
  @spec marker(Namespace.t(), atom()) :: %{(0..1023) => map()}
  def marker(%Namespace{} = namespace, pool \\ :kv) do
    vectors(pool, namespace.bucket_id)
  end

  @doc """
  Wait until every token in the vector is visible, or the deadline passes.

  Accepts one token, a list, or a map of `vbucket => %{uuid: ..., sequence: ...}`. The result is
  `:ok`, `{:error, %Error{kind: :timeout}}` with the unseen tokens in the details, or
  `{:error, %Error{kind: :mutation_token_mismatch}}` when a token names a previous incarnation of
  a vBucket (the sequence numbers it refers to no longer mean anything).
  """
  @spec await(term(), keyword()) :: :ok | {:error, Error.t()}
  def await(vector, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    pool = Keyword.get(opts, :pool, :kv)
    namespace = Keyword.fetch!(opts, :namespace)
    tokens = tokens(vector)

    deadline = System.monotonic_time(:millisecond) + timeout
    poll(tokens, pool, namespace.bucket_id, deadline)
  end

  @doc "True when the token is visible now."
  @spec satisfied?(MutationToken.t() | map(), Namespace.t(), atom()) :: boolean()
  def satisfied?(token, %Namespace{} = namespace, pool \\ :kv) do
    token = normalise(token)

    case vectors(pool, namespace.bucket_id) do
      %{} = vectors ->
        case Map.get(vectors, token.vbucket) do
          nil ->
            false

          %{uuid: uuid, sequence: sequence} ->
            uuid == token.vbucket_uuid and sequence >= token.sequence
        end
    end
  end

  @doc """
  Current sequence vectors for a bucket: `vbucket => %{uuid:, sequence:}`.

  Only vBuckets that have been written to appear, because an allocation is what creates the row.
  A missing vBucket is therefore "sequence zero", which `satisfied?/2` treats as unsatisfied for
  any token with a positive sequence.
  """
  @spec vectors(atom(), non_neg_integer()) :: %{(0..1023) => map()}
  def vectors(pool, bucket_id), do: Sequencer.vectors(pool, bucket_id)

  @doc """
  Parse a consistency value as SDKs send it.

  `"none"`, `"request_plus"` and `"at_plus"` are level names; at-plus carries a scan vector as a
  map of `{"vb:uuid": sequence}` strings, which is the shape the query service documents.
  """
  @spec visibility(term()) ::
          {:ok, :none | :request_plus | {:at_plus, [MutationToken.t()]}} | {:error, Error.t()}
  def visibility(nil), do: {:ok, :none}
  def visibility("none"), do: {:ok, :none}
  def visibility("request_plus"), do: {:ok, :request_plus}

  def visibility(%{} = scan_vector) do
    tokens =
      Enum.map(scan_vector, fn
        {key, sequence} when is_binary(key) ->
          case String.split(key, ":") do
            [vbucket, uuid] ->
              %MutationToken{
                bucket: "",
                vbucket: String.to_integer(vbucket),
                vbucket_uuid: String.to_integer(uuid),
                sequence: sequence
              }

            _ ->
              raise ArgumentError
          end
      end)

    {:ok, {:at_plus, tokens}}
  rescue
    _ ->
      {:error, Error.new(:invalid_argument, message: "Invalid at_plus scan vector")}
  end

  def visibility(_other),
    do: {:error, Error.new(:invalid_argument, message: "Unknown consistency level")}

  @doc """
  Classify a failed mutation.

  `:not_applied` means the server knows the mutation did not commit (a conflict, a validation
  failure, a CAS mismatch, an authorisation denial). `:maybe_applied` means the connection or
  the statement was lost after it had been sent and the outcome is unknown. Clients must not
  blindly retry the second kind; that is the whole point of distinguishing them.
  """
  @spec classify(Error.t() | atom()) :: :not_applied | :maybe_applied
  def classify(%Error{kind: kind}), do: classify(kind)

  def classify(kind)
      when kind in [
             :cas_mismatch,
             :key_exists,
             :key_not_found,
             :invalid_argument,
             :value_too_large,
             :auth_failure,
             :forbidden,
             :durability_impossible,
             :durability_invalid_level,
             :subdoc_path_not_found,
             :subdoc_path_exists,
             :subdoc_invalid_path,
             :delta_badval,
             :conflict
           ],
      do: :not_applied

  def classify(kind) when kind in [:timeout, :temp_failure, :busy, :internal], do: :maybe_applied
  def classify(_kind), do: :maybe_applied

  @doc "Resolve the configured durability profile; raises `invalid_config` when unknown."
  @spec durability_profile() :: map()
  def durability_profile, do: Durability.profile()

  @doc """
  Check a durability level against a profile (the deployment's, by default).

  Accepts the atom names used in this codebase or the integers used on the wire; the wire
  encoding is a protocol detail, not something a caller should have to remember.
  """
  @spec check_durability(atom() | non_neg_integer(), keyword()) :: :ok | {:error, Error.t()}
  def check_durability(level, opts \\ []) do
    Durability.check(level_number(level), opts)
  end

  @doc "The wire level for an atom name, or the integer itself."
  @spec level_number(atom() | non_neg_integer()) :: non_neg_integer() | nil
  def level_number(level) when is_integer(level), do: level

  def level_number(level) when is_atom(level) do
    Durability.levels() |> Enum.find_value(fn {number, name} -> if name == level, do: number end)
  end

  @doc "Human-readable form of a vector, for diagnostics and error details."
  @spec describe(term()) :: String.t()
  def describe(vector) do
    vector
    |> tokens()
    |> Enum.map_join(", ", fn token ->
      "#{token.vbucket}:#{token.vbucket_uuid}:#{token.sequence}"
    end)
  end

  # -- internals ---------------------------------------------------------------------------

  defp poll([], _pool, _bucket_id, _deadline), do: :ok

  defp poll(tokens, pool, bucket_id, deadline) do
    case check(tokens, vectors(pool, bucket_id)) do
      {:ok, []} ->
        :ok

      {:ok, missing} ->
        if System.monotonic_time(:millisecond) >= deadline do
          {:error,
           Error.new(:timeout,
             message: "Timed out waiting for consistency",
             details: %{unseen: describe(missing)}
           )}
        else
          Process.sleep(@poll_interval_ms)
          poll(tokens, pool, bucket_id, deadline)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp check(tokens, vectors) do
    Enum.reduce_while(tokens, {:ok, []}, fn token, {:ok, missing} ->
      case Map.get(vectors, token.vbucket) do
        nil ->
          {:cont, {:ok, [token | missing]}}

        %{uuid: uuid} when uuid != token.vbucket_uuid ->
          {:halt,
           {:error,
            Error.new(:mutation_token_mismatch,
              message: "Mutation token names a previous vBucket incarnation",
              details: %{token: describe([token]), expected_uuid: uuid}
            )}}

        %{sequence: sequence} when sequence >= token.sequence ->
          {:cont, {:ok, missing}}

        _ ->
          {:cont, {:ok, [token | missing]}}
      end
    end)
  end

  defp tokens(token) when is_map(token) and is_struct(token, MutationToken), do: [token]

  defp tokens(%{} = scan_vector) when not is_struct(scan_vector) do
    Enum.flat_map(scan_vector, fn
      {vbucket, %{uuid: uuid, sequence: sequence}} ->
        [%MutationToken{bucket: "", vbucket: vbucket, vbucket_uuid: uuid, sequence: sequence}]

      {vbucket, sequence} when is_integer(vbucket) and is_integer(sequence) ->
        [%MutationToken{bucket: "", vbucket: vbucket, vbucket_uuid: 0, sequence: sequence}]
    end)
  end

  defp tokens(list) when is_list(list), do: Enum.map(list, &normalise/1)
  defp tokens(other), do: [normalise(other)]

  defp normalise(%MutationToken{} = token), do: token

  defp normalise(%{vbucket: vbucket, vbucket_uuid: uuid, sequence: sequence} = map) do
    %MutationToken{
      bucket: Map.get(map, :bucket, ""),
      vbucket: vbucket,
      vbucket_uuid: uuid,
      sequence: sequence
    }
  end
end
