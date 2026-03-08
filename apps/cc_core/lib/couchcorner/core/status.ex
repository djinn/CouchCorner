# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Core.Status do
  @moduledoc """
  Memcached/Couchbase binary protocol status codes.

  The values are part of the wire contract and are therefore copied from the published
  protocol, not derived from any implementation. Names follow the protocol documentation so
  that error mapping tables can be read next to captured traces.
  """

  @statuses %{
    success: 0x0000,
    key_enoent: 0x0001,
    key_eexists: 0x0002,
    e2big: 0x0003,
    einval: 0x0004,
    not_stored: 0x0005,
    delta_badval: 0x0006,
    not_my_vbucket: 0x0007,
    no_bucket: 0x0008,
    locked: 0x0009,
    would_throttle: 0x000C,
    config_only: 0x000D,
    cas_value_invalid: 0x000F,
    auth_stale: 0x001F,
    auth_error: 0x0020,
    auth_continue: 0x0021,
    erange: 0x0022,
    rollback: 0x0023,
    eaccess: 0x0024,
    not_initialized: 0x0025,
    unknown_command: 0x0081,
    enomem: 0x0082,
    not_supported: 0x0083,
    einternal: 0x0084,
    ebusy: 0x0085,
    tmpfail: 0x0086,
    xattr_einval: 0x0087,
    unknown_collection: 0x0088,
    durability_invalid_level: 0x00A0,
    durability_impossible: 0x00A1,
    sync_write_in_progress: 0x00A2,
    sync_write_ambiguous: 0x00A3,
    sync_write_recommit_in_progress: 0x00A4,
    range_scan_more: 0x00A6,
    range_scan_complete: 0x00A7,
    subdoc_path_not_found: 0x00C0,
    subdoc_path_exists: 0x00C1,
    subdoc_value_too_deep: 0x00C2,
    subdoc_invalid_path: 0x00C3,
    subdoc_path_mismatch: 0x00C4,
    subdoc_doc_too_deep: 0x00C5,
    subdoc_doc_not_json: 0x00C6,
    subdoc_number_too_big: 0x00C7,
    subdoc_delta_invalid: 0x00C8,
    subdoc_path_invalid: 0x00C9,
    subdoc_path_too_big: 0x00CA,
    subdoc_invalid_combo: 0x00CB,
    subdoc_bad_multi: 0x00CC,
    subdoc_success_deleted: 0x00CD,
    subdoc_multi_path_failure_deleted: 0x00D3,
    unknown_status: 0xFFFF
  }

  @names Map.new(@statuses, fn {name, code} -> {code, name} end)

  @doc "Numeric status for an atom."
  @spec code(atom()) :: non_neg_integer()
  def code(name) when is_atom(name), do: Map.fetch!(@statuses, name)

  @doc "Atom name for a numeric status, or `:unknown_status`."
  @spec name(non_neg_integer()) :: atom()
  def name(code), do: Map.get(@names, code, :unknown_status)

  @doc "All status atoms."
  @spec all() :: [atom()]
  def all, do: Map.keys(@statuses)

  @doc """
  Statuses that indicate the client should retry the request, possibly after refreshing the
  cluster configuration.
  """
  @spec retryable?(non_neg_integer() | atom()) :: boolean()
  def retryable?(code) when is_atom(code), do: code in retryable_names()
  def retryable?(code) when is_integer(code), do: name(code) in retryable_names()

  defp retryable_names,
    do: [:not_my_vbucket, :tmpfail, :ebusy, :would_throttle, :sync_write_in_progress]

  @doc """
  Statuses that mean the connection or its authentication state is unusable.
  """
  @spec terminal?(non_neg_integer() | atom()) :: boolean()
  def terminal?(code) when is_atom(code), do: code in [:auth_error, :no_bucket, :eaccess]
  def terminal?(code) when is_integer(code), do: name(code) in [:auth_error, :no_bucket, :eaccess]
end
