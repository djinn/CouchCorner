# Copyright (c) 2024-2026 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Error do
  @moduledoc """
  One error type for the whole server.

  CouchCorner exposes three different surfaces (binary protocol statuses, query HTTP errors and
  management HTTP errors). Keeping a single catalogue with explicit mappings means a missing
  mapping is a compile-time or test-time failure rather than a silent `500`.

  The query error codes below are the subset SDKs and tooling actually surface. They are chosen
  to be compatible in *category*; the message text is ours and never includes PostgreSQL
  internals (see `SECURITY.md`, "Query error information leakage").
  """

  alias CouchCorner.Core.Error.Redact

  defexception kind: :internal,
               message: "Internal error",
               status: :einternal,
               query_code: 5000,
               http_status: 500,
               category: :internal,
               retryable: false,
               details: %{}

  @type t :: %__MODULE__{
          kind: atom(),
          message: String.t(),
          status: atom(),
          query_code: non_neg_integer(),
          http_status: non_neg_integer(),
          category: atom(),
          retryable: boolean(),
          details: map()
        }

  # kind => {query code, protocol status, http status, category, retryable, default message}
  @catalogue %{
    key_not_found: {12004, :key_enoent, 404, :not_found, false, "Document not found"},
    key_exists: {12009, :key_eexists, 409, :conflict, false, "Document already exists"},
    cas_mismatch: {12009, :key_eexists, 409, :conflict, false, "CAS mismatch"},
    invalid_argument: {1040, :einval, 400, :invalid, false, "Invalid argument"},
    value_too_large: {1040, :e2big, 413, :invalid, false, "Value too large"},
    not_supported: {5010, :not_supported, 501, :unsupported, false, "Operation not supported"},
    not_found: {4040, :key_enoent, 404, :not_found, false, "Not found"},
    unsupported_feature: {5010, :not_supported, 501, :unsupported, false, "Unsupported feature"},
    internal: {5000, :einternal, 500, :internal, false, "Internal error"},
    timeout: {5000, :tmpfail, 408, :transient, true, "Request timed out"},
    busy: {5000, :ebusy, 429, :transient, true, "Server busy"},
    temp_failure: {5000, :tmpfail, 503, :transient, true, "Temporary failure"},
    auth_failure: {13014, :auth_error, 401, :security, false, "Authentication failure"},
    user_not_found: {13014, :auth_error, 404, :not_found, false, "User not found"},
    auth_required: {13014, :auth_error, 401, :security, false, "Authentication required"},
    forbidden: {13000, :eaccess, 403, :security, false, "Forbidden"},
    no_bucket: {12003, :no_bucket, 404, :not_found, false, "Bucket not found"},
    unknown_collection:
      {12003, :unknown_collection, 404, :not_found, false, "Collection not found"},
    keyspace_not_found:
      {12003, :unknown_collection, 404, :not_found, false, "Keyspace not found in CB datastore"},
    locked: {12009, :locked, 409, :conflict, false, "Document is locked"},
    subdoc_path_not_found:
      {12004, :subdoc_path_not_found, 404, :not_found, false, "Subdocument path not found"},
    subdoc_path_exists:
      {12009, :subdoc_path_exists, 409, :conflict, false, "Subdocument path exists"},
    subdoc_doc_not_json: {5000, :subdoc_doc_not_json, 400, :invalid, false, "Document is not JSON"},
    subdoc_invalid_path:
      {5000, :subdoc_invalid_path, 400, :invalid, false, "Invalid subdocument path"},
    subdoc_delta_invalid:
      {5000, :subdoc_delta_invalid, 400, :invalid, false, "Subdocument delta invalid"},
    delta_badval: {5000, :delta_badval, 400, :invalid, false, "Delta invalid"},
    subdoc_path_mismatch:
      {5000, :subdoc_path_mismatch, 400, :invalid, false, "Subdocument path mismatch"},
    subdoc_number_too_big:
      {5000, :subdoc_number_too_big, 400, :invalid, false, "Subdocument number too big"},
    subdoc_path_too_big:
      {5000, :subdoc_path_too_big, 400, :invalid, false, "Subdocument path too big"},
    subdoc_invalid_combo:
      {5000, :subdoc_invalid_combo, 400, :invalid, false, "Invalid subdocument combination"},
    subdoc_value_too_deep:
      {5000, :subdoc_value_too_deep, 400, :invalid, false, "Subdocument value too deep"},
    durability_impossible:
      {5000, :durability_impossible, 409, :unsupported, false, "Requested durability impossible"},
    durability_invalid_level:
      {5000, :durability_invalid_level, 400, :invalid, false, "Invalid durability level"},
    parse_error: {1000, :einval, 400, :invalid, false, "Parsing failure"},
    syntax_error: {1000, :einval, 400, :invalid, false, "Syntax error"},
    keyspace_error: {1040, :einval, 400, :invalid, false, "Invalid keyspace"},
    invalid_function: {1010, :einval, 400, :invalid, false, "Invalid function"},
    parameter_missing: {1040, :einval, 400, :invalid, false, "Missing query parameter"},
    mutation_token_mismatch:
      {5000, :tmpfail, 409, :conflict, false, "Mutation token does not match the vBucket"},
    index_not_found: {12016, :key_enoent, 404, :not_found, false, "Index not found"},
    index_exists: {12017, :key_eexists, 409, :conflict, false, "Index already exists"},
    resource_exhausted: {5000, :enomem, 429, :transient, true, "Resource limit exceeded"},
    invalid_config: {5000, :einval, 500, :internal, false, "Invalid configuration"},
    migration_error: {5000, :einternal, 500, :internal, false, "Migration error"},
    verification_failed: {5000, :einternal, 500, :internal, false, "Verification failed"},
    conflict: {12009, :key_eexists, 409, :conflict, false, "Conflict"}
  }

  @doc "Build an error of `kind`, optionally overriding fields."
  @spec new(atom(), keyword() | map()) :: t()
  def new(kind, overrides \\ []) when is_atom(kind) do
    {query_code, status, http_status, category, retryable, message} = catalogue!(kind)

    base = %__MODULE__{
      kind: kind,
      message: message,
      status: status,
      query_code: query_code,
      http_status: http_status,
      category: category,
      retryable: retryable
    }

    overrides = Map.new(overrides)

    Enum.reduce(overrides, base, fn
      {:details, value}, acc when is_map(value) -> %{acc | details: value}
      {:message, value}, acc when is_binary(value) -> %{acc | message: value}
      {:status, value}, acc when is_atom(value) -> %{acc | status: value}
      {:query_code, value}, acc when is_integer(value) -> %{acc | query_code: value}
      {:http_status, value}, acc when is_integer(value) -> %{acc | http_status: value}
      {:retryable, value}, acc when is_boolean(value) -> %{acc | retryable: value}
      {:kind, value}, acc when is_atom(value) -> %{acc | kind: value}
      {key, _}, _acc -> raise ArgumentError, "unknown error override #{inspect(key)}"
    end)
  end

  defp catalogue!(kind) do
    Map.get(@catalogue, kind) ||
      raise ArgumentError, "no catalogue entry for error kind #{inspect(kind)}"
  end

  @doc "True when the error kind is in the catalogue (used by tests and registry checks)."
  @spec known?(atom()) :: boolean()
  def known?(kind), do: Map.has_key?(@catalogue, kind)

  @doc "All known error kinds."
  @spec kinds() :: [atom()]
  def kinds, do: @catalogue |> Map.keys() |> Enum.sort()

  @doc """
  Convert an arbitrary reason into an error. Used at boundaries (storage, JSON decoding,
  protocol decoding) so that internal exception shapes never escape.
  """
  @spec from_reason(term()) :: t()
  def from_reason(%__MODULE__{} = error), do: error
  def from_reason(:timeout), do: new(:timeout)
  def from_reason(:closed), do: new(:temp_failure)
  def from_reason({:error, %__MODULE__{} = error}), do: error
  def from_reason({:error, reason}), do: from_reason(reason)
  def from_reason(:unsupported), do: new(:not_supported)

  def from_reason(reason) do
    new(:internal, details: %{reason: Redact.term(reason)})
  end

  @doc "Query-service error body (Couchbase-compatible shape)."
  @spec to_query_map(t(), String.t()) :: map()
  def to_query_map(%__MODULE__{} = error, request_id) do
    %{
      "requestID" => request_id,
      "errors" => [
        %{
          "code" => error.query_code,
          "msg" => error.message,
          "retry" => error.retryable
        }
      ],
      "status" => "errors"
    }
  end

  @doc """
  Management/REST error body. Deliberately terse: no stack traces, no SQL, no collection
  identifiers the caller did not supply.
  """
  @spec to_http_map(t()) :: map()
  def to_http_map(%__MODULE__{} = error) do
    %{
      "error" => %{
        "kind" => Atom.to_string(error.kind),
        "message" => error.message,
        "retryable" => error.retryable
      }
    }
  end

  defimpl String.Chars do
    def to_string(%{kind: kind, message: message}), do: "#{kind}: #{message}"
  end

  defmodule Redact do
    @moduledoc false

    @sensitive ~w(password passwd secret token authorization credential)

    # A struct is a map, but it is not enumerable, so `Map.new/2` raises on it. Connection
    # errors from Postgrex are exactly this shape, and they arrive on the error path where a
    # crash would replace a clear failure with a confusing one.
    def term(%_{} = value), do: value |> Map.from_struct() |> term()

    def term(value) when is_map(value) do
      Map.new(value, fn {k, v} ->
        if sensitive?(k), do: {k, "[redacted]"}, else: {k, term(v)}
      end)
    end

    def term(value) when is_list(value), do: Enum.map(value, &term/1)

    def term(value) when is_binary(value) do
      if byte_size(value) > 256, do: binary_part(value, 0, 256) <> "...", else: value
    end

    def term(value) when is_atom(value) or is_number(value), do: value
    def term(value), do: inspect(value, limit: 20, printable_limit: 256)

    defp sensitive?(key) when is_atom(key), do: sensitive?(Atom.to_string(key))

    defp sensitive?(key) when is_binary(key) do
      down = String.downcase(key)
      Enum.any?(@sensitive, &String.contains?(down, &1))
    end

    defp sensitive?(_), do: false
  end
end
