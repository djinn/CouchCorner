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

  @collection_encoded @reads ++ @writes ++ @counters ++ @expiry_ops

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
    action = if name in @reads, do: :kv_read, else: :kv_write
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
