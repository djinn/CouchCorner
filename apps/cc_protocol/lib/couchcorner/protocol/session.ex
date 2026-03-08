# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.Protocol.Session do
  @moduledoc """
  One client connection: the binary-protocol state machine.

  The session is a plain `:proc_lib` process owning one socket, not a GenServer. Frames are read
  and processed in order; there is no per-request process and no shared writer. That is the
  simplest shape that satisfies the ordering guarantee SDKs rely on, and it makes back-pressure
  explicit: the socket is not read again until the current frame has been answered.

  Phases:

      :hello ──HELLO──► :auth ──SASL_AUTH/STEP──► :ready
                            │                       │
                            └── SELECT_BUCKET ──────┘

  Bootstrap commands (HELLO, SASL, NOOP, VERSION, GET_ERROR_MAP) are accepted before
  authentication because a client cannot authenticate without them. Everything else requires an
  authenticated user; bucket selection additionally requires the bucket to exist.

  Collections change the key encoding (see `CouchCorner.Protocol.Collections`), so the session
  records whether the client negotiated the feature and strips the ULEB128 collection-id prefix
  only for collection-aware commands.

  A malformed frame closes the connection. It never crashes the listener: the session is linked
  to its Ranch connection supervisor and nothing else.
  """

  @behaviour :ranch_protocol

  require Logger

  alias CouchCorner.Auth.{Roles, Sasl}
  alias CouchCorner.Core.{Counter, Error, Namespace, Status}
  alias CouchCorner.KV
  alias CouchCorner.Protocol.{Codec, Collections, Features, Frame, Opcode, Response}
  alias CouchCorner.Storage.Catalog
  alias CouchCorner.Topology

  @server_version "7.6.6-couchcorner"

  @bootstrap [
    :hello,
    :sasl_list_mechs,
    :sasl_auth,
    :sasl_step,
    :noop,
    :version,
    :get_error_map,
    :quit,
    :quitq
  ]

  @reads [:get, :getq, :getk, :getkq]

  @writes [
    :set,
    :setq,
    :add,
    :addq,
    :replace,
    :replaceq,
    :delete,
    :deleteq,
    :append,
    :appendq,
    :prepend,
    :prependq
  ]

  @counters [:increment, :incrementq, :decrement, :decrementq]
  @expiry_ops [:touch, :gat, :gatq]

  @subdoc_lookup [:subdoc_get, :subdoc_exists, :subdoc_get_count]

  @subdoc_mutation [
    :subdoc_dict_add,
    :subdoc_dict_upsert,
    :subdoc_delete,
    :subdoc_replace,
    :subdoc_array_push_last,
    :subdoc_array_push_first,
    :subdoc_array_insert,
    :subdoc_array_add_unique,
    :subdoc_counter
  ]

  @subdoc @subdoc_lookup ++ @subdoc_mutation ++ [:subdoc_multi_lookup, :subdoc_multi_mutation]

  @multilookup_ops [:get, :exists, :get_count]

  @collection_encoded @reads ++ @writes ++ @counters ++ @expiry_ops ++ @subdoc

  @doc false
  @impl true
  def start_link(ref, transport, opts) do
    {:ok, :proc_lib.spawn_link(__MODULE__, :init, [ref, transport, opts])}
  end

  @doc false
  def init(ref, transport, opts) do
    {:ok, socket} = :ranch.handshake(ref)

    peer =
      case transport.peername(socket) do
        {:ok, {address, port}} -> "#{:inet.ntoa(address)}:#{port}"
        _ -> nil
      end

    Logger.metadata(connection: peer)

    max_frame = Keyword.get(opts, :max_frame_bytes, 33_554_432)

    state = %{
      transport: transport,
      socket: socket,
      peer: peer,
      tls: Keyword.get(opts, :tls, false),
      max_frame_bytes: max_frame,
      # A client that never completes a frame must not be able to grow this process's memory.
      max_buffer_bytes: max_frame * 2 + 24,
      buffer: <<>>,
      phase: :hello,
      features: [],
      collections?: false,
      user: nil,
      sasl: nil,
      bucket: nil
    }

    loop(state)
  end

  # -- socket loop ------------------------------------------------------------

  defp loop(state) do
    case state.transport.recv(state.socket, 0, :infinity) do
      {:ok, bytes} ->
        buffer = state.buffer <> bytes
        state = %{state | buffer: buffer}

        if byte_size(buffer) > state.max_buffer_bytes do
          Logger.warning(
            "closing connection: frame buffer exceeded #{state.max_buffer_bytes} bytes"
          )

          close(state)
        else
          drain(state)
        end

      {:error, _reason} ->
        close(state)
    end
  end

  defp drain(state) do
    case Codec.decode(state.buffer, max_frame_bytes: state.max_frame_bytes) do
      {:incomplete, _needed} ->
        loop(state)

      {:ok, frame, rest} ->
        case handle(frame, %{state | buffer: rest}) do
          {:continue, state} -> drain(state)
          {:close, state} -> close(state)
        end

      {:error, reason} ->
        Logger.debug("closing connection after decode error: #{inspect(reason)}")
        close(state)
    end
  end

  defp close(state) do
    state.transport.close(state.socket)
    :ok
  end

  # -- frame lifecycle --------------------------------------------------------

  defp handle(%Frame{} = frame, state) do
    started = System.monotonic_time(:microsecond)

    case dispatch(frame, state) do
      {:close, state} ->
        {:close, state}

      {nil, state} ->
        {:continue, state}

      {%Frame{} = response, state} ->
        elapsed = System.monotonic_time(:microsecond) - started
        response = Response.with_duration(response, max(elapsed, 0))

        case Codec.encode(response) do
          {:ok, iodata} ->
            state.transport.send(state.socket, iodata)
            {:continue, state}

          {:error, reason} ->
            Logger.error("failed to encode response: #{inspect(reason)}")
            {:close, state}
        end
    end
  end

  defp dispatch(frame, state) do
    name = Opcode.name(frame.opcode)

    cond do
      name == :unknown_command ->
        {error(frame, :unknown_command, "Unknown command"), state}

      name in [:quit, :quitq] ->
        {:close, state}

      name in @bootstrap ->
        bootstrap(name, frame, state)

      state.user == nil ->
        {error(frame, :auth_error, "Authentication required"), state}

      name == :select_bucket ->
        select_bucket(frame, state)

      name == :get_cluster_config ->
        get_cluster_config(frame, state)

      name in @collection_encoded ->
        data(name, frame, state)

      name == :get_random_key ->
        get_random_key(frame, state)

      true ->
        {error(frame, :unknown_command, "Command not implemented"), state}
    end
  end

  # -- bootstrap --------------------------------------------------------------

  defp bootstrap(:hello, frame, state) do
    case Features.parse(frame.value) do
      {:ok, requested} ->
        state = %{
          state
          | features: requested,
            collections?: Features.enabled?(requested, :collections)
        }

        {Response.success(frame, value: Features.granted_wire()), state}

      :error ->
        {error(frame, :einval, "HELLO feature list must be a sequence of 16-bit codes"), state}
    end
  end

  defp bootstrap(:sasl_list_mechs, frame, state) do
    mechanisms = Sasl.mechanisms(tls: state.tls)
    {Response.success(frame, value: Enum.join(mechanisms, " ")), state}
  end

  defp bootstrap(:sasl_auth, frame, state) do
    if state.user do
      {error(frame, :einval, "Already authenticated"), state}
    else
      case Sasl.start(to_string(frame.key), frame.value, sasl_opts(state)) do
        {:continue, sasl, challenge} ->
          {Response.new(frame, status: Status.code(:auth_continue), value: challenge),
           %{state | sasl: sasl, phase: :auth}}

        {:ok, user} ->
          {Response.success(frame), %{state | user: user, sasl: nil, phase: :ready}}

        {:error, error} ->
          {Response.error(frame, error), %{state | sasl: nil}}
      end
    end
  end

  defp bootstrap(:sasl_step, frame, state) do
    case state.sasl do
      nil ->
        {error(frame, :einval, "No authentication exchange in progress"), state}

      sasl ->
        case Sasl.step(sasl, frame.value, sasl_opts(state)) do
          {:ok, user, server_final} ->
            # The server-final message carries the signature the client verifies. Dropping it
            # makes every conforming SCRAM client reject the authentication.
            {Response.success(frame, value: server_final),
             %{state | user: user, sasl: nil, phase: :ready}}

          {:error, error} ->
            {Response.error(frame, error), %{state | sasl: nil}}
        end
    end
  end

  defp bootstrap(:noop, frame, state), do: {Response.success(frame), state}

  defp bootstrap(:version, frame, state) do
    {Response.success(frame, value: @server_version), state}
  end

  defp bootstrap(:get_error_map, frame, state) do
    {Response.success(frame, value: Jason.encode!(error_map()), datatype: 1), state}
  end

  defp sasl_opts(state) do
    [tls: state.tls, remote: state.peer] ++
      Application.get_env(:cc_auth, :sasl_options, [])
  end

  # -- bucket and namespace ---------------------------------------------------

  defp select_bucket(frame, state) do
    bucket = frame.key

    case Catalog.get_bucket(bucket, :kv) do
      {:ok, _} ->
        {Response.success(frame), %{state | bucket: bucket}}

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp get_cluster_config(frame, state) do
    case require_bucket(state) do
      {:ok, bucket} ->
        scheme = if state.tls, do: :tls, else: :plain

        case Topology.bucket_config(bucket, scheme: scheme) do
          {:ok, config} ->
            {Response.success(frame, value: Jason.encode!(config), datatype: 1), state}

          {:error, %Error{} = error} ->
            {Response.error(frame, error), state}
        end

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp require_bucket(%{bucket: nil}),
    do: {:error, Error.new(:no_bucket, message: "No bucket selected")}

  defp require_bucket(%{bucket: bucket}), do: {:ok, bucket}

  defp namespace(state, key) do
    with {:ok, bucket} <- require_bucket(state),
         {:ok, cid, document_key} <- collection_id(state, key),
         {:ok, ns} <- resolve(bucket, cid) do
      {:ok, ns, document_key}
    end
  end

  defp collection_id(%{collections?: false}, key), do: {:ok, 0, key}

  defp collection_id(%{collections?: true}, key) do
    case Collections.split(key) do
      {:ok, cid, document_key} -> {:ok, cid, document_key}
      :error -> {:error, Error.new(:invalid_argument, message: "Malformed collection id in key")}
    end
  end

  defp resolve(bucket, 0) do
    Catalog.resolve(%Namespace{bucket: bucket}, :kv)
  end

  defp resolve(bucket, cid) do
    Catalog.collection_by_uid(bucket, cid, :kv)
  end

  # -- data operations --------------------------------------------------------

  defp data(name, frame, state) do
    with {:ok, ns, key} <- namespace(state, frame.key),
         :ok <- authorise(state.user, name, ns),
         {:ok, opts} <- request_options(frame) do
      execute(name, frame, ns, key, opts, state)
    else
      {:error, %Error{} = error} -> {Response.error(frame, error), state}
    end
  end

  defp authorise(user, name, ns) do
    action =
      if name in @reads or name in @subdoc_lookup or name == :subdoc_multi_lookup,
        do: :kv_read,
        else: :kv_write

    Roles.check(user, action, ns)
  end

  defp request_options(frame) do
    durability_opts(frame)
  end

  defp durability_opts(frame) do
    case CouchCorner.Protocol.FramingExtras.durability_requirement(frame.framing_extras) do
      :none ->
        {:ok, []}

      {:ok, name, timeout_ms} ->
        {:ok, [durability: durability_code(name), durability_timeout_ms: timeout_ms]}

      {:error, :invalid_durability_level} ->
        {:error, Error.new(:durability_invalid_level, message: "Invalid durability level")}
    end
  end

  defp durability_code(:majority), do: 1
  defp durability_code(:majority_and_persist_active), do: 2
  defp durability_code(:persist_to_majority), do: 3

  defp execute(name, frame, ns, key, opts, state) when name in @subdoc do
    execute_subdoc(name, frame, ns, key, opts, state)
  end

  defp execute(name, frame, ns, key, opts, state) when name in @reads do
    case KV.get(ns, key, opts) do
      {:ok, doc} ->
        response_opts = [
          extras: <<doc.flags::unsigned-big-32>>,
          value: doc.value,
          cas: doc.cas,
          datatype: doc.datatype
        ]

        response_opts =
          if name in [:getk, :getkq], do: Keyword.put(response_opts, :key, key), else: response_opts

        {quiet_or(frame, Response.success(frame, response_opts)), state}

      {:error, error} ->
        {quiet_or(frame, Response.error(frame, error)), state}
    end
  end

  defp execute(name, frame, ns, key, opts, state)
       when name in [:set, :setq, :add, :addq, :replace, :replaceq] do
    with {:ok, flags, expiry} <- write_extras(frame.extras) do
      opts = Keyword.merge(opts, flags: flags, expiry: expiry, datatype: frame.datatype)

      result =
        case name do
          n when n in [:set, :setq] and frame.cas == 0 ->
            KV.upsert(ns, key, frame.value, opts)

          n when n in [:set, :setq] ->
            KV.replace(ns, key, frame.value, [cas: frame.cas] ++ opts)

          n when n in [:add, :addq] ->
            KV.insert(ns, key, frame.value, opts)

          n when n in [:replace, :replaceq] ->
            KV.replace(ns, key, frame.value, [cas: frame.cas] ++ opts)
        end

      {quiet_or(frame, mutation_response(frame, result)), state}
    else
      {:error, error} -> {Response.error(frame, error), state}
    end
  end

  defp execute(name, frame, ns, key, opts, state) when name in [:delete, :deleteq] do
    result = KV.remove(ns, key, [cas: frame.cas] ++ opts)
    {quiet_or(frame, mutation_response(frame, result)), state}
  end

  defp execute(name, frame, ns, key, opts, state) when name in [:touch] do
    with {:ok, expiry} <- expiry_extras(frame.extras) do
      result = KV.touch(ns, key, expiry, opts)
      {quiet_or(frame, mutation_response(frame, result)), state}
    else
      {:error, error} -> {Response.error(frame, error), state}
    end
  end

  defp execute(name, frame, ns, key, opts, state) when name in [:gat, :gatq] do
    with {:ok, expiry} <- expiry_extras(frame.extras) do
      case KV.get_and_touch(ns, key, expiry, opts) do
        {:ok, doc, mutation} ->
          response =
            Response.success(frame,
              extras: <<doc.flags::unsigned-big-32>>,
              value: doc.value,
              cas: mutation.cas,
              datatype: doc.datatype
            )

          {quiet_or(frame, response), state}

        {:error, error} ->
          {Response.error(frame, error), state}
      end
    else
      {:error, error} -> {Response.error(frame, error), state}
    end
  end

  defp execute(name, frame, ns, key, opts, state) when name in @counters do
    with {:ok, delta, initial, expiry} <- counter_extras(frame.extras) do
      result =
        if name in [:increment, :incrementq] do
          KV.increment(ns, key, delta, initial, expiry, opts)
        else
          KV.decrement(ns, key, delta, initial, expiry, opts)
        end

      case result do
        {:ok, %{value: value, mutation: mutation}} ->
          response =
            Response.success(frame, value: Counter.encode(value), cas: mutation.cas)

          {quiet_or(frame, response), state}

        {:error, error} ->
          {Response.error(frame, error), state}
      end
    else
      {:error, error} -> {Response.error(frame, error), state}
    end
  end

  defp execute(name, frame, ns, key, opts, state)
       when name in [:append, :appendq, :prepend, :prependq] do
    # APPEND/PREPEND carry a CAS on the wire like SET and DELETE; ignoring it silently turns a
    # compare-and-swap into an unconditional write.
    opts = Keyword.put(opts, :cas, frame.cas)

    result =
      if name in [:append, :appendq] do
        KV.append(ns, key, frame.value, opts)
      else
        KV.prepend(ns, key, frame.value, opts)
      end

    {quiet_or(frame, mutation_response(frame, result)), state}
  end

  # -- subdocument ------------------------------------------------------------

  defp execute_subdoc(name, frame, ns, key, opts, state) do
    case parse_subdoc(name, frame) do
      {:ok, request} ->
        opts = if request.expiry > 0, do: Keyword.put(opts, :expiry, request.expiry), else: opts
        run_subdoc(request, frame, ns, key, opts, state)

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp parse_subdoc(name, frame) when name in @subdoc_lookup or name in @subdoc_mutation do
    with {:ok, path_len, flags, expiry} <- subdoc_extras(frame.extras),
         {:ok, path, payload} <- split_path(frame.value, path_len),
         :ok <- reject_xattrs(flags),
         {:ok, operation} <- single_operation(name, path, flags, payload) do
      {:ok, %{kind: :single, operation: operation, expiry: expiry}}
    end
  end

  defp parse_subdoc(:subdoc_multi_lookup, frame) do
    with {:ok, expiry} <- multi_extras(frame.extras),
         {:ok, operations} <- parse_opspecs(frame.value, :multi_lookup) do
      {:ok, %{kind: :multi_lookup, operations: operations, expiry: expiry}}
    end
  end

  defp parse_subdoc(:subdoc_multi_mutation, frame) do
    with {:ok, expiry} <- multi_extras(frame.extras),
         {:ok, operations} <- parse_opspecs(frame.value, :multi_mutation) do
      {:ok, %{kind: :multi_mutation, operations: operations, expiry: expiry}}
    end
  end

  defp single_operation(name, path, flags, payload) do
    case operation_atom(name) do
      {:ok, op} ->
        with {:ok, value} <- decode_subdoc_value(op, payload) do
          {:ok, %{op: op, path: path, flags: flags, value: value}}
        end

      :error ->
        {:error, Error.new(:invalid_argument, message: "Unknown subdocument operation")}
    end
  end

  defp operation_atom(:subdoc_get), do: {:ok, :get}
  defp operation_atom(:subdoc_exists), do: {:ok, :exists}
  defp operation_atom(:subdoc_get_count), do: {:ok, :get_count}
  defp operation_atom(:subdoc_dict_add), do: {:ok, :dict_add}
  defp operation_atom(:subdoc_dict_upsert), do: {:ok, :dict_upsert}
  defp operation_atom(:subdoc_delete), do: {:ok, :delete}
  defp operation_atom(:subdoc_replace), do: {:ok, :replace}
  defp operation_atom(:subdoc_array_push_last), do: {:ok, :array_push_last}
  defp operation_atom(:subdoc_array_push_first), do: {:ok, :array_push_first}
  defp operation_atom(:subdoc_array_insert), do: {:ok, :array_insert}
  defp operation_atom(:subdoc_array_add_unique), do: {:ok, :array_add_unique}
  defp operation_atom(:subdoc_counter), do: {:ok, :counter}
  defp operation_atom(_name), do: :error

  defp decode_subdoc_value(:delete, payload) when payload in ["", nil], do: {:ok, nil}

  defp decode_subdoc_value(op, payload) do
    cond do
      op in [:get, :exists, :get_count] and payload != "" ->
        {:error, Error.new(:invalid_argument, message: "Lookup must not carry a value")}

      op in [:get, :exists, :get_count] ->
        {:ok, nil}

      true ->
        case Jason.decode(payload) do
          {:ok, value} ->
            {:ok, value}

          {:error, _} ->
            {:error, Error.new(:subdoc_invalid_combo, message: "Value is not valid JSON")}
        end
    end
  end

  defp subdoc_extras(<<path_len::unsigned-big-16, flags::unsigned-8, rest::binary>>) do
    case rest do
      <<>> -> {:ok, path_len, flags, 0}
      <<expiry::unsigned-big-32>> -> {:ok, path_len, flags, expiry}
      <<_doc_flags::unsigned-8>> -> {:ok, path_len, flags, 0}
      <<expiry::unsigned-big-32, _doc_flags::unsigned-8>> -> {:ok, path_len, flags, expiry}
      _ -> {:error, Error.new(:invalid_argument, message: "Malformed subdocument extras")}
    end
  end

  defp subdoc_extras(_extras),
    do: {:error, Error.new(:invalid_argument, message: "Malformed subdocument extras")}

  defp multi_extras(<<>>), do: {:ok, 0}
  defp multi_extras(<<expiry::unsigned-big-32>>), do: {:ok, expiry}
  defp multi_extras(<<_doc_flags::unsigned-8>>), do: {:ok, 0}
  defp multi_extras(<<expiry::unsigned-big-32, _doc_flags::unsigned-8>>), do: {:ok, expiry}

  defp multi_extras(_extras),
    do: {:error, Error.new(:invalid_argument, message: "Malformed subdocument extras")}

  defp split_path(value, path_len) do
    if byte_size(value) >= path_len do
      <<path::binary-size(path_len), payload::binary>> = value
      {:ok, path, payload}
    else
      {:error, Error.new(:invalid_argument, message: "Subdocument path length exceeds body")}
    end
  end

  defp reject_xattrs(flags) do
    if Bitwise.band(flags, 0x04) != 0 do
      {:error, Error.new(:not_supported, message: "Extended attributes are not implemented")}
    else
      :ok
    end
  end

  defp parse_opspecs(binary, kind), do: parse_opspecs(binary, kind, [])

  defp parse_opspecs(<<>>, _kind, acc), do: {:ok, Enum.reverse(acc)}

  defp parse_opspecs(
         <<opcode::unsigned-8, flags::unsigned-8, path_len::unsigned-big-16, rest::binary>>,
         :multi_lookup,
         acc
       ) do
    with {:ok, path, tail} <- split_path(rest, path_len),
         {:ok, op} <- opspec_op(opcode, :multi_lookup),
         :ok <- reject_xattrs(flags) do
      parse_opspecs(tail, :multi_lookup, [%{op: op, path: path, flags: flags, value: nil} | acc])
    end
  end

  defp parse_opspecs(
         <<opcode::unsigned-8, flags::unsigned-8, path_len::unsigned-big-16,
           value_len::unsigned-big-32, rest::binary>>,
         :multi_mutation,
         acc
       ) do
    with {:ok, op} <- opspec_op(opcode, :multi_mutation),
         :ok <- reject_xattrs(flags),
         {:ok, path, payload_and_tail} <- split_path(rest, path_len),
         true <- byte_size(payload_and_tail) >= value_len,
         <<payload::binary-size(value_len), tail::binary>> <- payload_and_tail,
         {:ok, value} <- decode_subdoc_value(op, payload) do
      parse_opspecs(tail, :multi_mutation, [
        %{op: op, path: path, flags: flags, value: value} | acc
      ])
    else
      {:error, %Error{} = error} -> {:error, error}
      _ -> {:error, Error.new(:invalid_argument, message: "Malformed subdocument operation")}
    end
  end

  defp parse_opspecs(_binary, _kind, _acc) do
    {:error, Error.new(:invalid_argument, message: "Malformed subdocument operation list")}
  end

  defp opspec_op(opcode, kind) do
    invalid = Error.new(:subdoc_invalid_combo, message: "Invalid operation for this command")

    case Opcode.name(opcode) do
      :unknown_command ->
        {:error, invalid}

      name ->
        case operation_atom(name) do
          {:ok, op} when kind == :multi_lookup ->
            if op in @multilookup_ops, do: {:ok, op}, else: {:error, invalid}

          {:ok, op} ->
            {:ok, op}

          :error ->
            {:error, invalid}
        end
    end
  end

  defp run_subdoc(%{kind: :single, operation: operation}, frame, ns, key, opts, state) do
    if operation.op in @multilookup_ops do
      single_lookup(operation, frame, ns, key, opts, state)
    else
      single_mutation(operation, frame, ns, key, opts, state)
    end
  end

  defp run_subdoc(%{kind: :multi_lookup, operations: operations}, frame, ns, key, opts, state) do
    case KV.subdoc_lookup(ns, key, operations, opts) do
      {:ok, results, flags, cas} ->
        body =
          operations
          |> Enum.zip(results)
          |> Enum.map(fn {operation, result} -> lookup_result(operation.op, result) end)
          |> IO.iodata_to_binary()

        {Response.new(frame,
           status: Status.code(:success),
           value: body,
           datatype: 0,
           cas: cas,
           extras: <<flags::unsigned-big-32>>
         ), state}

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp run_subdoc(%{kind: :multi_mutation, operations: operations}, frame, ns, key, opts, state) do
    case KV.subdoc_mutate(ns, key, operations, opts) do
      {:ok, results, mutation} ->
        body =
          results
          |> Enum.with_index()
          |> Enum.map(fn {result, index} ->
            value = mutation_value(result)

            <<index::unsigned-8, 0::unsigned-big-16, byte_size(value)::unsigned-big-32,
              value::binary>>
          end)
          |> IO.iodata_to_binary()

        {Response.new(frame, status: Status.code(:success), value: body, cas: mutation.cas), state}

      {:error, %Error{} = error} ->
        index = Map.get(error.details, :index, 0)
        status = Status.code(error.status)
        body = <<index::unsigned-8, status::unsigned-big-16>>

        {Response.new(frame, status: status, value: body), state}
    end
  end

  defp single_lookup(operation, frame, ns, key, opts, state) do
    case KV.subdoc_lookup(ns, key, [operation], opts) do
      {:ok, [{:ok, value}], flags, cas} ->
        {Response.new(frame,
           status: Status.code(:success),
           value: lookup_value(operation.op, value),
           datatype: if(operation.op == :get, do: 1, else: 0),
           cas: cas,
           extras: <<flags::unsigned-big-32>>
         ), state}

      {:ok, [{:error, status}], _flags, _cas} ->
        {Response.new(frame, status: Status.code(status)), state}

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp single_mutation(operation, frame, ns, key, opts, state) do
    case KV.subdoc_mutate(ns, key, [operation], opts) do
      {:ok, [result], mutation} ->
        {Response.new(frame,
           status: Status.code(:success),
           value: mutation_value(result),
           cas: mutation.cas
         ), state}

      {:error, %Error{} = error} ->
        {Response.error(frame, error), state}
    end
  end

  defp lookup_value(:get, value), do: Jason.encode!(value)
  defp lookup_value(:exists, _value), do: ""
  defp lookup_value(:get_count, value) when is_integer(value), do: Integer.to_string(value)

  defp mutation_value(value) when is_binary(value), do: value
  defp mutation_value(_value), do: ""

  defp lookup_result(_op, {:error, status}) do
    <<Status.code(status)::unsigned-big-16, 0::unsigned-big-32>>
  end

  defp lookup_result(:exists, {:ok, _value}), do: <<0::unsigned-big-16, 0::unsigned-big-32>>

  defp lookup_result(op, {:ok, value}) do
    payload =
      case op do
        :get -> Jason.encode!(value)
        :get_count -> Integer.to_string(value)
      end

    <<0::unsigned-big-16, byte_size(payload)::unsigned-big-32, payload::binary>>
  end

  defp get_random_key(frame, state) do
    with {:ok, bucket} <- require_bucket(state),
         {:ok, cid} <- random_key_cid(state, frame.extras),
         {:ok, ns} <- resolve(bucket, cid),
         :ok <- Roles.check(state.user, :kv_read, ns) do
      case KV.random_key(ns) do
        {:ok, key} -> {Response.success(frame, key: key, value: ""), state}
        {:error, error} -> {Response.error(frame, error), state}
      end
    else
      {:error, %Error{} = error} -> {Response.error(frame, error), state}
      {frame, state} -> {frame, state}
    end
  end

  defp random_key_cid(%{collections?: false}, _extras), do: {:ok, 0}

  defp random_key_cid(%{collections?: true}, <<cid::unsigned-big-32>>), do: {:ok, cid}

  defp random_key_cid(%{collections?: true}, _extras),
    do:
      {:error,
       Error.new(:invalid_argument, message: "GET_RANDOM_KEY requires a 4-byte collection id")}

  # -- small helpers ----------------------------------------------------------

  # Couchbase accepts an empty extras block on SET/ADD/REPLACE and treats it as flags 0,
  # expiry 0. SDKs send the eight bytes, but an empty block is legal on the wire and rejecting
  # it produces a confusing EINVAL for a request a reference server accepts.
  defp write_extras(<<>>), do: {:ok, 0, 0}

  defp write_extras(<<flags::unsigned-big-32, expiry::unsigned-big-32>>), do: {:ok, flags, expiry}

  defp write_extras(_extras),
    do: {:error, Error.new(:invalid_argument, message: "Expected 8-byte extras")}

  defp expiry_extras(<<expiry::unsigned-big-32>>), do: {:ok, expiry}

  defp expiry_extras(_extras),
    do: {:error, Error.new(:invalid_argument, message: "Expected 4-byte extras")}

  defp counter_extras(
         <<delta::unsigned-big-64, initial::unsigned-big-64, expiry::unsigned-big-32>>
       ),
       do: {:ok, delta, initial, expiry}

  defp counter_extras(_extras),
    do: {:error, Error.new(:invalid_argument, message: "Expected 20-byte counter extras")}

  defp mutation_response(frame, {:ok, %{cas: cas}}), do: Response.success(frame, cas: cas)
  defp mutation_response(frame, {:error, %Error{} = error}), do: Response.error(frame, error)

  defp error(frame, status, message), do: Response.error(frame, status, message)

  defp quiet_or(frame, response) do
    if Opcode.quiet?(frame.opcode) and response.status == Status.code(:success),
      do: nil,
      else: response
  end

  defp error_map do
    Status.all()
    |> Map.new(fn name ->
      code = Status.code(name)

      {"0x" <> String.pad_leading(Integer.to_string(code, 16) |> String.upcase(), 4, "0"),
       %{
         "name" => name |> Atom.to_string() |> String.upcase(),
         "desc" => "",
         "retriable" => Status.retryable?(code)
       }}
    end)
  end
end
