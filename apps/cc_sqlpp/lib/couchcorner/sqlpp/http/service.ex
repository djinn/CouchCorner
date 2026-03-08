# Copyright (c) 2025 Supreet Sethi <supreet.sethi@gmail.com>
# SPDX-License-Identifier: MIT

defmodule CouchCorner.SQLPP.HTTP.Service do
  @moduledoc """
  `POST /query/service`.

  The endpoint accepts the parameters SDKs actually send, in the encodings they actually use:
  a form-encoded body, a JSON body, or a query string on a `GET`. `args` may be a JSON array
  (positional), a JSON object (named), or a JSON string containing either, because clients send
  all three.

  Authentication is required. There is no anonymous query path: a read-only endpoint would still
  expose every document in every collection, so the absence of a user is a 401, not a default.

  The response is a query-service response: `requestID`, `clientContextID`, `results`, `status`
  and `metrics`. Errors use the query error shape from `CouchCorner.Core.Error` and never carry
  PostgreSQL text.

  `timeout` is parsed from the Couchbase duration syntax (`500ms`, `30s`, `2m`, or a plain
  number of milliseconds) and enforced as the statement deadline.
  """

  alias CouchCorner.Auth.Users
  alias CouchCorner.Core.{Error, HTTP, UUID}
  alias CouchCorner.SQLPP.Executor

  @doc "Handle one parsed HTTP request."
  @spec handle(HTTP.Request.t(), keyword()) ::
          {non_neg_integer(), [{String.t(), String.t()}], iodata()}
  def handle(%HTTP.Request{path: "/query/service"} = request, _opts) do
    params = parameters(request)
    request_id = UUID.v7()
    client_context_id = params["client_context_id"]

    with {:ok, user} <- authenticate(request),
         {:ok, statement} <- statement(params),
         {:ok, options} <- options(params, user) do
      case Executor.execute(statement, options) do
        {:ok, result} ->
          {200, [{"Content-Type", "application/json"}],
           Jason.encode!(%{
             "requestID" => request_id,
             "clientContextID" => client_context_id || request_id,
             "results" => result.results,
             "status" => "success",
             "metrics" => result.metrics
           })}

        {:error, error} ->
          error_response(error, request_id, client_context_id)
      end
    else
      {:error, %Error{} = error} -> error_response(error, request_id, client_context_id)
    end
  end

  def handle(%HTTP.Request{method: method}, _opts) when method in ["GET", "POST"] do
    {404, [{"Content-Type", "application/json"}],
     Jason.encode!(Error.to_http_map(Error.new(:not_found, message: "No such endpoint")))}
  end

  def handle(_request, _opts) do
    {405, [{"Content-Type", "application/json"}, {"Allow", "GET, POST"}],
     Jason.encode!(Error.to_http_map(Error.new(:invalid_argument, message: "Method not allowed")))}
  end

  defp error_response(error, request_id, client_context_id) do
    body =
      Map.put(
        Error.to_query_map(error, request_id),
        "clientContextID",
        client_context_id || request_id
      )

    {error.http_status, [{"Content-Type", "application/json"}], Jason.encode!(body)}
  end

  # -- parameters -------------------------------------------------------------------------

  defp parameters(request) do
    query = HTTP.parse_query_string(request.query_string)

    body =
      case content_type(request) do
        "application/json" -> decode_json_body(request.body)
        _ -> HTTP.parse_query_string(request.body)
      end

    Map.merge(query, body)
  end

  defp content_type(request) do
    request.headers
    |> Map.get("content-type", "")
    |> String.split(";")
    |> hd()
    |> String.trim()
    |> String.downcase()
  end

  defp decode_json_body(""), do: %{}

  defp decode_json_body(body) do
    case Jason.decode(body) do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp statement(params) do
    case params["statement"] do
      statement when is_binary(statement) and statement != "" -> {:ok, statement}
      _ -> {:error, Error.new(:invalid_argument, message: "Missing statement parameter")}
    end
  end

  defp options(params, user) do
    with {:ok, args} <- args(params),
         {:ok, timeout_ms} <- timeout(params),
         {:ok, query_context} <- query_context(params) do
      {:ok,
       [
         args: args,
         user: user,
         timeout_ms: timeout_ms,
         readonly: truthy?(params["readonly"]),
         query_context: query_context
       ]}
    end
  end

  defp args(params) do
    case params["args"] do
      nil ->
        {:ok, []}

      value when is_list(value) or is_map(value) ->
        {:ok, value}

      value when is_binary(value) ->
        case Jason.decode(value) do
          {:ok, decoded} when is_list(decoded) or is_map(decoded) ->
            {:ok, decoded}

          _ ->
            {:error, Error.new(:invalid_argument, message: "args must be a JSON array or object")}
        end
    end
  end

  @doc "Parse a Couchbase duration (`500ms`, `30s`, `2m`) or a number of milliseconds."
  @spec parse_duration(term()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def parse_duration(value) when is_integer(value) and value > 0, do: {:ok, value}

  def parse_duration(value) when is_binary(value) do
    value = String.trim(value)

    case Regex.run(~r/^(\d+)(ms|s|m|h)?$/, value) do
      [_, number] -> {:ok, String.to_integer(number)}
      [_, number, "ms"] -> {:ok, String.to_integer(number)}
      [_, number, "s"] -> {:ok, String.to_integer(number) * 1_000}
      [_, number, "m"] -> {:ok, String.to_integer(number) * 60_000}
      [_, number, "h"] -> {:ok, String.to_integer(number) * 3_600_000}
      _ -> {:error, Error.new(:invalid_argument, message: "Invalid timeout value")}
    end
  end

  def parse_duration(_value),
    do: {:error, Error.new(:invalid_argument, message: "Invalid timeout value")}

  defp timeout(params) do
    case params["timeout"] do
      nil -> {:ok, 30_000}
      value -> parse_duration(value)
    end
  end

  defp query_context(params) do
    case params["query_context"] do
      nil ->
        {:ok, %{}}

      context when is_binary(context) ->
        case String.split(context, ".", parts: 3) do
          [bucket] ->
            {:ok, %{bucket: bucket}}

          [bucket, scope] ->
            {:ok, %{bucket: bucket, scope: scope}}

          [bucket, scope, collection] ->
            {:ok, %{bucket: bucket, scope: scope, collection: collection}}
        end
    end
  end

  defp truthy?(value) when value in [true, "true", "True", "1"], do: true
  defp truthy?(_value), do: false

  # -- authentication ---------------------------------------------------------------------

  defp authenticate(request) do
    case Map.get(request.headers, "authorization") do
      "Basic " <> encoded ->
        with {:ok, decoded} <- Base.decode64(encoded),
             [username, password] <- String.split(decoded, ":", parts: 2),
             {:ok, user} <- Users.authenticate(username, password, remote: remote(request)) do
          {:ok, user}
        else
          _ ->
            {:error, Error.new(:auth_failure, message: "Authentication failure", http_status: 401)}
        end

      _ ->
        {:error, Error.new(:auth_required)}
    end
  end

  defp remote(request), do: Map.get(request.headers, "x-forwarded-for")

  @doc "The `WWW-Authenticate` challenge for an unauthenticated request."
  @spec challenge() :: [{String.t(), String.t()}]
  def challenge, do: [{"WWW-Authenticate", "Basic realm=\"Couchbase\""}]
end
