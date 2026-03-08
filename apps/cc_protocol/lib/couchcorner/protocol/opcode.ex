# Copyright (c) 2024 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Opcode do
  @moduledoc """
  Binary protocol opcodes.

  Opcode numbers are part of the wire contract. Names are mapped in both directions with a static
  table: an unknown opcode from the network never becomes a new atom (the specification forbids
  dynamically created atoms from untrusted input).
  """

  @opcodes %{
    0x00 => {:get, :read, false},
    0x01 => {:set, :write, false},
    0x02 => {:add, :write, false},
    0x03 => {:replace, :write, false},
    0x04 => {:delete, :write, false},
    0x05 => {:increment, :counter, false},
    0x06 => {:decrement, :counter, false},
    0x07 => {:quit, :connection, false},
    0x08 => {:flush, :admin, false},
    0x09 => {:getq, :read, true},
    0x0A => {:noop, :diagnostics, false},
    0x0B => {:version, :diagnostics, false},
    0x0C => {:getk, :read, false},
    0x0D => {:getkq, :read, true},
    0x0E => {:append, :write, false},
    0x0F => {:prepend, :write, false},
    0x10 => {:stat, :diagnostics, false},
    0x11 => {:setq, :write, true},
    0x12 => {:addq, :write, true},
    0x13 => {:replaceq, :write, true},
    0x14 => {:deleteq, :write, true},
    0x15 => {:incrementq, :counter, true},
    0x16 => {:decrementq, :counter, true},
    0x17 => {:quitq, :connection, true},
    0x18 => {:flushq, :admin, true},
    0x19 => {:appendq, :write, true},
    0x1A => {:prependq, :write, true},
    0x1C => {:touch, :expiration, false},
    0x1D => {:gat, :expiration, false},
    0x1E => {:gatq, :expiration, true},
    0x1F => {:hello, :bootstrap, false},
    0x20 => {:sasl_list_mechs, :auth, false},
    0x21 => {:sasl_auth, :auth, false},
    0x22 => {:sasl_step, :auth, false},
    0x27 => {:audit, :admin, false},
    0x48 => {:get_all_vb_seqnos, :diagnostics, false},
    0x50 => {:dcp_open, :dcp, false},
    0x51 => {:dcp_add_stream, :dcp, false},
    0x52 => {:dcp_close_stream, :dcp, false},
    0x53 => {:dcp_stream_req, :dcp, false},
    0x54 => {:dcp_failover_log, :dcp, false},
    0x55 => {:dcp_stream_end, :dcp, false},
    0x56 => {:dcp_snapshot, :dcp, false},
    0x57 => {:dcp_mutation, :dcp, false},
    0x58 => {:dcp_deletion, :dcp, false},
    0x59 => {:dcp_expiration, :dcp, false},
    0x5A => {:dcp_flush, :dcp, false},
    0x5B => {:dcp_set_vbucket_state, :dcp, false},
    0x5C => {:dcp_noop, :dcp, false},
    0x5D => {:dcp_buffer_ack, :dcp, false},
    0x5E => {:dcp_control, :dcp, false},
    0x5F => {:dcp_system_event, :dcp, false},
    0x64 => {:dcp_seqno_advanced, :dcp, false},
    0x83 => {:get_replica, :read, false},
    0x89 => {:select_bucket, :bootstrap, false},
    0x91 => {:observe_seqno, :diagnostics, false},
    0x92 => {:observe, :diagnostics, false},
    0x94 => {:get_locked, :locking, false},
    0x95 => {:unlock, :locking, false},
    0xA0 => {:get_meta, :read, false},
    0xA2 => {:set_with_meta, :dcp, false},
    0xA4 => {:add_with_meta, :dcp, false},
    0xA8 => {:delete_with_meta, :dcp, false},
    0xB5 => {:get_cluster_config, :bootstrap, false},
    0xB6 => {:get_random_key, :read, false},
    0xBA => {:get_collections_manifest, :collections, false},
    0xBB => {:collections_get_cid, :collections, false},
    0xC5 => {:subdoc_get, :subdoc, false},
    0xC6 => {:subdoc_exists, :subdoc, false},
    0xC7 => {:subdoc_dict_add, :subdoc, false},
    0xC8 => {:subdoc_dict_upsert, :subdoc, false},
    0xC9 => {:subdoc_delete, :subdoc, false},
    0xCA => {:subdoc_replace, :subdoc, false},
    0xCB => {:subdoc_array_push_last, :subdoc, false},
    0xCC => {:subdoc_array_push_first, :subdoc, false},
    0xCD => {:subdoc_array_insert, :subdoc, false},
    0xCE => {:subdoc_array_add_unique, :subdoc, false},
    0xCF => {:subdoc_counter, :subdoc, false},
    0xD0 => {:subdoc_multi_lookup, :subdoc, false},
    0xD1 => {:subdoc_multi_mutation, :subdoc, false},
    0xD2 => {:subdoc_get_count, :subdoc, false},
    0xFE => {:get_error_map, :diagnostics, false}
  }

  @quiet_to_base %{
    getq: :get,
    getkq: :getk,
    setq: :set,
    addq: :add,
    replaceq: :replace,
    deleteq: :delete,
    incrementq: :increment,
    decrementq: :decrement,
    quitq: :quit,
    flushq: :flush,
    appendq: :append,
    prependq: :prepend,
    gatq: :gat
  }

  @by_name Map.new(@opcodes, fn {code, {name, family, quiet?}} -> {name, {code, family, quiet?}} end)

  @doc "Opcode name, or `:unknown_command`."
  @spec name(non_neg_integer()) :: atom()
  def name(code) do
    case Map.fetch(@opcodes, code) do
      {:ok, {name, _family, _quiet?}} -> name
      :error -> :unknown_command
    end
  end

  @doc "Numeric opcode for a known name."
  @spec code(atom()) :: non_neg_integer() | nil
  def code(name) do
    case Map.fetch(@by_name, name) do
      {:ok, {code, _family, _quiet?}} -> code
      :error -> nil
    end
  end

  @doc "Operation family (read, write, subdoc, dcp, ...)."
  @spec family(non_neg_integer()) :: atom()
  def family(code) do
    case Map.fetch(@opcodes, code) do
      {:ok, {_name, family, _quiet?}} -> family
      :error -> :unknown
    end
  end

  @doc "True when the client expects no response unless the operation fails."
  @spec quiet?(non_neg_integer()) :: boolean()
  def quiet?(code) do
    case Map.fetch(@opcodes, code) do
      {:ok, {_name, _family, quiet?}} -> quiet?
      :error -> false
    end
  end

  @doc "The non-quiet operation a quiet opcode maps to (`GETQ` -> `GET`)."
  @spec base(non_neg_integer()) :: non_neg_integer()
  def base(code) do
    case Map.fetch(@by_name, quiet_base_name(name(code))) do
      {:ok, {base_code, _family, _quiet?}} -> base_code
      :error -> code
    end
  end

  defp quiet_base_name(name) do
    case Map.fetch(@quiet_to_base, name) do
      {:ok, base} -> base
      :error -> name
    end
  end

  @doc """
  True when CouchCorner implements the operation. The list is conservative: an opcode that is not
  in it is answered with `UNKNOWN_COMMAND` or `NOT_SUPPORTED`, never silently ignored.
  """
  @spec supported?(non_neg_integer()) :: boolean()
  def supported?(code) do
    name(code) in [
      :get,
      :getk,
      :getq,
      :getkq,
      :set,
      :setq,
      :add,
      :addq,
      :replace,
      :replaceq,
      :delete,
      :deleteq,
      :increment,
      :incrementq,
      :decrement,
      :decrementq,
      :touch,
      :gat,
      :gatq,
      :append,
      :appendq,
      :prepend,
      :prependq,
      :noop,
      :version,
      :stat,
      :quit,
      :quitq,
      :hello,
      :sasl_list_mechs,
      :sasl_auth,
      :sasl_step,
      :select_bucket,
      :get_cluster_config,
      :get_collections_manifest,
      :collections_get_cid,
      :get_random_key,
      :get_error_map,
      :get_locked,
      :unlock,
      :get_all_vb_seqnos,
      :observe_seqno,
      :subdoc_get,
      :subdoc_exists,
      :subdoc_dict_add,
      :subdoc_dict_upsert,
      :subdoc_delete,
      :subdoc_replace,
      :subdoc_array_push_last,
      :subdoc_array_push_first,
      :subdoc_array_insert,
      :subdoc_array_add_unique,
      :subdoc_counter,
      :subdoc_multi_lookup,
      :subdoc_multi_mutation,
      :subdoc_get_count,
      :dcp_open,
      :dcp_stream_req,
      :dcp_failover_log,
      :dcp_noop,
      :dcp_buffer_ack,
      :dcp_control,
      :dcp_close_stream
    ]
  end

  @doc "All known opcodes as `{code, name, family}` tuples."
  @spec all() :: [{non_neg_integer(), atom(), atom()}]
  def all do
    Enum.map(@opcodes, fn {code, {name, family, _quiet?}} -> {code, name, family} end)
    |> Enum.sort()
  end
end
