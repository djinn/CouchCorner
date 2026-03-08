# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.KV.Subdoc do
  @moduledoc """
  The subdocument engine: path operations over a decoded JSON document.

  Everything here is a pure function of the document value. The caller (cc_kv / cc_storage)
  owns the read-modify-write transaction, the CAS and the expiry, which is what makes a
  multi-path mutation atomic: the whole sequence is applied in memory and only a fully
  successful result is written back.

  Error mapping is deliberately categorical rather than byte-for-byte exhaustive. The wire
  statuses the corpus and the SDKs distinguish - path missing, path exists, path mismatch,
  document not JSON, invalid path, delta invalid, number too big - are exact. Rarer codes are
  mapped onto the nearest category and recorded here rather than invented.
  """

  alias CouchCorner.KV.Subdoc.Path

  @lookup_ops [:get, :exists, :get_count]
  @mutation_ops [
    :dict_add,
    :dict_upsert,
    :delete,
    :replace,
    :array_push_last,
    :array_push_first,
    :array_insert,
    :array_add_unique,
    :counter
  ]

  @doc "True when the op is a read-only lookup."
  def lookup_op?(op), do: op in @lookup_ops

  @doc "True when the op mutates the document."
  def mutation_op?(op), do: op in @mutation_ops

  # flags
  @flag_mkdir_p 0x01

  @doc """
  Run lookup operations. Each result is `{:ok, value}` or `{:error, status}`; the top-level
  document status (missing key, not JSON) is the caller's concern.
  """
  @spec lookup(term(), [map()]) :: [{:ok, term()} | {:error, atom()}]
  def lookup(doc, operations) when is_list(operations) do
    Enum.map(operations, fn operation ->
      with {:ok, op} <- fetch_op(operation),
           :ok <- ensure_op(op, @lookup_ops),
           {:ok, parsed} <- Path.parse(Map.get(operation, :path, "")),
           {:ok, value} <- lookup_one(doc, op, parsed, operation) do
        {:ok, value}
      else
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Run mutation operations against a document. Returns the updated document and one result per
  operation, or the index and status of the first failure. Nothing is applied on failure.
  """
  @spec mutate(term(), [map()]) ::
          {:ok, term(), [term()]} | {:error, non_neg_integer(), atom()}
  def mutate(doc, operations) when is_list(operations) do
    operations
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, doc, []}, fn {operation, index}, {:ok, current, results} ->
      case mutate_one(current, operation) do
        {:ok, updated, result} -> {:cont, {:ok, updated, [result | results]}}
        {:error, status} -> {:halt, {:error, index, status}}
      end
    end)
    |> case do
      {:ok, doc, results} -> {:ok, doc, Enum.reverse(results)}
      error -> error
    end
  end

  @doc "Apply one mutation to a decoded document."
  @spec mutate_one(term(), map()) :: {:ok, term(), term()} | {:error, atom()}
  def mutate_one(doc, operation) do
    with {:ok, op} <- fetch_op(operation),
         :ok <- ensure_op(op, @mutation_ops),
         {:ok, parsed} <- Path.parse(Map.get(operation, :path, "")),
         flags <- Map.get(operation, :flags, 0) do
      case op do
        :dict_add -> put(doc, parsed, operation_value!(operation), :add, flags)
        :dict_upsert -> put(doc, parsed, operation_value!(operation), :upsert, flags)
        :replace -> replace_at(doc, parsed, operation_value!(operation))
        :delete -> delete_at(doc, parsed)
        :array_push_last -> array_push(doc, parsed, operation_value!(operation), :last)
        :array_push_first -> array_push(doc, parsed, operation_value!(operation), :first)
        :array_insert -> array_insert(doc, parsed, operation_value!(operation), operation)
        :array_add_unique -> array_add_unique(doc, parsed, operation_value!(operation))
        :counter -> counter(doc, parsed, operation, flags)
      end
    end
  end

  defp fetch_op(operation) do
    case Map.fetch(operation, :op) do
      {:ok, op} when is_atom(op) -> {:ok, op}
      _ -> {:error, :subdoc_invalid_combo}
    end
  end

  defp ensure_op(op, allowed) do
    if op in allowed, do: :ok, else: {:error, :subdoc_invalid_combo}
  end

  defp operation_value!(operation) do
    case Map.fetch(operation, :value) do
      {:ok, value} -> value
      :error -> nil
    end
  end

  # -- lookups ---------------------------------------------------------------

  defp lookup_one(doc, :get, path, _operation) do
    case fetch(doc, path) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp lookup_one(doc, :exists, path, _operation) do
    case fetch(doc, path) do
      {:ok, _value} -> {:ok, nil}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp lookup_one(doc, :get_count, path, _operation) do
    case fetch(doc, path) do
      {:ok, value} when is_map(value) -> {:ok, map_size(value)}
      {:ok, value} when is_list(value) -> {:ok, length(value)}
      {:ok, _other} -> {:error, :subdoc_path_mismatch}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  # -- dictionary insertion --------------------------------------------------

  defp put(_doc, [], _value, _mode, _flags), do: {:error, :subdoc_path_invalid}

  defp put(doc, [{:field, name}], value, mode, _flags) when is_map(doc) do
    if mode == :add and Map.has_key?(doc, name) do
      {:error, :subdoc_path_exists}
    else
      {:ok, Map.put(doc, name, value), nil}
    end
  end

  defp put(doc, [{:index, _index} | _rest], _value, _mode, _flags) when is_map(doc),
    do: {:error, :subdoc_path_mismatch}

  defp put(doc, [{:field, name} | rest], value, mode, flags) when is_map(doc) do
    case Map.fetch(doc, name) do
      {:ok, child} ->
        with {:ok, updated, result} <- put(child, rest, value, mode, flags) do
          {:ok, Map.put(doc, name, updated), result}
        end

      :error ->
        if mkdir?(flags) and match?([{:field, _} | _], rest) do
          with {:ok, child, result} <- put(%{}, rest, value, mode, flags) do
            {:ok, Map.put(doc, name, child), result}
          end
        else
          {:error, :subdoc_path_not_found}
        end
    end
  end

  defp put(doc, [{:index, index} | rest], value, mode, flags) when is_list(doc) do
    case Enum.fetch(doc, index) do
      {:ok, child} ->
        with {:ok, updated, result} <- put(child, rest, value, mode, flags) do
          {:ok, List.replace_at(doc, index, updated), result}
        end

      :error ->
        {:error, :subdoc_path_not_found}
    end
  end

  defp put(_doc, _path, _value, _mode, _flags), do: {:error, :subdoc_path_mismatch}

  # -- replace and delete ----------------------------------------------------

  defp replace_at(_doc, [], value), do: {:ok, value, nil}

  defp replace_at(doc, path, value) do
    case fetch(doc, path) do
      {:ok, _existing} ->
        with {:ok, updated} <- update_existing(doc, path, fn _ -> value end) do
          {:ok, updated, nil}
        end

      :error ->
        {:error, :subdoc_path_not_found}
    end
  end

  defp delete_at(_doc, []), do: {:error, :subdoc_path_invalid}

  defp delete_at(doc, path) do
    with {:ok, updated} <- update_existing(doc, path, :delete) do
      {:ok, updated, nil}
    else
      {:error, :subdoc_path_not_found} -> {:error, :subdoc_path_not_found}
      {:error, _} -> {:error, :subdoc_path_mismatch}
    end
  end

  defp update_existing(doc, [{:field, name}], :delete) when is_map(doc) do
    if Map.has_key?(doc, name),
      do: {:ok, Map.delete(doc, name)},
      else: {:error, :subdoc_path_not_found}
  end

  defp update_existing(doc, [{:index, index}], :delete) when is_list(doc) do
    case Enum.fetch(doc, index) do
      {:ok, _value} -> {:ok, List.delete_at(doc, index)}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp update_existing(doc, [{:field, name}], fun) when is_map(doc) do
    case Map.fetch(doc, name) do
      {:ok, value} -> {:ok, Map.put(doc, name, fun.(value))}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp update_existing(doc, [{:index, index}], fun) when is_list(doc) do
    case Enum.fetch(doc, index) do
      {:ok, value} -> {:ok, List.replace_at(doc, index, fun.(value))}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp update_existing(doc, [{:field, name} | rest], fun) when is_map(doc) do
    case Map.fetch(doc, name) do
      {:ok, child} ->
        with {:ok, updated} <- update_existing(child, rest, fun) do
          {:ok, Map.put(doc, name, updated)}
        end

      :error ->
        {:error, :subdoc_path_not_found}
    end
  end

  defp update_existing(doc, [{:index, index} | rest], fun) when is_list(doc) do
    case Enum.fetch(doc, index) do
      {:ok, child} ->
        with {:ok, updated} <- update_existing(child, rest, fun) do
          {:ok, List.replace_at(doc, index, updated)}
        end

      :error ->
        {:error, :subdoc_path_not_found}
    end
  end

  defp update_existing(_doc, _path, _fun), do: {:error, :subdoc_path_mismatch}

  # -- arrays ----------------------------------------------------------------

  defp array_push(doc, path, value, side) do
    with {:ok, array} <- array_at(doc, path) do
      updated = if side == :last, do: array ++ [value], else: [value | array]

      with {:ok, doc} <- put_in_path(doc, path, updated) do
        {:ok, doc, nil}
      end
    end
  end

  # ARRAY_INSERT carries the position in the path itself (`items[2]`), not in a separate field.
  defp array_insert(doc, path, value, _operation) do
    with {array_path, [{:index, index}]} <- Enum.split(path, -1),
         {:ok, array} <- array_at(doc, array_path),
         true <- index <= length(array),
         {:ok, doc} <- put_in_path(doc, array_path, List.insert_at(array, index, value)) do
      {:ok, doc, nil}
    else
      {:error, status} -> {:error, status}
      _ -> {:error, :subdoc_invalid_path}
    end
  end

  defp array_add_unique(doc, path, value) do
    with true <- primitive?(value),
         {:ok, array} <- array_at(doc, path),
         true <- Enum.all?(array, &primitive?/1) do
      if Enum.any?(array, &(&1 === value)) do
        {:error, :subdoc_path_exists}
      else
        with {:ok, doc} <- put_in_path(doc, path, array ++ [value]) do
          {:ok, doc, nil}
        end
      end
    else
      false -> {:error, :subdoc_path_mismatch}
      {:error, status} -> {:error, status}
    end
  end

  defp primitive?(value),
    do: is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value)

  defp array_at(doc, []) when is_list(doc), do: {:ok, doc}
  defp array_at(_doc, []), do: {:error, :subdoc_path_mismatch}

  defp array_at(doc, path) do
    case fetch(doc, path) do
      {:ok, list} when is_list(list) -> {:ok, list}
      {:ok, _other} -> {:error, :subdoc_path_mismatch}
      :error -> {:error, :subdoc_path_not_found}
    end
  end

  defp put_in_path(_doc, [], value), do: {:ok, value}

  defp put_in_path(doc, path, value) do
    if fetch(doc, path) == :error do
      {:error, :subdoc_path_not_found}
    else
      update_existing(doc, path, fn _ -> value end)
    end
  end

  # -- counter ---------------------------------------------------------------

  defp counter(_doc, [], _operation, _flags), do: {:error, :subdoc_path_invalid}

  defp counter(doc, path, operation, flags) do
    with {:ok, delta} <- parse_delta(Map.get(operation, :value)) do
      case fetch(doc, path) do
        {:ok, current} when is_integer(current) ->
          add_number(doc, path, current, delta, flags)

        {:ok, _other} ->
          {:error, :subdoc_path_mismatch}

        :error ->
          # A missing final path is created with the delta as its value, provided the parent
          # exists (or MKDIR_P was given). Couchbase treats the missing value as 0.
          if mkdir?(flags) or parent_exists?(doc, path) do
            count_create(doc, path, delta, flags)
          else
            {:error, :subdoc_path_not_found}
          end
      end
    end
  end

  defp add_number(doc, path, current, delta, _flags) do
    result = current + delta

    if result > 9_223_372_036_854_775_807 or result < -9_223_372_036_854_775_808 do
      {:error, :subdoc_number_too_big}
    else
      with {:ok, updated} <- update_existing(doc, path, fn _ -> result end) do
        {:ok, updated, Integer.to_string(result)}
      end
    end
  end

  defp count_create(doc, [{:field, name}], delta, _flags) when is_map(doc) do
    {:ok, Map.put(doc, name, delta), Integer.to_string(delta)}
  end

  defp count_create(doc, path, delta, flags) do
    with {:ok, updated, _result} <-
           put(doc, path, delta, :upsert, flags) do
      {:ok, updated, Integer.to_string(delta)}
    end
  end

  defp parent_exists?(doc, path) do
    {parent, _last} = Enum.split(path, -1)
    fetch(doc, parent) != :error
  end

  defp parse_delta(value) when is_integer(value), do: delta_range(value)
  defp parse_delta(value) when is_float(value), do: {:error, :subdoc_delta_invalid}

  defp parse_delta(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> delta_range(integer)
      _ -> {:error, :subdoc_delta_invalid}
    end
  end

  defp parse_delta(_value), do: {:error, :subdoc_delta_invalid}

  defp delta_range(value) when is_integer(value) and value != 0 do
    if value > 9_223_372_036_854_775_807 or value < -9_223_372_036_854_775_808 do
      {:error, :subdoc_delta_invalid}
    else
      {:ok, value}
    end
  end

  defp delta_range(_value), do: {:error, :subdoc_delta_invalid}

  # -- traversal -------------------------------------------------------------

  @doc "Fetch a value at a parsed path. `:error` means missing or the wrong container type."
  @spec fetch(term(), Path.t()) :: {:ok, term()} | :error
  def fetch(value, []), do: {:ok, value}

  def fetch(map, [{:field, name} | rest]) when is_map(map) do
    case Map.fetch(map, name) do
      {:ok, value} -> fetch(value, rest)
      :error -> :error
    end
  end

  def fetch(list, [{:index, index} | rest]) when is_list(list) do
    case Enum.fetch(list, index) do
      {:ok, value} -> fetch(value, rest)
      :error -> :error
    end
  end

  def fetch(_value, _path), do: :error

  defp mkdir?(flags), do: Bitwise.band(flags, @flag_mkdir_p) != 0
end
