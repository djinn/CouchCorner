# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.Executor do
  @moduledoc """
  Statement execution.

  The executor owns the order of operations, and the order is the point:

    1. parse (or take the stored AST of a prepared statement);
    2. compile, resolving every keyspace through the catalog;
    3. authorise every referenced keyspace for the action the statement requires;
    4. bind parameters and run the statement on the *query* pool;
    5. shape rows into response objects, or apply writes through `cc_kv`.

  Authorisation after compilation and before execution means a prepared statement cannot cache a
  privilege. Binding parameters in step 4 means nothing the caller sends is ever interpolated
  into SQL.

  Mutations are not translated into `INSERT`/`UPDATE` statements against the document table.
  They are compiled into a `SELECT` that returns the affected keys (and the new body for
  `UPDATE`), and the writes then go through the KV path, so CAS allocation, the mutation journal,
  vBucket sequencing and expiry rules have exactly one implementation.
  """

  alias CouchCorner.Core.Error
  alias CouchCorner.KV
  alias CouchCorner.SQLPP.{Compiler, Parser, Prepared}
  alias CouchCorner.SQLPP.Semantic.Resolver
  alias CouchCorner.Storage.{Numeric, Pools}

  @default_timeout_ms 30_000

  @doc """
  Execute a statement.

  Options:

    * `:args` - named parameters as a map, positional parameters as a list, or both
      (`%{positional: [...], named: %{...}}`);
    * `:user` - the authenticated user; when absent authorisation is skipped, which is only
      appropriate for tests and for `mix` tasks;
    * `:query_context` - `%{bucket:, scope:, collection:}`;
    * `:timeout_ms` - statement deadline, default 30s;
    * `:readonly` - refuse mutations when true.
  """
  @spec execute(String.t() | term(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def execute(statement, opts \\ []) do
    started = System.monotonic_time(:microsecond)

    with {:ok, ast} <- parse(statement),
         {:ok, result} <- dispatch(ast, opts) do
      elapsed = System.monotonic_time(:microsecond) - started
      {:ok, measure(result, elapsed)}
    end
  end

  defp parse(statement) when is_binary(statement), do: Parser.parse(statement)
  defp parse(ast), do: {:ok, ast}

  # Index statements are executed by the index layer, which depends on this compiler for
  # expression generation. The dependency is resolved at runtime (`:cc_sqlpp, :index_manager`)
  # so it stays one-directional.
  defp dispatch({:create_index, _} = ast, opts), do: index_statement(ast, opts)
  defp dispatch({:drop_index, _} = ast, opts), do: index_statement(ast, opts)
  defp dispatch({:prepare, prepare}, opts), do: prepare(prepare, opts)
  defp dispatch({:execute, execute}, opts), do: execute_prepared(execute, opts)
  defp dispatch({:explain, explain}, opts), do: explain(explain, opts)
  defp dispatch(ast, opts), do: run(ast, opts)

  defp index_statement(ast, opts) do
    case Application.get_env(:cc_sqlpp, :index_manager) do
      nil ->
        {:error,
         Error.new(:unsupported_feature, message: "Index statements require the index manager")}

      manager ->
        manager.execute(ast, opts)
    end
  end

  # -- PREPARE / EXECUTE / EXPLAIN --------------------------------------------------------

  defp prepare(%{name: name, statement: ast}, opts) do
    context = context(opts)

    with {:ok, compiled} <- compile(ast, context, opts),
         :ok <- authorise(compiled, opts) do
      name = name || "stmt_" <> String.slice(Compiler.format_ast(ast) |> fingerprint(), 0, 16)

      :ok =
        Prepared.put(name, %{
          ast: ast,
          text: Compiler.format_ast(ast),
          keyspaces: compiled.keyspaces
        })

      {:ok,
       %{
         results: [%{"name" => name, "statement" => Compiler.format_ast(ast)}],
         status: "success",
         warnings: []
       }}
    end
  end

  defp execute_prepared(%{name: name, args: argument_expressions}, opts) do
    with {:ok, prepared} <- Prepared.fetch(name),
         {:ok, args} <- literal_arguments(argument_expressions, opts) do
      opts = Keyword.put(opts, :args, args)
      run(prepared.ast, opts)
    end
  end

  defp explain(%{statement: ast}, opts) do
    context = context(opts)
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    with {:ok, compiled} <- compile(ast, context, opts),
         :ok <- authorise(compiled, opts),
         {:ok, arguments} <- bind(compiled.params, opts) do
      sql = "EXPLAIN (FORMAT JSON) " <> compiled.sql

      case Pools.query(:query, sql, arguments, timeout: timeout) do
        {:ok, %Postgrex.Result{rows: rows}} ->
          {:ok, %{results: Enum.map(rows, fn [plan] -> plan end), status: "success", warnings: []}}

        {:error, error} ->
          {:error, map_database_error(error)}
      end
    end
  end

  # -- SELECT and mutations ---------------------------------------------------------------

  defp run(ast, opts) do
    context = context(opts)

    with {:ok, compiled} <- compile(ast, context, opts),
         :ok <- refuse_mutation_when_readonly(compiled, opts),
         :ok <- authorise(compiled, opts),
         {:ok, arguments} <- bind(compiled.params, opts) do
      case compiled.kind do
        kind when kind in [:select, :select_raw] -> select(compiled, arguments, opts)
        :mutation -> mutate(compiled, arguments, opts)
      end
    end
  end

  defp select(compiled, arguments, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    case Pools.query(:query, compiled.sql, arguments, timeout: timeout) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        {:ok, %{results: Enum.map(rows, fn [value] -> value end), status: "success", warnings: []}}

      {:error, error} ->
        {:error, map_database_error(error)}
    end
  end

  defp mutate(compiled, arguments, opts) do
    timeout = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    namespace = hd(compiled.keyspaces)

    case Pools.query(:query, compiled.sql, arguments, timeout: timeout) do
      {:ok, %Postgrex.Result{rows: rows}} ->
        case apply_mutation(compiled.action, namespace, rows, opts) do
          {:ok, count} ->
            {:ok, %{results: [], status: "success", warnings: [], mutation_count: count}}

          {:error, error} ->
            {:error, error}
        end

      {:error, error} ->
        {:error, map_database_error(error)}
    end
  end

  defp apply_mutation(:insert, namespace, rows, _opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [key, value], {:ok, count} ->
      case KV.insert(namespace, key, encode(value), datatype: 1) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp apply_mutation(:upsert, namespace, rows, _opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [key, value], {:ok, count} ->
      case KV.upsert(namespace, key, encode(value), datatype: 1) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp apply_mutation(:update, namespace, rows, _opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [key, value, cas, flags], {:ok, count} ->
      case KV.replace(namespace, key, encode(value),
             cas: Numeric.parse!(cas),
             flags: flags,
             datatype: 1
           ) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, %{kind: :cas_mismatch}} -> {:cont, {:ok, count}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp apply_mutation(:delete, namespace, rows, _opts) do
    Enum.reduce_while(rows, {:ok, 0}, fn [key], {:ok, count} ->
      case KV.remove(namespace, key) do
        {:ok, _} -> {:cont, {:ok, count + 1}}
        {:error, %{kind: :key_not_found}} -> {:cont, {:ok, count}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp encode(value), do: Jason.encode!(value)

  # -- compilation and authorisation -------------------------------------------------------

  defp context(opts) do
    %{
      resolve: &Resolver.resolve/1,
      query_context: Keyword.get(opts, :query_context, %{})
    }
  end

  defp compile(ast, context, _opts) do
    Compiler.compile(ast, resolve: context.resolve, query_context: context.query_context)
  end

  defp authorise(compiled, opts) do
    case Keyword.get(opts, :user) do
      nil ->
        :ok

      user ->
        Resolver.authorise(
          user,
          compiled.keyspaces,
          Resolver.action(Map.get(compiled, :action) || statement_action(compiled))
        )
    end
  end

  defp statement_action(%{kind: :select}), do: :select
  defp statement_action(%{kind: :select_raw}), do: :select
  defp statement_action(%{kind: :mutation, action: action}), do: action

  defp refuse_mutation_when_readonly(%{kind: :mutation}, opts) do
    if Keyword.get(opts, :readonly, false) do
      {:error, Error.new(:invalid_argument, message: "The statement is not readonly")}
    else
      :ok
    end
  end

  defp refuse_mutation_when_readonly(_compiled, _opts), do: :ok

  # -- parameters -------------------------------------------------------------------------

  defp bind(params, opts) do
    args = Keyword.get(opts, :args, [])

    params
    |> Enum.reduce_while({:ok, []}, fn param, {:ok, acc} ->
      case bind_one(param, args) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, error} -> {:error, error}
    end
  end

  defp bind_one({:value, value}, _args) when is_integer(value), do: {:ok, Integer.to_string(value)}
  defp bind_one({:value, value}, _args), do: {:ok, Jason.encode!(value)}

  defp bind_one({:positional, index}, args) do
    case positional(args, index) do
      {:ok, value} ->
        {:ok, Jason.encode!(value)}

      :error ->
        {:error,
         Error.new(:parameter_missing, message: "No value for positional parameter $#{index}")}
    end
  end

  defp bind_one({:named, name}, args) do
    case named(args, name) do
      {:ok, value} ->
        {:ok, Jason.encode!(value)}

      :error ->
        {:error, Error.new(:parameter_missing, message: "No value for named parameter $#{name}")}
    end
  end

  defp positional(%{positional: list}, index) when is_list(list), do: fetch_at(list, index)
  defp positional(list, index) when is_list(list), do: fetch_at(list, index)
  defp positional(_args, _index), do: :error

  defp fetch_at(list, index) when index >= 1 do
    case Enum.at(list, index - 1, :cc_missing) do
      :cc_missing -> :error
      value -> {:ok, value}
    end
  end

  defp fetch_at(_list, _index), do: :error

  defp named(%{named: map}, name) when is_map(map), do: fetch_named(map, name)
  defp named(map, name) when is_map(map), do: fetch_named(map, name)
  defp named(_args, _name), do: :error

  defp fetch_named(map, name) do
    case Map.fetch(map, name) do
      {:ok, value} -> {:ok, value}
      :error -> :error
    end
  end

  defp literal_arguments(expressions, opts) do
    args = Keyword.get(opts, :args, [])

    expressions
    |> Enum.reduce_while({:ok, []}, fn expression, {:ok, acc} ->
      case literal_value(expression, args) do
        {:ok, value} ->
          {:cont, {:ok, [value | acc]}}

        :error ->
          {:halt,
           {:error, Error.new(:invalid_argument, message: "EXECUTE arguments must be literals")}}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      {:error, error} -> {:error, error}
    end
  end

  defp literal_value({:literal, value}, _args), do: {:ok, value}

  defp literal_value({:unary, :neg, {:literal, value}}, _args) when is_number(value),
    do: {:ok, -value}

  defp literal_value({:param, {:positional, index}}, args), do: positional(args, index)
  defp literal_value({:param, {:named, name}}, args), do: named(args, name)
  defp literal_value(_other, _args), do: :error

  # -- errors and metrics -----------------------------------------------------------------

  # Database errors are translated into query errors. The PostgreSQL message is kept in the
  # error details for operators, but the client-visible message never includes it, because it can
  # contain table names, column names and literal values from the statement.
  defp map_database_error(%Error{details: %{pg_code: code}} = error) do
    case code do
      code when code in ["22012", :division_by_zero] ->
        Error.new(:invalid_argument, message: "Division by zero")

      code when code in ["22P02", :invalid_text_representation, :invalid_text_representation] ->
        Error.new(:invalid_argument, message: "Type mismatch: a value is not a number")

      code when code in ["22003", :numeric_value_out_of_range] ->
        Error.new(:invalid_argument, message: "Numeric value out of range")

      code when code in ["42883", :undefined_function] ->
        Error.new(:not_supported, message: "The statement uses an unsupported function")

      code when code in ["42501", :insufficient_privilege] ->
        Error.new(:forbidden, message: "Statement not permitted")

      code when code in ["57014", :query_canceled] ->
        Error.new(:timeout)

      _ ->
        Error.new(:internal,
          message: "Query execution failed",
          details: Map.take(error.details, [:pg_code])
        )
    end
  end

  defp map_database_error(%Error{kind: :timeout} = error),
    do: Error.new(:timeout, details: error.details)

  defp map_database_error(%Error{} = error), do: error

  defp measure(result, elapsed_us) do
    metrics =
      Map.merge(
        %{
          "elapsedTime" => format_duration(elapsed_us),
          "executionTime" => format_duration(elapsed_us),
          "resultCount" => length(Map.get(result, :results, [])),
          "resultSize" => byte_size(Jason.encode!(Map.get(result, :results, [])))
        },
        if(Map.has_key?(result, :mutation_count),
          do: %{"mutationCount" => result.mutation_count},
          else: %{}
        )
      )

    result
    |> Map.drop([:mutation_count])
    |> Map.put(:metrics, metrics)
  end

  @doc "Format microseconds the way the query service does (`2.4ms`)."
  @spec format_duration(non_neg_integer()) :: String.t()
  def format_duration(microseconds) when microseconds < 1_000 do
    "#{Float.round(microseconds / 1000, 3)}µs"
  end

  def format_duration(microseconds) when microseconds < 1_000_000 do
    "#{Float.round(microseconds / 1000, 3)}ms"
  end

  def format_duration(microseconds) do
    "#{Float.round(microseconds / 1_000_000, 3)}s"
  end

  defp fingerprint(text) do
    :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)
  end
end
